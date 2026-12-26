// SPDX-License-Identifier: MIT

//! The explorer side bar (#120): the project's folders and files as a
//! tree (ignore rules applied, folders first), shown and hidden by
//! Ctrl+B or View › Explorer; a file clicked or entered opens in a tab.

const std = @import("std");
const zui = @import("zui");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;

fn shown(h: *Harness) []const u8 {
    return std.fs.path.basename(h.view.document.?.path);
}

/// The project's a.txt, src/b.zig and src/deep/c.txt (x.log ignored),
/// a.txt shown in a tab.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    h.view.open_file = null;
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.log", .data = "" });
    try p.tmp.dir.createDirPath(std.testing.io, "src/deep");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/deep/c.txt", .data = "c" });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(700, 400, 1);
    try h.frame();
}

/// The tree's rows, top down, as "name" (indented two spaces a level).
fn rows(h: *Harness, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const tree = for (h.ui.semantics, 0..) |n, i| {
        if (n.role == .tree) break i;
    } else return error.TestExpectedTree;
    for (h.ui.semantics) |n| if (n.role == .treeitem and n.parent != null and n.parent.? == tree) {
        try w.print("{s}{s}{s} ", .{ n.label, if (n.state.expandable) "/" else "", if (n.state.expanded) "-" else "" });
    };
    return w.buffered();
}

test "explorer: Ctrl+B shows the project's tree, folders first, ignored files left out; the text moves right" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tree, "Explorer"));
    const text_x = h.view.geometry.text_x;
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .tree, "Explorer") orelse return error.TestExpectedTree;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("src/ .gitignore a.txt ", try rows(&h, &buf));
    try std.testing.expect(h.view.geometry.text_x > text_x);
    // Again: hidden, the text back where it was.
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tree, "Explorer"));
    try std.testing.expectEqual(text_x, h.view.geometry.text_x);
}

test "explorer: a folder clicked opens, again closes; Right and Left too" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "src");
    try h.frame();
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("src/- deep/ b.zig .gitignore a.txt ", try rows(&h, &buf));
    // The tree has the keys: Down to deep, Right opens it, Left closes it.
    h.key(.down, .{});
    try h.frame();
    h.key(.right, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("src/- deep/- c.txt b.zig .gitignore a.txt ", try rows(&h, &buf));
    h.key(.left, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("src/- deep/ b.zig .gitignore a.txt ", try rows(&h, &buf));
    h.clickNode(.treeitem, "src");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("src/ .gitignore a.txt ", try rows(&h, &buf));
}

test "explorer: a file clicked opens in a tab; Enter on one too" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "src");
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "b.zig");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("b.zig", shown(&h));
    _ = nodeOf(&h.ui, .tab, "b.zig") orelse return error.TestExpectedTab;
    // Back in the tree (a click on a.txt's row selects it, then Enter).
    h.clickNode(.treeitem, "src"); // closes src: rows move up
    try h.frame();
    try h.frame();
    h.key(.end, .{});
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", shown(&h));
}

test "explorer: View › Explorer shows and hides it, checked while shown" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.menuitem, "View");
    try h.frame();
    h.clickNode(.menuitem, "Explorer");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .tree, "Explorer") orelse return error.TestExpectedTree;
    h.clickNode(.menuitem, "View");
    try h.frame();
    const item = nodeOf(&h.ui, .menuitem, "Explorer") orelse return error.TestExpectedItem;
    try std.testing.expect(item.state.checked);
}

test "explorer: a press on a folder's arrow opens it once (not the arrow and the row both)" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const b = (nodeOf(&h.ui, .treeitem, "src") orelse return error.TestExpectedRow).bounds;
    h.click(.{ .x = b.x + 8, .y = b.y + b.h / 2 }); // the arrow: the row's first 16 px at depth 0
    try h.frame();
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("src/- deep/ b.zig .gitignore a.txt ", try rows(&h, &buf));
}

