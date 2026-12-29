// SPDX-License-Identifier: MIT

//! Moving views (#497): `move_view` puts a view in the primary side bar,
//! the secondary one or the panel (the terminal and composer only); a
//! view keeps what it holds; each side bar's toggle brings back the view
//! it hid; a view that shows itself wins its side bar.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const places = @import("../places.zig");
const testing = std.testing;

fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try h.init("");
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(1100, 500, 1);
    h.view.terminals.gpa = testing.allocator;
    h.view.terminals.io = testing.io;
    h.view.activity_bar_shown = true;
    try frames(h, 1);
}

fn frames(h: *Harness, n: usize) !void {
    for (0..n) |_| try h.frame();
}

/// `name` run with `args` as `author`; its JSON answer (null: none).
fn run(h: *Harness, a: std.mem.Allocator, author: u32, name: []const u8, args: ?[]const u8) !?[]const u8 {
    const parsed = if (args) |t| try std.json.parseFromSliceLeaky(std.json.Value, a, t, .{}) else null;
    const out = try commands.run(&h.view, a, author, name, parsed);
    try frames(h, 2);
    return out;
}

fn inside(n: zui.semantics.Node, r: zui.semantics.Node) bool {
    return n.bounds.x >= r.bounds.x - 1 and n.bounds.x + n.bounds.w <= r.bounds.x + r.bounds.w + 1 and n.bounds.y >= r.bounds.y - 1;
}

fn second(h: *Harness) ?zui.semantics.Node {
    return nodeOf(&h.ui, .region, "Secondary Side Bar");
}

fn activity(h: *Harness, label: []const u8) ?zui.semantics.Node {
    const bar = nodeOf(&h.ui, .toolbar, "Views") orelse return null;
    for (h.ui.semantics) |n| if (std.mem.eql(u8, n.label, label) and inside(n, bar)) return n;
    return null;
}

test "#497: the Explorer moved to the secondary side bar: drawn there with its folders as they were; the activity bar leaves it out; its header's toggle pressed" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(&h, a, Buffer.local, "toggle_explorer", null);
    try testing.expect(h.view.explorer.shown);
    const rows = h.view.explorer.rows.items.len;
    _ = activity(&h, "Explorer") orelse return error.TestNoButton;
    try testing.expectEqual(null, try run(&h, a, Buffer.local, "move_view", "{\"view\": \"explorer\", \"place\": \"secondary\"}"));
    try testing.expect(h.view.views_moved);
    try testing.expect(h.view.explorer.shown and h.view.secondary.shown);
    try testing.expectEqual(rows, h.view.explorer.rows.items.len);
    const bar = second(&h) orelse return error.TestNoBar;
    const tree = nodeOf(&h.ui, .tree, "Explorer") orelse return error.TestNoTree;
    try testing.expect(inside(tree, bar));
    try testing.expectEqual(null, activity(&h, "Explorer"));
    const toggle = nodeOf(&h.ui, .toggle_button, "Explorer") orelse return error.TestNoToggle;
    try testing.expect(toggle.state.pressed and inside(toggle, bar));
    _ = nodeOf(&h.ui, .button, "Move Explorer to…") orelse return error.TestNoMove;
    // No primary side bar left: the editor starts by the activity bar.
    try testing.expectEqual(null, places.inPlace(&h.view, .primary));
}

test "#497: the Explorer on the right and Source Control on the left show at once" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(&h, a, 7, "move_view", "{\"view\": \"explorer\", \"place\": \"secondary\"}");
    _ = try run(&h, a, Buffer.local, "toggle_explorer", null);
    _ = try run(&h, a, Buffer.local, "toggle_source_control", null);
    try testing.expect(h.view.explorer.shown and h.view.scm.shown);
    try testing.expectEqual(places.ViewId.source_control, places.inPlace(&h.view, .primary).?);
    try testing.expectEqual(places.ViewId.explorer, places.inPlace(&h.view, .secondary).?);
    // Search, also on the left, takes Source Control's place, not the
    // Explorer's.
    h.key(.f, .{ .ctrl = true, .shift = true });
    try frames(&h, 2);
    try testing.expect(h.view.project.open and !h.view.scm.shown and h.view.explorer.shown);
}

test "#497: Search in the secondary side bar from Ctrl+Shift+F: typing in the same frame lands in its query" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try run(&h, arena.allocator(), 7, "move_view", "{\"view\": \"search\", \"place\": \"secondary\"}");
    try testing.expect(second(&h) == null);
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try frames(&h, 3);
    try testing.expect(h.view.project.open);
    try testing.expectEqualStrings("cat", h.view.project.query.items);
    const field = harness.nodeWith(&h.ui, .text_input, "search the project") orelse return error.TestNoField;
    try testing.expect(inside(field, second(&h) orelse return error.TestNoBar));
}

