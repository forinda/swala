// SPDX-License-Identifier: MIT

//! A selection's history (#577), as `git log -L <a>,<b>:<file>`
//! (https://git-scm.com/docs/git-log#Documentation/git-log.txt--Lltstartgtltendgtltfilegt),
//! from scratch on the walk `blame.zig` takes: commits newest first by
//! committer time, each carrying the line ranges it has to explain.
//! A commit whose diff against its parent touches its ranges is listed;
//! its ranges go on to the parent through that diff (lines outside its
//! hunks moved by them, a hunk touching a range bringing its parent's
//! side). A merge with a parent through which the ranges didn't change
//! passes them to that parent alone and isn't listed (TREESAME, as
//! git's history simplification); else it's listed and each parent takes
//! its own. A parent without the file, or a root commit, ends a range:
//! its lines came in there. Bounded as blame (`Options`).
//!
//! ponytail: renames aren't followed (git's `-L` follows none either
//! without `--follow`), and ranges are lines, not funcname regexes.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const diff = @import("diff.zig");
const blame = @import("blame.zig");
const Oid = object.Oid;

pub const Error = blame.Error;
pub const Options = blame.Options;

/// Lines `start` to `end`, 0-based, `end` past the last.
pub const Range = struct { start: u32, end: u32 };

/// A commit that changed the lines, and their ranges in it.
pub const Entry = struct {
    commit: blame.Commit,
    ranges: []const Range,
};

pub const History = struct {
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    entries: []const Entry,

    pub fn deinit(h: *History) void {
        h.arena.deinit();
    }
};

const Node = struct {
    oid: Oid,
    blob: Oid,
    ranges: std.ArrayList(Range) = .empty,
    queued: bool = false,
    /// The parents its ranges went to, in the commit's order.
    parents: std.ArrayList(u32) = .empty,
    /// Its entry when listed.
    entry: ?u32 = null,
};

const Queued = struct { time: i64, seq: u64, index: u32 };

fn newer(_: void, x: Queued, y: Queued) std.math.Order {
    if (x.time != y.time) return std.math.order(y.time, x.time);
    return std.math.order(x.seq, y.seq);
}

