// SPDX-License-Identifier: MIT

//! Differential tests of the validator and interpreter (#291): modules
//! generated from random expression trees, each tree's value worked out
//! while it's written, so the generator is its own reference. Every
//! module must validate, pass `verify.zig` at instantiation and run to
//! that value: a wrong stack height recorded by the validator shows as
//! `error.Invalid` or a wrong value.
//!
//! The trees are i32 expressions: constants, binary ops, `select`, `if`
//! and `else`, blocks left by `br` with operands below them to drop, by
//! `br_if` taken or not, by `br_table` to one of two labels, loops, calls
//! (a frame each), and dead code after a branch (the polymorphic stack:
//! `unreachable`, ops popping what isn't there). Run over fixed seeds in
//! `zig build test`, and as a fuzz test (`zig build test --fuzz`) from the
//! seed the fuzzer gives.

const std = @import("std");
const reader = @import("reader.zig");
const validate = @import("validate.zig");
const Instance = @import("Instance.zig");

const testing = std.testing;

const Gen = struct {
    r: std.Random,
    out: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,

    fn byte(g: *Gen, b: u8) !void {
        try g.out.append(g.a, b);
    }

    fn bytes(g: *Gen, b: []const u8) !void {
        try g.out.appendSlice(g.a, b);
    }

    fn sleb(g: *Gen, v: i32) !void {
        var x: i64 = v;
        while (true) {
            const b: u8 = @intCast(x & 0x7f);
            x >>= 7;
            const done = (x == 0 and b & 0x40 == 0) or (x == -1 and b & 0x40 != 0);
            try g.byte(if (done) b else b | 0x80);
            if (done) return;
        }
    }

    fn constant(g: *Gen, v: i32) !i32 {
        try g.byte(0x41);
        try g.sleb(v);
        return v;
    }

    /// Code that can't run, after a branch: it pops what the stack
    /// doesn't hold, which only the polymorphic stack allows.
    fn dead(g: *Gen) !void {
        switch (g.r.uintLessThan(u8, 4)) {
            0 => try g.byte(0x00), // unreachable
            1 => try g.bytes("\x6a\x1a"), // i32.add drop
            2 => try g.bytes("\x1a\x1a\x1a"), // drop drop drop
            else => try g.bytes("\x6a\x6c\x1a"), // i32.add i32.mul drop
        }
    }

    /// An expression leaving one i32; its value.
    fn expr(g: *Gen, depth: u32) anyerror!i32 {
        if (depth == 0) return g.constant(g.r.int(i32));
        const d = depth - 1;
        switch (g.r.uintLessThan(u8, 11)) {
            0 => return g.constant(@as(i32, g.r.intRangeAtMost(i8, -64, 63))),
            1 => {
                const x = try g.expr(d);
                const y = try g.expr(d);
                const ops = [_]u8{ 0x6a, 0x6b, 0x6c, 0x71, 0x72, 0x73, 0x74, 0x76, 0x77, 0x46, 0x48 };
                const op = ops[g.r.uintLessThan(usize, ops.len)];
                try g.byte(op);
                const ux: u32 = @bitCast(x);
                const uy: u32 = @bitCast(y);
                return switch (op) {
                    0x6a => x +% y,
                    0x6b => x -% y,
                    0x6c => x *% y,
                    0x71 => x & y,
                    0x72 => x | y,
                    0x73 => x ^ y,
                    0x74 => @bitCast(ux << @intCast(uy % 32)),
                    0x76 => @bitCast(ux >> @intCast(uy % 32)),
                    0x77 => @bitCast(std.math.rotl(u32, ux, uy % 32)),
                    0x46 => @intFromBool(x == y),
                    else => @intFromBool(x < y),
                };
            },
            2 => {
                const x = try g.expr(d);
                const y = try g.expr(d);
                const c = try g.expr(d);
                try g.byte(0x1b); // select
                return if (c != 0) x else y;
            },
            3 => {
                const c = try g.expr(d);
                try g.bytes("\x04\x7f"); // if (result i32)
                const x = try g.expr(d);
                try g.byte(0x05);
                const y = try g.expr(d);
                try g.byte(0x0b);
                return if (c != 0) x else y;
            },
            4 => {
                // block (result i32) junk… x br 0 dead end: the junk below
                // dropped by the branch.
                try g.bytes("\x02\x7f");
                for (0..g.r.uintLessThan(u8, 4)) |_| _ = try g.expr(d);
                const x = try g.expr(d);
                try g.bytes("\x0c\x00");
                if (g.r.boolean()) try g.dead();
                try g.byte(0x0b);
                return x;
            },
            5 => {
                // block (result i32) x c br_if 0 drop y end
                try g.bytes("\x02\x7f");
                const x = try g.expr(d);
                const c = try g.expr(d);
                try g.bytes("\x0d\x00\x1a");
                const y = try g.expr(d);
                try g.byte(0x0b);
                return if (c != 0) x else y;
            },
            6 => {
                // block (result i32) block (result i32) junk x i br_table 0 1 end
                //   i32.const 1000 i32.add end: label 0 adds 1000, 1 doesn't.
                try g.bytes("\x02\x7f\x02\x7f");
                for (0..g.r.uintLessThan(u8, 3)) |_| _ = try g.expr(d);
                const x = try g.expr(d);
                const i = try g.expr(d);
                try g.bytes("\x0e\x01\x00\x01");
                if (g.r.boolean()) try g.dead();
                try g.bytes("\x0b\x41\xe8\x07\x6a\x0b");
                return if (@as(u32, @bitCast(i)) == 0) x +% 1000 else x;
            },
            7 => {
                // loop (result i32) x end
                try g.bytes("\x03\x7f");
                const x = try g.expr(d);
                try g.byte(0x0b);
                return x;
            },
            8 => {
                // x call 1 (the identity, a frame of its own)
                const x = try g.expr(d);
                try g.bytes("\x10\x01");
                return x;
            },
            9 => {
                // x y call 2 (subtract, two parameters)
                const x = try g.expr(d);
                const y = try g.expr(d);
                try g.bytes("\x10\x02");
                return x -% y;
            },
            else => {
                // block (result i32) x return-free tail: x br 0 out of a
                // nested block (result i32) two deep.
                try g.bytes("\x02\x7f\x02\x7f");
                const x = try g.expr(d);
                try g.bytes("\x0c\x01");
                if (g.r.boolean()) try g.dead();
                try g.bytes("\x0b\x1a"); // inner end, dropped (dead)
                try g.bytes("\x41\x00\x0b"); // (dead) i32.const 0, outer end
                return x;
            },
        }
    }
};

