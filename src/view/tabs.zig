// SPDX-License-Identifier: MIT

//! Tabs for the open files (#117): one per file in `Files`, in its order,
//! under the menu bar (zui's `tabBar`, closable and reorderable). A click
//! or Ctrl+Tab/Ctrl+PageDown switch, the x, a middle click or Ctrl+W
//! close (the Save Changes? dialog first, for that file alone, when it
//! has changes), a drag or Ctrl+Shift+PageUp/PageDown move. Closing the
//! last leaves an untitled file. The Welcome tab (#122), when open,
//! comes first; it can be closed, not moved.
// ponytail: zui's tabBar takes labels only, so a modified file's tab
// says so with "● " in its label (read as "black circle"); two files of
// one name aren't told apart by their folders. Both with a richer tab.

const divider = @import("../divider.zig");
const std = @import("std");
const zui = @import("zui");
const Files = @import("../files.zig").Files;
const View = @import("../view.zig").View;
const log = std.log.scoped(.swala);

/// The strip's height: none without open files to show, or fonts.
pub fn height(v: *const View, f: *const zui.Ui.Frame) f32 {
    if (v.files == null or f.faces.len == 0) return 0;
    return zui.widgets.controlHeight(f);
}

/// The index of the file shown, if it's one of the open files.
pub fn shownIndex(v: *const View) ?usize {
    const fs = v.files orelse return null;
    const d = v.document orelse return null;
    for (fs.list.items, 0..) |o, i| if (&o.doc == d) return i;
    return null;
}

/// The strip across `rect`; true when the text shown changed.
pub fn buildTabs(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !bool {
    if (rect.h == 0) return false;
    const fs = v.files orelse return false;
    // zui's strip paints only tabs lit (hovered, chosen): the row is
    // the app's, else it shows through.
    try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface } });
    const list = if (placeholder(v, fs)) fs.list.items[0..0] else fs.list.items;
    const off: usize = @intFromBool(v.welcome);
    const labels = try f.arena.alloc([]const u8, list.len + off);
    if (v.welcome) labels[0] = "Welcome";
    for (list, labels[off..]) |o, *l| {
        const name = if (o.doc.isUntitled()) "Untitled" else std.fs.path.basename(o.doc.path);
        l.* = if (o.doc.modified()) try std.fmt.allocPrint(f.arena, "● {s}", .{name}) else name;
    }
    const before: ?usize = if (v.welcome_shown) 0 else if (shownIndex(v)) |i| i + off else null;
    var sel = before orelse 0;
    const first_node = f.semantics.nodes.items.len;
    const r = try zui.widgets.tabBar(f, @src(), rect, labels, &sel, .{ .label = "Open Files", .closable = true, .reorder = true });
    // Region lines (#169): under the strip, after each tab.
    try divider.horizontal(f, rect.x, rect.y + rect.h - @max(1, @round(f.scale)), rect.w);
    for (f.semantics.nodes.items[first_node..]) |n| if (n.role == .tab and n.bounds.x + n.bounds.w < rect.x + rect.w) {
        try divider.vertical(f, @round(n.bounds.x + n.bounds.w), rect.y, rect.h);
    };
    if (r.moved) |m| {
        if (m.from < off or m.to < off) return false; // Welcome stays first
        const o = fs.list.orderedRemove(m.from - off);
        fs.list.insertAssumeCapacity(m.to - off, o);
        return false;
    }
    if (r.closed.len > 0) {
        // Each asked once; by file, as closing one moves the others'
        // indexes.
        var asked: std.ArrayList(*Files.Open) = .empty;
        for (r.closed) |i| {
            if (i < off) {
                v.welcome = false;
                v.welcome_shown = false;
            } else try asked.append(f.arena, list[i - off]);
        }
        for (asked.items) |o| if (!try v.closeTab(o)) break; // asking: the rest wait
        return true;
    }
    if (r.changed and sel != before) {
        if (sel < off) {
            v.welcome_shown = true;
            return true;
        }
        try v.showOpen(list[sel - off]);
        return true;
    }
    return false;
}

/// The only file is an untitled one nobody typed in, under the Welcome
/// tab: there only because the view always has a document, so the strip
/// leaves it out.
fn placeholder(v: *const View, fs: *const Files) bool {
    if (!v.welcome or fs.list.items.len != 1) return false;
    const d = &fs.list.items[0].doc;
    return d.isUntitled() and !d.modified();
}

/// Shows the next file (`by` 1) or the previous (-1), wrapping.
pub fn stepTab(v: *View, by: isize) !void {
    const fs = v.files orelse return;
    const n = fs.list.items.len;
    if (n == 0) return;
    const at: isize = @intCast(shownIndex(v) orelse 0);
    const to: usize = @intCast(@mod(at + by, @as(isize, @intCast(n))));
    try v.showOpen(fs.list.items[to]);
}

pub fn nextTab(v: *View) !void {
    try v.stepTab(1);
}

pub fn previousTab(v: *View) !void {
    try v.stepTab(-1);
}

/// Closes the file shown (Ctrl+W).
pub fn closeShownTab(v: *View) !void {
    const fs = v.files orelse return;
    const i = shownIndex(v) orelse return;
    _ = try v.closeTab(fs.list.items[i]);
}

/// Closes `o`'s tab; with changes it's shown and the Save Changes?
/// dialog asks about it first (false: asking).
pub fn closeTab(v: *View, o: *Files.Open) !bool {
    if (!o.doc.modified()) {
        try v.closeTabNow(o);
        return true;
    }
    if (&o.doc != v.document) try v.showOpen(o);
    v.closing_tab = o;
    v.close_dialog = true;
    return false;
}

/// Closes `o`'s tab whatever its changes: the file shown next is the
/// one after it (the one before when it was the last), and closing the
/// last leaves an untitled one.
pub fn closeTabNow(v: *View, o: *Files.Open) !void {
    const fs = v.files orelse return;
    const i = std.mem.indexOfScalar(*Files.Open, fs.list.items, o) orelse return;
    if (v.closing_tab == o) v.closing_tab = null;
    if (v.save_as) |a| if (a.doc == &o.doc) {
        v.save_as = null;
    };
    if (v.servers) |sv| sv.forget(&o.doc);
    const was_shown = v.document == &o.doc;
    const n = fs.list.items.len;
    if (n == 1) {
        // Never none behind the view: an untitled one in its place,
        // kept out of the strip under the Welcome tab (`placeholder`).
        const u = try fs.untitled();
        try v.showOpen(u);
        try v.showWelcome();
    } else if (was_shown) {
        try v.showOpen(fs.list.items[if (i + 1 < n) i + 1 else i - 1]);
    }
    fs.close(o);
}
