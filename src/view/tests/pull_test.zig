// SPDX-License-Identifier: MIT

//! Pull and Sync (#453): the `pull`, `sync` and `publish_branch` commands
//! and Source Control's Pull, Sync and Publish Branch buttons over a bare
//! "server" reached through a fake `ssh`: a fast-forward pulled, a
//! diverged branch or a change in the way said and nothing moved, Sync's
//! label from how far apart the branch and its upstream are, the
//! "Tracks origin/main · fetched just now" line, and the buttons disabled
//! with why while a job runs.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeWith = harness.nodeWith;

fn git(root: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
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

fn rev(dir: []const u8, what: []const u8) ![]u8 {
    return git(dir, &.{ "rev-parse", what });
}

test "pull (#453): fetches the upstream and fast-forwards the branch, its files with it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("Pulled 1 commit from origin/main into main.");
    try expectSame(r.dst, "main", r.srv, "main");
    try expectSame(r.dst, "origin/main", r.srv, "main");
    var p: [std.fs.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, try std.fmt.bufPrint(&p, "{s}/f2", .{r.dst}), .{});
    const st = try git(r.dst, &.{ "status", "--porcelain" });
    defer std.testing.allocator.free(st);
    try std.testing.expectEqualStrings("", st);
    // Again: up to date.
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("main is up to date with origin/main.");
}

test "pull (#453): a diverged branch is said and left to git; nothing moves but the fetch" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try r.commitIn(r.dst);
    const before = try rev(r.dst, "main");
    defer std.testing.allocator.free(before);
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("diverged");
    try r.expectNotice("with git");
    const after = try rev(r.dst, "main");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    try expectSame(r.dst, "origin/main", r.srv, "main");
}

test "pull (#453): refused, naming the file, when a local change would be lost" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/f1", .{r.them}), .data = "theirs\n" });
    try gitDo(r.them, &.{ "commit", "-q", "-am", "theirs" });
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/f1", .{r.dst}), .data = "mine\n" });
    const before = try rev(r.dst, "main");
    defer std.testing.allocator.free(before);
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("Can't pull origin/main: your changes to f1 would be lost");
    const after = try rev(r.dst, "main");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    const mine = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&p, "{s}/f1", .{r.dst}), std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(mine);
    try std.testing.expectEqualStrings("mine\n", mine);
}

test "sync (#453): the button says what it will do; ahead only: pulls nothing, pushes, one notice" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try std.testing.expect(nodeWith(&r.h.ui, .label, "Tracks origin/main") != null);
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Sync") != null);
    try r.commitIn(r.dst);
    r.h.view.scm.stale = true;
    try r.settle();
    const b = nodeWith(&r.h.ui, .button, "Push 1") orelse return error.TestNoSync;
    r.h.click(.{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 });
    try r.settle();
    try r.expectNotice("main is up to date with origin/main. Pushed main to origin.");
    try expectSame(r.dst, "main", r.srv, "main");
    try std.testing.expect(nodeWith(&r.h.ui, .label, "Tracks origin/main · fetched just now") != null);
}

test "sync (#453): behind and ahead reads Pull 1, then push 2; pressed, the divergence is said and nothing is pushed" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try r.commitIn(r.dst);
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.settle();
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Pull 1") != null);
    const b = nodeWith(&r.h.ui, .button, "Pull 1, then push 2") orelse return error.TestNoSync;
    r.h.click(.{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 });
    try r.settle();
    try r.expectNotice("diverged");
    try expectSame(r.them, "main", r.srv, "main");
}

test "sync (#453): behind only: pulled, then nothing to push" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try harness.runJsonForTest(&r.h.view, "{\"sync\": {}}");
    try r.settle();
    try r.expectNotice("Pulled 1 commit from origin/main into main. main is up to date with origin: nothing to push.");
    try expectSame(r.dst, "main", r.srv, "main");
}

