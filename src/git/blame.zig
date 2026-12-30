// SPDX-License-Identifier: MIT

//! `git blame` from scratch (#575): each line of a file at a commit to
//! the commit that last changed it, as git's blame.c walks
//! (https://git-scm.com/docs/git-blame): suspects (a commit, the file's
//! blob there, the lines still to place with their line in that blob)
//! taken newest first by committer time; a parent holding the same blob
//! takes all of them; else each parent in order takes the lines its
//! version has unchanged (`diff.zig`'s hunks, parent against child),
//! and what no parent takes is the suspect's own. A parent without the
//! file takes nothing. Lines from several children of one commit join.
//! Bounded: `Options.max_commits` (past it what's left is blamed on the
//! commits holding it, `boundary`), `stop` (cancelled), a binary file
//! refused.
//!
//! ponytail: renames and copies aren't followed (`-M`, `-C`): a renamed
//! file's lines stop at the rename; whole-file renames are what git
//! follows by default, so those differ.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const diff = @import("diff.zig");
const Oid = object.Oid;

pub const Error = error{ OutOfMemory, Unreadable, Binary, NotFound, Cancelled };

pub const Options = struct {
    /// Commits looked at, at most.
    max_commits: u32 = 20_000,
    /// Set from another thread to stop it.
    stop: ?*const std.atomic.Value(bool) = null,
};

/// A commit a line is blamed on.
pub const Commit = struct {
    oid: Oid,
    author: []const u8 = "",
    email: []const u8 = "",
    /// Seconds since the epoch, and the zone in minutes east.
    time: i64 = 0,
    zone: i32 = 0,
    summary: []const u8 = "",
    /// Its whole message.
    message: []const u8 = "",
    /// The walk stopped here (`max_commits`): its lines may be older.
    boundary: bool = false,
};

/// Each line's commit (an index into `commits`) and its line there
/// (0-based).
pub const Line = struct { commit: u32, orig: u32 };

pub const Blame = struct {
    arena: std.heap.ArenaAllocator,
    lines: []const Line,
    commits: []const Commit,
    /// The text blamed (the file's blob at the start commit).
    text: []const u8,

    pub fn deinit(b: *Blame) void {
        b.arena.deinit();
    }
};

/// A blob holding a NUL in its first bytes isn't blamed, as git's
/// "binary" check.
pub const binary_probe = 8000;

/// A commit's author, email and summary are cut to this many bytes, its
/// message to `max_message` (a hostile repository's are any length).
pub const max_name = 256;
pub const max_message = 8 << 10;

const Place = struct { final: u32, at: u32 };

const Suspect = struct {
    oid: Oid,
    blob: Oid,
    lines: std.ArrayList(Place) = .empty,
    queued: bool = false,
};

const Queued = struct { time: i64, seq: u64, index: u32 };

fn newer(_: void, x: Queued, y: Queued) std.math.Order {
    if (x.time != y.time) return std.math.order(y.time, x.time);
    return std.math.order(x.seq, y.seq);
}

/// The blob at `rel` (`/`-separated) in tree `tree`; null when it isn't
/// a regular file there.
pub fn blobAt(repo: *Repo, gpa: std.mem.Allocator, tree: Oid, rel: []const u8) Error!?Oid {
    var oid = tree;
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
        if (parts.peek() == null) return switch (e.kind() orelse return null) {
            .file, .executable => oid,
            else => null,
        };
    }
    return null;
}

pub fn readKind(repo: *Repo, gpa: std.mem.Allocator, oid: Oid, kind: object.Kind) Error!object.Object {
    const o = (repo.read(gpa, oid) catch return error.Unreadable) orelse return error.Unreadable;
    if (o.kind != kind) {
        o.deinit(gpa);
        return error.Unreadable;
    }
    return o;
}

