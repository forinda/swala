// SPDX-License-Identifier: MIT

//! The terminal dock (#93): a real shell (`/bin/sh`) on a pty, drawn on
//! headless frames, keys sent to it, the dock toggled and given the keys.

const std = @import("std");
const builtin = @import("builtin");
const pty = @import("../../terminal/pty.zig");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

fn open(h: *Harness) !void {
    try h.init("hello\n");
    try h.w.resize(640, 360, 1);
    h.view.terminals.gpa = std.testing.allocator;
    h.view.terminals.io = std.testing.io;
    try h.frame();
}

/// The terminal's node: its label and what the screen shows.
fn termNode(h: *Harness) ?zui.semantics.Node {
    for (h.ui.semantics) |n| if (n.role == .document and std.mem.startsWith(u8, n.label, "Terminal ")) return n;
    return null;
}

/// Frames until the terminal shows `want` (at most 5 s of real time).
fn waitFor(h: *Harness, want: []const u8) !void {
    var waited: usize = 0;
    while (waited < 5000) : (waited += 5) {
        try h.frame();
        if (termNode(h)) |n| if (std.mem.indexOf(u8, n.value, want) != null) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    std.debug.print("terminal shows:\n{s}\n", .{if (termNode(h)) |n| n.value else "(no terminal)"});
    return error.TestNotShown;
}

test "terminal (#93): Ctrl+` opens a shell in the dock with the keys; typed text and Enter reach it, its output is drawn; Ctrl+` again hides it, the text has the keys" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.terminals.shown);
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    // Typed, as text and keys; `$((…))` proves the shell ran it.
    h.w.inject(.{ .text = .init("echo got$((40+2))") });
    h.key(.enter, .{});
    try waitFor(&h, "got42");
    const n = termNode(&h).?;
    try std.testing.expect(std.mem.startsWith(u8, n.label, "Terminal 1: "));
    // The editor's keys don't reach the text meanwhile.
    try harness.expectContents(&h, "hello\n");
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.terminals.shown);
    try std.testing.expect(termNode(&h) == null);
    try std.testing.expect(harness.docNode(&h.ui).state.focused);
    // Shown again: the same shell, its output kept.
    h.key(.grave, .{ .ctrl = true });
    try waitFor(&h, "got42");
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
}

test "terminal (#93): Ctrl+C is the shell's, not copy; the size follows the dock; a shell that exits says so; Ctrl+Shift+` opens another" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const t = h.view.terminals.current().?;
    // `stty size` says the rows and columns the grid has.
    h.w.inject(.{ .text = .init("stty size") });
    h.key(.enter, .{});
    var want: [32]u8 = undefined;
    try waitFor(&h, try std.fmt.bufPrint(&want, "{d} {d}", .{ t.rows, t.cols }));
    // A bigger window: a bigger grid, the shell told.
    const before = t.cols;
    try h.w.resize(900, 420, 1);
    try h.frame();
    try std.testing.expect(t.cols > before);
    h.w.inject(.{ .text = .init("clear; stty size") });
    h.key(.enter, .{});
    try waitFor(&h, try std.fmt.bufPrint(&want, "{d} {d}", .{ t.rows, t.cols }));
    // A long sleep interrupted by Ctrl+C: the prompt again, then exit.
    h.w.inject(.{ .text = .init("sleep 30; echo slept") });
    h.key(.enter, .{});
    try h.frame();
    h.key(.c, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("echo after$((1+1))") });
    h.key(.enter, .{});
    try waitFor(&h, "after2");
    try std.testing.expect(std.mem.indexOf(u8, termNode(&h).?.value, "\nslept") == null);
    h.w.inject(.{ .text = .init("exit 7") });
    h.key(.enter, .{});
    try waitFor(&h, "[Process exited with code 7]");
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    try std.testing.expectEqual(1, h.view.terminals.active);
    try std.testing.expect(std.mem.startsWith(u8, termNode(&h).?.label, "Terminal 2: "));
    // Closing the first leaves the second.
    h.view.terminals.close(0, null);
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expectEqual(0, h.view.terminals.active);
}

test "terminal (#93): Escape is the shell's (vi needs it), the keys stay on the terminal; F6 moves on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(!termNode(&h).?.state.focused);
}

test "terminal (#93): an agent or remote client can't open or toggle a terminal" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const commands = @import("../../commands.zig");
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "toggle_terminal", null));
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "new_terminal", null));
    try std.testing.expect(!h.view.terminals.shown and !h.view.terminals.want_new);
}

/// The middle of cell (`row`, `col`) of the shown terminal's grid.
fn cellPoint(h: *Harness, row: f32, col: f32) zui.Event.Point {
    const p = &h.view.terminals;
    return .{ .x = p.grid_rect.x + (col + 0.5) * p.cell.w, .y = p.grid_rect.y + (row + 0.5) * p.cell.h };
}

fn press(h: *Harness, at: zui.Event.Point, pressed: bool, time: u32, mods: zui.Mods) void {
    h.w.inject(.{ .pointer_motion = at });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = pressed, .x = at.x, .y = at.y, .time = time, .mods = mods } });
}

/// A shell in the dock showing two known lines at its top.
fn twoLines(h: *Harness) !void {
    try open(h);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("clear; printf 'alpha beta-gamma delta\\nsee https://ex.ample/p.\\n'") });
    h.key(.enter, .{});
    try waitFor(h, "see https://ex.ample/p.");
}

