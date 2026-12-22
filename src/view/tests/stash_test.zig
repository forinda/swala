// SPDX-License-Identifier: MIT

//! Stashes (#431): Source Control's Stashes section, the Stash dialog,
//! Apply, Pop and Drop, and a stash's changes shown, checked against
//! git's `stash list` and `fsck`.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;
const stash = @import("../../git/stash.zig");
const commands = @import("../../commands.zig");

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

/// The stash list as git has it, one message a line.
fn listed(root: []const u8) ![]u8 {
    return git(root, &.{ "stash", "list", "--format=%gs" });
}

/// Whether the git on PATH is 2.35 or later (`stash push --staged`).
fn gitHasStaged() !bool {
    const v = try git(".", &.{"--version"});
    defer std.testing.allocator.free(v);
    // "git version 2.56.1"
    var it = std.mem.tokenizeAny(u8, v, " .\n");
    _ = it.next();
    _ = it.next();
    const major = std.fmt.parseInt(u32, it.next() orelse return error.TestBadVersion, 10) catch return error.TestBadVersion;
    const minor = std.fmt.parseInt(u32, it.next() orelse return error.TestBadVersion, 10) catch return error.TestBadVersion;
    return major > 2 or (major == 2 and minor >= 35);
}

const Rig = struct {
    h: Harness,
    p: harness.ProjectFixture,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,

    fn init(r: *Rig, trusted: bool) !void {
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.root_buf)];
        stash.writeStashRepo(r.root) catch |e| return if (e == error.FileNotFound or e == error.SkipZigTest) error.SkipZigTest else e;
        r.h.view.scm.walk_options.global = .{};
        try r.h.view.setProject(null, r.root);
        if (trusted) try r.h.view.trust.set(std.testing.allocator, r.root, true);
        try r.h.w.resize(1200, 700, 1);
        try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}");
        try r.settle();
    }

    fn deinit(r: *Rig) void {
        r.tmp.cleanup();
        r.p.deinit();
        r.h.deinit();
    }

    /// Frames until git and Source Control's read are done.
    fn settle(r: *Rig) !void {
        var n: usize = 0;
        try r.h.frame();
        while (r.h.view.stashes.busy() or r.h.view.scm.busy() or r.h.view.scm.stale or r.h.view.review.busy()) : (n += 1) {
            if (n > 20000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try r.h.frame();
        }
        try r.h.frame();
    }

    fn write(r: *Rig, path: []const u8, data: []const u8) !void {
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn notice(r: *Rig) []const u8 {
        return r.h.view.notice.text();
    }
};

test "stashes (#431): Source Control lists them as git stash list does, folding" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    _ = nodeWith(&r.h.ui, .treeitem, "Stashes 3") orelse return error.TestNoGroup;
    const want = try listed(r.root);
    defer std.testing.allocator.free(want);
    var lines = std.mem.splitScalar(u8, want, '\n');
    var i: usize = 0;
    while (lines.next()) |l| : (i += 1) if (l.len > 0) {
        var b: [300]u8 = undefined;
        const label = try std.fmt.bufPrint(&b, "stash@{{{d}}}: {s}", .{ i, l });
        const n = nodeOf(&r.h.ui, .treeitem, label) orelse {
            std.debug.print("no row {s}\n", .{label});
            return error.TestNoRow;
        };
        try std.testing.expect(std.mem.startsWith(u8, n.description, "Stash, made "));
    };
    // Folded by its header.
    r.h.clickNode(.treeitem, "Stashes 3");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(nodeWith(&r.h.ui, .treeitem, "stash@{0}") == null);
}