/// Blames `rel` at commit `start` (HEAD's when null).
pub fn blame(gpa: std.mem.Allocator, repo: *Repo, start: ?Oid, rel: []const u8, opts: Options) Error!Blame {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const head = start orelse h: {
        var buf: [512]u8 = undefined;
        break :h ((repo.head(&buf) catch return error.Unreadable).oid) orelse return error.NotFound;
    };
    const first = try readKind(repo, gpa, head, .commit);
    defer first.deinit(gpa);
    const first_blob = try blobAt(repo, gpa, (object.Commit.parse(first.data) catch return error.Unreadable).tree, rel) orelse return error.NotFound;
    const text_obj = try readKind(repo, gpa, first_blob, .blob);
    defer text_obj.deinit(gpa);
    const text = try a.dupe(u8, text_obj.data);
    if (std.mem.indexOfScalar(u8, text[0..@min(text.len, binary_probe)], 0) != null) return error.Binary;
    const count = lineCount(text);

    var suspects: std.ArrayList(Suspect) = .empty;
    defer {
        for (suspects.items) |*s| s.lines.deinit(gpa);
        suspects.deinit(gpa);
    }
    var by_oid: std.AutoHashMapUnmanaged(Oid, u32) = .empty;
    defer by_oid.deinit(gpa);
    var queue: std.PriorityQueue(Queued, void, newer) = .empty;
    defer queue.deinit(gpa);
    var seq: u64 = 0;

    const lines = try a.alloc(Line, count);
    // Each commit blamed, by suspect index.
    var commit_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer commit_of.deinit(gpa);
    var commits: std.ArrayList(Commit) = .empty;

    try suspects.append(gpa, .{ .oid = head, .blob = first_blob });
    try by_oid.put(gpa, head, 0);
    try suspects.items[0].lines.ensureTotalCapacity(gpa, count);
    for (0..count) |i| suspects.items[0].lines.appendAssumeCapacity(.{ .final = @intCast(i), .at = @intCast(i) });
    try queue.push(gpa, .{ .time = commitTime(first.data), .seq = seq, .index = 0 });
    suspects.items[0].queued = true;

    var looked: u32 = 0;
    while (queue.pop()) |q| {
        if (opts.stop) |s| if (s.load(.monotonic)) return error.Cancelled;
        const si = q.index;
        suspects.items[si].queued = false;
        var mine = suspects.items[si].lines;
        suspects.items[si].lines = .empty;
        defer mine.deinit(gpa);
        if (mine.items.len == 0) continue;
        std.mem.sort(Place, mine.items, {}, byAt);
        const c_obj = try readKind(repo, gpa, suspects.items[si].oid, .commit);
        defer c_obj.deinit(gpa);
        var boundary = looked >= opts.max_commits;
        looked += 1;
        if (!boundary) {
            const c = object.Commit.parse(c_obj.data) catch return error.Unreadable;
            var parents = c.parents;
            var child_text: ?object.Object = null;
            defer if (child_text) |t| t.deinit(gpa);
            // A parent with the same blob takes all (git's first check).
            var same: ?Oid = null;
            var ps: [16]Oid = undefined;
            var pblobs: [16]?Oid = undefined;
            var np: usize = 0;
            // Every parent tried counts, read or not (#575 review): a
            // commit naming many missing ones is still `ps.len` reads.
            var tried: usize = 0;
            while (parents.next()) |p| : (tried += 1) {
                if (tried == ps.len) break;
                if (opts.stop) |st| if (st.load(.monotonic)) return error.Cancelled;
                // A parent not there (a shallow clone's edge) or not
                // readable: this commit is where history stops.
                const p_obj = readKind(repo, gpa, p, .commit) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        boundary = true;
                        continue;
                    },
                };
                defer p_obj.deinit(gpa);
                const pb = try blobAt(repo, gpa, (object.Commit.parse(p_obj.data) catch return error.Unreadable).tree, rel);
                ps[np] = p;
                pblobs[np] = pb;
                np += 1;
                if (same == null) if (pb) |b| if (std.mem.eql(u8, &b, &suspects.items[si].blob)) {
                    same = p;
                };
            }
            if (same) |p| {
                const pi = try suspectOf(gpa, &suspects, &by_oid, p, suspects.items[si].blob);
                try suspects.items[pi].lines.appendSlice(gpa, mine.items);
                try enqueue(gpa, repo, &suspects, &queue, &seq, pi);
                mine.clearRetainingCapacity();
            } else for (ps[0..np], pblobs[0..np]) |p, pb_opt| {
                if (mine.items.len == 0) break;
                const pb = pb_opt orelse continue;
                // A blob that can't be read (past the repository's
                // object cap, damaged) keeps the lines here: a boundary.
                if (child_text == null) child_text = readKind(repo, gpa, suspects.items[si].blob, .blob) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => break,
                };
                const p_text = readKind(repo, gpa, pb, .blob) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                defer p_text.deinit(gpa);
                const hunks = try diff.lines(gpa, p_text.data, child_text.?.data, .{});
                defer gpa.free(hunks);
                const pi = try suspectOf(gpa, &suspects, &by_oid, p, pb);
                // Lines outside every hunk pass to the parent, at their
                // line there; the rest stay.
                var kept: usize = 0;
                var h: usize = 0;
                var shift: i64 = 0;
                for (mine.items) |pl| {
                    while (h < hunks.len and hunks[h].b + hunks[h].b_len <= pl.at and !(hunks[h].b_len == 0 and hunks[h].b > pl.at)) : (h += 1)
                        shift += @as(i64, hunks[h].b_len) - @as(i64, hunks[h].a_len);
                    const inside = h < hunks.len and pl.at >= hunks[h].b and pl.at < hunks[h].b + hunks[h].b_len;
                    if (inside) {
                        mine.items[kept] = pl;
                        kept += 1;
                    } else try suspects.items[pi].lines.append(gpa, .{ .final = pl.final, .at = @intCast(@as(i64, pl.at) - shift) });
                }
                mine.shrinkRetainingCapacity(kept);
                if (suspects.items[pi].lines.items.len > 0) try enqueue(gpa, repo, &suspects, &queue, &seq, pi);
            }
        }
        if (mine.items.len == 0) continue;
        // What's left is this commit's.
        const gop = try commit_of.getOrPut(gpa, si);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(commits.items.len);
            try commits.append(a, try infoOf(a, suspects.items[si].oid, c_obj.data, boundary));
        }
        for (mine.items) |pl| lines[pl.final] = .{ .commit = gop.value_ptr.*, .orig = pl.at };
    }
    return .{ .arena = arena, .lines = lines, .commits = commits.items, .text = text };
}

