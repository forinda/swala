// SPDX-License-Identifier: MIT

//! Code lenses in the view (#570): the rows above their lines, laid out
//! by `View.Geometry`, drawn as buttons, and the keyboard's menu. The
//! lenses are set on the editor directly; the language server's side is
//! tested in `lsp/Servers.zig`.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const View = @import("../../view.zig").View;

test "geometry (#570): a lens row above its line moves it and those below down a line; lineAt maps every row back, a lens row to its line; with a change block's gap too" {
    const lens_lines = [_]u32{ 0, 3, 4 };
    for ([_]?usize{ null, 2 }) |gap| {
        const g: View.Geometry = .{ .line_h = 10, .lens_lines = &lens_lines, .gap_after = gap, .gap_h = if (gap != null) 25 else 0 };
        try std.testing.expectEqual(@as(f64, 10), g.below(0)); // under its own row
        try std.testing.expectEqual(@as(f64, 30) + (if (gap != null) @as(f64, 0) else 0), g.below(2));
        const extra: f64 = if (gap != null) 25 else 0;
        try std.testing.expectEqual(50 + extra, g.below(3)); // line 3: 3 lines and 2 rows over it
        try std.testing.expectEqual(70 + extra, g.below(4));
        try std.testing.expectEqual(80 + extra, g.below(5));
        for (0..8) |line| {
            const top = g.below(line);
            try std.testing.expectEqual(line, g.lineAt(top, 8));
            try std.testing.expectEqual(line, g.lineAt(top + 9.5, 8));
        }
        try std.testing.expectEqual(3, g.lineAt(g.below(3) - 5, 8)); // in line 3's lens row
        try std.testing.expectEqual(0, g.lineAt(2, 8)); // line 0's lens row
        try std.testing.expectEqual(7, g.lineAt(1e9, 8));
    }
}

const LspRig = harness.LspRig;
const nodeOf = harness.nodeOf;
const commands = @import("../../commands.zig");

const caps = "{\"capabilities\":{\"textDocumentSync\":2,\"codeLensProvider\":{\"resolveProvider\":true},\"referencesProvider\":true}}";

const lenses =
    \\[{"range":{"start":{"line":1,"character":0}},"command":{"title":"Run test","command":"zls.run","arguments":[1]}},
    \\ {"range":{"start":{"line":1,"character":0}},"command":{"title":"Debug","command":"zls.debug"}},
    \\ {"range":{"start":{"line":2,"character":0}},"data":2}]
;

test "code lens (#570): the server's lenses a row above their line, the line moved down; buttons named, a press runs the command; unresolved ones in view resolved" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const a = 1;\ntest \"t\" {}\nfn b() void {}\n", caps);
    defer r.deinit();
    const line1_before = r.at(1, 0).y;
    try r.answer("textDocument/codeLens", lenses);
    try r.frame();
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, r.view.geometry.lens_lines);
    try std.testing.expect(r.at(1, 0).y > line1_before); // moved down a row
    _ = nodeOf(&r.ui, .group, "Code lenses, line 2") orelse return error.TestExpectedGroup;
    _ = nodeOf(&r.ui, .button, "Run test") orelse return error.TestExpectedButton;
    _ = nodeOf(&r.ui, .button, "Debug") orelse return error.TestExpectedButton;
    try std.testing.expectEqual(1, r.count("codeLens/resolve"));
    // A press on Run test: the command to the server.
    try r.clickNode(.button, "Run test");
    try r.frame();
    try r.frame();
    const run = (try r.last("workspace/executeCommand")).object.get("params").?.object;
    try std.testing.expectEqualStrings("zls.run", run.get("command").?.string);
    // Typing in a line keeps the rows; a line break above moves them.
    try r.view.runLocal(.{ .select = .{ .tail = 3, .head = 3 } });
    try r.view.runLocal(.{ .insert = .{ .text = "x" } });
    try r.frame();
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, r.view.geometry.lens_lines);
    try r.view.runLocal(.{ .insert = .{ .text = "\n" } });
    try r.frame();
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, r.view.geometry.lens_lines);
}

