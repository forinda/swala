// SPDX-License-Identifier: MIT

//! Decorations (#2): underlines, highlights, hints, tooltips and gutter markers. (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../../Editor.zig");
const view_mod = @import("../../view.zig");
const draw = @import("../draw.zig");
const harness = @import("../test_harness.zig");
const Buffer = Editor.Buffer;
const Harness = harness.Harness;
const View = view_mod.View;
const builtWith = harness.builtWith;
const decorate = harness.decorate;
const expectContents = harness.expectContents;
const expectSpan = harness.expectSpan;
const highlightColor = draw.highlightColor;
const nodeOf = harness.nodeOf;
const pathsIn = harness.pathsIn;
const rtl_line = harness.rtl_line;

test "decorations: an error is a wavy underline under its columns, below the baseline, in the error color" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 9, .tone = .@"error" }}); // line 1, columns 2-5
    const f = try h.built();
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(2), h.colX(5));
    const g = h.view.geometry;
    const top: f32 = @floatCast(g.line0_y + g.line_h);
    // Below the line's middle, inside the line.
    try std.testing.expect(waves[0].y > top + g.line_h / 2 and waves[0].y + waves[0].h <= top + g.line_h + 1.5);
    // Warning and info in their colors; a hint a straight line.
    try decorate(&h, &.{
        .{ .from = 0, .to = 1, .tone = .warning },
        .{ .from = 1, .to = 2, .tone = .info },
        .{ .from = 2, .to = 3, .tone = .hint },
    });
    const f2 = try h.built();
    try std.testing.expectEqual(1, pathsIn(&f2, zui.Theme.dark.colors.warningColor(), h.colX(0) - 4, &buf).len);
    try std.testing.expectEqual(1, pathsIn(&f2, zui.Theme.dark.colors.accent, h.colX(0) - 4, &buf).len);
    var lines_drawn: usize = 0;
    for (f2.list.commands.items) |cmd| if (cmd == .line and std.meta.eql(cmd.line.color, zui.Theme.dark.colors.text_muted)) {
        try std.testing.expectApproxEqAbs(h.colX(2), cmd.line.from.x, 0.01);
        try std.testing.expectApproxEqAbs(h.colX(3), cmd.line.to.x, 0.01);
        lines_drawn += 1;
    };
    try std.testing.expectEqual(1, lines_drawn);
}

test "decorations: a highlight is a background, drawn before the selection" {
    var h: Harness = undefined;
    try h.init("abcdefgh");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 1, .to = 4, .tone = .highlight }});
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 3 } });
    const f = try h.built();
    const c = zui.Theme.dark.colors;
    var hl: ?usize = null;
    var sel: ?usize = null;
    for (f.list.commands.items, 0..) |cmd, i| if (cmd == .rect) {
        if (std.meta.eql(cmd.rect.color, highlightColor(zui.Theme.dark)) and hl == null) {
            hl = i;
            try std.testing.expectApproxEqAbs(h.colX(1), cmd.rect.bounds.x, 0.01);
            try std.testing.expectApproxEqAbs(3 * h.view.geometry.column_w, cmd.rect.bounds.w, 0.01);
        }
        if (std.meta.eql(cmd.rect.color, c.selection)) sel = i;
    };
    try std.testing.expect(hl.? < sel.?);
}

test "decorations: a hint is drawn after its line's end, muted; not on a line read only in part" {
    var h: Harness = undefined;
    var long: [5000]u8 = undefined;
    @memset(&long, 'x');
    try h.init("abc\n" ++ long ++ "\n");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 1, .to = 2, .hint = "= 3" },
        .{ .from = 5, .to = 6, .hint = "far" },
    });
    const f = try h.built();
    const g = h.view.geometry;
    var at_line: [2]usize = .{ 0, 0 };
    for (f.list.commands.items) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, zui.Theme.dark.colors.text_muted) and cmd.glyph.x >= g.text_x) {
        const row: usize = @intFromFloat(@floor((cmd.glyph.y - g.line0_y) / g.line_h));
        if (row < 2) at_line[row] += 1;
        if (row == 0) try std.testing.expect(cmd.glyph.x >= h.colX(5) - 0.01); // "abc", two columns, then the hint
    };
    try std.testing.expect(at_line[0] >= 2); // "=", "3" (and the space, as a glyph with no outline)
    try std.testing.expectEqual(0, at_line[1]);
}

test "decorations: typing before an item in the same frame draws it where it moved" {
    var h: Harness = undefined;
    try h.init("abcdefgh");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 2, .to = 5, .tone = .@"error" }});
    const f = try builtWith(&h, &.{ .{ .text = .init("XY") }, .{ .text = .init("Z") } });
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(5), h.colX(8));
}

test "decorations: on a long line scrolled far right, from a mark, an underline sits at its columns" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendNTimes(gpa, 'x', 20_000);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    h.key(.end, .{});
    try h.frame();
    try h.frame();
    try decorate(&h, &.{.{ .from = 19_990, .to = 19_995, .tone = .warning }});
    const f = try h.built();
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.warningColor(), 100, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(19_990), h.colX(19_995));
}

