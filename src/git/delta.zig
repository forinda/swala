// SPDX-License-Identifier: MIT

//! Git's deltas (https://git-scm.com/docs/gitformat-pack#_deltified_representation):
//! an object written as copies from a base object and bytes put in.
//!
//! A delta starts with the base's size and the result's, each a
//! little-endian base-128 number; then instructions: a byte with its top
//! bit set copies a run of the base (bits 0-3 say which offset bytes
//! follow, bits 4-6 which size bytes; a size of 0 is 0x10000), a byte
//! from 1 to 127 puts in that many bytes that follow, and 0 is reserved.
//! Untrusted: every copy is checked against the base, every insert
//! against the delta, the result against its stated size.
//!
//! `create` makes one (#462), as git's `diff-delta.c`: the base's
//! 16-byte blocks hashed into an `Index`, the target's every 16 bytes
//! rolled over and looked up, a match run on forward and back into what
//! wasn't matched yet, copied; the rest put in.

const std = @import("std");

pub const Error = error{
    /// Not a delta for this base: a size that doesn't match, a copy
    /// past the base, a cut instruction, the reserved 0.
    Malformed,
    /// A result bigger than the caller's limit.
    TooLarge,
} || std.mem.Allocator.Error;

/// The result's size a delta states, read without applying it.
pub fn resultSize(delta: []const u8) Error!u64 {
    var pos: usize = 0;
    _ = try varint(delta, &pos);
    return varint(delta, &pos);
}

/// `delta` applied to `base`: at most `limit` bytes, the caller's.
pub fn apply(gpa: std.mem.Allocator, base: []const u8, delta: []const u8, limit: usize) Error![]u8 {
    var pos: usize = 0;
    if (try varint(delta, &pos) != base.len) return error.Malformed;
    const size64 = try varint(delta, &pos);
    if (size64 > limit) return error.TooLarge;
    // No op makes more than 8 MiB a byte (a copy of opcode and its third
    // size byte alone makes 0xff0000 from two), so a size past that is a
    // lie: refused before it's allocated.
    if (size64 / 0x800000 > delta.len - pos) return error.Malformed;
    const size: usize = @intCast(size64);
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    var at: usize = 0;
    while (pos < delta.len) {
        const op = delta[pos];
        pos += 1;
        if (op & 0x80 != 0) {
            var offset: u32 = 0;
            var len: u32 = 0;
            for (0..4) |i| if (op & (@as(u8, 1) << @intCast(i)) != 0) {
                if (pos >= delta.len) return error.Malformed;
                offset |= @as(u32, delta[pos]) << @intCast(8 * i);
                pos += 1;
            };
            for (0..3) |i| if (op & (@as(u8, 0x10) << @intCast(i)) != 0) {
                if (pos >= delta.len) return error.Malformed;
                len |= @as(u32, delta[pos]) << @intCast(8 * i);
                pos += 1;
            };
            if (len == 0) len = 0x10000;
            if (@as(u64, offset) + len > base.len or len > size - at) return error.Malformed;
            @memcpy(out[at..][0..len], base[offset..][0..len]);
            at += len;
        } else if (op != 0) {
            if (op > delta.len - pos or op > size - at) return error.Malformed;
            @memcpy(out[at..][0..op], delta[pos..][0..op]);
            at += op;
            pos += op;
        } else return error.Malformed;
    }
    if (at != size) return error.Malformed;
    return out;
}

/// A little-endian base-128 number, at most 64 bits.
fn varint(bytes: []const u8, pos: *usize) Error!u64 {
    var v: u64 = 0;
    var shift: u7 = 0;
    while (true) {
        if (pos.* >= bytes.len or shift > 63) return error.Malformed;
        const b = bytes[pos.*];
        pos.* += 1;
        const bits: u64 = b & 0x7f;
        if (shift > 0 and bits >> @intCast(64 - @as(u7, shift)) != 0) return error.Malformed;
        v |= bits << @intCast(shift);
        if (b & 0x80 == 0) return v;
        shift += 7;
    }
}

// Making deltas (#462).

