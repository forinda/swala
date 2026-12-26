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

test "go to line (#193): a number typed in the frame Ctrl+G came in goes to the field, not the text" {
    var h: Harness = undefined;
    try h.init("one\ntwo\nthree");
    defer h.deinit();
    h.key(.g, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("2") });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expectEqualStrings(":2", h.view.palette_query.items); // #347: after the box's prefix
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("one\ntwo\nthree", t);
}

test "go to line (#193): a column past 4096 bytes, whole characters across the copy's edge" {
    const go = @import("../go_to_line.zig");
    var text: [6000]u8 = undefined;
    @memset(text[0..5000], 'a');
    var h: Harness = undefined;
    try h.init(text[0..5000]);
    defer h.deinit();
    try std.testing.expectEqual(5000, go.offsetOf(&h.view, .{ .line = 1, .column = 5001 }));
    var h2: Harness = undefined;
    @memset(text[0..4095], 'a');
    @memcpy(text[4095..4098], "éz");
    try h2.init(text[0..4098]);
    defer h2.deinit();
    try std.testing.expectEqual(4097, go.offsetOf(&h2.view, .{ .line = 1, .column = 4097 }));
}
