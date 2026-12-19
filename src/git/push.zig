// SPDX-License-Identifier: MIT

//! Pushing a branch (#452, https://git-scm.com/docs/pack-protocol#_pushing_data_to_a_server,
//! https://git-scm.com/docs/gitprotocol-capabilities): `git-receive-pack`'s
//! protocol (version 0: protocol v2 has no push) over `fetch.Link`'s HTTPS
//! or SSH. The server's refs are read from its advertisement; the update
//! is checked here first, as `git push` does:
//! - not forced: the remote's branch must be an ancestor of ours (else
//!   "pull first");
//! - forced: the remote's branch must be where we last fetched it (our
//!   remote-tracking ref), as `--force-with-lease`: someone else's work
//!   pushed since is never overwritten.
//!
//! The command is sent with `report-status` (needed), `side-band-64k`
//! and `atomic` when offered, then the pack (`pack_write.zig`: what the
//! remote's refs don't reach). The report says each ref's fate; a ref
//! refused is said in words: not a fast-forward, a protected branch, a
//! hook's own message (what it wrote, which comes over side-band 2). On
//! success the remote-tracking ref moves to what was pushed, and a branch
//! with no upstream (Publish) gets one (`branch.<name>.remote`/`.merge`).
// ponytail: one branch a push; no tags, no deletes (`:dst`), no
// `push-options`, no `pushurl`'s separate fetch side; a remote's
// `.have` lines count as haves only when we have them.

const std = @import("std");
const log = std.log.scoped(.git);
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const refs = @import("refs.zig");
const pkt = @import("pkt.zig");
const fetch = @import("fetch.zig");
const pack_write = @import("pack_write.zig");
const git_config = @import("../project/git_config.zig");

const Oid = object.Oid;
const zero: Oid = @splat(0);

pub const Error = fetch.Error;

/// At most this many refs read from an advertisement.
pub const max_refs = 100_000;
/// What a server's report and hooks say is kept to this many bytes.
pub const max_said = 4096;

pub const How = enum {
    pushed,
    /// The remote has it already.
    up_to_date,
    /// Not pushed: `why` says why.
    refused,
};

pub const Options = struct {
    transport: fetch.Options = .{},
    /// Pushed over the remote's branch, as `--force-with-lease`.
    force: bool = false,
};

/// One push's outcome, in `arena`.
pub const Push = struct {
    arena: std.heap.ArenaAllocator,
    how: How = .refused,
    /// The remote's ref pushed to ("refs/heads/main").
    dst: []const u8 = "",
    /// The branch was given an upstream (Publish).
    published: bool = false,
    /// Objects sent.
    objects: u32 = 0,
    why_buf: [600]u8 = undefined,
    why_len: usize = 0,

    pub fn deinit(p: *Push) void {
        p.arena.deinit();
    }

    /// Why it was refused, or why it failed.
    pub fn why(p: *const Push) []const u8 {
        return p.why_buf[0..p.why_len];
    }

    pub fn say(p: *Push, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&p.why_buf, fmt, args) catch &p.why_buf;
        p.why_len = t.len;
    }

    pub fn fail(p: *Push, comptime fmt: []const u8, args: anytype) Error {
        p.say(fmt, args);
        return error.Failed;
    }

    fn refuse(p: *Push, comptime fmt: []const u8, args: anytype) void {
        p.how = .refused;
        p.say(fmt, args);
    }
};