/// The history of lines `from`..`to` (0-based, `to` past the last) of
/// `rel` at commit `start` (HEAD's when null).
pub fn history(gpa: std.mem.Allocator, repo: *Repo, start: ?Oid, rel: []const u8, from: u32, to: u32, opts: Options) Error!History {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const head = start orelse h: {
        var buf: [256]u8 = undefined;
        break :h ((repo.head(&buf) catch return error.Unreadable).oid) orelse return error.NotFound;
    };
    var nodes: std.ArrayList(Node) = .empty;
    defer {
        for (nodes.items) |*n| {
            n.ranges.deinit(gpa);
            n.parents.deinit(gpa);
        }
        nodes.deinit(gpa);
    }
    var by_oid: std.AutoHashMapUnmanaged(Oid, u32) = .empty;
    defer by_oid.deinit(gpa);
    var queue: std.PriorityQueue(Queued, void, newer) = .empty;
    defer queue.deinit(gpa);
    var seq: u64 = 0;
    var entries: std.ArrayList(Entry) = .empty;
    {
        const c = try blame.readKind(repo, gpa, head, .commit);
        defer c.deinit(gpa);
        const tree = (object.Commit.parse(c.data) catch return error.Unreadable).tree;
        const b = try blame.blobAt(repo, gpa, tree, rel) orelse return error.NotFound;
        const text = try blame.readKind(repo, gpa, b, .blob);
        defer text.deinit(gpa);
        const n_lines = lineCount(text.data);
        const lo = @min(from, n_lines);
        const hi = @min(@max(lo, to), n_lines);
        if (lo == hi) return .{ .arena = arena, .entries = &.{} };
        const i = try nodeOf(gpa, &nodes, &by_oid, head, b);
        try nodes.items[i].ranges.append(gpa, .{ .start = lo, .end = hi });
        try enqueue(gpa, repo, &nodes, &queue, &seq, i);
    }
    var looked: u32 = 0;
    while (queue.pop()) |q| {
        if (opts.stop) |s| if (s.load(.monotonic)) return error.Cancelled;
        if (looked >= opts.max_commits) break;
        looked += 1;
        const ni = q.index;
        nodes.items[ni].queued = false;
        var mine = nodes.items[ni].ranges;
        nodes.items[ni].ranges = .empty;
        defer mine.deinit(gpa);
        if (mine.items.len == 0) continue;
        normalize(&mine);
        const c_obj = try blame.readKind(repo, gpa, nodes.items[ni].oid, .commit);
        defer c_obj.deinit(gpa);
        const c = object.Commit.parse(c_obj.data) catch return error.Unreadable;
        var parents = c.parents;
        var ps: [16]Oid = undefined;
        var pblobs: [16]?Oid = undefined;
        var np: usize = 0;
        var tried: usize = 0;
        var cut = false;
        while (parents.next()) |p| : (tried += 1) {
            if (tried == ps.len) break;
            const p_obj = blame.readKind(repo, gpa, p, .commit) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    cut = true;
                    continue;
                },
            };
            defer p_obj.deinit(gpa);
            ps[np] = p;
            pblobs[np] = try blame.blobAt(repo, gpa, (object.Commit.parse(p_obj.data) catch return error.Unreadable).tree, rel);
            np += 1;
        }
        // A parent with the same blob: the ranges go there untouched.
        const same = for (ps[0..np], pblobs[0..np]) |p, pb| {
            if (pb) |b| if (std.mem.eql(u8, &b, &nodes.items[ni].blob)) break p;
        } else null;
        if (same) |p| {
            const pi = try nodeOf(gpa, &nodes, &by_oid, p, nodes.items[ni].blob);
            try nodes.items[pi].ranges.appendSlice(gpa, mine.items);
            try edge(gpa, &nodes, ni, pi);
            try enqueue(gpa, repo, &nodes, &queue, &seq, pi);
            continue;
        }
        var touched_all = true;
        if (np > 0) {
            const child = try blame.readKind(repo, gpa, nodes.items[ni].blob, .blob);
            defer child.deinit(gpa);
            // Each parent's mapping first: a merge passes on through
            // one that left the ranges alone.
            var maps: [16]?[]Range = @splat(null);
            defer for (maps) |m| if (m) |r| gpa.free(r);
            var touched: [16]bool = @splat(true);
            for (pblobs[0..np], 0..) |pb_opt, k| {
                const pb = pb_opt orelse continue;
                const p_text = blame.readKind(repo, gpa, pb, .blob) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                defer p_text.deinit(gpa);
                const hunks = try diff.lines(gpa, p_text.data, child.data, .{});
                defer gpa.free(hunks);
                var out: std.ArrayList(Range) = .empty;
                errdefer out.deinit(gpa);
                touched[k] = try mapBack(gpa, hunks, mine.items, &out);
                maps[k] = try out.toOwnedSlice(gpa);
            }
            const quiet: ?usize = if (np > 1) for (0..np) |k| {
                if (!touched[k] and maps[k] != null) break k;
            } else null else null;
            if (quiet) |k| {
                const pi = try nodeOf(gpa, &nodes, &by_oid, ps[k], pblobs[k].?);
                try nodes.items[pi].ranges.appendSlice(gpa, maps[k].?);
                try edge(gpa, &nodes, ni, pi);
                try enqueue(gpa, repo, &nodes, &queue, &seq, pi);
                continue;
            }
            touched_all = false;
            for (0..np) |k| {
                if (touched[k]) touched_all = true;
                const m = maps[k] orelse continue;
                if (m.len == 0) continue;
                const pi = try nodeOf(gpa, &nodes, &by_oid, ps[k], pblobs[k].?);
                try nodes.items[pi].ranges.appendSlice(gpa, m);
                try edge(gpa, &nodes, ni, pi);
                try enqueue(gpa, repo, &nodes, &queue, &seq, pi);
            }
        }
        if (!touched_all or nodes.items[ni].entry != null) continue;
        nodes.items[ni].entry = @intCast(entries.items.len);
        try entries.append(a, .{
            .commit = try blame.infoOf(a, nodes.items[ni].oid, c_obj.data, cut),
            .ranges = try a.dupe(Range, mine.items),
        });
    }
    // Ordered before `arena` is copied out: what it allocates is in it.
    const ordered = try topoOrder(gpa, a, nodes.items, entries.items);
    return .{ .arena = arena, .entries = ordered };
}

fn edge(gpa: std.mem.Allocator, nodes: *std.ArrayList(Node), child: u32, parent: u32) error{OutOfMemory}!void {
    const ps = &nodes.items[child].parents;
    if (std.mem.indexOfScalar(u32, ps.items, parent) == null) try ps.append(gpa, parent);
}

