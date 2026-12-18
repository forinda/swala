// SPDX-License-Identifier: MIT

//! Validation (https://webassembly.github.io/spec/core/valid/): a module
//! read by `reader.zig` checked whole, and each function's body type
//! checked by the spec's algorithm
//! (https://webassembly.github.io/spec/core/appendix/algorithm.html) as it
//! is compiled into `Func`, the flat form the interpreter runs.
//!
//! The algorithm keeps a stack of operand types and one of control frames
//! (blocks, loops, ifs). After `unreachable`, `br`, `br_table` or `return`
//! the rest of the block is unreachable: popping past its start gives
//! "any type", so dead code still type checks without values.
//!
//! The compiled form is resolved as far as it can be, so the interpreter
//! checks nothing the validator proved: `block`, `loop` and `end` vanish;
//! `if` becomes a jump when its condition is zero and `else` a jump to the
//! end; every branch carries its target, the number of values it keeps and
//! the stack height they land at (locals included), so no label stack is
//! needed at run time. A function's highest stack is recorded for its
//! frame.
//!
//! Bodies are untrusted like the rest of the module: unknown opcodes are
//! `Malformed`, Lime 1's missing proposals `Unsupported` by name, nesting
//! and stack height bounded by `Limits`.

const std = @import("std");
const reader = @import("reader.zig");
const Module = reader.Module;
const ValType = reader.ValType;
const FuncType = reader.FuncType;
const Reader = reader.Reader;
const Error = reader.Error;
const Diagnostics = reader.Diagnostics;

/// An instruction of the compiled form: a WebAssembly opcode (0xfc's as
/// 0x100 plus the sub-opcode) with its immediates resolved.
pub const Op = enum(u16) {
    @"unreachable" = 0x0,
    nop = 0x1,
    @"if" = 0x4,
    @"else" = 0x5,
    br = 0xc,
    br_if = 0xd,
    br_table = 0xe,
    @"return" = 0xf,
    call = 0x10,
    call_indirect = 0x11,
    drop = 0x1a,
    select = 0x1b,
    @"local.get" = 0x20,
    @"local.set" = 0x21,
    @"local.tee" = 0x22,
    @"global.get" = 0x23,
    @"global.set" = 0x24,
    @"i32.load" = 0x28,
    @"i64.load" = 0x29,
    @"f32.load" = 0x2a,
    @"f64.load" = 0x2b,
    @"i32.load8_s" = 0x2c,
    @"i32.load8_u" = 0x2d,
    @"i32.load16_s" = 0x2e,
    @"i32.load16_u" = 0x2f,
    @"i64.load8_s" = 0x30,
    @"i64.load8_u" = 0x31,
    @"i64.load16_s" = 0x32,
    @"i64.load16_u" = 0x33,
    @"i64.load32_s" = 0x34,
    @"i64.load32_u" = 0x35,
    @"i32.store" = 0x36,
    @"i64.store" = 0x37,
    @"f32.store" = 0x38,
    @"f64.store" = 0x39,
    @"i32.store8" = 0x3a,
    @"i32.store16" = 0x3b,
    @"i64.store8" = 0x3c,
    @"i64.store16" = 0x3d,
    @"i64.store32" = 0x3e,
    @"memory.size" = 0x3f,
    @"memory.grow" = 0x40,
    @"i32.const" = 0x41,
    @"i64.const" = 0x42,
    @"f32.const" = 0x43,
    @"f64.const" = 0x44,
    @"i32.eqz" = 0x45,
    @"i32.eq" = 0x46,
    @"i32.ne" = 0x47,
    @"i32.lt_s" = 0x48,
    @"i32.lt_u" = 0x49,
    @"i32.gt_s" = 0x4a,
    @"i32.gt_u" = 0x4b,
    @"i32.le_s" = 0x4c,
    @"i32.le_u" = 0x4d,
    @"i32.ge_s" = 0x4e,
    @"i32.ge_u" = 0x4f,
    @"i64.eqz" = 0x50,
    @"i64.eq" = 0x51,
    @"i64.ne" = 0x52,
    @"i64.lt_s" = 0x53,
    @"i64.lt_u" = 0x54,
    @"i64.gt_s" = 0x55,
    @"i64.gt_u" = 0x56,
    @"i64.le_s" = 0x57,
    @"i64.le_u" = 0x58,
    @"i64.ge_s" = 0x59,
    @"i64.ge_u" = 0x5a,
    @"f32.eq" = 0x5b,
    @"f32.ne" = 0x5c,
    @"f32.lt" = 0x5d,
    @"f32.gt" = 0x5e,
    @"f32.le" = 0x5f,
    @"f32.ge" = 0x60,
    @"f64.eq" = 0x61,
    @"f64.ne" = 0x62,
    @"f64.lt" = 0x63,
    @"f64.gt" = 0x64,
    @"f64.le" = 0x65,
    @"f64.ge" = 0x66,
    @"i32.clz" = 0x67,
    @"i32.ctz" = 0x68,
    @"i32.popcnt" = 0x69,
    @"i32.add" = 0x6a,
    @"i32.sub" = 0x6b,
    @"i32.mul" = 0x6c,
    @"i32.div_s" = 0x6d,
    @"i32.div_u" = 0x6e,
    @"i32.rem_s" = 0x6f,
    @"i32.rem_u" = 0x70,
    @"i32.and" = 0x71,
    @"i32.or" = 0x72,
    @"i32.xor" = 0x73,
    @"i32.shl" = 0x74,
    @"i32.shr_s" = 0x75,
    @"i32.shr_u" = 0x76,
    @"i32.rotl" = 0x77,
    @"i32.rotr" = 0x78,
    @"i64.clz" = 0x79,
    @"i64.ctz" = 0x7a,
    @"i64.popcnt" = 0x7b,
    @"i64.add" = 0x7c,
    @"i64.sub" = 0x7d,
    @"i64.mul" = 0x7e,
    @"i64.div_s" = 0x7f,
    @"i64.div_u" = 0x80,
    @"i64.rem_s" = 0x81,
    @"i64.rem_u" = 0x82,
    @"i64.and" = 0x83,
    @"i64.or" = 0x84,
    @"i64.xor" = 0x85,
    @"i64.shl" = 0x86,
    @"i64.shr_s" = 0x87,
    @"i64.shr_u" = 0x88,
    @"i64.rotl" = 0x89,
    @"i64.rotr" = 0x8a,
    @"f32.abs" = 0x8b,
    @"f32.neg" = 0x8c,
    @"f32.ceil" = 0x8d,
    @"f32.floor" = 0x8e,
    @"f32.trunc" = 0x8f,
    @"f32.nearest" = 0x90,
    @"f32.sqrt" = 0x91,
    @"f32.add" = 0x92,
    @"f32.sub" = 0x93,
    @"f32.mul" = 0x94,
    @"f32.div" = 0x95,
    @"f32.min" = 0x96,
    @"f32.max" = 0x97,
    @"f32.copysign" = 0x98,
    @"f64.abs" = 0x99,
    @"f64.neg" = 0x9a,
    @"f64.ceil" = 0x9b,
    @"f64.floor" = 0x9c,
    @"f64.trunc" = 0x9d,
    @"f64.nearest" = 0x9e,
    @"f64.sqrt" = 0x9f,
    @"f64.add" = 0xa0,
    @"f64.sub" = 0xa1,
    @"f64.mul" = 0xa2,
    @"f64.div" = 0xa3,
    @"f64.min" = 0xa4,
    @"f64.max" = 0xa5,
    @"f64.copysign" = 0xa6,
    @"i32.wrap_i64" = 0xa7,
    @"i32.trunc_f32_s" = 0xa8,
    @"i32.trunc_f32_u" = 0xa9,
    @"i32.trunc_f64_s" = 0xaa,
    @"i32.trunc_f64_u" = 0xab,
    @"i64.extend_i32_s" = 0xac,
    @"i64.extend_i32_u" = 0xad,
    @"i64.trunc_f32_s" = 0xae,
    @"i64.trunc_f32_u" = 0xaf,
    @"i64.trunc_f64_s" = 0xb0,
    @"i64.trunc_f64_u" = 0xb1,
    @"f32.convert_i32_s" = 0xb2,
    @"f32.convert_i32_u" = 0xb3,
    @"f32.convert_i64_s" = 0xb4,
    @"f32.convert_i64_u" = 0xb5,
    @"f32.demote_f64" = 0xb6,
    @"f64.convert_i32_s" = 0xb7,
    @"f64.convert_i32_u" = 0xb8,
    @"f64.convert_i64_s" = 0xb9,
    @"f64.convert_i64_u" = 0xba,
    @"f64.promote_f32" = 0xbb,
    @"i32.reinterpret_f32" = 0xbc,
    @"i64.reinterpret_f64" = 0xbd,
    @"f32.reinterpret_i32" = 0xbe,
    @"f64.reinterpret_i64" = 0xbf,
    @"i32.extend8_s" = 0xc0,
    @"i32.extend16_s" = 0xc1,
    @"i64.extend8_s" = 0xc2,
    @"i64.extend16_s" = 0xc3,
    @"i64.extend32_s" = 0xc4,
    @"i32.trunc_sat_f32_s" = 0x100,
    @"i32.trunc_sat_f32_u" = 0x101,
    @"i32.trunc_sat_f64_s" = 0x102,
    @"i32.trunc_sat_f64_u" = 0x103,
    @"i64.trunc_sat_f32_s" = 0x104,
    @"i64.trunc_sat_f32_u" = 0x105,
    @"i64.trunc_sat_f64_s" = 0x106,
    @"i64.trunc_sat_f64_u" = 0x107,
    @"memory.copy" = 0x10a,
    @"memory.fill" = 0x10b,
    // Fused pairs (`fuse`): never in a module, made by the compiler.
    /// `local.get a; local.get b`.
    @"local.get2" = 0x200,
    /// `<t>.const imm` and the binary op of `t` after it: 0x300 plus the op.
    @"i32.eq_imm" = 0x346,
    @"i32.ne_imm" = 0x347,
    @"i32.lt_s_imm" = 0x348,
    @"i32.lt_u_imm" = 0x349,
    @"i32.gt_s_imm" = 0x34a,
    @"i32.gt_u_imm" = 0x34b,
    @"i32.le_s_imm" = 0x34c,
    @"i32.le_u_imm" = 0x34d,
    @"i32.ge_s_imm" = 0x34e,
    @"i32.ge_u_imm" = 0x34f,
    @"i64.eq_imm" = 0x351,
    @"i64.ne_imm" = 0x352,
    @"i64.lt_s_imm" = 0x353,
    @"i64.lt_u_imm" = 0x354,
    @"i64.gt_s_imm" = 0x355,
    @"i64.gt_u_imm" = 0x356,
    @"i64.le_s_imm" = 0x357,
    @"i64.le_u_imm" = 0x358,
    @"i64.ge_s_imm" = 0x359,
    @"i64.ge_u_imm" = 0x35a,
    @"i32.add_imm" = 0x36a,
    @"i32.sub_imm" = 0x36b,
    @"i32.mul_imm" = 0x36c,
    @"i32.div_s_imm" = 0x36d,
    @"i32.div_u_imm" = 0x36e,
    @"i32.rem_s_imm" = 0x36f,
    @"i32.rem_u_imm" = 0x370,
    @"i32.and_imm" = 0x371,
    @"i32.or_imm" = 0x372,
    @"i32.xor_imm" = 0x373,
    @"i32.shl_imm" = 0x374,
    @"i32.shr_s_imm" = 0x375,
    @"i32.shr_u_imm" = 0x376,
    @"i32.rotl_imm" = 0x377,
    @"i32.rotr_imm" = 0x378,
    @"i64.add_imm" = 0x37c,
    @"i64.sub_imm" = 0x37d,
    @"i64.mul_imm" = 0x37e,
    @"i64.div_s_imm" = 0x37f,
    @"i64.div_u_imm" = 0x380,
    @"i64.rem_s_imm" = 0x381,
    @"i64.rem_u_imm" = 0x382,
    @"i64.and_imm" = 0x383,
    @"i64.or_imm" = 0x384,
    @"i64.xor_imm" = 0x385,
    @"i64.shl_imm" = 0x386,
    @"i64.shr_s_imm" = 0x387,
    @"i64.shr_u_imm" = 0x388,
    @"i64.rotl_imm" = 0x389,
    @"i64.rotr_imm" = 0x38a,
    _,
};

