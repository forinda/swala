// SPDX-License-Identifier: MIT

//! The WebAssembly binary format (https://webassembly.github.io/spec/core/binary/):
//! a module's bytes into a `Module`, for the validator and the interpreter.
//!
//! A module is the magic `\0asm`, version 1, then sections, each an id
//! byte, its size as a LEB128 `u32` and its content. Sections 1 to 11 come
//! at most once each, in order; custom sections (id 0) anywhere. Numbers
//! are LEB128 (https://webassembly.github.io/spec/core/binary/values.html#integers):
//! at most ⌈bits/7⌉ bytes, the last one's unused bits zero, or for signed
//! numbers copies of the sign bit.
//!
//! What's read is Lime 1 (https://github.com/WebAssembly/tool-conventions/blob/main/Lime.md),
//! Zig's default for `wasm32`: WebAssembly 1.0 with sign-ext, nontrapping
//! float-to-int, multi-value, mutable globals, extended-const,
//! bulk-memory-opt and call-indirect-overlong. A module using anything else
//! (SIMD, reference types, threads, GC, exceptions, passive segments,
//! several memories or tables, memory64) is `Unsupported`, the feature
//! named in `Diagnostics`.
//!
//! Modules are untrusted: every count and length is checked against the
//! bytes left before anything is allocated, and `Limits` bound the rest.
//! Malformed input is an error, never a panic or a read out of bounds.
//! The bytes are borrowed: names, function bodies and data segments are
//! slices of them, so they must outlive the `Module`.
//!
//! Function bodies are kept as byte ranges, their locals read: the
//! validator decodes the instructions. Constant expressions (globals',
//! segments' offsets) are read here, as they have a fixed set of
//! instructions.

const std = @import("std");

pub const Error = error{
    /// Not the binary format: bad magic or version, a number too long,
    /// bytes missing, a section's size wrong, an unknown id or type.
    Malformed,
    /// Well formed but not a valid module: a constant expression with an
    /// instruction that isn't constant.
    Invalid,
    /// Outside Lime 1; `Diagnostics.message` names the feature.
    Unsupported,
    /// Past a budget in `Limits`.
    TooLarge,
    OutOfMemory,
};

/// Where reading failed and why, for the log and `swala --plugin check`.
pub const Diagnostics = struct {
    /// Byte offset in the module.
    offset: usize = 0,
    message: []const u8 = "",
};

/// Budgets for a module's size: past one is `TooLarge`.
pub const Limits = struct {
    module_bytes: usize = 16 << 20,
    types: u32 = 10_000,
    imports: u32 = 10_000,
    functions: u32 = 50_000,
    globals: u32 = 10_000,
    exports: u32 = 50_000,
    elements: u32 = 10_000,
    data: u32 = 10_000,
    /// Locals of one function, parameters aside.
    locals: u32 = 50_000,
    /// Blocks open at once in a function.
    nesting: u32 = 1024,
    /// Values on a function's operand stack at once.
    stack: u32 = 65_536,
    /// A function type's parameters and results, each.
    params: u32 = 1_000,
    /// 64 KiB pages a memory may start with.
    memory_pages: u32 = 1024,
    /// Elements a table may start with.
    table_size: u32 = 100_000,
};

pub const ValType = enum(u8) {
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
};

pub const FuncType = struct {
    params: []const ValType,
    results: []const ValType,

    pub fn eql(a: FuncType, b: FuncType) bool {
        return std.mem.eql(ValType, a.params, b.params) and std.mem.eql(ValType, a.results, b.results);
    }
};

pub const Limits32 = struct {
    min: u32,
    max: ?u32 = null,
};

/// A table of functions (`funcref`, the only element type in Lime 1).
pub const TableType = struct {
    limits: Limits32,
};

pub const GlobalType = struct {
    type: ValType,
    mutable: bool,
};

pub const ExternKind = enum(u8) { func = 0, table = 1, memory = 2, global = 3 };

pub const Import = struct {
    module: []const u8,
    name: []const u8,
    desc: union(ExternKind) {
        /// Its type's index.
        func: u32,
        table: TableType,
        memory: Limits32,
        global: GlobalType,
    },
};

pub const Export = struct {
    name: []const u8,
    kind: ExternKind,
    index: u32,
};

/// A constant expression's instructions, its `end` included.
pub const ConstExpr = struct {
    bytes: []const u8,
    /// Its offset in the module, for errors.
    offset: usize,
};

pub const Global = struct {
    type: GlobalType,
    init: ConstExpr,
};

