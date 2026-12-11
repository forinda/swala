// SPDX-License-Identifier: MIT

//! Right-to-left lines, the syntax colors during a slow parse, and the gutter. (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../../Editor.zig");
const Background = @import("../../syntax/Background.zig");
const highlight = @import("../../syntax/highlight.zig");
const syntax = @import("../../syntax/tree_sitter.zig");
const view_mod = @import("../../view.zig");
const draw = @import("../draw.zig");
const harness = @import("../test_harness.zig");
const Buffer = Editor.Buffer;
const Harness = harness.Harness;
const HoldParse = harness.HoldParse;
const Rope = @import("../../rope.zig").Rope;
const View = view_mod.View;
const expectContents = harness.expectContents;
const glyphAt = harness.glyphAt;
const layOut = draw.layOut;
const rectsOf = harness.rectsOf;
const rtl_line = harness.rtl_line;
const testView = harness.testView;

test "on a line with right-to-left text, carets and selections are where its glyphs are" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // Before bet: between alef (column 5) and bet (column 4).
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 5, .head = 5 } });
    var f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expectEqual(@round(h.colX(5)), carets[0].x);
    // Alef and bet: columns 4 and 5.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 3, .head = 7 } });
    f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(1, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(4), sel[0].x, 0.01);
    try std.testing.expectApproxEqAbs(2 * h.view.geometry.column_w, sel[0].w, 0.01);
}

test "a selection on right-to-left text across a direction change is drawn in pieces" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // "b" and alef: column 1, and column 5.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 1, .head = 5 } });
    const f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(2, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(1), sel[0].x, 0.01);
    try std.testing.expectApproxEqAbs(2 * h.view.geometry.column_w, sel[0].w, 0.01); // "b "
    try std.testing.expectApproxEqAbs(h.colX(5), sel[1].x, 0.01);
    try std.testing.expectApproxEqAbs(h.view.geometry.column_w, sel[1].w, 0.01);
}

test "a click on right-to-left text lands on the cluster under it; the caret stays on the edge clicked" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    // Alef's right half (its leading half, right to left): before it.
    h.click(h.atX(0, 5.8));
    try h.frame();
    try std.testing.expectEqual(.{ 3, 3 }, h.range(0));
    // Gimel's left half: after it, the caret on gimel's left edge
    // (column 3), not where the space after it starts (column 6).
    h.click(h.atX(0, 3.2));
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0));
    var buf: [8]zui.DrawList.Rect = undefined;
    var f = try h.built();
    var carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(3)), carets[0].x);
    // A key moves the caret on: the edge clicked no longer holds.
    h.key(.right, .{});
    h.key(.left, .{});
    try h.frame();
    f = try h.built();
    carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(6)), carets[0].x);
}

test "levels are resolved over the whole line: an override goes on past a tab" {
    var h: Harness = undefined;
    // Right-to-left override, "ab", tab, "cd": both shown reversed.
    try h.init("\u{202e}ab\tcd");
    defer h.deinit();
    const f = try h.built();
    const c = glyphAt(&f, h.font.glyphIndex('c')).?;
    const d = glyphAt(&f, h.font.glyphIndex('d')).?;
    try std.testing.expect(d < c);
    // Still at the tab stop: column 4 and 5.
    try std.testing.expectApproxEqAbs(h.colX(4), d, 0.01);
}

test "the caret on a right-to-left line is scrolled into view where it is drawn" {
    var h: Harness = undefined;
    // 60 Hebrew letters: wider than the window. The caret at the start
    // shows at the line's right end.
    var text: [120]u8 = undefined;
    for (0..60) |i| text[2 * i ..][0..2].* = "\u{5d0}".*;
    try h.init(&text);
    defer h.deinit();
    h.key(.right, .{});
    h.key(.left, .{});
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expect(carets[0].x > 0 and carets[0].x < 300);
}

test "a selection past the end of a right-to-left line takes a column for its line break" {
    var h: Harness = undefined;
    try h.init(rtl_line ++ "\r\nz");
    defer h.deinit();
    var buf: [8]zui.DrawList.Rect = undefined;
    // "d", the line break, "z".
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 11, .head = 15 } });
    const f = try h.built();
    const sel = rectsOf(&f, f.theme.colors.selection, &buf);
    try std.testing.expectEqual(3, sel.len);
    try std.testing.expectApproxEqAbs(h.colX(8), sel[0].x, 0.01); // "d"
    try std.testing.expectApproxEqAbs(h.colX(9), sel[1].x, 0.01); // the break
    try std.testing.expectApproxEqAbs(h.view.geometry.column_w, sel[1].w, 0.01);
}

