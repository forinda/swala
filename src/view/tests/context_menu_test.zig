// SPDX-License-Identifier: MIT

//! The text's context menu (#487): a right click opens it at the pointer,
//! the caret moved there unless the click is in a selection; items off
//! when they can't act (nothing selected, no language server, no change
//! on the line).

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

const items = [_][]const u8{ "Cut", "Copy", "Paste", "Go to Definition", "Find References", "Rename Symbol…", "Code Actions…", "Format Document", "Stage Change", "Roll Back Change" };

fn menuOpen(h: *Harness) bool {
    for (items) |name| if (nodeOf(&h.ui, .menuitem, name) == null) return false;
    return true;
}

fn off(h: *Harness, name: []const u8) bool {
    return nodeOf(&h.ui, .menuitem, name).?.state.disabled;
}

test "context menu (#487): a right click on the text opens the Editor menu at the caret it places; off what can't act" {
    var h: Harness = undefined;
    try h.init("one two\nthree four\n");
    defer h.deinit();
    try h.w.resize(640, 360, 1);
    try h.frame();
    // On "three": the caret goes there.
    h.rightClick(h.at(1, 2));
    try h.frame();
    try h.frame();
    try std.testing.expect(menuOpen(&h));
    try std.testing.expectEqual(.{ 10, 10 }, h.range(0));
    try std.testing.expect(off(&h, "Cut") and off(&h, "Copy"));
    try std.testing.expect(!off(&h, "Paste"));
    // No language server, no repository.
    try std.testing.expect(off(&h, "Go to Definition") and off(&h, "Format Document"));
    try std.testing.expect(off(&h, "Stage Change") and off(&h, "Roll Back Change"));
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!menuOpen(&h));
    try std.testing.expect(harness.docNode(&h.ui).state.focused);
}

test "context menu (#487): a right click in a selection keeps it, Copy on; Shift+F10 opens it at the caret" {
    var h: Harness = undefined;
    try h.init("one two\nthree four\n");
    defer h.deinit();
    try h.w.resize(640, 360, 1);
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"select\": {\"tail\": 0, \"head\": 7}}");
    try h.frame();
    h.rightClick(h.at(0, 2));
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(.{ 0, 7 }, h.range(0));
    try std.testing.expect(!off(&h, "Copy") and !off(&h, "Cut"));
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    h.key(.f10, .{ .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(menuOpen(&h));
}

test "context menu (#487): an item chosen runs as its shortcut would: Cut takes the selection out" {
    var h: Harness = undefined;
    try h.init("one two\nthree four\n");
    defer h.deinit();
    try h.w.resize(640, 360, 1);
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"select\": {\"tail\": 0, \"head\": 4}}");
    try h.frame();
    h.rightClick(h.at(0, 1));
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Cut");
    try h.frame();
    try h.frame();
    try harness.expectContents(&h, "two\nthree four\n");
}
