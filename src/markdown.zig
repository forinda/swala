// SPDX-License-Identifier: MIT

//! Markdown for the preview (#211): a document's blocks (headings,
//! paragraphs, fenced code, list items, block quotes, GFM tables, rules,
//! images on a line of their own), each with its source line and its
//! text with the markers taken out and the styles as spans (emphasis,
//! strong, strikethrough, code, links). CommonMark's and GFM's common
//! cases: https://spec.commonmark.org/0.31.2/ and https://github.github.com/gfm/
//!
//! Untrusted text: everything is bounded (`max_blocks`, `max_depth`,
//! `max_columns`), nothing recurses past `max_depth`, and HTML is text.
// ponytail: a line-based subset, not CommonMark's full algorithm: no
// indented code blocks, no reference links, no lazy continuation inside
// quotes, emphasis paired left to right (not by the delimiter-run rules);
// a parser per change, not tree-sitter's tree (the preview's spans need
// the inline text with markers removed, which the tree doesn't give).

const std = @import("std");

/// Blocks kept, at most: the rest of a document isn't shown.
pub const max_blocks = 20_000;
/// Nesting kept, at most: lists, quotes and inline styles.
pub const max_depth = 8;
/// A table's columns, at most.
pub const max_columns = 64;

pub const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    code: bool = false,
};

/// A run of a block's text and how it's drawn.
pub const Span = struct {
    start: u32,
    end: u32,
    style: Style = .{},
    /// The link's target, as written.
    link: ?[]const u8 = null,
};

/// Text with its spans.
pub const Inline = struct {
    text: []const u8 = "",
    spans: []const Span = &.{},
};

pub const Kind = enum { heading, paragraph, code, item, table_row, rule, image };

pub const Block = struct {
    kind: Kind,
    /// Its first line in the source, from 0.
    line: u32,
    /// A heading's level (1-6); a list item's depth (0 outermost).
    level: u8 = 0,
    /// Block quotes it is inside.
    quote: u8 = 0,
    /// Headings, paragraphs, items: the text; code: its lines as written.
    body: Inline = .{},
    /// A list item's marker as drawn: "•", "3.".
    marker: []const u8 = "",
    /// A task list item: checked or not.
    task: ?bool = null,
    /// A fenced code block's language, as its info string names it.
    lang: []const u8 = "",
    /// A table row's cells; `header` for the first row.
    cells: []const Inline = &.{},
    header: bool = false,
    /// An image: its alt text is `body.text`.
    src: []const u8 = "",
    /// A heading's anchor (`#getting-started`), GitHub's slug.
    anchor: []const u8 = "",
};

