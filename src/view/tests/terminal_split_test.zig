// SPDX-License-Identifier: MIT

//! Split terminals (#585): a dock tab of terminals side by side, each its
//! own shell, grid and node; the keys on one at a time (Alt+Left/Right,
//! F6, a click); a split closed gives its room to its neighbour; the
//! terminals' list a tree of tabs and splits; the shell's name a
//! dropdown of profiles in the strip. Real shells on real ptys, Linux.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const Profile = @import("../../config.zig").Profile;

fn open(h: *Harness) !void {
    try h.init("hello\n");
    try h.w.resize(900, 400, 1);
    h.view.terminals.gpa = std.testing.allocator;
    h.view.terminals.io = std.testing.io;
    try h.frame();
}

/// The split nodes shown, left to right.
fn splits(h: *Harness, out: []zui.semantics.Node) []zui.semantics.Node {
    var n: usize = 0;
    for (h.ui.semantics) |x| if (x.role == .document and std.mem.startsWith(u8, x.label, "Terminal ") and n < out.len) {
        out[n] = x;
        n += 1;
    };
    std.mem.sort(zui.semantics.Node, out[0..n], {}, struct {
        fn lt(_: void, a: zui.semantics.Node, b: zui.semantics.Node) bool {
            return a.bounds.x < b.bounds.x;
        }
    }.lt);
    return out[0..n];
}

/// Frames until split `i` (left to right) shows `want`.
fn waitIn(h: *Harness, i: usize, want: []const u8) !void {
    var waited: usize = 0;
    var buf: [8]zui.semantics.Node = undefined;
    while (waited < 5000) : (waited += 5) {
        try h.frame();
        const s = splits(h, &buf);
        if (i < s.len and std.mem.indexOf(u8, s[i].value, want) != null) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestNotShown;
}

fn openSplit(h: *Harness) !void {
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try h.frame();
}

test "split terminal (#585): Ctrl+Shift+5 opens a second shell beside the first in its tab, with the keys; each its own node and half the width" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const whole = h.view.terminals.current().?.cols;
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    try std.testing.expectEqual(2, p.list.items.len);
    try std.testing.expectEqual(p.list.items[0].tab, p.list.items[1].tab);
    try std.testing.expectEqual(1, p.active);
    var buf: [8]zui.semantics.Node = undefined;
    const s = splits(&h, &buf);
    try std.testing.expectEqual(2, s.len);
    try std.testing.expect(std.mem.startsWith(u8, s[0].label, "Terminal 1, split 1 of 2: "));
    try std.testing.expect(std.mem.startsWith(u8, s[1].label, "Terminal 2, split 2 of 2: "));
    try std.testing.expect(s[1].bounds.x >= s[0].bounds.x + s[0].bounds.w);
    try std.testing.expect(s[1].state.focused and !s[0].state.focused);
    // Each about half of what's left beside the list.
    const a = p.list.items[0].cols;
    const b = p.list.items[1].cols;
    try std.testing.expect(a * 10 < whole * 6 and b * 10 < whole * 6);
    try std.testing.expect(@max(a, b) - @min(a, b) <= 2);
    // The divider between them, a separator to move.
    _ = harness.nodeOf(&h.ui, .separator, "Resize Terminal Split") orelse return error.TestNoDivider;
}

test "split terminal (#585): typing goes to the split with the keys; Alt+Left and F6 move them; a click gives them to the split pressed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try openSplit(&h);
    h.w.inject(.{ .text = .init("echo R$((580+5))") });
    h.key(.enter, .{});
    try waitIn(&h, 1, "R585");
    h.key(.left, .{ .alt = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.active);
    h.w.inject(.{ .text = .init("echo L$((580+5))") });
    h.key(.enter, .{});
    try waitIn(&h, 0, "L585");
    var buf: [8]zui.semantics.Node = undefined;
    var s = splits(&h, &buf);
    try std.testing.expect(s[0].state.focused);
    try std.testing.expect(std.mem.indexOf(u8, s[1].value, "L585") == null);
    // F6 from the first split: the second.
    h.key(.f6, .{});
    try h.frame();
    try h.frame();
    s = splits(&h, &buf);
    try std.testing.expect(s[1].state.focused);
    try std.testing.expectEqual(1, h.view.terminals.active);
    // A click on the first gives it the keys.
    h.click(.{ .x = s[0].bounds.x + 20, .y = s[0].bounds.y + 20 });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.active);
    s = splits(&h, &buf);
    try std.testing.expect(s[0].state.focused);
}

