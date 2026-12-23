// SPDX-License-Identifier: MIT

//! Writing git (#202), from scratch as the reading is: blobs as loose
//! objects (https://git-scm.com/book/en/v2/Git-Internals-Git-Objects:
//! `blob <size>\0` and the bytes, zlib-compressed, at
//! `objects/<2 hex>/<38 hex>`) and the index
//! (https://git-scm.com/docs/index-format) in the version it was read in,
//! written to `index.lock` (created exclusively, as git does: a second
//! writer is refused) and renamed into place, so a crash mid-write leaves
//! the index as it was.
//!
//! `stage` puts a path's new content in the index: the blob written, the
//! stage-0 entry replaced (conflict stages dropped, as `git add` does)
//! or added in order; `unstage` puts HEAD's blob back, or takes the entry
//! out when HEAD has none. An entry written this way has no stat data
//! (zeros), so git hashes the file to compare it until it refreshes the
//! index: never wrongly clean.
// ponytail: the index's extensions are dropped when it is written: they
// are all optional ones (an uppercase first letter: the cache tree,
// resolve-undo, the untracked cache, fsmonitor), which git rebuilds.
// A split or sparse index (#329) is written back whole: no `link` to a
// shared index, its sparse folders as their files (skip-worktree); git
// reads that as it is, and splits it or makes it sparse again on its
// next write where `core.splitIndex` or `index.sparse` is set. Objects are
// written with stored (uncompressed) deflate blocks: valid zlib, as big
// as the content; `git gc` packs them.

const std = @import("std");
const object = @import("object.zig");
const index = @import("index.zig");
const Repo = @import("Repo.zig");

pub const Error = error{
    /// Another writer holds `index.lock`.
    Locked,
    /// A file couldn't be written or renamed.
    Unwritable,
    /// The index or HEAD couldn't be read.
    Unreadable,
    /// The path's index entry isn't the one the change was made against.
    Changed,
} || std.mem.Allocator.Error;

/// What a path's index entry must be for a write to go ahead: anything,
/// or the stage-0 entry the change was worked out against, its blob and
/// mode (null: none).
pub const Base = union(enum) {
    any,
    entry: ?Seen,

    pub const Seen = struct { oid: object.Oid, mode: u32 };
};

/// `data` as a zlib stream of stored deflate blocks (RFC 1950, 1951 §3.2.4).
pub fn zlibStored(gpa: std.mem.Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    const blocks = @max(1, (data.len + 0xffff - 1) / 0xffff);
    const out = try gpa.alloc(u8, 2 + blocks * 5 + data.len + 4);
    out[0] = 0x78;
    out[1] = 0x01;
    var pos: usize = 2;
    var at: usize = 0;
    for (0..blocks) |b| {
        const n: u16 = @intCast(@min(0xffff, data.len - at));
        out[pos] = if (b == blocks - 1) 1 else 0;
        std.mem.writeInt(u16, out[pos + 1 ..][0..2], n, .little);
        std.mem.writeInt(u16, out[pos + 3 ..][0..2], ~n, .little);
        @memcpy(out[pos + 5 ..][0..n], data[at..][0..n]);
        pos += 5 + @as(usize, n);
        at += n;
    }
    std.mem.writeInt(u32, out[pos..][0..4], std.hash.Adler32.hash(data), .big);
    return out;
}

/// Writes a blob of `data` as a loose object (left as it is when there);
/// its id.
pub fn writeBlob(r: *Repo, data: []const u8) Error!object.Oid {
    return writeObject(r, .blob, data);
}

