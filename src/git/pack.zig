// SPDX-License-Identifier: MIT

//! Packfiles and their indexes (https://git-scm.com/docs/gitformat-pack):
//! many objects in one file, most of them deltas against others.
//!
//! An index (`.idx`, version 2): a magic number and version, a fanout
//! table (how many ids start with each byte or less), the sorted ids,
//! their CRC-32s, their offsets in the pack (31 bits, or with the top bit
//! set an index into a table of 64-bit offsets), and two checksums. An id
//! is found by binary search between two fanout entries.
//!
//! A pack (`.pack`): `PACK`, version 2 or 3, the object count, then the
//! objects: a header (type in bits 4-6 of the first byte, the size in
//! the low 4 bits and 7 more per following byte while the top bit is
//! set), for an offset delta the distance back to its base, for a
//! reference delta its base's id, then the zlib-compressed content.
//!
//! Both are untrusted: lengths and offsets are checked against the file,
//! an offset delta must point back into the pack, and nothing here reads
//! out of bounds. The bytes are borrowed (usually a mapping).
// ponytail: index version 1 (git before 1.5.2) and pack bitmaps,
// multi-pack indexes and reverse indexes aren't read; `.idx` files
// alone find objects.

const std = @import("std");
const object = @import("object.zig");
const Oid = object.Oid;

pub const Error = error{
    /// Not an index or a pack, or an entry that doesn't read.
    Malformed,
    /// An index version or pack version this reader doesn't know.
    Unsupported,
};

/// A pack index, version 2.
pub const Idx = struct {
    bytes: []const u8,
    count: u32,
    /// How many 64-bit offsets the index has.
    large: usize,

    const magic = "\xfftOc";
    const fanout_at = 8;
    const ids_at = fanout_at + 256 * 4;

    pub fn parse(bytes: []const u8) Error!Idx {
        if (bytes.len < ids_at + 40) return error.Malformed;
        if (!std.mem.eql(u8, bytes[0..4], magic)) return error.Unsupported; // version 1 has no magic
        if (std.mem.readInt(u32, bytes[4..8], .big) != 2) return error.Unsupported;
        var last: u32 = 0;
        for (0..256) |i| {
            const n = std.mem.readInt(u32, bytes[fanout_at + i * 4 ..][0..4], .big);
            if (n < last) return error.Malformed;
            last = n;
        }
        const count: u64 = last;
        const fixed = ids_at + count * 28 + 40;
        if (bytes.len < fixed or (bytes.len - fixed) % 8 != 0) return error.Malformed;
        return .{ .bytes = bytes, .count = last, .large = @intCast((bytes.len - fixed) / 8) };
    }

    fn fanout(x: Idx, byte: usize) u32 {
        return std.mem.readInt(u32, x.bytes[fanout_at + byte * 4 ..][0..4], .big);
    }

    /// The i-th id, in sorted order.
    pub fn oidAt(x: Idx, i: u32) Oid {
        return x.bytes[ids_at + @as(usize, i) * 20 ..][0..20].*;
    }

    /// The offset in the pack of the i-th object.
    pub fn offsetAt(x: Idx, i: u32) Error!u64 {
        const at = ids_at + @as(usize, x.count) * 24 + @as(usize, i) * 4;
        const small = std.mem.readInt(u32, x.bytes[at..][0..4], .big);
        if (small & 0x8000_0000 == 0) return small;
        const k = small & 0x7fff_ffff;
        if (k >= x.large) return error.Malformed;
        const big_at = ids_at + @as(usize, x.count) * 28 + @as(usize, k) * 8;
        return std.mem.readInt(u64, x.bytes[big_at..][0..8], .big);
    }

    /// Where `oid` is in the pack, if it's there.
    pub fn find(x: Idx, oid: Oid) Error!?u64 {
        var lo: u32 = if (oid[0] == 0) 0 else x.fanout(oid[0] - 1);
        var hi: u32 = x.fanout(oid[0]);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, &x.oidAt(mid), &oid)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return try x.offsetAt(mid),
            }
        }
        return null;
    }
};

/// A pack's header checked against its index.
pub fn check(pack: []const u8, idx: Idx) Error!void {
    if (pack.len < 12 + 20 or !std.mem.eql(u8, pack[0..4], "PACK")) return error.Malformed;
    const version = std.mem.readInt(u32, pack[4..8], .big);
    if (version != 2 and version != 3) return error.Unsupported;
    if (std.mem.readInt(u32, pack[8..12], .big) != idx.count) return error.Malformed;
}

/// What an entry's header says.
pub const Header = struct {
    /// Where the compressed data starts.
    data: usize,
    /// The size of the object, or for a delta the size of the delta.
    size: u64,
    what: union(enum) {
        whole: object.Kind,
        /// An offset delta: its base's offset in this pack.
        ofs: u64,
        /// A reference delta: its base's id.
        ref: Oid,
    },
};

