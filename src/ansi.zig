// SPDX-License-Identifier: MIT

//! ANSI escapes in a line of program output (#322: a notebook's streams
//! and tracebacks): `line` takes the text out of them, with the colors
//! SGR sequences set (ECMA-48 § 8.3.117; xterm's 256 and 24-bit colors,
//! https://invisible-island.net/xterm/ctlseqs/ctlseqs.html). Every other
//! escape (cursor moves, OSC titles and links, charset picks) and control
//! character is left out; a carriage return starts the line over, as a
//! terminal's progress bars do. Untrusted: any bytes, bounded by the
//! line, never an error but memory.
// ponytail: a carriage return keeps only what follows it, not the end of
// a longer line before it; no cursor moves. The terminal panel's
// libghostty-vt screen would do all, at a screen's cost per output.

const std = @import("std");

/// A color: one of the 256 (`index`), or 24-bit.
pub const Color = union(enum) {
    index: u8,
    rgb: u24,
};

/// The colors of `text[start..end]`; null fields the default.
pub const Span = struct {
    start: u32,
    end: u32,
    fg: ?Color = null,
    bg: ?Color = null,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
};

pub const Line = struct {
    text: []const u8,
    spans: []const Span,
};

/// The SGR state in force: carried from one line to the next
/// (`lineWith`, `carry`), as a terminal keeps it.
pub const Pen = struct {
    fg: ?Color = null,
    bg: ?Color = null,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    inverse: bool = false,

    fn plain(p: Pen) bool {
        return p.fg == null and p.bg == null and !p.bold and !p.italic and !p.underline and !p.inverse;
    }
};

