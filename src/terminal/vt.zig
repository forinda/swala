// SPDX-License-Identifier: MIT

//! The terminal's screen (#92): what a program writes to its pty, read as
//! a VT stream (ECMA-48, DEC private modes, xterm's extensions) into a grid
//! of cells with a cursor, scrollback, the alternate screen and the modes
//! programs set. libghostty-vt does the reading
//! (https://ghostty.org/docs/about#libghostty, the `vt-1.1.0` release);
//! this file is the only one that imports it, and gives the view what it
//! draws and what it writes back:
//!
//! - `feed`: bytes from the pty, any split, parser state kept between
//!   calls; replies a program asks for (device attributes, cursor
//!   position) collected in `replies` until `written`, at most
//!   `max_replies` bytes;
//! - `resize`: rows and columns, wrapped lines reflowed;
//! - `row`: the cells of a visible row: text, colors resolved against
//!   the palette, bold, italic, underline, inverse, wide;
//! - `cursor`, `title`, `plain` (the screen as text, for tests and
//!   screen readers).
//!
//! Scrollback is bounded by `max_scrollback` bytes. Clipboard writes
//! (OSC 52) aren't taken: no effect is set for them.

const std = @import("std");
const vt = @import("ghostty-vt");
const zui = @import("zui");
const Colors = @import("colors.zig").Colors;

/// Scrollback kept, at most, in bytes (about 10,000 lines of 80 columns).
pub const max_scrollback = 10 * 1024 * 1024;
/// Replies waiting for the pty, at most; past it they're dropped.
pub const max_replies = 64 * 1024;

const Handler = @FieldType(vt.TerminalStream, "handler");

