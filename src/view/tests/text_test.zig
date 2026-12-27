// SPDX-License-Identifier: MIT

//! Drawing and editing the text: columns and tab stops, keys, clicks and drags, the clipboard, input methods, scrolling. (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Document = @import("../../Document.zig");
const Editor = @import("../../Editor.zig");
const lines = @import("../../lines.zig");
const view_mod = @import("../../view.zig");
const harness = @import("../test_harness.zig");
const Buffer = Editor.Buffer;
const Harness = harness.Harness;
const View = view_mod.View;
const docNode = harness.docNode;
const glyphXs = harness.glyphXs;
const inkInTopRows = harness.inkInTopRows;
const runJsonForTest = harness.runJsonForTest;
const testView = harness.testView;

test "tabs stop at whole columns, whatever the fractional start" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(std.testing.allocator, "");
    defer editor.deinit();
    var view = try View.init(std.testing.allocator, &faces, &editor);
    defer view.deinit();
    const digit = zui.text.width(&faces, "0", 14);
    // Sweep many fractional starts: float tab stops misplace a tab only
    // at a few of them (#48 review: 23 in 20 000).
    var x: f32 = 31.3;
    while (x < 31.3 + 20_000 * 0.0137) : (x += 0.0137) {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "abcd\tz", 0, x, 20, 14, digit, 0, 800, &.{});
        const glyphs = f.list.commands.items;
        try std.testing.expectEqual(5, glyphs.len);
        // z sits at column 8: a full tab after "abcd", never 0 wide.
        try std.testing.expectApproxEqAbs(x + 8 * digit, glyphs[4].glyph.x, 0.001);
    }
}

test "only the visible columns of a long line are drawn" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(std.testing.allocator, "");
    defer editor.deinit();
    var view = try View.init(std.testing.allocator, &faces, &editor);
    defer view.deinit();
    const digit = zui.text.width(&faces, "0", 14);
    var line: [10_000]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = '0' + @as(u8, @intCast(i % 10));
    // Scrolled 5000 columns right; the viewport spans x 100..300.
    const x = 100 - 5000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, &line, 0, x, 20, 14, digit, 100, 300, &.{});
    const glyphs = f.list.commands.items;
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expectApproxEqAbs(x + 5000 * digit, glyphs[0].glyph.x, 0.001);
}

test "non-ASCII segments are drawn whole: combining marks aren't columns" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    const e = "e\u{301}"; // e + combining acute: 2 code points, 1 wide
    const line = e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e; // 10 wide, 20 code points
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 0, 20, 14, digit, 0, 10.5 * digit, &.{});
    try std.testing.expectEqual(20, f.list.commands.items.len);
}

test "a long non-ASCII line draws only what the view shows" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var buf: [10_000]u8 = undefined; // é ×5000: one column, two bytes each
    for (0..5000) |i| buf[2 * i ..][0..2].* = "\u{e9}".*;
    const line: []const u8 = &buf;
    // Scrolled 2000 columns right; the viewport spans x 100..300.
    const x = 100 - 2000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, x, 20, 14, digit, 100, 300, &.{});
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    const glyphs = f.list.commands.items;
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expect(glyphs[0].glyph.x + digit > 100);
    try std.testing.expect(glyphs[glyphs.len - 1].glyph.x < 300);
}

test "the last visible letter keeps its combining mark" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // The right edge cuts the second e, then falls on its end: its accent
    // (zero advance, pen at the e's end) is drawn either way.
    for ([_]f32{ 1.5, 2 }) |cols| {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "e\u{301}e\u{301}e\u{301}", 0, 0, 20, 14, digit, 0, cols * digit, &.{});
        try std.testing.expectEqual(4, f.list.commands.items.len);
    }
}

test "scrolling sideways moves text, never reflows it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // ASCII cut inside a segment before a tab; malformed bytes and a
    // combining mark in another segment.
    const line = "abcdefgh\tz\x80\x80e\u{301}\tend";
    var all: [64]f32 = undefined;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 0, 20, 14, digit, 0, 800, &.{});
    const unscrolled = glyphXs(&f, &all);
    var some: [64]f32 = undefined;
    var g = try ui.begin(800, 100, 1);
    try view.drawLine(&g, line, 0, 0, 20, 14, digit, 6.5 * digit, 800, &.{}); // inside column 6
    const scrolled = glyphXs(&g, &some);
    // Every glyph still drawn sits where it did unscrolled.
    try std.testing.expectEqual(unscrolled.len - 6, scrolled.len); // "abcdef" cut
    for (scrolled, unscrolled[6..]) |a, b| try std.testing.expectApproxEqAbs(b, a, 0.001);
}