/// Writes `data` as a loose object of `kind` (#328: trees and commits
/// too), left as it is when there; its id.
pub fn writeObject(r: *Repo, kind: object.Kind, data: []const u8) Error!object.Oid {
    const oid = object.hash(kind, data);
    const hex = object.hex(oid);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&buf, "{s}/objects/{s}", .{ r.common_dir, hex[0..2] }) catch return error.Unwritable;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, hex[2..] }) catch return error.Unwritable;
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(r.io, path, .{})) |_| return oid else |_| {}
    cwd.createDirPath(r.io, dir) catch return error.Unwritable;
    var head: [32]u8 = undefined;
    const header = std.fmt.bufPrint(&head, "{s} {d}\x00", .{ kind.name(), data.len }) catch unreachable;
    const raw = try r.gpa.alloc(u8, header.len + data.len);
    defer r.gpa.free(raw);
    @memcpy(raw[0..header.len], header);
    @memcpy(raw[header.len..], data);
    const z = try zlibStored(r.gpa, raw);
    defer r.gpa.free(z);
    // A name of this write's own: one left by a write that stopped is
    // never taken for the object.
    var rand: [8]u8 = undefined;
    r.io.random(&rand);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}/tmp_obj_{x}", .{ dir, rand }) catch return error.Unwritable;
    // Read-only, as git writes objects (where files have modes).
    const ro: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(0o444) else .default_file;
    cwd.writeFile(r.io, .{ .sub_path = tmp, .data = z, .flags = .{ .exclusive = true, .permissions = ro } }) catch {
        cwd.deleteFile(r.io, tmp) catch {};
        return error.Unwritable;
    };
    cwd.rename(tmp, cwd, path, r.io) catch {
        cwd.deleteFile(r.io, tmp) catch {};
        // Another writer of the same object: theirs stands.
        if (cwd.access(r.io, path, .{})) |_| return oid else |_| {}
        return error.Unwritable;
    };
    return oid;
}

/// An index's bytes: `entries` (sorted by path, then stage) in `wanted`
/// (2 to 4; 3 at least when an entry has extended flags), no
/// extensions, the SHA-1 after.
pub fn encodeIndex(gpa: std.mem.Allocator, wanted: u32, entries: []const index.Entry) error{OutOfMemory}![]u8 {
    // Extended flags need version 3: raised to it, as git does.
    var version = wanted;
    if (version < 3) for (entries) |e| if (e.skip_worktree or e.intent_to_add) {
        version = 3;
        break;
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "DIRC");
    try be32(gpa, &out, version);
    try be32(gpa, &out, @intCast(entries.len));
    var prev: []const u8 = "";
    for (entries) |e| {
        const start = out.items.len;
        for ([_]u32{ e.ctime_s, e.ctime_ns, e.mtime_s, e.mtime_ns, e.dev, e.ino, e.mode, e.uid, e.gid, e.size }) |x| try be32(gpa, &out, x);
        try out.appendSlice(gpa, &e.oid);
        const extended = version >= 3 and (e.skip_worktree or e.intent_to_add);
        var flags: u16 = @intCast(@min(e.path.len, 0xfff));
        flags |= @as(u16, e.stage) << 12;
        if (e.assume_valid) flags |= 0x8000;
        if (extended) flags |= 0x4000;
        var f: [2]u8 = undefined;
        std.mem.writeInt(u16, &f, flags, .big);
        try out.appendSlice(gpa, &f);
        if (extended) {
            var x: u16 = 0;
            if (e.skip_worktree) x |= 0x4000;
            if (e.intent_to_add) x |= 0x2000;
            std.mem.writeInt(u16, &f, x, .big);
            try out.appendSlice(gpa, &f);
        }
        if (version == 4) {
            var common: usize = 0;
            while (common < prev.len and common < e.path.len and prev[common] == e.path[common]) common += 1;
            try varint(gpa, &out, prev.len - common);
            try out.appendSlice(gpa, e.path[common..]);
            try out.append(gpa, 0);
        } else {
            try out.appendSlice(gpa, e.path);
            const size = std.mem.alignForward(usize, out.items.len + 1 - start, 8);
            try out.appendNTimes(gpa, 0, start + size - out.items.len);
        }
        prev = e.path;
    }
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.items, &sum, .{});
    try out.appendSlice(gpa, &sum);
    return out.toOwnedSlice(gpa);
}

fn be32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), x: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, x, .big);
    try out.appendSlice(gpa, &b);
}

