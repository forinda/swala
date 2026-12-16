// SPDX-License-Identifier: MIT

//! The panes along the bottom (#266): a plugin's panel, Problems and
//! Project Search under the text, each with a divider above it that the
//! pointer drags and the arrows move (zui's `splitN`), sizes kept in the
//! folder's session, the bottom maximised over the text and back.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

/// The bottom dividers, top first.
fn dividers(h: *Harness, out: []zui.semantics.Node) []zui.semantics.Node {
    var n: usize = 0;
    for (h.ui.semantics) |node| if (node.role == .separator and std.mem.eql(u8, node.label, "Panel") and n < out.len) {
        out[n] = node;
        n += 1;
    };
    return out[0..n];
}

fn textHeight(h: *Harness) f32 {
    return (nodeOf(&h.ui, .document, "text") orelse return 0).bounds.h;
}

test "panels (#266): the divider above Problems moves with the arrows: the panel grows, the text gives way" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(600, 400, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    var buf: [4]zui.semantics.Node = undefined;
    const before = dividers(&h, &buf);
    try std.testing.expectEqual(1, before.len);
    const y0 = before[0].bounds.y;
    const text0 = textHeight(&h);
    h.clickNode(.separator, "Panel");
    try h.frame();
    h.key(.up, .{});
    try h.frame();
    h.key(.up, .{});
    try h.frame();
    const after = dividers(&h, &buf);
    try std.testing.expect(after[0].bounds.y < y0 - 20);
    try std.testing.expect(textHeight(&h) < text0 - 20);
    try std.testing.expect(!std.math.isNan(h.view.pane_sizes[1]));
}

test "panels (#266): Problems and Project Search each get a divider" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try h.w.resize(600, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.view.project.show(h.view.editor.gpa, h.view.editor);
    try h.frame();
    try h.frame();
    var buf: [4]zui.semantics.Node = undefined;
    try std.testing.expectEqual(2, dividers(&h, &buf).len);
}

test "panels (#266): on a small window the text keeps a few lines, Home and End stop there" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(400, 220, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    h.clickNode(.separator, "Panel");
    try h.frame();
    h.key(.home, .{}); // the divider as high as it goes
    try h.frame();
    try std.testing.expect(textHeight(&h) >= 40);
    h.key(.end, .{}); // as low as it goes: the panel keeps its title row
    try h.frame();
    const problems = nodeOf(&h.ui, .group, "Problems") orelse return error.TestNoProblems;
    try std.testing.expect(problems.bounds.h >= 40);
}

test "panels (#266): toggle_maximized_panel gives the bottom the text's room, and back" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(600, 400, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    const text0 = textHeight(&h);
    try std.testing.expect(text0 > 0);
    try harness.runJsonForTest(&h.view, "{\"toggle_maximized_panel\": {}}");
    try h.frame();
    try std.testing.expect(h.view.panel_maximized);
    try std.testing.expect(textHeight(&h) < 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_maximized_panel\": {}}");
    try h.frame();
    try std.testing.expectEqual(text0, textHeight(&h));
}

test "panels (#266): with no pane at the bottom there's no divider and the text takes it all" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(600, 400, 1);
    try h.frame();
    var buf: [4]zui.semantics.Node = undefined;
    try std.testing.expectEqual(0, dividers(&h, &buf).len);
}
