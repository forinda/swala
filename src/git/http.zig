// SPDX-License-Identifier: MIT

//! git's smart HTTP transport, the client's side (#449,
//! https://git-scm.com/docs/http-protocol): the protocol of
//! `protocol.zig` carried by `GET <url>/info/refs?service=<service>` (the
//! advertisement) and `POST <url>/<service>` (each command), with
//! `Git-Protocol: version=2`.
//!
//! Requests go through zui's `Net` (`zui.net`), waited for on the
//! caller's thread: its timeouts, its limits on what a server sends, its
//! chunked-transfer reader (std's takes sizes that overflow), the
//! system's certificates checked (no way to turn that off), redirects
//! that drop `Authorization` once they leave the first origin. Proxies
//! from the environment (`http_proxy`, `https_proxy`, `all_proxy`).
//!
//! As git: redirects are followed only on the first request, the
//! advertisement, and the URL it ended at is the base for the rest; one
//! from `https` down to `http` is refused. A smart server answers the
//! advertisement as `application/x-<service>-advertisement`; anything
//! else is a dumb server, `Unsupported`. A `# service=` line before it
//! (a server answering v0 first) is skipped for `protocol.Session`.
//!
//! A 401 asks git's credential helpers (`credential.zig`) once, a
//! username from the URL as their hint; a second 401 tells them the
//! credential failed (`erase`), a success that it worked (`store`).
//! Credentials go only over `https`, or `http` to the loopback address;
//! the URL's own password is never used or kept.
// ponytail: no `http.proxy`, `http.sslCAInfo`, `http.extraHeader` or
// `NO_PROXY`; no HTTP/2; the whole answer held in memory (a pack goes to
// `index_pack` whole anyway).

const std = @import("std");
const zui = @import("zui");
const credential = @import("credential.zig");

const Net = zui.net;

pub const Service = enum {
    upload_pack,
    receive_pack,

    pub fn name(s: Service) []const u8 {
        return switch (s) {
            .upload_pack => "git-upload-pack",
            .receive_pack => "git-receive-pack",
        };
    }
};

pub const Options = struct {
    /// `credential.helper`'s values (`credential.helpers`).
    helpers: []const []const u8 = &.{},
    /// For proxies; none when null.
    environ: ?*const std.process.Environ.Map = null,
    /// Packs take long: no whole-request deadline, a minute of quiet.
    timeouts: Net.Timeouts = .{ .connect_ms = 15_000, .idle_ms = 60_000, .total_ms = null },
    /// The largest advertisement, and the largest answer to a command.
    max_advert: u64 = 64 << 20,
    max_answer: u64 = 2 << 30,
    /// Set to stop: the request in flight is cancelled (`Cancelled`).
    stop: ?*const std.atomic.Value(bool) = null,
};

pub const Error = error{
    OutOfMemory,
    /// Not an `http` or `https` URL.
    InvalidUrl,
    /// A dumb server, or a redirect elsewhere than smart HTTP.
    Unsupported,
    /// The server answered with an error status: `why` says it.
    Remote,
    /// It wants credentials, and no helper gave any.
    AuthNeeded,
    /// The credentials given were refused.
    AuthFailed,
    /// Credentials over plain `http`, or a redirect from `https` down.
    Insecure,
    Network,
    Tls,
    Timeout,
    TooLarge,
    Cancelled,
    Malformed,
    /// A credential field holding a newline.
    Unsafe,
};

/// An answer's body, in its own arena.
pub const Answer = struct {
    arena: std.heap.ArenaAllocator,
    body: []const u8,

    pub fn deinit(a: *Answer) void {
        a.arena.deinit();
    }
};

