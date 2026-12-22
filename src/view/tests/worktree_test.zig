// SPDX-License-Identifier: MIT

//! Worktrees (#444): Source Control's Worktrees section, Switch
//! Worktree… in the palette, opening one, and the status bar's
//! "(worktree)", on a repository with linked, detached, locked and gone
//! worktrees made by git.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;
const worktree = @import("../../git/worktree.zig");

const Rig = struct {
    h: Harness,
    p: harness.ProjectFixture,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    open_buf: [std.fs.max_path_bytes]u8,

    /// The repository's worktrees, `from` (a worktree's folder name)
    /// open.
    fn init(r: *Rig, from: []const u8) !void {
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.root_buf)];
        worktree.writeWorktreeRepo(r.root) catch |e| return if (e == error.FileNotFound or e == error.SkipZigTest) error.SkipZigTest else e;
        r.h.view.scm.walk_options.global = .{};
        try r.h.view.setProject(null, try std.fmt.bufPrint(&r.open_buf, "{s}/{s}", .{ r.root, from }));
        r.h.view.status_bar_shown = true;
        try r.h.w.resize(1200, 700, 1);
        try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}");
        try r.settle();
    }

    fn deinit(r: *Rig) void {
        r.tmp.cleanup();
        r.p.deinit();
        r.h.deinit();
    }

    fn settle(r: *Rig) !void {
        var n: usize = 0;
        try r.h.frame();
        while (r.h.view.scm.busy() or r.h.view.scm.stale) : (n += 1) {
            if (n > 20000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try r.h.frame();
        }
        try r.h.frame();
    }
};

test "worktrees (#444): Source Control lists them by folder and branch, the current one marked, a gone one said" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("linked");
    defer r.deinit();
    _ = nodeOf(&r.h.ui, .treeitem, "Worktrees 5") orelse return error.TestNoGroup;
    const linked = nodeOf(&r.h.ui, .treeitem, "linked") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.startsWith(u8, linked.description, "Branch feat, current"));
    const main = nodeOf(&r.h.ui, .treeitem, "main") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.startsWith(u8, main.description, "Branch main, main worktree"));
    const det = nodeOf(&r.h.ui, .treeitem, "det") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.startsWith(u8, det.description, "Detached at "));
    const locked = nodeOf(&r.h.ui, .treeitem, "locked") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.indexOf(u8, locked.description, "locked: on a USB disk") != null);
    const gone = nodeOf(&r.h.ui, .treeitem, "gone") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.indexOf(u8, gone.description, "folder gone") != null);
    // A gone one can't be opened: said, nothing changes.
    r.h.clickNode(.treeitem, "gone");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "can't be opened") != null);
    try std.testing.expect(std.mem.endsWith(u8, r.h.view.project.root, "/linked"));
    // Another opens its folder as the project.
    r.h.clickNode(.treeitem, "main");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(std.mem.endsWith(u8, r.h.view.project.root, "/main"));
}

test "worktrees (#444 review): a worktree is opened by its real path, never one with .. in it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("linked");
    defer r.deinit();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try @import("../worktrees.zig").choose(&r.h.view, try std.fmt.bufPrint(&pb, "{s}/linked/../det", .{r.root}), false, false);
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.project.root, "..") == null);
    try std.testing.expect(std.mem.endsWith(u8, r.h.view.project.root, "/det"));
    // A folder that isn't there: said, nothing opened.
    try @import("../worktrees.zig").choose(&r.h.view, try std.fmt.bufPrint(&pb, "{s}/nowhere", .{r.root}), false, false);
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(std.mem.endsWith(u8, r.h.view.project.root, "/det"));
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "can't be opened") != null);
}

test "worktrees (#444): no section with one worktree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("main");
    defer r.deinit();
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    const main = try std.fmt.bufPrint(&mb, "{s}/main", .{r.root});
    for ([_][]const u8{ "../linked", "../det", "../locked" }) |w| {
        const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "worktree", "remove", "--force", "--force", w }, .cwd = .{ .path = main } });
        std.testing.allocator.free(res.stdout);
        std.testing.allocator.free(res.stderr);
    }
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "worktree", "prune" }, .cwd = .{ .path = main } });
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    r.h.view.scm.stale = true;
    try r.settle();
    try std.testing.expect(nodeWith(&r.h.ui, .treeitem, "Worktrees") == null);
}

test "worktrees (#444): Switch Worktree… lists them in the palette; one chosen opens its folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("main");
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"switch_worktree\": {}}");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.palette_open);
    _ = nodeOf(&r.h.ui, .label, "main (current)") orelse return error.TestNoItem;
    _ = nodeOf(&r.h.ui, .label, "linked") orelse return error.TestNoItem;
    r.h.w.inject(.{ .text = .init("det") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(std.mem.endsWith(u8, r.h.view.project.root, "/det"));
}

test "worktrees (#478 review): the palette takes the text typed in the shortcut's frame, not the text" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("main");
    defer r.deinit();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    _ = try r.h.view.openFile(try std.fmt.bufPrint(&pb, "{s}/main/a.txt", .{r.root}));
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    try r.h.frame();
    const before = try r.h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(before);
    try r.h.view.keymap.bind("ctrl+alt+w", .switch_worktree);
    // The shortcut and text in one frame.
    r.h.key(.w, .{ .ctrl = true, .alt = true });
    r.h.w.inject(.{ .text = .init("det") });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.palette_open);
    try std.testing.expectEqualStrings("det", r.h.view.palette_query.items);
    const after = try r.h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "worktrees (#444): the status bar's branch says (worktree) in a linked one, naming the main one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("linked");
    defer r.deinit();
    const b = nodeOf(&r.h.ui, .button, "feat (worktree)") orelse return error.TestNoBranch;
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    const want = try std.fmt.bufPrint(&mb, "Branch feat, in a linked worktree of {s}/main", .{r.root});
    try std.testing.expectEqualStrings(want, b.description);
    var r2: Rig = undefined;
    try r2.init("main");
    defer r2.deinit();
    _ = nodeOf(&r2.h.ui, .button, "main") orelse return error.TestNoBranch;
}