fn byAt(_: void, x: Place, y: Place) bool {
    return x.at < y.at;
}

fn suspectOf(gpa: std.mem.Allocator, suspects: *std.ArrayList(Suspect), by_oid: *std.AutoHashMapUnmanaged(Oid, u32), oid: Oid, blob: Oid) Error!u32 {
    const gop = try by_oid.getOrPut(gpa, oid);
    if (gop.found_existing) return gop.value_ptr.*;
    gop.value_ptr.* = @intCast(suspects.items.len);
    try suspects.append(gpa, .{ .oid = oid, .blob = blob });
    return gop.value_ptr.*;
}

fn enqueue(gpa: std.mem.Allocator, repo: *Repo, suspects: *std.ArrayList(Suspect), queue: *std.PriorityQueue(Queued, void, newer), seq: *u64, index: u32) Error!void {
    const s = &suspects.items[index];
    if (s.queued) return;
    const o = try readKind(repo, gpa, s.oid, .commit);
    defer o.deinit(gpa);
    seq.* += 1;
    try queue.push(gpa, .{ .time = commitTime(o.data), .seq = seq.*, .index = index });
    s.queued = true;
}

pub fn commitTime(data: []const u8) i64 {
    return object.Commit.time(data) orelse 0;
}

/// Lines as git counts them: each ending at `\n`, a last one without.
pub fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    const n = std.mem.count(u8, text, "\n");
    return if (text[text.len - 1] == '\n') n else n + 1;
}

