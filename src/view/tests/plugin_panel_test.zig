// SPDX-License-Identifier: MIT

//! Plugin panels (#235): a code plugin's panels in the window, drawn from
//! the test plugins in `src/testdata/plugins/` on headless frames.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const plugin = @import("../../plugin.zig");
const code_plugin = @import("../../code_plugin.zig");
const dock = @import("../dock.zig");

fn pluginOf(id: []const u8, module: []const u8, title: []const u8) plugin.Plugin {
    return .{
        .id = id,
        .name = title,
        .version = "1.0.0",
        .path = "src/testdata/plugins",
        .source = .user,
        .code = .{ .module = module, .panels = &.{.{ .id = "pets", .title = title }} },
    };
}

const pets = pluginOf("pets", "src/testdata/plugins/draw.wasm", "Pets");
const spin = pluginOf("spin", "src/testdata/plugins/spin.wasm", "Spin");

/// A harness with `plugins` enabled, a window big enough for a panel.
fn open(h: *Harness, plugins: []const *const plugin.Plugin) !void {
    try h.init("hello\n");
    try h.w.resize(480, 320, 1);
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, plugins);
    try h.frame();
}

/// Row `r` of the shown panel's grid.
fn row(h: *Harness, r: usize, buf: []u8) []const u8 {
    const p = &h.view.plugin_panels;
    const slot = p.slotOf(p.list[p.shown.?].plugin).?;
    return slot.runner.?.grids[0].row(r, buf);
}

fn runnerOf(h: *Harness, id: []const u8) ?*code_plugin.Runner {
    const slot = h.view.plugin_panels.slotOf(id) orelse return null;
    return slot.runner;
}

test "plugin panels (#235): shown from the palette, a plugin's panel ticks and draws" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    // Not started before it's shown.
    try std.testing.expectEqual(null, runnerOf(&h, "pets"));
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.w.inject(.{ .text = .init("Show Pets") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(0, h.view.plugin_panels.shown);
    try std.testing.expect(runnerOf(&h, "pets") != null);
    h.w.advance(150);
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, row(&h, 0, &buf), "tick 0001 cols "));
    // Described: the panel by its title, its grid's text read-only.
    const panel = harness.nodeOf(&h.ui, .tab_panel, "Pets").?;
    try std.testing.expect(panel.bounds.h > 0);
    const grid = harness.nodeOf(&h.ui, .document, "Pets").?;
    try std.testing.expect(grid.state.read_only);
    try std.testing.expect(std.mem.indexOf(u8, grid.value, "tick 0001") != null);
}

test "plugin panels (#235): hidden panels don't tick; reduced motion ticks once a second" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    // Due 100 ms after it started: not a millisecond before.
    h.w.advance(99);
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", row(&h, 0, &buf));
    h.w.advance(1);
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, row(&h, 0, &buf), "tick 0001"));
    // Hidden: no tick however long.
    h.view.plugin_panels.hide();
    h.w.advance(2000);
    try h.frame();
    h.view.plugin_panels.show(0);
    h.ui.reduced_motion = true;
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, row(&h, 0, &buf), "tick 0002"));
    // The plugin asks every 100 ms; reduced motion: once a second.
    // Nor a frame asked for meanwhile.
    const before = h.ui.frames_begun;
    h.w.advance(500);
    try h.frame();
    try std.testing.expect(h.ui.frames_begun - before <= 3);
    try std.testing.expect(std.mem.startsWith(u8, row(&h, 0, &buf), "tick 0002"));
    h.w.advance(600);
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, row(&h, 0, &buf), "tick 0003"));
}

test "plugin panels (#235): clicks and keys go to the plugin, Escape and shortcuts stay swala's" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    h.w.advance(150);
    try h.frame();
    // A click on the grid's cell (3, 1): the plugin puts a star there.
    const grid = harness.nodeOf(&h.ui, .document, "Pets").?;
    const cell = h.view.plugin_panels.cell;
    h.click(.{ .x = grid.bounds.x + 3.5 * cell.w, .y = grid.bounds.y + 1.5 * cell.h });
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("   *", row(&h, 1, &buf));
    // Typed with the grid focused: the plugin's ('q' clears it), not
    // the text's.
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try std.testing.expectEqualStrings("", row(&h, 1, &buf));
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("hello\n", text);
    // A shortcut still swala's: the palette opens.
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    h.key(.escape, .{});
    try h.frame();
    // Escape on the grid: the panel hides (#369), the text has the keys.
    h.click(.{ .x = grid.bounds.x + 2, .y = grid.bounds.y + 2 });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(null, h.view.plugin_panels.shown);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const after = try h.contents();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("xhello\n", after);
}

test "plugin panels (#235): a plugin that runs too long says so in its panel; turned off and on it starts fresh" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // stopping warns
    var h: Harness = undefined;
    try open(&h, &.{&spin});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    h.w.advance(100);
    try h.frame();
    try std.testing.expectEqualStrings("Stopped: ran too long", runnerOf(&h, "spin").?.stopped.?);
    try std.testing.expect(harness.nodeNamed(&h.ui, "Stopped: ran too long") != null);
    // Turned off (plugins.disabled): gone; on again: a fresh start.
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, &.{});
    try std.testing.expectEqual(null, h.view.plugin_panels.shown);
    try std.testing.expectEqual(null, runnerOf(&h, "spin"));
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, &.{&spin});
    h.view.plugin_panels.show(0);
    try h.frame();
    try std.testing.expect(runnerOf(&h, "spin").?.stopped == null);
}