pub const Remote = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    net: Net,
    /// Where the client's proxies live.
    proxies: std.heap.ArenaAllocator,
    /// The repository's URL: no user, no trailing `/`, after redirects.
    base: []u8,
    https: bool,
    loopback: bool,
    /// The URL's user, the helpers' hint.
    user: ?[]u8 = null,
    opts: Options,
    cred: ?credential.Credential = null,
    /// `Basic …` once a helper answered, sent only to `auth_origin`.
    auth: ?[]u8 = null,
    /// The base the credential was given for: its origin alone gets it.
    auth_origin: ?[]u8 = null,
    approved: bool = false,
    why_buf: [256]u8 = undefined,
    why_len: usize = 0,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, url: []const u8, opts: Options) Error!Remote {
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;
        const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        if (!https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InvalidUrl;
        const host = uri.host orelse return error.InvalidUrl;
        var r: Remote = .{ .gpa = gpa, .io = io, .net = .init(gpa), .proxies = .init(gpa), .base = &.{}, .https = https, .loopback = false, .opts = opts };
        errdefer r.deinit();
        var tmp: [1024]u8 = undefined;
        r.loopback = isLoopback(host.toRaw(&tmp) catch return error.InvalidUrl);
        if (uri.user) |u| {
            const name = u.toRaw(&tmp) catch return error.InvalidUrl;
            if (name.len > 0) r.user = try gpa.dupe(u8, name);
        }
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        uri.writeToStream(&out.writer, .{ .scheme = true, .authority = true, .path = true }) catch return error.OutOfMemory;
        r.base = try gpa.dupe(u8, std.mem.trimEnd(u8, out.written(), "/"));
        // Lowercased scheme, as std's client knows it.
        if (std.mem.indexOfScalar(u8, r.base, ':')) |colon| _ = std.ascii.lowerString(r.base[0..colon], r.base[0..colon]);
        r.net.io = io;
        if (opts.environ) |env| {
            r.net.client = .{ .allocator = gpa, .io = io, .read_buffer_size = Net.max_head_bytes };
            r.net.client.?.initDefaultProxies(r.proxies.allocator(), env) catch return error.OutOfMemory;
        }
        return r;
    }

    pub fn deinit(r: *Remote) void {
        r.net.deinit();
        r.proxies.deinit();
        if (r.base.len > 0) r.gpa.free(r.base);
        if (r.user) |u| r.gpa.free(u);
        if (r.cred) |*c| c.deinit();
        r.dropCredential();
        r.* = undefined;
    }

    /// The credential forgotten (zeroed): a new origin asks again.
    fn dropCredential(r: *Remote) void {
        if (r.auth) |a| {
            std.crypto.secureZero(u8, a);
            r.gpa.free(a);
        }
        if (r.auth_origin) |o| r.gpa.free(o);
        if (r.cred) |*c| c.deinit();
        r.auth = null;
        r.auth_origin = null;
        r.cred = null;
        r.approved = false;
    }

    /// Whether the client sends through a proxy for this scheme.
    fn proxied(r: *const Remote, https: bool) bool {
        const c = r.net.client orelse return false;
        return (if (https) c.https_proxy else c.http_proxy) != null;
    }

    pub fn why(r: *const Remote) []const u8 {
        return r.why_buf[0..r.why_len];
    }

    /// The advertisement, as `protocol.Session.readCaps` reads it.
    pub fn advertise(r: *Remote, service: Service) Error!Answer {
        const url = try std.fmt.allocPrint(r.gpa, "{s}/info/refs?service={s}", .{ r.base, service.name() });
        defer r.gpa.free(url);
        var got = try r.send(.GET, url, null, service, .{ .body_bytes = r.opts.max_advert, .redirects = 5 });
        errdefer got.answer.deinit();
        const res = got.response;
        if (!std.mem.eql(u8, res.url, url)) {
            // Redirected: the URL it ended at is the base from now on.
            if (!redirectAllowed(r.https, res.url)) {
                r.say("the server redirected from https to http: refused", .{});
                return error.Insecure;
            }
            const q = std.mem.indexOf(u8, res.url, "/info/refs?") orelse {
                r.say("the server redirected somewhere that isn't a git repository", .{});
                return error.Unsupported;
            };
            const base = try r.gpa.dupe(u8, res.url[0..q]);
            // Another origin is another server: what the first was told
            // isn't for it.
            if (!sameOrigin(r.base, base)) r.dropCredential();
            r.gpa.free(r.base);
            r.base = base;
            const uri = std.Uri.parse(base) catch return error.Malformed;
            r.https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
            var tmp: [1024]u8 = undefined;
            r.loopback = if (uri.host) |h| isLoopback(h.toRaw(&tmp) catch "") else false;
        }
        var want_buf: [64]u8 = undefined;
        const want = std.fmt.bufPrint(&want_buf, "application/x-{s}-advertisement", .{service.name()}) catch unreachable;
        if (!typeIs(res.header("content-type"), want)) {
            r.say("a dumb HTTP server: swala speaks only git's smart HTTP", .{});
            return error.Unsupported;
        }
        got.answer.body = skipServiceLine(res.body);
        return got.answer;
    }

    /// One command's request, its answer.
    pub fn post(r: *Remote, service: Service, body: []const u8) Error!Answer {
        const url = try std.fmt.allocPrint(r.gpa, "{s}/{s}", .{ r.base, service.name() });
        defer r.gpa.free(url);
        var got = try r.send(.POST, url, body, service, .{ .body_bytes = r.opts.max_answer, .redirects = 0 });
        errdefer got.answer.deinit();
        var want_buf: [64]u8 = undefined;
        const want = std.fmt.bufPrint(&want_buf, "application/x-{s}-result", .{service.name()}) catch unreachable;
        if (!typeIs(got.response.header("content-type"), want)) {
            r.say("the server's answer isn't git's ({s} expected)", .{want});
            return error.Malformed;
        }
        got.answer.body = got.response.body;
        return got.answer;
    }

    /// `carried`: the answer came with the credentials on every hop
    /// (none dropped on the way, #469).
    const Got = struct { answer: Answer, response: Net.Response, carried: bool = true };

    /// `exchange`, the redirects of a request carrying credentials
    /// followed here (Net follows none of those): each hop to where
    /// they were given for carries them, one elsewhere drops them for
    /// good, so `carried` holds even for A→B→A (#469).
    fn follow(r: *Remote, method: Net.Method, url: []const u8, body: ?[]const u8, service: Service, limits: Net.Limits) Error!Got {
        var owned: ?[]u8 = null;
        defer if (owned) |o| r.gpa.free(o);
        var at = url;
        var kept = true;
        var hops: u8 = 0;
        while (true) {
            // One budget for the whole request: Net follows what's left
            // once a hop has dropped the credentials (#469).
            var lim = limits;
            lim.redirects = limits.redirects - hops;
            var got = try r.exchange(method, at, body, service, lim);
            got.carried = kept and std.mem.eql(u8, got.response.url, at);
            const st = got.response.status;
            if (st < 300 or st >= 400 or method != .GET or limits.redirects == 0) return got;
            const loc = got.response.header("location") orelse return got;
            if (hops == limits.redirects) {
                got.answer.deinit();
                r.say("the server redirected more than {d} times", .{limits.redirects});
                return error.Remote;
            }
            hops += 1;
            const next = resolveLocation(r.gpa, at, loc) catch |e| {
                got.answer.deinit();
                if (e == error.OutOfMemory) return error.OutOfMemory;
                r.say("the server redirected somewhere that isn't a web URL", .{});
                return error.Remote;
            };
            got.answer.deinit();
            if (!redirectAllowed(std.ascii.startsWithIgnoreCase(at, "https://"), next)) {
                r.gpa.free(next);
                r.say("the server redirected from https to http: refused", .{});
                return error.Insecure;
            }
            if (r.auth_origin == null or !sameOrigin(r.auth_origin.?, next)) kept = false;
            if (owned) |o| r.gpa.free(o);
            owned = next;
            at = next;
        }
    }

    /// A request, credentials asked for on a 401; a 2xx answer, else
    /// `Remote` (said).
    fn send(r: *Remote, method: Net.Method, url: []const u8, body: ?[]const u8, service: Service, limits: Net.Limits) Error!Got {
        var got = try r.follow(method, url, body, service, limits);
        if (got.response.status == 401) {
            // A 401 from where a redirect went: another server's question,
            // not one the first's credentials answer (and they were never
            // sent there).
            if (!sameOrigin(url, got.response.url)) {
                got.answer.deinit();
                r.say("the server redirected to another that wants a password: set the remote's URL to where it went", .{});
                return error.AuthNeeded;
            }
            const kept = got.carried;
            got.answer.deinit();
            if (r.auth != null) {
                // Erased only when the server they were sent to refused
                // them, on a Remote reused too (#469).
                if (!kept) {
                    r.say("the server redirected to another that wants a password: set the remote's URL to where it went", .{});
                    return error.AuthNeeded;
                }
                return r.refused();
            }
            if (!sendsCredentials(r.https, r.loopback, r.proxied(r.https))) {
                r.say("the server wants a password, and swala sends none over plain http", .{});
                return error.Insecure;
            }
            try r.askHelpers();
            got = try r.follow(method, url, body, service, limits);
            if (got.response.status == 401) {
                const here = got.carried;
                got.answer.deinit();
                // Erased only when the server they were sent to refused them.
                if (!here) {
                    r.say("the server redirected to another that wants a password: set the remote's URL to where it went", .{});
                    return error.AuthNeeded;
                }
                return r.refused();
            }
        }
        errdefer got.answer.deinit();
        if (got.response.status < 200 or got.response.status >= 300) {
            const text = got.response.body;
            const first = std.mem.trimEnd(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], "\r");
            r.say("HTTP {d}: {f}", .{ got.response.status, printable(first) });
            return error.Remote;
        }
        // Stored only when the answer came from where they were sent.
        if (r.cred) |*c| if (!r.approved and r.auth_origin != null and sameOrigin(r.auth_origin.?, got.response.url) and got.carried) {
            r.approved = true;
            credential.approve(r.io, r.opts.helpers, c) catch {};
        };
        return got;
    }

    fn refused(r: *Remote) Error {
        if (r.cred) |*c| credential.reject(r.io, r.opts.helpers, c) catch {};
        r.say("the server refused the credentials the helpers gave", .{});
        return error.AuthFailed;
    }

    fn askHelpers(r: *Remote) Error!void {
        const uri = std.Uri.parse(r.base) catch return error.Malformed;
        var tmp: [1024]u8 = undefined;
        const host_raw = (uri.host orelse return error.Malformed).toRaw(&tmp) catch return error.Malformed;
        var host_buf: [1100]u8 = undefined;
        const host = if (uri.port) |p| std.fmt.bufPrint(&host_buf, "{s}:{d}", .{ host_raw, p }) catch return error.Malformed else host_raw;
        // Kept for the credential, in the remote's arena.
        const protocol_name: []const u8 = if (r.https) "https" else "http";
        const host_owned = try r.proxies.allocator().dupe(u8, host);
        r.cred = .{ .gpa = r.gpa, .protocol = protocol_name, .host = host_owned, .stop = r.opts.stop, .path_env = if (r.opts.environ) |e| e.get("PATH") else null };
        if (r.user) |u| r.cred.?.username = try r.gpa.dupe(u8, u);
        if (!try credential.fill(r.io, r.opts.helpers, &r.cred.?)) {
            r.say("the server wants a password: set a credential helper (git config --global credential.helper store, or your system's)", .{});
            return error.AuthNeeded;
        }
        const c = &r.cred.?;
        const pair = try std.mem.concat(r.gpa, u8, &.{ c.username.?, ":", c.password.? });
        defer {
            std.crypto.secureZero(u8, pair);
            r.gpa.free(pair);
        }
        const enc = std.base64.standard.Encoder;
        const auth = try r.gpa.alloc(u8, "Basic ".len + enc.calcSize(pair.len));
        @memcpy(auth[0.."Basic ".len], "Basic ");
        _ = enc.encode(auth["Basic ".len..], pair);
        r.auth = auth;
        r.auth_origin = try r.gpa.dupe(u8, r.base);
    }

    /// One request through `Net`, waited for here.
    fn exchange(r: *Remote, method: Net.Method, url: []const u8, body: ?[]const u8, service: Service, limits: Net.Limits) Error!Got {
        var ctype_buf: [64]u8 = undefined;
        var accept_buf: [64]u8 = undefined;
        var headers: [5]Net.Header = undefined;
        var n: usize = 0;
        headers[n] = .{ .name = "Git-Protocol", .value = "version=2" };
        n += 1;
        headers[n] = .{ .name = "User-Agent", .value = "git/swala" };
        n += 1;
        if (body != null) {
            headers[n] = .{ .name = "Content-Type", .value = std.fmt.bufPrint(&ctype_buf, "application/x-{s}-request", .{service.name()}) catch unreachable };
            n += 1;
            headers[n] = .{ .name = "Accept", .value = std.fmt.bufPrint(&accept_buf, "application/x-{s}-result", .{service.name()}) catch unreachable };
            n += 1;
        }
        // Only to the origin it was given for, and only where it may go.
        // A request carrying them follows no redirect here (`follow`
        // does): Net says only where an answer ended, not whether it went
        // away and came back without them (A→B→A, #469).
        var lim = limits;
        if (r.auth) |a| if (sameOrigin(r.auth_origin.?, url) and sendsCredentials(r.https, r.loopback, r.proxied(r.https))) {
            headers[n] = .{ .name = "Authorization", .value = a };
            n += 1;
            lim.redirects = 0;
        };
        const id = r.net.fetch(.{ .url = url, .method = method, .headers = headers[0..n], .body = body, .timeouts = r.opts.timeouts, .limits = lim }, r.nowMs()) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidUrl,
        };
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        errdefer arena.deinit();
        while (true) {
            if (r.opts.stop) |s| if (s.load(.acquire)) r.net.cancel(id);
            _ = r.net.poll(r.nowMs());
            for (try r.net.take(arena.allocator())) |f| if (f.id == id) {
                const res = f.result catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Network => error.Network,
                    error.Tls => error.Tls,
                    error.Timeout => error.Timeout,
                    error.TooLarge => error.TooLarge,
                    error.Cancelled => error.Cancelled,
                    error.TooManyRedirects => error.Unsupported,
                    else => error.Malformed,
                };
                return .{ .answer = .{ .arena = arena, .body = res.body }, .response = res };
            };
            r.io.sleep(.fromMilliseconds(5), .awake) catch return error.Cancelled;
        }
    }

    fn nowMs(r: *const Remote) i64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(r.io).nanoseconds, std.time.ns_per_ms));
    }

    fn say(r: *Remote, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&r.why_buf, fmt, args) catch &r.why_buf;
        r.why_len = t.len;
    }
};