/// `raw` (one line, no newline) without its escapes, and the spans of
/// what isn't in the default colors, in `a`.
pub fn line(a: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!Line {
    var pen: Pen = .{};
    return lineWith(a, raw, &pen);
}

/// `line`, starting in `pen` and leaving it as the line ends.
pub fn lineWith(a: std.mem.Allocator, raw: []const u8, pen_io: *Pen) error{OutOfMemory}!Line {
    // The last carriage return not ending the line, outside an escape
    // (an OSC's payload may hold one), starts it over.
    var from: usize = 0;
    {
        const end = std.mem.trimEnd(u8, raw, "\r").len;
        var scratch: Pen = .{};
        var j: usize = 0;
        while (j < end) {
            if (raw[j] == 0x1b) {
                j = escape(raw, j, &scratch);
                continue;
            }
            if (raw[j] == '\r') from = j + 1;
            j += 1;
        }
    }
    var text: std.ArrayList(u8) = try .initCapacity(a, raw.len - @min(from, raw.len));
    var spans: std.ArrayList(Span) = .empty;
    var pen = pen_io.*;
    defer pen_io.* = pen;
    var i = from;
    // The pen in force before `from`: escapes there still count.
    var j: usize = 0;
    while (j < from) {
        if (raw[j] == 0x1b) {
            j = escape(raw, j, &pen);
        } else j += 1;
    }
    var run_start: usize = 0;
    var run_pen = pen;
    while (i < raw.len) {
        const c = raw[i];
        if (c == 0x1b) {
            i = escape(raw, i, &pen);
            continue;
        }
        i += 1;
        if (c < 0x20 and c != '\t' or c == 0x7f) continue;
        if (!std.meta.eql(pen, run_pen)) {
            try close(a, &spans, run_pen, run_start, text.items.len);
            run_start = text.items.len;
            run_pen = pen;
        }
        text.appendAssumeCapacity(c);
    }
    try close(a, &spans, run_pen, run_start, text.items.len);
    return .{ .text = text.items, .spans = spans.items };
}

fn close(a: std.mem.Allocator, spans: *std.ArrayList(Span), p: Pen, start: usize, end: usize) error{OutOfMemory}!void {
    if (start == end or p.plain()) return;
    var fg = p.fg;
    var bg = p.bg;
    if (p.inverse) {
        fg = p.bg orelse .{ .index = 0 }; // ponytail: inverse on defaults as black on the default
        bg = p.fg;
    }
    // Bold in one of the first 8 is its bright one, as terminals draw it.
    if (p.bold) if (fg) |f| if (f == .index and f.index < 8) {
        fg = .{ .index = f.index + 8 };
    };
    try spans.append(a, .{ .start = @intCast(start), .end = @intCast(end), .fg = fg, .bg = bg, .bold = p.bold, .italic = p.italic, .underline = p.underline });
}

/// `pen` moved past line `raw` (its SGRs), nothing else made: for lines
/// scrolled past.
pub fn carry(raw: []const u8, pen: *Pen) void {
    var j: usize = 0;
    while (j < raw.len) {
        if (raw[j] == 0x1b) {
            j = escape(raw, j, pen);
        } else j += 1;
    }
}

/// Past the escape at `raw[at]`; an SGR applied to `pen`.
fn escape(raw: []const u8, at: usize, pen: *Pen) usize {
    var i = at + 1;
    if (i >= raw.len) return i;
    switch (raw[i]) {
        '[' => {
            // CSI: parameters, intermediates, a final byte 0x40–0x7e.
            i += 1;
            const params = i;
            while (i < raw.len and raw[i] >= 0x30 and raw[i] <= 0x3f) i += 1;
            const p_end = i;
            while (i < raw.len and raw[i] >= 0x20 and raw[i] <= 0x2f) i += 1;
            if (i >= raw.len) return i;
            const final = raw[i];
            if (final == 'm' and p_end == i) sgr(raw[params..p_end], pen);
            return i + 1;
        },
        ']', 'P', '_', '^', 'X' => {
            // OSC, DCS and the rest: to BEL or ST.
            i += 1;
            while (i < raw.len) : (i += 1) {
                if (raw[i] == 0x07) return i + 1;
                if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') return i + 2;
            }
            return i;
        },
        else => {
            // Intermediates then a final byte (charset picks and the like).
            while (i < raw.len and raw[i] >= 0x20 and raw[i] <= 0x2f) i += 1;
            return @min(i + 1, raw.len);
        },
    }
}

fn sgr(params: []const u8, pen: *Pen) void {
    if (params.len > 0 and (params[0] < '0' or params[0] > ';')) return; // private (`?`, `>`): not SGR
    var nums: [32]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitAny(u8, params, ";:");
    while (it.next()) |p| {
        if (n == nums.len) break;
        nums[n] = std.fmt.parseInt(u32, p, 10) catch 0;
        n += 1;
    }
    if (n == 0) {
        nums[0] = 0;
        n = 1;
    }
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const v = nums[k];
        switch (v) {
            0 => pen.* = .{},
            1 => pen.bold = true,
            3 => pen.italic = true,
            4 => pen.underline = true,
            7 => pen.inverse = true,
            22 => pen.bold = false,
            23 => pen.italic = false,
            24 => pen.underline = false,
            27 => pen.inverse = false,
            30...37 => pen.fg = .{ .index = @intCast(v - 30) },
            39 => pen.fg = null,
            40...47 => pen.bg = .{ .index = @intCast(v - 40) },
            49 => pen.bg = null,
            90...97 => pen.fg = .{ .index = @intCast(v - 90 + 8) },
            100...107 => pen.bg = .{ .index = @intCast(v - 100 + 8) },
            38, 48 => {
                const c = extended(nums[k + 1 .. n], &k) orelse continue;
                if (v == 38) pen.fg = c else pen.bg = c;
            },
            else => {},
        }
    }
}

/// `5;n` or `2;r;g;b` after a 38 or 48; `k` moved past what it took.
fn extended(rest: []const u32, k: *usize) ?Color {
    if (rest.len >= 2 and rest[0] == 5) {
        k.* += 2;
        return if (rest[1] < 256) .{ .index = @intCast(rest[1]) } else null;
    }
    if (rest.len >= 4 and rest[0] == 2) {
        k.* += 4;
        if (rest[1] > 255 or rest[2] > 255 or rest[3] > 255) return null;
        return .{ .rgb = @intCast(rest[1] << 16 | rest[2] << 8 | rest[3]) };
    }
    k.* += rest.len;
    return null;
}