test "a font without a digit width draws nothing and doesn't crash" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, "abc", 0, -50, 20, 14, 0, 0, 800, &.{});
    try std.testing.expectEqual(0, f.list.commands.items.len);
}

test "swala runs headless: draws a file, and a scroll moves it" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    // A full first line, then many empty ones to scroll through.
    const newlines: [200]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    bare(&view);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    const gutter = zui.Bitmap.pack(zui.Theme.dark.colors.surface);
    try std.testing.expectEqual(gutter, w.bitmap().get(1, 60));
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

test "set_option changes the view: no line numbers hides the gutter, the tab width moves tab stops" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "\tx\n");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    bare(&view);
    defer lines.setTabWidth(4);
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"line_numbers\", \"value\": false}}");
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 2}}");
    try std.testing.expectEqual(2, lines.tabWidth());
    // The scroll range follows a wider tab.
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 16}}");
    try std.testing.expectEqual(17, view.widest);
    try runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 2}}");
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {\"name\": \"tab_width\", \"value\": 99}}"));
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {\"name\": \"nope\", \"value\": 1}}"));
    try std.testing.expectError(error.BadArguments, runJsonForTest(&view, "{\"set_option\": {}}"));
    // Editor commands go on to the editor.
    try runJsonForTest(&view, "{\"insert\": {\"text\": \"a\"}}");
    try std.testing.expectEqual(2, view.options.tab_width);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    try std.testing.expectEqual(bg, w.bitmap().get(1, 60)); // no gutter
}

test "a key bound to set_option in keymap.json changes the option" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    bare(&view);
    defer lines.setTabWidth(4);
    try std.testing.expectEqual(0, try view.keymap.apply("{ \"ctrl+l\": { \"set_option\": { \"name\": \"line_numbers\", \"value\": false } } }", "keymap.json"));
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.inject(.{ .key = .{ .sym = .l, .code = 38, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!view.options.line_numbers);
    try std.testing.expectEqual(1, editor.buffer.text.len()); // nothing typed
}

test "swala draws in the Ui's theme: light shows light" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.theme = .light;
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var editor = try Editor.init(gpa, "light");
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    bare(&view);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    const c = zui.Theme.light.colors;
    try std.testing.expectEqual(zui.Bitmap.pack(c.surface), w.bitmap().get(1, 60)); // the gutter
    try std.testing.expectEqual(zui.Bitmap.pack(c.background), w.bitmap().get(250, 100));
}

test "swala describes itself: window, line numbers, and which lines the text shows" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [99]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "fn main() {}" ++ newlines);
    defer editor.deinit();
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    bare(&view);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const n = ui.semantics;
    try std.testing.expectEqual(4, n.len);
    try std.testing.expectEqual(.window, n[0].role);
    try std.testing.expectEqual(.group, n[1].role);
    try std.testing.expectEqualStrings("line numbers", n[1].label);
    try std.testing.expectEqual(.document, n[2].role);
    try std.testing.expectEqualStrings("lines 1-7 of 100; line 1, column 1", n[2].value);
    try std.testing.expectEqual(0, n[2].parent.?);
    try std.testing.expectEqual(.scrollbar, n[3].role);
    try std.testing.expectEqualStrings("vertical", n[3].label);
    try std.testing.expectEqual(2, n[3].parent.?);

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 340 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    // Lines are 19 px (JetBrains Mono at 14 px), after 4 px of padding.
    try std.testing.expectEqualStrings("lines 18-24 of 100; line 1, column 1", ui.semantics[2].value);
    try std.testing.expect(ui.semantics[2].state.hovered);
}