test "a right-to-left line scrolled past its Hebrew is still drawn as laid out, the caret in view" {
    var h: Harness = undefined;
    // In view after End: only digits, but they are laid out with the
    // alef (right to left, around them): digits at columns 11-50, alef
    // at 52.
    try h.init("aaaaaaaaaa \u{5d0} 1234567890123456789012345678901234567890");
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    const f = try h.built();
    try std.testing.expectApproxEqAbs(h.colX(52), glyphAt(&f, 0).?, 0.01); // alef: the missing glyph
    var buf: [8]zui.DrawList.Rect = undefined;
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expect(carets[0].x >= 0 and carets[0].x < 300);
}

test "a right-to-left segment wider than its columns pushes the next tab segment along, never over it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    _ = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var f = try ui.begin(800, 100, 1);
    // Columns half a glyph wide: three letters (3 glyphs wide) pass the
    // tab stop at column 4 (2 glyphs).
    const text = "\u{5d0}\u{5d1}\u{5d2}\tz";
    const laid = try layOut(&f, &faces, text, 14, digit / 2);
    const tab = laid.run.glyphs[3];
    const z = laid.run.glyphs[4];
    try std.testing.expectApproxEqAbs(3 * digit, tab.x, 0.01);
    try std.testing.expect(z.x >= tab.x + tab.advance - 0.01);
    try std.testing.expect(z.x >= 3 * digit);
}

test "a click on right-to-left text after a tab lands on the cluster drawn there" {
    var h: Harness = undefined;
    // "x", tab, alef, bet: bet at column 4 (the tab stop), alef at 5.
    try h.init("x\t\u{5d0}\u{5d1}");
    defer h.deinit();
    h.click(h.atX(0, 4.8)); // bet's right half: before it
    try h.frame();
    try std.testing.expectEqual(.{ 4, 4 }, h.range(0));
}

test "a right-to-left line one byte past the layout limit is drawn and clicked by column alike" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // 4097 bytes in a few clusters: read whole, too long to lay out.
    try text.appendSlice(gpa, rtl_line ++ "a");
    while (text.items.len < View.max_laid + 1) try text.appendSlice(gpa, "\u{301}");
    try std.testing.expectEqual(View.max_laid + 1, text.items.len);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.click(h.atX(0, 3.2));
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(@round(h.colX(3)), carets[0].x);
}

test "an Alt+click keeps the edge clicked for the cursor it adds" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = true } });
    h.click(h.atX(0, 3.2)); // gimel's left half: after it, on its left edge
    h.w.inject(.{ .key = .{ .key = .alt_left, .code = 0, .pressed = false } });
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(1));
    var buf: [8]zui.DrawList.Rect = undefined;
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(2, carets.len);
    try std.testing.expectEqual(@round(h.colX(3)), carets[1].x);
}

test "a lone carriage return ending the file stays on its right-to-left line" {
    var h: Harness = undefined;
    try h.init(rtl_line ++ "\r");
    defer h.deinit();
    h.click(h.atX(0, 20)); // past the line's end
    try h.frame();
    try std.testing.expectEqual(.{ rtl_line.len + 1, rtl_line.len + 1 }, h.range(0));
}

