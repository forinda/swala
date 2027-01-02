// SPDX-License-Identifier: MIT

//! The diff view (#24): the file shown against HEAD, in the text's place,
//! inline (old lines over new, as `git diff`) or side by side (old on the
//! left, new on the right), as VS Code's and JetBrains' diff editors.
//! Each side is syntax colored: the new from the document's highlights,
//! the old from a parse of HEAD's text of its own (on a worker thread,
//! as a document's; the lexer without one). Within a changed line, the
//! words that changed are marked (`git/diff.zig`'s `words`); runs of
//! unchanged lines longer than twice the context fold into one row, opened
//! by a click or Enter.
//!
//! The rows are a virtualized list (zui's `beginList`): only those in view
//! are built, so a file of any length costs the same a frame. Each row is
//! a list item named for screen readers ("Line 3 added: …", "Line 2
//! removed: …", "12 unchanged lines, folded"). Enter on a line goes to it
//! in the text; Escape closes the view.
//!
//! Opened by `open_diff` (the palette), a click on a change bar in the
//! gutter (at that change) and a file chosen in Source Control.
//!
//! Compare (#429, `openCompare`): a merge conflict's two sides instead,
//! its current side on the left and its incoming one on the right, Split.
// ponytail: against HEAD only (#23's text): the index waits for writing
// it (#202), other revisions for a revision picker. Long lines aren't scrolled
// sideways: they're cut at the view's edge.