pub const Instr = struct {
    op: Op,
    /// `call`: the function; locals and globals: the index; loads and
    /// stores: the offset; `if`, `else`, `br`, `br_if`: the target; `br_table`:
    /// its first entry in `Func.targets`; `call_indirect`: the type.
    a: u32 = 0,
    /// `br`, `br_if`: the values kept; `br_table`: its entries, the last
    /// the default.
    b: u32 = 0,
    /// Constants: the value's bits; `br`, `br_if`: the stack height (from
    /// the frame's start, locals included) the kept values land at.
    imm: u64 = 0,
};

/// The op `<t>.const` and the binary op `b` after it fuse into, if any:
/// the constant becomes `b`'s second operand.
pub fn fusedImm(c: Op, b: Op) ?Op {
    const n = @backingInt(b);
    const ok = switch (c) {
        .@"i32.const" => (n >= 0x46 and n <= 0x4f) or (n >= 0x6a and n <= 0x78),
        .@"i64.const" => (n >= 0x51 and n <= 0x5a) or (n >= 0x7c and n <= 0x8a),
        else => false,
    };
    return if (ok) @fromBackingInt(@intCast(0x300 + n)) else null;
}

/// Fuses common pairs of instructions into one: fewer dispatches. The
/// first of a pair becomes the fused op, which does both and pays both
/// units of fuel; the second stays as it was, so a branch landing on it
/// runs it alone, and the fused op steps past it. Only pairs whose first
/// half has no effect are fused, so paying both units first changes
/// nothing a run can see.
fn fuse(code: []Instr) void {
    if (code.len < 2) return;
    for (code[0 .. code.len - 1], code[1..]) |*x, y| {
        if (x.op == .@"local.get" and y.op == .@"local.get") {
            x.* = .{ .op = .@"local.get2", .a = x.a, .b = y.a };
        } else if (fusedImm(x.op, y.op)) |op| {
            x.* = .{ .op = op, .imm = x.imm };
        }
    }
}

/// A branch of a `br_table`.
pub const Target = struct {
    pc: u32,
    arity: u32,
    height: u32,
};

pub const Func = struct {
    type_index: u32,
    /// Parameters and locals: the first slots of the function's frame.
    locals: u32,
    /// The highest the frame's stack gets, locals included.
    max_stack: u32,
    code: []const Instr,
    targets: []const Target,
};

/// Checks `m` whole and compiles its functions into `m.compiled`.
/// `gpa` is for scratch; what's kept is in the module's arena.
pub fn validate(gpa: std.mem.Allocator, m: *Module, limits: reader.Limits, diag: ?*Diagnostics) Error!void {
    var v: V = .{ .gpa = gpa, .m = m, .limits = limits, .diag = diag };
    defer v.deinit();
    try v.module();
    const out = try m.arena.allocator().alloc(Func, m.code.len);
    for (m.code, m.funcs, out) |c, ti, *f| f.* = try v.body(c, ti);
    m.compiled = out;
}

