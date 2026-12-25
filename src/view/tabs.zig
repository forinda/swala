// SPDX-License-Identifier: MIT

//! Tabs for the open files (#117): one per file in `Files`, in its order,
//! under the menu bar (zui's `tabBar`, closable and reorderable). A click
//! or Ctrl+Tab/Ctrl+PageDown switch, the x, a middle click or Ctrl+W
//! close (the Save Changes? dialog first, for that file alone, when it
//! has changes), a drag or Ctrl+Shift+PageUp/PageDown move. Closing the
//! last leaves an untitled file. The Welcome tab (#122), when open,
//! comes first; it can be closed, not moved. Each editor group has
//! its own (#188): `View.tabs`, the active group's; a file opened
//! anywhere and in no group's joins the active one's (`adopt`). A
//! right click on a file's tab opens its menu: Close, Close Others,
//! Close to the Right, Close All, as VS Code's, Kate's and GNOME Text
//! Editor's; each a command too, for the tab shown.
// ponytail: the Menu key on the strip opens no menu (the strip is one
// focus stop, not a widget per tab); the commands do the same from
// the keyboard.
// A modified file's tab has zui's dot in its close button's place
// (`Options.modified`), described "Modified".
// ponytail: two files of one name aren't told apart by their folders;
// zui's tabs take a label alone, a second line or a suffix would.

const divider = @import("../divider.zig");
const std = @import("std");
const zui = @import("zui");
const Files = @import("../files.zig").Files;
const View = @import("../view.zig").View;
const groups = @import("groups.zig");
const icons = @import("../icons.zig");
const log = std.log.scoped(.swala);

/// The strip's height: none without open files to show, or fonts.
/// The tabs that aren't files, before them in the strip.
const Page = enum { welcome, about, settings, plugin };

/// How many merge conflicts file `o` holds (#429): the shown one's as the
/// text found them, another's counted again when its text changed.
fn conflictsIn(v: *View, o: *Files.Open) usize {
    if (v.document == &o.doc) return @import("conflict_blocks.zig").of(v).len;
    const b = &o.doc.editor.buffer;
    if (o.conflicts_seen.changes != b.changes) {
        const n = @import("../conflicts.zig").count(v.editor.gpa, &b.text) catch return o.conflicts_seen.n;
        o.conflicts_seen = .{ .changes = b.changes, .n = n };
    }
    return o.conflicts_seen.n;
}

pub fn height(v: *const View, f: *const zui.Ui.Frame) f32 {
    if (v.files == null or f.faces.len == 0) return 0;
    return zui.widgets.controlHeight(f);
}

/// The index of the file shown in the active group's tabs.
pub fn shownIndex(v: *const View) ?usize {
    if (v.files == null) return null;
    const d = v.document orelse return null;
    for (v.tabs.items, 0..) |o, i| if (&o.doc == d) return i;
    return null;
}

/// Open files in no group's tabs (opened and not shown: a session's)
/// join the active group's, in their order.
pub fn adopt(v: *View) error{OutOfMemory}!void {
    const fs = v.files orelse return;
    for (fs.list.items) |o| {
        if (o.preview_only or std.mem.indexOfScalar(*Files.Open, v.tabs.items, o) != null or groups.elsewhere(v, o)) continue;
        try v.tabs.append(v.editor.gpa, o);
    }
}