const std = @import("std");
const zui = @import("zui");
const diff = @import("../git/diff.zig");
const Buffer = @import("../Buffer.zig");
const highlight = @import("../syntax/highlight.zig");
const Background = @import("../syntax/Background.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Rect = zui.DrawList.Rect;

/// Unified, Split, Guided (#418: Split's rows with a strip between the
/// sides, a band joining each change's old lines to its new).
pub const Mode = enum { @"inline", side_by_side, guided };

/// Guided's strip between the two sides.
const strip_w = 128;

/// Unchanged lines kept around a change, as `git diff`'s default.
pub const context = 3;

/// A row: a line of the old text (`a`), of the new (`b`), both (an
/// unchanged line, or a changed pair side by side), or a fold.
pub const Line = struct {
    a: ?u32 = null,
    b: ?u32 = null,
    /// A fold of this many unchanged lines, from `a` and `b`.
    fold: u32 = 0,
    /// In a change.
    changed: bool = false,
    /// Inline: the line on the other side whose words this one's are
    /// compared with (a removed line with the added one in its place).
    pair: ?u32 = null,
    /// A change's header (#416), its card's first row: the change's
    /// number from 1 (0: not a header).
    head: u32 = 0,
};

/// The rows of `hunks` (old text `a_count` lines, new `b_count`), unchanged
/// runs folded unless `opened` holds their first new line; with `heads`,
/// a header row before each change and its leading context (#416).
pub fn layout(arena: std.mem.Allocator, hunks: []const diff.Hunk, a_count: u32, b_count: u32, mode: Mode, opened: *const std.AutoHashMapUnmanaged(u32, void), heads: bool) error{OutOfMemory}![]Line {
    var out: std.ArrayList(Line) = .empty;
    var a: u32 = 0;
    var b: u32 = 0;
    for (0..hunks.len + 1) |k| {
        const last = k == hunks.len;
        const h: diff.Hunk = if (last) .{ .a = a_count, .a_len = 0, .b = b_count, .b_len = 0 } else hunks[k];
        // The unchanged run before this change: context kept each side
        // (none before the first line or after the last).
        const run = h.b -| b;
        const lead: u32 = if (k == 0) 0 else @min(run, context);
        const trail: u32 = if (last) 0 else @min(run - lead, context);
        const folded = run > lead + trail + 1 and !opened.contains(b + lead);
        var i: u32 = 0;
        while (i < run) : (i += 1) {
            if (heads and !last and trail > 0 and i == run - trail) try out.append(arena, .{ .head = @intCast(k + 1) });
            if (folded and i == lead) {
                const n = run - lead - trail;
                try out.append(arena, .{ .a = a + i, .b = b + i, .fold = n });
                i += n - 1;
                continue;
            }
            try out.append(arena, .{ .a = a + i, .b = b + i });
        }
        if (heads and !last and trail == 0) try out.append(arena, .{ .head = @intCast(k + 1) });
        if (last) break;
        switch (mode) {
            .@"inline" => {
                const pairs = @min(h.a_len, h.b_len);
                for (0..h.a_len) |j| try out.append(arena, .{ .a = h.a + @as(u32, @intCast(j)), .changed = true, .pair = if (j < pairs) h.b + @as(u32, @intCast(j)) else null });
                for (0..h.b_len) |j| try out.append(arena, .{ .b = h.b + @as(u32, @intCast(j)), .changed = true, .pair = if (j < pairs) h.a + @as(u32, @intCast(j)) else null });
            },
            .side_by_side, .guided => for (0..@max(h.a_len, h.b_len)) |j| try out.append(arena, .{
                .a = if (j < h.a_len) h.a + @as(u32, @intCast(j)) else null,
                .b = if (j < h.b_len) h.b + @as(u32, @intCast(j)) else null,
                .changed = true,
            }),
        }
        a = h.a + h.a_len;
        b = h.b + h.b_len;
    }
    return out.items;
}

pub const DiffView = struct {
    shown: bool = false,
    /// The opening (`Files.Open.serial`) it shows the changes of (#489):
    /// another file shown closes it; 0 until the first build after `open`.
    of: u64 = 0,
    /// Show the text at the selected row's line next build (#489: Open
    /// File, `open_file_from_diff`).
    open_file: bool = false,
    /// The last press on a row, for a double click (#489).
    last_press: ?struct { row: usize, ms: u32 } = null,
    /// `list_id` is a list built last frame (F6 goes there, #489 review).
    listed: bool = false,
    mode: Mode = .@"inline",
    selected: usize = 0,
    /// Take the layout from config.json's `diff.layout` (when opened).
    from_config: bool = false,
    /// The layout switch moved: the app writes it as `diff.layout` (#418).
    layout_changed: bool = false,
    /// The other end of a Shift range of rows (#417; `selected` when none).
    anchor: usize = 0,
    /// Folds opened, by their first new line.
    opened: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Give the rows the keys next frame.
    focus_list: bool = false,
    /// Scroll to the change at this new line, then forget it.
    reveal: ?u32 = null,
    list_id: zui.Id = .none,
    /// The change the selected row is in (#156: `revert_change`).
    selected_hunk: ?u32 = null,
    /// HEAD's text as a buffer of its own, for its colors.
    old: ?*Old = null,
    /// How much of the file is staged (#415), and the text it was read
    /// for (`Buffer.changes`); null: read it again.
    staged: ?@import("stage.zig").Staged = null,
    staged_at: u64 = 0,
    /// The document it was read for.
    staged_doc: ?*const anyopaque = null,
    /// A merge conflict's sides shown instead of HEAD's (#429), while
    /// `comparing`.
    compare: ?*Compare = null,
    comparing: bool = false,
    /// How far the rows' text is scrolled sideways, in pixels (#701):
    /// the list's own, read back each frame.
    scroll_x: f64 = 0,
    /// The list's sideways scroll put back to the start at the next
    /// frame: a diff opened afresh.
    reset_x: bool = false,

    /// What Compare shows: two texts, their lines, the diff between.
    pub const Compare = struct {
        arena: std.heap.ArenaAllocator,
        a: []const u8,
        b: []const u8,
        a_starts: []const u32,
        b_starts: []const u32,
        hunks: []const diff.Hunk,
        info: CompareInfo,
    };

    const Old = struct {
        /// `Marks.generation` of the base it was made from.
        generation: u32,
        buffer: Buffer,
        highlights: ?highlight.Highlights = null,
        background: ?*Background = null,
        /// Where each of its lines starts, and the end.
        starts: []u32,
        /// Columns of its widest line: how far the rows scroll sideways,
        /// at the tab width `widest_tab` (#698 review: measured again when
        /// it changes).
        widest: usize = 0,
        widest_tab: usize = 0,
    };

    pub fn deinit(d: *DiffView, gpa: std.mem.Allocator) void {
        d.opened.deinit(gpa);
        d.dropOld(gpa);
        d.dropCompare(gpa);
    }

    fn dropCompare(d: *DiffView, gpa: std.mem.Allocator) void {
        const c = d.compare orelse return;
        c.arena.deinit();
        gpa.destroy(c);
        d.compare = null;
        d.comparing = false;
    }

    /// Shows conflict `info.k`'s current side `a` against its incoming
    /// side `b` (copied), Split, the keys on its rows.
    pub fn openCompare(d: *DiffView, gpa: std.mem.Allocator, a: []const u8, b: []const u8, info: CompareInfo) error{OutOfMemory}!void {
        d.dropCompare(gpa);
        // Not the last diff's file (#489 review).
        d.of = 0;
        d.open_file = false;
        d.last_press = null;
        const c = try gpa.create(Compare);
        errdefer gpa.destroy(c);
        c.arena = .init(gpa);
        errdefer c.arena.deinit();
        const ar = c.arena.allocator();
        c.a = try ar.dupe(u8, a);
        c.b = try ar.dupe(u8, b);
        c.a_starts = try startsOf(ar, c.a);
        c.b_starts = try startsOf(ar, c.b);
        c.hunks = try diff.lines(ar, c.a, c.b, .{});
        c.info = info;
        c.info.current = try ar.dupe(u8, info.current);
        c.info.incoming = try ar.dupe(u8, info.incoming);
        if (info.title) |t| c.info.title = try ar.dupe(u8, t);
        d.compare = c;
        d.comparing = true;
        d.shown = true;
        d.focus_list = true;
        d.selected = 0;
        d.anchor = 0;
    }

    fn dropOld(d: *DiffView, gpa: std.mem.Allocator) void {
        const o = d.old orelse return;
        if (o.background) |bg| bg.stop();
        if (o.highlights) |*h| h.deinit();
        o.buffer.deinit();
        gpa.free(o.starts);
        gpa.destroy(o);
        d.old = null;
    }

    /// Shows the view, the keys on its rows; at the change on new line
    /// `line` when given.
    pub fn open(d: *DiffView, line: ?u32) void {
        d.comparing = false;
        d.of = 0;
        d.open_file = false;
        d.last_press = null;
        d.from_config = true;
        d.shown = true;
        d.focus_list = true;
        d.reveal = line;
        d.reset_x = true;
    }
};

/// Which conflict Compare shows (#429), and its sides' titles.
pub const CompareInfo = struct {
    /// The conflict, from 0, of `n`.
    k: u32,
    n: u32,
    /// Its `<<<<<<<` line: where Enter goes.
    line: u32,
    current: []const u8,
    incoming: []const u8,
    /// The file's opening (`View.openingSerial`) it's of: another shown
    /// drops it.
    serial: u64 = 0,
    /// Its heading when not a conflict's ("a.txt: yours and on disk").
    title: ?[]const u8 = null,
};

/// Where each line of `text` starts, and its end.
fn startsOf(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u32 {
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(a, 0);
    for (text, 0..) |ch, i| if (ch == '\n') try starts.append(a, @intCast(i + 1));
    if (starts.items[starts.items.len - 1] != text.len) try starts.append(a, @intCast(text.len));
    return starts.items;
}

/// Line `i` of `text` (`starts` its line starts), its break left off.
fn lineIn(text: []const u8, starts: []const u32, i: u32) []const u8 {
    if (i + 1 >= starts.len) return "";
    return std.mem.trimEnd(u8, text[starts[i]..starts[i + 1]], "\r\n");
}

/// Compare (#429): conflict `c`'s current side left, incoming right,
/// Split; unchanged runs folded. Enter goes to the conflict in the text.
// ponytail: no syntax colors here, and folds stay folded (both sides
// are a conflict's few lines).
fn buildCompare(v: *View, f: *zui.Ui.Frame, metrics: view_mod.Metrics, rect: Rect, c: *const DiffView.Compare) !?u32 {
    const d = &v.diff_view;
    const col = f.theme.colors;
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(8 * f.scale);
    const title = c.info.title orelse try std.fmt.allocPrint(f.arena, "Conflict {d} of {d}: current and incoming", .{ c.info.k + 1, c.info.n });
    try f.beginNode(.{ .role = .group, .label = title, .bounds = rect });
    defer f.endNode();
    if (try zui.widgets.iconButton(f, @src(), .{ .x = rect.x + rect.w - ch, .y = rect.y, .w = ch, .h = ch }, zui.icons.lucide.x, "Close Compare", .{})) {
        d.shown = false;
        return null;
    }
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - ch - 2 * pad), .h = ch }, title, .{ .weight = .bold });
    const half_w = @round(rect.w / 2);
    const small = f.theme.text_sizes.caption;
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y + ch, .w = @max(0, half_w - 2 * pad), .h = ch }, c.info.current, .{ .size = small, .color = col.text_muted });
    try zui.widgets.label(f, .{ .x = rect.x + half_w + pad, .y = rect.y + ch, .w = @max(0, rect.w - half_w - 2 * pad), .h = ch }, c.info.incoming, .{ .size = small, .color = col.text_muted });
    const body: Rect = .{ .x = rect.x, .y = rect.y + 2 * ch, .w = rect.w, .h = @max(0, rect.h - 2 * ch) };
    const a_count: u32 = @intCast(c.a_starts.len - 1);
    const b_count: u32 = @intCast(c.b_starts.len - 1);
    if (c.hunks.len == 0) {
        try zui.widgets.label(f, .{ .x = body.x + pad, .y = body.y, .w = @max(0, body.w - 2 * pad), .h = ch }, "The two sides are the same.", .{ .color = col.text_muted });
    }
    var none: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const rows = try layout(f.arena, c.hunks, a_count, b_count, .side_by_side, &none, false);
    var sel = @min(d.selected, rows.len -| 1);
    var l = try zui.widgets.beginList(f, @src(), body, rows.len, &sel, .{ .label = "Current and incoming", .row_h = metrics.line_h / f.scale, .anchor = &d.anchor });
    d.list_id = l.id;
    if (d.focus_list) {
        f.focus(l.id);
        d.focus_list = false;
    }
    const digit = metrics.digit;
    const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{@max(a_count, b_count)}));
    const num_w = @round((digits + 1) * digit);
    const sign_w = @round(2 * digit);
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    while (try l.next()) |r| {
        const row = rows[r.index];
        const node = &f.semantics.nodes.items[r.node];
        const area = r.inner();
        const baseline = area.y + @round((area.h - (metrics.m.ascent + metrics.m.descent)) / 2) + metrics.m.ascent;
        if (row.fold > 0) {
            node.label = try std.fmt.allocPrint(f.arena, "{d} lines the same on both sides, folded", .{row.fold});
            try zui.widgets.label(f, .{ .x = area.x + num_w + sign_w, .y = area.y, .w = @max(0, area.w - num_w - sign_w), .h = area.h }, try std.fmt.allocPrint(f.arena, "⋯ {d} lines the same", .{row.fold}), .{ .color = col.text_muted });
            continue;
        }
        const half = @round(area.w / 2);
        const halves = [2]Rect{ .{ .x = area.x, .y = area.y, .w = half, .h = area.h }, .{ .x = area.x + half, .y = area.y, .w = area.w - half, .h = area.h } };
        const lines_ = [2]?u32{ row.a, row.b };
        var spoken: std.ArrayList(u8) = .empty;
        for (halves, lines_, 0..) |hf, n_opt, si| {
            const n = n_opt orelse {
                if (row.changed) try f.draw(.{ .rect = .{ .bounds = hf, .color = col.surface } });
                continue;
            };
            const current = si == 0;
            const line = if (current) lineIn(c.a, c.a_starts, n) else lineIn(c.b, c.b_starts, n);
            if (row.changed) try f.draw(.{ .rect = .{ .bounds = hf, .color = if (current) dc.current_line else dc.incoming_line } });
            var x = hf.x;
            try number(f, metrics, x, baseline, num_w, n + 1, col.text_muted);
            x += num_w + sign_w;
            try f.draw(.{ .push_clip = hf });
            try v.drawLine(f, line, 0, x, baseline, metrics.size, digit, x, hf.x + hf.w, &.{});
            try f.draw(.pop_clip);
            if (spoken.items.len > 0) try spoken.appendSlice(f.arena, "; ");
            try spoken.print(f.arena, "{s} line {d}{s}: {s}", .{ if (current) "Current" else "Incoming", n + 1, if (row.changed) " differs" else "", line });
        }
        node.label = spoken.items;
    }
    d.listed = true;
    const res = try l.end();
    d.selected = sel;
    if (res.activated != null) {
        d.shown = false;
        return c.info.line;
    }
    return null;
}