/// The blocks of `text`, in `a`.
pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const Block {
    var p: Parser = .{ .a = a };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r"));
    var i: usize = 0;
    while (i < lines.items.len and p.blocks.items.len < max_blocks) : (i += 1) {
        const n: u32 = @intCast(@min(i, std.math.maxInt(u32)));
        var q: u8 = 0;
        const line = unquote(lines.items[i], &q);
        if (p.fence) |*fc| {
            const t = std.mem.trimStart(u8, line, " ");
            if (q == fc.quote and leading(line) < 4 and isFence(t, fc.char, fc.len)) {
                try p.endFence();
            } else {
                if (fc.body.items.len > 0) try fc.body.append(a, '\n');
                // The opener's indentation taken off each line (CommonMark 4.5).
                var k: usize = 0;
                while (k < fc.indent and k < line.len and line[k] == ' ') k += 1;
                try fc.body.appendSlice(a, line[k..]);
            }
            continue;
        }
        const indent = leading(line);
        const t = std.mem.trim(u8, line, " \t");
        if (q != p.open_quote) try p.flush();
        p.open_quote = q;
        if (t.len == 0) {
            try p.flush();
            continue;
        }
        // Indented code (CommonMark 4.4; gopls writes Go's doc code so):
        // not inside a paragraph, nor after a list item, whose lines
        // continue it.
        // ponytail: a list item's own indented code reads as its text;
        // item content indentation when a server writes such.
        if (indent >= 4 and p.para == null and (p.blocks.items.len == 0 or p.blocks.items[p.blocks.items.len - 1].kind != .item)) {
            var body: std.ArrayList(u8) = .empty;
            var end = i;
            var j = i;
            while (j < lines.items.len) : (j += 1) {
                var qj: u8 = 0;
                const lj = unquote(lines.items[j], &qj);
                const blank = std.mem.trim(u8, lj, " \t").len == 0;
                if (qj != q or (!blank and leading(lj) < 4)) break;
                if (!blank) end = j;
            }
            for (lines.items[i .. end + 1], 0..) |raw, k| {
                var qk: u8 = 0;
                if (k > 0) try body.append(a, '\n');
                try body.appendSlice(a, dropColumns(unquote(raw, &qk), 4));
            }
            try p.add(.{ .kind = .code, .line = n, .quote = q, .body = .{ .text = body.items } });
            i = end;
            continue;
        }
        if (fenceOpen(t)) |f| {
            try p.flush();
            p.fence = .{ .char = f.char, .len = f.len, .line = n, .quote = q, .indent = indent, .lang = langOf(t[f.len..]) };
            continue;
        }
        if (atx(t)) |h| {
            try p.flush();
            try p.add(.{ .kind = .heading, .line = n, .level = h.level, .quote = q, .body = try inlineOf(a, h.text), .anchor = try slug(a, h.text) });
            continue;
        }
        if (if (p.para != null and p.para_kind == .paragraph) setext(t) else null) |level| {
            const raw = p.para.?.items;
            try p.add(.{ .kind = .heading, .line = p.para_line, .level = level, .quote = q, .body = try inlineOf(a, raw), .anchor = try slug(a, raw) });
            p.para = null;
            continue;
        }
        if (isRule(t)) {
            try p.flush();
            try p.add(.{ .kind = .rule, .line = n, .quote = q });
            continue;
        }
        if (std.mem.indexOfScalar(u8, t, '|') != null and i + 1 < lines.items.len) {
            var q2: u8 = 0;
            const next = std.mem.trim(u8, unquote(lines.items[i + 1], &q2), " \t");
            if (q2 == q and isDelimiterRow(next)) {
                try p.flush();
                try p.add(.{ .kind = .table_row, .line = n, .quote = q, .header = true, .cells = try cellsOf(a, t) });
                i += 2;
                while (i < lines.items.len and p.blocks.items.len < max_blocks) : (i += 1) {
                    var q3: u8 = 0;
                    const row = std.mem.trim(u8, unquote(lines.items[i], &q3), " \t");
                    if (q3 != q or row.len == 0 or std.mem.indexOfScalar(u8, row, '|') == null) break;
                    try p.add(.{ .kind = .table_row, .line = @intCast(@min(i, std.math.maxInt(u32))), .quote = q, .cells = try cellsOf(a, row) });
                }
                i -= 1;
                continue;
            }
        }
        if (listItem(t)) |li| {
            try p.flush();
            var rest = li.rest;
            var task: ?bool = null;
            if (rest.len >= 3 and rest[0] == '[' and rest[2] == ']' and (rest.len == 3 or rest[3] == ' ')) {
                if (rest[1] == ' ') task = false;
                if (rest[1] == 'x' or rest[1] == 'X') task = true;
                if (task != null) rest = std.mem.trimStart(u8, rest[3..], " ");
            }
            p.para = .empty;
            try p.para.?.appendSlice(a, rest);
            p.para_kind = .item;
            p.para_line = n;
            p.item = .{ .level = @intCast(@min(indent / 2, max_depth)), .marker = li.marker, .task = task };
            continue;
        }
        if (p.para == null) if (imageLine(t)) |img| {
            try p.add(.{ .kind = .image, .line = n, .quote = q, .src = img.src, .body = .{ .text = img.alt } });
            continue;
        };
        if (p.para) |*para| {
            try para.append(a, if (p.broke) '\n' else ' ');
        } else {
            p.para = .empty;
            p.para_kind = .paragraph;
            p.para_line = n;
        }
        // A hard break (CommonMark 6.7): two spaces, or a backslash.
        const slashes = t.len - std.mem.trimEnd(u8, t, "\\").len;
        p.broke = slashes % 2 == 1 or std.mem.endsWith(u8, line, "  ");
        try p.para.?.appendSlice(a, if (slashes % 2 == 1) t[0 .. t.len - 1] else t);
    }
    try p.flush();
    if (p.fence != null) try p.endFence();
    return p.blocks.items;
}

