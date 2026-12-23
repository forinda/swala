// SPDX-License-Identifier: MIT

//! Changes against HEAD in the gutter (#23): added, changed and deleted
//! lines as change bars, updated after each edit off the frame thread;
//! Alt+F5 and Shift+Alt+F5 go to the next and previous change; a bar
//! clicked (or `show_change`) says what the lines were.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

/// Frames until the diff under way is in.
fn settle(h: *Harness) !void {
    var n: usize = 0;
    try h.frame();
    while (h.view.git_marks.busy() or !h.view.git_marks.current(h.view.editor.buffer.changes)) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

/// The status fixture's repository, its same.txt ("same\n" in HEAD)
/// shown.
fn setUp(h: *Harness, p: *harness.ProjectFixture, tmp: *std.testing.TmpDir, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/same.txt", .{root})));
    errdefer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(600, 400, 1);
    try settle(h);
}

test "git marks (#23): typed lines show as added, an edited one as changed, a removed one as deleted; HEAD's text unchanged has none" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the fixture's links
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try std.testing.expectEqual(0, h.view.git_marks.hunks.len);
    try h.view.run(.{ .select = .{ .tail = 5, .head = 5 } });
    try h.view.run(.{ .insert = .{ .text = "more\nlines\n" } });
    try settle(&h);
    _ = nodeOf(&h.ui, .button, "Added lines 2 to 3") orelse return error.TestNoMark;
    // Back to HEAD's text: no marks.
    try h.view.run(.{ .select = .{ .tail = 5, .head = 16 } });
    try h.view.run(.{ .insert = .{ .text = "" } });
    try settle(&h);
    try std.testing.expectEqual(0, h.view.git_marks.hunks.len);
    try h.view.run(.{ .select = .{ .tail = 0, .head = 4 } });
    try h.view.run(.{ .insert = .{ .text = "SAME" } });
    try settle(&h);
    _ = nodeOf(&h.ui, .button, "Changed line 1") orelse return error.TestNoMark;
    try h.view.run(.{ .select = .{ .tail = 0, .head = 5 } });
    try h.view.run(.{ .insert = .{ .text = "" } });
    try settle(&h);
    _ = nodeOf(&h.ui, .button, "Deleted line above line 1") orelse return error.TestNoMark;
}

test "git marks (#23): Alt+F5 goes to the next change, Shift+Alt+F5 the one before; show_change says what the lines were" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // "a\nsame\nb\n": lines 1 and 3 added.
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try h.view.run(.{ .insert = .{ .text = "a\n" } });
    try h.view.run(.{ .select = .{ .tail = 7, .head = 7 } });
    try h.view.run(.{ .insert = .{ .text = "b\n" } });
    try settle(&h);
    // From a change's own line: the next one, not itself.
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    h.key(.f5, .{ .alt = true });
    try h.frame();
    try std.testing.expectEqual(7, h.view.editor.buffer.text.lineStartAt(h.caret()));
    h.key(.f5, .{ .alt = true, .shift = true });
    try h.frame();
    try std.testing.expectEqual(0, h.caret());
    // Line 1 changed: its bar says it was "same".
    try h.view.run(.{ .select = .{ .tail = 0, .head = 9 } });
    try h.view.run(.{ .insert = .{ .text = "x\n" } });
    try settle(&h);
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    @import("../input.zig").showChange(&h.view);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "was: same") != null);
}

