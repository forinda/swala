// SPDX-License-Identifier: MIT

//! The bottom dock (#369): one panel, a tab per panel, one shown; the
//! shown panel's actions at the strip's end, then Maximize and Hide;
//! Ctrl+J back on the tab shown last; Ctrl+PageUp/Down through its tabs.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const Output = @import("../../output.zig").Output;
const dock = @import("../dock.zig");

fn tabs(h: *Harness, out: []zui.semantics.Node) []zui.semantics.Node {
    var n: usize = 0;
    for (h.ui.semantics) |node| if (node.role == .tab and n < out.len and node.bounds.y > 100) {
        out[n] = node;
        n += 1;
    };
    return out[0..n];
}

fn focusedNode(h: *Harness) ?zui.semantics.Node {
    for (h.ui.semantics) |node| if (node.state.focused) return node;
    return null;
}

/// The keys on the strip's tabs (the list or one of its tabs).
fn onStrip(h: *Harness) bool {
    const n = focusedNode(h) orelse return false;
    return n.role == .tab_list or n.role == .tab;
}

fn count(h: *Harness, role: zui.semantics.Role) usize {
    var n: usize = 0;
    for (h.ui.semantics) |node| n += @intFromBool(node.role == role);
    return n;
}

test "dock (#369): Problems then Output in one strip of tabs, Output chosen; one panel shown" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .tab_list, "Panels") orelse return error.TestNoStrip;
    try std.testing.expect(nodeOf(&h.ui, .tab, "Problems") != null);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Terminal") != null);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Output").?.state.selected);
    try std.testing.expect(!nodeOf(&h.ui, .tab, "Problems").?.state.selected);
    _ = nodeOf(&h.ui, .tab_panel, "Output") orelse return error.TestNoPanel;
    try std.testing.expect(nodeOf(&h.ui, .tab_panel, "Problems") == null);
}

test "dock (#369): Problems' tab counts the open files' problems" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.view.open_file = null;
    try h.w.resize(800, 500, 1);
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &root);
    var path: [std.fs.max_path_bytes + 8]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&path, "{s}/a.txt", .{root[0..n]})));
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.editor.run(7, .{ .decorate = .{ .source = "test", .items = &.{ .{ .from = 0, .to = 1, .tone = .@"error", .message = "a" }, .{ .from = 4, .to = 5, .tone = .warning, .message = "b" } } } });
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .tab, "Problems (2)") != null);
    // Search is the side bar's (#488), never a tab here.
    try std.testing.expect(nodeOf(&h.ui, .tab, "Search") == null);
}

test "dock (#369): Ctrl+J shows Problems and gives it the keys; hides; comes back on the tab shown last" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.dock.open);
    try std.testing.expect(nodeOf(&h.ui, .tab_list, "Panels") == null);
    try std.testing.expect(nodeOf(&h.ui, .document, "text").?.state.focused);
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(dock.Tab.output, h.view.dock.tab);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Output").?.state.selected);
}

test "dock (#369): Ctrl+J then Ctrl+Shift+M in one frame ends on Problems, with the keys" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}"); // hidden, Output last
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    h.key(.m, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(dock.Tab.problems, h.view.dock.tab);
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
}

test "dock (#369): Ctrl+PageDown in the panel goes to its next tab, not the editor's" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"focus_problems\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
    const doc = h.view.document;
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(dock.Tab.output, h.view.dock.tab);
    try std.testing.expectEqual(doc, h.view.document);
}

test "dock (#369): the strip's end: Output's channel, Copy All, Clear, then Maximize and Hide, right of the tabs" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    var buf: [8]zui.semantics.Node = undefined;
    const ts = tabs(&h, &buf);
    try std.testing.expect(ts.len >= 3);
    const last_tab = ts[ts.len - 1].bounds;
    var x = last_tab.x + last_tab.w;
    const names = [_]struct { zui.semantics.Role, []const u8 }{ .{ .combobox, "Output channel" }, .{ .button, "Copy All" }, .{ .button, "Clear" }, .{ .button, "Maximize Panel Size" }, .{ .button, "Hide Panel" } };
    for (names) |want| {
        const n = nodeOf(&h.ui, want[0], want[1]) orelse {
            std.debug.print("missing {s}\n", .{want[1]});
            return error.TestMissing;
        };
        try std.testing.expect(n.bounds.x >= x);
        x = n.bounds.x;
    }
    // Maximize: the text folds away, the button says Restore.
    h.clickNode(.button, "Maximize Panel Size");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.dock.maximized);
    try std.testing.expect(nodeOf(&h.ui, .button, "Restore Panel Size") != null);
    // Hide: gone, the text has the keys.
    h.clickNode(.button, "Hide Panel");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.dock.open);
    try std.testing.expect(nodeOf(&h.ui, .document, "text").?.state.focused);
}

test "dock (#369): a panel opening itself (a debugger's program in a terminal) is the one shown" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    h.view.terminals.shown = true; // as `openRun` does, no command
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(dock.Tab.terminal, h.view.dock.tab);
    try std.testing.expect(!h.view.problems.open);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Terminal").?.state.selected);
}

test "dock (#369): the session's tab comes back hidden; Ctrl+J shows it" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    dock.restore(&h.view, dock.parseSaved("output").?);
    try h.frame();
    try std.testing.expect(!h.view.dock.open);
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .tab_panel, "Output") != null);
    // A plugin's panel not listed: Ctrl+J shows Problems.
    dock.restore(&h.view, dock.parseSaved("plugin gone 0").?);
    dock.hide(&h.view);
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .tab_panel, "Problems") != null);
}