/// The offset-delta varint `index.zig` reads (each continuation adds 1).
fn varint(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: usize) !void {
    var buf: [16]u8 = undefined;
    var pos: usize = buf.len - 1;
    var v = value;
    buf[pos] = @intCast(v & 0x7f);
    v >>= 7;
    while (v != 0) {
        v -= 1;
        pos -= 1;
        buf[pos] = @intCast(0x80 | (v & 0x7f));
        v >>= 7;
    }
    try out.appendSlice(gpa, buf[pos..]);
}

/// Writes the index: `index.lock` created exclusively, written whole,
/// renamed over `index`.
pub fn writeIndex(r: *Repo, version: u32, entries: []const index.Entry) Error!void {
    var lock = try Lock.take(r);
    defer lock.drop(r);
    try lock.commit(r, version, entries);
}

/// `index.lock`, held from before the index is read until the new one
/// is renamed over it, so no other writer's change in between is lost.
pub const Lock = struct {
    file: std.Io.File,
    lock_buf: [std.fs.max_path_bytes]u8 = undefined,
    lock_len: usize = 0,
    done: bool = false,

    pub fn take(r: *Repo) Error!Lock {
        var l: Lock = .{ .file = undefined };
        const lock = std.fmt.bufPrint(&l.lock_buf, "{s}/index.lock", .{r.git_dir}) catch return error.Unwritable;
        l.lock_len = lock.len;
        l.file = std.Io.Dir.cwd().createFile(r.io, lock, .{ .exclusive = true }) catch |e| return switch (e) {
            error.PathAlreadyExists => error.Locked,
            else => error.Unwritable,
        };
        return l;
    }

    /// `entries` written to the lock and renamed over the index.
    pub fn commit(l: *Lock, r: *Repo, version: u32, entries: []const index.Entry) Error!void {
        const bytes = try encodeIndex(r.gpa, version, entries);
        defer r.gpa.free(bytes);
        l.file.writePositionalAll(r.io, bytes, 0) catch return error.Unwritable;
        l.file.sync(r.io) catch return error.Unwritable;
        l.file.close(r.io);
        l.done = true;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/index", .{r.git_dir}) catch return error.Unwritable;
        const cwd = std.Io.Dir.cwd();
        cwd.rename(l.lock_buf[0..l.lock_len], cwd, path, r.io) catch {
            cwd.deleteFile(r.io, l.lock_buf[0..l.lock_len]) catch {};
            return error.Unwritable;
        };
    }

    /// Let go without writing (after `commit`, nothing left to do).
    pub fn drop(l: *Lock, r: *Repo) void {
        if (l.done) return;
        l.file.close(r.io);
        std.Io.Dir.cwd().deleteFile(r.io, l.lock_buf[0..l.lock_len]) catch {};
        l.done = true;
    }
};

/// The index as read, or an empty version-2 one when there's none.
fn current(r: *Repo) Error!index.Index {
    return (r.readIndex(r.gpa) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    }) orelse .{ .version = 2, .entries = &.{}, .arena = .init(r.gpa) };
}

/// `path`'s staged content made `data` (a blob written; mode 0o100644 or
/// 0o100755 for `executable`), its conflict stages dropped.
pub fn stage(r: *Repo, path: []const u8, data: []const u8, executable: bool) Error!void {
    return stageOver(r, path, data, executable, .any);
}

/// `stage`, only when `path`'s entry is still `base` (else `Changed`).
pub fn stageOver(r: *Repo, path: []const u8, data: []const u8, executable: bool, base: Base) Error!void {
    const oid = try writeBlob(r, data);
    const mode: u32 = if (executable) 0o100755 else 0o100644;
    const entry: index.Entry = .{ .ctime_s = 0, .ctime_ns = 0, .mtime_s = 0, .mtime_ns = 0, .dev = 0, .ino = 0, .mode = mode, .uid = 0, .gid = 0, .size = @truncate(data.len), .oid = oid, .stage = 0, .assume_valid = false, .skip_worktree = false, .intent_to_add = false, .path = path };
    try replace(r, path, entry, base);
}