/// An address of this machine: `localhost` exactly, a literal in
/// 127.0.0.0/8, or `::1`; never a name that only starts like one.
fn isLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.Io.net.Ip4Address.parse(host, 0)) |a| return a.bytes[0] == 127 else |_| {}
    const bare = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    if (std.Io.net.Ip6Address.parse(bare, 0)) |a| return std.mem.eql(u8, &a.bytes, &(@as([15]u8, @splat(0)) ++ [_]u8{1})) else |_| {}
    return false;
}

/// Whether a content type is `want`, parameters aside.
fn typeIs(value: ?[]const u8, want: []const u8) bool {
    const v = value orelse return false;
    const end = std.mem.indexOfScalar(u8, v, ';') orelse v.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, v[0..end], " "), want);
}

/// The body after a `# service=…` pkt-line and its flush, when there.
fn skipServiceLine(body: []const u8) []const u8 {
    if (body.len < 4) return body;
    const len = std.fmt.parseInt(usize, body[0..4], 16) catch return body;
    if (len < 4 or len > body.len or !std.mem.startsWith(u8, body[4..len], "# service=")) return body;
    const rest = body[len..];
    return if (std.mem.startsWith(u8, rest, "0000")) rest[4..] else rest;
}

fn printable(t: []const u8) Printable {
    return .{ .t = t[0..@min(t.len, 200)] };
}

