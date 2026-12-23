// SPDX-License-Identifier: MIT

//! Committing (#328): Source Control's message box and Commit, Amend,
//! the `commit` command, the repository's hooks, checked against git's
//! `log`, `fsck` and `status`.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;
const commands = @import("../../commands.zig");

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
        try r.write("a.txt", "one\n");
        try gitDo(r.root, &.{ "add", "." });
        try gitDo(r.root, &.{ "commit", "-q", "-m", "first" });
        try r.write("a.txt", "two\n");
        try gitDo(r.root, &.{ "add", "a.txt" });
        r.h.view.project.global_ignore = .{ .home = home };
        r.h.view.scm.walk_options.global = .{};
        try r.h.view.setProject(null, r.root);
        if (trusted) try r.h.view.trust.set(std.testing.allocator, r.root, true);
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
        while (r.h.view.committing.busy() or r.h.view.scm.busy() or r.h.view.scm.stale) : (n += 1) {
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

    /// The message typed into the box, then Ctrl+Enter.
    fn typeAndCommit(r: *Rig, message: []const u8) !void {
        r.h.clickNode(.text_input, "Commit message");
        try r.h.frame();
        r.h.w.inject(.{ .text = .init(message) });
        try r.h.frame();
        r.h.key(.enter, .{ .ctrl = true });
        try r.settle();
    }
};

test "commit (#328): typed in Source Control's box, Ctrl+Enter commits; git log, fsck and status agree; the box empties" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false, true);
    defer r.deinit();
    _ = nodeWith(&r.h.ui, .treeitem, "Staged 1") orelse return error.TestNoStaged;
    try r.typeAndCommit("Say two");
    try expectGit(r.root, &.{ "log", "-1", "--format=%s|%an <%ae>|%cn" }, "Say two|Ada Lovelace <ada@example.org>|Ada Lovelace\n");
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    try gitDo(r.root, &.{ "fsck", "--strict", "--no-dangling" });
    const head = try git(r.root, &.{ "rev-parse", "--short=7", "HEAD" });
    defer std.testing.allocator.free(head);
    var b: [128]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&b, "Committed {s} on main: Say two", .{std.mem.trimEnd(u8, head, "\n")}), r.notice());
    try std.testing.expectEqual(0, r.h.view.scm.box.message.items.len);
    try std.testing.expect(nodeWith(&r.h.ui, .treeitem, "Staged") == null);
    // Nothing staged now: Commit is off; the command says why.
    const btn = nodeOf(&r.h.ui, .button, "Commit") orelse return error.TestNoButton;
    try std.testing.expect(btn.state.disabled);
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"again\"}}");
    try std.testing.expectEqualStrings("Not committed: nothing is staged (stage changes first).", r.notice());
}

test "commit (#328): Amend keeps the author, takes the box's message or keeps the old one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false, true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"Two\"}}");
    try r.settle();
    try r.write("b.txt", "b\n");
    try gitDo(r.root, &.{ "add", "b.txt" });
    r.h.clickNode(.checkbox, "Amend");
    try r.h.frame();
    try std.testing.expect(r.h.view.scm.box.amend);
    _ = nodeOf(&r.h.ui, .button, "Amend") orelse return error.TestNoAmend;
    r.h.clickNode(.button, "Amend");
    try r.settle();
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "Amended "));
    try expectGit(r.root, &.{ "log", "--format=%s" }, "Two\nfirst\n");
    try expectGit(r.root, &.{ "ls-tree", "--name-only", "HEAD" }, "a.txt\nb.txt\n");
    try expectGit(r.root, &.{ "reflog", "-1", "--format=%gs" }, "commit (amend): Two\n");
    try std.testing.expect(!r.h.view.scm.box.amend);
}