/// Pushes local branch `branch` ("main") to `remote`: to its upstream
/// there, else to a branch of its name, which becomes its upstream.
pub fn pushBranch(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, remote: fetch.Remote, branch: []const u8, opts: Options, out: *Push) Error!void {
    const a = out.arena.allocator();
    if (!refs.validBranchName(branch)) return out.fail("{s} isn't a branch name", .{branch});
    const local_ref = try std.fmt.allocPrint(a, "refs/heads/{s}", .{branch});
    const local = (repo.resolve(local_ref) catch null) orelse return out.fail("{s} has no commits to push", .{branch});
    // Where it goes: its upstream on this remote, else its own name there.
    const config = refs.readConfig(a, repo) catch "";
    const section = try std.fmt.allocPrint(a, "branch \"{s}\"", .{branch});
    const up_remote = try git_config.get(a, config, section, "remote");
    const up_merge = try git_config.get(a, config, section, "merge");
    const publishing = up_remote == null;
    out.dst = if (up_remote != null and up_merge != null and std.mem.eql(u8, up_remote.?, remote.name) and std.mem.startsWith(u8, up_merge.?, "refs/heads/") and Repo.validRefName(up_merge.?))
        try a.dupe(u8, up_merge.?)
    else
        local_ref;
    // Our remote-tracking ref for it, as the remote's refspecs map it.
    var tb: [512]u8 = undefined;
    const tracking: ?[]const u8 = for (remote.fetch) |spec| {
        if (spec.map(&tb, out.dst)) |t| break try a.dupe(u8, t);
    } else null;
    const lease: ?Oid = if (tracking) |t| repo.resolve(t) catch null else null;

    // To its push URL when it has one, as git pushes.
    var link = try fetch.Link.open(gpa, io, remote.push_url orelse remote.url, .receive_pack, opts.transport, out);
    defer link.close(opts.transport.cancel);
    const adv = readAdvert(a, try link.advertisement(.receive_pack, out)) catch |e| return link.failed(e, "", out, opts.transport.cancel);
    if (!adv.has("report-status")) return out.fail("the remote doesn't say what a push did (no report-status): swala doesn't push to it", .{});
    const old: ?Oid = adv.find(out.dst);

    if (old != null and std.mem.eql(u8, &old.?, &local)) {
        out.how = .up_to_date;
        return after(repo, remote, branch, out, tracking, local, lease, publishing);
    }
    if (opts.force) {
        const same = if (old) |o| (if (lease) |l| std.mem.eql(u8, &o, &l) else false) else lease == null;
        if (!same) return out.refuse("{s} on {s} moved since you last fetched it: fetch, look at what's there, then push again", .{ shortHead(out.dst), remote.name });
    } else if (old) |o| {
        const ff = if (repo.has(o) catch false) ((refs.isAncestor(gpa, repo, o, local) catch null) orelse false) else false;
        if (!ff) return out.refuse("{s} on {s} has commits yours doesn't: pull first, then push", .{ shortHead(out.dst), remote.name });
    }
    if (fetch.Cancel.stopped(opts.transport.cancel)) return error.Cancelled;

    // The command, then the pack of what their refs don't reach.
    var haves: std.ArrayList(Oid) = .empty;
    for (adv.oids) |o| if (repo.has(o) catch false) try haves.append(a, o);
    const list = pack_write.objects(gpa, repo, &.{local}, haves.items) catch |e| return out.fail("what to push couldn't be read ({t})", .{e});
    defer gpa.free(list);
    out.objects = @intCast(list.len);
    const sideband = adv.has("side-band-64k");
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    pkt.writeLine(&body.writer, "{s} {s} {s}\x00report-status{s}{s} agent=swala", .{
        &object.hex(old orelse zero),           &object.hex(local),                       out.dst,
        if (sideband) " side-band-64k" else "", if (adv.has("atomic")) " atomic" else "",
    }) catch return error.OutOfMemory;
    pkt.flush(&body.writer) catch return error.OutOfMemory;
    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(gpa);
    pack_write.write(gpa, repo, list, &pack) catch |e| return out.fail("the pack couldn't be written ({t})", .{e});
    body.writer.writeAll(pack.items) catch return error.OutOfMemory;
    if (fetch.Cancel.stopped(opts.transport.cancel)) return error.Cancelled;
    const answer = link.command(.receive_pack, body.written(), out) catch |e| return interrupted(e, opts.transport.cancel, out);
    const ok = readReportWith(answer, sideband, out.dst, out, opts.transport.progress) catch |e| switch (e) {
        error.Failed, error.Cancelled, error.Unsupported => return interrupted(e, opts.transport.cancel, out),
        error.OutOfMemory => return e,
    };
    if (!ok) return;
    out.how = .pushed;
    return after(repo, remote, branch, out, tracking, local, lease, publishing);
}

