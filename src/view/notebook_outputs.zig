// SPDX-License-Identifier: MIT

//! A code cell's outputs under it in the notebook view (#322, E46), as
//! the file holds them (nbformat 4's output types,
//! https://nbformat.readthedocs.io/en/latest/format_description.html#code-cell-outputs):
//! streams as their text (stderr on a tint of the error color), results
//! and displays as an image (PNG, JPEG through zui's decoders, SVG
//! through zui's icons) else their `text/plain` (HTML said to be shown
//! as text; a type swala doesn't show said), errors as their traceback.
//! Text keeps its ANSI colors (`ansi.zig`), raised to be read on what's
//! under it (4.5:1, 7:1 under high contrast). Only the lines in view are
//! drawn; an image is decoded when first in view, once, within
//! `max_pixels` (a PNG's size read from its header for the layout).
//! Screen readers get each output as a read-only `document` "Output 2 of
//! cell 3: stderr" whose value is the text without escapes (at most
//! `max_read`), an image as an `image` node with its text or its size.
// ponytail: a long line runs past the cell's edge, cut there, not
// wrapped (Jupyter wraps); no horizontal scrolling.

const std = @import("std");
const zui = @import("zui");
const nbm = @import("../notebook.zig");
const ansi = @import("../ansi.zig");
const raised = @import("../theme.zig").raised;
const tcolors = @import("../terminal/colors.zig");
const View = @import("../view.zig").View;
const Rect = zui.DrawList.Rect;

/// Lines of one output shown, at most; the rest said in a line.
pub const max_lines = 5000;
/// Bytes of an output a screen reader is given, at most.
pub const max_read = 64 << 10;
/// An image's base64 or SVG text, at most.
pub const max_encoded = 64 << 20;
/// An image's pixels, at most (64 MiB decoded).
pub const max_pixels = 1 << 24;

/// What the view keeps of each output: its line count and its image,
/// by the output's JSON (the notebook's, never moved or reused while it
/// lives; cleared when the notebook is read again).
pub const Cache = struct {
    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

    const Key = struct { ptr: usize, len: usize };

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        c.clear(gpa);
        c.map.deinit(gpa);
    }

    pub fn clear(c: *Cache, gpa: std.mem.Allocator) void {
        var it = c.map.valueIterator();
        while (it.next()) |e| e.deinit(gpa);
        c.map.clearRetainingCapacity();
    }

    fn of(c: *Cache, gpa: std.mem.Allocator, o: *const nbm.Output) error{OutOfMemory}!*Entry {
        const got = try c.map.getOrPut(gpa, .{ .ptr = @intFromPtr(o.raw.ptr), .len = o.raw.len });
        if (!got.found_existing) got.value_ptr.* = .{ .lines = linesOf(o.text) };
        return got.value_ptr;
    }
};

const Entry = struct {
    lines: usize,
    /// Its image's size (from the PNG header, else decoding), once known.
    size: ?struct { w: u32, h: u32 } = null,
    pixels: ?zui.media.png.Image = null,
    vector: ?zui.icons.Loaded = null,
    /// Why its image isn't shown.
    why: ?[]const u8 = null,
    tried: bool = false,

    fn deinit(e: *Entry, gpa: std.mem.Allocator) void {
        if (e.pixels) |im| im.deinit(gpa);
        if (e.vector) |*v| v.deinit();
    }
};

/// The text of `t` as a screen reader and an agent get it: without
/// escapes, at most `max_read`.
pub fn plainText(arena: std.mem.Allocator, t: []const u8) error{OutOfMemory}![]const u8 {
    const cut = t[0..@min(t.len, max_read)];
    var out: std.ArrayList(u8) = try .initCapacity(arena, cut.len);
    var it = std.mem.splitScalar(u8, cut, '\n');
    var first = true;
    while (it.next()) |raw| {
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, (try ansi.line(arena, raw)).text);
    }
    return out.items;
}

fn linesOf(t: []const u8) usize {
    if (t.len == 0) return 0;
    return std.mem.count(u8, t, "\n") + @intFromBool(t[t.len - 1] != '\n');
}

