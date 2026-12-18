// SPDX-License-Identifier: MIT

//! Code plugins (#234, E43 #229): a plugin's WebAssembly module run by
//! swala's own interpreter (`wasm/`), drawing text into panels.
//!
//! API v1, the module's imports from `swala` (all i32 but `tick`'s time):
//!
//! - `log(ptr, len)`: a line in swala's log, after the plugin's id; at most
//!   `max_log_lines` a second, `max_log_line` bytes each.
//! - `panel_cols(panel) -> cols`, `panel_rows(panel) -> rows`: the size of
//!   one of its panels, in cells (0 for one it hasn't).
//! - `panel_put(panel, col, row, ptr, len, style)`: UTF-8 text into the
//!   panel's grid from a cell, clipped at its edge. `Style`: the theme's
//!   text, muted, accent, error, warning, success.
//! - `panel_clear(panel)`: every cell blank.
//! - `theme_dark() -> 0 or 1`.
//! - `timer(ms)`: `tick` called again in `ms` (at least `min_timer_ms`).
//! - `setting(key_ptr, key_len, out_ptr, out_cap) -> len` (#268): one of
//!   the plugin's settings as JSON written at `out_ptr`, its length
//!   returned; past `out_cap`, the length and nothing written; -1 for a
//!   key it hasn't.
//!
//! Its exports: `init(api_version) -> 0 for ok`, `tick(now_ms: i64)`, and
//! optionally `key(panel, code, mods) -> 1 when taken`, `click(panel,
//! col, row)`, `settings_changed()` (its settings changed: read them
//! again).
//!
//! A module is untrusted: `check` refuses one importing anything else
//! (no WASI: no files, network, processes or documents), or without its
//! exports' types. Each call has `fuel` instructions; a trap or running
//! out stops the plugin for good, its panels saying why (`stopped`), the
//! log too. Started again (turned off and on) it starts fresh.
// ponytail: one memory's worth of text in and out; a plugin reads nothing
// of swala's but its panels' sizes and whether the theme is dark.

const std = @import("std");
const Output = @import("output.zig").Output;
const wasm = @import("wasm/wasm.zig");
const reader = wasm.reader;
const Instance = wasm.Instance;
const ValType = reader.ValType;

const log = std.log.scoped(.plugin);

/// The API version this swala gives.
pub const api_version = 1;
/// Instructions a call may run: about 2 ms of a frame.
pub const fuel = 500_000;
/// The soonest `timer` asks for the next tick: 30 a second.
pub const min_timer_ms = 33;
/// Log lines a second; past it they're counted, then said dropped.
pub const max_log_lines = 20;
/// A log line's bytes, at most.
pub const max_log_line = 200;
/// A panel's cells across and down, at most.
pub const max_cols = 400;
pub const max_rows = 200;

pub const Style = enum(u8) { text, muted, accent, @"error", warning, success };

pub const Cell = struct {
    char: u21 = ' ',
    style: Style = .text,
};

/// A panel's text, a cell per character.
pub const Grid = struct {
    cols: u16 = 0,
    rows: u16 = 0,
    cells: []Cell = &.{},

    /// The text of row `r`, for tests and screen readers.
    pub fn row(g: *const Grid, r: usize, buf: []u8) []const u8 {
        var n: usize = 0;
        for (g.cells[r * g.cols ..][0..g.cols]) |c| {
            const len = std.unicode.utf8CodepointSequenceLength(c.char) catch 1;
            if (n + len > buf.len) break;
            _ = std.unicode.utf8Encode(c.char, buf[n..]) catch {
                buf[n] = '?';
            };
            n += len;
        }
        return std.mem.trimEnd(u8, buf[0..n], " ");
    }
};

const i32_: ValType = .i32;
const Sig = struct { name: []const u8, params: []const ValType, results: []const ValType };

/// API v1's functions, the only imports a module may have.
const imports = [_]Sig{
    .{ .name = "log", .params = &.{ i32_, i32_ }, .results = &.{} },
    .{ .name = "panel_cols", .params = &.{i32_}, .results = &.{i32_} },
    .{ .name = "panel_rows", .params = &.{i32_}, .results = &.{i32_} },
    .{ .name = "panel_put", .params = &.{ i32_, i32_, i32_, i32_, i32_, i32_ }, .results = &.{} },
    .{ .name = "panel_clear", .params = &.{i32_}, .results = &.{} },
    .{ .name = "theme_dark", .params = &.{}, .results = &.{i32_} },
    .{ .name = "timer", .params = &.{i32_}, .results = &.{} },
    .{ .name = "setting", .params = &.{ i32_, i32_, i32_, i32_ }, .results = &.{i32_} },
};

