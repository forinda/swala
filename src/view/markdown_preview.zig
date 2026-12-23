// SPDX-License-Identifier: MIT

//! The Markdown preview (#211): a Markdown file drawn as a document, in an
//! editor group's place, as VS Code's (Ctrl+K V beside the text, Ctrl+Shift+V
//! in its place) and Zed's. The blocks come from `markdown.zig`, parsed
//! again only when the text changes (`Buffer.changes`); each is laid out
//! with zui's rich labels in the theme's colors, so high contrast and the
//! syntax colors follow.
//!
//! It scrolls with the text: when the text beside it (a group showing the
//! same file) scrolls, the block at its top line goes to the preview's
//! top. A click on a block puts the text's caret on its first line; a
//! link opens: `http`, `https` and `mailto` through the desktop, `#anchor`
//! scrolls to that heading, anything else a file beside the document,
//! opened in swala. Images are local files only (PNG, JPEG, GIF's first
//! frame, SVG), read and decoded once, `max_image_bytes` and
//! `max_image_pixels` at most; remote ones show their alt text, so nothing
//! is fetched. HTML is shown as text.
// ponytail: code blocks are plain monospace, not colored by their fence's
// language (the highlighter works on a document's tree, not a snippet);
// strikethrough is drawn muted (zui's rich labels have no line through
// text); headings are labels described "Heading N" (zui has no heading
// role). Every block's height is measured each frame the width or text
// changes, not virtualized past that.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const md = @import("../markdown.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Editor = @import("../Editor.zig");
const Rect = zui.DrawList.Rect;

/// Image files read, at most.
pub const max_image_bytes = 16 << 20;
/// Image pixels decoded, at most.
pub const max_image_pixels = 4096 * 4096;

pub const Preview = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// What `blocks` were parsed from.
    editor: ?*const Editor = null,
    changes: usize = std.math.maxInt(usize),
    blocks: []const md.Block = &.{},
    /// Each block's top, from the document's top, and the whole height;
    /// at `width`.
    tops: []f32 = &.{},
    height: f32 = 0,
    width: f32 = -1,
    scale: f32 = 0,
    /// The text's top line the preview last followed.
    synced: ?u32 = null,
    /// Images by path: decoded, or null for one that couldn't be.
    images: std.StringHashMapUnmanaged(?zui.widgets.Pixels) = .empty,
    gpa: ?std.mem.Allocator = null,

    pub fn deinit(p: *Preview) void {
        if (p.gpa) |gpa| {
            var it = p.images.iterator();
            while (it.next()) |e| {
                gpa.free(e.key_ptr.*);
                if (e.value_ptr.*) |px| gpa.free(px.pixels);
            }
            p.images.deinit(gpa);
        }
        p.arena.deinit();
        p.* = .{};
    }
};

/// What a frame of the preview asked for.
pub const Asked = union(enum) {
    /// The text's caret to this line (a click on its block).
    line: u32,
    /// A file to open (a relative link), its path joined to the document's.
    open: []const u8,
};

/// The blocks of the shown document, parsed again if it changed.
fn parsed(v: *View) ![]const md.Block {
    const p = &v.md_preview;
    if (p.editor == v.editor and p.changes == v.editor.buffer.changes) return p.blocks;
    _ = p.arena.reset(.retain_capacity);
    const a = p.arena.allocator();
    const text = try v.editor.text(a);
    p.blocks = try md.parse(a, text);
    p.tops = try a.alloc(f32, p.blocks.len);
    p.editor = v.editor;
    p.changes = v.editor.buffer.changes;
    p.width = -1;
    p.synced = null;
    return p.blocks;
}