const Look = struct {
    row: f32,
    pad: f32,
    size: f32,
    ascent: f32,

    fn of(v: *const View, f: *zui.Ui.Frame) Look {
        const size = f.theme.text_sizes.body * f.scale;
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        return .{ .row = @ceil(m.height), .pad = @round(f.theme.spacing.sm * f.scale), .size = size, .ascent = m.ascent };
    }
};

/// The rows text output `o` takes: its lines (at most `max_lines`), a
/// line saying how many more, a note.
fn textRows(o: *const nbm.Output, e: *const Entry) usize {
    var n = @min(e.lines, max_lines);
    if (e.lines > max_lines) n += 1;
    if (note(o) != null) n += 1;
    return @max(n, 1);
}

/// A muted line after an output's text: HTML shown as text, a type not
/// shown, a result with nothing to show.
fn note(o: *const nbm.Output) ?[]const u8 {
    if (o.html) return "(HTML shown as text)";
    if (o.kind == .unknown) return "(an output type swala doesn't show)";
    if ((o.kind == .display_data or o.kind == .execute_result) and o.text.len == 0) return "(no text to show)";
    return null;
}

/// The height cell `c`'s outputs take `w` wide.
pub fn height(v: *const View, f: *zui.Ui.Frame, cache: *Cache, c: *const nbm.Cell, w: f32) error{OutOfMemory}!f32 {
    if (c.kind != .code or c.outputs.items.len == 0) return 0;
    const l = Look.of(v, f);
    var h: f32 = l.pad;
    for (c.outputs.items) |*o| h += try outputHeight(v.editor.gpa, f, cache, o, l, w) + l.pad;
    return h;
}

fn outputHeight(gpa: std.mem.Allocator, f: *const zui.Ui.Frame, cache: *Cache, o: *const nbm.Output, l: Look, w: f32) error{OutOfMemory}!f32 {
    const e = try cache.of(gpa, o);
    if (o.image) |im| {
        if (e.size == null and e.why == null) try measure(gpa, e, im);
        if (e.size) |s| return imageRect(f, s.w, s.h, w).h;
        return l.row; // why it isn't shown
    }
    return @as(f32, @floatFromInt(textRows(o, e))) * l.row;
}

/// An image `iw`×`ih` drawn at most `w` wide: its own size in the
/// window's scale, else narrowed.
fn imageRect(f: *const zui.Ui.Frame, iw: u32, ih: u32, w: f32) struct { w: f32, h: f32 } {
    const nw = @as(f32, @floatFromInt(iw)) * f.scale;
    const nh = @as(f32, @floatFromInt(ih)) * f.scale;
    if (nw <= w or nw == 0) return .{ .w = nw, .h = nh };
    return .{ .w = w, .h = @round(nh * w / nw) };
}

/// The image's size: a PNG's from its header, not decoded; others
/// decoded now.
// ponytail: a JPEG or SVG is decoded when laid out, seen or not (once,
// cached); read a JPEG's SOF and an SVG's width/height first if
// notebooks of many big ones scroll slowly.
fn measure(gpa: std.mem.Allocator, e: *Entry, im: nbm.Output.Image) error{OutOfMemory}!void {
    if (im.data.len > max_encoded) {
        e.why = "(an image too large to show)";
        return;
    }
    if (im.mime != .png) return decode(gpa, e, im);
    // 33 bytes: the signature, IHDR's length and type, width, height.
    var head: [33]u8 = undefined;
    var b64: [44]u8 = undefined;
    var n: usize = 0;
    for (im.data) |ch| {
        if (n == b64.len) break;
        if (ch == '\n' or ch == '\r' or ch == ' ') continue;
        b64[n] = ch;
        n += 1;
    }
    e.why = "(an image that couldn't be read)";
    if (n < b64.len) return;
    std.base64.standard.Decoder.decode(&head, &b64) catch return;
    if (!std.mem.startsWith(u8, &head, zui.media.png.signature) or !std.mem.eql(u8, head[12..16], "IHDR")) return;
    const iw = std.mem.readInt(u32, head[16..20], .big);
    const ih = std.mem.readInt(u32, head[20..24], .big);
    if (iw == 0 or ih == 0) return;
    if (@as(u64, iw) * ih > max_pixels) {
        e.why = "(an image too large to show)";
        return;
    }
    e.why = null;
    e.size = .{ .w = iw, .h = ih };
}

