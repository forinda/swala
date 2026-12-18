// SPDX-License-Identifier: MIT

//! Plugin panels (#235): the panels a code plugin contributes
//! (`contributes.wasm.panels`, #234), shown one at a time in the bottom
//! panel area above Problems, its title over its grid of text drawn in the
//! editor's mono face and the theme's colors.
//!
//! A panel is shown from the activity bar (a button per panel) or the
//! palette ("Show <Title>"). Its plugin starts the first time one of its
//! panels shows (`code_plugin.Runner`), and ticks only while one shows (a
//! frame is built only while the window is mapped); under reduced motion
//! at most once a second. Keys and clicks on the grid go to the plugin;
//! Escape gives the text the keys back, and a key the keymap binds stays
//! swala's (`View.takeEvents`). A plugin that stops says why in its panel.
//! Turned off (`plugins.disabled`), its runner goes; on again, it starts
//! fresh.
//!
//! For screen readers the panel is a `tab_panel` named by its title, its
//! grid a read-only `document` holding the grid's text.
// ponytail: one panel shown at a time, over the editor's width, not tabs
// shared with Problems; a frame for a window covered by others still
// ticks (zui doesn't say when a window is hidden).

const std = @import("std");
const zui = @import("zui");
const plugin = @import("../plugin.zig");
const code_plugin = @import("../code_plugin.zig");

const log = std.log.scoped(.plugin);

/// A panel of an enabled plugin; its strings borrowed from the plugin set,
/// which lives as long as swala.
pub const Panel = struct {
    plugin: []const u8,
    module: []const u8,
    /// Where in `module` the path inside the plugin's folder starts.
    module_from: usize = 0,
    /// Its index among its plugin's panels: what the plugin calls it.
    index: u32,
    title: []const u8,
};

/// A plugin's code, once one of its panels has shown.
pub const Slot = struct {
    plugin: []const u8,
    /// The module it started from (owned) and its plugin's panel count
    /// then: another copy of the plugin (the user's gone, the
    /// distribution's in use) is other code, started fresh.
    // ponytail: compared by path, not bytes: a module rebuilt in place
    // keeps running until swala starts again; its hash kept here would
    // restart it on `reload_plugins`.
    module: []u8 = &.{},
    panels: usize = 0,
    runner: ?*code_plugin.Runner = null,
    /// Why it couldn't start ("Not started: …"); null once it has.
    failed: ?[]const u8 = null,
    fail_buf: [96]u8 = undefined,
};

/// Under reduced motion, ticks at least this far apart.
pub const reduced_tick_ms = 1000;

