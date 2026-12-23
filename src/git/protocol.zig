// SPDX-License-Identifier: MIT

//! git's wire protocol, version 2, the client's side (#448,
//! https://git-scm.com/docs/protocol-v2): the server's capabilities,
//! `ls-refs` and `fetch`, over any reader and writer. HTTPS and SSH
//! (#449, #450) only carry the bytes.
//!
//! A `Session` reads the capability advertisement once. Each command is
//! a request written whole, then its response read whole, so a stateless
//! transport (HTTP: a POST each) and a stateful one (SSH: one stream)
//! drive it the same way.
//!
//! Fetching negotiates in one round: the wants, the haves (`localHaves`:
//! the local and remote branches' commits, newest first, at most
//! `max_haves`), then `done`, after which the server sends the pack
//! straight away, multiplexed on side-band 1 with progress on 2 and an
//! error on 3.
// ponytail: one round of haves, not git's rounds of acks: a repository
// whose common commits lie past `max_haves` gets more than it needs.
// Rounds come when that's measured to matter.
//
//! Everything the server sends is untrusted: lines through `pkt.read`
//! (bounded), refs at most `max_refs`, the pack at most `max_pack` bytes,
//! a server's error message kept to `max_why` bytes of printable text.
//! A server that speaks only v0 or v1 is `Unsupported` with that said.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const pkt = @import("pkt.zig");
const refs = @import("refs.zig");

const Oid = object.Oid;

pub const max_refs = 100_000;
pub const max_haves = 256;
pub const max_why = 200;
/// The longest ref name taken (git's paths are at most 4096).
pub const max_ref_name = 4096;
/// What all refs' names and targets come to, at most.
pub const max_refs_bytes = 64 << 20;

pub const Error = error{
    OutOfMemory,
    /// The server said something that isn't the protocol.
    Malformed,
    /// A v0 or v1 server, or one whose objects aren't SHA-1.
    Unsupported,
    /// The server refused, or failed: `Session.why` says how.
    Remote,
    /// More refs or a bigger pack than allowed.
    TooLarge,
    ReadFailed,
    WriteFailed,
    EndOfStream,
};