const Frame = struct {
    kind: enum { block, loop, @"if", @"else", func },
    params: []const ValType,
    results: []const ValType,
    /// The operand stack's height under the block's parameters.
    height: u32,
    dead: bool = false,
    /// A loop's start, where branches to it go.
    start: u32,
    /// An `if`'s instruction, patched at its `else` or `end`.
    if_at: u32 = 0,
    /// This frame's latest forward branch in `V.fixups`, the head of
    /// its list; `no_fixup` for none.
    fixups: u32 = no_fixup,
    /// The `br_table` (by `V.tables_seen`) that last checked its labels.
    table: u32 = 0,

    fn labels(f: *const Frame) []const ValType {
        return if (f.kind == .loop) f.params else f.results;
    }
};

/// A forward branch, patched when its block ends.
const Fixup = struct {
    in: enum { code, targets },
    index: u32,
    /// The same block's branch before it, or `no_fixup`.
    next: u32,
};

const no_fixup = std.math.maxInt(u32);

const V = struct {
    gpa: std.mem.Allocator,
    m: *Module,
    limits: reader.Limits,
    diag: ?*Diagnostics,
    /// Every function's type index, imported ones first.
    func_types: std.ArrayList(u32) = .empty,
    /// Every global's type, imported ones first.
    globals: std.ArrayList(reader.GlobalType) = .empty,
    imported_globals: u32 = 0,
    tables: u32 = 0,
    memories: u32 = 0,
    vals: std.ArrayList(?ValType) = .empty,
    ctrl: std.ArrayList(Frame) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,
    code: std.ArrayList(Instr) = .empty,
    targets: std.ArrayList(Target) = .empty,
    local_types: std.ArrayList(ValType) = .empty,
    max: u32 = 0,
    /// `br_table`s seen, numbering them for `Frame.table`.
    tables_seen: u32 = 0,
    r: Reader = undefined,

    fn deinit(v: *V) void {
        inline for (.{ "func_types", "globals", "vals", "ctrl", "fixups", "code", "targets", "local_types" }) |f|
            @field(v, f).deinit(v.gpa);
    }

    fn failAt(v: *V, offset: usize, err: Error, message: []const u8) Error {
        if (v.diag) |d| d.* = .{ .offset = offset, .message = message };
        return err;
    }

    // The module.

    fn module(v: *V) Error!void {
        const m = v.m;
        for (m.imports) |im| switch (im.desc) {
            .func => |t| {
                if (t >= m.types.len) return v.failAt(0, error.Invalid, "unknown type");
                try v.func_types.append(v.gpa, t);
            },
            .table => |t| {
                v.tables += 1;
                try v.limitsOk(t.limits, std.math.maxInt(u32), "size minimum must not be greater than maximum");
            },
            .memory => |l| {
                v.memories += 1;
                try v.limitsOk(l, 65536, "memory size must be at most 65536 pages (4GiB)");
            },
            .global => |g| {
                try v.globals.append(v.gpa, g);
                v.imported_globals += 1;
            },
        };
        for (m.funcs) |t| {
            if (t >= m.types.len) return v.failAt(0, error.Invalid, "unknown type");
            try v.func_types.append(v.gpa, t);
        }
        for (m.tables) |t| try v.limitsOk(t.limits, std.math.maxInt(u32), "size minimum must not be greater than maximum");
        for (m.memories) |l| try v.limitsOk(l, 65536, "memory size must be at most 65536 pages (4GiB)");
        v.tables += @intCast(m.tables.len);
        v.memories += @intCast(m.memories.len);
        if (v.tables > 1) return v.failAt(0, error.Unsupported, "reference-types (more than one table)");
        if (v.memories > 1) return v.failAt(0, error.Unsupported, "multi-memory");
        for (m.globals) |g| {
            // A global's initializer sees only the imported globals.
            try v.constExpr(g.init, g.type.type, v.imported_globals);
            try v.globals.append(v.gpa, g.type);
        }
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(v.gpa);
        try names.ensureTotalCapacity(v.gpa, @intCast(m.exports.len));
        for (m.exports) |e| {
            const n: usize = switch (e.kind) {
                .func => v.func_types.items.len,
                .table => v.tables,
                .memory => v.memories,
                .global => v.globals.items.len,
            };
            if (e.index >= n) return v.failAt(0, error.Invalid, switch (e.kind) {
                .func => "unknown function",
                .table => "unknown table",
                .memory => "unknown memory",
                .global => "unknown global",
            });
            if ((try names.getOrPut(v.gpa, e.name)).found_existing) return v.failAt(0, error.Invalid, "duplicate export name");
        }
        if (m.start) |s| {
            if (s >= v.func_types.items.len) return v.failAt(0, error.Invalid, "unknown function");
            const t = m.types[v.func_types.items[s]];
            if (t.params.len != 0 or t.results.len != 0) return v.failAt(0, error.Invalid, "start function");
        }
        for (m.elements) |e| {
            if (v.tables == 0) return v.failAt(e.offset.offset, error.Invalid, "unknown table");
            try v.constExpr(e.offset, .i32, v.imported_globals);
            for (e.funcs) |f| if (f >= v.func_types.items.len) return v.failAt(e.offset.offset, error.Invalid, "unknown function");
        }
        for (m.data) |d| {
            if (v.memories == 0) return v.failAt(d.offset.offset, error.Invalid, "unknown memory");
            try v.constExpr(d.offset, .i32, v.imported_globals);
        }
    }

    fn limitsOk(v: *V, l: reader.Limits32, bound: u32, too_big: []const u8) Error!void {
        if (l.min > bound) return v.failAt(0, error.Invalid, too_big);
        if (l.max) |x| {
            if (x > bound) return v.failAt(0, error.Invalid, too_big);
            if (l.min > x) return v.failAt(0, error.Invalid, "size minimum must not be greater than maximum");
        }
    }

    /// A constant expression giving one `want`, reading only immutable
    /// globals below `globals_seen`.
    fn constExpr(v: *V, e: reader.ConstExpr, want: ValType, globals_seen: u32) Error!void {
        var r: Reader = .{ .bytes = e.bytes, .pos = 0, .base = e.offset, .diag = v.diag };
        var stack: [8]ValType = undefined;
        var n: usize = 0;
        while (true) {
            const at = r.base + r.pos;
            const op = try r.byte();
            const pushed: ?ValType = switch (op) {
                0x0b => break,
                0x41 => blk: {
                    _ = try r.leb(i32);
                    break :blk .i32;
                },
                0x42 => blk: {
                    _ = try r.leb(i64);
                    break :blk .i64;
                },
                0x43 => blk: {
                    _ = try r.take(4);
                    break :blk .f32;
                },
                0x44 => blk: {
                    _ = try r.take(8);
                    break :blk .f64;
                },
                0x23 => blk: {
                    const g = try r.u32_();
                    if (g >= globals_seen) return v.failAt(at, error.Invalid, "unknown global");
                    const t = v.globals.items[g];
                    if (t.mutable) return v.failAt(at, error.Invalid, "constant expression required");
                    break :blk t.type;
                },
                0x6a, 0x6b, 0x6c, 0x7c, 0x7d, 0x7e => blk: {
                    const t: ValType = if (op < 0x70) .i32 else .i64;
                    if (n < 2 or stack[n - 1] != t or stack[n - 2] != t) return v.failAt(at, error.Invalid, "type mismatch");
                    n -= 2;
                    break :blk t;
                },
                else => return v.failAt(at, error.Invalid, "constant expression required"),
            };
            if (n == stack.len) return v.failAt(at, error.TooLarge, "constant expression too deep");
            stack[n] = pushed.?;
            n += 1;
        }
        if (n != 1 or stack[0] != want) return v.failAt(e.offset, error.Invalid, "type mismatch");
    }

    // A function's body.

    fn body(v: *V, c: reader.Code, type_index: u32) Error!Func {
        const ft = v.m.types[type_index];
        v.vals.clearRetainingCapacity();
        v.ctrl.clearRetainingCapacity();
        v.fixups.clearRetainingCapacity();
        v.code.clearRetainingCapacity();
        v.targets.clearRetainingCapacity();
        v.local_types.clearRetainingCapacity();
        try v.local_types.appendSlice(v.gpa, ft.params);
        for (c.locals) |run| try v.local_types.appendNTimes(v.gpa, run.type, run.count);
        const locals: u32 = @intCast(v.local_types.items.len);
        v.max = 0;
        v.r = .{ .bytes = c.body, .pos = 0, .base = c.offset, .diag = v.diag };
        try v.ctrl.append(v.gpa, .{ .kind = .func, .params = &.{}, .results = ft.results, .height = 0, .start = 0 });
        while (v.ctrl.items.len > 0) try v.instr();
        if (!v.r.atEnd()) return v.r.fail(error.Malformed, "operators remaining after end of function");
        const a = v.m.arena.allocator();
        return .{
            .type_index = type_index,
            .locals = locals,
            .max_stack = locals + v.max,
            .code = code: {
                fuse(v.code.items);
                break :code try a.dupe(Instr, v.code.items);
            },
            .targets = try a.dupe(Target, v.targets.items),
        };
    }

    fn fail(v: *V, at: usize, err: Error, message: []const u8) Error {
        return v.failAt(at, err, message);
    }

    fn emit(v: *V, i: Instr) Error!void {
        if (v.code.items.len == std.math.maxInt(u32)) return v.r.fail(error.TooLarge, "function too large");
        try v.code.append(v.gpa, i);
    }

    fn pc(v: *const V) u32 {
        return @intCast(v.code.items.len);
    }

    fn push(v: *V, t: ?ValType) Error!void {
        if (v.vals.items.len >= v.limits.stack) return v.r.fail(error.TooLarge, "operand stack too high");
        try v.vals.append(v.gpa, t);
        v.max = @max(v.max, @as(u32, @intCast(v.vals.items.len)));
    }

    fn pushAll(v: *V, ts: []const ValType) Error!void {
        for (ts) |t| try v.push(t);
    }

    fn pop(v: *V, at: usize) Error!?ValType {
        const f = &v.ctrl.items[v.ctrl.items.len - 1];
        if (v.vals.items.len == f.height) {
            if (f.dead) return null;
            return v.fail(at, error.Invalid, "type mismatch");
        }
        return v.vals.pop().?;
    }

    fn popExpect(v: *V, at: usize, want: ?ValType) Error!?ValType {
        const got = try v.pop(at);
        if (got != null and want != null and got.? != want.?) return v.fail(at, error.Invalid, "type mismatch");
        return got orelse want;
    }

    fn popAll(v: *V, at: usize, ts: []const ValType) Error!void {
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            _ = try v.popExpect(at, ts[i]);
        }
    }

    /// `popAll` without popping: the top of the stack checked against `ts`.
    fn peekAll(v: *V, at: usize, ts: []const ValType) Error!void {
        const f = &v.ctrl.items[v.ctrl.items.len - 1];
        var k = v.vals.items.len;
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            if (k == f.height) {
                if (f.dead) continue;
                return v.fail(at, error.Invalid, "type mismatch");
            }
            k -= 1;
            if (v.vals.items[k]) |got| if (got != ts[i]) return v.fail(at, error.Invalid, "type mismatch");
        }
    }

    fn pushCtrl(v: *V, at: usize, kind: @FieldType(Frame, "kind"), ft: FuncType) Error!void {
        if (v.ctrl.items.len >= v.limits.nesting) return v.fail(at, error.TooLarge, "blocks nested too deep");
        try v.ctrl.append(v.gpa, .{
            .kind = kind,
            .params = ft.params,
            .results = ft.results,
            .height = @intCast(v.vals.items.len),
            .start = v.pc(),
            .if_at = v.pc() -| 1,
        });
        try v.pushAll(ft.params);
    }

    /// Ends the innermost block: its results checked, its forward branches
    /// patched to here.
    fn popCtrl(v: *V, at: usize) Error!Frame {
        const f = v.ctrl.items[v.ctrl.items.len - 1];
        try v.popAll(at, f.results);
        if (v.vals.items.len != f.height) return v.fail(at, error.Invalid, "type mismatch");
        const here = v.pc();
        var n = f.fixups;
        while (n != no_fixup) {
            const x = v.fixups.items[n];
            switch (x.in) {
                .code => v.code.items[x.index].a = here,
                .targets => v.targets.items[x.index].pc = here,
            }
            n = x.next;
        }
        _ = v.ctrl.pop();
        return f;
    }

    fn setDead(v: *V) void {
        const f = &v.ctrl.items[v.ctrl.items.len - 1];
        v.vals.shrinkRetainingCapacity(f.height);
        f.dead = true;
    }

    /// The block `l` levels out, for a branch.
    fn label(v: *V, at: usize, l: u32) Error!u32 {
        if (l >= v.ctrl.items.len) return v.fail(at, error.Invalid, "unknown label");
        return @intCast(v.ctrl.items.len - 1 - l);
    }

    fn addFixup(v: *V, depth: u32, in: @FieldType(Fixup, "in"), index: u32) Error!void {
        const f = &v.ctrl.items[depth];
        try v.fixups.append(v.gpa, .{ .in = in, .index = index, .next = f.fixups });
        f.fixups = @intCast(v.fixups.items.len - 1);
    }

    /// A branch to block `depth`: where it goes (now, or once the block
    /// ends), the values it keeps and where they land.
    fn branch(v: *V, depth: u32, in: @FieldType(Fixup, "in"), index: u32) Error!Target {
        const f = &v.ctrl.items[depth];
        const locals: u32 = @intCast(v.local_types.items.len);
        if (f.kind != .loop) try v.addFixup(depth, in, index);
        return .{ .pc = if (f.kind == .loop) f.start else 0, .arity = @intCast(f.labels().len), .height = locals + f.height };
    }

    fn blockType(v: *V) Error!FuncType {
        const at = v.r.base + v.r.pos;
        // The shorthands are single bytes; only a type index is an s33,
        // which may be padded.
        const first = v.r.bytes[v.r.pos..];
        const b: i33 = if (first.len > 0 and first[0] >= 0x40 and first[0] < 0x80) short: {
            v.r.pos += 1;
            break :short @as(i33, first[0]) - 0x80;
        } else index: {
            const i = try v.r.leb(i33);
            if (i < 0) return v.fail(at, error.Malformed, "malformed block type");
            break :index i;
        };
        return switch (b) {
            -64 => .{ .params = &.{}, .results = &.{} },
            -1 => .{ .params = &.{}, .results = &.{.i32} },
            -2 => .{ .params = &.{}, .results = &.{.i64} },
            -3 => .{ .params = &.{}, .results = &.{.f32} },
            -4 => .{ .params = &.{}, .results = &.{.f64} },
            -5 => v.fail(at, error.Unsupported, "simd128 (v128)"),
            -16, -17, -28, -29 => v.fail(at, error.Unsupported, "reference-types (a reference as a value)"),
            else => if (b >= 0 and b < v.m.types.len) v.m.types[@intCast(b)] else if (b >= 0) v.fail(at, error.Invalid, "unknown type") else v.fail(at, error.Malformed, "malformed block type"),
        };
    }

    fn local(v: *V, at: usize) Error!u32 {
        const i = try v.r.u32_();
        if (i >= v.local_types.items.len) return v.fail(at, error.Invalid, "unknown local");
        return i;
    }

    fn global(v: *V, at: usize) Error!u32 {
        const i = try v.r.u32_();
        if (i >= v.globals.items.len) return v.fail(at, error.Invalid, "unknown global");
        return i;
    }

    fn needMemory(v: *V, at: usize) Error!void {
        if (v.memories == 0) return v.fail(at, error.Invalid, "unknown memory");
    }

    fn zeroByte(v: *V) Error!void {
        if (try v.r.byte() != 0) return v.r.fail(error.Malformed, "zero byte expected");
    }

    fn instr(v: *V) Error!void {
        const at = v.r.base + v.r.pos;
        const op = try v.r.byte();
        switch (op) {
            0x00 => {
                try v.emit(.{ .op = .@"unreachable" });
                v.setDead();
            },
            0x01 => {},
            0x02, 0x03 => {
                const bt = try v.blockType();
                // The block's parameters move from the stack outside into it.
                try v.popAll(at, bt.params);
                try v.pushCtrl(at, if (op == 0x02) .block else .loop, bt);
            },
            0x04 => {
                const bt = try v.blockType();
                _ = try v.popExpect(at, .i32);
                try v.emit(.{ .op = .@"if" });
                try v.popAll(at, bt.params);
                try v.pushCtrl(at, .@"if", bt);
            },
            0x05 => {
                const f = v.ctrl.items[v.ctrl.items.len - 1];
                if (f.kind != .@"if") return v.fail(at, error.Invalid, "else without if");
                const depth: u32 = @intCast(v.ctrl.items.len - 1);
                try v.popAll(at, f.results);
                if (v.vals.items.len != f.height) return v.fail(at, error.Invalid, "type mismatch");
                // The then-branch's end: a jump over the else-branch.
                try v.addFixup(depth, .code, v.pc());
                try v.emit(.{ .op = .@"else" });
                v.code.items[f.if_at].a = v.pc();
                const top = &v.ctrl.items[depth];
                top.kind = .@"else";
                top.dead = false;
                try v.pushAll(f.params);
            },
            0x0b => {
                const f = try v.popCtrl(at);
                switch (f.kind) {
                    .@"if" => {
                        // No else: the results must be the parameters.
                        if (!std.mem.eql(ValType, f.params, f.results)) return v.fail(at, error.Invalid, "type mismatch");
                        v.code.items[f.if_at].a = v.pc();
                    },
                    .func => try v.emit(.{ .op = .@"return" }),
                    else => {},
                }
                try v.pushAll(f.results);
            },
            0x0c => {
                const d = try v.label(at, try v.r.u32_());
                const t = try v.branch(d, .code, v.pc());
                try v.popAll(at, v.ctrl.items[d].labels());
                try v.emit(.{ .op = .br, .a = t.pc, .b = t.arity, .imm = t.height });
                v.setDead();
            },
            0x0d => {
                const d = try v.label(at, try v.r.u32_());
                _ = try v.popExpect(at, .i32);
                const labels = v.ctrl.items[d].labels();
                try v.popAll(at, labels);
                try v.pushAll(labels);
                const t = try v.branch(d, .code, v.pc());
                try v.emit(.{ .op = .br_if, .a = t.pc, .b = t.arity, .imm = t.height });
            },
            0x0e => {
                const n = try v.r.count(1, std.math.maxInt(u32), "");
                const start: u32 = @intCast(v.targets.items.len);
                _ = try v.popExpect(at, .i32);
                v.tables_seen += 1;
                var arity: ?usize = null;
                for (0..@as(usize, n) + 1) |_| {
                    const d = try v.label(at, try v.r.u32_());
                    const labels = v.ctrl.items[d].labels();
                    if (arity) |ar| {
                        if (ar != labels.len) return v.fail(at, error.Invalid, "type mismatch");
                    } else arity = labels.len;
                    // Each label's types checked against the stack, as the
                    // spec does, without popping them; once a label.
                    if (v.ctrl.items[d].table != v.tables_seen) {
                        v.ctrl.items[d].table = v.tables_seen;
                        try v.peekAll(at, labels);
                    }
                    const t = try v.branch(d, .targets, @intCast(v.targets.items.len));
                    try v.targets.append(v.gpa, t);
                }
                try v.emit(.{ .op = .br_table, .a = start, .b = n + 1 });
                v.setDead();
            },
            0x0f => {
                try v.popAll(at, v.ctrl.items[0].results);
                try v.emit(.{ .op = .@"return" });
                v.setDead();
            },
            0x10 => {
                const f = try v.r.u32_();
                if (f >= v.func_types.items.len) return v.fail(at, error.Invalid, "unknown function");
                const t = v.m.types[v.func_types.items[f]];
                try v.popAll(at, t.params);
                try v.pushAll(t.results);
                try v.emit(.{ .op = .call, .a = f });
            },
            0x11 => {
                const ti = try v.r.u32_();
                // call-indirect-overlong: the table's index may be a long LEB128.
                if (try v.r.u32_() != 0 or v.tables == 0) return v.fail(at, error.Invalid, "unknown table");
                if (ti >= v.m.types.len) return v.fail(at, error.Invalid, "unknown type");
                const t = v.m.types[ti];
                _ = try v.popExpect(at, .i32);
                try v.popAll(at, t.params);
                try v.pushAll(t.results);
                try v.emit(.{ .op = .call_indirect, .a = ti });
            },
            0x1a => {
                _ = try v.pop(at);
                try v.emit(.{ .op = .drop });
            },
            0x1b => {
                _ = try v.popExpect(at, .i32);
                const t1 = try v.pop(at);
                const t2 = try v.pop(at);
                if (t1 != null and t2 != null and t1.? != t2.?) return v.fail(at, error.Invalid, "type mismatch");
                try v.push(t1 orelse t2);
                try v.emit(.{ .op = .select });
            },
            0x20 => {
                const i = try v.local(at);
                try v.push(v.local_types.items[i]);
                try v.emit(.{ .op = .@"local.get", .a = i });
            },
            0x21, 0x22 => {
                const i = try v.local(at);
                const t = v.local_types.items[i];
                _ = try v.popExpect(at, t);
                if (op == 0x22) try v.push(t);
                try v.emit(.{ .op = if (op == 0x21) .@"local.set" else .@"local.tee", .a = i });
            },
            0x23 => {
                const i = try v.global(at);
                try v.push(v.globals.items[i].type);
                try v.emit(.{ .op = .@"global.get", .a = i });
            },
            0x24 => {
                const i = try v.global(at);
                const g = v.globals.items[i];
                if (!g.mutable) return v.fail(at, error.Invalid, "global is immutable");
                _ = try v.popExpect(at, g.type);
                try v.emit(.{ .op = .@"global.set", .a = i });
            },
            0x28...0x3e => {
                const mo = memOp(op);
                const al = try v.r.u32_();
                // 2^32 and beyond, or multi-memory's index bit: not an alignment.
                if (al >= 32) return v.fail(at, error.Malformed, "malformed memop flags");
                const offset = try v.r.u32_();
                try v.needMemory(at);
                if (al > mo.log2) return v.fail(at, error.Invalid, "alignment must not be larger than natural");
                if (mo.store) {
                    _ = try v.popExpect(at, mo.type);
                    _ = try v.popExpect(at, .i32);
                } else {
                    _ = try v.popExpect(at, .i32);
                    try v.push(mo.type);
                }
                try v.emit(.{ .op = @fromBackingInt(@intCast(op)), .a = offset });
            },
            0x3f, 0x40 => {
                try v.zeroByte();
                try v.needMemory(at);
                if (op == 0x40) _ = try v.popExpect(at, .i32);
                try v.push(.i32);
                try v.emit(.{ .op = @fromBackingInt(@intCast(op)) });
            },
            0x41 => {
                try v.emit(.{ .op = .@"i32.const", .imm = @as(u32, @bitCast(try v.r.leb(i32))) });
                try v.push(.i32);
            },
            0x42 => {
                try v.emit(.{ .op = .@"i64.const", .imm = @bitCast(try v.r.leb(i64)) });
                try v.push(.i64);
            },
            0x43 => {
                try v.emit(.{ .op = .@"f32.const", .imm = std.mem.readInt(u32, (try v.r.take(4))[0..4], .little) });
                try v.push(.f32);
            },
            0x44 => {
                try v.emit(.{ .op = .@"f64.const", .imm = std.mem.readInt(u64, (try v.r.take(8))[0..8], .little) });
                try v.push(.f64);
            },
            0x45...0xc4 => try v.numeric(at, op, numSig(op)),
            0xfc => {
                const sub = try v.r.u32_();
                switch (sub) {
                    0...7 => try v.numeric(at, 0x100 + sub, .{
                        .a = if (sub & 2 == 0) .f32 else .f64,
                        .out = if (sub < 4) .i32 else .i64,
                    }),
                    10 => {
                        try v.zeroByte();
                        try v.zeroByte();
                        try v.needMemory(at);
                        for (0..3) |_| _ = try v.popExpect(at, .i32);
                        try v.emit(.{ .op = .@"memory.copy" });
                    },
                    11 => {
                        try v.zeroByte();
                        try v.needMemory(at);
                        for (0..3) |_| _ = try v.popExpect(at, .i32);
                        try v.emit(.{ .op = .@"memory.fill" });
                    },
                    8, 9 => return v.fail(at, error.Unsupported, "bulk-memory (memory.init, data.drop)"),
                    12...17 => return v.fail(at, error.Unsupported, "reference-types (table instructions)"),
                    else => return v.fail(at, error.Malformed, "illegal opcode"),
                }
            },
            0x06...0x0a, 0x18, 0x19 => return v.fail(at, error.Unsupported, "exception-handling"),
            0x12, 0x13 => return v.fail(at, error.Unsupported, "tail-call"),
            0x14, 0x15 => return v.fail(at, error.Unsupported, "function-references"),
            0x1c, 0x25, 0x26, 0xd0...0xd6 => return v.fail(at, error.Unsupported, "reference-types"),
            0xfb => return v.fail(at, error.Unsupported, "gc"),
            0xfd => return v.fail(at, error.Unsupported, "simd128"),
            0xfe => return v.fail(at, error.Unsupported, "threads (atomics)"),
            else => return v.fail(at, error.Malformed, "illegal opcode"),
        }
    }

    fn numeric(v: *V, at: usize, op: u32, s: Sig) Error!void {
        if (s.b) |b| _ = try v.popExpect(at, b);
        _ = try v.popExpect(at, s.a);
        try v.push(s.out);
        try v.emit(.{ .op = @fromBackingInt(@intCast(op)) });
    }
};

