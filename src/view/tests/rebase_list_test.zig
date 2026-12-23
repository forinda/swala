// SPDX-License-Identifier: MIT

//! The rebase list (#430): a `git-rebase-todo` shown as rows of commits,
//! each command a labelled dropdown; p, r, e, s, f, d and Alt+Up/Down on
//! the selected row; every change an edit of the text (undone as one);
//! the text shown again as written.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

const todo =
    \\pick 1a2b3c4 First change
    \\pick 5d6e7f8 Second change
    \\exec make test
    \\pick 9a8b7c6 Third change
    \\
    \\# Rebase 0000000..9a8b7c6 onto 0000000 (4 commands)
    \\#
    \\# Commands:
    \\# p, pick <commit> = use commit
    \\
;

/// A `git-rebase-todo` with `todo` in the fixture's `.git/rebase-merge/`,
/// shown.
fn setUp(h: *Harness, p: *harness.ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try p.tmp.dir.createDirPath(std.testing.io, ".git/rebase-merge");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/rebase-merge/git-rebase-todo", .data = todo });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/.git/rebase-merge/git-rebase-todo", .{h.view.project.root})));
    try h.w.resize(700, 500, 1);
    try h.frame();
    try h.frame();
}

test "rebase list (#430): a todo opens as a list of its commits, comments hidden; each row read with its command, the dropdown labelled; the keys on the list" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const list = nodeOf(&h.ui, .list, "Rebase todo") orelse return error.TestNoList;
    try std.testing.expect(list.state.focused);
    _ = nodeOf(&h.ui, .list_item, "pick 1a2b3c4 First change") orelse return error.TestNoRow;
    _ = nodeOf(&h.ui, .list_item, "exec make test") orelse return error.TestNoExecRow;
    const dd = nodeOf(&h.ui, .combobox, "Command for 5d6e7f8 Second change") orelse return error.TestNoDropdown;
    try std.testing.expectEqualStrings("pick", dd.value);
    // Comments aren't rows; the text isn't drawn.
    try std.testing.expectEqual(null, harness.nodeWith(&h.ui, .list_item, "Commands"));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .document, "text"));
}

test "rebase list (#430): s on the selected row squashes it, Alt+Down moves it, the text changed as git reads it; Ctrl+Z undoes each; the text shown as written" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.down, .{});
    try h.frame();
    h.key(.s, .{});
    try h.frame();
    try h.frame();
    const squashed = try h.contents();
    defer std.testing.allocator.free(squashed);
    try std.testing.expect(std.mem.startsWith(u8, squashed, "pick 1a2b3c4 First change\nsquash 5d6e7f8 Second change\n"));
    try std.testing.expectEqualStrings("squash", (nodeOf(&h.ui, .combobox, "Command for 5d6e7f8 Second change") orelse return error.TestNoDropdown).value);
    h.key(.down, .{ .alt = true });
    try h.frame();
    try h.frame();
    const moved = try h.contents();
    defer std.testing.allocator.free(moved);
    try std.testing.expect(std.mem.startsWith(u8, moved, "pick 1a2b3c4 First change\nexec make test\nsquash 5d6e7f8 Second change\npick 9a8b7c6"));
    // Still on the moved row: Alt+Up puts it back.
    h.key(.up, .{ .alt = true });
    try h.frame();
    try h.frame();
    try harness.expectContents(&h, squashed);
    // Ctrl+Z on the list: the moves and the squash undone, one each.
    for (0..3) |_| {
        h.key(.z, .{ .ctrl = true });
        try h.frame();
    }
    try h.frame();
    try harness.expectContents(&h, todo);
    // The text as written, then the list again.
    try harness.runJsonForTest(&h.view, "{\"rebase_list_toggle\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .list, "Rebase todo"));
    _ = harness.docNode(&h.ui);
    try harness.runJsonForTest(&h.view, "{\"rebase_list_toggle\": {}}");
    try h.frame();
    _ = nodeOf(&h.ui, .list, "Rebase todo") orelse return error.TestNoListAgain;
}

test "rebase list (#430): a file of another name is its text; a todo past its rows' limit says the rest are in the text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = todo });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{h.view.project.root})));
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .list, "Rebase todo"));
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    for (0..@import("../../rebase_todo.zig").max_rows + 3) |i| try big.print(std.testing.allocator, "pick {x:0>7} c{d}\n", .{ i, i });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "git-rebase-todo", .data = big.items });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/git-rebase-todo", .{h.view.project.root})));
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list, "Rebase todo") orelse return error.TestNoList;
    _ = harness.nodeWith(&h.ui, .label, "the rest in the text") orelse return error.TestNoMoreNote;
}

test "rebase list (#430): a row's dropdown sets its command; a row dragged down lands where it's dropped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.combobox, "Command for 9a8b7c6 Third change");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "drop");
    try h.frame();
    try h.frame();
    const dropped = try h.contents();
    defer std.testing.allocator.free(dropped);
    try std.testing.expect(std.mem.indexOf(u8, dropped, "\ndrop 9a8b7c6 Third change\n") != null);
    // The first row held and dragged below the third.
    const from = nodeOf(&h.ui, .list_item, "pick 1a2b3c4 First change").?.bounds;
    const to = nodeOf(&h.ui, .list_item, "exec make test").?.bounds;
    const x = from.x + from.w - 20;
    h.w.inject(.{ .pointer_motion = .{ .x = x, .y = from.y + from.h / 2 } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = from.y + from.h / 2, .time = 1 } });
    try h.frame();
    var y = from.y + from.h / 2;
    while (y < to.y + to.h - 2) : (y += 8) {
        h.w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
        try h.frame();
    }
    h.w.inject(.{ .pointer_motion = .{ .x = x, .y = to.y + to.h - 2 } });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = to.y + to.h - 2, .time = 2 } });
    try h.frame();
    try h.frame();
    const moved = try h.contents();
    defer std.testing.allocator.free(moved);
    try std.testing.expect(std.mem.startsWith(u8, moved, "pick 5d6e7f8 Second change\nexec make test\npick 1a2b3c4 First change\ndrop 9a8b7c6"));
}
