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
pub const Page = enum { welcome, about, settings, plugin };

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
    // Hidden (`tabs`, #533): the title names the file shown.
    if (v.files == null or f.faces.len == 0 or !v.options.chrome.tabs) return 0;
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
    if (v.files == null) return false;
    // Kept whether the strip shows or not (#588 review): hidden, the
    // tabs still list every file for Ctrl+PageDown.
    try adopt(v);
    // Pinned tabs first (#532), in their order: a drag or a tab opened
    // beside a pinned one put back after them.
    std.sort.insertion(*Files.Open, v.tabs.items, {}, pinnedFirst);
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
    if (rect.h == 0) return changed_here;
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
    for (list, tab_icons[off..]) |o, *ic| ic.* = if (o.pinned) zui.icons.lucide.pin else icons.file(if (o.doc.isUntitled()) "" else std.fs.path.basename(o.doc.path), false, false);
    // A pinned tab has no close button (#532).
    const fixed = try f.arena.alloc(bool, list.len + off);
    @memset(fixed[0..off], false);
    for (list, fixed[off..]) |o, *x| x.* = o.pinned;
    for (pages[0..off], labels[0..off]) |p, *l| l.* = switch (p) {
        .welcome => "Welcome",
        .about => v.aboutLabel(),
        .settings => "Settings",
        .plugin => try std.fmt.allocPrint(f.arena, "Plugin: {s}", .{v.pluginTabTitle()}),
    };
    const modified = try f.arena.alloc(bool, list.len + off);
    @memset(modified[0..off], false);
    for (list, labels[off..], modified[off..]) |o, *l, *m| {
        const base = if (o.doc.isUntitled()) "Untitled" else std.fs.path.basename(o.doc.path);
        // Merge conflicts left (#429): "a.zig (2 conflicts)".
        const left = conflictsIn(v, o);
        const named = if (left == 0) base else try std.fmt.allocPrint(f.arena, "{s} ({d} conflict{s})", .{ base, left, if (left == 1) "" else "s" });
        // Gone from disk (#567): "a.zig (deleted)", its text kept.
        const name = if (o.doc.deleted) try std.fmt.allocPrint(f.arena, "{s} (deleted)", .{named}) else named;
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
    // Each tab's tag (#609): a page's kind, a file's serial; what a tab
    // dragged out of the strip is, wherever it's dropped.
    const tags = try f.arena.alloc(u64, labels.len);
    for (tags, 0..) |*t, k| t.* = if (k < off) pageTag(pages[k]) else list[k - off].serial;
    // Named by the group's place when there are several (#609 review).
    const strip_label = if (groups.count(v) > 1) try std.fmt.allocPrint(f.arena, "{s}, Open Files", .{try groups.nameOf(v, f.arena, v.group)}) else "Open Files";
    const r = try zui.widgets.tabBar(f, @src(), rect, labels, &sel, .{ .label = strip_label, .closable = true, .reorder = true, .icons = tab_icons, .modified = modified, .fixed = fixed, .tags = tags });
    (try groups.active(v)).strip = @backingInt(r.strip);
    // The preview tab says so, and a pinned one (#532).
    // ponytail: zui's tabs draw no italic label; the description tells
    // it apart until they can.
    {
        var k: usize = 0;
        for (f.semantics.nodes.items[first_node..]) |*n| if (n.role == .tab) {
            defer k += 1;
            if (k < off or k - off >= list.len) continue;
            const o = list[k - off];
            // Added to zui's "Modified", not over it (#532 review).
            const mod = o.doc.modified();
            if (o.pinned) n.description = if (mod) "Pinned, Modified" else "Pinned" else if (v.preview == o) n.description = if (mod) "Preview, Modified" else "Preview";
        };
    }
    // A plugin's details not kept yet: a preview too (#348).
    if (v.plugin_tab and !v.plugin_tab_pinned) {
        var k: usize = 0;
        for (f.semantics.nodes.items[first_node..]) |*n| if (n.role == .tab) {
            if (k == off - 1) n.description = "Preview";
            k += 1;
        };
    }
    // A file tab's menu (#532): a right press on it, or Shift+F10 and the
    // Menu key on the strip (the shown tab's).
    if (list.len + off > 0) if (try tabMenu(v, f, rect, list, pages[0..off], labels[0..off], first_node)) return true;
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
                // Its tab chosen: shown as it is, What's New kept
                // (#593 review), not About opened afresh.
                .about => v.revealAbout(),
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
/// typed in under the page shown: there only because the view always has
/// a document, so the strip leaves it out. Shown itself (Ctrl+N from the
/// Welcome tab, #615), it's a file with its tab.
fn placeholder(v: *const View) bool {
    if (v.tabs.items.len != 1) return false;
    const o = v.tabs.items[0];
    if (o.stand_in) return true;
    if (!v.pageShown()) return false;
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
    // A pinned tab stays (#532, as VS Code's preventPinnedEditorClose):
    // its menu's Close, or Unpin first.
    if (v.tabs.items[i].pinned) return v.say(.info, "{s} is pinned: unpin it (Ctrl+K Shift+Enter) or close it from its tab's menu.", .{std.fs.path.basename(v.tabs.items[i].doc.path)});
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
    // A group holding page tabs stays (#608 review): a stand-in behind them.
    const group_gone = n == 1 and v.groups.items.len > 1 and !hasPages(v);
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

/// `o`'s tab closed in every editor group holding it (#556 review: a
/// file deleted), the active group active again when it's still there.
pub fn closeEverywhere(v: *View, o: *Files.Open) !void {
    _ = try groups.active(v);
    const start = v.groups.items[v.group].key;
    var k: usize = 0;
    var closed: usize = 0;
    while (k < v.groups.items.len and closed <= groups.max) {
        const tabs = if (k == v.group) v.tabs.items else if (v.groups.items[k].saved) |sv| sv.tabs.items else &.{};
        if (std.mem.indexOfScalar(*Files.Open, tabs, o) == null) {
            k += 1;
            continue;
        }
        if (k != v.group) groups.activate(v, k);
        try closeTabNow(v, o);
        closed += 1;
        k = 0; // a group may have gone
    }
    for (v.groups.items, 0..) |g, i| if (g.key == start) {
        if (i != v.group) groups.activate(v, i);
        break;
    };
}

/// Closes the active group's tabs in `which` but those of unsaved
/// files, asked about one at a time (the dialog asks about the first;
/// the rest wait for the command again).
fn closeEach(v: *View, which: []const *Files.Open) !void {
    const gpa = v.editor.gpa;
    const copy = try gpa.dupe(*Files.Open, which);
    defer gpa.free(copy);
    // Pinned tabs stay (#532).
    for (copy) |o| if (!o.pinned) if (!try v.closeTab(o)) break;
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
    // A page shown (#608): it kept, the other pages and the files closed.
    if (pageShownNow(v)) |p| return closeAround(v, p, .close_others);
    const i = shownIndex(v) orelse return;
    closePagesBut(v, null);
    try closeOthers(v, v.tabs.items[i]);
}

/// Close Others or Close to the Right on page `p`: the pages it names
/// and every file closed, `p` shown again unless Save Changes? asks
/// about a file (that file shown).
fn closeAround(v: *View, p: Page, x: TabItem) !void {
    var buf: [4]Page = undefined;
    const open = pagesOpen(v, &buf);
    const at = std.mem.indexOfScalar(Page, open, p) orelse return;
    if (x == .close_others) closePagesBut(v, p) else for (open[at + 1 ..]) |q| closePage(v, q);
    try closeEach(v, v.tabs.items);
    if (v.closing_tab == null and !v.close_dialog) try revealPage(v, p) else {
        v.welcome_shown = false;
        v.about_shown = false;
        v.settings_shown = false;
        v.plugin_tab_shown = false;
    }
}

pub fn closeTabsToRight(v: *View) !void {
    const i = shownIndex(v) orelse return;
    try closeToRight(v, v.tabs.items[i]);
}

pub fn closeAllTabs(v: *View) !void {
    if (v.files == null) return;
    closePagesBut(v, null); // the pages too (#608)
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

const file_menu = @import("file_menu.zig");

/// A tab's own items (#532), before the file's (`file_menu.layout`).
pub const TabItem = enum {
    close,
    close_others,
    close_right,
    close_saved,
    close_all,
    keep_open,
    pin,
    split_right,
    move_to_group,
    reveal_in_explorer,
    copy_breadcrumbs,

    /// Its command, whose key the menu shows.
    pub fn command(i: TabItem) []const u8 {
        return switch (i) {
            .close => "close_tab",
            .close_others => "close_other_tabs",
            .close_right => "close_tabs_to_right",
            .close_saved => "close_saved_tabs",
            .close_all => "close_all_tabs",
            .keep_open => "keep_open",
            .pin => "toggle_pin_tab",
            .split_right => "split_editor",
            .move_to_group => "move_to_group",
            .reveal_in_explorer => "reveal_in_explorer",
            .copy_breadcrumbs => "copy_breadcrumbs_path",
        };
    }
};

const Row = union(enum) { sep, tab: TabItem, file: file_menu.Item };

const tab_rows = [_]Row{
    .{ .tab = .close },              .{ .tab = .close_others },     .{ .tab = .close_right },   .{ .tab = .close_saved },
    .{ .tab = .close_all },          .sep,                          .{ .tab = .keep_open },     .{ .tab = .pin },
    .sep,                            .{ .tab = .split_right },      .{ .tab = .move_to_group }, .sep,
    .{ .tab = .reveal_in_explorer }, .{ .tab = .copy_breadcrumbs }, .sep,
};

/// The menu's rows: the tab's, then the file's, as the explorer has them.
const menu_rows = blk: {
    var out: [tab_rows.len + file_menu.layout.len]Row = undefined;
    for (tab_rows, 0..) |x, i| out[i] = x;
    for (file_menu.layout, tab_rows.len..) |x, i| out[i] = if (x) |item| .{ .file = item } else .sep;
    break :blk out;
};

fn pinnedFirst(_: void, a: *Files.Open, b: *Files.Open) bool {
    return a.pinned and !b.pinned;
}

fn inRect(r: zui.DrawList.Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

/// The strip's one menu: on the file tab a right press was on, else
/// (Shift+F10, Menu, a press beside the tabs) the shown one. True when
/// the tabs changed.
fn tabMenu(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, list: []const *Files.Open, pages: []const Page, page_labels: []const []const u8, first_node: usize) !bool {
    const fm = &v.file_menu;
    const off = pages.len;
    const shown_at = if (shownIndex(v)) |i| @min(i, list.len -| 1) else 0;
    // A page tab (Welcome, About, Settings, a plugin's) gets the tab
    // items that apply to it (#608): this frame's press or key on one.
    const here = groups.keyOf(v);
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.button == .right and e.pointer_button.pressed) {
        const b = e.pointer_button;
        if (!inRect(rect, b.x, b.y)) continue;
        fm.page_group = here;
        fm.page = pageShownNow(v);
        if (fm.page == null and list.len > 0) fm.tab = list[shown_at].serial;
        var k: usize = 0;
        for (f.semantics.nodes.items[first_node..]) |n| if (n.role == .tab) {
            defer k += 1;
            if (!inRect(n.bounds, b.x, b.y)) continue;
            if (k < off) fm.page = pages[k] else if (k - off < list.len) {
                fm.page = null;
                fm.tab = list[k - off].serial;
            }
        };
    } else if (!v.drawing_other and e == .key and e.key.pressed and ((e.key.sym == .menu and !e.key.mods.shift) or (e.key.sym == .f10 and e.key.mods.shift))) {
        // The key only to the group with the keys (#606 review: each
        // group's strip sees the same key).
        fm.page_group = here;
        fm.page = pageShownNow(v);
        if (fm.page == null and list.len > 0) fm.tab = list[shown_at].serial;
    };
    if (fm.page_group == here) if (fm.page) |p| for (pages, page_labels) |q, l| {
        if (q == p) return pageMenu(v, f, rect, p, l, list);
    } else {
        fm.page = null; // closed since
    };
    // Pages alone: the menu still there for the first press on one.
    if (list.len == 0) return pageMenu(v, f, rect, pages[0], page_labels[0], list);
    const i = for (list, 0..) |o, k| {
        if (fm.tab != null and o.serial == fm.tab.?) break k;
    } else shown_at;
    const o = list[i];
    const rel = relOfOpen(v, o);
    const t = if (rel) |r| try file_menu.targetOf(v, f.arena, r) else null;
    const sub = try groupMenu(v, f, false);
    var items: [menu_rows.len]zui.widgets.MenuItem = undefined;
    for (menu_rows, &items) |row, *it| {
        var buf: [64]u8 = undefined;
        it.* = switch (row) {
            .sep => .{ .separator = true },
            .tab => |x| .{
                .label = switch (x) {
                    .close => "Close",
                    .close_others => "Close Others",
                    .close_right => "Close to the Right",
                    .close_saved => "Close Saved",
                    .close_all => "Close All",
                    .keep_open => "Keep Open",
                    .pin => if (o.pinned) "Unpin" else "Pin",
                    .split_right => "Split Right",
                    .move_to_group => "Move to Group",
                    .reveal_in_explorer => "Reveal in Explorer",
                    .copy_breadcrumbs => "Copy Breadcrumbs Path",
                },
                .shortcut = try f.arena.dupe(u8, v.keymap.shortcut(&buf, x.command()) orelse ""),
                .disabled = tabOff(v, x, o, i, list.len, t) != null,
                .items = if (x == .move_to_group) sub.items else &.{},
            },
            .file => |x| .{
                .label = x.label(),
                .shortcut = try f.arena.dupe(u8, v.keymap.shortcut(&buf, x.command()) orelse ""),
                .disabled = if (t) |tt| file_menu.offWhy(v, x, tt, .tab) != null else true,
            },
        };
    }
    const pick = try stripMenu(v, f, rect, &items, std.fs.path.basename(if (o.doc.isUntitled()) "Untitled" else o.doc.path)) orelse return false;
    switch (menu_rows[pick.item]) {
        .sep => return false,
        .file => |x| {
            const r = rel orelse return false;
            const owned = try v.editor.gpa.dupe(u8, r);
            if (fm.target) |old| v.editor.gpa.free(old);
            fm.target = owned;
            v.menu_action = file_menu.actionOf(x);
            f.redrawIn(0); // it runs in the next frame, on `target`
            return false;
        },
        .tab => |x| {
            switch (x) {
                .close => _ = try v.closeTab(o),
                .close_others => {
                    // The page tabs too (#608), as VS Code's.
                    closePagesBut(v, null);
                    try closeOthers(v, o);
                },
                .close_right => try closeToRight(v, o),
                .close_saved => try closeSavedTabs(v),
                .close_all => {
                    closePagesBut(v, null);
                    try closeAll(v);
                },
                .keep_open => keepOpen(v, o),
                .pin => togglePin(v, o),
                .split_right => {
                    try v.showOpen(o);
                    if (try groups.split(v)) v.group_focus = true;
                },
                .move_to_group => _ = try moveTo(v, o, sub.to[pick.sub orelse return false], false),
                .reveal_in_explorer => try revealInExplorer(v, o),
                .copy_breadcrumbs => _ = try copyBreadcrumbs(v),
            }
            return true;
        },
    }
}

/// The strip's menu, a file tab's or a page tab's: one widget, so the
/// right press zui routes by last frame's area finds it either way.
// Keyed by group: each group's strip its own menu.
fn stripMenu(v: *const View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, items: []const zui.widgets.MenuItem, label: []const u8) !@typeInfo(@typeInfo(@TypeOf(zui.widgets.contextMenu)).@"fn".return_type.?).error_union.payload {
    return zui.widgets.contextMenu(f, @src(), rect, items, .{ .label = label, .keys = true, .key = groups.keyOf(v) });
}

/// The tab items a page tab's menu has (#608).
const page_rows = [_]?TabItem{ .close, .close_others, .close_right, .close_all, null, .split_right, .move_to_group };

/// Page `p`'s menu, labelled `label`; true when the tabs changed.
fn pageMenu(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, p: Page, label: []const u8, list: []const *Files.Open) !bool {
    var buf: [4]Page = undefined;
    const open = pagesOpen(v, &buf);
    const at = std.mem.indexOfScalar(Page, open, p) orelse return false;
    var closable_files = false;
    for (list) |o| if (!o.pinned) {
        closable_files = true;
    };
    const n_groups = groups.count(v);
    const sub = try groupMenu(v, f, true);
    var items: [page_rows.len]zui.widgets.MenuItem = undefined;
    for (page_rows, &items) |row, *it| {
        const x = row orelse {
            it.* = .{ .separator = true };
            continue;
        };
        var kb: [64]u8 = undefined;
        it.* = .{
            .label = switch (x) {
                .close => "Close",
                .close_others => "Close Others",
                .close_right => "Close to the Right",
                .close_all => "Close All",
                .split_right => "Split Right",
                else => "Move to Group",
            },
            // The keys only where the command does what the item does
            // on a page (#608 review).
            .shortcut = switch (x) {
                .close_others, .close_all => try f.arena.dupe(u8, v.keymap.shortcut(&kb, x.command()) orelse ""),
                else => "",
            },
            .disabled = switch (x) {
                .close_others => open.len < 2 and !closable_files,
                .close_right => at + 1 >= open.len and !closable_files,
                .split_right => n_groups >= groups.max or !fileBehind(v),
                else => false,
            },
            .items = if (x == .move_to_group) sub.items else &.{},
        };
    }
    const pick = try stripMenu(v, f, rect, &items, label) orelse return false;
    v.file_menu.page = null;
    switch (page_rows[pick.item] orelse return false) {
        .close => closePage(v, p),
        .close_others, .close_right => |x| try closeAround(v, p, x),
        .close_all => {
            closePagesBut(v, null);
            try closeAll(v);
        },
        .split_right => _ = try movePage(v, p, 0),
        .move_to_group => _ = try movePageTo(v, p, sub.to[pick.sub orelse return false]),
        else => return false,
    }
    return true;
}

/// Why a tab item can't act on `o` (at `i` of `n`); null when it can.
fn tabOff(v: *View, x: TabItem, o: *Files.Open, i: usize, n: usize, t: ?file_menu.Target) ?[]const u8 {
    return switch (x) {
        // Only what they'd close (#556 review): pinned tabs stay.
        // Page tabs close too (#606 review).
        .close_others => if (hasPages(v)) null else for (v.tabs.items) |y| {
            if (y != o and !y.pinned) break null;
        } else "no other tab it may close",
        .close_right => if (i + 1 >= n) "no tab to its right" else for (v.tabs.items[@min(i + 1, v.tabs.items.len)..]) |y| {
            if (!y.pinned) break null;
        } else "every tab to its right is pinned",
        .close_saved => for (v.tabs.items) |y| {
            if (!y.pinned and !y.stand_in and !y.doc.modified()) break null;
        } else "no saved tab it may close",
        .close_all => if (hasPages(v)) null else for (v.tabs.items) |y| {
            if (!y.pinned) break null;
        } else "every tab is pinned",
        .keep_open => if (v.preview != o) "not the preview tab" else null,
        .split_right => if (groups.count(v) >= groups.max) "at most 4 editor groups" else null,
        .reveal_in_explorer => if (t == null) "not inside the folder open" else null,
        .copy_breadcrumbs => if (v.document != &o.doc) "only the shown tab" else crumbsOff(v),
        else => null,
    };
}

/// `o`'s path from the folder's root; null for an untitled file or one
/// outside the folder.
fn relOfOpen(v: *View, o: *const Files.Open) ?[]const u8 {
    if (o.doc.isUntitled()) return null;
    return file_menu.relOf(v, o.doc.target);
}

/// The tab shown, a file's.
fn shownOpen(v: *View) ?*Files.Open {
    if (v.files == null or v.pageShown()) return null;
    const i = shownIndex(v) orelse return null;
    const o = v.tabs.items[i];
    return if (o.stand_in) null else o;
}

/// Pins `o` (#532), or unpins it: it moves after the pinned tabs.
pub fn togglePin(v: *View, o: *Files.Open) void {
    o.pinned = !o.pinned;
    // A pinned preview is a tab for good: the next preview would close it.
    if (o.pinned) keepOpen(v, o);
    const i = std.mem.indexOfScalar(*Files.Open, v.tabs.items, o) orelse return;
    _ = v.tabs.orderedRemove(i);
    var at: usize = 0;
    while (at < v.tabs.items.len and v.tabs.items[at].pinned) at += 1;
    v.tabs.insertAssumeCapacity(at, o);
}

/// The preview tab (#142) made a tab for good.
pub fn keepOpen(v: *View, o: *Files.Open) void {
    if (v.preview == o) v.preview = null;
}

/// Closes the group's tabs without unsaved edits, the pinned kept.
pub fn closeSavedTabs(v: *View) !void {
    if (v.files == null) return;
    const gpa = v.editor.gpa;
    const copy = try gpa.dupe(*Files.Open, v.tabs.items);
    defer gpa.free(copy);
    for (copy) |o| if (!o.pinned and !o.stand_in and !o.doc.modified()) try v.closeTabNow(o);
}

fn groupAt(v: *View, key: u32) usize {
    for (v.groups.items, 0..) |g, k| if (g.key == key) return k;
    return 0;
}

/// Moves `o`'s tab into group `g` (1 to 4) or, `g` 0, a new group right
/// of the active one, which gets the keys; the group it leaves closes
/// with its last tab. False when there's no such group.
pub fn moveToGroup(v: *View, o: *Files.Open, g: usize) !bool {
    return moveTo(v, o, destOf(v, g, .right), false);
}

/// Where a tab goes (#609): group `group` (from 0), or a new group
/// beside group `beside` on `side`.
pub const Dest = union(enum) {
    group: usize,
    new: struct { beside: usize, side: groups.Side },
};

/// Move to Group's `g` (1-based; 0 a new group on `side` of this one).
pub fn destOf(v: *const View, g: usize, side: groups.Side) Dest {
    return if (g == 0) .{ .new = .{ .beside = v.group, .side = side } } else .{ .group = g - 1 };
}

/// Move to Group's submenu: the other groups, then a new one on each
/// side of this one (#609), off at `max` (and for a page without a file
/// behind it: the new group starts with that file).
const GroupMenu = struct { items: []zui.widgets.MenuItem, to: []Dest };

fn groupMenu(v: *const View, f: *zui.Ui.Frame, page: bool) !GroupMenu {
    const n = groups.count(v);
    const items = try f.arena.alloc(zui.widgets.MenuItem, n - 1 + 4);
    const to = try f.arena.alloc(Dest, items.len);
    var k: usize = 0;
    for (0..n) |g| if (g != v.group) {
        items[k] = .{ .label = try groups.nameOf(v, f.arena, g) };
        to[k] = .{ .group = g };
        k += 1;
    };
    const off = n >= groups.max or (page and !fileBehind(v));
    for ([_]struct { []const u8, groups.Side }{ .{ "New Group Left", .left }, .{ "New Group Right", .right }, .{ "New Group Above", .up }, .{ "New Group Below", .down } }) |x| {
        items[k] = .{ .label = x[0], .disabled = off };
        to[k] = .{ .new = .{ .beside = v.group, .side = x[1] } };
        k += 1;
    }
    return .{ .items = items[0..k], .to = to[0..k] };
}

/// `o`'s tab, of the active group, into `dest`, made the group with the
/// keys; left where it is too when `copy`. A group's only tab to a new
/// group beside it is a copy (#609): moving it would close the group it
/// left. False when it can't (its own group, no such group, `max`).
pub fn moveTo(v: *View, o: *Files.Open, dest: Dest, copy_asked: bool) !bool {
    _ = try groups.active(v);
    const n = groups.count(v);
    var copy = copy_asked;
    switch (dest) {
        .group => |k| if (k >= n or k == v.group) return false,
        .new => |d| {
            if (n >= groups.max or d.beside >= n) return false;
            if (d.beside == v.group and v.tabs.items.len == 1 and !hasPages(v)) copy = true;
        },
    }
    const from = v.groups.items[v.group].key;
    switch (dest) {
        .group => |k| {
            groups.activate(v, k);
            try v.showOpen(o);
        },
        .new => |d| if (d.beside == v.group) {
            try v.showOpen(o);
            if (!try groups.splitTo(v, d.side)) return false;
        } else {
            if (!try groups.add(v, d.beside, d.side)) return false;
            // Out of memory: no group left with no tab (#609 review).
            errdefer if (v.tabs.items.len == 0) groups.closeActive(v);
            try v.showOpen(o);
        },
    }
    const to = v.groups.items[v.group].key;
    if (!copy) {
        groups.activate(v, groupAt(v, from));
        try v.closeTabNow(o);
    }
    groups.focus(v, groupAt(v, to));
    return true;
}

/// The pages open in the active group, in the strip's order.
fn pagesOpen(v: *const View, out: *[4]Page) []Page {
    var n: usize = 0;
    for ([_]struct { Page, bool }{ .{ .welcome, v.welcome }, .{ .about, v.about }, .{ .settings, v.settings_tab }, .{ .plugin, v.plugin_tab } }) |x| if (x[1]) {
        out[n] = x[0];
        n += 1;
    };
    return out[0..n];
}

/// The page shown in the active group, if one is.
fn pageShownNow(v: *const View) ?Page {
    if (v.welcome_shown) return .welcome;
    if (v.about_shown) return .about;
    if (v.settings_shown) return .settings;
    if (v.plugin_tab_shown) return .plugin;
    return null;
}

/// A file of the group's behind its pages: not the stand-in (#411), nor
/// an untitled one nobody typed in (a new group needs one of its own).
pub fn fileBehind(v: *const View) bool {
    return anyFile(v.tabs.items);
}

/// `fileBehind` for the group keyed `key` (#606 review: a tab dragged
/// from a group that isn't the active one).
pub fn fileBehindIn(v: *const View, key: u32) bool {
    for (v.groups.items) |g| if (g.key == key) if (g.saved) |sv| return anyFile(sv.tabs.items);
    return fileBehind(v);
}

fn anyFile(tabs: []const *Files.Open) bool {
    for (tabs) |o| if (!o.stand_in and !(o.doc.isUntitled() and !o.doc.modified())) return true;
    return false;
}

/// Whether the active group has page `p`'s tab.
pub fn hasPage(v: *const View, p: Page) bool {
    return switch (p) {
        .welcome => v.welcome,
        .about => v.about,
        .settings => v.settings_tab,
        .plugin => v.plugin_tab,
    };
}

/// Whether the active group has a page tab open.
pub fn hasPages(v: *const View) bool {
    return v.welcome or v.about or v.settings_tab or v.plugin_tab;
}

/// Whether group `key` holds one file tab and no page: split beside its
/// own group, `moveTo` copies it (#606 review: the drop's words say so).
pub fn soleFileIn(v: *const View, key: u32) bool {
    for (v.groups.items) |g| if (g.key == key) if (g.saved) |sv|
        return sv.tabs.items.len == 1 and !(sv.welcome or sv.about or sv.settings_tab or sv.plugin_tab);
    return v.tabs.items.len == 1 and !hasPages(v);
}

/// A page tab's drag tag (#609): above every file serial.
pub fn pageTag(p: Page) u64 {
    return std.math.maxInt(u64) - 1 - @as(u64, @backingInt(p));
}

/// The page a drag tag names, if it names one.
pub fn pageOfTag(t: u64) ?Page {
    for (std.enums.values(Page)) |p| if (t == pageTag(p)) return p;
    return null;
}

/// Page `p`'s tab closed (#608).
pub fn closePage(v: *View, p: Page) void {
    switch (p) {
        .welcome => {
            v.welcome = false;
            v.welcome_shown = false;
        },
        .about => v.closeAbout(),
        .settings => v.closeSettings(),
        .plugin => v.closePluginTab(),
    }
}

/// Page `p` shown, as its tab chosen.
fn revealPage(v: *View, p: Page) !void {
    switch (p) {
        .welcome => try v.showWelcome(),
        .about => v.revealAbout(),
        .settings => v.showSettings(),
        .plugin => v.showPluginTab(),
    }
}

/// Every page of the active group but `keep` closed.
fn closePagesBut(v: *View, keep: ?Page) void {
    var buf: [4]Page = undefined;
    for (pagesOpen(v, &buf)) |p| if (keep == null or p != keep.?) closePage(v, p);
}

/// Move to Group and Split Right on a page tab (#608): page `p` to group
/// `g` (1-based; 0 a new group right), with what it shows (About or
/// What's New, the plugin and whether it's kept), gone from this one.
/// False when `g` is this group, or there's no room for a new one.
// ponytail: a new group made for a page carries the file behind it, as
// split does (groups.split needs one); Split Right moves a page rather
// than copying it: Settings and About keep one state for the window. A
// group has one slot per kind: a page moved onto one of its kind there
// replaces it (About over What's New, one plugin's details over
// another's).
pub fn movePage(v: *View, p: Page, g: usize) !bool {
    return movePageTo(v, p, destOf(v, g, .right));
}

/// Page `p` of the active group into `dest` (#609): beside this group it
/// needs a file behind it (the new group starts with it); beside another
/// the new group has a stand-in behind the page.
pub fn movePageTo(v: *View, p: Page, dest: Dest) !bool {
    _ = try groups.active(v);
    const n = groups.count(v);
    switch (dest) {
        .group => |k| if (k >= n or k == v.group) return false,
        .new => |d| if (n >= groups.max or d.beside >= n or (d.beside == v.group and !fileBehind(v))) return false,
    }
    const about_page = v.about_page;
    var id_buf: [64]u8 = undefined;
    var name_buf: [128]u8 = undefined;
    const id = id_buf[0..v.plugin_tab_id_len];
    @memcpy(id, v.pluginTabId());
    const name = name_buf[0..v.plugin_tab_name_len];
    @memcpy(name, v.pluginTabTitle());
    const pinned = v.plugin_tab_pinned;
    const from = v.groups.items[v.group].key;
    const was = pageShownNow(v);
    switch (dest) {
        .group => |k| groups.activate(v, k),
        .new => |d| if (d.beside == v.group) {
            // split refuses over a page: the file behind it for a moment.
            v.welcome_shown = false;
            v.about_shown = false;
            v.settings_shown = false;
            v.plugin_tab_shown = false;
            if (!try groups.splitTo(v, d.side)) {
                if (was) |w| try revealPage(v, w);
                return false;
            }
        } else {
            const fs = v.files orelse return false;
            if (!try groups.add(v, d.beside, d.side)) return false;
            errdefer if (v.tabs.items.len == 0) groups.closeActive(v);
            const u = try fs.untitled();
            u.stand_in = true;
            try v.showOpen(u);
        },
    }
    switch (p) {
        .welcome => try v.showWelcome(),
        .about => {
            v.about = true;
            v.about_page = about_page;
            v.revealAbout();
        },
        .settings => v.showSettings(),
        .plugin => v.showPluginDetails(id, name, pinned),
    }
    const to = v.groups.items[v.group].key;
    groups.activate(v, groupAt(v, from));
    if (was) |w| if (w != p) try revealPage(v, w);
    closePage(v, p);
    groups.focus(v, groupAt(v, to));
    return true;
}

/// The explorer shown with `o`'s row selected (the tree's list brings it
/// into view).
pub fn revealInExplorer(v: *View, o: *Files.Open) !void {
    const rel = relOfOpen(v, o) orelse return v.say(.info, "Reveal in Explorer: not inside the folder open", .{});
    if (!try @import("input.zig").showExplorer(v)) return;
    try v.explorer.revealPath(v.editor.gpa, rel);
}

fn crumbsOff(v: *View) ?[]const u8 {
    const sv = v.servers orelse return "no language server";
    const d = v.document orelse return "no file shown";
    const caps = sv.capsOf(d) orelse return "no language server for this file";
    return if (caps.document_symbol) null else "its language server doesn't list symbols";
}

/// Copy Breadcrumbs Path (#532): the shown file's symbols asked for; the
/// path copied once they're in (`pollCrumbs`). The refusal, or null.
pub fn copyBreadcrumbs(v: *View) !?[]const u8 {
    const o = shownOpen(v) orelse return "no file shown";
    if (crumbsOff(v)) |why| {
        v.say(.info, "Copy Breadcrumbs Path: {s}", .{why});
        return why;
    }
    const sv = v.servers.?;
    if (!try sv.askSymbols(&o.doc, false, "")) return "its language server doesn't list symbols";
    v.file_menu.crumbs = .{ .serial = o.serial, .symbols = sv.symbols.serial, .id = if (sv.symbols.asked) |a| a.id else 0 };
    return null;
}

/// Each frame: the breadcrumbs asked for copied once the symbols came.
pub fn pollCrumbs(v: *View) !void {
    const c = v.file_menu.crumbs orelse return;
    const sv = v.servers orelse return;
    if (sv.symbols.serial == c.symbols) {
        // Still the question waiting: wait. Else (an error, a timeout,
        // the server gone, a newer question) it won't come: said, dropped.
        if (sv.symbols.asked) |a| if (a.id == c.id) return;
        v.file_menu.crumbs = null;
        return v.say(.info, "Copy Breadcrumbs Path: the language server gave no symbols.", .{});
    }
    v.file_menu.crumbs = null;
    const o = shownOpen(v) orelse return;
    if (o.serial != c.serial or sv.symbols.doc != &o.doc or sv.symbols.workspace) return v.say(.info, "Copy Breadcrumbs Path: the file shown changed first; nothing copied.", .{});
    // Asked before an edit (#556 review): its ranges are another text's.
    if (sv.symbols.ops != o.doc.editor.buffer.log.items.len) return v.say(.info, "Copy Breadcrumbs Path: the text changed while the symbols were asked; nothing copied.", .{});
    const gpa = v.editor.gpa;
    const sels = try v.editor.selectionsOf(@import("../Buffer.zig").local);
    if (sels.list.items.len == 0) return;
    const line = v.editor.buffer.text.lineOf(sels.caret(&v.editor.buffer, 0)) orelse 0;
    const text = try breadcrumbs(gpa, relOfOpen(v, o) orelse std.fs.path.basename(o.doc.path), sv.symbols.list, @intCast(line));
    v.file_menu.setPending(gpa, .{ .copy = text });
}

/// `file > A > b`: the symbols holding `line`, outermost first.
// ponytail: by line, not column: two symbols on one line both count;
// the server's units converted would tell them apart.
pub fn breadcrumbs(gpa: std.mem.Allocator, file: []const u8, list: []const @import("../lsp/Servers.zig").Symbol, line: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, file);
    var depth: usize = 0;
    for (list) |s| {
        const range = s.range orelse s.place.range;
        if (s.depth != depth or range.start.line > line or range.end.line < line) continue;
        try out.print(gpa, " > {s}", .{s.name});
        depth += 1;
    }
    return out.toOwnedSlice(gpa);
}

test "breadcrumbs (#532): the symbols holding the line, outermost first; a sibling's child not taken" {
    const S = @import("../lsp/Servers.zig").Symbol;
    const r = struct {
        fn of(name: []const u8, a: u32, b: u32, depth: u8) S {
            const at: @import("../lsp/Client.zig").Range = .{ .start = .{ .line = a, .character = 0 }, .end = .{ .line = a, .character = 1 } };
            return .{ .name = name, .detail = "", .kind = 0, .depth = depth, .path = "", .place = .{ .path = "", .range = at, .encoding = .utf16 }, .range = .{ .start = .{ .line = a, .character = 0 }, .end = .{ .line = b, .character = 0 } } };
        }
    }.of;
    const list = [_]S{ r("A", 0, 4, 0), r("a1", 1, 2, 1), r("B", 5, 9, 0), r("b1", 6, 8, 1), r("x", 7, 7, 2) };
    const got = try breadcrumbs(std.testing.allocator, "src/m.zig", &list, 7);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("src/m.zig > B > b1 > x", got);
    const top = try breadcrumbs(std.testing.allocator, "m.zig", &list, 4);
    defer std.testing.allocator.free(top);
    try std.testing.expectEqualStrings("m.zig > A", top);
}

/// The commands' halves: on the tab shown.
pub fn togglePinTab(v: *View) !void {
    if (shownOpen(v)) |o| togglePin(v, o);
}

pub fn keepOpenTab(v: *View) !void {
    if (shownOpen(v)) |o| keepOpen(v, o);
}

pub fn revealShownInExplorer(v: *View) !void {
    if (shownOpen(v)) |o| try revealInExplorer(v, o);
}

pub fn moveShownToGroup(v: *View, g: usize, side: groups.Side) !?[]const u8 {
    const o = shownOpen(v) orelse return "no file shown";
    if (g == v.group + 1) return "already in that group";
    if (g == 0 and groups.count(v) >= groups.max) return "at most 4 editor groups";
    return if (try moveTo(v, o, destOf(v, g, side), false)) null else if (g == 0) "the editor can't split now" else "no such editor group";
}