pub const Sig = struct { a: ValType, b: ?ValType = null, out: ValType };

/// A numeric instruction's operand and result types (0x45 to 0xc4).
pub fn numSig(op: u8) Sig {
    const i: ValType = .i32;
    const I: ValType = .i64;
    const f: ValType = .f32;
    const F: ValType = .f64;
    return switch (op) {
        0x45 => .{ .a = i, .out = i },
        0x46...0x4f => .{ .a = i, .b = i, .out = i },
        0x50 => .{ .a = I, .out = i },
        0x51...0x5a => .{ .a = I, .b = I, .out = i },
        0x5b...0x60 => .{ .a = f, .b = f, .out = i },
        0x61...0x66 => .{ .a = F, .b = F, .out = i },
        0x67...0x69 => .{ .a = i, .out = i },
        0x6a...0x78 => .{ .a = i, .b = i, .out = i },
        0x79...0x7b => .{ .a = I, .out = I },
        0x7c...0x8a => .{ .a = I, .b = I, .out = I },
        0x8b...0x91 => .{ .a = f, .out = f },
        0x92...0x98 => .{ .a = f, .b = f, .out = f },
        0x99...0x9f => .{ .a = F, .out = F },
        0xa0...0xa6 => .{ .a = F, .b = F, .out = F },
        0xa7 => .{ .a = I, .out = i },
        0xa8, 0xa9 => .{ .a = f, .out = i },
        0xaa, 0xab => .{ .a = F, .out = i },
        0xac, 0xad => .{ .a = i, .out = I },
        0xae, 0xaf => .{ .a = f, .out = I },
        0xb0, 0xb1 => .{ .a = F, .out = I },
        0xb2, 0xb3 => .{ .a = i, .out = f },
        0xb4, 0xb5 => .{ .a = I, .out = f },
        0xb6 => .{ .a = F, .out = f },
        0xb7, 0xb8 => .{ .a = i, .out = F },
        0xb9, 0xba => .{ .a = I, .out = F },
        0xbb => .{ .a = f, .out = F },
        0xbc => .{ .a = f, .out = i },
        0xbd => .{ .a = F, .out = I },
        0xbe => .{ .a = i, .out = f },
        0xbf => .{ .a = I, .out = F },
        0xc0, 0xc1 => .{ .a = i, .out = i },
        0xc2...0xc4 => .{ .a = I, .out = I },
        else => unreachable,
    };
}