const Printable = struct {
    t: []const u8,
    pub fn format(p: Printable, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.t) |c| try w.writeByte(if (c >= 0x20 and c < 0x7f) c else '?');
    }
};

/// Scheme, host and port the same (case aside for the scheme and host).
fn sameOrigin(a: []const u8, b: []const u8) bool {
    const ua = std.Uri.parse(a) catch return false;
    const ub = std.Uri.parse(b) catch return false;
    if (!std.ascii.eqlIgnoreCase(ua.scheme, ub.scheme)) return false;
    var ba: [1024]u8 = undefined;
    var bb: [1024]u8 = undefined;
    const ha = (ua.host orelse return false).toRaw(&ba) catch return false;
    const hb = (ub.host orelse return false).toRaw(&bb) catch return false;
    if (!std.ascii.eqlIgnoreCase(ha, hb)) return false;
    const default: u16 = if (std.ascii.eqlIgnoreCase(ua.scheme, "https")) 443 else 80;
    return (ua.port orelse default) == (ub.port orelse default);
}

/// Credentials go over https, or plain http to this machine with no
/// proxy between (a proxy would see them).
fn sendsCredentials(https: bool, loopback: bool, through_proxy: bool) bool {
    return https or (loopback and !through_proxy);
}

/// A redirect's `Location` against the URL it answered: absolute
/// (http or https), a path from the origin, or a path relative to the
/// answering URL's folder (#556 review).
// ponytail: `.` and `..` segments are left for the server to resolve;
// std.Uri.resolve would remove them.
pub fn resolveLocation(gpa: std.mem.Allocator, from: []const u8, loc: []const u8) error{ OutOfMemory, Malformed }![]u8 {
    for (loc) |c| if (c <= ' ' or c == 0x7f) return error.Malformed;
    if (std.ascii.startsWithIgnoreCase(loc, "https://") or std.ascii.startsWithIgnoreCase(loc, "http://")) return gpa.dupe(u8, loc);
    if (loc.len == 0 or (loc.len > 1 and loc[0] == '/' and loc[1] == '/')) return error.Malformed;
    // Another scheme (`ftp:`, `javascript:`) before any `/`, `?` or `#`.
    if (std.mem.indexOfScalar(u8, loc, ':')) |colon| if (std.mem.indexOfAny(u8, loc[0..colon], "/?#") == null) return error.Malformed;
    const scheme_end = (std.mem.indexOf(u8, from, "://") orelse return error.Malformed) + 3;
    const host_end = if (std.mem.indexOfScalarPos(u8, from, scheme_end, '/')) |e| e else from.len;
    if (loc[0] == '/') return std.mem.concat(gpa, u8, &.{ from[0..host_end], loc });
    // Relative: after the last `/` of the path, its query left out.
    const path_end = std.mem.indexOfAnyPos(u8, from, host_end, "?#") orelse from.len;
    const slash = std.mem.lastIndexOfScalar(u8, from[host_end..path_end], '/');
    const dir_end = if (slash) |i| host_end + i + 1 else path_end;
    return std.mem.concat(gpa, u8, &.{ from[0..dir_end], if (slash == null) "/" else "", loc });
}