/// An active element segment: function indexes put into table 0 from an
/// offset.
pub const Element = struct {
    offset: ConstExpr,
    funcs: []const u32,
};

/// An active data segment: bytes put into memory 0 from an offset.
pub const Data = struct {
    offset: ConstExpr,
    bytes: []const u8,
};

/// `count` locals of one type, as the code section groups them.
pub const LocalRun = struct {
    count: u32,
    type: ValType,
};

pub const Code = struct {
    locals: []const LocalRun,
    /// All of `locals`' counts.
    local_count: u32,
    /// The instructions, the final `end` included.
    body: []const u8,
    /// `body`'s offset in the module.
    offset: usize,
};

pub const Name = struct {
    index: u32,
    name: []const u8,
};

pub const Module = struct {
    arena: std.heap.ArenaAllocator,
    types: []const FuncType = &.{},
    imports: []const Import = &.{},
    /// Each defined function's type index; imported functions come first
    /// in the function index space.
    funcs: []const u32 = &.{},
    tables: []const TableType = &.{},
    memories: []const Limits32 = &.{},
    globals: []const Global = &.{},
    exports: []const Export = &.{},
    start: ?u32 = null,
    elements: []const Element = &.{},
    code: []const Code = &.{},
    data: []const Data = &.{},
    /// Function names from the `name` custom section, by index ascending;
    /// empty when it's missing or doesn't read.
    func_names: []const Name = &.{},
    /// The defined functions compiled for the interpreter, once
    /// `validate` has passed.
    compiled: []const @import("validate.zig").Func = &.{},

    pub fn deinit(m: *Module) void {
        m.arena.deinit();
        m.* = undefined;
    }

    /// The name of function `index` (imported or defined), if the module
    /// gives one.
    pub fn funcName(m: *const Module, index: u32) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = m.func_names.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const n = m.func_names[mid];
            if (n.index == index) return n.name;
            if (n.index < index) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

const magic = "\x00asm";
const version = "\x01\x00\x00\x00";

const Section = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    data_count = 12,
};

/// Reads `bytes` as a module. `diag`, when given, says where and why on
/// an error.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostics) Error!Module {
    var m: Module = .{ .arena = .init(gpa) };
    errdefer m.arena.deinit();
    var r: Reader = .{ .bytes = bytes, .pos = 0, .base = 0, .diag = diag };
    if (bytes.len > limits.module_bytes) return r.fail(error.TooLarge, "module too large");
    if (!std.mem.eql(u8, try r.take(4), magic)) return r.failAt(0, error.Malformed, "magic header not detected");
    if (!std.mem.eql(u8, try r.take(4), version)) return r.failAt(4, error.Malformed, "unknown binary version");
    var p: Parser = .{ .a = m.arena.allocator(), .limits = limits, .m = &m };
    var last: u8 = 0;
    var func_count: ?u32 = null;
    while (!r.atEnd()) {
        const id_at = r.pos;
        const id = try r.byte();
        const size = try r.u32_();
        var s = try r.sub(size);
        if (id == 0) {
            try p.custom(&s);
            continue;
        }
        if (id == 13) return r.failAt(id_at, error.Unsupported, "exception-handling (tag section)");
        const sec = std.enums.fromInt(Section, id) orelse return r.failAt(id_at, error.Malformed, "malformed section id");
        if (sec == .data_count) return r.failAt(id_at, error.Unsupported, "bulk-memory (data count section)");
        if (id <= last) return r.failAt(id_at, error.Malformed, "unexpected content after last section");
        last = id;
        switch (sec) {
            .type => try p.types(&s),
            .import => try p.imports(&s),
            .function => {
                try p.functions(&s);
                func_count = @intCast(m.funcs.len);
            },
            .table => try p.tables(&s),
            .memory => try p.memories(&s),
            .global => try p.globals(&s),
            .@"export" => try p.exports(&s),
            .start => m.start = try s.u32_(),
            .element => try p.elements(&s),
            .code => try p.code(&s, func_count orelse 0),
            .data => try p.datas(&s),
            .custom, .data_count => unreachable,
        }
        if (!s.atEnd()) return s.fail(error.Malformed, "section size mismatch");
    }
    if (m.funcs.len != m.code.len) return r.fail(error.Malformed, "function and code section have inconsistent lengths");
    return m;
}

