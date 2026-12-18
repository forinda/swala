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

test "plugins (#353 review): F6 reaches the Plugins list in the side bar's place" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try harness.runJsonForTest(&h.view, "{\"show_plugins\": {}}");
    try h.frame();
    // The app draws the list (main.zig): its id as it would be.
    h.view.plugins_state.list_id = @fromBackingInt(@intCast(4242));
    const input = @import("../input.zig");
    const text: zui.Id = @fromBackingInt(@intCast(7));
    const f: *const zui.Ui.Frame = undefined;
    try std.testing.expectEqual(h.view.plugins_state.list_id, input.nextRegion(&h.view, f, text, text, true).?);
    h.view.plugins_shown = false;
    try std.testing.expect(input.nextRegion(&h.view, f, text, text, true) != h.view.plugins_state.list_id);
}

test "plugins (#353 review): a plugin's details in one group: the other still shows its file, and the details stay in theirs" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try p.withFiles(&h);
    try h.w.resize(900, 600, 1);
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&b, "{s}/a.txt", .{h.view.project.root})));
    try h.frame();
    h.key(.backslash, .{ .ctrl = true }); // split
    try h.frame();
    h.view.showPluginDetails("pets", "Pets", true);
    try h.frame();
    try std.testing.expect(h.view.plugin_tab_shown);
    // The first group's file is still drawn: its text node there.
    var texts: usize = 0;
    for (h.ui.semantics) |n| texts += @intFromBool(n.role == .document and std.mem.eql(u8, n.label, "text"));
    try std.testing.expect(texts >= 1);
    // The first group made active: the details don't follow it.
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.plugin_tab_shown);
    h.key(.@"2", .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.plugin_tab_shown);
}