/// The header of the entry at `offset`, which must lie within the
/// objects (after the pack's header, before its checksum).
pub fn header(pack: []const u8, offset: u64) Error!Header {
    const end = pack.len - 20;
    if (offset < 12 or offset >= end) return error.Malformed;
    var pos: usize = @intCast(offset);
    var c = pack[pos];
    pos += 1;
    const kind: u3 = @intCast((c >> 4) & 7);
    var size: u64 = c & 15;
    var shift: u7 = 4;
    while (c & 0x80 != 0) {
        if (pos >= end or shift > 60) return error.Malformed;
        c = pack[pos];
        pos += 1;
        size |= @as(u64, c & 0x7f) << @intCast(shift);
        shift += 7;
    }
    switch (kind) {
        1, 2, 3, 4 => return .{ .data = pos, .size = size, .what = .{ .whole = @fromBackingInt(@intCast(kind)) } },
        6 => {
            // Big-endian base-128 with 1 added per continuation, so each
            // distance has one encoding.
            if (pos >= end) return error.Malformed;
            c = pack[pos];
            pos += 1;
            var back: u64 = c & 0x7f;
            while (c & 0x80 != 0) {
                if (pos >= end or back >= (1 << 56)) return error.Malformed;
                c = pack[pos];
                pos += 1;
                back = ((back + 1) << 7) | (c & 0x7f);
            }
            if (back == 0 or back > offset - 12) return error.Malformed;
            return .{ .data = pos, .size = size, .what = .{ .ofs = offset - back } };
        },
        7 => {
            if (end - pos < 20) return error.Malformed;
            return .{ .data = pos + 20, .size = size, .what = .{ .ref = pack[pos..][0..20].* } };
        },
        else => return error.Malformed,
    }
}

/// The entry's data inflated: exactly `h.size` bytes, at most `limit`.
///
/// Through the standard library's inflate, straight into the result
/// (its direct mode: the output is the window). zui's (`zui.media.inflate`,
/// what loose objects go through) took a quarter longer than `git
/// cat-file` reading a HEAD's objects.
/// The stream is read to its end: its Adler-32 is checked, and bytes
/// past the stated size are an error.
// ponytail: back to zui's inflate once it's as fast.
pub fn inflate(gpa: std.mem.Allocator, pack: []const u8, h: Header, limit: usize) (Error || error{ TooLarge, OutOfMemory })![]u8 {
    if (h.size > limit) return error.TooLarge;
    // A byte of room past the size, so a longer stream is noticed.
    const room = std.math.add(usize, std.math.cast(usize, h.size) orelse return error.TooLarge, 1) catch return error.TooLarge;
    const out = try gpa.alloc(u8, room);
    errdefer gpa.free(out);
    var in: std.Io.Reader = .fixed(pack[h.data .. pack.len - 20]);
    var d: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    var w: std.Io.Writer = .fixed(out);
    // To the stream's end, for its Adler-32 (std reads it, doesn't check it).
    const n = d.reader.streamRemaining(&w) catch return error.Malformed;
    if (n != h.size or d.container_metadata.zlib.adler != adler32(out[0..n])) return error.Malformed;
    return gpa.realloc(out, n);
}

/// Adler-32 (RFC 1950 §9), 32 bytes at a time: the sums are those of
/// `std.hash.Adler32`'s loop, which takes a byte at a time and made
/// reading packs a tenth slower.
pub fn adler32(data: []const u8) u32 {
    const base = 65521;
    // The most bytes before the sums could pass 32 bits (zlib's NMAX,
    // 5552), cut to whole vectors.
    const block = 5552 / 32 * 32;
    const weights: @Vector(32, u32) = comptime blk: {
        var w: [32]u32 = undefined;
        for (&w, 0..) |*x, k| x.* = 32 - k;
        break :blk w;
    };
    var s1: u32 = 1;
    var s2: u32 = 0;
    var i: usize = 0;
    while (i < data.len) {
        const end = @min(data.len, i + block);
        while (i + 32 <= end) : (i += 32) {
            const v: @Vector(32, u32) = @as(@Vector(32, u8), data[i..][0..32].*);
            s2 += 32 * s1 + @reduce(.Add, v * weights);
            s1 += @reduce(.Add, v);
        }
        while (i < end) : (i += 1) {
            s1 += data[i];
            s2 += s1;
        }
        s1 %= base;
        s2 %= base;
    }
    return s1 | s2 << 16;
}

const testing = std.testing;

test "a size at the limit's very top is too large, not an overflow" {
    const pack: [32]u8 = @splat(0);
    const h: Header = .{ .data = 12, .size = std.math.maxInt(u64), .what = .{ .whole = .blob } };
    try testing.expectError(error.TooLarge, inflate(testing.allocator, &pack, h, std.math.maxInt(usize)));
}