const Parser = struct {
    a: std.mem.Allocator,
    blocks: std.ArrayList(Block) = .empty,
    para: ?std.ArrayList(u8) = null,
    para_kind: Kind = .paragraph,
    para_line: u32 = 0,
    open_quote: u8 = 0,
    item: struct { level: u8 = 0, marker: []const u8 = "", task: ?bool = null } = .{},
    fence: ?struct { char: u8, len: usize, line: u32, quote: u8, indent: usize = 0, lang: []const u8, body: std.ArrayList(u8) = .empty } = null,
    /// The paragraph's last line ended in a hard break.
    broke: bool = false,

    fn add(p: *Parser, b: Block) !void {
        if (p.blocks.items.len < max_blocks) try p.blocks.append(p.a, b);
    }

    fn flush(p: *Parser) !void {
        const para = p.para orelse return;
        p.para = null;
        p.broke = false;
        var b: Block = .{ .kind = p.para_kind, .line = p.para_line, .quote = p.open_quote, .body = try inlineOf(p.a, para.items) };
        if (p.para_kind == .item) {
            b.level = p.item.level;
            b.marker = p.item.marker;
            b.task = p.item.task;
        }
        try p.add(b);
    }

    fn endFence(p: *Parser) !void {
        const fc = p.fence.?;
        p.fence = null;
        try p.add(.{ .kind = .code, .line = fc.line, .quote = fc.quote, .lang = fc.lang, .body = .{ .text = fc.body.items } });
    }
};

/// `line` without its block quote markers (`> > `), counted in `q`
/// (at most `max_depth`).
fn unquote(line: []const u8, q: *u8) []const u8 {
    var s = line;
    while (true) {
        const t = std.mem.trimStart(u8, s, " ");
        if (s.len - t.len > 3 or t.len == 0 or t[0] != '>') return s;
        s = t[1..];
        if (s.len > 0 and s[0] == ' ') s = s[1..];
        if (q.* < max_depth) q.* += 1;
    }
}

fn leading(line: []const u8) usize {
    var n: usize = 0;
    for (line) |c| switch (c) {
        ' ' => n += 1,
        '\t' => n += 4,
        else => break,
    };
    return n;
}

/// `line` less its first `cols` columns of indentation, a tab to the
/// next multiple of 4.
fn dropColumns(line: []const u8, cols: usize) []const u8 {
    var col: usize = 0;
    var k: usize = 0;
    while (k < line.len and col < cols) : (k += 1) switch (line[k]) {
        ' ' => col += 1,
        '\t' => col = (col / 4 + 1) * 4,
        else => break,
    };
    return line[k..];
}

/// A fence's language from its info string: the first word, cut at a
/// `,` (rustdoc's `rust,ignore`), `{.python}` read too.
fn langOf(info_raw: []const u8) []const u8 {
    var info = std.mem.trim(u8, info_raw, " \t");
    if (info.len > 0 and info[0] == '{') info = std.mem.trimStart(u8, info[1..], " .");
    return info[0 .. std.mem.indexOfAny(u8, info, " \t,}") orelse info.len];
}

/// An HTML entity at the start of `s` (CommonMark 6.2): the named ones
/// servers write, `&#123;`, `&#x1F;`; a code point that can't be one is
/// U+FFFD.
fn entity(s: []const u8) ?struct { cp: u21, len: usize } {
    const end = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const name = s[1..end];
    const named = [_]struct { []const u8, u21 }{
        .{ "nbsp", 0xA0 }, .{ "lt", '<' },    .{ "gt", '>' },       .{ "amp", '&' },      .{ "quot", '"' },
        .{ "apos", '\'' }, .{ "copy", 0xA9 }, .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "hellip", 0x2026 },
    };
    for (named) |e| if (std.mem.eql(u8, name, e[0])) return .{ .cp = e[1], .len = end + 1 };
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x' or name[1] == 'X';
    const digits = name[if (hex) 2 else 1..];
    if (digits.len == 0 or digits.len > (if (hex) @as(usize, 6) else 7)) return null;
    const v = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return null;
    // Never what a hover's text is cleaned of (#631 review): controls,
    // C1, bidi embeddings, overrides, isolates and marks.
    const control = v < 0x20 or (v >= 0x7F and v < 0xA0);
    const bidi = (v >= 0x202A and v <= 0x202E) or (v >= 0x2066 and v <= 0x2069) or v == 0x061C or v == 0x200E or v == 0x200F;
    const ok = !control and !bidi and v <= 0x10FFFF and !(v >= 0xD800 and v <= 0xDFFF);
    return .{ .cp = if (ok) @intCast(v) else 0xFFFD, .len = end + 1 };
}

fn fenceOpen(t: []const u8) ?struct { char: u8, len: usize } {
    if (t.len < 3 or (t[0] != '`' and t[0] != '~')) return null;
    var n: usize = 0;
    while (n < t.len and t[n] == t[0]) n += 1;
    if (n < 3) return null;
    // A backtick fence's info string has no backtick.
    if (t[0] == '`' and std.mem.indexOfScalar(u8, t[n..], '`') != null) return null;
    return .{ .char = t[0], .len = n };
}