test "commit (#328): hooks run only in a trusted folder; pre-commit stops it, commit-msg's edit is kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false, true);
    defer r.deinit();
    try r.hook("pre-commit", "#!/bin/sh\necho 'lint failed: a.txt' >&2\nexit 1\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try std.testing.expect(!r.h.view.committing.busy());
    try std.testing.expect(std.mem.indexOf(u8, r.notice(), "a pre-commit hook, programs swala runs only in a trusted folder") != null);
    try expectGit(r.root, &.{ "log", "--format=%s" }, "first\n");
    // An agent's commit in a folder that isn't trusted: not allowed.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, arena.allocator(), 7, "commit", try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"message\": \"m\"}", .{})));
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try r.settle();
    try std.testing.expectEqualStrings("The pre-commit hook stopped the commit: lint failed: a.txt", r.notice());
    try expectGit(r.root, &.{ "log", "--format=%s" }, "first\n");
    // It passes now; commit-msg adds a trailer to the message's file.
    try r.hook("pre-commit", "#!/bin/sh\ntest -n \"$GIT_INDEX_FILE\" || exit 1\nexit 0\n");
    try r.hook("commit-msg", "#!/bin/sh\nprintf '\\nSigned-off-by: Ada <ada@example.org>\\n' >> \"$1\"\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"With hooks\"}}");
    try r.settle();
    try expectGit(r.root, &.{ "log", "-1", "--format=%B" }, "With hooks\n\nSigned-off-by: Ada <ada@example.org>\n\n");
    try gitDo(r.root, &.{ "fsck", "--strict", "--no-dangling" });
    // commit-msg had a file of this commit's own (#479 review), gone now.
    try r.write("a.txt", "three\n");
    try gitDo(r.root, &.{ "add", "a.txt" });
    try r.hook("commit-msg", "#!/bin/sh\ncase \"$1\" in */COMMIT_EDITMSG) exit 1;; esac\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"Own file\"}}");
    try r.settle();
    try expectGit(r.root, &.{ "log", "-1", "--format=%s" }, "Own file\n");
    var git_dir = try r.tmp.dir.openDir(std.testing.io, ".git", .{ .iterate = true });
    defer git_dir.close(std.testing.io);
    var it = git_dir.iterate();
    while (try it.next(std.testing.io)) |e| try std.testing.expect(std.mem.indexOf(u8, e.name, "swala-") == null);
}

test "commit (#328): no identity, a detached HEAD, a merge under way, an empty box: each said, nothing committed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false, false);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "Git doesn't know who you are"));
    try r.home.dir.writeFile(std.testing.io, .{ .sub_path = ".gitconfig", .data = "[user]\n\tname = Ada\n\temail = a@b\n" });
    // An empty box: focused, and said.
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {}}");
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "Type a commit message"));
    try r.write(".git/MERGE_HEAD", "0123456789012345678901234567890123456789\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try std.testing.expectEqualStrings("A merge is under way: finish it with Continue (or Abort it) in Source Control.", r.notice());
    try r.tmp.dir.deleteFile(std.testing.io, ".git/MERGE_HEAD");
    try gitDo(r.root, &.{ "checkout", "-q", "--detach" });
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try std.testing.expectEqualStrings("HEAD is detached: switch to a branch (or make one) to commit.", r.notice());
    try expectGit(r.root, &.{ "log", "--format=%s" }, "first\n");
}

test "commit (security review): COMMIT_EDITMSG linked to a file outside is replaced, never written through" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.home.dir.writeFile(std.testing.io, .{ .sub_path = "victim", .data = "mine\n" });
    var vb: [std.fs.max_path_bytes]u8 = undefined;
    const victim = try std.fmt.bufPrint(&vb, "{s}/victim", .{r.home_buf[0..try r.home.dir.realPathFile(std.testing.io, ".", &r.home_buf)]});
    r.tmp.dir.deleteFile(std.testing.io, ".git/COMMIT_EDITMSG") catch {};
    try r.tmp.dir.symLink(std.testing.io, victim, ".git/COMMIT_EDITMSG", .{});
    // With a commit-msg hook (the message written for it), then without.
    try r.hook("commit-msg", "#!/bin/sh\nexit 0\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"One\"}}");
    try r.settle();
    try expectGit(r.root, &.{ "log", "-1", "--format=%s" }, "One\n");
    try r.tmp.dir.deleteFile(std.testing.io, ".git/hooks/commit-msg");
    try r.tmp.dir.deleteFile(std.testing.io, ".git/COMMIT_EDITMSG");
    try r.tmp.dir.symLink(std.testing.io, victim, ".git/COMMIT_EDITMSG", .{});
    try r.write("a.txt", "three\n");
    try gitDo(r.root, &.{ "add", "a.txt" });
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"Two\"}}");
    try r.settle();
    try expectGit(r.root, &.{ "log", "-1", "--format=%s" }, "Two\n");
    const after = try r.home.dir.readFileAlloc(std.testing.io, "victim", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("mine\n", after);
}

