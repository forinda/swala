// SPDX-License-Identifier: MIT

//! The index, git's staging area (`.git/index`,
//! https://git-scm.com/docs/index-format): versions 2, 3 and 4, split
//! and sparse.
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
//! Extensions (the cache tree, resolve-undo, the untracked cache…) are
//! skipped by their sizes, but two (#329):
//!
//! - `link`, a split index (`git update-index --split-index`): the
//!   entries are the shared index's (`sharedindex.<id>` beside the
//!   index, its checksum that id) with those the replace bitmap marks
//!   taking this file's first entries in turn (their names left empty),
//!   those the delete bitmap marks left out, and this file's remaining
//!   entries added. The bitmaps are EWAH-compressed
//!   (https://git-scm.com/docs/index-format#_split_index).
//! - `sdir`, a sparse index (`git sparse-checkout set --sparse-index`):
//!   a folder outside the sparse-checkout cone may stand as one entry,
//!   mode 040000, its path ending in `/`, skip-worktree, its id the
//!   folder's tree; each is expanded into the tree's files, skip-worktree
//!   with no stat data, as git's `ensure_full_index` does
//!   (https://git-scm.com/docs/index-format#_sparse_directory_entries).
//!
//! Both need the repository (a `Source`); without one they're
//! `Unsupported`. The result is a whole index either way: writing it
//! (`write.zig`) writes a full one, which git reads as it is.
//!
//! Untrusted: every length checked, the checksum compared, a bitmap's
//! bit past the shared index refused, a tree under itself refused.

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

    /// Reads an index file's bytes with no source: a split or sparse
    /// index is `Unsupported`.
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) Error!Index {
        return parseFrom(gpa, bytes, null) catch |e| switch (e) {
            // Only a source says it.
            error.Unreadable => unreachable,
            else => |x| x,
        };
    }

    /// Reads an index file's bytes; the result keeps nothing of them. A
    /// split index's shared index and a sparse index's trees are read
    /// through `source` (null: `Unsupported`).
    pub fn parseFrom(gpa: std.mem.Allocator, bytes: []const u8, source: ?Source) SourceError!Index {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const r = try read(gpa, arena.allocator(), bytes, source);
        return .{ .version = r.version, .entries = r.entries, .arena = arena };
    }
};

/// Where a split index's shared index and a sparse index's trees come
/// from (the repository: `Repo.readIndex`). Each answer is the caller's,
/// in `gpa`; null when there's none.
pub const Source = struct {
    ctx: *anyopaque,
    /// `sharedindex.<id>`'s bytes.
    shared: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, oid: object.Oid) SourceError!?[]u8,
    /// A tree object's bytes (`Malformed` when the object isn't a tree).
    tree: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, oid: object.Oid) SourceError!?[]u8,
    limits: Limits = .{},
};

/// What expanding a sparse index may take (more: `Unsupported`). Trees
/// shared under many names (only a damaged or hostile repository
/// repeats one that much) would otherwise expand without bound.
pub const Limits = struct {
    /// Tree entries visited, folders and files.
    max_entries: usize = 1 << 24,
    /// Folders deep below a sparse folder.
    max_depth: usize = 4096,
    /// Bytes of the paths made.
    max_path_bytes: usize = 1 << 30,
};

pub const SourceError = Error || error{
    /// The source couldn't read what it was asked for.
    Unreadable,
};

/// The `link` extension: the shared index's id and the two bitmaps'
/// EWAH words, as read.
const Link = struct { shared: object.Oid, delete: []const u8 = "", replace: []const u8 = "" };

const Read = struct { version: u32, entries: []Entry };