/// Reads the binary format's values from a slice of a module; the
/// validator reads function bodies with it.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize,
    /// `bytes`' offset in the module.
    base: usize,
    diag: ?*Diagnostics,

    pub fn fail(r: *const Reader, err: Error, message: []const u8) Error {
        return r.failAt(r.base + r.pos, err, message);
    }

    pub fn failAt(r: *const Reader, offset: usize, err: Error, message: []const u8) Error {
        if (r.diag) |d| d.* = .{ .offset = offset, .message = message };
        return err;
    }

    pub fn atEnd(r: *const Reader) bool {
        return r.pos == r.bytes.len;
    }

    pub fn left(r: *const Reader) usize {
        return r.bytes.len - r.pos;
    }

    pub fn byte(r: *Reader) Error!u8 {
        if (r.atEnd()) return r.fail(error.Malformed, "unexpected end");
        defer r.pos += 1;
        return r.bytes[r.pos];
    }

    pub fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.left()) return r.fail(error.Malformed, "unexpected end");
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }

    /// The next `n` bytes as a reader of their own.
    pub fn sub(r: *Reader, n: usize) Error!Reader {
        const at = r.base + r.pos;
        return .{ .bytes = try r.take(n), .pos = 0, .base = at, .diag = r.diag };
    }

    pub fn u32_(r: *Reader) Error!u32 {
        return r.leb(u32);
    }

    /// A LEB128 number of type `T` (signed or unsigned, any width up to 64).
    pub fn leb(r: *Reader, comptime T: type) Error!T {
        const info = @typeInfo(T).int;
        const bits = info.bits;
        const signed = info.signedness == .signed;
        const max_bytes = (bits + 6) / 7;
        var acc: u64 = 0;
        var i: u32 = 0;
        while (true) : (i += 1) {
            const b = try r.byte();
            const shift: u6 = @intCast(7 * i);
            if (i == max_bytes - 1) {
                // The last byte: only `used` bits of it are the number's.
                const used: u3 = @intCast(bits - 7 * i);
                if (b & 0x80 != 0) return r.fail(error.Malformed, "integer representation too long");
                const rest = (b & 0x7f) >> used;
                const want: u8 = if (signed and (b >> (used - 1)) & 1 == 1) @as(u8, 0x7f) >> used else 0;
                if (rest != want) return r.fail(error.Malformed, "integer too large");
                acc |= @as(u64, b & ((@as(u8, 1) << used) - 1)) << shift;
                break;
            }
            acc |= @as(u64, b & 0x7f) << shift;
            if (b & 0x80 == 0) {
                const next = 7 * (i + 1);
                if (signed and b & 0x40 != 0 and next < bits) acc |= ~@as(u64, 0) << @intCast(next);
                break;
            }
        }
        const U = @Int(.unsigned, bits);
        return @bitCast(@as(U, @truncate(acc)));
    }

    /// A vector's length, checked against the bytes left (each element
    /// takes at least `min_size`) and `budget`.
    pub fn count(r: *Reader, min_size: usize, budget: u32, what: []const u8) Error!u32 {
        const n = try r.u32_();
        if (n > budget) return r.fail(error.TooLarge, what);
        if (@as(u64, n) * min_size > r.left()) return r.fail(error.Malformed, "unexpected end");
        return n;
    }

    pub fn name(r: *Reader) Error![]const u8 {
        const n = try r.u32_();
        const at = r.pos;
        const s = try r.take(n);
        if (!std.unicode.utf8ValidateSlice(s)) return r.failAt(r.base + at, error.Malformed, "malformed UTF-8 encoding");
        return s;
    }

    pub fn valType(r: *Reader) Error!ValType {
        const at = r.pos;
        const b = try r.byte();
        return switch (b) {
            0x7f, 0x7e, 0x7d, 0x7c => @fromBackingInt(@intCast(b)),
            0x7b => r.failAt(r.base + at, error.Unsupported, "simd128 (v128)"),
            0x70, 0x6f, 0x64, 0x63 => r.failAt(r.base + at, error.Unsupported, "reference-types (a reference as a value)"),
            else => r.failAt(r.base + at, error.Malformed, "malformed value type"),
        };
    }

    pub fn limits32(r: *Reader, what: enum { memory, table }) Error!Limits32 {
        const at = r.pos;
        const flags = try r.byte();
        switch (flags) {
            0x00, 0x01 => {},
            0x02, 0x03 => return r.failAt(r.base + at, error.Unsupported, if (what == .memory) "threads (a shared memory)" else "malformed limits flags"),
            0x04...0x07 => return r.failAt(r.base + at, error.Unsupported, if (what == .memory) "memory64" else "table64"),
            else => return r.failAt(r.base + at, error.Malformed, "malformed limits flags"),
        }
        const min = try r.u32_();
        const max: ?u32 = if (flags == 0x01) try r.u32_() else null;
        return .{ .min = min, .max = max };
    }

    pub fn tableType(r: *Reader) Error!TableType {
        const at = r.pos;
        switch (try r.byte()) {
            0x70 => {},
            0x6f, 0x64, 0x63 => return r.failAt(r.base + at, error.Unsupported, "reference-types (a table of other references)"),
            else => return r.failAt(r.base + at, error.Malformed, "malformed reference type"),
        }
        return .{ .limits = try r.limits32(.table) };
    }

    pub fn globalType(r: *Reader) Error!GlobalType {
        const t = try r.valType();
        return .{ .type = t, .mutable = switch (try r.byte()) {
            0 => false,
            1 => true,
            else => return r.fail(error.Malformed, "malformed mutability"),
        } };
    }

    /// A constant expression: Lime 1's constant instructions, up to `end`.
    pub fn constExpr(r: *Reader) Error!ConstExpr {
        const start = r.pos;
        while (true) {
            const at = r.pos;
            switch (try r.byte()) {
                0x0b => break,
                0x41 => _ = try r.leb(i32),
                0x42 => _ = try r.leb(i64),
                0x43 => _ = try r.take(4),
                0x44 => _ = try r.take(8),
                0x23 => _ = try r.u32_(), // global.get
                // extended-const
                0x6a, 0x6b, 0x6c, 0x7c, 0x7d, 0x7e => {},
                0xd0, 0xd2 => return r.failAt(r.base + at, error.Unsupported, "reference-types (ref.null, ref.func)"),
                0xfd => return r.failAt(r.base + at, error.Unsupported, "simd128"),
                else => |op| return if (unassigned(op))
                    r.failAt(r.base + at, error.Malformed, "illegal opcode")
                else
                    r.failAt(r.base + at, error.Invalid, "constant expression required"),
            }
        }
        return .{ .bytes = r.bytes[start..r.pos], .offset = r.base + start };
    }
};

