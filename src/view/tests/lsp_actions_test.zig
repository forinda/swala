// SPDX-License-Identifier: MIT

//! Find references, rename and code actions in the view (#261): the
//! keys, the References list, the rename prompt, the code actions' menu
//! and the gutter's light bulb.
//! The requests: https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const nodeOf = harness.nodeOf;
const testing = std.testing;

const caps = "{\"capabilities\":{\"textDocumentSync\":2,\"referencesProvider\":true,\"renameProvider\":{\"prepareProvider\":true},\"codeActionProvider\":true}}";

fn uri(r: *LspRig, name: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return std.fmt.allocPrint(r.arena.allocator(), "file://{s}", .{buf[0..try r.tmp.dir.realPathFile(testing.io, name, &buf)]});
}

fn labelEnding(r: *LspRig, end: []const u8) bool {
    for (r.ui.semantics) |n| if (n.role == .label and std.mem.endsWith(u8, n.label, end)) return true;
    return false;
}

fn text(r: *LspRig) ![]const u8 {
    const b = &r.view.editor.buffer;
    return b.text.dupe(r.arena.allocator(), 0, b.len());
}

test "#261: Shift+F12 lists the references in the bottom panel by file and line; Enter opens one" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const foo = 1;\nconst x = foo;\n", caps);
    defer r.deinit();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "_ = foo;\n" });
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.f12, .{ .shift = true });
    try r.frame();
    _ = try r.last("textDocument/references");
    const a = try uri(&r, "a.zig");
    const b = try uri(&r, "b.zig");
    try r.answer("textDocument/references", try std.fmt.allocPrint(r.arena.allocator(), "[" ++
        "{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":1,\"character\":10}},\"end\":{{\"line\":1,\"character\":13}}}}}}," ++
        "{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":4}},\"end\":{{\"line\":0,\"character\":7}}}}}}]", .{ a, b }));
    try testing.expect(r.view.problems.open);
    try testing.expectEqual(.references, r.view.problems.tab);
    _ = nodeOf(&r.ui, .tab_panel, "References") orelse return error.TestNoPanel;
    // Paths under the folder open, relative; here none is: whole.
    try testing.expect(labelEnding(&r, "/a.zig:2:11  const x = foo;"));
    try testing.expect(labelEnding(&r, "/b.zig:1:5"));
    // The list has the keys: Down, Enter opens b.zig at "foo".
    r.key(.down, .{});
    r.key(.enter, .{});
    try r.frame();
    try testing.expectStringEndsWith(r.view.document.?.path, "b.zig");
    try testing.expectEqual([2]usize{ 4, 7 }, r.range());
    // Ctrl+Shift+M: the problems, in the same panel.
    try r.view.toggleProblems();
    try testing.expect(r.view.problems.open);
    try testing.expectEqual(.problems, r.view.problems.tab);
}

test "#261: F2 asks to rename, a prompt at the name with it selected; Enter renames; the server's refusal said" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const foo = 1;\nconst x = foo;\n", caps);
    defer r.deinit();
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.f2, .{});
    try r.frame();
    try r.answer("textDocument/prepareRename", "{\"range\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":9}},\"placeholder\":\"foo\"}");
    try testing.expect(r.view.rename_open);
    _ = nodeOf(&r.ui, .dialog, "Rename Symbol") orelse return error.TestNoPrompt;
    try testing.expectEqualStrings("foo", r.view.rename_text.items);
    // Typed over (the name selected), Enter.
    r.w.inject(.{ .text = .init("bar") });
    r.key(.enter, .{});
    try r.frame();
    try testing.expect(!r.view.rename_open);
    const sent = (try r.last("textDocument/rename")).object.get("params").?.object;
    try testing.expectEqualStrings("bar", sent.get("newName").?.string);
    const a = try uri(&r, "a.zig");
    try r.answer("textDocument/rename", try std.fmt.allocPrint(r.arena.allocator(), "{{\"changes\":{{\"{s}\":[" ++
        "{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\"bar\"}}," ++
        "{{\"range\":{{\"start\":{{\"line\":1,\"character\":10}},\"end\":{{\"line\":1,\"character\":13}}}},\"newText\":\"bar\"}}]}}}}", .{a}));
    try testing.expectEqualStrings("const bar = 1;\nconst x = bar;\n", try text(&r));
    // A second: refused by the server, its words said.
    r.key(.f2, .{});
    try r.frame();
    const id = (try r.last("textDocument/prepareRename")).object.get("id").?.integer;
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32803,\"message\":\"not a symbol\"}}}}", .{id}));
    try r.frame();
    try r.frame();
    try testing.expect(!r.view.rename_open);
    _ = nodeOf(&r.ui, .status, "Can't rename this: not a symbol") orelse return error.TestNoNotice;
}

