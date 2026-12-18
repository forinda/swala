// SPDX-License-Identifier: MIT

//! The Plugins view and a plugin's details tab, as the view lays them
//! out (#348): `show_plugins` (Ctrl+Shift+X, the activity bar) shows it
//! in the side bar in the explorer's place and leaves the app its room;
//! a plugin's details open as a page tab, a preview until kept; Ctrl+W
//! closes it. What's drawn in them is `plugins_view.zig`'s.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;

test "plugins (#348): Ctrl+Shift+X shows the view in the explorer's place, the activity bar's button pressed; again hides it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.view.activity_bar_shown = true;
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try h.frame();
    try std.testing.expect(h.view.explorer.shown);
    h.key(.x, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expect(h.view.plugins_shown and !h.view.explorer.shown);
    try std.testing.expect(h.view.plugins_area != null);
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Plugins").?.state.pressed);
    // The explorer back in its place.
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try h.frame();
    try std.testing.expect(!h.view.plugins_shown and h.view.explorer.shown);
    try std.testing.expect(h.view.plugins_area == null);
    // The activity bar's button.
    h.clickNode(.toggle_button, "Plugins");
    try h.frame();
    try std.testing.expect(h.view.plugins_shown);
    h.key(.x, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expect(!h.view.plugins_shown);
}

test "plugins (#348): updates offered are the activity bar's badge" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.activity_bar_shown = true;
    h.view.plugin_updates = 2;
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, nodeOf(&h.ui, .toggle_button, "Plugins").?.description, "2") != null);
    h.view.plugin_updates = 0;
    try h.frame();
    try std.testing.expectEqualStrings("", nodeOf(&h.ui, .toggle_button, "Plugins").?.description);
}

test "plugins (#348): a plugin's details as a page tab, a preview until kept; another replaces it; Ctrl+W closes it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    try h.w.resize(900, 600, 1);
    h.view.showPluginDetails("pets", "Pets", false);
    try h.frame();
    const tab = nodeOf(&h.ui, .tab, "Plugin: Pets") orelse return error.TestNoTab;
    try std.testing.expect(tab.state.selected);
    try std.testing.expectEqualStrings("Preview", tab.description);
    try std.testing.expect(h.view.plugin_tab_area != null and h.view.pageShown());
    // Another: in its place.
    h.view.showPluginDetails("cats", "Cats", false);
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .tab, "Plugin: Pets") == null);
    try std.testing.expectEqualStrings("cats", h.view.pluginTabId());
    // Kept: no longer a preview.
    h.view.showPluginDetails("cats", "Cats", true);
    try h.frame();
    try std.testing.expectEqualStrings("", nodeOf(&h.ui, .tab, "Plugin: Cats").?.description);
    // Another page shown: the tab stays, not shown; picked again it is.
    try harness.runJsonForTest(&h.view, "{\"show_welcome\": {}}");
    try h.frame();
    try std.testing.expect(!h.view.plugin_tab_shown and h.view.plugin_tab);
    try std.testing.expect(h.view.plugin_tab_area == null);
    h.clickNode(.tab, "Plugin: Cats");
    try h.frame();
    try std.testing.expect(h.view.plugin_tab_shown);
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.plugin_tab and nodeOf(&h.ui, .tab, "Plugin: Cats") == null);
}
