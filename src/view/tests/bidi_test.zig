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
    const laid = try layOut(&f, &faces, text, 0, 14, digit / 2);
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

test "a right-to-left line one byte past the layout limit is laid out from the part in view: drawn and clicked alike" {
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

test "#333: safe cuts: a line's ends, before a left-to-right letter's cluster; not after a tab alone" {
    const t = "a\u{5d0} (1,\tb\u{301}c";
    // a | alef | space | ( | 1 | , | tab | b+acute | c: bytes 0, 1, 3,
    // 4, 5, 6, 7, 8 (acute at 9), 11.
    const yes = [_]usize{ 0, 8, 11, t.len };
    const no = [_]usize{ 1, 3, 4, 5, 6, 7, 9 };
    // After a tab, before a neutral: N1 reads on past the tab.
    try std.testing.expect(!draw.safeCut(",\t,", 2));
    for (yes) |i| try std.testing.expect(draw.safeCut(t, i));
    for (no) |i| try std.testing.expect(!draw.safeCut(t, i));
}

test "#333: a window's cuts are the nearest safe ones outside the columns asked; none in reach, none" {
    //          0123456789...
    const t = "ab \u{5d0}\u{5d1} cd \u{5d2}\u{5d3} ef";
    // Columns 4..5 (bet, space): cut before "cd" (col 6)? No: the last
    // safe cut at or before 4 is before "b" (col 1); the first at or
    // after 5 is before "c" (col 6).
    const w = draw.window(t, 0, true, true, 4, 5).?;
    try std.testing.expectEqual(@as(usize, 1), w.from);
    try std.testing.expectEqual(@as(usize, 1), w.col);
    try std.testing.expectEqualStrings("b \u{5d0}\u{5d1} ", t[w.from..w.to]);
    // The line's ends count only when the text reaches them.
    const all = draw.window(t, 0, true, true, 0, 100).?;
    try std.testing.expectEqual(@as(usize, 0), all.from);
    try std.testing.expectEqual(t.len, all.to);
    try std.testing.expect(draw.window(t, 0, true, false, 0, 100) == null);
    // Hebrew alone: no cut but the line's start, nothing on the right.
    try std.testing.expect(draw.window("\u{5d0}\u{5d1}\u{5d2}\u{5d3}", 0, true, false, 1, 2) == null);
    // From column 8, counted through a tab: the cut before "y" is at
    // column 16.
    const tw = draw.window("z\u{5d0}\ty\u{5d1}", 8, false, false, 8, 12).?;
    try std.testing.expectEqual(@as(usize, 0), tw.from);
    try std.testing.expectEqual(@as(usize, 8), tw.col);
    try std.testing.expectEqualStrings("z\u{5d0}\t", "z\u{5d0}\ty\u{5d1}"[tw.from..tw.to]);
    // An override opened inside the window and not closed: no right
    // cut while it's open (#484 review); closed, cut after it.
    try std.testing.expect(draw.window("a\u{202e}bcdebcdebcde", 0, true, false, 0, 3) == null);
    const pw = draw.window("a\u{202e}bc\u{202c}debcde", 0, true, false, 0, 3).?;
    try std.testing.expectEqual(@as(usize, 0), pw.from);
    try std.testing.expectEqualStrings("a\u{202e}bc\u{202c}", "a\u{202e}bc\u{202c}debcde"[pw.from..pw.to]);
    // An isolate's PDI closes the override opened inside it too.
    const iso = "a\u{2067}\u{202e}\u{5d0}\u{5d1}\u{2069}bcdebcde";
    const iw = draw.window(iso, 0, true, false, 0, 3).?;
    try std.testing.expectEqualStrings("a\u{2067}\u{202e}\u{5d0}\u{5d1}\u{2069}", iso[iw.from..iw.to]);
    // A PDF doesn't close an isolate.
    try std.testing.expect(draw.window("a\u{2067}b\u{202c}cdebcde", 0, true, false, 0, 2) == null);
}

test "#333: a window between safe cuts is laid out as the whole line lays it out" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    _ = try testView(&ui, &font, &faces);
    const cw = zui.text.width(&faces, "0", 14);
    const alphabet = [_][]const u8{ "a", "b", " ", "\u{5d0}", "\u{5d1}", "\u{628}", "1", "2", "(", ")", "[", "]", ",", "\t", "\u{301}" };
    var prng: std.Random.DefaultPrng = .init(333);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    for (0..300) |_| {
        var f = try ui.begin(800, 100, 1);
        defer f.end() catch {};
        var n: usize = 0;
        var after_letter = false;
        for (0..rand.intRangeAtMost(usize, 1, 40)) |_| {
            var piece = alphabet[rand.uintLessThan(usize, alphabet.len)];
            // A mark only on a letter: alone it's a column of no width
            // (the column count's own quirk, not bidi's).
            if (piece[0] == 0xcc and !after_letter) piece = "a";
            after_letter = piece[0] == 'a' or piece[0] == 'b' or piece[0] == 0xd7 or piece[0] == 0xd8;
            @memcpy(buf[n..][0..piece.len], piece);
            n += piece.len;
        }
        const t = buf[0..n];
        const whole = try layOut(&f, &faces, t, 0, 14, cw);
        const cols = @import("../../lines.zig").columns(t);
        // Every window asked for: laid out as the whole line lays it out.
        for (0..cols + 1) |lo| for (lo..cols + 1) |hi| {
            const w = draw.window(t, 0, true, true, lo, hi) orelse continue;
            const part = try layOut(&f, &faces, t[w.from..w.to], w.col, 14, cw);
            const x0 = @as(f32, @floatFromInt(w.col)) * cw;
            for (part.run.glyphs) |g| {
                const whole_g = for (whole.run.glyphs) |wg| {
                    if (wg.byte == w.from + g.byte and wg.glyph == g.glyph) break wg;
                } else return error.TestGlyphMissing;
                std.testing.expectApproxEqAbs(whole_g.x, x0 + g.x, 0.01) catch |e| {
                    std.debug.print("line {any} window {d}..{d}\n", .{ t, w.from, w.to });
                    return e;
                };
            }
        };
    }
}