const exports = [_]struct { sig: Sig, required: bool }{
    .{ .sig = .{ .name = "init", .params = &.{i32_}, .results = &.{i32_} }, .required = true },
    .{ .sig = .{ .name = "tick", .params = &.{.i64}, .results = &.{} }, .required = true },
    .{ .sig = .{ .name = "key", .params = &.{ i32_, i32_, i32_ }, .results = &.{i32_} }, .required = false },
    .{ .sig = .{ .name = "click", .params = &.{ i32_, i32_, i32_ }, .results = &.{} }, .required = false },
    .{ .sig = .{ .name = "settings_changed", .params = &.{}, .results = &.{} }, .required = false },
};

fn sigOf(t: reader.FuncType, s: Sig) bool {
    return std.mem.eql(ValType, t.params, s.params) and std.mem.eql(ValType, t.results, s.results);
}

/// Why a module can't be a plugin's code; null when it can.
pub fn check(m: *const reader.Module) ?[]const u8 {
    // Each of API 1's functions at most once: no more imports than it has.
    for (m.imports, 0..) |im, i| {
        for (m.imports[0..i]) |before| if (std.mem.eql(u8, before.name, im.name) and std.mem.eql(u8, before.module, im.module)) return "imports a function twice";
        if (!std.mem.eql(u8, im.module, "swala")) return "imports from outside swala (no WASI)";
        if (im.desc != .func) return "imports something not a function";
        const known = for (imports) |s| {
            if (std.mem.eql(u8, s.name, im.name)) break s;
        } else return "imports a function API 1 hasn't";
        if (!sigOf(m.types[im.desc.func], known)) return "imports an API 1 function with another type";
    }
    for (exports) |want| {
        const index = for (m.exports) |e| {
            if (e.kind == .func and std.mem.eql(u8, e.name, want.sig.name)) break e.index;
        } else if (want.required) return if (want.sig.name[0] == 'i') "no init export" else "no tick export" else continue;
        if (!sigOf(funcType(m, index), want.sig)) return "an export of another type than API 1 says";
    }
    return null;
}

fn funcType(m: *const reader.Module, index: u32) reader.FuncType {
    var n: u32 = 0;
    for (m.imports) |im| if (im.desc == .func) {
        if (n == index) return m.types[im.desc.func];
        n += 1;
    };
    return m.types[m.funcs[index - n]];
}

/// Reads, validates and checks a module; why not, in `why`.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8, why: *[]const u8) !reader.Module {
    var diag: reader.Diagnostics = .{};
    var m = reader.parse(gpa, bytes, .{}, &diag) catch |e| {
        why.* = if (diag.message.len > 0) diag.message else @errorName(e);
        return e;
    };
    errdefer m.deinit();
    wasm.validate.validate(gpa, &m, .{}, &diag) catch |e| {
        why.* = if (diag.message.len > 0) diag.message else @errorName(e);
        return e;
    };
    if (check(&m)) |w| {
        why.* = w;
        return error.NotAPlugin;
    }
    // What would stop it starting before its init runs.
    Instance.checkSegments(gpa, &m) catch |e| {
        why.* = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MemoryOutOfBounds => "a data segment past its memory",
            error.TableOutOfBounds => "an element segment past its table",
            else => @errorName(e),
        };
        return error.NotAPlugin;
    };
    return m;
}