test "terminal (#93): a drag selects, made the primary selection; Ctrl+Shift+C copies it; double and triple clicks select a word and a line" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try twoLines(&h);
    defer h.deinit();
    const t = h.view.terminals.current().?;
    // A drag from "beta" into "delta".
    press(&h, cellPoint(&h, 0, 6), true, 1000, .{});
    try h.frame();
    h.w.inject(.{ .pointer_motion = cellPoint(&h, 0, 18) });
    try h.frame();
    press(&h, cellPoint(&h, 0, 18), false, 1050, .{});
    try h.frame();
    try std.testing.expectEqualStrings("beta-gamma de", h.w.primarySelection().?);
    h.key(.c, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("beta-gamma de", h.w.clipboard().?);
    // Two presses on one cell: its word ("-" inside it). Three: the line.
    for ([_]u32{ 5000, 5100 }) |time| {
        press(&h, cellPoint(&h, 0, 8), true, time, .{});
        press(&h, cellPoint(&h, 0, 8), false, time + 10, .{});
    }
    try h.frame();
    try std.testing.expectEqualStrings("beta-gamma", h.w.primarySelection().?);
    press(&h, cellPoint(&h, 0, 8), true, 5200, .{});
    press(&h, cellPoint(&h, 0, 8), false, 5210, .{});
    try h.frame();
    try std.testing.expectEqualStrings("alpha beta-gamma delta", h.w.primarySelection().?);
    // Shift+click extends from where the selection started.
    press(&h, cellPoint(&h, 0, 0), true, 9000, .{});
    press(&h, cellPoint(&h, 0, 0), false, 9010, .{});
    press(&h, cellPoint(&h, 1, 2), true, 9900, .{ .shift = true });
    press(&h, cellPoint(&h, 1, 2), false, 9910, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("alpha beta-gamma delta\nsee", h.w.primarySelection().?);
    // A single click clears it; Ctrl+Shift+C with nothing selected
    // copies nothing and sends nothing.
    press(&h, cellPoint(&h, 1, 0), true, 20000, .{});
    press(&h, cellPoint(&h, 1, 0), false, 20010, .{});
    try h.frame();
    try std.testing.expect(!t.screen.hasSelection());
    h.key(.c, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("beta-gamma de", h.w.clipboard().?);
    try std.testing.expectEqual(0, t.input.items.len);
}

test "terminal (#93): a hand over a link; Ctrl+click opens it (said when it can't), a plain click doesn't" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try twoLines(&h);
    defer h.deinit();
    h.w.inject(.{ .pointer_motion = cellPoint(&h, 1, 8) });
    try h.frame();
    try std.testing.expectEqual(.pointer, h.w.cursor);
    h.w.inject(.{ .pointer_motion = cellPoint(&h, 0, 1) });
    try h.frame();
    try std.testing.expectEqual(.text, h.w.cursor);
    press(&h, cellPoint(&h, 1, 8), true, 100, .{});
    press(&h, cellPoint(&h, 1, 8), false, 110, .{});
    try h.frame();
    try std.testing.expectEqual(0, h.view.notice.len);
    // No portal in a test: it says so.
    press(&h, cellPoint(&h, 1, 8), true, 9000, .{ .ctrl = true });
    press(&h, cellPoint(&h, 1, 8), false, 9010, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "portal") != null);
}

test "terminal (#93): a link's target shows in a tooltip before it's opened, an OSC 8 link's too (its text may say otherwise)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("clear; printf '\\033]8;;https://evil.example/\\033\\\\https://good.example\\033]8;;\\033\\\\ end\\n'") });
    h.key(.enter, .{});
    try waitFor(&h, "good.example end");
    h.w.inject(.{ .pointer_motion = cellPoint(&h, 0, 3) });
    try h.frame();
    try h.frame();
    const tip = for (h.ui.semantics) |n| {
        if (n.role == .tooltip) break n;
    } else return error.TestNoTooltip;
    try std.testing.expectEqualStrings("https://evil.example/ (Ctrl+click to open)", tip.label);
}

test "terminal (#93): Ctrl+click on a file link opens the file in a tab here, never in the desktop's app" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &rb)];
    // Wide enough for the link on one row (a plain URL is read per row).
    try h.w.resize(1600, 360, 1);
    try h.frame();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var cmd: [512]u8 = undefined;
    h.w.inject(.{ .text = .init(try std.fmt.bufPrint(&cmd, "clear; printf 'file://{s}/a%%2Etxt\\n'", .{root})) });
    h.key(.enter, .{});
    try waitFor(&h, "a%2Etxt\n");
    press(&h, cellPoint(&h, 0, 3), true, 100, .{ .ctrl = true });
    press(&h, cellPoint(&h, 0, 3), false, 110, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var want: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/a.txt", .{root}), p.opened.items);
    try std.testing.expectEqual(0, h.view.notice.len);
}

test "terminal (#93): a program that takes the mouse is told presses, releases and the wheel; Shift keeps them swala's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    // Normal tracking in SGR form; `cat` reads, the tty echoes what it
    // gets (ESC as ^[).
    h.w.inject(.{ .text = .init("clear; printf '\\033[?1000h\\033[?1006h'; cat") });
    h.key(.enter, .{});
    try h.frame();
    var n: usize = 0;
    while (!h.view.terminals.current().?.screen.mouseWanted()) : (n += 1) {
        if (n > 1000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        try h.frame();
    }
    press(&h, cellPoint(&h, 2, 4), true, 100, .{});
    press(&h, cellPoint(&h, 2, 4), false, 110, .{});
    try waitFor(&h, "^[[<0;5;3M^[[<0;5;3m");
    try std.testing.expect(!h.view.terminals.current().?.screen.hasSelection());
    h.w.inject(.{ .pointer_motion = cellPoint(&h, 1, 1) });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 1, .steps_y = 1 } });
    try waitFor(&h, "^[[<65;2;2M");
    // Shift: a double click selects a word, nothing is told.
    for ([_]u32{ 5000, 5100 }) |time| {
        press(&h, cellPoint(&h, 0, 1), true, time, .{ .shift = true });
        press(&h, cellPoint(&h, 0, 1), false, time + 10, .{ .shift = true });
    }
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, termNode(&h).?.value, "^[[<0;2;1") == null);
    try std.testing.expect(h.view.terminals.current().?.screen.hasSelection());
}

/// What the terminal last announced (its status node), or "".
fn announced(h: *Harness) []const u8 {
    for (h.ui.semantics) |n| if (n.role == .status and std.mem.startsWith(u8, n.label, "Terminal: ")) return n.label;
    return "";
}

test "terminal (#95): the screen's node has the cursor as its caret, output is announced politely (not typing's echo), the dock is labelled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var panel: ?zui.semantics.Node = null;
    for (h.ui.semantics) |n| if (n.role == .tab_panel and std.mem.startsWith(u8, n.label, "Terminal 1: ")) {
        panel = n;
    };
    try std.testing.expect(panel != null);
    h.w.inject(.{ .text = .init("printf 'one\\ntwo\\nthree\\n'") });
    h.key(.enter, .{});
    try waitFor(&h, "\nthree");
    var n: usize = 0;
    while (std.mem.indexOf(u8, announced(&h), "three") == null) : (n += 1) {
        if (n > 200) return error.TestNotAnnounced;
        h.w.advance(100);
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        try h.frame();
    }
    // The last lines, the command's output among them.
    try std.testing.expect(std.mem.indexOf(u8, announced(&h), "two") != null);
    // The prompt after it announced in its turn, and quiet a while: an
    // announcement still waiting would read the screen with the typing
    // on it (slow machines: the prompt comes after "three" is said).
    var quiet: usize = 0;
    n = 0;
    while (quiet < 5) : (n += 1) {
        if (n > 400) return error.TestNotQuiet;
        quiet = if (h.view.terminals.current().?.heard) 0 else quiet + 1;
        h.w.advance(100);
        try std.testing.io.sleep(.fromMilliseconds(20), .awake);
        try h.frame();
    }
    // Typing's echo isn't announced; the caret is after it.
    h.w.inject(.{ .text = .init("xyz") });
    try waitFor(&h, "xyz");
    for (0..10) |_| {
        h.w.advance(100);
        try h.frame();
    }
    try std.testing.expect(std.mem.indexOf(u8, announced(&h), "xyz") == null);
    const node = termNode(&h).?;
    const caret = node.caret orelse return error.TestNoCaret;
    try std.testing.expectEqual(caret.at, caret.anchor);
    try std.testing.expect(std.mem.endsWith(u8, node.value[0..caret.at], "xyz"));
}