test "sync (#453, #465): its push follows push.default as Push does; nothing refuses, said, and pushes nothing" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.dst, &.{ "config", "push.default", "nothing" });
    try r.commitIn(r.dst);
    const before = try rev(r.srv, "main");
    defer std.testing.allocator.free(before);
    try harness.runJsonForTest(&r.h.view, "{\"sync\": {}}");
    try r.settle();
    try r.expectNotice("push.default");
    const after = try rev(r.srv, "main");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "pull, sync (#453): disabled with why while a job runs; publish_branch only for a branch without an upstream" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const J = std.meta.Child(std.meta.Child(@TypeOf(r.h.view.fetcher.job)));
    var j: J = .{ .gpa = std.testing.allocator, .io = std.testing.io, .root = &.{}, .env = undefined, .places = undefined, .home = null, .xdg = null, .trusted = false, .quiet = true, .ssh_program = &.{}, .wake = undefined, .op = .push };
    r.h.view.fetcher.job = &j;
    errdefer r.h.view.fetcher.job = null;
    try r.h.frame();
    for ([_][]const u8{ "Pull", "Sync" }) |name| {
        const n = nodeWith(&r.h.ui, .button, name) orelse return error.TestNoButton;
        try std.testing.expect(n.state.disabled);
        try std.testing.expect(std.mem.indexOf(u8, n.description, "push is under way") != null);
    }
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Cancel Push") != null);
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.expectNotice("under way");
    r.h.view.fetcher.job = null;
    // Tracking already: publish_branch says so and pushes nothing.
    try harness.runJsonForTest(&r.h.view, "{\"publish_branch\": {}}");
    try r.settle();
    try r.expectNotice("main is published already: it tracks origin/main");
    // A branch without one: pull says so; publish_branch publishes it.
    try gitDo(r.dst, &.{ "checkout", "-q", "-b", "feature" });
    r.h.view.scm.stale = true;
    try r.settle();
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Pull") == null);
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("feature has no upstream");
    try harness.runJsonForTest(&r.h.view, "{\"publish_branch\": {}}");
    try r.settle();
    try r.expectNotice("Published feature to origin");
}

test "pull (#453 review): a pull that ends after another folder opened moves nothing there" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    // A second clone, behind the server too.
    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buf, "{s}/other", .{r.root});
    try gitDo(r.root, &.{ "clone", "-q", r.srv, other });
    try gitDo(other, &.{ "reset", "-q", "--hard", "HEAD~1" });
    const before = try rev(other, "main");
    defer std.testing.allocator.free(before);
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.h.view.setProject(null, other);
    // Source Control shown there too (a folder opened hides it).
    if (!r.h.view.scm.shown) try harness.runJsonForTest(&r.h.view, "{\"toggle_source_control\": {}}");
    try r.settle();
    try r.expectNotice("another folder");
    const after = try rev(other, "main");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "pull (#453 review): trust taken back before the fast-forward stops it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    const before = try rev(r.dst, "main");
    defer std.testing.allocator.free(before);
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    // The fetch done, no frame yet: then trust goes.
    var n: usize = 0;
    while (!r.h.view.fetcher.job.?.done.load(.acquire)) : (n += 1) {
        if (n > 20000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try r.h.view.trust.set(std.testing.allocator, r.dst, false);
    try r.settle();
    try r.expectNotice("trusted");
    const after = try rev(r.dst, "main");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "pull, sync (#453 review): another repository than the job's isn't fast-forwarded; Sync's push refuses another branch" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var buf: [600]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@import("../branches.zig").Pulled.stopped, try @import("../branches.zig").fastForward(&r.h.view, "main", "/elsewhere/.git", "refs/remotes/origin/main", &w));
    try r.expectNotice("another repository");
    try r.commitIn(r.dst);
    try gitDo(r.dst, &.{ "checkout", "-q", "-b", "feature" });
    try @import("../fetching.zig").startSyncPush(&r.h.view, "main", "");
    try r.settle();
    try r.expectNotice("isn't checked out now");
    const theirs = try rev(r.srv, "main");
    defer std.testing.allocator.free(theirs);
    const ours = try rev(r.dst, "main");
    defer std.testing.allocator.free(ours);
    try std.testing.expect(!std.mem.eql(u8, theirs, ours));
}

test "push, pull (#463): a remote on this machine, through git's own services and no ssh" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.dst, &.{ "remote", "set-url", "origin", r.srv });
    r.h.view.fetcher.ssh_program = "/nonexistent/ssh";
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("Pushed main to origin.");
    try expectSame(r.dst, "main", r.srv, "main");
    try gitDo(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("Pulled 1 commit from origin/main into main.");
    try expectSame(r.dst, "main", r.srv, "main");
}

test "push, fetch (#463 review): a remote on this machine only from a trusted folder; its hooks never run untrusted" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.dst, &.{ "remote", "set-url", "origin", r.srv });
    var hook_buf: [std.fs.max_path_bytes]u8 = undefined;
    var ran_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ran = try std.fmt.bufPrint(&ran_buf, "{s}/hook-ran", .{r.root});
    var body_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&hook_buf, "{s}/hooks/pre-receive", .{r.srv}), .data = try std.fmt.bufPrint(&body_buf, "#!/bin/sh\ntouch '{s}'\n", .{ran}), .flags = .{ .permissions = .executable_file } });
    try r.commitIn(r.dst);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("trust");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, ran, .{}));
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.settle();
    try r.expectNotice("trust");
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("trust");
    // Trusted: pushed, and the hook (the repository's own) runs.
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try r.expectNotice("Pushed main to origin.");
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, ran, .{});
}