/// An opcode byte that neither Lime 1 nor any proposal assigns: a module
/// using it is malformed, where a known instruction out of place is invalid.
fn unassigned(op: u8) bool {
    return switch (op) {
        0x16, 0x17, 0x1d, 0x1e, 0x27, 0xc5...0xcf, 0xd7...0xfa, 0xff => true,
        else => false,
    };
}

const Parser = struct {
    a: std.mem.Allocator,
    limits: Limits,
    m: *Module,

    fn types(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(3, p.limits.types, "too many types");
        const out = try p.a.alloc(FuncType, n);
        for (out) |*t| {
            const at = r.pos;
            switch (try r.byte()) {
                0x60 => {},
                0x4e, 0x4f, 0x50, 0x5e, 0x5f => return r.failAt(r.base + at, error.Unsupported, "gc (a type that isn't a function)"),
                else => return r.failAt(r.base + at, error.Malformed, "malformed function type"),
            }
            t.params = try p.valTypes(r);
            t.results = try p.valTypes(r);
        }
        p.m.types = out;
    }

    fn valTypes(p: *Parser, r: *Reader) Error![]const ValType {
        const n = try r.count(1, p.limits.params, "too many parameters or results");
        const out = try p.a.alloc(ValType, n);
        for (out) |*v| v.* = try r.valType();
        return out;
    }

    fn imports(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(4, p.limits.imports, "too many imports");
        const out = try p.a.alloc(Import, n);
        for (out) |*im| {
            im.module = try r.name();
            im.name = try r.name();
            const at = r.pos;
            im.desc = switch (try r.byte()) {
                0 => .{ .func = try r.u32_() },
                1 => .{ .table = try r.tableType() },
                2 => .{ .memory = try p.memoryLimits(r) },
                3 => .{ .global = try r.globalType() },
                4 => return r.failAt(r.base + at, error.Unsupported, "exception-handling (a tag)"),
                else => return r.failAt(r.base + at, error.Malformed, "malformed import kind"),
            };
        }
        p.m.imports = out;
    }

    fn functions(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(1, p.limits.functions, "too many functions");
        const out = try p.a.alloc(u32, n);
        for (out) |*f| f.* = try r.u32_();
        p.m.funcs = out;
    }

    fn tables(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(3, std.math.maxInt(u32), "");
        if (n > 1) return r.fail(error.Unsupported, "reference-types (more than one table)");
        const out = try p.a.alloc(TableType, n);
        for (out) |*t| {
            t.* = try r.tableType();
            // The spec's rule before our budget: an impossible table is invalid, not large.
            if (t.limits.max) |x| if (t.limits.min > x) return r.fail(error.Invalid, "size minimum must not be greater than maximum");
            if (t.limits.min > p.limits.table_size) return r.fail(error.TooLarge, "table too large");
        }
        p.m.tables = out;
    }

    fn memoryLimits(p: *Parser, r: *Reader) Error!Limits32 {
        const l = try r.limits32(.memory);
        // The spec's rules before our budget: an impossible memory is invalid, not large.
        if (l.min > 65536 or (l.max orelse 0) > 65536) return r.fail(error.Invalid, "memory size must be at most 65536 pages (4GiB)");
        if (l.max) |x| if (l.min > x) return r.fail(error.Invalid, "size minimum must not be greater than maximum");
        if (l.min > p.limits.memory_pages) return r.fail(error.TooLarge, "memory too large");
        return l;
    }

    fn memories(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(2, std.math.maxInt(u32), "");
        if (n > 1) return r.fail(error.Unsupported, "multi-memory");
        const out = try p.a.alloc(Limits32, n);
        for (out) |*l| l.* = try p.memoryLimits(r);
        p.m.memories = out;
    }

    fn globals(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(3, p.limits.globals, "too many globals");
        const out = try p.a.alloc(Global, n);
        for (out) |*g| g.* = .{ .type = try r.globalType(), .init = try r.constExpr() };
        p.m.globals = out;
    }

    fn exports(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(3, p.limits.exports, "too many exports");
        const out = try p.a.alloc(Export, n);
        for (out) |*e| {
            e.name = try r.name();
            const at = r.pos;
            const k = try r.byte();
            e.kind = switch (k) {
                0...3 => @fromBackingInt(@intCast(k)),
                4 => return r.failAt(r.base + at, error.Unsupported, "exception-handling (a tag)"),
                else => return r.failAt(r.base + at, error.Malformed, "malformed export kind"),
            };
            e.index = try r.u32_();
        }
        p.m.exports = out;
    }

    fn elements(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(2, p.limits.elements, "too many element segments");
        const out = try p.a.alloc(Element, n);
        for (out) |*e| {
            const at = r.pos;
            const flags = try r.u32_();
            if (flags != 0) {
                if (flags > 7) return r.failAt(r.base + at, error.Malformed, "malformed elements segment kind");
                return r.failAt(r.base + at, error.Unsupported, "bulk-memory or reference-types (a passive, declarative or explicit-table element segment)");
            }
            e.offset = try r.constExpr();
            const k = try r.count(1, p.limits.functions, "too many functions in an element segment");
            const funcs = try p.a.alloc(u32, k);
            for (funcs) |*f| f.* = try r.u32_();
            e.funcs = funcs;
        }
        p.m.elements = out;
    }

    fn code(p: *Parser, r: *Reader, func_count: u32) Error!void {
        const n = try r.u32_();
        if (n != func_count) return r.fail(error.Malformed, "function and code section have inconsistent lengths");
        if (n > r.left()) return r.fail(error.Malformed, "unexpected end");
        const out = try p.a.alloc(Code, n);
        for (out) |*c| {
            const size = try r.u32_();
            var b = try r.sub(size);
            const runs = try b.count(2, p.limits.locals, "too many locals");
            const locals = try p.a.alloc(LocalRun, runs);
            var total: u64 = 0;
            for (locals) |*l| {
                l.count = try b.u32_();
                total += l.count;
                if (total > std.math.maxInt(u32)) return b.fail(error.Malformed, "too many locals");
                l.type = try b.valType();
            }
            // After every run: past 2^32 - 1 is malformed whatever our budget.
            if (total > p.limits.locals) return b.fail(error.TooLarge, "too many locals");
            const body = b.bytes[b.pos..];
            if (body.len == 0 or body[body.len - 1] != 0x0b) return b.fail(error.Malformed, "END opcode expected");
            c.* = .{ .locals = locals, .local_count = @intCast(total), .body = body, .offset = b.base + b.pos };
        }
        p.m.code = out;
    }

    fn datas(p: *Parser, r: *Reader) Error!void {
        const n = try r.count(2, p.limits.data, "too many data segments");
        const out = try p.a.alloc(Data, n);
        for (out) |*d| {
            const at = r.pos;
            switch (try r.u32_()) {
                0 => {},
                1, 2 => return r.failAt(r.base + at, error.Unsupported, "bulk-memory or multi-memory (a passive or explicit-memory data segment)"),
                else => return r.failAt(r.base + at, error.Malformed, "malformed data segment kind"),
            }
            d.offset = try r.constExpr();
            d.bytes = try r.take(try r.u32_());
        }
        p.m.data = out;
    }

    /// A custom section: its name must read; the `name` section's function
    /// names are kept when they read, and nothing else is looked at.
    fn custom(p: *Parser, r: *Reader) Error!void {
        const n = try r.name();
        if (!std.mem.eql(u8, n, "name")) return;
        p.m.func_names = p.funcNames(r) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => &.{},
        };
        r.pos = r.bytes.len;
    }

    fn funcNames(p: *Parser, r: *Reader) Error![]const Name {
        var quiet = r.*;
        quiet.diag = null;
        while (!quiet.atEnd()) {
            const id = try quiet.byte();
            var s = try quiet.sub(try quiet.u32_());
            s.diag = null;
            if (id != 1) continue;
            const n = try s.count(2, p.limits.functions, "too many names");
            const out = try p.a.alloc(Name, n);
            for (out, 0..) |*e, i| {
                e.* = .{ .index = try s.u32_(), .name = try s.name() };
                if (i > 0 and e.index <= out[i - 1].index) return error.Malformed;
            }
            return out;
        }
        return &.{};
    }
};

