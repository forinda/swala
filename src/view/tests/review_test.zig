// SPDX-License-Identifier: MIT

//! Review Changes (#156): every changed file's changes against HEAD in
//! one list, a header per file; Enter on a line opens the file there;
//! Ctrl+Alt+Z reverts a change in its file (opened, unsaved).

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

fn settle(h: *Harness) !void {
    var n: usize = 0;
    try h.frame();
    while (h.view.scm.busy() or h.view.scm.stale or h.view.review.busy() or h.view.review.stale) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

fn open(h: *Harness, p: *harness.ProjectFixture, tmp: *std.testing.TmpDir) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    h.view.scm.walk_options.global = .{};
    try h.view.setProject(null, root);
    try h.w.resize(700, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"review_changes\": {}}");
    try settle(h);
}

test "review (#156): every changed file with its changes against HEAD, a header each; added, deleted and untracked files whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the fixture's links
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    _ = nodeOf(&h.ui, .list, "Changes since HEAD in the repository") orelse return error.TestNoList;
    _ = nodeOf(&h.ui, .list_item, "modified.txt: 1 added, 1 removed") orelse return error.TestNoHeader;
    _ = nodeOf(&h.ui, .list_item, "deleted.txt: 1 removed") orelse return error.TestNoHeader;
    _ = nodeOf(&h.ui, .list_item, "untracked.txt: 1 added") orelse return error.TestNoHeader;
    _ = nodeOf(&h.ui, .list_item, "Line 1 removed: old") orelse return error.TestNoRow;
    // A change of mode alone, a symbolic link: no lines to show.
    try std.testing.expectEqual(null, harness.nodeWith(&h.ui, .list_item, "script.sh"));
    try std.testing.expectEqual(null, harness.nodeWith(&h.ui, .list_item, "typechange"));
}

test "review (#156): Enter on a line opens its file there; Ctrl+Alt+Z on a change reverts it in its file, unsaved" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.list_item, "modified.txt: 1 added, 1 removed");
    try h.frame();
    h.key(.down, .{});
    h.key(.down, .{});
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.review.shown);
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "/modified.txt"));
    // Back to the review: the change reverted from there.
    try harness.runJsonForTest(&h.view, "{\"review_changes\": {}}");
    try settle(&h);
    h.clickNode(.list_item, "modified.txt: 1 added, 1 removed");
    try h.frame();
    h.key(.down, .{});
    try h.frame(); // the row chosen before the key acts on it
    h.key(.z, .{ .ctrl = true, .alt = true });
    try h.frame();
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("old\n", got);
    try std.testing.expect(h.view.document.?.modified());
    const disk = try tmp.dir.readFileAlloc(std.testing.io, "modified.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(disk);
    try std.testing.expectEqualStrings("new\n", disk);
    // Read again: the file no longer listed.
    try settle(&h);
    try std.testing.expectEqual(null, harness.nodeWith(&h.ui, .list_item, "modified.txt"));
}

test "review (#156): its page is filled, so the text drawn there before doesn't show through" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.w.resize(700, 600, 1);
    var k: usize = 0;
    while (k < 40) : (k += 1) try h.view.run(.{ .insert = .{ .text = "\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" } });
    try h.frame();
    try h.frame();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try std.testing.expect(h.view.review.shown);
    const bmp = h.w.bitmap();
    const back = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    // Below the rows, where the text's lines were: the background only.
    const list = nodeOf(&h.ui, .list, "Changes since HEAD in the repository").?.bounds;
    var end: f32 = list.y;
    for (h.ui.semantics) |n| if (n.role == .list_item) {
        end = @max(end, n.bounds.y + n.bounds.h);
    };
    try std.testing.expect(end + 40 < list.y + list.h);
    var y: i32 = @intFromFloat(end + 4);
    while (y < @as(i32, @intFromFloat(list.y + list.h - 4))) : (y += 1) {
        var x: i32 = @intFromFloat(list.x);
        while (x < 650) : (x += 1) try std.testing.expectEqual(back, bmp.get(x, y));
    }
}