/// What `after_apply` saw during a pull: the branch's lock held.
var pull_saw_lock = false;
var pull_lock_path: [std.fs.max_path_bytes]u8 = undefined;
var pull_lock_len: usize = 0;

var pull_saw_head = false;
var pull_head_path: [std.fs.max_path_bytes]u8 = undefined;
var pull_head_len: usize = 0;

fn seePullLock(_: *@import("../../git/Repo.zig")) void {
    pull_saw_lock = if (std.Io.Dir.cwd().statFile(std.testing.io, pull_lock_path[0..pull_lock_len], .{})) |_| true else |_| false;
    pull_saw_head = if (std.Io.Dir.cwd().statFile(std.testing.io, pull_head_path[0..pull_head_len], .{})) |_| true else |_| false;
}

test "pull (#453, #470): the branch's lock and HEAD's held across the checkout, let go after" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    const lock = try std.fmt.bufPrint(&pull_lock_path, "{s}/.git/refs/heads/main.lock", .{r.dst});
    pull_lock_len = lock.len;
    pull_saw_lock = false;
    // HEAD's too (#478 review): no switch in the middle.
    const head_lock = try std.fmt.bufPrint(&pull_head_path, "{s}/.git/HEAD.lock", .{r.dst});
    pull_head_len = head_lock.len;
    pull_saw_head = false;
    const branches = @import("../branches.zig");
    branches.after_apply = seePullLock;
    defer branches.after_apply = null;
    try harness.runJsonForTest(&r.h.view, "{\"pull\": {}}");
    try r.settle();
    try r.expectNotice("Pulled 1 commit from origin/main into main.");
    try std.testing.expect(pull_saw_lock);
    try std.testing.expect(pull_saw_head);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, lock, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, head_lock, .{}));
}

test "pull (#478 review): cancelled after its fetch, before the frame takes it: nothing fast-forwarded" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
    try r.commitIn(r.them);
    try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
    const before = try rev(r.dst, "main");
    defer std.testing.allocator.free(before);
    try harness.runJsonForTest(&r.h.view, "{\"sync\": {}}");
    var n: usize = 0;
    while (!r.h.view.fetcher.job.?.done.load(.acquire)) : (n += 1) {
        if (n > 20000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    r.h.view.fetcher.cancel();
    try r.settle();
    try r.expectNotice("cancelled");
    const after = try rev(r.dst, "main");
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    // The fetch it did is kept.
    try expectSame(r.dst, "origin/main", r.srv, "main");
}

test "pull (#478 review): an upstream other than the one fetched isn't fast-forwarded to" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var buf: [600]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    const git_dir = try std.fmt.bufPrint(&gb, "{s}/.git", .{r.dst});
    const branches = @import("../branches.zig");
    try std.testing.expectEqual(branches.Pulled.stopped, try branches.fastForward(&r.h.view, "main", git_dir, "refs/remotes/backup/main", &w));
    try r.expectNotice("upstream");
    // The one fetched: on its way.
    try std.testing.expectEqual(branches.Pulled.up_to_date, try branches.fastForward(&r.h.view, "main", git_dir, "refs/remotes/origin/main", &w));
}

test "pull and sync (#478 review): a refspec that keeps fetch from updating the upstream stops them, said; nothing moved or pushed" {
    for ([_][]const u8{ "^refs/heads/main", "refs/heads/main" }) |first| {
        var r: Rig = undefined;
        try r.init();
        defer r.deinit();
        // The remote's main moves on; ours has a commit of its own too.
        try gitDo(r.them, &.{ "pull", "-q", "origin", "main" });
        try r.commitIn(r.them);
        try gitDo(r.them, &.{ "push", "-q", "origin", "main" });
        try r.commitIn(r.dst);
        try gitDo(r.dst, &.{ "config", "--unset-all", "remote.origin.fetch" });
        try gitDo(r.dst, &.{ "config", "--add", "remote.origin.fetch", first });
        try gitDo(r.dst, &.{ "config", "--add", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*" });
        const before = try rev(r.dst, "main");
        defer std.testing.allocator.free(before);
        const srv_before = try rev(r.srv, "main");
        defer std.testing.allocator.free(srv_before);
        for ([_][]const u8{ "{\"pull\": {}}", "{\"sync\": {}}" }) |cmd| {
            try harness.runJsonForTest(&r.h.view, cmd);
            try r.settle();
            try r.expectNotice("don't update refs/remotes/origin/main");
            const after = try rev(r.dst, "main");
            defer std.testing.allocator.free(after);
            try std.testing.expectEqualStrings(before, after);
            const srv_after = try rev(r.srv, "main");
            defer std.testing.allocator.free(srv_after);
            try std.testing.expectEqualStrings(srv_before, srv_after);
        }
    }
}
