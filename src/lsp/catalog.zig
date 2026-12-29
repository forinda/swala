// SPDX-License-Identifier: MIT

//! Server downloads asked of a catalog (#263, #611) rather than pinned in a
//! plugin's manifest (#99). The plugin describes its catalog as data
//! (`Catalog`): a program to `ask` whose answer picks the build (ZLS's:
//! `zig version`), the question's `url` template, where in the catalog's
//! JSON answer the build's URL, SHA-256 and size are (JSON pointers,
//! RFC 6901: https://www.rfc-editor.org/rfc/rfc6901), and the minisign
//! key its builds are signed with (`lsp/minisign.zig`). swala keeps only
//! the steps: ask, fill the templates, read the answer defensively (every
//! field checked), check the build's signature under the plugin's key.
//!
//! Templates take `${os}` and `${arch}` (`download.system`'s halves),
//! `url` also `${answer}` (`ask`'s output, trimmed, checked by
//! `validAnswer` and percent-encoded), `signature_url` `${url}` (the
//! build's, checked) and `${version}` (percent-encoded). A template's host
//! is written out: no variable picks it.
// ponytail: one `ask` and one question, no mirrors; answers aren't
// cached (a day's cache waits for #263's follow-up); `${os}`/`${arch}`
// only, no `${libc}`, until a catalog has musl builds; pointers without
// `-` or the URI fragment form.

const std = @import("std");
const download = @import("download.zig");
const Download = download.Download;
const minisign = @import("minisign.zig");

/// Where the build's fields are in the catalog's answer: JSON pointer
/// templates (`${os}`, `${arch}`).
pub const Fields = struct {
    url: []const u8,
    sha256: []const u8,
    size: []const u8,
    /// The build's version, its install folder's name; "" none.
    version: []const u8 = "",
    /// A string here: the catalog's "no build", in its words; "" none.
    message: []const u8 = "",
};

/// A catalog, as a plugin describes it.
pub const Catalog = struct {
    /// A program's name (found on the folder's `PATH`) and its arguments;
    /// its output is `${answer}`. Empty: nothing asked.
    ask: []const []const u8 = &.{},
    /// The question: an `https://` template.
    url: []const u8,
    build: Fields,
    /// The key its builds are signed with.
    key: minisign.PublicKey,
    /// The build's signature: a template, `${url}` the build's.
    signature_url: []const u8 = "${url}.minisig",
};

/// `ask`'s output, trimmed, at most.
pub const max_answer = 64;
/// A template or pointer, at most.
pub const max_template = 2048;
/// `ask` runs at most this long; a var so tests can shorten it.
pub var ask_ms: u32 = 5000;

/// An answer swala asks with: 1 to 64 of `A-Z a-z 0-9 . _ + -`.
pub fn validAnswer(s: []const u8) bool {
    if (s.len == 0 or s.len > max_answer) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '+' and c != '-') return false;
    return true;
}

