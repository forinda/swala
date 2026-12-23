// SPDX-License-Identifier: MIT

//! Branch control (#421): the branch button at the top of Source
//! Control, its picker, and switching, making, renaming, deleting and
//! fast-forwarding branches from it, checked against git.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;
const refs = @import("../../git/refs.zig");

fn settle(h: *Harness) !void {
    var n: usize = 0;
    while (h.view.scm.busy() or h.view.scm.stale) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

fn git(root: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t" });
    try argv.appendSlice(std.testing.allocator, args);
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } });
    defer std.testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn expectGit(root: []const u8, args: []const []const u8, want: []const u8) !void {
    const got = try git(root, args);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

const Rig = struct {
    h: Harness,
    p: harness.ProjectFixture,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,

    fn init(r: *Rig) !void {
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.root_buf)];
        refs.writeBranchRepo(r.root) catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e;
        r.h.view.scm.walk_options.global = .{};
        try r.h.view.setProject(null, r.root);
        try r.h.w.resize(1200, 700, 1);
        try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}");
        try r.h.frame();
        try settle(&r.h);
    }

    fn deinit(r: *Rig) void {
        r.tmp.cleanup();
        r.p.deinit();
        r.h.deinit();
    }

    /// Opens the picker from the branch button.
    fn openPicker(r: *Rig) !void {
        const b = nodeWith(&r.h.ui, .button, "Branch ") orelse return error.TestNoBranchButton;
        r.h.click(.{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 });
        try r.h.frame();
        try r.h.frame();
    }
};

test "branches (#421): the button names the branch and how far it is from its upstream; the picker lists local and remote branches" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const b = nodeWith(&r.h.ui, .button, "Branch ") orelse return error.TestNoBranchButton;
    try std.testing.expectEqualStrings("Branch main", b.label);
    try std.testing.expectEqualStrings("1 ahead of origin/main", b.description);
    try r.openPicker();
    _ = nodeOf(&r.h.ui, .text_input, "Find a branch, or type a name to create one") orelse return error.TestNoField;
    for ([_][]const u8{ "main", "side", "topic/a", "origin/main", "origin/old" }) |name|
        _ = nodeOf(&r.h.ui, .list_item, name) orelse {
            std.debug.print("no row {s}\n", .{name});
            return error.TestNoRow;
        };
    try std.testing.expectEqualStrings("Current branch, 1 ahead of origin/main", nodeOf(&r.h.ui, .list_item, "main").?.description);
    // Typing filters.
    r.h.w.inject(.{ .text = .init("top") });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(nodeOf(&r.h.ui, .list_item, "side") == null);
    try std.testing.expect(nodeOf(&r.h.ui, .list_item, "topic/a") != null);
    try std.testing.expect(nodeOf(&r.h.ui, .list_item, "Create branch top") != null);
    r.h.key(.escape, .{});
    try r.h.frame();
    try std.testing.expect(nodeOf(&r.h.ui, .text_input, "Find a branch, or type a name to create one") == null);
}

test "branches (#421): choosing one switches the work tree to it; refused, naming the files, when that would lose changes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    // A change to c, which side doesn't have: refused.
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c", .data = "mine" });
    try r.openPicker();
    r.h.clickNode(.list_item, "side");
    try r.h.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "c") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Can't switch to side") != null);
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/main\n");
    // Without it: switched, side's files there, main's gone, git clean.
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c", .data = "c" });
    try r.openPicker();
    r.h.clickNode(.list_item, "side");
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/side\n");
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.statFile(std.testing.io, "c", .{}));
    _ = try r.tmp.dir.statFile(std.testing.io, "s2", .{});
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Switched to side") != null);
    try settle(&r.h);
    try std.testing.expectEqualStrings("Branch side", (nodeWith(&r.h.ui, .button, "Branch ") orelse return error.TestNoBranchButton).label);
}