const Look = struct {
    pad: f32,
    gap: f32,
    indent: f32,
    body: f32,
    code_pad: f32,

    fn of(f: *zui.Ui.Frame) Look {
        const s = f.scale;
        return .{
            .pad = @round(f.theme.spacing.lg * s),
            .gap = @round(f.theme.spacing.md * s),
            .indent = @round(24 * s),
            .body = f.theme.text_sizes.body,
            .code_pad = @round(f.theme.spacing.sm * s),
        };
    }

    /// A heading's text size (unscaled), GitHub's scale.
    fn headingSize(l: Look, level: u8) f32 {
        const k = [_]f32{ 2, 1.5, 1.25, 1, 0.875, 0.85 };
        return l.body * k[@min(@max(level, 1), 6) - 1];
    }

    /// Where a block's text starts, from the content's left.
    fn left(l: Look, b: md.Block) f32 {
        var x = @as(f32, @floatFromInt(b.quote)) * l.indent;
        if (b.kind == .item) x += @as(f32, @floatFromInt(b.level + 1)) * l.indent;
        return x;
    }
};

/// zui's spans for a block's text: styles, links in the theme's link
/// color, code in its literal color, strikethrough muted.
fn spansOf(f: *zui.Ui.Frame, in: md.Inline, all_bold: bool) ![]zui.widgets.RichSpan {
    const out = try f.arena.alloc(zui.widgets.RichSpan, in.spans.len + @intFromBool(all_bold));
    if (all_bold) out[0] = .{ .start = 0, .end = @intCast(in.text.len), .style = .{ .bold = true } };
    const off = @intFromBool(all_bold);
    for (in.spans, out[off..]) |s, *o| {
        o.* = .{ .start = s.start, .end = s.end, .style = .{ .bold = s.style.bold or all_bold, .italic = s.style.italic }, .link = s.link };
        if (s.style.code) o.color = f.theme.syntax.get(.literal).color;
        if (s.style.strike) o.color = f.theme.colors.text_muted;
    }
    return out;
}

fn textHeight(f: *zui.Ui.Frame, in: md.Inline, size: f32, w: f32, bold: bool) !f32 {
    const c = try zui.widgets.richLabelContent(f, in.text, try spansOf(f, in, bold), .{ .size = size });
    return @max(c.height(c.ctx, w), 1);
}

fn codeHeight(f: *zui.Ui.Frame, v: *const View, text: []const u8) f32 {
    const m = zui.text.lineMetrics(v.faces[0].font, f.theme.text_sizes.body * f.scale);
    const lines = std.mem.count(u8, text, "\n") + 1;
    return @ceil(m.height) * @as(f32, @floatFromInt(lines));
}

/// Columns of a table starting at block `i`: its rows' most cells.
fn columnsAt(blocks: []const md.Block, i: usize) usize {
    var n: usize = 1;
    var k = i;
    while (k < blocks.len and blocks[k].kind == .table_row and (k == i or !blocks[k].header)) : (k += 1) n = @max(n, blocks[k].cells.len);
    return n;
}

fn tableStart(blocks: []const md.Block, i: usize) usize {
    var k = i;
    while (k > 0 and !blocks[k].header and blocks[k - 1].kind == .table_row) k -= 1;
    return k;
}

/// Each block's height at `w`, the content's width.
fn blockHeight(f: *zui.Ui.Frame, v: *View, l: Look, blocks: []const md.Block, i: usize, w: f32) !f32 {
    const b = blocks[i];
    const tw = @max(w - l.left(b), 8);
    return switch (b.kind) {
        .heading => try textHeight(f, b.body, l.headingSize(b.level), tw, true) + if (b.level <= 2) l.code_pad else 0,
        .paragraph, .item => try textHeight(f, b.body, l.body, tw, false),
        .code => codeHeight(f, v, b.body.text) + 2 * l.code_pad,
        .rule => @round(2 * f.scale),
        .image => blk: {
            if (try imageOf(v, b.src)) |px| {
                const iw: f32 = @floatFromInt(px.width);
                const ih: f32 = @floatFromInt(px.height);
                const shown_w = @min(iw * f.scale, tw);
                break :blk ih * shown_w / iw;
            }
            break :blk try textHeight(f, .{ .text = altOf(b) }, l.body, tw, false);
        },
        .table_row => blk: {
            const cols = columnsAt(blocks, tableStart(blocks, i));
            const cw = tw / @as(f32, @floatFromInt(cols));
            var h: f32 = 1;
            for (b.cells) |c| h = @max(h, try textHeight(f, c, l.body, @max(cw - 2 * l.code_pad, 8), b.header));
            break :blk h + 2 * l.code_pad;
        },
    };
}