/// A template's values; null: not taken there (`UnknownVar`).
pub const Vars = struct {
    answer: ?[]const u8 = null,
    os: ?[]const u8 = null,
    arch: ?[]const u8 = null,
    url: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

pub const FillError = error{ NoSpaceLeft, UnknownVar };

/// `template` with its `${name}`s filled from `vars` into `buf`.
pub fn fill(buf: []u8, template: []const u8, vars: Vars) FillError![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    while (i < template.len) {
        if (std.mem.startsWith(u8, template[i..], "${")) {
            const end = std.mem.indexOfScalarPos(u8, template, i, '}') orelse return error.UnknownVar;
            const name = template[i + 2 .. end];
            const Raw = struct { []const u8, ?[]const u8, bool };
            const all = [_]Raw{ .{ "answer", vars.answer, true }, .{ "os", vars.os, false }, .{ "arch", vars.arch, false }, .{ "url", vars.url, false }, .{ "version", vars.version, true } };
            const it = for (all) |x| {
                if (std.mem.eql(u8, x[0], name)) break x;
            } else return error.UnknownVar;
            const value = it[1] orelse return error.UnknownVar;
            if (it[2]) {
                for (value) |c| (if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') w.writeByte(c) else w.print("%{X:0>2}", .{c})) catch return error.NoSpaceLeft;
            } else w.writeAll(value) catch return error.NoSpaceLeft;
            i = end + 1;
        } else {
            w.writeByte(template[i]) catch return error.NoSpaceLeft;
            i += 1;
        }
    }
    return w.buffered();
}

/// `system` (`linux-x86_64`) as `${os}` and `${arch}`.
fn split(system: []const u8) Vars {
    const dash = std.mem.indexOfScalar(u8, system, '-') orelse return .{ .os = system, .arch = "" };
    return .{ .os = system[0..dash], .arch = system[dash + 1 ..] };
}

/// The question for `answer` (`ask`'s output, trimmed) on `system`.
pub fn question(buf: []u8, c: *const Catalog, answer_: []const u8, system: []const u8) error{ NoSpaceLeft, BadAnswer }![]const u8 {
    var vars = split(system);
    if (c.ask.len > 0) {
        if (!validAnswer(answer_)) return error.BadAnswer;
        vars.answer = answer_;
    }
    return fill(buf, c.url, vars) catch |e| switch (e) {
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.UnknownVar => error.BadAnswer,
    };
}

/// Why a catalog `c` can't be used, in words; null when it can. What the
/// manifest reader checks.
pub fn refusal(c: *const Catalog) ?[]const u8 {
    var buf: [max_template]u8 = undefined;
    const sample: Vars = .{ .os = "linux", .arch = "x86_64" };
    for (c.ask) |a| if (a.len == 0 or a.len > 256 or !printable(a)) return "ask isn't a list of program and arguments";
    if (c.ask.len > 8) return "ask isn't a list of program and arguments";
    if (c.ask.len > 0 and std.mem.indexOfScalar(u8, c.ask[0], '/') != null) return "ask's program isn't a name found on PATH";
    if (!hostWritten(c.url)) return "url isn't an https:// URL with its host written out";
    var with_answer = sample;
    if (c.ask.len > 0) with_answer.answer = "0";
    _ = fill(&buf, c.url, with_answer) catch return "url takes a variable it can't (${answer} needs ask; ${os}, ${arch})";
    if (!std.mem.startsWith(u8, c.signature_url, "${url}") and !hostWritten(c.signature_url)) return "signature_url isn't ${url}… or an https:// URL with its host written out";
    // `${url}` goes in as it is: only at the start (#611 review).
    if (std.mem.indexOfPos(u8, c.signature_url, 1, "${url}") != null) return "signature_url takes ${url} only at its start";
    var sig = sample;
    sig.url = "https://x/y";
    sig.version = "0";
    _ = fill(&buf, c.signature_url, sig) catch return "signature_url takes a variable it can't (${url}, ${version}, ${os}, ${arch})";
    const ptrs = [_]struct { []const u8, []const u8, bool }{ .{ "build.url", c.build.url, true }, .{ "build.sha256", c.build.sha256, true }, .{ "build.size", c.build.size, true }, .{ "build.version", c.build.version, false }, .{ "build.message", c.build.message, false } };
    for (ptrs) |p| {
        if (p[1].len == 0 and !p[2]) continue;
        const filled = fill(&buf, p[1], sample) catch return "a build pointer takes a variable it can't (${os}, ${arch})";
        if (!validPointer(filled)) {
            return if (p[2]) "build.url, sha256 and size aren't JSON pointers (/a/b)" else "build.version and message aren't JSON pointers (/a/b)";
        }
    }
    return null;
}

fn printable(s: []const u8) bool {
    for (s) |ch| if (ch < ' ' or ch == 0x7f) return false;
    return true;
}

/// `https://`, one printable line, no variable before its path.
fn hostWritten(t: []const u8) bool {
    if (!std.mem.startsWith(u8, t, "https://") or t.len > max_template or !printable(t)) return false;
    const rest = t["https://".len..];
    const host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
    return host.len > 0 and std.mem.indexOf(u8, host, "${") == null and std.mem.indexOfScalar(u8, host, ' ') == null;
}

fn validPointer(p: []const u8) bool {
    if (p.len == 0 or p.len > 256 or p[0] != '/') return false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, p, i, '~')) |t| : (i = t + 1) {
        if (t + 1 >= p.len or (p[t + 1] != '0' and p[t + 1] != '1')) return false;
    }
    return true;
}