pub const Screen = struct {
    gpa: std.mem.Allocator,
    term: vt.Terminal,
    stream: vt.TerminalStream,
    pending: std.ArrayList(u8) = .empty,
    /// The theme's terminal colors: defaults and the first 16 of the
    /// palette (a program may change any with OSC 4).
    colors: Colors,

    /// A screen of `rows` × `cols` (each at least 1) in `colors`.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, rows: u16, cols: u16, colors: Colors) !*Screen {
        const s = try gpa.create(Screen);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .term = undefined, .stream = undefined, .colors = colors };
        s.term = try .init(io, gpa, .{ .cols = @max(cols, 1), .rows = @max(rows, 1), .max_scrollback_bytes = max_scrollback });
        errdefer s.term.deinit(gpa);
        try s.setColors(colors);
        var h = s.term.vtHandler();
        h.effects.write_pty = writePty;
        h.effects.device_attributes = attributes;
        s.stream = .init(.{ .allocator = gpa, .handler = h });
        return s;
    }

    pub fn destroy(s: *Screen) void {
        const gpa = s.gpa;
        s.stream.deinit();
        s.term.deinit(gpa);
        s.pending.deinit(gpa);
        gpa.destroy(s);
    }

    fn writePty(h: *Handler, bytes: []const u8) void {
        const st: *vt.TerminalStream = @fieldParentPtr("handler", h);
        const s: *Screen = @fieldParentPtr("stream", st);
        if (s.pending.items.len + bytes.len > max_replies) return;
        s.pending.appendSlice(s.gpa, bytes) catch {};
    }

    /// A VT220 with ANSI colors, as libghostty-vt says by default.
    fn attributes(_: *Handler) vt.device_attributes.Attributes {
        return .{};
    }

    /// Bytes from the program, in any pieces.
    pub fn feed(s: *Screen, bytes: []const u8) void {
        s.stream.nextSlice(bytes);
    }

    /// What the program asked to be answered and isn't yet written to
    /// the pty; `written` takes off what was.
    pub fn replies(s: *const Screen) []const u8 {
        return s.pending.items;
    }

    /// The first `n` bytes of `replies` were written to the pty.
    pub fn written(s: *Screen, n: usize) void {
        const left = s.pending.items.len - n;
        std.mem.copyForwards(u8, s.pending.items[0..left], s.pending.items[n..]);
        s.pending.shrinkRetainingCapacity(left);
    }

    pub fn resize(s: *Screen, rows: u16, cols: u16) !void {
        try s.stream.handler.resize(.{ .cols = @max(cols, 1), .rows = @max(rows, 1) });
    }

    /// The theme changed: its colors from now on, the palette's first 16
    /// reset to them.
    pub fn setColors(s: *Screen, colors: Colors) !void {
        s.colors = colors;
        var p = vt.color.default;
        for (colors.ansi, 0..) |c, i| p[i] = .{ .r = c.r, .g = c.g, .b = c.b };
        const next: vt.color.DynamicPalette = try .init(s.gpa, p);
        s.term.colors.palette.deinit(s.gpa);
        s.term.colors.palette = next;
    }

    /// A cell as it's drawn: its text, colors resolved (inverse applied),
    /// its attributes.
    pub const Cell = struct {
        /// The first code point; 0 for an empty cell.
        cp: u21 = 0,
        /// The rest of its grapheme cluster, borrowed until the next `feed`.
        more: []const u21 = &.{},
        fg: zui.Color,
        bg: zui.Color,
        bold: bool = false,
        italic: bool = false,
        faint: bool = false,
        underline: bool = false,
        strike: bool = false,
        /// Two cells wide; the next cell is its tail (`tail`), not drawn.
        wide: bool = false,
        tail: bool = false,
    };

    /// The cells of visible row `y`, into `out` (as many as fit).
    pub fn row(s: *Screen, y: u16, out: []Cell) []Cell {
        const pages = &s.term.screens.active.pages;
        const pin = pages.pin(.{ .viewport = .{ .y = y } }) orelse return out[0..0];
        const pal = &s.term.colors.palette.current;
        const cells = pin.cells(.all);
        const n = @min(cells.len, out.len);
        for (cells[0..n], out[0..n]) |*c, *o| {
            const st = pin.style(c);
            const rgb = struct {
                fn of(v: vt.color.RGB) zui.Color {
                    return .{ .r = v.r, .g = v.g, .b = v.b, .a = 255 };
                }
            }.of;
            var fg = switch (st.fg_color.value()) {
                .none => s.colors.foreground,
                .palette => |i| rgb(pal[i]),
                .rgb => |v| rgb(v),
            };
            var bg = if (st.bg(c, pal)) |v| rgb(v) else s.colors.background;
            if (st.flags.inverse) std.mem.swap(zui.Color, &fg, &bg);
            if (st.flags.invisible) fg = bg;
            o.* = .{
                .cp = if (c.hasText()) c.codepoint() else 0,
                .more = if (c.hasGrapheme()) pin.grapheme(c) orelse &.{} else &.{},
                .fg = fg,
                .bg = bg,
                .bold = st.flags.bold,
                .italic = st.flags.italic,
                .faint = st.flags.faint,
                .underline = st.flags.underline != .none,
                .strike = st.flags.strikethrough,
                .wide = c.wide == .wide,
                .tail = c.wide == .spacer_tail,
            };
        }
        return out[0..n];
    }

    /// The visible screen as text, a line per row, trailing blanks off.
    pub fn plain(s: *Screen, gpa: std.mem.Allocator) ![]const u8 {
        return s.term.plainString(gpa);
    }

    /// Where the cursor is (0-based) and whether it shows.
    pub fn cursor(s: *Screen) struct { row: u16, col: u16, visible: bool } {
        const c = s.term.screens.active.cursor;
        return .{ .row = c.y, .col = c.x, .visible = s.term.modes.get(.cursor_visible) };
    }

    /// Arrow keys as `ESC O A` (DECCKM), not `ESC [ A`.
    pub fn applicationCursor(s: *const Screen) bool {
        return s.term.modes.get(.cursor_keys);
    }

    /// Pastes wrapped in `ESC [200~` … `ESC [201~` (mode 2004).
    pub fn bracketedPaste(s: *const Screen) bool {
        return s.term.modes.get(.bracketed_paste);
    }

    /// The view moved `lines` through the scrollback (up negative).
    pub fn scroll(s: *Screen, lines: isize) void {
        s.term.scrollViewport(.{ .delta = lines });
    }

    /// The view back at the bottom, where the program writes.
    pub fn scrollToBottom(s: *Screen) void {
        s.term.scrollViewport(.bottom);
    }

    /// Whether the view is at the bottom (not in the scrollback).
    pub fn atBottom(s: *const Screen) bool {
        return s.term.screens.active.pages.viewport == .active;
    }

    /// The title a program set (OSC 0 or 2); empty if none.
    pub fn title(s: *Screen) []const u8 {
        return s.term.getTitle() orelse "";
    }
};

const testing = std.testing;
fn testColors() Colors {
    return @import("colors.zig").forUi(&zui.Theme.dark);
}

test "vt (#92): a row's cells: theme colors for the 16 and defaults, 256 and true colors, inverse, attributes, wide characters; a theme change recolors" {
    const tc = testColors();
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, tc);
    defer s.destroy();
    s.feed("\x1b[31ma\x1b[0mb\x1b[1;4;3;38;2;1;2;3mc\x1b[0m\x1b[7md\x1b[0m\xe4\xb8\xad\x1b[48;5;196me");
    var buf: [10]Screen.Cell = undefined;
    const r = s.row(0, &buf);
    try testing.expectEqual(10, r.len);
    try testing.expectEqual('a', r[0].cp);
    try testing.expectEqual(tc.ansi[1], r[0].fg);
    try testing.expectEqual(tc.foreground, r[1].fg);
    try testing.expectEqual(tc.background, r[1].bg);
    try testing.expectEqual(zui.Color{ .r = 1, .g = 2, .b = 3, .a = 255 }, r[2].fg);
    try testing.expect(r[2].bold and r[2].underline and r[2].italic and !r[1].bold);
    try testing.expectEqual(tc.background, r[3].fg);
    try testing.expectEqual(tc.foreground, r[3].bg);
    try testing.expectEqual(0x4e2d, r[4].cp);
    try testing.expect(r[4].wide and r[5].tail);
    try testing.expectEqual(zui.Color{ .r = 0xff, .g = 0, .b = 0, .a = 255 }, r[6].bg);
    try testing.expectEqual(0, r[7].cp);
    s.feed("\r\nx\xcc\x81y");
    const r1 = s.row(1, &buf);
    try testing.expectEqual('x', r1[0].cp);
    try testing.expectEqualSlices(u21, &.{0x301}, r1[0].more);
    try testing.expectEqual('y', r1[1].cp);
    var light = tc;
    light.ansi[1] = .hex(0x123456);
    try s.setColors(light);
    try testing.expectEqual(light.ansi[1], s.row(0, &buf)[0].fg);
}

