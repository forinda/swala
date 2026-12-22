// SPDX-License-Identifier: MIT

//! The find and replace bar, the pointer and the caret's blink. (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../../Editor.zig");
const lines = @import("../../lines.zig");
const draw = @import("../draw.zig");
const harness = @import("../test_harness.zig");
const Buffer = Editor.Buffer;
const Harness = harness.Harness;
const expectContents = harness.expectContents;
const findCount = harness.findCount;
const matchColor = draw.matchColor;
const nodeOf = harness.nodeOf;

test "the find bar's options are toggle buttons: Alt+C, Alt+W, Alt+R flip them, pressed while on" {
    var h: Harness = undefined;
    try h.init("Cat cat");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count (a narrow bar leaves it out)
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 2", findCount(&h.ui));
    try std.testing.expect(!nodeOf(&h.ui, .toggle_button, "Match Case").?.state.pressed);
    h.key(.c, .{ .alt = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Match Case").?.state.pressed);
    try std.testing.expectEqualStrings("1 of 1", findCount(&h.ui));
    h.key(.c, .{ .alt = true });
    h.key(.w, .{ .alt = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Match Whole Word").?.state.pressed);
    try std.testing.expectEqualStrings("2 of 2", findCount(&h.ui)); // still on the second
    // Typed after the toggles in the field: the query.
    try expectContents(&h, "Cat cat");
}

test "Alt+Enter in the find field selects every match and gives the keys back to the text" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x x");
}

test "the find bar: Ctrl+F opens it, typing finds, Enter steps, the count is described, Escape goes back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog\ncat\ncat");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count (a narrow bar leaves it out)
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Find") != null);
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    try std.testing.expectEqualStrings("1 of 3", findCount(&h.ui));
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(0));
    try std.testing.expectEqualStrings("2 of 3", findCount(&h.ui));
    h.key(.enter, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    // The text didn't take what the bar did.
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("cat dog\ncat\ncat", text);
    // Matches are drawn: a match color on screen.
    try std.testing.expect(h.shows(matchColor(zui.Theme.dark)));
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Find") == null);
    h.w.inject(.{ .text = .init("!") });
    try h.frame();
    const after = try h.contents();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("!", after[0..1]);
}

test "the replace bar: Ctrl+H, replace one, replace all; a bad regex says so" {
    var h: Harness = undefined;
    try h.init("a1 b2 c3");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count (a narrow bar leaves it out)
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Replace") != null);
    h.key(.r, .{ .alt = true }); // regex on, from the field
    h.w.inject(.{ .text = .init("(\\w)(\\d)") });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 3", findCount(&h.ui));
    h.clickNode(.text_input, "Replace"); // to the replace field
    h.w.inject(.{ .text = .init("$2$1") });
    try h.frame();
    h.key(.enter, .{}); // replace this one
    try h.frame();
    const one = try h.contents();
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualStrings("1a b2 c3", one);
    h.key(.enter, .{ .ctrl = true, .alt = true }); // replace all
    try h.frame();
    const all = try h.contents();
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("1a 2b 3c", all);
    h.key(.f, .{ .ctrl = true }); // back to the query, its text selected
    try h.frame();
    h.w.inject(.{ .text = .init("(") });
    try h.frame();
    try std.testing.expectEqualStrings("Invalid pattern", findCount(&h.ui));
}

test "the pointer is a text cursor over the text only: a hand over line numbers, an arrow over the scrollbar" {
    var h: Harness = undefined;
    try h.init("ab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\nab\ncd\n");
    defer h.deinit();
    const over_text = h.at(0, 1);
    h.w.inject(.{ .pointer_motion = over_text });
    try h.frame();
    try std.testing.expectEqual(.text, h.w.cursor);
    // The gutter's line numbers: a hand (a click selects the line).
    h.w.inject(.{ .pointer_motion = .{ .x = 2, .y = over_text.y } });
    try h.frame();
    try std.testing.expectEqual(.pointer, h.w.cursor);
    // The vertical scrollbar, at the window's right edge.
    h.w.inject(.{ .pointer_motion = .{ .x = 298, .y = over_text.y } });
    try h.frame();
    try std.testing.expectEqual(.default, h.w.cursor);
}

test "the caret blinks at the desktop's pace; input shows it at once; a selection or 10 s idle holds it still" {
    var h: Harness = undefined;
    try h.init("ab\ncd");
    defer h.deinit();
    h.ui.system.caret_blink_ms = 1000;
    h.key(.right, .{}); // input: the blink starts over
    try h.frame();
    try std.testing.expect(h.caretShown());
    h.w.advance(600); // past half a blink: off
    try h.frame();
    try std.testing.expect(!h.caretShown());
    h.w.advance(500); // on again
    try h.frame();
    try std.testing.expect(h.caretShown());
    h.w.advance(450); // off (mid-phase: 1550 ms)
    try h.frame();
    try std.testing.expect(!h.caretShown());
    h.key(.right, .{}); // a key shows it at once
    try h.frame();
    try std.testing.expect(h.caretShown());
    // Idle 10 s: it holds still, shown, and asks no more frames.
    h.w.advance(10_100);
    try h.frame();
    try std.testing.expect(h.caretShown());
    h.w.advance(500);
    try h.frame();
    try std.testing.expect(h.caretShown());
    // A selection: shown, still.
    h.key(.right, .{ .shift = true });
    try h.frame();
    h.w.advance(600);
    try h.frame();
    try std.testing.expect(h.caretShown());
    // Blinking off in the desktop's settings: always shown.
    h.ui.system.caret_blink = false;
    h.key(.left, .{});
    try h.frame();
    h.w.advance(600);
    try h.frame();
    try std.testing.expect(h.caretShown());
}

test "where the desktop doesn't draw title bars (GNOME), the text starts below zui's" {
    var h: Harness = undefined;
    try h.init("first\nsecond");
    defer h.deinit();
    h.w.close();
    h.w = try .open(std.testing.allocator, 300, 120, 1);
    h.w.offers_decorations = false;
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(.client, h.w.decorations);
    const line0_y = h.view.geometry.line0_y;
    const bar_h = zui.widgets.titleBarHeight(&(try h.built()));
    try std.testing.expect(bar_h > 0);
    // Line 1's top is under the title bar, not behind it.
    try std.testing.expect(line0_y >= bar_h);
}

test "with the find bar open, the text starts below it: glyphs and highlights on the same rows" {
    var h: Harness = undefined;
    try h.init("ab\ncd");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    const f = try h.built();
    const bar_h = h.view.find_bar.shown;
    try std.testing.expect(bar_h > 0);
    // The first row's top is under the bar, and the text's four glyphs
    // and two line numbers are drawn below it (the bar's own text,
    // "Find", above).
    try std.testing.expect(h.view.geometry.line0_y >= bar_h);
    var below: usize = 0;
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.y >= h.view.geometry.line0_y) {
        below += 1;
    };
    try std.testing.expectEqual(6, below);
}

