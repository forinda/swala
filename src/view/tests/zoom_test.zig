// SPDX-License-Identifier: MIT

//! Text size and zoom (#88): `font_size` in config.json; Ctrl+= and
//! Ctrl+- zoom the text in 10% steps (50% to 300%), Ctrl+0 back to 100%,
//! Ctrl+wheel the same; the level shown in a toast, for this run only.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

/// 400 lines of "line".
const many: []const u8 = blk: {
    @setEvalBranchQuota(10_000);
    var out: [5 * 400]u8 = undefined;
    for (0..400) |k| @memcpy(out[5 * k ..][0..5], "line\n");
    const done = out;
    break :blk &done;
};

test "zoom (#88): Ctrl+= and Ctrl+- step the text's size by 10%, Ctrl+0 puts it back; each level said in a toast" {
    var h: Harness = undefined;
    try h.init(many);
    defer h.deinit();
    try h.frame();
    const base = h.view.geometry.line_h;
    h.key(.equal, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.geometry.line_h > base);
    try std.testing.expect(nodeOf(&h.ui, .status, "Text 110%") != null);
    h.key(.@"0", .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(base, h.view.geometry.line_h);
    for (0..10) |_| h.key(.minus, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.geometry.line_h < base);
    try std.testing.expect(nodeOf(&h.ui, .status, "Text 50%") != null);
    for (0..30) |_| h.key(.equal, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .status, "Text 300%") != null);
}

test "zoom (#88): font_size sets the text's size; zoom scales it" {
    var h: Harness = undefined;
    try h.init(many);
    defer h.deinit();
    try h.frame();
    const base = h.view.geometry.line_h;
    var o = h.view.options;
    o.font_size = 28;
    try h.view.setOptions(o);
    try h.frame();
    try std.testing.expect(h.view.geometry.line_h > 1.8 * base);
}

test "zoom (#88): Ctrl+wheel over the text zooms instead of scrolling; the first line shown stays first" {
    var h: Harness = undefined;
    try h.init(many);
    defer h.deinit();
    try h.w.resize(600, 400, 1);
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = 300, .y = 200 } });
    try h.frame();
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 1000 } });
    try h.frame();
    const g0 = h.view.geometry;
    const first: f64 = (g0.line0_y - 0) / -g0.line_h;
    h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = -150, .steps_y = -1 } });
    try h.frame();
    try h.frame();
    const g1 = h.view.geometry;
    try std.testing.expect(g1.line_h > g0.line_h);
    const first1: f64 = (g1.line0_y - 0) / -g1.line_h;
    try std.testing.expectApproxEqAbs(first, first1, 1);
    h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    try h.frame();
}
