// SPDX-License-Identifier: MIT

//! A module instantiated (https://webassembly.github.io/spec/core/exec/modules.html#instantiation):
//! its imports linked, its globals, memory and table made, its element and
//! data segments put in, its start function run. Then its exported
//! functions can be called, `interp.zig` running them.
//!
//! Values cross the host boundary as `u64` slots, the stack's own: an
//! `i32` or `f32` in the low 32 bits, an `f64` as its bits (`encode`,
//! `decode`).
//!
//! What a module does is bounded: fuel (instructions) per call, call
//! depth, value stack size and memory pages (`Options`). Running out, like
//! any trap, ends the call with an error, never swala.
// ponytail: imports are functions and immutable globals only; memories and
// tables can't be imported or shared between instances (nothing needs them
// yet: a plugin has one module).

const std = @import("std");
const reader = @import("reader.zig");
const validate = @import("validate.zig");
const interp = @import("interp.zig");
const verify = @import("verify.zig");
const Module = reader.Module;
const FuncType = reader.FuncType;
const ValType = reader.ValType;
const Instance = @This();

pub const Trap = error{
    Unreachable,
    MemoryOutOfBounds,
    /// A `call_indirect` past the table's end.
    UndefinedElement,
    /// An element segment past the table's end.
    TableOutOfBounds,
    UninitializedElement,
    IndirectCallMismatch,
    DivideByZero,
    IntegerOverflow,
    InvalidConversion,
    StackExhausted,
    OutOfFuel,
    /// A host function failed.
    Host,
};

/// The spec test suite's words for a trap.
pub fn trapMessage(t: Trap) []const u8 {
    return switch (t) {
        error.Unreachable => "unreachable",
        error.MemoryOutOfBounds => "out of bounds memory access",
        error.UndefinedElement => "undefined element",
        error.TableOutOfBounds => "out of bounds table access",
        error.UninitializedElement => "uninitialized element",
        error.IndirectCallMismatch => "indirect call type mismatch",
        error.DivideByZero => "integer divide by zero",
        error.IntegerOverflow => "integer overflow",
        error.InvalidConversion => "invalid conversion to integer",
        error.StackExhausted => "call stack exhausted",
        error.OutOfFuel => "out of fuel",
        error.Host => "host function failed",
    };
}

/// A function swala gives a module, for one of its imports.
pub const HostFn = struct {
    type: FuncType,
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, inst: *Instance, args: []const u64, results: []u64) Trap!void,
};

/// What an import is linked to, in the module's import order.
pub const Extern = union(enum) {
    func: HostFn,
    /// A global's type and value; a mutable one links to no import
    /// (imports are immutable only).
    global: struct { type: ValType, value: u64, mutable: bool = false },
};

pub const Options = struct {
    /// Instructions a call may run, the calls it makes included.
    fuel: u64 = 10_000_000,
    /// Calls deep.
    call_depth: u32 = 1000,
    /// Values on the stack, every frame's locals included.
    stack: u32 = 1 << 16,
    /// Pages the memory may grow to, whatever the module says.
    max_pages: u32 = 1024,
};

pub const InitError = Trap || error{
    OutOfMemory,
    /// An import with nothing given for it, or something of another kind
    /// or type; `Diagnostics.message` says which.
    Unlinked,
    /// The module's compiled code would take the interpreter out of its
    /// stack or its tables (`verify.zig`, #291): a validator bug.
    Invalid,
};

pub const CallError = Trap || error{
    /// No such function, or arguments or results of the wrong count.
    BadCall,
};

const page = 65536;

gpa: std.mem.Allocator,
module: *const Module,
opts: Options,
memory: []u8 = &.{},
/// The memory's limit in pages, the module's and `Options.max_pages`.
max_pages: u32 = 0,
has_memory: bool = false,
globals: []u64 = &.{},
/// Function indexes; null where no segment put one.
table: []?u32 = &.{},
/// The imported functions, first in the function index space.
hosts: []HostFn = &.{},
/// Every function's type index.
func_types: []u32 = &.{},
stack: []u64 = &.{},
frames: []interp.Frame = &.{},
fuel: u64 = 0,