/// One plugin's code, running. Not moved once started: its instance's
/// host functions point at it.
pub const Runner = struct {
    gpa: std.mem.Allocator,
    id: []const u8,
    /// Its log lines go to Output's "Plugin: <id>" too (#361).
    output: ?*Output = null,
    /// The module's bytes, its own copy: `m` borrows from them.
    bytes: []const u8,
    m: reader.Module,
    inst: Instance,
    grids: []Grid,
    /// Why it stopped; null while it runs.
    stopped: ?[]const u8 = null,
    /// When `tick` is due, on the caller's clock; null: not asked.
    due_ms: ?i64 = null,
    /// The clock as of the last call into the plugin.
    now_ms: i64 = 0,
    dark: bool = true,
    /// A grid changed since `changed` was last cleared.
    changed: bool = false,
    log_window_ms: i64 = 0,
    log_lines: u32 = 0,
    log_dropped: u32 = 0,
    stop_buf: [96]u8 = undefined,
    /// Its settings (#268), keys and JSON in `settings_arena`.
    settings: []const SettingJson = &.{},
    settings_arena: ?std.heap.ArenaAllocator = null,

    /// A panel shown as its plugin starts, sized before `init` runs, so
    /// what `init` draws shows.
    pub const Shown = struct { panel: usize, cols: u16, rows: u16 };

    /// A setting's key and its value as JSON (#268).
    pub const SettingJson = struct { key: []const u8, json: []const u8 };

    /// Its settings now (#268): `settings_changed` is called when it has
    /// it.
    pub fn setSettings(r: *Runner, settings: []const SettingJson, now_ms: i64) !void {
        try r.keepSettings(settings);
        if (r.inst.exportedFunc("settings_changed") != null) r.call("settings_changed", &.{}, &.{}, now_ms);
    }

    fn keepSettings(r: *Runner, settings: []const SettingJson) !void {
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copy = try a.alloc(SettingJson, settings.len);
        for (settings, copy) |x, *c| c.* = .{ .key = try a.dupe(u8, x.key), .json = try a.dupe(u8, x.json) };
        if (r.settings_arena) |*old| old.deinit();
        r.settings_arena = arena;
        r.settings = copy;
    }

    /// Starts `bytes` as plugin `id`'s code with `panels` panels: checked,
    /// instantiated, `init` called (with `shown`'s grid sized). A module
    /// refused or an `init` that fails gives an error, `why` saying what.
    pub fn start(gpa: std.mem.Allocator, id: []const u8, bytes: []const u8, panels: usize, shown: ?Shown, now_ms: i64, dark: bool, settings: []const SettingJson, output: ?*Output, why: *[]const u8) !*Runner {
        const r = try gpa.create(Runner);
        errdefer gpa.destroy(r);
        r.* = .{ .gpa = gpa, .id = id, .bytes = &.{}, .m = undefined, .inst = undefined, .grids = &.{}, .now_ms = now_ms, .dark = dark, .log_window_ms = now_ms, .output = output };
        r.bytes = try gpa.dupe(u8, bytes);
        errdefer gpa.free(r.bytes);
        r.m = try load(gpa, r.bytes, why);
        errdefer r.m.deinit();
        r.grids = try gpa.alloc(Grid, panels);
        @memset(r.grids, .{});
        errdefer gpa.free(r.grids);
        errdefer for (r.grids) |g| gpa.free(g.cells);
        if (shown) |sh| if (sh.panel < panels) try r.resize(sh.panel, sh.cols, sh.rows);
        try r.keepSettings(settings);
        errdefer if (r.settings_arena) |*sa| sa.deinit();
        // `check` let through each API 1 function at most once.
        var externs: [imports.len]Instance.Extern = undefined;
        std.debug.assert(r.m.imports.len <= externs.len);
        for (r.m.imports, 0..) |im, i| externs[i] = .{ .func = hostFn(r, im.name) };
        r.inst = Instance.init(gpa, &r.m, externs[0..r.m.imports.len], .{ .fuel = fuel }, null) catch |e| {
            why.* = switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unlinked => "not linked",
                error.Invalid => "its code compiled wrong",
                else => |t| Instance.trapMessage(t),
            };
            return error.NotAPlugin;
        };
        errdefer r.inst.deinit();
        var out: [1]u64 = undefined;
        r.inst.call("init", &.{api_version}, &out) catch |e| {
            why.* = trapWhy(e);
            return error.NotAPlugin;
        };
        if (out[0] != 0) {
            why.* = "its init failed";
            return error.NotAPlugin;
        }
        return r;
    }

    pub fn deinit(r: *Runner) void {
        const gpa = r.gpa;
        for (r.grids) |g| gpa.free(g.cells);
        gpa.free(r.grids);
        r.inst.deinit();
        r.m.deinit();
        if (r.settings_arena) |*sa| sa.deinit();
        gpa.free(r.bytes);
        gpa.destroy(r);
    }

    /// Panel `p`'s size in cells: its grid made again, blank, when it
    /// changes.
    pub fn resize(r: *Runner, p: usize, cols: u16, rows: u16) !void {
        const c = @min(cols, max_cols);
        const h = @min(rows, max_rows);
        const g = &r.grids[p];
        if (g.cols == c and g.rows == h) return;
        const cells = try r.gpa.alloc(Cell, @as(usize, c) * h);
        @memset(cells, .{});
        r.gpa.free(g.cells);
        g.* = .{ .cols = c, .rows = h, .cells = cells };
        r.changed = true;
    }

    /// Calls `tick` when it's due.
    pub fn tick(r: *Runner, now_ms: i64) void {
        const due = r.due_ms orelse return;
        if (r.stopped != null or now_ms < due) return;
        r.due_ms = null;
        r.call("tick", &.{@bitCast(now_ms)}, &.{}, now_ms);
    }

    /// A key for panel `p`; whether the plugin took it.
    pub fn key(r: *Runner, p: usize, code: u32, mods: u32, now_ms: i64) bool {
        if (r.inst.exportedFunc("key") == null) return false;
        var out: [1]u64 = .{0};
        r.call("key", &.{ p, code, mods }, &out, now_ms);
        return @as(u32, @truncate(out[0])) != 0;
    }

    /// A click on panel `p`'s cell.
    pub fn click(r: *Runner, p: usize, col: u16, row: u16, now_ms: i64) void {
        if (r.inst.exportedFunc("click") == null) return;
        r.call("click", &.{ p, col, row }, &.{}, now_ms);
    }

    fn call(r: *Runner, name: []const u8, args: []const u64, out: []u64, now_ms: i64) void {
        if (r.stopped != null) return;
        r.now_ms = now_ms;
        r.inst.call(name, args, out) catch |e| {
            r.stopped = std.fmt.bufPrint(&r.stop_buf, "Stopped: {s}", .{trapWhy(e)}) catch "Stopped";
            r.due_ms = null;
            r.changed = true;
            log.warn("plugin {s}: {s} in {s}; stopped", .{ r.id, trapWhy(e), name });
        };
    }

    fn hostFn(r: *Runner, name: []const u8) Instance.HostFn {
        inline for (imports) |s| if (std.mem.eql(u8, s.name, name)) {
            return .{ .type = .{ .params = s.params, .results = s.results }, .ctx = r, .call = @field(host, s.name) };
        };
        unreachable; // checked
    }
};