/// HEAD's text as a buffer, parsed like a document's when the file has a
/// language (else no colors).
/// `o.widest` for `base` at the tab width now.
fn measure(o: *DiffView.Old, base: []const u8) void {
    o.widest_tab = lines_mod.tabWidth();
    o.widest = 0;
    var it = std.mem.splitScalar(u8, base, '\n');
    while (it.next()) |l| o.widest = @max(o.widest, lines_mod.columns(std.mem.trimEnd(u8, l, "\r")));
}

const lines_mod = @import("../lines.zig");

fn oldOf(v: *View, base: []const u8) !*DiffView.Old {
    const d = &v.diff_view;
    if (d.old) |o| if (o.generation == v.git_marks.generation) {
        if (o.widest_tab != lines_mod.tabWidth()) measure(o, base);
        return o;
    };
    const gpa = v.editor.gpa;
    d.dropOld(gpa);
    var starts: std.ArrayList(u32) = .empty;
    errdefer starts.deinit(gpa);
    try starts.append(gpa, 0);
    for (base, 0..) |c, i| if (c == '\n') try starts.append(gpa, @intCast(i + 1));
    if (starts.items[starts.items.len - 1] != base.len) try starts.append(gpa, @intCast(base.len));
    const o = try gpa.create(DiffView.Old);
    errdefer gpa.destroy(o);
    o.* = .{ .generation = v.git_marks.generation, .buffer = try .init(gpa, 0, base), .starts = try starts.toOwnedSlice(gpa) };
    measure(o, base);
    d.old = o;
    if (v.syntax) |sy| {
        o.highlights = .init(gpa, sy.highlights.set, sy.highlights.language);
        const parsing = if (v.files) |fs| fs.parsing else null;
        // As `Files.parse`: not a grammar that crashed swala, and named so
        // a crash now is put down to it.
        const l = sy.highlights.language;
        if (parsing) |shared| if (!sy.highlights.set.isCrashed(l)) {
            var opts = shared;
            opts.name = l.names[0];
            if (v.project.background) |bg| if (sy.highlights.set.grammar(l)) |g| {
                o.background = Background.startOptions(gpa, bg.io, g, &o.buffer, .{ .ctx = bg.wake.ctx, .call = bg.wake.call }, opts) catch null;
            };
        };
        if (o.background == null) o.highlights.?.useLexer();
    }
    return o;
}

/// Colors of `buffer`'s bytes `at..at+len` from `hl`, as the text's.
fn colorsFrom(v: *View, f: *zui.Ui.Frame, hl: *highlight.Highlights, buffer: *const Buffer, at: usize, len: usize) ![]const zui.text.run.Colored {
    const spans = try hl.line(f.arena, buffer, at, at + len);
    var out: std.ArrayList(zui.text.run.Colored) = .empty;
    for (spans) |span| {
        const own = (hl.set.theme.style(span.style) orelse continue).color;
        const c = if (f.theme.level == .aaa) try v.contrasted(f.theme, hl.set.theme, span.style, own) else own;
        try out.append(f.arena, .{ .start = @intCast(span.start - at), .end = @intCast(span.end - at), .color = c });
    }
    return out.items;
}

