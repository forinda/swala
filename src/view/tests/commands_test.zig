// SPDX-License-Identifier: MIT

//! The menu bar, the command palette and the selection commands' prompt (#3). (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../../Editor.zig");
const view_mod = @import("../../view.zig");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const View = view_mod.View;
const expectContents = harness.expectContents;
const nodeOf = harness.nodeOf;

test "the menu bar runs an item as its shortcut would, and gives the keys back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1); // room for a whole menu
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    h.clickNode(.menuitem, "Select All");
    try h.frame();
    try std.testing.expectEqual(.{ 0, 7 }, h.range(0));
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "the menu bar by keyboard: Alt+E opens Edit, Escape gives the keys back to the text" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1);
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Undo") == null);
    h.key(.e, .{ .alt = true });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Undo") != null);
    try expectContents(&h, "cat dog");
    h.key(.escape, .{});
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Undo") == null);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xcat dog");
}

test "File › Quit with unsaved changes asks first" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try h.w.resize(600, 480, 1);
    try h.frame();
    try std.testing.expect(!h.view.close_dialog);
    h.clickNode(.menuitem, "File");
    try h.frame();
    h.clickNode(.menuitem, "Quit");
    try h.frame();
    try std.testing.expect(h.view.close_dialog);
}

test "Edit › Find opens the find bar with what's typed next in its field" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 480, 1); // room for a whole menu
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    h.clickNode(.menuitem, "Find");
    try h.frame();
    h.w.inject(.{ .text = .init("dog") });
    try h.frame();
    try expectContents(&h, "cat dog");
    try std.testing.expectEqualStrings("dog", h.view.find_bar.find.query.items);
}

test "menu items show the keymap's shortcuts, rebinding followed; Problems checked while shown" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 520, 1); // room for a whole menu
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    try std.testing.expectEqualStrings("Ctrl+Z", nodeOf(&h.ui, .menuitem, "Undo").?.shortcut);
    try std.testing.expectEqualStrings("Ctrl+F", nodeOf(&h.ui, .menuitem, "Find").?.shortcut);
    h.key(.escape, .{});
    try h.view.keymap.unbind("ctrl+z");
    try h.view.keymap.bind("ctrl+u", .{ .command = .{ .undo = .{} } });
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    try std.testing.expectEqualStrings("Ctrl+U", nodeOf(&h.ui, .menuitem, "Undo").?.shortcut);
    h.key(.escape, .{});
    try h.frame();
    h.clickNode(.menuitem, "View");
    try h.frame();
    try std.testing.expectEqualStrings("Ctrl+Shift+P", nodeOf(&h.ui, .menuitem, "Command Palette").?.shortcut);
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Problems").?.state.checked);
    h.clickNode(.menuitem, "Problems");
    try h.frame();
    try std.testing.expect(h.view.problems.open);
    h.clickNode(.menuitem, "View");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Problems").?.state.checked);
}

test "a menu item after one left out (the composer's, none on) runs its own action, not its neighbour's" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    try h.w.resize(600, 520, 1);
    try h.frame();
    h.clickNode(.menuitem, "View");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Composer") == null);
    h.clickNode(.menuitem, "Color Theme…");
    try h.frame();
    try h.frame();
    // Asked of the app (it lists the themes), not Terminal run.
    try std.testing.expect(h.view.theme_pick.wanted);
    try std.testing.expect(!h.view.terminals.shown);
}

test "Ctrl+Shift+P opens the command palette; typing filters, Enter runs the command" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("selall") }); // right after the shortcut: the palette's
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expectEqualStrings(">selall", h.view.palette_query.items); // #347: after its prefix
    try expectContents(&h, "cat dog");
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expectEqual(.{ 0, 7 }, h.range(0)); // select_all ran
    // The keys are the text's again.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "the palette names commands in words, title case, and leaves out what only agents read" {
    var h: Harness = undefined;
    try h.init("cat dog");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    var labels: usize = 0;
    for (h.ui.semantics) |n| if (n.role == .label and n.parent != null and h.ui.semantics[n.parent.?].role == .list_item) {
        labels += 1;
        // A shortcut ("Ctrl+A") or a title: no command ids.
        try std.testing.expect(std.mem.indexOfScalar(u8, n.label, '_') == null);
        try std.testing.expect(std.ascii.isUpper(n.label[0]));
    };
    try std.testing.expect(labels > 0);
    for ([_][]const u8{ "problems", "project_results", "Problems", "Project Results" }) |hidden|
        for (@import("../../commands.zig").palette) |c| try std.testing.expect(!std.mem.eql(u8, c.title, hidden));
    // Typing a word of the title finds it.
    h.w.inject(.{ .text = .init("all matches") });
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "Select All Matches") != null);
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
}