// Tests.

const testing = std.testing;
const sample = @embedFile("testdata/sample.wasm");
const header = "\x00asm\x01\x00\x00\x00";

/// A section: its id, its size (under 128) and its content.
inline fn part(comptime id: u8, comptime content: []const u8) []const u8 {
    comptime std.debug.assert(content.len < 128);
    return &[_]u8{ id, content.len } ++ content;
}

fn expectError(want: Error, bytes: []const u8, message: []const u8) !void {
    var d: Diagnostics = .{};
    try testing.expectError(want, parse(testing.allocator, bytes, .{}, &d));
    if (std.mem.indexOf(u8, d.message, message) == null) {
        std.debug.print("message: \"{s}\", wanted \"{s}\"\n", .{ d.message, message });
        return error.TestUnexpectedResult;
    }
}

test "wasm reader: a module built by Zig" {
    var m = try parse(testing.allocator, sample, .{}, null);
    defer m.deinit();
    try testing.expectEqual(3, m.types.len);
    try testing.expectEqualSlices(ValType, &.{ .i64, .f64 }, m.types[2].params);
    try testing.expectEqualSlices(ValType, &.{.f64}, m.types[2].results);
    try testing.expectEqual(1, m.imports.len);
    try testing.expectEqualStrings("swala", m.imports[0].module);
    try testing.expectEqualStrings("log", m.imports[0].name);
    try testing.expectEqual(1, m.imports[0].desc.func);
    try testing.expectEqual(4, m.funcs.len);
    try testing.expectEqual(4, m.code.len);
    for (m.code) |c| try testing.expectEqual(0x0b, c.body[c.body.len - 1]);
    try testing.expectEqual(Limits32{ .min = 3, .max = 3 }, m.tables[0].limits);
    try testing.expectEqual(17, m.memories[0].min);
    try testing.expectEqual(1, m.globals.len);
    try testing.expect(m.globals[0].type.mutable);
    try testing.expectEqual(0x41, m.globals[0].init.bytes[0]);
    try testing.expectEqual(4, m.exports.len);
    try testing.expectEqualStrings("__stack_pointer", m.exports[1].name);
    try testing.expectEqual(.global, m.exports[1].kind);
    try testing.expectEqual(1, m.elements.len);
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, m.elements[0].funcs);
    try testing.expectEqual(2, m.data.len);
    try testing.expectEqualStrings("hello from wasm", m.data[0].bytes[0..15]);
    try testing.expectEqual(null, m.start);
    // A body's offset is where its instructions start in the module.
    const c = m.code[0];
    try testing.expectEqualSlices(u8, c.body, sample[c.offset..][0..c.body.len]);
}