fn altOf(b: md.Block) []const u8 {
    return if (b.body.text.len > 0) b.body.text else "Image";
}

/// Space after block `i`: none between a table's rows or a list's items.
fn gapAfter(l: Look, blocks: []const md.Block, i: usize) f32 {
    if (i + 1 >= blocks.len) return 0;
    const a = blocks[i].kind;
    const b = blocks[i + 1].kind;
    if (a == .table_row and b == .table_row and !blocks[i + 1].header) return 0;
    if (a == .item and b == .item) return @round(l.gap / 3);
    return l.gap;
}

fn layout(f: *zui.Ui.Frame, v: *View, l: Look, w: f32) !void {
    const p = &v.md_preview;
    if (p.width == w and p.scale == f.scale) return;
    var y: f32 = 0;
    for (p.blocks, 0..) |_, i| {
        p.tops[i] = y;
        y += try blockHeight(f, v, l, p.blocks, i, w) + gapAfter(l, p.blocks, i);
    }
    p.height = y;
    p.width = w;
    p.scale = f.scale;
}

/// A local image, read and decoded once; null for a remote one or one
/// that can't be.
fn imageOf(v: *View, src: []const u8) !?zui.widgets.Pixels {
    const p = &v.md_preview;
    const gpa = v.editor.gpa;
    p.gpa = gpa;
    if (src.len == 0 or std.mem.indexOf(u8, src, "://") != null or std.mem.startsWith(u8, src, "data:")) return null;
    const path = try pathBeside(v, gpa, src) orelse return null;
    const got = try p.images.getOrPut(gpa, path);
    if (got.found_existing) {
        gpa.free(path);
        return got.value_ptr.*;
    }
    got.value_ptr.* = decode(gpa, path);
    return got.value_ptr.*;
}

fn decode(gpa: std.mem.Allocator, path: []const u8) ?zui.widgets.Pixels {
    const bytes = readRegular(gpa, path, max_image_bytes) orelse return null;
    defer gpa.free(bytes);
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return null; // drawn as paths, below
    const img: zui.media.png.Image = if (std.ascii.eqlIgnoreCase(ext, ".png"))
        zui.media.png.decode(gpa, bytes, .{ .max_pixels = max_image_pixels }) catch return null
    else if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg"))
        zui.media.jpeg.decode(gpa, bytes, .{ .max_pixels = max_image_pixels }) catch return null
    else if (std.ascii.eqlIgnoreCase(ext, ".gif")) blk: {
        var anim = zui.media.gif.decode(gpa, bytes, .{ .max_pixels = max_image_pixels }) catch return null;
        defer anim.deinit(gpa);
        if (anim.frames.len == 0) return null;
        const px = gpa.dupe(u32, anim.frames[0].pixels) catch return null;
        break :blk .{ .width = anim.width, .height = anim.height, .pixels = px };
    } else return null;
    return .{ .pixels = img.pixels, .width = img.width, .height = img.height };
}

/// A regular file's bytes, at most `max`; null for anything else. Opened
/// without blocking, so a FIFO with no writer can't hang the frame, and
/// checked to be a regular file on the open handle (not a device).
// ponytail: Linux only (its syscalls); elsewhere images show their alt
// text until swala reads files without blocking there.
fn readRegular(gpa: std.mem.Allocator, path: []const u8, max: usize) ?[]u8 {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const rc = linux.open(&z, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st)) != .SUCCESS) return null;
    if (!linux.S.ISREG(st.mode) or st.size > max) return null;
    const out = gpa.alloc(u8, @intCast(st.size)) catch return null;
    var n: usize = 0;
    while (n < out.len) {
        const got = linux.read(fd, out[n..].ptr, out.len - n);
        switch (linux.errno(got)) {
            .SUCCESS => if (got == 0) break else {
                n += got;
            },
            .INTR => {},
            else => {
                gpa.free(out);
                return null;
            },
        }
    }
    return out[0..n];
}