/// A push stopped (Cancel) once its request went: whether the remote took
/// it can't be told, said so rather than as a failure (#469).
fn interrupted(e: Error, cancel: ?*fetch.Cancel, out: *Push) Error {
    if (e == error.OutOfMemory or !fetch.Cancel.stopped(cancel)) return e;
    return out.fail("stopped while the remote answered: it may have taken the push; fetch to see", .{});
}

/// Once the remote has it: our remote-tracking ref there, and Publish's
/// upstream.
fn after(repo: *Repo, remote: fetch.Remote, branch: []const u8, out: *Push, tracking: ?[]const u8, local: Oid, lease: ?Oid, publishing: bool) Error!void {
    // Only from what it was when the push read it: a fetch since saw the
    // remote later than this push did, and its answer stands (#469).
    if (tracking) |t| refs.writeRef(repo, t, local, if (lease) |l| .{ .is = l } else .absent) catch |e| switch (e) {
        error.Changed, error.Exists => log.info("pushed; {s} moved meanwhile (a fetch), left as it is", .{t}),
        else => return out.fail("pushed, but {s} couldn't be moved ({t})", .{ t, e }),
    };
    if (publishing and std.mem.startsWith(u8, out.dst, "refs/heads/")) {
        refs.setUpstream(repo, branch, remote.name, out.dst["refs/heads/".len..]) catch |e| return out.fail("pushed, but {s} couldn't be set to track it ({t})", .{ branch, e });
        out.published = true;
    }
}

fn shortHead(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "refs/heads/")) name["refs/heads/".len..] else name;
}

/// A receive-pack advertisement: its refs and capabilities.
const Advert = struct {
    names: []const []const u8,
    oids: []const Oid,
    caps: []const u8,

    fn find(ad: Advert, name: []const u8) ?Oid {
        for (ad.names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return ad.oids[i];
        return null;
    }

    fn has(ad: Advert, cap: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, ad.caps, ' ');
        while (it.next()) |c| if (std.mem.eql(u8, c, cap) or (std.mem.startsWith(u8, c, cap) and c.len > cap.len and c[cap.len] == '=')) return true;
        return false;
    }
};

fn readAdvert(a: std.mem.Allocator, r: *std.Io.Reader) !Advert {
    const buf = try a.alloc(u8, pkt.max_len);
    var names: std.ArrayList([]const u8) = .empty;
    var oids: std.ArrayList(Oid) = .empty;
    var caps: []const u8 = "";
    var first = true;
    while (true) {
        const line = switch (try pkt.read(r, buf)) {
            .flush => break,
            .data => |d| pkt.text(d),
            else => return error.Malformed,
        };
        if (first and std.mem.startsWith(u8, line, "version ")) continue;
        if (std.mem.startsWith(u8, line, "ERR ")) return error.Malformed;
        var rest = line;
        if (first) {
            first = false;
            const nul = std.mem.indexOfScalar(u8, rest, 0) orelse return error.Malformed;
            caps = try a.dupe(u8, rest[nul + 1 ..]);
            rest = rest[0..nul];
        }
        if (rest.len < 42 or rest[40] != ' ') return error.Malformed;
        const oid = object.parseHex(rest[0..40]) orelse return error.Malformed;
        const name = rest[41..];
        if (std.mem.eql(u8, name, "capabilities^{}")) continue;
        if (names.items.len >= max_refs) return error.Malformed;
        try oids.append(a, oid);
        // `.have`: an object it has (an alternate's), no ref.
        try names.append(a, if (std.mem.eql(u8, name, ".have")) "" else try a.dupe(u8, name));
    }
    return .{ .names = names.items, .oids = oids.items, .caps = caps };
}

