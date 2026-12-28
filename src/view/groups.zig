// SPDX-License-Identifier: MIT

//! Editor groups (#188): the editor area split into columns side by
//! side, each with its own tabs and its own file shown, as VS Code's,
//! Zed's and Lapce's. `split_editor` (Ctrl+\) opens the shown file in a
//! new group right of the active one; `focus_group_1` to `_4` (Ctrl+1
//! to 4) give one the keys; closing a group's last tab closes it.
//!
//! The active group is the view's own fields (editor, document, lines,
//! tabs, pages…): everything that works on "the file shown" works on
//! it unchanged. The others wait in `View.groups`, each its `Saved`
//! state, swapped in to be drawn and swapped back. A press,
//! key or text sent to another group's text makes it the active one
//! before the frame's events are taken (`follow`), as does a choice in
//! its tab strip.
// ponytail: a file shown in two groups is one editor: its carets and
// selections are shared (scroll is per group). Carets per view need
// selections per view in the editor. Groups are equal columns, never
// resized, never stacked; at most `max` of them.

const std = @import("std");
const zui = @import("zui");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Editor = @import("../Editor.zig");
const Document = @import("../Document.zig");
const Open = @import("../files.zig").Files.Open;
const Rect = zui.DrawList.Rect;

/// Most groups.
pub const max = 4;

/// A group not shown active: the view's fields it had.
pub const Saved = struct {
    tabs: std.ArrayList(*Open),
    editor: *Editor,
    document: ?*Document,
    syntax: ?View.Syntax,
    lines: @import("../lines.zig").Lines,
    widest: usize,
    geometry: View.Geometry,
    git_marks: @import("../git_marks.zig").Marks,
    /// Its text's merge conflicts (#429): each group's own.
    conflicts: @import("../conflicts.zig").Cache,
    /// Its change block (#470): each group's own.
    change_block: ?@import("change_block.zig").Block,
    welcome: bool,
    welcome_shown: bool,
    about: bool,
    about_shown: bool,
    /// About or What's New in that slot (#586 review: each group's own).
    about_page: @FieldType(View, "about_page") = .info,
    /// Its notes page asked for the keys (#593 review: the group that
    /// opened it takes them, not another drawing its own notes first).
    notes_focus: bool = false,
    settings_tab: bool,
    settings_shown: bool,
    /// A plugin's details tab (#348), as Settings' (#353 review).
    plugin_tab: bool,
    plugin_tab_shown: bool,
    plugin_tab_pinned: bool,
    plugin_tab_id_buf: [64]u8,
    plugin_tab_id_len: usize,
    plugin_tab_name_buf: [128]u8,
    plugin_tab_name_len: usize,
    md_preview_shown: bool,
    md_preview_of: u64,
    /// The diff view in this group's text's place, and of which opening
    /// (#489).
    diff_shown: bool,
    diff_of: u64,
    top_line: u32,
};

pub const Group = struct {
    /// Stable: the scope of its widgets' ids, so its scroll and focus
    /// stay its own whichever column it is in.
    key: u32,
    /// Null for the active group: its state is the view's.
    saved: ?Saved = null,

    /// The scope its widgets are built in; the first group's is none,
    /// so a window of one group has the ids it always had.
    pub fn scope(g: Group) zui.Id {
        return if (g.key == 0) .none else zui.Id.of(.none, @src(), g.key);
    }

    /// Its text's click region (`View.build`'s `click_id` in its scope).
    pub fn clickId(g: Group) zui.Id {
        return zui.Id.of(g.scope(), view_mod.click_src, 0);
    }
};

/// Group `k`'s text's click region.
pub fn idOf(v: *const View, k: usize) zui.Id {
    return if (v.groups.items.len == 0) zui.Id.of(.none, view_mod.click_src, 0) else v.groups.items[k].clickId();
}

/// Group `k`'s scope.
pub fn scopeOf(v: *const View, k: usize) zui.Id {
    return if (v.groups.items.len == 0) .none else v.groups.items[k].scope();
}

/// The groups there are; one when none was split.
/// The active group's key; 0 before there are groups.
pub fn keyOf(v: *const View) u32 {
    return if (v.group < v.groups.items.len) v.groups.items[v.group].key else 0;
}

pub fn count(v: *const View) usize {
    return @max(1, v.groups.items.len);
}

/// The active group, made a list of one if none was split.
pub fn active(v: *View) error{OutOfMemory}!*Group {
    if (v.groups.items.len == 0) try v.groups.append(v.editor.gpa, .{ .key = 0 });
    return &v.groups.items[v.group];
}

