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

/// A terminal's screen and scrollback, made by `create` and owned by
/// the caller until `destroy`: what's fed is parsed into it, replies
/// queued for the pty.
pub const Screen = struct {
    gpa: std.mem.Allocator,
    term: vt.Terminal,
    stream: vt.TerminalStream,
    pending: std.ArrayList(u8) = .empty,
    /// The cell the program was last told the mouse is on: motion within
    /// it isn't told again.
    last_mouse: LastCell = null,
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

    /// Frees it, its scrollback and the replies not written; `s` is gone.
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

    /// The grid at `rows` × `cols` (each at least 1), text reflowed; out
    /// of memory leaves the old size.
    pub fn resize(s: *Screen, rows: u16, cols: u16) !void {
        try s.stream.handler.resize(.{ .cols = @max(cols, 1), .rows = @max(rows, 1) });
    }

    /// The theme changed: its colors from now on, the palette's first 16
    /// reset to them. The default foreground, background and cursor are
    /// libghostty-vt's defaults too, so OSC 10/11/12 queries answer them;
    /// a program's own (set by OSC 10/11/12) stay until it resets them.
    pub fn setColors(s: *Screen, colors: Colors) !void {
        s.colors = colors;
        s.term.colors.foreground.default = rgbOf(colors.foreground);
        s.term.colors.background.default = rgbOf(colors.background);
        s.term.colors.cursor.default = rgbOf(colors.cursor);
        var p = vt.color.default;
        for (colors.ansi, 0..) |c, i| p[i] = .{ .r = c.r, .g = c.g, .b = c.b };
        const next: vt.color.DynamicPalette = try .init(s.gpa, p);
        s.term.colors.palette.deinit(s.gpa);
        s.term.colors.palette = next;
    }

    /// The colors drawn: the theme's, with the default foreground,
    /// background and cursor a program set (OSC 10/11/12) over them.
    pub fn drawnColors(s: *const Screen) Colors {
        var c = s.colors;
        if (s.term.colors.foreground.override) |v| c.foreground = colorOf(v);
        if (s.term.colors.background.override) |v| c.background = colorOf(v);
        if (s.term.colors.cursor.override) |v| c.cursor = colorOf(v);
        return c;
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
        const drawn = s.drawnColors();
        const cells = pin.cells(.all);
        const n = @min(cells.len, out.len);
        for (cells[0..n], out[0..n]) |*c, *o| {
            const st = pin.style(c);
            const rgb = colorOf;
            var fg = switch (st.fg_color.value()) {
                .none => drawn.foreground,
                .palette => |i| rgb(pal[i]),
                .rgb => |v| rgb(v),
            };
            var bg = if (st.bg(c, pal)) |v| rgb(v) else drawn.background;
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

    /// The cursor's shape, as a program sets it (DECSCUSR).
    pub const CursorShape = enum { block, bar, underline };

    /// Where the cursor is (0-based), whether it shows, its shape and
    /// whether the program wants it blinking (DECSCUSR, mode 12).
    pub fn cursor(s: *Screen) struct { row: u16, col: u16, visible: bool, style: CursorShape, blinking: bool } {
        const c = s.term.screens.active.cursor;
        return .{
            .row = c.y,
            .col = c.x,
            .visible = s.term.modes.get(.cursor_visible),
            .style = switch (c.cursor_style) {
                .bar => .bar,
                .underline => .underline,
                else => .block,
            },
            .blinking = s.term.modes.get(.cursor_blinking),
        };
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

    /// A place on the visible screen: row and column, 0-based.
    pub const At = struct { row: u16, col: u16 };

    /// What a selection grows by: a cell, a word (double click), a line
    /// (triple click).
    pub const Unit = enum { cell, word, line };

    /// Where a word ends, as Ghostty's defaults: blanks, quotes, brackets
    /// and the separators of paths and lists. `/`, `.`, `-` stay inside
    /// a word, so a path or a URL is one.
    const word_boundaries = [_]u21{ 0, ' ', '\t', '\'', '"', 0x2502, '`', '|', ':', ';', ',', '(', ')', '[', ']', '{', '}', '<', '>', '$' };

    fn pinAt(s: *Screen, at: At) ?vt.Pin {
        return s.term.screens.active.pages.pin(.{ .viewport = .{ .x = at.col, .y = at.row } });
    }

    /// Selects from `from` to `to` (either order), grown to whole words or
    /// lines at both ends. The selection is kept on the text through
    /// output and scrolling (libghostty-vt tracks it) until cleared, or
    /// the program switches screens.
    pub fn select(s: *Screen, from: At, to: At, unit: Unit) void {
        const scr = s.term.screens.active;
        const a = s.pinAt(from) orelse return;
        const b = s.pinAt(to) orelse return;
        const first, const last = if (b.before(a)) .{ b, a } else .{ a, b };
        const sel: vt.Selection = switch (unit) {
            .cell => .init(first, last, false),
            .word, .line => .init(s.unitAt(first, unit).topLeft(scr), s.unitAt(last, unit).bottomRight(scr), false),
        };
        scr.select(sel) catch {};
    }

    fn unitAt(s: *Screen, pin: vt.Pin, unit: Unit) vt.Selection {
        const scr = s.term.screens.active;
        const got = switch (unit) {
            .word => scr.selectWord(pin, &word_boundaries),
            .line => scr.selectLine(.{ .pin = pin }),
            .cell => null,
        };
        return got orelse .init(pin, pin, false);
    }

    pub fn clearSelection(s: *Screen) void {
        s.term.screens.active.clearSelection();
    }

    /// Select All (#487): from the scrollback's first text to the
    /// screen's last.
    pub fn selectAll(s: *Screen) void {
        const scr = s.term.screens.active;
        if (scr.selectAll()) |sel| scr.select(sel) catch {};
    }

    /// Clear (#487), as xterm.js's: the scrollback and the rows above the
    /// cursor's go, its row at the top; nothing is sent to the program.
    /// A full-screen program's screen isn't touched (it'd draw over rows
    /// moved behind its back), nor the rows under a scroll region.
    pub fn clear(s: *Screen) void {
        if (s.altScreen()) return;
        s.clearSelection();
        const cur = s.term.screens.active.cursor;
        const region = s.term.scrolling_region;
        const whole = region.top == 0 and region.bottom + 1 == s.term.rows;
        if (cur.y > 0 and whole) {
            s.term.scrollUp(cur.y) catch return; // out of memory: left as it is
            s.term.setCursorPos(1, @as(usize, cur.x) + 1);
        }
        s.term.eraseDisplay(.scrollback, false);
    }

    /// A full-screen program's alternate screen is shown (mode 1049 and
    /// its kin): the screen and its keys are the program's.
    pub fn altScreen(s: *const Screen) bool {
        return s.term.screens.active_key == .alternate;
    }

    pub fn hasSelection(s: *const Screen) bool {
        return s.term.screens.active.selection != null;
    }

    /// The columns of visible row `y` that are selected, `[from, to)`;
    /// null when none are.
    pub fn selectedIn(s: *Screen, y: u16) ?[2]u16 {
        const scr = s.term.screens.active;
        const sel = scr.selection orelse return null;
        const pin = scr.pages.pin(.{ .viewport = .{ .y = y } }) orelse return null;
        const in = sel.containedRow(scr, pin) orelse return null;
        const tl = in.topLeft(scr);
        const br = in.bottomRight(scr);
        return .{ @intCast(tl.x), @intCast(br.x + 1) };
    }

    /// The selected text, soft-wrapped lines joined, blanks around it
    /// trimmed; null with nothing selected.
    pub fn selectionText(s: *Screen, gpa: std.mem.Allocator) !?[:0]const u8 {
        const scr = s.term.screens.active;
        const sel = scr.selection orelse return null;
        return try scr.selectionString(gpa, .{ .sel = sel, .trim = true });
    }

    /// The link at `at`, copied into `buf`: the program's (OSC 8), else
    /// a plain `http://`, `https://` or `file://` URL written there.
    /// ponytail: a plain URL is read on its row alone, not across a
    /// soft wrap; OSC 8 links are, being on every cell.
    pub fn linkAt(s: *Screen, at: At, buf: []u8) ?[]const u8 {
        const pin = s.pinAt(at) orelse return null;
        const rc = pin.rowAndCell();
        if (rc.cell.hyperlink) {
            const page = pin.node.page();
            if (page.lookupHyperlink(rc.cell)) |id| {
                const uri = page.hyperlink_set.get(page.memory, id).uri.slice(page.memory);
                if (uri.len <= buf.len) {
                    @memcpy(buf[0..uri.len], uri);
                    return buf[0..uri.len];
                }
            }
        }
        // The row as bytes, a byte a column (anything not ASCII ends a URL).
        var line: [1000]u8 = undefined;
        const row0 = s.pinAt(.{ .row = at.row, .col = 0 }) orelse return null;
        const cells = row0.cells(.all);
        const n = @min(cells.len, line.len);
        for (cells[0..n], line[0..n]) |*c, *b| {
            const cp = if (c.hasText()) c.codepoint() else ' ';
            b.* = if (cp < 0x7f and cp > ' ') @intCast(cp) else ' ';
        }
        const url = urlAt(line[0..n], at.col) orelse return null;
        if (url.len > buf.len) return null;
        @memcpy(buf[0..url.len], url);
        return buf[0..url.len];
    }

    pub const MouseAction = enum { press, release, motion };
    pub const MouseButton = enum { left, middle, right, wheel_up, wheel_down };

    const MouseOptions = vt.input.MouseEncodeOptions;
    const LastCell = @typeInfo(@typeInfo(@FieldType(MouseOptions, "last_cell")).optional.child).pointer.child;

    /// The program asked for the mouse (modes 9, 1000, 1002, 1003):
    /// presses, and with some modes motion, are its, not a selection's.
    pub fn mouseWanted(s: *const Screen) bool {
        return s.term.flags.mouse_event != .none;
    }

    /// A mouse event as the program asked for it (its mode and format:
    /// X10, UTF-8, SGR, urxvt, SGR pixels), into `out`: the bytes for
    /// its input, empty when it isn't told of this one (motion it didn't
    /// ask for, motion within the cell last told, a release in X10 mode).
    /// (`x`, `y`) is in pixels from the grid's top left, cells
    /// `cell_w` × `cell_h`; `held`: a button is down (a drag outside the
    /// grid is told only then).
    pub fn mouse(s: *Screen, action: MouseAction, button: ?MouseButton, x: f32, y: f32, mods: zui.Mods, cell_w: f32, cell_h: f32, held: bool, out: []u8) []const u8 {
        const cw: u32 = @intFromFloat(@max(1, @round(cell_w)));
        const ch: u32 = @intFromFloat(@max(1, @round(cell_h)));
        // Pixels as the encoder's whole-pixel cells see them.
        const px = x / @max(cell_w, 1) * @as(f32, @floatFromInt(cw));
        const py = y / @max(cell_h, 1) * @as(f32, @floatFromInt(ch));
        var w: std.Io.Writer = .fixed(out);
        vt.input.encodeMouse(&w, .{
            .action = switch (action) {
                .press => .press,
                .release => .release,
                .motion => .motion,
            },
            .button = if (button) |b| switch (b) {
                .left => .left,
                .middle => .middle,
                .right => .right,
                .wheel_up => .four,
                .wheel_down => .five,
            } else null,
            .mods = .{ .shift = mods.shift, .ctrl = mods.ctrl, .alt = mods.alt, .super = mods.super },
            .pos = .{ .x = px, .y = py },
        }, .{
            .event = s.term.flags.mouse_event,
            .format = s.term.flags.mouse_format,
            .size = .{
                .screen = .{ .width = @as(u32, s.term.cols) * cw, .height = @as(u32, s.term.rows) * ch },
                .cell = .{ .width = cw, .height = ch },
                .padding = .{},
            },
            .any_button_pressed = held,
            .last_cell = &s.last_mouse,
        }) catch return &.{};
        return w.buffered();
    }

    /// The title a program set (OSC 0 or 2); empty if none.
    pub fn title(s: *Screen) []const u8 {
        return s.term.getTitle() orelse "";
    }
};

/// The URL in `line` that column `col` is on, if any: a run of URL
/// characters from `http://`, `https://` or `file://`, closing
/// punctuation left off its end (as a sentence's full stop).
pub fn urlAt(line: []const u8, col: usize) ?[]const u8 {
    if (col >= line.len) return null;
    var from: usize = 0;
    while (from < line.len) {
        const rest = line[from..];
        const i = inline for (.{ "https://", "http://", "file://" }) |scheme| {
            if (std.mem.indexOf(u8, rest, scheme)) |k| break k;
        } else return null;
        // The earliest scheme from here.
        var start = from + i;
        inline for (.{ "https://", "http://", "file://" }) |scheme| if (std.mem.indexOf(u8, rest, scheme)) |k| {
            start = @min(start, from + k);
        };
        var end = start;
        while (end < line.len and urlByte(line[end])) end += 1;
        while (end > start and std.mem.indexOfScalar(u8, ".,;:!?'\")]}>", line[end - 1]) != null) {
            // A closing bracket the URL opened stays: (wiki/Foo_(bar)).
            if (line[end - 1] == ')' and std.mem.count(u8, line[start .. end - 1], "(") > std.mem.count(u8, line[start .. end - 1], ")")) break;
            end -= 1;
        }
        const scheme_end = std.mem.indexOf(u8, line[start..end], "://").? + 3;
        if (col >= start and col < end and end > start + scheme_end) return line[start..end];
        from = @max(end, start + 1);
    }
    return null;
}

fn urlByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "-._~:/?#[]@!$&'()*+,;=%", b) != null;
}

const testing = std.testing;
fn colorOf(v: vt.color.RGB) zui.Color {
    return .{ .r = v.r, .g = v.g, .b = v.b, .a = 255 };
}

fn rgbOf(c: zui.Color) vt.color.RGB {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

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

test "vt (#93): a plain URL under a column: its scheme to its end, closing punctuation off, a bracket it opened kept" {
    const line = "see https://example.com/a?b=1. and (http://x.org/wiki/F_(b)) or file:///tmp/a.txt";
    try testing.expectEqualStrings("https://example.com/a?b=1", urlAt(line, 4).?);
    try testing.expectEqualStrings("https://example.com/a?b=1", urlAt(line, 28).?);
    try testing.expectEqual(null, urlAt(line, 29)); // the full stop
    try testing.expectEqual(null, urlAt(line, 0));
    try testing.expectEqualStrings("http://x.org/wiki/F_(b)", urlAt(line, 40).?);
    try testing.expectEqualStrings("file:///tmp/a.txt", urlAt(line, line.len - 1).?);
    try testing.expectEqual(null, urlAt("https:// alone", 2));
    try testing.expectEqual(null, urlAt("x", 5));
}

test "vt (#93): selections by cell, word and line, kept on their text as it scrolls, read as text" {
    const s = try Screen.create(testing.allocator, testing.io, 4, 20, testColors());
    defer s.destroy();
    s.feed("one two-three four\r\nsecond line here");
    s.select(.{ .row = 0, .col = 4 }, .{ .row = 0, .col = 6 }, .cell);
    var t = (try s.selectionText(testing.allocator)).?;
    try testing.expectEqualStrings("two", t);
    testing.allocator.free(t);
    try testing.expectEqual([2]u16{ 4, 7 }, s.selectedIn(0).?);
    try testing.expectEqual(null, s.selectedIn(1));
    // Backwards, by word: from "four" back to "two-three".
    s.select(.{ .row = 0, .col = 15 }, .{ .row = 0, .col = 5 }, .word);
    t = (try s.selectionText(testing.allocator)).?;
    try testing.expectEqualStrings("two-three four", t);
    testing.allocator.free(t);
    s.select(.{ .row = 1, .col = 2 }, .{ .row = 1, .col = 2 }, .line);
    t = (try s.selectionText(testing.allocator)).?;
    try testing.expectEqualStrings("second line here", t);
    testing.allocator.free(t);
    // Output scrolls it up a row: the selection goes with its text.
    s.feed("\r\na\r\nb\r\nc");
    try testing.expectEqual(null, s.selectedIn(1));
    try testing.expect(s.selectedIn(0) != null);
    t = (try s.selectionText(testing.allocator)).?;
    try testing.expectEqualStrings("second line here", t);
    testing.allocator.free(t);
    s.clearSelection();
    try testing.expect(!s.hasSelection());
    try testing.expectEqual(null, try s.selectionText(testing.allocator));
}

test "vt (#93): a link under a cell: the program's (OSC 8) first, else a plain URL" {
    const s = try Screen.create(testing.allocator, testing.io, 3, 40, testColors());
    defer s.destroy();
    s.feed("\x1b]8;;https://a.example/x\x1b\\click\x1b]8;;\x1b\\ then https://b.example/y.");
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("https://a.example/x", s.linkAt(.{ .row = 0, .col = 2 }, &buf).?);
    try testing.expectEqual(null, s.linkAt(.{ .row = 0, .col = 7 }, &buf));
    try testing.expectEqualStrings("https://b.example/y", s.linkAt(.{ .row = 0, .col = 14 }, &buf).?);
    try testing.expectEqual(null, s.linkAt(.{ .row = 2, .col = 0 }, &buf));
    var small: [4]u8 = undefined;
    try testing.expectEqual(null, s.linkAt(.{ .row = 0, .col = 2 }, &small));
}

test "vt (#93): the mouse as the program asks: nothing until it does; presses, releases and the wheel in SGR; motion only in its modes, once a cell; X10's" {
    const s = try Screen.create(testing.allocator, testing.io, 10, 40, testColors());
    defer s.destroy();
    var buf: [64]u8 = undefined;
    try testing.expect(!s.mouseWanted());
    try testing.expectEqualStrings("", s.mouse(.press, .left, 25, 5, .{}, 10, 20, true, &buf));
    // Normal tracking, SGR format: cell (2, 0) is "3;1" (1-based).
    s.feed("\x1b[?1000h\x1b[?1006h");
    try testing.expect(s.mouseWanted());
    try testing.expectEqualStrings("\x1b[<0;3;1M", s.mouse(.press, .left, 25, 5, .{}, 10, 20, true, &buf));
    try testing.expectEqualStrings("\x1b[<0;3;1m", s.mouse(.release, .left, 25, 5, .{}, 10, 20, false, &buf));
    try testing.expectEqualStrings("\x1b[<2;5;2M", s.mouse(.press, .right, 45, 25, .{}, 10, 20, true, &buf));
    try testing.expectEqualStrings("\x1b[<18;5;2M", s.mouse(.press, .right, 45, 25, .{ .ctrl = true }, 10, 20, true, &buf));
    try testing.expectEqualStrings("\x1b[<64;1;1M", s.mouse(.press, .wheel_up, 1, 1, .{}, 10, 20, false, &buf));
    try testing.expectEqualStrings("\x1b[<65;1;1M", s.mouse(.press, .wheel_down, 1, 1, .{}, 10, 20, false, &buf));
    // Motion isn't told in mode 1000.
    try testing.expectEqualStrings("", s.mouse(.motion, null, 55, 5, .{}, 10, 20, false, &buf));
    // Mode 1003: all motion, once per cell.
    s.feed("\x1b[?1003h");
    try testing.expectEqualStrings("\x1b[<35;6;1M", s.mouse(.motion, null, 55, 5, .{}, 10, 20, false, &buf));
    try testing.expectEqualStrings("", s.mouse(.motion, null, 57, 6, .{}, 10, 20, false, &buf));
    try testing.expectEqualStrings("\x1b[<32;7;1M", s.mouse(.motion, .left, 65, 5, .{}, 10, 20, true, &buf));
    // Cells of a fractional size: the column the pixel is in.
    try testing.expectEqualStrings("\x1b[<0;4;1M", s.mouse(.press, .left, 3.5 * 8.4, 2, .{}, 8.4, 17.5, true, &buf));
    // X10 format (no 1006): ESC [ M and bytes 32 over.
    s.feed("\x1b[?1006l\x1b[?1003l\x1b[?1000h");
    try testing.expectEqualStrings("\x1b[M\x20\x23\x21", s.mouse(.press, .left, 25, 5, .{}, 10, 20, true, &buf));
    s.feed("\x1b[?1000l");
    try testing.expect(!s.mouseWanted());
}

test "vt (#298 review): OSC 10/11 queries answer the theme's colors; a program's own default colors are the ones drawn; a theme change keeps them" {
    const tc = testColors();
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, tc);
    defer s.destroy();
    s.feed("\x1b]11;?\x1b\\");
    var want: [64]u8 = undefined;
    const bg = try std.fmt.bufPrint(&want, "rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}", .{ tc.background.r, tc.background.r, tc.background.g, tc.background.g, tc.background.b, tc.background.b });
    try testing.expect(std.mem.indexOf(u8, s.replies(), bg) != null);
    s.written(s.replies().len);
    // The program sets its own foreground and background.
    s.feed("\x1b]10;rgb:12/34/56\x1b\\\x1b]11;rgb:01/02/03\x1b\\a");
    var buf: [10]Screen.Cell = undefined;
    var r = s.row(0, &buf);
    try testing.expectEqual(zui.Color{ .r = 0x12, .g = 0x34, .b = 0x56, .a = 255 }, r[0].fg);
    try testing.expectEqual(zui.Color{ .r = 1, .g = 2, .b = 3, .a = 255 }, r[0].bg);
    try testing.expectEqual(zui.Color{ .r = 1, .g = 2, .b = 3, .a = 255 }, s.drawnColors().background);
    // A theme change: the program's still win; reset, the theme's.
    try s.setColors(tc);
    r = s.row(0, &buf);
    try testing.expectEqual(zui.Color{ .r = 0x12, .g = 0x34, .b = 0x56, .a = 255 }, r[0].fg);
    s.feed("\x1b]110\x1b\\\x1b]111\x1b\\");
    r = s.row(0, &buf);
    try testing.expectEqual(tc.foreground, r[0].fg);
    try testing.expectEqual(tc.background, s.drawnColors().background);
}

test "vt (#332 review): with no color of a program's own, the theme's are drawn as they are, alpha kept" {
    var tc = testColors();
    tc.background.a = 128;
    tc.foreground.a = 200;
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, tc);
    defer s.destroy();
    try testing.expectEqual(tc.background, s.drawnColors().background);
    try testing.expectEqual(tc.foreground, s.drawnColors().foreground);
    try testing.expectEqual(tc.cursor, s.drawnColors().cursor);
}