/// `path`'s staged content put back to HEAD's (`head`: its blob and mode
/// there), or its entry taken out when HEAD has none.
pub fn unstage(r: *Repo, path: []const u8, head: ?Head) Error!void {
    return unstageOver(r, path, head, .any);
}

pub const Head = struct { oid: object.Oid, mode: u32, size: u32 };

/// `unstage`, only when `path`'s entry is still `base` (else `Changed`).
pub fn unstageOver(r: *Repo, path: []const u8, head: ?Head, base: Base) Error!void {
    const h = head orelse return replace(r, path, null, base);
    const entry: index.Entry = .{ .ctime_s = 0, .ctime_ns = 0, .mtime_s = 0, .mtime_ns = 0, .dev = 0, .ino = 0, .mode = h.mode, .uid = 0, .gid = 0, .size = h.size, .oid = h.oid, .stage = 0, .assume_valid = false, .skip_worktree = false, .intent_to_add = false, .path = path };
    try replace(r, path, entry, base);
}

/// The index with `path`'s entries replaced by `entry` (none: removed),
/// kept in order, written: read, checked against `base` and written
/// under one lock. An entry put in takes the place of entries a file
/// can't stand beside, as `git add` does: a file named as one of its
/// folders (`a` for `a/x`), and those below it as a folder (`a/x` for
/// `a`).
fn replace(r: *Repo, path: []const u8, entry: ?index.Entry, base: Base) Error!void {
    var lock = try Lock.take(r);
    defer lock.drop(r);
    var x = try current(r);
    defer x.deinit();
    switch (base) {
        .any => {},
        .entry => |want| {
            var have: ?Base.Seen = null;
            for (x.entries) |e| if (e.stage == 0 and std.mem.eql(u8, e.path, path)) {
                have = .{ .oid = e.oid, .mode = e.mode };
            };
            const same = if (have) |h| (if (want) |w| std.mem.eql(u8, &h.oid, &w.oid) and h.mode == w.mode else false) else want == null;
            if (!same) return error.Changed;
        },
    }
    var list: std.ArrayList(index.Entry) = .empty;
    defer list.deinit(r.gpa);
    try list.ensureTotalCapacity(r.gpa, x.entries.len + 1);
    var placed = entry == null;
    for (x.entries) |e| {
        const order = std.mem.order(u8, e.path, path);
        if (order == .eq) continue;
        if (entry != null and (below(path, e.path) or below(e.path, path))) continue;
        if (order == .gt and !placed) {
            list.appendAssumeCapacity(entry.?);
            placed = true;
        }
        list.appendAssumeCapacity(e);
    }
    if (!placed) list.appendAssumeCapacity(entry.?);
    try lock.commit(r, x.version, list.items);
}

/// Whether `path` is below the folder `dir` (`a/x` below `a`).
fn below(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and path[dir.len] == '/' and std.mem.startsWith(u8, path, dir);
}

const testing = std.testing;

test "zlib stored blocks read back by git's inflate, empty and past one block" {
    const inflate = @import("zui").media.inflate;
    for ([_]usize{ 0, 1, 0xffff, 0xffff + 1, 3 * 0xffff + 7 }) |n| {
        const data = try testing.allocator.alloc(u8, n);
        defer testing.allocator.free(data);
        for (data, 0..) |*c, i| c.* = @truncate(i * 7);
        const z = try zlibStored(testing.allocator, data);
        defer testing.allocator.free(z);
        const back = try inflate.zlib(testing.allocator, z, n + 1);
        defer testing.allocator.free(back);
        try testing.expectEqualSlices(u8, data, back);
    }
}