test "stashes (#431): Stash… asks for a message and options; Stash Staged stashes only what's staged" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.write("a.txt", "changed\n");
    try r.write("fresh.txt", "untracked\n");
    try harness.runJsonForTest(&r.h.view, "{\"stash\": {}}");
    try r.h.frame();
    try r.h.frame();
    _ = nodeOf(&r.h.ui, .text_input, "Message") orelse return error.TestNoField;
    r.h.w.inject(.{ .text = .init("my work") });
    try r.h.frame();
    r.h.clickNode(.checkbox, "Include untracked files");
    try r.h.frame();
    r.h.clickNode(.button, "Stash");
    try r.settle();
    const top = try git(r.root, &.{ "stash", "list", "-1", "--format=%gs" });
    defer std.testing.allocator.free(top);
    try std.testing.expectEqualStrings("On main: my work\n", top);
    // Both went with it: the work tree is clean.
    try expectGit(r.root, &.{ "status", "--porcelain" }, "");
    try std.testing.expectEqualStrings("Stashed your changes.", r.notice());
    try expectGit(r.root, &.{ "fsck", "--no-progress", "--no-dangling" }, "");
    // Nothing left to stash: said.
    try harness.runJsonForTest(&r.h.view, "{\"stash\": {\"message\": \"again\"}}");
    try r.settle();
    try std.testing.expectEqualStrings("Nothing to stash: there are no local changes.", r.notice());
    // Stash Staged: the staged file goes, the other change stays.
    try r.write("a.txt", "staged\n");
    try r.write("c.txt", "not staged\n");
    try expectGit(r.root, &.{ "add", "a.txt" }, "");
    try harness.runJsonForTest(&r.h.view, "{\"stash\": {\"staged\": true, \"message\": \"only staged\"}}");
    try r.settle();
    // git ≥ 2.35 has --staged; an older one fails, only it skipped.
    if (!try gitHasStaged()) return;
    try std.testing.expectEqualStrings("Stashed your changes.", r.notice());
    try expectGit(r.root, &.{ "status", "--porcelain" }, " M c.txt\n");
    const now = try git(r.root, &.{ "stash", "list", "-1", "--format=%gs" });
    defer std.testing.allocator.free(now);
    try std.testing.expectEqualStrings("On main: only staged\n", now);
}

test "stashes (#431): Apply keeps it, Pop drops it, Drop asks first; as git stash list then says" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    // stash@{2}, the work tree one: Apply from its row.
    const row = nodeWith(&r.h.ui, .treeitem, "stash@{2}") orelse return error.TestNoRow;
    r.h.w.inject(.{ .pointer_motion = .{ .x = row.bounds.x + row.bounds.w / 2, .y = row.bounds.y + row.bounds.h / 2 } });
    try r.h.frame();
    try r.h.frame();
    const apply = nodeOf(&r.h.ui, .button, "Apply stash@{2}") orelse return error.TestNoApply;
    r.h.click(.{ .x = apply.bounds.x + apply.bounds.w / 2, .y = apply.bounds.y + apply.bounds.h / 2 });
    try r.settle();
    try std.testing.expectEqualStrings("Applied stash@{2}; it's kept.", r.notice());
    try expectGit(r.root, &.{ "status", "--porcelain" }, " M a.txt\n D b.txt\n");
    const after_apply = try listed(r.root);
    defer std.testing.allocator.free(after_apply);
    try std.testing.expectEqual(3, std.mem.count(u8, after_apply, "\n"));
    // Pop from a command, the work tree put back first.
    _ = try git(r.root, &.{ "checkout", "--", "." });
    try harness.runJsonForTest(&r.h.view, "{\"stash_pop\": {\"index\": 2}}");
    try r.settle();
    try std.testing.expectEqualStrings("Applied and dropped stash@{2}.", r.notice());
    const after_pop = try listed(r.root);
    defer std.testing.allocator.free(after_pop);
    try std.testing.expectEqual(2, std.mem.count(u8, after_pop, "\n"));
    // Drop asks; Cancel keeps it, Drop drops it.
    try harness.runJsonForTest(&r.h.view, "{\"stash_drop\": {}}");
    try r.h.frame();
    try r.h.frame();
    _ = nodeWith(&r.h.ui, .dialog, "Drop Stash?") orelse return error.TestNoQuestion;
    r.h.clickNode(.button, "Cancel");
    try r.settle();
    try std.testing.expect(r.h.view.stashes.drop == null);
    try harness.runJsonForTest(&r.h.view, "{\"stash_drop\": {}}");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Drop");
    try r.settle();
    try std.testing.expectEqualStrings("Dropped stash@{0}.", r.notice());
    try expectGit(r.root, &.{ "stash", "list", "--format=%gs" }, "On main: with a message\n");
    try expectGit(r.root, &.{ "fsck", "--no-progress", "--no-dangling" }, "");
}