test "dock (#369 review): the arrows along the tabs show each panel and keep the keys on the tabs" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.tab, "Problems");
    try h.frame();
    try h.frame();
    try std.testing.expect(onStrip(&h));
    h.key(.right, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.dock.tab != .problems);
    try std.testing.expect(onStrip(&h));
    // Back: Problems again (#488: Terminal is next now, Search gone; this
    // harness runs no shells).
    h.key(.left, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(.problems, h.view.dock.tab);
    try std.testing.expect(onStrip(&h));
}

test "dock (#369 review): F6 from the text lands on the panel's tabs, then its panel" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    try h.frame();
    h.key(.f6, .{}); // the list: on to the text
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .document, "text").?.state.focused);
    h.key(.f6, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(onStrip(&h));
    h.key(.f6, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
}

test "dock (#369 review): a panel opening itself while another holds the keys gives them to the text" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
    h.view.terminals.shown = true; // as `openRun`: the terminal takes no keys
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(dock.Tab.terminal, h.view.dock.tab);
    try std.testing.expect(nodeOf(&h.ui, .document, "text").?.state.focused);
}

test "dock (#369 review): the strip's Tab order is its reading order: the panel's own, Maximize, Hide" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    var at: [3]usize = undefined;
    const names = [_]struct { zui.semantics.Role, []const u8 }{ .{ .button, "Clear" }, .{ .button, "Maximize Panel Size" }, .{ .button, "Hide Panel" } };
    for (names, 0..) |want, k| {
        for (h.ui.semantics, 0..) |n, i| if (n.role == want[0] and std.mem.eql(u8, n.label, want[1])) {
            at[k] = i;
        };
    }
    try std.testing.expect(at[0] < at[1] and at[1] < at[2]);
}

test "dock (#369 review): Escape on the strip hides the panel; Escape in Output's open channel list closes only that" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    out.append("Git", "hi\n");
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.combobox, "Output channel");
    try h.frame();
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.dock.open);
    h.clickNode(.tab, "Output");
    try h.frame();
    try h.frame();
    try std.testing.expect(onStrip(&h));
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.dock.open);
    try std.testing.expect(nodeOf(&h.ui, .document, "text").?.state.focused);
}

test "dock (#369 review): in a narrow panel the tabs stay and nothing is drawn outside it" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    try h.w.resize(460, 360, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    const strip = nodeOf(&h.ui, .tab_list, "Panels") orelse return error.TestNoStrip;
    try std.testing.expect(strip.bounds.w >= h.view.dock.rect.w / 2 - 1);
    // No room beside the tabs: on a row under them (#495 review).
    const channel = nodeOf(&h.ui, .combobox, "Output channel") orelse return error.TestNoChannel;
    try std.testing.expect(channel.bounds.y >= strip.bounds.y + strip.bounds.h - 0.5);
    for (h.ui.semantics) |n| if (n.bounds.y >= h.view.dock.rect.y and n.bounds.h > 0 and n.bounds.w > 0 and n.role != .region) {
        try std.testing.expect(n.bounds.x >= h.view.dock.rect.x - 0.5);
        try std.testing.expect(n.bounds.x + n.bounds.w <= h.view.dock.rect.x + h.view.dock.rect.w + 0.5);
    };
}

test "dock (#369): with the panel hidden its tabs are gone; one region, one tab panel while shown" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    try h.frame();
    try std.testing.expectEqual(0, count(&h, .tab_panel));
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, count(&h, .tab_panel));
    try std.testing.expect(nodeOf(&h.ui, .region, "Panel") != null);
}

test "dock (#369 security review): an agent's toggle_panel or toggle_maximized_panel can't bring back the terminal (a shell taking the keys)" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.w.resize(800, 500, 1);
    dock.restore(&h.view, dock.parseSaved("terminal").?);
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const commands = @import("../../commands.zig");
    for ([_][]const u8{ "toggle_panel", "toggle_maximized_panel" }) |name| {
        try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, name, null));
        try h.frame();
        try std.testing.expect(!h.view.terminals.shown);
        try std.testing.expectEqual(0, h.view.terminals.list.items.len);
    }
}

test "dock (#484 review): a folder's session restored with another's panel open: its own tab, hidden; none saved: Problems" {
    const session = @import("../../session.zig");
    var h: Harness = undefined;
    var p: harness.ProjectFixture = undefined;
    try h.init("");
    defer h.deinit();
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    h.view.open_file = null;
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(800, 500, 1);
    dock.show(&h.view, .output);
    try h.frame();
    try std.testing.expect(h.view.dock.open);
    var nb: [64]u8 = undefined;
    try p.tmp.dir.createDirPath(std.testing.io, "sessions");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = session.nameOf(&nb, h.view.project.root), .data = "panel search\n" });
    _ = try session.restore(&h.view);
    try h.frame();
    try std.testing.expect(!h.view.dock.open);
    // Search moved to the side bar (#488): an old session's tab opens it there.
    try std.testing.expectEqual(dock.Tab.problems, h.view.dock.tab);
    try std.testing.expect(h.view.project.open);
    // No session for it: Problems, hidden.
    dock.show(&h.view, .output);
    try h.frame();
    try p.tmp.dir.deleteFile(std.testing.io, session.nameOf(&nb, h.view.project.root));
    _ = try session.restore(&h.view);
    try h.frame();
    try std.testing.expect(!h.view.dock.open);
    try std.testing.expectEqual(dock.Tab.problems, h.view.dock.tab);
}