test "terminal (#95): keyboard only, Ctrl+PageUp/Down move between terminals and Enter closes one that ended" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.active);
    h.key(.page_up, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.active);
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.active);
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.active);
    h.w.inject(.{ .text = .init("exit") });
    h.key(.enter, .{});
    try waitFor(&h, "Press Enter to close");
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(std.mem.startsWith(u8, termNode(&h).?.label, "Terminal 2: "));
}

test "terminal (#93): bold and italic text is drawn bold and italic (synthetic, the editor's one face)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.w.resize(800, 900, 1);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("clear; printf '\\033[1mQ\\033[0m \\033[3mZ\\033[0m \\033[1;3mW\\033[0m J\\n'") });
    h.key(.enter, .{});
    try waitFor(&h, "Q Z W J");
    var f = try h.ui.begin(800, 900, 1);
    try h.view.build(&f);
    try f.end();
    const grid = h.view.terminals.grid_rect;
    var seen: [4]?zui.DrawList.FontStyle = .{ null, null, null, null };
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.y > grid.y and c.glyph.x >= grid.x) {
        for ("QZWJ", 0..) |ch, i| if (c.glyph.id == h.font.glyphIndex(ch)) {
            seen[i] = c.glyph.synthetic;
        };
    };
    try std.testing.expectEqual(zui.DrawList.FontStyle{ .bold = true }, seen[0].?);
    try std.testing.expectEqual(zui.DrawList.FontStyle{ .italic = true }, seen[1].?);
    try std.testing.expectEqual(zui.DrawList.FontStyle{ .bold = true, .italic = true }, seen[2].?);
    try std.testing.expectEqual(zui.DrawList.FontStyle{}, seen[3].?);
}

/// Whether the pixel at `dx` across the cursor's cell (a fraction), half
/// way down, is the cursor's color.
fn cursorPixel(h: *Harness, dx: f32) bool {
    const t = h.view.terminals.current().?;
    const cur = t.screen.cursor();
    const p = h.view.terminals;
    const x: i32 = @intFromFloat(@floor(p.grid_rect.x + (@as(f32, @floatFromInt(cur.col)) + dx) * p.cell.w));
    const y: i32 = @intFromFloat(@floor(p.grid_rect.y + (@as(f32, @floatFromInt(cur.row)) + 0.5) * p.cell.h));
    return h.w.bitmap().get(x, y) == zui.Bitmap.pack(t.screen.drawnColors().cursor);
}

test "terminal (#93): the cursor in the shape the program sets (DECSCUSR), blinking at the desktop's pace when it asks" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.w.resize(800, 900, 1);
    h.ui.system.caret_blink_ms = 1000;
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    // A blinking bar.
    h.w.inject(.{ .text = .init("clear; printf '\\033[5 q'") });
    h.key(.enter, .{});
    var n: usize = 0;
    while (h.view.terminals.current().?.screen.cursor().style != .bar) : (n += 1) {
        if (n > 1000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        try h.frame();
    }
    for (0..20) |_| {
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        try h.frame();
    }
    h.w.advance(10);
    try h.frame();
    try std.testing.expect(cursorPixel(&h, 0.05));
    try std.testing.expect(!cursorPixel(&h, 0.6));
    h.w.advance(600); // past half a blink: off
    try h.frame();
    try std.testing.expect(!cursorPixel(&h, 0.05));
    h.w.advance(500); // on again
    try h.frame();
    try std.testing.expect(cursorPixel(&h, 0.05));
    // The desktop says don't blink: it holds still.
    h.ui.system.caret_blink = false;
    h.w.advance(600);
    try h.frame();
    try std.testing.expect(cursorPixel(&h, 0.05));
    // An underline: at the cell's foot, not its middle.
    h.w.inject(.{ .text = .init("printf '\\033[4 q'") });
    h.key(.enter, .{});
    n = 0;
    while (h.view.terminals.current().?.screen.cursor().style != .underline) : (n += 1) {
        if (n > 1000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        try h.frame();
    }
    try h.frame();
    try std.testing.expect(!cursorPixel(&h, 0.05));
    try std.testing.expect(!cursorPixel(&h, 0.5));
}

test "terminal (#298 review): a paste that arrives after the terminal changed isn't typed into another" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const first = h.view.terminals.current().?.number;
    // Ctrl+Shift+V on the first, the clipboard not read yet; another
    // terminal opened before it comes.
    h.view.terminal_paste = first;
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.terminals.current().?.number != first);
    _ = try h.w.setClipboard("echo PASTED_HERE\n");
    h.w.inject(.paste);
    try h.frame();
    try std.testing.expectEqual(null, h.view.terminal_paste);
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, termNode(&h).?.value, "PASTED_HERE") == null);
}

test "terminal (#298 review): the text's paste answered after the terminal took the focus goes to the text" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    // Ctrl+V in the text, the clipboard not read yet; then the terminal.
    h.view.paste_wanted = true;
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = try h.w.setClipboard("PASTED ");
    h.w.inject(.paste);
    try h.frame();
    try std.testing.expect(!h.view.paste_wanted);
    const b = &h.editor.buffer;
    const all = try b.text.dupe(std.testing.allocator, 0, b.len());
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "PASTED ") != null);
}

test "terminal (#298 review): Ctrl+K Ctrl+T picks a theme from the terminal; Ctrl+K then another key is the shell's, both strokes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.k, .{ .ctrl = true });
    h.key(.t, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.theme_pick.wanted);
    h.view.theme_pick.wanted = false;
    h.view.palette_open = false;
    try h.frame();
    // A chord that comes to nothing: Ctrl+K and the key, the shell's.
    h.w.inject(.{ .text = .init("cat -v") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    h.key(.k, .{ .ctrl = true });
    h.key(.q, .{ .ctrl = true, .alt = true });
    h.w.inject(.{ .text = .init("Z") });
    h.key(.enter, .{});
    try waitFor(&h, "^K");
}

test "terminal: Ctrl+J toggles the panel from the terminal, never the shell's LF running a half-typed line" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    try std.testing.expect(!h.view.problems.open);
    h.w.inject(.{ .text = .init("echo RAN$((40+2))") });
    try waitFor(&h, "RAN$((40+2))");
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    // The panel hidden (#369: Ctrl+J is the whole panel's).
    try std.testing.expect(!h.view.dock.open);
    // Ctrl+J as LF would have run the line: given time, no output.
    for (0..20) |_| {
        try h.frame();
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    h.key(.j, .{ .ctrl = true }); // back on the terminal, the same one
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(std.mem.indexOf(u8, termNode(&h).?.value, "RAN42") == null);
}

test "terminal: the zoom keys zoom the terminal (#398) and the window from the terminal, none reaching the shell" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("cat -v") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    h.key(.equal, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.terminal_zoom > 100);
    h.key(.minus, .{ .ctrl = true });
    h.key(.minus, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.terminal_zoom < 100);
    h.key(.@"0", .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(100, h.view.terminal_zoom);
    try std.testing.expectEqual(100, h.view.zoom); // the text's left as it was
    const window = h.view.window_zoom;
    h.key(.equal, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.ui.zoom > @as(f32, @floatFromInt(window)) / 100);
    h.key(.minus, .{ .ctrl = true, .shift = true });
    h.key(.minus, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.ui.zoom < @as(f32, @floatFromInt(window)) / 100);
    h.key(.@"0", .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(window)) / 100, h.ui.zoom, 0.001);
    // Nothing typed before Z: `cat -v` echoes the line as it came.
    h.w.inject(.{ .text = .init("Z") });
    h.key(.enter, .{});
    try waitFor(&h, "\nZ\nZ");
}

