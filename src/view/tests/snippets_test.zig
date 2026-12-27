// SPDX-License-Identifier: MIT

//! Snippets in the window (#558): Tab and Shift+Tab through a snippet's
//! tab stops and Tab's own indent without one, Escape ending it, a
//! snippet as a completion row, `insert_snippet` and `snippets` for
//! agents, `$CLIPBOARD` waiting for the clipboard.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const snippets = @import("../../snippets.zig");
const snippet_session = @import("../../snippet_session.zig");
const commands = @import("../../commands.zig");

const global =
    \\{ "For": { "prefix": "forx", "body": "for (${1:i}) {$0}", "description": "A loop" },
    \\  "Clip": { "prefix": "clip", "body": "[${CLIPBOARD:none}]$0" },
    \\  "Py": { "prefix": "pyx", "body": "x", "scope": "python" } }
;

fn setOf(text: []const u8) !snippets.Set {
    var s: snippets.Set = .{ .arena = .init(std.testing.allocator) };
    errdefer s.deinit();
    try s.readText("global.json", text, .{ .source = .user });
    return s;
}

/// The text gets the keys (Tab is its own, not zui's focus move).
fn focusText(h: *Harness) !void {
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = h.at(0, 0).x, .y = h.at(0, 0).y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = h.at(0, 0).x, .y = h.at(0, 0).y } });
    try h.frame();
}

fn expectText(h: *Harness, want: []const u8) !void {
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "snippets (#558): insert_snippet by name; Tab and Shift+Tab its stops, Escape ends it; Tab indents again after" {
    var h: Harness = undefined;
    try h.init("\n");
    defer h.deinit();
    var set = try setOf(global);
    defer set.deinit();
    h.view.snippet_set = &set;
    try focusText(&h);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"For\"}", .{});
    try std.testing.expectEqual(null, try commands.run(&h.view, a, 0, "insert_snippet", name));
    try h.frame();
    try expectText(&h, "for (i) {}\n");
    try std.testing.expectEqual(.{ 5, 6 }, h.range(0));
    // Said to screen readers: where in it the caret is.
    const doc = nodeOf(&h.ui, .document, "text") orelse return error.TestExpectedNode;
    try std.testing.expectEqualStrings("Snippet, tab stop 1 of 2", doc.description);
    h.key(.tab, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 9, 9 }, h.range(0)); // $0: done
    try std.testing.expect(snippet_session.of(h.view.editor, 0) == null);
    // Again, Shift+Tab back from nowhere stays; Escape ends it.
    _ = try commands.run(&h.view, a, 0, "insert_snippet", name);
    try h.frame();
    h.key(.tab, .{ .shift = true });
    try h.frame();
    try std.testing.expectEqual(.{ 14, 15 }, h.range(0));
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(snippet_session.of(h.view.editor, 0) == null);
    // No snippet: Tab is the text's own.
    h.key(.end, .{});
    h.key(.tab, .{});
    try h.frame();
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOfScalar(u8, got, '\t') != null or std.mem.indexOf(u8, got, "    ") != null);
}

test "snippets (#558): agents list them and name one; a name not offered refused in words; one scoped to another language not offered" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var set = try setOf(global);
    defer set.deinit();
    h.view.snippet_set = &set;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = (try commands.run(&h.view, a, 7, "snippets", null)).?;
    try std.testing.expect(std.mem.indexOf(u8, list, "\"name\":\"For\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"Py\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"source\":\"user\"") != null);
    const py = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"Py\"}", .{});
    const refused = (try commands.run(&h.view, a, 7, "insert_snippet", py)).?;
    try std.testing.expect(std.mem.indexOf(u8, refused, "refused") != null);
    // None named: an agent is told to name one (the palette is the person's).
    const none = (try commands.run(&h.view, a, 7, "insert_snippet", null)).?;
    try std.testing.expect(std.mem.indexOf(u8, none, "refused") != null);
    const name = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"For\"}", .{});
    try std.testing.expectEqual(null, try commands.run(&h.view, a, 7, "insert_snippet", name));
    try expectText(&h, "for (i) {}");
    try std.testing.expect(snippet_session.of(h.view.editor, 7) != null);
}

test "snippets (#558): a snippet's prefix is a completion row; accepted, the word typed is replaced and its stops filled in, one undo" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: harness.LspRig = undefined;
    try r.init("\n");
    defer r.deinit();
    r.view.servers = null;
    var set = try setOf(global);
    defer set.deinit();
    r.view.snippet_set = &set;
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = r.at(0, 0).x, .y = r.at(0, 0).y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = r.at(0, 0).x, .y = r.at(0, 0).y } });
    try r.frame();
    r.w.inject(.{ .text = .init("f") });
    try r.frame();
    r.w.inject(.{ .text = .init("o") });
    try r.frame();
    try r.frame();
    _ = nodeOf(&r.ui, .list_item, "forx") orelse return error.TestExpectedItem;
    try std.testing.expectEqual(null, nodeOf(&r.ui, .list_item, "pyx"));
    r.key(.enter, .{});
    try r.frame();
    const got = try r.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("for (i) {}\n", got);
    try std.testing.expectEqual([2]usize{ 5, 6 }, r.range());
    r.key(.z, .{ .ctrl = true });
    try r.frame();
    const undone = try r.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(undone);
    try std.testing.expectEqualStrings("fo\n", undone);
}

test "snippets (#558): $CLIPBOARD waits for the clipboard's text, read in the background" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var set = try setOf(global);
    defer set.deinit();
    h.view.snippet_set = &set;
    _ = try h.w.setClipboard("XY");
    h.w.holdPaste();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"Clip\"}", .{});
    _ = try commands.run(&h.view, a, 0, "insert_snippet", name);
    try h.frame();
    try expectText(&h, ""); // nothing yet
    h.w.releasePaste();
    try h.frame();
    try expectText(&h, "[XY]");
}