/// A commit's author line and message, in `a`.
pub fn infoOf(a: std.mem.Allocator, oid: Oid, data: []const u8, boundary: bool) error{OutOfMemory}!Commit {
    var c: Commit = .{ .oid = oid, .boundary = boundary };
    const head_end = std.mem.indexOf(u8, data, "\n\n") orelse data.len;
    var it = std.mem.splitScalar(u8, data[0..head_end], '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "author ")) continue;
        const lt = std.mem.indexOfScalar(u8, line, '<') orelse break;
        const gt = std.mem.lastIndexOfScalar(u8, line, '>') orelse break;
        if (gt < lt) break;
        c.author = try a.dupe(u8, cut(std.mem.trim(u8, line["author ".len..lt], " "), max_name));
        c.email = try a.dupe(u8, cut(line[lt + 1 .. gt], max_name));
        var rest = std.mem.tokenizeScalar(u8, line[gt + 1 ..], ' ');
        c.time = std.fmt.parseInt(i64, rest.next() orelse "0", 10) catch 0;
        const z = rest.next() orelse "+0000";
        if (z.len == 5) {
            const hh = std.fmt.parseInt(i32, z[1..3], 10) catch 0;
            const mm = std.fmt.parseInt(i32, z[3..5], 10) catch 0;
            c.zone = (if (z[0] == '-') @as(i32, -1) else 1) * (hh * 60 + mm);
        }
        break;
    }
    const msg = if (head_end + 2 <= data.len) data[head_end + 2 ..] else "";
    c.message = try a.dupe(u8, cut(msg, max_message));
    c.summary = cut(c.message[0 .. std.mem.indexOfScalar(u8, c.message, '\n') orelse c.message.len], max_name);
    return c;
}

/// `text` cut to at most `max` bytes, not inside a UTF-8 sequence.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false", "-c", "init.defaultBranch=main" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git {s}: {s}\n", .{ args[0], res.stderr });
        testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn gitDo(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free((try git(dir, args)) orelse return error.SkipZigTest);
}

/// Writes `file` and commits it as `who` at time `t` (then one later).
fn commitFile(root: []const u8, file: []const u8, data: ?[]const u8, who: []const u8, t: *u32, msg: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    if (data) |d| {
        try dir.writeFile(testing.io, .{ .sub_path = file, .data = d });
        try gitDo(root, &.{ "add", file });
    } else try gitDo(root, &.{ "rm", "-q", file });
    var c_buf: [64]u8 = undefined;
    var a_buf: [64]u8 = undefined;
    var n_buf: [64]u8 = undefined;
    const c = try std.fmt.bufPrint(&c_buf, "GIT_COMMITTER_DATE={d} +0000", .{t.*});
    const au = try std.fmt.bufPrint(&a_buf, "GIT_AUTHOR_DATE={d} +0130", .{t.*});
    const name = try std.fmt.bufPrint(&n_buf, "user.name={s}", .{who});
    t.* += 10;
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "env", c, au, "git", "-c", name, "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", msg }, .cwd = .{ .path = root } });
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
}

/// Our blame of `file` against `git blame --porcelain`: each line's
/// commit and line there.
fn expectAsGit(root: []const u8, file: []const u8) !void {
    const out = (try git(root, &.{ "blame", "--porcelain", "--diff-algorithm=histogram", "HEAD", "--", file })) orelse return error.SkipZigTest;
    defer testing.allocator.free(out);
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var b = try blame(testing.allocator, &repo, null, file, .{});
    defer b.deinit();
    var it = std.mem.splitScalar(u8, out, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        if (line.len < 41 or line[40] != ' ' or object.parseHex(line[0..40]) == null) continue;
        var words = std.mem.tokenizeScalar(u8, line[41..], ' ');
        const orig = try std.fmt.parseInt(u32, words.next().?, 10);
        const final = try std.fmt.parseInt(u32, words.next().?, 10);
        const ours = b.lines[final - 1];
        try testing.expectEqualStrings(line[0..40], &object.hex(b.commits[ours.commit].oid));
        try testing.expectEqual(orig - 1, ours.orig);
        n += 1;
    }
    try testing.expectEqual(b.lines.len, n);
}