test "Ctrl+F with a selection searches for it at once" {
    var h: Harness = undefined;
    try h.init("cat dog cat dog");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count (a narrow bar leaves it out)
    try h.view.runLocal(.{ .select = .{ .tail = 4, .head = 7 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("1 of 2", findCount(&h.ui));
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 12, 15 }, h.range(0));
}

test "bindings still work from the find bar's fields" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.h, .{ .ctrl = true }); // the replacement row, from the query field
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Replace") != null);
    h.key(.l, .{ .ctrl = true, .shift = true }); // every match selected
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
    // The field's own keys stay the field's: Ctrl+A selects its text, not
    // the document's.
    h.key(.a, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
}

test "replace all from the bar: the frame drawn shows the text after it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\nd");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    h.key(.r, .{ .alt = true }); // regex on, from the field
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    const text = try h.contents();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("abcd", text);
    // No line number drawn below the first (the gutter is plain there).
    const g = h.view.geometry;
    const b = h.w.bitmap();
    const top: i32 = @intFromFloat(g.line0_y + g.line_h);
    const plain = b.get(1, top);
    var y = top;
    while (y < @min(b.height, @as(i32, @intFromFloat(g.line0_y + 4 * g.line_h)))) : (y += 1) {
        var x: i32 = 0;
        while (x < @as(i32, @intFromFloat(g.text_x - g.column_w))) : (x += 1) try std.testing.expectEqual(plain, b.get(x, y));
    }
}

test "a long line of matches: those in view are drawn" {
    var h: Harness = undefined;
    const line = try std.testing.allocator.alloc(u8, 3 * 5000);
    defer std.testing.allocator.free(line);
    for (0..5000) |i| @memcpy(line[3 * i ..][0..3], "ab ");
    try h.init(line);
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("ab") });
    try h.frame();
    const f = try h.built();
    const mc = matchColor(zui.Theme.dark);
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, mc)) {
        n += 1;
    };
    try std.testing.expect(n > 0 and n < 200);
}

test "Alt+Enter in the query selects every match before the search has counted them" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    // The background search hasn't published its matches yet: the bar
    // counts none.
    h.view.editor.finder.matches.clearRetainingCapacity();
    try h.frame();
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expectEqual(3, h.view.editor.selected_matches);
    try std.testing.expect(!h.view.find_bar.find.revealed);
}

test "Alt+Enter with no matches keeps the bar open, its field focused" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 0, .head = 3 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("zz") });
    try h.frame();
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try expectContents(&h, "cat dog"); // "cat" not typed over
    try std.testing.expectEqualStrings("zzq", h.view.find_bar.find.query.items);
}

test "review: in the replacement field, Shift+Enter goes to the previous match and Alt+Enter selects them all" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.clickNode(.text_input, "Replace");
    try h.frame();
    h.key(.enter, .{ .shift = true }); // back, wrapping
    try h.frame();
    try std.testing.expectEqual(.{ 8, 11 }, h.range(0));
    try expectContents(&h, "cat cat cat"); // nothing replaced
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x x x");
}