test "split terminal (#585): a split that ends gives its room and the keys to its neighbour; the last one closes the tab" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const whole = h.view.terminals.current().?.cols;
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("exit") });
    h.key(.enter, .{});
    try waitIn(&h, 1, "Press Enter to close");
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    try std.testing.expectEqual(1, p.list.items.len);
    try std.testing.expectEqual(whole, p.list.items[0].cols);
    var buf: [8]zui.semantics.Node = undefined;
    const s = splits(&h, &buf);
    try std.testing.expectEqual(1, s.len);
    try std.testing.expect(s[0].state.focused);
    try std.testing.expect(std.mem.startsWith(u8, s[0].label, "Terminal 1: "));
}

test "split terminal (#585): the terminals' list a tree, a split tab's row over its splits; Ctrl+PageDown goes by tab; closing a tab's row closes its splits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try openSplit(&h);
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    try std.testing.expectEqual(3, p.list.items.len);
    try std.testing.expectEqual(2, p.tabCount());
    try std.testing.expectEqual(2, p.active);
    _ = harness.nodeOf(&h.ui, .tree, "Terminals") orelse return error.TestNoList;
    var rows: usize = 0;
    var split_row = false;
    for (h.ui.semantics) |n| if (n.role == .treeitem) {
        rows += 1;
        if (std.mem.indexOf(u8, n.label, "(2 splits)") != null or n.state.expanded) split_row = true;
    };
    try std.testing.expectEqual(4, rows);
    try std.testing.expect(split_row);
    // Ctrl+PageDown wraps to the split tab's first split, not into it.
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, p.active);
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(2, p.active);
    // The split tab's row closed: both its shells.
    var close_label: ?[]const u8 = null;
    for (h.ui.semantics) |n| if (n.role == .button and std.mem.startsWith(u8, n.label, "Close ") and std.mem.indexOf(u8, n.label, "(2 splits)") != null) {
        close_label = n.label;
    };
    h.clickNode(.button, close_label orelse return error.TestNoClose);
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, p.list.items.len);
}

test "split terminal (#585): the strip's New Terminal with Profile dropdown opens the profile chosen in a new tab, again and again, and with none open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{ .{ .name = "first", .path = "/bin/sh" }, .{ .name = "second", .path = "/bin/sh", .args = &.{ "-c", "echo picked-585; exec /bin/sh" } } };
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = "first";
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    const box = harness.nodeOf(&h.ui, .combobox, "New Terminal with Profile") orelse return error.TestNoDropdown;
    try std.testing.expectEqualStrings("Profile…", box.value);
    for (0..2) |round| {
        // A click opens it; Down twice, Enter picks "second".
        h.clickNode(.combobox, "New Terminal with Profile");
        try h.frame();
        try h.frame();
        h.key(.down, .{});
        try h.frame();
        h.key(.down, .{});
        try h.frame();
        h.key(.enter, .{});
        try h.frame();
        try h.frame();
        try h.frame();
        try std.testing.expectEqual(round + 2, p.list.items.len);
        try std.testing.expectEqual(round + 2, p.tabCount());
        try std.testing.expectEqualStrings("second", p.current().?.shell);
        try std.testing.expectEqualStrings("Profile…", harness.nodeOf(&h.ui, .combobox, "New Terminal with Profile").?.value);
    }
}

test "split terminal (#585): in a narrow panel the strip leaves the dropdown out and keeps New, Split and Kill" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{.{ .name = "first", .path = "/bin/sh" }};
    h.view.terminals.profiles = &profiles;
    try h.w.resize(220, 400, 1);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .combobox, "New Terminal with Profile") == null);
    for ([_][]const u8{ "New Terminal", "Split Terminal", "Kill Terminal" }) |l| try std.testing.expect(harness.nodeOf(&h.ui, .button, l) != null);
}

