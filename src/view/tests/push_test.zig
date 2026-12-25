// SPDX-License-Identifier: MIT

//! Push and Publish (#452): the `push` command and Source Control's
//! Push/Publish Branch button over a bare "server" reached through a fake
//! `ssh`; refusals said; `force_push` only over what was fetched, and the
//! person's alone. Tags, a remote branch deleted, push.default (#465).

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeWith = harness.nodeWith;
const commands = @import("../../commands.zig");

fn git(root: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false" });
    try argv.appendSlice(std.testing.allocator, args);
    const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    defer std.testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn gitDo(root: []const u8, args: []const []const u8) !void {
    std.testing.allocator.free(try git(root, args));
}

fn expectSame(a: []const u8, ra: []const u8, b: []const u8, rb: []const u8) !void {
    const x = try git(a, &.{ "rev-parse", ra });
    defer std.testing.allocator.free(x);
    const y = try git(b, &.{ "rev-parse", rb });
    defer std.testing.allocator.free(y);
    try std.testing.expectEqualStrings(x, y);
}

const fake_ssh =
    \\#!/bin/sh
    \\for last; do :; done
    \\exec sh -c "$last"
    \\
;

const Rig = struct {
    h: Harness,
    p: harness.ProjectFixture,
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    srv_buf: [std.fs.max_path_bytes]u8,
    dst_buf: [std.fs.max_path_bytes]u8,
    them_buf: [std.fs.max_path_bytes]u8,
    prog_buf: [std.fs.max_path_bytes]u8,
    srv: []const u8,
    dst: []const u8,
    them: []const u8,
    n: u32,

    fn init(r: *Rig) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        r.n = 0;
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer r.tmp.cleanup();
        r.root = r.buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.buf)];
        r.srv = try std.fmt.bufPrint(&r.srv_buf, "{s}/srv.git", .{r.root});
        r.dst = try std.fmt.bufPrint(&r.dst_buf, "{s}/dst", .{r.root});
        r.them = try std.fmt.bufPrint(&r.them_buf, "{s}/them", .{r.root});
        try gitDo(r.root, &.{ "init", "-q", "--bare", r.srv });
        // Another clone, pushing over the local transport.
        try gitDo(r.root, &.{ "init", "-q", r.them });
        try gitDo(r.them, &.{ "remote", "add", "origin", r.srv });
        try r.commitIn(r.them);
        try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fake-ssh", .data = fake_ssh, .flags = .{ .permissions = .executable_file } });
        const prog = try std.fmt.bufPrint(&r.prog_buf, "{s}/fake-ssh", .{r.root});
        var cmd: [std.fs.max_path_bytes + 32]u8 = undefined;
        var url: [std.fs.max_path_bytes]u8 = undefined;
        try gitDo(r.root, &.{ "-c", try std.fmt.bufPrint(&cmd, "core.sshCommand={s}", .{prog}), "clone", "-q", try std.fmt.bufPrint(&url, "example.org:{s}", .{r.srv}), r.dst });
        r.h.view.fetcher.ssh_program = prog;
        r.h.view.scm.walk_options.global = .{};
        try r.h.view.setProject(null, r.dst);
        try r.h.w.resize(1200, 700, 1);
        try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}");
        try r.settle();
    }

    fn deinit(r: *Rig) void {
        r.p.deinit(); // before the view it stops the search of
        r.h.deinit();
        r.tmp.cleanup();
    }

    fn commitIn(r: *Rig, dir: []const u8) !void {
        r.n += 1;
        var p: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/f{d}", .{ dir, r.n }), .data = "x\n" });
        try gitDo(dir, &.{ "add", "." });
        try gitDo(dir, &.{ "commit", "-q", "-m", "c" });
    }

    fn settle(r: *Rig) !void {
        var n: usize = 0;
        try r.h.frame();
        while (r.h.view.fetcher.busy() or r.h.view.scm.busy() or r.h.view.scm.stale) : (n += 1) {
            if (n > 10000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try r.h.frame();
        }
        try r.h.frame();
    }

    fn expectNotice(r: *Rig, has: []const u8) !void {
        const t = r.h.view.notice.text();
        if (std.mem.indexOf(u8, t, has) == null) {
            std.debug.print("notice: {s}\n", .{t});
            return error.TestUnexpectedResult;
        }
    }
};

test "push (#452): the command pushes the branch to its upstream; again, up to date" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("Pushed main to origin.");
    try expectSame(r.dst, "main", r.srv, "main");
    try gitDo(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("up to date");
}