test "git marks (#419): a change bar opens HEAD's lines in place under the change's first line; the text moves down; Roll back, Escape, an edit close it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // "same" became "one\ntwo".
    try h.view.run(.{ .select = .{ .tail = 0, .head = 5 } });
    try h.view.run(.{ .insert = .{ .text = "one\ntwo\n" } });
    try settle(&h);
    const line_h = h.view.geometry.line_h;
    const y_before = h.view.geometry.y(1);
    h.clickNode(.button, "Changed lines 1 to 2");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
    _ = nodeOf(&h.ui, .region, "Change 1 of 1") orelse return error.TestNoBlock;
    _ = nodeOf(&h.ui, .label, "Change 1 of 1 · 1 line from the last commit, replaced by 2") orelse return error.TestNoHeader;
    _ = nodeOf(&h.ui, .label, "− same") orelse return error.TestNoOldLine;
    for ([_][]const u8{ "Previous change", "Next change", "Roll back", "Stage", "Open diff", "Hide the old lines" }) |name|
        _ = nodeOf(&h.ui, .button, name) orelse return error.TestNoButton;
    // The tab row counts the file's changes.
    _ = nodeOf(&h.ui, .label, "1 change since the last commit") orelse return error.TestNoCount;
    // Line 2 moved down past the block; a click there lands on it.
    try std.testing.expect(h.view.geometry.y(1) >= y_before + 2 * line_h);
    h.click(h.at(1, 0));
    try h.frame();
    try std.testing.expectEqual(1, h.view.editor.buffer.text.lineOf(h.caret()).?);
    // Escape closes it.
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .region, "Change 1 of 1"));
    try std.testing.expectEqual(y_before, h.view.geometry.y(1));
    // An edit in the change closes it too.
    @import("../input.zig").showChange(&h.view);
    try h.frame();
    _ = nodeOf(&h.ui, .region, "Change 1 of 1") orelse return error.TestNoBlockAgain;
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try h.view.run(.{ .insert = .{ .text = "z" } });
    try settle(&h);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .region, "Change 1 of 1"));
    // Roll back from the block: HEAD's text.
    @import("../input.zig").showChange(&h.view);
    try h.frame();
    h.clickNode(.button, "Roll back");
    try h.frame();
    try settle(&h);
    try std.testing.expectEqual(0, h.view.git_marks.hunks.len);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .region, "Change 1 of 1"));
}

test "git marks (#419): Next and Previous move the block between changes; an added change says how many lines" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // "a\nsame\nb\n": two changes, lines added.
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try h.view.run(.{ .insert = .{ .text = "a\n" } });
    try h.view.run(.{ .select = .{ .tail = 7, .head = 7 } });
    try h.view.run(.{ .insert = .{ .text = "b\n" } });
    try settle(&h);
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    @import("../input.zig").showChange(&h.view);
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Change 1 of 2 · 1 line added") orelse return error.TestNoHeader;
    _ = nodeOf(&h.ui, .label, "2 changes since the last commit") orelse return error.TestNoCount;
    h.clickNode(.button, "Next change");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .region, "Change 2 of 2") orelse return error.TestNoNext;
    try std.testing.expectEqual(2, h.view.editor.buffer.text.lineOf(h.caret()).?);
    h.clickNode(.button, "Previous change");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .region, "Change 1 of 2") orelse return error.TestNoPrevious;
    h.clickNode(.button, "Hide the old lines");
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .region, "Change 1 of 2"));
}

test "git marks (#470): a group's change block stays its own while another group is used, and shows only in its column" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(900, 400, 1);
    try h.view.run(.{ .select = .{ .tail = 0, .head = 5 } });
    try h.view.run(.{ .insert = .{ .text = "one\ntwo\n" } });
    try settle(&h);
    // Split: the second group, made active, shows another file.
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&other_buf, "{s}/untracked.txt", .{root})));
    try settle(&h);
    // The first group's block, opened there.
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(0, h.view.group);
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    @import("../input.zig").showChange(&h.view);
    try h.frame();
    const block = nodeOf(&h.ui, .region, "Change 1 of 1") orelse return error.TestNoBlock;
    // The second group used: the first's block kept, in its column.
    h.key(.@"2", .{ .ctrl = true });
    for (0..3) |_| try h.frame();
    try std.testing.expectEqual(1, h.view.group);
    const kept = nodeOf(&h.ui, .region, "Change 1 of 1") orelse return error.TestBlockClosed;
    try std.testing.expectEqual(block.bounds.x, kept.bounds.x);
    try std.testing.expectEqual(null, h.view.change_block); // the active group's: none
}

test "git marks (#470 review): Open diff on an inactive group's change block shows that group's file's diff" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(900, 400, 1);
    try h.view.run(.{ .select = .{ .tail = 0, .head = 5 } });
    try h.view.run(.{ .insert = .{ .text = "one\ntwo\n" } });
    try settle(&h);
    const first = h.view.document.?;
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&other_buf, "{s}/untracked.txt", .{root})));
    try settle(&h);
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    @import("../input.zig").showChange(&h.view);
    try h.frame();
    h.key(.@"2", .{ .ctrl = true });
    for (0..3) |_| try h.frame();
    try std.testing.expectEqual(1, h.view.group);
    // Open diff in the first group's block: its file's diff, its group active.
    h.clickNode(.button, "Open diff");
    for (0..2) |_| try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    try std.testing.expectEqual(0, h.view.group);
    try std.testing.expectEqual(first, h.view.document.?);
}