/// A redirect stays a web URL, and never goes from https down to http.
pub fn redirectAllowed(from_https: bool, to: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(to, "https://")) return true;
    return !from_https and std.ascii.startsWithIgnoreCase(to, "http://");
}

// Tests: a loopback HTTP server running `git upload-pack
// --stateless-rpc`, as `git http-backend` does.

const testing = std.testing;
const protocol = @import("protocol.zig");
const object = @import("object.zig");
const index_pack = @import("index_pack.zig");
const Repo = @import("Repo.zig");

const Server = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    /// The served repository.
    repo: []const u8,
    /// What /private.git wants after `Basic `.
    secret: []const u8 = "dTpwIHc=", // u:p w
    requests: usize = 0,
    /// Requests that came with an `Authorization` header.
    saw_auth: usize = 0,
    /// Where /hop.git redirects: another server's port (another origin).
    other: u16 = 0,
    /// /round401.git and /roundok.git: a login seen (#469).
    round_authed: [2]bool = .{ false, false },

    fn start(io: std.Io, repo: []const u8) !Server {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .io = io, .listener = try address.listen(io, .{ .reuse_address = true }), .repo = repo };
    }

    fn url(s: *const Server, buf: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ s.listener.socket.address.getPort(), path }) catch unreachable;
    }

    /// Serves until a connection asks `/stop`.
    fn serve(s: *Server) void {
        while (true) {
            var stream = s.listener.accept(s.io) catch return;
            defer stream.close(s.io);
            const more = s.one(&stream) catch true;
            if (!more) return;
        }
    }

    fn one(s: *Server, stream: *std.Io.net.Stream) !bool {
        var in_buf: [64 << 10]u8 = undefined;
        var reader = stream.reader(s.io, &in_buf);
        const r = &reader.interface;
        var len: usize = 0;
        while (true) {
            try r.fill(len + 1);
            len += 1;
            if (std.mem.endsWith(u8, r.buffered()[0..len], "\r\n\r\n")) break;
        }
        var head_buf: [8192]u8 = undefined;
        const head = head_buf[0..len];
        @memcpy(head, r.buffered()[0..len]);
        r.toss(len);
        const body_len = if (header(head, "content-length")) |v| try std.fmt.parseInt(usize, v, 10) else 0;
        const body = try testing.allocator.alloc(u8, body_len);
        defer testing.allocator.free(body);
        try r.readSliceAll(body);
        s.requests += 1;
        if (header(head, "authorization") != null) s.saw_auth += 1;
        const line_end = std.mem.indexOf(u8, head, "\r\n").?;
        var parts = std.mem.splitScalar(u8, head[0..line_end], ' ');
        const method = parts.next().?;
        const target = parts.next().?;
        var out_buf: [4096]u8 = undefined;
        var writer = stream.writer(s.io, &out_buf);
        const w = &writer.interface;
        defer w.flush() catch {};
        if (std.mem.eql(u8, target, "/stop")) return false;
        if (std.mem.startsWith(u8, target, "/private.git/")) {
            const auth = header(head, "authorization") orelse "";
            if (!std.mem.eql(u8, auth, "Basic dTpwIHc=")) {
                try w.writeAll("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return true;
            }
        }
        if (std.mem.startsWith(u8, target, "/hop.git/")) {
            const auth = header(head, "authorization") orelse "";
            if (!std.mem.eql(u8, auth, "Basic dTpwIHc=")) {
                try w.writeAll("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return true;
            }
            try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/repo.git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
            return true;
        }
        // A→B→A (#469): /bounce401.git and /bounceok.git ask for a login,
        // then send it on to the other server, which sends it back to
        // /bounced401.git or /bouncedok.git here, the login dropped on
        // the way.
        inline for (.{ "401", "ok" }) |kind| {
            if (std.mem.startsWith(u8, target, "/bounce" ++ kind ++ ".git/")) {
                if (header(head, "authorization") == null) {
                    try w.writeAll("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return true;
                }
                try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/back" ++ kind ++ "/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
                return true;
            }
            if (std.mem.startsWith(u8, target, "/back" ++ kind ++ "/")) {
                try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/bounced" ++ kind ++ ".git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
                return true;
            }
        }
        // A→B→A to the very URL asked (#469): /round401.git and
        // /roundok.git ask for a login, send it on to the other server's
        // /there…, which sends it back here, the login dropped; then a
        // 401, or the advertisement.
        inline for (.{ "401", "ok" }, 0..) |kind, k| {
            if (std.mem.startsWith(u8, target, "/round" ++ kind ++ ".git/")) {
                if (header(head, "authorization") != null) {
                    s.round_authed[k] = true;
                    try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/there" ++ kind ++ "/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
                    return true;
                }
                if (!s.round_authed[k] or k == 0) {
                    try w.writeAll("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return true;
                }
            }
            if (std.mem.startsWith(u8, target, "/there" ++ kind ++ "/")) {
                try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/round" ++ kind ++ ".git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
                return true;
            }
        }
        // /long.git: a login sent on to the other server's /chain4/,
        // four more hops to its /repo.git: six in all (#469).
        if (std.mem.startsWith(u8, target, "/long.git/")) {
            if (header(head, "authorization") == null) {
                try w.writeAll("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return true;
            }
            try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/chain4/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
            return true;
        }
        if (std.mem.startsWith(u8, target, "/chain") and target.len > 7) {
            const k = target[6] - '0';
            if (k == 0) {
                try w.writeAll("HTTP/1.1 301 Moved\r\nLocation: /repo.git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            } else try w.print("HTTP/1.1 301 Moved\r\nLocation: /chain{d}/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{k - 1});
            return true;
        }
        if (std.mem.startsWith(u8, target, "/bounced401.git/")) {
            try w.writeAll("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return true;
        }
        if (std.mem.startsWith(u8, target, "/jump.git/")) {
            try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/private.git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{s.other});
            return true;
        }
        if (std.mem.startsWith(u8, target, "/moved.git/")) {
            try w.writeAll("HTTP/1.1 301 Moved\r\nLocation: /repo.git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return true;
        }
        if (std.mem.startsWith(u8, target, "/dumb.git/")) {
            try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc");
            return true;
        }
        if (std.mem.startsWith(u8, target, "/missing.git/")) {
            try w.writeAll("HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 22\r\nConnection: close\r\n\r\nRepository not found.\n");
            return true;
        }
        const advert = std.mem.eql(u8, method, "GET") and std.mem.endsWith(u8, target, "/info/refs?service=git-upload-pack");
        const post = std.mem.eql(u8, method, "POST") and std.mem.endsWith(u8, target, "/git-upload-pack");
        if (!advert and !post) {
            try w.writeAll("HTTP/1.1 400 Bad\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return true;
        }
        const v2 = if (header(head, "git-protocol")) |p| std.mem.eql(u8, p, "version=2") else false;
        const env = if (v2) "GIT_PROTOCOL=version=2" else "GIT_PROTOCOL=";
        const argv: []const []const u8 = if (advert)
            &.{ "env", env, "git", "upload-pack", "--stateless-rpc", "--advertise-refs", s.repo }
        else
            &.{ "env", env, "git", "upload-pack", "--stateless-rpc", s.repo };
        var child = try std.process.spawn(s.io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
        try child.stdin.?.writeStreamingAll(s.io, body);
        child.stdin.?.close(s.io);
        child.stdin = null;
        var cbuf: [4096]u8 = undefined;
        var cr = child.stdout.?.readerStreaming(s.io, &cbuf);
        const out = try cr.interface.allocRemaining(testing.allocator, .limited(64 << 20));
        defer testing.allocator.free(out);
        _ = try child.wait(s.io);
        const ctype = if (advert) "application/x-git-upload-pack-advertisement" else "application/x-git-upload-pack-result";
        try w.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ ctype, out.len });
        try w.writeAll(out);
        return true;
    }

    fn header(head: []const u8, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        _ = lines.next();
        while (lines.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(l[0..colon], name)) return std.mem.trim(u8, l[colon + 1 ..], " ");
        }
        return null;
    }
};

fn runGit(dir: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var child = std.process.spawn(testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
}

const Rig = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    server: Server = undefined,
    task: std.Io.Future(void) = undefined,

    fn init(r: *Rig) !void {
        r.tmp = testing.tmpDir(.{});
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &r.root_buf)];
        try runGit(r.root, &.{ "init", "-q" });
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
        try runGit(r.root, &.{ "add", "." });
        try runGit(r.root, &.{ "commit", "-q", "-m", "one" });
        r.server = try .start(testing.io, r.root);
        r.task = try testing.io.concurrent(Server.serve, .{&r.server});
    }

    fn deinit(r: *Rig) void {
        // A request to /stop ends the server's loop.
        var buf: [128]u8 = undefined;
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(r.server.listener.socket.address.getPort()) };
        if (address.connect(testing.io, .{ .mode = .stream })) |s| {
            var stream = s;
            var wb: [128]u8 = undefined;
            var w = stream.writer(testing.io, &wb);
            w.interface.writeAll("GET /stop HTTP/1.1\r\n\r\n") catch {};
            w.interface.flush() catch {};
            r.task.await(testing.io);
            stream.close(testing.io);
        } else |_| _ = r.task.cancel(testing.io);
        _ = &buf;
        r.server.listener.deinit(testing.io);
        r.tmp.cleanup();
    }

    fn url(r: *const Rig, buf: []u8, path: []const u8) []const u8 {
        return r.server.url(buf, path);
    }
};

fn lsRefs(remote: *Remote) ![]const u8 {
    var adv = try remote.advertise(.upload_pack);
    defer adv.deinit();
    var s = try protocol.Session.init(testing.allocator);
    defer s.deinit();
    var ar: std.Io.Reader = .fixed(adv.body);
    try s.readCaps(&ar);
    var req: std.Io.Writer.Allocating = .init(testing.allocator);
    defer req.deinit();
    try s.writeLsRefs(&req.writer, &.{"refs/heads/"});
    var ans = try remote.post(.upload_pack, req.written());
    defer ans.deinit();
    var rr: std.Io.Reader = .fixed(ans.body);
    const refs = try s.readLsRefs(&rr);
    try testing.expectEqual(@as(usize, 1), refs.len);
    return "refs/heads/main";
}

test "ls-refs and a fetch over smart HTTP, v2, stored and fsck'ed" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var ubuf: [128]u8 = undefined;
    var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/repo.git"), .{});
    defer remote.deinit();
    _ = try lsRefs(&remote);
    // A fetch of HEAD into a new repository.
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const droot = db[0..try dst.dir.realPathFile(testing.io, ".", &db)];
    try runGit(droot, &.{ "init", "-q" });
    var adv = try remote.advertise(.upload_pack);
    defer adv.deinit();
    var s = try protocol.Session.init(testing.allocator);
    defer s.deinit();
    var ar: std.Io.Reader = .fixed(adv.body);
    try s.readCaps(&ar);
    var lreq: std.Io.Writer.Allocating = .init(testing.allocator);
    defer lreq.deinit();
    try s.writeLsRefs(&lreq.writer, &.{"HEAD"});
    var lans = try remote.post(.upload_pack, lreq.written());
    defer lans.deinit();
    var lr: std.Io.Reader = .fixed(lans.body);
    const head = (try s.readLsRefs(&lr))[0].oid.?;
    var freq: std.Io.Writer.Allocating = .init(testing.allocator);
    defer freq.deinit();
    try s.writeFetch(&freq.writer, &.{head}, &.{});
    var fans = try remote.post(.upload_pack, freq.written());
    defer fans.deinit();
    var fr: std.Io.Reader = .fixed(fans.body);
    const pack = try s.readFetch(testing.allocator, &fr, null);
    defer testing.allocator.free(pack);
    var repo = (try Repo.discover(testing.allocator, testing.io, droot, .{})).?;
    defer repo.deinit();
    var x = try index_pack.index(testing.allocator, &repo, pack, .{});
    defer x.deinit(testing.allocator);
    try index_pack.store(&repo, &x);
    var hex: [40]u8 = object.hex(head);
    try runGit(droot, &.{ "update-ref", "refs/heads/main", &hex });
    try runGit(droot, &.{ "fsck", "--no-progress" });
}

test "a redirect on the advertisement moves the base for the commands" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var ubuf: [128]u8 = undefined;
    var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/moved.git/"), .{});
    defer remote.deinit();
    _ = try lsRefs(&remote);
    try testing.expect(std.mem.endsWith(u8, remote.base, "/repo.git"));
}

