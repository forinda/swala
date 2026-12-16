// SPDX-License-Identifier: MIT

//! The WebAssembly spec test suite (https://github.com/WebAssembly/spec,
//! test/core at `wg-2.0`), run against the reader, the validator and the
//! interpreter. Its `.wast` scripts were converted once by wabt's
//! `wast2json` into JSON commands and `.wasm` modules, packed in
//! `testdata/spec/spec.tar.gz` (`testdata/spec/SOURCE.txt` says how).
//!
//! Every command is run: `module`, `register`, `action`, `assert_return`,
//! `assert_trap`, `assert_exhaustion`, `assert_invalid`,
//! `assert_malformed`, `assert_unlinkable`, `assert_uninstantiable`.
//! What Lime 1 leaves out is skipped, and counted: a module refused as
//! `Unsupported` (with the commands that use it), one importing a memory,
//! a table or a mutable global, text-format modules, reference values.
//! Anything else that differs from the spec fails the test, every
//! difference listed.

const std = @import("std");
const reader = @import("reader.zig");
const validate = @import("validate.zig");
const Instance = @import("Instance.zig");
const ValType = reader.ValType;
const Value = std.json.Value;

const testing = std.testing;

const Counts = struct {
    passed: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
};

/// A module of the script, instantiated.
const Loaded = struct {
    m: *reader.Module,
    inst: *Instance,
};

/// A function another instance exports, as an import.
const Forward = struct {
    inst: *Instance,
    index: u32,

    fn call(ctx: ?*anyopaque, _: *Instance, args: []const u64, results: []u64) Instance.Trap!void {
        const f: *Forward = @ptrCast(@alignCast(ctx.?));
        f.inst.callIndex(f.index, args, results) catch |e| return switch (e) {
            error.BadCall => error.Host,
            else => |t| t,
        };
    }
};

fn nothing(_: ?*anyopaque, _: *Instance, _: []const u64, _: []u64) Instance.Trap!void {}

