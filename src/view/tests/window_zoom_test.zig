// SPDX-License-Identifier: MIT

//! Window zoom (#191): Ctrl+Shift+= and Ctrl+Shift+- scale the whole
//! window in 10% steps (50% to 300%) through zui's `Ui.zoom`,
//! Ctrl+Shift+0 back to `window_zoom` in config.json; the level said in
//! a toast.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

test "window zoom (#191): Ctrl+Shift+= and Ctrl+Shift+- scale the window by 10%, Ctrl+Shift+0 puts it back; each level said in a toast; the text's zoom apart" {
    var h: Harness = undefined;
    try h.init("const x = 1;\n");
    defer h.deinit();
    try h.frame();
    try std.testing.expectEqual(1, h.ui.zoom);
    h.key(.equal, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectApproxEqAbs(1.1, h.ui.zoom, 0.001);
    try std.testing.expectEqual(100, h.view.zoom); // the text's own stays
    try std.testing.expect(nodeOf(&h.ui, .status, "Window 110%") != null);
    h.key(.@"0", .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqual(1, h.ui.zoom);
    for (0..10) |_| h.key(.minus, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectApproxEqAbs(0.5, h.ui.zoom, 0.001);
    try std.testing.expect(nodeOf(&h.ui, .status, "Window 50%") != null);
    for (0..30) |_| h.key(.equal, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectApproxEqAbs(3, h.ui.zoom, 0.001);
}

test "window zoom (#191): window_zoom in config.json is where it starts and where Ctrl+Shift+0 goes back to" {
    var h: Harness = undefined;
    try h.init("const x = 1;\n");
    defer h.deinit();
    var o = h.view.options;
    o.window_zoom = 150;
    try h.view.setOptions(o);
    try h.frame();
    try h.frame();
    try std.testing.expectApproxEqAbs(1.5, h.ui.zoom, 0.001);
    h.key(.equal, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectApproxEqAbs(1.6, h.ui.zoom, 0.001);
    h.key(.@"0", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectApproxEqAbs(1.5, h.ui.zoom, 0.001);
}

test "window zoom (#191): window_zoom read from config.json, 50 to 300" {
    const config = @import("../../config.zig");
    var o: config.Options = .{};
    try o.set("window_zoom", .{ .integer = 125 });
    try std.testing.expectEqual(125, o.window_zoom);
    try std.testing.expectError(error.BadValue, o.set("window_zoom", .{ .integer = 20 }));
    try std.testing.expectError(error.BadValue, o.set("window_zoom", .{ .integer = 400 }));
    try std.testing.expectError(error.BadValue, o.set("window_zoom", .{ .float = 1.5 }));
}

test "window zoom (#191): a click after a resize at the same scale lands where it's drawn, zoomed or not" {
    var h: Harness = undefined;
    try h.init("one\ntwo\nthree\n");
    defer h.deinit();
    var o = h.view.options;
    o.window_zoom = 200;
    try h.view.setOptions(o);
    try h.frame();
    try h.frame();
    // In a 300 × 120 window at 200%, the first line is what shows.
    const p = h.at(0, 2);
    // The window resized at the same scale, clicked in the same turn.
    h.w.inject(.{ .resize = .{ .width = h.w.width, .height = h.w.height, .scale = 1 } });
    h.click(p);
    try h.frame();
    try std.testing.expectEqual(2, h.caret());
}

test "window zoom (#191): a key bound to set_option window_zoom moves the window, even to config.json's value" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    try std.testing.expectEqual(0, try h.view.keymap.apply("{ \"ctrl+l\": { \"set_option\": { \"name\": \"window_zoom\", \"value\": 100 } } }", "keymap.json"));
    h.view.window_zoom = 130;
    h.key(.l, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(100, h.view.window_zoom);
}