const testing = std.testing;

fn runOut(dir: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var child = std.process.spawn(testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    var buf: [4096]u8 = undefined;
    var r = child.stdout.?.readerStreaming(testing.io, &buf);
    const out = try r.interface.allocRemaining(testing.allocator, .limited(1 << 20));
    errdefer testing.allocator.free(out);
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
    return out;
}

fn git(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free(try runOut(dir, args));
}

fn expectSame(a: []const u8, ra: []const u8, b: []const u8, rb: []const u8) !void {
    const x = try runOut(a, &.{ "rev-parse", ra });
    defer testing.allocator.free(x);
    const y = try runOut(b, &.{ "rev-parse", rb });
    defer testing.allocator.free(y);
    try testing.expectEqualStrings(x, y);
}

const fake_ssh =
    \\#!/bin/sh
    \\for last; do :; done
    \\exec sh -c "$last"
    \\
;

/// A bare "server", a clone of it to push from (`me`), and another
/// (`them`) pushing in between, all through a fake `ssh`.
const Rig = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    srv_buf: [std.fs.max_path_bytes]u8 = undefined,
    srv: []const u8 = "",
    me_buf: [std.fs.max_path_bytes]u8 = undefined,
    me: []const u8 = "",
    them_buf: [std.fs.max_path_bytes]u8 = undefined,
    them: []const u8 = "",
    prog_buf: [std.fs.max_path_bytes]u8 = undefined,
    env: std.process.Environ.Map = undefined,
    n: u32 = 0,

    fn init(r: *Rig) !void {
        if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
        r.tmp = testing.tmpDir(.{});
        r.root = r.buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &r.buf)];
        r.srv = try std.fmt.bufPrint(&r.srv_buf, "{s}/srv.git", .{r.root});
        r.me = try std.fmt.bufPrint(&r.me_buf, "{s}/me", .{r.root});
        r.them = try std.fmt.bufPrint(&r.them_buf, "{s}/them", .{r.root});
        try git(r.root, &.{ "init", "-q", "--bare", r.srv });
        var url_buf: [std.fs.max_path_bytes]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "example.org:{s}", .{r.srv});
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "fake-ssh", .data = fake_ssh, .flags = .{ .permissions = .executable_file } });
        var cmd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cmd_buf, "core.sshCommand={s}/fake-ssh", .{r.root});
        try git(r.root, &.{ "init", "-q", r.them });
        try git(r.them, &.{ "config", "core.sshCommand", cmd["core.sshCommand=".len..] });
        try git(r.them, &.{ "remote", "add", "origin", url });
        try r.commitIn(r.them, "first");
        try git(r.them, &.{ "push", "-q", "origin", "main" });
        try git(r.root, &.{ "-c", cmd, "clone", "-q", url, r.me });
        try git(r.me, &.{ "config", "core.sshCommand", cmd["core.sshCommand=".len..] });
        r.env = .init(testing.allocator);
        try r.env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    }

    fn deinit(r: *Rig) void {
        r.env.deinit();
        r.tmp.cleanup();
    }

    fn commitIn(r: *Rig, dir: []const u8, msg: []const u8) !void {
        r.n += 1;
        var p: [std.fs.max_path_bytes]u8 = undefined;
        var d: [16]u8 = undefined;
        const path = try std.fmt.bufPrint(&p, "{s}/f{d}", .{ dir, r.n });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = try std.fmt.bufPrint(&d, "{d}\n", .{r.n}) });
        try git(dir, &.{ "add", "." });
        try git(dir, &.{ "commit", "-q", "-m", msg });
    }

    fn push(r: *Rig, branch: []const u8, force: bool, out: *Push) !void {
        var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const list = try fetch.remotes(arena.allocator(), &repo);
        const prog = try std.fmt.bufPrint(&r.prog_buf, "{s}/fake-ssh", .{r.root});
        pushBranch(testing.allocator, testing.io, &repo, list[0], branch, .{ .force = force, .transport = .{ .ssh = .{ .program = prog, .environ = &r.env } } }, out) catch |e| {
            std.debug.print("why: {s}\n", .{out.why()});
            return e;
        };
    }
};

