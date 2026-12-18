// SPDX-License-Identifier: MIT

//! The interpreter's contract with the validator, checked (#291): the
//! interpreter (`interp.zig`) indexes its operand stack, locals, globals,
//! functions, branch tables and code by what the validator compiled,
//! without checks of its own, for speed. A validator bug in a recorded
//! `max_stack` or a branch's landing height would let a hostile module
//! read and write past the stack. So before an instance runs anything,
//! each compiled function is walked once here, independently of how the
//! validator worked its heights out:
//!
//! - the stack's height at each instruction is one number, whichever way
//!   it's reached (falling through, a branch forward or back), and stays
//!   between the function's locals and its `max_stack`;
//! - every pop finds that many operands above the locals; a branch keeps
//!   no more than there are and lands no higher than they are;
//! - every index the interpreter follows is in range: locals, globals,
//!   functions, types, branch tables, jump targets; the code never runs
//!   off its end.
//!
//! Code no edge reaches (after an unconditional branch, until a branch
//! lands) never runs and isn't walked. One pass, linear in the code: the
//! cost is at instantiation, none while running. What's checked is the
//! memory safety of the interpreter, not the module's types (the
//! validator's): a frame's slots hold `u64`s whatever was meant.
//! WebAssembly's validation algorithm, which the validator follows:
//! https://webassembly.github.io/spec/core/appendix/algorithm.html

const std = @import("std");
const reader = @import("reader.zig");
const validate = @import("validate.zig");

const Module = reader.Module;
const Func = validate.Func;
const Op = validate.Op;

pub const Error = error{ OutOfMemory, Invalid };

/// Checks every compiled function of `m`; `func_types` the type of each
/// function, imports first, `globals` how many globals the instance has.
/// `Invalid` says why in `diag`.
pub fn check(gpa: std.mem.Allocator, m: *const Module, func_types: []const u32, globals: usize, diag: ?*reader.Diagnostics) Error!void {
    if (m.compiled.len != m.code.len or func_types.len < m.compiled.len) return fail(diag, "compiled functions missing");
    const imports = func_types.len - m.compiled.len;
    var heights: std.ArrayList(u32) = .empty;
    defer heights.deinit(gpa);
    for (m.compiled, 0..) |*f, n| {
        try heights.resize(gpa, f.code.len);
        @memset(heights.items, unseen);
        const ctx: Ctx = .{ .m = m, .f = f, .func_types = func_types, .globals = globals, .heights = heights.items };
        if (func_types[imports + n] >= m.types.len or f.type_index != func_types[imports + n]) return fail(diag, "a compiled function's type isn't its own");
        ctx.walk() catch return fail(diag, "a compiled function leaves its frame");
    }
}

fn fail(diag: ?*reader.Diagnostics, message: []const u8) error{Invalid} {
    if (diag) |d| d.* = .{ .message = message };
    return error.Invalid;
}

/// No height known: not reached yet.
const unseen = std.math.maxInt(u32);

