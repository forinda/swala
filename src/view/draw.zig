// SPDX-License-Identifier: MIT

//! How the text's lines are drawn (#124, out of view.zig): a line's part
//! read for drawing (`Part`), right-to-left lines laid out whole with
//! their bidi levels (`Laid`, UAX #9), the x spans of selections and
//! decorations on a line, the colors of matches, highlights and
//! decoration tones, and decoration underlines.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../Editor.zig");
const find = @import("../find.zig");
const lines = @import("../lines.zig");

/// The part of a line read for drawing: `line`, from offset `start`
/// (column `col`), maybe cut short (`whole` false) past column `last`.
pub const Part = struct {
    line: []const u8,
    whole: bool,
    start: usize,
    col: usize,
    last: usize,

    /// The column of offset `off` on the line: before what was read is
    /// left of the view (its first column), past it right of the view,
    /// and every column past the right edge is the one just past it.
    pub fn colOf(p: Part, off: usize) usize {
        if (off <= p.start) return p.col;
        const in = off - p.start;
        const col = if (in <= p.line.len)
            lines.columnsFrom(p.col, p.line[0..in])
        else if (p.whole) lines.columnsFrom(p.col, p.line) else p.last + 1;
        return @min(col, p.last + 1);
    }
};

/// A line with right-to-left text, laid out whole: one run, its bidi
/// levels resolved over the line (UAX #9 resolves a paragraph at a time;
/// a tab doesn't end one), x in pixels from the line's column 0. Its
/// carets, selections and clicks come from hit.zig.
pub const Laid = struct {
    /// The line, without its ending.
    text: []const u8,
    /// Its glyphs, tabs too: each tab's advance reaches the next tab stop.
    run: zui.text.run.Run,
    /// `run` without the tabs' glyphs: what is drawn.
    shown: zui.text.run.Run,
};

/// Lays `text`, a line with right-to-left text, out as `Laid`, in
/// `f.arena`. Tabs are segment separators: bidi puts them at the
/// paragraph's level (rule L1), so on a left-to-right line each tab
/// segment stays in place, its glyphs together. Each segment is moved
/// to start at its tab stop column, as on other lines.
pub fn layOut(f: *zui.Ui.Frame, faces: []const zui.text.Face, text: []const u8, size: f32, column_w: f32) error{OutOfMemory}!Laid {
    const r = try f.textRun(faces, text, size, .ltr);
    const glyphs = try f.arena.dupe(zui.text.run.Glyph, r.glyphs);
    const tabs = std.mem.count(u8, text, "\t");
    // Segment k (after k tabs): its column, and its left edge in the run.
    const stop = try f.arena.alloc(f32, tabs + 1);
    const left = try f.arena.alloc(f32, tabs + 1);
    const tab_at = try f.arena.alloc(usize, tabs);
    const tab_x = try f.arena.alloc(f32, tabs); // each tab's glyph, in the run
    var column: usize = 0;
    var seg_start: usize = 0;
    var k: usize = 0;
    for (text, 0..) |c, i| if (c == '\t') {
        stop[k] = @as(f32, @floatFromInt(column)) * column_w;
        tab_at[k] = i;
        column = ((column + lines.columns(text[seg_start..i])) / lines.tabWidth() + 1) * lines.tabWidth();
        seg_start = i + 1;
        k += 1;
    };
    stop[k] = @as(f32, @floatFromInt(column)) * column_w;
    @memset(left, std.math.inf(f32));
    @memset(tab_x, -std.math.inf(f32));
    // Glyphs are in byte order: a glyph's segment is the tabs before it.
    // A tab's glyph is its segment's last, on the right.
    k = 0;
    for (glyphs) |g| {
        while (k < tabs and g.byte > tab_at[k]) k += 1;
        left[k] = @min(left[k], g.x);
        if (text[g.byte] == '\t') tab_x[k] = g.x;
    }
    // Where each segment starts: at its tab stop, or after the tab
    // ending the one before if that reaches further (glyphs from a
    // proportional fallback font wider than their columns).
    const pos = try f.arena.alloc(f32, tabs + 1);
    pos[0] = 0;
    for (1..tabs + 1) |j| {
        const tab_end = tab_x[j - 1] - left[j - 1] + pos[j - 1];
        pos[j] = @max(stop[j], tab_end);
    }
    k = 0;
    var shown: std.ArrayList(zui.text.run.Glyph) = .empty;
    var width: f32 = 0;
    for (glyphs) |*g| {
        while (k < tabs and g.byte > tab_at[k]) k += 1;
        g.x += pos[k] - left[k];
        if (text[g.byte] == '\t') {
            g.advance = @max(0, pos[k + 1] - g.x);
        } else try shown.append(f.arena, g.*);
        width = @max(width, g.x + g.advance);
    }
    return .{
        .text = text,
        .run = .{ .glyphs = glyphs, .width = width, .size = r.size, .len = r.len, .rtl = r.rtl },
        .shown = .{ .glyphs = shown.items, .width = width, .size = r.size, .len = r.len, .rtl = r.rtl },
    };
}

