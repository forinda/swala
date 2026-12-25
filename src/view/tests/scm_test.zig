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

/// Clicks a group header's start (its name), not its buttons.
fn clickStart(h: *Harness, label: []const u8) void {
    const b = nodeOf(&h.ui, .treeitem, label).?.bounds;
    h.click(.{ .x = b.x + 30, .y = b.y + b.h / 2 });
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
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Staged 4") != null);
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Unstaged 9") != null);
    const mod = nodeOf(&h.ui, .treeitem, "modified.txt") orelse return error.TestNoRow;
    try std.testing.expectEqualStrings("Modified, 1 added, 1 removed", mod.description);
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

test "source control (#489): a double click or Alt+Enter on a row opens the file without its diff" {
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
    // A double click: the first press opens the diff, the second the text.
    const b = (nodeOf(&h.ui, .treeitem, "modified.txt") orelse return error.TestNoRow).bounds;
    h.clickAt(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 }, 5000);
    try h.frame();
    h.clickAt(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 }, 5100);
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "modified.txt"));
    try std.testing.expect(!h.view.diff_view.shown);
    // The keys on the text (#489 review): typing lands there.
    const before = h.view.editor.buffer.len();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expectEqual(before + 1, h.view.editor.buffer.len());
    try harness.runJsonForTest(&h.view, "{\"undo\": {}}");
    try h.frame();
    // Alt+Enter on the selected row: the text, no diff. A click well
    // after shows the diff again, the keys on the list.
    h.clickAt(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 }, 9000);
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    // The keys back on the list (Shift+F6 from the diff's rows).
    h.key(.f6, .{ .shift = true });
    try h.frame();
    try std.testing.expect(h.ui.input.focused == h.view.scm.list_id);
    h.key(.enter, .{ .alt = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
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

test "source control (#504): the status is read when a folder opens, Source Control never shown" {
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
    h.view.scm_on_open = true;
    try h.w.resize(600, 400, 1);
    try h.frame();
    try settle(&h);
    try std.testing.expect(!h.view.scm.shown);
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

test "source control (#420): each row counts its lines; the groups are Staged and Unstaged and fold" {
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
    try h.w.resize(1200, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    _ = nodeOf(&h.ui, .treeitem, "Staged 4") orelse return error.TestNoStaged;
    _ = nodeOf(&h.ui, .treeitem, "Unstaged 9") orelse return error.TestNoUnstaged;
    // "old" became "new": a line added, one removed.
    const mod = nodeOf(&h.ui, .treeitem, "modified.txt") orelse return error.TestNoRow;
    try std.testing.expectEqualStrings("Modified, 1 added, 1 removed", mod.description);
    const un = nodeOf(&h.ui, .treeitem, "untracked.txt") orelse return error.TestNoUntracked;
    try std.testing.expectEqualStrings("Untracked, 1 added", un.description);
    // A group folds: its files go, the other's stay.
    clickStart(&h, "Unstaged 9");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .treeitem, "modified.txt"));
    _ = nodeOf(&h.ui, .treeitem, "staged.txt") orelse return error.TestStagedGone;
    clickStart(&h, "Unstaged 9");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .treeitem, "modified.txt") orelse return error.TestNotBack;
}

test "source control (#420): Stage and Unstage on a row, Stage all and Unstage all on a group" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    try h.w.resize(1200, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    // The row's buttons show while the pointer is on it.
    h.hoverNode(.treeitem, "modified.txt");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Roll back modified.txt") orelse return error.TestNoRollBack;
    h.clickNode(.button, "Stage modified.txt");
    try h.frame();
    h.view.scm.stale = true;
    try settle(&h);
    _ = nodeOf(&h.ui, .treeitem, "Staged 5") orelse return error.TestNotStaged;
    _ = nodeOf(&h.ui, .treeitem, "Unstaged 8") orelse return error.TestStillUnstaged;
    // Unstage it from Staged.
    h.hoverNode(.treeitem, "modified.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Unstage modified.txt");
    try h.frame();
    try settle(&h);
    _ = nodeOf(&h.ui, .treeitem, "Staged 4") orelse return error.TestNotUnstaged;
    // Stage all, then Unstage all: nothing staged (HEAD's text in the index).
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    h.clickNode(.button, "Stage all");
    try h.frame();
    try settle(&h);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .treeitem, "Unstaged 9"));
    // All but the link git saw replace a file (a type change), which
    // isn't a regular file: said.
    _ = nodeOf(&h.ui, .treeitem, "Staged 11") orelse return error.TestNotAllStaged;
    _ = nodeOf(&h.ui, .treeitem, "Unstaged 1") orelse return error.TestNotLeft;
    try std.testing.expectEqualStrings("Staged 8 files; typechange couldn't be.", h.view.notice.text());
    h.clickNode(.button, "Unstage all");
    try h.frame();
    try settle(&h);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .treeitem, "Staged 11"));
}