/// The strip across `rect`; true when the text shown changed.
pub fn buildTabs(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !bool {
    if (rect.h == 0) return false;
    if (v.files == null) return false;
    try adopt(v);
    // Files opened beside the stand-in without being shown (Replace all):
    // the first shows in its place, a page over it kept (review of #413).
    var changed_here = false;
    if (v.tabs.items.len > 1) if (shownIndex(v)) |i| if (v.tabs.items[i].stand_in) {
        const other = v.tabs.items[if (i == 0) 1 else 0];
        const w, const a, const st, const pl = .{ v.welcome_shown, v.about_shown, v.settings_shown, v.plugin_tab_shown };
        try v.showOpen(other);
        v.welcome_shown, v.about_shown, v.settings_shown, v.plugin_tab_shown = .{ w, a, st, pl };
        changed_here = true;
    };
    // zui's strip paints only tabs lit (hovered, chosen): the row is
    // the app's, else it shows through.
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
    const list = if (placeholder(v)) v.tabs.items[0..0] else v.tabs.items;
    // The pages first: Welcome, About (#317), Settings (#123), then the
    // files.
    var pages: [4]Page = undefined;
    var off: usize = 0;
    if (v.welcome) {
        pages[off] = .welcome;
        off += 1;
    }
    if (v.about) {
        pages[off] = .about;
        off += 1;
    }
    if (v.settings_tab) {
        pages[off] = .settings;
        off += 1;
    }
    // A plugin's details (#348).
    if (v.plugin_tab) {
        pages[off] = .plugin;
        off += 1;
    }
    const labels = try f.arena.alloc([]const u8, list.len + off);
    // Each file's icon (the icon set's, else swala's), none for the pages.
    const tab_icons = try f.arena.alloc(?zui.icons.Icon, list.len + off);
    @memset(tab_icons[0..off], null);
    for (pages[0..off], tab_icons[0..off]) |p, *ic| if (p == .plugin) {
        ic.* = v.plugin_tab_icon;
    };
    for (list, tab_icons[off..]) |o, *ic| ic.* = icons.file(if (o.doc.isUntitled()) "" else std.fs.path.basename(o.doc.path), false, false);
    for (pages[0..off], labels[0..off]) |p, *l| l.* = switch (p) {
        .welcome => "Welcome",
        .about => "About swala",
        .settings => "Settings",
        .plugin => try std.fmt.allocPrint(f.arena, "Plugin: {s}", .{v.pluginTabTitle()}),
    };
    const modified = try f.arena.alloc(bool, list.len + off);
    @memset(modified[0..off], false);
    for (list, labels[off..], modified[off..]) |o, *l, *m| {
        const base = if (o.doc.isUntitled()) "Untitled" else std.fs.path.basename(o.doc.path);
        // Merge conflicts left (#429): "a.zig (2 conflicts)".
        const left = conflictsIn(v, o);
        const name = if (left == 0) base else try std.fmt.allocPrint(f.arena, "{s} ({d} conflict{s})", .{ base, left, if (left == 1) "" else "s" });
        l.* = name;
        m.* = o.doc.modified();
        if (v.md_preview_shown and v.document == &o.doc) l.* = try std.fmt.allocPrint(f.arena, "Preview {s}", .{name});
        // The diff in the text's place (#489): "a.zig (Changes)".
        if (v.diff_view.shown and v.document == &o.doc) l.* = try std.fmt.allocPrint(f.arena, "{s} (Changes)", .{name});
    }
    // Edited, the preview's file has a tab of its own (#142).
    if (v.preview) |p| if (p.doc.modified()) {
        v.preview = null;
    };
    const before: ?usize = if (v.welcome_shown) 0 else if (v.about_shown) @intFromBool(v.welcome) else if (v.settings_shown) @as(usize, @intFromBool(v.welcome)) + @intFromBool(v.about) else if (v.plugin_tab_shown) off - 1 else if (shownIndex(v)) |i| i + off else null;
    var sel = before orelse 0;
    const first_node = f.semantics.nodes.items.len;
    const r = try zui.widgets.tabBar(f, @src(), rect, labels, &sel, .{ .label = "Open Files", .closable = true, .reorder = true, .icons = tab_icons, .modified = modified });
    // The preview tab says so.
    // ponytail: zui's tabs draw no italic label; the description tells
    // it apart until they can.
    if (v.preview) |p| if (std.mem.indexOfScalar(*Files.Open, list, p)) |i| {
        var k: usize = 0;
        for (f.semantics.nodes.items[first_node..]) |*n| if (n.role == .tab) {
            if (k == i + off) n.description = "Preview";
            k += 1;
        };
    };
    // A plugin's details not kept yet: a preview too (#348).
    if (v.plugin_tab and !v.plugin_tab_pinned) {
        var k: usize = 0;
        for (f.semantics.nodes.items[first_node..]) |*n| if (n.role == .tab) {
            if (k == off - 1) n.description = "Preview";
            k += 1;
        };
    }
    // Each file's tab's menu (a right click on it).
    {
        var key_buf: [64]u8 = undefined;
        const close_keys = v.keymap.shortcut(&key_buf, "close_tab") orelse "";
        var all_buf: [64]u8 = undefined;
        const all_keys = v.keymap.shortcut(&all_buf, "close_all_tabs") orelse "";
        var k: usize = 0;
        for (f.semantics.nodes.items[first_node..]) |n| if (n.role == .tab) {
            defer k += 1;
            if (k < off or k - off >= list.len) continue;
            const i = k - off;
            const items = [_]zui.widgets.MenuItem{
                .{ .label = "Close", .shortcut = close_keys },
                .{ .label = "Close Others", .disabled = list.len == 1 },
                .{ .label = "Close to the Right", .disabled = i + 1 == list.len },
                .{ .separator = true },
                .{ .label = "Close All", .shortcut = all_keys },
            };
            const pick = try zui.widgets.contextMenu(f, @src(), n.bounds, &items, .{ .key = i, .keys = false }) orelse continue;
            const o = list[i];
            switch (pick.item) {
                0 => _ = try v.closeTab(o),
                1 => try closeOthers(v, o),
                2 => try closeToRight(v, o),
                else => try closeAll(v),
            }
            return true;
        };
    }
    // Region lines (#169): under the strip, after each tab.
    try divider.horizontal(f, rect.x, rect.y + rect.h - @max(1, @round(f.scale)), rect.w);
    var tabs_end = rect.x;
    for (f.semantics.nodes.items[first_node..]) |n| if (n.role == .tab) {
        tabs_end = @max(tabs_end, n.bounds.x + n.bounds.w);
        if (n.bounds.x + n.bounds.w < rect.x + rect.w) try divider.vertical(f, @round(n.bounds.x + n.bounds.w), rect.y, rect.h);
    };
    // The shown file's changes against HEAD counted at the row's end
    // (#419), where the tabs leave room.
    const changes = v.git_marks.hunks.len;
    if (changes > 0 and before != null and before.? >= off and v.git_marks.current(v.editor.buffer.changes)) {
        const said = try std.fmt.allocPrint(f.arena, "{d} change{s} since the last commit", .{ changes, if (changes == 1) "" else "s" });
        const small = f.theme.text_sizes.caption;
        const pad = @round(12 * f.scale);
        const w = @ceil(zui.text.width(f.faces, said, small * f.scale));
        if (rect.x + rect.w - pad - w > tabs_end + pad)
            try zui.widgets.label(f, .{ .x = rect.x + rect.w - pad - w, .y = rect.y, .w = w, .h = rect.h }, said, .{ .size = small, .color = f.theme.colors.text_muted });
    }
    if (r.moved) |m| {
        if (m.from < off or m.to < off) return changed_here; // the pages stay first
        const o = v.tabs.orderedRemove(m.from - off);
        v.tabs.insertAssumeCapacity(m.to - off, o);
        return changed_here;
    }
    if (r.closed.len > 0) {
        // Each asked once; by file, as closing one moves the others'
        // indexes.
        var asked: std.ArrayList(*Files.Open) = .empty;
        for (r.closed) |i| {
            if (i < off) switch (pages[i]) {
                .welcome => {
                    v.welcome = false;
                    v.welcome_shown = false;
                },
                .about => v.closeAbout(),
                .settings => v.closeSettings(),
                .plugin => v.closePluginTab(),
            } else try asked.append(f.arena, list[i - off]);
        }
        for (asked.items) |o| if (!try v.closeTab(o)) break; // asking: the rest wait
        return true;
    }
    if (r.changed and sel != before) {
        if (sel < off) {
            switch (pages[sel]) {
                .welcome => try v.showWelcome(),
                .about => try v.showAbout(),
                .settings => v.showSettings(),
                .plugin => v.showPluginTab(),
            }
            return true;
        }
        try v.showOpen(list[sel - off]);
        return true;
    }
    return changed_here;
}

/// The only file is the view's stand-in (#411), or an untitled one nobody
/// typed in under a page tab: there only because the view always has a
/// document, so the strip leaves it out.
fn placeholder(v: *const View) bool {
    if (v.tabs.items.len != 1) return false;
    const o = v.tabs.items[0];
    if (o.stand_in) return true;
    if (!(v.welcome or v.about or v.settings_tab or v.plugin_tab)) return false;
    return o.doc.isUntitled() and !o.doc.modified();
}

/// The stand-in shows (#411): no file open in the group, no page over it.
pub fn emptyShown(v: *const View) bool {
    if (v.pageShown() or v.files == null) return false;
    const i = shownIndex(v) orelse return false;
    return v.tabs.items[i].stand_in;
}

/// The stand-in dropped once `shown` (another file) shows in its place.
pub fn dropStandIn(v: *View, shown: *Files.Open) void {
    const fs = v.files orelse return;
    var k: usize = 0;
    while (k < v.tabs.items.len) {
        const o = v.tabs.items[k];
        if (o == shown or !o.stand_in) {
            k += 1;
            continue;
        }
        _ = v.tabs.orderedRemove(k);
        if (std.mem.indexOfScalar(*Files.Open, v.mru.items, o)) |m| _ = v.mru.orderedRemove(m);
        if (!groups.elsewhere(v, o)) fs.close(o);
    }
}

/// Shows the next file (`by` 1) or the previous (-1), wrapping.
pub fn stepTab(v: *View, by: isize) !void {
    if (v.files == null) return;
    const n = v.tabs.items.len;
    if (n == 0) return;
    const at: isize = @intCast(shownIndex(v) orelse 0);
    const to: usize = @intCast(@mod(at + by, @as(isize, @intCast(n))));
    try v.showOpen(v.tabs.items[to]);
}

pub fn nextTab(v: *View) !void {
    try v.stepTab(1);
}

pub fn previousTab(v: *View) !void {
    try v.stepTab(-1);
}

/// Closes the file shown (Ctrl+W).
pub fn closeShownTab(v: *View) !void {
    // A page shown: it closes, not the file behind it.
    if (v.settings_shown) return v.closeSettings();
    if (v.about_shown) return v.closeAbout();
    if (v.plugin_tab_shown) return v.closePluginTab();
    if (v.welcome_shown) {
        v.welcome = false;
        v.welcome_shown = false;
        return;
    }
    if (v.files == null) return;
    const i = shownIndex(v) orelse return;
    // Nothing open (#411): nothing to close.
    if (v.tabs.items[i].stand_in) return;
    _ = try v.closeTab(v.tabs.items[i]);
}

/// Closes `o`'s tab; with changes it's shown and the Save Changes?
/// dialog asks about it first (false: asking).
pub fn closeTab(v: *View, o: *Files.Open) !bool {
    // Another group's tab keeps the file, changes and all (#188).
    if (!o.doc.modified() or groups.elsewhere(v, o)) {
        try v.closeTabNow(o);
        return true;
    }
    if (&o.doc != v.document) try v.showOpen(o);
    v.closing_tab = o;
    v.close_dialog = true;
    return false;
}

/// Closes `o`'s tab in the active group whatever its changes: the
/// file shown next is the one after it (the one before when it was the
/// last); closing a group's last closes the group (#188), and the last
/// group's leaves an untitled one. The file stays open while another
/// group has a tab of it.
pub fn closeTabNow(v: *View, o: *Files.Open) !void {
    const fs = v.files orelse return;
    try adopt(v);
    const i = std.mem.indexOfScalar(*Files.Open, v.tabs.items, o) orelse return;
    if (v.closing_tab == o) v.closing_tab = null;
    v.endTabWalk();
    const kept = groups.elsewhere(v, o);
    if (!kept) if (v.preview == o) {
        v.preview = null;
    };
    // Kept for Ctrl+Shift+T: files only, at most `max_closed`.
    if (!kept and !o.doc.isUntitled()) {
        const gpa = v.editor.gpa;
        if (v.closed.items.len >= max_closed) gpa.free(v.closed.orderedRemove(0));
        const p = try gpa.dupe(u8, o.doc.path);
        v.closed.append(gpa, p) catch |e| {
            gpa.free(p);
            return e;
        };
    }
    if (!kept) {
        if (v.save_as) |a| if (a.doc == &o.doc) {
            v.save_as = null;
        };
        if (v.servers) |sv| sv.forget(&o.doc);
    }
    const was_shown = v.document == &o.doc;
    const n = v.tabs.items.len;
    const group_gone = n == 1 and v.groups.items.len > 1;
    if (group_gone) {
        // The group's last: the group goes, its neighbour has the keys.
        v.tabs.clearRetainingCapacity();
        groups.closeActive(v);
        v.group_focus = true;
    } else if (n == 1) {
        // Never none behind the view: a stand-in in its place (#411),
        // never a tab, the empty page over it; Welcome isn't opened for it.
        const u = try fs.untitled();
        u.stand_in = true;
        try v.showOpen(u);
        // A Welcome tab still open is the neighbour shown.
        if (v.welcome) try v.showWelcome();
    } else if (was_shown) {
        // The one used last, else its neighbour (#142).
        const next = for (v.mru.items) |m| {
            if (m != o and std.mem.indexOfScalar(*Files.Open, v.tabs.items, m) != null) break m;
        } else v.tabs.items[if (i + 1 < n) i + 1 else i - 1];
        try v.showOpen(next);
    }
    if (!group_gone) if (std.mem.indexOfScalar(*Files.Open, v.tabs.items, o)) |k| {
        _ = v.tabs.orderedRemove(k);
    };
    if (kept) return;
    if (std.mem.indexOfScalar(*Files.Open, v.mru.items, o)) |k| _ = v.mru.orderedRemove(k);
    fs.close(o);
}

/// Closes the active group's tabs in `which` but those of unsaved
/// files, asked about one at a time (the dialog asks about the first;
/// the rest wait for the command again).
fn closeEach(v: *View, which: []const *Files.Open) !void {
    const gpa = v.editor.gpa;
    const copy = try gpa.dupe(*Files.Open, which);
    defer gpa.free(copy);
    for (copy) |o| if (!try v.closeTab(o)) break;
}

/// Every tab of the active group but `keep`'s, which is shown.
pub fn closeOthers(v: *View, keep: *Files.Open) !void {
    try v.showOpen(keep);
    var others: std.ArrayList(*Files.Open) = .empty;
    defer others.deinit(v.editor.gpa);
    for (v.tabs.items) |o| if (o != keep) try others.append(v.editor.gpa, o);
    try closeEach(v, others.items);
}

/// The tabs right of `from`'s in the active group; `from` shown when
/// the one shown was among them.
pub fn closeToRight(v: *View, from: *Files.Open) !void {
    const i = std.mem.indexOfScalar(*Files.Open, v.tabs.items, from) orelse return;
    if (shownIndex(v)) |s| if (s > i) try v.showOpen(from);
    try closeEach(v, v.tabs.items[i + 1 ..]);
}

/// Every tab of the active group (the last group's leaves an untitled
/// one, as closing its last does).
pub fn closeAll(v: *View) !void {
    try closeEach(v, v.tabs.items);
}

/// The commands: on the tab shown.
pub fn closeOtherTabs(v: *View) !void {
    const i = shownIndex(v) orelse return;
    try closeOthers(v, v.tabs.items[i]);
}

pub fn closeTabsToRight(v: *View) !void {
    const i = shownIndex(v) orelse return;
    try closeToRight(v, v.tabs.items[i]);
}

pub fn closeAllTabs(v: *View) !void {
    if (v.files == null) return;
    try closeAll(v);
}

/// How many closed files Ctrl+Shift+T remembers.
pub const max_closed = 32;

/// `o` shown: first in the latest-first list, unless Ctrl+Tab is
/// walking it (`endTabWalk` puts the one it stops on first).
pub fn noteUsed(v: *View, o: *Files.Open) error{OutOfMemory}!void {
    if (v.mru_walk != null) return;
    if (std.mem.indexOfScalar(*Files.Open, v.mru.items, o)) |i| _ = v.mru.orderedRemove(i);
    try v.mru.insert(v.editor.gpa, 0, o);
}

/// Ctrl+Tab (`back` false) or Ctrl+Shift+Tab: one step through the
/// files by when they were last used, wrapping.
pub fn switchTab(v: *View, back: bool) !void {
    const n = v.mru.items.len;
    if (n < 2) return;
    const at = v.mru_walk orelse 0;
    const to = if (back) (at + n - 1) % n else (at + 1) % n;
    v.mru_walk = to;
    try v.showOpen(v.mru.items[to]);
}

pub fn switchTabForward(v: *View) !void {
    try v.switchTab(false);
    v.endTabWalk(); // from a command, no Ctrl to let go
}

pub fn switchTabBack(v: *View) !void {
    try v.switchTab(true);
    v.endTabWalk();
}

/// The walk over: the file it stopped on is the latest.
pub fn endTabWalk(v: *View) void {
    const at = v.mru_walk orelse return;
    v.mru_walk = null;
    if (at >= v.mru.items.len) return;
    const o = v.mru.orderedRemove(at);
    v.mru.insertAssumeCapacity(0, o);
}

/// Ctrl+Shift+T: the file closed last opened again (one gone since
/// passed over, said in the log).
pub fn reopenClosedTab(v: *View) !void {
    const gpa = v.editor.gpa;
    while (v.closed.pop()) |p| {
        defer gpa.free(p);
        if (try v.openFile(p)) return;
    }
}

/// Opens `rel` (a path in the project) from the explorer: in the
/// preview tab, whose file the next one opened there replaces, unless
/// `pin`, or it's open in a tab already (#142).
pub fn openPreview(v: *View, f: *zui.Ui.Frame, rel: []const u8, pin: bool) !bool {
    const fs = v.files orelse return v.openProjectFile(f, rel);
    const old = v.preview;
    const root = v.project.root;
    const path = if (std.mem.eql(u8, root, ".")) rel else try std.fmt.allocPrint(f.arena, "{s}/{s}", .{ root, rel });
    const was_open = fs.find(path) != null;
    if (!try v.openFile(path)) return false;
    const o = v.tabs.items[shownIndex(v) orelse return true];
    if (pin) {
        if (v.preview == o) v.preview = null;
        return true;
    }
    if (was_open) return true;
    v.preview = o;
    if (old) |p| if (p != o and !p.doc.modified()) try v.closeTabNow(p);
    return true;
}