/// The entries in git's topological order (`--topo-order`, which `-L`
/// takes): a commit after all its children, a merge's parents' lines
/// one at a time, its last parent's first (git's stack).
fn topoOrder(gpa: std.mem.Allocator, a: std.mem.Allocator, nodes: []const Node, entries: []const Entry) error{OutOfMemory}![]const Entry {
    const indegree = try gpa.alloc(u32, nodes.len);
    defer gpa.free(indegree);
    @memset(indegree, 0);
    for (nodes) |n| for (n.parents.items) |p| {
        indegree[p] += 1;
    };
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(gpa);
    for (indegree, 0..) |d, i| if (d == 0) try stack.append(gpa, @intCast(i));
    std.mem.reverse(u32, stack.items);
    var out: std.ArrayList(Entry) = try .initCapacity(a, entries.len);
    while (stack.pop()) |i| {
        if (nodes[i].entry) |e| out.appendAssumeCapacity(entries[e]);
        for (nodes[i].parents.items) |p| {
            indegree[p] -= 1;
            if (indegree[p] == 0) try stack.append(gpa, p);
        }
    }
    return out.items;
}

/// The ranges `child` maps to in the parent through `hunks` (parent
/// against child) into `out`; whether any hunk touches them.
fn mapBack(gpa: std.mem.Allocator, hunks: []const diff.Hunk, child: []const Range, out: *std.ArrayList(Range)) error{OutOfMemory}!bool {
    var touched = false;
    for (child) |r| {
        var line = r.start;
        var shift: i64 = 0; // parent line = child line - shift, outside hunks
        var h: usize = 0;
        while (h < hunks.len and hunks[h].b + hunks[h].b_len <= r.start and !(hunks[h].b_len == 0 and hunks[h].b > r.start)) : (h += 1)
            shift += @as(i64, hunks[h].b_len) - @as(i64, hunks[h].a_len);
        while (line < r.end) {
            if (h < hunks.len and hunks[h].b <= line and (hunks[h].b_len > 0 or hunks[h].b > r.start)) {
                const hk = hunks[h];
                // A hunk touching the range: its parent side comes along.
                touched = true;
                if (hk.a_len > 0) try out.append(gpa, .{ .start = hk.a, .end = hk.a + hk.a_len });
                shift += @as(i64, hk.b_len) - @as(i64, hk.a_len);
                line = @max(line, hk.b + hk.b_len);
                h += 1;
                continue;
            }
            const next = if (h < hunks.len) @min(r.end, hunks[h].b) else r.end;
            if (next > line) try out.append(gpa, .{ .start = @intCast(@as(i64, line) - shift), .end = @intCast(@as(i64, next) - shift) });
            line = next;
            if (h < hunks.len and hunks[h].b >= r.end) break;
        }
    }
    normalize(out);
    return touched;
}

/// Sorted, overlapping and adjacent ranges joined, empty ones out.
fn normalize(list: *std.ArrayList(Range)) void {
    std.mem.sort(Range, list.items, {}, struct {
        fn less(_: void, x: Range, y: Range) bool {
            return x.start < y.start;
        }
    }.less);
    var n: usize = 0;
    for (list.items) |r| {
        if (r.end <= r.start) continue;
        if (n > 0 and r.start <= list.items[n - 1].end) {
            list.items[n - 1].end = @max(list.items[n - 1].end, r.end);
        } else {
            list.items[n] = r;
            n += 1;
        }
    }
    list.shrinkRetainingCapacity(n);
}

fn lineCount(text: []const u8) u32 {
    if (text.len == 0) return 0;
    const n = std.mem.count(u8, text, "\n");
    return @intCast(n + @intFromBool(text[text.len - 1] != '\n'));
}

fn nodeOf(gpa: std.mem.Allocator, nodes: *std.ArrayList(Node), by_oid: *std.AutoHashMapUnmanaged(Oid, u32), oid: Oid, blob: Oid) error{OutOfMemory}!u32 {
    const gop = try by_oid.getOrPut(gpa, oid);
    if (gop.found_existing) return gop.value_ptr.*;
    gop.value_ptr.* = @intCast(nodes.items.len);
    try nodes.append(gpa, .{ .oid = oid, .blob = blob });
    return gop.value_ptr.*;
}

fn enqueue(gpa: std.mem.Allocator, repo: *Repo, nodes: *std.ArrayList(Node), queue: *std.PriorityQueue(Queued, void, newer), seq: *u64, index: u32) Error!void {
    const n = &nodes.items[index];
    if (n.queued) return;
    const o = try blame.readKind(repo, gpa, n.oid, .commit);
    defer o.deinit(gpa);
    seq.* += 1;
    try queue.push(gpa, .{ .time = blame.commitTime(o.data), .seq = seq.*, .index = index });
    n.queued = true;
}

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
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

fn commitFile(root: []const u8, data: []const u8, t: *u32, msg: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = data });
    try gitDo(root, &.{ "add", "a.txt" });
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