test "#497: each side bar's toggle brings back the view it hid; the secondary one's empty says how views come to it" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Empty: what it's for.
    _ = try run(&h, a, Buffer.local, "toggle_secondary_side_bar", null);
    _ = harness.nodeWith(&h.ui, .label, "Move a view here") orelse return error.TestNotSaid;
    _ = try run(&h, a, Buffer.local, "toggle_secondary_side_bar", null);
    try testing.expect(second(&h) == null);
    _ = try run(&h, a, 7, "move_view", "{\"view\": \"source_control\", \"place\": \"secondary\"}");
    _ = try run(&h, a, Buffer.local, "toggle_source_control", null);
    try testing.expect(h.view.scm.shown and second(&h) != null);
    h.key(.b, .{ .ctrl = true, .alt = true });
    try frames(&h, 2);
    try testing.expect(!h.view.scm.shown and second(&h) == null);
    h.key(.b, .{ .ctrl = true, .alt = true });
    try frames(&h, 2);
    try testing.expect(h.view.scm.shown and second(&h) != null);
    // Its own toggle hides it with the bar.
    _ = try run(&h, a, Buffer.local, "toggle_source_control", null);
    try testing.expect(second(&h) == null);
    // The primary side bar's: the Outline back, not the Explorer.
    _ = try run(&h, a, Buffer.local, "toggle_outline", null);
    try testing.expect(h.view.outline_shown);
    _ = try run(&h, a, Buffer.local, "toggle_primary_side_bar", null);
    try testing.expect(!h.view.outline_shown and places.inPlace(&h.view, .primary) == null);
    h.clickNode(.toggle_button, "Toggle Primary Side Bar");
    try frames(&h, 3);
    try testing.expect(h.view.outline_shown and !h.view.explorer.shown);
}

test "#497: refused: a side view in the panel, an agent naming nothing; nothing moved, nothing to write" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = (try run(&h, a, 7, "move_view", "{\"view\": \"explorer\", \"place\": \"panel\"}")) orelse return error.TestNotRefused;
    try testing.expect(std.mem.indexOf(u8, out, "can't go in the panel") != null);
    const none = (try run(&h, a, 7, "move_view", null)) orelse return error.TestNotRefused;
    try testing.expect(std.mem.indexOf(u8, none, "Name a view") != null);
    try testing.expect(!h.view.palette_open and !h.view.views_moved);
    try testing.expectEqual(places.Place.primary, places.placeOf(&h.view, .explorer));
    try testing.expectError(error.BadArguments, run(&h, a, 7, "move_view", "{\"view\": \"nope\", \"place\": \"panel\"}"));
}

test "#497: Move View… in the palette: the view, then the place, its current one marked" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try run(&h, arena.allocator(), Buffer.local, "move_view", null);
    try testing.expect(h.view.palette_open);
    h.w.inject(.{ .text = .init("Search") });
    try frames(&h, 1);
    h.key(.enter, .{});
    try frames(&h, 3);
    try testing.expect(h.view.palette_open and h.view.palette_mode == .move_view_place);
    _ = harness.nodeWith(&h.ui, .list_item, "Primary Side Bar") orelse return error.TestNoPlaces;
    try testing.expectEqual(null, harness.nodeWith(&h.ui, .list_item, "Panel"));
    h.w.inject(.{ .text = .init("Secondary") });
    try frames(&h, 1);
    h.key(.enter, .{});
    try frames(&h, 2);
    try testing.expectEqual(places.Place.secondary, places.placeOf(&h.view, .search));
    try testing.expect(h.view.views_moved);
}

test "#497 (#606 review): the palette's choice of place builds the moved view once, as the menu's does" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(&h, a, Buffer.local, "toggle_terminal", null);
    try frames(&h, 2);
    _ = try run(&h, a, Buffer.local, "toggle_explorer", null);
    try testing.expect(h.view.terminals.shown and places.isShown(&h.view, .explorer));
    _ = try run(&h, a, Buffer.local, "move_view", null);
    h.w.inject(.{ .text = .init("Terminal") });
    try frames(&h, 1);
    h.key(.enter, .{});
    try frames(&h, 3);
    h.w.inject(.{ .text = .init("Primary") });
    try frames(&h, 1);
    h.key(.enter, .{});
    try frames(&h, 1);
    var buf: [8]zui.semantics.Node = undefined;
    try testing.expectEqual(1, splitNodes(&h, &buf).len);
    try frames(&h, 2);
    try testing.expectEqual(places.Place.primary, places.placeOf(&h.view, .terminal));
    try testing.expectEqual(1, splitNodes(&h, &buf).len);
}