test "branches (#421): a branch made from the current one, renamed, deleted (asked); a fast-forward merge" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const main_oid = try git(r.root, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(main_oid);
    // Made: typed, Enter.
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("work") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/work\n");
    try expectGit(r.root, &.{ "rev-parse", "work" }, main_oid);
    // Renamed: the row's Rename, the new name, Enter.
    try r.openPicker();
    r.h.hoverNode(.list_item, "work");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Rename work");
    try r.h.frame();
    r.h.key(.a, .{ .ctrl = true });
    r.h.w.inject(.{ .text = .init("done") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/done\n");
    // topic/a moved one past main by git; main fast-forwarded to it.
    const tree = try git(r.root, &.{ "rev-parse", "main^{tree}" });
    defer std.testing.allocator.free(tree);
    const next = try git(r.root, &.{ "commit-tree", std.mem.trimEnd(u8, tree, "\n"), "-p", "main", "-m", "next" });
    defer std.testing.allocator.free(next);
    std.testing.allocator.free(try git(r.root, &.{ "update-ref", "refs/heads/topic/a", std.mem.trimEnd(u8, next, "\n") }));
    std.testing.allocator.free(try git(r.root, &.{ "switch", "-q", "main" }));
    r.h.view.scm.stale = true;
    try settle(&r.h);
    try r.openPicker();
    r.h.hoverNode(.list_item, "topic/a");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Merge topic/a into main");
    try r.h.frame();
    try expectGit(r.root, &.{ "rev-parse", "main" }, next);
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    // side has diverged: not merged, said.
    try r.openPicker();
    r.h.hoverNode(.list_item, "side");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Merge side into main");
    try r.h.frame();
    try expectGit(r.root, &.{ "rev-parse", "main" }, next);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "fast-forward") != null);
    // Deleted: side isn't merged, so it's asked with what's lost; done
    // is merged (main is past it).
    try r.openPicker();
    r.h.hoverNode(.list_item, "side");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Delete side");
    try r.h.frame();
    try r.h.frame();
    const ask = nodeWith(&r.h.ui, .dialog, "Delete Branch") orelse return error.TestNoDialog;
    _ = ask;
    try std.testing.expect(nodeWith(&r.h.ui, .label, "2 commits") != null);
    r.h.clickNode(.button, "Delete");
    try r.h.frame();
    try expectGit(r.root, &.{ "branch", "--list", "side" }, "");
    // The current branch has no Delete.
    try r.openPicker();
    r.h.hoverNode(.list_item, "main");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(nodeOf(&r.h.ui, .button, "Delete main") == null);
    try std.testing.expect(nodeOf(&r.h.ui, .button, "Rename main") != null);
}

test "branches (#421): switch_branch opens Source Control and the picker" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}"); // hidden first
    try r.h.frame();
    try harness.runJsonForTest(&r.h.view, "{\"switch_branch\": {}}");
    for (0..3) |_| try r.h.frame();
    try settle(&r.h);
    try r.h.frame();
    try std.testing.expect(r.h.view.scm.shown);
    _ = nodeOf(&r.h.ui, .text_input, "Find a branch, or type a name to create one") orelse return error.TestNoPicker;
}

fn quiet() std.log.Level {
    const l = std.testing.log_level;
    std.testing.log_level = .err;
    return l;
}

test "branches (#469): Enter in the frame the name is typed picks from the new list" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("side") });
    r.h.key(.enter, .{});
    try r.h.frame();
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/side\n");
}

test "branches (#469): a branch is made from HEAD as it is, not as the picker last read it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    try r.openPicker();
    // A commit made outside swala meanwhile.
    const tree = try git(r.root, &.{ "rev-parse", "main^{tree}" });
    defer std.testing.allocator.free(tree);
    const next = try git(r.root, &.{ "commit-tree", std.mem.trimEnd(u8, tree, "\n"), "-p", "main", "-m", "outside" });
    defer std.testing.allocator.free(next);
    std.testing.allocator.free(try git(r.root, &.{ "update-ref", "refs/heads/main", std.mem.trimEnd(u8, next, "\n") }));
    r.h.w.inject(.{ .text = .init("fresh") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "rev-parse", "fresh" }, next);
}

test "branches (#469): a switch to a branch at the same commit is refused while the index has conflicts" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    std.testing.allocator.free(try git(r.root, &.{ "branch", "twin" }));
    const blob = try git(r.root, &.{ "rev-parse", "main:a" });
    defer std.testing.allocator.free(blob);
    const b = std.mem.trimEnd(u8, blob, "\n");
    var info: [512]u8 = undefined;
    const lines = try std.fmt.bufPrint(&info, "0 0000000000000000000000000000000000000000\ta\n100644 {s} 1\ta\n100644 {s} 2\ta\n100644 {s} 3\ta\n", .{ b, b, b });
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "info.txt", .data = lines });
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "sh", "-c", "git update-index --index-info < info.txt && rm info.txt" }, .cwd = .{ .path = r.root } });
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    r.h.view.scm.stale = true;
    try settle(&r.h);
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("twin") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/main\n");
}