test "wasm reader: LEB128 numbers" {
    const Case = struct { bytes: []const u8, want: ?i64 };
    const check = struct {
        fn run(comptime T: type, cases: []const Case) !void {
            for (cases) |c| {
                var r: Reader = .{ .bytes = c.bytes, .pos = 0, .base = 0, .diag = null };
                if (c.want) |w| {
                    try testing.expectEqual(@as(T, @intCast(w)), try r.leb(T));
                    try testing.expect(r.atEnd());
                } else try testing.expectError(error.Malformed, r.leb(T));
            }
        }
    };
    try check.run(u32, &.{
        .{ .bytes = &.{0x00}, .want = 0 },
        .{ .bytes = &.{0x7f}, .want = 127 },
        .{ .bytes = &.{ 0x80, 0x01 }, .want = 128 },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x00 }, .want = 0 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x0f }, .want = 0xffff_ffff },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x10 }, .want = null },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 }, .want = null },
        .{ .bytes = &.{0x80}, .want = null },
    });
    try check.run(i32, &.{
        .{ .bytes = &.{0x7f}, .want = -1 },
        .{ .bytes = &.{0x3f}, .want = 63 },
        .{ .bytes = &.{0x40}, .want = -64 },
        .{ .bytes = &.{ 0x80, 0x7f }, .want = -128 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x07 }, .want = std.math.maxInt(i32) },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x78 }, .want = std.math.minInt(i32) },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x7f }, .want = -1 },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x70 }, .want = null },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x0f }, .want = null },
    });
    try check.run(i64, &.{
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f }, .want = std.math.minInt(i64) },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 }, .want = std.math.maxInt(i64) },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f }, .want = -1 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, .want = null },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 }, .want = null },
    });
    // A block type is a signed 33-bit number.
    try check.run(i33, &.{
        .{ .bytes = &.{0x40}, .want = -64 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x0f }, .want = 0xffff_ffff },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x7f }, .want = -1 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x1f }, .want = null },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x2f }, .want = null },
    });
}