test "blame (#575): each line to the commit that last changed it, as git blame --porcelain says; author, time, zone, summary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commitFile(root, "a.txt", "one\ntwo\nthree\nfour\n", "Ada", &t, "first\n\nbody");
    try commitFile(root, "a.txt", "one\nTWO\nthree\nfour\nfive\n", "Bob", &t, "second");
    try commitFile(root, "b.txt", "x\n", "Cy", &t, "other file");
    try commitFile(root, "a.txt", "zero\none\nTWO\nfour\nfive", "Ada", &t, "third: no newline at the end");
    try expectAsGit(root, "a.txt");
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var b = try blame(testing.allocator, &repo, null, "a.txt", .{});
    defer b.deinit();
    try testing.expectEqual(5, b.lines.len);
    const top = b.commits[b.lines[0].commit];
    try testing.expectEqualStrings("Ada", top.author);
    try testing.expectEqualStrings("t@t", top.email);
    try testing.expectEqualStrings("third: no newline at the end", top.summary);
    try testing.expectEqual(90, top.zone);
    try testing.expectEqualStrings("Bob", b.commits[b.lines[2].commit].author);
    try testing.expectEqualStrings("first", b.commits[b.lines[1].commit].summary);
    try testing.expectError(error.NotFound, blame(testing.allocator, &repo, null, "missing.txt", .{}));
}

test "blame (#575 review): a parent's blob past the repository's object cap leaves the lines with the child, as a boundary; a commit's author, email and message capped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    const big = try testing.allocator.alloc(u8, 5006);
    defer testing.allocator.free(big);
    @memset(big[0..5000], 'x');
    @memcpy(big[5000..], "\nkept\n");
    try commitFile(root, "a.txt", big, "Ada", &t, "big");
    try commitFile(root, "a.txt", "small\nkept\n", "Bob", &t, "small");
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    // Loose objects are zlib'd: the cap is on the inflated size.
    repo.options.max_object = 1000;
    var b = try blame(testing.allocator, &repo, null, "a.txt", .{});
    defer b.deinit();
    try testing.expectEqualStrings("Bob", b.commits[b.lines[0].commit].author);
    try testing.expectEqualStrings("Bob", b.commits[b.lines[1].commit].author);
    const long = try testing.allocator.alloc(u8, 10_000);
    defer testing.allocator.free(long);
    @memset(long, 'n');
    const data = try std.mem.concat(testing.allocator, u8, &.{ "tree 0\nauthor ", long, " <", long, "> -9223372036854775808 +0000\n\n", long, "\n" });
    defer testing.allocator.free(data);
    const c = try infoOf(testing.allocator, @splat(0), data, false);
    defer testing.allocator.free(c.author);
    defer testing.allocator.free(c.email);
    defer testing.allocator.free(c.message);
    try testing.expect(c.author.len <= max_name and c.email.len <= max_name and c.message.len <= max_message and c.summary.len <= max_name);
    try testing.expectEqual(std.math.minInt(i64), c.time);
}

test "blame (#575): in a shallow clone the oldest commit there takes what's older, as a boundary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try tmp.dir.createDirPath(testing.io, "full");
    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full = try std.fmt.bufPrint(&full_buf, "{s}/full", .{base});
    try gitDo(full, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commitFile(full, "a.txt", "one\n", "Ada", &t, "first");
    try commitFile(full, "a.txt", "one\ntwo\n", "Bob", &t, "second");
    var url_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    try gitDo(base, &.{ "clone", "-q", "--depth", "1", try std.fmt.bufPrint(&url_buf, "file://{s}", .{full}), "shallow" });
    var shallow_buf: [std.fs.max_path_bytes]u8 = undefined;
    var repo = (try Repo.discover(testing.allocator, testing.io, try std.fmt.bufPrint(&shallow_buf, "{s}/shallow", .{base}), .{})).?;
    defer repo.deinit();
    var b = try blame(testing.allocator, &repo, null, "a.txt", .{});
    defer b.deinit();
    try testing.expectEqual(2, b.lines.len);
    for (b.lines) |l| {
        try testing.expectEqualStrings("Bob", b.commits[l.commit].author);
        try testing.expect(b.commits[l.commit].boundary);
    }
}