test "branches (#469): Merge after the branch was switched outside swala is refused; a branch that can't track is said" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    const tree = try git(r.root, &.{ "rev-parse", "main^{tree}" });
    defer std.testing.allocator.free(tree);
    const next = try git(r.root, &.{ "commit-tree", std.mem.trimEnd(u8, tree, "\n"), "-p", "main", "-m", "next" });
    defer std.testing.allocator.free(next);
    std.testing.allocator.free(try git(r.root, &.{ "update-ref", "refs/heads/topic/a", std.mem.trimEnd(u8, next, "\n") }));
    r.h.view.scm.stale = true;
    try settle(&r.h);
    const main_was = try git(r.root, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(main_was);
    try r.openPicker();
    std.testing.allocator.free(try git(r.root, &.{ "switch", "-q", "side" }));
    r.h.hoverNode(.list_item, "topic/a");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Merge topic/a into main");
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/side\n");
    try expectGit(r.root, &.{ "rev-parse", "main" }, main_was);
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    // origin/old switched to with the config locked: switched, its
    // tracking said not set.
    std.testing.allocator.free(try git(r.root, &.{ "switch", "-q", "main" }));
    r.h.view.scm.stale = true;
    try settle(&r.h);
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/config.lock", .data = "" });
    defer r.tmp.dir.deleteFile(std.testing.io, ".git/config.lock") catch {};
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("origin/old") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/old\n");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "isn't tracking") != null);
}

test "branches (#469): Delete Branch? confirmed after another folder opened deletes nothing there" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    // A clone with its own side at the same commit.
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const oroot = ob[0..try other.dir.realPathFile(std.testing.io, ".", &ob)];
    std.testing.allocator.free(try git(oroot, &.{ "clone", "-q", r.root, "." }));
    std.testing.allocator.free(try git(oroot, &.{ "branch", "side", "origin/side" }));
    try r.openPicker();
    r.h.hoverNode(.list_item, "side");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Delete side");
    try r.h.frame();
    try r.h.frame();
    _ = nodeWith(&r.h.ui, .dialog, "Delete Branch") orelse return error.TestNoDialog;
    try r.h.view.setProject(null, oroot);
    try r.h.frame();
    if (nodeOf(&r.h.ui, .button, "Delete") != null) {
        r.h.clickNode(.button, "Delete");
        try r.h.frame();
    }
    try expectGit(oroot, &.{ "branch", "--list", "side" }, "  side\n");
}

test "branches (#469): HEAD locked by another git: the switch is refused before any file changes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/HEAD.lock", .data = "" });
    defer r.tmp.dir.deleteFile(std.testing.io, ".git/HEAD.lock") catch {};
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("side") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    _ = try r.tmp.dir.statFile(std.testing.io, "c", .{}); // main's file, not side's
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "lock") != null);
}

test "branches (#469): a switch while a fetch runs is refused (the fetch would move the branch under it)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    // A fetch under way, as far as the view can tell: never done.
    const J = std.meta.Child(std.meta.Child(@TypeOf(r.h.view.fetcher.job)));
    var j: J = .{ .gpa = std.testing.allocator, .io = std.testing.io, .root = &.{}, .env = undefined, .places = undefined, .home = null, .xdg = null, .trusted = false, .quiet = true, .ssh_program = &.{}, .wake = undefined };
    r.h.view.fetcher.job = &j;
    defer r.h.view.fetcher.job = null;
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("side") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    _ = try r.tmp.dir.statFile(std.testing.io, "c", .{}); // main's file, not side's
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "fetch") != null);
}

test "branches (#469): text typed after a deferred Enter isn't taken into what it submitted" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("fresh") });
    r.h.key(.enter, .{});
    try r.h.frame();
    r.h.w.inject(.{ .text = .init("x") });
    try r.h.frame();
    try r.h.frame();
    try expectGit(r.root, &.{ "branch", "--list", "freshx" }, "");
}

