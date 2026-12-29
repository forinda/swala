// SPDX-License-Identifier: MIT

//! Editor groups in rows and columns (#609): a tab or a file dragged to a
//! side of a group's text opens in a new group there, to its middle in
//! that group; Move to Group's New Group Left, Right, Above and Below;
//! `move_to_group`'s `side`; a group in a lower row used as any other;
//! the session keeps the rows.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const Files = @import("../../files.zig").Files;
const groups = @import("../groups.zig");
const testing = std.testing;

/// a.txt, b.txt and c.txt open in tabs, a.txt shown.
const Tabs = struct {
    p: ProjectFixture,
    open: [3]*Files.Open,
    path_buf: [3][std.fs.max_path_bytes]u8,

    fn init(t: *Tabs, h: *Harness) !void {
        try t.p.init(h);
        errdefer t.p.deinit();
        try t.p.withFiles(h);
        h.view.open_file = null;
        // Absolute: a session keeps only those.
        var root: [std.fs.max_path_bytes]u8 = undefined;
        const n = try std.Io.Dir.cwd().realPathFile(testing.io, h.view.project.root, &root);
        for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }, 0..) |name, i| {
            try t.p.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = name });
            const path = try std.fmt.bufPrint(&t.path_buf[i], "{s}/{s}", .{ root[0..n], name });
            t.open[i] = try t.p.files.?.open(path);
        }
        try h.view.showOpen(t.open[0]);
        try h.w.resize(1000, 700, 1);
        try h.frame();
        try h.frame();
    }

    fn deinit(t: *Tabs, h: *Harness) void {
        h.view.show(&h.editor, null, null) catch {};
        t.p.deinit();
    }
};

fn frames(h: *Harness, n: usize) !void {
    for (0..n) |_| try h.frame();
}

fn shown(h: *Harness) []const u8 {
    return std.fs.path.basename(h.view.document.?.path);
}

/// Group `k`'s tab names, in order.
fn tabsOf(h: *Harness, k: usize, buf: *[8][]const u8) []const []const u8 {
    const list = if (k == h.view.group or h.view.groups.items.len == 0) h.view.tabs.items else h.view.groups.items[k].saved.?.tabs.items;
    var n: usize = 0;
    for (list) |o| if (!o.stand_in and n < buf.len) {
        buf[n] = std.fs.path.basename(o.doc.path);
        n += 1;
    };
    return buf[0..n];
}

fn hasTab(h: *Harness, k: usize, name: []const u8) bool {
    var buf: [8][]const u8 = undefined;
    for (tabsOf(h, k, &buf)) |t| if (std.mem.eql(u8, t, name)) return true;
    return false;
}

/// The middle of the `n`th node (from 0) of `role` and `label`.
fn centreOf(h: *Harness, role: zui.semantics.Role, label: []const u8, n: usize) ?struct { x: f32, y: f32 } {
    var k: usize = 0;
    for (h.ui.semantics) |nd| if (nd.role == role and std.mem.eql(u8, nd.label, label)) {
        if (k == n) return .{ .x = nd.bounds.x + nd.bounds.w / 2, .y = nd.bounds.y + nd.bounds.h / 2 };
        k += 1;
    };
    return null;
}

fn ctrl(h: *Harness, down: bool) void {
    h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = down } });
}

/// Tab `label` pressed and dragged out of its strip to (x, y), held
/// there for a frame; `drop` lets go.
fn dragTab(h: *Harness, label: []const u8, x: f32, y: f32, drop: bool) !void {
    const from = centreOf(h, .tab, label, 0) orelse return error.TestNoTab;
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = from.x + 12, .y = from.y + 12 } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = x + 1, .y = y } });
    try h.frame();
    if (drop) try release(h, x + 1, y);
}

fn release(h: *Harness, x: f32, y: f32) !void {
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
    try frames(h, 3);
}

fn body(h: *Harness, k: usize) zui.DrawList.Rect {
    return h.view.cells[k].body;
}

fn status(h: *Harness, words: []const u8) bool {
    for (h.ui.semantics) |n| if (n.role == .status and std.mem.indexOf(u8, n.label, words) != null) return true;
    return false;
}

test "groups (#609): a tab dragged over a group's right quarter says where it'd go; dropped, it opens in a new group there" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    const b = body(&h, 0);
    try dragTab(&h, "b.txt", b.x + b.w - 20, b.y + b.h / 2, false);
    try testing.expect(status(&h, "Drop to move b.txt to a new group to the right"));
    try release(&h, b.x + b.w - 19, b.y + b.h / 2);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expectEqual(1, h.view.group);
    try testing.expectEqualStrings("b.txt", shown(&h));
    try testing.expect(!hasTab(&h, 0, "b.txt") and hasTab(&h, 0, "a.txt") and hasTab(&h, 0, "c.txt"));
}