const MemOp = struct { type: ValType, log2: u32, store: bool };

/// A load's or store's value type, its natural alignment and which it is.
fn memOp(op: u8) MemOp {
    return switch (op) {
        0x28 => .{ .type = .i32, .log2 = 2, .store = false },
        0x29 => .{ .type = .i64, .log2 = 3, .store = false },
        0x2a => .{ .type = .f32, .log2 = 2, .store = false },
        0x2b => .{ .type = .f64, .log2 = 3, .store = false },
        0x2c, 0x2d => .{ .type = .i32, .log2 = 0, .store = false },
        0x2e, 0x2f => .{ .type = .i32, .log2 = 1, .store = false },
        0x30, 0x31 => .{ .type = .i64, .log2 = 0, .store = false },
        0x32, 0x33 => .{ .type = .i64, .log2 = 1, .store = false },
        0x34, 0x35 => .{ .type = .i64, .log2 = 2, .store = false },
        0x36 => .{ .type = .i32, .log2 = 2, .store = true },
        0x37 => .{ .type = .i64, .log2 = 3, .store = true },
        0x38 => .{ .type = .f32, .log2 = 2, .store = true },
        0x39 => .{ .type = .f64, .log2 = 3, .store = true },
        0x3a => .{ .type = .i32, .log2 = 0, .store = true },
        0x3b => .{ .type = .i32, .log2 = 1, .store = true },
        0x3c => .{ .type = .i64, .log2 = 0, .store = true },
        0x3d => .{ .type = .i64, .log2 = 1, .store = true },
        0x3e => .{ .type = .i64, .log2 = 2, .store = true },
        else => unreachable,
    };
}

