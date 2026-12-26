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
    try testing.expectEqual(.right, h.view.options.panel_position);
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
    try testing.expectEqual(.right, h.view.options.panel_position);
    try testing.expect(h.view.panel_moved);
}

test "#495: F6 from the text reaches a panel on the left" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try open(&h, "left");
    var reached = false;
    for (0..6) |_| {
        h.key(.f6, .{});
        try h.frame();
        for (h.ui.semantics) |n| if (n.state.focused and (n.role == .tab_list or n.role == .tab) and n.bounds.x < text(&h).bounds.x) {
            reached = true;
        };
    }
    try testing.expect(reached);
}