test "stashes (#431): a conflict on apply is said and the stash kept; the stashes changing since refuses" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    // main moves a.txt's second line, which stash@{2} changes too.
    try r.write("a.txt", "one\nTWO\n");
    _ = try git(r.root, &.{ "commit", "-q", "-am", "theirs" });
    try r.settle();
    try harness.runJsonForTest(&r.h.view, "{\"stash_apply\": {\"index\": 2}}");
    try r.settle();
    try std.testing.expectEqualStrings("Applied stash@{2} with conflicts: resolve them in Source Control; the stash is kept.", r.notice());
    const still = try listed(r.root);
    defer std.testing.allocator.free(still);
    try std.testing.expectEqual(3, std.mem.count(u8, still, "\n"));
    // A stash's place changes under a row: nothing done.
    _ = try git(r.root, &.{ "reset", "-q", "--hard" });
    const old = r.h.view.scm.status.?.stashes[0];
    _ = try git(r.root, &.{ "stash", "drop", "-q" });
    try @import("../stashes.zig").act(&r.h.view, .drop, .{ .index = 0, .oid = old.oid });
    try std.testing.expectEqualStrings("The stashes changed since they were listed: nothing done; look again.", r.notice());
    try std.testing.expect(!r.h.view.stashes.busy());
}

test "stashes (#431): refused in a folder that isn't trusted, for agents too, and over unsaved edits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, arena.allocator(), 7, "stash_pop", null));
    try harness.runJsonForTest(&r.h.view, "{\"stash_pop\": {}}");
    try std.testing.expect(!r.h.view.stashes.busy());
    try std.testing.expect(std.mem.indexOf(u8, r.notice(), "trust the folder first") != null);
    try r.h.view.trust.set(std.testing.allocator, r.root, true);
    // A file open with unsaved edits: the stash would take the disk's.
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    _ = try r.h.view.openFile(try std.fmt.bufPrint(&pb, "{s}/a.txt", .{r.root}));
    defer r.h.view.show(&r.h.editor, null, null) catch {};
    try harness.runJsonForTest(&r.h.view, "{\"insert\": {\"text\": \"edit\"}}");
    try harness.runJsonForTest(&r.h.view, "{\"stash_pop\": {}}");
    try std.testing.expect(!r.h.view.stashes.busy());
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "Save or undo your edits first"));
    try std.testing.expectError(error.BadArguments, commands.run(&r.h.view, arena.allocator(), 7, "stash", try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"message\": \"two\\nlines\"}", .{})));
    try std.testing.expectError(error.BadArguments, commands.run(&r.h.view, arena.allocator(), 7, "stash_apply", try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"index\": -1}", .{})));
}

test "stashes (#431 review): git runs only where the work tree and its git folder are trusted, not a folder inside" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // The folder open is inside the work tree: trusting it isn't enough.
    try r.tmp.dir.createDirPath(std.testing.io, "sub");
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sb, "{s}/sub", .{r.root});
    try r.h.view.setProject(null, sub);
    try r.h.view.trust.set(std.testing.allocator, sub, true);
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, arena.allocator(), 7, "stash_pop", null));
    try harness.runJsonForTest(&r.h.view, "{\"stash_pop\": {}}");
    try std.testing.expect(!r.h.view.stashes.busy());
    try std.testing.expect(std.mem.indexOf(u8, r.notice(), "trust the folder first") != null);
    // A linked worktree trusted, its repository's git folder not.
    _ = try git(r.root, &.{ "worktree", "add", "-q", "--detach", "wt" });
    var wb: [std.fs.max_path_bytes]u8 = undefined;
    const wt = try std.fmt.bufPrint(&wb, "{s}/wt", .{r.root});
    try r.h.view.setProject(null, wt);
    try r.h.view.trust.set(std.testing.allocator, wt, true);
    try harness.runJsonForTest(&r.h.view, "{\"stash_pop\": {}}");
    try std.testing.expect(!r.h.view.stashes.busy());
    try std.testing.expect(std.mem.indexOf(u8, r.notice(), "trust the folder first") != null);
}

