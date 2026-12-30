// SPDX-License-Identifier: MIT

//! The text as drawn and pointed at (#124, out of view.zig): a press
//! placed on a line (columns, tab stops, right-to-left lines through
//! zui's hit testing), the goal column the carets keep, carets and
//! preedit drawn, a line's colors from the syntax and its find matches,
//! the gutter's markers, and keeping the caret in view.

const code_lens = @import("code_lens.zig");
const change_block = @import("change_block.zig");
const conflict_blocks = @import("conflict_blocks.zig");
const conflicts = @import("../conflicts.zig");
const std = @import("std");
const zui = @import("zui");
const Editor = @import("../Editor.zig");
const find = @import("../find.zig");
const lines = @import("../lines.zig");
const view_mod = @import("../view.zig");
const draw = @import("draw.zig");
const hover = @import("hover.zig");
const bp_view = @import("breakpoints.zig");
const Buffer = Editor.Buffer;
const Laid = draw.Laid;
const Part = draw.Part;
const View = view_mod.View;
const clipTo = draw.clipTo;
const columnsOf = draw.columnsOf;
const decorationSpans = draw.decorationSpans;
const drawUnderline = draw.drawUnderline;
const firstEndingAfter = draw.firstEndingAfter;
const highlightColor = draw.highlightColor;
const hoverPopup = hover.hoverPopup;
const layOutIfRtl = draw.layOutIfRtl;
const matchColor = draw.matchColor;
const max_laid = @import("../view.zig").View.max_laid;
const max_rows = @import("../view.zig").View.max_rows;
const toneColor = draw.toneColor;
const toneWord = hover.toneWord;
const underlineAt = draw.underlineAt;
const xSpans = draw.xSpans;

pub fn trackMods(v: *View, k: zui.Event.Key) void {
    v.mods = k.mods;
    switch (k.sym) {
        .shift_left, .shift_right => v.mods.shift = k.pressed,
        .control_left, .control_right => v.mods.ctrl = k.pressed,
        .alt_left, .alt_right => v.mods.alt = k.pressed,
        else => {},
    }
}

/// A press on the text at `p`: places the caret (Shift: extends, Alt:
/// adds a cursor) and starts a drag; a double click selects the word, a
/// triple click the line (#441), a drag after them extending by those.
pub fn press(v: *View, f: *zui.Ui.Frame, p: zui.Event.Point, mods: zui.Mods, time: u32) !void {
    const place = try v.offsetAt(f, p);
    const at = place.at;
    const sel = try v.editor.selectionsOf(Buffer.local);
    const count: u8 = if (v.last_click) |c|
        (if (time -% c.ms <= (f.system.double_click_ms orelse 400) and @abs(c.x - p.x) <= 4 * f.scale and @abs(c.y - p.y) <= 4 * f.scale) c.count % 3 + 1 else 1)
    else
        1;
    v.last_click = .{ .ms = time, .x = p.x, .y = p.y, .count = count };
    v.drag_unit = .char;
    v.drag_anchor = null;
    if (count > 1 and !mods.alt) {
        const span = if (count == 2) @import("../selection.zig").wordAt(&v.editor.buffer, at) else lineSpan(v, at);
        const tail = if (mods.shift) v.editor.buffer.offset(sel.list.items[0].tail) else span[0];
        const head = if (mods.shift and at < tail) span[0] else span[1];
        try v.run(.{ .select = .{ .tail = tail, .head = head } });
        v.drag_unit = if (count == 2) .word else .line;
        v.drag_span = if (mods.shift) .{ @min(tail, head), @max(tail, head) } else span;
        v.drag_anchor = if (mods.shift) tail else null;
        v.drag_from = tail;
        return;
    }
    if (mods.alt) {
        try v.run(.{ .add_cursor_at = .{ .at = at } });
        v.keepEdge(place);
        v.drag_from = null;
    } else {
        const tail = if (mods.shift) v.editor.buffer.offset(sel.list.items[0].tail) else at;
        try v.run(.{ .select = .{ .tail = tail, .head = at } });
        v.keepEdge(place);
        v.drag_from = tail;
        // Ctrl+click (#402): the definition there, as F12.
        if (mods.ctrl and !mods.shift and v.servers != null) {
            v.drag_from = null;
            try v.goToDefinition();
        }
    }
}

/// The line at `at`, with its line break.
fn lineSpan(v: *View, at: usize) [2]usize {
    const b = &v.editor.buffer;
    const line = b.text.lineOf(at) orelse return .{ at, at };
    const next = if (line + 1 < v.lines.count()) v.lines.start(line + 1) else b.len();
    return .{ v.lines.start(line), next };
}

/// Shows the first caret, just put at `place`, on the edge `place`
/// says.
pub fn keepEdge(v: *View, place: zui.text.hit.Place) void {
    if (place.trailing) v.trailing = .{ .at = place.at, .ops = v.editor.buffer.log.items.len };
}

/// Where line `line` as drawn last frame starts now: its row moved
/// through edits made since (earlier this frame); text typed at a
/// row's start is on that row, after any line break in it.
pub fn shownLineStart(v: *View, line: usize) usize {
    if (line >= v.rows_first and line - v.rows_first < v.rows_len)
        return v.editor.buffer.followLineStart(v.rows[line - v.rows_first], v.rows_ops);
    return v.lines.start(line);
}

/// The place nearest pixel `p` (by last frame's geometry): a byte
/// offset, and on a line with right-to-left text the edge it shows on.
pub fn offsetAt(v: *View, f: *zui.Ui.Frame, p: zui.Event.Point) !zui.text.hit.Place {
    const g = v.geometry;
    if (!(g.line_h > 0) or !(g.column_w > 0)) return .{ .at = 0 };
    const line = g.lineAt(@as(f64, p.y) - g.line0_y, v.lines.count());
    const col: usize = @intFromFloat(std.math.clamp(@round((@as(f64, p.x) - g.text_x) / g.column_w), 0, 1 << 24));
    const start = v.shownLineStart(line);
    const wc = windowCols(v, col);
    if (try v.laidAround(f, start, wc[0], wc[1], v.textSize() * g.scale, g.column_w)) |laid| {
        const place = zui.text.hit.hit(&laid.run, laid.text, @floatCast(@as(f64, p.x) - g.text_x - laid.x0));
        return .{ .at = start + laid.at + place.at, .trailing = place.trailing };
    }
    // From the last boundary a column before: the click may be nearer
    // the next cluster's start.
    const m = v.walkTo(start, col -| 1, std.math.maxInt(usize), .point);
    // Cluster by cluster from there (not `Lines.text`, whose byte
    // budget can cut a cluster): before the one whose middle is past
    // `col`.
    const b = &v.editor.buffer;
    var c: lines.Clusters = .init(&b.text, start + m.at, b.len());
    var n = m.col;
    var at = start + m.at;
    while (c.next()) |cluster| {
        if (cluster[0] == '\n' or std.mem.eql(u8, cluster, "\r\n")) break;
        const next = lines.advance(n, cluster);
        if (2 * col <= n + next) break;
        n = next;
        at = c.pos;
    }
    return .{ .at = at };
}

/// The mark of the line starting at `start` usable to reach column
/// `col` or byte `at` (in from the start), or the line's start.
pub fn markFor(v: *View, start: usize, col: usize, at: usize) View.Mark {
    const ops = v.editor.buffer.log.items.len;
    if (ops != v.marks_ops) {
        v.marks_len = 0;
        v.marks_next = 0;
        v.marks_ops = ops;
    }
    var best: View.Mark = .{ .start = start, .col = 0, .at = 0 };
    for (v.marks[0..v.marks_len]) |m| {
        if (m.start == start and m.col <= col and m.at <= at and m.at > best.at) best = m;
    }
    return best;
}

pub fn remember(v: *View, m: View.Mark) void {
    if (m.at < View.mark_after) return;
    for (v.marks[0..v.marks_len]) |*k| if (k.start == m.start and k.kind == m.kind) {
        k.* = m;
        return;
    };
    if (v.marks_len < View.max_marks) {
        v.marks[v.marks_len] = m;
        v.marks_len += 1;
    } else {
        v.marks[v.marks_next] = m;
        v.marks_next = (v.marks_next + 1) % View.max_marks;
    }
}

/// The last cluster boundary on the line starting at `start` at or
/// before column `col`, or before byte `start + at`, whichever comes
/// first; walked from a mark near it, nothing copied.
// ponytail: the first walk to a place far into a gigabyte line reads
// up to it (seconds); later frames start from the mark it leaves.
// Columns in pixels are f32, exact to 16M; past that the view can't
// reach (#207).
pub fn walkTo(v: *View, start: usize, col: usize, at: usize, kind: View.Kind) View.Mark {
    const b = &v.editor.buffer;
    var m = v.markFor(start, col, at);
    m.kind = kind;
    var c: lines.Clusters = .init(&b.text, start + m.at, start +| at);
    while (true) {
        const before = c.pos;
        const g = c.next() orelse break;
        if (g[0] == '\n' or std.mem.eql(u8, g, "\r\n")) break;
        const n = lines.advance(m.col, g);
        if (n > col) break;
        v.walked += c.pos - before;
        m.col = n;
        m.at = c.pos - start;
    }
    v.remember(m);
    return m;
}

