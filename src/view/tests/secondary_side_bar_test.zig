// SPDX-License-Identifier: MIT
//! The secondary side bar (#496): right of the editor, hidden by default;
//! `toggle_secondary_side_bar` (Ctrl+Alt+B); its width by its divider; F6
//! reaches it; it says how views come to it until they can.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const testing = std.testing;

fn bar(h: *Harness) ?zui.semantics.Node {
    return nodeOf(&h.ui, .region, "Secondary Side Bar");
}

fn text(h: *Harness) zui.semantics.Node {
    return nodeOf(&h.ui, .document, "text").?;
}

test "#496: hidden by default; Ctrl+Alt+B shows it right of the editor, the text narrower; again hides it" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    try h.frame();
    try testing.expect(bar(&h) == null);
    const w0 = text(&h).bounds.w;
    h.key(.b, .{ .ctrl = true, .alt = true });
    try h.frame();
    try h.frame();
    const b = bar(&h) orelse return error.TestNoBar;
    try testing.expect(b.bounds.x >= text(&h).bounds.x + text(&h).bounds.w - 1);
    try testing.expect(text(&h).bounds.w < w0 - 100);
    _ = nodeOf(&h.ui, .button, "Close Secondary Side Bar") orelse return error.TestNoClose;
    h.key(.b, .{ .ctrl = true, .alt = true });
    try h.frame();
    try h.frame();
    try testing.expect(bar(&h) == null);
}

test "#496: its divider moves with the arrows: wider with Left" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_secondary_side_bar\": {}}");
    try h.frame();
    try h.frame();
    const w0 = (bar(&h) orelse return error.TestNoBar).bounds.w;
    h.clickNode(.separator, "Resize Secondary Side Bar");
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    try testing.expect((bar(&h) orelse return error.TestNoBar).bounds.w > w0 + 20);
}

test "#496: F6 from the text reaches its Close button, then on to the next region" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_secondary_side_bar\": {}}");
    try h.frame();
    try h.frame();
    h.key(.f6, .{});
    try h.frame();
    try testing.expect(nodeOf(&h.ui, .button, "Close Secondary Side Bar").?.state.focused);
    // Its Close hides it and gives the text the keys.
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try testing.expect(bar(&h) == null);
    try testing.expect(text(&h).state.focused);
}

test "#496: View › Secondary Side Bar checked while it shows" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(700, 560, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_secondary_side_bar\": {}}");
    try h.frame();
    h.clickNode(.menuitem, "View");
    try h.frame();
    try testing.expect(nodeOf(&h.ui, .menuitem, "Secondary Side Bar").?.state.checked);
}

test "#496 review: hidden while the keys are elsewhere (the explorer), they stay there" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_secondary_side_bar\": {}}");
    try harness.runJsonForTest(&h.view, "{\"focus_explorer\": {}}");
    try h.frame();
    try h.frame();
    try testing.expect(!text(&h).state.focused);
    h.key(.b, .{ .ctrl = true, .alt = true });
    try h.frame();
    try h.frame();
    try testing.expect(bar(&h) == null);
    try testing.expect(!text(&h).state.focused);
}

test "#496 review: Escape on its Close gives the text the keys, the bar stays" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_secondary_side_bar\": {}}");
    try h.frame();
    try h.frame();
    h.key(.f6, .{});
    try h.frame();
    try testing.expect(nodeOf(&h.ui, .button, "Close Secondary Side Bar").?.state.focused);
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try testing.expect(text(&h).state.focused);
    try testing.expect(bar(&h) != null);
}

test "#496 review: no label repeating the region's name; its width the same with the explorer shown or not" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_secondary_side_bar\": {}}");
    try h.frame();
    try h.frame();
    try testing.expect(nodeOf(&h.ui, .label, "Secondary Side Bar") == null);
    const w0 = bar(&h).?.bounds.w;
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try h.frame();
    try h.frame();
    try testing.expect(@abs(bar(&h).?.bounds.w - w0) < 2);
}

test "#496 review: a folder opened with no session of its own starts with the bar hidden" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    h.view.secondary.shown = true;
    h.view.secondary.width = 0.3;
    h.view.dock.width = 0.4; // #556 review: the side panel's width too
    @import("../../session.zig").reset(&h.view);
    try testing.expect(!h.view.secondary.shown);
    try testing.expect(std.math.isNan(h.view.secondary.width));
    try testing.expect(std.math.isNan(h.view.dock.width));
}