pub const PluginPanels = struct {
    gpa: ?std.mem.Allocator = null,
    io: ?std.Io = null,
    /// Where a plugin's log lines go too (#361): Output's "Plugin: <id>".
    output: ?*@import("../output.zig").Output = null,
    /// The settings plugins read (#268); none: their defaults unknown,
    /// none given.
    config: ?*const @import("../config.zig").Config = null,
    list: []const Panel = &.{},
    shown: ?usize = null,
    /// Pointers to the slots are kept while a frame is built: each its
    /// own allocation, so adding one never moves another.
    slots: std.ArrayList(*Slot) = .empty,
    /// A grid cell's size in pixels, last frame.
    cell: struct { w: f32 = 1, h: f32 = 1 } = .{},
    /// The grid's region, last built: keys there are the plugin's.
    grid_id: zui.Id = .none,
    /// Where the grid was drawn last, and its cells: clicks are placed
    /// on it in event order.
    grid_rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    grid_cols: u16 = 0,
    grid_rows: u16 = 0,
    /// Give the grid the keys in its next build (it just showed).
    focus_grid: bool = false,
    /// Give the text the keys back (it just hid): the view's to do.
    give_back: bool = false,
    last_tick_ms: ?i64 = null,

    /// The enabled plugins' panels, again when settings change: runners of
    /// plugins no longer there (turned off) are stopped and dropped.
    pub fn set(p: *PluginPanels, gpa: std.mem.Allocator, io: std.Io, plugins: []const *const plugin.Plugin) !void {
        p.gpa = gpa;
        p.io = io;
        var list: std.ArrayList(Panel) = .empty;
        errdefer list.deinit(gpa);
        for (plugins) |pl| if (pl.code) |c| for (c.panels, 0..) |panel, i| {
            try list.append(gpa, .{ .plugin = pl.id, .module = c.module, .module_from = c.module_from, .index = @intCast(i), .title = panel.title });
        };
        const fresh = try list.toOwnedSlice(gpa);
        const was = if (p.shown) |i| p.list[i] else null;
        p.shown = null;
        if (was) |w| for (fresh, 0..) |q, i| {
            if (std.mem.eql(u8, q.plugin, w.plugin) and q.index == w.index) p.shown = i;
        };
        // The panel shown is gone: the text has the keys back, its grid's
        // id kept until the next build so keys sent to it go there too.
        if (was != null and p.shown == null) p.give_back = true;
        gpa.free(p.list);
        p.list = fresh;
        var i: usize = 0;
        while (i < p.slots.items.len) {
            const s = p.slots.items[i];
            var count: usize = 0;
            var same_module = false;
            for (p.list) |q| if (std.mem.eql(u8, q.plugin, s.plugin)) {
                count += 1;
                same_module = std.mem.eql(u8, q.module, s.module);
            };
            if (count > 0 and count == s.panels and same_module) {
                i += 1;
                continue;
            }
            if (s.runner) |r| r.deinit();
            gpa.free(s.module);
            gpa.destroy(s);
            _ = p.slots.orderedRemove(i);
        }
    }

    /// Plugins' settings from `cfg` (#268), each running plugin given
    /// its own again (it hears of a change through `settings_changed`).
    pub fn useSettings(p: *PluginPanels, cfg: *const @import("../config.zig").Config, now_ms: i64) !void {
        p.config = cfg;
        const gpa = p.gpa orelse return;
        for (p.slots.items) |s| if (s.runner) |r| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const now = try settingsOf(arena.allocator(), cfg, s.plugin);
            if (sameSettings(r.settings, now)) continue;
            try r.setSettings(now, now_ms);
        };
    }

    /// Plugin `id`'s settings in `cfg` as JSON (#268).
    fn settingsOf(a: std.mem.Allocator, cfg: *const @import("../config.zig").Config, id: []const u8) ![]const code_plugin.Runner.SettingJson {
        const pl = for (cfg.enabled) |pl| {
            if (std.mem.eql(u8, pl.id, id)) break pl;
        } else return &.{};
        const out = try a.alloc(code_plugin.Runner.SettingJson, pl.settings.properties.len);
        for (pl.settings.properties, out) |*st, *o| o.* = .{ .key = st.key, .json = try std.json.Stringify.valueAlloc(a, try @import("../config.zig").Config.jsonOf(a, cfg.setting(st)), .{}) };
        return out;
    }

    fn sameSettings(a: []const code_plugin.Runner.SettingJson, b: []const code_plugin.Runner.SettingJson) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.mem.eql(u8, x.key, y.key) or !std.mem.eql(u8, x.json, y.json)) return false;
        return true;
    }

    pub fn deinit(p: *PluginPanels) void {
        const gpa = p.gpa orelse return;
        for (p.slots.items) |s| {
            if (s.runner) |r| r.deinit();
            gpa.free(s.module);
            gpa.destroy(s);
        }
        p.slots.deinit(gpa);
        gpa.free(p.list);
        p.* = .{};
    }

    pub fn show(p: *PluginPanels, i: usize) void {
        if (i >= p.list.len) return;
        p.shown = i;
        p.focus_grid = true;
    }

    pub fn hide(p: *PluginPanels) void {
        if (p.shown == null) return;
        p.shown = null;
        p.give_back = true;
    }

    /// Shows panel `i`, or hides it when it shows.
    pub fn toggle(p: *PluginPanels, i: usize) void {
        if (p.shown == i) p.hide() else p.show(i);
    }

    pub fn slotOf(p: *PluginPanels, id: []const u8) ?*Slot {
        for (p.slots.items) |s| if (std.mem.eql(u8, s.plugin, id)) return s;
        return null;
    }

    /// The panel's height in `f`: 0 when none shows.
    pub fn height(p: *const PluginPanels, f: *const zui.Ui.Frame) f32 {
        if (p.shown == null) return 0;
        return @round(@min(f.height * 0.3, 240 * f.scale));
    }

    /// The shown panel's plugin, started now if it hasn't been.
    fn slotFor(p: *PluginPanels, panel: Panel, dark: bool, now_ms: i64, cols: u16, rows: u16) !*Slot {
        if (p.slotOf(panel.plugin)) |s| return s;
        const gpa = p.gpa.?;
        try p.slots.ensureUnusedCapacity(gpa, 1);
        var count: usize = 0;
        for (p.list) |q| if (std.mem.eql(u8, q.plugin, panel.plugin)) {
            count += 1;
        };
        const module = try gpa.dupe(u8, panel.module);
        errdefer gpa.free(module);
        const s = try gpa.create(Slot);
        s.* = .{ .plugin = panel.plugin, .module = module, .panels = count };
        p.slots.appendAssumeCapacity(s);
        // Out of memory: no slot, so the next frame tries again.
        errdefer {
            _ = p.slots.pop();
            gpa.destroy(s);
        }
        var why: []const u8 = "";
        const bytes = plugin.readModule(gpa, p.io.?, panel.module, panel.module_from, &why) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failed(s, why),
        };
        defer gpa.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const settings = if (p.config) |cfg| try settingsOf(arena.allocator(), cfg, panel.plugin) else &.{};
        s.runner = code_plugin.Runner.start(gpa, panel.plugin, bytes, count, .{ .panel = panel.index, .cols = cols, .rows = rows }, now_ms, dark, settings, p.output, &why) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failed(s, why),
        };
        return s;
    }

    fn failed(s: *Slot, why: []const u8) *Slot {
        s.failed = std.fmt.bufPrint(&s.fail_buf, "Not started: {s}", .{why}) catch "Not started";
        log.warn("plugin {s}: {s}", .{ s.plugin, s.failed.? });
        return s;
    }

    /// Draws the shown panel over `rect` and runs its plugin: a tick when
    /// due, the grid's click.
    pub fn build(p: *PluginPanels, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, faces: []const zui.text.Face, size: f32) !void {
        const dark = f.theme.scheme == .dark;
        const i = p.shown orelse {
            p.grid_id = .none;
            return;
        };
        const panel = p.list[i];
        const s = f.scale;
        const c = f.theme.colors;
        try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
        try f.beginNode(.{ .role = .tab_panel, .label = panel.title, .bounds = rect });
        defer f.endNode();

        // The title row, a close button at its end.
        const ch = zui.widgets.controlHeight(f);
        const pad = @round(8 * s);
        const head: zui.DrawList.Rect = .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - 2 * pad), .h = ch };
        try zui.widgets.label(f, .{ .x = head.x, .y = head.y, .w = @max(0, head.w - ch), .h = ch }, panel.title, .{ .weight = .semibold });
        if (try zui.widgets.iconButton(f, @src(), .{ .x = head.x + head.w - ch, .y = head.y, .w = ch, .h = ch }, zui.icons.lucide.x, "Close Panel", .{ .key = i, .variant = .flat })) p.hide();

        const grid_rect: zui.DrawList.Rect = .{ .x = rect.x + pad, .y = rect.y + ch, .w = @max(0, rect.w - 2 * pad), .h = @max(0, rect.h - ch - pad) };
        const m = zui.text.lineMetrics(faces[0].font, size);
        p.cell = .{ .w = @max(1, zui.text.width(faces, "0", size)), .h = @max(1, @ceil(m.height)) };
        const cols: u16 = @intFromFloat(@min(code_plugin.max_cols, @floor(grid_rect.w / p.cell.w)));
        const rows: u16 = @intFromFloat(@min(code_plugin.max_rows, @floor(grid_rect.h / p.cell.h)));

        const slot = try p.slotFor(panel, dark, f.time_ms, cols, rows);
        p.grid_id = f.id(@src(), i);
        p.grid_rect = grid_rect;
        p.grid_cols = cols;
        p.grid_rows = rows;
        _ = try f.interact(p.grid_id, grid_rect, .{ .click = true, .focus = true });
        if (p.focus_grid) {
            p.focus_grid = false;
            f.focus(p.grid_id);
        }
        const runner = slot.runner orelse return message(f, grid_rect, slot.failed.?, size, faces);
        runner.dark = dark;
        try runner.resize(panel.index, cols, rows);
        p.tick(f, runner);
        if (runner.stopped) |why| return message(f, grid_rect, why, size, faces);
        try draw(f, runner.grids[panel.index], grid_rect, panel.title, p.grid_id, size, faces);
    }

    /// Ticks the plugin when it's due (reduced motion: a second apart),
    /// and asks a frame for the next.
    fn tick(p: *PluginPanels, f: *zui.Ui.Frame, runner: *code_plugin.Runner) void {
        const due = runner.due_ms orelse return;
        if (f.time_ms >= p.allowed(f, due)) {
            runner.tick(@max(f.time_ms, due));
            p.last_tick_ms = f.time_ms;
        }
        const next = runner.due_ms orelse return;
        redrawIn(f, p.allowed(f, next) - f.time_ms);
    }

    /// When a tick asked for `due` may run: then, or under reduced motion
    /// a second after the last.
    fn allowed(p: *const PluginPanels, f: *const zui.Ui.Frame, due: i64) i64 {
        if (!f.reduceMotion()) return due;
        const last = p.last_tick_ms orelse return due;
        return @max(due, last + reduced_tick_ms);
    }

    /// A press on the grid at `x`, `y` (last frame's pixels, where it was
    /// drawn), for its plugin, in event order.
    pub fn click(p: *PluginPanels, x: f32, y: f32, now_ms: i64) void {
        const i = p.shown orelse return;
        const panel = p.list[i];
        const slot = p.slotOf(panel.plugin) orelse return;
        const runner = slot.runner orelse return;
        if (runner.stopped != null or x < p.grid_rect.x or y < p.grid_rect.y) return;
        const col = @floor((x - p.grid_rect.x) / p.cell.w);
        const row = @floor((y - p.grid_rect.y) / p.cell.h);
        if (col >= @as(f32, @floatFromInt(p.grid_cols)) or row >= @as(f32, @floatFromInt(p.grid_rows))) return;
        runner.click(panel.index, @intFromFloat(col), @intFromFloat(row), now_ms);
    }

    /// Covered (a page shown over the text): not drawn, no keys, no
    /// ticks; its plugin keeps running for when it shows again.
    pub fn cover(p: *PluginPanels) void {
        p.grid_id = .none;
    }

    /// The key typed or pressed on the grid, for its plugin; whether it
    /// took it.
    pub fn key(p: *PluginPanels, code: u32, mods: u32, now_ms: i64) bool {
        const i = p.shown orelse return false;
        const panel = p.list[i];
        const slot = p.slotOf(panel.plugin) orelse return false;
        const runner = slot.runner orelse return false;
        return runner.key(panel.index, code, mods, now_ms);
    }
};