/// `columnOf(at)` for the first caret, cached.
pub fn caretColumn(v: *View, arena: std.mem.Allocator, at: usize) !usize {
    const ops = v.editor.buffer.log.items.len;
    if (v.caret_column) |c| if (c.at == at and c.ops == ops) return c.column;
    const column = try v.columnOf(arena, at);
    v.caret_column = .{ .at = at, .ops = ops, .column = column };
    return column;
}

/// The column offset `at` is at on its line (walked from a mark).
pub fn columnOf(v: *View, arena: std.mem.Allocator, at: usize) !usize {
    _ = arena;
    const start = v.editor.buffer.text.lineStartAt(at);
    return v.walkTo(start, std.math.maxInt(usize), at - start, .point).col;
}

/// Whether the carets show now: they blink at the desktop's pace
/// (`Frame.system`, else GTK's 1200 ms) for `view_mod.blink_timeout_ms` after
/// the last input or caret move, the window focused and nothing
/// selected; otherwise they hold still, shown. Asks a frame for the
/// next change. As zui's text fields blink theirs (text_input.zig's
/// `caretOn`, private in zui v0.5.0).
pub fn caretsOn(v: *View, f: *zui.Ui.Frame, sel: *const Editor.Selections, b: *const Buffer) bool {
    var hash: std.hash.Wyhash = .init(0);
    var selected = false;
    for (0..sel.list.items.len) |k| {
        const lo, const hi = sel.range(b, k);
        selected = selected or lo != hi;
        hash.update(std.mem.asBytes(&sel.caret(b, k)));
    }
    const carets = hash.final();
    var input = carets != v.blink_carets;
    for (f.events) |e| switch (e) {
        .key, .text, .pointer_button => input = true,
        else => {},
    };
    v.blink_carets = carets;
    if (input or v.blink_from == null) v.blink_from = f.time_ms;
    return blinkOn(f, v.blink_from.?, selected);
}

/// Whether a caret blinking since `from` (input or a move) shows now:
/// at the desktop's pace (`Frame.system`, else GTK's 1200 ms) for
/// `view_mod.blink_timeout_ms`, the window focused and nothing
/// `selected`; otherwise it holds still, shown. Asks a frame for the
/// next change. The text's carets and the terminal's cursor (#93).
pub fn blinkOn(f: *zui.Ui.Frame, from: i64, selected: bool) bool {
    const period: i64 = f.system.caret_blink_ms orelse 1200;
    const half = @divTrunc(period, 2);
    if (!(f.system.caret_blink orelse true) or !f.focused or selected or half <= 0) return true;
    const elapsed = @max(0, f.time_ms - from);
    if (elapsed >= view_mod.blink_timeout_ms) return true;
    const next: u32 = @intCast(@min(half - @mod(elapsed, half), view_mod.blink_timeout_ms - elapsed));
    f.redrawIn(next);
    return @mod(@divTrunc(elapsed, half), 2) == 0;
}

/// Scrolls so the first caret shows, with a column and the scrollbar's
/// room to spare; widens the content when the caret is past it.
pub fn reveal(v: *View, f: *zui.Ui.Frame, scroll: *zui.Scroll, bounds: *zui.Scroll.Bounds, pad: f32) !void {
    const b = &v.editor.buffer;
    const caret = (try v.editor.selectionsOf(Buffer.local)).caret(b, 0);
    const g = v.geometry;
    // The caret's x in columns: on a line with right-to-left text,
    // where it is drawn.
    var col = try v.columnOf(f.arena, caret);
    const start = b.text.lineStartAt(caret);
    const wc = windowCols(v, col);
    if (try v.laidAround(f, start, wc[0], wc[1], v.textSize() * g.scale, g.column_w)) |laid| {
        if (caret >= start + laid.at and caret <= start + laid.at + laid.text.len) {
            const x = laid.x0 + zui.text.hit.caretAt(&laid.run, laid.text, v.placeOf(caret, start + laid.at, laid.text.len));
            col = @intFromFloat(std.math.clamp(@floor(x / g.column_w), 0, 1 << 24));
        }
        v.widest = @max(v.widest, draw.columnsOf(laid.x0 + laid.run.width, g.column_w));
    }
    v.widest = @max(v.widest, col);
    bounds.content_w = @max(bounds.content_w, @as(f64, @floatFromInt(v.widest + 2)) * g.column_w + bounds.bar);
    const view = bounds.view;
    // ponytail: vertically only once lines are counted (the caret's
    // line number is needed).
    if (b.text.lineOf(caret)) |line| {
        const y = pad + g.below(line);
        if (y < scroll.y) scroll.y = y - pad;
        if (y + g.line_h > scroll.y + view.h - bounds.bar) scroll.y = y + g.line_h + pad + bounds.bar - view.h;
    }
    const x = @as(f64, @floatFromInt(col + 1)) * g.column_w;
    if (x < scroll.x + g.column_w) scroll.x = x - g.column_w;
    if (x + g.column_w > scroll.x + view.w - bounds.bar) scroll.x = x + g.column_w + bounds.bar - view.w;
    scroll.x = std.math.clamp(scroll.x, 0, @max(0, bounds.content_w - view.w));
    scroll.y = std.math.clamp(scroll.y, 0, @max(0, bounds.content_h - view.h));
}

/// The place of a caret at `at` on the line starting at `start`
/// (`len` bytes long): on the edge a click put it, if it is still
/// there.
pub fn placeOf(v: *const View, at: usize, start: usize, len: usize) zui.text.hit.Place {
    const t = v.trailing;
    const kept = t != null and t.?.at == at and t.?.ops == v.editor.buffer.log.items.len;
    return .{ .at = @min(at - start, len), .trailing = kept };
}

/// The columns to ask a window for around `col`: those drawn when it's
/// among them (the same window, so glyphs a fallback font draws wider
/// than a column are hit where drawn), else `col` alone.
fn windowCols(v: *const View, col: usize) [2]usize {
    return if (col >= v.shown_cols[0] and col <= v.shown_cols[1]) v.shown_cols else .{ col, col };
}

/// The line starting at `start` with right-to-left text laid out
/// (`Laid`), if it is a line (not a row the read budget cut): whole up
/// to `View.max_laid` bytes, else the part around columns `lo`..`hi`
/// between safe cuts (`draw.window`, #333); null without right-to-left
/// text there, or with no safe cut within `View.window_reach`.
pub fn laidAround(v: *View, f: *zui.Ui.Frame, start: usize, lo: usize, hi: usize, size: f32, column_w: f32) !?Laid {
    const t = &v.editor.buffer.text;
    if (start > 0 and t.byteAt(start - 1) != '\n') return null;
    // Its end, reading no further than a line can be laid out whole.
    const limit = start +| (View.max_laid + 2);
    const short_end: ?usize = if (t.nextLineStartBefore(start, limit)) |n| n - 1 else if (limit >= t.len()) t.len() else null;
    if (short_end) |end| {
        var text = try t.dupe(f.arena, start, end);
        // A '\r' before the '\n' ends the line with it (as `Lines.text`
        // reads it); a lone one ending the file is text.
        if (end < t.len() and text.len > 0 and text[text.len - 1] == '\r') text.len -= 1;
        if (text.len <= View.max_laid) return try draw.layOutIfRtl(f, v.faces, text, size, column_w);
    }
    // A long line: the window's columns, rounded so a small scroll keeps
    // its text, read from a mark `window_reach` before them.
    const q = View.window_quantum;
    const lq = ((lo -| View.window_margin) / q) * q;
    const rq = ((hi +| View.window_margin) +| (q - 1)) / q * q;
    const m = v.walkTo(start, lq -| View.window_reach, std.math.maxInt(usize), .window);
    const s = start + m.at;
    var text = try v.lines.text(f.arena, s, (rq +| View.window_reach) -| m.col);
    // Whether it reached the line's end: `Lines.text` leaves out the
    // '\r' of a "\r\n" (a read stopped between them keeps it).
    const after = s + text.len;
    const at_end = after >= t.len() or t.byteAt(after) == '\n' or
        (t.byteAt(after) == '\r' and after + 1 < t.len() and t.byteAt(after + 1) == '\n');
    if (at_end and after < t.len() and t.byteAt(after) == '\n' and text.len > 0 and text[text.len - 1] == '\r') text.len -= 1;
    // No right-to-left text read: nothing to lay out (before the cuts
    // are looked for, so long left-to-right lines pay only the read).
    if (!draw.hasRtl(text)) return null;
    const w = draw.window(text, m.col, m.at == 0, at_end, lq, rq) orelse return null;
    if (w.to - w.from > View.max_window) return null;
    const part = text[w.from..w.to];
    if (!draw.hasRtl(part)) return null;
    var laid = try draw.layOut(f, v.faces, part, w.col, size, column_w);
    laid.at = m.at + w.from;
    laid.x0 = @as(f32, @floatFromInt(w.col)) * column_w;
    laid.ends = at_end and w.to == text.len;
    return laid;
}