test "terminal (#298 review): text after a wide character is drawn at its own column, not on the wide one's second cell" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.w.resize(800, 900, 1);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("clear; printf '\\344\\270\\255Q\\n'") });
    h.key(.enter, .{});
    try waitFor(&h, "中Q");
    var f = try h.ui.begin(800, 900, 1);
    try h.view.build(&f);
    try f.end();
    const p = &h.view.terminals;
    const grid = p.grid_rect;
    var qx: ?f32 = null;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.y > grid.y and c.glyph.y < grid.y + 2 * p.cell.h and c.glyph.id == h.font.glyphIndex('Q')) {
        qx = c.glyph.x;
    };
    // Q is in column 2: 中 takes columns 0 and 1.
    try std.testing.expect(qx.? >= grid.x + 2 * p.cell.w - 1);
}

/// Whether process `pid` is still there (running or a zombie).
fn processThere(pid: i32) bool {
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/proc/{d}", .{pid}) catch unreachable;
    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
    return true;
}

test "terminal (#298 review): a tab closed before its shell has ended: the shell is reaped once it ends, no zombie left" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    // Hangups ignored a while: the shell outlives the tab's closing.
    h.w.inject(.{ .text = .init("trap '' HUP; echo READY; sleep 0.3") });
    h.key(.enter, .{});
    try waitFor(&h, "READY\n");
    const pid = h.view.terminals.current().?.pty.pid;
    h.view.terminals.close(h.view.terminals.active, null);
    var waited: usize = 0;
    while (processThere(pid)) : (waited += 10) {
        if (waited > 3000) return error.TestZombie;
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
        try h.frame();
    }
}

test "terminal (#332 review): Ctrl+K, Ctrl+K, then a key of no chord: both Ctrl+Ks the shell's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("cat -v") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    h.key(.k, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.q, .{ .ctrl = true, .alt = true });
    h.w.inject(.{ .text = .init("Z") });
    h.key(.enter, .{});
    try waitFor(&h, "^K^K");
}

test "terminal (#332 review): a chord stroke held before Ctrl+Shift+V reaches the shell before the pasted text" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("cat -v") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    _ = try h.w.setClipboard("PQ");
    h.key(.k, .{ .ctrl = true });
    h.key(.v, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.w.inject(.paste);
    try h.frame();
    h.key(.enter, .{});
    try waitFor(&h, "^KPQ");
}

test "terminal (#332 review): a chord that starts with a key typing text isn't held over the terminal: the text is the shell's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.view.keymap.bind("a b", .select_theme);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("echo ") });
    // As a keyboard sends them: the press, its text, the release.
    for ([_]struct { zui.Key, []const u8 }{ .{ .a, "a" }, .{ .x, "x" } }) |kt| {
        h.w.inject(.{ .key = .{ .sym = kt[0], .code = 0, .mods = .{}, .pressed = true } });
        h.w.inject(.{ .text = .init(kt[1]) });
        h.w.inject(.{ .key = .{ .sym = kt[0], .code = 0, .mods = .{}, .pressed = false } });
    }
    // Upper-cased by the shell: its output, told apart from the line
    // typed, wherever the prompt lands (on CI the typed line can echo
    // before the prompt, putting the output after a "$ ").
    h.w.inject(.{ .text = .init("ZZ | tr a-z A-Z") });
    h.key(.enter, .{});
    try waitFor(&h, "AXZZ");
}

test "terminal (#310): the editor's font and size unless terminal.font and terminal.font_size say; the grid follows" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const p = &h.view.terminals;
    const t = p.current().?;
    // Unset: the editor's cell, following the editor's size.
    const editor_w = @max(1, zui.text.width(h.view.faces, "0", h.view.textSize()));
    try std.testing.expectEqual(editor_w, p.cell.w);
    h.view.options.font_size = 20;
    try h.frame();
    try std.testing.expectEqual(@max(1, zui.text.width(h.view.faces, "0", h.view.textSize())), p.cell.w);
    const cols_editor = t.cols;
    // Its own size: a bigger cell, fewer columns, the pty told.
    h.view.options.terminal_font_size = 30;
    try h.frame();
    try std.testing.expectEqual(@max(1, zui.text.width(h.view.faces, "0", 30)), p.cell.w);
    try std.testing.expect(t.cols < cols_editor);
    h.w.inject(.{ .text = .init("stty size") });
    h.key(.enter, .{});
    var want: [32]u8 = undefined;
    try waitFor(&h, try std.fmt.bufPrint(&want, "{d} {d}", .{ t.rows, t.cols }));
    // Its own font: measured in it.
    var sans = try zui.Font.parse(zui.fonts.sans);
    const faces = [_]zui.text.Face{.{ .font = &sans, .id = try h.ui.glyphs.addFont(sans) }};
    h.view.terminal_faces = &faces;
    defer h.view.terminal_faces = &.{};
    try h.frame();
    try std.testing.expectEqual(@max(1, zui.text.width(&faces, "0", 30)), p.cell.w);
}

const Profile = @import("../../config.zig").Profile;

test "terminal (#311): the default profile's program, args and env reach the pty; its tab says the profile" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{.{ .name = "probe", .path = "/bin/sh", .args = &.{ "-c", "printf '\\033]0;ttl\\007'; echo \"ENV=$PROBE ARG=$0\"; exec /bin/sh", "zero" }, .env = &.{.{ .name = "PROBE", .value = "hi" }} }};
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = "probe";
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try waitFor(&h, "ENV=hi ARG=zero");
    try h.frame();
    try std.testing.expectEqualStrings("Terminal 1: probe — ttl", termNode(&h).?.label);
}