/// The view in `rect`. Returns the new line to go to in the text, once
/// the view is left by Enter on a row.
pub fn build(v: *View, f: *zui.Ui.Frame, metrics: view_mod.Metrics, rect: Rect) !?u32 {
    const d = &v.diff_view;
    if (d.from_config) {
        d.from_config = false;
        d.mode = switch (v.options.diff_layout) {
            .unified => .@"inline",
            .split => .side_by_side,
            .guided => .guided,
        };
    }
    d.selected_hunk = null; // set again once the rows are laid out
    // The diff is of the file it was opened for (#489): another shown
    // (the Explorer, a tab) gets its text.
    const serial = v.openingSerial();
    if (d.of == 0) d.of = serial else if (d.of != serial) {
        d.shown = false;
        return null;
    }
    if (d.compare) |cmp| if (cmp.info.serial != v.openingSerial()) d.dropCompare(v.editor.gpa);
    if (d.comparing) if (d.compare) |cmp| return buildCompare(v, f, metrics, rect, cmp);
    const c = f.theme.colors;
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(8 * f.scale);
    const name = if (v.document) |doc| std.fs.path.basename(doc.path) else "Untitled";
    const marks = &v.git_marks;
    try f.beginNode(.{ .role = .group, .label = "Changes", .bounds = rect });
    defer f.endNode();
    // The header (#415): the file, its counts, how much is staged; the
    // layout; Roll back file, Stage file; close. A footer under the rows.
    if (try header(v, f, rect, name)) return null;
    // Open File asked for (#489): taken here, so it doesn't linger.
    const want_file = d.open_file;
    d.open_file = false;
    // The file's text, not its Markdown preview or notebook view.
    if (want_file) v.showAsText();
    const foot_h = ch;
    const body: Rect = .{ .x = rect.x, .y = rect.y + ch, .w = rect.w, .h = @max(0, rect.h - ch - foot_h) };
    try footer(v, f, .{ .x = rect.x, .y = body.y + body.h, .w = rect.w, .h = @min(foot_h, @max(0, rect.h - ch)) });
    if (want_file and (!marks.base_read or marks.base == null or !marks.current(v.editor.buffer.changes) or marks.hunks.len == 0)) {
        d.shown = false;
        return null;
    }
    if (!marks.base_read) {
        try zui.widgets.label(f, .{ .x = body.x + pad, .y = body.y, .w = @max(0, body.w - 2 * pad), .h = ch }, "Reading HEAD…", .{ .color = c.text_muted });
        return null;
    }
    const base = marks.base orelse {
        try zui.widgets.label(f, .{ .x = body.x + pad, .y = body.y, .w = @max(0, body.w - 2 * pad), .h = ch }, try std.fmt.allocPrint(f.arena, "{s}: nothing to compare.", .{@TypeOf(marks.*).why(marks.kind)}), .{ .color = c.text_muted });
        return null;
    };
    const old = try oldOf(v, base);
    if (old.highlights) |*h| if (old.background) |bg| h.follow(bg, &old.buffer);
    // Hunks for the text as it is: an edit's are a frame or two away.
    if (!marks.current(v.editor.buffer.changes)) {
        try zui.widgets.label(f, .{ .x = body.x + pad, .y = body.y, .w = @max(0, body.w - 2 * pad), .h = ch }, "Comparing…", .{ .color = c.text_muted });
        return null;
    }
    if (marks.hunks.len == 0) {
        try zui.widgets.label(f, .{ .x = body.x + pad, .y = body.y, .w = @max(0, body.w - 2 * pad), .h = ch }, "No changes since HEAD.", .{ .color = c.text_muted });
        return null;
    }
    const a_count: u32 = @intCast(old.starts.len - 1);
    // Lines as the diff counts them: none after a last newline.
    const b_len = v.editor.buffer.len();
    const ends_nl = b_len > 0 and v.editor.buffer.text.byteAt(b_len - 1) == '\n';
    const b_count: u32 = @intCast(v.lines.count() - @intFromBool(ends_nl));
    const rows = try layout(f.arena, marks.hunks, a_count, b_count, d.mode, &d.opened, d.mode != .guided);
    // Guided: the columns' titles over the rows.
    var list_rect = body;
    if (d.mode == .guided) {
        const tw = @round((body.w - strip_w * f.scale) / 2);
        const small = f.theme.text_sizes.caption;
        const titles = [_]struct { x: f32, w: f32, text: []const u8, center: bool }{
            .{ .x = body.x, .w = tw, .text = "HEAD · the last commit", .center = false },
            .{ .x = body.x + tw, .w = strip_w * f.scale, .text = "» roll back · + stage", .center = true },
            .{ .x = body.x + tw + strip_w * f.scale, .w = body.w - tw - strip_w * f.scale, .text = "Working tree · your file", .center = false },
        };
        // The strip's title only where it fits in the strip.
        for (titles) |t| {
            const w = if (t.center) zui.text.width(f.faces, t.text, small * f.scale) else t.w - pad;
            if (t.center and w > t.w) continue;
            try zui.widgets.label(f, .{ .x = if (t.center) t.x + t.w / 2 - w / 2 else t.x + pad, .y = body.y, .w = w, .h = ch }, t.text, .{ .size = small, .color = c.text_muted, .@"align" = if (t.center) .center else .start });
        }
        list_rect = .{ .x = body.x, .y = body.y + ch, .w = body.w, .h = @max(0, body.h - ch) };
    }
    // A change to show (a gutter click): its first row selected, and
    // scrolled to below.
    var scroll_to: ?usize = null;
    if (d.reveal) |line| {
        d.reveal = null;
        for (rows, 0..) |r, i| if (r.changed and (r.b orelse r.a orelse 0) >= line) {
            d.selected = i;
            d.anchor = i; // no range from where the last one was
            scroll_to = i;
            break;
        };
    }
    var sel = @min(d.selected, rows.len -| 1);
    // Each change's first row: which it is, and how to revert it.
    var keys_buf: [64]u8 = undefined;
    const revert_keys = v.keymap.shortcut(&keys_buf, "revert_change");
    // Lines picked by a Shift range in one change (#417): its card acts on them.
    const lines = try picked(f.arena, rows, marks.hunks, d.anchor, sel);
    const digit = metrics.digit;
    const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{@max(a_count, b_count)}));
    const num_w = @round((digits + 1) * digit);
    const sign_w = @round(2 * digit);
    // Rows as wide as the widest line needs (#701): the text scrolls
    // sideways under numbers and signs that stay. The room a line has is
    // the narrowest side's, less a scrollbar's width.
    const text_room = switch (d.mode) {
        .@"inline" => list_rect.w - 2 * num_w - sign_w,
        .side_by_side, .guided => @round((list_rect.w - (if (d.mode == .guided) strip_w * f.scale else 0)) / 2) - num_w - sign_w,
    } - 16 * f.scale;
    const text_need = @as(f32, @floatFromInt(@max(v.widest, old.widest) + 1)) * digit;
    const extra = @max(0, text_need - text_room);
    var l = try zui.widgets.beginList(f, @src(), list_rect, rows.len, &sel, .{ .label = "Changes since HEAD", .row_h = metrics.line_h / f.scale, .anchor = &d.anchor, .content_w = (list_rect.w + extra) / f.scale });
    // Left and Right scroll sideways, four columns a press: the list uses
    // them only in trees.
    {
        if (d.reset_x) {
            d.reset_x = false;
            l.scroll.x = 0;
        }
        for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and n < f.targets.len and f.targets[n] == l.id and !e.key.mods.ctrl and !e.key.mods.alt and !e.key.mods.super) {
            const step: f64 = 4 * digit;
            switch (e.key.sym) {
                .right => l.scroll.x += step,
                .left => l.scroll.x -= step,
                else => {},
            }
        };
        l.scroll.x = std.math.clamp(l.scroll.x, 0, @as(f64, extra));
    }
    const sx: f32 = @floatCast(l.scroll.x);
    d.list_id = l.id;
    if (d.focus_list) {
        f.focus(l.id);
        d.focus_list = false;
    }
    if (scroll_to) |i| {
        // Seen from the next frame: the rows in view are fixed by now.
        l.scroll.y = @max(0, @as(f64, @floatFromInt(i)) * metrics.line_h - body.h / 3);
        f.redrawIn(0);
    }
    // Green and red, or the theme's own (#414).
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    const added_bg = dc.added_line;
    const removed_bg = dc.removed_line;
    const added_word = dc.added_word;
    const removed_word = dc.removed_word;
    // A card's button pressed: done once the list ends.
    var pending: ?struct { hunk: u32, act: HeadAct } = null;
    // Guided's bands, drawn over the rows once they're all down (#418):
    // each change crossing the rows drawn, from its first row wherever
    // that is (#470: above the list when scrolled past), `seen` from a
    // row drawn of it.
    var bands: std.ArrayList(struct { strip: Rect, hunk: u32, seen: usize }) = .empty;
    while (try l.next()) |r| {
        const row = rows[r.index];
        const node = &f.semantics.nodes.items[r.node];
        // The row as the list shows it, not as it scrolls: only the text
        // moves sideways (below).
        var area = r.inner();
        area.x += sx;
        area.w = @max(0, area.w - sx);
        const baseline = area.y + @round((area.h - (metrics.m.ascent + metrics.m.descent)) / 2) + metrics.m.ascent;
        if (row.head > 0) {
            const k = row.head - 1;
            if (k < marks.hunks.len) if (try hunkHead(v, f, area, node, marks.hunks[k], k, marks.hunks.len, metrics, baseline, if (lines.hunk == k) lines.count() else 0)) |act| {
                pending = .{ .hunk = k, .act = act };
            };
            continue;
        }
        if (row.fold > 0) {
            node.label = try std.fmt.allocPrint(f.arena, "{d} unchanged lines, folded", .{row.fold});
            try zui.widgets.label(f, .{ .x = area.x + num_w * 2 + sign_w, .y = area.y, .w = @max(0, area.w - num_w * 2 - sign_w), .h = area.h }, try std.fmt.allocPrint(f.arena, "⋯ {d} unchanged lines", .{row.fold}), .{ .color = c.text_muted });
            continue;
        }
        const Side = struct { line: u32, old: bool };
        var sides: [2]?Side = .{ null, null };
        var halves: [2]Rect = undefined;
        switch (d.mode) {
            .@"inline" => {
                sides[0] = if (row.b) |n| .{ .line = n, .old = false } else .{ .line = row.a.?, .old = true };
                halves[0] = area;
            },
            .side_by_side, .guided => {
                const gap: f32 = if (d.mode == .guided) strip_w * f.scale else 0;
                const half = @round((area.w - gap) / 2);
                halves = .{ .{ .x = area.x, .y = area.y, .w = half, .h = area.h }, .{ .x = area.x + half + gap, .y = area.y, .w = area.w - half - gap, .h = area.h } };
                // A change's band, from the first of its rows drawn.
                if (d.mode == .guided and row.changed) if (hunkOf(marks.hunks, row)) |k| if (bands.items.len == 0 or bands.items[bands.items.len - 1].hunk != k) {
                    try bands.append(f.arena, .{ .strip = .{ .x = area.x + half, .y = area.y, .w = gap, .h = area.h }, .hunk = k, .seen = r.index });
                };
                if (row.a) |n| sides[0] = .{ .line = n, .old = true };
                if (row.b) |n| sides[1] = .{ .line = n, .old = false };
            },
        }
        var spoken: std.ArrayList(u8) = .empty;
        for (sides, halves, 0..) |side_opt, half, si| {
            if (d.mode == .@"inline" and si == 1) break;
            const side = side_opt orelse {
                // Guided leaves the shorter side as it is: no padding rows.
                if (row.changed and d.mode != .guided) try f.draw(.{ .rect = .{ .bounds = half, .color = c.surface } });
                continue;
            };
            const text = if (side.old) oldLine(base, old, side.line) else try lineOf(v, f.arena, side.line);
            const line = std.mem.trimEnd(u8, text, "\r\n");
            if (row.changed) try f.draw(.{ .rect = .{ .bounds = half, .color = if (side.old) removed_bg else added_bg } });
            // Numbers: inline both columns (old, new), side by side its own.
            var x = half.x;
            const muted = c.text_muted;
            if (d.mode == .@"inline") {
                if (row.a) |n| try number(f, metrics, x, baseline, num_w, n + 1, muted);
                x += num_w;
                if (row.b) |n| try number(f, metrics, x, baseline, num_w, n + 1, muted);
                x += num_w;
            } else {
                try number(f, metrics, x, baseline, num_w, side.line + 1, muted);
                x += num_w;
            }
            if (row.changed) try zui.text.run.draw(&f.list, f.arena, try f.textRun(v.faces, if (side.old) "-" else "+", metrics.size, .ltr), x + digit / 2, baseline, c.text);
            x += sign_w;
            // The text from here, scrolled; cut at the sign's edge.
            const text_left = x;
            x -= sx;
            // The words that changed, under the text.
            const other: ?u32 = if (!row.changed) null else switch (d.mode) {
                .@"inline" => row.pair,
                .side_by_side, .guided => if (side.old) row.b else row.a,
            };
            if (other) |o| {
                const other_text = std.mem.trimEnd(u8, if (side.old) try lineOf(v, f.arena, o) else oldLine(base, old, o), "\r\n");
                var w = if (side.old) try diff.words(f.arena, line, other_text) else try diff.words(f.arena, other_text, line);
                for (if (side.old) w.a else w.b) |span| {
                    const word_x = x + @as(f32, @floatFromInt(@import("../lines.zig").columns(line[0..span.start]))) * digit;
                    const sw = @as(f32, @floatFromInt(@import("../lines.zig").columns(line[span.start..][0..span.len]))) * digit;
                    const left = @max(word_x, text_left);
                    const right = @min(word_x + sw, half.x + half.w);
                    if (right > left) try f.draw(.{ .rect = .{ .bounds = .{ .x = left, .y = half.y, .w = right - left, .h = half.h }, .color = if (side.old) removed_word else added_word } });
                }
                _ = &w;
            }
            const colored = if (side.old)
                (if (old.highlights) |*h| if (side.line < old.starts.len) try colorsFrom(v, f, h, &old.buffer, old.starts[side.line], line.len) else &.{} else &.{})
            else
                try v.colorsOf(f, v.lines.start(side.line), line.len);
            // A text too big to measure whole (`View.widest`) counts the
            // lines shown here too (#698 review): the range grows.
            if (!side.old) {
                const cols = lines_mod.columns(line);
                if (cols > v.widest) {
                    v.widest = cols;
                    f.redrawIn(0);
                }
            }
            const clip: Rect = .{ .x = text_left, .y = half.y, .w = @max(0, half.x + half.w - text_left), .h = half.h };
            try f.draw(.{ .push_clip = clip });
            try v.drawLine(f, line, 0, x, baseline, metrics.size, digit, text_left, half.x + half.w, colored);
            try f.draw(.pop_clip);
            if (spoken.items.len > 0) try spoken.appendSlice(f.arena, "; ");
            const what = if (!row.changed) "" else if (side.old) " removed" else " added";
            try spoken.print(f.arena, "Line {d}{s}: {s}", .{ side.line + 1, what, line });
        }
        node.label = spoken.items;
        if (row.changed and (r.index == 0 or !rows[r.index - 1].changed or hunkOf(marks.hunks, rows[r.index - 1]) != hunkOf(marks.hunks, row))) if (hunkOf(marks.hunks, row)) |k| {
            node.description = if (revert_keys) |keys|
                try std.fmt.allocPrint(f.arena, "Change {d} of {d}, {s} reverts it", .{ k + 1, marks.hunks.len, keys })
            else
                try std.fmt.allocPrint(f.arena, "Change {d} of {d}", .{ k + 1, marks.hunks.len });
        };
    }
    d.listed = true;
    d.scroll_x = l.scroll.x;
    const res = try l.end();
    if (bands.items.len > 0) {
        try f.draw(.{ .push_clip = list_rect });
        defer f.draw(.pop_clip) catch {};
        for (bands.items) |b| {
            // Back to the change's first row: rows are one height.
            var first = b.seen;
            while (first > 0 and rows[first - 1].changed and hunkOf(marks.hunks, rows[first - 1]) == b.hunk) first -= 1;
            var strip = b.strip;
            strip.y -= @as(f32, @floatFromInt(b.seen - first)) * b.strip.h;
            if (try band(v, f, strip, marks.hunks[b.hunk], b.hunk, b.strip.h, list_rect.y)) |act| pending = .{ .hunk = b.hunk, .act = act };
        }
    }
    d.selected = sel;
    d.selected_hunk = if (sel < rows.len and rows[sel].head > 0) rows[sel].head - 1 else if (sel < rows.len and rows[sel].changed) hunkOf(marks.hunks, rows[sel]) else null;
    if (pending) |p| {
        // The change acted on as if selected: what the keys do.
        d.selected_hunk = p.hunk;
        switch (p.act) {
            .roll_back => try @import("input.zig").revertChange(v),
            .stage => try @import("stage.zig").stageChange(v),
            .roll_back_lines => try @import("input.zig").revertLines(v, marks.hunks[p.hunk], lines.head, lines.work),
            .stage_lines => try @import("stage.zig").stageLines(v, lines.head, lines.work),
        }
        d.anchor = d.selected;
        f.redrawIn(0);
        return null;
    }
    // Open File (#489): the selected row's line; a change's header row
    // its first line.
    if (want_file) {
        d.shown = false;
        if (sel >= rows.len) return null;
        if (rows[sel].head > 0) return @min(marks.hunks[rows[sel].head - 1].b, b_count -| 1);
        return newLineOf(rows[sel], marks, b_count);
    }
    // A double click on a line (#489): two presses on one row within the
    // desktop's double-click time, by the events' own clock (#441).
    var twice = false;
    if (res.pressed) |k| {
        var ms: u32 = 0;
        for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.button == .left) {
            ms = e.pointer_button.time;
        };
        twice = if (d.last_press) |lp| lp.row == k and ms -% lp.ms <= (f.system.double_click_ms orelse 400) else false;
        d.last_press = if (twice) null else .{ .row = k, .ms = ms };
    }
    // A fold clicked or Enter on it opens it; Enter on a line goes there.
    const k = res.activated orelse res.pressed orelse return null;
    if (k >= rows.len) return null;
    const row = rows[k];
    if (row.head > 0) return null;
    if (row.fold > 0) {
        try d.opened.put(v.editor.gpa, row.b.?, {});
        // The fold's rows take its place: a second press is on them.
        d.last_press = null;
        f.redrawIn(0);
        return null;
    }
    if (res.activated == null and !twice) return null;
    d.shown = false;
    return newLineOf(row, marks, b_count);
}