/// The index's entries in `a`, the shared index merged in and sparse
/// folders expanded, checked: paths git would write, in git's order.
fn read(gpa: std.mem.Allocator, a: std.mem.Allocator, bytes: []const u8, source: ?Source) SourceError!Read {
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

    var entries = try a.alloc(Entry, count);
    var pos: usize = 12;
    var prev: []const u8 = "";
    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(gpa);
    for (entries) |*e| {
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
        prev = e.path;
    }
    // Extensions: a signature and a size each, up to the checksum.
    var link: ?Link = null;
    var sparse = false;
    while (pos < body.len) {
        if (body.len - pos < 8) return error.Malformed;
        const sig = body[pos..][0..4];
        const size = be32(body, pos + 4);
        if (size > body.len - pos - 8) return error.Malformed;
        const ext = body[pos + 8 ..][0..size];
        if (std.mem.eql(u8, sig, "link")) {
            if (source == null) return error.Unsupported;
            if (link != null or ext.len < 20) return error.Malformed;
            link = .{ .shared = ext[0..20].* };
            // Without the bitmaps: nothing replaced or deleted.
            if (ext.len > 20) {
                var at: usize = 20;
                link.?.delete = try ewahWords(ext, &at);
                link.?.replace = try ewahWords(ext, &at);
                if (at != ext.len) return error.Malformed;
            }
        } else if (std.mem.eql(u8, sig, "sdir")) {
            // A marker: the index may hold sparse folders.
            if (source == null) return error.Unsupported;
            sparse = true;
        } else if (sig[0] < 'A' or sig[0] > 'Z') {
            // An uppercase first letter marks one a reader may skip.
            return error.Unsupported;
        }
        pos += 8 + size;
    }
    if (link) |l| entries = try merge(gpa, a, entries, l, source.?);
    if (sparse) entries = try expand(gpa, a, entries, source.?);
    // The shared index's or the expansion's extended flags need version
    // 3, as git writes them.
    var v = version;
    if (v < 3) for (entries) |e| if (e.skip_worktree or e.intent_to_add) {
        v = 3;
        break;
    };
    for (entries, 0..) |e, k| {
        // A folder left (a sparse folder outside a sparse index) or a
        // path git wouldn't write.
        if (e.mode & 0o170000 == 0o040000 or !validPath(e.path)) return error.Malformed;
        // Git's order, which status merges by: path, then stage.
        if (k > 0) {
            const before = entries[k - 1];
            switch (std.mem.order(u8, before.path, e.path)) {
                .lt => {},
                .eq => if (before.stage >= e.stage) return error.Malformed,
                .gt => return error.Malformed,
            }
        }
    }
    return .{ .version = v, .entries = entries };
}

/// A split index's entries put together, as git's `merge_base_index`
/// does: the shared index's, each one the replace bitmap marks taking
/// the next of `own` (its name left empty), those the delete bitmap
/// marks left out, then the rest of `own` added in order.
// ponytail: an added entry of a path and stage the shared index keeps
// is refused (the order check), where git would replace it; git never
// writes one.
fn merge(gpa: std.mem.Allocator, a: std.mem.Allocator, own: []Entry, link: Link, source: Source) SourceError![]Entry {
    // All zeros: no shared index.
    const base: []Entry = if (std.mem.allEqual(u8, &link.shared, 0)) &.{} else blk: {
        const bytes = (try source.shared(source.ctx, gpa, link.shared)) orelse return error.Malformed;
        defer gpa.free(bytes);
        // Named by its checksum: another file there isn't it.
        if (bytes.len < 20 or !std.mem.eql(u8, bytes[bytes.len - 20 ..], &link.shared)) return error.Malformed;
        // A shared index is whole: no link or sparse folders of its own.
        break :blk (read(gpa, a, bytes, null) catch |e| return switch (e) {
            error.Unsupported => error.Malformed,
            else => e,
        }).entries;
    };
    const marks = try gpa.alloc(Mark, base.len);
    defer gpa.free(marks);
    @memset(marks, .{});
    try ewahBits(link.replace, marks, .replace);
    try ewahBits(link.delete, marks, .delete);
    var k: usize = 0;
    var kept: usize = 0;
    for (base, marks) |*b, m| {
        if (m.replace) {
            if (m.delete or k == own.len or own[k].path.len != 0) return error.Malformed;
            const path = b.path;
            b.* = own[k];
            b.path = path;
            k += 1;
        }
        if (!m.delete) kept += 1;
    }
    const added = own[k..];
    const out = try a.alloc(Entry, kept + added.len);
    var i: usize = 0;
    var j: usize = 0;
    for (out) |*o| {
        while (i < base.len and marks[i].delete) i += 1;
        const take_base = j == added.len or (i < base.len and sortsFirst(base[i], added[j]));
        if (take_base) {
            o.* = base[i];
            i += 1;
        } else {
            o.* = added[j];
            j += 1;
        }
    }
    return out;
}

