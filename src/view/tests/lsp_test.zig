// SPDX-License-Identifier: MIT

//! Language servers in the view (#46): hover, show_hover, go to definition, the problems panel. (#124: out of view.zig)

const std = @import("std");
const Editor = @import("../../Editor.zig");
const commands = @import("../../commands.zig");
const view_mod = @import("../../view.zig");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const LspRig = harness.LspRig;
const View = view_mod.View;
const nodeOf = harness.nodeOf;
const problemsList = harness.problemsList;

/// Whether a node of the window says `text`.
fn says(r: *LspRig, text: []const u8) bool {
    for (r.ui.semantics) |n| if (std.mem.eql(u8, n.label, text)) return true;
    return false;
}

test "lsp (#379 review): a card too tall for either side stays in the window; Ctrl+C on it keeps it (its text copied)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("a\nb\nc\nd\ne\nconst abc = 1;\nf\ng\n");
    defer r.deinit();
    r.w.inject(.{ .pointer_motion = r.at(5, 7.5) });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(std.testing.allocator);
    try long.appendSlice(std.testing.allocator, "{\"contents\":{\"kind\":\"markdown\",\"value\":\"");
    for (0..60) |k| try long.print(std.testing.allocator, "Line {d}.\\n\\n", .{k});
    try long.appendSlice(std.testing.allocator, "\"}}");
    try r.answer("textDocument/hover", long.items);
    const card = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    try std.testing.expect(card.bounds.y >= 0);
    try std.testing.expect(card.bounds.y + card.bounds.h <= @as(f32, @floatFromInt(r.w.height)) + 0.5);
    // Ctrl+C with the pointer on it: kept, for the copy.
    r.w.inject(.{ .pointer_motion = .{ .x = card.bounds.x + 10, .y = card.bounds.y + 10 } });
    try r.frame();
    r.w.inject(.{ .key = .{ .sym = .c, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    // Another key: gone.
    r.w.inject(.{ .key = .{ .sym = .x, .code = 0, .mods = .{}, .pressed = true } });
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
}

test "lsp (#397): the card stays within the text, not over the panel below it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("a\nb\nc\nd\ne\nconst abc = 1;\nf\ng\n");
    defer r.deinit();
    // The problems panel below the text.
    try r.view.toggleProblems();
    try r.frame();
    const text = harness.docNode(&r.ui).bounds;
    r.w.inject(.{ .pointer_motion = r.at(5, 7.5) });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(std.testing.allocator);
    try long.appendSlice(std.testing.allocator, "{\"contents\":{\"kind\":\"markdown\",\"value\":\"");
    for (0..60) |k| try long.print(std.testing.allocator, "Line {d}.\\n\\n", .{k});
    try long.appendSlice(std.testing.allocator, "\"}}");
    try r.answer("textDocument/hover", long.items);
    const card = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    try std.testing.expect(card.bounds.y >= text.y - 0.5);
    try std.testing.expect(card.bounds.y + card.bounds.h <= text.y + text.h + 0.5);
}

test "lsp: the pointer resting on a name asks the server; the whole answer is a card until the pointer leaves it and the name (#367)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    r.w.inject(.{ .pointer_motion = r.at(0, 7.5) });
    try r.frame();
    try std.testing.expectEqual(0, r.count("textDocument/hover")); // not yet
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    try std.testing.expectEqual(7, (try r.last("textDocument/hover")).object.get("params").?.object.get("position").?.object.get("character").?.integer);
    try r.answer("textDocument/hover", "{\"contents\":{\"kind\":\"markdown\",\"value\":\"```zig\\nconst abc: comptime_int\\n```\\nA **number**, see `abc`.\"},\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":9}}}");
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    // Whole: the signature and the words, Markdown's marks drawn.
    try std.testing.expect(says(&r, "const abc: comptime_int"));
    try std.testing.expect(says(&r, "A number, see abc."));
    try @import("zui").testing.golden.expectMatchesFile(r.w.bitmap(), "src/testdata/golden/hover_card.png");
    // Along the name: the same answer, nothing asked again.
    r.w.inject(.{ .pointer_motion = r.at(0, 8.5) });
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    // By the name (moved left only to stay in the window), below it.
    const card = nodeOf(&r.ui, .tooltip, "Documentation").?;
    try std.testing.expect(card.bounds.x <= r.at(0, 6).x + r.view.geometry.column_w);
    try std.testing.expect(card.bounds.x >= 0 and card.bounds.x + card.bounds.w <= @as(f32, @floatFromInt(r.w.width)) + 1);
    try std.testing.expect(card.bounds.y >= r.at(0, 6).y);
    // Onto the card (WCAG 1.4.13): it stays.
    r.w.inject(.{ .pointer_motion = .{ .x = card.bounds.x + card.bounds.w / 2, .y = card.bounds.y + card.bounds.h / 2 } });
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    // Off both (the row's start, left of the name, above the card): gone.
    r.w.inject(.{ .pointer_motion = r.at(0, 1) });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    // Past a line's end, nothing is asked.
    r.w.inject(.{ .pointer_motion = r.at(0, 30) });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
}