/// What `p` (RFC 6901, without `-`) points to in `root`; null for
/// nothing there or a pointer that isn't one.
pub fn pointer(root: std.json.Value, p: []const u8) ?std.json.Value {
    if (!validPointer(p)) return null;
    var at = root;
    var it = std.mem.splitScalar(u8, p[1..], '/');
    var key_buf: [256]u8 = undefined;
    while (it.next()) |raw| {
        // ~1 is /, ~0 is ~, in that order.
        var n: usize = 0;
        var k: usize = 0;
        while (k < raw.len) : (k += 1) {
            if (raw[k] == '~') {
                key_buf[n] = if (raw[k + 1] == '1') '/' else '~';
                k += 1;
            } else key_buf[n] = raw[k];
            n += 1;
        }
        const key = key_buf[0..n];
        switch (at) {
            .object => |o| at = o.get(key) orelse return null,
            .array => |arr| {
                if (key.len == 0 or (key.len > 1 and key[0] == '0')) return null;
                for (key) |ch| if (!std.ascii.isDigit(ch)) return null;
                const idx = std.fmt.parseInt(usize, key, 10) catch return null;
                if (idx >= arr.items.len) return null;
                at = arr.items[idx];
            },
            else => return null,
        }
    }
    return at;
}

/// What a catalog answered.
pub const Answer = union(enum) {
    /// The build for this system: `download.url` is it, `signature` its
    /// signature's URL, `file` the name its signature must name.
    found: struct { download: Download, signature: []const u8, file: []const u8 },
    /// No build: why, in the catalog's words or swala's (one line).
    none: []const u8,
    /// An answer that doesn't read: why, in words.
    bad: []const u8,
};

/// The catalog's answer `body` for `system` (`download.system`'s name):
/// the build `base` (the server's placeholder download, its `catalog`
/// set) is asked for; strings in `a`.
pub fn answer(a: std.mem.Allocator, base: Download, body: []const u8, system: []const u8) error{OutOfMemory}!Answer {
    const c = &(base.catalog orelse return .{ .bad = "it has no catalog" });
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .max_value_len = 4096 }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .bad = "it isn't JSON" },
    };
    if (v != .object) return .{ .bad = "it isn't a JSON object" };
    const vars = split(system);
    var pbuf: [max_template]u8 = undefined;
    const at = struct {
        fn f(root: std.json.Value, buf: []u8, t: []const u8, x: Vars) ?std.json.Value {
            if (t.len == 0) return null;
            return pointer(root, fill(buf, t, x) catch return null);
        }
    }.f;
    if (at(v, &pbuf, c.build.message, vars)) |m| if (m == .string) return .{ .none = try @import("../decorations.zig").clean(a, m.string, 160) };
    var version: []const u8 = "";
    if (c.build.version.len > 0) {
        const got = at(v, &pbuf, c.build.version, vars) orelse return .{ .bad = "it has no version" };
        if (got != .string or !@import("installs.zig").validVersion(got.string)) return .{ .bad = "its version isn't one (A-Z, 0-9, ., _, +, -)" };
        version = got.string;
    }
    const program = std.fs.path.basename(if (base.program.len > 0) base.program else "the server");
    const url_v = at(v, &pbuf, c.build.url, vars) orelse return .{ .none = try std.fmt.allocPrint(a, "{s}{s}{s} has no build for {s}", .{ program, if (version.len > 0) " " else "", version, system }) };
    if (url_v != .string) return .{ .bad = "its url isn't https://" };
    const url = url_v.string;
    if (!std.mem.startsWith(u8, url, "https://") or url.len > max_template or url.len <= "https://".len) return .{ .bad = "its url isn't https://" };
    for (url) |ch| if (ch <= ' ' or ch >= 0x7f) return .{ .bad = "its url isn't one printable line" };
    var sha: [32]u8 = undefined;
    const hex = at(v, &pbuf, c.build.sha256, vars) orelse return .{ .bad = "its sha256 isn't 64 hex digits" };
    if (hex != .string or hex.string.len != 64 or (std.fmt.hexToBytes(&sha, hex.string) catch null) == null) return .{ .bad = "its sha256 isn't 64 hex digits" };
    const size: u64 = switch (at(v, &pbuf, c.build.size, vars) orelse return .{ .bad = "its size isn't a number of bytes" }) {
        .string => |s| std.fmt.parseInt(u64, s, 10) catch return .{ .bad = "its size isn't a number of bytes" },
        .integer => |i| std.math.cast(u64, i) orelse return .{ .bad = "its size isn't a number of bytes" },
        else => return .{ .bad = "its size isn't a number of bytes" },
    };
    if (size == 0 or size > download.max_size) return .{ .bad = "its size isn't from 1 byte to 512 MiB" };
    var sbuf: [max_template]u8 = undefined;
    var sv = vars;
    sv.url = url;
    sv.version = version;
    const sig = fill(&sbuf, c.signature_url, sv) catch return .{ .bad = "its signature's URL is too long" };
    if (!std.mem.startsWith(u8, sig, "https://") or !printable(sig)) return .{ .bad = "its signature's URL isn't https://" };
    const file = try signedName(a, url);
    var d = base;
    d.url = url;
    d.sha256 = sha;
    d.size = size;
    d.version = version;
    return .{ .found = .{ .download = d, .signature = try a.dupe(u8, sig), .file = file } };
}