test "explorer: an arrow click and keys in one frame: each acts on the row it was meant for, no row out of range" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "src");
    try h.frame();
    try h.frame();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("src/- deep/ b.zig .gitignore a.txt ", try rows(&h, &buf));
    // In one frame: src's arrow (closing it: 3 rows left), then Down to
    // the last row of the 5 there were, and Right.
    const b = (nodeOf(&h.ui, .treeitem, "src") orelse return error.TestExpectedRow).bounds;
    h.click(.{ .x = b.x + 8, .y = b.y + b.h / 2 });
    for (0..4) |_| h.key(.down, .{});
    h.key(.right, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("src/ .gitignore a.txt ", try rows(&h, &buf));
}

fn description(h: *Harness, role: zui.semantics.Role, label: []const u8) []const u8 {
    return (nodeOf(&h.ui, role, label) orelse return "(none)").description;
}

test "explorer (#142): a file clicked opens in the preview tab, which the next replaces until edited or opened twice" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "src");
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "deep");
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "b.zig");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("b.zig", shown(&h));
    try std.testing.expectEqualStrings("Preview", description(&h, .tab, "b.zig"));
    try std.testing.expectEqualStrings("", description(&h, .tab, "a.txt"));
    // The next replaces it: b.zig's tab gone, a.txt's kept.
    h.clickNode(.treeitem, "c.txt");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "b.zig"));
    try std.testing.expectEqual(@as(usize, 2), p.files.?.list.items.len);
    // Edited: a tab of its own; the next opens a preview beside it.
    h.key(.escape, .{}); // the keys to the text
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("Modified", description(&h, .tab, "c.txt"));
    h.clickNode(.treeitem, "b.zig");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(@as(usize, 3), p.files.?.list.items.len);
    // Clicked twice: a tab of its own too.
    h.clickNode(.treeitem, "b.zig");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("", description(&h, .tab, "b.zig"));
    h.clickNode(.treeitem, "a.txt");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(@as(usize, 3), p.files.?.list.items.len);
    try std.testing.expect(nodeOf(&h.ui, .tab, "b.zig") != null);
}

test "explorer (#142): Enter opens a file for good, not in the preview tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "src");
    try h.frame();
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("b.zig", shown(&h));
    try std.testing.expectEqual(null, h.view.preview);
}

fn selectedRow(h: *Harness) ?[]const u8 {
    for (h.ui.semantics) |n| if (n.role == .treeitem and n.state.selected) return n.label;
    return null;
}

test "explorer (#147): the file shown is revealed, its folders opened; letters typed in the tree select the row they start" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var c_buf: [192]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&c_buf, "{s}/src/deep/c.txt", .{h.view.project.root})));
    h.key(.e, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", selectedRow(&h).?);
    h.w.inject(.{ .text = .init("a") });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", selectedRow(&h).?);
}

/// Whether a node's label or description says `text`.
fn says(h: *Harness, text: []const u8) bool {
    for (h.ui.semantics) |n| if (std.mem.indexOf(u8, n.label, text) != null or std.mem.indexOf(u8, n.description, text) != null) return true;
    return false;
}