/// Color `i` past the 16 as 0xRRGGBB: xterm's 6×6×6 cube, then 24 grays.
pub fn rgbOf(i: u8) u24 {
    std.debug.assert(i >= 16);
    if (i >= 232) {
        const g: u24 = 8 + 10 * @as(u24, i - 232);
        return g << 16 | g << 8 | g;
    }
    const c = i - 16;
    const level = struct {
        fn of(x: u8) u24 {
            return if (x == 0) 0 else 55 + 40 * @as(u24, x);
        }
    }.of;
    return level(c / 36) << 16 | level(c / 6 % 6) << 8 | level(c % 6);
}

const testing = std.testing;

test "ansi (#322): SGR colors become spans, the text without escapes; bold brightens the first 8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try line(arena.allocator(), "\x1b[31mred\x1b[0m \x1b[1;32mbold\x1b[39m plain\x1b[38;5;200mx\x1b[38;2;1;2;3my");
    try testing.expectEqualStrings("red bold plainxy", l.text);
    try testing.expectEqual(5, l.spans.len);
    try testing.expectEqual(Span{ .start = 0, .end = 3, .fg = .{ .index = 1 } }, l.spans[0]);
    try testing.expectEqual(Span{ .start = 4, .end = 8, .fg = .{ .index = 10 }, .bold = true }, l.spans[1]);
    try testing.expectEqual(Span{ .start = 8, .end = 14, .bold = true }, l.spans[2]);
    try testing.expectEqual(Color{ .index = 200 }, l.spans[3].fg.?);
    try testing.expectEqual(Color{ .rgb = 0x010203 }, l.spans[4].fg.?);
}

test "ansi (#322): other escapes and controls dropped; a carriage return starts over, keeping the pen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ab", (try line(a, "\x1b]0;title\x07a\x1b[2K\x1b(Bb\x00\x08")).text);
    try testing.expectEqualStrings("a link", (try line(a, "\x1b]8;;http://x\x1b\\a link\x1b]8;;\x1b\\")).text);
    const p = try line(a, "\x1b[33m 10%\r 50%\r100%\r");
    try testing.expectEqualStrings("100%", p.text);
    try testing.expectEqual(Color{ .index = 3 }, p.spans[0].fg.?);
    // Cut short anywhere, never past the end.
    const s = "\x1b[38;2;1;2;3m\x1b]0;t\x07x\x1b[?25h";
    for (0..s.len) |n| _ = try line(a, s[0..n]);
    try testing.expectEqualStrings("x", (try line(a, s)).text);
}

test "ansi (#322): the 256 colors past the 16" {
    try testing.expectEqual(0x000000, rgbOf(16));
    try testing.expectEqual(0xffffff, rgbOf(231));
    try testing.expectEqual(0x080808, rgbOf(232));
    try testing.expectEqual(0xeeeeee, rgbOf(255));
    try testing.expectEqual(0xff0000, rgbOf(196));
}

test "ansi (#479 review): a carriage return inside an OSC doesn't start the line over; the pen carries to the next line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try line(a, "keep \x1b]0;tit\rle\x07this");
    try std.testing.expectEqualStrings("keep this", l.text);
    var pen: Pen = .{};
    _ = try lineWith(a, "\x1b[31mred", &pen);
    const next = try lineWith(a, "still", &pen);
    try std.testing.expectEqual(1, next.spans.len);
    try std.testing.expectEqual(Color{ .index = 1 }, next.spans[0].fg.?);
    var skipped: Pen = .{};
    carry("\x1b[31mred", &skipped);
    try std.testing.expect(std.meta.eql(pen, skipped));
}