const Script = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    files: *const std.StringHashMapUnmanaged([]const u8),
    dir: []const u8,
    name: []const u8,
    counts: *Counts,
    loaded: std.ArrayList(Loaded) = .empty,
    /// The last module, null when it was skipped or failed.
    current: ?Loaded = null,
    named: std.StringHashMapUnmanaged(?Loaded) = .empty,
    /// Registered names; null for a module that was skipped.
    registered: std.StringHashMapUnmanaged(?Loaded) = .empty,
    /// Instances whose state a skipped module would have changed (a table
    /// or memory it imports), or that import from such: their commands
    /// are skipped.
    stale: std.AutoHashMapUnmanaged(*Instance, void) = .empty,
    /// The instances each one imports from: stale when any of them is.
    deps: std.AutoHashMapUnmanaged(*Instance, []const *Instance) = .empty,
    diag: reader.Diagnostics = .{},

    fn deinit(s: *Script) void {
        for (s.loaded.items) |l| {
            l.inst.deinit();
            l.m.deinit();
        }
        s.loaded.deinit(s.gpa);
    }

    fn fail(s: *Script, line: i64, comptime fmt: []const u8, args: anytype) void {
        s.counts.failed += 1;
        std.debug.print("{s}.wast:{d}: " ++ fmt ++ "\n", .{ s.name, line } ++ args);
    }

    fn file(s: *Script, name: []const u8) ?[]const u8 {
        const path = std.fmt.allocPrint(s.arena, "{s}/{s}", .{ s.dir, name }) catch return null;
        return s.files.get(path);
    }

    const Outcome = union(enum) {
        loaded: Loaded,
        /// Out of Lime 1, or an import of what instances don't take.
        skipped,
        refused: anyerror,
    };

    /// Reads, validates and instantiates a module of the script.
    fn load(s: *Script, name: []const u8) !Outcome {
        const bytes = s.file(name) orelse return error.MissingFile;
        const m = try s.arena.create(reader.Module);
        m.* = reader.parse(s.gpa, bytes, .{}, null) catch |e| return if (e == error.Unsupported) .skipped else .{ .refused = e };
        validate.validate(s.gpa, m, .{}, &s.diag) catch |e| {
            m.deinit();
            return if (e == error.Unsupported) .skipped else .{ .refused = e };
        };
        const externs = try s.arena.alloc(Instance.Extern, m.imports.len);
        var deps: std.ArrayList(*Instance) = .empty;
        for (m.imports) |im| {
            const from = s.registered.get(im.module) orelse continue;
            const l = from orelse {
                // From a module that was skipped: skipped too.
                m.deinit();
                return .skipped;
            };
            try deps.append(s.arena, l.inst);
        }
        for (m.imports) |im| {
            const shared = switch (im.desc) {
                .memory, .table => true,
                .global => |g| g.mutable,
                .func => false,
            };
            if (!shared) continue;
            // Sharing state instances don't take: whose state it is goes stale.
            if (s.registered.get(im.module)) |from| if (from) |l| try s.stale.put(s.arena, l.inst, {});
            m.deinit();
            return .skipped;
        }
        for (m.imports, externs) |im, *ex| {
            // Nothing by that name: no instance.
            ex.* = s.resolve(im) orelse {
                m.deinit();
                return .{ .refused = error.Unlinked };
            };
        }
        const inst = try s.arena.create(Instance);
        inst.* = Instance.init(s.gpa, m, externs, .{}, null) catch |e| {
            m.deinit();
            return .{ .refused = e };
        };
        const l: Loaded = .{ .m = m, .inst = inst };
        try s.loaded.append(s.gpa, l);
        try s.deps.put(s.arena, inst, deps.items);
        return .{ .loaded = l };
    }

    /// What an import names: spectest's, or a registered module's export.
    fn resolve(s: *Script, im: reader.Import) ?Instance.Extern {
        if (std.mem.eql(u8, im.module, "spectest")) {
            const Spec = struct { name: []const u8, ext: Instance.Extern };
            const i32_: ValType = .i32;
            const i64_: ValType = .i64;
            const f32_: ValType = .f32;
            const f64_: ValType = .f64;
            const fns = [_]Spec{
                .{ .name = "print", .ext = .{ .func = .{ .type = .{ .params = &.{}, .results = &.{} }, .call = nothing } } },
                .{ .name = "print_i32", .ext = .{ .func = .{ .type = .{ .params = &.{i32_}, .results = &.{} }, .call = nothing } } },
                .{ .name = "print_i64", .ext = .{ .func = .{ .type = .{ .params = &.{i64_}, .results = &.{} }, .call = nothing } } },
                .{ .name = "print_f32", .ext = .{ .func = .{ .type = .{ .params = &.{f32_}, .results = &.{} }, .call = nothing } } },
                .{ .name = "print_f64", .ext = .{ .func = .{ .type = .{ .params = &.{f64_}, .results = &.{} }, .call = nothing } } },
                .{ .name = "print_i32_f32", .ext = .{ .func = .{ .type = .{ .params = &.{ i32_, f32_ }, .results = &.{} }, .call = nothing } } },
                .{ .name = "print_f64_f64", .ext = .{ .func = .{ .type = .{ .params = &.{ f64_, f64_ }, .results = &.{} }, .call = nothing } } },
                .{ .name = "global_i32", .ext = .{ .global = .{ .type = .i32, .value = 666 } } },
                .{ .name = "global_i64", .ext = .{ .global = .{ .type = .i64, .value = 666 } } },
                .{ .name = "global_f32", .ext = .{ .global = .{ .type = .f32, .value = Instance.encode(f32, 666.6) } } },
                .{ .name = "global_f64", .ext = .{ .global = .{ .type = .f64, .value = Instance.encode(f64, 666.6) } } },
            };
            for (fns) |f| if (std.mem.eql(u8, f.name, im.name)) return f.ext;
            return null;
        }
        const l = (s.registered.get(im.module) orelse return null) orelse return null;
        for (l.m.exports) |e| {
            if (!std.mem.eql(u8, e.name, im.name)) continue;
            return switch (e.kind) {
                .func => blk: {
                    const fwd = s.arena.create(Forward) catch return null;
                    fwd.* = .{ .inst = l.inst, .index = e.index };
                    break :blk .{ .func = .{ .type = l.inst.funcType(e.index), .ctx = fwd, .call = Forward.call } };
                },
                .global => .{ .global = .{ .type = globalType(l, e.index).type, .mutable = globalType(l, e.index).mutable, .value = l.inst.globals[e.index] } },
                else => null,
            };
        }
        return null;
    }

    fn target(s: *Script, action: Value) ?Loaded {
        const l = (if (action.object.get("module")) |name| s.named.get(name.string) orelse null else s.current) orelse return null;
        return if (s.isStale(l.inst)) null else l;
    }

    fn isStale(s: *Script, inst: *Instance) bool {
        if (s.stale.contains(inst)) return true;
        for (s.deps.get(inst) orelse &.{}) |d| if (s.isStale(d)) return true;
        return false;
    }

    const Result = union(enum) {
        values: []u64,
        trapped: anyerror,
        skipped,
    };

    fn act(s: *Script, action: Value) !Result {
        const l = s.target(action) orelse return .skipped;
        const field = action.object.get("field").?.string;
        if (std.mem.eql(u8, action.object.get("type").?.string, "get")) {
            for (l.m.exports) |e| if (e.kind == .global and std.mem.eql(u8, e.name, field)) {
                const out = try s.arena.alloc(u64, 1);
                out[0] = l.inst.globals[e.index];
                return .{ .values = out };
            };
            return error.NoSuchGlobal;
        }
        const args_json = action.object.get("args").?.array.items;
        const args = try s.arena.alloc(u64, args_json.len);
        for (args_json, args) |a, *v| v.* = value(a) orelse return .skipped;
        const index = l.inst.exportedFunc(field) orelse return error.NoSuchFunction;
        const out = try s.arena.alloc(u64, l.inst.funcType(index).results.len);
        l.inst.callIndex(index, args, out) catch |e| return .{ .trapped = e };
        return .{ .values = out };
    }

    fn command(s: *Script, c: Value) !void {
        const o = c.object;
        const kind = o.get("type").?.string;
        const line = o.get("line").?.integer;
        if (std.mem.eql(u8, kind, "module")) {
            s.current = null;
            switch (try s.load(o.get("filename").?.string)) {
                .loaded => |l| {
                    s.current = l;
                    s.counts.passed += 1;
                },
                .skipped => s.counts.skipped += 1,
                .refused => |e| s.fail(line, "module refused: {t} at {d}: {s}", .{ e, s.diag.offset, s.diag.message }),
            }
            if (o.get("name")) |n| try s.named.put(s.arena, n.string, s.current);
        } else if (std.mem.eql(u8, kind, "register")) {
            const l = if (o.get("name")) |n| s.named.get(n.string) orelse null else s.current;
            try s.registered.put(s.arena, o.get("as").?.string, l);
        } else if (std.mem.eql(u8, kind, "action")) {
            switch (try s.act(o.get("action").?)) {
                .values => s.counts.passed += 1,
                .skipped => s.counts.skipped += 1,
                .trapped => |e| s.fail(line, "action trapped: {t}", .{e}),
            }
        } else if (std.mem.eql(u8, kind, "assert_return")) {
            switch (try s.act(o.get("action").?)) {
                .skipped => s.counts.skipped += 1,
                .trapped => |e| s.fail(line, "trapped: {t}", .{e}),
                .values => |got| {
                    const want = o.get("expected").?.array.items;
                    if (want.len != got.len) return s.fail(line, "{d} results, wanted {d}", .{ got.len, want.len });
                    for (want, got) |w, g| switch (matches(w, g)) {
                        .yes => {},
                        .skip => {
                            s.counts.skipped += 1;
                            return;
                        },
                        .no => return s.fail(line, "got 0x{x}, wanted {s} {s}", .{ g, w.object.get("type").?.string, w.object.get("value").?.string }),
                    };
                    s.counts.passed += 1;
                },
            }
        } else if (std.mem.eql(u8, kind, "assert_trap") or std.mem.eql(u8, kind, "assert_exhaustion")) {
            const text = o.get("text").?.string;
            switch (try s.act(o.get("action").?)) {
                .skipped => s.counts.skipped += 1,
                .values => s.fail(line, "no trap, wanted \"{s}\"", .{text}),
                .trapped => |e| s.checkTrap(line, e, text),
            }
        } else if (std.mem.eql(u8, kind, "assert_uninstantiable")) {
            const text = o.get("text").?.string;
            switch (try s.load(o.get("filename").?.string)) {
                .loaded => s.fail(line, "instantiated, wanted \"{s}\"", .{text}),
                .skipped => s.counts.skipped += 1,
                .refused => |e| s.checkTrap(line, e, text),
            }
        } else if (std.mem.eql(u8, kind, "assert_unlinkable")) {
            switch (try s.load(o.get("filename").?.string)) {
                .loaded => s.fail(line, "linked, wanted \"{s}\"", .{o.get("text").?.string}),
                .skipped => s.counts.skipped += 1,
                .refused => |e| if (e == error.Unlinked) {
                    s.counts.passed += 1;
                } else s.fail(line, "{t}, wanted Unlinked", .{e}),
            }
        } else if (std.mem.eql(u8, kind, "assert_invalid") or std.mem.eql(u8, kind, "assert_malformed")) {
            if (!std.mem.eql(u8, o.get("module_type").?.string, "binary")) {
                s.counts.skipped += 1;
                return;
            }
            const want: anyerror = if (kind[7] == 'i') error.Invalid else error.Malformed;
            const bytes = s.file(o.get("filename").?.string) orelse return error.MissingFile;
            var m = reader.parse(s.gpa, bytes, .{}, null) catch |e| return s.refusal(line, e, want, o.get("text").?.string);
            defer m.deinit();
            validate.validate(s.gpa, &m, .{}, null) catch |e| return s.refusal(line, e, want, o.get("text").?.string);
            s.fail(line, "accepted, wanted {t} \"{s}\"", .{ want, o.get("text").?.string });
        } else {
            return error.UnknownCommand;
        }
    }

    fn refusal(s: *Script, line: i64, got: anyerror, want: anyerror, text: []const u8) void {
        if (got == error.Unsupported) {
            s.counts.skipped += 1;
        } else if (got == want) {
            s.counts.passed += 1;
        } else s.fail(line, "{t}, wanted {t} \"{s}\"", .{ got, want, text });
    }

    fn checkTrap(s: *Script, line: i64, e: anyerror, text: []const u8) void {
        const msg = trapText(e) orelse return s.fail(line, "{t}, wanted trap \"{s}\"", .{ e, text });
        if (std.mem.startsWith(u8, text, msg)) {
            s.counts.passed += 1;
        } else s.fail(line, "trap \"{s}\", wanted \"{s}\"", .{ msg, text });
    }
};