// Tests.

const testing = std.testing;
const sample = @embedFile("testdata/sample.wasm");
const header = "\x00asm\x01\x00\x00\x00";

inline fn part(comptime id: u8, comptime content: []const u8) []const u8 {
    comptime std.debug.assert(content.len < 128);
    return &[_]u8{ id, content.len } ++ content;
}

/// A module of one function of type `ty`, sections `mid` between the
/// function and code sections, and the function's `code` (no locals).
inline fn func(comptime ty: []const u8, comptime mid: []const u8, comptime code: []const u8) []const u8 {
    const entry = "\x00" ++ code;
    return header ++ part(1, "\x01" ++ ty) ++ part(3, "\x01\x00") ++ mid ++ part(10, "\x01" ++ [_]u8{entry.len} ++ entry);
}

/// `s` `n` times.
inline fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

const none = "\x60\x00\x00";
const to_i32 = "\x60\x00\x01\x7f";
const memory = part(5, "\x01\x00\x01");

fn check(bytes: []const u8, limits: reader.Limits) !Module {
    var m = try reader.parse(testing.allocator, bytes, limits, null);
    errdefer m.deinit();
    try validate(testing.allocator, &m, limits, null);
    return m;
}

fn expectFail(want: Error, bytes: []const u8, message: []const u8) !void {
    var m = try reader.parse(testing.allocator, bytes, .{}, null);
    defer m.deinit();
    var d: Diagnostics = .{};
    try testing.expectError(want, validate(testing.allocator, &m, .{}, &d));
    if (std.mem.indexOf(u8, d.message, message) == null) {
        std.debug.print("message: \"{s}\", wanted \"{s}\"\n", .{ d.message, message });
        return error.TestUnexpectedResult;
    }
}

