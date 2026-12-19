// SPDX-License-Identifier: MIT

//! Writing a pack to send (#452, https://git-scm.com/docs/pack-format,
//! as `git pack-objects --revs` does with `<tips> ^<haves>`): the commits
//! reachable from the tips and not from the haves, walked from scratch;
//! their trees and blobs, less those of the boundary commits' trees (the
//! uninteresting parents' trees, which the other side has: what
//! `rev-list --objects` leaves out too); each object whole, zlib-deflated,
//! under its type and size, then the pack's SHA-1.
//!
//! The haves are what the remote advertised that we have: every commit
//! reachable from them is walked to know what not to send.
// ponytail: no deltas (against each other or the remote's objects, a
// thin pack): packs are bigger than git's; the haves' history walked
// whole (git walks by date and stops early: `refs.apart`'s walk);
// annotated tags pushed aren't followed to their targets.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const index_pack = @import("index_pack.zig");

const Oid = object.Oid;

pub const Error = Repo.Error || error{
    /// An object the walk needs isn't in the repository.
    Missing,
};

/// At most this many objects in a pack.
pub const max_objects = 1 << 24;

/// The objects to send for `tips` when the other side has `haves`, in
/// the order written: commits newest first, then each one's tree and
/// what's under it.
pub fn objects(gpa: std.mem.Allocator, repo: *Repo, tips: []const Oid, haves: []const Oid) Error![]Oid {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Every commit the other side has.
    var theirs: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    var stack: std.ArrayList(Oid) = .empty;
    for (haves) |h| if (try repo.has(h)) try stack.append(a, h);
    while (stack.pop()) |oid| {
        if ((try theirs.getOrPut(a, oid)).found_existing) continue;
        const commit = (try peeledCommit(a, repo, oid, null)) orelse continue;
        var parents = commit.commit.parents;
        while (parents.next()) |p| if (!theirs.contains(p) and try repo.has(p)) try stack.append(a, p);
    }
    // Ours: the commits not theirs, and where they meet (the boundary).
    var sent: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    var out: std.ArrayList(Oid) = .empty;
    errdefer out.deinit(gpa);
    var commits: std.ArrayList(Oid) = .empty;
    var trees: std.ArrayList(Oid) = .empty;
    var boundary: std.ArrayList(Oid) = .empty;
    for (tips) |t| try stack.append(a, t);
    while (stack.pop()) |oid| {
        if (theirs.contains(oid) or sent.contains(oid)) continue;
        // A tag pushed: the tag, then what it points at.
        var tags: std.ArrayList(Oid) = .empty;
        const got = (try peeledCommit(a, repo, oid, &tags)) orelse return error.Missing;
        for (tags.items) |t| if (!(try sent.getOrPut(a, t)).found_existing) try out.append(gpa, t);
        if (theirs.contains(got.oid) or (try sent.getOrPut(a, got.oid)).found_existing) continue;
        try commits.append(a, got.oid);
        try trees.append(a, got.commit.tree);
        var parents = got.commit.parents;
        while (parents.next()) |p| {
            if (theirs.contains(p)) try boundary.append(a, p) else try stack.append(a, p);
        }
        if (out.items.len + commits.items.len > max_objects) return error.TooLarge;
    }
    // What the boundary's trees hold is theirs.
    var skip: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (boundary.items) |b| {
        const got = (try peeledCommit(a, repo, b, null)) orelse continue;
        try walkTree(a, repo, got.commit.tree, &skip, null, gpa);
    }
    try out.appendSlice(gpa, commits.items);
    var shown = skip;
    for (trees.items) |t| try walkTree(a, repo, t, &shown, &out, gpa);
    if (out.items.len > max_objects) return error.TooLarge;
    return out.toOwnedSlice(gpa);
}

const Peeled = struct { oid: Oid, commit: object.Commit };

/// `oid` read as a commit, through any tags (each added to `tags`); null
/// when it's not a commit or isn't there.
fn peeledCommit(a: std.mem.Allocator, repo: *Repo, start: Oid, tags: ?*std.ArrayList(Oid)) Error!?Peeled {
    var oid = start;
    for (0..8) |_| {
        const o = (try repo.read(a, oid)) orelse return null;
        switch (o.kind) {
            .commit => return .{ .oid = oid, .commit = try object.Commit.parse(o.data) },
            .tag => {
                if (tags) |t| try t.append(a, oid);
                oid = (try object.Tag.parse(o.data)).object;
            },
            else => return null,
        }
    }
    return null;
}

/// Every tree and blob under `root` not in `seen`, each added to it (and
/// to `out` when given), in the order met.
fn walkTree(a: std.mem.Allocator, repo: *Repo, root: Oid, seen: *std.AutoHashMapUnmanaged(Oid, void), out: ?*std.ArrayList(Oid), gpa: std.mem.Allocator) Error!void {
    if ((try seen.getOrPut(a, root)).found_existing) return;
    if (out) |o| try o.append(gpa, root);
    var stack: std.ArrayList(Oid) = .empty;
    try stack.append(a, root);
    while (stack.pop()) |t| {
        // Each tree let go once its entries are seen: the ids are kept,
        // not every listing read (#469).
        const tree = (try repo.read(gpa, t)) orelse return error.Missing;
        defer tree.deinit(gpa);
        if (tree.kind != .tree) return error.Malformed;
        var it: object.TreeIterator = .init(tree.data);
        while (try it.next()) |e| {
            const kind = e.kind() orelse return error.Malformed;
            if (kind == .submodule) continue; // another repository's commit
            if ((try seen.getOrPut(a, e.oid)).found_existing) continue;
            if (out) |o| try o.append(gpa, e.oid);
            if (kind == .tree) try stack.append(a, e.oid);
        }
        if (out) |o| if (o.items.len > max_objects) return error.TooLarge;
    }
}