fn trapText(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.Unreachable, error.MemoryOutOfBounds, error.UndefinedElement, error.TableOutOfBounds, error.UninitializedElement, error.IndirectCallMismatch, error.DivideByZero, error.IntegerOverflow, error.InvalidConversion, error.StackExhausted, error.OutOfFuel, error.Host => |t| Instance.trapMessage(t),
        else => null,
    };
}

fn globalType(l: Loaded, index: u32) reader.GlobalType {
    var n: u32 = 0;
    for (l.m.imports) |im| if (im.desc == .global) {
        if (n == index) return im.desc.global;
        n += 1;
    };
    return l.m.globals[index - n].type;
}

/// An argument's slot; null for reference values.
fn value(v: Value) ?u64 {
    const t = v.object.get("type").?.string;
    if (std.mem.endsWith(u8, t, "ref")) return null;
    return std.fmt.parseInt(u64, v.object.get("value").?.string, 10) catch null;
}

fn matches(want: Value, got: u64) enum { yes, no, skip } {
    const t = want.object.get("type").?.string;
    if (std.mem.endsWith(u8, t, "ref")) return .skip;
    const text = want.object.get("value").?.string;
    const wide = std.mem.eql(u8, t, "i64") or std.mem.eql(u8, t, "f64");
    const g = if (wide) got else got & 0xffff_ffff;
    if (std.mem.startsWith(u8, text, "nan:")) {
        const canonical = std.mem.eql(u8, text, "nan:canonical");
        if (wide) {
            const payload = g & 0x000f_ffff_ffff_ffff;
            const nan = g & 0x7ff0_0000_0000_0000 == 0x7ff0_0000_0000_0000 and payload != 0;
            const quiet = payload & 0x0008_0000_0000_0000 != 0;
            return if (nan and quiet and (!canonical or payload == 0x0008_0000_0000_0000)) .yes else .no;
        }
        const payload = g & 0x007f_ffff;
        const nan = g & 0x7f80_0000 == 0x7f80_0000 and payload != 0;
        const quiet = payload & 0x0040_0000 != 0;
        return if (nan and quiet and (!canonical or payload == 0x0040_0000)) .yes else .no;
    }
    const w = std.fmt.parseInt(u64, text, 10) catch return .no;
    return if (w == g) .yes else .no;
}

