// SPDX-License-Identifier: MIT

//! The explorer's menu of a file or folder (#531): a right click on a
//! row selects it and opens the menu; Copy Relative Path, Rename (the
//! open tab follows), Delete (asked, to the trash; its tab closes), Copy
//! and Paste, and the tree's own keys (F2, Delete, Ctrl+C/V).

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;

fn shown(h: *Harness) []const u8 {
    return std.fs.path.basename(h.view.document.?.path);
}

/// a.txt shown, src/b.zig on disk, the explorer shown.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    h.view.open_file = null;
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try p.tmp.dir.createDirPath(std.testing.io, "src");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b.zig", .data = "b" });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(800, 500, 1);
    try h.frame();
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
}

fn rightClickNode(h: *Harness, role: zui.semantics.Role, label: []const u8) void {
    const b = nodeOf(&h.ui, role, label).?.bounds;
    h.rightClick(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 });
}

fn frames(h: *Harness, n: usize) !void {
    for (0..n) |_| try h.frame();
}

test "explorer menu (#531): a right click on a row opens its menu; Copy Relative Path; Rename, the tab following; off what can't act" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    rightClickNode(&h, .treeitem, "a.txt");
    try frames(&h, 2);
    _ = nodeOf(&h.ui, .menuitem, "Reveal in File Manager") orelse return error.TestExpectedMenu;
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Paste").?.state.disabled); // nothing cut or copied
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Open Changes").?.state.disabled); // no repository
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Rename…").?.state.disabled);
    h.clickNode(.menuitem, "Copy Relative Path");
    try frames(&h, 3);
    try std.testing.expectEqualStrings("a.txt", h.w.clipboard() orelse return error.TestNothingCopied);
    // Rename: the field above the tree, with the name.
    rightClickNode(&h, .treeitem, "a.txt");
    try frames(&h, 2);
    h.clickNode(.menuitem, "Rename…");
    try frames(&h, 3);
    _ = nodeOf(&h.ui, .text_input, "Rename a.txt") orelse return error.TestExpectedField;
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("z.txt") });
    try h.frame();
    h.key(.enter, .{});
    try frames(&h, 3);
    _ = try p.tmp.dir.statFile(std.testing.io, "z.txt", .{});
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, "a.txt", .{}));
    try std.testing.expectEqualStrings("z.txt", shown(&h)); // the tab followed
    try std.testing.expect(nodeOf(&h.ui, .text_input, "Rename a.txt") == null);
    _ = nodeOf(&h.ui, .treeitem, "z.txt") orelse return error.TestExpectedRow;
    // Typing then saves into the renamed file.
    h.view.focus_text_now = true;
    try h.frame();
    try h.view.editor.run(@import("../../Buffer.zig").local, .{ .insert = .{ .text = "!" } });
    h.key(.s, .{ .ctrl = true });
    try frames(&h, 2);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("!a", try p.tmp.dir.readFile(std.testing.io, "z.txt", &buf));
}

test "explorer menu (#531): Ctrl+C and Ctrl+V on the tree copy into a folder; Delete asks, then the trash takes it and its tab closes" {
    // Delete is off where the trash isn't FreeDesktop's.
    if (!@import("../../file_ops.zig").Trash.here) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var trash_buf: [192]u8 = undefined;
    try p.tmp.dir.createDirPath(std.testing.io, ".trash-home");
    h.view.file_menu.trash_home = try std.fmt.bufPrint(&trash_buf, "{s}/.trash-home", .{h.view.project.root});
    h.clickNode(.treeitem, "a.txt");
    try frames(&h, 2);
    h.key(.c, .{ .ctrl = true });
    try frames(&h, 2);
    h.clickNode(.treeitem, "src"); // opened and selected
    try frames(&h, 2);
    h.key(.v, .{ .ctrl = true });
    try frames(&h, 3);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a", try p.tmp.dir.readFile(std.testing.io, "src/a.txt", &buf));
    // Delete on a.txt (src closed: its copy not listed): asked first.
    h.clickNode(.treeitem, "src");
    try frames(&h, 2);
    h.clickNode(.treeitem, "a.txt");
    try frames(&h, 2);
    h.key(.delete, .{});
    try frames(&h, 3);
    _ = nodeOf(&h.ui, .dialog, "Delete?") orelse return error.TestExpectedDialog;
    _ = try p.tmp.dir.statFile(std.testing.io, "a.txt", .{}); // not yet
    h.clickNode(.button, "Move to Trash");
    try frames(&h, 3);
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, "a.txt", .{}));
    try std.testing.expectEqualStrings("a", try p.tmp.dir.readFile(std.testing.io, ".trash-home/Trash/files/a.txt", &buf));
    _ = try p.tmp.dir.statFile(std.testing.io, ".trash-home/Trash/info/a.txt.trashinfo", .{});
    try std.testing.expect(nodeOf(&h.ui, .tab, "a.txt") == null); // its tab closed
}

