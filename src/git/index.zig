// SPDX-License-Identifier: MIT

//! The index, git's staging area (`.git/index`,
//! https://git-scm.com/docs/index-format): versions 2, 3 and 4.
//!
//! `DIRC`, the version, the entry count, the entries sorted by path,
//! extensions, and a SHA-1 of all before it. Each entry: ctime and mtime
//! (seconds and nanoseconds), dev, ino, mode, uid, gid, size (32 bits
//! each), the blob's id, flags (assume-valid, extended, the stage in two
//! bits, the path's length in 12), from version 3 a second flags word
//! when extended (skip-worktree, intent-to-add), and the path: in
//! versions 2 and 3 NUL-terminated and padded with NULs to a multiple of
//! 8 bytes; in version 4 a number of bytes to drop from the end of the
//! previous path and the rest, NUL-terminated, unpadded.
//!
//! Extensions (the cache tree, resolve-undo, split index…) are skipped by
//! their sizes. Untrusted: every length checked, the checksum compared.
// ponytail: a split index (`link` extension) and a sparse index (`sdir`
// entries) are refused (`Unsupported`); their entries live elsewhere.

const std = @import("std");
const object = @import("object.zig");

pub const Error = error{
    /// Not an index: a bad header, an entry past the end, a path that
    /// doesn't read, a checksum that doesn't match.
    Malformed,
    /// A version or extension this reader doesn't know how to follow.
    Unsupported,
} || std.mem.Allocator.Error;

pub const Entry = struct {
    ctime_s: u32,
    ctime_ns: u32,
    mtime_s: u32,
    mtime_ns: u32,
    dev: u32,
    ino: u32,
    mode: u32,
    uid: u32,
    gid: u32,
    /// The file's size, cut to 32 bits.
    size: u32,
    oid: object.Oid,
    /// 0 for a normal entry; 1, 2 and 3 for a merge's base, ours and theirs.
    stage: u2,
    assume_valid: bool,
    skip_worktree: bool,
    intent_to_add: bool,
    /// Relative to the work tree, `/`-separated.
    path: []const u8,
};