fn uleb(out: *std.ArrayList(u8), a: std.mem.Allocator, v: usize) !void {
    var x = v;
    while (true) {
        const b: u8 = @intCast(x & 0x7f);
        x >>= 7;
        try out.append(a, if (x == 0) b else b | 0x80);
        if (x == 0) return;
    }
}

fn section(out: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, body: []const u8) !void {
    try out.append(a, id);
    try uleb(out, a, body.len);
    try out.appendSlice(a, body);
}

/// A module: `run` () → i32 (function 0) with `body`, an identity (i32) → i32 (1) and a
/// subtraction (i32 i32) → i32 (2) for it to call.
pub fn module(a: std.mem.Allocator, body: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\x00asm\x01\x00\x00\x00");
    try section(&out, a, 1, "\x03\x60\x00\x01\x7f\x60\x01\x7f\x01\x7f\x60\x02\x7f\x7f\x01\x7f");
    try section(&out, a, 3, "\x03\x00\x01\x02");
    try section(&out, a, 7, "\x01\x03run\x00\x00");
    var code: std.ArrayList(u8) = .empty;
    try code.append(a, 3);
    try uleb(&code, a, body.len + 2);
    try code.append(a, 0); // no locals
    try code.appendSlice(a, body);
    try code.append(a, 0x0b);
    try code.appendSlice(a, "\x04\x00\x20\x00\x0b"); // local.get 0
    try code.appendSlice(a, "\x07\x00\x20\x00\x20\x01\x6b\x0b"); // local.get 0 local.get 1 i32.sub
    try section(&out, a, 10, code.items);
    return out.items;
}