test "terminal (#556 review): Open in Terminal's folder over the default profile's cwd" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "asked");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const asked = pb[0..try tmp.dir.realPathFile(std.testing.io, "asked", &pb)];
    const profiles = [_]Profile{.{ .name = "probe", .path = "/bin/sh", .args = &.{ "-c", "echo \"AT=$(pwd)\"; exec /bin/sh" }, .cwd = "/" }};
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = "probe";
    h.view.terminals.openIn(asked);
    try h.frame();
    try h.frame();
    var want: [std.fs.max_path_bytes + 3]u8 = undefined;
    try waitFor(&h, try std.fmt.bufPrint(&want, "AT={s}", .{asked}));
}

test "terminal (#311): a profile whose program isn't there is said; no shell starts in its place" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{.{ .name = "gone", .path = "no-such-shell-311" }};
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = "gone";
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.list.items.len);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "gone") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "no-such-shell-311") != null);
}

test "terminal (#311): Create New Terminal (With Profile) lists the profiles; the one picked opens" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{ .{ .name = "first", .path = "/bin/sh" }, .{ .name = "second", .path = "/bin/sh", .args = &.{ "-c", "echo picked-second; exec /bin/sh" } } };
    h.view.terminals.profiles = &profiles;
    try harness.runJsonForTest(&h.view, "{\"new_terminal_with_profile\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    h.w.inject(.{ .text = .init("second") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try waitFor(&h, "picked-second");
    try std.testing.expect(std.mem.startsWith(u8, termNode(&h).?.label, "Terminal 1: second"));
}

test "terminal (#353 review): the profile palette takes the text typed in the shortcut's frame, not the find bar" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{ .{ .name = "first", .path = "/bin/sh" }, .{ .name = "second", .path = "/bin/sh" } };
    h.view.terminals.profiles = &profiles;
    try h.view.keymap.bind("ctrl+alt+p", .new_terminal_with_profile);
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.find_bar.find.revealed);
    // The shortcut and text in one frame.
    h.key(.p, .{ .ctrl = true, .alt = true });
    h.w.inject(.{ .text = .init("sec") });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expectEqualStrings("sec", h.view.palette_query.items);
    try std.testing.expectEqualStrings("", h.view.find_bar.find.query.items);
}

test "terminal (#353 review): the Plugins view's key passes the shell" {
    try std.testing.expect(@import("../input.zig").terminalPasses(.show_plugins));
}

test "terminal (#353 review): a long profile name and a title: the tab's label cut, not empty" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const long = "pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp"; // 60 bytes
    const profiles = [_]Profile{.{ .name = long, .path = "/bin/sh", .args = &.{ "-c", "printf '\\033]0;ttl\\007'; echo ready-353; exec /bin/sh" } }};
    h.view.terminals.profiles = &profiles;
    h.view.terminals.default_profile = long;
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try waitFor(&h, "ready-353");
    try h.frame();
    const label = termNode(&h).?.label;
    try std.testing.expect(std.mem.startsWith(u8, label, "Terminal 1: ppppp"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(label));
}

test "terminal (#353 review): the profile picked is opened by name, though the list was reordered; one gone said; the limit takes the pick" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const before = [_]Profile{ .{ .name = "bash", .path = "/bin/sh", .args = &.{ "-c", "echo was-bash; exec /bin/sh" } }, .{ .name = "fish", .path = "/bin/sh", .args = &.{ "-c", "echo was-fish; exec /bin/sh" } } };
    const after = [_]Profile{ before[1], before[0] };
    h.view.terminals.profiles = &before;
    h.view.terminals.openProfile(1); // fish
    h.view.terminals.profiles = &after; // a reload, before it opens
    try h.frame();
    try h.frame();
    try waitFor(&h, "was-fish");
    // Gone by then: said, nothing run.
    const only = [_]Profile{before[0]};
    h.view.terminals.profiles = &before;
    h.view.terminals.openProfile(1);
    h.view.terminals.profiles = &only;
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "fish is gone") != null);
}

test "terminal (#353 review): a profile picked at the terminals' limit is dropped, not opened by the next new terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const profiles = [_]Profile{.{ .name = "fish", .path = "/bin/sh" }};
    h.view.terminals.profiles = &profiles;
    for (0..8) |_| {
        h.view.terminals.openNew();
        try h.frame();
    }
    try std.testing.expectEqual(8, h.view.terminals.list.items.len);
    h.view.terminals.openProfile(0);
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(8, h.view.terminals.list.items.len);
    try std.testing.expectEqual(null, h.view.terminals.want_profile);
}

test "terminal (#369): two terminals listed down the right side, each with its close; a row chosen shows it; one left, no list" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals") == null);
    try std.testing.expect(harness.nodeNamed(&h.ui, "New Terminal") != null);
    h.clickNode(.button, "New Terminal");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    const list = harness.nodeOf(&h.ui, .tree, "Terminals") orelse return error.TestNoList;
    try std.testing.expect(list.bounds.x > termNode(&h).?.bounds.x + termNode(&h).?.bounds.w - 1);
    try std.testing.expectEqual(1, h.view.terminals.active);
    var first: ?zui.semantics.Node = null;
    for (h.ui.semantics) |n| if (n.role == .treeitem and first == null and n.bounds.x >= list.bounds.x) {
        first = n;
    };
    h.click(.{ .x = first.?.bounds.x + 10, .y = first.?.bounds.y + first.?.bounds.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.active);
    var close: ?zui.semantics.Node = null;
    for (h.ui.semantics) |n| if (n.role == .button and std.mem.startsWith(u8, n.label, "Close ") and n.bounds.x >= list.bounds.x) {
        close = n;
    };
    h.click(.{ .x = close.?.bounds.x + close.?.bounds.w / 2, .y = close.?.bounds.y + close.?.bounds.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals") == null);
}

test "terminal (#369): kill_terminal closes the one shown; the last closing hides the panel" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try h.view.killTerminal();
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.terminals.list.items.len);
    try std.testing.expect(!h.view.dock.open);
}

test "terminal (#484 review): kill_terminal closes the terminal shown when asked, though another is chosen before the next frame" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    const asked = h.view.terminals.current().?.number;
    try h.view.killTerminal();
    h.view.terminals.active = 0;
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(h.view.terminals.list.items[0].number != asked);
}

test "terminal (#398): Ctrl+= with the terminal's keys zooms it alone; with the text's, the text alone; Ctrl+0 each back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    const term_was = h.view.terminalSize();
    const text_was = h.view.textSize();
    h.key(.equal, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.terminalSize() > term_was);
    try std.testing.expectEqual(text_was, h.view.textSize());
    // The text's keys: the text alone.
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const term_zoomed = h.view.terminalSize();
    h.key(.equal, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.textSize() > text_was);
    try std.testing.expectEqual(term_zoomed, h.view.terminalSize());
    h.key(.@"0", .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(text_was, h.view.textSize());
    try std.testing.expectEqual(term_zoomed, h.view.terminalSize());
    // The status bar says the terminal's; pressed, it's back.
    h.view.status_bar_shown = true;
    try h.frame();
    h.clickNode(.button, "Terminal 110%");
    try h.frame();
    try std.testing.expectEqual(term_was, h.view.terminalSize());
}

