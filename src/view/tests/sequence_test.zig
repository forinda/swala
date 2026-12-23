// SPDX-License-Identifier: MIT

//! An operation under way (#428): Source Control's bar, its Continue,
//! Skip and Abort through git's own commands, the status bar's tag;
//! checked against git's `status` and `log`.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;
const commands = @import("../../commands.zig");
const zui = @import("zui");

fn git(root: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(std.testing.allocator, args);
    const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } }) catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e;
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

fn gitDo(root: []const u8, args: []const []const u8) !void {
    std.testing.allocator.free(try git(root, args));
}

const Rig = struct {
    h: Harness,
    p: harness.ProjectFixture,
    tmp: std.testing.TmpDir,
    home: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    home_buf: [std.fs.max_path_bytes]u8,

    /// A repository with one commit and a.txt changed and staged; a home
    /// whose .gitconfig names the user (when `named`).
    fn init(r: *Rig, trusted: bool, named: bool) !void {
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        r.home = std.testing.tmpDir(.{});
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.root_buf)];
        const home = r.home_buf[0..try r.home.dir.realPathFile(std.testing.io, ".", &r.home_buf)];
        if (named) try r.home.dir.writeFile(std.testing.io, .{ .sub_path = ".gitconfig", .data = "[user]\n\tname = Ada Lovelace\n\temail = ada@example.org\n" });
        try gitDo(r.root, &.{ "init", "-q" });
        // git run by swala reads the repository's config, not the -c
        // flags above: without these, CI (no global identity) fails.
        try gitDo(r.root, &.{ "config", "user.name", "t" });
        try gitDo(r.root, &.{ "config", "user.email", "t@t" });
        try gitDo(r.root, &.{ "config", "commit.gpgSign", "false" });
        try r.write("a.txt", "one\n");
        try gitDo(r.root, &.{ "add", "." });
        try gitDo(r.root, &.{ "commit", "-q", "-m", "first" });
        try r.write("a.txt", "two\n");
        try gitDo(r.root, &.{ "add", "a.txt" });
        r.h.view.project.global_ignore = .{ .home = home };
        r.h.view.scm.walk_options.global = .{};
        try r.h.view.setProject(null, r.root);
        if (trusted) try r.h.view.trust.set(std.testing.allocator, r.root, true);
        r.h.view.status_bar_shown = true;
        try r.h.w.resize(1200, 700, 1);
        try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}");
        try r.settle();
    }

    fn deinit(r: *Rig) void {
        r.tmp.cleanup();
        r.home.cleanup();
        r.p.deinit();
        r.h.deinit();
    }

    fn settle(r: *Rig) !void {
        var n: usize = 0;
        try r.h.frame();
        while (r.h.view.sequencing.busy() or r.h.view.scm.busy() or r.h.view.scm.stale) : (n += 1) {
            if (n > 20000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try r.h.frame();
        }
        try r.h.frame();
    }

    fn write(r: *Rig, path: []const u8, data: []const u8) !void {
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn hook(r: *Rig, name: []const u8, script: []const u8) !void {
        var b: [64]u8 = undefined;
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&b, ".git/hooks/{s}", .{name}), .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    }

    fn notice(r: *Rig) []const u8 {
        return r.h.view.notice.text();
    }

    /// feat/x and main each change a.txt from "two": a rebase of
    /// feat/x (2 commits) onto main stops at its first; read again.
    fn rebaseStopped(r: *Rig) !void {
        try gitDo(r.root, &.{ "commit", "-q", "-m", "two" });
        try gitDo(r.root, &.{ "checkout", "-q", "-b", "feat/x" });
        try r.write("a.txt", "feat\n");
        try gitDo(r.root, &.{ "commit", "-q", "-am", "f1" });
        try r.write("b.txt", "b\n");
        try gitDo(r.root, &.{ "add", "b.txt" });
        try gitDo(r.root, &.{ "commit", "-q", "-m", "f2" });
        try gitDo(r.root, &.{ "checkout", "-q", "main" });
        try r.write("a.txt", "main\n");
        try gitDo(r.root, &.{ "commit", "-q", "-am", "m1" });
        try gitDo(r.root, &.{ "checkout", "-q", "feat/x" });
        const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgSign=false", "rebase", "--merge", "main" }, .cwd = .{ .path = r.root } });
        std.testing.allocator.free(res.stdout);
        std.testing.allocator.free(res.stderr);
        r.h.view.scm.stale = true;
        // The status bar's branch read now (git ran outside swala).
        r.h.view.worktrees.here_at = null;
        try r.settle();
    }

    fn button(r: *Rig, label: []const u8) ?zui.semantics.Node {
        return nodeOf(&r.h.ui, .button, label);
    }
};