const Mark = packed struct { replace: bool = false, delete: bool = false };

fn sortsFirst(x: Entry, y: Entry) bool {
    return switch (std.mem.order(u8, x.path, y.path)) {
        .lt => true,
        .eq => x.stage <= y.stage,
        .gt => false,
    };
}

/// One EWAH bitmap of the `link` extension at `at.*`, its words
/// (big-endian, 64 bits each): the bit count, the word count, the
/// words, the last run word's place (32 bits each but the words).
fn ewahWords(ext: []const u8, at: *usize) Error![]const u8 {
    if (ext.len - at.* < 8) return error.Malformed;
    const words: u64 = be32(ext, at.* + 4);
    if (words * 8 + 4 > ext.len - at.* - 8) return error.Malformed;
    const out = ext[at.* + 8 ..][0..@intCast(words * 8)];
    at.* += 8 + out.len + 4;
    return out;
}

/// Marks the bits an EWAH bitmap sets (git's `ewah_each_bit`): each run
/// word (bit 0 the run's bit, 32 bits of run length in words, 31 of
/// literal words after it), then its literal words, low bit first. A
/// bit past `marks` is refused, as git refuses one past the shared
/// index.
fn ewahBits(words: []const u8, marks: []Mark, comptime field: enum { replace, delete }) Error!void {
    const count = words.len / 8;
    var w: usize = 0;
    var pos: u64 = 0;
    while (w < count) {
        const rlw = std.mem.readInt(u64, words[w * 8 ..][0..8], .big);
        w += 1;
        const run: u64 = (rlw >> 1) & 0xffff_ffff;
        const literals: u64 = rlw >> 33;
        if (rlw & 1 != 0 and run > 0) {
            if (run * 64 > marks.len - @min(pos, marks.len) or pos > marks.len) return error.Malformed;
            for (marks[@intCast(pos)..][0..@intCast(run * 64)]) |*m| @field(m, @tagName(field)) = true;
        }
        pos += run * 64;
        if (literals > count - w) return error.Malformed;
        for (0..@intCast(literals)) |_| {
            var bits = std.mem.readInt(u64, words[w * 8 ..][0..8], .big);
            w += 1;
            while (bits != 0) : (bits &= bits - 1) {
                const at = pos + @ctz(bits);
                if (at >= marks.len) return error.Malformed;
                @field(marks[@intCast(at)], @tagName(field)) = true;
            }
            pos += 64;
        }
    }
}