test "terminal (#327): a debugger's program run in a new tab in its folder with its environment, the dock shown without the keys; its process told; one not there or past the limit told why, nothing run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const Var = @import("../../env_probe.zig").Var;
    try h.view.terminals.openRun(5, .{ .name = "Node app", .path = "/bin/sh", .args = &.{ "-c", "echo FOO=$FOO; pwd; sleep 5" }, .env = &[_]Var{.{ .name = "FOO", .value = "bar" }}, .cwd = "/tmp" });
    try waitFor(&h, "FOO=bar");
    try waitFor(&h, "/tmp");
    const ran = h.view.terminals.takeRun(.debugger).?;
    try std.testing.expectEqual(5, ran.token);
    try std.testing.expectEqual(h.view.terminals.list.items[0].pty.pid, ran.pid.?);
    try std.testing.expect(std.mem.startsWith(u8, termNode(&h).?.label, "Terminal 1: Node app"));
    try std.testing.expect(h.view.terminals.shown and !termNode(&h).?.state.focused);
    // Not there: why, nothing run.
    try h.view.terminals.openRun(6, .{ .name = "x", .path = "/no/such/program" });
    try h.frame();
    const nope = h.view.terminals.takeRun(.debugger).?;
    try std.testing.expectEqual(6, nope.token);
    try std.testing.expect(nope.pid == null and std.mem.indexOf(u8, nope.why, "/no/such/program") != null);
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
}

test "terminal (#369 review): arrows in the terminals' list choose one and keep the keys; closing from it keeps them there, one left gives them to its grid" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.w.resize(900, 500, 1);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.view.terminals.openNew();
    try h.frame();
    h.view.terminals.openNew();
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(3, h.view.terminals.list.items.len);
    h.view.terminals.focus_list = true;
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals").?.state.focused);
    const was = h.view.terminals.active;
    h.key(.up, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.terminals.active != was);
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals").?.state.focused);
    h.key(.delete, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals").?.state.focused);
    // A row's Close: its button gone, the keys in the list.
    h.view.terminals.openNew();
    try h.frame();
    try h.frame();
    var close: ?zui.semantics.Node = null;
    for (h.ui.semantics) |n| if (n.role == .button and std.mem.startsWith(u8, n.label, "Close ") and close == null) {
        close = n;
    };
    h.click(.{ .x = close.?.bounds.x + close.?.bounds.w / 2, .y = close.?.bounds.y + close.?.bounds.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    try std.testing.expect(harness.nodeOf(&h.ui, .tree, "Terminals").?.state.focused);
    h.key(.delete, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(termNode(&h).?.state.focused);
}

test "terminal (#369 review): Ctrl+PageDown on the only terminal goes to the panel's next tab" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.dock.tab != .terminal);
}

test "terminal (#369 review): what's typed in the frame Ctrl+PageDown left the only terminal in doesn't reach its shell" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    h.key(.page_down, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("echo zz$((1+1))") });
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.dock.tab != .terminal);
    try harness.expectContents(&h, "hello\n");
    // Back on the shell: only what's typed now ran.
    @import("../dock.zig").show(&h.view, .terminal);
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("echo done$((2+2))") });
    h.key(.enter, .{});
    try waitFor(&h, "done4");
    try std.testing.expect(std.mem.indexOf(u8, termNode(&h).?.value, "zz2") == null);
}

test "terminal (#484 review): a debugger's program asked for, another tab chosen before it started: refused, not left waiting" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.view.terminals.openRun(5, .{ .name = "run", .path = "/bin/sh", .args = &.{ "-c", "sleep 5" }, .cwd = "/tmp" });
    @import("../dock.zig").show(&h.view, .output);
    try h.frame();
    try h.frame();
    const ran = h.view.terminals.takeRun(.debugger).?;
    try std.testing.expectEqual(5, ran.token);
    try std.testing.expect(ran.pid == null);
    try std.testing.expectEqual(0, h.view.terminals.list.items.len);
}

test "terminal: the pointer is a text cursor over the grid only; over the panel's divider it resizes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.terminals.shown);
    const div = for (h.ui.semantics) |n| {
        if (n.role == .separator and std.mem.eql(u8, n.label, "Resize Panel")) break n;
    } else return error.TestNoDivider;
    h.w.inject(.{ .pointer_motion = .{ .x = div.bounds.x + div.bounds.w / 2, .y = div.bounds.y + div.bounds.h / 2 } });
    try h.frame();
    try std.testing.expectEqual(.ns_resize, h.w.cursor);
    const grid = termNode(&h).?;
    h.w.inject(.{ .pointer_motion = .{ .x = grid.bounds.x + 20, .y = grid.bounds.y + 10 } });
    try h.frame();
    try std.testing.expectEqual(.text, h.w.cursor);
}

test "terminal (#487): a right click opens its menu: Copy (off with nothing selected), Paste, Select All, Clear, New Terminal, Kill Terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("echo got$((40+2))") });
    h.key(.enter, .{});
    try waitFor(&h, "got42");
    const grid = termNode(&h).?.bounds;
    h.rightClick(.{ .x = grid.x + 40, .y = grid.y + 10 });
    try h.frame();
    try h.frame();
    for ([_][]const u8{ "Copy", "Paste", "Select All", "Clear", "New Terminal", "Kill Terminal" }) |name|
        _ = nodeOf(&h.ui, .menuitem, name) orelse return error.TestNoItem;
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Copy").?.state.disabled);
    h.clickNode(.menuitem, "Select All");
    try h.frame();
    try std.testing.expect(h.view.terminals.current().?.screen.hasSelection());
    // Copy is on now; Clear empties the scrollback, the prompt kept.
    h.rightClick(.{ .x = grid.x + 40, .y = grid.y + 10 });
    try h.frame();
    try h.frame();
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Copy").?.state.disabled);
    h.clickNode(.menuitem, "Clear");
    try h.frame();
    const text = try h.view.terminals.current().?.screen.plain(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "got42") == null);
    // New Terminal opens a second.
    h.rightClick(.{ .x = grid.x + 40, .y = grid.y + 10 });
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "New Terminal");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
}

test "terminal (#487): Shift+F10 on the grid opens its menu, not sent to the shell" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    h.key(.f10, .{ .shift = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menuitem, "Select All") orelse return error.TestNoMenu;
}