test "before a big file's lines are counted, swala scrolls by estimate and shows no line numbers" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [200]u8 = @splat('\n');
    var editor = try Editor.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer editor.deinit();
    @import("../../rope.zig").forgetCounts(&editor.buffer.text);
    var view = try View.init(gpa, &faces, &editor);
    defer view.deinit();
    bare(&view);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    try std.testing.expectEqualStrings("counting lines", ui.semantics[2].value);
    const bg = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));
    // No numbers in the gutter: an estimated number would be wrong.
    const gutter = zui.Bitmap.pack(zui.Theme.dark.colors.surface);
    var y: i32 = 0;
    while (y < 120) : (y += 1) {
        var x: i32 = 0;
        while (x < 20) : (x += 1) try std.testing.expectEqual(gutter, w.bitmap().get(x, y));
    }

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

test "keys and text typed into swala edit the buffer; caret and selection are drawn" {
    var h: Harness = undefined;
    try h.init("hello\nworld");
    defer h.deinit();
    try std.testing.expect(h.shows(zui.Theme.dark.colors.caret));
    h.key(.end, .{});
    h.w.inject(.{ .text = .init("!") });
    h.key(.down, .{});
    h.key(.left, .{ .shift = true });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("hello!\nworld", t);
    try std.testing.expectEqual(.{ 11, 12 }, h.range(0));
    try std.testing.expect(h.shows(zui.Theme.dark.colors.selection));
    try std.testing.expectEqualStrings("lines 1-2 of 2; line 2, column 5", docNode(&h.ui).value);
}

test "Enter, Tab, Backspace, Delete, word moves, undo and redo" {
    var h: Harness = undefined;
    try h.init("foo bar");
    defer h.deinit();
    try h.frame(); // the window drawn before anyone types (#533)
    h.key(.right, .{ .ctrl = true }); // after foo
    h.key(.enter, .{});
    h.key(.tab, .{});
    h.key(.delete, .{}); // the space
    h.key(.backspace, .{}); // the tab
    try h.frame();
    var t = try h.contents();
    try std.testing.expectEqualStrings("foo\nbar", t);
    std.testing.allocator.free(t);
    // Three steps: the typing ("\n\t"), then each delete.
    for (0..3) |_| h.key(.z, .{ .ctrl = true });
    try h.frame();
    t = try h.contents();
    try std.testing.expectEqualStrings("foo bar", t);
    std.testing.allocator.free(t);
    h.key(.z, .{ .ctrl = true, .shift = true });
    try h.frame();
    t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expect(!std.mem.eql(u8, "foo bar", t));
}

test "a click places the caret, a drag selects, Alt+click adds a cursor" {
    var h: Harness = undefined;
    try h.init("hello\nworld");
    defer h.deinit();
    h.click(h.at(1, 3));
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));

    const from = h.at(0, 1);
    const to = h.at(1, 2);
    h.w.inject(.{ .pointer_motion = from });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = to });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = to.x, .y = to.y } });
    try h.frame();
    try std.testing.expectEqual(.{ 1, 8 }, h.range(0));

    h.w.inject(.{ .key = .{ .sym = .alt_left, .code = 0, .pressed = true } });
    h.click(h.at(1, 4));
    h.w.inject(.{ .key = .{ .sym = .alt_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 10, 10 }, h.range(1));
}

test "no caret in a window that isn't focused" {
    var h: Harness = undefined;
    try h.init("hello");
    defer h.deinit();
    h.w.activated = false;
    h.w.advance(16);
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.caret));
}

test "typing past the bottom scrolls the caret into view" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    for (0..30) |_| h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, docNode(&h.ui).value, "lines 2"));
    try std.testing.expect(std.mem.endsWith(u8, docNode(&h.ui).value, "line 31, column 1"));
}

test "a selection on a long line read only in part draws without overflowing" {
    var long: [10_000]u8 = undefined;
    @memset(&long, 'a');
    var h: Harness = undefined;
    try h.init(long ++ "\nb");
    defer h.deinit();
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 200, .head = 10_002 } });
    h.w.inject(.{ .pointer_enter = .{ .x = 1, .y = 1 } });
    try h.frame();
}