/// A ref as `ls-refs` tells it.
pub const Ref = struct {
    /// Null for an unborn `HEAD`.
    oid: ?Oid,
    name: []const u8,
    /// Where a symbolic ref points ("refs/heads/main").
    symref: ?[]const u8 = null,
    /// What an annotated tag points at.
    peeled: ?Oid = null,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    buf: []u8,
    /// The capability lines after `version 2`, e.g. "fetch=shallow".
    caps: []const []const u8 = &.{},
    why_buf: [max_why]u8 = undefined,
    why_len: usize = 0,
    /// The largest pack taken.
    max_pack: usize = 2 << 30,
    /// `fetch` asks for `include-tag`: annotated tags pointing at what's
    /// sent come with it (#463).
    include_tag: bool = false,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Session {
        return .{ .gpa = gpa, .arena = .init(gpa), .buf = try gpa.alloc(u8, pkt.max_data) };
    }

    pub fn deinit(s: *Session) void {
        s.gpa.free(s.buf);
        s.arena.deinit();
    }

    /// What the server said when it refused or failed.
    pub fn why(s: *const Session) []const u8 {
        return s.why_buf[0..s.why_len];
    }

    /// A capability's value ("" for one without), null when not offered.
    pub fn cap(s: *const Session, name: []const u8) ?[]const u8 {
        for (s.caps) |c| {
            if (std.mem.eql(u8, c, name)) return "";
            if (c.len > name.len and std.mem.startsWith(u8, c, name) and c[name.len] == '=') return c[name.len + 1 ..];
        }
        return null;
    }

    /// The advertisement: `version 2`, capabilities, a flush.
    pub fn readCaps(s: *Session, r: *std.Io.Reader) Error!void {
        const a = s.arena.allocator();
        const first = try s.next(r);
        const said = switch (first) {
            .data => |d| pkt.text(d),
            else => return error.Malformed,
        };
        if (!std.mem.eql(u8, said, "version 2")) {
            s.say("the server speaks only protocol version 0 or 1; swala needs version 2 (git 2.18 or later on the server)", .{});
            return error.Unsupported;
        }
        var caps: std.ArrayList([]const u8) = .empty;
        while (true) switch (try s.next(r)) {
            .flush => break,
            .data => |d| {
                if (caps.items.len >= 256) return error.TooLarge;
                try caps.append(a, try a.dupe(u8, pkt.text(d)));
            },
            else => return error.Malformed,
        };
        s.caps = caps.items;
        if (s.cap("object-format")) |f| if (!std.mem.eql(u8, f, "sha1")) {
            s.say("the repository's objects are {f}; swala reads SHA-1 only", .{printable(f)});
            return error.Unsupported;
        };
    }

    /// An `ls-refs` request for refs under `prefixes` (all when empty).
    pub fn writeLsRefs(s: *Session, w: *std.Io.Writer, prefixes: []const []const u8) Error!void {
        try s.command(w, "ls-refs");
        try line(w, "peel", .{});
        try line(w, "symrefs", .{});
        if (s.cap("ls-refs")) |v| if (hasWord(v, "unborn")) try line(w, "unborn", .{});
        for (prefixes) |p| try line(w, "ref-prefix {s}", .{p});
        try pkt.flush(w);
    }

    /// The refs `ls-refs` answered, in the session's arena.
    pub fn readLsRefs(s: *Session, r: *std.Io.Reader) Error![]Ref {
        const a = s.arena.allocator();
        var out: std.ArrayList(Ref) = .empty;
        var bytes: usize = 0;
        while (true) switch (try s.next(r)) {
            .flush => break,
            .data => |d| {
                if (out.items.len >= max_refs) return error.TooLarge;
                bytes += d.len;
                if (bytes > max_refs_bytes) return error.TooLarge;
                try out.append(a, try parseRef(a, pkt.text(d)));
            },
            else => return error.Malformed,
        };
        return out.items;
    }

    /// A `fetch` request: `wants`, `haves`, `done`; thin packs and offset
    /// deltas taken.
    pub fn writeFetch(s: *Session, w: *std.Io.Writer, wants: []const Oid, haves: []const Oid) Error!void {
        try s.command(w, "fetch");
        try line(w, "thin-pack", .{});
        try line(w, "ofs-delta", .{});
        if (s.include_tag) try line(w, "include-tag", .{});
        for (wants) |o| try line(w, "want {s}", .{&object.hex(o)});
        for (haves) |o| try line(w, "have {s}", .{&object.hex(o)});
        try line(w, "done", .{});
        try pkt.flush(w);
    }

    /// The pack a `fetch` answered (owned by `gpa`), progress lines to
    /// `progress` as they come.
    pub fn readFetch(s: *Session, gpa: std.mem.Allocator, r: *std.Io.Reader, progress: ?Progress) Error![]u8 {
        // Sections before the pack (shallow-info, wanted-refs) skipped
        // to their delimiters.
        while (true) {
            const head = switch (try s.next(r)) {
                .data => |d| pkt.text(d),
                else => return error.Malformed,
            };
            if (std.mem.eql(u8, head, "packfile")) break;
            if (!std.mem.eql(u8, head, "shallow-info") and !std.mem.eql(u8, head, "wanted-refs") and !std.mem.eql(u8, head, "acknowledgments")) return error.Malformed;
            while (true) switch (try s.next(r)) {
                .delim => break,
                .data => {},
                else => return error.Malformed,
            };
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        while (true) switch (try s.next(r)) {
            .flush => break,
            .data => |d| {
                if (d.len == 0) return error.Malformed;
                switch (d[0]) {
                    1 => {
                        if (out.items.len + d.len - 1 > s.max_pack) return error.TooLarge;
                        try out.appendSlice(gpa, d[1..]);
                    },
                    2 => if (progress) |p| {
                        // Printable, as `why`; CR and LF kept for the
                        // redraws progress lines use.
                        const t = @constCast(d[1..]); // in `s.buf`
                        for (t) |*c| if ((c.* < 0x20 and c.* != '\r' and c.* != '\n') or c.* >= 0x7f) {
                            c.* = '?';
                        };
                        p.say(p.ctx, t);
                    },
                    3 => {
                        s.say("{f}", .{printable(pkt.text(d[1..]))});
                        return error.Remote;
                    },
                    else => return error.Malformed,
                }
            },
            else => return error.Malformed,
        };
        return out.toOwnedSlice(gpa);
    }

    /// The next pkt-line; a server's `ERR` line is `Remote`, said.
    fn next(s: *Session, r: *std.Io.Reader) Error!pkt.Packet {
        const p = pkt.read(r, s.buf) catch |e| return switch (e) {
            error.Malformed => error.Malformed,
            error.EndOfStream => error.EndOfStream,
            error.ReadFailed => error.ReadFailed,
        };
        switch (p) {
            .data => |d| if (std.mem.startsWith(u8, d, "ERR ")) {
                s.say("{f}", .{printable(pkt.text(d[4..]))});
                return error.Remote;
            },
            else => {},
        }
        return p;
    }

    fn command(s: *Session, w: *std.Io.Writer, name: []const u8) Error!void {
        try line(w, "command={s}", .{name});
        // Protocol v2: a client says its agent only to a server that said
        // its own.
        if (s.cap("agent") != null) try line(w, "agent=swala", .{});
        if (s.cap("object-format") != null) try line(w, "object-format=sha1", .{});
        try pkt.delim(w);
    }

    fn say(s: *Session, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&s.why_buf, fmt, args) catch &s.why_buf;
        s.why_len = t.len;
    }
};