test "review: Alt+Enter finding nothing keeps the bar, even before the background search says it's done" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.view.runLocal(.{ .select = .{ .tail = 0, .head = 3 } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("zz") });
    try h.frame();
    h.view.editor.finder.done = false; // a search still running
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try std.testing.expect(h.view.find_bar.find.revealed);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try expectContents(&h, "cat dog");
}

test "the find bar's controls stay inside it when the window is narrow" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    for (h.ui.semantics) |n| if (n.role == .button or n.role == .text_input) {
        try std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= 300);
    };
}

test "Ctrl+Alt+Enter replaces all only with the replacement field shown" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectContents(&h, "cat cat");
}

test "Ctrl+Alt+Enter in the query with the replace row shown replaces all once (zui's key, not swala's too)" {
    var h: Harness = undefined;
    try h.init("a b a");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count (a narrow bar leaves it out)
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("a") });
    try h.frame();
    h.clickNode(.text_input, "Replace");
    h.w.inject(.{ .text = .init("aa") });
    try h.frame();
    h.clickNode(.text_input, "Find");
    try h.frame();
    h.key(.enter, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectContents(&h, "aa b aa");
}

test "F3 in a find field steps one match" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.key(.f3, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0));
}

test "a Ctrl+V still being read when the find bar opens pastes into the text" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    h.key(.end, .{});
    h.key(.v, .{ .ctrl = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.releasePaste();
    try h.frame();
    try expectContents(&h, "abXY");
}

test "keys after Ctrl+F or Escape in the same frame go where the focus went" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("c") });
    try h.frame();
    try expectContents(&h, "ab");
    try std.testing.expectEqualStrings("c", h.view.find_bar.find.query.items);
    h.key(.escape, .{});
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expectEqualStrings("c", h.view.find_bar.find.query.items);
    try expectContents(&h, "xab");
}

test "with a find field focused, the input method's caret is the field's" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const area = h.w.text_area.?;
    try std.testing.expect(area.y < h.view.geometry.line0_y);
}

test "a matched line break is highlighted, one column wide" {
    var h: Harness = undefined;
    try h.init("a\nb\nc");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.r, .{ .alt = true }); // regex on, from the field
    h.w.inject(.{ .text = .init("\\n") });
    try h.frame();
    // The first is selected (drawn as a selection); the second shows as a match.
    try std.testing.expect(h.shows(matchColor(zui.Theme.dark)));
}

test "a new tab width moves the caret's column at once" {
    var h: Harness = undefined;
    try h.init("\tx");
    defer h.deinit();
    defer lines.setTabWidth(4);
    h.key(.right, .{});
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(4, try h.view.caretColumn(arena.allocator(), 1));
    var o = h.view.options;
    o.tab_width = 2;
    try h.view.setOptions(o);
    try std.testing.expectEqual(2, try h.view.caretColumn(arena.allocator(), 1));
}

test "the find bar's controls stay inside it in a narrow window" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.h, .{ .ctrl = true });
    try h.frame();
    for ([_]f32{ 2, 40, 100, 160, 200, 240, 300 }) |width| {
        var f = try h.ui.begin(width, 120, 1);
        try h.view.build(&f);
        try f.end();
        for (f.semantics.nodes.items) |n| if (n.role == .button or n.role == .text_input or n.role == .label) {
            std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= width) catch |e| {
                std.debug.print("width {d}: {s} at {d}..{d}\n", .{ width, n.label, n.bounds.x, n.bounds.x + n.bounds.w });
                return e;
            };
        };
    }
}

test "with motion on, the find bar slides in and what's typed right after Ctrl+F lands in its query" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.ui.reduced_motion = false;
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("c") });
    try h.frame();
    // Sliding in: not all of it shows yet.
    const first = h.view.find_bar.shown;
    h.w.advance(16);
    h.w.inject(.{ .text = .init("a") });
    try h.frame();
    try std.testing.expectEqualStrings("ca", h.view.find_bar.find.query.items);
    try expectContents(&h, "ab");
    h.w.advance(1000);
    try h.frame();
    try std.testing.expect(first < h.view.find_bar.shown);
}

test "a search still running: the count says so, and finding none yet isn't an error" {
    var h: Harness = undefined;
    try h.init("cat dog\ncat\ncat");
    defer h.deinit();
    try h.w.resize(600, 120, 1); // room for the count
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    h.view.editor.finder.done = false; // a background search not done
    try h.frame();
    try std.testing.expectEqualStrings("1 of at least 3", findCount(&h.ui));
    h.view.editor.finder.matches.clearRetainingCapacity();
    try h.frame();
    try std.testing.expectEqualStrings("Searching", findCount(&h.ui));
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Find").?.state.invalid == false);
}
