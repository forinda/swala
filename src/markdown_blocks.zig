// SPDX-License-Identifier: MIT

//! Markdown's blocks (`markdown.zig`) drawn in a rectangle that isn't a
//! document's view: a plugin's README in its details (#360), a language
//! server's hover in its card (#367). Headings, paragraphs, list items,
//! code blocks, rules; an image is its alt text, a table row a line of
//! its cells. The Markdown preview (`view/markdown_preview.zig`) is the
//! whole renderer, tied to a document; this is the small one.
//! CommonMark: https://spec.commonmark.org/

const std = @import("std");
const zui = @import("zui");
const md = @import("markdown.zig");

const Rect = zui.DrawList.Rect;

/// How blocks are drawn.
pub const Options = struct {
    /// The fonts of code blocks and inline code (the editor's); null:
    /// the frame's.
    code_faces: ?[]const zui.text.Face = null,
    /// A leading code block is a signature (a hover's): drawn without
    /// its box, a rule under it when more follows.
    signature: bool = false,
    /// Tells apart the labels of two calls in one frame.
    key: u64 = 0,
    /// Set to the first label's id (to focus it).
    first: ?*zui.Id = null,
};

/// The height `blocks` take `width` wide, as `draw` lays them out.
pub fn height(f: *zui.Ui.Frame, blocks: []const md.Block, width: f32, opts: Options) !f32 {
    return try walk(f, blocks, 0, 0, width, opts, false);
}

/// `blocks` drawn from `x`, `y`, `width` wide; http and https links
/// opened by the desktop. Where the next thing goes.
// ponytail: no images, table grid or syntax colors in code; links to
// other files not followed. The preview has them.
pub fn draw(f: *zui.Ui.Frame, blocks: []const md.Block, x: f32, y: f32, width: f32, opts: Options) !f32 {
    return try walk(f, blocks, x, y, width, opts, true);
}

fn walk(f: *zui.Ui.Frame, blocks: []const md.Block, x: f32, y_in: f32, width: f32, opts: Options, comptime paint: bool) !f32 {
    const ws = zui.widgets;
    const sc = f.scale;
    const c = f.theme.colors;
    var y = y_in;
    const indent = @round(18 * sc);
    const rule_h = @round(14 * sc);
    for (blocks, 0..) |b, i| {
        const lead = opts.signature and i == 0 and b.kind == .code;
        const size: f32 = switch (b.kind) {
            .heading => if (b.level <= 1) f.theme.text_sizes.title else if (b.level == 2) f.theme.text_sizes.heading * 1.1 else f.theme.text_sizes.heading,
            else => f.theme.text_sizes.body,
        };
        const left: f32 = if (b.kind == .item) indent * @as(f32, @floatFromInt(b.level + 1)) else 0;
        const tw = @max(8, width - left);
        const text: []const u8, const spans = switch (b.kind) {
            .image => .{ b.body.text, &[_]ws.RichSpan{} },
            .table_row => blk: {
                var cells: std.ArrayList(u8) = .empty;
                for (b.cells, 0..) |cell, k| {
                    if (k > 0) try cells.appendSlice(f.arena, " · ");
                    try cells.appendSlice(f.arena, cell.text);
                }
                break :blk .{ cells.items, &[_]ws.RichSpan{} };
            },
            .rule => {
                if (paint) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y + @round(6 * sc), .w = width, .h = @max(1, @round(sc)) }, .color = c.border } });
                y += rule_h;
                continue;
            },
            .code => .{ std.mem.trimEnd(u8, b.body.text, "\n"), &[_]ws.RichSpan{} },
            else => .{ b.body.text, try spansOf(f, b.body, b.kind == .heading) },
        };
        // Code in the code fonts.
        const faces = f.faces;
        defer f.faces = faces;
        if (b.kind == .code) if (opts.code_faces) |cf| {
            f.faces = cf;
        };
        const content = try ws.richLabelContent(f, text, spans, .{ .size = size });
        const pad: f32 = if (b.kind == .code and !lead) @round(8 * sc) else 0;
        const h = @max(content.height(content.ctx, tw - 2 * pad), 1) + 2 * pad;
        if (paint) {
            if (b.kind == .code and !lead) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = width, .h = h }, .color = c.surface, .radius = .all(@round(4 * sc)) } });
            if (b.kind == .item) try ws.label(f, .{ .x = x + left - indent, .y = y, .w = indent, .h = @round(size * 1.5 * sc) }, b.marker, .{ .color = c.text_muted });
            const r = try ws.richLabel(f, @src(), .{ .x = x + left + pad, .y = y + pad, .w = tw - 2 * pad, .h = h - 2 * pad }, text, spans, .{ .size = size, .key = opts.key *% 4099 +% i, .selectable = true });
            if (opts.first) |first| if (first.* == .none) {
                first.* = r.id;
            };
            for (r.activated) |k| if (k < spans.len) if (spans[k].link) |target| {
                if (std.ascii.startsWithIgnoreCase(target, "https://") or std.ascii.startsWithIgnoreCase(target, "http://")) _ = f.openUri(target) catch {};
            };
        }
        y += h + @round((if (b.kind == .item) @as(f32, 4) else 10) * sc);
        // A signature apart from what's said about it.
        if (lead and blocks.len > 1) {
            if (paint) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y - @round(4 * sc), .w = width, .h = @max(1, @round(sc)) }, .color = c.border } });
            y += @round(6 * sc);
        }
    }
    // The last block's gap isn't the content's.
    if (blocks.len > 0) y -= @round(10 * sc);
    return @max(y, y_in);
}

/// Rich-label spans of `in`: bold, italic, inline code in the literal
/// color, struck text muted, links.
fn spansOf(f: *zui.Ui.Frame, in: md.Inline, all_bold: bool) ![]zui.widgets.RichSpan {
    const out = try f.arena.alloc(zui.widgets.RichSpan, in.spans.len + @intFromBool(all_bold));
    if (all_bold) out[0] = .{ .start = 0, .end = @intCast(in.text.len), .style = .{ .bold = true } };
    const off = @intFromBool(all_bold);
    for (in.spans, out[off..]) |sp, *o| {
        o.* = .{ .start = sp.start, .end = sp.end, .style = .{ .bold = sp.style.bold or all_bold, .italic = sp.style.italic }, .link = sp.link };
        if (sp.style.code) o.color = f.theme.syntax.get(.literal).color;
        if (sp.style.strike) o.color = f.theme.colors.text_muted;
    }
    return out;
}