/// A base's 16-byte blocks by hash, for `create` to find runs of the
/// target in (as git's `diff-delta.c`: blocks at every 16th byte of the
/// base, the target's every byte rolled over).
pub const Index = struct {
    base: []const u8,
    /// Each bucket's first block, then each block's next in its bucket;
    /// `none` ends a chain.
    heads: []u32,
    next: []u32,
    bits: u5,

    const none = std.math.maxInt(u32);

    pub fn init(gpa: std.mem.Allocator, base: []const u8) error{OutOfMemory}!Index {
        const blocks = base.len / block;
        var bits: u5 = 4;
        while (bits < 31 and (@as(usize, 1) << bits) < blocks) bits += 1;
        const heads = try gpa.alloc(u32, @as(usize, 1) << bits);
        errdefer gpa.free(heads);
        const next = try gpa.alloc(u32, blocks);
        @memset(heads, none);
        // From the last block back, so each chain starts at the earliest;
        // of blocks alike in a row (a run of one byte) only the first
        // kept, as git does: a copy from it runs on over the rest.
        var prev: ?u32 = null;
        var i = blocks;
        while (i > 0) {
            i -= 1;
            const h = hashOf(base[i * block ..][0..block]);
            if (prev == h) {
                const slot = bucket(h, bits);
                next[i] = next[i + 1];
                next[i + 1] = none;
                heads[slot] = @intCast(i);
                continue;
            }
            prev = h;
            const slot = bucket(h, bits);
            next[i] = heads[slot];
            heads[slot] = @intCast(i);
        }
        return .{ .base = base, .heads = heads, .next = next, .bits = bits };
    }

    pub fn deinit(ix: *Index, gpa: std.mem.Allocator) void {
        gpa.free(ix.heads);
        gpa.free(ix.next);
    }
};

/// Bytes a block: the shortest run worth a copy.
const block = 16;
/// Blocks of one bucket tried at each byte of the target.
const max_tries = 32;
/// The most one copy instruction takes (its three size bytes).
const max_copy = 0xffffff;

const mul: u32 = 0x01000193;
/// `mul` to the 15th: what the byte leaving a block weighed.
const out_weight: u32 = blk: {
    var w: u32 = 1;
    for (0..block - 1) |_| w *%= mul;
    break :blk w;
};

fn hashOf(b: *const [block]u8) u32 {
    var h: u32 = 0;
    for (b) |c| h = h *% mul +% c;
    return h;
}

fn bucket(h: u32, bits: u5) usize {
    return (h *% 0x9E3779B1) >> @intCast(@as(u6, 32) - bits);
}

/// A delta making `target` from `ix.base`; null when it would take
/// `max` bytes or more.
pub fn create(gpa: std.mem.Allocator, ix: *const Index, target: []const u8, max: usize) error{OutOfMemory}!?[]u8 {
    const base = ix.base;
    // Offsets are 32 bits.
    if (base.len > std.math.maxInt(u32)) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try writeVarint(gpa, &out, base.len);
    try writeVarint(gpa, &out, target.len);
    // Bytes not yet written, put in when the next copy (or the end) comes.
    var pending: usize = 0;
    var i: usize = 0;
    var h: u32 = if (target.len >= block) hashOf(target[0..block]) else 0;
    while (i + block <= target.len) {
        var best_len: usize = 0;
        var best_at: usize = 0;
        var cand = if (ix.next.len > 0) ix.heads[bucket(h, ix.bits)] else Index.none;
        var tries: usize = 0;
        while (cand != Index.none and tries < max_tries) : (tries += 1) {
            const at = @as(usize, cand) * block;
            cand = ix.next[cand];
            var n: usize = 0;
            const most = @min(base.len - at, target.len - i, max_copy);
            while (n < most and base[at + n] == target[i + n]) n += 1;
            if (n > best_len) {
                best_len = n;
                best_at = at;
            }
        }
        if (best_len < block) {
            pending += 1;
            i += 1;
            if (i + block <= target.len) h = (h -% @as(u32, target[i - 1]) *% out_weight) *% mul +% target[i + block - 1];
            continue;
        }
        // Back into what's pending, while it matches too.
        while (pending > 0 and best_at > 0 and best_len < max_copy and base[best_at - 1] == target[i - 1]) {
            best_at -= 1;
            i -= 1;
            pending -= 1;
            best_len += 1;
        }
        try putIn(gpa, &out, target[i - pending .. i]);
        pending = 0;
        try copy(gpa, &out, best_at, best_len);
        i += best_len;
        if (out.items.len >= max) {
            out.deinit(gpa);
            return null;
        }
        if (i + block <= target.len) h = hashOf(target[i..][0..block]);
    }
    pending += target.len - i;
    try putIn(gpa, &out, target[target.len - pending ..]);
    if (out.items.len >= max) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

fn writeVarint(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: usize) !void {
    var v: u64 = value;
    while (v >= 0x80) : (v >>= 7) try out.append(gpa, @as(u8, @truncate(v)) | 0x80);
    try out.append(gpa, @truncate(v));
}

/// `bytes` as inserts of at most 127.
fn putIn(gpa: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = @min(rest.len, 127);
        try out.append(gpa, @intCast(n));
        try out.appendSlice(gpa, rest[0..n]);
        rest = rest[n..];
    }
}