fn ops(f: Func) [16]?Op {
    var out: [16]?Op = @splat(null);
    for (f.code, 0..) |i, n| out[n] = i.op;
    return out;
}

test "wasm validate: a module built by Zig, compiled" {
    var m = try check(sample, .{});
    defer m.deinit();
    try testing.expectEqual(4, m.compiled.len);
    // sum(a: i64, b: f64): b + f64(a)
    const sum = m.compiled[0];
    try testing.expectEqual(2, sum.locals);
    try testing.expectEqual(4, sum.max_stack);
    // The two local.gets fused (`fuse`); the second kept for a branch to it.
    try testing.expectEqualSlices(?Op, &.{ .@"local.get2", .@"local.get", .@"f64.convert_i64_s", .@"f64.add", .@"return", null }, ops(sum)[0..6]);
    try testing.expectEqual(1, sum.code[0].a);
    try testing.expectEqual(0, sum.code[0].b);
    try testing.expectEqual(0, sum.code[1].a);
}

test "wasm validate: const and a binary op fused, a branch target kept" {
    // (result i32) i32.const 7 i32.const 5 i32.sub
    var m = try check(func(to_i32, "", "\x41\x07\x41\x05\x6b\x0b"), .{});
    defer m.deinit();
    const code = m.compiled[0].code;
    try testing.expectEqual(Op.@"i32.const", code[0].op);
    try testing.expectEqual(Instr{ .op = .@"i32.sub_imm", .imm = 5 }, code[1]);
    try testing.expectEqual(Op.@"i32.sub", code[2].op);
}

test "wasm validate: branches resolved to their targets" {
    // block (result i32) i32.const 1 br 0 end
    var b = try check(func(to_i32, "", "\x02\x7f\x41\x01\x0c\x00\x0b\x0b"), .{});
    defer b.deinit();
    const br = b.compiled[0].code[1];
    try testing.expectEqual(Op.br, br.op);
    try testing.expectEqual(Instr{ .op = .br, .a = 2, .b = 1, .imm = 0 }, br);
    try testing.expectEqual(Op.@"return", b.compiled[0].code[2].op);
    // loop br 0 end: back to the loop's start.
    var l = try check(func(none, "", "\x03\x40\x0c\x00\x0b\x0b"), .{});
    defer l.deinit();
    try testing.expectEqual(Instr{ .op = .br, .a = 0, .b = 0, .imm = 0 }, l.compiled[0].code[0]);
    // (param i32) block block local.get 0 br_table 0 1 0 end i32.const 0 drop end
    var t = try check(func("\x60\x01\x7f\x00", "", "\x02\x40\x02\x40\x20\x00\x0e\x02\x00\x01\x00\x0b\x41\x00\x1a\x0b\x0b"), .{});
    defer t.deinit();
    const f = t.compiled[0];
    try testing.expectEqual(Instr{ .op = .br_table, .a = 0, .b = 3 }, f.code[1]);
    try testing.expectEqualSlices(Target, &.{
        .{ .pc = 2, .arity = 0, .height = 1 },
        .{ .pc = 4, .arity = 0, .height = 1 },
        .{ .pc = 2, .arity = 0, .height = 1 },
    }, f.targets);
}

test "wasm validate: each br_table checks its labels' types, a label shared or not" {
    // block (result i32) block i32.const 1 i32.const 0 br_table 1 end
    //   f32.const 0 i32.const 0 br_table 0 end drop: the second table's
    //   label is the first's, with an f32 where it takes an i32.
    try expectFail(error.Invalid, func(none, "", "\x02\x7f\x02\x40\x41\x01\x41\x00\x0e\x00\x01\x0b\x43\x00\x00\x00\x00\x41\x00\x0e\x00\x00\x0b\x1a\x0b"), "type mismatch");
}

test "wasm validate: br_table keeps the values its labels take" {
    // block (result i32) block (result i32) i32.const 1 end i32.const 2 br_table 0 0 end
    var m = try check(func(to_i32, "", "\x02\x7f\x02\x7f\x41\x01\x0b\x41\x02\x0e\x01\x00\x00\x0b\x0b"), .{});
    defer m.deinit();
    try testing.expectEqual(2, m.compiled[0].targets.len);
    // Labels of other types than what's on the stack: refused.
    try expectFail(error.Invalid, func(to_i32, "", "\x02\x7f\x02\x7f\x41\x01\x0b\x42\x02\x0e\x01\x00\x00\x0b\x0b"), "type mismatch");
}

test "wasm validate: if and else become jumps" {
    // (param i32) (result i32) local.get 0 if (result i32) i32.const 1 else i32.const 2 end
    var m = try check(func("\x60\x01\x7f\x01\x7f", "", "\x20\x00\x04\x7f\x41\x01\x05\x41\x02\x0b\x0b"), .{});
    defer m.deinit();
    const c = m.compiled[0].code;
    try testing.expectEqualSlices(?Op, &.{ .@"local.get", .@"if", .@"i32.const", .@"else", .@"i32.const", .@"return" }, ops(m.compiled[0])[0..6]);
    try testing.expectEqual(4, c[1].a);
    try testing.expectEqual(5, c[3].a);
    // No else, no results: the if jumps to the end.
    var n = try check(func("\x60\x01\x7f\x00", "", "\x20\x00\x04\x40\x0b\x0b"), .{});
    defer n.deinit();
    try testing.expectEqual(2, n.compiled[0].code[1].a);
    // No else with a result: the missing branch gives nothing.
    try expectFail(error.Invalid, func("\x60\x01\x7f\x01\x7f", "", "\x20\x00\x04\x7f\x41\x01\x0b\x0b"), "type mismatch");
    try expectFail(error.Invalid, func(none, "", "\x05\x0b"), "else without if");
}

test "wasm validate: multiple values through a block" {
    const types = part(1, "\x02" ++ none ++ "\x60\x00\x02\x7f\x7f");
    const code = "\x00\x02\x01\x41\x01\x41\x02\x0c\x00\x0b\x1a\x1a\x0b";
    var m = try check(header ++ types ++ part(3, "\x01\x00") ++ part(10, "\x01" ++ [_]u8{code.len} ++ code), .{});
    defer m.deinit();
    try testing.expectEqual(2, m.compiled[0].code[2].b);
}