/// The image decoded (untrusted): base64, then PNG or JPEG within
/// `max_pixels`; SVG through zui's icons.
fn decode(gpa: std.mem.Allocator, e: *Entry, im: nbm.Output.Image) error{OutOfMemory}!void {
    e.tried = true;
    if (im.mime == .svg) {
        e.vector = zui.icons.fromSvg(gpa, im.data, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                e.why = "(an SVG image swala can't draw)";
                return;
            },
        };
        const icon = e.vector.?.icon;
        e.size = .{ .w = @intFromFloat(@min(@max(icon.width, 1), 4096)), .h = @intFromFloat(@min(@max(icon.height, 1), 4096)) };
        return;
    }
    const dec = std.base64.standard.decoderWithIgnore(" \r\n");
    const bytes = try gpa.alloc(u8, dec.calcSizeUpperBound(im.data.len));
    defer gpa.free(bytes);
    const failed = "(an image that couldn't be read)";
    const n = dec.decode(bytes, im.data) catch {
        e.why = failed;
        e.size = null;
        return;
    };
    const got = (if (im.mime == .png)
        zui.media.png.decode(gpa, bytes[0..n], .{ .max_pixels = max_pixels })
    else
        zui.media.jpeg.decode(gpa, bytes[0..n], .{ .max_pixels = max_pixels })) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            e.why = failed;
            e.size = null;
            return;
        },
    };
    e.pixels = got;
    e.size = .{ .w = got.width, .h = got.height };
}

/// Cell `c`'s outputs drawn in `r`; `clip`: the part of the window in
/// view, outside which nothing is drawn or decoded.
pub fn draw(v: *const View, f: *zui.Ui.Frame, cache: *Cache, c: *const nbm.Cell, index: usize, r: Rect, clip: Rect) !void {
    if (c.kind != .code or c.outputs.items.len == 0) return;
    const gpa = v.editor.gpa;
    const l = Look.of(v, f);
    const colors = f.theme.colors;
    const term = tcolors.forUi(f.theme);
    var y = r.y + l.pad;
    for (c.outputs.items, 0..) |*o, k| {
        const h = try outputHeight(gpa, f, cache, o, l, r.w);
        defer y += h + l.pad;
        if (y > clip.y + clip.h or y + h < clip.y) continue;
        const e = try cache.of(gpa, o);
        const box: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = h };
        const what: []const u8 = switch (o.kind) {
            .stream => o.name,
            .@"error" => "error",
            .execute_result => "result",
            .display_data => "display",
            .unknown => "unknown",
        };
        const label = try std.fmt.allocPrint(f.arena, "Output {d} of cell {d}: {s}", .{ k + 1, index + 1, what });
        if (o.image) |im| {
            if (e.size != null and !e.tried) try decode(gpa, e, im);
            if (e.size) |s| {
                const ir = imageRect(f, s.w, s.h, r.w);
                const at: Rect = .{ .x = r.x, .y = y, .w = ir.w, .h = ir.h };
                const alt = if (o.text.len > 0) try plainText(f.arena, o.text) else try std.fmt.allocPrint(f.arena, "{s} image, {d} by {d}", .{ @tagName(im.mime), s.w, s.h });
                try f.describe(.{ .role = .image, .label = try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ label, alt }), .bounds = at });
                if (e.pixels) |px| {
                    try zui.widgets.image(f, at, .{ .pixels = px.pixels, .width = px.width, .height = px.height }, .{});
                } else if (e.vector) |vec| try zui.widgets.icon(f, at, vec.icon, .{});
                continue;
            }
            const why = e.why orelse "";
            try f.describe(.{ .role = .document, .label = label, .value = why, .bounds = box, .read_only = true });
            try line(v, f, l, r.x, y, clip, why, colors.text_muted, null, term);
            continue;
        }
        const stderr = o.kind == .@"error" or (o.kind == .stream and std.mem.eql(u8, o.name, "stderr"));
        const bg: ?zui.Color = if (stderr) colors.invalid.fade(0.12) else null;
        if (bg) |b| try f.draw(.{ .rect = .{ .bounds = box, .color = b, .radius = .all(@round(2 * f.scale)) } });
        const value = try plainText(f.arena, o.text);
        try f.describe(.{ .role = .document, .label = label, .value = value, .bounds = box, .read_only = true, .multiline = true });
        // From the first line in view.
        const shown = @min(e.lines, max_lines);
        const first: usize = if (clip.y > y) @min(@as(usize, @intFromFloat(@floor((clip.y - y) / l.row))), shown) else 0;
        var it = std.mem.splitScalar(u8, o.text, '\n');
        // Colors carry from line to line, as in a terminal: those above
        // the view still count.
        var pen: ansi.Pen = .{};
        for (0..first) |_| ansi.carry(it.next() orelse "", &pen);
        var n = first;
        var line_y = y + @as(f32, @floatFromInt(first)) * l.row;
        while (n < shown and line_y <= clip.y + clip.h) : (n += 1) {
            const raw = it.next() orelse break;
            try lineIn(v, f, l, r.x, line_y, clip, raw, colors.text, bg, term, &pen);
            line_y += l.row;
        }
        if (n < shown) continue;
        if (e.lines > max_lines) {
            try line(v, f, l, r.x, line_y, clip, try std.fmt.allocPrint(f.arena, "(… {d} more lines)", .{e.lines - max_lines}), colors.text_muted, bg, term);
            line_y += l.row;
        }
        if (note(o)) |t| try line(v, f, l, r.x, line_y, clip, t, colors.text_muted, bg, term);
    }
}