test "F3 still steps from the palette's field: only the find bar's own keys skip their bindings" {
    var h: Harness = undefined;
    try h.init("cat cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f3, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0));
}

test "Escape that closes the find bar is taken: palette, Ctrl+F from it, Escape, typing goes to the text" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    try std.testing.expect(!h.view.palette_open);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "xab");
}

test "with motion on, what's typed after Ctrl+F goes to the query, in that frame and the next" {
    var h: Harness = undefined;
    try h.init("ab");
    defer h.deinit();
    h.ui.reduced_motion = false;
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("c") });
    try h.frame();
    h.w.advance(1);
    h.w.inject(.{ .text = .init("a") });
    try h.frame();
    try expectContents(&h, "ab");
    try std.testing.expectEqualStrings("ca", h.view.find_bar.find.query.items);
}

test "Escape after Enter in one frame: the step happens, then the bar closes and the keys are the text's" {
    var h: Harness = undefined;
    try h.init("cat cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("cat") });
    h.key(.enter, .{});
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0)); // stepped to the second
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "cat x");
}

test "Escape closes the palette and leaves the find bar open" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expect(h.view.find_bar.find.revealed);
}

test "the palette over the find bar gives the keys back to the bar's query; Ctrl+F in it closes it" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "cat");
    try std.testing.expectEqualStrings("x", h.view.find_bar.find.query.items);
    // Ctrl+F from the palette: the find bar's query, the palette gone.
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    h.w.inject(.{ .text = .init("z") });
    try h.frame();
    try expectContents(&h, "cat");
    try std.testing.expect(std.mem.endsWith(u8, h.view.find_bar.find.query.items, "z"));
}

test "#3: Ctrl+K S asks for a pattern; Enter selects the matches and says so; the keys go back to the text" {
    var h: Harness = undefined;
    try h.init("a=1, b=2");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true }); // select all
    h.key(.k, .{ .ctrl = true });
    // The chord's own key types its letter, which goes nowhere.
    h.w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{}, .pressed = true } });
    h.w.inject(.{ .text = .init("s") });
    h.w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{}, .pressed = false } });
    h.w.inject(.{ .text = .init("\\d") }); // right after the shortcut: the prompt's
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try std.testing.expectEqualStrings("\\d", h.view.prompt.pattern.items);
    try std.testing.expect(nodeOf(&h.ui, .dialog, "Select Matches") != null);
    try expectContents(&h, "a=1, b=2");
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
    try std.testing.expectEqual(.{ 2, 3 }, h.range(0));
    try std.testing.expectEqualStrings("1 selection, now 2", h.view.toasts.entries[0].text());
    h.w.inject(.{ .text = .init("9") });
    try h.frame();
    try expectContents(&h, "a=9, b=9");
}

test "#3: in the prompt, a pattern that doesn't compile says why on Enter, not while typing; Escape changes nothing" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.k, .{}); // keep_matching
    h.w.inject(.{ .text = .init("(") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.prompt.problem_len); // no alert per key
    // The field says what Enter does: the command, on screen too.
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Keep selections matching") != null);
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try std.testing.expect(h.view.prompt.problem_len > 0);
    try std.testing.expect(nodeOf(&h.ui, .alert, h.view.prompt.problem_buf[0..h.view.prompt.problem_len]) != null);
    // Tab stays in the dialog: typing doesn't reach the text behind it.
    h.key(.tab, .{});
    h.key(.tab, .{ .shift = true });
    try h.frame();
    h.w.inject(.{ .text = .init("z") });
    try h.frame();
    try expectContents(&h, "abc");
    try std.testing.expectEqual(0, h.view.prompt.problem_len); // changed: said again on Enter
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    try std.testing.expectEqual(.{ 0, 3 }, h.range(0));
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "x");
}

test "#3: an empty pattern with no find query keeps the prompt open and says so; the last pattern comes back, selected" {
    var h: Harness = undefined;
    try h.init("a1 b2");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.s, .{});
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try std.testing.expectEqualStrings("Type a pattern: there's no find query to use", h.view.prompt.problem_buf[0..h.view.prompt.problem_len]);
    h.w.inject(.{ .text = .init("\\d") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
    // Again: the last pattern, typed over.
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.k, .{ .shift = true }); // drop_matching
    h.w.inject(.{ .text = .init("b") });
    try h.frame();
    try std.testing.expectEqualStrings("b", h.view.prompt.pattern.items);
    // Its button runs it too.
    h.clickNode(.button, "Drop");
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
}

