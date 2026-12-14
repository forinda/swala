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