test "source control (#420): Roll back asks first; on a changed file it brings the index's text back, on an untracked file it deletes it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    try h.w.resize(1200, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    h.hoverNode(.treeitem, "modified.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Roll back modified.txt");
    try h.frame();
    try h.frame();
    // Asked: Cancel leaves it.
    _ = nodeOf(&h.ui, .dialog, "Roll Back Changes?") orelse return error.TestNotAsked;
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("new\n", try tmp.dir.readFile(std.testing.io, "modified.txt", &buf));
    h.hoverNode(.treeitem, "modified.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Roll back modified.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Roll Back");
    try h.frame();
    try settle(&h);
    try std.testing.expectEqualStrings("old\n", try tmp.dir.readFile(std.testing.io, "modified.txt", &buf));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .treeitem, "modified.txt"));
    // An untracked file: deleted.
    h.hoverNode(.treeitem, "untracked.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Roll back untracked.txt");
    try h.frame();
    try h.frame();
    _ = harness.nodeWith(&h.ui, .label, "deleted") orelse return error.TestNotSaidDeleted;
    h.clickNode(.button, "Delete");
    try h.frame();
    try settle(&h);
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFile(std.testing.io, "untracked.txt", &buf));
}

test "source control (#420): a FIFO and a file past max_counted aren't read for counts; a roll back doesn't write through a link" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    // modified.txt (tracked) a FIFO: reading it would wait for a writer
    // forever.
    try tmp.dir.deleteFile(std.testing.io, "modified.txt");
    var fifo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fifo_buf, "{s}/modified.txt", .{root}, 0);
    try std.testing.expectEqual(0, std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o644, 0));
    // A big untracked file: not counted.
    const big = try std.testing.allocator.alloc(u8, @import("../../scm_panel.zig").SourceControl.max_counted + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big.txt", .data = big });
    h.view.scm.walk_options.global = .{};
    try h.view.setProject(null, root);
    try h.w.resize(1200, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    const fi = nodeOf(&h.ui, .treeitem, "modified.txt") orelse return error.TestNoFifo;
    try std.testing.expect(std.mem.indexOf(u8, fi.description, "added") == null);
    const b = nodeOf(&h.ui, .treeitem, "big.txt") orelse return error.TestNoBig;
    try std.testing.expectEqualStrings("Untracked", b.description);
    // staged.txt (a file in git's index) made a link to a file outside
    // the work tree. Rolled back, the link is replaced by the file; the
    // file outside isn't written through it.
    var out = std.testing.tmpDir(.{});
    defer out.cleanup();
    try out.dir.writeFile(std.testing.io, .{ .sub_path = "precious", .data = "mine\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside = try std.fmt.bufPrint(&out_buf, "{s}/precious", .{dir_buf[0..try out.dir.realPathFile(std.testing.io, ".", &dir_buf)]});
    try tmp.dir.deleteFile(std.testing.io, "staged.txt");
    try tmp.dir.symLink(std.testing.io, outside, "staged.txt", .{});
    h.view.scm.stale = true;
    try settle(&h);
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    h.view.scm.folded[0] = true; // Staged folded: the Unstaged row is the one
    try h.frame();
    try h.frame();
    h.hoverNode(.treeitem, "staged.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Roll back staged.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Roll Back");
    try h.frame();
    var rb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("mine\n", try out.dir.readFile(std.testing.io, "precious", &rb));
    const st = try tmp.dir.statFile(std.testing.io, "staged.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, st.kind);
}

fn gitOut(root: []const u8, args: []const []const u8) ![]u8 {
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = args, .cwd = .{ .path = root } });
    std.testing.allocator.free(res.stderr);
    return res.stdout;
}

fn gitIn(root: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t" });
    try argv.appendSlice(std.testing.allocator, args);
    const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
}

test "source control (#469): a roll back makes a link a link, an open file executable as the index has it, finds an open file that's gone; keeps a file staged since, and one of another repository" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const actions = @import("../scm_actions.zig");
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    // The view shows the harness's text again before the files go.
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    // The tracked link made a file: back as the link.
    try tmp.dir.deleteFile(std.testing.io, "link");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "link", .data = "x\n" });
    try std.testing.expect(try actions.rollBack(&h.view, try std.fmt.bufPrint(&pb, "{s}/link", .{root}), "link", 'T') == .done);
    var lb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("target.txt", lb[0..try tmp.dir.readLink(std.testing.io, "link", &lb)]);
    // The script, executable in the index, open, edited on disk without
    // its bit: back with it.
    try gitIn(root, &.{ "update-index", "--chmod=+x", "script.sh" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "script.sh", .data = "echo changed\n", .flags = .{ .permissions = .fromMode(0o644) } });
    try tmp.dir.setFilePermissions(std.testing.io, "script.sh", .fromMode(0o644), .{});
    const script = try std.fmt.bufPrint(&pb, "{s}/script.sh", .{root});
    _ = try h.view.openFile(script);
    try std.testing.expect(try actions.rollBack(&h.view, script, "script.sh", 'M') == .done);
    const st = try tmp.dir.statFile(std.testing.io, "script.sh", .{});
    try std.testing.expect(st.permissions.toMode() & 0o111 != 0);
    // An open file deleted: its document takes the text back, and saves
    // after without "changed on disk".
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const same = try std.fmt.bufPrint(&sb, "{s}/same.txt", .{root});
    _ = try h.view.openFile(same);
    const doc = &h.view.files.?.find(same).?.doc;
    try tmp.dir.deleteFile(std.testing.io, "same.txt");
    try std.testing.expect(try actions.rollBack(&h.view, same, "same.txt", 'D') == .done);
    try doc.editor.buffer.edit(@import("../../Buffer.zig").local, &.{.{ .from = 0, .to = 0, .text = "more " }});
    try doc.save();
    // An untracked file staged since it was listed: not deleted.
    try gitIn(root, &.{ "add", "untracked.txt" });
    try std.testing.expect(try actions.rollBack(&h.view, try std.fmt.bufPrint(&pb, "{s}/untracked.txt", .{root}), "untracked.txt", 'U') != .done);
    _ = try tmp.dir.statFile(std.testing.io, "untracked.txt", .{});
    // A file of a repository not the folder open's: left alone.
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const oroot = ob[0..try other.dir.realPathFile(std.testing.io, ".", &ob)];
    try gitIn(oroot, &.{ "init", "-q" });
    try other.dir.writeFile(std.testing.io, .{ .sub_path = "u.txt", .data = "keep\n" });
    try std.testing.expect(try actions.rollBack(&h.view, try std.fmt.bufPrint(&pb, "{s}/u.txt", .{oroot}), "u.txt", 'U') != .done);
    _ = try other.dir.statFile(std.testing.io, "u.txt", .{});
}

