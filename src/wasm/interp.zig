// SPDX-License-Identifier: MIT

//! The interpreter (https://webassembly.github.io/spec/core/exec/): runs a
//! function compiled by `validate.zig` on its instance's stack.
//!
//! One labeled switch, no recursion: each instruction fetches the next
//! and jumps from its own case (threaded dispatch). A call pushes a
//! `Frame` and carries on in the callee, a return pops it. Values are `u64` slots; a frame's parameters
//! and locals are its first slots, its operands above them. Branches were
//! resolved by the validator, so a branch moves its kept values down to
//! where they land and jumps.
//!
//! Every instruction costs a unit of fuel; calls are bounded by
//! `Options.call_depth`, slots by `Options.stack`. Traps end the call.

const std = @import("std");
const validate = @import("validate.zig");
const Instance = @import("Instance.zig");
const Instr = validate.Instr;
const Trap = Instance.Trap;

pub const Frame = struct {
    func: u32,
    pc: u32,
    base: u32,
};

/// Runs function `index` (not an import), its `nargs` arguments at the
/// stack's bottom. Gives the stack's height after, its results on top.
pub fn run(inst: *Instance, index: u32, nargs: usize) Trap!usize {
    const m = inst.module;
    const imports: u32 = @intCast(inst.hosts.len);
    const stack = inst.stack;
    var depth: usize = 0;
    var f = &m.compiled[index - imports];
    var func = index;
    var base: usize = 0;
    // Kept in a register; the instance's again whenever the run leaves,
    // and around a host call (hosts charge it too).
    var fuel = inst.fuel;
    defer inst.fuel = fuel;
    // The first frame counts against the call depth too.
    if (inst.frames.len == 0) return error.StackExhausted;
    var sp: usize = try enter(inst, f, 0, nargs, &fuel);
    var pc: usize = 0;
    var code = f.code;
    var i: Instr = undefined;
    // Each instruction fetches the next and jumps from its own place
    // (a labeled switch: threaded dispatch).
    sw: switch (try next(&fuel, &pc, &i, code)) {
        .@"unreachable" => return error.Unreachable,
        .nop => continue :sw try next(&fuel, &pc, &i, code),
        .@"if" => {
            sp -= 1;
            if (@as(u32, @truncate(stack[sp])) == 0) pc = i.a;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"else" => {
            pc = i.a;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .br => {
            sp = land(stack, sp, base + @as(usize, @intCast(i.imm)), i.b);
            pc = i.a;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .br_if => {
            sp -= 1;
            if (@as(u32, @truncate(stack[sp])) != 0) {
                sp = land(stack, sp, base + @as(usize, @intCast(i.imm)), i.b);
                pc = i.a;
            }
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .br_table => {
            sp -= 1;
            const n: u32 = @truncate(stack[sp]);
            const t = f.targets[i.a + @min(n, i.b - 1)];
            sp = land(stack, sp, base + t.height, t.arity);
            pc = t.pc;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"return" => {
            const results = m.types[f.type_index].results.len;
            sp = land(stack, sp, base, @intCast(results));
            if (depth == 0) return sp;
            depth -= 1;
            const back = inst.frames[depth];
            func = back.func;
            f = &m.compiled[func - imports];
            code = f.code;
            pc = back.pc;
            base = back.base;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .call, .call_indirect => {
            var callee = i.a;
            if (i.op == .call_indirect) {
                sp -= 1;
                const at: u32 = @truncate(stack[sp]);
                if (at >= inst.table.len) return error.UndefinedElement;
                callee = inst.table[at] orelse return error.UninitializedElement;
                if (!inst.funcType(callee).eql(m.types[i.a])) return error.IndirectCallMismatch;
            }
            const t = inst.funcType(callee);
            if (callee < imports) {
                const args = sp - t.params.len;
                if (sp + t.results.len > stack.len) return error.StackExhausted;
                const results = stack[sp..][0..t.results.len];
                const h = inst.hosts[callee];
                inst.fuel = fuel;
                h.call(h.ctx, inst, stack[args..sp], results) catch |e| {
                    fuel = inst.fuel;
                    return e;
                };
                fuel = inst.fuel;
                std.mem.copyForwards(u64, stack[args..][0..results.len], results);
                sp = args + results.len;
                continue :sw try next(&fuel, &pc, &i, code);
            }
            if (depth + 1 >= inst.frames.len) return error.StackExhausted;
            inst.frames[depth] = .{ .func = func, .pc = @intCast(pc), .base = @intCast(base) };
            depth += 1;
            func = callee;
            f = &m.compiled[callee - imports];
            code = f.code;
            base = sp - t.params.len;
            sp = try enter(inst, f, base, t.params.len, &fuel);
            pc = 0;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .drop => {
            sp -= 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .select => {
            sp -= 2;
            if (@as(u32, @truncate(stack[sp + 1])) == 0) stack[sp - 1] = stack[sp];
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"local.get" => {
            stack[sp] = stack[base + i.a];
            sp += 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        // Fused pairs (validate.fuse): the second unit of fuel paid here,
        // the pair's second instruction stepped past.
        .@"local.get2" => {
            if (fuel == 0) return error.OutOfFuel;
            fuel -= 1;
            stack[sp] = stack[base + i.a];
            stack[sp + 1] = stack[base + i.b];
            sp += 2;
            pc += 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        inline .@"i32.eq_imm", .@"i32.ne_imm", .@"i32.lt_s_imm", .@"i32.lt_u_imm", .@"i32.gt_s_imm", .@"i32.gt_u_imm", .@"i32.le_s_imm", .@"i32.le_u_imm", .@"i32.ge_s_imm", .@"i32.ge_u_imm", .@"i64.eq_imm", .@"i64.ne_imm", .@"i64.lt_s_imm", .@"i64.lt_u_imm", .@"i64.gt_s_imm", .@"i64.gt_u_imm", .@"i64.le_s_imm", .@"i64.le_u_imm", .@"i64.ge_s_imm", .@"i64.ge_u_imm", .@"i32.add_imm", .@"i32.sub_imm", .@"i32.mul_imm", .@"i32.div_s_imm", .@"i32.div_u_imm", .@"i32.rem_s_imm", .@"i32.rem_u_imm", .@"i32.and_imm", .@"i32.or_imm", .@"i32.xor_imm", .@"i32.shl_imm", .@"i32.shr_s_imm", .@"i32.shr_u_imm", .@"i32.rotl_imm", .@"i32.rotr_imm", .@"i64.add_imm", .@"i64.sub_imm", .@"i64.mul_imm", .@"i64.div_s_imm", .@"i64.div_u_imm", .@"i64.rem_s_imm", .@"i64.rem_u_imm", .@"i64.and_imm", .@"i64.or_imm", .@"i64.xor_imm", .@"i64.shl_imm", .@"i64.shr_s_imm", .@"i64.shr_u_imm", .@"i64.rotl_imm", .@"i64.rotr_imm" => |op| {
            if (fuel == 0) return error.OutOfFuel;
            fuel -= 1;
            stack[sp] = i.imm;
            sp = try numeric(comptime @fromBackingInt(@intCast(@backingInt(op) - 0x300)), stack, sp + 1);
            pc += 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"local.set" => {
            sp -= 1;
            stack[base + i.a] = stack[sp];
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"local.tee" => {
            stack[base + i.a] = stack[sp - 1];
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"global.get" => {
            stack[sp] = inst.globals[i.a];
            sp += 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"global.set" => {
            sp -= 1;
            inst.globals[i.a] = stack[sp];
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.load" => {
            stack[sp - 1] = try load(inst, u32, u32, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load" => {
            stack[sp - 1] = try load(inst, u64, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"f32.load" => {
            stack[sp - 1] = try load(inst, u32, u32, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"f64.load" => {
            stack[sp - 1] = try load(inst, u64, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.load8_s" => {
            stack[sp - 1] = try load(inst, i8, u32, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.load8_u" => {
            stack[sp - 1] = try load(inst, u8, u32, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.load16_s" => {
            stack[sp - 1] = try load(inst, i16, u32, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.load16_u" => {
            stack[sp - 1] = try load(inst, u16, u32, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load8_s" => {
            stack[sp - 1] = try load(inst, i8, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load8_u" => {
            stack[sp - 1] = try load(inst, u8, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load16_s" => {
            stack[sp - 1] = try load(inst, i16, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load16_u" => {
            stack[sp - 1] = try load(inst, u16, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load32_s" => {
            stack[sp - 1] = try load(inst, i32, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.load32_u" => {
            stack[sp - 1] = try load(inst, u32, u64, stack[sp - 1], i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.store", .@"f32.store", .@"i64.store32" => {
            sp = try store(inst, u32, stack, sp, i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i64.store", .@"f64.store" => {
            sp = try store(inst, u64, stack, sp, i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.store8", .@"i64.store8" => {
            sp = try store(inst, u8, stack, sp, i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.store16", .@"i64.store16" => {
            sp = try store(inst, u16, stack, sp, i.a);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"memory.size" => {
            stack[sp] = inst.memory.len / 65536;
            sp += 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"memory.grow" => {
            stack[sp - 1] = try grow(inst, @truncate(stack[sp - 1]), &fuel);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"memory.copy" => {
            sp -= 3;
            const d = try span(inst, stack[sp], stack[sp + 2]);
            const s = try span(inst, stack[sp + 1], stack[sp + 2]);
            try charge(&fuel, (d.end - d.start) / bytes_per_unit);
            @memmove(inst.memory[d.start..d.end], inst.memory[s.start..s.end]);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"memory.fill" => {
            sp -= 3;
            const d = try span(inst, stack[sp], stack[sp + 2]);
            try charge(&fuel, (d.end - d.start) / bytes_per_unit);
            @memset(inst.memory[d.start..d.end], @truncate(stack[sp + 1]));
            continue :sw try next(&fuel, &pc, &i, code);
        },
        .@"i32.const", .@"i64.const", .@"f32.const", .@"f64.const" => {
            stack[sp] = i.imm;
            sp += 1;
            continue :sw try next(&fuel, &pc, &i, code);
        },
        // A case per numeric op, the op known at compile time: no second
        // switch, no test of how many operands it takes.
        inline .@"i32.eqz", .@"i32.eq", .@"i32.ne", .@"i32.lt_s", .@"i32.lt_u", .@"i32.gt_s", .@"i32.gt_u", .@"i32.le_s", .@"i32.le_u", .@"i32.ge_s", .@"i32.ge_u", .@"i64.eqz", .@"i64.eq", .@"i64.ne", .@"i64.lt_s", .@"i64.lt_u", .@"i64.gt_s", .@"i64.gt_u", .@"i64.le_s", .@"i64.le_u", .@"i64.ge_s", .@"i64.ge_u", .@"f32.eq", .@"f32.ne", .@"f32.lt", .@"f32.gt", .@"f32.le", .@"f32.ge", .@"f64.eq", .@"f64.ne", .@"f64.lt", .@"f64.gt", .@"f64.le", .@"f64.ge", .@"i32.clz", .@"i32.ctz", .@"i32.popcnt", .@"i32.add", .@"i32.sub", .@"i32.mul", .@"i32.div_s", .@"i32.div_u", .@"i32.rem_s", .@"i32.rem_u", .@"i32.and", .@"i32.or", .@"i32.xor", .@"i32.shl", .@"i32.shr_s", .@"i32.shr_u", .@"i32.rotl", .@"i32.rotr", .@"i64.clz", .@"i64.ctz", .@"i64.popcnt", .@"i64.add", .@"i64.sub", .@"i64.mul", .@"i64.div_s", .@"i64.div_u", .@"i64.rem_s", .@"i64.rem_u", .@"i64.and", .@"i64.or", .@"i64.xor", .@"i64.shl", .@"i64.shr_s", .@"i64.shr_u", .@"i64.rotl", .@"i64.rotr", .@"f32.abs", .@"f32.neg", .@"f32.ceil", .@"f32.floor", .@"f32.trunc", .@"f32.nearest", .@"f32.sqrt", .@"f32.add", .@"f32.sub", .@"f32.mul", .@"f32.div", .@"f32.min", .@"f32.max", .@"f32.copysign", .@"f64.abs", .@"f64.neg", .@"f64.ceil", .@"f64.floor", .@"f64.trunc", .@"f64.nearest", .@"f64.sqrt", .@"f64.add", .@"f64.sub", .@"f64.mul", .@"f64.div", .@"f64.min", .@"f64.max", .@"f64.copysign", .@"i32.wrap_i64", .@"i32.trunc_f32_s", .@"i32.trunc_f32_u", .@"i32.trunc_f64_s", .@"i32.trunc_f64_u", .@"i64.extend_i32_s", .@"i64.extend_i32_u", .@"i64.trunc_f32_s", .@"i64.trunc_f32_u", .@"i64.trunc_f64_s", .@"i64.trunc_f64_u", .@"f32.convert_i32_s", .@"f32.convert_i32_u", .@"f32.convert_i64_s", .@"f32.convert_i64_u", .@"f32.demote_f64", .@"f64.convert_i32_s", .@"f64.convert_i32_u", .@"f64.convert_i64_s", .@"f64.convert_i64_u", .@"f64.promote_f32", .@"i32.reinterpret_f32", .@"f32.reinterpret_i32", .@"i64.reinterpret_f64", .@"f64.reinterpret_i64", .@"i32.extend8_s", .@"i32.extend16_s", .@"i64.extend8_s", .@"i64.extend16_s", .@"i64.extend32_s", .@"i32.trunc_sat_f32_s", .@"i32.trunc_sat_f32_u", .@"i32.trunc_sat_f64_s", .@"i32.trunc_sat_f64_u", .@"i64.trunc_sat_f32_s", .@"i64.trunc_sat_f32_u", .@"i64.trunc_sat_f64_s", .@"i64.trunc_sat_f64_u" => |op| {
            sp = try numeric(op, stack, sp);
            continue :sw try next(&fuel, &pc, &i, code);
        },
        // Validation lets no other op through; a trap, not undefined
        // behaviour, if one ever did.
        else => return error.Unreachable,
    }
}

/// The next instruction, a unit of fuel paid for it.
inline fn next(fuel: *u64, pc: *usize, i: *Instr, code: []const Instr) Trap!validate.Op {
    if (fuel.* == 0) return error.OutOfFuel;
    fuel.* -= 1;
    i.* = code[pc.*];
    pc.* += 1;
    return i.op;
}

/// Work that scales with its size pays a unit of fuel for every this many
/// bytes, on top of its instruction's: copying, filling, growing memory,
/// zeroing a frame's locals.
const bytes_per_unit = 64;

/// `units` more fuel paid, or out of fuel with nothing paid.
fn charge(fuel: *u64, units: u64) Trap!void {
    if (fuel.* < units) return error.OutOfFuel;
    fuel.* -= units;
}

/// Enters a function whose `nargs` arguments start at `base`: its other
/// locals zeroed (paid for), its stack checked to fit. Gives the operand
/// stack's start.
fn enter(inst: *Instance, f: *const validate.Func, base: usize, nargs: usize, fuel: *u64) Trap!usize {
    if (base + f.max_stack > inst.stack.len) return error.StackExhausted;
    try charge(fuel, (f.locals - nargs) * @sizeOf(u64) / bytes_per_unit);
    @memset(inst.stack[base + nargs .. base + f.locals], 0);
    return base + f.locals;
}

/// A branch's `arity` values moved down to `to`; the new stack height.
fn land(stack: []u64, sp: usize, to: usize, arity: u32) usize {
    std.mem.copyForwards(u64, stack[to..][0..arity], stack[sp - arity .. sp]);
    return to + arity;
}

const Span = struct { start: usize, end: usize };

/// `len` bytes of memory at `addr`, both i32 slots, or a trap.
fn span(inst: *Instance, addr: u64, len: u64) Trap!Span {
    const a: u64 = @as(u32, @truncate(addr));
    const n: u64 = @as(u32, @truncate(len));
    if (a + n > inst.memory.len) return error.MemoryOutOfBounds;
    return .{ .start = @intCast(a), .end = @intCast(a + n) };
}

/// A `T` read at `addr + offset`, extended to `To` (signed when `T` is).
fn load(inst: *Instance, comptime T: type, comptime To: type, addr: u64, offset: u32) Trap!u64 {
    // The address and offset added in 64 bits: past 4 GiB is out of bounds, never wrapped.
    const ea = @as(u64, @as(u32, @truncate(addr))) + offset;
    const n = @sizeOf(T);
    if (ea + n > inst.memory.len) return error.MemoryOutOfBounds;
    const v = std.mem.readInt(T, inst.memory[@intCast(ea)..][0..n], .little);
    const wide: To = if (@typeInfo(T).int.signedness == .signed)
        @bitCast(@as(@Int(.signed, @bitSizeOf(To)), v))
    else
        v;
    return wide;
}

fn store(inst: *Instance, comptime T: type, stack: []u64, sp: usize, offset: u32) Trap!usize {
    const ea = @as(u64, @as(u32, @truncate(stack[sp - 2]))) + offset;
    const n = @sizeOf(T);
    if (ea + n > inst.memory.len) return error.MemoryOutOfBounds;
    std.mem.writeInt(T, inst.memory[@intCast(ea)..][0..n], @truncate(stack[sp - 1]), .little);
    return sp - 2;
}

/// `memory.grow`: the old size in pages, or -1 past the limit or out of
/// memory.
fn grow(inst: *Instance, delta: u32, fuel: *u64) Trap!u64 {
    const old: u32 = @intCast(inst.memory.len / 65536);
    const failed: u64 = 0xffff_ffff;
    if (!inst.has_memory or @as(u64, old) + delta > inst.max_pages) return failed;
    if (delta == 0) return old;
    // The new pages zeroed and, if realloc moves the memory, the old ones
    // copied: charged as the worst case, before anything changes.
    try charge(fuel, (@as(u64, old) + delta) * (65536 / bytes_per_unit));
    const new_len = (@as(usize, old) + delta) * 65536;
    const mem = inst.gpa.realloc(inst.memory, new_len) catch return failed;
    @memset(mem[inst.memory.len..], 0);
    inst.memory = mem;
    return old;
}

fn i32of(v: u64) i32 {
    return @bitCast(@as(u32, @truncate(v)));
}
fn u32of(v: u64) u32 {
    return @truncate(v);
}
fn f32of(v: u64) f32 {
    return @bitCast(@as(u32, @truncate(v)));
}
fn f64of(v: u64) f64 {
    return @bitCast(v);
}
fn ofI32(x: i32) u64 {
    return @as(u32, @bitCast(x));
}
fn ofF32(x: f32) u64 {
    return @as(u32, @bitCast(x));
}
fn ofF64(x: f64) u64 {
    return @bitCast(x);
}
fn ofBool(b: bool) u64 {
    return @intFromBool(b);
}

/// Numeric instructions: operands popped, the result pushed.
inline fn numeric(comptime op: validate.Op, stack: []u64, sp_in: usize) Trap!usize {
    var sp = sp_in;
    const n = @backingInt(op);
    // Binary operators take two operands, unary and conversions one.
    const binary = switch (n) {
        0x46...0x4f, 0x51...0x66, 0x6a...0x78, 0x7c...0x8a, 0x92...0x98, 0xa0...0xa6 => true,
        else => false,
    };
    const b = stack[sp - 1];
    if (binary) sp -= 1;
    const a = stack[sp - 1];
    stack[sp - 1] = switch (op) {
        .@"i32.eqz" => ofBool(u32of(a) == 0),
        .@"i32.eq" => ofBool(u32of(a) == u32of(b)),
        .@"i32.ne" => ofBool(u32of(a) != u32of(b)),
        .@"i32.lt_s" => ofBool(i32of(a) < i32of(b)),
        .@"i32.lt_u" => ofBool(u32of(a) < u32of(b)),
        .@"i32.gt_s" => ofBool(i32of(a) > i32of(b)),
        .@"i32.gt_u" => ofBool(u32of(a) > u32of(b)),
        .@"i32.le_s" => ofBool(i32of(a) <= i32of(b)),
        .@"i32.le_u" => ofBool(u32of(a) <= u32of(b)),
        .@"i32.ge_s" => ofBool(i32of(a) >= i32of(b)),
        .@"i32.ge_u" => ofBool(u32of(a) >= u32of(b)),
        .@"i64.eqz" => ofBool(a == 0),
        .@"i64.eq" => ofBool(a == b),
        .@"i64.ne" => ofBool(a != b),
        .@"i64.lt_s" => ofBool(@as(i64, @bitCast(a)) < @as(i64, @bitCast(b))),
        .@"i64.lt_u" => ofBool(a < b),
        .@"i64.gt_s" => ofBool(@as(i64, @bitCast(a)) > @as(i64, @bitCast(b))),
        .@"i64.gt_u" => ofBool(a > b),
        .@"i64.le_s" => ofBool(@as(i64, @bitCast(a)) <= @as(i64, @bitCast(b))),
        .@"i64.le_u" => ofBool(a <= b),
        .@"i64.ge_s" => ofBool(@as(i64, @bitCast(a)) >= @as(i64, @bitCast(b))),
        .@"i64.ge_u" => ofBool(a >= b),
        .@"f32.eq" => ofBool(f32of(a) == f32of(b)),
        .@"f32.ne" => ofBool(f32of(a) != f32of(b)),
        .@"f32.lt" => ofBool(f32of(a) < f32of(b)),
        .@"f32.gt" => ofBool(f32of(a) > f32of(b)),
        .@"f32.le" => ofBool(f32of(a) <= f32of(b)),
        .@"f32.ge" => ofBool(f32of(a) >= f32of(b)),
        .@"f64.eq" => ofBool(f64of(a) == f64of(b)),
        .@"f64.ne" => ofBool(f64of(a) != f64of(b)),
        .@"f64.lt" => ofBool(f64of(a) < f64of(b)),
        .@"f64.gt" => ofBool(f64of(a) > f64of(b)),
        .@"f64.le" => ofBool(f64of(a) <= f64of(b)),
        .@"f64.ge" => ofBool(f64of(a) >= f64of(b)),
        .@"i32.clz" => @clz(u32of(a)),
        .@"i32.ctz" => @ctz(u32of(a)),
        .@"i32.popcnt" => @popCount(u32of(a)),
        .@"i32.add" => u32of(a) +% u32of(b),
        .@"i32.sub" => u32of(a) -% u32of(b),
        .@"i32.mul" => u32of(a) *% u32of(b),
        .@"i32.div_s" => ofI32(try divS(i32, i32of(a), i32of(b))),
        .@"i32.div_u" => if (u32of(b) == 0) return error.DivideByZero else u32of(a) / u32of(b),
        .@"i32.rem_s" => ofI32(try remS(i32, i32of(a), i32of(b))),
        .@"i32.rem_u" => if (u32of(b) == 0) return error.DivideByZero else u32of(a) % u32of(b),
        .@"i32.and" => u32of(a & b),
        .@"i32.or" => u32of(a | b),
        .@"i32.xor" => u32of(a ^ b),
        .@"i32.shl" => u32of(a) << @truncate(b),
        .@"i32.shr_s" => ofI32(i32of(a) >> @truncate(b)),
        .@"i32.shr_u" => u32of(a) >> @truncate(b),
        .@"i32.rotl" => std.math.rotl(u32, u32of(a), u32of(b) & 31),
        .@"i32.rotr" => std.math.rotr(u32, u32of(a), u32of(b) & 31),
        .@"i64.clz" => @clz(a),
        .@"i64.ctz" => @ctz(a),
        .@"i64.popcnt" => @popCount(a),
        .@"i64.add" => a +% b,
        .@"i64.sub" => a -% b,
        .@"i64.mul" => a *% b,
        .@"i64.div_s" => @bitCast(try divS(i64, @bitCast(a), @bitCast(b))),
        .@"i64.div_u" => if (b == 0) return error.DivideByZero else a / b,
        .@"i64.rem_s" => @bitCast(try remS(i64, @bitCast(a), @bitCast(b))),
        .@"i64.rem_u" => if (b == 0) return error.DivideByZero else a % b,
        .@"i64.and" => a & b,
        .@"i64.or" => a | b,
        .@"i64.xor" => a ^ b,
        .@"i64.shl" => a << @truncate(b),
        .@"i64.shr_s" => @bitCast(@as(i64, @bitCast(a)) >> @truncate(b)),
        .@"i64.shr_u" => a >> @truncate(b),
        .@"i64.rotl" => std.math.rotl(u64, a, b & 63),
        .@"i64.rotr" => std.math.rotr(u64, a, b & 63),
        // abs, neg and copysign touch only the sign bit, NaNs kept.
        .@"f32.abs" => u32of(a) & 0x7fff_ffff,
        .@"f32.neg" => u32of(a) ^ 0x8000_0000,
        .@"f32.ceil" => ofF32(@ceil(f32of(a))),
        .@"f32.floor" => ofF32(@floor(f32of(a))),
        .@"f32.trunc" => ofF32(@trunc(f32of(a))),
        .@"f32.nearest" => ofF32(nearest(f32, f32of(a))),
        .@"f32.sqrt" => ofF32(@sqrt(f32of(a))),
        .@"f32.add" => ofF32(f32of(a) + f32of(b)),
        .@"f32.sub" => ofF32(f32of(a) - f32of(b)),
        .@"f32.mul" => ofF32(f32of(a) * f32of(b)),
        .@"f32.div" => ofF32(f32of(a) / f32of(b)),
        .@"f32.min" => ofF32(fmin(f32, f32of(a), f32of(b))),
        .@"f32.max" => ofF32(fmax(f32, f32of(a), f32of(b))),
        .@"f32.copysign" => (u32of(a) & 0x7fff_ffff) | (u32of(b) & 0x8000_0000),
        .@"f64.abs" => a & 0x7fff_ffff_ffff_ffff,
        .@"f64.neg" => a ^ 0x8000_0000_0000_0000,
        .@"f64.ceil" => ofF64(@ceil(f64of(a))),
        .@"f64.floor" => ofF64(@floor(f64of(a))),
        .@"f64.trunc" => ofF64(@trunc(f64of(a))),
        .@"f64.nearest" => ofF64(nearest(f64, f64of(a))),
        .@"f64.sqrt" => ofF64(@sqrt(f64of(a))),
        .@"f64.add" => ofF64(f64of(a) + f64of(b)),
        .@"f64.sub" => ofF64(f64of(a) - f64of(b)),
        .@"f64.mul" => ofF64(f64of(a) * f64of(b)),
        .@"f64.div" => ofF64(f64of(a) / f64of(b)),
        .@"f64.min" => ofF64(fmin(f64, f64of(a), f64of(b))),
        .@"f64.max" => ofF64(fmax(f64, f64of(a), f64of(b))),
        .@"f64.copysign" => (a & 0x7fff_ffff_ffff_ffff) | (b & 0x8000_0000_0000_0000),
        .@"i32.wrap_i64" => u32of(a),
        .@"i32.trunc_f32_s" => ofI32(try trunc(i32, f32of(a))),
        .@"i32.trunc_f32_u" => try trunc(u32, f32of(a)),
        .@"i32.trunc_f64_s" => ofI32(try trunc(i32, f64of(a))),
        .@"i32.trunc_f64_u" => try trunc(u32, f64of(a)),
        .@"i64.extend_i32_s" => @bitCast(@as(i64, i32of(a))),
        .@"i64.extend_i32_u" => u32of(a),
        .@"i64.trunc_f32_s" => @bitCast(try trunc(i64, f32of(a))),
        .@"i64.trunc_f32_u" => try trunc(u64, f32of(a)),
        .@"i64.trunc_f64_s" => @bitCast(try trunc(i64, f64of(a))),
        .@"i64.trunc_f64_u" => try trunc(u64, f64of(a)),
        .@"f32.convert_i32_s" => ofF32(@floatFromInt(i32of(a))),
        .@"f32.convert_i32_u" => ofF32(@floatFromInt(u32of(a))),
        .@"f32.convert_i64_s" => ofF32(@floatFromInt(@as(i64, @bitCast(a)))),
        .@"f32.convert_i64_u" => ofF32(@floatFromInt(a)),
        .@"f32.demote_f64" => ofF32(@floatCast(f64of(a))),
        .@"f64.convert_i32_s" => ofF64(@floatFromInt(i32of(a))),
        .@"f64.convert_i32_u" => ofF64(@floatFromInt(u32of(a))),
        .@"f64.convert_i64_s" => ofF64(@floatFromInt(@as(i64, @bitCast(a)))),
        .@"f64.convert_i64_u" => ofF64(@floatFromInt(a)),
        .@"f64.promote_f32" => ofF64(f32of(a)),
        .@"i32.reinterpret_f32", .@"f32.reinterpret_i32", .@"i64.reinterpret_f64", .@"f64.reinterpret_i64" => a,
        .@"i32.extend8_s" => ofI32(@as(i8, @truncate(i32of(a)))),
        .@"i32.extend16_s" => ofI32(@as(i16, @truncate(i32of(a)))),
        .@"i64.extend8_s" => @bitCast(@as(i64, @as(i8, @truncate(@as(i64, @bitCast(a)))))),
        .@"i64.extend16_s" => @bitCast(@as(i64, @as(i16, @truncate(@as(i64, @bitCast(a)))))),
        .@"i64.extend32_s" => @bitCast(@as(i64, @as(i32, @truncate(@as(i64, @bitCast(a)))))),
        .@"i32.trunc_sat_f32_s" => ofI32(truncSat(i32, f32of(a))),
        .@"i32.trunc_sat_f32_u" => truncSat(u32, f32of(a)),
        .@"i32.trunc_sat_f64_s" => ofI32(truncSat(i32, f64of(a))),
        .@"i32.trunc_sat_f64_u" => truncSat(u32, f64of(a)),
        .@"i64.trunc_sat_f32_s" => @bitCast(truncSat(i64, f32of(a))),
        .@"i64.trunc_sat_f32_u" => truncSat(u64, f32of(a)),
        .@"i64.trunc_sat_f64_s" => @bitCast(truncSat(i64, f64of(a))),
        .@"i64.trunc_sat_f64_u" => truncSat(u64, f64of(a)),
        else => unreachable,
    };
    return sp;
}

fn divS(comptime T: type, a: T, b: T) Trap!T {
    if (b == 0) return error.DivideByZero;
    if (a == std.math.minInt(T) and b == -1) return error.IntegerOverflow;
    return @divTrunc(a, b);
}

fn remS(comptime T: type, a: T, b: T) Trap!T {
    if (b == 0) return error.DivideByZero;
    if (b == -1) return 0;
    return @rem(a, b);
}

/// Rounded to the nearest integer, ties to even.
fn nearest(comptime F: type, x: F) F {
    // A NaN comes back quiet.
    if (std.math.isNan(x)) return x + x;
    const r = @round(x);
    if (@abs(x - @trunc(x)) != 0.5) return r;
    return 2 * @round(x / 2);
}

fn fmin(comptime F: type, a: F, b: F) F {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(F);
    if (a == 0 and b == 0) return if (std.math.signbit(a)) a else b;
    return if (a < b) a else b;
}

fn fmax(comptime F: type, a: F, b: F) F {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(F);
    if (a == 0 and b == 0) return if (std.math.signbit(a)) b else a;
    return if (a > b) a else b;
}

/// `x` cut toward zero into a `T`, as an f64 (exact for f32's values):
/// NaN and out of range trap.
fn trunc(comptime T: type, x: anytype) Trap!T {
    if (std.math.isNan(x)) return error.InvalidConversion;
    const t: f64 = @trunc(@as(f64, x));
    // Powers of two, exact: the bounds just past T's range.
    const hi: f64 = std.math.ldexp(@as(f64, 1), @as(i32, @bitSizeOf(T)) - @intFromBool(@typeInfo(T).int.signedness == .signed));
    const lo: f64 = if (@typeInfo(T).int.signedness == .signed) -hi else 0;
    if (t < lo or t >= hi) return error.IntegerOverflow;
    return @intFromFloat(t);
}

/// `x` cut toward zero into a `T`, saturating; NaN is 0.
fn truncSat(comptime T: type, x: anytype) T {
    return trunc(T, x) catch {
        if (std.math.isNan(x)) return 0;
        return if (x < 0) std.math.minInt(T) else std.math.maxInt(T);
    };
}

// Tests.

const testing = std.testing;
const reader = @import("reader.zig");

const Logged = struct {
    text: [128]u8 = undefined,
    len: usize = 0,

    fn call(ctx: ?*anyopaque, inst: *Instance, args: []const u64, _: []u64) Trap!void {
        const self: *Logged = @ptrCast(@alignCast(ctx.?));
        const s = try inst.memorySlice(@truncate(args[0]), @truncate(args[1]));
        if (s.len > self.text.len) return error.Host;
        @memcpy(self.text[0..s.len], s);
        self.len = s.len;
    }
};

const Run = struct {
    /// On the heap: the instance keeps a pointer to it, and a `Run` moves.
    m: *reader.Module,
    inst: Instance,
    logged: *Logged,

    fn start(r: *Run, opts: Instance.Options) !void {
        const i32_ = reader.ValType.i32;
        r.inst = try Instance.init(testing.allocator, r.m, &.{.{ .func = .{
            .type = .{ .params = &.{ i32_, i32_ }, .results = &.{} },
            .ctx = r.logged,
            .call = Logged.call,
        } }}, opts, null);
    }

    fn deinit(r: *Run) void {
        r.inst.deinit();
        r.m.deinit();
        testing.allocator.destroy(r.m);
        testing.allocator.destroy(r.logged);
    }

    fn call1(r: *Run, name: []const u8, args: []const u64) !u64 {
        var out: [1]u64 = undefined;
        try r.inst.call(name, args, &out);
        return out[0];
    }
};

fn started(opts: Instance.Options) !Run {
    var r: Run = .{ .m = undefined, .inst = undefined, .logged = try testing.allocator.create(Logged) };
    r.logged.* = .{};
    errdefer testing.allocator.destroy(r.logged);
    r.m = try testing.allocator.create(reader.Module);
    errdefer testing.allocator.destroy(r.m);
    r.m.* = try reader.parse(testing.allocator, @embedFile("testdata/run.wasm"), .{}, null);
    errdefer r.m.deinit();
    try validate.validate(testing.allocator, r.m, .{}, null);
    try r.start(opts);
    return r;
}

test "wasm interp: calls, loops and recursion" {
    var r = try started(.{});
    defer r.deinit();
    try testing.expectEqual(55, try r.call1("fib", &.{10}));
    try testing.expectEqual(6765, try r.call1("fib", &.{20}));
    try testing.expectEqual(5050, try r.call1("sumTo", &.{100}));
    try testing.expectEqual(5.0, Instance.decode(f64, try r.call1("hypot", &.{ Instance.encode(f64, 3), Instance.encode(f64, 4) })));
    try testing.expectEqual(-3, Instance.decode(i32, try r.call1("div", &.{ Instance.encode(i32, -7), 2 })));
    try testing.expectEqual(63, try r.call1("clz", &.{1}));
    try testing.expectEqual(64, try r.call1("clz", &.{0}));
}

test "wasm interp: memory, data and a host function" {
    var r = try started(.{});
    defer r.deinit();
    try testing.expectEqual(15, try r.call1("hello", &.{3}));
    try testing.expectEqualStrings("hello, swala!!!", r.logged.text[0..r.logged.len]);
    const pages = r.inst.memory.len / 65536;
    try testing.expectEqual(pages, try r.call1("grow", &.{2}));
    try testing.expectEqual(pages + 2, r.inst.memory.len / 65536);
    // Past the limit memory.grow says -1 and nothing changes.
    try testing.expectEqual(0xffff_ffff, try r.call1("grow", &.{1 << 20}));
    try testing.expectEqual(pages + 2, r.inst.memory.len / 65536);
    var capped = try started(.{ .max_pages = @intCast(pages + 1) });
    defer capped.deinit();
    try testing.expectEqual(0xffff_ffff, try capped.call1("grow", &.{2}));
    try testing.expectEqual(pages, try capped.call1("grow", &.{1}));
}

test "wasm interp: if, else and select" {
    // (func (export "f") (param i32) (result i32)
    //   local.get 0 if (result i32) i32.const 10 else i32.const 20 end)
    // (func (export "s") (param i32) (result i32)
    //   i32.const 1 i32.const 2 local.get 0 select)
    // (func (export "z") (result i32) (local i32) local.get 0): locals start at 0
    //   whatever the last call left in their slots.
    const f = "\x00\x20\x00\x04\x7f\x41\x0a\x05\x41\x14\x0b\x0b";
    const sel = "\x00\x41\x01\x41\x02\x20\x00\x1b\x0b";
    const z = "\x01\x01\x7f\x20\x00\x0b";
    const bytes = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0a\x02\x60\x01\x7f\x01\x7f\x60\x00\x01\x7f" ++ "\x03\x04\x03\x00\x00\x01" ++
        "\x07\x0d\x03\x01f\x00\x00\x01s\x00\x01\x01z\x00\x02" ++
        "\x0a" ++ [_]u8{ 4 + f.len + sel.len + z.len, 3, f.len } ++ f ++ [_]u8{sel.len} ++ sel ++ [_]u8{z.len} ++ z;
    var m = try reader.parse(testing.allocator, bytes, .{}, null);
    defer m.deinit();
    try validate.validate(testing.allocator, &m, .{}, null);
    var inst = try Instance.init(testing.allocator, &m, &.{}, .{}, null);
    defer inst.deinit();
    var out: [1]u64 = undefined;
    try inst.call("f", &.{1}, &out);
    try testing.expectEqual(10, out[0]);
    try inst.call("f", &.{0}, &out);
    try testing.expectEqual(20, out[0]);
    try inst.call("s", &.{1}, &out);
    try testing.expectEqual(1, out[0]);
    try inst.call("s", &.{0}, &out);
    try testing.expectEqual(2, out[0]);
    try inst.call("f", &.{1}, &out);
    try inst.call("z", &.{}, &out);
    try testing.expectEqual(0, out[0]);
}

test "wasm interp: host memory helpers at the bounds" {
    var r = try started(.{});
    defer r.deinit();
    const end: u32 = @intCast(r.inst.memory.len);
    try r.inst.writeInt(u32, end - 4, 0xdead_beef);
    try testing.expectEqual(0xdead_beef, try r.inst.readInt(u32, end - 4));
    try testing.expectEqual(0xef, r.inst.memory[end - 4]);
    try testing.expectError(error.MemoryOutOfBounds, r.inst.readInt(u32, end - 3));
    try testing.expectError(error.MemoryOutOfBounds, r.inst.writeInt(u64, 0xffff_fffc, 1));
    try testing.expectEqual(0, (try r.inst.memorySlice(end, 0)).len);
    try testing.expectError(error.MemoryOutOfBounds, r.inst.memorySlice(end, 1));
    try testing.expectError(error.MemoryOutOfBounds, r.inst.memorySlice(0xffff_ffff, 0xffff_ffff));
}

test "wasm interp: indirect calls" {
    var r = try started(.{});
    defer r.deinit();
    try testing.expectEqual(7, try r.call1("apply", &.{ 0, 3, 4 }));
    try testing.expectEqual(12, try r.call1("apply", &.{ 1, 3, 4 }));
}

test "wasm interp: traps and limits end the call, not the instance" {
    var r = try started(.{ .fuel = 100_000, .call_depth = 200 });
    defer r.deinit();
    try testing.expectError(error.Unreachable, r.inst.call("trap", &.{}, &.{}));
    try testing.expectError(error.DivideByZero, r.call1("div", &.{ 1, 0 }));
    try testing.expectError(error.IntegerOverflow, r.call1("div", &.{ 0x8000_0000, 0xffff_ffff }));
    try testing.expectError(error.OutOfFuel, r.inst.call("spin", &.{}, &.{}));
    var shallow = try started(.{ .call_depth = 8 });
    defer shallow.deinit();
    // fib(n) is n calls deep: 8 fit, 9 don't.
    try testing.expectEqual(21, try shallow.call1("fib", &.{8}));
    try testing.expectError(error.StackExhausted, shallow.call1("fib", &.{9}));
    var small = try started(.{ .stack = 8 });
    defer small.deinit();
    try testing.expectError(error.StackExhausted, small.call1("fib", &.{20}));
    // A host function's trap ends the call: an out-of-bounds slice, and
    // its own error (the text past its buffer).
    try testing.expectError(error.MemoryOutOfBounds, r.inst.call("say", &.{ 0, 1 << 30 }, &.{}));
    try testing.expectError(error.Host, r.inst.call("say", &.{ 0, 200 }, &.{}));
    try r.inst.call("say", &.{ 0, 4 }, &.{});
    try testing.expectEqual(4, r.logged.len);
    try testing.expectError(error.BadCall, r.inst.call("nothing", &.{}, &.{}));
    try testing.expectError(error.BadCall, r.inst.call("fib", &.{}, &.{}));
    // Still usable after all that.
    try testing.expectEqual(55, try r.call1("fib", &.{10}));
}

test "wasm interp: imports must match" {
    var m = try reader.parse(testing.allocator, @embedFile("testdata/run.wasm"), .{}, null);
    defer m.deinit();
    try validate.validate(testing.allocator, &m, .{}, null);
    try testing.expectError(error.Unlinked, Instance.init(testing.allocator, &m, &.{}, .{}, null));
    try testing.expectError(error.Unlinked, Instance.init(testing.allocator, &m, &.{.{ .global = .{ .type = .i32, .value = 0 } }}, .{}, null));
    const wrong: Instance.Extern = .{ .func = .{ .type = .{ .params = &.{}, .results = &.{} }, .call = Logged.call } };
    try testing.expectError(error.Unlinked, Instance.init(testing.allocator, &m, &.{wrong}, .{}, null));
}

test "wasm interp: integer edge cases" {
    try testing.expectEqual(0, try remS(i32, std.math.minInt(i32), -1));
    try testing.expectEqual(-1, try remS(i32, -7, 2));
    try testing.expectError(error.DivideByZero, remS(i64, 1, 0));
    var s: [4]u64 = .{ 0xffff_ffff, 2, 0, 0 };
    try testing.expectEqual(1, try numeric(.@"i32.add", &s, 2));
    try testing.expectEqual(1, s[0]);
    // Shifts count modulo the width.
    s = .{ 1, 33, 0, 0 };
    _ = try numeric(.@"i32.shl", &s, 2);
    try testing.expectEqual(2, s[0]);
    s = .{ 0x8000_0000, 1, 0, 0 };
    _ = try numeric(.@"i32.shr_s", &s, 2);
    try testing.expectEqual(0xc000_0000, s[0]);
    s = .{ 0x8000_0001, 1, 0, 0 };
    _ = try numeric(.@"i32.rotl", &s, 2);
    try testing.expectEqual(3, s[0]);
    s = .{ 0x80, 0, 0, 0 };
    _ = try numeric(.@"i64.extend8_s", &s, 1);
    try testing.expectEqual(0xffff_ffff_ffff_ff80, s[0]);
    s = .{ 0xffff_ffff, 0, 0, 0 };
    _ = try numeric(.@"i64.extend_i32_s", &s, 1);
    try testing.expectEqual(std.math.maxInt(u64), s[0]);
}

test "wasm interp: float edge cases" {
    try testing.expectEqual(2.0, nearest(f64, 2.5));
    try testing.expectEqual(4.0, nearest(f64, 3.5));
    try testing.expectEqual(-2.0, nearest(f32, -2.5));
    try testing.expectEqual(1.0, nearest(f64, 0.75));
    try testing.expect(std.math.signbit(fmin(f64, 0.0, -0.0)));
    try testing.expect(std.math.signbit(fmin(f64, -0.0, 0.0)));
    try testing.expect(!std.math.signbit(fmax(f64, -0.0, 0.0)));
    try testing.expect(!std.math.signbit(fmax(f64, 0.0, -0.0)));
    try testing.expect(std.math.isNan(fmin(f32, 1, std.math.nan(f32))));
    try testing.expect(std.math.isNan(fmax(f32, std.math.nan(f32), 1)));
    try testing.expectEqual(-1.0, fmin(f64, -1, 1));
    // Negation keeps a NaN's payload.
    var s: [2]u64 = .{ 0x7fc0_0001, 0 };
    _ = try numeric(.@"f32.neg", &s, 1);
    try testing.expectEqual(0xffc0_0001, s[0]);
    s = .{ Instance.encode(f32, 3), Instance.encode(f32, -0.0) };
    _ = try numeric(.@"f32.copysign", &s, 2);
    try testing.expectEqual(-3.0, Instance.decode(f32, s[0]));
}

test "wasm interp: float to integer conversions" {
    try testing.expectEqual(-2147483648, try trunc(i32, @as(f64, -2147483648.9)));
    try testing.expectError(error.IntegerOverflow, trunc(i32, @as(f64, -2147483649.0)));
    try testing.expectEqual(2147483647, try trunc(i32, @as(f64, 2147483647.9)));
    try testing.expectError(error.IntegerOverflow, trunc(i32, @as(f32, 2147483648.0)));
    try testing.expectEqual(0, try trunc(u32, @as(f32, -0.9)));
    try testing.expectError(error.IntegerOverflow, trunc(u32, @as(f32, -1.0)));
    try testing.expectError(error.IntegerOverflow, trunc(u64, @as(f64, 18446744073709551616.0)));
    try testing.expectError(error.IntegerOverflow, trunc(i64, @as(f64, 9223372036854775808.0)));
    try testing.expectError(error.InvalidConversion, trunc(i32, std.math.nan(f32)));
    try testing.expectEqual(0, truncSat(i32, std.math.nan(f64)));
    try testing.expectEqual(std.math.maxInt(i32), truncSat(i32, std.math.inf(f32)));
    try testing.expectEqual(std.math.minInt(i64), truncSat(i64, -std.math.inf(f64)));
    try testing.expectEqual(0, truncSat(u64, @as(f64, -5)));
}

test "wasm interp: out of memory at each allocation" {
    var m = try reader.parse(testing.allocator, @embedFile("testdata/run.wasm"), .{}, null);
    defer m.deinit();
    try validate.validate(testing.allocator, &m, .{}, null);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator, mod: *const reader.Module) !void {
            var logged: Logged = .{};
            const i32_ = reader.ValType.i32;
            var inst = try Instance.init(a, mod, &.{.{ .func = .{
                .type = .{ .params = &.{ i32_, i32_ }, .results = &.{} },
                .ctx = &logged,
                .call = Logged.call,
            } }}, .{ .stack = 4096, .call_depth = 64 }, null);
            defer inst.deinit();
            var out: [1]u64 = undefined;
            try inst.call("fib", &.{10}, &out);
        }
    }.run, .{&m});
}

test "wasm interp: fused pairs run as their two instructions, fuel and branches alike" {
    // (func (export "d") (param i32 i32) (result i32) local.get 0 local.get 1 i32.sub)
    // (func (export "k") (param i32) (result i32) local.get 0 i32.const 5 i32.sub)
    // (func (export "j") (param i32) (result i32)
    //   local.get 0 block (result i32) i32.const 1 local.get 0 br_if 0 drop i32.const 2 end i32.add):
    //   br_if lands on the add a fused `i32.const 2` steps past.
    const d = "\x00\x20\x00\x20\x01\x6b\x0b";
    const k = "\x00\x20\x00\x41\x05\x6b\x0b";
    const j = "\x00\x20\x00\x02\x7f\x41\x01\x20\x00\x0d\x00\x1a\x41\x02\x0b\x6a\x0b";
    const bytes = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0c\x02\x60\x02\x7f\x7f\x01\x7f\x60\x01\x7f\x01\x7f" ++ "\x03\x04\x03\x00\x01\x01" ++
        "\x07\x0d\x03\x01d\x00\x00\x01k\x00\x01\x01j\x00\x02" ++
        "\x0a" ++ [_]u8{ 4 + d.len + k.len + j.len, 3, d.len } ++ d ++ [_]u8{k.len} ++ k ++ [_]u8{j.len} ++ j;
    var m = try reader.parse(testing.allocator, bytes, .{}, null);
    defer m.deinit();
    try validate.validate(testing.allocator, &m, .{}, null);
    try testing.expectEqual(validate.Op.@"local.get2", m.compiled[0].code[0].op);
    try testing.expectEqual(validate.Op.@"i32.sub_imm", m.compiled[1].code[1].op);
    try testing.expectEqual(validate.Op.@"i32.add_imm", m.compiled[2].code[5].op);
    var inst = try Instance.init(testing.allocator, &m, &.{}, .{}, null);
    defer inst.deinit();
    var out: [1]u64 = undefined;
    try inst.call("d", &.{ 7, 5 }, &out);
    try testing.expectEqual(2, out[0]);
    try inst.call("k", &.{7}, &out);
    try testing.expectEqual(2, out[0]);
    try inst.call("j", &.{10}, &out);
    try testing.expectEqual(11, out[0]);
    try inst.call("j", &.{0}, &out);
    try testing.expectEqual(2, out[0]);
    // d is four instructions (its return too), fused or not.
    var exact = try Instance.init(testing.allocator, &m, &.{}, .{ .fuel = 4 }, null);
    defer exact.deinit();
    try exact.call("d", &.{ 7, 5 }, &out);
    var short = try Instance.init(testing.allocator, &m, &.{}, .{ .fuel = 3 }, null);
    defer short.deinit();
    try testing.expectError(error.OutOfFuel, short.call("d", &.{ 7, 5 }, &out));
    var one = try Instance.init(testing.allocator, &m, &.{}, .{ .fuel = 1 }, null);
    defer one.deinit();
    try testing.expectError(error.OutOfFuel, one.call("d", &.{ 7, 5 }, &out));
}

test "wasm interp: a call depth of 0 runs nothing, 1 a leaf" {
    var zero = try started(.{ .call_depth = 0 });
    defer zero.deinit();
    try testing.expectError(error.StackExhausted, zero.call1("clz", &.{1}));
    var one = try started(.{ .call_depth = 1 });
    defer one.deinit();
    try testing.expectEqual(63, try one.call1("clz", &.{1}));
}

test "wasm interp: memory work pays fuel by its size, before it changes anything" {
    var r = try started(.{ .fuel = 200 });
    defer r.deinit();
    // hello(n) fills n bytes: a few cost nothing extra, 30,000 cost 468.
    _ = try r.call1("hello", &.{3});
    const at = 1114148 + 3;
    try testing.expectEqual(0, (try r.inst.memorySlice(at, 1))[0]);
    try testing.expectError(error.OutOfFuel, r.call1("hello", &.{30_000}));
    try testing.expectEqual(0, (try r.inst.memorySlice(at, 1))[0]);
    // A page grown is 64 KiB of zeroing, and the memory may move: every
    // page copied, 1024 units each.
    const pages = r.inst.memory.len;
    try testing.expectError(error.OutOfFuel, r.call1("grow", &.{1}));
    try testing.expectEqual(pages, r.inst.memory.len);
    var poor = try started(.{ .fuel = 5000 });
    defer poor.deinit();
    try testing.expectError(error.OutOfFuel, poor.call1("grow", &.{1}));
    try testing.expectEqual(pages, poor.inst.memory.len);
    var rich = try started(.{ .fuel = 30_000 });
    defer rich.deinit();
    _ = try rich.call1("grow", &.{1});
    try testing.expectEqual(pages + 65536, rich.inst.memory.len);
}