test "vt (#92): text, colors, cursor moves and erases land on the grid; a split escape is kept between feeds" {
    const s = try Screen.create(testing.allocator, testing.io, 5, 20, testColors());
    defer s.destroy();
    s.feed("Hello, \x1b[1;3");
    s.feed("2mworld\x1b[0m\r\n");
    s.feed("\x1b[3;5Hmid\x1b[1;1H\x1b[2Kgone");
    const text = try s.plain(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("gone\n\n    mid", text);
    const c = s.cursor();
    try testing.expectEqual(0, c.row);
    try testing.expectEqual(4, c.col);
    try testing.expect(c.visible);
}

test "vt (#92): device attributes and cursor position reports are answered, bounded" {
    const s = try Screen.create(testing.allocator, testing.io, 5, 20, testColors());
    defer s.destroy();
    s.feed("\x1b[2;3H\x1b[6n");
    try testing.expectEqualStrings("\x1b[2;3R", s.replies());
    s.written(2);
    try testing.expectEqualStrings("2;3R", s.replies());
    s.written(4);
    s.feed("\x1b[c");
    try testing.expect(std.mem.startsWith(u8, s.replies(), "\x1b[?"));
    s.written(s.replies().len);
    try testing.expectEqual(0, s.replies().len);
    // A flood of questions stops at the bound.
    for (0..20000) |_| s.feed("\x1b[6n");
    try testing.expect(s.replies().len <= max_replies and s.replies().len > max_replies - 16);
}

test "vt (#93): modes programs set, and scrolling through the scrollback and back" {
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, testColors());
    defer s.destroy();
    try testing.expect(!s.applicationCursor() and !s.bracketedPaste());
    s.feed("\x1b[?1h\x1b[?2004h");
    try testing.expect(s.applicationCursor() and s.bracketedPaste());
    for (0..10) |i| {
        var b: [8]u8 = undefined;
        s.feed(try std.fmt.bufPrint(&b, "l{d}\r\n", .{i}));
    }
    try testing.expect(s.atBottom());
    s.scroll(-3);
    try testing.expect(!s.atBottom());
    var buf: [10]Screen.Cell = undefined;
    try testing.expectEqual('l', s.row(0, &buf)[0].cp);
    try testing.expectEqual('5', s.row(0, &buf)[1].cp);
    s.scrollToBottom();
    try testing.expect(s.atBottom());
}

test "vt (#92): the title, a resize, the alternate screen and back" {
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, testColors());
    defer s.destroy();
    s.feed("\x1b]2;my title\x07main");
    try testing.expectEqualStrings("my title", s.title());
    s.feed("\x1b[?1049h\x1b[2J\x1b[Halt");
    {
        const t = try s.plain(testing.allocator);
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("alt", t);
    }
    s.feed("\x1b[?1049l");
    try s.resize(4, 30);
    const t = try s.plain(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("main", t);
}

test "vt (#92): every prefix and byte flip of a corpus of escapes feeds without failing" {
    // libghostty-vt warns of sequences it doesn't do; flips make many.
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    const corpus = "\x1b[1;31mred\x1b[0m\x1b[?1049h\x1b]0;t\x07\x1b[10;20r\x1b[5L\x1b[3P\x1b[2X\x1bP+q544e\x1b\\\x1b]8;;https://x\x1b\\link\x1b]8;;\x1b\\\x1b[38;2;1;2;3m\xe4\xb8\xad\xf0\x9f\x98\x80\x1b[?1006h\x1b[6n";
    var buf: [corpus.len]u8 = undefined;
    for (0..corpus.len + 1) |n| {
        const s = try Screen.create(testing.allocator, testing.io, 6, 12, testColors());
        defer s.destroy();
        s.feed(corpus[0..n]);
    }
    for (0..corpus.len) |i| for ([_]u8{ 0x00, 0x1b, 0xff, 0x9b, '[' }) |b| {
        @memcpy(&buf, corpus);
        buf[i] = b;
        const s = try Screen.create(testing.allocator, testing.io, 6, 12, testColors());
        defer s.destroy();
        s.feed(&buf);
    };
}