test "lsp: typing with the pointer still asks nothing and hides the card; show_hover isn't undone by a resting pointer" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    r.w.inject(.{ .pointer_motion = r.at(0, 7.5) });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try r.answer("textDocument/hover", "{\"contents\":\"abc: comptime_int\",\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":9}}}");
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedCard;
    try r.view.runLocal(.{ .select = .{ .tail = 29, .head = 29 } });
    for (0..3) |_| {
        r.w.inject(.{ .text = .init("x") });
        try r.frame();
        r.w.advance(View.hover_rest_ms + 10);
        try r.frame();
    }
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    // Ctrl+K Ctrl+I with the pointer resting elsewhere: the caret's.
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    r.w.advance(View.hover_rest_ms + 10);
    try r.frame();
    try std.testing.expectEqual(0, r.count("$/cancelRequest"));
    try r.answer("textDocument/hover", "{\"contents\":\"abc: comptime_int\"}");
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
}

test "lsp: show_hover opens the whole answer in a popup at the caret, read by screen readers; Escape closes it and keeps the selection" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\n");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 6, .head = 8 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try std.testing.expectEqual(8, (try r.last("textDocument/hover")).object.get("params").?.object.get("position").?.object.get("character").?.integer);
    try r.answer("textDocument/hover", "{\"contents\":\"abc: comptime_int\\n\\nA number.\"}");
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    try std.testing.expect(std.mem.indexOf(u8, nodeOf(&r.ui, .document, "text").?.description, "A number.") != null);
    // Escape closes the popup, not a notice under it.
    r.view.say(.info, "Something.", .{});
    try r.frame();
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    try std.testing.expect(r.view.notice.revealed);
    try std.testing.expectEqual([2]usize{ 6, 8 }, r.range()); // not collapsed
    try std.testing.expectEqualStrings("", nodeOf(&r.ui, .document, "text").?.description);
    // Asked again there: the answer kept opens at once.
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    // An empty answer: said, no popup.
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.answer("textDocument/hover", "null");
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    try std.testing.expectEqualStrings("Nothing to show here.", r.view.notice.text());
}

test "lsp: the show_hover popup: Markdown fences dropped, long text scrolls, a second Ctrl+K Ctrl+I focuses it, Escape gives the keys back; over the problems list Escape closes it first" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\n");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(r.arena.allocator(), "```zig\\nconst abc: comptime_int\\n```");
    for (0..200) |i| try long.print(r.arena.allocator(), "\\nLine {d}.", .{i});
    try r.answer("textDocument/hover", try std.fmt.allocPrint(r.arena.allocator(), "{{\"contents\":{{\"kind\":\"markdown\",\"value\":\"{s}\"}}}}", .{long.items}));
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    const said = nodeOf(&r.ui, .document, "text").?.description;
    try std.testing.expect(std.mem.indexOf(u8, said, "```") == null);
    try std.testing.expect(std.mem.indexOf(u8, said, "const abc: comptime_int") != null);
    try std.testing.expect(said.len <= Editor.decoration.max_message + 8);
    _ = nodeOf(&r.ui, .scrollbar, "vertical") orelse return error.TestExpectedScrollbar;
    // Again: the keys go into it; Escape closes it and gives them back.
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.frame();
    try std.testing.expect(!nodeOf(&r.ui, .document, "text").?.state.focused);
    try std.testing.expectEqual(1, r.count("textDocument/hover"));
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    r.w.inject(.{ .text = .init("x") });
    try r.frame();
    try std.testing.expectEqual(8, r.range()[0]); // typed in the text
    // Open over the problems list: Escape there closes the popup only.
    r.key(.k, .{ .ctrl = true });
    r.key(.i, .{ .ctrl = true });
    try r.frame();
    try r.answer("textDocument/hover", "{\"contents\":\"abc\"}");
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .tooltip, "Documentation") orelse return error.TestExpectedPopup;
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .tooltip, "Documentation"));
    _ = problemsList(&r.ui) orelse return error.TestExpectedPanel;
}

