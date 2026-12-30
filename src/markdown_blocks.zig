// SPDX-License-Identifier: MIT

//! Markdown's blocks (`markdown.zig`) drawn in a rectangle that isn't a
//! document's view: a plugin's README in its details (#360), a language
//! server's hover in its card (#367). Headings, paragraphs, list items,
//! code blocks, rules; an image is its alt text, a table row a line of
//! its cells. The Markdown preview (`view/markdown_preview.zig`) is the
//! whole renderer, tied to a document; this is the small one. Code
//! blocks in their language's colors (#401: the fence's info string,
//! else `Colors.language`), parsed once and kept (`Cache`).
//! CommonMark: https://spec.commonmark.org/

const std = @import("std");
const zui = @import("zui");
const md = @import("markdown.zig");
const highlight = @import("syntax/highlight.zig");
const languages = @import("syntax/languages.zig");
const theme_mod = @import("theme.zig");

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
    /// Code blocks colored by their language (#401); null: one color.
    colors: ?Colors = null,
    /// The text can be selected (each block a Tab stop); false: only its
    /// links are (a long page read by keyboard, #586).
    selectable: bool = true,
};

/// What code blocks are colored with.
pub const Colors = struct {
    gpa: std.mem.Allocator,
    set: *highlight.Set,
    cache: *Cache,
    /// A block whose fence names no language: a hover's signature is in
    /// the file's.
    language: ?*const languages.Language = null,
};

/// `text` with each tab as spaces to the next multiple of 4 columns:
/// labels draw a tab as nothing (#631).
pub fn expandTabs(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len + 16);
    var col: usize = 0;
    for (text) |c| switch (c) {
        '\t' => {
            const n = 4 - col % 4;
            try out.appendNTimes(a, ' ', n);
            col += n;
        },
        '\n' => {
            try out.append(a, c);
            col = 0;
        },
        else => {
            try out.append(a, c);
            // A column per code point (a character's continuation bytes
            // aren't).
            if (c & 0xC0 != 0x80) col += 1;
        },
    };
    return out.items;
}

/// The language a code block is colored in: its fence's, else the
/// file's (`fallback`) when it names none or only rustdoc's attributes
/// (rust-analyzer's docs: ```` ```no_run ````, #631); a name swala has no
/// language for (`text`, `console`) stays plain.
pub fn codeLanguage(lang: []const u8, fallback: ?*const languages.Language) ?*const languages.Language {
    if (lang.len == 0) return fallback;
    const rustdoc = [_][]const u8{ "ignore", "no_run", "should_panic", "compile_fail", "test_harness", "standalone_crate" };
    for (rustdoc) |r| if (std.mem.eql(u8, lang, r)) return fallback;
    if (std.mem.startsWith(u8, lang, "edition20")) return fallback;
    return languages.byName(lang);
}

/// Code blocks' spans by their text and language, so a card or README
/// shown frame after frame is parsed once; dropped when the theme's
/// styles change (`Set.generation`). Past `max`, the first `max` stay
/// and each further block is parsed again into `overflow`, its spans
/// good until the next call.
// ponytail: a README of more than `max` code blocks parses the rest
// each frame; an LRU keyed by what's in view when that shows up.
pub const Cache = struct {
    entries: std.ArrayList(Entry) = .empty,
    generation: u32 = 0,
    overflow: []zui.widgets.RichSpan = &.{},

    pub const max = 32;
    const Entry = struct { key: u64, spans: []zui.widgets.RichSpan };

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        c.clear(gpa);
        c.entries.deinit(gpa);
    }

    fn clear(c: *Cache, gpa: std.mem.Allocator) void {
        for (c.entries.items) |e| gpa.free(e.spans);
        c.entries.clearRetainingCapacity();
        gpa.free(c.overflow);
        c.overflow = &.{};
    }
};