test "a 401 asks the helpers, a working credential stored, a refused one erased; none: AuthNeeded" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    try rig.tmp.dir.writeFile(testing.io, .{ .sub_path = "good", .data = "#!/bin/sh\necho \"$1\" >> \"$(dirname \"$0\")/log\"\n[ \"$1\" = get ] && printf 'username=u\\npassword=p w\\n'\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try rig.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad", .data = "#!/bin/sh\necho \"$1\" >> \"$(dirname \"$0\")/log\"\n[ \"$1\" = get ] && printf 'username=u\\npassword=nope\\n'\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    var ubuf: [128]u8 = undefined;
    {
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/private.git"), .{});
        defer remote.deinit();
        try testing.expectError(error.AuthNeeded, remote.advertise(.upload_pack));
    }
    {
        const helper = try std.fmt.bufPrint(&hb, "{s}/good", .{rig.root});
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/private.git"), .{ .helpers = &.{helper} });
        defer remote.deinit();
        _ = try lsRefs(&remote);
    }
    {
        const helper = try std.fmt.bufPrint(&hb, "{s}/bad", .{rig.root});
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/private.git"), .{ .helpers = &.{helper} });
        defer remote.deinit();
        try testing.expectError(error.AuthFailed, remote.advertise(.upload_pack));
    }
    const log = try rig.tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(4096));
    defer testing.allocator.free(log);
    try testing.expectEqualStrings("get\nstore\nget\nerase\n", log);
}

