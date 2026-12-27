// SPDX-License-Identifier: MIT

//! Completion at the caret (#226): the server's items or the open files'
//! words in a popup, refiltered as you type, accepted with Enter.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const nodeOf = harness.nodeOf;
const Theme = @import("../../theme.zig").Theme;

const items =
    \\[{"label":"debug","kind":3,"detail":"fn (fmt) void","sortText":"1","insertTextFormat":2,
    \\  "textEdit":{"range":{"start":{"line":0,"character":4},"end":{"line":0,"character":4}},"newText":"debug($1)$0"},
    \\  "additionalTextEdits":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"x"}],
    \\  "documentation":"Prints to stderr."},
    \\ {"label":"mem","kind":9,"sortText":"2"}]
;

fn text(r: *LspRig) ![]u8 {
    return r.view.editor.buffer.text.dupe(std.testing.allocator, 0, r.view.editor.buffer.len());
}

test "completion (#226): a trigger character asks the server; its items listed, refiltered as typed; Enter puts in the edit and its import, one undo; a snippet item's tab stops (#558)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("std");
    defer r.deinit();
    // The text has the keys (Tab is its own, not zui's focus move).
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = r.at(0, 1).x, .y = r.at(0, 1).y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = r.at(0, 1).x, .y = r.at(0, 1).y } });
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 3, .head = 3 } });
    r.w.inject(.{ .text = .init(".") });
    try r.frame();
    const asked = (try r.last("textDocument/completion")).object.get("params").?.object;
    try std.testing.expectEqualStrings(".", asked.get("context").?.object.get("triggerCharacter").?.string);
    try r.answer("textDocument/completion", items);
    _ = nodeOf(&r.ui, .list_item, "debug") orelse return error.TestExpectedItem;
    _ = nodeOf(&r.ui, .list_item, "mem") orelse return error.TestExpectedItem;
    // The text keeps the keys: typing refilters.
    r.w.inject(.{ .text = .init("e") });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .list_item, "debug") orelse return error.TestExpectedItem;
    _ = nodeOf(&r.ui, .list_item, "mem") orelse return error.TestExpectedItem;
    r.w.inject(.{ .text = .init("b") });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "mem"));
    // Agents read the rows and accept one.
    {
        const commands = @import("../../commands.zig");
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const rows = (try commands.run(&r.view, arena.allocator(), 7, "complete", null)).?;
        try std.testing.expectEqualStrings("{\"open\":true,\"items\":[{\"label\":\"debug\",\"kind\":3,\"detail\":\"fn (fmt) void\"}]}", rows);
        const args = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"index\":3}", .{});
        try std.testing.expectError(error.BadArguments, commands.run(&r.view, arena.allocator(), 7, "accept_completion", args));
    }
    r.key(.enter, .{});
    try r.frame();
    const got = try text(&r);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("xstd.debug()", got);
    // #558: its tab stops to fill in, `$1` inside the parentheses; Tab
    // goes on to `$0`, the end.
    try std.testing.expectEqual([2]usize{ 11, 11 }, r.range());
    r.key(.tab, .{});
    try r.frame();
    try std.testing.expectEqual([2]usize{ 12, 12 }, r.range());
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "debug"));
    // One undo step takes the edit and the import back.
    r.key(.z, .{ .ctrl = true });
    try r.frame();
    const undone = try text(&r);
    defer std.testing.allocator.free(undone);
    try std.testing.expectEqualStrings("std.eb", undone);
}

test "completion (#226): Escape closes it and the text keeps Enter; the caret leaving the word closes it; Ctrl+Space opens it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("std");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 3, .head = 3 } });
    r.w.inject(.{ .text = .init(".") });
    try r.frame();
    try r.answer("textDocument/completion", items);
    r.key(.escape, .{});
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "debug"));
    r.key(.enter, .{});
    try r.frame();
    const nl = try text(&r);
    defer std.testing.allocator.free(nl);
    try std.testing.expectEqualStrings("std.\n", nl);
    // Ctrl+Space asks with no trigger character.
    r.key(.backspace, .{});
    r.key(.space, .{ .ctrl = true });
    try r.frame();
    const asked = (try r.last("textDocument/completion")).object.get("params").?.object;
    try std.testing.expectEqual(1, asked.get("context").?.object.get("triggerKind").?.integer);
    try r.answer("textDocument/completion", items);
    _ = nodeOf(&r.ui, .list_item, "debug") orelse return error.TestExpectedItem;
    // Left past where it opened: closed.
    r.key(.left, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "debug"));
}