/// Draws `line`, which starts at column `col0` of a line whose
/// column 0 is at `x`. Lines with right-to-left text are drawn from
/// their `Laid` instead, short enough ones (`View.max_laid`).
/// The highlights of `len` bytes from offset `at`, as colors over
/// those bytes (0 at `at`); none without syntax.
pub fn colorsOf(v: *View, f: *zui.Ui.Frame, at: usize, len: usize) ![]const zui.text.run.Colored {
    const sy = v.syntax orelse return &.{};
    const spans = try sy.highlights.line(f.arena, &v.editor.buffer, at, at + len);
    var out: std.ArrayList(zui.text.run.Colored) = .empty;
    for (spans) |span| {
        const own = (sy.highlights.set.theme.style(span.style) orelse continue).color;
        // High contrast: raised to 7:1, as zui raises its own (#55).
        const c = if (f.theme.level == .aaa) try v.contrasted(f.theme, sy.highlights.set.theme, span.style, own) else own;
        try out.append(f.arena, .{ .start = @intCast(span.start - at), .end = @intCast(span.end - at), .color = c });
    }
    return out.items;
}

/// Syntax style `s` (`own` in `theme`) for the frame's high contrast
/// `ui`: the theme's text color is the frame's text color, any other
/// raised to 7:1 on its background. Kept per style until the
/// background changes.
pub fn contrasted(v: *View, ui: *const zui.Theme, theme: *const @import("../theme.zig").Theme, s: @import("../theme.zig").Style, own: zui.Color) !zui.Color {
    const gpa = v.editor.gpa;
    if (!std.meta.eql(v.contrast_bg, ui.colors.background) or v.contrast_theme != theme) {
        v.contrast_cache.clearRetainingCapacity();
        v.contrast_bg = ui.colors.background;
        v.contrast_theme = theme;
    }
    const e = try v.contrast_cache.getOrPut(gpa, s);
    if (!e.found_existing) e.value_ptr.* = if (std.meta.eql(own, theme.ui.colors.text)) ui.colors.text else @import("../theme.zig").raised(own, ui.colors.background, 7);
    return e.value_ptr.*;
}

/// `colored` (over `line`'s bytes) for the bytes `from..from+len` of
/// it, moved to start at 0.
pub fn colorsIn(arena: std.mem.Allocator, colored: []const zui.text.run.Colored, from: usize, len: usize) ![]const zui.text.run.Colored {
    if (colored.len == 0) return &.{};
    var out: std.ArrayList(zui.text.run.Colored) = .empty;
    for (colored) |c| {
        const s = @max(c.start, from);
        const e = @min(c.end, from + len);
        if (s < e) try out.append(arena, .{ .start = @intCast(s - from), .end = @intCast(e - from), .color = c.color });
    }
    return out.items;
}

pub fn drawLine(v: *const View, f: *zui.Ui.Frame, line: []const u8, col0: usize, x: f32, baseline: f32, size: f32, column_w: f32, left: f32, right: f32, colored: []const zui.text.run.Colored) !void {
    if (!(column_w > 0)) return; // a font without digit widths: nothing to place
    const most: f64 = @floatFromInt(col0 + line.len * lines.tabWidth() + 1);
    const first: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, left) - x) / column_w), 0, most));
    const last: usize = @intFromFloat(std.math.clamp(@ceil((@as(f64, right) - x) / column_w), 0, most));
    // Segments between tabs start at whole columns (tab stops), never
    // at pixels: a fractional `x` (touchpad scrolling) could otherwise
    // make a tab 0 wide. Only ASCII segments are cut to the visible
    // columns, where a column is exactly one glyph. Other segments
    // (combining marks, wide CJK, malformed bytes) are shaped whole,
    // since their glyphs and columns differ, and drawn only where
    // their glyphs reach into the view.
    var column: usize = col0;
    var rest = line;
    var seg_at: usize = 0; // where `rest` starts in `line`
    while (column <= last) {
        const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len;
        const seg = rest[0..tab];
        const width = if (draw.isAscii(seg)) seg.len else lines.columns(seg);
        if (draw.isAscii(seg)) {
            const from = @min(seg.len, first -| column);
            const to = @min(seg.len, (last + 1) -| column);
            if (from < to) {
                const pen = x + @as(f32, @floatFromInt(column + from)) * column_w;
                const colors = try colorsIn(f.arena, colored, seg_at + from, to - from);
                try zui.text.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, seg[from..to], size, .ltr), pen, baseline, f.theme.colors.text, colors, -std.math.inf(f32), std.math.inf(f32));
            }
        } else {
            const pen = x + @as(f32, @floatFromInt(column)) * column_w;
            const colors = try colorsIn(f.arena, colored, seg_at, seg.len);
            try zui.text.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, seg, size, .ltr), pen, baseline, f.theme.colors.text, colors, left, right);
        }
        if (tab == rest.len) break;
        column = ((column + width) / lines.tabWidth() + 1) * lines.tabWidth();
        rest = rest[tab + 1 ..];
        seg_at += tab + 1;
    }
}

/// Whether a caret is on the line `start..end` (its line break too).
fn caretOn(b: *const Buffer, sel: anytype, start: usize, end: usize) bool {
    for (0..sel.list.items.len) |k| {
        const c = sel.caret(b, k);
        if (c >= start and c <= end) return true;
    }
    return false;
}

/// The bytes of `line` (read from `at` of the line starting at `start`)
/// its language conceals (#220), within `line`; null for none. The
/// lexer reads the line from its start, so a part read further along is
/// read again from there.
fn concealedIn(v: *const View, f: *zui.Ui.Frame, start: usize, at: anytype, line: []const u8, visible_columns: usize) !?[2]usize {
    const rules = &v.syntax.?.highlights.language.lexer;
    const head = if (at.at == 0) line else try v.lines.text(f.arena, start, at.col + visible_columns);
    const hd = try @import("../syntax/lexer.zig").concealed(f.arena, rules, head) orelse return null;
    const from = @min(line.len, hd[0] -| at.at);
    const to = @min(line.len, hd[1] -| at.at);
    return if (from < to) .{ from, to } else null;
}

/// `line` (from column `col0`) drawn as `drawLine` draws it, but its
/// bytes `hide` as one bullet a column (#220), in the muted text color.
// ponytail: a column a bullet, so a tab in a value is several and a
// wide character two: carets, clicks and selections stay by column.
pub fn drawConcealed(v: *const View, f: *zui.Ui.Frame, line: []const u8, hide: [2]usize, col0: usize, x: f32, baseline: f32, size: f32, column_w: f32, left: f32, right: f32, colored: []const zui.text.run.Colored) !void {
    if (!(column_w > 0)) return;
    try v.drawLine(f, line[0..hide[0]], col0, x, baseline, size, column_w, left, right, colored);
    const c0 = lines.columnsFrom(col0, line[0..hide[0]]);
    const c1 = lines.columnsFrom(c0, line[hide[0]..hide[1]]);
    const most: f64 = @floatFromInt(c1);
    const first = @max(c0, @as(usize, @intFromFloat(std.math.clamp(@floor((@as(f64, left) - x) / column_w), 0, most))));
    const last = @min(c1, @as(usize, @intFromFloat(std.math.clamp(@ceil((@as(f64, right) - x) / column_w), 0, most))));
    if (first < last) {
        const bullets = try f.arena.alloc(u8, (last - first) * 3);
        for (0..last - first) |i| @memcpy(bullets[i * 3 ..][0..3], "\u{2022}");
        const pen = x + @as(f32, @floatFromInt(first)) * column_w;
        try zui.text.run.draw(&f.list, f.arena, try f.textRun(v.faces, bullets, size, .ltr), pen, baseline, f.theme.colors.text_muted);
    }
    try v.drawLine(f, line[hide[1]..], c1, x, baseline, size, column_w, left, right, try colorsIn(f.arena, colored, hide[1], line.len - hide[1]));
}

/// Draws the text an input method is composing at `caret`, over the
/// text after it, underlined, with its own caret.
// ponytail: drawn over the line, not pushing the rest of it aside.
pub fn drawPreedit(v: *const View, f: *zui.Ui.Frame, caret: zui.DrawList.Rect, baseline: f32, size: f32, caret_w: f32) !void {
    const text = v.preedit.slice();
    const r = try f.textRun(v.faces, text, size, .ltr);
    const w = @ceil(r.width);
    const thick = @max(1, @round(caret_w / 2));
    try f.draw(.{ .rect = .{ .bounds = .{ .x = caret.x, .y = caret.y, .w = w, .h = caret.h }, .color = f.theme.colors.background } });
    try zui.text.run.draw(&f.list, f.arena, r, caret.x, baseline, f.theme.colors.text);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = caret.x, .y = caret.y + caret.h - thick, .w = w, .h = thick }, .color = f.theme.colors.accent } });
    if (v.preedit.cursor) |c| {
        const x = caret.x + zui.text.hit.caretX(r, text, c);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = @round(x), .y = caret.y, .w = caret_w, .h = caret.h }, .color = f.theme.colors.caret } });
    }
}

