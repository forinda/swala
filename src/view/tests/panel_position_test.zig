// SPDX-License-Identifier: MIT
//! The panel on the left or right of the editor (#495): `panel.position`
//! and `move_panel`; the divider beside it moved with Left and Right.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const testing = std.testing;

fn panel(h: *Harness) ?zui.semantics.Node {
    return nodeOf(&h.ui, .region, "Panel");
}

fn text(h: *Harness) zui.semantics.Node {
    return nodeOf(&h.ui, .document, "text").?;
}

fn open(h: *Harness, position: []const u8) !void {
    try h.w.resize(900, 500, 1);
    var buf: [96]u8 = undefined;
    try harness.runJsonForTest(&h.view, try std.fmt.bufPrint(&buf, "{{\"move_panel\": {{\"position\": \"{s}\"}}}}", .{position}));
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    try h.frame();
}

test "#495: on the right, the panel beside the editor, its whole height; nothing below the text" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "right");
    try testing.expectEqual(.right, h.view.dock.position);
    const p = panel(&h) orelse return error.TestNoPanel;
    const t = text(&h);
    try testing.expect(p.bounds.x >= t.bounds.x + t.bounds.w - 1);
    try testing.expect(p.bounds.h > 400);
    try testing.expectEqual(0, h.view.bottomHeight());
}

test "#495: on the left, before the editor; back at the bottom, below it" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "left");
    const p = panel(&h) orelse return error.TestNoPanel;
    try testing.expect(p.bounds.x + p.bounds.w <= text(&h).bounds.x + 1);
    try harness.runJsonForTest(&h.view, "{\"move_panel\": {\"position\": \"bottom\"}}");
    try h.frame();
    try h.frame();
    const b = panel(&h) orelse return error.TestNoPanel;
    try testing.expect(b.bounds.y >= text(&h).bounds.y + text(&h).bounds.h - 1);
}

test "#495: the divider beside a side panel moves with Left: the panel wider, its width kept apart from the height" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "right");
    const w0 = (panel(&h) orelse return error.TestNoPanel).bounds.w;
    h.clickNode(.separator, "Resize Panel");
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    try testing.expect((panel(&h) orelse return error.TestNoPanel).bounds.w > w0 + 20);
    try testing.expect(!std.math.isNan(h.view.dock.width));
    try testing.expect(std.math.isNan(h.view.dock.size));
}

test "#495: move_panel with no position lists Bottom, Left and Right in the palette; one chosen moves it, for the app to write" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"move_panel\": {}}");
    try h.frame();
    try h.frame();
    try testing.expect(h.view.palette_open);
    _ = nodeOf(&h.ui, .label, "Bottom") orelse return error.TestNoRow;
    _ = nodeOf(&h.ui, .label, "Left") orelse return error.TestNoRow;
    h.w.inject(.{ .text = .init("righ") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try testing.expectEqual(.right, h.view.dock.position);
    try testing.expect(h.view.panel_moved);
}

fn onStrip(h: *Harness) bool {
    for (h.ui.semantics) |n| if (n.state.focused) return n.role == .tab_list or n.role == .tab;
    return false;
}

test "#495: Shift+F6 from the text lands on a left panel's tabs (before the editor), F6 back on the text" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "left");
    h.key(.f6, .{ .shift = true });
    try h.frame();
    try testing.expect(onStrip(&h));
    // Its panel next, then the editor.
    h.key(.f6, .{});
    try h.frame();
    h.key(.f6, .{});
    try h.frame();
    try testing.expect(nodeOf(&h.ui, .document, "text").?.state.focused);
}

test "#495 review: the picker's current row highlighted and marked; Escape leaves the panel where it was" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "left");
    h.view.panel_moved = false; // the app's to clear, written
    try harness.runJsonForTest(&h.view, "{\"move_panel\": {}}");
    try h.frame();
    try h.frame();
    const row = nodeOf(&h.ui, .label, "Left") orelse return error.TestNoRow;
    _ = row;
    _ = nodeOf(&h.ui, .label, "Current") orelse return error.TestNoMark;
    h.key(.escape, .{});
    try h.frame();
    try testing.expect(!h.view.palette_open);
    try testing.expectEqual(.left, h.view.dock.position);
    try testing.expect(!h.view.panel_moved);
}

test "#495 review: a move then another file shown keeps it (the app copies the config's only when that changes)" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "right");
    var o = h.view.options;
    o.tab_width = 2;
    try h.view.setOptions(o);
    try h.frame();
    try testing.expectEqual(.right, h.view.dock.position);
    try testing.expect(panel(&h).?.bounds.x > text(&h).bounds.x);
}

test "#495 review: maximized on the right, the panel takes the editor's room; restored, the text is back" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "right");
    try harness.runJsonForTest(&h.view, "{\"toggle_maximized_panel\": {}}");
    try h.frame();
    try h.frame();
    try testing.expect(panel(&h).?.bounds.w > 700);
    try harness.runJsonForTest(&h.view, "{\"toggle_maximized_panel\": {}}");
    try h.frame();
    try h.frame();
    try testing.expect(text(&h).bounds.w > 300);
}

test "#495 review: a narrow window with the explorer open: nothing laid out of the window, the text kept" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "right");
    try h.w.resize(420, 300, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try h.frame();
    try h.frame();
    const p = panel(&h) orelse return error.TestNoPanel;
    try testing.expect(p.bounds.w >= 0 and p.bounds.x + p.bounds.w <= 421);
    try testing.expect(text(&h).bounds.w >= 0);
}

test "#495 review: opened beside the editor, the panel is built in that frame (what it focuses is there)" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"move_panel\": {\"position\": \"right\"}}");
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    _ = panel(&h) orelse return error.TestNotBuilt;
    try testing.expect(onStrip(&h) or !nodeOf(&h.ui, .document, "text").?.state.focused);
}

test "#495 review: an agent asking with no position is refused, the palette not opened in the person's window" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try @import("../../commands.zig").run(&h.view, arena.allocator(), 7, "move_panel", .{ .object = .empty });
    try testing.expect(!h.view.palette_open);
    try testing.expect(std.mem.indexOf(u8, out.?, "refused") != null);
}

test "#495 review: the Output tab's controls on a side panel, on a row under the tabs" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: @import("../../output.zig").Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"move_panel\": {\"position\": \"right\"}}");
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    const clear = nodeOf(&h.ui, .button, "Clear") orelse return error.TestNoClear;
    try testing.expect(clear.bounds.x >= panel(&h).?.bounds.x);
}

test "move_panel (#556 review): from a key, what's typed in the same frame goes to the position list" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.view.keymap.bind("ctrl+alt+p", .move_panel);
    h.key(.p, .{ .ctrl = true, .alt = true });
    h.w.inject(.{ .text = .init("ri") });
    try h.frame();
    try h.frame();
    try testing.expect(h.view.palette_open);
    try testing.expectEqualStrings("ri", h.view.palette_query.items);
    const t = try h.contents();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("x\n", t);
}