fn draw(f: *zui.Ui.Frame, g: code_plugin.Grid, rect: zui.DrawList.Rect, title: []const u8, id: zui.Id, size: f32, faces: []const zui.text.Face) !void {
    const m = zui.text.lineMetrics(faces[0].font, size);
    const cw = zui.text.width(faces, "0", size);
    const lh = @ceil(m.height);
    var text: std.ArrayList(u8) = .empty;
    var run: std.ArrayList(u8) = .empty;
    for (0..g.rows) |r| {
        const y = rect.y + @as(f32, @floatFromInt(r)) * lh + m.ascent;
        var col: usize = 0;
        while (col < g.cols) {
            // A run of one style, drawn from its first cell.
            const style = g.cells[r * g.cols + col].style;
            const start = col;
            run.clearRetainingCapacity();
            while (col < g.cols and g.cells[r * g.cols + col].style == style) : (col += 1) {
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(g.cells[r * g.cols + col].char, &b) catch 0;
                try run.appendSlice(f.arena, b[0..n]);
            }
            if (std.mem.trim(u8, run.items, " ").len == 0) continue;
            const x = rect.x + @as(f32, @floatFromInt(start)) * cw;
            _ = try zui.text.draw(&f.list, f.arena, faces, run.items, x, y, size, colorOf(f.theme, style));
        }
        var buf: [code_plugin.max_cols * 4]u8 = undefined;
        if (r > 0) try text.append(f.arena, '\n');
        try text.appendSlice(f.arena, g.row(r, &buf));
    }
    try f.describe(.{ .id = id, .role = .document, .label = title, .value = text.items, .bounds = rect, .multiline = true, .read_only = true });
}