/// The new line a row stands for: its own, or for a removed line the new
/// line where it was.
fn newLineOf(row: Line, marks: anytype, b_count: u32) u32 {
    return row.b orelse blk: {
        // A removed line: the new line where it was.
        for (marks.hunks) |h| if (row.a.? >= h.a and row.a.? < h.a + h.a_len) break :blk @min(h.b, b_count -| 1);
        break :blk 0;
    };
}

/// Guided's band for change `h` (#418) in the strip `strip` from the
/// change's first row: a filled curve from its old lines' height on the
/// left (`a_len` rows) to its new lines' on the right (`b_len`), a line
/// where one side has none; » (roll back) and + (stage) at its top, or
/// at `top` (the list's) while its top is scrolled above it (#470).
fn band(v: *View, f: *zui.Ui.Frame, strip: Rect, h: diff.Hunk, k: u32, row_h: f32, top: f32) !?HeadAct {
    const c = f.theme.colors;
    const y = strip.y;
    const lh = @as(f32, @floatFromInt(h.a_len)) * row_h;
    const rh = @as(f32, @floatFromInt(h.b_len)) * row_h;
    const x0 = strip.x;
    const x1 = strip.x + strip.w;
    const mid = (x0 + x1) / 2;
    var b: zui.path.Builder = .init(f.arena);
    try b.moveTo(.{ .x = x0, .y = y });
    try b.lineTo(.{ .x = x1, .y = y });
    try b.lineTo(.{ .x = x1, .y = y + rh });
    try b.cubicTo(.{ .x = mid, .y = y + rh }, .{ .x = mid, .y = y + lh }, .{ .x = x0, .y = y + lh });
    try b.close();
    try f.draw(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = c.accent.fade(0.16) } } });
    try f.draw(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = c.accent }, .stroke = .{ .width = @max(1, @round(f.scale)) } } });
    // » and + on the band's top, flat.
    const bw = @round(22 * f.scale);
    const bh = @min(row_h, @round(20 * f.scale));
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    var act: ?HeadAct = null;
    const Btn = struct { text: []const u8, x: f32, color: zui.Color, act: HeadAct };
    const pad = @round(4 * f.scale);
    for ([_]Btn{
        .{ .text = "\u{00bb}", .x = x0 + pad, .color = dc.removed, .act = .roll_back },
        .{ .text = "+", .x = x1 - pad - bw, .color = c.accent, .act = .stage },
    }, 0..) |btn, i| {
        const r: Rect = .{ .x = btn.x, .y = @max(y, @min(top, y + @max(lh, rh) - bh)), .w = bw, .h = bh };
        try f.draw(.{ .rect = .{ .bounds = r, .color = c.background, .radius = .all(@round(4 * f.scale)) } });
        if (try zui.widgets.button(f, @src(), r, btn.text, .{ .key = @as(u64, k) * 2 + i, .variant = .flat, .style = .{ .colors = .{ .text = flatInk(f.theme, btn.color) } } })) act = btn.act;
        const nodes = f.semantics.nodes.items;
        if (nodes.len > 0 and nodes[nodes.len - 1].role == .button) nodes[nodes.len - 1].label = switch (i) {
            0 => try std.fmt.allocPrint(f.arena, "Roll back change {d}: put the committed lines back", .{k + 1}),
            else => try std.fmt.allocPrint(f.arena, "Stage change {d}", .{k + 1}),
        };
    }
    return act;
}