test "Shift+click keeps a backward selection's tail" {
    var h: Harness = undefined;
    try h.init("hello world");
    defer h.deinit();
    h.key(.end, .{});
    for (0..5) |_| h.key(.left, .{ .shift = true });
    try h.frame();
    h.w.inject(.{ .key = .{ .sym = .shift_left, .code = 0, .pressed = true } });
    h.click(h.at(0, 2));
    h.w.inject(.{ .key = .{ .sym = .shift_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 2, 11 }, h.range(0));
}

test "before lines are counted, a click lands on the line drawn under it" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendNTimes(std.testing.allocator, 'M', 100);
    for (0..200) |_| try text.appendSlice(std.testing.allocator, "\nx");
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    @import("../../rope.zig").forgetCounts(&h.editor.buffer.text);
    h.w.advance(16);
    try h.frame();
    h.click(h.at(3, 0));
    h.w.advance(16);
    try h.frame();
    try std.testing.expectEqual(.{ 105, 105 }, h.range(0)); // line 3: "M"×100, "\nx", "\nx", "\n" → 105
}

test "Ctrl+C copies the selection, Ctrl+X cuts it, Ctrl+V pastes" {
    var h: Harness = undefined;
    try h.init("hello world");
    defer h.deinit();
    const ctrl: zui.Mods = .{ .ctrl = true };
    h.key(.end, .{ .shift = true }); // select all of it, from the start
    // A key's text comes right after it: dropped, as the keymap took it.
    h.w.inject(.{ .key = .{ .sym = .c, .code = 0, .mods = ctrl, .pressed = true } });
    h.w.inject(.{ .text = .init("c") });
    h.w.inject(.{ .key = .{ .sym = .c, .code = 0, .mods = ctrl, .pressed = false } });
    try h.frame();
    try std.testing.expectEqualStrings("hello world", h.w.clipboard().?);

    try h.editor.run(Editor.Buffer.local, .{ .select = .{ .tail = 0, .head = 5 } });
    h.key(.x, ctrl);
    try h.frame();
    try std.testing.expectEqualStrings("hello", h.w.clipboard().?);
    var got = try h.contents();
    try std.testing.expectEqualStrings(" world", got);
    std.testing.allocator.free(got);

    h.key(.end, .{});
    h.key(.v, ctrl);
    try h.frame();
    got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(" worldhello", got);

    // Cutting with nothing selected leaves the text alone.
    h.key(.x, ctrl);
    try h.frame();
    const same = try h.contents();
    defer std.testing.allocator.free(same);
    try std.testing.expectEqualStrings(" worldhello", same);
    try std.testing.expectEqualStrings("hello", h.w.clipboard().?);
}

test "a click at the text's right edge, under the overlay scrollbar's track, places the caret" {
    var h: Harness = undefined;
    var text: [40 * 6]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * 6 ..][0..6], "abcde\n"); // 40 lines: a vertical bar
    try h.init(&text);
    defer h.deinit();
    const p = h.at(2, 0);
    const top = h.view.geometry.line0_y;
    const edge: f32 = @floatFromInt(h.w.reported_size.width - 3);
    h.w.inject(.{ .pointer_motion = .{ .x = edge, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = edge, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = edge, .y = p.y } });
    try h.frame();
    try std.testing.expectEqual(.{ 2 * 6 + 5, 2 * 6 + 5 }, h.range(0)); // the end of line 2
    try std.testing.expectEqual(top, h.view.geometry.line0_y); // not scrolled
}

test "an input method sees the caret and shows what it composes there" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.right, .{});
    try h.frame();
    const area = h.w.text_area.?;
    try std.testing.expectEqual(@round(h.at(0, 1).x), area.x);
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.accent));

    h.w.inject(.{ .preedit = .init("にほ", 6) });
    try h.frame();
    try std.testing.expect(h.shows(zui.Theme.dark.colors.accent));
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ab", text); // composing types nothing

    // A key the keymap takes, then the input method's commit: it types.
    h.w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .preedit = .{} });
    h.w.inject(.{ .text = .init("日本") });
    h.w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.accent));
    const typed = try h.contents();
    defer std.testing.allocator.free(typed);
    try std.testing.expectEqualStrings("a日本b", typed);
}

test "the input method stays on with the caret scrolled away, and an unchanged preedit doesn't scroll back" {
    var h: Harness = undefined;
    var text: [40 * 6]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * 6 ..][0..6], "abcde\n");
    try h.init(&text);
    defer h.deinit();
    h.w.inject(.{ .pointer_enter = .{ .x = 100, .y = 50 } });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 400 } });
    try h.frame();
    const top = h.view.geometry.line0_y;
    try std.testing.expect(top < 0); // scrolled: the caret on line 0 is off-screen
    try std.testing.expect(h.w.text_area != null);
    h.w.inject(.{ .preedit = .{} });
    try h.frame();
    try std.testing.expectEqual(top, h.view.geometry.line0_y);
}