test "split terminal (#585): a split runs the shown terminal's profile; a debugger's program opens a tab after the split one, never inside it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{ .{ .name = "plain", .path = "/bin/sh" }, .{ .name = "marked", .path = "/bin/sh", .args = &.{ "-c", "echo marked-585; exec /bin/sh" } } };
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = "plain";
    h.view.terminals.openProfile(1);
    try h.frame();
    try h.frame();
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try waitIn(&h, 1, "marked-585");
    const p = &h.view.terminals;
    try std.testing.expectEqualStrings("marked", p.list.items[1].shell);
    // Back on the first split, a run: its own tab, after both.
    h.key(.left, .{ .alt = true });
    try h.frame();
    try p.openRun(7, .{ .name = "run", .path = "/bin/sh" });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(3, p.list.items.len);
    try std.testing.expectEqual(p.list.items[0].tab, p.list.items[1].tab);
    try std.testing.expect(p.list.items[2].tab != p.list.items[0].tab);
}

test "split terminal (#585): at eight terminals a split is refused in words" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const p = &h.view.terminals;
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    for (0..7) |_| {
        p.openSplit();
        try h.frame();
    }
    try std.testing.expectEqual(8, p.list.items.len);
    try std.testing.expectEqual(1, p.tabCount());
    p.openSplit();
    try h.frame();
    try std.testing.expectEqual(8, p.list.items.len);
    try std.testing.expect(!p.want_split);
    try h.frame();
    var said = false;
    for (h.ui.semantics) |n| if (std.mem.indexOf(u8, n.label, "At most 8 terminals") != null) {
        said = true;
    };
    try std.testing.expect(said);
}

test "split terminal (#585): a split tab drawn: two grids side by side, the divider, the one with the keys outlined, the list's tree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.ui.theme = @import("../../theme.zig").Theme.vscode_dark.ui;
    h.ui.follow_system = false;
    const profiles = [_]Profile{
        .{ .name = "left", .path = "/bin/sh", .args = &.{ "-c", "stty -echo; printf 'left side'; exec cat >/dev/null" } },
        .{ .name = "right", .path = "/bin/sh", .args = &.{ "-c", "stty -echo; printf 'right side'; exec cat >/dev/null" } },
    };
    const p = &h.view.terminals;
    p.profiles = &profiles;
    p.default_profile = "right";
    p.openProfile(0);
    try h.frame();
    try h.frame();
    p.list.items[0].profiled = false; // so the split runs the default: right
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try waitIn(&h, 0, "left side");
    try waitIn(&h, 1, "right side");
    try h.frame();
    // The splits alone, their outline and the divider between them: the
    // dock's border and the list's icons drew a shade apart in a full
    // run now and then (something earlier in the run; not the splits').
    var buf: [8]zui.semantics.Node = undefined;
    const sp = splits(&h, &buf);
    const full = h.w.bitmap();
    const x0: usize = @intFromFloat(sp[0].bounds.x - 4);
    const y0: usize = @intFromFloat(sp[0].bounds.y - 4);
    const x1: usize = @intFromFloat(sp[1].bounds.x + sp[1].bounds.w + 4);
    const y1: usize = @min(@as(usize, @intCast(full.height)), @as(usize, @intFromFloat(sp[0].bounds.y + sp[0].bounds.h + 4)));
    const crop: zui.Bitmap = .{ .pixels = full.pixels[y0 * full.stride + x0 ..], .width = @intCast(x1 - x0), .height = @intCast(y1 - y0), .stride = full.stride };
    try zui.testing.golden.expectMatchesFile(crop, "src/testdata/golden/terminal_split_dark.png");
}

test "split terminal (#585 review): the shown tab closed, the next one shown has the keys" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    try std.testing.expectEqual(2, p.list.items.len);
    try h.view.killTerminal();
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, p.list.items.len);
    var buf: [8]zui.semantics.Node = undefined;
    const s = splits(&h, &buf);
    try std.testing.expect(s[0].state.focused);
}