fn save(v: *View) Saved {
    return .{
        .tabs = v.tabs,
        .editor = v.editor,
        .document = v.document,
        .syntax = v.syntax,
        .lines = v.lines,
        .widest = v.widest,
        .geometry = v.geometry,
        .git_marks = v.git_marks,
        .conflicts = v.conflicts,
        .change_block = v.change_block,
        .welcome = v.welcome,
        .welcome_shown = v.welcome_shown,
        .about = v.about,
        .about_shown = v.about_shown,
        .about_page = v.about_page,
        .notes_focus = v.notes_focus,
        .settings_tab = v.settings_tab,
        .settings_shown = v.settings_shown,
        .plugin_tab = v.plugin_tab,
        .plugin_tab_shown = v.plugin_tab_shown,
        .plugin_tab_pinned = v.plugin_tab_pinned,
        .plugin_tab_id_buf = v.plugin_tab_id_buf,
        .plugin_tab_id_len = v.plugin_tab_id_len,
        .plugin_tab_name_buf = v.plugin_tab_name_buf,
        .plugin_tab_name_len = v.plugin_tab_name_len,
        .md_preview_shown = v.md_preview_shown,
        .md_preview_of = v.md_preview_of,
        .diff_shown = v.diff_view.shown,
        .diff_of = v.diff_view.of,
        .top_line = v.top_line,
    };
}

fn load(v: *View, s: Saved) void {
    v.tabs = s.tabs;
    v.editor = s.editor;
    v.document = s.document;
    v.syntax = s.syntax;
    v.lines = s.lines;
    v.widest = s.widest;
    v.geometry = s.geometry;
    v.git_marks = s.git_marks;
    v.conflicts = s.conflicts;
    v.change_block = s.change_block;
    v.welcome = s.welcome;
    v.welcome_shown = s.welcome_shown;
    v.about = s.about;
    v.about_shown = s.about_shown;
    v.about_page = s.about_page;
    v.notes_focus = s.notes_focus;
    v.settings_tab = s.settings_tab;
    v.settings_shown = s.settings_shown;
    v.plugin_tab = s.plugin_tab;
    v.plugin_tab_shown = s.plugin_tab_shown;
    v.plugin_tab_pinned = s.plugin_tab_pinned;
    v.plugin_tab_id_buf = s.plugin_tab_id_buf;
    v.plugin_tab_id_len = s.plugin_tab_id_len;
    v.plugin_tab_name_buf = s.plugin_tab_name_buf;
    v.plugin_tab_name_len = s.plugin_tab_name_len;
    v.md_preview_shown = s.md_preview_shown;
    v.md_preview_of = s.md_preview_of;
    v.diff_view.shown = s.diff_shown;
    v.diff_view.of = s.diff_of;
    v.top_line = s.top_line;
    // What was worked out for the text shown before.
    v.preedit = .{};
    v.drag_from = null;
    v.trailing = null;
    v.caret_column = null;
    v.rows_len = 0;
    v.rows_ops = 0;
    v.marks_len = 0;
    v.marks_ops = 0;
    v.walked = 0;
    v.paste_wanted = false;
    v.find_bar.refind = true;
}

/// Makes group `k` the active one.
pub fn activate(v: *View, k: usize) void {
    if (k == v.group or k >= v.groups.items.len) return;
    v.groups.items[v.group].saved = save(v);
    load(v, v.groups.items[k].saved.?);
    v.groups.items[k].saved = null;
    v.group = k;
}

/// Splits right: a new group after the active one, showing its file,
/// made active. False at `max` groups, or with a page shown.
pub fn split(v: *View) !bool {
    const gpa = v.editor.gpa;
    _ = try active(v);
    if (v.groups.items.len >= max) {
        v.say(.info, "At most {d} editor groups.", .{max});
        return false;
    }
    const fs = v.files orelse return false;
    const shown = for (v.tabs.items) |o| {
        if (v.document == &o.doc) break o;
    } else null;
    if (v.pageShown() or shown == null) {
        v.say(.info, "Show a file to split the editor.", .{});
        return false;
    }
    _ = fs;
    try v.groups.ensureUnusedCapacity(gpa, 1);
    var tabs: std.ArrayList(*Open) = .empty;
    errdefer tabs.deinit(gpa);
    try tabs.append(gpa, shown.?);
    const at = v.group + 1;
    // Its state: the shown file's, as the view has it now; the marks
    // against HEAD read again for it.
    var s = save(v);
    s.tabs = tabs;
    s.git_marks = .{};
    s.conflicts = .{};
    s.change_block = null;
    s.welcome = false;
    s.about = false;
    s.about_shown = false;
    s.notes_focus = false;
    s.settings_tab = false;
    s.plugin_tab = false;
    s.plugin_tab_shown = false;
    s.md_preview_shown = false;
    s.md_preview_of = 0;
    s.diff_shown = false;
    s.diff_of = 0;
    v.groups.insertAssumeCapacity(at, .{ .key = v.group_key, .saved = s });
    v.group_key += 1;
    activate(v, at);
    return true;
}