test "lsp: the problems panel with none says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\n");
    defer r.deinit();
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expectEqualStrings("Problems: 0 errors, 0 warnings, 0 info", problemsList(&r.ui).?.label);
    _ = nodeOf(&r.ui, .label, "No problems in the open files.") orelse return error.TestExpectedEmptyState;
    // The panel itself is named, for screen readers moving by region.
    _ = nodeOf(&r.ui, .tab_panel, "Problems") orelse return error.TestUnnamedPanel;
}

test "lsp: F12 selects the definition the server names; with no server for the file, it says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 26, .head = 26 } });
    r.key(.f12, .{});
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .document, "text").?.state.busy); // waiting
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "a.zig", &root_buf)];
    try r.answer("textDocument/definition", try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a}));
    try std.testing.expectEqual([2]usize{ 6, 9 }, r.range());
    try std.testing.expect(!nodeOf(&r.ui, .document, "text").?.state.busy);
    // Nothing found: said.
    r.key(.f12, .{});
    try r.frame();
    try r.answer("textDocument/definition", "[]");
    try std.testing.expectEqualStrings("No definition found.", r.view.notice.text());
    // An answer that comes once the focus went elsewhere doesn't take it.
    try r.view.runLocal(.{ .select = .{ .tail = 26, .head = 26 } });
    r.key(.f12, .{});
    try r.frame();
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try r.answer("textDocument/definition", try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a}));
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    try std.testing.expectEqual([2]usize{ 26, 26 }, r.range());
    try std.testing.expectEqualStrings("The definition came after the focus moved on; press F12 again to go there.", r.view.notice.text());

    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    h.key(.f12, .{});
    try h.frame();
    try std.testing.expectEqualStrings("No language server is set for this file.", h.view.notice.text());
}

test "lsp: the problems panel lists every source's problems; Enter goes to one; Escape closes it, the keys back on the text" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1\nconst d = abc;\n");
    defer r.deinit();
    const uri = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":13}},\"end\":{{\"line\":0,\"character\":14}}}},\"severity\":1,\"message\":\"expected ';'\"}}]}}}}", .{uri}));
    try r.frame();
    try r.view.editor.decorations.set(&r.view.editor.buffer, "agent", &.{.{ .from = 20, .to = 21, .tone = .warning, .message = "unused" }});
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expectEqualStrings("Problems: 1 error, 1 warning, 0 info", problemsList(&r.ui).?.label);
    for (r.ui.semantics) |n| if (n.role == .group) try std.testing.expect(!std.mem.eql(u8, n.label, "problems"));
    _ = nodeOf(&r.ui, .label, "a.zig:1:14  Error  expected ';' (lsp:zig)") orelse return error.TestExpectedRow;
    _ = nodeOf(&r.ui, .label, "a.zig:2:7  Warning  unused (agent)") orelse return error.TestExpectedRow;
    r.key(.down, .{});
    r.key(.enter, .{});
    try r.frame();
    try std.testing.expectEqual([2]usize{ 20, 21 }, r.range());
    _ = problemsList(&r.ui) orelse return error.TestExpectedPanel; // stays open
    // Closed (Ctrl+J, #145) and opened again: the keys on the list,
    // Escape closes it.
    r.key(.j, .{ .ctrl = true });
    try r.frame();
    try std.testing.expectEqual(null, problemsList(&r.ui));
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    r.key(.escape, .{});
    try r.frame();
    try std.testing.expectEqual(null, problemsList(&r.ui));
    r.w.inject(.{ .text = .init("x") });
    try r.frame();
    try std.testing.expectEqual(21, r.range()[0]); // typed in the text
    // From the palette: the keys go to the list.
    r.key(.p, .{ .ctrl = true, .shift = true });
    r.w.inject(.{ .text = .init("toggle problems") });
    try r.frame();
    r.key(.enter, .{});
    try r.frame();
    try r.frame();
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    r.key(.escape, .{});
    try r.frame();
    // An agent's: shown, the keys left where they are.
    _ = try commands.run(&r.view, r.arena.allocator(), 7, "toggle_problems", null);
    try r.frame();
    try r.frame();
    try std.testing.expect(!problemsList(&r.ui).?.state.focused);
    r.w.inject(.{ .text = .init("y") });
    try r.frame();
    try std.testing.expectEqual(22, r.range()[0]);
}