const HeadAct = enum { roll_back, stage, roll_back_lines, stage_lines };

/// The changed lines a Shift range of rows picks (#417): only in the
/// change of the row the selection is on, HEAD's removed lines and the
/// text's added ones. None for a single row: the card acts on the whole
/// change.
const Picked = struct {
    hunk: ?u32 = null,
    head: []const u32 = &.{},
    work: []const u32 = &.{},
    fn count(p: Picked) usize {
        return p.head.len + p.work.len;
    }
};

fn picked(arena: std.mem.Allocator, rows: []const Line, hunks: []const diff.Hunk, anchor: usize, sel: usize) !Picked {
    if (anchor == sel or sel >= rows.len) return .{};
    const k = (if (rows[sel].head > 0) rows[sel].head - 1 else if (rows[sel].changed) hunkOf(hunks, rows[sel]) else null) orelse return .{};
    var head: std.ArrayList(u32) = .empty;
    var work: std.ArrayList(u32) = .empty;
    for (rows[@min(anchor, sel)..@min(@max(anchor, sel) + 1, rows.len)]) |r| {
        if (!r.changed or hunkOf(hunks, r) != k) continue;
        if (r.a) |n| if (n >= hunks[k].a and n < hunks[k].a + hunks[k].a_len) try head.append(arena, n);
        if (r.b) |n| if (n >= hunks[k].b and n < hunks[k].b + hunks[k].b_len) try work.append(arena, n);
    }
    if (head.items.len + work.items.len == 0) return .{};
    return .{ .hunk = k, .head = head.items, .work = work.items };
}

/// A change's header (#416), its card's first row: git's `@@ -a,n +b,m @@`
/// muted on a quiet band, Roll back and Stage as flat text buttons at its
/// right. What was pressed, if anything.
fn hunkHead(v: *View, f: *zui.Ui.Frame, area: Rect, node: anytype, h: diff.Hunk, k: u32, n: usize, metrics: view_mod.Metrics, baseline: f32, lines: usize) !?HeadAct {
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = area, .color = c.surface } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = area.x, .y = area.y, .w = area.w, .h = @max(1, @round(s)) }, .color = c.border } });
    // Git's ranges: a count of 1 left out, an empty side at the line before.
    var buf: [96]u8 = undefined;
    const range = try std.fmt.bufPrint(&buf, "@@ -{f} +{f} @@", .{ Range{ .at = h.a, .len = h.a_len }, Range{ .at = h.b, .len = h.b_len } });
    node.label = try std.fmt.allocPrint(f.arena, "Change {d} of {d}: {s}", .{ k + 1, n, range });
    const range_run = try f.textRun(v.faces, range, metrics.size, .ltr);
    try zui.text.run.draw(&f.list, f.arena, range_run, area.x + metrics.digit, baseline, c.text_muted);
    if (lines > 0) {
        const say = try std.fmt.allocPrint(f.arena, "{d} line{s} selected", .{ lines, if (lines == 1) "" else "s" });
        const x = area.x + metrics.digit * 3 + range_run.width;
        try zui.widgets.label(f, .{ .x = x, .y = area.y, .w = @max(0, area.w / 2 - (x - area.x)), .h = area.h }, say, .{ .size = f.theme.text_sizes.caption, .color = c.text });
    }
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    const pad = @round(f.theme.spacing.lg * s);
    const body = f.theme.text_sizes.caption * s;
    var right = area.x + area.w - pad;
    var act: ?HeadAct = null;
    const Btn = struct { text: []const u8, label: []const u8, color: zui.Color, act: HeadAct };
    const btns: [2]Btn = if (lines > 0) .{
        .{ .text = "Stage lines", .label = "Stage lines", .color = c.accent, .act = .stage_lines },
        .{ .text = "Roll back lines", .label = "Roll back lines", .color = dc.removed, .act = .roll_back_lines },
    } else .{
        .{ .text = "Stage", .label = "Stage change", .color = c.accent, .act = .stage },
        .{ .text = "Roll back", .label = "Roll back change", .color = dc.removed, .act = .roll_back },
    };
    // Outlined in their color (an edge 3:1 on the header, text 4.5:1): a
    // flat text button doesn't read as one until hovered.
    const inset = @round(3 * s);
    const between = @round(f.theme.spacing.sm * s);
    for (btns, 0..) |b, i| {
        const w = @ceil(zui.text.width(f.faces, b.text, body)) + 2 * pad;
        right -= w;
        const r: Rect = .{ .x = right, .y = area.y + inset, .w = w, .h = @max(0, area.h - 2 * inset) };
        right -= between;
        const key = @as(u64, k) * 2 + i;
        const edge = @import("../theme.zig").raised(b.color, c.surface, if (f.theme.level == .aaa) 4.5 else 3);
        if (try zui.widgets.button(f, @src(), r, b.text, .{ .key = key, .variant = .outline, .style = .{ .text_size = f.theme.text_sizes.caption, .colors = .{ .text = flatInk(f.theme, b.color), .border = edge } } })) act = b.act;
        // Its name says which change (its text alone, "Stage", doesn't).
        const nodes = f.semantics.nodes.items;
        if (nodes.len > 0 and nodes[nodes.len - 1].role == .button) nodes[nodes.len - 1].label = if (lines > 0) b.label else try std.fmt.allocPrint(f.arena, "{s} {d}", .{ b.label, k + 1 });
    }
    return act;
}

/// One side of a `@@` range, as git writes it.
const Range = struct {
    at: u32,
    len: u32,
    pub fn format(r: Range, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.len == 0) return w.print("{d},0", .{r.at});
        try w.print("{d}", .{r.at + 1});
        if (r.len != 1) try w.print(",{d}", .{r.len});
    }
};

/// The change a changed row is in.
pub fn hunkOf(hunks: []const diff.Hunk, row: Line) ?u32 {
    for (hunks, 0..) |h, k| {
        if (row.b) |n| if (n >= h.b and n < h.b + h.b_len) return @intCast(k);
        if (row.a) |n| if (n >= h.a and n < h.a + h.a_len) return @intCast(k);
    }
    return null;
}

fn number(f: *zui.Ui.Frame, metrics: view_mod.Metrics, x: f32, baseline: f32, w: f32, n: u32, color: zui.Color) !void {
    const text = try std.fmt.allocPrint(f.arena, "{d}", .{n});
    const run = try f.textRun(f.faces, text, metrics.size, .ltr);
    try zui.text.run.draw(&f.list, f.arena, run, x + w - run.width - metrics.digit, baseline, color);
}