test "credentials never over plain http but to loopback; https down to http refused; dumb servers and errors said" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var ubuf: [128]u8 = undefined;
    {
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/dumb.git"), .{});
        defer remote.deinit();
        try testing.expectError(error.Unsupported, remote.advertise(.upload_pack));
    }
    {
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/missing.git"), .{});
        defer remote.deinit();
        try testing.expectError(error.Remote, remote.advertise(.upload_pack));
        try testing.expectEqualStrings("HTTP 404: Repository not found.", remote.why());
    }
    try testing.expectError(error.InvalidUrl, Remote.open(testing.allocator, testing.io, "ftp://x.org/r.git", .{}));
    try testing.expectError(error.InvalidUrl, Remote.open(testing.allocator, testing.io, "ext::sh -c evil", .{}));
    // The rules alone.
    try testing.expect(!sendsCredentials(false, false, false));
    try testing.expect(sendsCredentials(false, true, false));
    try testing.expect(sendsCredentials(true, false, false));
    try testing.expect(!redirectAllowed(true, "http://x.org/r.git/info/refs?service=git-upload-pack"));
    try testing.expect(redirectAllowed(false, "https://x.org/r.git/info/refs?service=git-upload-pack"));
    // The URL's user kept as the helpers' hint, its password dropped.
    var remote = try Remote.open(testing.allocator, testing.io, "https://me:secret@example.org/r.git/", .{});
    defer remote.deinit();
    try testing.expectEqualStrings("https://example.org/r.git", remote.base);
    try testing.expectEqualStrings("me", remote.user.?);
}