test "lsp (#481 review): an agent's peek_definition at its own caret, its reply kept though the person's caret is elsewhere" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "a.zig", &root_buf)];
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a});
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    try r.view.editor.run(7, .{ .select = .{ .tail = 26, .head = 26 } });
    try r.frame();
    _ = try commands.run(&r.view, r.arena.allocator(), 7, "peek_definition", null);
    try r.frame();
    const asked = (try r.last("textDocument/definition")).object.get("params").?.object.get("position").?.object;
    try std.testing.expectEqual(1, asked.get("line").?.integer);
    try std.testing.expectEqual(11, asked.get("character").?.integer);
    try r.answer("textDocument/definition", def);
    try r.frame();
    _ = nodeOf(&r.ui, .region, "Peek: a.zig, line 1") orelse return error.TestNoPeek;
}

test "lsp (#402): Alt+F12 peeks at the definition below the caret's line, the caret left; Escape closes it; Enter opens it as F12; Ctrl+click goes there" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "a.zig", &root_buf)];
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a});
    try r.view.runLocal(.{ .select = .{ .tail = 26, .head = 26 } });
    r.key(.f12, .{ .alt = true });
    try r.frame();
    try r.answer("textDocument/definition", def);
    try r.frame();
    const panel = nodeOf(&r.ui, .region, "Peek: a.zig, line 1") orelse return error.TestNoPeek;
    try std.testing.expect(std.mem.indexOf(u8, panel.value, "const abc = 1;") != null);
    try std.testing.expect(panel.state.focused);
    try std.testing.expectEqual([2]usize{ 26, 26 }, r.range());
    r.key(.escape, .{});
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .region, "Peek: a.zig, line 1") == null);
    try std.testing.expect(nodeOf(&r.ui, .document, "text").?.state.focused);
    try std.testing.expectEqual([2]usize{ 26, 26 }, r.range());
    // Again, then Enter: the definition selected, as F12 does.
    r.key(.f12, .{ .alt = true });
    try r.frame();
    try r.answer("textDocument/definition", def);
    try r.frame();
    r.key(.enter, .{});
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .region, "Peek: a.zig, line 1") == null);
    try std.testing.expectEqual([2]usize{ 6, 9 }, r.range());
    // Ctrl+click on a name: its definition, as F12.
    const p = r.at(1, 11.5);
    r.w.inject(.{ .pointer_motion = p });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y, .mods = .{ .ctrl = true } } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y, .mods = .{ .ctrl = true } } });
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .document, "text").?.state.busy); // asked
    try std.testing.expect(r.range()[0] > 14);
    try r.answer("textDocument/definition", def);
    try std.testing.expectEqual([2]usize{ 6, 9 }, r.range());
}

test "lsp (#402): Ctrl held over a name asks its definition there, not at the caret, and shows its lines in a card; let go, the card goes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "a.zig", &root_buf)];
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}", .{a});
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    try r.frame();
    r.w.inject(.{ .pointer_motion = r.at(1, 11.5) });
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try r.frame();
    const asked = (try r.last("textDocument/definition")).object.get("params").?.object.get("position").?.object;
    try std.testing.expectEqual(1, asked.get("line").?.integer);
    try std.testing.expectEqual(10, asked.get("character").?.integer);
    try r.answer("textDocument/definition", def);
    try r.frame();
    try r.frame();
    const card = nodeOf(&r.ui, .tooltip, "Definition: a.zig, line 1") orelse return error.TestNoCard;
    try std.testing.expect(std.mem.indexOf(u8, card.value, "const abc = 1;") != null);
    // The caret didn't move, and nothing was said.
    try std.testing.expectEqual([2]usize{ 0, 0 }, r.range());
    // Ctrl let go: gone.
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .tooltip, "Definition: a.zig, line 1") == null);
}

test "lsp (#484 review): a Ctrl+hover card's definition in a file not open opens no tab, and the file goes with the card" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.zig", .data = "pub const abc = 2;\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const b = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "b.zig", &root_buf)];
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":10}},\"end\":{{\"line\":0,\"character\":13}}}}}}", .{b});
    const files_before = r.files.list.items.len;
    try r.frame();
    r.w.inject(.{ .pointer_motion = r.at(1, 11.5) });
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try r.frame();
    try r.answer("textDocument/definition", def);
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .tooltip, "Definition: b.zig, line 1") != null);
    try std.testing.expect(nodeOf(&r.ui, .tab, "b.zig") == null);
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(files_before, r.files.list.items.len);
    try std.testing.expect(nodeOf(&r.ui, .tab, "b.zig") == null);
}