fn isFence(t: []const u8, char: u8, len: usize) bool {
    var n: usize = 0;
    while (n < t.len and t[n] == char) n += 1;
    return n >= len and std.mem.trim(u8, t[n..], " \t").len == 0;
}

fn atx(t: []const u8) ?struct { level: u8, text: []const u8 } {
    var n: usize = 0;
    while (n < t.len and t[n] == '#') n += 1;
    if (n == 0 or n > 6 or (n < t.len and t[n] != ' ' and t[n] != '\t')) return null;
    var rest = std.mem.trim(u8, t[n..], " \t");
    // Closing #s, after a space.
    const closed = std.mem.trimEnd(u8, rest, "#");
    if (closed.len == 0 or closed[closed.len - 1] == ' ') rest = std.mem.trimEnd(u8, closed, " ");
    return .{ .level = @intCast(n), .text = rest };
}

fn setext(t: []const u8) ?u8 {
    if (t.len == 0) return null;
    for (t) |c| if (c != t[0]) return null;
    return switch (t[0]) {
        '=' => 1,
        '-' => 2,
        else => null,
    };
}

fn isRule(t: []const u8) bool {
    if (t[0] != '-' and t[0] != '*' and t[0] != '_') return false;
    var n: usize = 0;
    for (t) |c| {
        if (c == t[0]) n += 1 else if (c != ' ' and c != '\t') return false;
    }
    return n >= 3;
}

fn isDelimiterRow(t: []const u8) bool {
    var dash = false;
    for (t) |c| switch (c) {
        '-' => dash = true,
        '|', ':', ' ', '\t' => {},
        else => return false,
    };
    return dash and std.mem.indexOfScalar(u8, t, '|') != null;
}

fn cellsOf(a: std.mem.Allocator, row: []const u8) ![]const Inline {
    var r = row;
    if (r.len > 0 and r[0] == '|') r = r[1..];
    if (r.len > 0 and r[r.len - 1] == '|' and !(r.len > 1 and r[r.len - 2] == '\\')) r = r[0 .. r.len - 1];
    var out: std.ArrayList(Inline) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= r.len and out.items.len < max_columns) : (i += 1) {
        if (i < r.len and r[i] == '\\') {
            i += 1;
            continue;
        }
        if (i == r.len or r[i] == '|') {
            try out.append(a, try inlineOf(a, std.mem.trim(u8, r[start..@min(i, r.len)], " \t")));
            start = i + 1;
        }
    }
    return out.items;
}

fn listItem(t: []const u8) ?struct { marker: []const u8, rest: []const u8 } {
    if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ')
        return .{ .marker = "•", .rest = std.mem.trimStart(u8, t[2..], " ") };
    if (t.len == 1 and (t[0] == '-' or t[0] == '*' or t[0] == '+')) return .{ .marker = "•", .rest = "" };
    var n: usize = 0;
    while (n < t.len and n < 9 and std.ascii.isDigit(t[n])) n += 1;
    if (n == 0 or n >= t.len or (t[n] != '.' and t[n] != ')')) return null;
    if (n + 1 < t.len and t[n + 1] != ' ') return null;
    return .{ .marker = t[0 .. n + 1], .rest = std.mem.trimStart(u8, t[n + 1 ..], " ") };
}

/// `![alt](src)` and nothing else on the line.
fn imageLine(t: []const u8) ?struct { alt: []const u8, src: []const u8 } {
    if (!std.mem.startsWith(u8, t, "![")) return null;
    const l = link(t, 1) orelse return null;
    if (l.end != t.len) return null;
    return .{ .alt = t[2 .. 2 + l.label.len], .src = l.url };
}

/// A link at `t[at]` (its `[`): its label, target, and where it ends.
const Link = struct { label: []const u8, url: []const u8, end: usize };

fn link(t: []const u8, at: usize) ?Link {
    var depth: usize = 0;
    var i = at;
    const close = while (i < t.len) : (i += 1) {
        switch (t[i]) {
            '\\' => i += 1,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) break i;
            },
            else => {},
        }
    } else return null;
    return linkFrom(t, at, close, null);
}

/// The rest of a link whose `[` at `at` closes at `close`: `(` right
/// after, its target to the next `)` (through `paren` when given).
fn linkFrom(t: []const u8, at: usize, close: usize, paren: ?*Seen) ?Link {
    if (close + 1 >= t.len or t[close + 1] != '(') return null;
    const end = (if (paren) |m| m.find(t, close + 2, ")") else std.mem.indexOfScalarPos(u8, t, close + 2, ')')) orelse return null;
    var url = std.mem.trim(u8, t[close + 2 .. end], " \t");
    // A title after the target: `(x.png "Title")`.
    if (std.mem.indexOfAny(u8, url, " \t")) |sp| url = url[0..sp];
    if (url.len >= 2 and url[0] == '<' and url[url.len - 1] == '>') url = url[1 .. url.len - 1];
    return .{ .label = t[at + 1 .. close], .url = url, .end = end + 1 };
}