/// `text`'s spans in `l`'s colors, kept in `cache` (in `gpa`); none when
/// `l` is null or has no grammar.
pub fn codeSpans(gpa: std.mem.Allocator, set: *highlight.Set, cache: *Cache, l: ?*const languages.Language, text: []const u8) error{OutOfMemory}![]const zui.widgets.RichSpan {
    const lang = l orelse return &.{};
    // ponytail: a block past 64 KiB isn't colored (parsed on the frame).
    if (text.len > 64 << 10 or text.len > std.math.maxInt(u32)) return &.{};
    if (cache.generation != set.generation) {
        cache.clear(gpa);
        cache.generation = set.generation;
    }
    var h = std.hash.Wyhash.init(@intFromPtr(lang));
    h.update(text);
    const key = h.final();
    for (cache.entries.items) |e| if (e.key == key) return e.spans;
    var spans: std.ArrayList(highlight.Span) = .empty;
    defer spans.deinit(gpa);
    try set.snippet(gpa, lang, text, &spans);
    var n: usize = 0;
    for (spans.items) |sp| n += @intFromBool(set.theme.style(sp.style) != null);
    const out = try gpa.alloc(zui.widgets.RichSpan, n);
    errdefer gpa.free(out);
    n = 0;
    for (spans.items) |sp| {
        const st = set.theme.style(sp.style) orelse continue;
        out[n] = .{ .start = @intCast(sp.start), .end = @intCast(sp.end), .color = st.color, .style = .{ .bold = st.bold, .italic = st.italic } };
        n += 1;
    }
    if (cache.entries.items.len >= Cache.max) {
        gpa.free(cache.overflow);
        cache.overflow = out;
        return out;
    }
    try cache.entries.append(gpa, .{ .key = key, .spans = out });
    return out;
}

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
        // A heading apart from what's above it (#586).
        if (b.kind == .heading and i > 0) y += @round(8 * sc);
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
            .code => blk: {
                const code = try expandTabs(f.arena, std.mem.trimEnd(u8, b.body.text, "\n"));
                const cs = opts.colors orelse break :blk .{ code, &[_]ws.RichSpan{} };
                const l = codeLanguage(b.lang, cs.language);
                break :blk .{ code, try codeSpans(cs.gpa, cs.set, cs.cache, l, code) };
            },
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
            // Headings (with their level) and items as screen readers
            // walk them.
            const node: ?zui.semantics.Role = switch (b.kind) {
                .heading => .heading,
                .item => .list_item,
                else => null,
            };
            if (node) |role| try f.beginNode(.{
                .role = role,
                .label = text,
                .level = if (role == .heading) b.level else 0,
                .bounds = .{ .x = x, .y = y, .w = width, .h = h },
            });
            defer if (node != null) f.endNode();
            if (b.kind == .item) try ws.labelDraw(f, .{ .x = x + left - indent, .y = y, .w = indent, .h = @round(size * 1.5 * sc) }, b.marker, .{ .color = c.text_muted });
            const r = try ws.richLabel(f, @src(), .{ .x = x + left + pad, .y = y + pad, .w = tw - 2 * pad, .h = h - 2 * pad }, text, spans, .{ .size = size, .key = opts.key *% 4099 +% i, .selectable = opts.selectable });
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

test "a code block in its language's colors (#401): spans from its grammar, kept; one swala has no grammar for stays plain" {
    const gpa = std.testing.allocator;
    var set = highlight.Set.init(gpa, &theme_mod.Theme.dark);
    defer set.deinit();
    var cache: Cache = .{};
    defer cache.deinit(gpa);
    const code = "const x: u32 = 1; // one";
    const spans = try codeSpans(gpa, &set, &cache, languages.byName("zig"), code);
    var colors: std.ArrayList(zui.Color) = .empty;
    defer colors.deinit(gpa);
    for (spans) |sp| if (sp.color) |c| {
        for (colors.items) |k| {
            if (std.meta.eql(k, c)) break;
        } else try colors.append(gpa, c);
    };
    try std.testing.expect(colors.items.len >= 2);
    // Asked again: the same spans, not parsed again.
    try std.testing.expectEqual(spans.ptr, (try codeSpans(gpa, &set, &cache, languages.byName("zig"), code)).ptr);
    try std.testing.expectEqual(0, (try codeSpans(gpa, &set, &cache, languages.byName("cobol"), code)).len);
}

test "codeSpans (#481 review): past the cache's size the first blocks stay cached; a restyle drops them" {
    const gpa = std.testing.allocator;
    var set = highlight.Set.init(gpa, &theme_mod.Theme.dark);
    defer set.deinit();
    var cache: Cache = .{};
    defer cache.deinit(gpa);
    const zig = languages.byName("zig");
    var bufs: [Cache.max + 2][32]u8 = undefined;
    var firsts: [Cache.max + 2][*]const zui.widgets.RichSpan = undefined;
    for (&bufs, &firsts, 0..) |*b, *p, i| p.* = (try codeSpans(gpa, &set, &cache, zig, try std.fmt.bufPrint(b, "const x{d} = 1;", .{i}))).ptr;
    // Asked again, the first one is still the same spans.
    try std.testing.expectEqual(firsts[0], (try codeSpans(gpa, &set, &cache, zig, "const x0 = 1;")).ptr);
    try std.testing.expectEqual(Cache.max, cache.entries.items.len);
    set.restyle();
    _ = try codeSpans(gpa, &set, &cache, zig, "const x0 = 1;");
    try std.testing.expectEqual(1, cache.entries.items.len);
}

test "codeLanguage (#631): the fence's language; none or rustdoc's attributes the file's; text plain" {
    const zig = languages.byName("zig");
    const json = languages.byName("json");
    try std.testing.expectEqual(json, codeLanguage("json", zig));
    try std.testing.expectEqual(zig, codeLanguage("", zig));
    try std.testing.expectEqual(zig, codeLanguage("no_run", zig));
    try std.testing.expectEqual(zig, codeLanguage("edition2021", zig));
    try std.testing.expectEqual(null, codeLanguage("text", zig));
    try std.testing.expectEqual(null, codeLanguage("console", zig));
}

test "expandTabs (#631): to the next multiple of 4 columns, per line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a   b\n    c\n        d\nab  é   x", try expandTabs(arena.allocator(), "a\tb\n\tc\n\t\td\nab\té\tx"));
    try std.testing.expectEqualStrings("plain", try expandTabs(arena.allocator(), "plain"));
}
