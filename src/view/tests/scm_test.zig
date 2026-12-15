// SPDX-License-Identifier: MIT

//! The Source Control view (#168): a repository's changes in the side
//! bar, grouped; a file chosen opens; the activity bar's button and its
//! count.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

/// Frames until the status read is in.
fn settle(h: *Harness) !void {
    var n: usize = 0;
    while (h.view.scm.busy() or h.view.scm.stale) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

fn repoFixture(h: *Harness, tmp: *std.testing.TmpDir) !void {
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    h.view.scm.walk_options.global = .{};
    try h.view.setProject(null, root);
}

test "source control: Ctrl+Shift+G shows the changes in the side bar, grouped, in the explorer's place" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the fixture's links
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    try h.w.resize(600, 600, 1);
    h.key(.g, .{ .ctrl = true, .shift = true });
    try h.frame();
    try settle(&h);
    try std.testing.expect(h.view.scm.shown);
    try std.testing.expect(!h.view.explorer.shown);
    // porcelain: A added, MM both, M staged, D staged_deleted staged (4);
    // both, deleted, intent, modified, script, typechange, 3 untracked (9).
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Staged Changes (4)") != null);
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Changes (9)") != null);
    const mod = nodeOf(&h.ui, .treeitem, "modified.txt") orelse return error.TestNoRow;
    try std.testing.expectEqualStrings("Modified", mod.description);
    try std.testing.expectEqual(12, h.view.scm.changed());
    // Ctrl+B: the explorer back in its place.
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.explorer.shown and !h.view.scm.shown);
}

test "source control: a file chosen opens; a save reads the status again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    try h.w.resize(600, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    h.clickNode(.treeitem, "modified.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "modified.txt"));
    // Its changes shown (#24).
    try std.testing.expect(h.view.diff_view.shown);
    h.view.diff_view.shown = false;
    // Saved unchanged: still modified against the index, read again.
    h.view.scm.stale = false;
    _ = h.view.saveNow();
    try std.testing.expect(h.view.scm.stale);
    try h.frame();
    // The read started (a fast one may be in already: a frame can be
    // built twice).
    try std.testing.expect(!h.view.scm.stale);
    try settle(&h);
}

test "source control: with no repository it says so; the activity bar's button between Search and Problems" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.view.activity_bar_shown = true;
    try h.w.resize(600, 400, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    // As a folder in no repository reads (the fixture's is inside
    // swala's own checkout, so the state is set here).
    try settle(&h);
    if (h.view.scm.status) |*r| r.arena.deinit();
    h.view.scm.status = .{ .arena = .init(std.testing.allocator), .no_repo = true };
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "No Git repository") != null);
    const search = nodeOf(&h.ui, .toggle_button, "Search").?;
    const scm = nodeOf(&h.ui, .toggle_button, "Source Control") orelse return error.TestNoButton;
    const problems = nodeOf(&h.ui, .toggle_button, "Problems").?;
    try std.testing.expect(search.bounds.y < scm.bounds.y and scm.bounds.y < problems.bounds.y);
    try std.testing.expect(scm.state.pressed);
    // No repository: no badge.
    try std.testing.expectEqualStrings("", scm.description);
}

test "source control: the activity bar's button counts the changed files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    h.view.activity_bar_shown = true;
    try h.w.resize(600, 400, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    const scm = nodeOf(&h.ui, .toggle_button, "Source Control").?;
    try std.testing.expectEqualStrings("12 changed", scm.description);
}

test "source control: the window's focus back reads the status again" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    h.w.activated = false;
    try h.frame();
    try std.testing.expect(!h.view.scm.stale and !h.view.scm.busy());
    h.w.activated = true;
    try h.frame();
    try std.testing.expect(h.view.scm.busy());
    try settle(&h);
}

fn noWake(_: *anyopaque) void {}

test "source control (#182): closing with a read under way frees it, never touching the job after it's gone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the fixture's links
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    var s: @import("../../scm_panel.zig").SourceControl = .{};
    s.walk_options.global = .{};
    s.stale = true;
    var ctx: u8 = 0;
    s.poll(std.testing.allocator, std.testing.io, root, .{ .ctx = &ctx, .call = noWake });
    // The read ends with no poll taking it: its result is the job's when
    // the window closes.
    const j = s.job orelse return error.TestNoRead;
    var n: usize = 0;
    while (!j.done.load(.acquire)) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    s.deinit();
}
