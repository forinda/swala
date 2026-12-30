// SPDX-License-Identifier: MIT

//! A file's or folder's history (#578), as `git log -- <path>`
//! (https://git-scm.com/docs/git-log#_history_simplification), from
//! scratch: commits walked newest first by committer time from a start,
//! each compared to its parents by the object at `path` in their trees
//! (a blob for a file, a tree for a folder, none when it isn't there).
//! git's default simplification: a commit with a parent holding the
//! same object (TREESAME) isn't listed and only the first such parent
//! is followed; a commit TREESAME to none is listed and all its parents
//! followed; a root commit is listed when `path` is in it. Bounded by
//! `Options.max_commits` (the rest not looked at) and `stop`.
//!
//! ponytail: renames aren't followed (`--follow`); git's later pass
//! dropping merges left with one parent after simplification isn't
//! needed by that rule.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const blame = @import("blame.zig");
const Oid = object.Oid;

pub const Error = error{ OutOfMemory, Unreadable, NotFound, Cancelled };

pub const Options = struct {
    max_commits: u32 = 50_000,
    stop: ?*const std.atomic.Value(bool) = null,
};

/// A commit that changed `path`, and the object there before and after
/// (null: not there).
pub const Entry = struct {
    commit: blame.Commit,
    /// The first parent's object at `path` (what the diff is against).
    before: ?Oid,
    after: ?Oid,
};

pub const Log = struct {
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    entries: []const Entry,
    /// Stopped at `max_commits`.
    truncated: bool = false,

    pub fn deinit(l: *Log) void {
        l.arena.deinit();
    }
};

/// The object at `rel` (`/`-separated; "" the root) in `tree`, any kind.
pub fn objectAt(repo: *Repo, gpa: std.mem.Allocator, tree: Oid, rel: []const u8) Error!?Oid {
    var oid = tree;
    if (rel.len == 0) return oid;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        const t = (repo.read(gpa, oid) catch return error.Unreadable) orelse return error.Unreadable;
        defer t.deinit(gpa);
        if (t.kind != .tree) return null;
        var it: object.TreeIterator = .init(t.data);
        const e = while (it.next() catch return error.Unreadable) |e| {
            if (std.mem.eql(u8, e.name, part)) break e;
        } else return null;
        oid = e.oid;
    }
    return oid;
}

const Queued = struct { time: i64, seq: u64, oid: Oid };

fn newer(_: void, x: Queued, y: Queued) std.math.Order {
    if (x.time != y.time) return std.math.order(y.time, x.time);
    return std.math.order(x.seq, y.seq);
}

fn eqlOpt(a: ?Oid, b: ?Oid) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, &a.?, &b.?);
}

/// The commits that changed `rel`, from `start` (HEAD's when null).
pub fn log(gpa: std.mem.Allocator, repo: *Repo, start: ?Oid, rel: []const u8, opts: Options) Error!Log {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const head = start orelse h: {
        var buf: [512]u8 = undefined;
        break :h ((repo.head(&buf) catch return error.Unreadable).oid) orelse return error.NotFound;
    };
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    defer seen.deinit(gpa);
    var queue: std.PriorityQueue(Queued, void, newer) = .empty;
    defer queue.deinit(gpa);
    var seq: u64 = 0;
    var entries: std.ArrayList(Entry) = .empty;
    try push(gpa, repo, &seen, &queue, &seq, head);
    var looked: u32 = 0;
    var truncated = false;
    while (queue.pop()) |q| {
        if (opts.stop) |s| if (s.load(.monotonic)) return error.Cancelled;
        if (looked >= opts.max_commits) {
            truncated = true;
            break;
        }
        looked += 1;
        const c_obj = blame.readKind(repo, gpa, q.oid, .commit) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue, // a shallow clone's edge
        };
        defer c_obj.deinit(gpa);
        const c = object.Commit.parse(c_obj.data) catch return error.Unreadable;
        const here = try objectAt(repo, gpa, c.tree, rel);
        var parents = c.parents;
        var ps: [16]Oid = undefined;
        var objs: [16]?Oid = undefined;
        var np: usize = 0;
        var tried: usize = 0;
        while (parents.next()) |p| : (tried += 1) {
            if (tried == ps.len) break;
            const p_obj = blame.readKind(repo, gpa, p, .commit) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer p_obj.deinit(gpa);
            ps[np] = p;
            objs[np] = try objectAt(repo, gpa, (object.Commit.parse(p_obj.data) catch return error.Unreadable).tree, rel);
            np += 1;
        }
        const same: ?usize = for (0..np) |k| {
            if (eqlOpt(objs[k], here)) break k;
        } else null;
        if (same) |k| {
            try push(gpa, repo, &seen, &queue, &seq, ps[k]);
            continue;
        }
        for (ps[0..np]) |p| try push(gpa, repo, &seen, &queue, &seq, p);
        // A root commit (or one whose parents are all missing) without
        // the path changed nothing there.
        if (np == 0 and here == null) continue;
        try entries.append(a, .{
            .commit = try blame.infoOf(a, q.oid, c_obj.data, false),
            .before = if (np > 0) objs[0] else null,
            .after = here,
        });
    }
    const out = entries.items;
    return .{ .arena = arena, .entries = out, .truncated = truncated };
}