test "groups (#609): each side's zone puts the new group there: left first, below stacked in the column" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    var b = body(&h, 0);
    try dragTab(&h, "b.txt", b.x + 10, b.y + b.h / 2, true);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expectEqual(0, h.view.group);
    try testing.expect(hasTab(&h, 0, "b.txt") and hasTab(&h, 1, "a.txt"));
    // c.txt from the right group to below it.
    groups.focus(&h.view, 1);
    try frames(&h, 2);
    b = body(&h, 1);
    try dragTab(&h, "c.txt", b.x + b.w / 2, b.y + b.h - 10, true);
    try testing.expectEqual(3, groups.count(&h.view));
    try testing.expect(h.view.groups.items[2].below);
    try testing.expect(hasTab(&h, 2, "c.txt"));
    // Laid out under it: the same column, its strip under its text.
    try testing.expectEqual(h.view.cells[1].body.x, h.view.cells[2].strip.x);
    try testing.expect(h.view.cells[2].strip.y > h.view.cells[1].body.y);
    // Above: in its place, it pushed down.
    b = body(&h, 2);
    try dragTab(&h, "c.txt", b.x + b.w / 2, b.y + 4, true);
    // Its group's only tab: shown in both, the new one over it.
    try testing.expectEqual(4, groups.count(&h.view));
    try testing.expectEqual(2, h.view.group);
    try testing.expect(h.view.groups.items[2].below and h.view.groups.items[3].below);
    try testing.expect(hasTab(&h, 2, "c.txt") and hasTab(&h, 3, "c.txt"));
}

test "groups (#609): a tab dropped in another group's middle or strip moves there; Ctrl copies; its only tab on its own side splits" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"split_editor\": {}}");
    try frames(&h, 2);
    // Group 2 has a.txt alone; b.txt from group 1 to its middle.
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    var b = body(&h, 1);
    try dragTab(&h, "b.txt", b.x + b.w / 2, b.y + b.h / 2, true);
    try testing.expect(hasTab(&h, 1, "b.txt") and !hasTab(&h, 0, "b.txt"));
    // c.txt with Ctrl to group 2's strip: in both.
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    const s = h.view.cells[1].strip;
    ctrl(&h, true);
    try dragTab(&h, "c.txt", s.x + s.w - 30, s.y + s.h / 2, true);
    ctrl(&h, false);
    try testing.expect(hasTab(&h, 1, "c.txt") and hasTab(&h, 0, "c.txt"));
    try testing.expectEqual(2, groups.count(&h.view));
    // A group's only tab to its own side: the file in both.
    try harness.runJsonForTest(&h.view, "{\"close_other_tabs\": {}}");
    try frames(&h, 2);
    b = body(&h, h.view.group);
    var only: [8][]const u8 = undefined;
    const name = tabsOf(&h, h.view.group, &only)[0];
    var nb: [16]u8 = undefined;
    const label = try std.fmt.bufPrint(&nb, "{s}", .{name});
    try dragTab(&h, label, b.x + b.w / 2, b.y + b.h - 8, true);
    try testing.expectEqual(3, groups.count(&h.view));
}

test "groups (#609): Escape while dragging a tab moves nothing" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    const b = body(&h, 0);
    try dragTab(&h, "b.txt", b.x + b.w - 20, b.y + b.h / 2, false);
    h.key(.escape, .{});
    try h.frame();
    try release(&h, b.x + b.w - 20, b.y + b.h / 2);
    try testing.expectEqual(1, groups.count(&h.view));
    try testing.expect(hasTab(&h, 0, "b.txt"));
}

test "groups (#609): at four groups a side drops in that group, said so" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    for (0..3) |_| {
        try harness.runJsonForTest(&h.view, "{\"split_editor\": {}}");
        try frames(&h, 2);
    }
    try testing.expectEqual(4, groups.count(&h.view));
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    const b = body(&h, 0);
    // a.txt: the first tab (a narrow strip's others under its buttons).
    try dragTab(&h, "a.txt", b.x + 6, b.y + b.h / 2, false);
    try testing.expect(status(&h, "At most 4 editor groups"));
    try release(&h, b.x + 6, b.y + b.h / 2);
    try testing.expectEqual(4, groups.count(&h.view));
    try testing.expect(hasTab(&h, 0, "a.txt"));
}