/// A line of about `n` bytes: Hebrew and Latin words, alternating.
fn longMixed(gpa: std.mem.Allocator, n: usize) ![]u8 {
    var t: std.ArrayList(u8) = .empty;
    errdefer t.deinit(gpa);
    while (t.items.len < n) try t.appendSlice(gpa, "\u{5e9}\u{5dc}\u{5d5}\u{5dd} abc ");
    return t.toOwnedSlice(gpa);
}

/// The selection's rects when `from`..`to` is selected.
fn selRects(h: *Harness, from: usize, to: usize, buf: []zui.DrawList.Rect) ![]zui.DrawList.Rect {
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = from, .head = to } });
    const f = try h.built();
    return rectsOf(&f, f.theme.colors.selection, buf);
}

test "#333: a right-to-left line past the layout limit, scrolled to its middle: its words right to left, the caret where its glyphs are" {
    const gpa = std.testing.allocator;
    const text = try longMixed(gpa, 20 << 10);
    defer gpa.free(text);
    var h: Harness = undefined;
    try h.init(text);
    defer h.deinit();
    // A Hebrew word in the middle (words of 13 bytes), scrolled to by
    // the keys; the caret after its first letter.
    const w0 = 13 * 770;
    try std.testing.expectEqual(@as(u8, 0xd7), text[w0]);
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = w0 + 4, .head = w0 + 4 } });
    h.key(.left, .{});
    try h.frame();
    try std.testing.expectEqual(w0 + 2, h.caret());
    var buf: [8]zui.DrawList.Rect = undefined;
    // Its first letter drawn right of its last (by column it'd be left).
    const first = (try selRects(&h, w0, w0 + 2, &buf))[0];
    const last = (try selRects(&h, w0 + 6, w0 + 8, &buf))[0];
    try std.testing.expect(first.x > last.x);
    // The caret after the first letter: at that letter's left edge.
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = w0 + 2, .head = w0 + 2 } });
    const f = try h.built();
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expectEqual(@round(first.x), carets[0].x);
}