/// GitHub's heading anchor: lowercase letters, digits, `-` and `_`;
/// spaces as `-`; the rest left out.
fn slug(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            try out.append(a, std.ascii.toLower(c));
        } else if (c == ' ') try out.append(a, '-') else if (c >= 0x80) try out.append(a, c);
    }
    return out.items;
}

fn inlineOf(a: std.mem.Allocator, raw: []const u8) !Inline {
    var w: Writer = .{ .a = a };
    try w.run(raw, .{}, null, 0);
    return .{ .text = w.text.items, .spans = w.spans.items };
}

/// A forward search in one run of text (#379 review): its starts only
/// grow, so what it found answers every later start up to there, and
/// nothing found answers every later start: each byte looked at once,
/// not once per opener (a paragraph of `<` or `[a](` was quadratic).
const Seen = struct {
    from: usize = 0,
    at: ?usize = null,
    valid: bool = false,

    fn find(m: *Seen, s: []const u8, pos: usize, needle: []const u8) ?usize {
        if (m.valid and pos >= m.from) {
            const a = m.at orelse return null;
            if (pos <= a) return a;
        }
        const r = if (pos <= s.len) std.mem.indexOfPos(u8, s, pos, needle) else null;
        m.* = .{ .from = pos, .at = r, .valid = true };
        return r;
    }
};

/// Where each `[` in `s` closes (the `]` bringing its depth back), in
/// one pass; `none` for one that doesn't. Escapes as `link` reads them.
fn bracketMatches(a: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]u32 {
    const out = try a.alloc(u32, s.len);
    @memset(out, none);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '[' => try stack.append(a, @intCast(i)),
        ']' => if (stack.pop()) |o| {
            out[o] = @intCast(i);
        },
        else => {},
    };
    return out;
}
const none = std.math.maxInt(u32);