test "a fast-forward pushed; then nothing to push; the remote fscks, our remote-tracking ref follows" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.commitIn(r.me, "mine");
    try r.commitIn(r.me, "more");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqual(How.pushed, p.how);
    try testing.expectEqualStrings("refs/heads/main", p.dst);
    try testing.expect(!p.published);
    try testing.expectEqual(@as(u32, 6), p.objects); // 2 commits, 2 trees, 2 blobs
    try expectSame(r.me, "main", r.srv, "main");
    try expectSame(r.me, "main", r.me, "refs/remotes/origin/main");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.push("main", false, &q);
    try testing.expectEqual(How.up_to_date, q.how);
}

test "Publish: a branch with no upstream pushed under its name and made to track it" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try git(r.me, &.{ "checkout", "-q", "-b", "feature" });
    try r.commitIn(r.me, "feature");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("feature", false, &p);
    try testing.expectEqual(How.pushed, p.how);
    try testing.expect(p.published);
    try expectSame(r.me, "feature", r.srv, "feature");
    try expectSame(r.me, "feature", r.me, "refs/remotes/origin/feature");
    const up = try runOut(r.me, &.{ "rev-parse", "--abbrev-ref", "feature@{upstream}" });
    defer testing.allocator.free(up);
    try testing.expectEqualStrings("origin/feature\n", up);
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
}

test "not a fast-forward: refused, pull first; forced: over what we fetched only (with lease)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.commitIn(r.them, "theirs");
    try git(r.them, &.{ "push", "-q", "origin", "main" });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqual(How.refused, p.how);
    try testing.expect(std.mem.indexOf(u8, p.why(), "pull first") != null);
    try expectSame(r.them, "main", r.srv, "main");
    // Forced, but we never fetched theirs: refused, theirs kept.
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.push("main", true, &q);
    try testing.expectEqual(How.refused, q.how);
    try testing.expect(std.mem.indexOf(u8, q.why(), "fetch") != null);
    try expectSame(r.them, "main", r.srv, "main");
    // Fetched: forced over it.
    try git(r.me, &.{ "fetch", "-q", "origin" });
    var f: Push = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    try r.push("main", true, &f);
    try testing.expectEqual(How.pushed, f.how);
    try expectSame(r.me, "main", r.srv, "main");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
}

test "a push goes to the remote's pushurl when it has one; a quoted upstream names where (#469)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const srv2 = try std.fmt.bufPrint(&b2, "{s}/srv2.git", .{r.root});
    try git(r.root, &.{ "clone", "-q", "--bare", r.srv, srv2 });
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    try git(r.me, &.{ "config", "remote.origin.pushurl", try std.fmt.bufPrint(&ub, "example.org:{s}", .{srv2}) });
    // Its upstream written quoted, as another tool might: main → release.
    try git(r.me, &.{ "config", "branch.main.merge", "refs/heads/release" });
    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "{s}/.git/config", .{r.me});
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, cfg, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(text);
    const quoted = try std.mem.replaceOwned(u8, testing.allocator, text, "merge = refs/heads/release", "merge = \"refs/heads/release\"");
    defer testing.allocator.free(quoted);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = cfg, .data = quoted });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqualStrings("refs/heads/release", p.dst);
    try expectSame(r.me, "main", srv2, "release");
    const there = try runOut(r.srv, &.{ "for-each-ref", "refs/heads/release" });
    defer testing.allocator.free(there);
    try testing.expectEqualStrings("", there);
}

