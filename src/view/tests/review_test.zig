// SPDX-License-Identifier: MIT

//! Review Changes (#156): every changed file's changes against HEAD in
//! one list, a header per file; Enter on a line opens the file there;
//! Ctrl+Alt+Z reverts a change in its file (opened, unsaved).

const std = @import("std");
const builtin = @import("builtin");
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
