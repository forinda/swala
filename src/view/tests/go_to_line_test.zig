// SPDX-License-Identifier: MIT
//! Go to Line (#193): Ctrl+G, a line and a column typed, Enter.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;

test "go to line (#193): Ctrl+G opens the field; 2:3 goes to line 2's third character; past the end, the last line's end" {
    var h: Harness = undefined;
    try h.init("one\nwé two\nthree");
    defer h.deinit();
    h.key(.g, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expect(harness.nodeOf(&h.ui, .label, "Line") != null);
    h.w.inject(.{ .text = .init("2:3") });
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .label, "2:3") != null);
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    // "wé" is three bytes: the third character starts at byte 4 + 3.
    try std.testing.expectEqual(7, h.caret());
    h.key(.g, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("99:99") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(17, h.caret());
    // Not a number: Enter goes nowhere.
    h.key(.g, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(17, h.caret());
}