test "lsp (#484 review): Ctrl+hover asks again when the text or the definition's file changes; an answer after the focus left says nothing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.zig", .data = "pub const abc = 2;\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const b = root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "b.zig", &root_buf)];
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":10}},\"end\":{{\"line\":0,\"character\":13}}}}}}", .{b});
    try r.frame();
    r.w.inject(.{ .pointer_motion = r.at(1, 11.5) });
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try r.frame();
    try std.testing.expectEqual(1, r.count("textDocument/definition"));
    try r.answer("textDocument/definition", def);
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .tooltip, "Definition: b.zig, line 1") != null);
    // b.zig edited: a line before the definition; asked again.
    const o = r.files.find(b).?;
    try o.doc.editor.run(7, .{ .insert = .{ .text = "\n" } });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(2, r.count("textDocument/definition"));
    try r.answer("textDocument/definition", def);
    try r.frame();
    // The text edited at its end (the word's place the same): asked again.
    const end = r.view.editor.buffer.text.len();
    try r.view.editor.run(7, .{ .select = .{ .tail = end, .head = end } });
    try r.view.editor.run(7, .{ .insert = .{ .text = "x" } });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(3, r.count("textDocument/definition"));
    // Its answer comes with the focus elsewhere: nothing said.
    r.key(.m, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.frame();
    try std.testing.expect(problemsList(&r.ui).?.state.focused);
    try r.answer("textDocument/definition", def);
    try r.frame();
    try r.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.view.notice.text(), "F12") == null);
}

/// Ctrl held over `abc` on line 1, its definition answered in b.zig
/// (not open), the card shown.
fn previewB(r: *LspRig) ![]const u8 {
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.zig", .data = "pub const abc = 2;\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const b = try r.arena.allocator().dupe(u8, root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, "b.zig", &root_buf)]);
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":10}},\"end\":{{\"line\":0,\"character\":13}}}}}}", .{b});
    try r.frame();
    r.w.inject(.{ .pointer_motion = r.at(1, 11.5) });
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try r.frame();
    try r.answer("textDocument/definition", def);
    try r.frame();
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .tooltip, "Definition: b.zig, line 1") != null);
    return b;
}

test "lsp (#484 review): a Ctrl+hover card's file goes when Ctrl is let go with the pointer off the text; one edited meanwhile becomes a tab" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    const before = r.files.list.items.len;
    const b = try previewB(&r);
    r.w.inject(.{ .pointer_motion = .{ .x = 1, .y = 1 } });
    try r.frame();
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(before, r.files.list.items.len);
    // Again, the file edited while the card shows: kept, as a tab.
    _ = try previewB(&r);
    try r.files.find(b).?.doc.editor.run(7, .{ .insert = .{ .text = "// x\n" } });
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    try r.frame();
    try r.frame();
    try std.testing.expect(r.files.find(b) != null);
    try std.testing.expect(nodeOf(&r.ui, .tab, "b.zig") != null);
}

test "lsp (#484 review): a Ctrl+hover card's file that Peek then shows stays when Ctrl is let go" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const abc = 1;\nconst d = abc;\n");
    defer r.deinit();
    const b = try previewB(&r);
    const def = try std.fmt.allocPrint(r.arena.allocator(), "{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":10}},\"end\":{{\"line\":0,\"character\":13}}}}}}", .{b});
    try r.view.editor.run(7, .{ .select = .{ .tail = 26, .head = 26 } });
    _ = try commands.run(&r.view, r.arena.allocator(), 7, "peek_definition", null);
    try r.frame();
    try r.answer("textDocument/definition", def);
    try r.frame();
    _ = nodeOf(&r.ui, .region, "Peek: b.zig, line 1") orelse return error.TestNoPeek;
    r.w.inject(.{ .pointer_motion = .{ .x = 1, .y = 1 } });
    try r.frame();
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    try r.frame();
    try r.frame();
    try std.testing.expect(r.files.find(b) != null);
    _ = nodeOf(&r.ui, .region, "Peek: b.zig, line 1") orelse return error.TestNoPeek;
}

test "lsp (#484 review): the window losing the keys forgets Ctrl held" {
    var r: LspRig = undefined;
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    try r.init("x\n");
    defer r.deinit();
    r.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try r.frame();
    try std.testing.expect(r.view.ctrl_down);
    r.w.inject(.keyboard_leave);
    try r.frame();
    try std.testing.expect(!r.view.ctrl_down);
}