/// Whether the line starting at `start` is in one of `blocks`.
fn inBlock(blocks: []const conflicts.Conflict, start: usize) bool {
    for (blocks) |c| {
        if (start < c.start) return false;
        if (start < c.end) return true;
    }
    return false;
}

/// The gutter's markers for the lines in `range`: one a line holding
/// an error, a warning or an info decoration, the worst (the first of
/// those on the line), and the range each selects when clicked.
/// None while lines are being counted (line numbers aren't shown).
pub fn markers(v: *View, arena: std.mem.Allocator, theme: zui.Theme, range: lines.Range, known: bool) error{OutOfMemory}!View.Markers {
    if (!known or range.end <= range.first) return .{};
    var list: std.ArrayList(zui.widgets.GutterMarker) = .empty;
    var ranges: std.ArrayList([2]usize) = .empty;
    var hunks: std.ArrayList(?u32) = .empty;
    var bps: std.ArrayList(?u32) = .empty;
    // Breakpoints (#324) first: a line's icon is its breakpoint's, a
    // problem there said in its label.
    const bp_first = list.items.len;
    if (bp_view.shownPath(v)) |path| for (v.breakpoints.of(path)) |*bp| {
        if (bp.line < range.first) continue;
        if (bp.line >= range.end) break;
        try list.append(arena, .{ .line = bp.line, .mark = .{ .icon = bp_view.icon(bp) }, .color = bp_view.color(theme, bp), .label = try bp_view.label(arena, bp, null) });
        try ranges.append(arena, .{ 0, 0 });
        try hunks.append(arena, null);
        try bps.append(arena, bp.line);
    };
    const bp_count = list.items.len - bp_first;
    // The paused line (#326): an arrow, in a breakpoint's place there
    // (its label naming both; a click still toggles it).
    if (@import("debugging.zig").pausedLine(v)) |pl| if (pl.line >= range.first and pl.line < range.end) {
        const label = try std.fmt.allocPrint(arena, "Paused on line {d}: {s}", .{ pl.line + 1, pl.reason });
        const color = theme.colors.warningColor();
        for (list.items[bp_first..]) |*m| {
            if (m.line != pl.line) continue;
            m.mark = .{ .icon = zui.icons.lucide.arrow_right };
            m.color = color;
            m.label = try std.fmt.allocPrint(arena, "{s}; {s}", .{ label, m.label });
            break;
        } else {
            const at_ = v.lines.start(pl.line);
            try list.append(arena, .{ .line = pl.line, .mark = .{ .icon = zui.icons.lucide.arrow_right }, .color = color, .label = label });
            try ranges.append(arena, .{ at_, at_ });
            try hunks.append(arena, null);
            try bps.append(arena, null);
        }
    };
    // Changes against HEAD (#23): a bar on each line; the first line's a
    // button saying what changed, the rest decoration.
    const count = v.lines.count();
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, &theme);
    // Merge conflicts (#429): a bar on each line of a block, its side's
    // color (the markers and base muted), in place of the change bars;
    // the first a button taking the caret there.
    const blocks = conflict_blocks.of(v);
    const tb = &v.editor.buffer.text;
    for (blocks, 0..) |c, k| {
        const first = tb.lineOf(c.start) orelse continue;
        const last = tb.lineOf(c.end - 1) orelse continue;
        if (last < range.first) continue;
        if (first >= range.end) break;
        for (@max(first, range.first)..@min(last + 1, range.end)) |i| {
            const p = conflicts.partOf(c, v.lines.start(i)) orelse continue;
            const color = switch (p) {
                .current => dc.current,
                .incoming => dc.incoming,
                else => theme.colors.text_muted,
            };
            const label = if (i != first) "" else try std.fmt.allocPrint(arena, "Conflict {d} of {d}, lines {d} to {d}", .{ k + 1, blocks.len, first + 1, last + 1 });
            try list.append(arena, .{ .line = i, .mark = .{ .bar = .changed }, .color = color, .label = label });
            try ranges.append(arena, .{ c.start, c.start });
            try hunks.append(arena, null);
            try bps.append(arena, null);
        }
    }
    for (v.git_marks.hunks, 0..) |hk, k| {
        const deleted = hk.b_len == 0;
        const first: usize = if (deleted) @min(hk.b, count -| 1) else hk.b;
        const last: usize = if (deleted) first + 1 else hk.b + hk.b_len;
        if (last <= range.first or first >= range.end) continue;
        for (@max(first, range.first)..@min(last, range.end)) |i| {
            if (blocks.len > 0 and inBlock(blocks, v.lines.start(i))) continue;
            const label = if (i != first) "" else if (deleted)
                try std.fmt.allocPrint(arena, "Deleted {s} {s} line {d}", .{ if (hk.a_len == 1) "line" else "lines", if (hk.b < count) "above" else "below", first + 1 })
            else if (hk.b_len == 1)
                try std.fmt.allocPrint(arena, "{s} line {d}", .{ if (hk.a_len == 0) "Added" else "Changed", first + 1 })
            else
                try std.fmt.allocPrint(arena, "{s} lines {d} to {d}", .{ if (hk.a_len == 0) "Added" else "Changed", first + 1, last });
            const bar: zui.widgets.GutterChange = if (deleted) .deleted else if (hk.a_len == 0) .added else .changed;
            // The theme's diff colors (#414): green added, not the accent.
            const color = switch (bar) {
                .added => dc.added,
                .changed => dc.changed,
                .deleted => dc.removed,
            };
            try list.append(arena, .{ .line = i, .mark = .{ .bar = bar }, .color = color, .label = label });
            try ranges.append(arena, .{ 0, 0 });
            try hunks.append(arena, @intCast(k));
            try bps.append(arena, null);
        }
    }
    if (!v.editor.decorations.any()) return byLine(arena, .{ .markers = list.items, .ranges = ranges.items, .hunks = hunks.items, .bps = bps.items });
    // The caret's line, where the server offers code actions (#261): its
    // marker a light bulb opening them.
    const bulb_line: ?usize = if (v.servers) |sv| (if (v.document) |doc| (if (sv.offersActions(doc)) v.editor.buffer.text.lineOf((v.editor.selectionsOf(Buffer.local) catch return error.OutOfMemory).caret(&v.editor.buffer, 0)) else null) else null) else null;
    var bulb: ?usize = null;
    var at: ?usize = v.lines.start(range.first);
    for (range.first..range.end) |i| {
        const start = at orelse break;
        const next = v.lines.next(start);
        var worst: ?*const Editor.decoration.Item = null;
        var it = v.editor.decorations.in(start, v.lines.rowEnd(next).at);
        while (it.next()) |d| {
            // One ending where this line starts is the line above's.
            if (d.start < start and d.end == start) continue;
            if (d.tone.rank() > if (worst) |w| w.tone.rank() else 0) worst = d;
        }
        if (worst) |d| merged: {
            const word = hover.toneWord(d.tone);
            // A breakpoint's line: its label says the problem too.
            for (bp_first..bp_first + bp_count) |k| if (list.items[k].line == i) {
                const bp = v.breakpoints.at(bp_view.shownPath(v).?, @intCast(i)).?;
                const with = try bp_view.label(arena, bp, if (d.message.len == 0) word else try std.fmt.allocPrint(arena, "{s}: {s}", .{ word, hover.cutText(d.message, 80) }));
                // Paused there too: that said first, as it was.
                const pl = @import("debugging.zig").pausedLine(v);
                list.items[k].label = if (pl != null and pl.?.line == i)
                    try std.fmt.allocPrint(arena, "Paused on line {d}: {s}; {s}", .{ i + 1, pl.?.reason, with })
                else
                    with;
                break :merged;
            };
            const lit = bulb_line == i;
            if (lit) bulb = list.items.len;
            try list.append(arena, .{
                .line = i,
                .mark = .{ .icon = if (lit) zui.icons.lucide.lightbulb else switch (d.tone) {
                    .@"error" => zui.icons.lucide.circle_x,
                    .warning => zui.icons.lucide.triangle_alert,
                    else => zui.icons.lucide.info,
                } },
                .color = draw.toneColor(theme, d.tone),
                .label = if (lit)
                    try std.fmt.allocPrint(arena, "Code actions for line {d}: {s}", .{ i + 1, hover.cutText(d.message, 80) })
                else if (d.message.len == 0)
                    try std.fmt.allocPrint(arena, "{s} on line {d}", .{ word, i + 1 })
                else
                    try std.fmt.allocPrint(arena, "{s} on line {d}: {s}", .{ word, i + 1, hover.cutText(d.message, 80) }),
            });
            try ranges.append(arena, .{ d.start, d.end });
            try hunks.append(arena, null);
            try bps.append(arena, null);
        }
        at = next;
    }
    return byLine(arena, .{ .markers = list.items, .ranges = ranges.items, .hunks = hunks.items, .bulb = bulb, .bps = bps.items });
}