const Writer = struct {
    a: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,

    fn emit(w: *Writer, bytes: []const u8, style: Style, url: ?[]const u8) !void {
        if (bytes.len == 0) return;
        const start: u32 = @intCast(w.text.items.len);
        try w.text.appendSlice(w.a, bytes);
        const end: u32 = @intCast(w.text.items.len);
        if (@as(u4, @bitCast(style)) == 0 and url == null) return;
        if (w.spans.items.len > 0) {
            const last = &w.spans.items[w.spans.items.len - 1];
            const same_link = if (last.link) |l| (if (url) |u| l.ptr == u.ptr and l.len == u.len else false) else url == null;
            if (last.end == start and last.style == style and same_link) {
                last.end = end;
                return;
            }
        }
        try w.spans.append(w.a, .{ .start = start, .end = end, .style = style, .link = url });
    }

    fn run(w: *Writer, s: []const u8, style: Style, url: ?[]const u8, depth: usize) error{OutOfMemory}!void {
        if (depth >= max_depth) return w.emit(s, style, url);
        // Searches remembered for this run (#379 review): linear.
        var gt: Seen = .{};
        var tilde: Seen = .{};
        var paren: Seen = .{};
        var ticks_none: [8]usize = @splat(std.math.maxInt(usize));
        var emph_none: [2][3]usize = @splat(@splat(std.math.maxInt(usize)));
        var closes: ?[]u32 = null;
        defer if (closes) |c| w.a.free(c);
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == '&') if (entity(s[i..])) |e| {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(e.cp, &buf) catch unreachable;
                try w.emit(buf[0..len], style, url);
                i += e.len;
                continue;
            };
            if (c == '\\' and i + 1 < s.len and std.ascii.isPrint(s[i + 1]) and !std.ascii.isAlphanumeric(s[i + 1]) and s[i + 1] != ' ') {
                try w.emit(s[i + 1 .. i + 2], style, url);
                i += 2;
                continue;
            }
            if (c == '`') {
                const n = runOf(s, i);
                const known_none = n <= ticks_none.len and i + n >= ticks_none[n - 1];
                if (if (known_none) null else closingTicks(s, i + n, n)) |close| {
                    var code = s[i + n .. close];
                    if (code.len >= 2 and code[0] == ' ' and code[code.len - 1] == ' ') code = code[1 .. code.len - 1];
                    var st = style;
                    st.code = true;
                    try w.emit(code, st, url);
                    i = close + n;
                } else {
                    if (n <= ticks_none.len) ticks_none[n - 1] = @min(ticks_none[n - 1], i + n);
                    try w.emit(s[i .. i + n], style, url);
                    i += n;
                }
                continue;
            }
            if ((c == '!' and i + 1 < s.len and s[i + 1] == '[') or (c == '[' and url == null)) if (closes == null) {
                closes = try bracketMatches(w.a, s);
            };
            if (c == '!' and i + 1 < s.len and s[i + 1] == '[') if (closes.?[i + 1] != none) if (linkFrom(s, i + 1, closes.?[i + 1], &paren)) |l| {
                // An image among text: its alt text.
                try w.run(l.label, style, url, depth + 1);
                i = l.end;
                continue;
            };
            if (c == '[' and url == null) if (closes.?[i] != none) if (linkFrom(s, i, closes.?[i], &paren)) |l| {
                try w.run(l.label, style, l.url, depth + 1);
                i = l.end;
                continue;
            };
            if (c == '<' and url == null) if (gt.find(s, i + 1, ">")) |close| {
                const inner = s[i + 1 .. close];
                if (autolink(inner)) {
                    try w.emit(inner, style, inner);
                    i = close + 1;
                    continue;
                }
            };
            if (c == '~' and i + 1 < s.len and s[i + 1] == '~') if (tilde.find(s, i + 2, "~~")) |close| if (close > i + 2) {
                var st = style;
                st.strike = true;
                try w.run(s[i + 2 .. close], st, url, depth + 1);
                i = close + 2;
                continue;
            };
            if (c == '*' or c == '_') {
                const n = runOf(s, i);
                const opens = n <= 3 and i + n < s.len and s[i + n] != ' ' and (c == '*' or i == 0 or !std.ascii.isAlphanumeric(s[i - 1]));
                const ek: usize = if (c == '*') 0 else 1;
                const emph_known = opens and i + n >= emph_none[ek][n - 1];
                if (opens and !emph_known) if (closingRun(s, i + n, c, n)) |close| {
                    var st = style;
                    if (n >= 2) st.bold = true;
                    if (n != 2) st.italic = true;
                    try w.run(s[i + n .. close], st, url, depth + 1);
                    i = close + n;
                    continue;
                } else {
                    emph_none[ek][n - 1] = @min(emph_none[ek][n - 1], i + n);
                };
                try w.emit(s[i .. i + n], style, url);
                i += n;
                continue;
            }
            // Up to the next character that may start something.
            const next = std.mem.indexOfAnyPos(u8, s, i + 1, "\\`![<~*_&") orelse s.len;
            try w.emit(s[i..next], style, url);
            i = next;
        }
    }
};

fn runOf(s: []const u8, at: usize) usize {
    var n: usize = 0;
    while (at + n < s.len and s[at + n] == s[at]) n += 1;
    return n;
}

fn closingTicks(s: []const u8, from: usize, n: usize) ?usize {
    var i = from;
    while (std.mem.indexOfScalarPos(u8, s, i, '`')) |at| {
        const k = runOf(s, at);
        if (k == n) return at;
        i = at + k;
    }
    return null;
}

/// A run of exactly `n` of `c` closing emphasis from `from`: not after a
/// space, and for `_` not before a letter or digit.
fn closingRun(s: []const u8, from: usize, c: u8, n: usize) ?usize {
    var i = from;
    while (std.mem.indexOfScalarPos(u8, s, i, c)) |at| {
        const k = runOf(s, at);
        const after_ok = c == '*' or at + k >= s.len or !std.ascii.isAlphanumeric(s[at + k]);
        if (k == n and at > from and s[at - 1] != ' ' and after_ok) return at;
        i = at + k;
    }
    return null;
}

fn autolink(inner: []const u8) bool {
    if (std.mem.indexOfAny(u8, inner, " \t<>") != null) return false;
    for ([_][]const u8{ "http://", "https://", "mailto:" }) |p| if (std.ascii.startsWithIgnoreCase(inner, p) and inner.len > p.len) return true;
    return false;
}

const testing = std.testing;

fn spansOf(b: Block) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (b.body.spans) |s| {
        try out.print(testing.allocator, "[{s}", .{b.body.text[s.start..s.end]});
        if (s.style.bold) try out.appendSlice(testing.allocator, " b");
        if (s.style.italic) try out.appendSlice(testing.allocator, " i");
        if (s.style.strike) try out.appendSlice(testing.allocator, " s");
        if (s.style.code) try out.appendSlice(testing.allocator, " c");
        if (s.link) |l| try out.print(testing.allocator, " ->{s}", .{l});
        try out.append(testing.allocator, ']');
    }
    return out.toOwnedSlice(testing.allocator);
}