fn trapWhy(e: anyerror) []const u8 {
    return switch (e) {
        error.OutOfFuel => "ran too long",
        error.Unreachable, error.MemoryOutOfBounds, error.UndefinedElement, error.TableOutOfBounds, error.UninitializedElement, error.IndirectCallMismatch, error.DivideByZero, error.IntegerOverflow, error.InvalidConversion, error.StackExhausted, error.Host => |t| Instance.trapMessage(t),
        else => @errorName(e),
    };
}

/// API v1, each a `HostFn` with its Runner as context.
const host = struct {
    fn runner(ctx: ?*anyopaque) *Runner {
        return @ptrCast(@alignCast(ctx.?));
    }

    /// swala's work for a call, paid for from the call's fuel as
    /// instructions are: `n` units (a byte read or a cell written).
    fn charge(inst: *Instance, n: usize) Instance.Trap!void {
        if (inst.fuel < n) {
            inst.fuel = 0;
            return error.OutOfFuel;
        }
        inst.fuel -= n;
    }

    fn grid(r: *Runner, p: u64) ?*Grid {
        const i: u32 = @truncate(p);
        return if (i < r.grids.len) &r.grids[i] else null;
    }

    fn log(ctx: ?*anyopaque, inst: *Instance, args: []const u64, _: []u64) Instance.Trap!void {
        const r = runner(ctx);
        const text = try inst.memorySlice(@truncate(args[0]), @truncate(args[1]));
        try charge(inst, @min(text.len, max_log_line));
        if (r.now_ms - r.log_window_ms >= 1000) {
            if (r.log_dropped > 0) std.log.scoped(.plugin).info("{s}: {d} lines dropped", .{ r.id, r.log_dropped });
            r.log_window_ms = r.now_ms;
            r.log_lines = 0;
            r.log_dropped = 0;
        }
        if (r.log_lines == max_log_lines) {
            r.log_dropped += 1;
            return;
        }
        r.log_lines += 1;
        var buf: [max_log_line]u8 = undefined;
        const line = clean(text, &buf);
        std.log.scoped(.plugin).info("{s}: {s}", .{ r.id, line });
        // #361: its own channel too, its words alone.
        if (r.output) |o| {
            var name_buf: [@import("output.zig").max_name]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "Plugin: {s}", .{r.id}) catch name_buf[0..];
            var line_buf: [max_log_line + 1]u8 = undefined;
            @memcpy(line_buf[0..line.len], line);
            line_buf[line.len] = '\n';
            o.append(name, line_buf[0 .. line.len + 1]);
        }
    }

    fn panel_cols(ctx: ?*anyopaque, _: *Instance, args: []const u64, results: []u64) Instance.Trap!void {
        results[0] = if (grid(runner(ctx), args[0])) |g| g.cols else 0;
    }

    fn panel_rows(ctx: ?*anyopaque, _: *Instance, args: []const u64, results: []u64) Instance.Trap!void {
        results[0] = if (grid(runner(ctx), args[0])) |g| g.rows else 0;
    }

    fn panel_put(ctx: ?*anyopaque, inst: *Instance, args: []const u64, _: []u64) Instance.Trap!void {
        const r = runner(ctx);
        const text = try inst.memorySlice(@truncate(args[3]), @truncate(args[4]));
        try charge(inst, text.len);
        const g = grid(r, args[0]) orelse return;
        const col: u32 = @truncate(args[1]);
        const row: u32 = @truncate(args[2]);
        if (row >= g.rows) return;
        const s: u32 = @truncate(args[5]);
        const style: Style = if (s <= @backingInt(Style.success)) @fromBackingInt(@intCast(s)) else .text;
        var c = col;
        var i: usize = 0;
        // Decoded by hand: bytes that aren't UTF-8 are each one U+FFFD.
        while (i < text.len and c < g.cols) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
            var ch: u21 = 0xfffd;
            var step: usize = 1;
            if (len > 0 and i + len <= text.len) {
                if (std.unicode.utf8Decode(text[i..][0..len])) |d| {
                    ch = d;
                    step = len;
                } else |_| {}
            }
            // Control characters drawn as spaces.
            if (ch < 0x20 or (ch >= 0x7f and ch < 0xa0)) ch = ' ';
            g.cells[@as(usize, row) * g.cols + c] = .{ .char = ch, .style = style };
            c += 1;
            i += step;
        }
        r.changed = true;
    }

    fn panel_clear(ctx: ?*anyopaque, inst: *Instance, args: []const u64, _: []u64) Instance.Trap!void {
        const r = runner(ctx);
        const g = grid(r, args[0]) orelse return;
        try charge(inst, g.cells.len);
        @memset(g.cells, .{});
        r.changed = true;
    }

    fn setting(ctx: ?*anyopaque, inst: *Instance, args: []const u64, results: []u64) Instance.Trap!void {
        const r = runner(ctx);
        const key = try inst.memorySlice(@truncate(args[0]), @truncate(args[1]));
        try charge(inst, key.len);
        const json = for (r.settings) |st| {
            if (std.mem.eql(u8, st.key, key)) break st.json;
        } else {
            results[0] = @as(u32, @bitCast(@as(i32, -1)));
            return;
        };
        const cap: u32 = @truncate(args[3]);
        if (json.len <= cap) {
            const out = try inst.memorySlice(@truncate(args[2]), @intCast(json.len));
            try charge(inst, json.len);
            @memcpy(out, json);
        }
        results[0] = @intCast(json.len);
    }

    fn theme_dark(ctx: ?*anyopaque, _: *Instance, _: []const u64, results: []u64) Instance.Trap!void {
        results[0] = @intFromBool(runner(ctx).dark);
    }

    fn timer(ctx: ?*anyopaque, _: *Instance, args: []const u64, _: []u64) Instance.Trap!void {
        const r = runner(ctx);
        const ms: u32 = @truncate(args[0]);
        r.due_ms = r.now_ms + @max(ms, min_timer_ms);
    }
};