test "a hook's refusal is said in its own words" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "srv.git/hooks/pre-receive", .data = "#!/bin/sh\necho 'Pushes to main need a review: open a pull request.' >&2\nexit 1\n", .flags = .{ .permissions = .executable_file } });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqual(How.refused, p.how);
    if (std.mem.indexOf(u8, p.why(), "Pushes to main need a review: open a pull request.") == null) {
        std.debug.print("why: {s}\n", .{p.why()});
        return error.TestUnexpectedResult;
    }
    try testing.expect(std.mem.indexOf(u8, p.why(), "hook") != null);
}

test "reports: each prefix and byte flip of a recorded answer reads or is refused, never past its end" {
    const answer = "000eunpack ok\n0017ok refs/heads/main\n0000";
    var buf: [256]u8 = undefined;
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    for (0..answer.len + 1) |n| {
        var r: std.Io.Reader = .fixed(answer[0..n]);
        _ = readReport(&r, false, "refs/heads/main", &p) catch continue;
    }
    for (0..answer.len) |i| for (0..8) |bit| {
        @memcpy(buf[0..answer.len], answer);
        buf[i] ^= @as(u8, 1) << @intCast(bit);
        var r: std.Io.Reader = .fixed(buf[0..answer.len]);
        _ = readReport(&r, false, "refs/heads/main", &p) catch continue;
    };
    var ok: std.Io.Reader = .fixed(answer);
    try testing.expect(try readReport(&ok, false, "refs/heads/main", &p));
    var ng: std.Io.Reader = .fixed("000eunpack ok\n0028ng refs/heads/main non-fast-forward\n0000");
    try testing.expect(!try readReport(&ng, false, "refs/heads/main", &p));
    try testing.expect(std.mem.indexOf(u8, p.why(), "pull first") != null);
}

/// Reads the report (inside side-band 1 when `sideband`): true when
/// `dst` was updated, false (`out` says why) when refused.
fn readReport(r: *std.Io.Reader, sideband: bool, dst: []const u8, out: *Push) Error!bool {
    return readReportWith(r, sideband, dst, out, null);
}

fn readReportWith(r: *std.Io.Reader, sideband: bool, dst: []const u8, out: *Push, progress: ?@import("protocol.zig").Progress) Error!bool {
    const a = out.arena.allocator();
    const buf = try a.alloc(u8, pkt.max_len);
    // What hooks and the server said (side-band 2), for a refusal.
    var said: std.ArrayList(u8) = .empty;
    var report: std.ArrayList(u8) = .empty;
    if (sideband) {
        while (true) {
            const d = switch (pkt.read(r, buf) catch return out.fail("the remote's answer to the push didn't read", .{})) {
                .flush => break,
                .data => |d| d,
                else => return out.fail("the remote's answer to the push didn't read", .{}),
            };
            if (d.len == 0) continue;
            switch (d[0]) {
                1 => {
                    if (report.items.len + d.len > 1 << 20) return out.fail("the remote's report is too long", .{});
                    try report.appendSlice(a, d[1..]);
                },
                2 => {
                    if (progress) |p| p.say(p.ctx, d[1..]);
                    for (d[1..]) |c| if (said.items.len < max_said) try said.append(a, if (c == '\r') '\n' else c);
                },
                3 => return out.fail("the remote stopped: {f}", .{printable(d[1..])}),
                else => return out.fail("the remote's answer to the push didn't read", .{}),
            }
        }
    }
    var fixed: std.Io.Reader = .fixed(report.items);
    const rr = if (sideband) &fixed else r;
    // `unpack ok`, then a line a ref.
    const unpack = switch (pkt.read(rr, buf) catch return out.fail("the remote didn't report what it did", .{})) {
        .data => |d| pkt.text(d),
        else => return out.fail("the remote didn't report what it did", .{}),
    };
    if (!std.mem.startsWith(u8, unpack, "unpack ")) return out.fail("the remote's report didn't read", .{});
    if (!std.mem.eql(u8, unpack["unpack ".len..], "ok")) return out.fail("the remote couldn't unpack what was sent: {f}", .{printable(unpack["unpack ".len..])});
    var found: ?bool = null;
    while (true) {
        const line = switch (pkt.read(rr, buf) catch return out.fail("the remote's report didn't read", .{})) {
            .flush => break,
            .data => |d| pkt.text(d),
            else => return out.fail("the remote's report didn't read", .{}),
        };
        if (std.mem.startsWith(u8, line, "ok ") and std.mem.eql(u8, line[3..], dst)) {
            found = true;
        } else if (std.mem.startsWith(u8, line, "ng ") and std.mem.startsWith(u8, line[3..], dst) and line.len > 3 + dst.len and line[3 + dst.len] == ' ') {
            refusal(out, dst, line[3 + dst.len + 1 ..], said.items);
            found = false;
        }
    }
    return found orelse out.fail("the remote's report doesn't name {s}", .{dst});
}