test "#3: a press outside closes the prompt and keeps the focus where it went; Escape on carets leaves the toast" {
    var h: Harness = undefined;
    try h.init("a\nb\n");
    defer h.deinit();
    // Room for the prompt below the menu and find bars, as a window has.
    try h.w.resize(300, 260, 1);
    h.key(.a, .{ .ctrl = true });
    h.key(.i, .{ .shift = true, .alt = true }); // split_lines
    try h.frame();
    try std.testing.expectEqual(1, h.view.toasts.len);
    h.key(.escape, .{}); // collapses the carets, not the toast too
    try h.frame();
    try std.testing.expectEqual(1, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
    try std.testing.expectEqual(1, h.view.toasts.len);
    h.key(.f, .{ .ctrl = true }); // the find bar
    try h.frame();
    h.click(h.at(0, 0)); // the keys back to the text, the bar still open
    try h.frame();
    h.key(.k, .{ .ctrl = true });
    h.key(.s, .{});
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    // A press in the find bar's field: the prompt closes, the field keeps the keys.
    const field = nodeOf(&h.ui, .text_input, "Find").?.bounds;
    h.click(.{ .x = field.x + 4, .y = field.y + field.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try std.testing.expect(std.mem.indexOfScalar(u8, h.view.find_bar.find.query.items, 'q') != null);
    try expectContents(&h, "a\nb\n");
}

test "#3: Ctrl+K R asks for a pattern, then the replacement; its preview counts; Enter replaces once" {
    var h: Harness = undefined;
    try h.init("a1 b2 c3");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.k, .{ .ctrl = true });
    h.key(.r, .{});
    h.w.inject(.{ .text = .init("[ab]") });
    try h.frame();
    h.key(.enter, .{}); // on to the replacement
    try h.frame();
    h.w.inject(.{ .text = .init("_") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("Would replace 2: a to _", h.view.prompt.would_buf[0..h.view.prompt.would_len]);
    try expectContents(&h, "a1 b2 c3");
    h.key(.enter, .{});
    try h.frame();
    try expectContents(&h, "_1 _2 c3");
    try std.testing.expectEqualStrings("Replaced 2", h.view.toasts.entries[0].text());
    _ = try h.view.editor.run(Editor.Buffer.local, .{ .undo = .{} });
    try expectContents(&h, "a1 b2 c3");
}

test "#3: the palette's selection commands: a pattern one asks, the rest run; a refusal says why" {
    var h: Harness = undefined;
    try h.init("b\na\n");
    defer h.deinit();
    h.key(.a, .{ .ctrl = true });
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("sort selections") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try expectContents(&h, "a\nb\n");
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("drop selections matching") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(h.view.prompt.open);
    try h.frame(); // the field has the keys
    h.w.inject(.{ .text = .init("a") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqualStrings("No selection would be left; nothing changed", h.view.toasts.entries[h.view.toasts.len - 1].text());
    try std.testing.expectEqual(.{ 0, 4 }, h.range(0));
}

test "#3: a chord ending in Ctrl+S types nothing: what's typed right after is the prompt's (review)" {
    var h: Harness = undefined;
    try h.init("x1 y2");
    defer h.deinit();
    try h.view.keymap.bind("ctrl+k ctrl+s", .{ .command = .{ .select_matches = .{} } });
    h.key(.k, .{ .ctrl = true });
    // Typed fast: in the same frame, before Ctrl+S is let go.
    h.w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    h.w.inject(.{ .text = .init("\\d") });
    h.w.inject(.{ .key = .{ .sym = .s, .code = 0, .mods = .{ .ctrl = true }, .pressed = false } });
    try h.frame();
    try std.testing.expectEqualStrings("\\d", h.view.prompt.pattern.items);
}

test "#3: a binding that gives the pattern runs without asking" {
    var h: Harness = undefined;
    try h.init("x1 y2");
    defer h.deinit();
    try h.view.keymap.bind("alt+d", .{ .command = .{ .select_matches = .{ .pattern = "\\d" } } });
    h.key(.a, .{ .ctrl = true });
    h.key(.d, .{ .alt = true });
    try h.frame();
    try std.testing.expect(!h.view.prompt.open);
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Editor.Buffer.local)).list.items.len);
}

test "the menu bar's row is filled, not see-through behind its titles" {
    var h: Harness = undefined;
    try h.init("text");
    defer h.deinit();
    const f = try h.built();
    const want: zui.DrawList.Rect = .{ .x = f.client.x, .y = f.client.y, .w = f.client.w, .h = @import("../../menu_bar.zig").height(&f) };
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.surface) and std.meta.eql(c.rect.bounds, want)) return;
    return error.TestExpectedBarFill;
}

test "View › Command Palette opens the palette, and the click that chose it doesn't close it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.w.resize(600, 400, 1);
    try h.frame();
    h.clickNode(.menuitem, "View");
    try h.frame();
    h.clickNode(.menuitem, "Command Palette");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    // Typed next: the palette's query.
    h.w.inject(.{ .text = .init("save") });
    try h.frame();
    try std.testing.expectEqualStrings(">save", h.view.palette_query.items); // #347: after its prefix
}