test "branches (#469): another folder opened closes the picker; nothing it showed acts on the new folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const oroot = ob[0..try other.dir.realPathFile(std.testing.io, ".", &ob)];
    std.testing.allocator.free(try git(oroot, &.{ "clone", "-q", r.root, "." }));
    std.testing.allocator.free(try git(oroot, &.{ "branch", "side", "origin/side" }));
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("side") });
    try r.h.frame();
    try r.h.view.setProject(null, oroot);
    try std.testing.expect(!r.h.view.branches.open);
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(oroot, &.{ "symbolic-ref", "HEAD" }, "refs/heads/main\n");
}

test "branches (#469): Create while a push runs is refused (the push would publish the new branch)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    const J = std.meta.Child(std.meta.Child(@TypeOf(r.h.view.fetcher.job)));
    var j: J = .{ .gpa = std.testing.allocator, .io = std.testing.io, .root = &.{}, .env = undefined, .places = undefined, .home = null, .xdg = null, .trusted = false, .quiet = true, .ssh_program = &.{}, .wake = undefined, .op = .push };
    r.h.view.fetcher.job = &j;
    defer r.h.view.fetcher.job = null;
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("fresh") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "branch", "--list", "fresh" }, "");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "push") != null);
}

test "branches (#469): a tab the switch left stale is said in the notice that ends it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    _ = try r.h.view.openFile(try std.fmt.bufPrint(&pb, "{s}/c", .{r.root}));
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("side") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/side\n");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Switched to side") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "isn't the branch's") != null);
    try std.testing.expect(std.mem.startsWith(u8, r.h.view.notice.text(), "A tab isn't the branch's now"));
}

test "branches (#469): a refused switch to a remote branch takes the local one it made back, the config locked or not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    std.testing.allocator.free(try git(r.root, &.{ "update-ref", "refs/remotes/origin/far", "refs/heads/side" }));
    // A change of main's file c (side has none): the switch would lose it.
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c", .data = "mine\n" });
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/config.lock", .data = "" });
    defer r.tmp.dir.deleteFile(std.testing.io, ".git/config.lock") catch {};
    try r.openPicker();
    r.h.w.inject(.{ .text = .init("origin/far") });
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try expectGit(r.root, &.{ "branch", "--list", "far" }, "");
}

test "branches (#470): a switch that changes .gitattributes works out the open files' kind again, files it didn't change too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const l = quiet();
    defer std.testing.log_level = l;
    // side marks a binary, a file both branches have as it is.
    std.testing.allocator.free(try git(r.root, &.{ "checkout", "-q", "side" }));
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitattributes", .data = "a binary\n" });
    std.testing.allocator.free(try git(r.root, &.{ "add", ".gitattributes" }));
    std.testing.allocator.free(try git(r.root, &.{ "commit", "-q", "-m", "attrs" }));
    std.testing.allocator.free(try git(r.root, &.{ "checkout", "-q", "main" }));
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}/a", .{r.root});
    try std.testing.expect(try r.h.view.openFile(path));
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    const o = r.h.view.files.?.find(path).?;
    try std.testing.expect(!o.doc.marked_binary);
    try r.openPicker();
    r.h.clickNode(.list_item, "side");
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/side\n");
    try std.testing.expect(o.doc.marked_binary);
}

/// What `after_apply` saw: HEAD's lock and the branch's, held.
var seen_locks: [2]bool = .{ false, false };
var seen_branch: []const u8 = "";

fn seeLocks(repo: *@import("../../git/Repo.zig")) void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    seen_locks[0] = if (std.fmt.bufPrint(&b, "{s}/HEAD.lock", .{repo.git_dir})) |p| (if (std.Io.Dir.cwd().statFile(std.testing.io, p, .{})) |_| true else |_| false) else |_| false;
    seen_locks[1] = if (std.fmt.bufPrint(&b, "{s}/refs/heads/{s}.lock", .{ repo.common_dir, seen_branch })) |p| (if (std.Io.Dir.cwd().statFile(std.testing.io, p, .{})) |_| true else |_| false) else |_| false;
}