fn line(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) Error!void {
    pkt.writeLine(w, fmt, args) catch |e| return switch (e) {
        error.WriteFailed => error.WriteFailed,
        error.TooLong => error.Malformed,
    };
}

/// A server's text, at most `max_why` bytes, controls and bytes past
/// ASCII as `?` so nothing it says can drive a terminal.
fn printable(t: []const u8) Printable {
    return .{ .t = t[0..@min(t.len, max_why)] };
}

const Printable = struct {
    t: []const u8,
    pub fn format(p: Printable, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.t) |c| try w.writeByte(if (c >= 0x20 and c < 0x7f) c else '?');
    }
};

fn hasWord(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, word)) return true;
    return false;
}

/// `<oid> <name>[ symref-target:<t>][ peeled:<oid>]`, or `unborn` for an
/// oid.
fn parseRef(a: std.mem.Allocator, t: []const u8) Error!Ref {
    var it = std.mem.splitScalar(u8, t, ' ');
    const id = it.next() orelse return error.Malformed;
    const name = it.next() orelse return error.Malformed;
    if (name.len > max_ref_name) return error.TooLarge;
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "\x00\n") != null) return error.Malformed;
    var ref: Ref = .{
        .oid = if (std.mem.eql(u8, id, "unborn")) null else object.parseHex(id) orelse return error.Malformed,
        .name = try a.dupe(u8, name),
    };
    while (it.next()) |attr| {
        if (std.mem.startsWith(u8, attr, "symref-target:")) {
            if (attr.len - "symref-target:".len > max_ref_name) return error.TooLarge;
            ref.symref = try a.dupe(u8, attr["symref-target:".len..]);
        } else if (std.mem.startsWith(u8, attr, "peeled:")) {
            ref.peeled = object.parseHex(attr["peeled:".len..]) orelse return error.Malformed;
        }
    }
    return ref;
}

/// Called with each progress message the server sends.
pub const Progress = struct {
    ctx: *anyopaque,
    say: *const fn (ctx: *anyopaque, text: []const u8) void,
};