/// Instantiates `m`, validated, with `imports` in its import order. `m`
/// must outlive the instance.
pub fn init(gpa: std.mem.Allocator, m: *const Module, imports: []const Extern, opts: Options, diag: ?*reader.Diagnostics) InitError!Instance {
    var inst: Instance = .{ .gpa = gpa, .module = m, .opts = opts };
    errdefer inst.deinit();
    if (imports.len != m.imports.len) return unlinked(diag, "wrong number of imports");
    var hosts: std.ArrayList(HostFn) = .empty;
    defer hosts.deinit(gpa);
    var globals: std.ArrayList(u64) = .empty;
    defer globals.deinit(gpa);
    var func_types: std.ArrayList(u32) = .empty;
    defer func_types.deinit(gpa);
    for (m.imports, imports) |im, ex| switch (im.desc) {
        .func => |ti| {
            if (ex != .func) return unlinked(diag, im.name);
            if (!ex.func.type.eql(m.types[ti])) return unlinked(diag, im.name);
            try hosts.append(gpa, ex.func);
            try func_types.append(gpa, ti);
        },
        .global => |g| {
            if (ex != .global or g.mutable or ex.global.mutable or ex.global.type != g.type) return unlinked(diag, im.name);
            try globals.append(gpa, ex.global.value);
        },
        .memory, .table => return unlinked(diag, im.name),
    };
    try func_types.appendSlice(gpa, m.funcs);
    for (m.globals) |g| try globals.append(gpa, constValue(g.init, globals.items));
    inst.hosts = try hosts.toOwnedSlice(gpa);
    inst.globals = try globals.toOwnedSlice(gpa);
    inst.func_types = try func_types.toOwnedSlice(gpa);
    try verify.check(gpa, m, inst.func_types, inst.globals.len, diag);
    if (m.memories.len == 1) {
        const l = m.memories[0];
        inst.has_memory = true;
        inst.max_pages = @min(l.max orelse 65536, opts.max_pages);
        if (l.min > inst.max_pages) return error.OutOfMemory;
        inst.memory = try gpa.alloc(u8, @as(usize, l.min) * page);
        @memset(inst.memory, 0);
    }
    if (m.tables.len == 1) {
        inst.table = try gpa.alloc(?u32, m.tables[0].limits.min);
        @memset(inst.table, null);
    }
    inst.stack = try gpa.alloc(u64, opts.stack);
    inst.frames = try gpa.alloc(interp.Frame, opts.call_depth);
    // Every segment checked before any is written.
    try segmentsFit(m, inst.globals, inst.table.len, inst.memory.len);
    for (m.elements) |e| {
        const at: u64 = @as(u32, @truncate(constValue(e.offset, inst.globals)));
        for (e.funcs, 0..) |f, i| inst.table[at + i] = f;
    }
    for (m.data) |d| {
        const at: u64 = @as(u32, @truncate(constValue(d.offset, inst.globals)));
        @memcpy(inst.memory[at..][0..d.bytes.len], d.bytes);
    }
    if (m.start) |s| inst.callIndex(s, &.{}, &.{}) catch |e| return switch (e) {
        error.BadCall => unreachable, // validated: [] -> []
        else => |t| t,
    };
    return inst;
}

/// Whether each element and data segment fits its table or memory, at
/// the offsets `globals` give them.
fn segmentsFit(m: *const Module, globals: []const u64, table_len: usize, memory_len: usize) error{ TableOutOfBounds, MemoryOutOfBounds }!void {
    for (m.elements) |e| {
        const at: u64 = @as(u32, @truncate(constValue(e.offset, globals)));
        if (at + e.funcs.len > table_len) return error.TableOutOfBounds;
    }
    for (m.data) |d| {
        const at: u64 = @as(u32, @truncate(constValue(d.offset, globals)));
        if (at + d.bytes.len > memory_len) return error.MemoryOutOfBounds;
    }
}

/// What `init` checks of a module importing no globals before it runs
/// anything: its segments fit its table and memory at their least.
/// Nothing is allocated past its globals' values, and nothing is run.
pub fn checkSegments(gpa: std.mem.Allocator, m: *const Module) (error{OutOfMemory} || InitError)!void {
    for (m.imports) |im| if (im.desc == .global) return error.Unlinked;
    const globals = try gpa.alloc(u64, m.globals.len);
    defer gpa.free(globals);
    for (m.globals, 0..) |g, i| globals[i] = constValue(g.init, globals[0..i]);
    const table_len: usize = if (m.tables.len == 1) m.tables[0].limits.min else 0;
    const memory_len: usize = if (m.memories.len == 1) @as(usize, m.memories[0].min) * page else 0;
    return segmentsFit(m, globals, table_len, memory_len);
}

fn unlinked(diag: ?*reader.Diagnostics, what: []const u8) InitError {
    if (diag) |d| d.* = .{ .message = what };
    return error.Unlinked;
}

/// Frees what the instance holds, its memory zeroed first.
pub fn deinit(inst: *Instance) void {
    const gpa = inst.gpa;
    std.crypto.secureZero(u8, inst.memory);
    gpa.free(inst.memory);
    gpa.free(inst.globals);
    gpa.free(inst.table);
    gpa.free(inst.hosts);
    gpa.free(inst.func_types);
    gpa.free(inst.stack);
    gpa.free(inst.frames);
    inst.* = undefined;
}