/// The file name a signature for `url` names: its path's last segment,
/// the query and fragment left out, percent-decoded (minisign's trusted
/// comment says `file:<name>`).
pub fn signedName(a: std.mem.Allocator, url: []const u8) error{OutOfMemory}![]const u8 {
    const path = url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len];
    const last = path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse 0) + 1 ..];
    if (std.mem.indexOfScalar(u8, last, '%') == null) return last;
    return std.Uri.percentDecodeInPlace(try a.dupe(u8, last));
}

/// `c` with its own copies of its strings, for `free`.
pub fn copy(gpa: std.mem.Allocator, c: Catalog) error{OutOfMemory}!Catalog {
    var out = c;
    const ask = try gpa.alloc([]const u8, c.ask.len);
    var n: usize = 0;
    errdefer {
        for (ask[0..n]) |s| gpa.free(s);
        gpa.free(ask);
    }
    for (c.ask, ask) |s, *o| {
        o.* = try gpa.dupe(u8, s);
        n += 1;
    }
    out.ask = ask;
    const strs = [_]*[]const u8{ &out.url, &out.signature_url, &out.build.url, &out.build.sha256, &out.build.size, &out.build.version, &out.build.message };
    var m: usize = 0;
    errdefer for (strs[0..m]) |p| gpa.free(p.*);
    for (strs) |p| {
        p.* = try gpa.dupe(u8, p.*);
        m += 1;
    }
    return out;
}

/// Frees what `copy` made.
pub fn free(gpa: std.mem.Allocator, c: Catalog) void {
    for (c.ask) |s| gpa.free(s);
    gpa.free(c.ask);
    for ([_][]const u8{ c.url, c.signature_url, c.build.url, c.build.sha256, c.build.size, c.build.version, c.build.message }) |s| gpa.free(s);
}

// --- tests

const testing = std.testing;

/// The zig plugin's catalog (swala-plugins: `plugins/zig/plugin.json`), for tests.
pub fn zigForTest(key: minisign.PublicKey) Catalog {
    return .{
        .ask = &.{ "zig", "version" },
        .url = "https://releases.zigtools.org/v1/zls/select-version?zig_version=${answer}&compatibility=only-runtime",
        .build = .{ .url = "/${arch}-${os}/tarball", .sha256 = "/${arch}-${os}/shasum", .size = "/${arch}-${os}/size", .version = "/version", .message = "/message" },
        .key = key,
    };
}

const zig_body =
    \\{"version":"0.15.1","date":"2025-12-05","aarch64-linux":{"tarball":"https://builds.zigtools.org/zls-aarch64-linux-0.15.1.tar.xz","shasum":"a2daa860a0e0cd1410491ff9703c6aaca96defd833b88af6a9811d6ff04fc13b","size":"3563348"},
    \\"x86_64-linux":{"tarball":"https://builds.zigtools.org/zls-x86_64-linux-0.15.1.tar.xz","shasum":"3bb38f522cb23213e8c075ac6b170273fe49b4274b8c12b034cc496407400067","size":"3587120"}}
;