/// The markers in line order (Up and Down go through them as the lines
/// go), what goes with each kept with it.
fn byLine(arena: std.mem.Allocator, m: View.Markers) error{OutOfMemory}!View.Markers {
    const n = m.markers.len;
    const order = try arena.alloc(usize, n);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, m.markers, struct {
        fn less(ms: []const zui.widgets.GutterMarker, a: usize, b: usize) bool {
            return ms[a].line < ms[b].line or (ms[a].line == ms[b].line and a < b);
        }
    }.less);
    const ordered = try arena.alloc(zui.widgets.GutterMarker, n);
    const ranges = try arena.alloc([2]usize, n);
    const hunks = try arena.alloc(?u32, n);
    const bps = try arena.alloc(?u32, n);
    var bulb: ?usize = null;
    for (order, 0..) |from, to| {
        ordered[to] = m.markers[from];
        ranges[to] = m.ranges[from];
        hunks[to] = m.hunks[from];
        bps[to] = m.bps[from];
        if (m.bulb == from) bulb = to;
    }
    return .{ .markers = ordered, .ranges = ranges, .hunks = hunks, .bps = bps, .bulb = bulb };
}

/// The text, its gutter and scrollbars, carets, selections, matches
/// and decorations, and what screen readers read of them.
pub fn drawText(v: *View, f: *zui.Ui.Frame, metrics: view_mod.Metrics, area: zui.DrawList.Rect, notice_h: f32, click_id: zui.Id, moved_before: bool) !void {
    const s = metrics.s;
    const size = metrics.size;
    const m = metrics.m;
    const line_h = metrics.line_h;
    const digit = metrics.digit;
    const pad = metrics.pad;
    var moved = moved_before;
    // A click in the Markdown preview put the caret here (#211).
    if (v.reveal_editor == v.editor) {
        moved = true;
        v.reveal_editor = null;
    }
    // Until a big file's lines are counted, the count and line starts
    // are estimates; the counting thread wakes the loop when done
    // (Document.openCounted), and the next frame shows the numbers.
    const known = v.lines.known();
    const count = v.lines.count();
    // A change's old lines in place (#419): a gap under its first line.
    const block_hunk = change_block.sync(v);
    const gap_h: f64 = if (block_hunk) |hk| change_block.height(f, line_h, hk) else 0;
    const gap_after: ?usize = if (block_hunk) |hk| change_block.lineOf(hk, count) else null;
    // Code lens rows (#570): a line high each, above their lines.
    const lens_lines = try code_lens.rows(v);
    // The icon column holds decorations' markers; always there, so the
    // text doesn't move when they come and go.
    // The bar column only for a file in a repository (#23).
    // Merge conflicts (#429): their lines tinted, a bar each in the gutter.
    const blocks = conflict_blocks.of(v);
    const gutter_opts: zui.widgets.GutterOptions = .{ .faces = v.faces, .bars = v.git_marks.base != null or blocks.len > 0 };
    const gutter_w = if (v.options.line_numbers) zui.widgets.gutterWidth(f, count, gutter_opts) else 0;

    // A row: the gutter, then the text in the rest. The text scrolls
    // both ways inside its viewport; the gutter follows it vertically
    // only.
    // The find bar, when open, above both.
    var l: zui.layout.Layout = .init(f.arena);
    const window = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow });
    _ = try l.node(window, .{ .width = .grow, .height = .fixed(notice_h) });
    // The find bar is over the active group only (#609).
    _ = try l.node(window, .{ .width = .grow, .height = .fixed(if (v.drawing_other) 0 else v.find_bar.shown) });
    const body = try l.node(window, .{ .width = .grow, .height = .grow });
    // Blame annotations (#577), left of the line numbers.
    const annot = try l.node(body, .{ .width = .fixed(@import("blame_gutter.zig").width(v, digit)), .height = .grow });
    const gutter = try l.node(body, .{ .width = .fixed(gutter_w), .height = .grow });
    const text = try l.node(body, .{ .width = .grow, .height = .grow });
    if (v.bottomHeight() > 0) _ = try l.node(window, .{ .width = .grow, .height = .fixed(v.bottomHeight()) });
    l.solve(area);
    const gutter_view = l.rect(gutter);
    const text_view = l.rect(text);
    // Room for the scrollbars after the last column and line.
    const bar = @round(10 * s);
    const content_h = @as(f64, @floatFromInt(count + lens_lines.len)) * line_h + gap_h + 2 * pad + bar;
    // The gutter scrolls the text too, as in every editor.
    // The scroll offset is the text view's state, kept by zui.
    const text_id = f.id(@src(), 0);
    const scroll = try f.state(zui.Scroll, text_id);
    // The wheel scrolls the text over it, its gutter and the bars above
    // it; not over the panes below it, whose own it is (#93).
    const body_r = l.rect(body);
    var hit = l.rect(window);
    hit.h = body_r.y + body_r.h - hit.y;
    var bounds: zui.Scroll.Bounds = .{
        .hit = hit,
        .view = text_view,
        .content_w = @as(f64, @floatFromInt(v.widest + 2)) * digit + bar,
        .content_h = content_h,
        .step = 3 * line_h,
        .bar = bar,
    };
    // Ctrl+wheel over the text zooms it instead (#88); the scroll it
    // would have made is undone.
    const before_wheel = scroll.*;
    var wheel_zoom = false;
    if (v.mods.ctrl) for (f.events, 0..) |e, i| {
        if (e != .scroll or f.targets[i] != text_id) continue;
        const dy = if (e.scroll.steps_y != 0) e.scroll.steps_y else e.scroll.y;
        if (dy < 0) v.zoomIn() else if (dy > 0) v.zoomOut();
        wheel_zoom = true;
    };
    try scroll.update(f, text_id, bounds);
    if (wheel_zoom) scroll.* = before_wheel;
    // The zoom changed since the last frame: the first line shown stays
    // first, then the caret is kept in view.
    const old = v.geometry;
    if (old.line_h > 0 and old.line_h != line_h) {
        // In view before the zoom, the caret is kept in view after it.
        const b = &v.editor.buffer;
        if (b.text.lineOf((try v.editor.selectionsOf(Buffer.local)).caret(b, 0))) |line| {
            const top = pad + @as(f64, @floatFromInt(line)) * old.line_h;
            if (top >= scroll.y and top + old.line_h <= scroll.y + text_view.h) moved = true;
        }
        scroll.y = std.math.clamp((scroll.y - pad) * line_h / old.line_h + pad, 0, @max(0, bounds.content_h - text_view.h));
        if (old.column_w > 0) scroll.x = std.math.clamp(scroll.x * digit / old.column_w, 0, @max(0, bounds.content_w - text_view.w));
    }
    v.geometry = .{
        .text_x = @floatCast(text_view.x + digit - scroll.x),
        .line0_y = text_view.y + pad - scroll.y,
        .column_w = digit,
        .line_h = line_h,
        .scale = s,
        .zoom = f.zoom,
        .gap_after = gap_after,
        .gap_h = gap_h,
        .lens_lines = lens_lines,
    };
    // Lens rows come or go above the top line (#570): it stays put.
    if (!v.drawing_other and old.line_h == line_h and v.lens_top.editor == @intFromPtr(v.editor)) {
        const now = v.geometry.lensRows(v.top_line);
        if (now != v.lens_top.rows) {
            const shift = (@as(f64, @floatFromInt(now)) - @as(f64, @floatFromInt(v.lens_top.rows))) * line_h;
            scroll.y = std.math.clamp(scroll.y + shift, 0, @max(0, bounds.content_h - text_view.h));
            v.geometry.line0_y = text_view.y + pad - scroll.y;
        }
    }

    // Clicks on the text, registered before the scrollbars (which stay
    // on top). A press places the caret (Shift: extends, Alt: adds a
    // cursor); holding it and moving selects.
    // Focusable, so a click on the text takes the keys back from the
    // find bar; Tab stays the text's (it indents).
    const click = try f.interact(click_id, text_view, .{ .click = true, .focus = true, .tab = true });
    // A text cursor over the text (and while a drag selects), not the
    // gutter, scrollbars or panels: those regions are theirs.
    if (click.hovered or click.active) f.cursor = .text;
    // A press was taken with the events above; a held one drags.
    if (click.active and !click.pressed) {
        if (v.drag_from) |from| if (f.pointer) |p| {
            const place = try v.offsetAt(f, p);
            if (v.drag_unit == .char) {
                try v.run(.{ .select = .{ .tail = from, .head = place.at } });
            } else {
                // By whole words or lines, the first kept selected.
                const at = place.at;
                const unit = if (v.drag_unit == .word) @import("../selection.zig").wordAt(&v.editor.buffer, at) else lineSpan(v, at);
                const span = v.drag_span;
                if (v.drag_anchor) |anchor| {
                    try v.run(.{ .select = .{ .tail = anchor, .head = if (at < anchor) unit[0] else unit[1] } });
                } else if (at < span[0])
                    try v.run(.{ .select = .{ .tail = span[1], .head = unit[0] } })
                else
                    try v.run(.{ .select = .{ .tail = span[0], .head = @max(span[1], unit[1]) } });
            }
            v.keepEdge(place);
            moved = true;
        };
    } else if (!click.active) v.drag_from = null;
    // Its menu (#487).
    try @import("context_menu.zig").text(v, f, text_view, click_id);

    if (moved) {
        try v.reveal(f, scroll, &bounds, pad);
        v.geometry.text_x = @floatCast(text_view.x + digit - scroll.x);
        v.geometry.line0_y = text_view.y + pad - scroll.y;
    }
    // Go to Line's line shown while typed (#347), and the scroll back
    // once it's left without going there.
    // The active group's text only, and only the file it was typed in:
    // another shown since drops it.
    if (v.drawing_other or v.peek_group != @import("groups.zig").keyOf(v)) {} else if (v.peek_doc != v.document) {
        v.peek_from = null;
        v.peek_line = null;
    } else if (v.peek_line) |pl| {
        if (v.peek_from == null) v.peek_from = scroll.y;
        const y = pad + v.geometry.below(pl);
        const h = bounds.view.h - bounds.bar;
        if (y < scroll.y or y + line_h > scroll.y + h) scroll.y = std.math.clamp(y - h / 3, 0, @max(0, bounds.content_h - bounds.view.h));
        v.geometry.line0_y = text_view.y + pad - scroll.y;
    } else if (v.peek_from) |y0| {
        scroll.y = std.math.clamp(y0, 0, @max(0, bounds.content_h - bounds.view.h));
        v.peek_from = null;
        v.geometry.line0_y = text_view.y + pad - scroll.y;
    }

    try f.draw(.{ .rect = .{ .bounds = l.rect(body), .color = f.theme.colors.background } });

    // Only the visible lines: line i spans pad + i * line_h, scrolled.
    const range: lines.Range = if (gap_after == null and lens_lines.len == 0) lines.visible(scroll.y, text_view.h, pad, line_h, count) else if (count == 0) .{ .first = 0, .end = 0 } else .{
        .first = v.geometry.lineAt(scroll.y - pad, count),
        .end = @min(count, v.geometry.lineAt(scroll.y + text_view.h - pad, count) + 1),
    };
    // The preview beside it follows its top line (#211): a frame to show it.
    const top_line: u32 = @intCast(@min(range.first, std.math.maxInt(u32)));
    if (top_line != v.top_line and previewOpen(v)) f.redrawIn(0);
    v.top_line = top_line;
    if (!v.drawing_other) v.lens_top = .{ .editor = @intFromPtr(v.editor), .rows = v.geometry.lensRows(top_line) };
    const sel = try v.editor.selectionsOf(Buffer.local);
    const b = &v.editor.buffer;
    // An editor group not active shows no caret (#188).
    const carets_on = !v.drawing_other and v.caretsOn(f, sel, b);
    // This frame's edits to the parser; its newest tree, if one is in.
    if (v.syntax) |sy| if (sy.background) |bg| sy.highlights.follow(bg, b);
    const caret = sel.caret(b, 0);

    // What it is, for tests, agents and (later) screen readers.
    try f.beginNode(.{ .role = .window, .label = "swala", .bounds = l.rect(window) });
    if (v.options.line_numbers) try f.describe(.{ .role = .group, .label = "line numbers", .bounds = gutter_view });
    var shown_buf: [96]u8 = undefined;
    const shown = if (range.end <= range.first)
        "no lines"
    else if (known)
        std.fmt.bufPrint(&shown_buf, "lines {d}-{d} of {d}; line {d}, column {d}", .{
            range.first + 1, range.end, count, b.text.lineOf(caret).? + 1, try v.caretColumn(f.arena, caret) + 1,
        }) catch unreachable
    else
        "counting lines";
    // The document holds its scrollbars (`scroll.bars` describes them).
    // Its state (hovered) is the text's click region's, on top of the
    // scroll region.
    try f.beginNode(.{ .id = click_id, .role = .document, .label = "text", .value = shown, .bounds = text_view });
    // The messages of the decorations at the caret: a change is an
    // AT-SPI description change screen readers read. Drawn after its
    // line too.
    const caret_notes = try hover.decorationsAt(f.arena, v.editor, caret);
    // With a hover popup open, its text too: read as it opens.
    const hover_note: []const u8 = if (v.servers) |sv| if (sv.hover.popup) if (v.document) |doc| if (sv.hoverAt(doc, caret)) |h| hover.cutText(try hover.plainHover(f.arena, h.text.?), Editor.decoration.max_message) else "" else "" else "" else "";
    const notes = if (hover_note.len == 0) caret_notes else if (caret_notes.len == 0) hover_note else try std.mem.concat(f.arena, u8, &.{ caret_notes, "; ", hover_note });
    // A snippet being filled in (#558): where, read first.
    var snip_buf: [64]u8 = undefined;
    const snip = @import("snippeting.zig").where(v, &snip_buf);
    try f.describeBy(click_id, if (snip) |w| (if (notes.len == 0) try f.arena.dupe(u8, w) else try std.mem.concat(f.arena, u8, &.{ w, "; ", notes })) else notes);
    // A definition or `show_hover` asked and not answered yet.
    if (v.servers) |sv| if (sv.definition != null or (sv.hover.keyboard and sv.hover.id != null)) f.setBusy(click_id);
    // Baseline and top of line 0, f64 (far above in a big file); row
    // positions are made from them in f64, then drawn as f32.
    const top = @round(text_view.y + pad + metrics.lead + m.ascent - scroll.y);
    const line0 = @round(text_view.y + pad - scroll.y);
    const text_x = v.geometry.text_x;
    // Line numbers: zui's gutter (clipped to itself: a row scrolled
    // half under the find bar), the caret's line in the text color.
    // Numbers only once known: an estimated line number is wrong. A
    // click on a line's number or margin selects the line.
    if (v.options.line_numbers) {
        const numbered = if (known) range.end -| range.first else 0;
        const shown_lines = try f.arena.alloc(zui.widgets.VisibleLine, numbered);
        // The gutter reads each line's index and place, not its bytes.
        for (shown_lines, range.first..) |*ln, i| ln.* = .{ .index = i, .start = 0, .end = 0, .y = @floatCast(line0 + v.geometry.below(i)), .rows = 1 };
        try bp_view.syncAll(v);
        const marks = try v.markers(f.arena, f.theme.*, range, known);
        var opts = gutter_opts;
        opts.markers = marks.markers;
        opts.label = "Breakpoints, changes and problems";
        const g = try zui.widgets.gutter(f, @src(), gutter_view, .{
            .lines = shown_lines,
            .count = count,
            .current = if (known) b.text.lineOf(caret) orelse 0 else 0,
            .row_h = line_h,
            .baseline = @floatCast(top - line0),
            .scroll_y = scroll.y,
            .clip = text_view,
        }, opts);
        try @import("context_menu.zig").gutter(v, f, gutter_view, @floatCast(text_x), click_id);
        for (g.clicks) |c| {
            // The icon column toggles a breakpoint (#324): a click left
            // of the numbers sets one, a click on one takes it out.
            const bp_line: ?usize = switch (c.on) {
                .margin => if (bp_view.shownPath(v) != null) b.text.lineOf(v.shownLineStart(c.line)) else null,
                .marker => |k| if (marks.bps[k]) |ln| ln else null,
                .number => null,
            };
            if (bp_line) |line| {
                try bp_view.clickAt(v, line);
                f.focus(click_id);
                continue;
            }
            // A change bar shows its old lines in place (#419; the
            // block's Open diff opens the diff view there, #24).
            if (c.on == .marker) if (marks.hunks[c.on.marker]) |k| {
                if (k < v.git_marks.hunks.len) change_block.open(v, @intCast(k));
                continue;
            };
            // A marker selects its decoration (where it is now); a
            // number its line as drawn last frame (what was clicked),
            // moved through edits made since, as a click on the text is.
            const from, const to = switch (c.on) {
                .marker => |k| marks.ranges[k],
                else => line: {
                    const start = v.shownLineStart(c.line);
                    const now = b.text.lineOf(start) orelse 0;
                    break :line .{ start, if (now + 1 < v.lines.count()) v.lines.start(now + 1) else b.len() };
                },
            };
            try v.run(.{ .select = .{ .tail = from, .head = to } });
            // The light bulb: the code actions for its decoration.
            if (c.on == .marker and marks.bulb == c.on.marker) try v.codeActions();
            // The keys go to the text, as after a click on it.
            // ponytail: applied after the frame's typing: typing in
            // the same frame lands at the old caret. zui's `Click.at`
            // (forinda/z-ui#636) says which event made it, but the
            // text takes the frame's keys (`takeEvents`) before the
            // gutter is built; ordering them needs the gutter's clicks
            // before the keys, a change of its own.
            f.focus(click_id);
        }
    }
    if (known) try @import("blame_gutter.zig").draw(v, f, l.rect(annot), range.first, range.end, line0, line_h, size);
    try scroll.begin(f, text_view);
    // Each line is read to its end or up to the last visible column
    // (`Lines.text`), so short lines cost their length.
    const right = text_view.x + text_view.w;
    const visible_columns: usize = if (digit > 0) @intFromFloat(std.math.clamp(@ceil((right - text_x) / digit), 0, 1 << 24)) else 0;
    // Lines are read from a column at or before the view's left edge.
    const first_column: usize = if (digit > 0) @intFromFloat(std.math.clamp(@floor((text_view.x - text_x) / digit), 0, 1 << 24)) else 0;
    v.shown_cols = .{ first_column, visible_columns };
    const caret_w = @max(1, @round(2 * s));
    var at: ?usize = if (range.end > range.first) v.lines.start(range.first) else null;
    // Matches of the find query, while its bar is open: the first
    // that may reach the first line drawn, then onward line by line.
    const matches: []const find.Span = if (v.find_bar.find.revealed) v.editor.finder.matches.items else &.{};
    var mi: usize = if (at) |a0| firstEndingAfter(matches, a0) else matches.len;
    const match_color = matchColor(f.theme.*);
    const decorated = v.editor.decorations.any();
    const concealing = v.concealable() and !v.editor.values_shown;
    const under = underlineAt(v.faces[0].font, size);
    // The decoration under the pointer with a message (the worst):
    // its tooltip. Last frame's is kept while its span shows, so the
    // pointer can move onto it (zui keeps it shown there).
    const Tip = struct { rect: zui.DrawList.Rect, item: *const Editor.decoration.Item, key: u64 };
    var tip: ?Tip = null;
    var kept: ?Tip = null;
    // The first caret, where drawn: a hover popup opens by it.
    var caret_rect: ?zui.DrawList.Rect = null;

    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    var block_i: usize = 0;
    var block_rows: std.ArrayList(conflict_blocks.Row) = .empty;

    v.rows_first = range.first;
    v.rows_len = 0;
    v.rows_ops = b.log.items.len;
    for (range.first..range.end) |i| {
        const start = at orelse break;
        if (v.rows_len < max_rows) {
            v.rows[v.rows_len] = start;
            v.rows_len += 1;
        }
        const next = v.lines.next(start);
        const line_top: f32 = @floatCast(line0 + v.geometry.below(i));
        const baseline: f32 = @floatCast(top + v.geometry.below(i));
        const from_mark = v.walkTo(start, first_column, std.math.maxInt(usize), .view);
        const s0 = start + from_mark.at; // where `line` starts: column from_mark.col
        const line = try v.lines.text(f.arena, s0, visible_columns -| from_mark.col);
        v.widest = @max(v.widest, lines.columnsFrom(from_mark.col, line));
        // The part of each selection on this line; past its end, one
        // more column for the line break.
        // ponytail: every selection is checked for every visible line;
        // thousands of cursors want a search for the first visible one.
        const row_end = v.lines.rowEnd(next);
        const end = row_end.at;
        // Whether `text` read the whole line (up to a "\r\n" too).
        const whole = s0 + line.len == end or (s0 + line.len + 1 == end and b.text.byteAt(end - 1) == '\r');
        const part: Part = .{ .line = line, .whole = whole, .start = s0, .col = from_mark.col, .last = visible_columns };
        // A line with right-to-left text: laid out whole, if short.
        // Decided from the whole line: the part in view may have no
        // right-to-left text and still be reordered with some.
        // Past `max_laid`, the part in view between safe cuts (#333).
        const laid = if (s0 == start and whole and line.len <= max_laid)
            try layOutIfRtl(f, v.faces, line, size, digit) // all of it read already
        else
            try v.laidAround(f, start, first_column, visible_columns, size, digit);
        if (laid) |ll| v.widest = @max(v.widest, columnsOf(ll.x0 + ll.run.width, digit));
        while (mi < matches.len and matches[mi].end <= start) mi += 1;
        // Only those in view: from the first reaching what was read (or
        // laid out), up to the first past it (right of the view).
        var mj = @max(mi, firstEndingAfter(matches, if (laid) |ll| start + ll.at else s0));
        const read_end = if (laid) |ll| start + ll.at + ll.text.len else s0 + line.len;
        const llaid: ?*const Laid = if (laid) |*ll| ll else null;
        // A conflict's sides tinted (#429), under everything else; its
        // marker lines plain, their text muted.
        while (block_i < blocks.len and blocks[block_i].end <= start) block_i += 1;
        const in_block: ?conflicts.Part = if (block_i < blocks.len) conflicts.partOf(blocks[block_i], start) else null;
        if (in_block) |p| {
            const fill: ?zui.Color = switch (p) {
                .current => dc.current_line,
                .incoming => dc.incoming_line,
                .base => f.theme.colors.surface,
                else => null,
            };
            if (fill) |col| try f.draw(.{ .rect = .{ .bounds = .{ .x = text_view.x, .y = line_top, .w = text_view.w, .h = line_h }, .color = col } });
            if (p == .start_marker) try block_rows.append(f.arena, .{ .k = block_i, .y = line_top, .x = text_x + @as(f32, @floatFromInt(part.colOf(end) + 2)) * digit });
        }
        const marker_line = if (in_block) |p| p == .start_marker or p == .end_marker or p == .sep_marker or p == .base_marker else false;
        // Decorations' backgrounds, under everything else.
        if (decorated) {
            var it = v.editor.decorations.in(start, end);
            while (it.next()) |d| if (d.tone == .highlight) {
                for (try decorationSpans(f, llaid, part, start, end, row_end, d.start, d.end, text_x, digit)) |sp| try f.draw(.{ .rect = .{
                    .bounds = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                    .color = highlightColor(f.theme.*),
                } });
            };
        }
        while (mj < matches.len and matches[mj].start <= end) : (mj += 1) {
            const from = matches[mj].start;
            if (from > read_end) break;
            for (try xSpans(f, llaid, part, start, end, row_end, from, matches[mj].end, text_x, digit)) |sp| try f.draw(.{ .rect = .{
                .bounds = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                .color = match_color,
            } });
        }
        const selection_color = if (f.focused) f.theme.colors.selection else f.theme.colors.selection_unfocused;
        for (0..sel.list.items.len) |k| {
            const from, const to = sel.range(b, k);
            if (from == to or to < start or from > end) continue;
            for (try xSpans(f, llaid, part, start, end, row_end, from, to, text_x, digit)) |sp| try f.draw(.{ .rect = .{
                .bounds = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                .color = selection_color,
            } });
        }
        // ponytail: lines laid out whole (right-to-left text) are drawn
        // plain; their glyphs' bytes are the line's, so drawColored
        // with the line's spans would do.
        // A concealed value (#220), off the carets' lines: bullets.
        // ponytail: a right-to-left line with one is drawn in logical
        // order, not laid out.
        const hide: ?[2]usize = if (concealing and !caretOn(b, sel, start, end)) try concealedIn(v, f, start, from_mark, line, visible_columns) else null;
        if (hide) |hd|
            try v.drawConcealed(f, line, hd, from_mark.col, text_x, baseline, size, digit, text_view.x, right, try v.colorsOf(f, s0, line.len))
        else if (laid) |ll|
            try zui.text.run.drawSpan(&f.list, f.arena, &ll.shown, text_x + ll.x0, baseline, f.theme.colors.text, text_view.x, right)
        else if (marker_line)
            try v.drawLine(f, line, from_mark.col, text_x, baseline, size, digit, text_view.x, right, &.{.{ .start = 0, .end = @intCast(line.len), .color = f.theme.colors.text_muted }})
        else
            try v.drawLine(f, line, from_mark.col, text_x, baseline, size, digit, text_view.x, right, try v.colorsOf(f, s0, line.len));
        // Decorations' underlines over the text, then their hints
        // after the line's end, where it is known: read whole or
        // laid out.
        // ponytail: hints only after the line's end: carets, clicks
        // and `widest` go by column, so text pushed aside would break
        // them; inlay hints between characters wait for text layout
        // (E4). Decorations don't tick the scrollbar as find matches
        // do: a tick when diagnostics want one. On right-to-left lines
        // past `max_laid` with no window laid out they go by logical
        // column, as selections do.
        const line_end_x = if (laid) |ll| text_x + ll.x0 + ll.run.width else text_x + @as(f32, @floatFromInt(part.colOf(end))) * digit;
        // Where the line's end is known: read whole, or laid out to it.
        const end_known = whole or if (laid) |ll| ll.ends else false;
        var hint_x = line_end_x + 2 * digit;
        var hint_cols: usize = 0;
        if (decorated) {
            var it = v.editor.decorations.in(start, end);
            while (it.next()) |d| {
                const color = toneColor(f.theme.*, d.tone);
                for (try decorationSpans(f, llaid, part, start, end, row_end, d.start, d.end, text_x, digit)) |sp| {
                    if (d.tone != .highlight) try drawUnderline(f, d.tone, sp[0], sp[1], baseline, line_top + line_h, under, color);
                    if (d.message.len == 0) continue;
                    const here: Tip = .{
                        .rect = .{ .x = sp[0], .y = line_top, .w = sp[1] - sp[0], .h = line_h },
                        .item = d,
                        .key = @as(u64, @intFromPtr(d)) *% 31 +% i,
                    };
                    if (here.key == v.tip_key) kept = here;
                    if (f.pointer) |p| if (p.x >= sp[0] and p.x < sp[1] and p.y >= line_top and p.y < line_top + line_h) {
                        if (tip == null or d.tone.rank() > tip.?.item.tone.rank()) tip = here;
                    };
                }
                if (d.hint.len > 0 and d.start >= start and end_known) {
                    const r = try f.textRun(v.faces, d.hint, size, .ltr);
                    try zui.text.run.drawSpan(&f.list, f.arena, r, hint_x, baseline, f.theme.colors.text_muted, text_view.x, right);
                    hint_x += r.width + 2 * digit;
                    hint_cols += lines.columns(d.hint) + 2;
                }
            }
            // The caret's messages after its line: seen without
            // hovering (keyboard users), as screen readers hear them.
            if (caret_notes.len > 0 and caret >= start and caret <= end and end_known) {
                const shown_text = hover.cutText(caret_notes, 160);
                const r = try f.textRun(v.faces, shown_text, size, .ltr);
                try zui.text.run.drawSpan(&f.list, f.arena, r, hint_x, baseline, f.theme.colors.text_muted, text_view.x, right);
                hint_x += r.width + 2 * digit;
                hint_cols += lines.columns(shown_text) + 2;
            }
        }
        // Inline blame (#575): the caret's line's commit, muted, last.
        if (end_known and caret >= start and caret <= end and !v.drawing_other) if (try @import("blaming.zig").inlineText(v, f, caret)) |whole_text| {
            const t = hover.cutText(whole_text, 160);
            const r = try f.textRun(v.faces, t, size, .ltr);
            try zui.text.run.drawSpan(&f.list, f.arena, r, hint_x, baseline, f.theme.colors.text_muted, text_view.x, right);
            hint_cols += lines.columns(t) + 2;
        };
        // The scroll range reaches what's drawn after the line.
        if (laid == null and whole and hint_cols > 0) v.widest = @max(v.widest, part.colOf(end) + 2 + hint_cols);
        if (f.focused) for (0..sel.list.items.len) |k| {
            const head = sel.caret(b, k);
            // A caret where a cut row ends is drawn on the next row.
            if (head < start or head > end or (head == end and !row_end.breaks and next != null)) continue;
            const caret_x = if (laid) |ll| x: {
                // Outside the part laid out: out of view, not drawn.
                if (head < start + ll.at or head > start + ll.at + ll.text.len) continue;
                break :x text_x + ll.x0 + zui.text.hit.caretAt(&ll.run, ll.text, v.placeOf(head, start + ll.at, ll.text.len));
            } else x: {
                // Left of what was read: left of the view, not drawn.
                if (head < part.start and part.col > 0) continue;
                break :x text_x + @as(f32, @floatFromInt(part.colOf(head))) * digit;
            };
            const at_caret: zui.DrawList.Rect = .{ .x = @round(caret_x), .y = line_top, .w = caret_w, .h = line_h };
            if (k == 0) {
                caret_rect = at_caret;
                // Input methods open their candidates by the first caret.
                // Unless a find field has the keys (and put its caret).
                if (f.text_area == null) f.text_area = .{ .x = at_caret.x, .y = at_caret.y, .w = at_caret.w, .h = at_caret.h };
                if (v.preedit.len > 0) {
                    try v.drawPreedit(f, at_caret, baseline, size, caret_w);
                    continue;
                }
            }
            // Vim's normal mode: a block over the character, see-through
            // so the character shows (#144).
            if (v.options.vim_mode and v.vim.mode == .normal and v.vim.line_kind == 0) {
                var block = at_caret;
                block.w = @max(caret_w, @round(digit));
                try f.draw(.{ .rect = .{ .bounds = block, .color = f.theme.colors.caret.fade(0.5) } });
                continue;
            }
            // Blinked off: not drawn (input methods still use its place).
            if (carets_on) try f.draw(.{ .rect = .{ .bounds = at_caret, .color = f.theme.colors.caret } });
        };
        at = next;
    }
    // The first caret scrolled out of view still takes text: input
    // methods stay on, their window at the view's top.
    if (f.focused and f.text_area == null) f.text_area = .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h };
    try scroll.end(f);
    // A decoration's message, once the pointer rests on it (only the
    // part in the text's view): its tone in words, cut short (the
    // whole message is the caret's, after its line and for screen
    // readers).
    // ponytail: one tooltip, the worst decoration under the pointer,
    // wrapped by zui's tooltip at its `max_width`.
    // Escape hides it and still goes on to the text (no widget of its
    // own to take it).
    v.tip_key = 0;
    // While paused, the value under the pointer first (#327).
    const debug_tip = try @import("debugging.zig").hoverTip(v, f, text_view);
    if (!debug_tip) if (tip orelse kept) |t| if (clipTo(t.rect, text_view)) |r| {
        v.tip_key = t.key;
        const word = toneWord(t.item.tone);
        const said = try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ word, hover.cutText(t.item.message, 120) });
        const cut = if (t.item.message.len > 120) try std.mem.concat(f.arena, u8, &.{ said, "…" }) else said;
        try zui.widgets.tooltip(f, @src(), r, cut, .{ .widget = .none, .key = t.key });
    };
    if (v.servers) |sv| if (v.document) |doc| {
        // Where no decoration speaks, a language server's word on
        // what's under the resting pointer.
        if (v.tip_key == 0 and !debug_tip) try v.hoverTip(f, sv, doc, text_view) else v.hover_tip = null;
        // `show_hover`'s answer, whole, at the caret.
        try hoverPopup(v, f, sv, doc, caret, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h }, click_id);
    };
    // Completion at the caret (#226), with or without a server.
    try @import("completion.zig").popup(v, f, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h });
    // A rename's prompt and the code actions' menu, at the caret (#261);
    // signature help above it; the inlay hints of the lines shown asked
    // for (#262). Not for another group's text: its draw would take the
    // active one's replies.
    if (!v.drawing_other) {
        try @import("lsp_actions.zig").popups(v, f, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h }, click_id);
        try @import("lsp_info.zig").popup(v, f, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h });
        try @import("peek.zig").build(v, f, click_id, text_view, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h });
        if (range.end > range.first) try @import("lsp_info.zig").inlayHints(v, v.lines.start(range.first), if (range.end < count) v.lines.start(range.end) else b.len());
        if (range.end > range.first) try code_lens.ask(v, v.lines.start(range.first), if (range.end < count) v.lines.start(range.end) else b.len());
        try @import("runnables.zig").refresh(v, if (range.end > range.first) v.lines.start(range.first) else 0, if (range.end < count) v.lines.start(range.end) else b.len());
        try @import("tasks.zig").refresh(v);
        try @import("git_lens.zig").refresh(v);
        try code_lens.popup(v, f, caret_rect orelse .{ .x = text_view.x, .y = text_view.y, .w = caret_w, .h = line_h }, click_id);
    }
    try scroll.bars(f, text_id, bounds, f.theme.scrollbar());
    // Where the matches are in the whole text: ticks on the right edge.
    // ponytail: placed by byte, not by line (lines may still be being
    // counted); right for text with lines of even length.
    // One tick per row of ticks holding a match: a binary search each,
    // however many matches there are.
    if (matches.len > 0 and b.len() > 0) {
        const tick_h = @max(1, @round(2 * s));
        const rows: usize = @intFromFloat(@max(1, @floor(text_view.h / tick_h)));
        const len: f64 = @floatFromInt(b.len());
        for (0..rows) |row| {
            const r: f64 = @floatFromInt(row);
            const from: usize = @intFromFloat(@floor(r / @as(f64, @floatFromInt(rows)) * len));
            const to: usize = @intFromFloat(@floor((r + 1) / @as(f64, @floatFromInt(rows)) * len));
            if (!v.editor.finder.anyStartingIn(from, to)) continue;
            try f.draw(.{ .rect = .{ .bounds = .{ .x = text_view.x + text_view.w - bar, .y = text_view.y + @as(f32, @floatCast(r)) * tick_h, .w = bar, .h = tick_h }, .color = f.theme.colors.accent } });
        }
    }
    f.endNode(); // document
    // The code lens rows (#570), over the text.
    try code_lens.draw(v, f, text_view, range, line0, @floatCast(text_x));
    // Each conflict's buttons on its first line (#429), over the text.
    if (block_rows.items.len > 0) try conflict_blocks.drawActions(v, f, text_view, line_h, block_rows.items);
    if (block_hunk) |hk| if (gap_after) |after| {
        const gy = line0 + v.geometry.below(after) + line_h;
        if (gy < text_view.y + text_view.h and gy + gap_h > text_view.y) {
            const r: zui.DrawList.Rect = .{ .x = text_view.x, .y = @floatCast(gy), .w = text_view.w, .h = @floatCast(gap_h) };
            try f.draw(.{ .push_clip = text_view });
            const act = try change_block.draw(v, f, metrics, r, text_x, hk);
            try f.draw(.pop_clip);
            if (act) |a| try change_block.act(v, a);
        }
    };
    f.endNode(); // window
}

/// A group shows the Markdown preview (#211).
fn previewOpen(v: *const View) bool {
    if (v.md_preview_shown) return true;
    for (v.groups.items) |g| if (g.saved) |s| if (s.md_preview_shown) return true;
    return false;
}