test "Adler-32 by vectors is std's, at every length around its blocks" {
    var bytes: [3 * 5552 + 100]u8 = undefined;
    var rng: std.Random.DefaultPrng = .init(1);
    rng.random().bytes(&bytes);
    for ([_]?u8{ null, 0, 0xff }) |fill| {
        if (fill) |f| @memset(&bytes, f);
        for (0..bytes.len) |n| {
            try testing.expectEqual(std.hash.Adler32.hash(bytes[0..n]), adler32(bytes[0..n]));
        }
    }
    const ones: [5553]u8 = @splat(1);
    try testing.expectEqual(@as(u32, 0x707f15b2), adler32(&ones));
}

fn fixture(name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "src/git/testdata/fixture.git/objects/pack/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
}

test "an index finds every object it lists, and no other" {
    const bytes = try fixture("pack-aca5e0125c32d9d8eef99f48d9d0619ec8c2add4.idx");
    defer testing.allocator.free(bytes);
    const x = try Idx.parse(bytes);
    try testing.expect(x.count > 10);
    var prev: Oid = @splat(0);
    for (0..x.count) |i| {
        const id = x.oidAt(@intCast(i));
        try testing.expect(std.mem.order(u8, &prev, &id) == .lt);
        prev = id;
        try testing.expectEqual(try x.offsetAt(@intCast(i)), (try x.find(id)).?);
    }
    try testing.expect(try x.find(@splat(0xff)) == null);
    try testing.expect(try x.find(@splat(0)) == null);
}

test "an index's every prefix and byte flip: an error or lookups within it" {
    const bytes = try fixture("pack-aab8d2b4cb4b83a3b6462b141baa1a8e8a8d919b.idx");
    defer testing.allocator.free(bytes);
    const copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);
    for (0..bytes.len) |n| if (Idx.parse(bytes[0..n])) |x| {
        for (0..x.count) |i| _ = x.find(x.oidAt(@intCast(i))) catch {};
    } else |_| {};
    for (0..bytes.len) |i| {
        @memcpy(copy, bytes);
        copy[i] ^= 0x81;
        if (Idx.parse(copy)) |x| {
            for (0..x.count) |k| _ = x.find(x.oidAt(@intCast(k))) catch {};
        } else |_| {}
    }
}

test "a pack's entries: whole objects inflate to their size, deltas name their base" {
    const idx_bytes = try fixture("pack-aca5e0125c32d9d8eef99f48d9d0619ec8c2add4.idx");
    defer testing.allocator.free(idx_bytes);
    const pack = try fixture("pack-aca5e0125c32d9d8eef99f48d9d0619ec8c2add4.pack");
    defer testing.allocator.free(pack);
    const x = try Idx.parse(idx_bytes);
    try check(pack, x);
    var wholes: usize = 0;
    var deltas: usize = 0;
    for (0..x.count) |i| {
        const at = try x.offsetAt(@intCast(i));
        const h = try header(pack, at);
        switch (h.what) {
            .whole => |k| {
                const data = try inflate(testing.allocator, pack, h, 1 << 20);
                defer testing.allocator.free(data);
                try testing.expectEqual(x.oidAt(@intCast(i)), object.hash(k, data));
                wholes += 1;
            },
            .ofs => |base| {
                try testing.expect(base < at);
                deltas += 1;
            },
            .ref => deltas += 1,
        }
    }
    try testing.expect(wholes > 0 and deltas > 0);
    try testing.expectError(error.Malformed, header(pack, 5));
    try testing.expectError(error.Malformed, header(pack, pack.len - 20));
    try testing.expectError(error.TooLarge, inflate(testing.allocator, pack, try header(pack, try x.offsetAt(0)), 0));
}

test "a pack's every byte flip: headers and inflates error or stay in it" {
    const idx_bytes = try fixture("pack-aab8d2b4cb4b83a3b6462b141baa1a8e8a8d919b.idx");
    defer testing.allocator.free(idx_bytes);
    const pack = try fixture("pack-aab8d2b4cb4b83a3b6462b141baa1a8e8a8d919b.pack");
    defer testing.allocator.free(pack);
    const x = try Idx.parse(idx_bytes);
    const copy = try testing.allocator.dupe(u8, pack);
    defer testing.allocator.free(copy);
    // Only the first 2 KiB: the headers and the start of each stream.
    for (0..@min(pack.len, 2048)) |i| {
        @memcpy(copy, pack);
        copy[i] ^= 0x81;
        for (0..x.count) |k| {
            const h = header(copy, x.offsetAt(@intCast(k)) catch continue) catch continue;
            if (inflate(testing.allocator, copy, h, 1 << 20)) |d| testing.allocator.free(d) else |_| {}
        }
    }
}