test "source control (#469): another folder opened drops the old one's rows, and a read made for it" {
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
    try h.w.resize(1200, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    try std.testing.expect(h.view.scm.rows().len > 0);
    // A read under way for the old folder, then the switch.
    h.view.scm.stale = true;
    try h.frame();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.setProject(null, ob[0..try other.dir.realPathFile(std.testing.io, ".", &ob)]);
    try std.testing.expectEqual(0, h.view.scm.rows().len);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    // The rows are the new folder's (its repository, if any), never the
    // fixture's.
    for (h.view.scm.rows()) |r| try std.testing.expect(std.mem.indexOf(u8, r.full, "untracked.txt") == null);
}

test "source control (#469): a row's folder made a link to another folder in the repository: roll back and stage refused, the other file untouched" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const actions = @import("../scm_actions.zig");
    const stage = @import("../stage.zig");
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    try tmp.dir.createDirPath(std.testing.io, "a");
    try tmp.dir.createDirPath(std.testing.io, "b");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a/f.txt", .data = "a\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b/f.txt", .data = "b\n" });
    try gitIn(root, &.{ "add", "a", "b" });
    try gitIn(root, &.{ "commit", "-q", "-m", "ab" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b/f.txt", .data = "b edited\n" });
    // The row listed a/f.txt; then a became a link to b.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a/f.txt", .data = "a edited\n" });
    try tmp.dir.deleteTree(std.testing.io, "a");
    try tmp.dir.symLink(std.testing.io, "b", "a", .{});
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const full = try std.fmt.bufPrint(&pb, "{s}/a/f.txt", .{root});
    try std.testing.expect(try actions.rollBack(&h.view, full, "a/f.txt", 'M') != .done);
    try std.testing.expect(!try stage.stageQuiet(&h.view, full, "a/f.txt", true));
    const b = try tmp.dir.readFileAlloc(std.testing.io, "b/f.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("b edited\n", b);
    const staged = try gitOut(root, &.{ "git", "diff", "--cached", "--name-only" });
    defer std.testing.allocator.free(staged);
    try std.testing.expectEqualStrings("", staged);
}

test "source control (#469): Roll back all acts on the rows it asked about; an untracked file isn't deleted while another git holds the index" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const actions = @import("../scm_actions.zig");
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    try h.w.resize(1200, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    // Another git holds the index: an untracked file is left.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loose.txt", .data = "mine\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/index.lock", .data = "" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(try actions.rollBack(&h.view, try std.fmt.bufPrint(&pb, "{s}/loose.txt", .{root}), "loose.txt", 'U') != .done);
    _ = try tmp.dir.statFile(std.testing.io, "loose.txt", .{});
    try tmp.dir.deleteFile(std.testing.io, ".git/index.lock");
    try tmp.dir.deleteFile(std.testing.io, "loose.txt");
    h.view.scm.stale = true;
    try settle(&h);
    // Asked about, then a file comes: it isn't rolled back with them.
    _ = try actions.take(&h.view, .roll_back_all);
    try h.frame();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "late.txt", .data = "late\n" });
    h.view.scm.stale = true;
    try settle(&h);
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "late.txt") != null);
    h.clickNode(.button, "Roll Back");
    try h.frame();
    try h.frame();
    _ = try tmp.dir.statFile(std.testing.io, "late.txt", .{});
}

test "source control (#469): an untracked file's open tab closes when the file is deleted" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const actions = @import("../scm_actions.zig");
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try p.withFiles(&h);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try repoFixture(&h, &tmp);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loose.txt", .data = "mine\n" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const full = try std.fmt.bufPrint(&pb, "{s}/loose.txt", .{root});
    _ = try h.view.openFile(full);
    try std.testing.expect(h.view.files.?.find(full) != null);
    try std.testing.expect(try actions.rollBack(&h.view, full, "loose.txt", 'U') == .done);
    try std.testing.expect(h.view.files.?.find(full) == null);
}