test "explorer menu (#531): a right click below the rows is the folder's root: New File asks for a name there, Rename and Delete off" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.treeitem, "src"); // a folder selected: not where it goes
    try frames(&h, 2);
    const tree = nodeOf(&h.ui, .tree, "Explorer").?.bounds;
    h.rightClick(.{ .x = tree.x + tree.w / 2, .y = tree.y + tree.h - 10 });
    try frames(&h, 2);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Rename…").?.state.disabled);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Delete").?.state.disabled);
    h.clickNode(.menuitem, "New File…");
    try frames(&h, 3);
    _ = nodeOf(&h.ui, .text_input, "New file in the folder's root") orelse return error.TestExpectedField;
}

test "explorer menu (#531 review): a command's path outside the folder, through .git or missing is no target; an agent's Copy File needs trust" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const fm = @import("../file_menu.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "../x", "src/../../x", ".git/config", "nope.txt", "src//b.zig" }) |bad| try std.testing.expectEqual(null, try fm.targetOf(&h.view, a, bad));
    const t = (try fm.targetOf(&h.view, a, "src/b.zig")).?;
    try std.testing.expectEqualStrings("src/b.zig", t.rel);
    try std.testing.expect(!t.folder);
    try std.testing.expectError(error.NotAllowed, @import("../../commands.zig").run(&h.view, a, 7, "copy_file", null));
}

test "explorer menu (#531 review): a folder renamed takes its closed files' breakpoints along" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &root);
    var bp_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    // src/b.zig isn't open.
    _ = try h.view.breakpoints.toggle(try std.fmt.bufPrint(&bp_buf, "{s}/src/b.zig", .{root[0..n]}), 0, null);
    rightClickNode(&h, .treeitem, "src");
    try frames(&h, 2);
    h.clickNode(.menuitem, "Rename…");
    try frames(&h, 3);
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("lib") });
    try h.frame();
    h.key(.enter, .{});
    try frames(&h, 3);
    _ = try p.tmp.dir.statFile(std.testing.io, "lib/b.zig", .{});
    try std.testing.expectEqual(@as(usize, 1), h.view.breakpoints.files.items.len);
    try std.testing.expect(std.mem.endsWith(u8, h.view.breakpoints.files.items[0].path, "/lib/b.zig"));
}

test "explorer menu (#556 review): what was cut is dropped with its folder; a replace over an open file refused" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const fm = @import("../file_menu.zig");
    // src/a.txt there and open: a replace over it refused, its text kept.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/a.txt", .data = "old" });
    var b2: [192]u8 = undefined;
    _ = try p.files.?.open(try std.fmt.bufPrint(&b2, "{s}/src/a.txt", .{h.view.project.root}));
    try std.testing.expect((try fm.paste(&h.view, "a.txt", false, "src", .replace)) != null);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("old", try p.tmp.dir.readFile(std.testing.io, "src/a.txt", &buf));
    // Cut, then another folder: nothing to paste there.
    h.view.file_menu.clip = try std.testing.allocator.dupe(u8, "a.txt");
    h.view.file_menu.clip_cut = true;
    try p.tmp.dir.createDirPath(std.testing.io, "other");
    var b3: [192]u8 = undefined;
    try h.view.setProject(null, try std.fmt.bufPrint(&b3, "{s}/other", .{h.view.project.root}));
    try std.testing.expectEqual(null, h.view.file_menu.clip);
}

test "explorer menu (#556 review): Delete answered after the file was edited keeps it; a file deleted closes in every group" {
    if (!@import("../../file_ops.zig").Trash.here) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var trash_buf: [192]u8 = undefined;
    try p.tmp.dir.createDirPath(std.testing.io, ".trash-home");
    h.view.file_menu.trash_home = try std.fmt.bufPrint(&trash_buf, "{s}/.trash-home", .{h.view.project.root});
    rightClickNode(&h, .treeitem, "a.txt");
    try frames(&h, 2);
    h.clickNode(.menuitem, "Delete");
    try frames(&h, 3);
    _ = nodeOf(&h.ui, .dialog, "Delete?") orelse return error.TestExpectedDialog;
    try h.view.editor.run(@import("../../Buffer.zig").local, .{ .insert = .{ .text = "!" } });
    h.clickNode(.button, "Move to Trash");
    try frames(&h, 3);
    _ = try p.tmp.dir.statFile(std.testing.io, "a.txt", .{});
    try h.view.editor.run(@import("../../Buffer.zig").local, .undo);
    try frames(&h, 1);
    // a.txt moved alone into a second group, the first active again:
    // deleted, its tab there closes too.
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0}}");
    try frames(&h, 2);
    const groups = @import("../groups.zig");
    groups.activate(&h.view, 0);
    try frames(&h, 2);
    rightClickNode(&h, .treeitem, "a.txt");
    try frames(&h, 2);
    h.clickNode(.menuitem, "Delete");
    try frames(&h, 3);
    h.clickNode(.button, "Move to Trash");
    try frames(&h, 3);
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, "a.txt", .{}));
    try std.testing.expect(nodeOf(&h.ui, .tab, "a.txt") == null);
}