test "an index encoded reads back the same, versions 2 to 4" {
    const e = struct {
        fn of(path: []const u8, s: u2, skip: bool) index.Entry {
            return .{ .ctime_s = 1, .ctime_ns = 2, .mtime_s = 3, .mtime_ns = 4, .dev = 5, .ino = 6, .mode = 0o100644, .uid = 7, .gid = 8, .size = 9, .oid = @splat(@truncate(path.len)), .stage = s, .assume_valid = false, .skip_worktree = skip, .intent_to_add = false, .path = path };
        }
    }.of;
    const long: [5000]u8 = @splat('z'); // past the 12 bits a length fits in
    const entries = [_]index.Entry{ e("a", 0, false), e("dir/b.zig", 1, false), e("dir/b.zig", 2, false), e("dir/bc", 0, true), e(&long, 0, false) };
    for ([_]u32{ 2, 3, 4 }) |v| {
        const bytes = try encodeIndex(testing.allocator, v, if (v == 2) &.{ entries[0], entries[1], entries[2], entries[4] } else &entries);
        defer testing.allocator.free(bytes);
        var back = try index.Index.parse(testing.allocator, bytes);
        defer back.deinit();
        try testing.expectEqual(v, back.version);
        const want: []const index.Entry = if (v == 2) &.{ entries[0], entries[1], entries[2], entries[4] } else &entries;
        try testing.expectEqual(want.len, back.entries.len);
        for (want, back.entries) |a, b| {
            try testing.expectEqualStrings(a.path, b.path);
            try testing.expectEqual(a.stage, b.stage);
            try testing.expectEqual(a.skip_worktree, b.skip_worktree);
            try testing.expectEqual(a.mtime_ns, b.mtime_ns);
            try testing.expectEqualSlices(u8, &a.oid, &b.oid);
        }
    }
}

/// Runs git in `dir` (null: not installed, the test skipped); its stdout.
fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git {s}: {s}\n", .{ args[0], res.stderr });
        return error.GitFailed;
    }
    return res.stdout;
}

test "staged by swala, git agrees: git status and git diff --cached; unstaged back to HEAD; a held lock refused, the index as it was" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "b\n" });
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-q", "-m", "first" } }) |args| testing.allocator.free((try git(root, args)).?);
    // The work tree: a.txt changed twice; only the first change staged.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "ONE\ntwo\nthree\n" });
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    try stage(&r, "a.txt", "ONE\ntwo\n", false);
    // And a new file staged, sorted in.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "0new.txt", .data = "new\n" });
    try stage(&r, "0new.txt", "new\n", false);
    const status = (try git(root, &.{ "status", "--porcelain" })).?;
    defer testing.allocator.free(status);
    try testing.expectEqualStrings("A  0new.txt\nMM a.txt\n", status);
    const cached = (try git(root, &.{ "diff", "--cached", "--no-color", "a.txt" })).?;
    defer testing.allocator.free(cached);
    try testing.expect(std.mem.indexOf(u8, cached, "-one\n+ONE\n") != null);
    try testing.expect(std.mem.indexOf(u8, cached, "three") == null);
    // fsck finds the blobs whole.
    testing.allocator.free((try git(root, &.{ "fsck", "--no-dangling" })).?);
    // Unstaged: a.txt back to HEAD's, the new file out of the index.
    const head_blob = object.hash(.blob, "one\ntwo\n");
    try unstage(&r, "a.txt", .{ .oid = head_blob, .mode = 0o100644, .size = 8 });
    try unstage(&r, "0new.txt", null);
    const after = (try git(root, &.{ "status", "--porcelain" })).?;
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(" M a.txt\n?? 0new.txt\n", after);
    // A lock held: refused, the index unchanged.
    const before = try tmp.dir.readFileAlloc(testing.io, ".git/index", testing.allocator, .unlimited);
    defer testing.allocator.free(before);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/index.lock", .data = "" });
    try testing.expectError(error.Locked, stage(&r, "a.txt", "x\n", false));
    const now = try tmp.dir.readFileAlloc(testing.io, ".git/index", testing.allocator, .unlimited);
    defer testing.allocator.free(now);
    try testing.expectEqualSlices(u8, before, now);
}