test "Ctrl+S saves the document; the title shows when it is modified" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hi" });
    var doc = try Document.open(gpa, std.testing.io, tmp.dir, "a.txt");
    defer doc.deinit();
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var view = try View.init(gpa, &faces, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("a.txt — swala", w.title());

    w.inject(.{ .text = .init("!") });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("● a.txt — swala", w.title());

    w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expectEqualStrings("a.txt — swala", w.title());
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("!hi", try tmp.dir.readFile(std.testing.io, "a.txt", &buf));
}

test "keys go through the keymap: a chord runs, and its keys type nothing" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    try h.view.keymap.bind("ctrl+k x", .{ .command = .{ .move = .{ .motion = .doc_end } } });
    h.w.inject(.{ .key = .{ .sym = .k, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .key = .{ .sym = .x, .code = 0, .pressed = true } });
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("abc", t);
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
}

test "a caret far into a long line is drawn and clicked from the columns in view, tab stops kept" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // 9 bytes a piece: tabs land on different stops piece by piece.
    for (0..1 << 17) |_| try text.appendSlice(gpa, "abc\tdefgh");
    const line_len = text.items.len;
    try text.appendSlice(gpa, "\nz");
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    try h.frame();
    var want: [64]u8 = undefined;
    const cols = lines.columns(text.items[0..line_len]);
    try std.testing.expect(std.mem.endsWith(u8, docNode(&h.ui).value, try std.fmt.bufPrint(&want, "line 1, column {d}", .{cols + 1})));
    // A frame reads from a column near the view, not the line's start.
    var before = h.view.walked;
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
    // Steps and clicks near the caret, with the view where it is: a
    // keystroke costs what it reads near the view, not the line.
    before = h.view.walked;
    h.key(.left, .{});
    try h.frame();
    h.key(.left, .{});
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
    // A click on the 'f' of the last piece lands on it.
    const f_at = line_len - 3;
    before = h.view.walked;
    h.click(h.at(0, lines.columns(text.items[0..f_at])));
    try h.frame();
    try std.testing.expectEqual(.{ f_at, f_at }, h.range(0));
    try std.testing.expect(h.view.walked - before < 64 << 10);
}

test "many long lines scrolled far right each keep their mark" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..100) |_| {
        try text.appendNTimes(gpa, 'x', 20_000);
        try text.append(gpa, '\n');
    }
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.w.close();
    h.w = try .open(gpa, 300, 2000, 1); // 100 rows show
    h.key(.end, .{});
    try h.frame();
    const before = h.view.walked;
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.walked - before < 64 << 10);
}

test "a caret scrolled out of view to the left isn't drawn at the edge" {
    var long: [5000]u8 = undefined;
    @memset(&long, 'x');
    var h: Harness = undefined;
    try h.init(&long);
    defer h.deinit();
    h.w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    h.w.inject(.{ .scroll = .{ .x = 20 * h.view.geometry.column_w, .y = 0, .source = .finger } });
    try h.frame();
    try std.testing.expect(!h.shows(zui.Theme.dark.colors.caret));
}

test "a click after an edit in the same frame lands where it was aimed" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.w.inject(.{ .text = .init("X") }); // caret at 0: "Xa\nb\nc"
    h.click(h.at(1, 0)); // the start of "b", as drawn before the edit
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Typed at a row's start, then that row's start clicked: the new text
    // is on the row, the caret before it.
    h.w.inject(.{ .text = .init("Y") }); // "Xa\nYb\nc"
    h.click(h.at(1, 0));
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Enter at a row's start, then a click after its "b" as drawn: the
    // row moved down a line, past the new line break.
    h.w.inject(.{ .text = .init("\n") }); // "Xa\n\nYb\nc"
    h.click(h.at(1, 2));
    try h.frame();
    try std.testing.expectEqual(.{ 6, 6 }, h.range(0));
}

test "a click on a cluster longer than the read budget lands on its edge" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, 'e');
    for (0..3000) |_| try text.appendSlice(gpa, "\u{301}");
    try text.append(gpa, 'x');
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.click(h.at(0, 1));
    try h.frame();
    try std.testing.expectEqual(.{ 6001, 6001 }, h.range(0));
}