test "wasm spec: the core test suite" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Unpacked into memory: every file by its path.
    var in: std.Io.Reader = .fixed(@embedFile("testdata/spec/spec.tar.gz"));
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gz: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    var name_buf: [256]u8 = undefined;
    var link_buf: [256]u8 = undefined;
    var it: std.tar.Iterator = .init(&gz.reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    var files: std.StringHashMapUnmanaged([]const u8) = .empty;
    var scripts: std.ArrayList([]const u8) = .empty;
    while (try it.next()) |f| {
        if (f.kind != .file) continue;
        const name = try arena.dupe(u8, std.mem.trimStart(u8, f.name, "./"));
        var w: std.Io.Writer.Allocating = .init(arena);
        try it.streamRemaining(f, &w.writer);
        try files.put(arena, name, w.written());
        if (std.mem.endsWith(u8, name, ".json")) try scripts.append(arena, name);
    }
    try testing.expect(scripts.items.len > 80);

    var counts: Counts = .{};
    for (scripts.items) |path| {
        const parsed = try std.json.parseFromSliceLeaky(Value, arena, files.get(path).?, .{});
        const dir = std.fs.path.dirname(path) orelse "";
        var s: Script = .{ .gpa = gpa, .arena = arena, .files = &files, .dir = dir, .name = std.fs.path.stem(path), .counts = &counts };
        defer s.deinit();
        for (parsed.object.get("commands").?.array.items) |c| try s.command(c);
    }
    if (counts.failed > 0) {
        std.debug.print("spec: {d} passed, {d} skipped, {d} failed\n", .{ counts.passed, counts.skipped, counts.failed });
        return error.TestUnexpectedResult;
    }
    // 23,687 passed and 4,310 skipped when written: fewer passing, or more
    // skipped, is a change to look at.
    try testing.expect(counts.passed >= 23_687);
    try testing.expect(counts.skipped <= 4_310);
}