test "highlighted: typing during a slow parse keeps drawing, and ends in the colors of a fresh parse" {
    const gpa = std.testing.allocator;
    // Big enough that progress is checked mid-parse; the view shows the top.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    try doc.appendSlice(gpa, "[\"s\", 1,\n");
    for (0..5000) |i| try doc.print(gpa, " {d},\n", .{i});
    try doc.appendSlice(gpa, " 0]\n");
    var h: Harness = undefined;
    try h.init(doc.items);
    defer h.deinit();

    var set = highlight.Set.init(gpa, &@import("../../theme.zig").Theme.dark);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &@import("../../syntax/languages.zig").json);
    const highlighter = try set.highlighter(&@import("../../syntax/languages.zig").json);
    defer highlights.deinit();
    var hold: HoldParse = .{};
    const bg = try Background.startWith(gpa, std.testing.io, .json(), &h.editor.buffer, null, .{ .ctx = &hold, .call = HoldParse.call });
    defer bg.stop();
    defer hold.release.set(std.testing.io); // before stop, also on failure
    h.view.syntax = .{ .highlights = &highlights, .background = bg };

    // The first parse is held: frames go on, plain, while typing.
    hold.started.waitUncancelable(std.testing.io);
    for ("true, ") |c| {
        h.w.inject(.{ .text = .init(&.{c}) });
        try h.frame();
    }
    var f = try h.built();
    const plain = h.ui.theme.colors.text;
    // The text's glyphs (not the line numbers in the gutter).
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.x >= h.colX(0) - 0.5) try std.testing.expectEqual(plain, cmd.glyph.color);

    // Let go: the parse is cancelled by the typing, the next one shows.
    hold.release.set(std.testing.io);
    try bg.waitIdle();
    try h.frame();
    f = try h.built();
    const text = try h.contents();
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "true, [\"s\", 1,"));
    // Glyph by glyph on the first line, colors as a fresh parse has them.
    var fresh_p = try syntax.Parser.init(.json());
    defer fresh_p.deinit();
    var rope = try Rope.init(gpa, text);
    defer rope.deinit();
    var fresh = try fresh_p.parse(&rope, null);
    defer fresh.deinit();
    var spans: std.ArrayList(highlight.Span) = .empty;
    defer spans.deinit(gpa);
    const first_line = std.mem.indexOfScalar(u8, text, '\n').?;
    try highlighter.spans(gpa, &fresh, &rope, 0, first_line, &spans);
    var got: std.ArrayList(zui.Color) = .empty;
    defer got.deinit(gpa);
    const x0 = h.colX(0);
    const x1 = h.colX(@floatFromInt(first_line));
    const y_first = h.view.geometry.line0_y + h.view.geometry.line_h;
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.y >= h.view.geometry.line0_y and cmd.glyph.y < y_first and cmd.glyph.x >= x0 - 0.5 and cmd.glyph.x < x1) {
        const col: usize = @intFromFloat(@round((cmd.glyph.x - x0) / h.view.geometry.column_w));
        const style = for (spans.items) |s| {
            if (s.start <= col and col < s.end) break s.style;
        } else highlight.plain;
        const expect = if (set.theme.style(style)) |ts_style| ts_style.color else plain;
        try std.testing.expectEqual(expect, cmd.glyph.color);
        try got.append(gpa, cmd.glyph.color);
    };
    try std.testing.expect(got.items.len >= 10);
    try std.testing.expectEqual(@as(u32, 1), bg.cancelled.load(.monotonic));
}

test "a click on a line's number in the gutter selects the line" {
    var h: Harness = undefined;
    try h.init("one\ntwo\nthree");
    defer h.deinit();
    h.click(.{ .x = 2, .y = h.at(1, 0).y });
    try h.frame();
    try std.testing.expectEqual(.{ 4, 8 }, h.range(0)); // "two\n"
    h.click(.{ .x = 2, .y = h.at(2, 0).y });
    try h.frame();
    try std.testing.expectEqual(.{ 8, 13 }, h.range(0)); // the last, to the end
    // The keys stay the text's.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "one\ntwo\nx");
}

test "review: a gutter click after an edit earlier in its frame selects the line it was on" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    // A line break typed at the start, then a click on "b"'s number, in
    // one frame: "b" is the third line now.
    h.key(.enter, .{});
    h.click(.{ .x = 2, .y = h.at(1, 0).y });
    try h.frame();
    try expectContents(&h, "\na\nb\nc");
    try std.testing.expectEqual(.{ 3, 5 }, h.range(0)); // "b\n"
}

test "the caret's line number is drawn in the text color, the others muted" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.key(.down, .{});
    try h.frame();
    const f = try h.built();
    const c = zui.Theme.dark.colors;
    var rows: [3]?zui.Color = @splat(null);
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.y >= h.view.geometry.line0_y and cmd.glyph.x < h.view.geometry.text_x - h.view.geometry.column_w) {
        const row: usize = @intFromFloat(@floor((cmd.glyph.y - h.view.geometry.line0_y) / h.view.geometry.line_h));
        if (row < 3) rows[row] = cmd.glyph.color;
    };
    try std.testing.expectEqual(c.text_muted, rows[0].?);
    try std.testing.expectEqual(c.text, rows[1].?);
    try std.testing.expectEqual(c.text_muted, rows[2].?);
}