test "#497: the Move to… button's menu offers the other places; a choice moves the view" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try run(&h, arena.allocator(), Buffer.local, "toggle_source_control", null);
    const b = nodeOf(&h.ui, .button, "Move Source Control to…") orelse return error.TestNoButton;
    try testing.expect(b.state.has_popup);
    h.clickNode(.button, "Move Source Control to…");
    try frames(&h, 2);
    try testing.expectEqual(null, harness.nodeWith(&h.ui, .menuitem, "Move to Panel"));
    _ = harness.nodeWith(&h.ui, .menuitem, "Move to Secondary Side Bar") orelse return error.TestNoItem;
    h.clickNode(.menuitem, "Move to Secondary Side Bar");
    try frames(&h, 3);
    try testing.expectEqual(places.Place.secondary, places.placeOf(&h.view, .source_control));
    try testing.expect(h.view.scm.shown and second(&h) != null);
}

/// The terminal split nodes shown.
fn splitNodes(h: *Harness, out: []zui.semantics.Node) []zui.semantics.Node {
    var n: usize = 0;
    for (h.ui.semantics) |x| if (x.role == .document and std.mem.startsWith(u8, x.label, "Terminal ") and n < out.len) {
        out[n] = x;
        n += 1;
    };
    return out[0..n];
}

test "#497: the terminal moved to the secondary side bar keeps its splits and shells; the panel lists no Terminal; Ctrl+Grave toggles it there" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    h.key(.grave, .{ .ctrl = true });
    try frames(&h, 2);
    h.key(.@"5", .{ .ctrl = true, .shift = true });
    try frames(&h, 3);
    const t = &h.view.terminals;
    try testing.expectEqual(2, t.list.items.len);
    const pids = [2]i32{ t.list.items[0].pty.pid, t.list.items[1].pty.pid };
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"terminal\", \"place\": \"secondary\"}");
    try frames(&h, 2);
    try testing.expectEqual(2, t.list.items.len);
    try testing.expectEqual(pids[0], t.list.items[0].pty.pid);
    try testing.expectEqual(pids[1], t.list.items[1].pty.pid);
    try testing.expect(t.shown and !h.view.dock.open);
    const bar = second(&h) orelse return error.TestNoBar;
    var buf: [8]zui.semantics.Node = undefined;
    const s = splitNodes(&h, &buf);
    try testing.expectEqual(2, s.len);
    for (s) |n| try testing.expect(inside(n, bar));
    _ = nodeOf(&h.ui, .button, "Split Terminal") orelse return error.TestNoActions;
    // Ctrl+J: the panel, not the terminal; no Terminal tab in it.
    h.key(.j, .{ .ctrl = true });
    try frames(&h, 2);
    try testing.expect(h.view.dock.open and t.shown);
    try testing.expectEqual(null, nodeOf(&h.ui, .tab, "Terminal"));
    h.key(.j, .{ .ctrl = true });
    try frames(&h, 2);
    // Ctrl+Grave hides it with the bar, and brings it back.
    h.key(.grave, .{ .ctrl = true });
    try frames(&h, 2);
    try testing.expect(!t.shown and second(&h) == null);
    h.key(.grave, .{ .ctrl = true });
    try frames(&h, 2);
    try testing.expect(t.shown and second(&h) != null);
    try testing.expectEqual(pids[0], t.list.items[0].pty.pid);
    // On the left: an activity bar button of its own.
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"terminal\", \"place\": \"primary\"}");
    _ = activity(&h, "Terminal") orelse return error.TestNoButton;
    try testing.expect(t.shown and second(&h) == null);
}

test "#497: a terminal that opened itself in a side bar takes it from the view there; the panel stays shut" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(&h, a, 7, "move_view", "{\"view\": \"terminal\", \"place\": \"secondary\"}");
    _ = try run(&h, a, 7, "move_view", "{\"view\": \"source_control\", \"place\": \"secondary\"}");
    _ = try run(&h, a, Buffer.local, "toggle_source_control", null);
    try testing.expect(h.view.scm.shown);
    // As a debugger's program in a terminal (openRun) sets it.
    h.view.terminals.shown = true;
    try frames(&h, 2);
    try testing.expect(h.view.terminals.shown and !h.view.scm.shown and second(&h) != null);
    try testing.expect(!h.view.dock.open);
}