test "catalog (#611): JSON pointers as RFC 6901 has them, without -" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"foo\":[\"a\",\"b\"],\"a/b\":1,\"m~n\":2,\"\":3,\"s\":\"x\"}", .{});
    try testing.expectEqualStrings("b", pointer(v, "/foo/1").?.string);
    try testing.expectEqual(1, pointer(v, "/a~1b").?.integer);
    try testing.expectEqual(2, pointer(v, "/m~0n").?.integer);
    try testing.expectEqual(3, pointer(v, "/").?.integer);
    for ([_][]const u8{ "", "foo", "/~2", "/foo/01", "/foo/-", "/foo/2", "/s/0", "/~", "/nope" }) |p| try testing.expectEqual(null, pointer(v, p));
}

test "catalog (#611): the question filled, the answer checked and percent-encoded; variables a template can't take refused" {
    const c = zigForTest(undefined);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("https://releases.zigtools.org/v1/zls/select-version?zig_version=0.15.1&compatibility=only-runtime", try question(&buf, &c, "0.15.1", "linux-x86_64"));
    try testing.expectEqualStrings("https://releases.zigtools.org/v1/zls/select-version?zig_version=0.16.0-dev.1%2Babc&compatibility=only-runtime", try question(&buf, &c, "0.16.0-dev.1+abc", "linux-x86_64"));
    for ([_][]const u8{ "0.15.1&x=y", "", "a\nb", "00000000000000000000000000000000000000000000000000000000000000000" }) |bad| try testing.expectError(error.BadAnswer, question(&buf, &c, bad, "linux-x86_64"));
    try testing.expectError(error.NoSpaceLeft, question(buf[0..10], &c, "0.15.1", "linux-x86_64"));
    try testing.expectError(error.UnknownVar, fill(&buf, "a${nope}", .{}));
    try testing.expectError(error.UnknownVar, fill(&buf, "a${answer}", .{ .os = "linux" }));
    try testing.expectEqualStrings("x86_64-linux", try fill(&buf, "${arch}-${os}", split("linux-x86_64")));
}

test "catalog (#611): the zig plugin's catalog against a release-worker answer; its version the install folder's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Download = .{ .url = "", .sha256 = @splat(0), .size = 0, .format = .tar_xz, .program = "zls", .catalog = zigForTest(undefined) };
    const got = (try answer(a, base, zig_body, "linux-x86_64")).found;
    try testing.expectEqualStrings("0.15.1", got.download.version);
    try testing.expectEqualStrings("https://builds.zigtools.org/zls-x86_64-linux-0.15.1.tar.xz", got.download.url);
    try testing.expectEqualStrings("https://builds.zigtools.org/zls-x86_64-linux-0.15.1.tar.xz.minisig", got.signature);
    try testing.expectEqualStrings("zls-x86_64-linux-0.15.1.tar.xz", got.file);
    try testing.expectEqual(3587120, got.download.size);
    try testing.expectEqual(.tar_xz, got.download.format);
    try testing.expectEqual(0x3b, got.download.sha256[0]);
    try testing.expect(got.download.catalog != null);
    var vb: [@import("installs.zig").max_name]u8 = undefined;
    try testing.expectEqualStrings("0.15.1-3bb38f522cb2", @import("installs.zig").versionName(&vb, got.download));
    try testing.expectEqualStrings("zls 0.15.1 has no build for linux-riscv64", (try answer(a, base, zig_body, "linux-riscv64")).none);
    const said = (try answer(a, base, "{\"code\":1,\"message\":\"ZLS has no builds\\u202e for\\n Zig 0.99\"}", "linux-x86_64")).none;
    try testing.expect(std.mem.indexOf(u8, said, "\u{202e}") == null and std.mem.indexOfScalar(u8, said, '\n') == null);
    try testing.expect(std.mem.endsWith(u8, said, "Zig 0.99"));
}

test "catalog (#606 review): the signed file's name from the URL's path, not its query or fragment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("tool.tar.xz", try signedName(a, "https://cdn.example/tool.tar.xz?token=a/b"));
    try testing.expectEqualStrings("tool.tar.xz", try signedName(a, "https://cdn.example/d/tool.tar.xz#x/y"));
    try testing.expectEqualStrings("my tool.zip", try signedName(a, "https://cdn.example/my%20tool.zip"));
    try testing.expectEqualStrings("zls.tar.xz", try signedName(a, "https://cdn.example/zls.tar.xz"));
}