test "wasm reader: the header and the sections' order" {
    try expectError(error.Malformed, "", "unexpected end");
    try expectError(error.Malformed, "\x00asn\x01\x00\x00\x00", "magic header");
    try expectError(error.Malformed, "\x00asm\x02\x00\x00\x00", "unknown binary version");
    var m = try parse(testing.allocator, header, .{}, null);
    m.deinit();
    try expectError(error.Malformed, header ++ part(1, "\x00") ++ part(1, "\x00"), "unexpected content after last section");
    try expectError(error.Malformed, header ++ part(14, ""), "malformed section id");
    // A tag section (exception handling), well formed: one tag of type 0.
    try expectError(error.Unsupported, header ++ part(1, "\x01\x60\x00\x00") ++ part(13, "\x01\x00\x00"), "exception-handling");
    try expectError(error.Unsupported, header ++ part(12, "\x00"), "bulk-memory");
    try expectError(error.Malformed, header ++ part(1, "\x00\x00"), "section size mismatch");
    try expectError(error.Malformed, header ++ "\x01\x05\x00", "unexpected end");
    try expectError(error.Malformed, header ++ part(1, "\x01\x60\x00\x00") ++ part(3, "\x01\x00"), "inconsistent lengths");
    try expectError(error.Malformed, header ++ part(1, "\x01\x60\x00\x00") ++ part(10, "\x01\x02\x00\x0b"), "inconsistent lengths");
    try expectError(error.Malformed, header ++ part(1, "\x01\x61\x00\x00"), "malformed function type");
}

test "wasm reader: outside Lime 1 is refused, naming the feature" {
    try expectError(error.Unsupported, header ++ part(1, "\x01\x60\x01\x7b\x00"), "simd128");
    try expectError(error.Unsupported, header ++ part(1, "\x01\x60\x01\x6f\x00"), "reference-types");
    try expectError(error.Unsupported, header ++ part(1, "\x01\x5f\x00\x00"), "gc");
    try expectError(error.Unsupported, header ++ part(5, "\x01\x03\x01\x01"), "threads");
    try expectError(error.Unsupported, header ++ part(5, "\x01\x04\x01"), "memory64");
    try expectError(error.Unsupported, header ++ part(5, "\x02\x00\x01\x00\x01"), "multi-memory");
    try expectError(error.Unsupported, header ++ part(4, "\x02\x70\x00\x01\x70\x00\x01"), "more than one table");
    try expectError(error.Unsupported, header ++ part(4, "\x01\x6f\x00\x01"), "reference-types");
    try expectError(error.Unsupported, header ++ part(11, "\x01\x01\x00"), "passive");
    try expectError(error.Unsupported, header ++ part(9, "\x01\x01\x00\x00"), "element segment");
    try expectError(error.Unsupported, header ++ part(2, "\x01\x01m\x01t\x04\x00"), "exception-handling");
    try expectError(error.Unsupported, header ++ part(6, "\x01\x7f\x00\xd2\x00\x0b"), "reference-types");
}