const Ctx = struct {
    m: *const Module,
    f: *const Func,
    func_types: []const u32,
    globals: usize,
    /// The height at each instruction, from the frame's base.
    heights: []u32,

    fn walk(c: Ctx) error{Invalid}!void {
        const f = c.f;
        const params = c.m.types[f.type_index].params.len;
        const results = c.m.types[f.type_index].results.len;
        // A height of `unseen` would read as none known.
        if (params > f.locals or f.locals > f.max_stack or f.max_stack == unseen) return error.Invalid;
        // The height falling through to the next instruction; null when
        // nothing does.
        var h: ?u32 = f.locals;
        for (f.code, 0..) |i, pc| {
            const seen = c.heights[pc];
            if (h) |now| {
                if (seen != unseen and seen != now) return error.Invalid;
                c.heights[pc] = now;
            } else if (seen != unseen) h = seen;
            var s = h orelse continue;
            switch (i.op) {
                .@"unreachable" => h = null,
                .nop => {},
                .@"if" => {
                    s = try c.pop(s, 1);
                    try c.jump(pc, i.a, s);
                    h = s;
                },
                .@"else" => {
                    try c.jump(pc, i.a, s);
                    h = null;
                },
                .br => {
                    try c.branch(pc, s, i.a, i.b, i.imm);
                    h = null;
                },
                .br_if => {
                    s = try c.pop(s, 1);
                    try c.branch(pc, s, i.a, i.b, i.imm);
                    h = s;
                },
                .br_table => {
                    s = try c.pop(s, 1);
                    if (i.b == 0 or i.a > f.targets.len or i.b > f.targets.len - i.a) return error.Invalid;
                    for (f.targets[i.a..][0..i.b]) |t| try c.branch(pc, s, t.pc, t.arity, t.height);
                    h = null;
                },
                .@"return" => {
                    _ = try c.pop(s, results);
                    h = null;
                },
                .call, .call_indirect => {
                    var type_index: u32 = undefined;
                    if (i.op == .call) {
                        if (i.a >= c.func_types.len) return error.Invalid;
                        type_index = c.func_types[i.a];
                    } else {
                        s = try c.pop(s, 1);
                        type_index = i.a;
                    }
                    if (type_index >= c.m.types.len) return error.Invalid;
                    const t = c.m.types[type_index];
                    h = try c.push(try c.pop(s, t.params.len), t.results.len);
                },
                .drop => h = try c.pop(s, 1),
                .select => h = try c.push(try c.pop(s, 3), 1),
                .@"local.get" => h = try c.push(try c.local(s, i.a), 1),
                .@"local.set" => h = try c.pop(try c.local(s, i.a), 1),
                .@"local.tee" => h = try c.push(try c.pop(try c.local(s, i.a), 1), 1),
                .@"global.get" => h = try c.push(try c.global(s, i.a), 1),
                .@"global.set" => h = try c.pop(try c.global(s, i.a), 1),
                .@"i32.load",
                .@"i64.load",
                .@"f32.load",
                .@"f64.load",
                .@"i32.load8_s",
                .@"i32.load8_u",
                .@"i32.load16_s",
                .@"i32.load16_u",
                .@"i64.load8_s",
                .@"i64.load8_u",
                .@"i64.load16_s",
                .@"i64.load16_u",
                .@"i64.load32_s",
                .@"i64.load32_u",
                .@"memory.grow",
                => h = try c.push(try c.pop(s, 1), 1),
                .@"i32.store",
                .@"i64.store",
                .@"f32.store",
                .@"f64.store",
                .@"i32.store8",
                .@"i32.store16",
                .@"i64.store8",
                .@"i64.store16",
                .@"i64.store32",
                => h = try c.pop(s, 2),
                .@"memory.size", .@"i32.const", .@"i64.const", .@"f32.const", .@"f64.const" => h = try c.push(s, 1),
                .@"memory.copy", .@"memory.fill" => h = try c.pop(s, 3),
                .@"local.get2" => {
                    // Both gets, then on past the second, which stays for
                    // a branch landing on it (a loop's start): it's walked
                    // as if the first ran alone, and both ways must meet.
                    const both = try c.push(try c.local(try c.local(s, i.a), i.b), 2);
                    try c.jump(pc, pc + 2, both);
                    h = s + 1;
                },
                else => {
                    const n = @backingInt(i.op);
                    if (n >= 0x45 and n <= 0xc4) {
                        const sig = validate.numSig(@intCast(n));
                        h = try c.push(try c.pop(s, if (sig.b == null) 1 else 2), 1);
                    } else if (n >= 0x100 and n <= 0x107) {
                        // The saturating truncations.
                        h = try c.push(try c.pop(s, 1), 1);
                    } else if (n >= 0x300 and n <= 0x3ff and fusedBinary(@intCast(n - 0x300))) {
                        // A constant and the binary op after it: one
                        // operand in, one out, on past the second.
                        try c.jump(pc, pc + 2, try c.push(try c.pop(s, 1), 1));
                        h = try c.push(s, 1);
                    } else return error.Invalid;
                },
            }
        }
        // Falling off the end: past the code.
        if (h != null) return error.Invalid;
    }

    /// `n` operands popped from height `s`, none of them locals.
    fn pop(c: Ctx, s: u32, n: usize) error{Invalid}!u32 {
        if (n > s - c.f.locals) return error.Invalid;
        return s - @as(u32, @intCast(n));
    }

    /// `n` operands pushed on height `s`, within the frame.
    fn push(c: Ctx, s: u32, n: usize) error{Invalid}!u32 {
        if (n > c.f.max_stack - s) return error.Invalid;
        return s + @as(u32, @intCast(n));
    }

    fn local(c: Ctx, s: u32, index: u32) error{Invalid}!u32 {
        if (index >= c.f.locals) return error.Invalid;
        return s;
    }

    fn global(c: Ctx, s: u32, index: u32) error{Invalid}!u32 {
        if (index >= c.globals) return error.Invalid;
        return s;
    }

    /// A branch from height `s` keeping `arity` values, landing them at
    /// `height` (the interpreter's `land`), then on at `to`. Landing no
    /// lower than the locals and no higher than the values kept, which
    /// are then operands, not locals.
    fn branch(c: Ctx, from: usize, s: u32, to: u32, arity: u32, height: u64) error{Invalid}!void {
        if (height < c.f.locals or arity > s or height > s - arity) return error.Invalid;
        try c.jump(from, to, @intCast(height + arity));
    }

    /// Control going on at `to` with height `s`: ahead, its height noted
    /// (or matched); behind, matched with the height it was walked at.
    fn jump(c: Ctx, from: usize, to: usize, s: u32) error{Invalid}!void {
        if (to >= c.f.code.len) return error.Invalid;
        const seen = c.heights[to];
        if (to <= from) {
            if (seen != s) return error.Invalid;
        } else if (seen == unseen) {
            c.heights[to] = s;
        } else if (seen != s) return error.Invalid;
    }
};