/// A ref the remote refused, in words with what to do.
fn refusal(out: *Push, dst: []const u8, reason: []const u8, said: []const u8) void {
    const name = shortHead(dst);
    var heard_buf: [400]u8 = undefined;
    const heard = hookWords(&heard_buf, said);
    if (std.mem.indexOf(u8, reason, "non-fast-forward") != null or std.mem.indexOf(u8, reason, "fetch first") != null)
        return out.refuse("{s} on the remote has commits yours doesn't: pull first, then push", .{name});
    if (std.mem.indexOf(u8, reason, "protected") != null)
        return out.refuse("the remote protects {s}: {s}", .{ name, if (heard.len > 0) heard else "push to another branch and open a pull request" });
    if (std.mem.indexOf(u8, reason, "hook") != null)
        return out.refuse("the remote's hook refused {s}: {s}", .{ name, if (heard.len > 0) heard else "it gave no reason" });
    out.refuse("the remote refused {s}: {f}{s}{s}", .{ name, printable(reason), if (heard.len > 0) ": " else "", heard });
}

/// What a hook wrote, its lines joined, printable.
fn hookWords(buf: []u8, said: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var lines = std.mem.tokenizeScalar(u8, said, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len == 0) continue;
        if (w.buffered().len > 0) w.writeByte(' ') catch break;
        for (t) |c| w.writeByte(if (c >= 0x20 and c < 0x7f) c else '?') catch break;
    }
    return w.buffered();
}

const Printable = struct {
    text: []const u8,
    pub fn format(p: Printable, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.text[0..@min(p.text.len, 300)]) |c| try w.writeByte(if (c >= 0x20 and c < 0x7f) c else '?');
    }
};

fn printable(text: []const u8) Printable {
    return .{ .text = text };
}

test "the remote-tracking ref moved by a fetch since the push read it is kept, not set back (#469)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
    defer repo.deinit();
    const t = "refs/remotes/origin/main";
    const lease = (try repo.resolve(t)).?;
    try r.commitIn(r.me, "later");
    const later = (try repo.resolve("refs/heads/main")).?;
    try r.commitIn(r.me, "pushed");
    const pushed = (try repo.resolve("refs/heads/main")).?;
    // Another git fetched `later` meanwhile.
    try git(r.me, &.{ "update-ref", t, &object.hex(later) });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try after(&repo, .{ .name = "origin", .url = "", .fetch = &.{} }, "main", &p, t, pushed, lease, false);
    try testing.expectEqualSlices(u8, &later, &(try repo.resolve(t)).?);
}

test "a remote-tracking ref a fetch made since Publish read none is kept, the push not failed (#469)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
    defer repo.deinit();
    const t = "refs/remotes/origin/fresh";
    const theirs = (try repo.resolve("refs/heads/main")).?;
    try r.commitIn(r.me, "pushed");
    const pushed = (try repo.resolve("refs/heads/main")).?;
    try git(r.me, &.{ "update-ref", t, &object.hex(theirs) });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try after(&repo, .{ .name = "origin", .url = "", .fetch = &.{} }, "main", &p, t, pushed, null, false);
    try testing.expectEqualSlices(u8, &theirs, &(try repo.resolve(t)).?);
}