fn message(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, text: []const u8, size: f32, faces: []const zui.text.Face) !void {
    const m = zui.text.lineMetrics(faces[0].font, size);
    _ = try zui.text.draw(&f.list, f.arena, faces, text, rect.x, rect.y + m.ascent, size, f.theme.colors.text_muted);
    try f.describe(.{ .role = .label, .label = text, .bounds = rect });
}

// ponytail: success in the theme's string color (audited at 4.5:1 on its
// background); a success color of zui's theme when it has one.
fn colorOf(t: anytype, s: code_plugin.Style) zui.Color {
    const c = t.colors;
    return switch (s) {
        .text => c.text,
        .muted => c.text_muted,
        .accent => c.accent,
        .@"error" => c.invalid,
        .warning => c.warningColor(),
        .success => t.syntax.get(.string).color,
    };
}

fn redrawIn(f: *zui.Ui.Frame, ms: i64) void {
    const left: u32 = @intCast(std.math.clamp(ms, 0, std.math.maxInt(u31)));
    f.redraw_in = @min(f.redraw_in orelse left, left);
}

/// The code a key is sent to a plugin as: a character's code point, or
/// for the keys that type none, these (above Unicode's range).
pub const keys = struct {
    pub const left: u32 = 0x110001;
    pub const up: u32 = 0x110002;
    pub const right: u32 = 0x110003;
    pub const down: u32 = 0x110004;
    pub const enter: u32 = 0x0d;
    pub const backspace: u32 = 0x08;
    pub const tab: u32 = 0x09;
};