test "#497: the Composer in the panel: a tab of its own, moved while shown it stays shown and keeps its session; Ctrl+J hides and brings it back" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A composer on (a plugin's), its state made, shown on the left.
    var comp: @import("../../plugin.zig").Composer = .{ .name = "fake", .title = "Fake", .command = &.{"fake-agent"}, .install_hint = "" };
    var plug: @import("../../plugin.zig").Plugin = .{ .id = "fake", .name = "Fake", .version = "1", .path = "/p/fake", .source = .user, .composers = (&comp)[0..1] };
    var list = [1]@import("../../config.zig").ComposerOf{.{ .plugin = &plug, .composer = &comp }};
    p.config.composers = &list;
    defer @import("../composer.zig").deinit(&h.view);
    _ = try run(&h, a, Buffer.local, "toggle_composer", null);
    try testing.expect(h.view.composer_shown);
    const kept = h.view.composer;
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"composer\", \"place\": \"panel\"}");
    try testing.expect(h.view.composer_shown and h.view.dock.open);
    try testing.expectEqual(@import("../dock.zig").Tab.composer, h.view.dock.tab);
    try testing.expectEqual(kept, h.view.composer);
    try testing.expectEqual(null, places.inPlace(&h.view, .primary));
    h.key(.j, .{ .ctrl = true });
    try frames(&h, 2);
    try testing.expect(!h.view.composer_shown and !h.view.dock.open);
    h.key(.j, .{ .ctrl = true });
    try frames(&h, 2);
    try testing.expect(h.view.composer_shown and h.view.dock.open);
    // To the right: out of the panel, into the bar.
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"composer\", \"place\": \"secondary\"}");
    try testing.expect(h.view.composer_shown and !h.view.dock.open and second(&h) != null);
    try testing.expectEqual(kept, h.view.composer);
}

test "#497: F6 reaches the secondary side bar's view after the editor, then its Close" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(&h, a, 7, "move_view", "{\"view\": \"explorer\", \"place\": \"secondary\"}");
    _ = try run(&h, a, Buffer.local, "toggle_explorer", null);
    h.view.group_focus = true;
    try frames(&h, 2);
    h.key(.f6, .{});
    try frames(&h, 2);
    try testing.expect((nodeOf(&h.ui, .tree, "Explorer") orelse return error.TestNoTree).state.focused);
    h.key(.f6, .{});
    try frames(&h, 2);
    try testing.expect(nodeOf(&h.ui, .button, "Close Secondary Side Bar").?.state.focused);
}

/// Whether typing lands in the text: "x" typed grows it by one byte.
fn textHasKeys(h: *Harness) !bool {
    const before = h.view.editor.buffer.text.len();
    h.w.inject(.{ .text = .init("x") });
    try frames(h, 1);
    return h.view.editor.buffer.text.len() == before + 1;
}

test "#497 review: a view hidden in a side bar, or the secondary side bar closed, gives the keys back to the text" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The terminal on the right, its grid given the keys; Ctrl+Grave hides it.
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"terminal\", \"place\": \"secondary\"}");
    try frames(&h, 2);
    try testing.expect(h.view.terminals.shown);
    h.key(.grave, .{ .ctrl = true });
    try frames(&h, 2);
    try testing.expect(!h.view.terminals.shown);
    try testing.expect(try textHasKeys(&h));
    // The Explorer on the right, its tree given the keys (the move does);
    // Ctrl+Alt+B closes the bar.
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"explorer\", \"place\": \"secondary\"}");
    try frames(&h, 2);
    try testing.expect((nodeOf(&h.ui, .tree, "Explorer") orelse return error.TestNoTree).state.focused);
    h.key(.b, .{ .ctrl = true, .alt = true });
    try frames(&h, 2);
    try testing.expect(second(&h) == null);
    try testing.expect(try textHasKeys(&h));
}

test "#497 review: an agent's move_view moves a shown terminal without giving it the keys; the side bars' toggles are the person's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    h.key(.grave, .{ .ctrl = true });
    try frames(&h, 2);
    h.view.group_focus = true;
    try frames(&h, 2);
    try testing.expect(try textHasKeys(&h));
    _ = try run(&h, a, 7, "move_view", "{\"view\": \"terminal\", \"place\": \"secondary\"}");
    try frames(&h, 2);
    try testing.expect(h.view.terminals.shown and second(&h) != null);
    try testing.expect(try textHasKeys(&h));
    try testing.expectError(error.NotAllowed, run(&h, a, 7, "toggle_secondary_side_bar", null));
    try testing.expectError(error.NotAllowed, run(&h, a, 7, "toggle_primary_side_bar", null));
}