/// A new group, empty, after the last, made active: its tabs and file
/// for the caller to give (a session's).
pub fn addRight(v: *View) error{OutOfMemory}!void {
    const gpa = v.editor.gpa;
    _ = try active(v);
    try v.groups.ensureUnusedCapacity(gpa, 1);
    var s = save(v);
    s.tabs = .empty;
    s.git_marks = .{};
    s.conflicts = .{};
    s.welcome = false;
    s.welcome_shown = false;
    s.about = false;
    s.about_shown = false;
    s.notes_focus = false;
    s.settings_tab = false;
    s.settings_shown = false;
    s.plugin_tab = false;
    s.plugin_tab_shown = false;
    s.md_preview_shown = false;
    s.md_preview_of = 0;
    s.diff_shown = false;
    s.diff_of = 0;
    v.groups.appendAssumeCapacity(.{ .key = v.group_key, .saved = s });
    v.group_key += 1;
    activate(v, v.groups.items.len - 1);
}

/// Whether another group than the active one has `o` among its tabs.
pub fn elsewhere(v: *const View, o: *const Open) bool {
    for (v.groups.items, 0..) |g, i| if (i != v.group) {
        if (std.mem.indexOfScalar(*Open, g.saved.?.tabs.items, @constCast(o)) != null) return true;
    };
    return false;
}

/// Closes the active group (its tabs empty): the one left of it (else
/// right) becomes active.
pub fn closeActive(v: *View) void {
    if (v.groups.items.len <= 1) return;
    const k = v.group;
    activate(v, if (k > 0) k - 1 else 1);
    var gone = v.groups.orderedRemove(k);
    if (v.group > k) v.group -= 1;
    drop(v, &gone.saved.?);
}

fn drop(v: *View, s: *Saved) void {
    s.tabs.deinit(v.editor.gpa);
    s.git_marks.deinit();
    s.conflicts.deinit(v.editor.gpa);
}

/// One group again: the others' tabs after the active one's (each file
/// once), as before a folder's files are closed.
pub fn joinAll(v: *View) error{OutOfMemory}!void {
    const gpa = v.editor.gpa;
    var i: usize = 0;
    while (i < v.groups.items.len) {
        if (i == v.group) {
            i += 1;
            continue;
        }
        var g = v.groups.orderedRemove(i);
        if (v.group > i) v.group -= 1;
        defer drop(v, &g.saved.?);
        for (g.saved.?.tabs.items) |o| if (std.mem.indexOfScalar(*Open, v.tabs.items, o) == null) try v.tabs.append(gpa, o);
    }
    if (v.groups.items.len == 1) v.groups.items[0].key = 0;
    v.group = 0;
}

/// Frees the groups not active.
pub fn deinit(v: *View) void {
    for (v.groups.items) |*g| if (g.saved) |*s| drop(v, s);
    v.groups.deinit(v.editor.gpa);
}

/// The columns across `area`, one per group, a line apart.
pub fn columns(f: *zui.Ui.Frame, n: usize, area: Rect) ![]Rect {
    const out = try f.arena.alloc(Rect, n);
    const line = @max(1, @round(f.scale));
    const nf: f32 = @floatFromInt(n);
    const w = @max(0, (area.w - line * (nf - 1)) / nf);
    for (out, 0..) |*r, i| {
        const x = @round(area.x + @as(f32, @floatFromInt(i)) * (w + line));
        const end = if (i + 1 == n) area.x + area.w else @round(area.x + @as(f32, @floatFromInt(i)) * (w + line) + w);
        r.* = .{ .x = x, .y = area.y, .w = @max(0, end - x), .h = area.h };
    }
    return out;
}

/// Before the events are taken: a group the frame sends something to
/// (a press, keys, text on its text), or whose text has the focus,
/// becomes the active one.
pub fn follow(v: *View, f: *zui.Ui.Frame) void {
    // One given the keys by a command: theirs from this frame.
    if (v.groups.items.len <= 1 or v.group_focus) return;
    const focused = if (f.input) |in| in.focused else zui.Id.none;
    for (v.groups.items, 0..) |g, k| {
        if (k == v.group) continue;
        const id = g.clickId();
        const sent = for (f.targets) |t| {
            if (t == id) break true;
        } else false;
        if (sent or focused == id) {
            activate(v, k);
            return;
        }
    }
}

/// Gives group `k` (from 0) the keys (the next frame's text); nothing
/// when there's none.
pub fn focus(v: *View, k: usize) void {
    if (k >= count(v)) return;
    if (v.groups.items.len > 0) activate(v, k);
    v.group_focus = true;
}