/// A copy of `len` (at most `max_copy`) bytes of the base at `at`: the
/// offset's and size's non-zero bytes, flagged in the op.
fn copy(gpa: std.mem.Allocator, out: *std.ArrayList(u8), at: usize, len: usize) !void {
    var buf: [8]u8 = undefined;
    var n: usize = 1;
    var op: u8 = 0x80;
    const offset: u32 = @intCast(at);
    for (0..4) |k| {
        const b: u8 = @truncate(offset >> @intCast(8 * k));
        if (b != 0) {
            op |= @as(u8, 1) << @intCast(k);
            buf[n] = b;
            n += 1;
        }
    }
    const size: u32 = @intCast(len);
    for (0..3) |k| {
        const b: u8 = @truncate(size >> @intCast(8 * k));
        if (b != 0) {
            op |= @as(u8, 0x10) << @intCast(k);
            buf[n] = b;
            n += 1;
        }
    }
    buf[0] = op;
    try out.appendSlice(gpa, buf[0..n]);
}

const testing = std.testing;

test "a delta copies runs of the base and puts bytes in" {
    const base = "hello, world";
    // base 12, result 13: copy 0..7 ("hello, "), insert "there!".
    const delta = "\x0c\x0d" ++ "\x90\x07" ++ "\x06there!";
    const out = try apply(testing.allocator, base, delta, 1 << 20);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello, there!", out);
    try testing.expectEqual(@as(u64, 13), try resultSize(delta));
    // An offset byte: copy 7..12 ("world").
    const d2 = "\x0c\x05" ++ "\x91\x07\x05";
    const o2 = try apply(testing.allocator, base, d2, 1 << 20);
    defer testing.allocator.free(o2);
    try testing.expectEqualStrings("world", o2);
    try testing.expectError(error.TooLarge, apply(testing.allocator, base, delta, 12));
}

test "a copy of size 0 copies 0x10000 bytes" {
    const base = try testing.allocator.alloc(u8, 0x10000);
    defer testing.allocator.free(base);
    for (base, 0..) |*b, i| b.* = @truncate(i);
    const delta = "\x80\x80\x04" ++ "\x80\x80\x04" ++ "\x80";
    const out = try apply(testing.allocator, base, delta, 1 << 20);
    defer testing.allocator.free(out);
    try testing.expectEqualSlices(u8, base, out);
}

test "deltas that don't fit their base or themselves are refused" {
    const base = "hello, world";
    for ([_][]const u8{
        "\x0b\x05\x05abcde", // wrong base size
        "\x0c\x06\x05abcde", // result shorter than stated
        "\x0c\x04\x05abcde", // insert past the result
        "\x0c\x05\x05abc", // insert past the delta
        "\x0c\x05\x91\x0a\x05", // copy past the base
        "\x0c\x05\x91", // cut copy
        "\x0c\x05\x00", // reserved
        "\x0c", // no result size
        "\x8c\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80", // a size past 64 bits
    }) |bad| try testing.expectError(error.Malformed, apply(testing.allocator, base, bad, 1 << 20));
}