/// Whether `op` is a binary op the validator fuses a constant into.
fn fusedBinary(op: u8) bool {
    const b: Op = @fromBackingInt(@as(u16, op));
    return validate.fusedImm(.@"i32.const", b) != null or validate.fusedImm(.@"i64.const", b) != null;
}

// Tests: code a validator bug could compile, refused before it runs.

const testing = std.testing;
const Instance = @import("Instance.zig");
const Instr = validate.Instr;

/// `body` (in `run` () → i32) read and validated, its compiled code
/// copied for `breakIt` to change as a validator bug would, then
/// instantiated: the error, or null when it instantiates.
fn broken(body: []const u8, breakIt: *const fn (fs: []Func, code: []Instr) void) !?anyerror {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try reader.parse(testing.allocator, try @import("gen_test.zig").module(a, body), .{}, null);
    defer m.deinit();
    try validate.validate(testing.allocator, &m, .{}, null);
    const fs = try a.dupe(Func, m.compiled);
    for (fs) |*f| f.code = try a.dupe(Instr, f.code);
    breakIt(fs, @constCast(fs[0].code));
    m.compiled = fs;
    var d: reader.Diagnostics = .{};
    var inst = Instance.init(testing.allocator, &m, &.{}, .{}, &d) catch |e| return @as(?anyerror, e);
    inst.deinit();
    return null;
}

/// i32.const 1 i32.const 2 i32.add: three instructions, then `return`.
const add = "\x41\x01\x41\x02\x6a";

fn expectRefused(body: []const u8, breakIt: *const fn (fs: []Func, code: []Instr) void) !void {
    try testing.expectEqual(@as(?anyerror, error.Invalid), try broken(body, breakIt));
}

test "wasm verify (#291): code as compiled instantiates" {
    try testing.expectEqual(null, try broken(add, struct {
        fn f(_: []Func, _: []Instr) void {}
    }.f));
}

test "wasm verify (#291): a max_stack recorded too low, or below the locals" {
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            fs[0].max_stack = 0;
        }
    }.f);
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            fs[1].locals = 1 << 30;
        }
    }.f);
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            fs[1].locals = fs[1].max_stack + 1;
        }
    }.f);
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            fs[0].max_stack = std.math.maxInt(u32);
        }
    }.f);
    // Fewer locals than parameters: the interpreter would zero below them.
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            fs[2].locals = 1;
        }
    }.f);
}

test "wasm verify (#291): an operand popped from an empty stack" {
    inline for (.{ Op.drop, Op.@"i32.add", Op.select, Op.@"memory.fill", Op.@"local.set" }) |op| {
        try expectRefused(add, struct {
            fn f(_: []Func, code: []Instr) void {
                code[0] = .{ .op = op };
            }
        }.f);
    }
}

test "wasm verify (#291): a branch landing above the stack, below the locals or keeping more than it holds" {
    // block (result i32) i32.const 1 br 0 end: the br is the second.
    const body = "\x02\x7f\x41\x01\x0c\x00\x0b";
    inline for (.{ 1 << 40, 1000, 2 }) |height| {
        try expectRefused(body, struct {
            fn f(_: []Func, code: []Instr) void {
                code[1].imm = height;
            }
        }.f);
    }
    inline for (.{ 2, std.math.maxInt(u32) }) |arity| {
        try expectRefused(body, struct {
            fn f(_: []Func, code: []Instr) void {
                code[1].b = arity;
            }
        }.f);
    }
    // Landing below the locals (one more made for it).
    try expectRefused(body, struct {
        fn f(fs: []Func, code: []Instr) void {
            fs[0].locals = 1;
            fs[0].max_stack += 1;
            code[1].b = 0;
        }
    }.f);
    // Past the code's end (just past too), and into the middle of a
    // height it doesn't have.
    inline for (.{ 1000, 3, 0 }) |to| {
        try expectRefused(body, struct {
            fn f(_: []Func, code: []Instr) void {
                code[1].a = to;
            }
        }.f);
    }
}