test "#333: a click on a long right-to-left line lands on the cluster drawn under it" {
    const gpa = std.testing.allocator;
    const text = try longMixed(gpa, 20 << 10);
    defer gpa.free(text);
    var h: Harness = undefined;
    try h.init(text);
    defer h.deinit();
    const w0 = 13 * 800;
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = w0 + 1, .head = w0 + 1 } });
    h.key(.left, .{});
    try h.frame();
    var buf: [8]zui.DrawList.Rect = undefined;
    // Just inside the word's left edge: its last letter, drawn there.
    const word = (try selRects(&h, w0, w0 + 8, &buf))[0];
    h.click(.{ .x = word.x + 0.25 * h.view.geometry.column_w, .y = word.y + word.h / 2 });
    try h.frame();
    const got = h.range(0)[0];
    try std.testing.expect(got == w0 + 6 or got == w0 + 8);
}

test "#333: a long right-to-left line ending in CRLF is laid out to its end" {
    const gpa = std.testing.allocator;
    const line = try longMixed(gpa, 20 << 10);
    defer gpa.free(line);
    // Ending in a Hebrew word: no safe cut after it but the line's end.
    const text = try std.mem.concat(gpa, u8, &.{ line, "\u{5d0}\u{5d1}\r\nx" });
    defer gpa.free(text);
    var h: Harness = undefined;
    try h.init(text);
    defer h.deinit();
    try h.frame();
    const end = line.len + 4;
    var f = try h.ui.begin(300, 120, 1);
    const cols = @import("../../lines.zig").columns(text[0..end]);
    const laid = (try h.view.laidAround(&f, 0, cols - 10, cols, h.view.textSize(), h.view.geometry.column_w)) orelse return error.TestNotLaidOut;
    try std.testing.expect(laid.ends);
    try std.testing.expectEqual(end, laid.at + laid.text.len);
    try f.end();
}

test "#333: one right-to-left run longer than the reach is drawn by column" {
    const gpa = std.testing.allocator;
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    while (t.items.len < 100 << 10) try t.appendSlice(gpa, "\u{5d0}");
    var h: Harness = undefined;
    try h.init(t.items);
    defer h.deinit();
    const at = 2 * 20_000;
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = at + 2, .head = at + 2 } });
    h.key(.left, .{});
    try h.frame();
    const f = try h.built();
    var buf: [8]zui.DrawList.Rect = undefined;
    const carets = rectsOf(&f, f.theme.colors.caret, &buf);
    try std.testing.expectEqual(1, carets.len);
    try std.testing.expectEqual(@round(h.colX(20_000)), carets[0].x);
}

test "#333: a small horizontal scroll keeps the window's text (zui's run cache)" {
    const gpa = std.testing.allocator;
    const text = try longMixed(gpa, 20 << 10);
    defer gpa.free(text);
    var h: Harness = undefined;
    try h.init(text);
    defer h.deinit();
    try h.frame();
    var f = try h.ui.begin(300, 120, 1);
    const a = (try h.view.laidAround(&f, 0, 5000, 5030, h.view.textSize(), h.view.geometry.column_w)).?;
    const b = (try h.view.laidAround(&f, 0, 5003, 5033, h.view.textSize(), h.view.geometry.column_w)).?;
    try std.testing.expectEqual(a.at, b.at);
    try std.testing.expectEqual(a.text.len, b.text.len);
    try std.testing.expect(!a.ends);
    // Columns 5000..5030 inside it.
    try std.testing.expect(a.x0 <= 5000 * h.view.geometry.column_w);
    try std.testing.expect(a.x0 + a.run.width >= 5030 * h.view.geometry.column_w);
    try f.end();
}

test "an Alt+click keeps the edge clicked for the cursor it adds" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    h.w.inject(.{ .key = .{ .sym = .alt_left, .code = 0, .pressed = true } });
    h.click(h.atX(0, 3.2)); // gimel's left half: after it, on its left edge
    h.w.inject(.{ .key = .{ .sym = .alt_left, .code = 0, .pressed = false } });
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