test "groups (#609): the Welcome tab dragged to a side moves to a new group there, Ctrl or not" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.view.showWelcome();
    try frames(&h, 2);
    const b = body(&h, 0);
    ctrl(&h, true);
    try dragTab(&h, "Welcome", b.x + b.w - 10, b.y + b.h / 2, true);
    ctrl(&h, false);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expect(h.view.welcome);
    try testing.expect(!h.view.groups.items[0].saved.?.welcome);
}

test "groups (#609): Move to Group's New Group Below stacks a group; move_to_group takes a side, only with 0" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    const tab = centreOf(&h, .tab, "b.txt", 0).?;
    h.w.inject(.{ .pointer_motion = .{ .x = tab.x, .y = tab.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = tab.x, .y = tab.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = tab.x, .y = tab.y } });
    try frames(&h, 2);
    h.clickNode(.menuitem, "Move to Group");
    try frames(&h, 2);
    for ([_][]const u8{ "New Group Left", "New Group Right", "New Group Above", "New Group Below" }) |l| try testing.expect(nodeOf(&h.ui, .menuitem, l) != null);
    h.clickNode(.menuitem, "New Group Below");
    try frames(&h, 2);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expect(h.view.groups.items[1].below);
    try testing.expect(hasTab(&h, 1, "b.txt"));
    // Above group 2 by the command, a.txt shown in group 1.
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0, \"side\": \"up\"}}");
    try frames(&h, 2);
    try testing.expectEqual(3, groups.count(&h.view));
    try testing.expect(!h.view.groups.items[0].below and h.view.groups.items[1].below);
    try testing.expectError(error.BadArguments, harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 2, \"side\": \"left\"}}"));
}

test "groups (#609): a group in a lower row: a click on its tab gives it the keys, typing lands in it, the find bar over it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0, \"side\": \"down\"}}");
    try frames(&h, 2);
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    // a.txt moved to the lower group: its tab there.
    const tab = centreOf(&h, .tab, "a.txt", 0) orelse return error.TestNoTab;
    try testing.expect(tab.y > h.view.cells[0].body.y);
    h.w.inject(.{ .pointer_motion = .{ .x = tab.x, .y = tab.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = tab.x, .y = tab.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = tab.x, .y = tab.y } });
    try frames(&h, 2);
    try testing.expectEqual(1, h.view.group);
    h.w.inject(.{ .text = .init("Z") });
    try frames(&h, 2);
    try testing.expectEqualStrings("a.txt", shown(&h));
    try testing.expect(h.view.document.?.modified());
    h.key(.f, .{ .ctrl = true });
    try frames(&h, 3);
    const field = nodeOf(&h.ui, .text_input, "Find") orelse return error.TestNoFind;
    try testing.expect(field.bounds.y >= h.view.cells[1].body.y);
}

test "groups (#609): stacked groups kept in the session come back stacked" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0, \"side\": \"down\"}}");
    try frames(&h, 2);
    const session = @import("../../session.zig");
    h.view.recent_store = .{ .io = testing.io, .dir = t.p.tmp.dir };
    try testing.expect(session.syncNow(&h.view));
    try groups.joinAll(&h.view);
    try testing.expectEqual(1, groups.count(&h.view));
    try testing.expect(try session.restore(&h.view));
    try frames(&h, 2);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expect(h.view.groups.items[1].below);
}

test "groups (#609): a file from another app dropped on a side opens in a new group there; a drop that opens nothing leaves no group" {
    // ponytail: `file://` URIs of Windows paths not tested (as drop_test).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    var out = testing.tmpDir(.{});
    defer out.cleanup();
    try out.dir.writeFile(testing.io, .{ .sub_path = "o.txt", .data = "from outside" });
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const n = try out.dir.realPathFile(testing.io, ".", &real);
    var ubuf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const b = body(&h, 0);
    const drop = struct {
        fn at(hh: *Harness, uris: []const u8, x: f32, y: f32) !void {
            hh.w.inject(.{ .drag_enter = .{ .x = x, .y = y, .uris = true } });
            try hh.frame();
            hh.w.inject(.{ .drag_motion = .{ .x = x, .y = y } });
            try hh.frame();
            try hh.w.dropFrom(uris, x, y);
            try frames(hh, 3);
        }
    }.at;
    try drop(&h, try std.fmt.bufPrint(&ubuf, "file://{s}/o.txt\r\n", .{real[0..n]}), b.x + 8, b.y + b.h / 2);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expectEqual(0, h.view.group);
    try testing.expectEqualStrings("o.txt", shown(&h));
    // A file gone: nothing opens, the new group goes again (said in
    // the log).
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const b2 = body(&h, 1);
    try drop(&h, try std.fmt.bufPrint(&ubuf, "file://{s}/gone.txt\r\n", .{real[0..n]}), b2.x + b2.w / 2, b2.y + b2.h - 8);
    try testing.expectEqual(2, groups.count(&h.view));
}