test "plugin panels (#235): a module that won't load says why" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    const broken = comptime pluginOf("broken", "src/testdata/plugins/draw.zig", "Broken");
    var h: Harness = undefined;
    try open(&h, &.{&broken});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    try std.testing.expect(harness.nodeNamed(&h.ui, "Not started: magic header not detected") != null);
}

test "plugin panels (#235): a button in the activity bar" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.activity_bar_shown = true;
    // Room for every view's button and the panel's (#348: Plugins too).
    try h.w.resize(480, 400, 1);
    try h.frame();
    h.clickNode(.toggle_button, "Pets");
    try h.frame();
    try std.testing.expectEqual(0, h.view.plugin_panels.shown);
    try std.testing.expect(harness.nodeOf(&h.ui, .toggle_button, "Pets").?.state.pressed);
    h.clickNode(.toggle_button, "Pets");
    try h.frame();
    try std.testing.expectEqual(null, h.view.plugin_panels.shown);
    // Hidden: the text has the keys again.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("xhello\n", text);
}

test "golden (#235): a plugin's panel, dark and light" {
    const Theme = @import("../../theme.zig").Theme;
    for ([_]struct { *const Theme, []const u8 }{
        .{ &Theme.vscode_dark, "src/testdata/golden/plugin_panel_dark.png" },
        .{ &Theme.vscode_light, "src/testdata/golden/plugin_panel_light.png" },
    }) |c| {
        var h: Harness = undefined;
        try open(&h, &.{&pets});
        defer h.deinit();
        h.ui.theme = c[0].ui;
        h.ui.follow_system = false;
        h.view.plugin_panels.show(0);
        try h.frame();
        h.w.advance(150);
        try h.frame();
        try zui.testing.golden.expectMatchesFile(h.w.bitmap(), c[1]);
    }
}

/// The pets panel shown and ticked once, its grid focused by a click.
fn focusedGrid(h: *Harness) !zui.semantics.Node {
    try open(h, &.{&pets});
    h.view.plugin_panels.show(0);
    try h.frame();
    h.w.advance(150);
    try h.frame();
    const grid = harness.nodeOf(&h.ui, .document, "Pets").?;
    h.click(.{ .x = grid.bounds.x + 2, .y = grid.bounds.y + 2 });
    try h.frame();
    return grid;
}

test "plugin panels (review of #244): what init draws shows before any tick" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("ready", row(&h, 1, &buf));
}

test "plugin panels (review of #244): the grid's node is the grid, focusable by its id" {
    var h: Harness = undefined;
    _ = try focusedGrid(&h);
    defer h.deinit();
    const grid = harness.nodeOf(&h.ui, .document, "Pets").?;
    try std.testing.expectEqual(h.view.plugin_panels.grid_id, grid.id);
}

test "plugin panels (review of #244): a chord's keys type nothing on the grid" {
    var h: Harness = undefined;
    _ = try focusedGrid(&h);
    defer h.deinit();
    var buf: [256]u8 = undefined;
    h.click(.{ .x = harness.nodeOf(&h.ui, .document, "Pets").?.bounds.x + 3.5 * h.view.plugin_panels.cell.w, .y = harness.nodeOf(&h.ui, .document, "Pets").?.bounds.y + 1.5 * h.view.plugin_panels.cell.h });
    try h.frame();
    try std.testing.expectEqualStrings("   *", row(&h, 1, &buf));
    // Ctrl+K starts a chord: its text, a 'q' that would clear the grid, is
    // dropped.
    // As a compositor sends them: the text right after the press.
    h.w.inject(.{ .key = .{ .sym = .k, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .text = .init("q") });
    h.w.inject(.{ .key = .{ .sym = .k, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    try h.frame();
    try std.testing.expectEqualStrings("   *", row(&h, 1, &buf));
    h.key(.escape, .{});
    try h.frame();
}

test "plugin panels (review of #244): a click and a key in one frame reach the plugin in order" {
    var h: Harness = undefined;
    const grid = try focusedGrid(&h);
    defer h.deinit();
    const cell = h.view.plugin_panels.cell;
    var buf: [256]u8 = undefined;
    // 'q' then a click: the star stays.
    h.w.inject(.{ .text = .init("q") });
    h.click(.{ .x = grid.bounds.x + 3.5 * cell.w, .y = grid.bounds.y + 1.5 * cell.h });
    try h.frame();
    try std.testing.expectEqualStrings("   *", row(&h, 1, &buf));
    // A click then 'q': cleared.
    h.click(.{ .x = grid.bounds.x + 5.5 * cell.w, .y = grid.bounds.y + 1.5 * cell.h });
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try std.testing.expectEqualStrings("", row(&h, 1, &buf));
}

test "plugin panels (review of #244): a paste asked for before the grid took the keys still pastes" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    const grid = harness.nodeOf(&h.ui, .document, "Pets").?;
    h.click(.{ .x = grid.bounds.x + 2, .y = grid.bounds.y + 2 });
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("XYhello\n", text);
}

test "plugin panels (review of #244): turned off with its grid focused, the next key is the text's" {
    var h: Harness = undefined;
    _ = try focusedGrid(&h);
    defer h.deinit();
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, &.{});
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("xhello\n", text);
}

test "plugin panels: under the Settings page a panel is drawn below it and ticks, the same plugin running after" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    const runner = runnerOf(&h, "pets").?;
    h.view.showSettings();
    h.w.advance(150);
    try h.frame();
    const panel = harness.nodeOf(&h.ui, .tab_panel, "Pets") orelse return error.TestNoPanel;
    const area = h.view.settings_area.?;
    try std.testing.expect(area.y + area.h <= panel.bounds.y);
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, row(&h, 0, &buf), "tick 0001"));
    h.view.closeSettings();
    try h.frame();
    try std.testing.expectEqual(runner, runnerOf(&h, "pets").?);
}