test "explorer (#355): New File in the selected folder makes a nested path and opens it; a name there already is refused; Escape cancels; a double click below the rows starts one at the root; Collapse All" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "src"); // opened and selected
    try h.frame();
    try h.frame();
    h.clickNode(.button, "New File");
    try h.frame();
    try h.frame();
    try std.testing.expect(says(&h, "New file in src"));
    h.w.inject(.{ .text = .init("lib/util.ts") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    _ = try p.tmp.dir.statFile(std.testing.io, "src/lib/util.ts", .{});
    try std.testing.expectEqualStrings("util.ts", shown(&h));
    try std.testing.expect(!says(&h, "New file in"));
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try rows(&h, &buf), "util.ts") != null); // revealed
    // A folder by a name there already: said, the field kept.
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Collapse All");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("src/ .gitignore a.txt ", try rows(&h, &buf));
    h.clickNode(.treeitem, "a.txt"); // a file at the root: the root
    try h.frame();
    try h.frame();
    h.clickNode(.button, "New Folder");
    try h.frame();
    try h.frame();
    try std.testing.expect(says(&h, "New folder in the folder's root"));
    h.w.inject(.{ .text = .init("src") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(says(&h, "Something by that name is there already."));
    // Escape: closed, nothing made.
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!says(&h, "New folder in"));
    // A double click below the rows: New File at the root.
    const tree = nodeOf(&h.ui, .tree, "Explorer").?.bounds;
    const pt: zui.Event.Point = .{ .x = tree.x + tree.w / 2, .y = tree.y + tree.h - 10 };
    for (0..2) |_| {
        h.w.inject(.{ .pointer_motion = pt });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = pt.x, .y = pt.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = pt.x, .y = pt.y } });
        try h.frame();
    }
    try h.frame();
    try std.testing.expect(says(&h, "New file in the folder's root"));
}

test "explorer (#379 review): an agent's New File leaves the keys where they are; another folder opened drops a name being typed" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try @import("../../commands.zig").run(&h.view, arena.allocator(), 7, "new_file_in_explorer", .{ .object = .empty });
    try std.testing.expect(h.view.explorer.naming != null and !h.view.explorer.naming.?.focus);
    try h.frame();
    try h.frame();
    for (h.ui.semantics) |n| if (n.role == .text_input and std.mem.startsWith(u8, n.label, "New file in")) try std.testing.expect(!n.state.focused);
    // A folder opened while it waits: the name typed for the old one
    // isn't made in the new one.
    try h.view.setProject(null, h.view.project.root);
    try std.testing.expect(h.view.explorer.naming == null);
}

test "explorer (#356): file and folder icons colored by kind, readable in dark, light and high contrast" {
    const names = [_][]const u8{ "explorer_icons_dark", "explorer_icons_light", "explorer_icons_dark_high_contrast" };
    const themes = [_]zui.Theme{ zui.Theme.dark, zui.Theme.light, zui.Theme.dark.highContrast() };
    for (names, themes) |name, theme| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        var p: ProjectFixture = undefined;
        try p.init(&h);
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        h.ui.theme = theme;
        h.ui.follow_system = false;
        for ([_][]const u8{ "package.json", ".gitignore", ".prettierrc", ".env", "src/main.ts", "src/app.tsx", "docs/README.md", "node_modules/x/index.js", "build.zig", "logo.svg", "notes.txt" }) |f| {
            if (std.fs.path.dirname(f)) |d| try p.tmp.dir.createDirPath(std.testing.io, d);
            try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = f, .data = "" });
        }
        try h.w.resize(900, 320, 1);
        h.key(.b, .{ .ctrl = true });
        try h.frame();
        try h.frame();
        h.clickNode(.treeitem, "src");
        try h.frame();
        try h.frame();
        // The tree alone: the header names the temporary folder.
        const t = nodeOf(&h.ui, .tree, "Explorer").?.bounds;
        const view = h.w.bitmap().view(@intFromFloat(t.x), @intFromFloat(t.y), @intFromFloat(t.x + t.w), @intFromFloat(t.y + t.h));
        var path_buf: [96]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(view, try std.fmt.bufPrint(&path_buf, "src/testdata/golden/{s}.png", .{name}));
    }
}

/// A repository's work tree (git/status.zig's fixture) as the folder
/// open, its status read as the folder opens.
fn gitSetUp(h: *Harness, tmp: *std.testing.TmpDir) !void {
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    h.view.scm.walk_options.global = .{};
    h.view.scm_on_open = true;
    try h.view.setProject(null, root);
    try h.w.resize(600, 520, 1);
    // Opening a folder shows the explorer.
    try h.frame();
    try settle(h);
}