test "Selection › the commands that ask for a pattern open its prompt" {
    const Want = struct { label: []const u8, kind: @import("../../prompt.zig").Kind };
    for ([_]Want{
        .{ .label = "Select Matching…", .kind = .select_matches },
        .{ .label = "Split Selections…", .kind = .split_selections },
        .{ .label = "Keep Selections Matching…", .kind = .keep_matching },
        .{ .label = "Drop Selections Matching…", .kind = .drop_matching },
    }) |want| {
        var h: Harness = undefined;
        try h.init("one two one\n");
        defer h.deinit();
        try h.w.resize(600, 500, 1);
        try h.frame();
        h.clickNode(.menuitem, "Selection");
        try h.frame();
        h.clickNode(.menuitem, want.label);
        try h.frame();
        try h.frame();
        try std.testing.expect(h.view.prompt.open);
        try std.testing.expectEqual(want.kind, h.view.prompt.kind);
    }
}

test "Escape in an open menu closes the menu alone: the find bar, the problems and search panels stay" {
    var h: Harness = undefined;
    try h.init("one two\n");
    defer h.deinit();
    try h.w.resize(700, 500, 1);
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.find_bar.find.revealed);
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    _ = nodeOf(&h.ui, .menu, "Edit") orelse return error.TestExpectedMenu;
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .menu, "Edit"));
    try std.testing.expect(h.view.find_bar.find.revealed);
}

test "Edit › Select All and Cut act on the find field while it has the keys, not on the text" {
    var h: Harness = undefined;
    try h.init("one two\n");
    defer h.deinit();
    try h.w.resize(700, 500, 1);
    try h.frame();
    h.key(.f, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("abc") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("abc", h.view.find_bar.find.query.items);
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    // What the field takes: Select All (it has text).
    try std.testing.expect(!(nodeOf(&h.ui, .menuitem, "Select All") orelse return error.TestExpectedItem).state.disabled);
    h.clickNode(.menuitem, "Select All");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    h.clickNode(.menuitem, "Cut");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("", h.view.find_bar.find.query.items);
    try expectContents(&h, "one two\n");
    // Escape closes the find bar: the text has the keys, the items its.
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.find_bar.find.revealed);
    h.clickNode(.menuitem, "Edit");
    try h.frame();
    try std.testing.expect(!(nodeOf(&h.ui, .menuitem, "Cut") orelse return error.TestExpectedItem).state.disabled);
}

test "a key binding wins over a menu's Alt+letter: Alt+E bound runs its action, the Edit menu stays shut and loses its underline" {
    var h: Harness = undefined;
    try h.init("one\n");
    defer h.deinit();
    try h.w.resize(700, 500, 1);
    _ = try h.view.keymap.apply("{ \"alt+e\": { \"upper_case\": {} } }", "keymap.json");
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.key(.e, .{ .alt = true });
    try h.frame();
    try h.frame();
    try expectContents(&h, "ONE\n");
    try std.testing.expectEqual(null, nodeOf(&h.ui, .menu, "Edit"));
    // Alt+F, not bound, still opens File.
    h.key(.f, .{ .alt = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menu, "File") orelse return error.TestExpectedMenu;
}

test "F10 then the arrows into Edit: the text still has the keys, so Cut is enabled" {
    var h: Harness = undefined;
    try h.init("one two\n");
    defer h.deinit();
    try h.w.resize(700, 500, 1);
    try h.frame();
    h.key(.f10, .{});
    try h.frame();
    h.key(.right, .{});
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menu, "Edit") orelse return error.TestExpectedMenu;
    try std.testing.expect(!(nodeOf(&h.ui, .menuitem, "Cut") orelse return error.TestExpectedItem).state.disabled);
}

test "#557 review: Ctrl+/ and Shift+Alt+A in a file with no comment markers say so; the frame goes on; Vim's gcc too, its state reset" {
    var h: Harness = undefined;
    try h.init("ab\n");
    defer h.deinit();
    try h.frame();
    h.key(.slash, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("This file's language has no comment marker for that", h.view.toasts.entries[h.view.toasts.len - 1].text());
    h.key(.a, .{ .shift = true, .alt = true });
    try h.frame();
    try std.testing.expectEqual(2, h.view.toasts.len);
    try expectContents(&h, "ab\n");
    h.view.options.vim_mode = true;
    try h.frame();
    h.w.inject(.{ .text = .init("gcc") });
    try h.frame();
    try std.testing.expectEqual(3, h.view.toasts.len);
    // Nothing pending after it: `x` deletes a character.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try expectContents(&h, "b\n");
}