test "a click then typing in one frame types at the click" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.click(h.at(1, 0)); // before "b"
    h.w.inject(.{ .text = .init("Z") });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("a\nZb\nc", text);
}

test "a wheel then a click in one frame lands on the line drawn under the pointer" {
    var text: [60]u8 = undefined;
    for (0..30) |i| {
        text[2 * i] = 'a' + @as(u8, @intCast(i % 26));
        text[2 * i + 1] = '\n';
    }
    var h: Harness = undefined;
    try h.init(&text);
    defer h.deinit();
    const p = h.at(1, 0); // line 1, as drawn
    h.w.inject(.{ .pointer_enter = p });
    h.w.inject(.{ .scroll = .{ .x = 0, .y = 1, .steps_y = 1, .source = .wheel } });
    h.click(p);
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
}

test "a click after a scale change in the same frame lands on the line drawn under it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd\ne\nf\ng\nh");
    defer h.deinit();
    const p = h.at(1, 0); // line 1, as drawn at scale 1
    try h.w.resize(600, 240, 2);
    h.click(.{ .x = 2 * p.x, .y = 2 * p.y }); // the same spot, in the new scale's pixels
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
}

test "Ctrl+V while another app's text is read pastes it once it is in" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    var got = try h.contents();
    try std.testing.expectEqualStrings("ab", got); // nothing yet
    std.testing.allocator.free(got);
    h.w.releasePaste();
    try h.frame();
    got = try h.contents();
    try std.testing.expectEqualStrings("abXY", got);
    std.testing.allocator.free(got);
    // A paste event no Ctrl+V asked for pastes nothing.
    h.w.inject(.paste);
    try h.frame();
    got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("abXY", got);
}

test "a paste event for an earlier read doesn't use up a Ctrl+V still waiting" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.paste); // a read the selection changed under: its text is gone
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("abXY", got);
}

test "#441: a double click selects the word, a triple click the line; a drag after a double click extends by words" {
    var h: Harness = undefined;
    try h.init("hello world_2 x\nnext");
    defer h.deinit();
    h.clickAt(h.at(0, 8), 5000);
    h.clickAt(h.at(0, 8), 5200);
    try h.frame();
    try std.testing.expectEqual(.{ 6, 13 }, h.range(0));
    h.clickAt(h.at(0, 8), 5400);
    try h.frame();
    try std.testing.expectEqual(.{ 0, 16 }, h.range(0));
    // Later, a single click again: the caret.
    h.clickAt(h.at(0, 8), 7000);
    try h.frame();
    try std.testing.expectEqual(.{ 8, 8 }, h.range(0));
    // Two clicks apart: not a double click either.
    h.clickAt(h.at(0, 8), 8000);
    try h.frame();
    try std.testing.expectEqual(.{ 8, 8 }, h.range(0));
    // Double click on "hello", then drag into "x": hello … x.
    const from = h.at(0, 2);
    h.clickAt(from, 10000);
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y, .time = 10100 } });
    try h.frame();
    const to = h.at(0, 15);
    h.w.inject(.{ .pointer_motion = to });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = to.x, .y = to.y, .time = 10300 } });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 15 }, h.range(0));
}

test "#469: Shift+double click keeps the caret's end as the anchor while held" {
    var h: Harness = undefined;
    try h.init("one two three");
    defer h.deinit();
    h.click(h.at(0, 13));
    try h.frame();
    const p = h.at(0, 1);
    h.w.inject(.{ .pointer_motion = p });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .time = 20000, .mods = .{ .shift = true } } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .time = 20050, .mods = .{ .shift = true } } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .time = 20100, .mods = .{ .shift = true } } });
    try h.frame();
    try h.frame();
    try h.frame();
    const s = try h.view.editor.selectionsOf(@import("../../Buffer.zig").local);
    const b = &h.view.editor.buffer;
    try std.testing.expectEqual(13, b.offset(s.list.items[0].tail));
    try std.testing.expectEqual(0, b.offset(s.list.items[0].head));
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .time = 20300, .mods = .{ .shift = true } } });
    try h.frame();
}