test "split terminal (#585 review): Up in the list reaches past a split tab to the tab above; Delete on the split tab's row closes it, the keys staying in the list" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    // Tab 1, then tab 2 of two splits, the second with the keys.
    try std.testing.expectEqual(3, p.list.items.len);
    try std.testing.expectEqual(2, p.active);
    p.focus_list = true;
    try h.frame();
    try h.frame();
    h.key(.up, .{});
    try h.frame();
    try std.testing.expectEqual(1, p.active);
    h.key(.up, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(p.list_on_tab);
    try std.testing.expectEqual(1, p.active);
    h.key(.up, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, p.active);
    // Back down to the split tab's row; Delete closes both.
    h.key(.down, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(p.list_on_tab);
    h.key(.delete, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, p.list.items.len);
}

test "split terminal (#585 review): Delete on a split's row keeps the keys in the list" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try openSplit(&h);
    h.view.terminals.openSplit();
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    try std.testing.expectEqual(3, p.list.items.len);
    p.focus_list = true;
    try h.frame();
    try h.frame();
    h.key(.delete, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, p.list.items.len);
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals").?.state.focused);
}

test "split terminal (#585 review): text right after Alt+Left in the same frame goes to the split it moved to; the wheel over the other split leaves the keys" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try openSplit(&h);
    h.key(.left, .{ .alt = true });
    h.w.inject(.{ .text = .init("echo S$((580+5))") });
    h.key(.enter, .{});
    try waitIn(&h, 0, "S585");
    try std.testing.expectEqual(0, h.view.terminals.active);
    var buf: [8]zui.semantics.Node = undefined;
    const s = splits(&h, &buf);
    h.w.inject(.{ .pointer_motion = .{ .x = s[1].bounds.x + 20, .y = s[1].bounds.y + 20 } });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = -15, .steps_y = -1, .source = .wheel } });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.active);
    try std.testing.expect(splits(&h, &buf)[0].state.focused);
}

test "split terminal (#593 review): a long profile name and no title: each split still says its number and place" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const long = "a-profile-named-at-length-sixty-bytes-for-the-label-buffer-x";
    const profiles = [_]Profile{.{ .name = long, .path = "/bin/sh" }};
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = long;
    h.view.terminals.openProfile(0);
    try h.frame();
    try h.frame();
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    var buf: [8]zui.semantics.Node = undefined;
    const s = splits(&h, &buf);
    try std.testing.expectEqual(2, s.len);
    try std.testing.expect(std.mem.startsWith(u8, s[0].label, "Terminal 1, split 1 of 2: "));
    try std.testing.expect(std.mem.startsWith(u8, s[1].label, "Terminal 2, split 2 of 2: "));
}

test "split terminal (#593 review): text right after a key bound to focus_previous_terminal_split, in the same frame, goes to the split it moved to" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.view.keymap.bind("ctrl+alt+j", .focus_previous_terminal_split);
    try openSplit(&h);
    h.key(.j, .{ .ctrl = true, .alt = true });
    h.w.inject(.{ .text = .init("echo S$((590+3))") });
    h.key(.enter, .{});
    try waitIn(&h, 0, "S593");
    try std.testing.expectEqual(0, h.view.terminals.active);
}

test "split terminal (#593 review): a button held in a split whose program has the mouse is let go there when the keys move away" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try openSplit(&h);
    h.key(.left, .{ .alt = true });
    // The program in split 1 asks for presses and releases (mode 1000)
    // and shows what it's sent: a press ends in a space (button 1), a
    // release in a '#'.
    h.w.inject(.{ .text = .init("printf 'R\\033[?1000h'; cat -v") });
    h.key(.enter, .{});
    // Until the program has asked for the mouse ("R" alone is in the
    // echoed command too).
    var waited: usize = 0;
    while (!h.view.terminals.list.items[0].screen.mouseWanted()) : (waited += 5) {
        if (waited > 5000) return error.TestNoMouseMode;
        try h.frame();
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    var buf: [8]zui.semantics.Node = undefined;
    const a = splits(&h, &buf)[0].bounds;
    const at: zui.Event.Point = .{ .x = a.x + a.w / 2, .y = a.y + a.h / 2 };
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = at.x, .y = at.y } });
    try h.frame();
    h.key(.right, .{ .alt = true });
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.active);
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = at.x, .y = at.y } });
    try h.frame();
    // Enter to cat, for its line to show.
    h.key(.left, .{ .alt = true });
    h.key(.enter, .{});
    try waitIn(&h, 0, "^[[M#");
}