test "plugin panels (review of #244): the panes along the bottom fit the editor between them" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    try h.w.resize(480, 800, 1);
    h.view.plugin_panels.show(0);
    h.view.problems.open = true;
    h.view.project.open = true;
    try h.frame();
    // Inside the editor's area, the text keeping a quarter of it at least.
    const panel = harness.nodeOf(&h.ui, .tab_panel, "Pets").?;
    const area = harness.nodeOf(&h.ui, .window, "swala").?.bounds;
    try std.testing.expect(panel.bounds.y >= area.y);
    const gutter = harness.nodeOf(&h.ui, .group, "line numbers").?.bounds;
    try std.testing.expect(gutter.h >= area.h / 4);
}

test "plugin panels (#266): the divider above a panel moved, the plugin's grid follows" {
    var h: Harness = undefined;
    try open(&h, &.{&pets});
    defer h.deinit();
    h.view.plugin_panels.show(0);
    try h.frame();
    try h.frame();
    const rows0 = h.view.plugin_panels.grid_rows;
    try std.testing.expect(rows0 > 0);
    h.clickNode(.separator, "Resize Panel");
    try h.frame();
    h.key(.up, .{});
    try h.frame();
    h.key(.up, .{});
    try h.frame();
    try std.testing.expect(h.view.plugin_panels.grid_rows > rows0);
    try std.testing.expectEqual(h.view.plugin_panels.grid_rows, runnerOf(&h, "pets").?.grids[0].rows);
}

test "plugin panels (#268): a plugin reads its settings, and again when config.json changes them" {
    // comptime: called at run time, its panels would be a temporary on
    // pluginOf's stack, gone once it returns.
    var p = comptime pluginOf("pets", "src/testdata/plugins/settings.wasm", "Pets");
    const props = [_]plugin.Setting{.{ .key = "pets.kind", .default = .{ .string = "cat" }, .choices = &.{ "cat", "dog" } }};
    p.settings = .{ .title = "Pets", .properties = &props };
    var h: Harness = undefined;
    try open(&h, &.{&p});
    defer h.deinit();
    const Config = @import("../../config.zig").Config;
    const enabled = [_]*const plugin.Plugin{&p};
    var cfg: Config = .{ .enabled = &enabled };
    try h.view.plugin_panels.useSettings(&cfg, 0);
    h.view.plugin_panels.shown = 0;
    try h.frame();
    try h.frame();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\"cat\"", std.mem.trimEnd(u8, row(&h, 0, &buf), " "));
    var dog: Config = .{ .enabled = &enabled, .plugin_values = &.{.{ .key = "pets.kind", .value = .{ .string = "dog" }, .from = .user, .checks = &.{.{ .setting = &props[0], .value = .{ .string = "dog" } }} }} };
    try h.view.plugin_panels.useSettings(&dog, 0);
    try std.testing.expectEqualStrings("\"dog\"", std.mem.trimEnd(u8, row(&h, 0, &buf), " "));
}

test "plugin panels (#369 review): the session's plugin tab, named before the panels are listed (as at startup), shows on Ctrl+J" {
    var h: Harness = undefined;
    try h.init("hello\n");
    defer h.deinit();
    try h.w.resize(480, 320, 1);
    dock.restore(&h.view, dock.parseSaved("plugin spin 0").?);
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, &.{ &pets, &spin });
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .tab_panel, "Spin") != null);
    try std.testing.expectEqualStrings("spin", h.view.dock.saved(&h.view).?.plugin);
}

test "plugin panels (#369 review): the panel shown last followed by id when a reload reorders them; gone, Problems" {
    var h: Harness = undefined;
    try open(&h, &.{ &pets, &spin });
    defer h.deinit();
    h.view.plugin_panels.show(1);
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .tab_panel, "Spin") != null);
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, &.{&spin});
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .tab_panel, "Spin") != null);
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.view.plugin_panels.set(std.testing.allocator, std.testing.io, &.{&pets});
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .tab_panel, "Problems") != null);
}