/// Whether `repo` has a `shallow` file with any boundary in it.
fn isShallow(repo: *Repo) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/shallow", .{repo.common_dir}) catch return true;
    const st = std.Io.Dir.cwd().statFile(repo.io, path, .{}) catch |e| return e != error.FileNotFound;
    return st.size > 0;
}

/// What to say we have: the commits of local and remote branches, newest
/// tips first then their parents, each once, at most `limit`.
pub fn localHaves(gpa: std.mem.Allocator, repo: *Repo, limit: usize) Error![]Oid {
    // A shallow repository's commits stand for history it doesn't hold:
    // none sent without its `shallow` lines (the server would leave out
    // what the clone lacks).
    // ponytail: no shallow negotiation; a fetch into a shallow clone
    // gets the history again whole.
    if (isShallow(repo)) return gpa.alloc(Oid, 0);
    var branches = refs.list(gpa, repo) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    defer branches.deinit();
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    defer seen.deinit(gpa);
    var out: std.ArrayList(Oid) = .empty;
    errdefer out.deinit(gpa);
    // Breadth first from the tips: each round's commits, then their
    // parents.
    // Only what's stored: a have the server trusts us with that we lack
    // (a shallow clone's parents) would leave its objects out of the pack.
    for ([_][]refs.Branch{ branches.local, branches.remote }) |list| for (list) |b| {
        if (out.items.len >= limit) break;
        if ((try seen.getOrPut(gpa, b.oid)).found_existing) continue;
        if (!(repo.has(b.oid) catch false)) continue;
        try out.append(gpa, b.oid);
    };
    var k: usize = 0;
    while (k < out.items.len and out.items.len < limit) : (k += 1) {
        const c = (repo.read(gpa, out.items[k]) catch continue) orelse continue;
        defer c.deinit(gpa);
        if (c.kind != .commit) continue;
        var commit = object.Commit.parse(c.data) catch continue;
        while (commit.parents.next()) |p| {
            if (out.items.len >= limit) break;
            if ((try seen.getOrPut(gpa, p)).found_existing) continue;
            if (!(repo.has(p) catch false)) continue;
            try out.append(gpa, p);
        }
    }
    return out.toOwnedSlice(gpa);
}

// Tests: against `git upload-pack` over pipes.

const testing = std.testing;
const index_pack = @import("index_pack.zig");