/// `rel` beside the shown document (owned), or null: for an untitled
/// document, an absolute path, or one that leaves the project's folder
/// (the document's own folder when there's no project) by `..`.
// ponytail: a link (symlink) inside the folder can still point out of it;
// what's read is only shown, and only regular files are.
pub fn pathBeside(v: *const View, gpa: std.mem.Allocator, rel: []const u8) !?[]u8 {
    const d = v.document orelse return null;
    if (d.isUntitled() or rel.len == 0 or std.fs.path.isAbsolute(rel)) return null;
    // Without its query or fragment.
    const clean = rel[0 .. std.mem.indexOfAny(u8, rel, "?#") orelse rel.len];
    if (clean.len == 0) return null;
    const dir = std.fs.path.dirname(d.path) orelse ".";
    const path = try std.fs.path.resolve(gpa, &.{ dir, clean });
    errdefer gpa.free(path);
    // The project's folder, when it's given the way the path is
    // (both absolute or both relative); else the document's.
    const project = v.project.root;
    const base = if (project.len > 0 and std.fs.path.isAbsolute(project) == std.fs.path.isAbsolute(path)) project else dir;
    const root = try std.fs.path.resolve(gpa, &.{base});
    defer gpa.free(root);
    const inside = if (std.mem.eql(u8, root, "."))
        !std.fs.path.isAbsolute(path) and !std.mem.eql(u8, path, "..") and !std.mem.startsWith(u8, path, "../")
    else
        std.mem.startsWith(u8, path, root) and path.len > root.len and std.fs.path.isSep(path[root.len]);
    if (!inside) {
        gpa.free(path);
        return null;
    }
    return path;
}

/// Draws the preview into `page`; what a click asked for, if anything.
pub fn build(v: *View, f: *zui.Ui.Frame, page: Rect) !?Asked {
    const blocks = try parsed(v);
    const p = &v.md_preview;
    const l = Look.of(f);
    const bar = @round(8 * f.scale);
    const w = @max(page.w - 2 * l.pad - bar, 16);
    try layout(f, v, l, w);
    try f.draw(.{ .rect = .{ .bounds = page, .color = f.theme.colors.background } });

    const sid = f.id(@src(), 0);
    const sc = try f.state(zui.Scroll, sid);
    const bounds: zui.Scroll.Bounds = .{ .hit = page, .view = page, .content_w = page.w, .content_h = p.height + 2 * l.pad, .step = 3 * l.body * f.scale * 1.4, .bar = bar };
    // Following the text beside it: its top line's block at the top.
    if (textTop(v)) |top| if (p.synced != top) {
        p.synced = top;
        var y: f32 = 0;
        for (blocks, 0..) |b, i| {
            if (b.line > top) break;
            y = p.tops[i];
        }
        sc.y = y;
    };
    try sc.update(f, sid, bounds);
    try f.describe(.{ .id = sid, .role = .document, .label = "Preview", .bounds = page });
    try f.pushId(sid);
    defer f.popId();
    try sc.begin(f, page);
    var asked: ?Asked = null;
    const x0 = page.x + l.pad;
    const y0 = page.y + l.pad - @as(f32, @floatCast(sc.y));
    // Only the blocks in view.
    var i = firstAt(p.tops, @floatCast(sc.y - l.pad));
    while (i < blocks.len) : (i += 1) {
        const top = y0 + p.tops[i];
        if (top > page.y + page.h) break;
        const h = (if (i + 1 < blocks.len) p.tops[i + 1] else p.height) - p.tops[i] - gapAfter(l, blocks, i);
        if (try drawBlock(v, f, l, blocks, i, .{ .x = x0, .y = top, .w = w, .h = h })) |a| asked = a;
    }
    try sc.end(f);
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
    // An `#anchor` link: scrolled to its heading.
    if (asked) |a| if (a == .open and a.open.len > 0 and a.open[0] == '#') {
        for (blocks, 0..) |b, k| if (b.kind == .heading and std.mem.eql(u8, b.anchor, a.open[1..])) {
            sc.y = p.tops[k];
            f.redrawIn(0);
            break;
        };
        return null;
    };
    return asked;
}

