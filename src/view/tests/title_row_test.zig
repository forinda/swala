// SPDX-License-Identifier: MIT

//! The window's top row (#135): logo, menus, title and window buttons
//! in one row where swala draws the frame; the menu bar alone where the
//! desktop does.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

fn menuBar(ui: *const zui.Ui) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == .menubar) return n;
    return null;
}

test "title row: swala's frame: menus, title and window buttons in one row; its blank space moves the window" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    try h.w.resize(800, 300, 1);
    try h.frame();
    const bar = menuBar(&h.ui) orelse return error.TestNoMenuBar;
    const close = nodeOf(&h.ui, .button, "Close") orelse return error.TestNoClose;
    try std.testing.expect(nodeOf(&h.ui, .button, "Minimize") != null);
    try std.testing.expect(close.bounds.y < bar.bounds.y + bar.bounds.h); // one row
    try std.testing.expect(close.bounds.x > bar.bounds.x + bar.bounds.w);
    try std.testing.expect(nodeOf(&h.ui, .label, "Untitled — swala") != null);
    // A double click between the menus and the title: maximize.
    const p: zui.Event.Point = .{ .x = bar.bounds.x + bar.bounds.w + 20, .y = close.bounds.y + close.bounds.h / 2 };
    h.w.inject(.{ .pointer_motion = p });
    for ([_]u32{ 1000, 1100 }) |t| {
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .time = t } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .time = t } });
    }
    try h.frame();
    var maximized = false;
    for (h.w.requests()) |r| maximized = maximized or r == .maximize;
    try std.testing.expect(maximized);
}

test "title row: the desktop's frame: the menu bar alone, no window buttons" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    // The desktop draws it (KDE: the harness's window offers to).
    try std.testing.expectEqual(.server, h.w.decorations);
    try h.w.resize(800, 300, 1);
    try h.frame();
    try std.testing.expect(menuBar(&h.ui) != null);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Close"));
}

test "title row: a narrow window: the menus that fit, the rest under a \"…\" menu named More, its items still run" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    try h.w.resize(330, 300, 1);
    try h.frame();
    const bar = menuBar(&h.ui) orelse return error.TestNoMenuBar;
    const close = nodeOf(&h.ui, .button, "Minimize") orelse return error.TestNoButtons;
    try std.testing.expect(bar.bounds.x + bar.bounds.w <= close.bounds.x); // clear of the buttons
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "File") != null);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Help") == null);
    const more = nodeOf(&h.ui, .menuitem, "More") orelse return error.TestNoMore;
    try std.testing.expect(more.bounds.x + more.bounds.w <= bar.bounds.x + bar.bounds.w + 1);
    // Help is a submenu of it; its Welcome runs.
    h.clickNode(.menuitem, "More");
    try h.frame();
    h.clickNode(.menuitem, "Help");
    try h.frame();
    h.clickNode(.menuitem, "Welcome");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.welcome_shown);
}

test "title row: a wide window: every menu, no \"…\"" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    try h.w.resize(1000, 300, 1);
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Help") != null);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "More") == null);
}

test "title row: swala's frame: the line under the row runs under the menus too, not covered by them" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    h.ui.theme = zui.Theme.light;
    try h.w.resize(800, 300, 1);
    try h.frame();
    const bar = menuBar(&h.ui) orelse return error.TestNoMenuBar;
    const b = h.w.bitmap();
    const at = struct {
        fn at(bm: anytype, x: usize, yy: usize) u32 {
            return bm.pixels[yy * bm.stride + x];
        }
    }.at;
    // The line: at the right edge, the first change down from the top.
    var y: usize = 1;
    while (y < 100 and at(b, 799, y) == at(b, 799, 0)) y += 1;
    try std.testing.expect(y < 100);
    // Under "File", as at the window's right edge.
    try std.testing.expectEqual(at(b, 799, y), at(b, @intFromFloat(bar.bounds.x + 10), y));
}

test "title row: the desktop's button layout puts close on the left, before the logo and the menus" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    h.ui.system.button_layout = .{ .start = .{ .close, null, null }, .end = .{ .minimize, .maximize, null } };
    try h.w.resize(800, 300, 1);
    try h.frame();
    const bar = menuBar(&h.ui) orelse return error.TestNoMenuBar;
    const close = nodeOf(&h.ui, .button, "Close") orelse return error.TestNoClose;
    const minimize = nodeOf(&h.ui, .button, "Minimize") orelse return error.TestNoMinimize;
    try std.testing.expect(close.bounds.x + close.bounds.w <= bar.bounds.x);
    try std.testing.expect(minimize.bounds.x > bar.bounds.x + bar.bounds.w);
}

test "title row: a window too narrow for the logo and \"…\": the logo goes first, the menus never cover the buttons" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    h.ui.system.button_layout = .{ .start = .{ .close, null, null }, .end = .{ .minimize, .maximize, null } };
    var w: i32 = 60;
    while (w <= 260) : (w += 10) {
        try h.w.resize(w, 300, 1);
        try h.frame();
        const bar = menuBar(&h.ui) orelse continue;
        for ([_][]const u8{ "Close", "Minimize", "Maximize" }) |name| {
            const b = nodeOf(&h.ui, .button, name) orelse continue;
            // Each button the row has is clear of the menus.
            try std.testing.expect(b.bounds.x + b.bounds.w <= bar.bounds.x or b.bounds.x >= bar.bounds.x + bar.bounds.w);
        }
    }
}

test "title row (#588 review): the layout buttons never cover the window buttons at the start" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    h.ui.system.button_layout = .{ .start = .{ .close, null, null }, .end = .{ .minimize, .maximize, null } };
    var seen: usize = 0;
    var w: i32 = 60;
    while (w <= 400) : (w += 4) {
        try h.w.resize(w, 300, 1);
        try h.frame();
        const close = nodeOf(&h.ui, .button, "Close") orelse continue;
        if (nodeOf(&h.ui, .toggle_button, "Toggle Panel") != null) seen += 1;
        for ([_]struct { zui.semantics.Role, []const u8 }{ .{ .toggle_button, "Toggle Primary Side Bar" }, .{ .toggle_button, "Toggle Panel" }, .{ .toggle_button, "Toggle Secondary Side Bar" }, .{ .button, "Customize Layout" } }) |c| {
            const b = nodeOf(&h.ui, c[0], c[1]) orelse continue;
            try std.testing.expect(b.bounds.x >= close.bounds.x + close.bounds.w);
        }
    }
    try std.testing.expect(seen > 0);
}