/// One line of output at `y`, its ANSI colors raised on what's under it.
fn line(v: *const View, f: *zui.Ui.Frame, l: Look, x: f32, y: f32, clip: Rect, raw: []const u8, fg: zui.Color, under: ?zui.Color, term: tcolors.Colors) !void {
    var pen: ansi.Pen = .{};
    return lineIn(v, f, l, x, y, clip, raw, fg, under, term, &pen);
}

/// `line` in `pen`, left as the line ends.
fn lineIn(v: *const View, f: *zui.Ui.Frame, l: Look, x: f32, y: f32, clip: Rect, raw: []const u8, fg: zui.Color, under: ?zui.Color, term: tcolors.Colors, pen: *ansi.Pen) !void {
    if (raw.len == 0) return;
    const parsed = try ansi.lineWith(f.arena, raw, pen);
    if (parsed.text.len == 0) return;
    const page = f.theme.colors.background;
    const back = if (under) |u| page.mix(u, @as(f32, @floatFromInt(u.a)) / 255) else page;
    const min: f32 = if (f.theme.level == .aaa) 7 else 4.5;
    const run = try f.textRun(v.faces, parsed.text, l.size, .ltr);
    var spans: std.ArrayList(zui.text.run.Colored) = try .initCapacity(f.arena, parsed.spans.len);
    for (parsed.spans) |s| {
        var behind = back;
        if (s.bg) |b| {
            behind = colorOf(b, term);
            const x0 = x + xAt(run, s.start);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x0, .y = y, .w = x + xAt(run, s.end) - x0, .h = l.row }, .color = behind } });
        }
        const c = if (s.fg) |c| colorOf(c, term) else fg;
        spans.appendAssumeCapacity(.{ .start = s.start, .end = s.end, .color = raised(c, behind, min) });
    }
    try zui.text.run.drawColored(&f.list, f.arena, run, x, y + l.ascent, raised(fg, back, min), spans.items, clip.x, clip.x + clip.w);
}

/// Where byte `at` starts in `run` (left to right: glyphs in byte
/// order, found by halving).
fn xAt(run: *const zui.text.run.Run, at: u32) f32 {
    const k = std.sort.lowerBound(zui.text.run.Glyph, run.glyphs, at, struct {
        fn order(want: u32, g: zui.text.run.Glyph) std.math.Order {
            return std.math.order(want, g.byte);
        }
    }.order);
    return if (k < run.glyphs.len) run.glyphs[k].x else run.width;
}

fn colorOf(c: ansi.Color, term: tcolors.Colors) zui.Color {
    return switch (c) {
        .index => |i| if (i < 16) term.ansi[i] else .hex(ansi.rgbOf(i)),
        .rgb => |rgb| .hex(rgb),
    };
}

const testing = std.testing;

test "notebook outputs (#322): what a screen reader gets is the text without escapes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("red\nplain", try plainText(arena.allocator(), "\x1b[31mred\x1b[0m\nplain"));
}