test "catalog (#611): answers that don't read refused in words; every prefix of one read safely" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Download = .{ .url = "", .sha256 = @splat(0), .size = 0, .format = .tar_xz, .program = "zls", .catalog = zigForTest(undefined) };
    const sha = "3bb38f522cb23213e8c075ac6b170273fe49b4274b8c12b034cc496407400067";
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "", "it isn't JSON" },
        .{ "[]", "it isn't a JSON object" },
        .{ "{}", "it has no version" },
        .{ "{\"version\":\"../x\"}", "its version isn't one (A-Z, 0-9, ., _, +, -)" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"http://x/z\",\"shasum\":\"" ++ sha ++ "\",\"size\":\"1\"}}", "its url isn't https://" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"https://x/a b\",\"shasum\":\"" ++ sha ++ "\",\"size\":\"1\"}}", "its url isn't one printable line" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"https://x/z\",\"shasum\":\"00\",\"size\":\"1\"}}", "its sha256 isn't 64 hex digits" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"https://x/z\",\"shasum\":\"" ++ sha ++ "\",\"size\":\"0\"}}", "its size isn't from 1 byte to 512 MiB" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"https://x/z\",\"shasum\":\"" ++ sha ++ "\",\"size\":\"99999999999\"}}", "its size isn't from 1 byte to 512 MiB" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"https://x/z\",\"shasum\":\"" ++ sha ++ "\",\"size\":-1}}", "its size isn't a number of bytes" },
        .{ "{\"version\":\"1\",\"x86_64-linux\":{\"tarball\":\"https://x/z\",\"shasum\":\"" ++ sha ++ "\",\"size\":true}}", "its size isn't a number of bytes" },
    }) |x| try testing.expectEqualStrings(x[1], (try answer(a, base, x[0], "linux-x86_64")).bad);
    for (0..zig_body.len) |n| _ = try answer(a, base, zig_body[0..n], "linux-x86_64");
}

test "catalog (#611): a catalog described wrong refused in words" {
    const ok = zigForTest(undefined);
    try testing.expectEqual(null, refusal(&ok));
    const Case = struct { Catalog, []const u8 };
    var c = ok;
    const cases = [_]Case{
        .{ blk: {
            c = ok;
            c.url = "http://x/${answer}";
            break :blk c;
        }, "url isn't an https:// URL with its host written out" },
        .{ blk: {
            c = ok;
            c.url = "https://${answer}.x/";
            break :blk c;
        }, "url isn't an https:// URL with its host written out" },
        .{ blk: {
            c = ok;
            c.url = "https://x/${nope}";
            break :blk c;
        }, "url takes a variable it can't (${answer} needs ask; ${os}, ${arch})" },
        .{ blk: {
            c = ok;
            c.ask = &.{};
            break :blk c;
        }, "url takes a variable it can't (${answer} needs ask; ${os}, ${arch})" },
        .{ blk: {
            c = ok;
            c.ask = &.{ "/usr/bin/zig", "version" };
            break :blk c;
        }, "ask's program isn't a name found on PATH" },
        .{ blk: {
            c = ok;
            c.build.sha256 = "shasum";
            break :blk c;
        }, "build.url, sha256 and size aren't JSON pointers (/a/b)" },
        .{ blk: {
            c = ok;
            c.signature_url = "https://${os}/x";
            break :blk c;
        }, "signature_url isn't ${url}… or an https:// URL with its host written out" },
        .{ blk: {
            c = ok;
            c.signature_url = "${url}${answer}";
            break :blk c;
        }, "signature_url takes a variable it can't (${url}, ${version}, ${os}, ${arch})" },
        .{ blk: {
            c = ok;
            c.signature_url = "https://s.example/get?u=${url}";
            break :blk c;
        }, "signature_url takes ${url} only at its start" },
    };
    for (cases) |x| try testing.expectEqualStrings(x[1], refusal(&x[0]).?);
}

test "catalog (#611): copied whole; out of memory at any point leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const c = try copy(gpa, zigForTest(undefined));
            defer free(gpa, c);
            try testing.expectEqualStrings("version", c.ask[1]);
            try testing.expectEqualStrings("/version", c.build.version);
        }
    }.run, .{});
}