test "completion (#226): no server: the open file's words, once two letters are typed; off by setting" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("alphabet alpine 42abc\n");
    defer r.deinit();
    r.view.servers = null;
    // The text has the keys (Tab is its own, not zui's focus move).
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = r.at(0, 1).x, .y = r.at(0, 1).y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = r.at(0, 1).x, .y = r.at(0, 1).y } });
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 22, .head = 22 } });
    r.w.inject(.{ .text = .init("a") });
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "alphabet"));
    r.w.inject(.{ .text = .init("l") });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .list_item, "alphabet") orelse return error.TestExpectedItem;
    _ = nodeOf(&r.ui, .list_item, "alpine") orelse return error.TestExpectedItem;
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "al")); // not the word typed
    r.w.inject(.{ .text = .init("pi") });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "alphabet"));
    r.key(.tab, .{});
    try r.frame();
    const got = try text(&r);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("alphabet alpine 42abc\nalpine", got);
    // A word typed out whole isn't offered for itself.
    r.w.inject(.{ .text = .init(" alpin") });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .list_item, "alpine") orelse return error.TestExpectedItem;
    r.w.inject(.{ .text = .init("e") });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "alpine"));
    // Off: nothing opens.
    r.view.options.completion = false;
    r.w.inject(.{ .text = .init(" al") });
    try r.frame();
    try r.frame();
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "alphabet"));
    // Ctrl+Space still asks.
    r.key(.space, .{ .ctrl = true });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .list_item, "alphabet") orelse return error.TestExpectedItem;
}

test "completion (#226): a word the server had nothing for isn't asked about again at each key" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("std");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 3, .head = 3 } });
    r.w.inject(.{ .text = .init(" zq") });
    try r.frame();
    try std.testing.expectEqual(1, r.count("textDocument/completion"));
    try r.answer("textDocument/completion", "[]");
    try r.frame();
    try std.testing.expect(!r.view.completion.open);
    for (0..3) |_| {
        r.w.inject(.{ .text = .init("z") });
        try r.frame();
    }
    try std.testing.expectEqual(1, r.count("textDocument/completion"));
    // A new word asks again.
    r.w.inject(.{ .text = .init(" ab") });
    try r.frame();
    try std.testing.expectEqual(2, r.count("textDocument/completion"));
}

test "completion (#226): accepted after another file is shown: nothing changes in either" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("std");
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 3, .head = 3 } });
    r.w.inject(.{ .text = .init(".") });
    try r.frame();
    try r.answer("textDocument/completion", items);
    _ = nodeOf(&r.ui, .list_item, "debug") orelse return error.TestExpectedItem;
    // Another file shown, the popup's rows still in hand (an agent).
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.zig", .data = "other" });
    const other = try r.files.open("b.zig");
    try r.view.show(&other.doc.editor, &other.doc, null);
    try @import("../completion.zig").accept(&r.view, 0);
    const b = try text(&r);
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("other", b);
    try std.testing.expect(!r.view.completion.open);
}

fn golden(theme: *const Theme, path: []const u8) !void {
    var r: LspRig = undefined;
    try r.init("const std = @import(\"std\");\nstd");
    defer r.deinit();
    r.ui.theme = theme.ui;
    r.ui.follow_system = false;
    try r.w.resize(520, 300, 1);
    try r.view.runLocal(.{ .select = .{ .tail = 31, .head = 31 } });
    r.w.inject(.{ .text = .init(".") });
    try r.frame();
    try r.answer("textDocument/completion", items);
    try r.frame();
    try r.frame();
    try zui.testing.golden.expectMatchesFile(r.w.bitmap(), path);
}

test "completion (#226): the popup and the chosen item's documentation, dark and light (goldens)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    try golden(&Theme.vscode_dark, "src/testdata/golden/completion_dark.png");
    try golden(&Theme.vscode_light, "src/testdata/golden/completion_light.png");
}

test "completion (#568 review): Home then Tab in one frame accepts nothing (the caret left the word first)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("alphabet\n");
    defer r.deinit();
    r.view.servers = null;
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = r.at(0, 1).x, .y = r.at(0, 1).y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = r.at(0, 1).x, .y = r.at(0, 1).y } });
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 9, .head = 9 } });
    r.w.inject(.{ .text = .init("al") });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .list_item, "alphabet") orelse return error.TestExpectedItem;
    r.key(.home, .{});
    r.key(.tab, .{});
    try r.frame();
    const got = try text(&r);
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "alphabet\nal") != null or std.mem.indexOf(u8, got, "alphabet\n\tal") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "alphabetphabet") == null);
}