/// `layOut`, if `text` has right-to-left text; null otherwise.
pub fn layOutIfRtl(f: *zui.Ui.Frame, faces: []const zui.text.Face, text: []const u8, size: f32, column_w: f32) error{OutOfMemory}!?Laid {
    return if (hasRtl(text)) try layOut(f, faces, text, size, column_w) else null;
}

/// A highlight's background: the warning color a quarter of the way over
/// the background (opaque, so text over it keeps its contrast; tested in
/// every theme), not a selection's.
pub fn highlightColor(t: zui.Theme) zui.Color {
    return mixOver(t.colors.background, t.colors.warningColor(), 1, 4);
}

/// `fg` `n` parts in `d` over `bg`, per channel (sRGB, as `matchColor`).
pub fn mixOver(bg: zui.Color, fg: zui.Color, n: u16, d: u16) zui.Color {
    const of = struct {
        fn of(x: u8, y: u8, a: u16, b: u16) u8 {
            return @intCast((@as(u16, x) * (b - a) + @as(u16, y) * a) / b);
        }
    }.of;
    return .{ .r = of(bg.r, fg.r, n, d), .g = of(bg.g, fg.g, n, d), .b = of(bg.b, fg.b, n, d) };
}

/// What a find match is drawn in: the accent, a third of the way over
/// the background (opaque, so the text over it keeps its contrast).
pub fn matchColor(t: zui.Theme) zui.Color {
    const bg = t.colors.background;
    const ac = t.colors.accent;
    const mix = struct {
        fn of(x: u8, y: u8) u8 {
            return @intCast((@as(u16, x) * 2 + @as(u16, y)) / 3);
        }
    }.of;
    return .{ .r = mix(bg.r, ac.r), .g = mix(bg.g, ac.g), .b = mix(bg.b, ac.b) };
}

/// The x spans (absolute) of `from`..`to` on a line drawn from `part`
/// (or laid out, `laid`): pieces where the direction changes; past the
/// line's end, a column for its line break. None for an empty range.
pub fn xSpans(f: *zui.Ui.Frame, laid: ?*const Laid, part: Part, start: usize, end: usize, row_end: lines.Lines.RowEnd, from: usize, to: usize, text_x: f32, digit: f32) error{OutOfMemory}![]const [2]f32 {
    if (laid) |ll| {
        const a = @min(from -| start, ll.text.len);
        const z = @min(to -| start, ll.text.len);
        const pieces = try zui.text.hit.selection(f.arena, &ll.run, ll.text, a, z);
        const out = try f.arena.alloc([2]f32, pieces.len + 1);
        for (pieces, out[0..pieces.len]) |p, *o| o.* = .{ text_x + p.x0, text_x + p.x1 };
        if (to > end and row_end.breaks) {
            out[pieces.len] = .{ text_x + ll.run.width, text_x + ll.run.width + digit };
            return out;
        }
        return out[0..pieces.len];
    }
    const c0 = if (from <= start) 0 else part.colOf(from);
    const c1 = if (to > end) part.colOf(end) + @intFromBool(row_end.breaks) else part.colOf(to);
    if (c1 <= c0) return &.{}; // both past the right edge
    const out = try f.arena.alloc([2]f32, 1);
    out[0] = .{ text_x + @as(f32, @floatFromInt(c0)) * digit, text_x + @as(f32, @floatFromInt(c1)) * digit };
    return out;
}

/// `xSpans` for a decoration: an empty one takes the column after it.
pub fn decorationSpans(f: *zui.Ui.Frame, laid: ?*const Laid, part: Part, start: usize, end: usize, row_end: lines.Lines.RowEnd, from: usize, to: usize, text_x: f32, digit: f32) error{OutOfMemory}![]const [2]f32 {
    if (from != to) return xSpans(f, laid, part, start, end, row_end, from, to, text_x, digit);
    const x = if (laid) |ll|
        text_x + zui.text.hit.caretX(&ll.run, ll.text, @min(from -| start, ll.text.len))
    else x: {
        // Left of what was read: left of the view.
        if (from < part.start and part.col > 0) return &.{};
        break :x text_x + @as(f32, @floatFromInt(part.colOf(from))) * digit;
    };
    const out = try f.arena.alloc([2]f32, 1);
    out[0] = .{ x, x + digit };
    return out;
}