test "branches (#470): HEAD's and the branch's locks held across the checkout, let go after" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const branches = @import("../branches.zig");
    branches.after_apply = seeLocks;
    defer branches.after_apply = null;
    // A switch: HEAD's and side's.
    seen_locks = .{ false, false };
    seen_branch = "side";
    try r.openPicker();
    r.h.clickNode(.list_item, "side");
    try r.h.frame();
    try expectGit(r.root, &.{ "symbolic-ref", "HEAD" }, "refs/heads/side\n");
    try std.testing.expectEqual([2]bool{ true, true }, seen_locks);
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.statFile(std.testing.io, ".git/HEAD.lock", .{}));
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.statFile(std.testing.io, ".git/refs/heads/side.lock", .{}));
    // A fast-forward: the branch moved's, main, back on it.
    std.testing.allocator.free(try git(r.root, &.{ "switch", "-q", "main" }));
    const tree = try git(r.root, &.{ "rev-parse", "main^{tree}" });
    defer std.testing.allocator.free(tree);
    const next = try git(r.root, &.{ "commit-tree", std.mem.trimEnd(u8, tree, "\n"), "-p", "main", "-m", "next" });
    defer std.testing.allocator.free(next);
    std.testing.allocator.free(try git(r.root, &.{ "update-ref", "refs/heads/topic/a", std.mem.trimEnd(u8, next, "\n") }));
    r.h.view.scm.stale = true;
    try settle(&r.h);
    seen_locks = .{ false, false };
    seen_branch = "main";
    try r.openPicker();
    r.h.hoverNode(.list_item, "topic/a");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Merge topic/a into main");
    try r.h.frame();
    try expectGit(r.root, &.{ "rev-parse", "main" }, next);
    try std.testing.expectEqual([2]bool{ true, true }, seen_locks);
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.statFile(std.testing.io, ".git/HEAD.lock", .{}));
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.statFile(std.testing.io, ".git/refs/heads/main.lock", .{}));
}

/// The repository's own committer, for the commits git rebase writes
/// (it runs with swala's environment, no user config).
fn identity(root: []const u8) !void {
    for ([_][]const []const u8{ &.{ "config", "user.name", "t" }, &.{ "config", "user.email", "t@t" }, &.{ "config", "commit.gpgSign", "false" } }) |a| std.testing.allocator.free(try git(root, a));
}

/// Frames until the rebase `rebase_onto` started has ended.
fn rebaseDone(h: *Harness) !void {
    var n: usize = 0;
    while (h.view.rebasing.job != null) : (n += 1) {
        if (n > 10_000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try settle(h);
}

test "rebase onto (#430): refused in a folder that isn't trusted, and with no editor for git" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"rebase_onto\": {}}");
    try r.h.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "trust the folder first") != null);
    try std.testing.expect(!r.h.view.branches.open and !r.h.view.branches.wanted);
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try harness.runJsonForTest(&r.h.view, "{\"rebase_onto\": {}}");
    try r.h.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "isn't taking files from git") != null);
}

test "rebase onto (#430): the picker asks which branch; choosing one runs git rebase -i with swala's editor; the result said and read" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try identity(r.root);
    // git's editor: here one that leaves the todo as git wrote it.
    r.h.view.git_editor = "true";
    r.h.view.remote_socket = "/nowhere";
    try harness.runJsonForTest(&r.h.view, "{\"rebase_onto\": {}}");
    for (0..3) |_| try r.h.frame();
    try settle(&r.h);
    _ = nodeOf(&r.h.ui, .text_input, "Rebase main onto…") orelse return error.TestNoPicker;
    // Only branches to rebase onto: no "Create branch".
    r.h.w.inject(.{ .text = .init("sid") });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(nodeWith(&r.h.ui, .list_item, "Create branch") == null);
    r.h.key(.enter, .{});
    try r.h.frame();
    try rebaseDone(&r.h);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Rebased main onto side") != null);
    try expectGit(r.root, &.{ "log", "--topo-order", "--format=%s", "main" }, "c\nb\ns2\ns1\na\n");
}