/// A sparse index's folders (mode 040000, a path ending in `/`,
/// skip-worktree) expanded into the files of their trees, each
/// skip-worktree with no stat data, as git's `ensure_full_index` does.
// ponytail: always expanded, so a sparse index costs what a full one
// does here; reading only what's under the sparse-checkout cone would
// keep its speed.
fn expand(gpa: std.mem.Allocator, a: std.mem.Allocator, entries: []Entry, source: Source) SourceError![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try out.ensureTotalCapacity(a, entries.len);
    const Todo = struct { prefix: []const u8, oid: object.Oid, depth: usize };
    var todo: std.ArrayList(Todo) = .empty;
    defer todo.deinit(gpa);
    var above: std.ArrayList(object.Oid) = .empty;
    defer above.deinit(gpa);
    var expanded = false;
    const limits = source.limits;
    var visited: usize = 0;
    var path_bytes: usize = 0;
    for (entries) |e| {
        if (e.mode != 0o040000) {
            try out.append(a, e);
            continue;
        }
        if (e.path.len < 2 or e.path[e.path.len - 1] != '/' or e.stage != 0 or !e.skip_worktree) return error.Malformed;
        expanded = true;
        try todo.append(gpa, .{ .prefix = e.path[0 .. e.path.len - 1], .oid = e.oid, .depth = 0 });
        while (todo.pop()) |t| {
            // A tree naming one above it (only a damaged repository can)
            // is refused, not walked forever.
            above.shrinkRetainingCapacity(t.depth);
            for (above.items) |o| if (std.mem.eql(u8, &o, &t.oid)) return error.Malformed;
            try above.append(gpa, t.oid);
            const data = (try source.tree(source.ctx, gpa, t.oid)) orelse return error.Malformed;
            defer gpa.free(data);
            var it: object.TreeIterator = .init(data);
            while (it.next() catch return error.Malformed) |te| {
                // Counted before anything is made of it.
                visited += 1;
                path_bytes += t.prefix.len + 1 + te.name.len;
                if (visited > limits.max_entries or path_bytes > limits.max_path_bytes) return error.Unsupported;
                const kind = te.kind() orelse return error.Malformed;
                if (kind == .tree and t.depth + 1 > limits.max_depth) return error.Unsupported;
                const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ t.prefix, te.name });
                if (kind == .tree) {
                    try todo.append(gpa, .{ .prefix = path, .oid = te.oid, .depth = t.depth + 1 });
                    continue;
                }
                // An old tree's 100664 is a file to the index, as git
                // reads it (`canon_mode`).
                try out.append(a, .{ .ctime_s = 0, .ctime_ns = 0, .mtime_s = 0, .mtime_ns = 0, .dev = 0, .ino = 0, .mode = if (kind == .file) 0o100644 else te.mode, .uid = 0, .gid = 0, .size = 0, .oid = te.oid, .stage = 0, .assume_valid = false, .skip_worktree = true, .intent_to_add = false, .path = path });
            }
        }
    }
    // The stack walks a tree's folders last first: put back in order.
    if (expanded) std.sort.pdq(Entry, out.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return switch (std.mem.order(u8, x.path, y.path)) {
                .lt => true,
                .eq => x.stage < y.stage,
                .gt => false,
            };
        }
    }.lt);
    return out.items;
}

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

/// What the fixtures' split and sparse indexes read from: the shared
/// index and the trees `index.sparse.trees` holds ("<id> <size>\n" and
/// the tree's bytes, each in turn, as `git cat-file tree` writes them).
const Fixtures = struct {
    shared: ?[]const u8 = null,
    trees: []const u8 = "",
    /// Shared indexes and trees asked for.
    asked: usize = 0,

    fn source(f: *Fixtures) Source {
        return .{ .ctx = f, .shared = sharedOf, .tree = treeOf };
    }

    fn sharedOf(ctx: *anyopaque, gpa: std.mem.Allocator, _: object.Oid) SourceError!?[]u8 {
        const f: *Fixtures = @ptrCast(@alignCast(ctx));
        f.asked += 1;
        return if (f.shared) |s| try gpa.dupe(u8, s) else null;
    }

    fn treeOf(ctx: *anyopaque, gpa: std.mem.Allocator, oid: object.Oid) SourceError!?[]u8 {
        const f: *Fixtures = @ptrCast(@alignCast(ctx));
        f.asked += 1;
        var rest = f.trees;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const sp = std.mem.indexOfScalar(u8, rest[0..nl], ' ') orelse return error.Malformed;
            const size = std.fmt.parseInt(usize, rest[sp + 1 .. nl], 10) catch return error.Malformed;
            const data = rest[nl + 1 ..][0..size];
            if (std.mem.eql(u8, rest[0..sp], &object.hex(oid))) return try gpa.dupe(u8, data);
            rest = rest[nl + 1 + size ..];
        }
        return null;
    }
};