test "groups (#609): golden: [b over c] [a], b.txt dragged over a's left quarter" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(800, 500, 1);
    try frames(&h, 2);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0, \"side\": \"right\"}}");
    try frames(&h, 2);
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    try h.view.showOpen(t.open[2]);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0, \"side\": \"down\"}}");
    try frames(&h, 2);
    try testing.expectEqual(3, groups.count(&h.view));
    try testing.expect(hasTab(&h, 0, "b.txt") and hasTab(&h, 1, "c.txt") and hasTab(&h, 2, "a.txt"));
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    const b = body(&h, 2);
    try dragTab(&h, "b.txt", b.x + 10, b.y + b.h / 2, false);
    try frames(&h, 1);
    const full = h.w.bitmap();
    const y0: usize = @intFromFloat(h.view.cells[0].strip.y);
    const crop: zui.Bitmap = .{ .pixels = full.pixels[y0 * full.stride ..], .width = full.width, .height = @intCast(@as(usize, @intCast(full.height)) - y0), .stride = full.stride };
    try zui.testing.golden.expectMatchesFile(crop, "src/testdata/golden/groups_grid_dark.png");
    h.key(.escape, .{});
    try release(&h, b.x + 10, b.y + b.h / 2);
}

test "groups (#609 review): with the bottom dock open a group's drop zones stop above it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"toggle_panel\": {}}");
    try frames(&h, 3);
    const dock = h.view.dock.rect;
    try testing.expect(dock.h > 0);
    // Over the dock: no group's zone.
    try dragTab(&h, "b.txt", dock.x + dock.w / 2, dock.y + dock.h / 2, false);
    try testing.expect(!status(&h, "Drop to"));
    // Just above it: below.
    h.w.inject(.{ .pointer_motion = .{ .x = dock.x + dock.w / 2, .y = dock.y - 10 } });
    try h.frame();
    try testing.expect(status(&h, "new group below"));
    try release(&h, dock.x + dock.w / 2, dock.y - 10);
    try testing.expectEqual(2, groups.count(&h.view));
}

test "groups (#609 review): the words say move or copy as the drop does; files from another app always open" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"split_editor\": {}}");
    try frames(&h, 2);
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    const b = body(&h, 0);
    try dragTab(&h, "b.txt", b.x + b.w / 2, b.y + b.h - 10, false);
    try testing.expect(status(&h, "Drop to move b.txt to a new group below"));
    ctrl(&h, true);
    h.w.inject(.{ .pointer_motion = .{ .x = b.x + b.w / 2, .y = b.y + b.h - 11 } });
    try h.frame();
    try testing.expect(status(&h, "Drop to copy b.txt to a new group below"));
    ctrl(&h, false);
    h.key(.escape, .{});
    try release(&h, b.x + b.w / 2, b.y + b.h - 11);
}

test "groups (#609, #606 review): a page beside its own group asks for a file there, not in the group with the keys" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try testing.expect(try groups.split(&h.view));
    try frames(&h, 2);
    groups.focus(&h.view, 1);
    // The new group: a stand-in behind a page, no file.
    try h.view.showAbout();
    try h.view.closeTabNow(t.open[0]);
    try frames(&h, 2);
    try testing.expect(groups.count(&h.view) == 2 and !@import("../tabs.zig").fileBehind(&h.view));
    groups.focus(&h.view, 0);
    try h.view.showWelcome();
    try frames(&h, 2);
    const b = body(&h, 0);
    try dragTab(&h, "Welcome", b.x + 10, b.y + b.h / 2, false);
    // The keys to the second group mid-drag: the Welcome tab's own group
    // still has its files.
    groups.focus(&h.view, 1);
    h.w.inject(.{ .pointer_motion = .{ .x = b.x + 11, .y = b.y + b.h / 2 } });
    try frames(&h, 2);
    try testing.expect(!status(&h, "Show a file in this group first"));
    try testing.expect(status(&h, "Drop to move Welcome to a new group to the left"));
    h.key(.escape, .{});
    try release(&h, b.x + 11, b.y + b.h / 2);
}