fn push(gpa: std.mem.Allocator, repo: *Repo, seen: *std.AutoHashMapUnmanaged(Oid, void), queue: *std.PriorityQueue(Queued, void, newer), seq: *u64, oid: Oid) Error!void {
    const gop = try seen.getOrPut(gpa, oid);
    if (gop.found_existing) return;
    const o = blame.readKind(repo, gpa, oid, .commit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // not there: the walk ends here
    };
    defer o.deinit(gpa);
    seq.* += 1;
    try queue.push(gpa, .{ .time = blame.commitTime(o.data), .seq = seq.*, .oid = oid });
}

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false", "-c", "user.name=T", "-c", "user.email=t@t" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| return if (e == error.FileNotFound) null else e;
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn gitDo(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free((try git(dir, args)) orelse return error.SkipZigTest);
}

/// Writes (or with null deletes) `file`, commits all at time `t`.
fn commit(root: []const u8, file: []const u8, data: ?[]const u8, t: *u32, msg: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    if (data) |d| {
        if (std.fs.path.dirname(file)) |p| try dir.createDirPath(testing.io, p);
        try dir.writeFile(testing.io, .{ .sub_path = file, .data = d });
        try gitDo(root, &.{ "add", "-A" });
    } else try gitDo(root, &.{ "rm", "-q", file });
    try commitAll(root, t, msg);
}

fn commitAll(root: []const u8, t: *u32, msg: []const u8) !void {
    var c_buf: [64]u8 = undefined;
    var a_buf: [64]u8 = undefined;
    const c = try std.fmt.bufPrint(&c_buf, "GIT_COMMITTER_DATE={d} +0000", .{t.*});
    const au = try std.fmt.bufPrint(&a_buf, "GIT_AUTHOR_DATE={d} +0000", .{t.*});
    t.* += 10;
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "env", c, au, "git", "-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", msg }, .cwd = .{ .path = root } });
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
}

fn expectAsGit(root: []const u8, rel: []const u8) !void {
    const out = (try git(root, &.{ "log", "--format=%H", "--", if (rel.len == 0) "." else rel })) orelse return error.SkipZigTest;
    defer testing.allocator.free(out);
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var l = try log(testing.allocator, &repo, null, rel, .{});
    defer l.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (l.entries) |e| try got.print(testing.allocator, "{s}\n", .{&object.hex(e.commit.oid)});
    testing.expectEqualStrings(out, got.items) catch |e| {
        std.debug.print("path {s}\n", .{rel});
        return e;
    };
}

test "file history (#578): a file's and a folder's commits, newest first, as git log -- <path>" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commit(root, "a.txt", "1\n", &t, "a");
    try commit(root, "src/b.txt", "1\n", &t, "b");
    try commit(root, "a.txt", "2\n", &t, "a again");
    try commit(root, "src/deep/c.txt", "1\n", &t, "c");
    try commit(root, "src/b.txt", null, &t, "b gone");
    try commit(root, "src/b.txt", "back\n", &t, "b back");
    try commitAll(root, &t, "empty");
    try expectAsGit(root, "a.txt");
    try expectAsGit(root, "src/b.txt");
    try expectAsGit(root, "src");
    try expectAsGit(root, "src/deep");
    try expectAsGit(root, "missing.txt");
}

test "file history (#578): through merges as git simplifies them: a merge the path came through unchanged left out, one that changed it listed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commit(root, "a.txt", "a\nb\nc\n", &t, "base");
    try commit(root, "x.txt", "x\n", &t, "x");
    try gitDo(root, &.{ "checkout", "-q", "-b", "side" });
    try commit(root, "a.txt", "a\nb\nC\n", &t, "side: c");
    try commit(root, "y.txt", "y\n", &t, "side: y");
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try commit(root, "a.txt", "A\nb\nc\n", &t, "main: a");
    try commit(root, "z.txt", "z\n", &t, "main: z");
    {
        var d_buf: [64]u8 = undefined;
        const d = try std.fmt.bufPrint(&d_buf, "GIT_COMMITTER_DATE={d} +0000", .{t});
        t += 10;
        const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "env", d, "git", "-c", "user.name=T", "-c", "user.email=t@t", "merge", "-q", "--no-edit", "side" }, .cwd = .{ .path = root } });
        testing.allocator.free(res.stdout);
        testing.allocator.free(res.stderr);
    }
    try commit(root, "a.txt", "A\nB\nC\n", &t, "after");
    // A side branch touching only y.txt, merged: a.txt's history skips it.
    try gitDo(root, &.{ "checkout", "-q", "-b", "other" });
    try commit(root, "w.txt", "w\n", &t, "other: w");
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try commit(root, "v.txt", "v\n", &t, "main: v");
    try gitDo(root, &.{ "merge", "-q", "--no-edit", "other" });
    for ([_][]const u8{ "a.txt", "y.txt", "w.txt", "x.txt", "" }) |p| try expectAsGit(root, p);
}