fn run(dir: []const u8, argv: []const []const u8) ![]u8 {
    var child = std.process.spawn(testing.io, .{ .argv = argv, .cwd = .{ .path = dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    var buf: [4096]u8 = undefined;
    var r = child.stdout.?.readerStreaming(testing.io, &buf);
    const out = try r.interface.allocRemaining(testing.allocator, .limited(16 << 20));
    errdefer testing.allocator.free(out);
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
    return out;
}

fn git(dir: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    testing.allocator.free(try run(dir, argv.items));
}

/// A "server" repository: main with 6 commits (tag `v1` annotated at the
/// 3rd, `base` light at the 3rd), a branch `side`.
fn writeServer(tmp: std.Io.Dir, root: []const u8) !void {
    try git(root, &.{ "init", "-q" });
    for (0..6) |i| {
        var name: [16]u8 = undefined;
        var text: [64]u8 = undefined;
        try tmp.writeFile(testing.io, .{ .sub_path = "f.txt", .data = try std.fmt.bufPrint(&text, "text {d}\n", .{i}) });
        try git(root, &.{ "add", "." });
        try git(root, &.{ "commit", "-q", "-m", try std.fmt.bufPrint(&name, "c{d}", .{i}) });
        if (i == 2) {
            try git(root, &.{ "tag", "-a", "v1", "-m", "one" });
            try git(root, &.{ "tag", "base" });
            try git(root, &.{ "branch", "side" });
        }
    }
}

/// `git upload-pack` on `root` over two pipes, speaking `version` (2, or
/// 0 for an old server).
const Server = struct {
    child: std.process.Child,
    rbuf: [4096]u8 = undefined,
    wbuf: [4096]u8 = undefined,
    reader: std.Io.File.Reader = undefined,
    writer: std.Io.File.Writer = undefined,

    fn start(s: *Server, root: []const u8, version: u8) !void {
        const proto = if (version == 2) "GIT_PROTOCOL=version=2" else "GIT_PROTOCOL=";
        s.child = std.process.spawn(testing.io, .{ .argv = &.{ "env", proto, "git", "upload-pack", root }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }) catch |e|
            return if (e == error.FileNotFound) error.SkipZigTest else e;
        s.reader = s.child.stdout.?.readerStreaming(testing.io, &s.rbuf);
        s.writer = s.child.stdin.?.writerStreaming(testing.io, &s.wbuf);
    }

    fn stop(s: *Server) void {
        if (s.child.stdin) |f| f.close(testing.io);
        s.child.stdin = null;
        _ = s.child.wait(testing.io) catch {};
    }
};

fn rootOf(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    return buf[0..try tmp.dir.realPathFile(testing.io, ".", buf)];
}

fn revParse(root: []const u8, what: []const u8) !Oid {
    const out = try run(root, &.{ "git", "rev-parse", what });
    defer testing.allocator.free(out);
    return object.parseHex(std.mem.trimEnd(u8, out, "\n")).?;
}

test "ls-refs: the refs git ls-remote lists, HEAD's symref, a tag's peeled commit" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    try writeServer(tmp.dir, root);
    var srv: Server = .{ .child = undefined };
    try srv.start(root, 2);
    defer srv.stop();
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    try s.readCaps(&srv.reader.interface);
    try testing.expect(s.cap("fetch") != null);
    try testing.expect(s.cap("ls-refs") != null);
    try s.writeLsRefs(&srv.writer.interface, &.{});
    try srv.writer.interface.flush();
    const got = try s.readLsRefs(&srv.reader.interface);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (got) |r| try text.print(testing.allocator, "{s} {s}\n", .{ &object.hex(r.oid.?), r.name });
    const want = try run(root, &.{ "git", "for-each-ref", "--format=%(objectname) %(refname)" });
    defer testing.allocator.free(want);
    const head = try revParse(root, "HEAD");
    var want_all: std.ArrayList(u8) = .empty;
    defer want_all.deinit(testing.allocator);
    try want_all.print(testing.allocator, "{s} HEAD\n{s}", .{ &object.hex(head), want });
    try testing.expectEqualStrings(want_all.items, text.items);
    try testing.expectEqualStrings("refs/heads/main", got[0].symref.?);
    for (got) |r| if (std.mem.eql(u8, r.name, "refs/tags/v1")) try testing.expect(std.mem.eql(u8, &r.peeled.?, &try revParse(root, "v1^{commit}")));
}

test "fetch: a whole history into an empty repository; then what's new, thin, against haves" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var srv_tmp = testing.tmpDir(.{});
    defer srv_tmp.cleanup();
    var dst_tmp = testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const root = try rootOf(&srv_tmp, &sb);
    const dst = try rootOf(&dst_tmp, &db);
    try writeServer(srv_tmp.dir, root);
    try git(dst, &.{ "init", "-q" });
    const base = try revParse(root, "base");
    const main = try revParse(root, "main");
    // First: everything up to base.
    {
        var srv: Server = .{ .child = undefined };
        try srv.start(root, 2);
        defer srv.stop();
        var s = try Session.init(testing.allocator);
        defer s.deinit();
        try s.readCaps(&srv.reader.interface);
        try s.writeFetch(&srv.writer.interface, &.{base}, &.{});
        try srv.writer.interface.flush();
        const bytes = try s.readFetch(testing.allocator, &srv.reader.interface, null);
        defer testing.allocator.free(bytes);
        var repo = (try Repo.discover(testing.allocator, testing.io, dst, .{})).?;
        defer repo.deinit();
        var x = try index_pack.index(testing.allocator, &repo, bytes, .{});
        defer x.deinit(testing.allocator);
        try index_pack.store(&repo, &x);
        var hex_buf: [40]u8 = object.hex(base);
        try git(dst, &.{ "update-ref", "refs/heads/main", &hex_buf });
    }
    // Then: main, saying what we have.
    var repo = (try Repo.discover(testing.allocator, testing.io, dst, .{})).?;
    defer repo.deinit();
    const haves = try localHaves(testing.allocator, &repo, max_haves);
    defer testing.allocator.free(haves);
    try testing.expectEqual(@as(usize, 3), haves.len);
    try testing.expectEqualSlices(u8, &base, &haves[0]);
    var srv: Server = .{ .child = undefined };
    try srv.start(root, 2);
    defer srv.stop();
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    try s.readCaps(&srv.reader.interface);
    try s.writeFetch(&srv.writer.interface, &.{main}, haves);
    try srv.writer.interface.flush();
    const bytes = try s.readFetch(testing.allocator, &srv.reader.interface, null);
    defer testing.allocator.free(bytes);
    // Only what's new: 3 commits, 3 trees, 3 blobs.
    try testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, bytes[8..12], .big));
    var repo2 = (try Repo.discover(testing.allocator, testing.io, dst, .{})).?;
    defer repo2.deinit();
    var x = try index_pack.index(testing.allocator, &repo2, bytes, .{});
    defer x.deinit(testing.allocator);
    try index_pack.store(&repo2, &x);
    var hex_buf: [40]u8 = object.hex(main);
    try git(dst, &.{ "update-ref", "refs/heads/main", &hex_buf });
    try git(dst, &.{ "fsck", "--no-progress" });
}