test "blame (#575 review): a commit naming twenty parents not there is a boundary, its lines its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commitFile(root, "a.txt", "one\n", "Ada", &t, "first");
    const tree = (try git(root, &.{ "rev-parse", "HEAD^{tree}" })) orelse return error.SkipZigTest;
    defer testing.allocator.free(tree);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.print(testing.allocator, "tree {s}\n", .{std.mem.trim(u8, tree, "\n")});
    for (0..20) |i| try body.print(testing.allocator, "parent {x:0>40}\n", .{i + 1});
    try body.appendSlice(testing.allocator, "author Eve <e@e> 1700000100 +0000\ncommitter Eve <e@e> 1700000100 +0000\n\nmany\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.txt", .data = body.items });
    const oid = (try git(root, &.{ "hash-object", "-w", "-t", "commit", "--literally", "c.txt" })) orelse return error.SkipZigTest;
    defer testing.allocator.free(oid);
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var b = try blame(testing.allocator, &repo, object.parseHex(oid[0..40]).?, "a.txt", .{});
    defer b.deinit();
    try testing.expectEqualStrings("Eve", b.commits[b.lines[0].commit].author);
    try testing.expect(b.commits[b.lines[0].commit].boundary);
}

test "blame (#575): a merge's lines to the side they came from; a file deleted and added again starts over; CRLF lines; a binary file refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    try commitFile(root, "m.txt", "a\nb\nc\nd\ne\nf\n", "Ada", &t, "base");
    try gitDo(root, &.{ "checkout", "-q", "-b", "side" });
    try commitFile(root, "m.txt", "a\nb\nc\nd\nE side\nf\n", "Bob", &t, "side change");
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try commitFile(root, "m.txt", "A main\nb\nc\nd\ne\nf\n", "Cy", &t, "main change");
    var c_buf: [64]u8 = undefined;
    const c = try std.fmt.bufPrint(&c_buf, "GIT_COMMITTER_DATE={d} +0000", .{t});
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "env", c, "git", "-c", "user.name=M", "-c", "user.email=m@m", "merge", "-q", "--no-edit", "side" }, .cwd = .{ .path = root } });
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    t += 10;
    try expectAsGit(root, "m.txt");
    try commitFile(root, "gone.txt", "old\nlines\n", "Ada", &t, "add");
    try commitFile(root, "gone.txt", null, "Ada", &t, "delete");
    try commitFile(root, "gone.txt", "old\nnew\n", "Bob", &t, "add again");
    try expectAsGit(root, "gone.txt");
    try commitFile(root, "crlf.txt", "a\r\nb\r\n", "Ada", &t, "crlf");
    try commitFile(root, "crlf.txt", "a\r\nB\r\nc\r\n", "Bob", &t, "crlf 2");
    try expectAsGit(root, "crlf.txt");
    try commitFile(root, "bin.dat", "a\x00b\n", "Ada", &t, "binary");
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    try testing.expectError(error.Binary, blame(testing.allocator, &repo, null, "bin.dat", .{}));
    // Past max_commits: what's left is the boundary's.
    var b = try blame(testing.allocator, &repo, null, "m.txt", .{ .max_commits = 0 });
    defer b.deinit();
    try testing.expectEqual(1, b.commits.len);
    try testing.expect(b.commits[0].boundary);
    var stop: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.Cancelled, blame(testing.allocator, &repo, null, "m.txt", .{ .stop = &stop }));
}

test "blame (#575): a long history of edits here and there matches git's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    var rng = std.Random.DefaultPrng.init(575);
    var lines: std.ArrayList(u32) = .empty;
    defer lines.deinit(testing.allocator);
    for (0..20) |i| try lines.append(testing.allocator, @intCast(i));
    var next: u32 = 100;
    for (0..25) |round| {
        // A few lines changed, added, removed.
        for (0..3) |_| {
            const r = rng.random();
            const at = r.uintLessThan(usize, lines.items.len + 1);
            switch (r.uintLessThan(u8, 3)) {
                0 => if (at < lines.items.len) {
                    lines.items[at] = next;
                    next += 1;
                },
                1 => {
                    try lines.insert(testing.allocator, at, next);
                    next += 1;
                },
                else => if (at < lines.items.len and lines.items.len > 2) {
                    _ = lines.orderedRemove(at);
                },
            }
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        for (lines.items) |l| try text.print(testing.allocator, "line {d}\n", .{l});
        var msg: [16]u8 = undefined;
        try commitFile(root, "r.txt", text.items, if (round % 2 == 0) "Ada" else "Bob", &t, try std.fmt.bufPrint(&msg, "r{d}", .{round}));
    }
    try expectAsGit(root, "r.txt");
}