test "#497 review: a hidden view moved shows where it went, given the keys; the Move to… menu's choice builds it once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!h.view.project.open);
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"search\", \"place\": \"secondary\"}");
    try testing.expect(h.view.project.open and second(&h) != null);
    try testing.expect((harness.nodeWith(&h.ui, .text_input, "search the project") orelse return error.TestNoField).state.focused);
    // The terminal on the left beside Search on the right, moved there by
    // its menu: one grid, in the secondary side bar.
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"terminal\", \"place\": \"primary\"}");
    try testing.expect(h.view.terminals.shown);
    h.clickNode(.button, "Move Terminal to…");
    try frames(&h, 2);
    h.clickNode(.menuitem, "Move to Secondary Side Bar");
    try frames(&h, 3);
    var buf: [8]zui.semantics.Node = undefined;
    const s = splitNodes(&h, &buf);
    try testing.expectEqual(1, s.len);
    try testing.expect(inside(s[0], second(&h) orelse return error.TestNoBar));
    try testing.expect(!h.view.project.open);
}

test "#497 review: Toggle Primary Side Bar with no folder shows the Explorer's Open Folder page" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try run(&h, arena.allocator(), Buffer.local, "toggle_primary_side_bar", null);
    try testing.expect(h.view.explorer.shown);
    try testing.expectEqual(places.ViewId.explorer, places.inPlace(&h.view, .primary).?);
}

test "#497 review: layout.views read again (a folder's config) moves a shown terminal without giving its shell the keys" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.grave, .{ .ctrl = true });
    try frames(&h, 2);
    h.view.group_focus = true;
    try frames(&h, 2);
    try testing.expect(try textHasKeys(&h));
    var to = h.view.places;
    to.set(.terminal, .secondary);
    h.view.placeAll(to);
    try frames(&h, 2);
    try testing.expect(h.view.terminals.shown and second(&h) != null);
    try testing.expect(try textHasKeys(&h));
}

test "#497 (#606 review): a shown view moved keeps what it holds: the Explorer's selection, Search's query; a swap in layout.views keeps both shown" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(&h, a, Buffer.local, "toggle_explorer", null);
    h.view.explorer.selected = h.view.explorer.rows.items.len - 1;
    const sel = h.view.explorer.selected;
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"explorer\", \"place\": \"secondary\"}");
    try testing.expectEqual(sel, h.view.explorer.selected);
    // Search with a query, a word selected in the text: the query kept.
    _ = try run(&h, a, Buffer.local, "search_project", "{\"query\": \"foo\"}");
    try h.view.editor.run(Buffer.local, .select_all);
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"search\", \"place\": \"secondary\"}");
    try testing.expectEqualStrings("foo", h.view.project.query.items);
    // A swap read from layout.views: the Explorer and Search change
    // side bars, both still shown.
    var to = h.view.places;
    to.set(.explorer, .primary);
    h.view.placeAll(to);
    try frames(&h, 1);
    try places.show(&h.view, .explorer);
    try places.show(&h.view, .search);
    try frames(&h, 1);
    try testing.expect(places.isShown(&h.view, .explorer) and places.isShown(&h.view, .search));
    to.set(.explorer, .secondary);
    to.set(.search, .primary);
    h.view.placeAll(to);
    try frames(&h, 1);
    try testing.expect(places.isShown(&h.view, .explorer) and places.isShown(&h.view, .search));
    try testing.expectEqual(.secondary, places.placeOf(&h.view, .explorer));
}

test "#497 (#606 review): an agent's move keeps where the keys go back to; the person's Run and Debug moved first thing gets the keys; a bad place refused" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.BadArguments, run(&h, a, Buffer.local, "move_view", "{\"place\": \"bogus\"}"));
    try testing.expect(!h.view.palette_open);
    h.view.dock.give_back = true;
    // Right after the move, before a frame takes it.
    _ = try commands.run(&h.view, a, 7, "move_view", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"view\": \"outline\", \"place\": \"secondary\"}", .{}));
    try testing.expect(h.view.dock.give_back);
    h.view.dock.give_back = false;
    try testing.expectEqual(null, h.view.debugging);
    _ = try run(&h, a, Buffer.local, "move_view", "{\"view\": \"run_and_debug\", \"place\": \"secondary\"}");
    try testing.expect(h.view.debugging != null);
}
