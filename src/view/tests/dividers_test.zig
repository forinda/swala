// SPDX-License-Identifier: MIT

//! Region lines (#169): one subtle color under the title row, under the
//! tab strip and between tabs, along the panels and the status bar.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const divider = @import("../../divider.zig");

test "dividers: under the tab strip and between tabs, in the divider color" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    try harness.runJsonForTest(&h.view, "{\"show_welcome\": {}}");
    try h.frame();
    const tabs = for (h.ui.semantics) |n| {
        if (n.role == .tab_list) break n;
    } else return error.TestNoTabs;
    const f = try h.built();
    var buf: [64]zui.DrawList.Rect = undefined;
    const lines = harness.rectsOf(&f, divider.color(&f), &buf);
    var under = false;
    var between: usize = 0;
    for (lines) |r| {
        if (r.h <= 2 and r.y >= tabs.bounds.y + tabs.bounds.h - 2 and r.y <= tabs.bounds.y + tabs.bounds.h and r.w >= tabs.bounds.w) under = true;
        if (r.w <= 2 and r.y >= tabs.bounds.y and r.y + r.h <= tabs.bounds.y + tabs.bounds.h + 1) between += 1;
    }
    try std.testing.expect(under);
    try std.testing.expect(between >= 1); // Welcome | Untitled... at least one tab with a line after it
}

test "dividers: the problems panel's edge in the divider color, not the border's" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    const f = try h.built();
    var buf: [64]zui.DrawList.Rect = undefined;
    var wide = false;
    for (harness.rectsOf(&f, divider.color(&f), &buf)) |r| {
        if (r.h <= 2 and r.w >= 200) wide = true;
    }
    try std.testing.expect(wide);
}

test "dividers: a theme's divider color draws swala's region lines, as zui's split dividers" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    const pink = zui.Color.hex(0xff00ff);
    h.ui.theme.colors.divider = pink;
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    const panel = for (h.ui.semantics) |n| {
        if (std.mem.eql(u8, n.label, "Problems")) break n;
    } else return error.TestNoProblems;
    const f = try h.built();
    var buf: [64]zui.DrawList.Rect = undefined;
    // Each line at its own place: zui's split divider right above the
    // problems panel, swala's line under the tab strip well above it.
    var split = false;
    var region = false;
    for (harness.rectsOf(&f, pink, &buf)) |r| {
        if (r.h > 2 or r.w < 200) continue;
        if (r.y < panel.bounds.y and r.y >= panel.bounds.y - 2) split = true;
        if (r.y + r.h < panel.bounds.y - 20) region = true;
    }
    try std.testing.expect(split);
    try std.testing.expect(region);
}