test "agent is sent only when the server advertises it (#469)" {
    for ([_]bool{ false, true }) |offered| {
        var adv: std.Io.Writer.Allocating = .init(testing.allocator);
        defer adv.deinit();
        try pkt.writeLine(&adv.writer, "version 2", .{});
        if (offered) try pkt.writeLine(&adv.writer, "agent=git/2", .{});
        try pkt.writeLine(&adv.writer, "ls-refs", .{});
        try pkt.flush(&adv.writer);
        var s = try Session.init(testing.allocator);
        defer s.deinit();
        var r: std.Io.Reader = .fixed(adv.written());
        try s.readCaps(&r);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try s.writeLsRefs(&out.writer, &.{});
        try testing.expectEqual(offered, std.mem.indexOf(u8, out.written(), "agent=") != null);
    }
}

test "haves are only commits the repository stores: a shallow clone's missing parents are left out (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var srv_tmp = testing.tmpDir(.{});
    defer srv_tmp.cleanup();
    var dst_tmp = testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const root = try rootOf(&srv_tmp, &sb);
    const dst = try rootOf(&dst_tmp, &db);
    try writeServer(srv_tmp.dir, root);
    var url_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "file://{s}", .{root});
    try git(dst, &.{ "clone", "-q", "--depth", "1", url, "." });
    var repo = (try Repo.discover(testing.allocator, testing.io, dst, .{})).?;
    defer repo.deinit();
    // Shallow: a have would claim history the clone doesn't hold (#469),
    // so none are sent until the shallow lines are.
    const haves = try localHaves(testing.allocator, &repo, max_haves);
    defer testing.allocator.free(haves);
    try testing.expectEqual(0, haves.len);
}

test "a want the server doesn't have: its error said, Remote" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    try writeServer(tmp.dir, root);
    var srv: Server = .{ .child = undefined };
    try srv.start(root, 2);
    defer srv.stop();
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    try s.readCaps(&srv.reader.interface);
    try s.writeFetch(&srv.writer.interface, &.{@as(Oid, @splat(0xab))}, &.{});
    try srv.writer.interface.flush();
    try testing.expectError(error.Remote, s.readFetch(testing.allocator, &srv.reader.interface, null));
    try testing.expect(std.mem.indexOf(u8, s.why(), "not our ref") != null);
}

