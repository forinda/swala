// SPDX-License-Identifier: MIT

//! The About swala tab (#317), Help › About swala and `show_about`: what
//! `swala --info` prints (info.zig), as a page like Welcome: the impala
//! drawn in the editor's font and the logo's colors, beside it the title
//! and the rows (a list, each item read as "Zig: 0.17.0"), the labels in
//! the theme's accent; the terminal palette's 16 colors as swatches; and
//! Copy, which puts the plain text of `--info` on the clipboard, as bug
//! reports want it. The rows are the app's (`View.about_rows`), made when
//! the tab shows and again each second while it does.
// ponytail: the art is an image for screen readers (its name), not 14
// lines of slashes; the rows say what it shows.

const std = @import("std");
const zui = @import("zui");
const info = @import("../info.zig");

/// What the page was asked to do this frame.
pub const Choice = enum { copy };

fn rgb(c: info.Rgb) zui.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 };
}

fn dark(c: zui.Color) bool {
    return @as(u32, c.r) * 299 + @as(u32, c.g) * 587 + @as(u32, c.b) * 114 < 128 * 1000;
}

/// The art's color for a mask letter: the logo's, with the horns in the
/// text's color and the blaze in the coat's darker amber on a light
/// background (the logo's are drawn for its own dark tile).
fn maskColor(f: *const zui.Ui.Frame, m: u8) ?zui.Color {
    const on_dark = dark(f.theme.colors.background);
    return switch (m) {
        'h' => if (on_dark) rgb(info.horn) else f.theme.colors.text,
        'a' => if (on_dark) rgb(info.amber) else .{ .r = 0xC2, .g = 0x41, .b = 0x0C, .a = 255 },
        'y' => if (on_dark) rgb(info.blaze) else rgb(info.amber),
        'e' => if (on_dark) rgb(info.dark) else f.theme.colors.text,
        else => null,
    };
}

/// The page in `rect`: art in `faces` at `size` (the editor's), the
/// title and `rows` in the window's font, the swatches in `palette`.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, faces: []const zui.text.Face, size: f32, title: []const u8, rows: []const info.Row, palette: ?[16]zui.Color) !?Choice {
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.background } });
    if (f.faces.len == 0 or faces.len == 0) return null;
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};
    const s = f.scale;
    const body = f.theme.text_sizes.body * s;
    const line = @ceil(zui.text.lineMetricsFor(f.faces, "Ag", body).height) + 6 * s;
    // A little under the text's size: 21 lines fit a laptop's window.
    const art_size = size * 0.8 * s;
    const am = zui.text.lineMetrics(faces[0].font, art_size);
    const cell_w = zui.text.width(faces, "0", art_size);
    const art_line = @ceil(am.height);
    const art_w = cell_w * @as(f32, info.art_width);
    const art_h = art_line * @as(f32, info.art.len);

    // The column's width: the widest row.
    var col_w = zui.text.width(f.faces, title, f.theme.text_sizes.title * s);
    for (rows) |r| {
        const t = try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ r.label, r.value });
        col_w = @max(col_w, zui.text.width(f.faces, t, body));
    }
    const gap = 32 * s;
    const swatch = 24 * s;
    const side = rect.w >= art_w + gap + col_w + 64 * s;
    const title_h = @ceil(zui.text.lineMetricsFor(f.faces, "Ag", f.theme.text_sizes.title * s).height) + 8 * s;
    const col_h = title_h + line * @as(f32, @floatFromInt(rows.len)) + 16 * s + 2 * swatch + 16 * s + zui.widgets.controlHeight(f);
    const total_w = if (side) art_w + gap + col_w else @max(art_w, col_w);
    const total_h = if (side) @max(art_h, col_h) else art_h + gap + col_h;
    // Scrolled when it's taller than the page: the rows and Copy
    // reachable in a short window or a narrow group.
    const margin = 32 * s;
    const sid = f.id(@src(), 0);
    const sc = try f.state(zui.Scroll, sid);
    const bar = @round(8 * s);
    const bounds: zui.Scroll.Bounds = .{ .hit = rect, .view = rect, .content_w = rect.w, .content_h = total_h + 2 * margin, .step = @round(48 * s), .bar = bar };
    try sc.update(f, sid, bounds);
    try sc.begin(f, rect);
    const x0 = rect.x + @max(margin, (rect.w - total_w) / 2);
    const y0 = rect.y + @max(margin, (rect.h - total_h) / 2) - @as(f32, @floatCast(sc.y));

    // The art, a run of one color at a time.
    try f.describe(.{ .role = .image, .label = "swala's impala", .bounds = .{ .x = x0, .y = y0, .w = art_w, .h = art_h } });
    for (info.art, info.art_mask, 0..) |l, m, i| {
        const base = y0 + art_line * @as(f32, @floatFromInt(i)) + am.ascent;
        var j: usize = 0;
        while (j < l.len) {
            var k = j + 1;
            while (k < l.len and m[k] == m[j]) k += 1;
            if (maskColor(f, m[j])) |c| _ = try zui.text.draw(&f.list, f.arena, faces, l[j..k], x0 + cell_w * @as(f32, @floatFromInt(j)), base, art_size, c);
            j = k;
        }
    }

    const cx = if (side) x0 + art_w + gap else x0;
    var y = if (side) y0 else y0 + art_h + gap;
    try zui.widgets.label(f, .{ .x = cx, .y = y, .w = col_w, .h = title_h }, title, .{ .size = f.theme.text_sizes.title, .color = f.theme.colors.accent });
    y += title_h;
    try f.beginNode(.{ .role = .list, .label = "About swala", .bounds = .{ .x = cx, .y = y, .w = col_w, .h = line * @as(f32, @floatFromInt(rows.len)) } });
    for (rows) |r| {
        const said = try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ r.label, r.value });
        try f.describe(.{ .role = .list_item, .label = said, .bounds = .{ .x = cx, .y = y, .w = col_w, .h = line } });
        const lw = zui.text.width(f.faces, said[0 .. r.label.len + 1], body);
        try zui.widgets.labelDraw(f, .{ .x = cx, .y = y, .w = lw + 2 * s, .h = line }, said[0 .. r.label.len + 1], .{ .color = f.theme.colors.accent });
        try zui.widgets.labelDraw(f, .{ .x = cx + lw, .y = y, .w = @max(0, col_w - lw), .h = line }, said[r.label.len + 1 ..], .{});
        y += line;
    }
    f.endNode();
    y += 16 * s;

    // The terminal's colors, normal then bright, as `--info` draws them.
    if (palette) |p| {
        for (0..2) |row| for (0..8) |c| {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = cx + (swatch + 4 * s) * @as(f32, @floatFromInt(c)), .y = y + (swatch + 4 * s) * @as(f32, @floatFromInt(row)), .w = swatch, .h = swatch }, .color = p[row * 8 + c] } });
        };
        y += 2 * swatch + 16 * s;
    }
    const bw = zui.text.width(f.faces, "Copy", body) + 32 * s;
    const copy = try zui.widgets.button(f, @src(), .{ .x = cx, .y = y, .w = bw, .h = zui.widgets.controlHeight(f) }, "Copy", .{});
    try sc.end(f);
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
    return if (copy) .copy else null;
}