test "publish (#452): a branch with no upstream: Publish Branch pushes it and makes it track" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.dst, &.{ "checkout", "-q", "-b", "feature" });
    try r.commitIn(r.dst);
    r.h.view.scm.stale = true;
    try r.settle();
    const b = nodeWith(&r.h.ui, .button, "Publish Branch") orelse return error.TestNoPublish;
    try std.testing.expect(harness.nodeOf(&r.h.ui, .button, "Push") == null);
    r.h.click(.{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 });
    try r.settle();
    try r.expectNotice("Published feature to origin");
    try expectSame(r.dst, "feature", r.srv, "feature");
    const up = try git(r.dst, &.{ "rev-parse", "--abbrev-ref", "feature@{upstream}" });
    defer std.testing.allocator.free(up);
    try std.testing.expectEqualStrings("origin/feature\n", up);
    // Tracking now: the button is Sync (#453).
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Sync") != null);
}

test "push (#452): refused when it isn't a fast-forward; force_push only over what was fetched, and only the person's" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("pull first");
    try expectSame(r.them, "main", r.srv, "main");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, arena.allocator(), 7, "force_push", null));
    // Not fetched: theirs kept.
    try harness.runJsonForTest(&r.h.view, "{\"force_push\": {}}");
    try r.settle();
    try r.expectNotice("since you last fetched");
    try expectSame(r.them, "main", r.srv, "main");
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.settle();
    try harness.runJsonForTest(&r.h.view, "{\"force_push\": {}}");
    try r.settle();
    try r.expectNotice("Pushed main to origin.");
    try expectSame(r.dst, "main", r.srv, "main");
}

test "push tags (#465): Source Control's … menu's Push Tags and the push_tags command push the tags the remote lacks" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.dst, &.{ "tag", "-a", "-m", "one", "v1" });
    // From Source Control's … menu.
    _ = harness.nodeOf(&r.h.ui, .button, "More Actions") orelse return error.TestNoMenu;
    r.h.clickNode(.button, "More Actions");
    try r.h.frame();
    try r.h.frame();
    _ = harness.nodeOf(&r.h.ui, .menuitem, "Push Tags") orelse return error.TestNoPushTags;
    r.h.clickNode(.menuitem, "Push Tags");
    try r.settle();
    try r.expectNotice("Pushed 1 tag to origin.");
    try expectSame(r.dst, "refs/tags/v1", r.srv, "refs/tags/v1");
    try gitDo(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    try harness.runJsonForTest(&r.h.view, "{\"push_tags\": {}}");
    try r.settle();
    try r.expectNotice("up to date");
}

test "push.default (#465): read from the repository's config; nothing refuses, said" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.dst, &.{ "config", "push.default", "nothing" });
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("push.default");
    try gitDo(r.dst, &.{ "config", "push.default", "current" });
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("Pushed main to origin.");
}

test "delete a remote branch (#465): from the branch picker's remote row, asked first; then gone there and here" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "checkout", "-q", "-b", "feature" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "feature" });
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.settle();
    const bb = nodeWith(&r.h.ui, .button, "Branch ") orelse return error.TestNoBranchButton;
    r.h.click(.{ .x = bb.bounds.x + bb.bounds.w / 2, .y = bb.bounds.y + bb.bounds.h / 2 });
    try r.h.frame();
    try r.h.frame();
    r.h.hoverNode(.list_item, "origin/feature");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Delete origin/feature on its remote");
    try r.h.frame();
    try r.h.frame();
    _ = nodeWith(&r.h.ui, .dialog, "Delete Remote Branch") orelse return error.TestNoDialog;
    try std.testing.expect(nodeWith(&r.h.ui, .label, "Delete feature on origin?") != null);
    // Nothing yet.
    try expectSame(r.them, "feature", r.srv, "feature");
    r.h.clickNode(.button, "Delete");
    try r.settle();
    try r.expectNotice("Deleted feature on origin.");
    const there = try git(r.srv, &.{ "for-each-ref", "refs/heads/feature" });
    defer std.testing.allocator.free(there);
    try std.testing.expectEqualStrings("", there);
    const here = try git(r.dst, &.{ "for-each-ref", "refs/remotes/origin/feature" });
    defer std.testing.allocator.free(here);
    try std.testing.expectEqualStrings("", here);
}

test "push options (#465): an untrusted folder's own push.pushOption isn't sent; the user's would be" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try std.testing.expect(!r.h.view.trust.trusts(r.h.view.project.root));
    try gitDo(r.srv, &.{ "config", "receive.advertisePushOptions", "true" });
    var hook: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&hook, "{s}/hooks/pre-receive", .{r.srv}), .data = "#!/bin/sh\nprintf '%s' \"$GIT_PUSH_OPTION_COUNT\" > \"$GIT_DIR/heard\"\n", .flags = .{ .permissions = .executable_file } });
    try gitDo(r.dst, &.{ "config", "push.pushOption", "from-the-folder" });
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("Pushed main to origin.");
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const heard = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&hb, "{s}/heard", .{r.srv}), std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(heard);
    try std.testing.expectEqualStrings("0", heard);
}