/// One generated module from `seed`, run, its value checked.
fn one(seed: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(seed);
    var g: Gen = .{ .r = prng.random(), .a = a };
    const want = try g.expr(g.r.uintLessThan(u32, 7));
    const bytes = try module(a, g.out.items);
    var m = try reader.parse(testing.allocator, bytes, .{}, null);
    defer m.deinit();
    var d: reader.Diagnostics = .{};
    validate.validate(testing.allocator, &m, .{}, &d) catch |e| {
        std.debug.print("seed {d}: {t}: {s}\n", .{ seed, e, d.message });
        return e;
    };
    var inst = try Instance.init(testing.allocator, &m, &.{}, .{}, null);
    defer inst.deinit();
    var got: [1]u64 = undefined;
    inst.call("run", &.{}, &got) catch |e| {
        std.debug.print("seed {d}: {t}\n", .{ seed, e });
        return e;
    };
    if (@as(u32, @truncate(got[0])) != @as(u32, @bitCast(want))) {
        std.debug.print("seed {d}: got {d}, want {d}\n", .{ seed, @as(i32, @bitCast(@as(u32, @truncate(got[0])))), want });
        return error.TestUnexpectedResult;
    }
}

test "wasm differential (#291): generated modules validate and run to the value they were built for" {
    for (0..3000) |seed| try one(seed);
}

test "wasm differential (#291): fuzzed" {
    try testing.fuzz({}, struct {
        fn f(_: void, smith: *testing.Smith) anyerror!void {
            try one(smith.value(u64));
        }
    }.f, .{});
}

test "wasm differential (#291): the stack after unreachable, br, br_table and return, at block, loop and if ends" {
    const cases = [_]struct { body: []const u8, value: i32, max_stack: u32 }{
        // block (result i32) i32.const 1 br 0 i32.add end: the add pops
        // what the polymorphic stack gives.
        .{ .body = "\x02\x7f\x41\x01\x0c\x00\x6a\x0b", .value = 1, .max_stack = 1 },
        // block (result i32) i32.const 7 br 0 loop (result i32) unreachable
        //   i32.const 2 end end: a loop's end after unreachable.
        .{ .body = "\x02\x7f\x41\x07\x0c\x00\x03\x7f\x00\x41\x02\x0b\x0b", .value = 7, .max_stack = 1 },
        // i32.const 1 if (result i32) i32.const 5 return else i32.const 2 end
        .{ .body = "\x41\x01\x04\x7f\x41\x05\x0f\x05\x41\x02\x0b", .value = 5, .max_stack = 1 },
        // i32.const 1 i32.const 2 return i32.add: the top one returned.
        .{ .body = "\x41\x01\x41\x02\x0f\x6a", .value = 2, .max_stack = 2 },
        // block (result i32) block (result i32) i32.const 3 i32.const 0
        //   br_table 0 1 i32.mul end i32.const 100 i32.add end
        .{ .body = "\x02\x7f\x02\x7f\x41\x03\x41\x00\x0e\x01\x00\x01\x6c\x0b\x41\xe4\x00\x6a\x0b", .value = 103, .max_stack = 2 },
        // i32.const 9 block (result i32) i32.const 4 i32.const 1 br_if 0
        //   unreachable end i32.add: a value below the block, kept.
        .{ .body = "\x41\x09\x02\x7f\x41\x04\x41\x01\x0d\x00\x00\x0b\x6a", .value = 13, .max_stack = 3 },
    };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var m = try reader.parse(testing.allocator, try module(arena.allocator(), c.body), .{}, null);
        defer m.deinit();
        try validate.validate(testing.allocator, &m, .{}, null);
        try testing.expectEqual(c.max_stack, m.compiled[0].max_stack);
        var inst = try Instance.init(testing.allocator, &m, &.{}, .{}, null);
        defer inst.deinit();
        var got: [1]u64 = undefined;
        try inst.call("run", &.{}, &got);
        try testing.expectEqual(c.value, @as(i32, @bitCast(@as(u32, @truncate(got[0])))));
    }
}