fn expectListingFrom(name: []const u8, version: u32, f: *Fixtures) !void {
    var buf: [64]u8 = undefined;
    const bytes = try readFixture(name);
    defer testing.allocator.free(bytes);
    const listing = try readFixture(try std.fmt.bufPrint(&buf, "{s}.txt", .{name}));
    defer testing.allocator.free(listing);
    var x = try Index.parseFrom(testing.allocator, bytes, f.source());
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

// The split fixtures: `git update-index --split-index`, then a changed,
// n added, d/e changed, b removed (`git rm --cached`), in versions 2
// and 4. Their listings are `git ls-files -s --debug`'s with git's
// in-memory CE_UPDATE_IN_BASE (0x8000000) taken out of the flags.
test "split indexes read as git lists them: the shared index's entries replaced, deleted and added to" {
    for ([_]u32{ 2, 4 }) |v| {
        var buf: [64]u8 = undefined;
        const shared = try readFixture(try std.fmt.bufPrint(&buf, "index.split.v{d}.shared", .{v}));
        defer testing.allocator.free(shared);
        var f: Fixtures = .{ .shared = shared };
        try expectListingFrom(try std.fmt.bufPrint(&buf, "index.split.v{d}", .{v}), v, &f);
        try testing.expectEqual(1, f.asked);
    }
}

test "a split index without its shared index, or with another one, is refused; read with no source, unsupported" {
    const bytes = try readFixture("index.split.v2");
    defer testing.allocator.free(bytes);
    var none: Fixtures = .{};
    try testing.expectError(error.Malformed, Index.parseFrom(testing.allocator, bytes, none.source()));
    // Another index's bytes: its checksum isn't the one the link names.
    const other = try readFixture("index.v2");
    defer testing.allocator.free(other);
    var wrong: Fixtures = .{ .shared = other };
    try testing.expectError(error.Malformed, Index.parseFrom(testing.allocator, bytes, wrong.source()));
    try testing.expectError(error.Unsupported, Index.parse(testing.allocator, bytes));
}

test "a split index's bitmaps marking past the shared index, or an entry both replaced and deleted, are refused" {
    const bytes = try readFixture("index.split.v2");
    defer testing.allocator.free(bytes);
    const shared = try readFixture("index.split.v2.shared");
    defer testing.allocator.free(shared);
    var f: Fixtures = .{ .shared = shared };
    const link = std.mem.indexOf(u8, bytes, "link").?;
    // After the signature, size and id: the delete bitmap (bit count,
    // word count 2, a run word, one literal word, the run word's place),
    // then the replace bitmap.
    const delete_word = link + 8 + 20 + 8 + 8;
    const replace_word = delete_word + 28;
    for ([_]struct { usize, u64 }{ .{ replace_word, 1 << 40 }, .{ delete_word, 1 << 40 }, .{ delete_word, 1 } }) |c| {
        const copy = try testing.allocator.dupe(u8, bytes);
        defer testing.allocator.free(copy);
        const word = std.mem.readInt(u64, copy[c[0]..][0..8], .big);
        std.mem.writeInt(u64, copy[c[0]..][0..8], word | c[1], .big);
        std.crypto.hash.Sha1.hash(copy[0 .. copy.len - 20], copy[copy.len - 20 ..][0..20], .{});
        try testing.expectError(error.Malformed, Index.parseFrom(testing.allocator, copy, f.source()));
    }
}

// The sparse fixture: `git sparse-checkout set --sparse-index in` over
// a, in/b, in/c, out/d, out/e.txt, out/e/f, out2/g (executable): out/
// and out2/ are sparse folders. Its listing is `git ls-files -s
// --debug`'s, which expands it.
test "a sparse index read as git lists it: its sparse folders expanded from their trees, skip-worktree" {
    const trees = try readFixture("index.sparse.trees");
    defer testing.allocator.free(trees);
    var f: Fixtures = .{ .trees = trees };
    try expectListingFrom("index.sparse", 3, &f);
    try testing.expectError(error.Unsupported, blk: {
        const bytes = try readFixture("index.sparse");
        defer testing.allocator.free(bytes);
        break :blk Index.parse(testing.allocator, bytes);
    });
    // A tree that isn't there: refused.
    var none: Fixtures = .{};
    const bytes = try readFixture("index.sparse");
    defer testing.allocator.free(bytes);
    try testing.expectError(error.Malformed, Index.parseFrom(testing.allocator, bytes, none.source()));
}

test "split and sparse indexes' every prefix and byte flip: an error or entries, never a crash" {
    const trees = try readFixture("index.sparse.trees");
    defer testing.allocator.free(trees);
    const shared = try readFixture("index.split.v4.shared");
    defer testing.allocator.free(shared);
    const shared2 = try readFixture("index.split.v2.shared");
    defer testing.allocator.free(shared2);
    for ([_]struct { []const u8, Fixtures }{
        .{ "index.split.v2", .{ .shared = shared2 } },
        .{ "index.split.v4", .{ .shared = shared } },
        .{ "index.sparse", .{ .trees = trees } },
    }) |c| {
        var f = c[1];
        const bytes = try readFixture(c[0]);
        defer testing.allocator.free(bytes);
        const copy = try testing.allocator.dupe(u8, bytes);
        defer testing.allocator.free(copy);
        for (0..bytes.len) |n| if (Index.parseFrom(testing.allocator, bytes[0..n], f.source())) |x| {
            var y = x;
            y.deinit();
        } else |_| {};
        for (0..bytes.len - 20) |i| {
            @memcpy(copy, bytes);
            copy[i] ^= 0x81;
            std.crypto.hash.Sha1.hash(copy[0 .. copy.len - 20], copy[copy.len - 20 ..][0..20], .{});
            if (Index.parseFrom(testing.allocator, copy, f.source())) |x| {
                var y = x;
                for (y.entries, 0..) |e, k| {
                    try testing.expect(validPath(e.path));
                    if (k > 0) try testing.expect(std.mem.order(u8, y.entries[k - 1].path, e.path) != .gt);
                }
                y.deinit();
            } else |_| {}
        }
    }
}

test "out of memory while reading a split or a sparse index leaks nothing" {
    const trees = try readFixture("index.sparse.trees");
    defer testing.allocator.free(trees);
    const shared = try readFixture("index.split.v4.shared");
    defer testing.allocator.free(shared);
    for ([_]struct { []const u8, Fixtures }{
        .{ "index.split.v4", .{ .shared = shared } },
        .{ "index.sparse", .{ .trees = trees } },
    }) |c| {
        var f = c[1];
        const bytes = try readFixture(c[0]);
        defer testing.allocator.free(bytes);
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator, b: []const u8, fx: *Fixtures) !void {
                var x = try Index.parseFrom(gpa, b, fx.source());
                x.deinit();
            }
        }.run, .{ bytes, &f });
    }
}