test "terminal (#487 review): a right click on the grid with the keys in the text gives the grid the keys; Escape leaves them there" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    // The keys back in the text, the panel still shown.
    h.click(h.at(0, 0));
    try h.frame();
    try std.testing.expect(!termNode(&h).?.state.focused);
    const grid = termNode(&h).?.bounds;
    h.rightClick(.{ .x = grid.x + 40, .y = grid.y + 10 });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menuitem, "Select All") orelse return error.TestNoMenu;
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Select All") == null);
    try std.testing.expect(termNode(&h).?.state.focused);
}

test "terminal (#487 review): a full-screen program gets Shift+F10 and the Menu key; no menu opens" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.view.terminals.current().?.screen.feed("\x1b[?1049h");
    try std.testing.expect(h.view.terminals.current().?.screen.altScreen());
    h.key(.f10, .{ .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Select All") == null);
}

test "terminal (#491): Ctrl+F over the grid finds in the scrollback: typed, counted, Enter goes to older ones, Escape gives the shell its keys back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("echo hit$((1+0)); echo hit$((1+1))") });
    h.key(.enter, .{});
    try waitFor(&h, "hit2");
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .group, "Find") orelse return error.TestNoBar;
    try std.testing.expect(!termNode(&h).?.state.focused);
    h.w.inject(.{ .text = .init("hit") });
    var n: usize = 0;
    // The command line (twice) and the two lines it printed.
    while (h.view.terminals.current().?.screen.findCount().total < 4) : (n += 1) {
        if (n > 200) return error.TestTimeout;
        try h.frame();
    }
    try std.testing.expectEqual(null, h.view.terminals.current().?.screen.findCount().current);
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.current().?.screen.findCount().current.?);
    _ = nodeOf(&h.ui, .status, "1 of 4") orelse return error.TestNoCount;
    // The match the screen's caret, selected: what a screen reader reads.
    const c = termNode(&h).?.caret orelse return error.TestNoCaret;
    const doc = termNode(&h).?.value;
    try std.testing.expectEqualStrings("hit", doc[@min(c.at, c.anchor)..@max(c.at, c.anchor)]);
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Find") == null);
    try std.testing.expect(termNode(&h).?.state.focused);
    try std.testing.expectEqual(0, h.view.terminals.current().?.screen.findCount().total);
}

test "terminal (#491): a full-screen program gets Ctrl+F; Regex says it isn't there yet" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.view.terminals.current().?.screen.feed("\x1b[?1049h");
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Find") == null);
    h.view.terminals.current().?.screen.feed("\x1b[?1049l");
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.toggle_button, "Use Regular Expression");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .status, "Regex isn't available in the terminal yet") orelse return error.TestNoNote;
}

test "terminal (#491 review): find follows the terminal shown; the one left and the bar closed keep nothing found" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try h.frame();
    const second = h.view.terminals.list.items[h.view.terminals.active];
    try std.testing.expect(second.screen.find != null);
    // The other terminal shown, the bar open: found there, not here.
    h.view.terminals.active = if (h.view.terminals.active == 0) 1 else 0;
    try h.frame();
    try h.frame();
    try std.testing.expect(second.screen.find == null);
    const first = h.view.terminals.current().?;
    try std.testing.expect(first.screen.find != null);
    h.clickNode(.text_input, "Find");
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(first.screen.find == null);
}

test "terminal (#507 review): Shift+right click opens the menu while the program has the mouse; a plain one stays the program's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.view.terminals.current().?.screen.feed("\x1b[?1000h");
    const grid = termNode(&h).?.bounds;
    const p: zui.Event.Point = .{ .x = grid.x + 40, .y = grid.y + 10 };
    // A plain right press is the program's (reported, held until let go).
    try h.frame();
    h.w.inject(.{ .pointer_motion = p });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = p.x, .y = p.y } });
    try h.frame();
    try std.testing.expect(h.view.terminals.mouse_held != null);
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = p.x, .y = p.y } });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Select All") == null);
    h.w.inject(.{ .pointer_motion = p });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = p.x, .y = p.y, .mods = .{ .shift = true } } });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = p.x, .y = p.y, .mods = .{ .shift = true } } });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menuitem, "Select All") orelse return error.TestNoMenu;
    h.clickNode(.menuitem, "Select All");
    try h.frame();
    try std.testing.expect(h.view.terminals.current().?.screen.hasSelection());
}

test "terminal (#507 review): a chord stroke held before the Menu key reaches the shell" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("cat -v") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    h.key(.k, .{ .ctrl = true });
    h.key(.menu, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.keymap.pending.len);
    h.key(.escape, .{});
    try h.frame();
    h.key(.enter, .{});
    try waitFor(&h, "^K");
}

test "terminal (#507 review): the current match wrapped over two rows is the caret's selection whole" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const t = h.view.terminals.current().?;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(std.testing.allocator);
    try line.appendSlice(std.testing.allocator, "\r\n");
    try line.appendNTimes(std.testing.allocator, '.', t.cols - 3);
    try line.appendSlice(std.testing.allocator, "wrapme\r\n");
    t.screen.feed(line.items);
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("wrapme") });
    var n: usize = 0;
    while (t.screen.findCount().total < 1) : (n += 1) {
        if (n > 200) return error.TestTimeout;
        try h.frame();
    }
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    const node = termNode(&h).?;
    const c = node.caret orelse return error.TestNoCaret;
    const sel = node.value[@min(c.at, c.anchor)..@max(c.at, c.anchor)];
    var joined: [32]u8 = undefined;
    var k: usize = 0;
    for (sel) |b| if (b != '\n' and k < joined.len) {
        joined[k] = b;
        k += 1;
    };
    try std.testing.expectEqualStrings("wrapme", joined[0..k]);
}