/// The pack of `list`, appended to `out`.
pub fn write(gpa: std.mem.Allocator, repo: *Repo, list: []const Oid, out: *std.ArrayList(u8)) Error!void {
    if (list.len > max_objects) return error.TooLarge;
    const start = out.items.len;
    try out.appendSlice(gpa, "PACK\x00\x00\x00\x02");
    var count: [4]u8 = undefined;
    std.mem.writeInt(u32, &count, @intCast(list.len), .big);
    try out.appendSlice(gpa, &count);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    for (list) |oid| {
        const o = (try repo.read(gpa, oid)) orelse return error.Missing;
        defer o.deinit(gpa);
        index_pack.appendHeader(gpa, out, @backingInt(o.kind), o.data.len) catch return error.OutOfMemory;
        try deflate(gpa, window, o.data, out);
    }
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.items[start..], &sum, .{});
    try out.appendSlice(gpa, &sum);
}

/// `data` zlib-deflated onto `out`.
fn deflate(gpa: std.mem.Allocator, window: []u8, data: []const u8, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    try out.ensureUnusedCapacity(gpa, data.len / 2 + 64);
    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, out);
    defer out.* = aw.toArrayList();
    var c = std.compress.flate.Compress.init(&aw.writer, window, .zlib, .fastest) catch return error.OutOfMemory;
    c.writer.writeAll(data) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
}

const testing = std.testing;

fn runOut(dir: []const u8, args: []const []const u8, stdin: ?[]const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var child = std.process.spawn(testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir }, .stdin = if (stdin != null) .pipe else .ignore, .stdout = .pipe, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    if (stdin) |data| {
        var wb: [4096]u8 = undefined;
        var w = child.stdin.?.writerStreaming(testing.io, &wb);
        try w.interface.writeAll(data);
        try w.interface.flush();
        child.stdin.?.close(testing.io);
        child.stdin = null;
    }
    var buf: [4096]u8 = undefined;
    var r = child.stdout.?.readerStreaming(testing.io, &buf);
    const out = try r.interface.allocRemaining(testing.allocator, .limited(1 << 24));
    errdefer testing.allocator.free(out);
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
    return out;
}

fn git(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free(try runOut(dir, args, null));
}

fn revParse(dir: []const u8, name: []const u8) !Oid {
    const out = try runOut(dir, &.{ "rev-parse", name }, null);
    defer testing.allocator.free(out);
    return object.parseHex(std.mem.trimEnd(u8, out, "\n")) orelse error.GitFailed;
}

test "the objects of tips ^haves are rev-list --objects's; the pack indexes in git and fscks where the haves are" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a", .{root});
    try tmp.dir.createDirPath(testing.io, "a/sub");
    try git(a, &.{ "init", "-q" });
    // History with a merge, a folder, a file kept as it was, an
    // executable and a link.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/keep", .data = "same\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/sub/x", .data = "1\n" });
    try git(a, &.{ "add", "." });
    try git(a, &.{ "commit", "-q", "-m", "one" });
    try git(a, &.{ "branch", "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/sub/x", .data = "2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/run", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(testing.io, "keep", "a/link", .{});
    // Past deflate's window, varied enough not to shrink to nothing.
    const big = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(big);
    for (big, 0..) |*c, i| c.* = @truncate((i * 7919) >> 5);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/big", .data = big });
    try git(a, &.{ "add", "." });
    try git(a, &.{ "commit", "-q", "-m", "two" });
    try git(a, &.{ "checkout", "-q", "-b", "side", "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/side", .data = "s\n" });
    try git(a, &.{ "add", "." });
    try git(a, &.{ "commit", "-q", "-m", "side" });
    try git(a, &.{ "checkout", "-q", "main" });
    try git(a, &.{ "merge", "-q", "--no-edit", "side" });
    const tip = try revParse(a, "main");
    const have = try revParse(a, "old");
    var repo = (try Repo.discover(testing.allocator, testing.io, a, .{})).?;
    defer repo.deinit();
    for ([_][]const Oid{ &.{have}, &.{} }) |haves| {
        const list = try objects(testing.allocator, &repo, &.{tip}, haves);
        defer testing.allocator.free(list);
        const want = try runOut(a, if (haves.len > 0) &.{ "rev-list", "--objects", "main", "^old" } else &.{ "rev-list", "--objects", "main" }, null);
        defer testing.allocator.free(want);
        try testing.expectEqual(std.mem.count(u8, want, "\n"), list.len);
        for (list) |oid| try testing.expect(std.mem.indexOf(u8, want, &object.hex(oid)) != null);
    }
    // Into a bare repository holding only `old`: indexed by git, fsck'd.
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const b = try std.fmt.bufPrint(&bb, "{s}/b.git", .{root});
    try git(root, &.{ "clone", "-q", "--bare", "--single-branch", "--branch", "old", a, b });
    const list = try objects(testing.allocator, &repo, &.{tip}, &.{have});
    defer testing.allocator.free(list);
    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(testing.allocator);
    try write(testing.allocator, &repo, list, &pack);
    testing.allocator.free(try runOut(b, &.{ "index-pack", "--stdin", "--strict" }, pack.items));
    try git(b, &.{ "update-ref", "refs/heads/main", &object.hex(tip) });
    try git(b, &.{ "fsck", "--strict", "--no-progress" });
    // Nothing new: an empty pack, which git takes too.
    const none = try objects(testing.allocator, &repo, &.{have}, &.{tip});
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}