test "#441: Alt+click takes the click's own modifiers; Shift+Alt+Down adds a cursor below" {
    var h: Harness = undefined;
    try h.init("hello\nworld\nthird");
    defer h.deinit();
    h.click(h.at(0, 1));
    try h.frame();
    const p = h.at(1, 4);
    h.w.inject(.{ .pointer_motion = p });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .mods = .{ .alt = true } } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .mods = .{ .alt = true } } });
    try h.frame();
    try std.testing.expectEqual(.{ 10, 10 }, h.range(1));
    h.key(.down, .{ .shift = true, .alt = true });
    try h.frame();
    try std.testing.expectEqual(.{ 16, 16 }, h.range(2));
}

test "#441: Ctrl+D selects the word at the caret, then adds its next occurrence; Ctrl+K Ctrl+D skips one" {
    var h: Harness = undefined;
    try h.init("foo bar foo baz foo");
    defer h.deinit();
    h.click(h.at(0, 1));
    try h.frame();
    h.key(.d, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.key(.d, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(1));
    // Skip: the last one moves on to the next.
    h.key(.k, .{ .ctrl = true });
    h.key(.d, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(.{ 16, 19 }, h.range(1));
    // Wrapping round: the one skipped comes back; then every one is
    // selected and nothing more is added.
    h.key(.d, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(1));
    h.key(.d, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(@as(usize, 3), (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
}

/// The text alone: zui draws the interface in its bundled sans when a
/// `Ui` has no faces (forinda/z-ui#889), so the bars are turned off.
fn bare(v: *View) void {
    v.title_row_shown = false;
    v.activity_bar_shown = false;
    v.status_bar_shown = false;
}

/// The first row from `top` (for `h` rows) with a pixel in [x0, x1) unlike
/// the row's pixel at `ref_x`: where the ink starts.
fn inkTop(h: *Harness, x0: f32, x1: f32, ref_x: f32, top: f64, rows: f32) ?i32 {
    const b = h.w.bitmap();
    const y0: i32 = @intFromFloat(@round(top));
    var y = y0;
    while (y < y0 + @as(i32, @intFromFloat(rows))) : (y += 1) {
        const bg = b.get(@intFromFloat(ref_x), y) & 0xffffff;
        var x: i32 = @intFromFloat(x0);
        while (x < @as(i32, @intFromFloat(x1))) : (x += 1) if (b.get(x, y) & 0xffffff != bg) return y - y0;
    }
    return null;
}

test "line height (#502): at 1.5 the lines are taller, the text and its line numbers centred in them, a click anywhere on a line lands on it" {
    var h: Harness = undefined;
    try h.init("one\ntwo\nthree\nfour\n");
    defer h.deinit();
    try h.w.resize(600, 300, 1);
    try h.frame();
    try h.frame();
    const g1 = h.view.geometry;
    const text1 = inkTop(&h, g1.text_x, g1.text_x + 5 * g1.column_w, g1.text_x + 12 * g1.column_w, g1.y(2), @floatCast(g1.line_h)).?;
    const num1 = inkTop(&h, 8, g1.text_x - 10, 6, g1.y(2), @floatCast(g1.line_h)).?;
    try runJsonForTest(&h.view, "{\"set_option\": {\"name\": \"line_height\", \"value\": 1.5}}");
    try h.frame();
    try h.frame();
    const g = h.view.geometry;
    try std.testing.expect(g.line_h >= g1.line_h * 1.4 and g.line_h <= g1.line_h * 1.6);
    // The extra split above and below: the ink moved down by half of it.
    const lead: i32 = @intFromFloat(@round((g.line_h - g1.line_h) / 2));
    const text = inkTop(&h, g.text_x, g.text_x + 5 * g.column_w, g.text_x + 12 * g.column_w, g.y(2), @floatCast(g.line_h)).?;
    const num = inkTop(&h, 8, g.text_x - 10, 6, g.y(2), @floatCast(g.line_h)).?;
    try std.testing.expect(@abs(text - (text1 + lead)) <= 1);
    try std.testing.expect(@abs(num - (num1 + lead)) <= 1);
    // A click in the line's added room, above or below its text.
    const x = g.text_x + 1 * g.column_w;
    h.click(.{ .x = x, .y = @floatCast(g.y(2) + 0.06 * g.line_h) });
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));
    h.click(.{ .x = x, .y = @floatCast(g.y(2) + 0.94 * g.line_h) });
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));
}
