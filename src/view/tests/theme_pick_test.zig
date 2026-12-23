// SPDX-License-Identifier: MIT

//! The color theme picker (#264) in the view: the palette over the
//! themes the app listed, the current one highlighted, each one moved to
//! a preview, Enter a choice, Escape the theme before back.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;

/// The palette open on three themes, the second current.
fn opened(h: *Harness) !void {
    try h.init("x\n");
    const p = &h.view.theme_pick;
    const a = p.listing(std.testing.allocator);
    p.values = try a.dupe([]const u8, &.{ "default", "paper", "sea:ocean" });
    p.names = try a.dupe([]const u8, &.{ "Default", "Paper", "Ocean (Sea)" });
    p.initial = 1;
    try h.view.openThemePick();
    try h.frame();
    try h.frame();
}

test "theme pick (#264): select_theme asks the app for the list; Ctrl+K Ctrl+T too" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try harness.runJsonForTest(&h.view, "{\"select_theme\": {}}");
    try std.testing.expect(h.view.theme_pick.wanted);
    h.view.theme_pick.wanted = false;
    h.key(.k, .{ .ctrl = true });
    h.key(.t, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.theme_pick.wanted);
}

test "theme pick (#264): opens on the current theme, read by its name; Down previews the next" {
    var h: Harness = undefined;
    try opened(&h);
    defer h.deinit();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expect(harness.nodeOf(&h.ui, .label, "Paper") != null);
    try std.testing.expectEqual(1, h.view.theme_pick.highlighted.?);
    try std.testing.expectEqual(null, h.view.theme_pick.event); // the current one: nothing to preview
    h.key(.down, .{});
    try h.frame();
    try std.testing.expectEqual(ThemeEvent{ .preview = 2 }, h.view.theme_pick.event.?);
}

test "theme pick (#264): Enter chooses the one highlighted; Escape lets go" {
    var h: Harness = undefined;
    try opened(&h);
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    h.view.theme_pick.event = null;
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(ThemeEvent{ .choose = 2 }, h.view.theme_pick.event.?);
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expect(!h.view.theme_pick.active);

    h.view.theme_pick.event = null;
    try h.view.openThemePick();
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(ThemeEvent.cancel, h.view.theme_pick.event.?);
    try std.testing.expect(!h.view.theme_pick.active);
}

test "theme pick (#264): the command palette opened over it puts the theme before back" {
    var h: Harness = undefined;
    try opened(&h);
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    try h.view.openPalette(.commands);
    try h.frame();
    try std.testing.expectEqual(ThemeEvent.cancel, h.view.theme_pick.event.?);
}

test "theme pick (#481 review): a font palette opened over it puts the theme before back too" {
    var h: Harness = undefined;
    try opened(&h);
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    try @import("../font_pick.zig").open(&h.view, .editor);
    try h.frame();
    try std.testing.expectEqual(ThemeEvent.cancel, h.view.theme_pick.event.?);
}

const ThemeEvent = @import("../theme_pick.zig").ThemePick.Event;

test "theme pick (#298 review): closed another way than Enter or Escape, the theme before comes back" {
    var h: Harness = undefined;
    try opened(&h);
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    h.view.theme_pick.event = null;
    // Closed under it (as Ctrl+F does, the find bar opening).
    h.view.palette_open = false;
    try h.frame();
    try std.testing.expectEqual(ThemeEvent.cancel, h.view.theme_pick.event.?);
    try std.testing.expect(!h.view.theme_pick.active);
}

test "theme pick (#298 review): select_theme again while previewing changes nothing: the preview and its highlight kept" {
    var h: Harness = undefined;
    try opened(&h);
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    h.view.theme_pick.event = null;
    try harness.runJsonForTest(&h.view, "{\"select_theme\": {}}");
    try std.testing.expect(!h.view.theme_pick.wanted);
    try h.frame();
    try std.testing.expectEqual(2, h.view.theme_pick.highlighted.?);
    try std.testing.expectEqual(null, h.view.theme_pick.event);
}