/// Frames until Source Control's read is in.
fn settle(h: *Harness) !void {
    var n: usize = 0;
    while (h.view.scm.busy() or h.view.scm.stale) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

test "explorer (#519): rows colored and lettered by git status, said in their description; a folder holding changes marked; off by its setting; another folder drops them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the fixture's links
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try gitSetUp(&h, &tmp);
    try std.testing.expect(h.view.explorer.shown);
    try std.testing.expectEqualStrings("Modified", description(&h, .treeitem, "modified.txt"));
    try std.testing.expectEqualStrings("Added", description(&h, .treeitem, "added.txt"));
    try std.testing.expectEqualStrings("Untracked", description(&h, .treeitem, "untracked.txt"));
    try std.testing.expectEqualStrings("Contains changes", description(&h, .treeitem, "newdir/a"));
    try std.testing.expectEqualStrings("", description(&h, .treeitem, "same.txt"));
    try std.testing.expectEqualStrings("", description(&h, .treeitem, "dir/sub"));
    // The letter drawn, not only the color.
    try std.testing.expect(harness.nodeOf(&h.ui, .label, "M") != null);
    h.view.options.explorer_git_status = false;
    try h.frame();
    try std.testing.expectEqualStrings("", description(&h, .treeitem, "modified.txt"));
    try std.testing.expect(harness.nodeOf(&h.ui, .label, "M") == null);
    h.view.options.explorer_git_status = true;
    try h.frame();
    try std.testing.expectEqualStrings("Modified", description(&h, .treeitem, "modified.txt"));
    // Another folder (none of its files changed): none of the old marks.
    var other: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.setProject(null, other[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &other)]);
    try h.frame();
    try settle(&h);
    for (h.ui.semantics) |n| if (n.role == .treeitem) try std.testing.expectEqualStrings("", n.description);
}

test "explorer (#519): git marks in dark, light and high contrast" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const names = [_][]const u8{ "explorer_git_dark", "explorer_git_light", "explorer_git_dark_high_contrast" };
    const themes = [_]zui.Theme{ zui.Theme.dark, zui.Theme.light, zui.Theme.dark.highContrast() };
    for (names, themes) |name, theme| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        var p: ProjectFixture = undefined;
        try p.init(&h);
        defer p.deinit();
        h.ui.theme = theme;
        h.ui.follow_system = false;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try gitSetUp(&h, &tmp);
        h.clickNode(.treeitem, "newdir/a");
        try h.frame();
        try h.frame();
        const t = nodeOf(&h.ui, .tree, "Explorer").?.bounds;
        const view = h.w.bitmap().view(@intFromFloat(t.x), @intFromFloat(t.y), @intFromFloat(t.x + t.w), @intFromFloat(t.y + t.h));
        var path_buf: [96]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(view, try std.fmt.bufPrint(&path_buf, "src/testdata/golden/{s}.png", .{name}));
    }
}

fn clickText(h: *Harness) !void {
    const g = h.view.geometry;
    h.click(.{ .x = @floatCast(g.text_x + 30), .y = @floatCast(g.line0_y + 5) });
    try h.frame();
    try h.frame();
}

test "explorer (#501): the name field losing the focus: empty cancels, a name makes it (a file opened), a refused name stays with its reason" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    // Empty: gone, nothing made.
    h.clickNode(.button, "New File");
    try h.frame();
    try h.frame();
    try std.testing.expect(says(&h, "New file in"));
    try clickText(&h);
    try std.testing.expect(!says(&h, "New file in"));
    // A name: made and opened.
    h.clickNode(.button, "New File");
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("made.txt") });
    try h.frame();
    try clickText(&h);
    _ = try p.tmp.dir.statFile(std.testing.io, "made.txt", .{});
    try std.testing.expect(!says(&h, "New file in"));
    try std.testing.expectEqualStrings("made.txt", shown(&h));
    // Refused: kept, its reason said.
    h.clickNode(.button, "New Folder");
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("src") });
    try h.frame();
    try clickText(&h);
    try std.testing.expect(says(&h, "New folder in"));
    try std.testing.expect(says(&h, "Something by that name is there already."));
}