/// A named key's code, null for those not sent (the plugin gets the
/// character from the text typed).
pub fn keyCode(k: zui.Key) ?u32 {
    return switch (k) {
        .left => keys.left,
        .up => keys.up,
        .right => keys.right,
        .down => keys.down,
        .enter => keys.enter,
        .backspace => keys.backspace,
        .tab => keys.tab,
        else => null,
    };
}

/// The bits of `mods` a plugin is sent: shift 1, ctrl 2, alt 4.
pub fn modBits(mods: zui.Mods) u32 {
    return @as(u32, @intFromBool(mods.shift)) | @as(u32, @intFromBool(mods.ctrl)) << 1 | @as(u32, @intFromBool(mods.alt)) << 2;
}

const testing = std.testing;

test "plugin panels (#235): out of memory at each allocation leaves no half-made slot" {
    const pets: plugin.Plugin = .{
        .id = "pets",
        .name = "Pets",
        .version = "1.0.0",
        .path = "src/testdata/plugins",
        .source = .user,
        .code = .{ .module = "src/testdata/plugins/draw.wasm", .panels = &.{.{ .id = "pets", .title = "Pets" }} },
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator, pl: *const plugin.Plugin) !void {
            var p: PluginPanels = .{};
            defer p.deinit();
            try p.set(a, testing.io, &.{pl});
            _ = p.slotFor(p.list[0], true, 0, 20, 4) catch |e| {
                if (p.slotOf("pets")) |left| try testing.expect(left.runner != null or left.failed != null);
                return e;
            };
            try p.set(a, testing.io, &.{});
        }
    }.run, .{&pets});
}

test "plugin panels (#332 review): a plugin of the same id from another copy (its module or panels changed) starts fresh; settings alone keep it" {
    const one: plugin.Plugin = .{
        .id = "pets",
        .name = "Pets",
        .version = "1.0.0",
        .path = "src/testdata/plugins",
        .source = .user,
        .code = .{ .module = "src/testdata/plugins/draw.wasm", .panels = &.{.{ .id = "pets", .title = "Pets" }} },
    };
    var two = one;
    two.source = .distribution;
    two.code = .{ .module = "src/testdata/plugins/draw.wasm", .panels = &.{ .{ .id = "pets", .title = "Pets" }, .{ .id = "pets2", .title = "More pets" } } };
    var p: PluginPanels = .{};
    defer p.deinit();
    try p.set(testing.allocator, testing.io, &.{&one});
    _ = try p.slotFor(p.list[0], true, 0, 20, 4);
    // The same plugin again (a settings reload): its code kept.
    try p.set(testing.allocator, testing.io, &.{&one});
    try testing.expect(p.slotOf("pets") != null);
    // Another copy with two panels: the one-panel code dropped.
    try p.set(testing.allocator, testing.io, &.{&two});
    try testing.expect(p.slotOf("pets") == null);
    _ = try p.slotFor(p.list[1], true, 0, 20, 4);
    try testing.expect(p.slotOf("pets").?.runner != null);
}