test "a credential goes only to the origin it was given for: none after a redirect to another" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var far: Rig = .{ .tmp = undefined };
    try far.init();
    defer far.deinit();
    rig.server.other = far.server.listener.socket.address.getPort();
    try rig.tmp.dir.writeFile(testing.io, .{ .sub_path = "good", .data = "#!/bin/sh\n[ \"$1\" = get ] && printf 'username=u\\npassword=p w\\n'\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const helper = try std.fmt.bufPrint(&hb, "{s}/good", .{rig.root});
    var ubuf: [128]u8 = undefined;
    var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/hop.git"), .{ .helpers = &.{helper} });
    defer remote.deinit();
    _ = try lsRefs(&remote);
    try testing.expect(std.mem.indexOf(u8, remote.base, "127.0.0.1") != null);
    try testing.expect(far.server.requests >= 2);
    try testing.expectEqual(@as(usize, 0), far.server.saw_auth);
    try testing.expect(sameOrigin("https://a.org/x", "HTTPS://A.org:443/y")); // the default port written
    try testing.expect(sameOrigin("http://a.org:80/x", "http://a.org:80/z"));
    try testing.expect(!sameOrigin("http://a.org/x", "https://a.org/x"));
    try testing.expect(!sameOrigin("http://a.org/x", "http://b.org/x"));
    try testing.expect(!sameOrigin("http://a.org:8080/x", "http://a.org/x"));
}

test "a 401 from where a redirect went isn't the first server's: no helper asked for it, none told to erase (#469)" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var far: Rig = .{ .tmp = undefined };
    try far.init();
    defer far.deinit();
    rig.server.other = far.server.listener.socket.address.getPort();
    try rig.tmp.dir.writeFile(testing.io, .{ .sub_path = "good", .data = "#!/bin/sh\necho \"$1\" >> \"$(dirname \"$0\")/log\"\n[ \"$1\" = get ] && printf 'username=u\\npassword=p w\\n'\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const helper = try std.fmt.bufPrint(&hb, "{s}/good", .{rig.root});
    var ubuf: [128]u8 = undefined;
    var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/jump.git"), .{ .helpers = &.{helper} });
    defer remote.deinit();
    try testing.expectError(error.AuthNeeded, remote.advertise(.upload_pack));
    try testing.expect(std.mem.indexOf(u8, remote.why(), "redirected") != null);
    const log = rig.tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(4096)) catch |e| switch (e) {
        error.FileNotFound => try testing.allocator.dupe(u8, ""),
        else => return e,
    };
    defer testing.allocator.free(log);
    try testing.expectEqualStrings("", log);
    try testing.expectEqual(@as(usize, 0), far.server.saw_auth);
}

test "a login dropped on a redirect there and back isn't erased by the 401 that follows, nor stored by a 200 (#469)" {
    if (@import("builtin").os.tag != .linux or @import("builtin").single_threaded) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var far: Rig = .{ .tmp = undefined };
    try far.init();
    defer far.deinit();
    rig.server.other = far.server.listener.socket.address.getPort();
    far.server.other = rig.server.listener.socket.address.getPort();
    try rig.tmp.dir.writeFile(testing.io, .{ .sub_path = "good", .data = "#!/bin/sh\necho \"$1\" >> \"$(dirname \"$0\")/log\"\n[ \"$1\" = get ] && printf 'username=u\\npassword=p w\\n'\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const helper = try std.fmt.bufPrint(&hb, "{s}/good", .{rig.root});
    for ([_][]const u8{ "/bounce401.git", "/bounceok.git", "/round401.git", "/roundok.git" }) |path| {
        rig.tmp.dir.deleteFile(testing.io, "log") catch {};
        var ubuf: [128]u8 = undefined;
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, path), .{ .helpers = &.{helper} });
        defer remote.deinit();
        if (remote.advertise(.upload_pack)) |a| {
            var x = a;
            x.deinit();
        } else |e| try testing.expect(e != error.AuthFailed);
        const log = try rig.tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(4096));
        defer testing.allocator.free(log);
        try testing.expectEqualStrings("get\n", log);
    }
    // The same Remote asked again, its login set: the 401 after A→B→A
    // still erases nothing.
    {
        rig.tmp.dir.deleteFile(testing.io, "log") catch {};
        var ubuf: [128]u8 = undefined;
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/round401.git"), .{ .helpers = &.{helper} });
        defer remote.deinit();
        for (0..2) |_| if (remote.advertise(.upload_pack)) |a| {
            var x = a;
            x.deinit();
        } else |e| try testing.expect(e != error.AuthFailed);
        const log = try rig.tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(4096));
        defer testing.allocator.free(log);
        try testing.expectEqualStrings("get\n", log);
    }
    // Five redirects in all, whoever follows them: the sixth fails.
    {
        var ubuf: [128]u8 = undefined;
        var remote = try Remote.open(testing.allocator, testing.io, rig.url(&ubuf, "/long.git"), .{ .helpers = &.{helper} });
        defer remote.deinit();
        if (remote.advertise(.upload_pack)) |a| {
            var x = a;
            x.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "loopback is an address, not a prefix; plain-http credentials only to loopback and never through a proxy" {
    for ([_][]const u8{ "127.0.0.1", "127.8.9.10", "localhost", "LocalHost", "::1", "[::1]" }) |h| try testing.expect(isLoopback(h));
    for ([_][]const u8{ "127.evil.com", "127.0.0.1.evil.com", "localhost.evil.com", "128.0.0.1", "::2", "evil.com" }) |h| try testing.expect(!isLoopback(h));
    try testing.expect(sendsCredentials(true, false, true));
    try testing.expect(sendsCredentials(false, true, false));
    try testing.expect(!sendsCredentials(false, true, true));
    try testing.expect(!sendsCredentials(false, false, false));
}

test "a redirect's Location: absolute or from the origin; others refused" {
    const a = testing.allocator;
    const x = try resolveLocation(a, "https://h.org:8443/r.git/info/refs?service=git-upload-pack", "/new.git/info/refs?service=git-upload-pack");
    defer a.free(x);
    try testing.expectEqualStrings("https://h.org:8443/new.git/info/refs?service=git-upload-pack", x);
    const y = try resolveLocation(a, "https://h.org/r.git", "HTTPS://o.org/r.git");
    defer a.free(y);
    try testing.expectEqualStrings("HTTPS://o.org/r.git", y);
    for ([_][]const u8{ "", "//evil.org/x", "/a b", "/a\nb", "ftp://h/x", "javascript:x" }) |loc|
        try testing.expectError(error.Malformed, resolveLocation(a, "https://h.org/r.git", loc));
    // Relative (#556 review): from the answering URL's folder.
    for ([_][3][]const u8{
        .{ "https://h.org/v1/s.json?x=1", "next.json", "https://h.org/v1/next.json" },
        .{ "https://h.org/r.git", "r2.git", "https://h.org/r2.git" },
        .{ "https://h.org", "a.json", "https://h.org/a.json" },
        .{ "https://h.org/a/", "b?c=d:e", "https://h.org/a/b?c=d:e" },
    }) |c| {
        const z = try resolveLocation(a, c[0], c[1]);
        defer a.free(z);
        try testing.expectEqualStrings(c[2], z);
    }
}