test "commit (security review): the folder restricted while pre-commit runs: it's stopped, commit-msg never runs, nothing committed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.hook("pre-commit", "#!/bin/sh\nsleep 30\n");
    try r.hook("commit-msg", "#!/bin/sh\ntouch \"$(dirname \"$0\")/ran\"\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try r.h.frame();
    try std.testing.expect(r.h.view.committing.busy());
    try r.h.view.trust.set(std.testing.allocator, r.root, false);
    try r.settle();
    try std.testing.expectEqualStrings("Commit stopped: the folder isn't trusted now.", r.notice());
    try expectGit(r.root, &.{ "log", "--format=%s" }, "first\n");
    try std.testing.expectError(error.FileNotFound, r.tmp.dir.access(std.testing.io, ".git/hooks/ran", .{}));
}

test "commit (#479 review): an amend keeping its message runs commit-msg on that message, its trailer added" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"Two\\n\\nThe body.\"}}");
    try r.settle();
    try r.hook("commit-msg", "#!/bin/sh\nprintf '\\nSigned-off-by: Ada <ada@example.org>\\n' >> \"$1\"\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"amend\": true}}");
    try r.settle();
    try expectGit(r.root, &.{ "log", "-1", "--format=%B" }, "Two\n\nThe body.\n\nSigned-off-by: Ada <ada@example.org>\n\n");
}

test "commit (#479 review): a pre-commit hook that stops the commit still has Source Control read again (it may have staged)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.write("b.txt", "b\n");
    try r.hook("pre-commit", "#!/bin/sh\ngit add b.txt\nexit 1\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"m\"}}");
    try r.settle();
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "The pre-commit hook stopped the commit"));
    _ = nodeWith(&r.h.ui, .treeitem, "Staged 2") orelse return error.TestNotReadAgain;
}

test "commit (#479 review): the branch moved while a hook ran: nothing committed over it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.hook("pre-commit", "#!/bin/sh\nunset GIT_INDEX_FILE\nc=$(git -c user.name=t -c user.email=t@t commit-tree 'HEAD^{tree}' -p HEAD -m elsewhere) && git update-ref refs/heads/main \"$c\"\n");
    try harness.runJsonForTest(&r.h.view, "{\"commit\": {\"message\": \"mine\"}}");
    try r.settle();
    try std.testing.expectEqualStrings("Not committed: HEAD moved meanwhile.", r.notice());
    try expectGit(r.root, &.{ "log", "--format=%s" }, "elsewhere\nfirst\n");
}

test "commit (#479 review): what's typed in the box while a hook runs is kept once it's committed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true, true);
    defer r.deinit();
    try r.hook("pre-commit", "#!/bin/sh\nsleep 0.3\n");
    try r.h.view.scm.box.message.appendSlice(std.testing.allocator, "First");
    try r.h.frame();
    r.h.clickNode(.button, "Commit");
    try r.h.frame();
    try std.testing.expect(r.h.view.committing.busy());
    try r.h.view.scm.box.message.appendSlice(std.testing.allocator, " and more");
    try r.settle();
    try expectGit(r.root, &.{ "log", "-1", "--format=%s" }, "First\n");
    try std.testing.expectEqualStrings("First and more", r.h.view.scm.box.message.items);
}