/// A decoration's color: the theme's, by tone (audited there: 3:1 for
/// the underlines, text's contrast over the highlight).
pub fn toneColor(t: zui.Theme, tone: Editor.decoration.Tone) zui.Color {
    return switch (tone) {
        .@"error" => t.colors.invalid,
        .warning => t.colors.warningColor(),
        .info => t.colors.accent,
        .hint => t.colors.text_muted,
        .highlight => highlightColor(t),
    };
}

/// Where an underline goes under text of `size` px: its top below the
/// baseline and its thickness, from the font's post table (else made up
/// from the size), as zui's text measures it.
// ponytail: zui's `measure.underline` isn't exported; swala's copy until
// forinda/z-ui#625 is released.
pub fn underlineAt(font: *const zui.Font, size: f32) struct { top: f32, thickness: f32 } {
    const k = size / @as(f32, @floatFromInt(font.units_per_em));
    const top, const thick = if (font.underline) |u|
        .{ -@as(f32, @floatFromInt(u.position)) * k, @as(f32, @floatFromInt(u.thickness)) * k }
    else
        .{ size / 10, size / 14 };
    // On whole pixels, as zui's text area draws them: crisp.
    return .{ .top = @round(top), .thickness = @max(1, @round(thick)) };
}

/// A decoration's underline from `x0` to `x1`: straight for a hint, else
/// a wave of quadratics kept inside the line (above `bottom`).
// ponytail: zui's text area draws the same wave privately; swala's copy
// until forinda/z-ui#625 exports it.
pub fn drawUnderline(f: *zui.Ui.Frame, tone: Editor.decoration.Tone, x0: f32, x1: f32, baseline: f32, bottom: f32, u: anytype, color: zui.Color) error{OutOfMemory}!void {
    const t = u.thickness;
    if (tone == .hint) {
        const y = baseline + u.top + t / 2;
        return f.draw(.{ .line = .{ .from = .{ .x = x0, .y = y }, .to = .{ .x = x1, .y = y }, .width = t, .color = color } });
    }
    const mid = @min(baseline + u.top + t / 2, bottom - 1.5 * t);
    const half = 3 * t;
    var b = zui.path.Builder.init(f.arena);
    try b.moveTo(.{ .x = x0, .y = mid });
    var x = x0;
    var up = true;
    while (x < x1) : (up = !up) {
        const to = @min(x1, x + half);
        try b.quadTo(.{ .x = (x + to) / 2, .y = if (up) mid - 2 * t else mid + 2 * t }, .{ .x = to, .y = mid });
        x = to;
    }
    // Info dashed: not told from an error or a warning by color alone.
    const dashes: []const f32 = if (tone == .info) try f.arena.dupe(f32, &.{ 3 * t, 2 * t }) else &.{};
    try f.draw(.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = color }, .stroke = .{ .width = t, .dashes = dashes } } });
}

/// The part of `r` inside `clip`, if any.
pub fn clipTo(r: zui.DrawList.Rect, clip: zui.DrawList.Rect) ?zui.DrawList.Rect {
    const x0 = @max(r.x, clip.x);
    const y0 = @max(r.y, clip.y);
    const x1 = @min(r.x + r.w, clip.x + clip.w);
    const y1 = @min(r.y + r.h, clip.y + clip.h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// The first of `matches` (sorted) ending after `pos`.
pub fn firstEndingAfter(matches: []const find.Span, pos: usize) usize {
    var lo: usize = 0;
    var hi = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].end <= pos) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Columns `w` pixels take, rounded up.
pub fn columnsOf(w: f32, column_w: f32) usize {
    return @intFromFloat(std.math.clamp(@ceil(w / column_w), 0, 1 << 24));
}

/// Whether `text` has anything bidi lays out right to left: what makes
/// `zui.text.run.shape` reorder.
pub fn hasRtl(text: []const u8) bool {
    if (isAscii(text)) return false;
    var i: usize = 0;
    while (i < text.len) {
        const d = zui.text.utf8.decode(text[i..]);
        i += d.len;
        switch (zui.text.bidi.classOf(d.cp)) {
            .r, .al, .an, .rle, .rlo, .rli, .fsi => return true,
            else => {},
        }
    }
    return false;
}

pub fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}