test "blocks: headings, paragraphs, rules, fences, quotes, each with its line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\# Getting Started
        \\
        \\Some text
        \\that goes on.
        \\
        \\---
        \\```zig
        \\const x = 1;
        \\```
        \\> quoted
        \\Title
        \\=====
    );
    try testing.expectEqual(6, doc.len);
    try testing.expectEqual(.heading, doc[0].kind);
    try testing.expectEqual(1, doc[0].level);
    try testing.expectEqualStrings("Getting Started", doc[0].body.text);
    try testing.expectEqualStrings("getting-started", doc[0].anchor);
    try testing.expectEqual(.paragraph, doc[1].kind);
    try testing.expectEqual(2, doc[1].line);
    try testing.expectEqualStrings("Some text that goes on.", doc[1].body.text);
    try testing.expectEqual(.rule, doc[2].kind);
    try testing.expectEqual(.code, doc[3].kind);
    try testing.expectEqualStrings("zig", doc[3].lang);
    try testing.expectEqualStrings("const x = 1;", doc[3].body.text);
    try testing.expectEqual(.paragraph, doc[4].kind);
    try testing.expectEqual(1, doc[4].quote);
    try testing.expectEqualStrings("quoted", doc[4].body.text);
    try testing.expectEqual(.heading, doc[5].kind); // setext
    try testing.expectEqual(10, doc[5].line);
}

test "inline: emphasis, strong, strikethrough, code, links, escapes; HTML is text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "A *b* **c** ~~d~~ `e*` [f **g**](https://x.org) \\*h <i>j</i> snake_case_word");
    const b = doc[0];
    try testing.expectEqualStrings("A b c d e* f g *h <i>j</i> snake_case_word", b.body.text);
    const got = try spansOf(b);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("[b i][c b][d s][e* c][f  ->https://x.org][g b ->https://x.org]", got);
}

test "lists: bullets, numbers, nesting, task items" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\- one
        \\  more
        \\  - two
        \\3. three
        \\- [x] done
        \\- [ ] not
    );
    try testing.expectEqual(5, doc.len);
    try testing.expectEqualStrings("•", doc[0].marker);
    try testing.expectEqualStrings("one more", doc[0].body.text);
    try testing.expectEqual(1, doc[1].level);
    try testing.expectEqualStrings("3.", doc[2].marker);
    try testing.expectEqual(true, doc[3].task.?);
    try testing.expectEqualStrings("done", doc[3].body.text);
    try testing.expectEqual(false, doc[4].task.?);
}

test "tables and images" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\| a | **b** |
        \\|---|:-:|
        \\| 1 | 2 |
        \\
        \\![a cat](img/cat.png)
        \\
        \\Text ![inline](x.png) here
    );
    try testing.expectEqual(4, doc.len);
    try testing.expect(doc[0].header);
    try testing.expectEqual(2, doc[0].cells.len);
    try testing.expectEqualStrings("b", doc[0].cells[1].text);
    try testing.expect(doc[0].cells[1].spans[0].style.bold);
    try testing.expectEqualStrings("1", doc[1].cells[0].text);
    try testing.expectEqual(.image, doc[2].kind);
    try testing.expectEqualStrings("img/cat.png", doc[2].src);
    try testing.expectEqualStrings("a cat", doc[2].body.text);
    try testing.expectEqualStrings("Text inline here", doc[3].body.text); // an inline image: its alt text
}

test "hostile documents stay within bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Deep quotes, lists and emphasis; a wide table; many blocks.
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendNTimes(a, '>', 10_000);
    try deep.appendSlice(a, " x\n");
    for (0..200) |i| {
        try deep.appendNTimes(a, ' ', i * 2);
        try deep.appendSlice(a, "- y\n");
    }
    try deep.appendNTimes(a, '*', 5_000);
    try deep.appendSlice(a, "z");
    try deep.appendNTimes(a, '*', 5_000);
    try deep.appendSlice(a, "\n\n");
    for (0..1000) |_| try deep.appendSlice(a, "|c");
    try deep.appendSlice(a, "|\n");
    for (0..1000) |_| try deep.appendSlice(a, "|-");
    try deep.appendSlice(a, "|\n\n");
    for (0..30_000) |_| try deep.appendSlice(a, "# h\n");
    const doc = try parse(a, deep.items);
    try testing.expect(doc.len <= max_blocks);
    for (doc) |b| {
        try testing.expect(b.quote <= max_depth and b.level <= max_depth);
        try testing.expect(b.cells.len <= max_columns);
        for (b.body.spans) |s| try testing.expect(s.start <= s.end and s.end <= b.body.text.len);
    }
    // Random bytes: never out of bounds.
    var prng: std.Random.DefaultPrng = .init(211);
    const r = prng.random();
    const alphabet = "#*_~`[]()!<>|-:\\ \nx1";
    var buf: [256]u8 = undefined;
    for (0..3000) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = if (r.uintLessThan(u8, 4) > 0) alphabet[r.uintLessThan(usize, alphabet.len)] else r.int(u8);
        for (try parse(a, buf[0..n])) |b| {
            for (b.body.spans) |s| try testing.expect(s.start <= s.end and s.end <= b.body.text.len);
            for (b.cells) |c| for (c.spans) |s| try testing.expect(s.start <= s.end and s.end <= c.text.len);
        }
    }
}