/// HEAD's line `i` (empty past its end).
/// HEAD's line `i` drawn as the diff view draws it, syntax colored, at
/// `x` on `baseline`, cut to `left`..`right` (#419: the change block in
/// the text); its text without the line break.
pub fn drawOldLine(v: *View, f: *zui.Ui.Frame, metrics: view_mod.Metrics, base: []const u8, i: u32, x: f32, baseline: f32, left: f32, right: f32) ![]const u8 {
    const old = try oldOf(v, base);
    if (old.highlights) |*h| if (old.background) |bg| h.follow(bg, &old.buffer);
    const line = std.mem.trimEnd(u8, oldLine(base, old, i), "\r\n");
    const colored = if (old.highlights) |*h| if (i < old.starts.len) try colorsFrom(v, f, h, &old.buffer, old.starts[i], line.len) else &.{} else &.{};
    try f.draw(.{ .push_clip = .{ .x = left, .y = baseline - metrics.line_h, .w = @max(0, right - left), .h = 2 * metrics.line_h } });
    try v.drawLine(f, line, 0, x, baseline, metrics.size, metrics.digit, left, right, colored);
    try f.draw(.pop_clip);
    return line;
}

fn oldLine(base: []const u8, old: *const DiffView.Old, i: u32) []const u8 {
    if (i + 1 >= old.starts.len) return "";
    return base[@min(old.starts[i], base.len)..@min(old.starts[i + 1], base.len)];
}

/// New line `i`'s bytes, its newline left off (empty past its end).
fn lineOf(v: *View, arena: std.mem.Allocator, i: u32) ![]const u8 {
    const b = &v.editor.buffer;
    if (i >= v.lines.count()) return "";
    const s = v.lines.start(i);
    const e = if (i + 1 < v.lines.count()) v.lines.start(i + 1) else b.len();
    return b.text.dupe(arena, s, e);
}

test "layout (#24): unchanged runs fold past the context, a change's lines inline and side by side" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var opened: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer opened.deinit(std.testing.allocator);
    // 20 lines; line 10 changed into two.
    const hunks = [_]diff.Hunk{.{ .a = 10, .a_len = 1, .b = 10, .b_len = 2 }};
    const in = try layout(arena, &hunks, 20, 21, .@"inline", &opened, false);
    // A fold of lines 0..6, 3 lines of context, -10, +10, +11, 3 lines,
    // a fold of the last 6.
    try std.testing.expectEqual(11, in.len);
    try std.testing.expectEqual(7, in[0].fold);
    try std.testing.expectEqual(7, in[1].a.?);
    try std.testing.expectEqualDeep(Line{ .a = 10, .changed = true, .pair = 10 }, in[4]);
    try std.testing.expectEqualDeep(Line{ .b = 10, .changed = true, .pair = 10 }, in[5]);
    try std.testing.expectEqualDeep(Line{ .b = 11, .changed = true }, in[6]);
    try std.testing.expectEqualDeep(Line{ .a = 11, .b = 12 }, in[7]);
    try std.testing.expectEqual(6, in[10].fold);
    const side = try layout(arena, &hunks, 20, 21, .side_by_side, &opened, false);
    try std.testing.expectEqual(10, side.len);
    try std.testing.expectEqualDeep(Line{ .a = 10, .b = 10, .changed = true }, side[4]);
    try std.testing.expectEqualDeep(Line{ .b = 11, .changed = true }, side[5]);
    // The first fold opened: its lines all shown.
    try opened.put(std.testing.allocator, 0, {});
    const open = try layout(arena, &hunks, 20, 21, .@"inline", &opened, false);
    try std.testing.expectEqual(17, open.len);
    try std.testing.expectEqualDeep(Line{ .a = 0, .b = 0 }, open[0]);
    // A run one longer than the context each side isn't folded: a fold
    // of one line hides nothing.
    const near = [_]diff.Hunk{ .{ .a = 0, .a_len = 1, .b = 0, .b_len = 1 }, .{ .a = 8, .a_len = 1, .b = 8, .b_len = 1 } };
    const n = try layout(arena, &near, 9, 9, .@"inline", &opened, false);
    for (n) |r| try std.testing.expectEqual(0, r.fold);
}

/// The header across `rect`'s top (#415), as the design's source control
/// boards: the status letter, the file's folder (muted) and name, its
/// +added −removed, how much is staged; the layout; Roll back file and
/// Stage (or Unstage) file; close. True when closed. A narrow view drops
/// the folder, then the counts, then the chip.
fn header(v: *View, f: *zui.Ui.Frame, rect: Rect, name: []const u8) !bool {
    const d = &v.diff_view;
    const c = f.theme.colors;
    const s = f.scale;
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(8 * s);
    const gap = @round(12 * s);
    const body = f.theme.text_sizes.body * s;
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    const stage = @import("stage.zig");
    // How much is staged: read again when the text moved or a stage ran.
    const shown_doc: ?*const anyopaque = if (v.document) |doc| doc else null;
    if (d.staged == null or d.staged_at != v.editor.buffer.changes or d.staged_doc != shown_doc) {
        d.staged = stage.stagedOf(v);
        d.staged_at = v.editor.buffer.changes;
        d.staged_doc = shown_doc;
    }
    const staged = d.staged.?;
    var added: u32 = 0;
    var removed: u32 = 0;
    for (v.git_marks.hunks) |h| {
        added += h.b_len;
        removed += h.a_len;
    }
    // Right to left: close, Stage file, Roll back file, the layout.
    var right = rect.x + rect.w;
    right -= ch;
    if (try zui.widgets.iconButton(f, @src(), .{ .x = right, .y = rect.y, .w = ch, .h = ch }, zui.icons.lucide.x, "Close Changes", .{})) {
        d.shown = false;
        return true;
    }
    // Open File (#489): the text at the selected row's line.
    right -= pad + ch;
    var keys_buf: [64]u8 = undefined;
    const open_tip = if (v.keymap.shortcut(&keys_buf, "open_file_from_diff")) |keys| try std.fmt.allocPrint(f.arena, "Open File ({s})", .{keys}) else "Open File";
    const open_rect: Rect = .{ .x = right, .y = rect.y, .w = ch, .h = ch };
    if (try zui.widgets.iconButton(f, @src(), open_rect, zui.icons.lucide.file_text, "Open File", .{})) d.open_file = true;
    try zui.widgets.tooltip(f, @src(), open_rect, open_tip, .{});
    const btn = struct {
        fn w(fr: *zui.Ui.Frame, text: []const u8) f32 {
            return @ceil(zui.text.width(fr.faces, text, fr.theme.text_sizes.body * fr.scale)) + 2 * @round(fr.theme.spacing.lg * fr.scale);
        }
    };
    const stage_text = if (staged == .all) "Unstage file" else "Stage file";
    const sw = btn.w(f, stage_text);
    right -= pad + sw;
    if (try zui.widgets.button(f, @src(), .{ .x = right, .y = rect.y, .w = sw, .h = ch }, stage_text, .{ .variant = .flat, .style = .{ .colors = .{ .text = flatInk(f.theme, c.accent) } }, .disabled = staged == .unknown })) {
        if (staged == .all) try stage.unstageFile(v) else try stage.stageFile(v);
    }
    const rw = btn.w(f, "Roll back file");
    right -= pad + rw;
    if (try zui.widgets.button(f, @src(), .{ .x = right, .y = rect.y, .w = rw, .h = ch }, "Roll back file", .{ .variant = .flat, .style = .{ .colors = .{ .text = flatInk(f.theme, dc.removed) } }, .disabled = v.git_marks.hunks.len == 0 })) {
        try @import("input.zig").revertFile(v);
    }
    const seg_w = @min(@round(240 * s), @max(0, right - rect.x - pad));
    right -= pad + seg_w;
    var mode: usize = @backingInt(d.mode);
    if (try zui.widgets.tabs(f, @src(), .{ .x = right, .y = rect.y, .w = seg_w, .h = ch }, &.{ "Unified", "Split", "Guided" }, &mode, .{ .label = "Layout" })) {
        d.mode = @fromBackingInt(@intCast(mode));
        d.layout_changed = true;
    }
    // Left to right in what's left: M, folder, name, counts, chip.
    var x = rect.x + pad;
    const end = right - gap;
    const line: Rect = .{ .x = x, .y = rect.y, .w = 0, .h = ch };
    // The file's status against HEAD (#486): new ones as Source
    // Control letters them.
    const letter: []const u8, const said: []const u8, const ink = switch (v.git_marks.kind) {
        .added => .{ "A", "Added", dc.added_text },
        .untracked => .{ "U", "Untracked", dc.added_text },
        else => .{ "M", "Modified", c.warningColor() },
    };
    const m_w = @ceil(zui.text.width(f.faces, letter, body));
    if (x + m_w > end) return false;
    try zui.widgets.labelDraw(f, .{ .x = x, .y = line.y, .w = m_w, .h = ch }, letter, .{ .color = ink, .weight = .bold });
    try f.describe(.{ .role = .label, .label = said, .bounds = .{ .x = x, .y = line.y, .w = m_w, .h = ch } });
    x += m_w + pad;
    const counts = try std.fmt.allocPrint(f.arena, "+{d} \u{2212}{d}", .{ added, removed });
    const counts_w = @ceil(zui.text.width(f.faces, counts, body));
    const chip_text = staged.words();
    const chip_w = if (chip_text.len == 0) 0 else @ceil(zui.text.width(f.faces, chip_text, f.theme.text_sizes.caption * s)) + 2 * @round(9 * s);
    const name_w = @min(@ceil(zui.text.width(f.faces, name, body)), @max(0, end - x));
    // The folder, when everything else fits beside it.
    const folder = folderOf(v);
    const folder_w = if (folder.len == 0) 0 else @ceil(zui.text.width(f.faces, folder, body));
    if (folder.len > 0 and x + folder_w + name_w + gap + counts_w + gap + chip_w <= end) {
        try zui.widgets.labelDraw(f, .{ .x = x, .y = line.y, .w = folder_w, .h = ch }, folder, .{ .color = c.text_muted });
        x += folder_w;
    }
    try zui.widgets.label(f, .{ .x = x, .y = line.y, .w = name_w, .h = ch }, name, .{ .weight = .bold });
    x += name_w + gap;
    if (x + counts_w <= end) {
        const plus = try std.fmt.allocPrint(f.arena, "+{d}", .{added});
        const plus_w = @ceil(zui.text.width(f.faces, plus, body));
        try zui.widgets.labelDraw(f, .{ .x = x, .y = line.y, .w = plus_w, .h = ch }, plus, .{ .color = dc.added_text });
        try zui.widgets.labelDraw(f, .{ .x = x + plus_w, .y = line.y, .w = counts_w - plus_w, .h = ch }, counts[plus.len..], .{ .color = dc.removed_text });
        try f.describe(.{ .role = .label, .label = try std.fmt.allocPrint(f.arena, "{d} added, {d} removed", .{ added, removed }), .bounds = .{ .x = x, .y = line.y, .w = counts_w, .h = ch } });
        x += counts_w + gap;
    }
    if (chip_w > 0 and x + chip_w <= end) {
        const h = @round(f.theme.text_sizes.caption * s * 1.6);
        const pill: Rect = .{ .x = x, .y = @round(line.y + (ch - h) / 2), .w = chip_w, .h = h };
        try f.draw(.{ .rect = .{ .bounds = pill, .color = c.surface, .radius = .all(h / 2) } });
        try zui.widgets.labelDraw(f, pill, chip_text, .{ .size = f.theme.text_sizes.caption, .@"align" = .center, .color = c.text_muted });
        try f.describe(.{ .role = .label, .label = chip_text, .bounds = pill });
    }
    return false;
}

