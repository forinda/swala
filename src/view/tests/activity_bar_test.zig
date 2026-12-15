// SPDX-License-Identifier: MIT

//! The activity bar (#164): a button per view down the left edge, the
//! open ones pressed; a folder opened shows the explorer.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;

test "activity bar: a button per view; a click opens its view and presses its button" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.view.activity_bar_shown = true;
    try h.w.resize(600, 400, 1);
    try h.frame();
    const bar = for (h.ui.semantics) |n| {
        if (n.role == .toolbar and std.mem.eql(u8, n.label, "Views")) break n;
    } else return error.TestNoBar;
    try std.testing.expectEqual(0, bar.bounds.x);
    for ([_][]const u8{ "Explorer", "Search", "Problems" }) |l| {
        const b = nodeOf(&h.ui, .toggle_button, l) orelse return error.TestNoButton;
        try std.testing.expect(!b.state.pressed);
    }
    try std.testing.expect(!nodeOf(&h.ui, .toggle_button, "Settings").?.state.pressed);
    h.clickNode(.toggle_button, "Explorer");
    try h.frame();
    try h.frame(); // run as the menus' actions are: the next frame
    try std.testing.expect(h.view.explorer.shown);
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Explorer").?.state.pressed);
    h.clickNode(.toggle_button, "Problems");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.problems.open);
}

test "activity bar: opening a folder shows the explorer" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &buf);
    try h.view.setProject(null, buf[0..n]);
    try std.testing.expect(h.view.explorer.shown);
}