test "a temporary object left by a write that stopped isn't taken for the object: it's written" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    const hex = object.hex(object.hash(.blob, "x\n"));
    // What an earlier write left: its temporary file, never renamed.
    var pb: [64]u8 = undefined;
    try tmp.dir.createDirPath(testing.io, try std.fmt.bufPrint(&pb, ".git/objects/{s}", .{hex[0..2]}));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&pb, ".git/objects/{s}/tmp_obj_{s}", .{ hex[0..2], hex[2..10] }), .data = "partial" });
    _ = try writeBlob(&r, "x\n");
    try tmp.dir.access(testing.io, try std.fmt.bufPrint(&pb, ".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] }), .{});
}

test "a stage made against an index that changed since (another git add) is refused, the other's kept" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-q", "-m", "first" } }) |args| testing.allocator.free((try git(root, args)).?);
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    const seen = object.hash(.blob, "one\n");
    // Someone else stages a.txt after swala read the index.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "theirs\n" });
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    try testing.expectError(error.Changed, stageOver(&r, "a.txt", "mine\n", false, .{ .entry = .{ .oid = seen, .mode = 0o100644 } }));
    const cached = (try git(root, &.{ "diff", "--cached", "--no-color" })).?;
    defer testing.allocator.free(cached);
    try testing.expect(std.mem.indexOf(u8, cached, "+theirs") != null);
}

test "a file staged where a file of a folder's name was (a → a/x) takes that one's place, as git add does" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "file\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b", .data = "b\n" });
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-q", "-m", "first" } }) |args| testing.allocator.free((try git(root, args)).?);
    try tmp.dir.deleteFile(testing.io, "a");
    try tmp.dir.createDirPath(testing.io, "a");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/x", .data = "x\n" });
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    try stage(&r, "a/x", "x\n", false);
    testing.allocator.free((try git(root, &.{"write-tree"})).?);
    const status = (try git(root, &.{ "status", "--porcelain" })).?;
    defer testing.allocator.free(status);
    try testing.expectEqualStrings("D  a\nA  a/x\n", status);
}

/// swala's status of the repository at `root`, as `git status
/// --porcelain -uall` writes it.
fn porcelainOf(r: *Repo) ![]u8 {
    var st = try @import("status.zig").status(testing.allocator, testing.io, r, .{ .walk = .{ .hidden = true, .git = true, .global = .{} } });
    defer st.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try st.writePorcelain(&out.writer);
    return out.toOwnedSlice();
}

/// `git ls-files -s` (the index expanded, as git lists it) of swala's
/// reading of it.
fn listingOf(r: *Repo) ![]u8 {
    var x = (try r.readIndex(testing.allocator)).?;
    defer x.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    for (x.entries) |e| try out.writer.print("{o:0>6} {s} {d}\t{s}\n", .{ e.mode, &object.hex(e.oid), e.stage, e.path });
    return out.toOwnedSlice();
}

/// swala's listing and status against git's, then a file staged by
/// swala: git's listing, status and fsck agree with the index written.
fn expectAgrees(r: *Repo, root: []const u8, stage_path: []const u8) !void {
    const quiet = [_][]const u8{ "-c", "core.excludesFile=", "-c", "advice.sparseIndexExpanded=false" };
    for (0..2) |round| {
        const want_ls = (try git(root, &(quiet ++ [_][]const u8{ "ls-files", "-s" }))).?;
        defer testing.allocator.free(want_ls);
        const ls = try listingOf(r);
        defer testing.allocator.free(ls);
        try testing.expectEqualStrings(want_ls, ls);
        const want_st = (try git(root, &(quiet ++ [_][]const u8{ "status", "--porcelain", "-uall" }))).?;
        defer testing.allocator.free(want_st);
        const st = try porcelainOf(r);
        defer testing.allocator.free(st);
        try testing.expectEqualStrings(want_st, st);
        if (round == 1) break;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var data_buf: [64]u8 = undefined;
        const data = try std.Io.Dir.cwd().readFile(testing.io, try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, stage_path }), &data_buf);
        try stage(r, stage_path, data, false);
        testing.allocator.free((try git(root, &.{ "fsck", "--no-dangling", "--no-progress" })).?);
    }
}