test "code lens (#570): Show Code Lens Actions lists the caret line's lenses in a menu, Enter runs one; none on the line says so; agents list and run them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.initWith("const a = 1;\ntest \"t\" {}\nfn b() void {}\n", caps);
    defer r.deinit();
    try r.answer("textDocument/codeLens", lenses);
    try r.frame();
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    try harness.runJsonForTest(&r.view, "{\"show_code_lens_actions\":{}}");
    try r.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.view.notice.text(), "No code lenses on this line") != null);
    try r.view.runLocal(.{ .select = .{ .tail = 13, .head = 13 } }); // line 2
    try harness.runJsonForTest(&r.view, "{\"show_code_lens_actions\":{}}");
    try r.frame();
    _ = nodeOf(&r.ui, .menu, "Code lenses on line 2") orelse return error.TestExpectedMenu;
    r.key(.down, .{});
    r.key(.enter, .{});
    try r.frame();
    try r.frame();
    try std.testing.expectEqualStrings("zls.debug", (try r.last("workspace/executeCommand")).object.get("params").?.object.get("command").?.string);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = (try commands.run(&r.view, a, 7, "code_lenses", null)).?;
    try std.testing.expect(std.mem.indexOf(u8, listed, "{\"line\":2,\"index\":0,\"title\":\"Run test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"resolved\":false") != null);
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"line\":2,\"index\":0}", .{});
    // An agent's runs code (gopls's tests): a trusted folder's only.
    try std.testing.expectError(error.NotAllowed, commands.run(&r.view, a, 7, "run_code_lens", args));
    _ = try commands.run(&r.view, a, 0, "run_code_lens", args);
    try r.frame();
    try std.testing.expectEqual(2, r.count("workspace/executeCommand"));
    const past = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"line\":2,\"index\":5}", .{});
    try std.testing.expect(std.mem.indexOf(u8, (try commands.run(&r.view, a, 0, "run_code_lens", past)).?, "No such code lens") != null);
}

test "code lens (#570): code_lens off drops the rows and asks nothing; lenses come in above the top line, the top line stays put" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (0..200) |k| try text.print(std.testing.allocator, "const a{d} = 1;\n", .{k});
    var r: LspRig = undefined;
    try r.initWith(text.items, caps);
    defer r.deinit();
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(std.testing.allocator);
    try reply.append(std.testing.allocator, '[');
    for (0..50) |k| try reply.print(std.testing.allocator, "{s}{{\"range\":{{\"start\":{{\"line\":{d}}}}},\"command\":{{\"title\":\"x\",\"command\":\"c\"}}}}", .{ if (k == 0) "" else ",", k * 4 });
    try reply.append(std.testing.allocator, ']');
    r.key(.end, .{ .ctrl = true }); // scrolled to the end
    try r.frame();
    const shown_top = r.view.top_line;
    try std.testing.expect(shown_top > 0);
    try r.answer("textDocument/codeLens", reply.items);
    try r.frame();
    try std.testing.expectEqual(shown_top, r.view.top_line); // kept in place
    r.view.options.code_lens = false;
    try r.frame();
    try std.testing.expect(!r.view.editor.lenses.any());
    try std.testing.expectEqual(0, r.view.geometry.lens_lines.len);
    const asked = r.count("textDocument/codeLens");
    try r.view.runLocal(.{ .insert = .{ .text = "x" } });
    try r.frame();
    try std.testing.expectEqual(asked, r.count("textDocument/codeLens"));
}

test "code lens (#570 review): the rows are each editor's own; showing another editor points the geometry at its rows, not the last one's, which may be freed with it" {
    var h: Harness = undefined;
    try h.init("a\nb\nc\n");
    defer h.deinit();
    try h.editor.lenses.set(&h.editor.buffer, "t", &.{.{ .line_start = 2, .title = "Run" }});
    try h.frame();
    try std.testing.expectEqualSlices(u32, &.{1}, h.view.geometry.lens_lines);
    try std.testing.expectEqual(h.editor.lenses.rows.items.ptr, h.view.geometry.lens_lines.ptr);
    var other = try @import("../../Editor.zig").init(std.testing.allocator, "x\ny\n");
    try other.lenses.set(&other.buffer, "t", &.{.{ .line_start = 0, .title = "Debug" }});
    try h.view.show(&other, null, null);
    try std.testing.expectEqual(other.lenses.rows.items.ptr, h.view.geometry.lens_lines.ptr);
    try h.frame();
    try std.testing.expectEqualSlices(u32, &.{0}, h.view.geometry.lens_lines);
    try h.view.show(&h.editor, null, null);
    other.deinit();
    try std.testing.expectEqualSlices(u32, &.{1}, h.view.geometry.lens_lines);
}

test "code lens (#570 review): an agent can't open the lens menu (it takes the keys)" {
    var h: Harness = undefined;
    try h.init("a\n");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "show_code_lens_actions", null));
}
