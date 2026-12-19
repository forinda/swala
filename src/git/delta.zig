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