test "a split index read and written: git's listing and status agree, then after staging, git's fsck too" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    try tmp.dir.createDirPath(testing.io, "d");
    for ([_][]const u8{ "a", "b", "c", "d/e", "d/f", "z" }) |p| try tmp.dir.writeFile(testing.io, .{ .sub_path = p, .data = p });
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-q", "-m", "first" }, &.{ "update-index", "--split-index" } }) |args| testing.allocator.free((try git(root, args)).?);
    // Replaced, added, deleted against the shared index; c changed, not
    // staged.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "a2" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "n", .data = "n" });
    for ([_][]const []const u8{ &.{ "add", "a", "n" }, &.{ "rm", "-q", "--cached", "b" } }) |args| testing.allocator.free((try git(root, args)).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c", .data = "c2" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d/e", .data = "e2" });
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    try expectAgrees(&r, root, "d/e");
}

test "a sparse index read and written: git's listing and status agree, then after staging, git's fsck too" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    for ([_][]const u8{ "in", "out/e", "out2" }) |p| try tmp.dir.createDirPath(testing.io, p);
    for ([_][]const u8{ "a", "in/b", "in/c", "out/d", "out/e.txt", "out/e/f", "out2/g" }) |p| try tmp.dir.writeFile(testing.io, .{ .sub_path = p, .data = p });
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-q", "-m", "first" }, &.{ "sparse-checkout", "set", "--sparse-index", "in" } }) |args| testing.allocator.free((try git(root, args)).?);
    // The index has sparse folders out/ and out2/.
    const sparse = (try git(root, &.{ "ls-files", "--sparse" })).?;
    defer testing.allocator.free(sparse);
    try testing.expectEqualStrings("a\nin/b\nin/c\nout/\nout2/\n", sparse);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "in/b", .data = "b2" });
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    try expectAgrees(&r, root, "in/b");
}

test "a version 2 split index over a version 3 shared one keeps its skip-worktree entry when written back" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const init = try git(root, &.{ "init", "-q", "-b", "main" }) orelse return error.SkipZigTest;
    testing.allocator.free(init);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "y", .data = "y" });
    // Old enough that git never finds x racily clean and writes its
    // entry into the split index too.
    const touch = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "touch", "-d", "2000-01-01", "x", "y" }, .cwd = .{ .path = root } });
    testing.allocator.free(touch.stdout);
    testing.allocator.free(touch.stderr);
    for ([_][]const []const u8{
        &.{ "add", "." },                             &.{ "commit", "-q", "-m", "first" },
        &.{ "update-index", "--skip-worktree", "x" }, &.{ "update-index", "--split-index" },
        &.{ "update-index", "--index-version", "2" },
    }) |args| testing.allocator.free((try git(root, args)).?);
    // Only y in the split index itself: version 2 over the shared one's 3.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "y", .data = "y2" });
    testing.allocator.free((try git(root, &.{ "add", "y" })).?);
    const head = try tmp.dir.readFileAlloc(testing.io, ".git/index", testing.allocator, .unlimited);
    defer testing.allocator.free(head);
    try testing.expectEqual(2, std.mem.readInt(u32, head[4..8], .big));
    const git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{root});
    defer testing.allocator.free(git_dir);
    var r = try Repo.open(testing.allocator, testing.io, git_dir, root, .{});
    defer r.deinit();
    try stage(&r, "y", "y3", false);
    const ls = (try git(root, &.{ "ls-files", "-v" })).?;
    defer testing.allocator.free(ls);
    try testing.expectEqualStrings("S x\nH y\n", ls);
}

test "an index of version 2 with an entry needing extended flags is written as version 3, as git does" {
    var e: index.Entry = .{ .ctime_s = 0, .ctime_ns = 0, .mtime_s = 0, .mtime_ns = 0, .dev = 0, .ino = 0, .mode = 0o100644, .uid = 0, .gid = 0, .size = 0, .oid = @splat(1), .stage = 0, .assume_valid = false, .skip_worktree = false, .intent_to_add = true, .path = "a" };
    const bytes = try encodeIndex(testing.allocator, 2, (&e)[0..1]);
    defer testing.allocator.free(bytes);
    var back = try index.Index.parse(testing.allocator, bytes);
    defer back.deinit();
    try testing.expectEqual(3, back.version);
    try testing.expect(back.entries[0].intent_to_add);
}