/// The first block ending below `y`.
fn firstAt(tops: []const f32, y: f32) usize {
    var lo: usize = 0;
    var hi: usize = tops.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tops[mid] <= y) lo = mid + 1 else hi = mid;
    }
    return lo -| 1;
}

/// The top line of the text beside the preview: another group showing
/// the same file's text.
fn textTop(v: *const View) ?u32 {
    for (v.groups.items) |g| if (g.saved) |s| {
        if (s.editor == v.editor and !s.md_preview_shown and !s.welcome_shown and !s.about_shown and !s.settings_shown) return s.top_line;
    };
    return null;
}

fn drawBlock(v: *View, f: *zui.Ui.Frame, l: Look, blocks: []const md.Block, i: usize, r: Rect) !?Asked {
    const b = blocks[i];
    const s = f.scale;
    const c = f.theme.colors;
    // Quote bars, one per level.
    for (0..b.quote) |q| try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x + @as(f32, @floatFromInt(q)) * l.indent, .y = r.y, .w = @round(3 * s), .h = r.h + gapAfter(l, blocks, i) }, .color = c.border } });
    const x = r.x + l.left(b);
    const tw = @max(r.w - l.left(b), 8);
    // A click on the block, under its links: its line in the text.
    const id = f.id(@src(), i);
    const click = try f.interact(id, r, .{ .click = true });
    var asked: ?Asked = if (click.clicked) .{ .line = b.line } else null;
    switch (b.kind) {
        .heading => {
            const size = l.headingSize(b.level);
            var buf: [16]u8 = undefined;
            try f.beginNode(.{ .role = .group, .label = try f.arena.dupe(u8, std.fmt.bufPrint(&buf, "Heading {d}", .{b.level}) catch "Heading"), .bounds = r });
            defer f.endNode();
            if (try label(f, i, .{ .x = x, .y = r.y, .w = tw, .h = r.h }, b.body, size, true)) |a| asked = a;
            if (b.level <= 2) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = r.y + r.h - @round(s), .w = tw, .h = @round(s) }, .color = c.border } });
        },
        .paragraph => if (try label(f, i, .{ .x = x, .y = r.y, .w = tw, .h = r.h }, b.body, l.body, false)) |a| {
            asked = a;
        },
        .item => {
            try f.beginNode(.{ .role = .list_item, .label = b.body.text, .bounds = r });
            defer f.endNode();
            const mx = x - l.indent;
            if (b.task) |done| {
                const box = @round(14 * s);
                const at: Rect = .{ .x = mx + @round(4 * s), .y = r.y + @round(3 * s), .w = box, .h = box };
                try f.describe(.{ .role = .checkbox, .label = b.body.text, .bounds = at, .checkable = true, .checked = done, .read_only = true });
                try f.draw(.{ .border = .{ .bounds = at, .color = c.border, .width = @max(1, @round(s)), .radius = .all(@round(3 * s)) } });
                if (done) {
                    try f.draw(.{ .rect = .{ .bounds = at, .color = c.accent, .radius = .all(@round(3 * s)) } });
                    try zui.widgets.icon(f, at, zui.icons.lucide.check, .{ .color = c.on_accent });
                }
            } else try zui.widgets.label(f, .{ .x = mx, .y = r.y, .w = l.indent - @round(4 * s), .h = r.h }, b.marker, .{ .color = c.text_muted });
            if (try label(f, i, .{ .x = x, .y = r.y, .w = tw, .h = r.h }, b.body, l.body, false)) |a| asked = a;
        },
        .code => {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = r.y, .w = tw, .h = r.h }, .color = c.surface, .radius = .all(@round(4 * s)) } });
            const faces = f.faces;
            f.faces = v.faces;
            defer f.faces = faces;
            // In its language's colors (#331), as the hover card's.
            const spans = if (v.files) |fs| if (b.lang.len > 0) try @import("../markdown_blocks.zig").codeSpans(v.editor.gpa, fs.set, &v.code_colors, @import("../syntax/languages.zig").byName(b.lang), b.body.text) else &.{} else &.{};
            _ = try zui.widgets.richLabel(f, @src(), .{ .x = x + l.code_pad, .y = r.y + l.code_pad, .w = tw - 2 * l.code_pad, .h = r.h - 2 * l.code_pad }, b.body.text, spans, .{ .key = i, .selectable = true });
        },
        .rule => try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = r.y, .w = tw, .h = r.h }, .color = c.border } }),
        .image => {
            if (try imageOf(v, b.src)) |px| {
                const iw: f32 = @floatFromInt(px.width);
                try zui.widgets.image(f, .{ .x = x, .y = r.y, .w = @min(iw * s, tw), .h = r.h }, px, .{ .label = altOf(b) });
            } else {
                try f.describe(.{ .role = .image, .label = altOf(b), .bounds = r });
                _ = try zui.widgets.richLabel(f, @src(), .{ .x = x, .y = r.y, .w = tw, .h = r.h }, altOf(b), &.{.{ .start = 0, .end = @intCast(altOf(b).len), .style = .{ .italic = true }, .color = c.text_muted }}, .{ .key = i });
            }
        },
        .table_row => {
            const start = tableStart(blocks, i);
            const cols = columnsAt(blocks, start);
            const cw = tw / @as(f32, @floatFromInt(cols));
            if (b.header) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = r.y, .w = tw, .h = r.h }, .color = c.surface } });
            try f.beginNode(.{ .role = .row, .bounds = r });
            defer f.endNode();
            for (b.cells, 0..) |cell, k| {
                const cx = x + @as(f32, @floatFromInt(k)) * cw;
                try f.beginNode(.{ .role = if (b.header) .columnheader else .gridcell, .label = cell.text, .bounds = .{ .x = cx, .y = r.y, .w = cw, .h = r.h } });
                defer f.endNode();
                if (try label(f, i * md.max_columns + k, .{ .x = cx + l.code_pad, .y = r.y + l.code_pad, .w = cw - 2 * l.code_pad, .h = r.h - 2 * l.code_pad }, cell, l.body, b.header)) |a| asked = a;
            }
            // Its lines: below each row, and between columns.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = r.y + r.h - @max(1, @round(s)), .w = tw, .h = @max(1, @round(s)) }, .color = c.border } });
            for (1..cols) |k| try f.draw(.{ .rect = .{ .bounds = .{ .x = x + @as(f32, @floatFromInt(k)) * cw, .y = r.y, .w = @max(1, @round(s)), .h = r.h }, .color = c.border } });
        },
    }
    return asked;
}

/// A rich label of `in`; a link it followed, as asked.
fn label(f: *zui.Ui.Frame, key: usize, r: Rect, in: md.Inline, size: f32, bold: bool) !?Asked {
    const spans = try spansOf(f, in, bold);
    const res = try zui.widgets.richLabel(f, @src(), r, in.text, spans, .{ .size = size, .key = key });
    for (res.activated) |k| if (spans[k].link) |target| return try follow(f, target);
    return null;
}

/// A link followed: the desktop's for the web and mail, else a file or an
/// anchor for the preview.
fn follow(f: *zui.Ui.Frame, target: []const u8) !?Asked {
    for ([_][]const u8{ "http://", "https://", "mailto:" }) |scheme| if (std.ascii.startsWithIgnoreCase(target, scheme)) {
        _ = f.openUri(target) catch {};
        return null;
    };
    if (std.mem.indexOf(u8, target, "://") != null or std.mem.indexOfScalar(u8, target, ':') != null and target[0] != '#') return null;
    return .{ .open = target };
}