test "vt (#487 review): Clear leaves a full-screen program's alternate screen alone, and a scroll region's rows" {
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, testColors());
    defer s.destroy();
    s.feed("\x1b[?1049hone\r\ntwo\r\nthree");
    try testing.expect(s.altScreen());
    const before = try s.plain(testing.allocator);
    defer testing.allocator.free(before);
    s.clear();
    const after = try s.plain(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    // Back on the primary screen, under a scroll region: nothing moves.
    s.feed("\x1b[?1049l\x1b[2J\x1b[Ha\r\nb\r\nc\x1b[1;2r\x1b[3;1H");
    try testing.expect(!s.altScreen());
    const held = try s.plain(testing.allocator);
    defer testing.allocator.free(held);
    s.clear();
    const kept = try s.plain(testing.allocator);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(held, kept);
}

test "vt (#487): Select All takes the text on screen and in the scrollback; Clear keeps the cursor's line at the top, nothing above it" {
    const s = try Screen.create(testing.allocator, testing.io, 3, 10, testColors());
    defer s.destroy();
    s.feed("one\r\ntwo\r\nthree\r\nfour\r\n$ ls");
    s.selectAll();
    const all = (try s.selectionText(testing.allocator)).?;
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("one\ntwo\nthree\nfour\n$ ls", all);
    s.clear();
    try testing.expect(!s.hasSelection());
    const after = try s.plain(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("$ ls", after);
    s.scroll(-3);
    var buf: [10]Screen.Cell = undefined;
    try testing.expectEqual('$', s.row(0, &buf)[0].cp);
}