test "a server speaking only v0: Unsupported, and said" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    try writeServer(tmp.dir, root);
    var srv: Server = .{ .child = undefined };
    try srv.start(root, 0);
    defer srv.stop();
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    try testing.expectError(error.Unsupported, s.readCaps(&srv.reader.interface));
    try testing.expect(std.mem.indexOf(u8, s.why(), "version 2") != null);
}

test "every prefix and byte flip of a recorded fetch answer is refused or read, never past its bounds" {
    // An advertisement, then a packfile section: progress, a pack piece.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try pkt.writeLine(w, "version 2", .{});
    try pkt.writeLine(w, "agent=git/2", .{});
    try pkt.writeLine(w, "ls-refs=unborn", .{});
    try pkt.writeLine(w, "fetch=shallow", .{});
    try pkt.writeLine(w, "object-format=sha1", .{});
    try pkt.flush(w);
    try pkt.writeLine(w, "packfile", .{});
    try pkt.write(w, "\x02Counting objects: 3\r");
    try pkt.write(w, "\x01PACK\x00\x00\x00\x02\x00\x00\x00\x00");
    try pkt.flush(w);
    const rec = try testing.allocator.dupe(u8, out.written());
    defer testing.allocator.free(rec);
    for (0..rec.len + 1) |n| try tryOne(rec[0..n]);
    for (0..rec.len) |i| {
        rec[i] ^= 0x41;
        defer rec[i] ^= 0x41;
        try tryOne(rec);
    }
}

fn tryOne(bytes: []const u8) !void {
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    var r: std.Io.Reader = .fixed(bytes);
    s.readCaps(&r) catch return;
    const p = s.readFetch(testing.allocator, &r, null) catch return;
    testing.allocator.free(p);
}

test "a server's error is kept printable and short: no escapes reach a terminal" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pkt.writeLine(&out.writer, "version 2", .{});
    try pkt.flush(&out.writer);
    var long: [400]u8 = @splat('x');
    @memcpy(long[0..12], "ERR \x1b[31mred");
    try pkt.write(&out.writer, &long);
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    var r: std.Io.Reader = .fixed(out.written());
    try s.readCaps(&r);
    try testing.expectError(error.Remote, s.readLsRefs(&r));
    try testing.expect(std.mem.startsWith(u8, s.why(), "?[31mred"));
    try testing.expectEqual(@as(usize, max_why), s.why().len);
}

test "progress reaches its callback printable, CR and LF kept; refs bounded in bytes, not only count" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try pkt.writeLine(w, "version 2", .{});
    try pkt.flush(w);
    try pkt.writeLine(w, "packfile", .{});
    try pkt.write(w, "\x02Counting \x1b]0;pwned\x07 3\r");
    try pkt.flush(w);
    const Got = struct {
        text: [64]u8 = undefined,
        len: usize = 0,
        fn say(ctx: *anyopaque, t: []const u8) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            @memcpy(g.text[0..t.len], t);
            g.len = t.len;
        }
    };
    var got: Got = .{};
    var s = try Session.init(testing.allocator);
    defer s.deinit();
    var r: std.Io.Reader = .fixed(out.written());
    try s.readCaps(&r);
    const p = try s.readFetch(testing.allocator, &r, .{ .ctx = &got, .say = Got.say });
    testing.allocator.free(p);
    try testing.expectEqualStrings("Counting ?]0;pwned? 3\r", got.text[0..got.len]);

    // A ref name past max_ref_name refused.
    var o2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer o2.deinit();
    var name: [max_ref_name + 50]u8 = @splat('a');
    var line_buf: [max_ref_name + 200]u8 = undefined;
    const l = try std.fmt.bufPrint(&line_buf, "{s} refs/heads/{s}\n", .{ &object.hex(@splat(1)), &name });
    try pkt.write(&o2.writer, l);
    try pkt.flush(&o2.writer);
    var r2: std.Io.Reader = .fixed(o2.written());
    try testing.expectError(error.TooLarge, s.readLsRefs(&r2));
}