test "operations (#428): a rebase stopped at a conflict: the bar says it, Continue off until resolved, the status bar's tag" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.rebaseStopped();
    _ = nodeWith(&r.h.ui, .group, "Rebasing feat/x onto main \u{00b7} 1 of 2 \u{00b7} 1 file in conflict") orelse return error.TestNoBar;
    const cont = r.button("Continue") orelse return error.TestNoContinue;
    try std.testing.expect(cont.state.disabled);
    try std.testing.expect(r.button("Skip") != null);
    try std.testing.expect(r.button("Abort") != null);
    _ = nodeOf(&r.h.ui, .button, "feat/x \u{00b7} REBASING 1/2") orelse return error.TestNoTag;
    // Continue by command refused too, saying why.
    try harness.runJsonForTest(&r.h.view, "{\"continue_operation\": {}}");
    try std.testing.expectEqualStrings("1 file is still in conflict: resolve and stage it, then Continue.", r.notice());
    // Resolved and staged: Continue runs git, which goes on to the end.
    try r.write("a.txt", "both\n");
    try gitDo(r.root, &.{ "add", "a.txt" });
    r.h.view.scm.stale = true;
    try r.settle();
    try std.testing.expect(!r.button("Continue").?.state.disabled);
    r.h.clickNode(.button, "Continue");
    try r.settle();
    try std.testing.expectEqualStrings("Finished the rebase.", r.notice());
    try expectGit(r.root, &.{ "log", "--format=%s" }, "f2\nf1\nm1\ntwo\nfirst\n");
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    try std.testing.expect(r.button("Abort") == null);
    _ = nodeOf(&r.h.ui, .button, "feat/x") orelse return error.TestNoBranch;
}

test "operations (#479 review): nothing runs while swala's own rebase waits for its todo" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.rebaseStopped();
    try r.write("a.txt", "both\n");
    try gitDo(r.root, &.{ "add", "a.txt" });
    // A stand-in for the `git rebase -i` waiting on the todo's tab.
    const job = try @import("../../format.zig").Job.start(std.testing.allocator, std.testing.io, &.{ "sleep", "30" }, r.root, "", null, .{ .any_exit = true });
    r.h.view.rebasing.job = job;
    defer {
        r.h.view.rebasing.job = null;
        job.cancel();
        job.deinit();
    }
    for ([_][]const u8{ "{\"continue_operation\": {}}", "{\"abort_operation\": {}}" }) |cmd| {
        try harness.runJsonForTest(&r.h.view, cmd);
        try std.testing.expect(!r.h.view.sequencing.busy());
        try std.testing.expect(std.mem.startsWith(u8, r.notice(), "The rebase's todo is open"));
    }
}

test "operations (#428): a merge's conflict aborted: back where it was; Skip isn't offered" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try gitDo(r.root, &.{ "commit", "-q", "-m", "two" });
    try gitDo(r.root, &.{ "checkout", "-q", "-b", "feat/y" });
    try r.write("a.txt", "y\n");
    try gitDo(r.root, &.{ "commit", "-q", "-am", "y" });
    try gitDo(r.root, &.{ "checkout", "-q", "main" });
    try r.write("a.txt", "main\n");
    try gitDo(r.root, &.{ "commit", "-q", "-am", "m" });
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "merge", "feat/y" }, .cwd = .{ .path = r.root } });
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    r.h.view.scm.stale = true;
    try r.settle();
    _ = nodeWith(&r.h.ui, .group, "Merging feat/y into main \u{00b7} 1 file in conflict") orelse return error.TestNoBar;
    try std.testing.expect(r.button("Skip") == null);
    try harness.runJsonForTest(&r.h.view, "{\"skip_operation\": {}}");
    try std.testing.expectEqualStrings("A merge can't be skipped: Continue or Abort it.", r.notice());
    r.h.clickNode(.button, "Abort");
    try r.settle();
    try std.testing.expectEqualStrings("Aborted the merge.", r.notice());
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    try expectGit(r.root, &.{ "log", "-1", "--format=%s" }, "m\n");
}

test "operations (#479 review): git run by swala works on the folder's repository, whatever GIT_DIR or GIT_WORK_TREE the environment names" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const other_root = ob[0..try other.dir.realPathFile(std.testing.io, ".", &ob)];
    try gitDo(other_root, &.{ "init", "-q" });
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    var env: @import("../../env_probe.zig").Env = .{ .gpa = std.testing.allocator, .process = .init(std.testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.process.put("HOME", r.home_buf[0..try r.home.dir.realPathFile(std.testing.io, ".", &r.home_buf)]);
    try env.process.put("GIT_DIR", try std.fmt.bufPrint(&gb, "{s}/.git", .{other_root}));
    try env.process.put("GIT_WORK_TREE", other_root);
    r.p.files.?.env = &env;
    defer r.p.files.?.env = null;
    try gitDo(r.root, &.{ "commit", "-q", "-m", "two" });
    try gitDo(r.root, &.{ "checkout", "-q", "-b", "feat/y" });
    try r.write("a.txt", "y\n");
    try gitDo(r.root, &.{ "commit", "-q", "-am", "y" });
    try gitDo(r.root, &.{ "checkout", "-q", "main" });
    try r.write("a.txt", "main\n");
    try gitDo(r.root, &.{ "commit", "-q", "-am", "m" });
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "merge", "feat/y" }, .cwd = .{ .path = r.root } });
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    r.h.view.scm.stale = true;
    try r.settle();
    r.h.clickNode(.button, "Abort");
    try r.settle();
    try std.testing.expectEqualStrings("Aborted the merge.", r.notice());
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
}

test "operations (#428): refused in a folder not trusted (git runs the repository's config), and for an agent; nothing under way said" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false, true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"abort_operation\": {}}");
    try std.testing.expectEqualStrings("Nothing is under way: no merge, rebase, cherry-pick, revert or bisect.", r.notice());
    try r.rebaseStopped();
    r.h.clickNode(.button, "Abort");
    try r.settle();
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "Merges, rebases, cherry-picks and reverts are continued and aborted by git"));
    try std.testing.expect(r.h.view.scm.status.?.op != null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, arena.allocator(), 7, "abort_operation", try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{}", .{})));
    r.h.view.scm.stale = true;
    try r.settle();
    try std.testing.expect(r.h.view.scm.status.?.op == .rebase);
}