test "decorations: on a right-to-left line the underline follows the glyphs" {
    var h: Harness = undefined;
    try h.init(rtl_line);
    defer h.deinit();
    // Alef and bet: columns 4 and 5 (they read right to left).
    try decorate(&h, &.{.{ .from = 3, .to = 7, .tone = .@"error" }});
    const f = try h.built();
    var buf: [4]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expectEqual(1, waves.len);
    try expectSpan(waves[0], h.colX(4), h.colX(6));
}

test "decorations: the pointer resting on one shows its message as a tooltip; moving off hides it" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" }});
    try h.frame();
    h.w.inject(.{ .pointer_motion = h.atX(1, 3.5) });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    _ = nodeOf(&h.ui, .tooltip, "Error: expected ';'") orelse return error.TestExpectedTooltip;
    h.w.inject(.{ .pointer_motion = h.atX(2, 1) });
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tooltip, "Error: expected ';'"));
}

test "decorations: with the caret in one, the text's node is described by its message" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" },
        .{ .from = 7, .to = 8, .tone = .hint, .message = "unused" },
        .{ .from = 0, .to = 2, .tone = .warning, .message = "far" },
    });
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 7, .head = 7 } });
    try h.frame();
    const doc = nodeOf(&h.ui, .document, "text").?;
    try std.testing.expectEqualStrings("error: expected ';'; hint: unused", doc.description);
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 13, .head = 13 } });
    try h.frame();
    try std.testing.expectEqualStrings("", nodeOf(&h.ui, .document, "text").?.description);
}

test "decorations: a line with an error has a labelled marker in the gutter; a click on it selects the error" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" },
        .{ .from = 5, .to = 6, .tone = .warning },
        .{ .from = 10, .to = 11, .tone = .hint },
        .{ .from = 0, .to = 1, .tone = .info },
    });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Error on line 2: expected ';'") orelse return error.TestExpectedMarker;
    _ = nodeOf(&h.ui, .button, "Info on line 1") orelse return error.TestExpectedMarker;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Warning on line 2")); // the worst wins
    h.clickNode(.button, "Error on line 2: expected ';'");
    try h.frame();
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0));
}

test "decorations: 10,000 on a big file: typing moves them all, a frame draws only those in view" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const line_len = 22;
    for (0..48_000) |i| try text.print(gpa, "line {d:0>8} of text\n", .{i}); // ~1 MB
    try std.testing.expectEqual(48_000 * line_len, text.items.len);
    var h: Harness = undefined;
    try h.init(text.items);
    defer h.deinit();
    const items = try gpa.alloc(Editor.decoration.Input, 10_000);
    defer gpa.free(items);
    for (items, 0..) |*it, i| it.* = .{ .from = i * 4 * line_len + 5, .to = i * 4 * line_len + 13, .tone = .@"error", .message = "m" };
    try decorate(&h, items);
    const before = h.view.walked;
    const f = try builtWith(&h, &.{.{ .text = .init("!") }});
    var buf: [64]zui.DrawList.Rect = undefined;
    const waves = pathsIn(&f, zui.Theme.dark.colors.invalid, h.colX(0) - 4, &buf);
    try std.testing.expect(waves.len > 0 and waves.len <= 3); // 120 px: some 6 lines, one in four decorated
    try std.testing.expect(h.view.walked - before < 64); // the caret's column, not the decorations
    var it = h.editor.decorations.in(0, h.editor.buffer.len());
    var n: usize = 0;
    while (it.next()) |d| : (n += 1) try std.testing.expectEqual(n * 4 * line_len + 6, d.start);
    try std.testing.expectEqual(10_000, n);
}

test "#2 review: the pointer moving from a decoration onto its tooltip keeps it shown" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" }});
    try h.frame();
    h.w.inject(.{ .pointer_motion = h.atX(1, 3.5) });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    const box = (nodeOf(&h.ui, .tooltip, "Error: expected ';'") orelse return error.TestExpectedTooltip).bounds;
    h.w.inject(.{ .pointer_motion = .{ .x = box.x + box.w / 2, .y = box.y + box.h / 2 } });
    try h.frame();
    _ = nodeOf(&h.ui, .tooltip, "Error: expected ';'") orelse return error.TestExpectedTooltipKept;
}

test "#2 review: a replace all from the find bar moves decorations before the frame draws them" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 6, .to = 7, .tone = .@"error" }});
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    h.key(.r, .{ .alt = true });
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectContents(&h, "abcd");
    // Drawn in that frame from offsets already moved: nothing left to move.
    try std.testing.expect(!h.editor.decorations.sync(&h.editor.buffer));
    var it = h.editor.decorations.in(0, 9);
    try std.testing.expectEqual(3, it.next().?.start);
}