/// `text` as one line of UTF-8 for the log: control characters as `?`,
/// cut at `buf`'s size.
fn clean(text: []const u8, buf: []u8) []const u8 {
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    const ok = std.unicode.utf8ValidateSlice(buf[0..n]);
    for (buf[0..n]) |*c| if (c.* < 0x20 or c.* == 0x7f or (!ok and c.* >= 0x80)) {
        c.* = '?';
    };
    return buf[0..n];
}

const testing = std.testing;

fn started(bytes: []const u8) !*Runner {
    var why: []const u8 = "";
    const r = try Runner.start(testing.allocator, "test", bytes, 1, null, 0, true, &.{}, null, &why);
    try r.resize(0, 30, 3);
    return r;
}

test "code plugin: a plugin draws into its panel when it ticks" {
    const r = try started(@embedFile("testdata/plugins/draw.wasm"));
    defer r.deinit();
    // init asked for a tick in 100 ms: not before.
    try testing.expectEqual(100, r.due_ms);
    r.tick(99);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("", r.grids[0].row(0, &buf));
    r.changed = false;
    r.tick(100);
    try testing.expect(r.changed);
    try testing.expectEqualStrings("tick 0001 cols 030 dark 1", r.grids[0].row(0, &buf));
    try testing.expectEqual(Style.accent, r.grids[0].cells[0].style);
    // "éxyz" from two cells before the edge: clipped there.
    try testing.expectEqualStrings("                            éx", r.grids[0].row(2, &buf));
    try testing.expectEqual(Style.success, r.grids[0].cells[2 * 30 + 28].style);
    try testing.expectEqual(200, r.due_ms);
    r.dark = false;
    r.tick(200);
    try testing.expectEqualStrings("tick 0002 cols 030 dark 0", r.grids[0].row(0, &buf));
}