test "rebase onto (#479 review): HEAD moved while the picker was open: refused, git not run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try identity(r.root);
    r.h.view.git_editor = "true";
    r.h.view.remote_socket = "/nowhere";
    try harness.runJsonForTest(&r.h.view, "{\"rebase_onto\": {}}");
    for (0..3) |_| try r.h.frame();
    try settle(&r.h);
    _ = nodeOf(&r.h.ui, .text_input, "Rebase main onto…") orelse return error.TestNoPicker;
    std.testing.allocator.free(try git(r.root, &.{ "commit", "-q", "--allow-empty", "-m", "elsewhere" }));
    r.h.w.inject(.{ .text = .init("sid") });
    try r.h.frame();
    try r.h.frame();
    r.h.key(.enter, .{});
    try r.h.frame();
    try std.testing.expect(r.h.view.rebasing.job == null);
    try std.testing.expectEqualStrings("main moved or isn't checked out now: open the branches again.", r.h.view.notice.text());
}

test "rebase onto (#430): a rebase git stops (a conflict) is said with git's words; the open files read again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try identity(r.root);
    r.h.view.git_editor = "true";
    r.h.view.remote_socket = "/nowhere";
    // side changes c as well: c's commit conflicts.
    const sw = try git(r.root, &.{ "checkout", "-q", "side" });
    std.testing.allocator.free(sw);
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c", .data = "side's c\n" });
    for ([_][]const []const u8{ &.{ "add", "c" }, &.{ "commit", "-q", "-m", "c on side" }, &.{ "checkout", "-q", "main" } }) |a| std.testing.allocator.free(try git(r.root, a));
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const c = try r.p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/c", .{r.root}));
    try r.h.view.showOpen(c);
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    try r.h.frame();
    const side = try git(r.root, &.{ "rev-parse", "side" });
    defer std.testing.allocator.free(side);
    try @import("../rebasing.zig").start(&r.h.view, std.mem.trimEnd(u8, side, "\n"), "side");
    try rebaseDone(&r.h);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Rebase stopped") != null);
    const text = try c.doc.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "<<<<<<<") != null);
    std.testing.allocator.free(try git(r.root, &.{ "rebase", "--abort" }));
}

/// A saved file of the repository shown (the harness's own text has
/// unsaved edits, which stop a rebase).
fn showSaved(r: *Rig, buf: []u8) !void {
    try r.h.view.showOpen(try r.p.files.?.open(try std.fmt.bufPrint(buf, "{s}/a", .{r.root})));
}

test "rebase onto (#430 security): a local branch named as a remote one: each row rebases onto its own commit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try identity(r.root);
    r.h.view.git_editor = "true";
    r.h.view.remote_socket = "/nowhere";
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try showSaved(&r, &path_buf);
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    // refs/heads/origin/main at side; refs/remotes/origin/main is main~1.
    std.testing.allocator.free(try git(r.root, &.{ "branch", "origin/main", "side" }));
    const before = try git(r.root, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(before);
    for ([_]bool{ true, false }) |remote| {
        try harness.runJsonForTest(&r.h.view, "{\"rebase_onto\": {}}");
        for (0..3) |_| try r.h.frame();
        try settle(&r.h);
        r.h.w.inject(.{ .text = .init("origin/main") });
        try r.h.frame();
        try r.h.frame();
        // The remote one is listed below the local one.
        if (remote) r.h.key(.down, .{});
        try r.h.frame();
        r.h.key(.enter, .{});
        try r.h.frame();
        try rebaseDone(&r.h);
        try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Rebased main onto origin/main") != null);
        const has_side = git(r.root, &.{ "merge-base", "--is-ancestor", "side", "main" }) catch null;
        if (has_side) |out| std.testing.allocator.free(out);
        // Onto the remote ref (main~1): main as it was, without side's
        // commits; onto the local branch: with them.
        try std.testing.expectEqual(!remote, has_side != null);
        if (remote) try expectGit(r.root, &.{ "rev-parse", "main" }, before);
    }
}

test "rebase onto (#430 security): a target that reads as an option is refused, git not run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try identity(r.root);
    r.h.view.git_editor = "true";
    r.h.view.remote_socket = "/nowhere";
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try showSaved(&r, &path_buf);
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    const before = try git(r.root, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(before);
    try @import("../rebasing.zig").start(&r.h.view, "--root", "--root");
    try std.testing.expect(r.h.view.rebasing.job == null);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "isn't a commit") != null);
    try rebaseDone(&r.h);
    try expectGit(r.root, &.{ "rev-parse", "main" }, before);
}