test "every prefix and byte flip of a delta: an error or a result, never a crash" {
    const base = "hello, world, hello again";
    const delta = "\x19\x14" ++ "\x90\x07" ++ "\x06there!" ++ "\x91\x0e\x07";
    var buf: [delta.len]u8 = undefined;
    for (0..delta.len + 1) |n| {
        if (apply(testing.allocator, base, delta[0..n], 1 << 20)) |o| testing.allocator.free(o) else |_| {}
    }
    for (0..delta.len) |i| for (0..8) |bit| {
        buf = delta.*;
        buf[i] ^= @as(u8, 1) << @intCast(bit);
        if (apply(testing.allocator, base, &buf, 1 << 20)) |o| testing.allocator.free(o) else |_| {}
    };
}

test "a copy of 256 KiB in two bytes, its third size byte alone, is taken (#469)" {
    const base = try testing.allocator.alloc(u8, 0x40000);
    defer testing.allocator.free(base);
    for (base, 0..) |*b, i| b.* = @truncate(i *% 7);
    // Base and result 0x40000 (varints 80 80 10), then copy offset 0, size 0x04 << 16.
    const delta = "\x80\x80\x10" ++ "\x80\x80\x10" ++ "\xc0\x04";
    const out = try apply(testing.allocator, base, delta, 1 << 20);
    defer testing.allocator.free(out);
    try testing.expectEqualSlices(u8, base, out);
}

test "a result size more than the ops could make is refused before anything is allocated" {
    // Base 0 bytes; result stated as 512 MiB; one insert op.
    const d = [_]u8{ 0x00, 0x80, 0x80, 0x80, 0x80, 0x02, 0x01, 'x' };
    var fail: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.Malformed, apply(fail.allocator(), "", &d, 1 << 30));
}

/// Random bytes of `len`, from `seed`.
fn noise(gpa: std.mem.Allocator, seed: u64, len: usize) ![]u8 {
    const out = try gpa.alloc(u8, len);
    var rng: std.Random.DefaultPrng = .init(seed);
    rng.random().bytes(out);
    return out;
}

test "create: a target edited from its base round-trips through apply, small (#462)" {
    const gpa = testing.allocator;
    for (0..40) |seed| {
        var rng: std.Random.DefaultPrng = .init(seed);
        const r = rng.random();
        const base = try noise(gpa, seed, 1 + r.uintLessThan(usize, 200_000));
        defer gpa.free(base);
        // A few edits: bytes put in, taken out, changed.
        var target: std.ArrayList(u8) = .empty;
        defer target.deinit(gpa);
        try target.appendSlice(gpa, base);
        for (0..r.uintLessThan(usize, 6)) |_| {
            const at = r.uintLessThan(usize, target.items.len + 1);
            switch (r.uintLessThan(u8, 3)) {
                0 => try target.insertSlice(gpa, at, "something new put in here"),
                1 => target.replaceRangeAssumeCapacity(at, @min(target.items.len - at, 300), ""),
                else => if (at < target.items.len) {
                    target.items[at] ^= 0x55;
                },
            }
        }
        var ix = try Index.init(gpa, base);
        defer ix.deinit(gpa);
        const d = (try create(gpa, &ix, target.items, std.math.maxInt(usize))).?;
        defer gpa.free(d);
        const back = try apply(gpa, base, d, 1 << 30);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, target.items, back);
        if (base.len > 10_000) try testing.expect(d.len < 2_000);
    }
}

test "create: unrelated, empty and repeated targets; nothing past max (#462)" {
    const gpa = testing.allocator;
    const a = try noise(gpa, 1, 50_000);
    defer gpa.free(a);
    const b = try noise(gpa, 2, 50_000);
    defer gpa.free(b);
    var ix = try Index.init(gpa, a);
    defer ix.deinit(gpa);
    try testing.expectEqual(null, try create(gpa, &ix, b, b.len / 2));
    // Empty base, empty target, a base of one byte repeated.
    const zeros = try gpa.alloc(u8, 300_000);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    for ([_][2][]const u8{ .{ "", "abc" }, .{ "abc", "" }, .{ zeros, zeros[0..299_999] }, .{ zeros[0..20], zeros }, .{ a, a } }) |pair| {
        var x = try Index.init(gpa, pair[0]);
        defer x.deinit(gpa);
        const d = (try create(gpa, &x, pair[1], std.math.maxInt(usize))).?;
        defer gpa.free(d);
        const back = try apply(gpa, pair[0], d, 1 << 30);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, pair[1], back);
        if (pair[1].len > 1000 and pair[0].len > 1000) try testing.expect(d.len < 200);
    }
}