test "review (#202): Ctrl+Alt+A stages the selected change, the header says so; Ctrl+Alt+Shift+A unstages it; Ctrl+K Alt+A a whole file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.list_item, "modified.txt: 1 added, 1 removed");
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    h.key(.a, .{ .ctrl = true, .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Staged a change in modified.txt.", h.view.notice.text());
    try settle(&h);
    _ = nodeOf(&h.ui, .list_item, "modified.txt: 1 added, 1 removed; 1 of 1 staged") orelse return error.TestNotStaged;
    // Again: nothing left to stage there.
    h.clickNode(.list_item, "modified.txt: 1 added, 1 removed; 1 of 1 staged");
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    h.key(.a, .{ .ctrl = true, .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Nothing to stage here: the change is staged already.", h.view.notice.text());
    h.key(.a, .{ .ctrl = true, .alt = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("Unstaged a change in modified.txt.", h.view.notice.text());
    try settle(&h);
    _ = nodeOf(&h.ui, .list_item, "modified.txt: 1 added, 1 removed") orelse return error.TestStillStaged;
    // The untracked file whole: Ctrl+K Alt+A on its header.
    h.clickNode(.list_item, "untracked.txt: 1 added");
    try h.frame();
    h.key(.k, .{ .ctrl = true });
    h.key(.a, .{ .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Staged untracked.txt.", h.view.notice.text());
    try settle(&h);
    _ = nodeOf(&h.ui, .list_item, "untracked.txt: 1 added; 1 of 1 staged") orelse return error.TestNotStaged;
}

test "review (#202): a file with unsaved edits isn't staged; the window says to save it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/modified.txt", .{root});
    defer std.testing.allocator.free(path);
    try std.testing.expect(try h.view.openFile(path));
    try h.view.run(.{ .insert = .{ .text = "x" } });
    try harness.runJsonForTest(&h.view, "{\"review_changes\": {}}");
    try settle(&h);
    h.clickNode(.list_item, "modified.txt: 1 added, 1 removed");
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    h.key(.a, .{ .ctrl = true, .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Save modified.txt first: what's staged is the file as saved.", h.view.notice.text());
}

test "staging (#202): in the text, the change at the caret's line staged and unstaged; the whole file too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.review.shown = false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/modified.txt", .{root});
    defer std.testing.allocator.free(path);
    try std.testing.expect(try h.view.openFile(path));
    try h.frame();
    h.key(.a, .{ .ctrl = true, .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Staged a change in modified.txt.", h.view.notice.text());
    h.key(.a, .{ .ctrl = true, .alt = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("Unstaged a change in modified.txt.", h.view.notice.text());
    // A line with no change: nothing there.
    try harness.runJsonForTest(&h.view, "{\"stage_file\": {}}");
    try h.frame();
    try std.testing.expectEqualStrings("Staged modified.txt.", h.view.notice.text());
    try harness.runJsonForTest(&h.view, "{\"unstage_file\": {}}");
    try h.frame();
    try std.testing.expectEqualStrings("Unstaged modified.txt.", h.view.notice.text());
}

test "review (#298 review): the window's focus back reads the index again, so a change staged outside swala shows staged" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    _ = nodeOf(&h.ui, .list_item, "modified.txt: 1 added, 1 removed") orelse return error.TestNoFile;
    h.w.activated = false;
    try h.frame();
    // Staged by another program while swala was away.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/modified.txt", .{h.view.project.root});
    var c = (try @import("../../staging.zig").Ctx.open(std.testing.allocator, std.testing.io, path)).?;
    defer c.deinit();
    try @import("../../staging.zig").stageFile(&c);
    h.w.activated = true;
    try settle(&h);
    _ = nodeOf(&h.ui, .list_item, "modified.txt: 1 added, 1 removed; 1 of 1 staged") orelse return error.TestNotStaged;
}

/// Narrow bars in the accent color drawn in a 700×600 frame of `h`.
fn stagedBars(h: *Harness) !usize {
    var f = try h.ui.begin(700, 600, 1);
    defer f.end() catch {};
    try h.view.build(&f);
    var buf: [256]zui.DrawList.Rect = undefined;
    var n: usize = 0;
    for (harness.rectsOf(&f, f.theme.colors.accent, &buf)) |r| n += @intFromBool(r.w <= 4 and r.h > 4);
    return n;
}

test "review (#298 review): a staged change is marked where it's seen, not only for a screen reader" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const before = try stagedBars(&h);
    try h.frame();
    h.clickNode(.list_item, "modified.txt: 1 added, 1 removed");
    try h.frame();
    h.key(.down, .{});
    try h.frame();
    h.key(.a, .{ .ctrl = true, .alt = true });
    try h.frame();
    try settle(&h);
    // The change's two lines (one removed, one added), a bar each.
    try std.testing.expectEqual(before + 2, try stagedBars(&h));
}

test "staging (#332 review): the caret on a line with no change stages nothing, not a deletion just below it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try open(&h, &p, &tmp);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.review.shown = false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    // HEAD and the index a b Y c; saved a b c.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "del.txt", .data = "a\nb\nY\nc\n" });
    for ([_][]const []const u8{ &.{ "add", "del.txt" }, &.{ "commit", "-q", "-m", "del" } }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(std.testing.allocator);
        try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t" });
        try argv.appendSlice(std.testing.allocator, args);
        const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } }) catch return error.SkipZigTest;
        std.testing.allocator.free(res.stdout);
        std.testing.allocator.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) return error.SkipZigTest;
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "del.txt", .data = "a\nb\nc\n" });
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/del.txt", .{root});
    defer std.testing.allocator.free(path);
    try std.testing.expect(try h.view.openFile(path));
    try h.frame();
    // The caret on b (line 1): unchanged.
    h.key(.down, .{});
    try h.frame();
    h.key(.a, .{ .ctrl = true, .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Nothing to stage here: the change is staged already.", h.view.notice.text());
}
