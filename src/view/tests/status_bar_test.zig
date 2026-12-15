// SPDX-License-Identifier: MIT

//! The status bar (#139): the problems on the left, a button opening
//! their panel; the caret's place, tab size, line ending and language on
//! the right.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

fn bar(h: *Harness) !void {
    h.view.status_bar_shown = true;
    try h.w.resize(800, 300, 1);
    try h.frame();
}

test "status bar: Ln and Col follow the caret; tab size, line ending and language on the right" {
    var h: Harness = undefined;
    try h.init("one\ntwo three");
    defer h.deinit();
    try bar(&h);
    try std.testing.expect(nodeOf(&h.ui, .label, "Ln 1, Col 1") != null);
    h.key(.down, .{});
    h.key(.end, .{});
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "Ln 2, Col 10") != null);
    try std.testing.expect(nodeOf(&h.ui, .label, "Tab Size: 4") != null);
    try std.testing.expect(nodeOf(&h.ui, .label, "Plain Text") != null);
    // Several carets: how many.
    h.key(.up, .{});
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"add_cursor\": {}}");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "2 selections") != null);
}

test "status bar: the problems, a button opening their panel; a group, not a live region" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    try bar(&h);
    const b = nodeOf(&h.ui, .button, "No problems") orelse return error.TestNoProblems;
    for (h.ui.semantics) |n| if (n.role == .status) return error.TestStatusRegion;
    h.clickNode(.button, "No problems");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.problems.open);
    _ = b;
}

test "status bar: the file's language server, a button saying which program runs and how (#151)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: harness.LspRig = undefined;
    try r.init("const a = 1;\n");
    defer r.deinit();
    r.view.status_bar_shown = true;
    try r.w.resize(800, 300, 1);
    try r.frame();
    const b = nodeOf(&r.ui, .button, "zls") orelse return error.TestNoServerItem;
    try std.testing.expectEqualStrings("zig language server: zls, running", b.description);
    // Pressed: said in the window.
    const p: zui.Event.Point = .{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 };
    r.w.inject(.{ .pointer_motion = p });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
    try r.frame();
    try r.frame();
    try std.testing.expectEqualStrings("zig language server: zls, running", r.view.notice.text());
}