pub const Index = struct {
    version: u32,
    entries: []Entry,
    /// The paths' bytes.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(x: *Index) void {
        x.arena.deinit();
    }

    /// Reads an index file's bytes; the result keeps nothing of them.
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) Error!Index {
        if (bytes.len < 12 + 20 or !std.mem.eql(u8, bytes[0..4], "DIRC")) return error.Malformed;
        const body = bytes[0 .. bytes.len - 20];
        var sum: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(body, &sum, .{});
        // `index.skipHash` (git 2.40) writes zeros instead.
        const trailer = bytes[body.len..];
        if (!std.mem.eql(u8, &sum, trailer) and !std.mem.allEqual(u8, trailer, 0)) return error.Malformed;
        const version = be32(bytes, 4);
        if (version < 2 or version > 4) return error.Unsupported;
        const count = be32(bytes, 8);
        // An entry takes at least 63 bytes (62 and a NUL; version 4: 62,
        // a number and a NUL).
        if (count > body.len / 62) return error.Malformed;

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(Entry, count);
        var pos: usize = 12;
        var prev: []const u8 = "";
        var path_buf: std.ArrayList(u8) = .empty;
        defer path_buf.deinit(gpa);
        for (entries, 0..) |*e, k| {
            if (body.len - pos < 62) return error.Malformed;
            const start = pos;
            const flags = std.mem.readInt(u16, body[pos + 60 ..][0..2], .big);
            e.* = .{
                .ctime_s = be32(body, pos),
                .ctime_ns = be32(body, pos + 4),
                .mtime_s = be32(body, pos + 8),
                .mtime_ns = be32(body, pos + 12),
                .dev = be32(body, pos + 16),
                .ino = be32(body, pos + 20),
                .mode = be32(body, pos + 24),
                .uid = be32(body, pos + 28),
                .gid = be32(body, pos + 32),
                .size = be32(body, pos + 36),
                .oid = body[pos + 40 ..][0..20].*,
                .stage = @intCast((flags >> 12) & 3),
                .assume_valid = flags & 0x8000 != 0,
                .skip_worktree = false,
                .intent_to_add = false,
                .path = "",
            };
            pos += 62;
            if (flags & 0x4000 != 0) {
                if (version < 3) return error.Malformed;
                if (body.len - pos < 2) return error.Malformed;
                const ext = std.mem.readInt(u16, body[pos..][0..2], .big);
                e.skip_worktree = ext & 0x4000 != 0;
                e.intent_to_add = ext & 0x2000 != 0;
                pos += 2;
            }
            if (version == 4) {
                const drop = try offsetVarint(body, &pos);
                if (drop > prev.len) return error.Malformed;
                const nul = std.mem.indexOfScalarPos(u8, body, pos, 0) orelse return error.Malformed;
                path_buf.clearRetainingCapacity();
                try path_buf.appendSlice(gpa, prev[0 .. prev.len - @as(usize, @intCast(drop))]);
                try path_buf.appendSlice(gpa, body[pos..nul]);
                e.path = try a.dupe(u8, path_buf.items);
                pos = nul + 1;
            } else {
                const nul = std.mem.indexOfScalarPos(u8, body, pos, 0) orelse return error.Malformed;
                const len = flags & 0xfff;
                if (len < 0xfff and len != nul - pos) return error.Malformed;
                e.path = try a.dupe(u8, body[pos..nul]);
                // Padded with 1 to 8 NULs to a multiple of 8.
                const size = std.mem.alignForward(usize, nul + 1 - start, 8);
                if (start + size > body.len) return error.Malformed;
                for (body[nul..][0 .. start + size - nul]) |c| if (c != 0) return error.Malformed;
                pos = start + size;
            }
            if (!validPath(e.path)) return error.Malformed;
            // Git's order, which status merges by: path, then stage.
            if (k > 0) {
                const before = entries[k - 1];
                switch (std.mem.order(u8, before.path, e.path)) {
                    .lt => {},
                    .eq => if (before.stage >= e.stage) return error.Malformed,
                    .gt => return error.Malformed,
                }
            }
            prev = e.path;
        }
        // Extensions: a signature and a size each, up to the checksum.
        while (pos < body.len) {
            if (body.len - pos < 8) return error.Malformed;
            const sig = body[pos..][0..4];
            const size = be32(body, pos + 4);
            if (size > body.len - pos - 8) return error.Malformed;
            if (std.mem.eql(u8, sig, "link") or std.mem.eql(u8, sig, "sdir")) return error.Unsupported;
            // An uppercase first letter marks one a reader may skip.
            if (sig[0] < 'A' or sig[0] > 'Z') return error.Unsupported;
            pos += 8 + size;
        }
        return .{ .version = version, .entries = entries, .arena = arena };
    }
};

fn be32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

/// The number git's version 4 index and offset deltas share: big-endian
/// base-128, 1 added per continuation.
fn offsetVarint(bytes: []const u8, pos: *usize) Error!u64 {
    if (pos.* >= bytes.len) return error.Malformed;
    var c = bytes[pos.*];
    pos.* += 1;
    var v: u64 = c & 0x7f;
    while (c & 0x80 != 0) {
        if (pos.* >= bytes.len or v >= (1 << 56)) return error.Malformed;
        c = bytes[pos.*];
        pos.* += 1;
        v = ((v + 1) << 7) | (c & 0x7f);
    }
    return v;
}

/// A path git would write: not empty, relative, no empty, `.` or `..`
/// part, no `.git` part (git's verify_path, case aside).
pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[path.len - 1] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..") or std.ascii.eqlIgnoreCase(p, ".git")) return false;
    }
    return true;
}

const testing = std.testing;

fn readFixture(name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "src/git/testdata/{s}", .{name}), testing.allocator, .limited(1 << 20));
}

/// The index against `git ls-files -s --debug`'s listing of it.
fn expectListing(name: []const u8, version: u32) !void {
    var buf: [64]u8 = undefined;
    const bytes = try readFixture(name);
    defer testing.allocator.free(bytes);
    const listing = try readFixture(try std.fmt.bufPrint(&buf, "{s}.txt", .{name}));
    defer testing.allocator.free(listing);
    var x = try Index.parse(testing.allocator, bytes);
    defer x.deinit();
    try testing.expectEqual(version, x.version);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (x.entries) |e| {
        try out.writer.print("{o:0>6} {s} {d}\t{s}\n", .{ e.mode, &object.hex(e.oid), e.stage, e.path });
        try out.writer.print("  ctime: {d}:{d}\n  mtime: {d}:{d}\n  dev: {d}\tino: {d}\n  uid: {d}\tgid: {d}\n  size: {d}\tflags: {x}\n", .{
            e.ctime_s, e.ctime_ns, e.mtime_s, e.mtime_ns, e.dev, e.ino, e.uid, e.gid, e.size, flagsOf(e),
        });
    }
    try testing.expectEqualStrings(listing, out.written());
}