test "wasm validate: types checked, dead code too" {
    try expectFail(error.Invalid, func(none, "", "\x41\x00\x42\x00\x6a\x1a\x0b"), "type mismatch");
    try expectFail(error.Invalid, func(none, "", "\x6a\x1a\x0b"), "type mismatch");
    try expectFail(error.Invalid, func(none, "", "\x41\x00\x0b"), "type mismatch");
    try expectFail(error.Invalid, func(to_i32, "", "\x0b"), "type mismatch");
    // After unreachable the stack gives any type, but known types still count.
    var m = try check(func(none, "", "\x00\x6a\x1a\x0b"), .{});
    m.deinit();
    try expectFail(error.Invalid, func(none, "", "\x00\x42\x00\x6a\x0b"), "type mismatch");
    try expectFail(error.Invalid, func(none, "", "\x41\x00\x41\x00\x42\x00\x1b\x1a\x0b"), "type mismatch");
    // Float comparisons take floats.
    try expectFail(error.Invalid, func(none, "", "\x41\x00\x41\x00\x5b\x1a\x0b"), "type mismatch");
    var cmp = try check(func(none, "", "\x43\x00\x00\x00\x00\x43\x00\x00\x00\x00\x5b\x1a\x0b"), .{});
    cmp.deinit();
    // A br_table's labels must carry as many values.
    try expectFail(error.Invalid, func("\x60\x01\x7f\x01\x7f", "", "\x02\x7f\x02\x40\x41\x00\x20\x00\x0e\x01\x00\x01\x0b\x41\x00\x0b\x0b"), "type mismatch");
}

test "wasm validate: indexes, memory and immediates" {
    try expectFail(error.Invalid, func(none, "", "\x0c\x01\x0b"), "unknown label");
    try expectFail(error.Invalid, func(none, "", "\x20\x00\x1a\x0b"), "unknown local");
    try expectFail(error.Invalid, func(none, "", "\x23\x00\x1a\x0b"), "unknown global");
    try expectFail(error.Invalid, func(none, part(6, "\x01\x7f\x00\x41\x00\x0b"), "\x41\x01\x24\x00\x0b"), "global is immutable");
    try expectFail(error.Invalid, func(none, "", "\x10\x05\x0b"), "unknown function");
    try expectFail(error.Invalid, func(none, "", "\x41\x00\x28\x02\x00\x1a\x0b"), "unknown memory");
    try expectFail(error.Invalid, func(none, memory, "\x41\x00\x28\x03\x00\x1a\x0b"), "alignment");
    try expectFail(error.Malformed, func(none, memory, "\x3f\x01\x1a\x0b"), "zero byte expected");
    try expectFail(error.Malformed, func(none, "", "\x0b\x0b"), "operators remaining");
    try expectFail(error.Invalid, func(none, "", "\x41\x00\x11\x00\x00\x0b"), "unknown table");
}

test "wasm validate: outside Lime 1 in a body is refused" {
    try expectFail(error.Unsupported, func(none, "", "\xfd\x00\x0b"), "simd128");
    try expectFail(error.Unsupported, func(none, "", "\xd0\x70\x1a\x0b"), "reference-types");
    try expectFail(error.Unsupported, func(none, "", "\x12\x00\x0b"), "tail-call");
    try expectFail(error.Unsupported, func(none, memory, "\xfc\x08\x00\x00\x0b"), "bulk-memory");
    try expectFail(error.Unsupported, func(none, "", "\x02\x7b\x0b\x0b"), "simd128");
    try expectFail(error.Malformed, func(none, "", "\xff\x0b"), "illegal opcode");
    try expectFail(error.Malformed, func(none, "", "\xfc\x14\x0b"), "illegal opcode");
    // Lime 1's own: sign-ext, nontrapping float-to-int, memory.copy and fill.
    var m = try check(func(none, memory, "\x41\x00\xc0\x1a\x43\x00\x00\x00\x00\xfc\x00\x1a\x41\x00\x41\x00\x41\x00\xfc\x0a\x00\x00\x41\x00\x41\x00\x41\x00\xfc\x0b\x00\x0b"), .{});
    defer m.deinit();
    try testing.expectEqualSlices(?Op, &.{ .@"i32.const", .@"i32.extend8_s", .drop, .@"f32.const", .@"i32.trunc_sat_f32_s", .drop }, ops(m.compiled[0])[0..6]);
}

test "wasm validate: the module's own rules" {
    try expectFail(error.Invalid, func(none, part(7, "\x02\x01a\x00\x00\x01a\x00\x00"), "\x0b"), "duplicate export name");
    // A block type's shorthand is one byte: -1 (i32) padded to two is malformed;
    // a type index may be padded.
    try expectFail(error.Malformed, func(to_i32, "", "\x02\xff\x7f\x41\x01\x0b\x0b"), "malformed block type");
    var padded = try check(func(none, "", "\x02\x80\x00\x0b\x0b"), .{});
    padded.deinit();
    try expectFail(error.Invalid, func(none, part(7, "\x01\x01a\x00\x01"), "\x0b"), "unknown function");
    // The reader refuses impossible memories before its budget would.
    try testing.expectError(error.Invalid, reader.parse(testing.allocator, func(none, part(5, "\x01\x01\x00\x81\x80\x04"), "\x0b"), .{}, null));
    try testing.expectError(error.Invalid, reader.parse(testing.allocator, func(none, part(5, "\x01\x01\x02\x01"), "\x0b"), .{}, null));
    try expectFail(error.Invalid, func("\x60\x01\x7f\x00", part(8, "\x00"), "\x0b"), "start function");
    try expectFail(error.Invalid, func(none, part(6, "\x01\x7f\x00\x42\x00\x0b"), "\x0b"), "type mismatch");
    // A global's initializer sees only imported globals.
    try expectFail(error.Invalid, func(none, part(6, "\x02\x7f\x00\x41\x00\x0b\x7f\x00\x23\x00\x0b"), "\x0b"), "unknown global");
    try expectFail(error.Invalid, header ++ part(11, "\x01\x00\x41\x00\x0b\x00"), "unknown memory");
    try expectFail(error.Invalid, header ++ part(9, "\x01\x00\x41\x00\x0b\x00"), "unknown table");
    // An imported mutable global isn't constant.
    try expectFail(error.Invalid, header ++ part(2, "\x01\x01m\x01g\x03\x7f\x01") ++ part(6, "\x01\x7f\x00\x23\x00\x0b"), "constant expression required");
    // An imported immutable global in an initializer, with extended-const.
    var m = try check(header ++ part(2, "\x01\x01m\x01g\x03\x7f\x00") ++ part(6, "\x01\x7f\x00\x23\x00\x41\x01\x6a\x0b"), .{});
    m.deinit();
}

test "wasm validate: nesting and stack height bounded" {
    try testing.expectError(error.TooLarge, check(func(none, "", rep("\x02\x40", 5) ++ rep("\x0b", 6)), .{ .nesting = 4 }));
    var ok = try check(func(none, "", rep("\x02\x40", 3) ++ rep("\x0b", 4)), .{ .nesting = 4 });
    ok.deinit();
    try testing.expectError(error.TooLarge, check(func(none, "", "\x41\x00\x41\x00\x41\x00\x1a\x1a\x1a\x0b"), .{ .stack = 2 }));
}

test "wasm validate: byte flips of a real module validate or fail, never panic" {
    var buf: [sample.len]u8 = undefined;
    for (0..sample.len) |i| {
        for ([_]u8{ 0x00, 0x0b, 0x0c, 0x41, 0x7f, 0x80, 0xff, sample[i] ^ 0x01 }) |b| {
            buf = sample.*;
            buf[i] = b;
            var m = reader.parse(testing.allocator, &buf, .{}, null) catch continue;
            defer m.deinit();
            validate(testing.allocator, &m, .{}, null) catch {};
        }
    }
}

test "wasm validate: out of memory at each allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var m = try reader.parse(a, sample, .{}, null);
            defer m.deinit();
            try validate(a, &m, .{}, null);
        }
    }.run, .{});
}