test "wasm reader: constant expressions" {
    // extended-const: i32.add of a global and a constant.
    var m = try parse(testing.allocator, header ++ part(6, "\x01\x7f\x00\x23\x00\x41\x02\x6a\x0b"), .{}, null);
    defer m.deinit();
    try testing.expectEqualSlices(u8, "\x23\x00\x41\x02\x6a\x0b", m.globals[0].init.bytes);
    try testing.expectEqual(header.len + 5, m.globals[0].init.offset);
    try expectError(error.Invalid, header ++ part(6, "\x01\x7f\x00\x20\x00\x0b"), "constant expression required");
    // An opcode no proposal assigns is malformed, not a non-constant one.
    try expectError(error.Malformed, header ++ part(6, "\x01\x7f\x00\x27\x0b"), "illegal opcode");
    try expectError(error.Malformed, header ++ part(6, "\x01\x7f\x00\xc5\x0b"), "illegal opcode");
    try expectError(error.Malformed, header ++ part(6, "\x01\x7f\x02\x41\x00\x0b"), "malformed mutability");
    try expectError(error.Malformed, header ++ part(6, "\x01\x7f\x00\x41\x00"), "unexpected end");
}

test "wasm reader: counts and sizes against the bytes left and the budgets" {
    // A count far past what the bytes could hold: refused before any allocation.
    try expectError(error.TooLarge, header ++ part(1, "\xff\xff\xff\xff\x0f"), "too many types");
    var d: Diagnostics = .{};
    try testing.expectError(error.Malformed, parse(testing.failing_allocator, header ++ part(1, "\xff\xff\xff\xff\x0f"), .{ .types = std.math.maxInt(u32) }, &d));
    try expectError(error.TooLarge, header ++ part(5, "\x01\x00\x81\x08"), "memory too large");
    try expectError(error.TooLarge, header ++ part(4, "\x01\x70\x00\xa1\x8d\x06"), "table too large");
    const fn_sec = part(1, "\x01\x60\x00\x00") ++ part(3, "\x01\x00");
    try expectError(error.TooLarge, header ++ fn_sec ++ part(10, "\x01\x06\x01\xd1\x86\x03\x7f\x0b"), "too many locals");
    var many = try parse(testing.allocator, header ++ fn_sec ++ part(10, "\x01\x06\x01\xd0\x86\x03\x7f\x0b"), .{}, null);
    try testing.expectEqual(50_000, many.code[0].local_count);
    many.deinit();
    try testing.expectError(error.Malformed, parse(testing.allocator, header ++ fn_sec ++ part(10, "\x01\x0e\x02\xff\xff\xff\xff\x0f\x7f\xff\xff\xff\xff\x0f\x7f\x0b"), .{ .locals = std.math.maxInt(u32) }, null));
    try expectError(error.Malformed, header ++ fn_sec ++ part(10, "\x01\x02\x00\x01"), "END opcode expected");
    try testing.expectError(error.TooLarge, parse(testing.allocator, sample, .{ .module_bytes = sample.len - 1 }, null));
}

test "wasm reader: names" {
    try expectError(error.Malformed, header ++ part(2, "\x01\x01\xff\x01t\x00\x00"), "malformed UTF-8");
    try expectError(error.Malformed, header ++ part(0, "\x05ab"), "unexpected end");
    // The name section's function names, by index.
    var m = try parse(testing.allocator, header ++ part(0, "\x04name\x01\x08\x02\x00\x01a\x03\x02bc"), .{}, null);
    try testing.expectEqualStrings("a", m.funcName(0).?);
    try testing.expectEqualStrings("bc", m.funcName(3).?);
    try testing.expectEqual(null, m.funcName(1));
    m.deinit();
    // Out of order, an index twice, or cut short: no names, the module still reads.
    inline for (.{ "\x04name\x01\x07\x02\x03\x01a\x00\x01b", "\x04name\x01\x07\x02\x01\x01a\x01\x01b", "\x04name\x01\x09\x02\x00\x01a" }) |content| {
        var n = try parse(testing.allocator, header ++ part(0, content), .{}, null);
        try testing.expectEqual(0, n.func_names.len);
        n.deinit();
    }
}

test "wasm reader: every prefix and byte flip of a real module reads or fails, never panics" {
    for (0..sample.len) |n| {
        if (parse(testing.allocator, sample[0..n], .{}, null)) |m| {
            var mm = m;
            mm.deinit();
            // Only the header alone, or sections that end exactly there, read.
        } else |_| {}
    }
    var buf: [sample.len]u8 = undefined;
    for (0..sample.len) |i| {
        for ([_]u8{ 0x00, 0x7f, 0x80, 0xff, sample[i] ^ 0x01 }) |v| {
            buf = sample.*;
            buf[i] = v;
            if (parse(testing.allocator, &buf, .{}, null)) |m| {
                var mm = m;
                mm.deinit();
            } else |_| {}
        }
    }
}

test "wasm reader: out of memory at each allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var m = try parse(a, sample, .{}, null);
            m.deinit();
        }
    }.run, .{});
}