test "stashes (#431): a stash chosen shows its changes in Review Changes, read-only" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"show_stash\": {\"index\": 2}}");
    try r.settle();
    _ = nodeWith(&r.h.ui, .list, "Changes in stash@{2}") orelse return error.TestNoReview;
    // a.txt's change and b.txt's deletion, as git stash show has them.
    _ = nodeWith(&r.h.ui, .list_item, "a.txt: 1 added, 1 removed") orelse return error.TestNoFile;
    _ = nodeWith(&r.h.ui, .list_item, "b.txt: 1 removed") orelse return error.TestNoFile;
    try harness.runJsonForTest(&r.h.view, "{\"revert_change\": {}}");
    try std.testing.expect(std.mem.startsWith(u8, r.notice(), "A stash's changes aren't reverted"));
    // Review Changes again: HEAD's.
    try harness.runJsonForTest(&r.h.view, "{\"review_changes\": {}}");
    try r.settle();
    try std.testing.expect(r.h.view.review.stash == null);
    try std.testing.expect(nodeWith(&r.h.ui, .list, "Changes in stash@{2}") == null);
}

test "stashes (#478 review): Apply names the stash by its commit, which another stash pushed can't move" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    // git through a script that writes down its arguments.
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const script = try std.fmt.bufPrint(&pb, "{s}/git.sh", .{r.root});
    try r.write("git.sh", "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$(dirname \"$0\")/args\"\nexec git \"$@\"\n");
    try r.tmp.dir.setFilePermissions(std.testing.io, "git.sh", .executable_file, .{});
    r.h.view.stashes.program = script;
    const oid = r.h.view.scm.status.?.stashes[2].oid;
    try harness.runJsonForTest(&r.h.view, "{\"stash_apply\": {\"index\": 2}}");
    try r.settle();
    try std.testing.expectEqualStrings("Applied stash@{2}; it's kept.", r.notice());
    const args = try r.tmp.dir.readFileAlloc(std.testing.io, "args", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(args);
    const hex = @import("../../git/object.zig").hex(oid);
    try std.testing.expect(std.mem.indexOf(u8, args, &hex) != null);
}

test "stashes (#478 review): another folder opened ends a Drop Stash? asked in the old one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"stash_drop\": {}}");
    try r.h.frame();
    try r.h.frame();
    _ = nodeWith(&r.h.ui, .dialog, "Drop Stash?") orelse return error.TestNoQuestion;
    try r.tmp.dir.createDirPath(std.testing.io, "other");
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.setProject(null, try std.fmt.bufPrint(&ob, "{s}/other", .{r.root}));
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.stashes.drop == null);
    try std.testing.expect(nodeWith(&r.h.ui, .dialog, "Drop Stash?") == null);
}

test "stashes (#478 review): another folder opened ends a Stash Changes asked in the old one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"stash\": {}}");
    try r.h.frame();
    try r.h.frame();
    _ = nodeWith(&r.h.ui, .dialog, "Stash Changes") orelse return error.TestNoQuestion;
    try r.tmp.dir.createDirPath(std.testing.io, "other");
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.setProject(null, try std.fmt.bufPrint(&ob, "{s}/other", .{r.root}));
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(!r.h.view.stashes.asking);
    try std.testing.expect(nodeWith(&r.h.ui, .dialog, "Stash Changes") == null);
}

test "stashes (#478 review): another folder opened drops the stash Review Changes showed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"show_stash\": {\"index\": 2}}");
    try r.settle();
    try std.testing.expect(r.h.view.review.stash != null);
    try r.tmp.dir.createDirPath(std.testing.io, "other");
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.setProject(null, try std.fmt.bufPrint(&ob, "{s}/other", .{r.root}));
    try std.testing.expect(r.h.view.review.stash == null);
    try std.testing.expect(r.h.view.review.result == null);
}