/// A flat button's colored text, readable on what's under it: its hover
/// fill and a selected row's (4.5:1, 7:1 under high contrast).
pub fn flatInk(t: *const zui.Theme, color: zui.Color) zui.Color {
    const theme = @import("../theme.zig");
    const min: f32 = if (t.level == .aaa) 7 else 4.5;
    return theme.raised(theme.raised(color, t.colors.control_hover, min), t.colors.selection, min);
}

/// The shown file's folder from the project's root, with a trailing
/// `/` ("src/ui/"); empty at the root or outside it.
fn folderOf(v: *const View) []const u8 {
    const doc = v.document orelse return "";
    const root = std.mem.trimEnd(u8, v.project.root, "/");
    const name = std.fs.path.basename(doc.path);
    // "<root>/<folder>/<name>": the part between.
    if (root.len == 0 or !std.mem.startsWith(u8, doc.path, root) or doc.path.len <= root.len + 1 + name.len or doc.path[root.len] != '/') return "";
    return doc.path[root.len + 1 .. doc.path.len - name.len];
}

/// The footer (#415): how many changes, and what can be done with them.
fn footer(v: *View, f: *zui.Ui.Frame, rect: Rect) !void {
    if (rect.h <= 0) return;
    const c = f.theme.colors;
    const pad = @round(8 * f.scale);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(1, @round(f.scale)) }, .color = c.border } });
    const n = v.git_marks.hunks.len;
    const count = try std.fmt.allocPrint(f.arena, "{d} change{s}", .{ n, if (n == 1) "" else "s" });
    const small = f.theme.text_sizes.caption;
    const count_w = @ceil(zui.text.width(f.faces, count, small * f.scale));
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = count_w, .h = rect.h }, count, .{ .size = small, .color = c.text_muted });
    var kb: [2][64]u8 = undefined;
    const revert = v.keymap.shortcut(&kb[0], "revert_change");
    const stage = v.keymap.shortcut(&kb[1], "stage_change");
    const hint = if (v.diff_view.mode == .guided)
        "\u{00b7}  A band joins each change to the lines it replaces. \u{00bb} copies the committed lines over yours (roll back); + stages the change."
    else if (revert != null and stage != null)
        try std.fmt.allocPrint(f.arena, "\u{00b7}  Each change's card rolls it back or stages it; the change selected: {s} rolls it back, {s} stages it.", .{ revert.?, stage.? })
    else
        "\u{00b7}  Each change's card rolls it back or stages it.";
    const x = rect.x + pad + count_w + pad;
    try zui.widgets.label(f, .{ .x = x, .y = rect.y, .w = @max(0, rect.x + rect.w - pad - x), .h = rect.h }, hint, .{ .size = small, .color = c.text_muted });
}

test "layout (#416): with heads, each change's header before its leading context, after a fold" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var opened: std.AutoHashMapUnmanaged(u32, void) = .empty;
    // A change at the first line (no leading context), another at line 10.
    const hunks = [_]diff.Hunk{ .{ .a = 0, .a_len = 1, .b = 0, .b_len = 1 }, .{ .a = 10, .a_len = 1, .b = 10, .b_len = 1 } };
    const rows = try layout(arena, &hunks, 20, 20, .@"inline", &opened, true);
    try std.testing.expectEqualDeep(Line{ .head = 1 }, rows[0]);
    try std.testing.expect(rows[1].changed);
    // -0 +0, 3 lines of context, a fold of 3, then the second header and
    // its 3 lines of context.
    try std.testing.expectEqual(3, rows[6].fold);
    try std.testing.expectEqualDeep(Line{ .head = 2 }, rows[7]);
    try std.testing.expectEqualDeep(Line{ .a = 7, .b = 7 }, rows[8]);
    var heads: usize = 0;
    for (rows) |r| heads += @intFromBool(r.head > 0);
    try std.testing.expectEqual(2, heads);
    // Without heads, none.
    for (try layout(arena, &hunks, 20, 20, .@"inline", &opened, false)) |r| try std.testing.expectEqual(0, r.head);
}

test "Range (#416): git's way of writing a side" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("16", try std.fmt.bufPrint(&buf, "{f}", .{Range{ .at = 15, .len = 1 }}));
    try std.testing.expectEqualStrings("3,2", try std.fmt.bufPrint(&buf, "{f}", .{Range{ .at = 2, .len = 2 }}));
    try std.testing.expectEqualStrings("5,0", try std.fmt.bufPrint(&buf, "{f}", .{Range{ .at = 5, .len = 0 }}));
}