test "code plugin (#268): it reads its settings at init and again when they change" {
    var why: []const u8 = "";
    const kind = [_]Runner.SettingJson{.{ .key = "pets.kind", .json = "\"cat\"" }};
    const r = try Runner.start(testing.allocator, "pets", @embedFile("testdata/plugins/settings.wasm"), 1, .{ .panel = 0, .cols = 30, .rows = 3 }, 0, true, &kind, null, &why);
    defer r.deinit();
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("\"cat\"", std.mem.trimEnd(u8, r.grids[0].row(0, &buf), " "));
    // -1 for a key it hasn't; the length, nothing written, for a buffer too small.
    try testing.expectEqualStrings("missing y short y", std.mem.trimEnd(u8, r.grids[0].row(1, &buf), " "));
    const dog = [_]Runner.SettingJson{.{ .key = "pets.kind", .json = "\"dog\"" }};
    try r.setSettings(&dog, 10);
    try testing.expectEqualStrings("\"dog\"", std.mem.trimEnd(u8, r.grids[0].row(0, &buf), " "));
}

test "code plugin: the runner keeps its own copy of the module" {
    const gpa = testing.allocator;
    const bytes = try gpa.dupe(u8, @embedFile("testdata/plugins/draw.wasm"));
    var why: []const u8 = "";
    const r = try Runner.start(gpa, "test", bytes, 1, null, 0, true, &.{}, null, &why);
    defer r.deinit();
    @memset(bytes, 0xaa);
    gpa.free(bytes);
    try r.resize(0, 30, 3);
    r.tick(100);
    try testing.expect(r.stopped == null);
    var buf: [64]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, r.grids[0].row(0, &buf), "tick 0001"));
}

test "code plugin: keys and clicks" {
    const r = try started(@embedFile("testdata/plugins/draw.wasm"));
    defer r.deinit();
    r.tick(100);
    try testing.expect(!r.key(0, 'x', 0, 110));
    var buf: [128]u8 = undefined;
    try testing.expect(r.grids[0].row(0, &buf).len > 0);
    try testing.expect(r.key(0, 'q', 0, 120));
    try testing.expectEqualStrings("", r.grids[0].row(0, &buf));
    r.click(0, 3, 1, 130);
    try testing.expectEqualStrings("   *", r.grids[0].row(1, &buf));
    try testing.expectEqual(Style.@"error", r.grids[0].cells[30 + 3].style);
    // Another panel than it has: nothing drawn, nothing broken.
    r.click(7, 5, 1, 140);
    try testing.expectEqualStrings("   *", r.grids[0].row(1, &buf));
    try testing.expect(r.stopped == null);
}

test "code plugin: one that runs too long is stopped, and starts fresh" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // stopping warns
    const bytes = @embedFile("testdata/plugins/spin.wasm");
    const r = try started(bytes);
    try testing.expectEqual(min_timer_ms, r.due_ms);
    r.tick(min_timer_ms);
    try testing.expectEqualStrings("Stopped: ran too long", r.stopped.?);
    try testing.expectEqual(null, r.due_ms);
    // Stopped: nothing runs again.
    r.tick(1000);
    try testing.expect(!r.key(0, 'q', 0, 1000));
    r.deinit();
    // Turned off and on: a new runner, running.
    const again = try started(bytes);
    defer again.deinit();
    try testing.expect(again.stopped == null);
}

test "code plugin: reading outside its memory through swala traps it" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // stopping warns
    const r = try started(@embedFile("testdata/plugins/draw.wasm"));
    defer r.deinit();
    r.call("bad_put", &.{}, &.{}, 10);
    try testing.expectEqualStrings("Stopped: out of bounds memory access", r.stopped.?);
    // No tick asked any more, and nothing runs: a click draws nothing.
    try testing.expectEqual(null, r.due_ms);
    r.click(0, 0, 0, 20);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", r.grids[0].row(0, &buf));
}