/// The flags as `ls-files --debug` shows them: the stored word's bits
/// above the path length, and the extended ones above 16.
fn flagsOf(e: Entry) u32 {
    var f: u32 = @as(u32, e.stage) << 12;
    if (e.assume_valid) f |= 0x8000;
    if (e.skip_worktree or e.intent_to_add) f |= 0x4000;
    if (e.skip_worktree) f |= 0x4000 << 16;
    if (e.intent_to_add) f |= 0x2000 << 16;
    return f;
}

test "indexes of versions 2, 3 and 4 read as git lists them" {
    try expectListing("index.v2", 2);
    try expectListing("index.v3", 3);
    try expectListing("index.v4", 4);
    // `index.skipHash`: git 2.40 and later may write zeros for the checksum.
    try expectListing("index.skiphash", 2);
}

test "an index's every prefix and byte flip: an error or entries, never a crash" {
    for ([_][]const u8{ "index.v3", "index.v4" }) |name| {
        const bytes = try readFixture(name);
        defer testing.allocator.free(bytes);
        const copy = try testing.allocator.dupe(u8, bytes);
        defer testing.allocator.free(copy);
        for (0..bytes.len) |n| if (Index.parse(testing.allocator, bytes[0..n])) |x| {
            var y = x;
            y.deinit();
        } else |_| {};
        for (0..bytes.len - 20) |i| {
            @memcpy(copy, bytes);
            copy[i] ^= 0x81;
            // The checksum made right again, so the parser sees the flip.
            std.crypto.hash.Sha1.hash(copy[0 .. copy.len - 20], copy[copy.len - 20 ..][0..20], .{});
            if (Index.parse(testing.allocator, copy)) |x| {
                var y = x;
                for (y.entries) |e| try testing.expect(validPath(e.path));
                y.deinit();
            } else |_| {}
        }
    }
}

/// A version 2 index of entries named and staged as given, all else
/// zero, its checksum right.
fn indexOf(entries: []const struct { []const u8, u2 }) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("DIRC");
    try w.writeInt(u32, 2, .big);
    try w.writeInt(u32, @intCast(entries.len), .big);
    for (entries) |e| {
        try w.splatByteAll(0, 24);
        try w.writeInt(u32, 0o100644, .big);
        try w.splatByteAll(0, 32);
        try w.writeInt(u16, @as(u16, e[1]) << 12 | @as(u16, @intCast(e[0].len)), .big);
        try w.writeAll(e[0]);
        try w.splatByteAll(0, std.mem.alignForward(usize, 62 + e[0].len + 1, 8) - 62 - e[0].len);
    }
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.written(), &sum, .{});
    try w.writeAll(&sum);
    return out.toOwnedSlice();
}

test "entries out of git's order are refused: by path, then stage" {
    const ok = try indexOf(&.{ .{ "a", 0 }, .{ "b", 1 }, .{ "b", 2 }, .{ "b", 3 }, .{ "b/c", 0 } });
    defer testing.allocator.free(ok);
    var x = try Index.parse(testing.allocator, ok);
    x.deinit();
    for ([_][]const struct { []const u8, u2 }{
        &.{ .{ "b", 0 }, .{ "a", 0 } },
        &.{ .{ "a", 0 }, .{ "a", 0 } },
        &.{ .{ "a", 3 }, .{ "a", 2 } },
    }) |bad| {
        const bytes = try indexOf(bad);
        defer testing.allocator.free(bytes);
        try testing.expectError(error.Malformed, Index.parse(testing.allocator, bytes));
    }
}

test "paths git wouldn't write are refused" {
    for ([_][]const u8{ "", "/a", "a/", "a//b", "./a", "a/../b", ".git/config", "a/.GIT/b" }) |p| try testing.expect(!validPath(p));
    try testing.expect(validPath("a/.gitignore"));
    try testing.expectError(error.Malformed, Index.parse(testing.allocator, "DIRC"));
}

test "out of memory while reading an index leaks nothing" {
    const bytes = try readFixture("index.v4");
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, b: []const u8) !void {
            var x = try Index.parse(gpa, b);
            x.deinit();
        }
    }.run, .{bytes});
}