test "groups (#609, #606 review): a group's only file split beside it says copy: the file stays" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.view.closeTabNow(t.open[1]);
    try h.view.closeTabNow(t.open[2]);
    try frames(&h, 2);
    const b = body(&h, 0);
    try dragTab(&h, "a.txt", b.x + b.w - 20, b.y + b.h / 2, false);
    try testing.expect(status(&h, "Drop to copy a.txt to a new group to the right"));
    h.key(.escape, .{});
    try release(&h, b.x + b.w - 19, b.y + b.h / 2);
}

test "groups (#609 review): Split Editor Down, Up and Left are commands in the palette" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"split_editor_down\": {}}");
    try frames(&h, 2);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expect(h.view.groups.items[1].below);
    try testing.expect(hasTab(&h, 0, "a.txt") and hasTab(&h, 1, "a.txt"));
    try harness.runJsonForTest(&h.view, "{\"split_editor_left\": {}}");
    try frames(&h, 2);
    try testing.expectEqual(3, groups.count(&h.view));
    try testing.expectEqual(0, h.view.group); // a column before the others;
    try harness.runJsonForTest(&h.view, "{\"split_editor_up\": {}}");
    try frames(&h, 2);
    try testing.expectEqual(4, groups.count(&h.view));
    const cmds = @import("../../commands.zig");
    for ([_][]const u8{ "split_editor_down", "split_editor_up", "split_editor_left" }) |n| {
        const sp = cmds.find(n) orelse return error.TestNoCommand;
        try testing.expect(sp.title != null);
    }
}

test "groups (#609 review): the find bar's room only in the group it's over" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"split_editor_down\": {}}");
    try frames(&h, 2);
    groups.focus(&h.view, 0);
    try frames(&h, 2);
    const before = centreOf(&h, .document, "a.txt", 1) orelse centreOf(&h, .text_input, "a.txt", 1);
    h.key(.f, .{ .ctrl = true });
    try frames(&h, 6);
    const after = centreOf(&h, .document, "a.txt", 1) orelse centreOf(&h, .text_input, "a.txt", 1);
    if (before) |x| try testing.expectEqual(x.y, after.?.y);
}

test "groups (#609 review): strips and Move to Group name a group by its place" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try harness.runJsonForTest(&h.view, "{\"split_editor_down\": {}}");
    try frames(&h, 2);
    try testing.expect(nodeOf(&h.ui, .tab_list, "Group 1 (top), Open Files") != null);
    try testing.expect(nodeOf(&h.ui, .tab_list, "Group 2 (bottom), Open Files") != null);
}

test "groups (#609 review): a session's column whose first group's files are gone comes back a column of its own" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    // x | [gone over z]: z its own column, not under x.
    var text_buf: [3 * std.fs.max_path_bytes]u8 = undefined;
    const a = t.open[0].doc.path;
    const c = t.open[2].doc.path;
    const text = try std.fmt.bufPrint(&text_buf, "file {s}\ngroup\nfile /nowhere/gone.txt\ngroup below\nfile {s}\n", .{ a, c });
    var nb: [64]u8 = undefined;
    try t.p.tmp.dir.createDirPath(testing.io, "sessions");
    try t.p.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&nb, "sessions/{x:0>16}.txt", .{std.hash.Wyhash.hash(0, h.view.project.root)}), .data = text });
    h.view.recent_store = .{ .io = testing.io, .dir = t.p.tmp.dir };
    try testing.expect(try @import("../../session.zig").restore(&h.view));
    try frames(&h, 2);
    try testing.expectEqual(2, groups.count(&h.view));
    try testing.expect(!h.view.groups.items[1].below);
}

test "grammars (#606 review): Reload Plugins' grammar tried again gives the shown file and other groups' its new parse" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    const fs = &p.files.?;
    fs.parsing = .{};
    const json = @import("../../syntax/languages.zig").byName("json").?;
    fs.set.crashed[@import("../../syntax/languages.zig").indexOf(json)] = true;
    try p.tmp.dir.writeFile(testing.io, .{ .sub_path = "x.json", .data = "{}" });
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(testing.io, h.view.project.root, &root);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const o = try fs.open(try std.fmt.bufPrint(&pb, "{s}/x.json", .{root[0..n]}));
    try h.view.showOpen(o);
    try h.frame();
    try testing.expectEqual(null, h.view.syntax.?.background);
    var back: [4]*const @import("../../syntax/languages.zig").Language = undefined;
    _ = try fs.retryGrammars(&back);
    groups.resyncSyntax(&h.view, fs);
    try testing.expect(h.view.syntax.?.background != null);
    try testing.expectEqual(o.background, h.view.syntax.?.background);
}