test "code plugin: API 1 at its edges" {
    const r = try started(@embedFile("testdata/plugins/draw.wasm"));
    defer r.deinit();
    var none: [0]u64 = undefined;
    // timer asks no sooner than min_timer_ms.
    r.now_ms = 1000;
    try host.timer(r, &r.inst, &.{5}, &none);
    try testing.expectEqual(1000 + min_timer_ms, r.due_ms);
    // Text put through memory: control characters as spaces, bytes that
    // aren't UTF-8 as U+FFFD, an unknown style the theme's text, a row
    // past the last one ignored.
    @memcpy(r.inst.memory[0..4], "a\x01b\xff");
    try host.panel_put(r, &r.inst, &.{ 0, 0, 1, 0, 4, 99 }, &none);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a b\u{fffd}", r.grids[0].row(1, &buf));
    try testing.expectEqual(Style.text, r.grids[0].cells[30].style);
    try host.panel_put(r, &r.inst, &.{ 0, 0, 3, 0, 4, 0 }, &none);
    try host.panel_put(r, &r.inst, &.{ 0, 0, 0xffff_ffff, 0, 4, 0 }, &none);
    // theme_dark follows the runner; another panel's size is 0.
    var out: [1]u64 = undefined;
    try host.theme_dark(r, &r.inst, &.{}, &out);
    try testing.expectEqual(1, out[0]);
    r.dark = false;
    try host.theme_dark(r, &r.inst, &.{}, &out);
    try testing.expectEqual(0, out[0]);
    try host.panel_cols(r, &r.inst, &.{1}, &out);
    try testing.expectEqual(0, out[0]);
}

test "code plugin: an init that fails, refused" {
    // init returns 1; tick does nothing.
    const bytes = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x0a\x02\x60\x01\x7f\x01\x7f\x60\x01\x7e\x00" ++ "\x03\x03\x02\x00\x01" ++
        "\x07\x0f\x02\x04init\x00\x00\x04tick\x00\x01" ++
        "\x0a\x09\x02\x04\x00\x41\x01\x0b\x02\x00\x0b";
    var why: []const u8 = "";
    try testing.expectError(error.NotAPlugin, Runner.start(testing.allocator, "t", bytes, 1, null, 0, true, &.{}, null, &why));
    try testing.expectEqualStrings("its init failed", why);
}

/// A module of one function importing `swala.<name>` of type `ty`, with
/// init and tick exports or not.
inline fn importing(comptime module: []const u8, comptime name: []const u8, comptime ty: []const u8) []const u8 {
    const imp = [_]u8{ 1, module.len } ++ module ++ [_]u8{name.len} ++ name ++ "\x00\x00";
    const types = "\x02" ++ ty ++ "\x60\x01\x7f\x01\x7f";
    return "\x00asm\x01\x00\x00\x00" ++
        [_]u8{ 1, types.len } ++ types ++
        [_]u8{ 2, imp.len } ++ imp;
}

test "code plugin: check refuses what API 1 doesn't give" {
    var why: []const u8 = "";
    const cases = [_]struct { bytes: []const u8, why: []const u8 }{
        .{ .bytes = importing("swala", "open", "\x60\x00\x00"), .why = "a function API 1 hasn't" },
        .{ .bytes = importing("wasi_snapshot_preview1", "fd_write", "\x60\x00\x00"), .why = "outside swala" },
        .{ .bytes = importing("swala", "timer", "\x60\x00\x00"), .why = "another type" },
        .{ .bytes = importing("swala", "timer", "\x60\x01\x7f\x00"), .why = "no init" },
        // init exported with no parameter.
        .{ .bytes = "\x00asm\x01\x00\x00\x00\x01\x09\x02\x60\x00\x01\x7f\x60\x01\x7e\x00\x03\x03\x02\x00\x01\x07\x0f\x02\x04init\x00\x00\x04tick\x00\x01\x0a\x09\x02\x04\x00\x41\x00\x0b\x02\x00\x0b", .why = "another type" },
    };
    for (cases) |c| {
        try testing.expectError(error.NotAPlugin, load(testing.allocator, c.bytes, &why));
        if (std.mem.indexOf(u8, why, c.why) == null) {
            std.debug.print("why: {s}, wanted {s}\n", .{ why, c.why });
            return error.TestUnexpectedResult;
        }
    }
    // Not WebAssembly at all.
    try testing.expectError(error.Malformed, load(testing.allocator, "not wasm", &why));
    var ok = try load(testing.allocator, @embedFile("testdata/plugins/draw.wasm"), &why);
    ok.deinit();
}