/// Trees made up for a sparse folder `s/`: tree `n` (its id's first
/// byte) holds `fan` folders, each tree `n - 1`; tree 0 holds `files`
/// files named `name` and a number.
const Made = struct {
    fan: u8,
    files: u8 = 0,
    name: []const u8 = "f",
    limits: Limits,

    fn source(m: *Made) Source {
        return .{ .ctx = m, .shared = noShared, .tree = treeOf, .limits = m.limits };
    }

    fn noShared(_: *anyopaque, _: std.mem.Allocator, _: object.Oid) SourceError!?[]u8 {
        return null;
    }

    fn treeOf(ctx: *anyopaque, gpa: std.mem.Allocator, oid: object.Oid) SourceError!?[]u8 {
        const m: *Made = @ptrCast(@alignCast(ctx));
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w = &out.writer;
        if (oid[0] == 0) {
            for (0..m.files) |k| {
                w.print("100644 {s}{d}\x00", .{ m.name, k }) catch return error.OutOfMemory;
                w.splatByteAll(0xaa, 20) catch return error.OutOfMemory;
            }
        } else for (0..m.fan) |k| {
            w.print("40000 d{d}\x00", .{k}) catch return error.OutOfMemory;
            var id: object.Oid = @splat(0);
            id[0] = oid[0] - 1;
            w.writeAll(&id) catch return error.OutOfMemory;
        }
        return try out.toOwnedSlice();
    }
};