/// A validated constant expression's value.
fn constValue(e: reader.ConstExpr, globals: []const u64) u64 {
    var r: reader.Reader = .{ .bytes = e.bytes, .pos = 0, .base = 0, .diag = null };
    var stack: [8]u64 = undefined;
    var n: usize = 0;
    while (true) {
        const op = r.byte() catch unreachable;
        const v: u64 = switch (op) {
            0x0b => return stack[0],
            0x41 => @as(u32, @bitCast(r.leb(i32) catch unreachable)),
            0x42 => @bitCast(r.leb(i64) catch unreachable),
            0x43 => std.mem.readInt(u32, (r.take(4) catch unreachable)[0..4], .little),
            0x44 => std.mem.readInt(u64, (r.take(8) catch unreachable)[0..8], .little),
            0x23 => globals[r.u32_() catch unreachable],
            else => blk: {
                n -= 2;
                const a = stack[n];
                const b = stack[n + 1];
                break :blk switch (op) {
                    0x6a => @as(u32, @truncate(a)) +% @as(u32, @truncate(b)),
                    0x6b => @as(u32, @truncate(a)) -% @as(u32, @truncate(b)),
                    0x6c => @as(u32, @truncate(a)) *% @as(u32, @truncate(b)),
                    0x7c => a +% b,
                    0x7d => a -% b,
                    0x7e => a *% b,
                    else => unreachable,
                };
            },
        };
        stack[n] = v;
        n += 1;
    }
}

/// The index of the function exported as `name`.
pub fn exportedFunc(inst: *const Instance, name: []const u8) ?u32 {
    for (inst.module.exports) |e| if (e.kind == .func and std.mem.eql(u8, e.name, name)) return e.index;
    return null;
}

pub fn funcType(inst: *const Instance, index: u32) FuncType {
    return inst.module.types[inst.func_types[index]];
}

/// Calls the function exported as `name`.
pub fn call(inst: *Instance, name: []const u8, args: []const u64, results: []u64) CallError!void {
    return inst.callIndex(inst.exportedFunc(name) orelse return error.BadCall, args, results);
}

/// Calls function `index` with a fresh budget of fuel.
pub fn callIndex(inst: *Instance, index: u32, args: []const u64, results: []u64) CallError!void {
    if (index >= inst.func_types.len) return error.BadCall;
    const t = inst.funcType(index);
    if (args.len != t.params.len or results.len != t.results.len) return error.BadCall;
    inst.fuel = inst.opts.fuel;
    if (index < inst.hosts.len) return inst.hosts[index].call(inst.hosts[index].ctx, inst, args, results);
    if (args.len > inst.stack.len) return error.StackExhausted;
    @memcpy(inst.stack[0..args.len], args);
    const sp = try interp.run(inst, index, args.len);
    @memcpy(results, inst.stack[sp - results.len .. sp]);
}

/// `len` bytes of the memory at `ptr`, for a host function: out of
/// bounds is a trap.
pub fn memorySlice(inst: *Instance, ptr: u32, len: u32) Trap![]u8 {
    if (@as(u64, ptr) + len > inst.memory.len) return error.MemoryOutOfBounds;
    return inst.memory[ptr..][0..len];
}

/// A little-endian `T` at `ptr`, for a host function.
pub fn readInt(inst: *Instance, comptime T: type, ptr: u32) Trap!T {
    return std.mem.readInt(T, (try inst.memorySlice(ptr, @sizeOf(T)))[0..@sizeOf(T)], .little);
}

/// Writes a little-endian `T` at `ptr`, for a host function.
pub fn writeInt(inst: *Instance, comptime T: type, ptr: u32, v: T) Trap!void {
    std.mem.writeInt(T, (try inst.memorySlice(ptr, @sizeOf(T)))[0..@sizeOf(T)], v, .little);
}

/// A value of type `T` (an integer or float of 32 or 64 bits) as a slot.
pub fn encode(comptime T: type, x: T) u64 {
    return switch (@bitSizeOf(T)) {
        32 => @as(u32, @bitCast(x)),
        64 => @bitCast(x),
        else => @compileError("32 or 64 bits"),
    };
}

/// A slot as a value of type `T`.
pub fn decode(comptime T: type, v: u64) T {
    return switch (@bitSizeOf(T)) {
        32 => @bitCast(@as(u32, @truncate(v))),
        64 => @bitCast(v),
        else => @compileError("32 or 64 bits"),
    };
}