/// Our history of lines `from`..`to` against `git log -L`'s commits.
fn expectAsGit(root: []const u8, from: u32, to: u32) !void {
    var spec_buf: [64]u8 = undefined;
    const spec = try std.fmt.bufPrint(&spec_buf, "-L{d},{d}:a.txt", .{ from + 1, to });
    const out = (try git(root, &.{ "log", "--format=%H", "--no-patch", "--diff-algorithm=histogram", spec })) orelse return error.SkipZigTest;
    defer testing.allocator.free(out);
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var h = try history(testing.allocator, &repo, null, "a.txt", from, to, .{});
    defer h.deinit();
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    var it = std.mem.tokenizeScalar(u8, out, '\n');
    while (it.next()) |l| try want.print(testing.allocator, "{s}\n", .{l});
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (h.entries) |e| try got.print(testing.allocator, "{s}\n", .{&object.hex(e.commit.oid)});
    testing.expectEqualStrings(want.items, got.items) catch |e| {
        std.debug.print("-L{d},{d}\n", .{ from + 1, to });
        return e;
    };
}

test "line history (#577): the commits that changed lines, newest first, as git log -L lists them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commitFile(root, "a\nb\nc\nd\ne\n", &t, "one");
    try commitFile(root, "a\nB\nc\nd\ne\n", &t, "two");
    try commitFile(root, "x\na\nB\nc\nd\ne\n", &t, "three: a line above");
    try commitFile(root, "x\na\nB\nc\nD\ne\n", &t, "four");
    try commitFile(root, "x\na\nB\nc\nD\ne\nf\n", &t, "five: a line below");
    try expectAsGit(root, 2, 3); // B
    try expectAsGit(root, 4, 5); // D
    try expectAsGit(root, 0, 7); // all
    try expectAsGit(root, 6, 7); // f
}

test "line history (#577): random edits, any range, as git log -L" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var prng: std.Random.DefaultPrng = .init(577);
    const r = prng.random();
    var lines: std.ArrayList(u32) = .empty;
    defer lines.deinit(testing.allocator);
    for (0..12) |i| try lines.append(testing.allocator, @intCast(i));
    var next: u32 = 100;
    var t: u32 = 1_700_000_000;
    for (0..25) |_| {
        // An edit: change, insert or delete a line or two.
        const at = r.uintLessThan(usize, lines.items.len);
        switch (r.uintLessThan(u8, 3)) {
            0 => lines.items[at] = next,
            1 => try lines.insert(testing.allocator, at, next),
            else => if (lines.items.len > 4) {
                _ = lines.orderedRemove(at);
            },
        }
        next += 1;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        for (lines.items) |l| try text.print(testing.allocator, "line {d}\n", .{l});
        try commitFile(root, text.items, &t, "edit");
    }
    const n: u32 = @intCast(lines.items.len);
    for (0..12) |_| {
        const from = r.uintLessThan(u32, n);
        const to = from + 1 + r.uintLessThan(u32, @min(4, n - from));
        try expectAsGit(root, from, to);
    }
}

test "line history (#577): through merges, each side's changes to the lines, as git log -L" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commitFile(root, "a\nb\nc\nd\ne\nf\n", &t, "base");
    try gitDo(root, &.{ "checkout", "-q", "-b", "side" });
    try commitFile(root, "a\nb\nc\nd\nE\nf\n", &t, "side: e");
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try commitFile(root, "A\nb\nc\nd\ne\nf\n", &t, "main: a");
    var env_buf: [64]u8 = undefined;
    const date = try std.fmt.bufPrint(&env_buf, "GIT_COMMITTER_DATE={d} +0000", .{t});
    t += 10;
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "env", date, "git", "-c", "user.name=T", "-c", "user.email=t@t", "merge", "-q", "--no-edit", "side" }, .cwd = .{ .path = root } });
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
    // Both sides' lines, each side's own, and one neither touched.
    try expectAsGit(root, 0, 1);
    try expectAsGit(root, 4, 5);
    try expectAsGit(root, 0, 6);
    try expectAsGit(root, 2, 3);
    // A merge that changed the lines itself (a conflict resolved).
    try gitDo(root, &.{ "checkout", "-q", "-b", "two", "HEAD~1" });
    try commitFile(root, "A\nb\nC2\nd\nE\nf\n", &t, "two: c");
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try commitFile(root, "A\nb\nC1\nd\nE\nf\n", &t, "main: c");
    _ = git(root, &.{ "-c", "user.name=T", "-c", "user.email=t@t", "merge", "-q", "two" }) catch {};
    try commitFile(root, "A\nb\nC3\nd\nE\nf\n", &t, "resolved");
    try expectAsGit(root, 2, 3);
    try expectAsGit(root, 0, 6);
}