test "#261: Ctrl+. shows the code actions in a menu at the caret; one chosen is applied; the light bulb on the caret's line opens them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const foo = 1;\n", caps);
    defer r.deinit();
    const a = try uri(&r, "a.zig");
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"message\":\"unused\",\"severity\":2}}]}}}}", .{a}));
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    try r.frame();
    // The caret's line has a warning and the server offers actions.
    _ = nodeOf(&r.ui, .button, "Code actions for line 1: unused") orelse return error.TestNoBulb;
    r.key(.period, .{ .ctrl = true });
    try r.frame();
    const actions = try std.fmt.allocPrint(r.arena.allocator(), "[{{\"title\":\"Rename to _\",\"edit\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\"_\"}}]}}}}}},{{\"title\":\"Not now\",\"disabled\":{{\"reason\":\"no\"}}}}]", .{a});
    try r.answer("textDocument/codeAction", actions);
    try testing.expect(r.view.actions_open);
    _ = nodeOf(&r.ui, .menuitem, "Rename to _") orelse return error.TestNoMenu;
    try testing.expect((nodeOf(&r.ui, .menuitem, "Not now") orelse return error.TestNoMenu).state.disabled);
    r.key(.enter, .{});
    try r.frame();
    try testing.expect(!r.view.actions_open);
    try testing.expectEqualStrings("const _ = 1;\n", try text(&r));
    // The light bulb, clicked: asked again, over its warning.
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":7}}}},\"message\":\"odd\",\"severity\":2}}]}}}}", .{a}));
    try r.frame();
    try r.frame();
    const bulb = nodeOf(&r.ui, .button, "Code actions for line 1: odd") orelse return error.TestNoBulb;
    const x = bulb.bounds.x + bulb.bounds.w / 2;
    const y = bulb.bounds.y + bulb.bounds.h / 2;
    r.w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
    try r.frame();
    try testing.expectEqual(2, r.count("textDocument/codeAction"));
    const range = (try r.last("textDocument/codeAction")).object.get("params").?.object.get("range").?.object;
    try testing.expectEqual(6, range.get("start").?.object.get("character").?.integer);
    try testing.expectEqual(7, range.get("end").?.object.get("character").?.integer);
}

test "#261: Go's Find References, Rename Symbol and Code Actions are disabled when the server lacks them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const foo = 1;\n"); // definition, hover, completion only
    defer r.deinit();
    const caps_of = r.servers.capsOf(r.view.document.?).?;
    try testing.expect(!caps_of.references and !caps_of.rename and !caps_of.code_action);
    // Go's items, disabled.
    try r.clickNode(.menuitem, "Go");
    try r.frame();
    for ([_][]const u8{ "Find References", "Rename Symbol", "Code Actions" }) |name| {
        const item = harness.nodeWith(&r.ui, .menuitem, name) orelse return error.TestNoItem;
        try testing.expect(item.state.disabled);
    }
    r.key(.escape, .{});
    try r.frame();
    // The key, refused in words.
    r.key(.f12, .{ .shift = true });
    try r.frame();
    try testing.expectEqual(0, r.count("textDocument/references"));
    _ = nodeOf(&r.ui, .status, "This file's language server doesn't find references.") orelse return error.TestNoNotice;
}

test "#261 (#298 review): with another file in a second group, the code actions menu still opens in the group that asked" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const foo = 1;\n", caps);
    defer r.deinit();
    // Split, and another file in the new group; back to the first.
    r.key(.backslash, .{ .ctrl = true });
    try r.frame();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "const b = 2;\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const b_path = try std.fmt.bufPrint(&buf, "{s}/b.zig", .{r.servers.root});
    _ = try r.view.openFile(b_path);
    try r.frame();
    r.key(.@"1", .{ .ctrl = true });
    try r.frame();
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.period, .{ .ctrl = true });
    try r.frame();
    try r.answer("textDocument/codeAction", "[{\"title\":\"Do it\",\"command\":{\"title\":\"x\",\"command\":\"x\"}}]");
    try r.frame();
    try testing.expect(r.view.actions_open);
    _ = nodeOf(&r.ui, .menuitem, "Do it") orelse return error.TestNoMenu;
}

test "#261 (#298 review): References to Problems by the panel's switch: the problems' list has the focus" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const foo = 1;\n", caps);
    defer r.deinit();
    try r.w.resize(800, 600, 1);
    try r.view.runLocal(.{ .select = .{ .tail = 7, .head = 7 } });
    r.key(.f12, .{ .shift = true });
    try r.frame();
    const a = try uri(&r, "a.zig");
    try r.answer("textDocument/references", try std.fmt.allocPrint(r.arena.allocator(), "[{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}]", .{a}));
    try r.frame();
    try testing.expectEqual(.references, r.view.problems.tab);
    try r.clickNode(.tab, "Problems");
    try r.frame();
    try r.frame();
    try testing.expectEqual(.problems, r.view.problems.tab);
    const list = harness.nodeWith(&r.ui, .list, "Problems:") orelse return error.TestNoList;
    try testing.expect(list.state.focused);
}