/// A version 3 sparse index of one sparse folder `s/` whose tree's id
/// starts with `top`.
fn sparseIndexOf(top: u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("DIRC");
    try w.writeInt(u32, 3, .big);
    try w.writeInt(u32, 1, .big);
    try w.splatByteAll(0, 24);
    try w.writeInt(u32, 0o040000, .big);
    try w.splatByteAll(0, 12);
    var id: object.Oid = @splat(0);
    id[0] = top;
    try w.writeAll(&id);
    try w.writeInt(u16, 0x4000 | 2, .big);
    try w.writeInt(u16, 0x4000, .big);
    try w.writeAll("s/");
    try w.splatByteAll(0, std.mem.alignForward(usize, 64 + 2 + 1, 8) - 64 - 2);
    try w.writeAll("sdir");
    try w.writeInt(u32, 0, .big);
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.written(), &sum, .{});
    try w.writeAll(&sum);
    return out.toOwnedSlice();
}

test "a sparse folder's expansion is bounded: folders visited count, its depth, its paths' bytes" {
    // 2^12 folders under s/ and no file: over a budget of 1,000 entries.
    {
        const bytes = try sparseIndexOf(12);
        defer testing.allocator.free(bytes);
        var m: Made = .{ .fan = 2, .limits = .{ .max_entries = 1000 } };
        try testing.expectError(error.Unsupported, Index.parseFrom(testing.allocator, bytes, m.source()));
        // Within one, read: no entries.
        var big: Made = .{ .fan = 2, .limits = .{ .max_entries = 10_000 } };
        var x = try Index.parseFrom(testing.allocator, bytes, big.source());
        defer x.deinit();
        try testing.expectEqual(0, x.entries.len);
    }
    // A chain 100 folders deep, one file at its end: past a depth of 50.
    {
        const bytes = try sparseIndexOf(100);
        defer testing.allocator.free(bytes);
        var m: Made = .{ .fan = 1, .files = 1, .limits = .{ .max_depth = 50 } };
        try testing.expectError(error.Unsupported, Index.parseFrom(testing.allocator, bytes, m.source()));
    }
    // Ten files of 200-byte names: past 1,000 bytes of paths.
    {
        const bytes = try sparseIndexOf(0);
        defer testing.allocator.free(bytes);
        const long: [200]u8 = @splat('n');
        var m: Made = .{ .fan = 0, .files = 10, .name = &long, .limits = .{ .max_path_bytes = 1000 } };
        try testing.expectError(error.Unsupported, Index.parseFrom(testing.allocator, bytes, m.source()));
        var ok: Made = .{ .fan = 0, .files = 10, .name = &long, .limits = .{} };
        var x = try Index.parseFrom(testing.allocator, bytes, ok.source());
        defer x.deinit();
        try testing.expectEqual(10, x.entries.len);
        try testing.expect(x.entries[0].skip_worktree);
    }
}