test "code plugin: a module importing a function twice is refused, past 16 too" {
    // 17 imports of swala.timer: one type, then the import section.
    const n = 17;
    const one = "\x05swala\x05timer\x00\x00";
    const body = comptime blk: {
        var b: []const u8 = &.{n};
        for (0..n) |_| b = b ++ one;
        break :blk b;
    };
    const bytes = "\x00asm\x01\x00\x00\x00\x01\x05\x01\x60\x01\x7f\x00" ++ [_]u8{ 2, body.len, 1 } ++ body;
    var why: []const u8 = "";
    try testing.expectError(error.NotAPlugin, Runner.start(testing.allocator, "t", bytes, 1, null, 0, true, &.{}, null, &why));
    try testing.expectEqualStrings("imports a function twice", why);
}

test "code plugin: swala's work for a call is paid for in fuel" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    const r = try started(@embedFile("testdata/plugins/draw.wasm"));
    defer r.deinit();
    try r.resize(0, max_cols, max_rows);
    var none: [0]u64 = undefined;
    r.inst.fuel = 1_000_000;
    try host.panel_clear(r, &r.inst, &.{0}, &none);
    try testing.expect(r.inst.fuel < 1_000_000);
    // A cell a unit: exactly enough clears it, a unit short doesn't.
    r.inst.fuel = max_cols * max_rows;
    try host.panel_clear(r, &r.inst, &.{0}, &none);
    try testing.expectEqual(0, r.inst.fuel);
    r.inst.fuel = max_cols * max_rows - 1;
    try testing.expectError(error.OutOfFuel, host.panel_clear(r, &r.inst, &.{0}, &none));
    r.inst.fuel = 100;
    try testing.expectError(error.OutOfFuel, host.panel_clear(r, &r.inst, &.{0}, &none));
    // So does putting a long text, and logging one.
    r.inst.fuel = 100;
    try testing.expectError(error.OutOfFuel, host.panel_put(r, &r.inst, &.{ 0, 0, 0, 0, 4096, 0 }, &none));
    r.inst.fuel = 10;
    try testing.expectError(error.OutOfFuel, host.log(r, &r.inst, &.{ 0, 200 }, &none));
}

test "code plugin: log lines cleaned and rate-limited" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("a?b", clean("a\nb", &buf));
    try testing.expectEqualStrings("12345678", clean("123456789", &buf));
    try testing.expectEqualStrings("??", clean("\xff\xfe", &buf));
    const r = try started(@embedFile("testdata/plugins/draw.wasm"));
    defer r.deinit();
    // init logged once; the rest of the second's lines then dropped.
    try testing.expectEqual(1, r.log_lines);
    r.log_lines = max_log_lines;
    var out: [0]u64 = undefined;
    try host.log(r, &r.inst, &.{ 0, 1 }, &out);
    try testing.expectEqual(1, r.log_dropped);
    r.now_ms = 2000;
    try host.log(r, &r.inst, &.{ 0, 1 }, &out);
    try testing.expectEqual(1, r.log_lines);
    try testing.expectEqual(0, r.log_dropped);
}

test "code plugin: its log lines in Output's \"Plugin: <id>\" channel too (#361)" {
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var out: Output = .init(testing.allocator);
    defer out.deinit();
    var why: []const u8 = "";
    const r = try Runner.start(testing.allocator, "draw", @embedFile("testdata/plugins/draw.wasm"), 1, null, 0, true, &.{}, &out, &why);
    defer r.deinit();
    const got = (try out.read(testing.allocator, "Plugin: draw")) orelse return error.TestNoChannel;
    defer testing.allocator.free(got.text);
    try testing.expectEqual(1, std.mem.count(u8, got.text, "\n"));
}

test "code plugin: out of memory at each allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var why: []const u8 = "";
            const r = try Runner.start(a, "test", @embedFile("testdata/plugins/draw.wasm"), 1, .{ .panel = 0, .cols = 20, .rows = 4 }, 0, true, &.{}, null, &why);
            defer r.deinit();
            try r.resize(0, 10, 2);
            r.tick(100);
        }
    }.run, .{});
}