test "#2 review: the tooltip names the tone and shows the worst decoration under the pointer, cut short" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    var msg: [300]u8 = undefined;
    @memset(&msg, 'm');
    try h.editor.run(7, .{ .decorate = .{ .source = "agent", .items = &.{.{ .from = 4, .to = 12, .tone = .highlight, .message = "look here" }} } });
    try h.editor.run(7, .{ .decorate = .{ .source = "lsp", .items = &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = &msg }} } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = h.atX(1, 3.5) });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    var found = false;
    for (h.ui.semantics) |n| if (n.role == .tooltip) {
        try std.testing.expect(std.mem.startsWith(u8, n.label, "Error: mmm"));
        try std.testing.expect(std.mem.endsWith(u8, n.label, "…"));
        try std.testing.expect(n.label.len < 140);
        found = true;
    };
    try std.testing.expect(found);
}

test "#2 review: F8 and Shift+F8 go to the next and previous problem, wrapping; hints and highlights aren't problems" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{
        .{ .from = 1, .to = 2, .tone = .hint },
        .{ .from = 6, .to = 9, .tone = .warning },
        .{ .from = 10, .to = 11, .tone = .highlight },
        .{ .from = 13, .to = 15, .tone = .@"error" },
    });
    h.key(.f8, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0));
    h.key(.f8, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 13, 15 }, h.range(0));
    h.key(.f8, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 6, 9 }, h.range(0)); // wrapped
    h.key(.f8, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(.{ 13, 15 }, h.range(0)); // back, wrapping
}

test "#2 review: the caret's messages are drawn after its line, so they're seen without a pointer" {
    var h: Harness = undefined;
    try h.init("abc\ndef");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 1, .to = 2, .tone = .@"error", .message = "bad" }});
    const muted = zui.Theme.dark.colors.text_muted;
    const count = struct {
        fn of(f: *const zui.Ui.Frame, g: View.Geometry, c: zui.Color) usize {
            var n: usize = 0;
            for (f.list.commands.items) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, c) and cmd.glyph.x >= g.text_x + 4 * g.column_w and cmd.glyph.y < g.line0_y + g.line_h) {
                n += 1;
            };
            return n;
        }
    }.of;
    var f = try h.built();
    try std.testing.expectEqual(0, count(&f, h.view.geometry, muted)); // caret at 0: not in it
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 2 } });
    f = try h.built();
    try std.testing.expect(count(&f, h.view.geometry, muted) >= 3); // "Error: bad"
}

test "#2 review: the description reads hints too, and a message at the limit is read" {
    var h: Harness = undefined;
    try h.init("abcdef");
    defer h.deinit();
    try decorate(&h, &.{ .{ .from = 1, .to = 3, .tone = .@"error", .message = "bad" }, .{ .from = 2, .to = 2, .hint = "= 3" } });
    try h.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 2 } });
    try h.frame();
    try std.testing.expectEqualStrings("error: bad; hint: = 3", nodeOf(&h.ui, .document, "text").?.description);
    // A message near the limit is still read (cut to fit), the rest left out.
    var msg: [Editor.decoration.max_message - 8]u8 = undefined;
    @memset(&msg, 'm');
    try decorate(&h, &.{ .{ .from = 1, .to = 3, .tone = .@"error", .message = &msg }, .{ .from = 2, .to = 2, .hint = "= 3" } });
    try h.frame();
    const d = nodeOf(&h.ui, .document, "text").?.description;
    try std.testing.expect(std.mem.startsWith(u8, d, "error: mmm"));
    try std.testing.expect(d.len <= Editor.decoration.max_message);
}

test "#2 review: a marker names its message; a range ending at a line's start doesn't mark that line" {
    var h: Harness = undefined;
    try h.init("one\nabcdefgh\nthree");
    defer h.deinit();
    try decorate(&h, &.{.{ .from = 0, .to = 4, .tone = .@"error", .message = "expected ';'" }});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Error on line 1: expected ';'") orelse return error.TestExpectedMarker;
    for (h.ui.semantics) |n| if (n.role == .button) try std.testing.expect(std.mem.indexOf(u8, n.label, "line 2") == null);
}

test "#2 review: info is a dashed wave, so it isn't told from an error by color alone; a highlight isn't an unfocused selection" {
    var h: Harness = undefined;
    try h.init("abcdefgh");
    defer h.deinit();
    try decorate(&h, &.{ .{ .from = 0, .to = 3, .tone = .info }, .{ .from = 4, .to = 6, .tone = .highlight } });
    const f = try h.built();
    const c = zui.Theme.dark.colors;
    for (f.list.commands.items) |cmd| {
        // The wave, not the gutter's info icon.
        if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, c.accent) and cmd.path.segments[0].move.x >= h.colX(0) - 0.5)
            try std.testing.expect(cmd.path.stroke.?.dashes.len > 0);
        if (cmd == .rect) try std.testing.expect(!std.meta.eql(cmd.rect.color, c.selection_unfocused));
    }
    // Text over a highlight keeps its contrast, in every theme.
    for ([_]zui.Theme{ .dark, .light, zui.Theme.dark.highContrast(), zui.Theme.light.highContrast() }) |t|
        try std.testing.expect(zui.Theme.contrast(t.colors.text, highlightColor(t)) >= 4.5);
}