/// Frames until agent capture `id` has ended (at most 5 s).
fn waitExit(h: *Harness, id: u32) !void {
    var waited: usize = 0;
    while (waited < 5000) : (waited += 5) {
        try h.frame();
        if (h.view.terminals.captureOf(id).?.exit != null) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestNotEnded;
}

test "terminal (#516): an agent's program: its output kept as plain text, its exit, the limit from the end, kill, release; the debugger's run left alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    const t = &h.view.terminals;
    try t.openRunFor(.agent, 7, .{ .name = "Agent: sh", .path = "/bin/sh", .args = &.{ "-c", "printf '\\033[31mred\\033[0m hi\\n'; exit 3" }, .cwd = "/tmp" }, 1000);
    // The debugger's keep doesn't drop the agent's run.
    t.keepRun(.debugger, null);
    try h.frame();
    try std.testing.expect(t.takeRun(.debugger) == null);
    const ran = t.takeRun(.agent).?;
    try std.testing.expectEqual(7, ran.token);
    const id = ran.capture.?;
    try waitExit(&h, id);
    const c = t.captureOf(id).?;
    try std.testing.expectEqualStrings("red hi\n", c.text.items);
    try std.testing.expectEqual(pty.Exit{ .code = 3 }, c.exit.?);
    try std.testing.expect(!c.truncated);
    // Past its limit: the last bytes kept, said truncated.
    try t.openRunFor(.agent, 8, .{ .name = "Agent: sh", .path = "/bin/sh", .args = &.{ "-c", "printf 'abcdefghij'" }, .cwd = "/tmp" }, 4);
    try h.frame();
    const id2 = t.takeRun(.agent).?.capture.?;
    try waitExit(&h, id2);
    try std.testing.expectEqualStrings("ghij", t.captureOf(id2).?.text.items);
    try std.testing.expect(t.captureOf(id2).?.truncated);
    // Killed: ended by SIGKILL, kept until released.
    try t.openRunFor(.agent, 9, .{ .name = "Agent: sleep", .path = "/bin/sh", .args = &.{ "-c", "sleep 30" }, .cwd = "/tmp" }, 100);
    try h.frame();
    const id3 = t.takeRun(.agent).?.capture.?;
    t.killCapture(id3);
    try waitExit(&h, id3);
    try std.testing.expectEqual(pty.Exit{ .signal = 9 }, t.captureOf(id3).?.exit.?);
    const tabs = t.list.items.len;
    t.releaseCapture(id3, null);
    try std.testing.expect(t.captureOf(id3) == null);
    try std.testing.expectEqual(tabs - 1, t.list.items.len);
    // Another terminal shown: an agent's new one doesn't take its place.
    t.openNew();
    try h.frame();
    const mine = t.active;
    const mine_term = t.list.items[mine];
    try t.openRunFor(.agent, 11, .{ .name = "Agent: sleep", .path = "/bin/sh", .args = &.{ "-c", "trap '' HUP; sleep 30" }, .cwd = "/tmp" }, 100);
    try h.frame();
    const id5 = t.takeRun(.agent).?.capture.?;
    try std.testing.expectEqual(mine_term, t.list.items[t.active]);
    // Released: killed though it ignores SIGHUP (its pid gone soon).
    const pid = t.list.items[t.list.items.len - 1].pty.pid;
    t.releaseCapture(id5, null);
    var gone = false;
    for (0..200) |_| {
        try h.frame();
        if (std.os.linux.kill(pid, @fromBackingInt(@intCast(0))) != 0) {
            gone = true;
            break;
        }
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(gone);
    try std.testing.expectEqual(mine_term, t.list.items[t.active]);
    t.close(t.active, null);
    // A tab closed by the person: the capture stays, hung up.
    try t.openRunFor(.agent, 10, .{ .name = "Agent: sleep", .path = "/bin/sh", .args = &.{ "-c", "sleep 30" }, .cwd = "/tmp" }, 100);
    try h.frame();
    const id4 = t.takeRun(.agent).?.capture.?;
    try std.testing.expect(t.showCapture(id4));
    t.close(t.active, null);
    try std.testing.expectEqual(pty.Exit{ .signal = 1 }, t.captureOf(id4).?.exit.?);
    try std.testing.expect(!t.showCapture(id4));
}

test "terminal (#502): terminal.line_height makes each row taller, the editor's when unset" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const plain = h.view.terminals.cell.h;
    var o = h.view.options;
    o.line_height = 1.5;
    try h.view.setOptions(o);
    try h.frame();
    // ceil(height × 1.5), height the font's unrounded.
    try std.testing.expect(h.view.terminals.cell.h >= @ceil((plain - 1) * 1.5) and h.view.terminals.cell.h <= @ceil(plain * 1.5));
    o.terminal_line_height = 2;
    try h.view.setOptions(o);
    try h.frame();
    try std.testing.expect(h.view.terminals.cell.h >= @ceil((plain - 1) * 2) and h.view.terminals.cell.h <= plain * 2);
}

/// Windows (#671): Command Prompt as the terminals' default profile.
fn cmdProfile(h: *Harness, buf: *[1]pty_profile) ![]const u8 {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    const root = env.get("SystemRoot") orelse return error.SkipZigTest;
    const cmd = try std.fs.path.join(std.testing.allocator, &.{ root, "System32", "cmd.exe" });
    buf[0] = .{ .name = "cmd", .path = cmd, .args = &.{ "/d", "/q" } };
    h.view.terminals.profiles = buf;
    h.view.terminals.default_profile = "cmd";
    return cmd;
}
const pty_profile = @import("../../config.zig").Profile;

test "terminal (#671): on Windows a Command Prompt in the dock: typed, run, drawn; its exit said; a second one opens; closing one leaves the other" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    var prof: [1]pty_profile = undefined;
    const cmd = try cmdProfile(&h, &prof);
    defer std.testing.allocator.free(cmd);
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expect(termNode(&h).?.state.focused);
    h.w.inject(.{ .text = .init("set /a 40+2") });
    h.key(.enter, .{});
    try waitFor(&h, "42");
    // Another, then the first closed: the second stays.
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    h.view.terminals.close(0, &h.ui.sources);
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    h.w.inject(.{ .text = .init("exit 7") });
    h.key(.enter, .{});
    try waitFor(&h, "[Process exited with code 7]");
}

test "terminal (#671): on Windows a run's program captured, its exit code kept (an NTSTATUS one in hex too), killed" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    var prof: [1]pty_profile = undefined;
    const cmd = try cmdProfile(&h, &prof);
    defer std.testing.allocator.free(cmd);
    const t = &h.view.terminals;
    try t.openRunFor(.agent, 7, .{ .name = "Agent: cmd", .path = cmd, .args = &.{ "/d", "/c", "echo hi& exit /b 4" } }, 1000);
    try h.frame();
    const ran = t.takeRun(.agent).?;
    try std.testing.expectEqual(t.list.items[t.list.items.len - 1].pty.pid, ran.pid.?);
    const id = ran.capture.?;
    try waitExit(&h, id);
    try std.testing.expect(std.mem.indexOf(u8, t.captureOf(id).?.text.items, "hi") != null);
    try std.testing.expectEqual(pty.Exit{ .code = 4 }, t.captureOf(id).?.exit.?);
    t.releaseCapture(id, null);
    // Killed: its job ended, code 1.
    try t.openRunFor(.agent, 8, .{ .name = "Agent: ping", .path = cmd, .args = &.{ "/d", "/c", "ping -n 60 127.0.0.1 >nul" } }, 100);
    try h.frame();
    const id2 = t.takeRun(.agent).?.capture.?;
    t.killCapture(id2);
    try waitExit(&h, id2);
    try std.testing.expectEqual(pty.Exit{ .code = 1 }, t.captureOf(id2).?.exit.?);
    t.releaseCapture(id2, null);
    // A code past 255 shown in hex as well.
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("exit -1073741510") });
    h.key(.enter, .{});
    try waitFor(&h, "0xC000013A");
}