test "wasm verify (#291): a br_table's entries out of its function's table" {
    // block block i32.const 0 br_table 0 1 end end i32.const 0
    const body = "\x02\x40\x02\x40\x41\x00\x0e\x01\x00\x01\x0b\x0b\x41\x00";
    inline for (.{ .{ 0, 0 }, .{ 0, 3 }, .{ 5, 1 }, .{ std.math.maxInt(u32), 2 } }) |ab| {
        try expectRefused(body, struct {
            fn f(_: []Func, code: []Instr) void {
                code[1].a = ab[0];
                code[1].b = ab[1];
            }
        }.f);
    }
    try expectRefused(body, struct {
        fn f(fs: []Func, _: []Instr) void {
            @constCast(fs[0].targets)[1].height = 7;
        }
    }.f);
}

test "wasm verify (#291): a return or a call with fewer operands than it takes" {
    try expectRefused(add, struct {
        fn f(_: []Func, code: []Instr) void {
            code[0] = .{ .op = .@"return" };
        }
    }.f);
    // Calls to the identity (one parameter) and subtract (two) with
    // nothing pushed; to a function or a type that isn't there.
    inline for (.{ Instr{ .op = .call, .a = 1 }, Instr{ .op = .call, .a = 2 }, Instr{ .op = .call, .a = 3 }, Instr{ .op = .call_indirect, .a = 3 } }) |bad| {
        try expectRefused(add, struct {
            fn f(_: []Func, code: []Instr) void {
                code[1] = bad;
            }
        }.f);
    }
}

test "wasm verify (#291): locals and globals that aren't there, an op that isn't one, the code's end" {
    inline for (.{
        Instr{ .op = .@"local.get", .a = 0 },
        Instr{ .op = .@"local.get2", .a = 0, .b = 0 },
        Instr{ .op = .@"global.get", .a = 0 },
        Instr{ .op = @fromBackingInt(0x2ff) },
        Instr{ .op = @fromBackingInt(0x345) },
    }) |bad| {
        try expectRefused(add, struct {
            fn f(_: []Func, code: []Instr) void {
                code[0] = bad;
            }
        }.f);
    }
    // An op that isn't one, in place of i32.eqz (one in, one out).
    try expectRefused("\x41\x05\x45", struct {
        fn f(_: []Func, code: []Instr) void {
            code[1] = .{ .op = @fromBackingInt(0x2ff) };
        }
    }.f);
    // The return taken away: falling off the end.
    try expectRefused("\x41\x05", struct {
        fn f(fs: []Func, code: []Instr) void {
            fs[0].code = code[0 .. code.len - 1];
        }
    }.f);
    // A fused pair as the last instruction: its step past the second
    // half is past the end.
    try expectRefused(add, struct {
        fn f(_: []Func, code: []Instr) void {
            code[code.len - 1] = .{ .op = @fromBackingInt(0x36a) };
        }
    }.f);
}

test "wasm verify (#291): a function compiled for another type" {
    // The identity, (i32) → i32, compiled as () → i32.
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            fs[1].type_index = 0;
        }
    }.f);
}

test "wasm verify (#291): a fused pair whose second half alone would leave another height" {
    // i32.const 1 i32.const 2 i32.add: the second const and the add
    // fused, the add (still there for a branch to it) made a nop.
    try expectRefused(add, struct {
        fn f(_: []Func, code: []Instr) void {
            code[2] = .{ .op = .nop };
        }
    }.f);
    // subtract: local.get 0 local.get 1 fused likewise, the sub after
    // made a nop too, so the second half alone ends well.
    try expectRefused(add, struct {
        fn f(fs: []Func, _: []Instr) void {
            const code = @constCast(fs[2].code);
            code[1] = .{ .op = .nop };
            code[2] = .{ .op = .nop };
        }
    }.f);
}

test "wasm verify (#291): two heights at one instruction" {
    // i32.const 1 if (result i32) i32.const 2 else i32.const 3 end
    const body = "\x41\x01\x04\x7f\x41\x02\x05\x41\x03\x0b";
    // The else's jump to the end made to carry another height: met by
    // the else branch falling through.
    try expectRefused(body, struct {
        fn f(_: []Func, code: []Instr) void {
            for (code) |*i| if (i.op == .@"else") {
                i.* = .{ .op = .br, .a = i.a, .b = 0, .imm = 0 };
            };
        }
    }.f);
    // The else's jump moved onto the else branch's first instruction,
    // which the if's jump reaches at another height: two jumps ahead.
    try expectRefused(body, struct {
        fn f(_: []Func, code: []Instr) void {
            for (code, 0..) |*i, pc| if (i.op == .@"else") {
                i.a = @intCast(pc + 1);
            };
        }
    }.f);
}
