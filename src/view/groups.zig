// SPDX-License-Identifier: MIT

//! Editor groups (#188): the editor area split into columns side by
//! side, each column a stack of rows (#609), each group with its own
//! tabs and its own file shown, as VS Code's, Zed's and Lapce's.
//! `split_editor` (Ctrl+\) opens the shown file in a new group right of
//! the active one; a tab or file dragged to a side of a group's text
//! opens in a new group there (`zoneOf`, view/dropping.zig);
//! `focus_group_1` to `_4` (Ctrl+1 to 4) give one the keys, in reading
//! order (the list is column by column, top to bottom); closing a
//! group's last tab closes it.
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
// selections per view in the editor. Groups are equal columns of equal
// rows, never resized, two levels only (rows in columns, no columns in a
// row); at most `max` of them. A split tree with dividers is the upgrade.
// No least row height: in a short window stacked rows' strips shrink
// with them (a split refused below one is the fix).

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
    /// Stacked under the group before it, in its column (#609); the
    /// first of a column isn't.
    below: bool = false,
    /// Its tab strip's id last built (`zui.widgets.TabsResult.strip`):
    /// which group a tab dragged out of a strip came from.
    strip: u64 = 0,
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

/// Each group's colors read again from its file (#606 review): a
/// grammar tried again (`Files.retryGrammars`) starts a parse the view
/// has no hold of.
pub fn resyncSyntax(v: *View, fs: *@import("../files.zig").Files) void {
    for (fs.list.items) |o| {
        if (v.editor == &o.doc.editor) v.syntax = o.syntax();
        for (v.groups.items) |*g| if (g.saved) |*sv| if (sv.editor == &o.doc.editor) {
            sv.syntax = o.syntax();
        };
    }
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
    // Saved geometry's lens rows may have moved since: the editor's own,
    // as they are now (#570 review).
    v.geometry.lens_lines = s.editor.lenses.rows.items;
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

/// Splits right: a new group right of the active one's column, showing
/// its file, made active. False at `max` groups, or with a page shown.
pub fn split(v: *View) !bool {
    return splitTo(v, .right);
}

/// A new group beside the active one on `side`, showing its file, made
/// active; as `split`.
pub fn splitTo(v: *View, side: Side) !bool {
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
    var bl: [max]bool = undefined;
    const pl = placeOf(belowOf(v, &bl), v.group, side);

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
    insert(v, pl, s);
    return true;
}

/// Puts a group of state `s` where `pl` says, made active.
fn insert(v: *View, pl: Place, s: Saved) void {
    if (pl.next_below) |b| v.groups.items[pl.at].below = b;
    if (pl.at <= v.group) v.group += 1;
    v.groups.insertAssumeCapacity(pl.at, .{ .key = v.group_key, .below = pl.below, .saved = s });
    v.group_key += 1;
    activate(v, pl.at);
}

/// Each group's `below`, into `out`.
fn belowOf(v: *const View, out: *[max]bool) []const bool {
    const n = @min(v.groups.items.len, max);
    for (v.groups.items[0..n], 0..) |g, i| out[i] = g.below;
    return out[0..n];
}

/// A new group, empty, after the last, made active: its tabs and file
/// for the caller to give (a session's).
pub fn addRight(v: *View) error{OutOfMemory}!void {
    _ = try add(v, v.groups.items.len -| 1, .right);
}

/// A new group, empty, beside group `at` on `side`, made active: its
/// tabs and file for the caller to give. False at `max`; nothing
/// changed when out of memory.
pub fn add(v: *View, at: usize, side: Side) error{OutOfMemory}!bool {
    const gpa = v.editor.gpa;
    _ = try active(v);
    if (v.groups.items.len >= max) return false;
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
    s.change_block = null;
    var bl: [max]bool = undefined;
    insert(v, placeOf(belowOf(v, &bl), @min(at, v.groups.items.len - 1), side), s);
    return true;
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
    // The first of a column gone: the one under it starts the column.
    if (!v.groups.items[k].below and k + 1 < v.groups.items.len and v.groups.items[k + 1].below) v.groups.items[k + 1].below = false;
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
    for (v.groups.items) |*g| g.below = false;
    v.group = 0;
}

/// Frees the groups not active.
pub fn deinit(v: *View) void {
    for (v.groups.items) |*g| if (g.saved) |*s| drop(v, s);
    v.groups.deinit(v.editor.gpa);
}

/// A side of a group (#609).
pub const Side = enum { left, right, up, down };

/// Where a drag over a group's text lands: in it, or a new group beside.
pub const Zone = union(enum) { middle, side: Side };

/// The zone of `(x, y)` over `body`: the outer quarter on each side a new
/// group there (in a corner, the nearer edge as a fraction of each);
/// else the middle, and always when `can_split` is false.
pub fn zoneOf(body: Rect, x: f32, y: f32, can_split: bool) Zone {
    if (!can_split or body.w <= 0 or body.h <= 0) return .middle;
    const l = (x - body.x) / body.w;
    const u = (y - body.y) / body.h;
    const d = [_]struct { f32, Side }{ .{ l, .left }, .{ 1 - l, .right }, .{ u, .up }, .{ 1 - u, .down } };
    var best = d[0];
    for (d[1..]) |e| if (e[0] < best[0]) {
        best = e;
    };
    return if (best[0] < 0.25) .{ .side = best[1] } else .middle;
}

/// What a zone's overlay covers: the body, or the half a new group would
/// take.
pub fn zoneRect(body: Rect, z: Zone) Rect {
    var r = body;
    switch (z) {
        .middle => {},
        .side => |sd| switch (sd) {
            .left => r.w = body.w / 2,
            .right => {
                r.w = body.w / 2;
                r.x = body.x + body.w - r.w;
            },
            .up => r.h = body.h / 2,
            .down => {
                r.h = body.h / 2;
                r.y = body.y + body.h - r.h;
            },
        },
    }
    return r;
}

/// Where a new group goes in the list: at `at`, stacked (`below`) or a
/// column's first; `next_below` the `below` of the group it pushes on
/// (up: the one it goes over), when that changes.
pub const Place = struct { at: usize, below: bool, next_below: ?bool };

/// The place of a new group beside group `at` on `side`, `below` being
/// each group's flag: left and right a whole column before or after its
/// column, up and down in its column.
pub fn placeOf(below: []const bool, at: usize, side: Side) Place {
    if (below.len == 0) return .{ .at = @intFromBool(side == .right or side == .down), .below = side == .up or side == .down, .next_below = if (side == .up) true else null };
    var start = at;
    while (start > 0 and below[start]) start -= 1;
    var end = at;
    while (end + 1 < below.len and below[end + 1]) end += 1;
    return switch (side) {
        .left => .{ .at = start, .below = false, .next_below = null },
        .right => .{ .at = end + 1, .below = false, .next_below = null },
        .down => .{ .at = at + 1, .below = true, .next_below = null },
        .up => .{ .at = at, .below = below[at], .next_below = true },
    };
}

/// A group's strip and text (#609).
pub const Cell = struct {
    strip: Rect,
    body: Rect,
    /// The first row of its column: the bars over the editor (the trust
    /// question, downloads) are over it.
    top: bool,
    /// Its column's last row: the bottom dock's room is under its text.
    last: bool,
};

/// The cells of groups flagged `below` (column by column): `area` the
/// text's room as one group has it (the strips above it, `strip_h`
/// high), the columns equal and a `line` apart, the rows of a column
/// equal over the room above the bottom dock (`bottom`), a line apart;
/// the last row's text to `area`'s end, as one group's.
pub fn cellsOf(below: []const bool, area: Rect, strip_h: f32, bottom: f32, line: f32, out: *[max]Cell) []Cell {
    const n = @max(1, @min(below.len, max));
    var cols: usize = 0;
    for (0..n) |i| cols += @intFromBool(i == 0 or !below[i]);
    const nf: f32 = @floatFromInt(cols);
    const w = @max(0, (area.w - line * (nf - 1)) / nf);
    const top = area.y - strip_h;
    const room = @max(0, area.y + area.h - bottom - top);
    var i: usize = 0;
    var c: usize = 0;
    while (i < n) : (c += 1) {
        var rows: usize = 1;
        while (i + rows < n and below[i + rows]) rows += 1;
        const cx = @round(area.x + @as(f32, @floatFromInt(c)) * (w + line));
        const cend = if (c + 1 == cols) area.x + area.w else @round(area.x + @as(f32, @floatFromInt(c)) * (w + line) + w);
        const rf: f32 = @floatFromInt(rows);
        const h = @max(0, (room - line * (rf - 1)) / rf);
        for (0..rows) |r| {
            const last = r + 1 == rows;
            const y0 = if (r == 0) top else @round(top + @as(f32, @floatFromInt(r)) * (h + line));
            const sh = if (rows == 1) strip_h else @min(strip_h, h);
            const by = y0 + sh;
            const bend = if (last) area.y + area.h else @round(top + @as(f32, @floatFromInt(r)) * (h + line) + h);
            out[i + r] = .{
                .strip = .{ .x = cx, .y = y0, .w = @max(0, cend - cx), .h = sh },
                .body = .{ .x = cx, .y = by, .w = @max(0, cend - cx), .h = @max(0, bend - by) },
                .top = r == 0,
                .last = last,
            };
        }
        i += rows;
    }
    return out[0..n];
}

/// Group `k`'s name by its place, for screen readers and menus (#609
/// review): "Group 2 (bottom left)"; "Group 2" alone for one group.
pub fn nameOf(v: *const View, arena: std.mem.Allocator, k: usize) ![]const u8 {
    var bl: [max]bool = undefined;
    const below = belowOf(v, &bl);
    if (below.len <= 1 or k >= below.len) return std.fmt.allocPrint(arena, "Group {d}", .{k + 1});
    var cols: usize = 0;
    var col: usize = 0;
    var row: usize = 0;
    var rows: usize = 0;
    for (below, 0..) |b, i| {
        if (i == 0 or !b) {
            cols += 1;
            if (i <= k) {
                col = cols - 1;
                row = 0;
            }
        } else if (i <= k) row += 1;
    }
    var start = k;
    while (start > 0 and below[start]) start -= 1;
    rows = 1;
    while (start + rows < below.len and below[start + rows]) rows += 1;
    const across = [_][]const u8{ "left", "middle", "right" };
    const down = [_][]const u8{ "top", "middle", "bottom" };
    const h: ?[]const u8 = if (cols == 1) null else if (cols == 2) across[col * 2] else if (cols == 3) across[col] else try std.fmt.allocPrint(arena, "column {d}", .{col + 1});
    const w: ?[]const u8 = if (rows == 1) null else if (rows == 2) down[row * 2] else if (rows == 3) down[row] else try std.fmt.allocPrint(arena, "row {d}", .{row + 1});
    if (h != null and w != null) return std.fmt.allocPrint(arena, "Group {d} ({s} {s})", .{ k + 1, w.?, h.? });
    return std.fmt.allocPrint(arena, "Group {d} ({s})", .{ k + 1, w orelse h.? });
}

/// The view's groups' cells over `area` (`cellsOf`), in the frame's arena.
pub fn cells(v: *const View, f: *zui.Ui.Frame, area: Rect, strip_h: f32) ![]Cell {
    var below: [max]bool = @splat(false);
    for (v.groups.items, 0..) |g, i| if (i < max) {
        below[i] = g.below;
    };
    var out: [max]Cell = undefined;
    const cs = cellsOf(below[0..count(v)], area, strip_h, v.bottomHeight(), @max(1, @round(f.scale)), &out);
    return f.arena.dupe(Cell, cs);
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

const testing = std.testing;

test "groups (#609): zoneOf: the outer quarters are sides, the nearer edge in a corner; the middle else, and always when it can't split" {
    const b: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 200 };
    try testing.expectEqual(Zone{ .side = .left }, zoneOf(b, 10, 100, true));
    try testing.expectEqual(Zone{ .side = .right }, zoneOf(b, 390, 100, true));
    try testing.expectEqual(Zone{ .side = .up }, zoneOf(b, 200, 10, true));
    try testing.expectEqual(Zone{ .side = .down }, zoneOf(b, 200, 190, true));
    try testing.expectEqual(Zone.middle, zoneOf(b, 200, 100, true));
    // A corner: 5 from the left, 20 from the top (as fractions of each).
    try testing.expectEqual(Zone{ .side = .left }, zoneOf(b, 5, 20, true));
    try testing.expectEqual(Zone{ .side = .up }, zoneOf(b, 60, 2, true));
    try testing.expectEqual(Zone.middle, zoneOf(b, 10, 100, false));
    try testing.expectEqual(Rect{ .x = 200, .y = 0, .w = 200, .h = 200 }, zoneRect(b, .{ .side = .right }));
    try testing.expectEqual(Rect{ .x = 0, .y = 100, .w = 400, .h = 100 }, zoneRect(b, .{ .side = .down }));
    try testing.expectEqual(b, zoneRect(b, .middle));
}

test "groups (#609): cellsOf lays rows in columns: [A] [B over C]; the top row's strips over the area, the last row to its end" {
    const below = [_]bool{ false, false, true };
    var out: [max]Cell = undefined;
    const cs = cellsOf(&below, .{ .x = 0, .y = 30, .w = 401, .h = 370 }, 30, 0, 1, &out);
    try testing.expectEqual(3, cs.len);
    // Columns: 200 wide, a line apart.
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 30 }, cs[0].strip);
    try testing.expectEqual(Rect{ .x = 0, .y = 30, .w = 200, .h = 370 }, cs[0].body);
    try testing.expect(cs[0].top and cs[0].last);
    try testing.expectEqual(@as(f32, 201), cs[1].strip.x);
    try testing.expect(cs[1].top and !cs[1].last);
    try testing.expect(!cs[2].top and cs[2].last);
    // Rows: (400 - 1) / 2 each from the strips' top.
    try testing.expectEqual(@as(f32, 30), cs[1].body.y);
    try testing.expectEqual(cs[1].body.y + cs[1].body.h + 1, cs[2].strip.y);
    try testing.expectEqual(cs[2].strip.y + 30, cs[2].body.y);
    try testing.expectEqual(@as(f32, 400), cs[2].body.y + cs[2].body.h);
    // Rows too short for a strip: nothing negative.
    const tiny = cellsOf(&below, .{ .x = 0, .y = 30, .w = 400, .h = 10 }, 30, 0, 1, &out);
    for (tiny) |c| try testing.expect(c.body.h >= 0 and c.strip.h >= 0);
    // The dock below: rows share what's above it, the last row's body to
    // the area's end all the same (the text leaves the dock's room).
    const docked = cellsOf(&below, .{ .x = 0, .y = 30, .w = 401, .h = 370 }, 30, 100, 1, &out);
    try testing.expectEqual(@as(f32, 400), docked[2].body.y + docked[2].body.h);
    try testing.expect(docked[1].body.y + docked[1].body.h < 400 - 100);
}

test "groups (#609): placeOf puts a new group beside one: left and right whole columns, up and down in its column" {
    // [0] [1 over 2]
    const b = [_]bool{ false, false, true };
    try testing.expectEqual(Place{ .at = 1, .below = false, .next_below = null }, placeOf(&b, 1, .left));
    try testing.expectEqual(Place{ .at = 0, .below = false, .next_below = null }, placeOf(&b, 0, .left));
    try testing.expectEqual(Place{ .at = 3, .below = false, .next_below = null }, placeOf(&b, 1, .right));
    try testing.expectEqual(Place{ .at = 3, .below = false, .next_below = null }, placeOf(&b, 2, .right));
    try testing.expectEqual(Place{ .at = 1, .below = false, .next_below = null }, placeOf(&b, 0, .right));
    try testing.expectEqual(Place{ .at = 2, .below = true, .next_below = null }, placeOf(&b, 1, .down));
    // Up: in its place, taking its `below`; it then below.
    try testing.expectEqual(Place{ .at = 2, .below = true, .next_below = true }, placeOf(&b, 2, .up));
    try testing.expectEqual(Place{ .at = 1, .below = false, .next_below = true }, placeOf(&b, 1, .up));
}