test "markdown (#379 review): unmatched openers don't make a paragraph quadratic: [, [a](, <, ~~, `, * and nesting each parse at once" {
    const gpa = std.testing.allocator;
    const n = 200_000;
    const shapes = [_][]const u8{ "[", "[a](", "<", "~~x", "`` ", "**a ", "[", "_a " };
    for (shapes, 0..) |piece, k| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        // The last shape: brackets nested deep, closed, never a link.
        if (k == shapes.len - 2) {
            try text.appendNTimes(gpa, '[', n / 2);
            try text.appendNTimes(gpa, ']', n / 2);
        } else while (text.items.len < n) try text.appendSlice(gpa, piece);
        if (k == 1) try text.append(gpa, ')'); // one far away: found, every time
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const t0 = std.Io.Clock.awake.now(std.testing.io);
        _ = try parse(arena.allocator(), text.items);
        const ms = t0.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds();
        if (ms > 1000) {
            std.debug.print("shape {d} ({s}) took {d} ms\n", .{ k, piece, ms });
            return error.TestTooSlow;
        }
    }
}

test "code blocks as language servers write them (#631): info strings cut at `,` and `{.lang}`, indented code, a fence's indentation off its lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\```rust,ignore
        \\let x = 1;
        \\```
        \\
        \\``` {.python}
        \\x = 1
        \\```
        \\
        \\  ```zig
        \\  const a = 1;
        \\      indented();
        \\  ```
        \\
        \\Go's code comes indented:
        \\
        \\
    ++ "\tfmt.Println(x)\n\tif x {\n\t\ty()\n\t}\n" ++
        \\
        \\after
        \\
        \\    ```
        \\    not a fence
    );
    try testing.expectEqual(7, doc.len);
    try testing.expectEqualStrings("rust", doc[0].lang);
    try testing.expectEqualStrings("python", doc[1].lang);
    try testing.expectEqualStrings("zig", doc[2].lang);
    try testing.expectEqualStrings("const a = 1;\n    indented();", doc[2].body.text);
    try testing.expectEqual(.paragraph, doc[3].kind);
    try testing.expectEqual(.code, doc[4].kind);
    try testing.expectEqualStrings("", doc[4].lang);
    try testing.expectEqualStrings("fmt.Println(x)\nif x {\n\ty()\n}", doc[4].body.text);
    try testing.expectEqualStrings("after", doc[5].body.text);
    try testing.expectEqual(.code, doc[6].kind);
    try testing.expectEqualStrings("```\nnot a fence", doc[6].body.text);
}

test "an indented line after a list item continues it, not code (#631)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "- item\n    more of it\n\nend");
    try testing.expectEqual(2, doc.len);
    try testing.expectEqualStrings("item more of it", doc[0].body.text);
}

test "hard line breaks and entities (#631): two spaces or a backslash end a line; &nbsp; &lt; &#39; &#x1F600; decoded, a bad one kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "*@param* x  \nthe value\\\nnext\nsame line  \n\n&nbsp;&nbsp;a &lt;T&gt; &amp; &quot;q&quot; it&#39;s &#x1F600; &#0; &bogus; & `&lt;`");
    try testing.expectEqualStrings("@param x\nthe value\nnext same line", doc[0].body.text);
    try testing.expectEqualStrings("\u{a0}\u{a0}a <T> & \"q\" it's \u{1F600} \u{FFFD} &bogus; & &lt;", doc[1].body.text);
    // What a hover's text is cleaned of can't come back as an entity:
    // controls, C1, bidi overrides and isolates.
    const hostile = try parse(arena.allocator(), "a&#27;b&#x9B;c&#x202E;d&#x2066;e&#x200F;f&#10;g&#x7F;h");
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}c\u{FFFD}d\u{FFFD}e\u{FFFD}f\u{FFFD}g\u{FFFD}h", hostile[0].body.text);
}
