// SPDX-License-Identifier: MIT

//! Fetch (#451): the `fetch` command over a fixture "server" reached
//! through a fake `ssh`, its progress in the status bar, Cancel, the
//! result said, "Fetched just now" under the branch button, and
//! `git.autofetch`.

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

const fake_ssh =
    \\#!/bin/sh
    \\for last; do :; done
    \\exec sh -c "$last"
    \\
;

/// Says nothing until killed: a fetch to cancel.
const slow_ssh =
    \\#!/bin/sh
    \\exec sleep 30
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
    prog_buf: [std.fs.max_path_bytes]u8,
    srv: []const u8,
    dst: []const u8,

    fn init(r: *Rig, ssh: []const u8) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer r.tmp.cleanup();
        r.root = r.buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.buf)];
        try r.tmp.dir.createDirPath(std.testing.io, "srv");
        try r.tmp.dir.createDirPath(std.testing.io, "dst");
        r.srv = try std.fmt.bufPrint(&r.srv_buf, "{s}/srv", .{r.root});
        r.dst = try std.fmt.bufPrint(&r.dst_buf, "{s}/dst", .{r.root});
        try gitDo(r.srv, &.{ "init", "-q" });
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "srv/a", .data = "1\n" });
        try gitDo(r.srv, &.{ "add", "." });
        try gitDo(r.srv, &.{ "commit", "-q", "-m", "one" });
        try gitDo(r.dst, &.{ "init", "-q" });
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dst/b", .data = "b\n" });
        try gitDo(r.dst, &.{ "add", "." });
        try gitDo(r.dst, &.{ "commit", "-q", "-m", "local" });
        var url: [std.fs.max_path_bytes]u8 = undefined;
        try gitDo(r.dst, &.{ "remote", "add", "origin", try std.fmt.bufPrint(&url, "example.org:{s}", .{r.srv}) });
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fake-ssh", .data = ssh, .flags = .{ .permissions = .executable_file } });
        r.h.view.fetcher.ssh_program = try std.fmt.bufPrint(&r.prog_buf, "{s}/fake-ssh", .{r.root});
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

    /// Frames until no fetch or status read is under way.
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
};

test "fetch (#451): the command fetches origin, says so, and Source Control says when" {
    var r: Rig = undefined;
    try r.init(fake_ssh);
    defer r.deinit();
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Fetch") != null);
    try std.testing.expect(nodeWith(&r.h.ui, .label, "Fetched") == null);
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try std.testing.expect(r.h.view.fetcher.busy());
    try r.settle();
    const notice = r.h.view.notice.text();
    if (std.mem.indexOf(u8, notice, "Fetched: 1 new.") == null) {
        std.debug.print("notice: {s}\n", .{notice});
        return error.TestUnexpectedResult;
    }
    const want = try git(r.srv, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(want);
    const got = try git(r.dst, &.{ "rev-parse", "refs/remotes/origin/main" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expect(nodeWith(&r.h.ui, .label, "Fetched just now") != null);
    // Again: nothing new.
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.settle();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "up to date") != null);
}

test "fetch (#451): an agent or remote client fetches only in a trusted folder" {
    var r: Rig = undefined;
    try r.init(fake_ssh);
    defer r.deinit();
    const commands = @import("../../commands.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, arena.allocator(), 7, "fetch", null));
    try std.testing.expect(!r.h.view.fetcher.busy());
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    _ = try commands.run(&r.h.view, arena.allocator(), 7, "fetch", null);
    try std.testing.expect(r.h.view.fetcher.busy());
    try r.settle();
}

test "fetch (#451): progress in the status bar, a button that cancels it" {
    var r: Rig = undefined;
    try r.init(slow_ssh);
    defer r.deinit();
    r.h.view.status_bar_shown = true;
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.h.frame();
    try r.h.frame();
    const b = nodeWith(&r.h.ui, .button, "Fetching origin") orelse return error.TestNoProgress;
    try std.testing.expect(nodeWith(&r.h.ui, .button, "Cancel Fetch") != null);
    r.h.click(.{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 });
    try r.settle();
    try std.testing.expectEqualStrings("Fetch cancelled.", r.h.view.notice.text());
    const refs = try git(r.dst, &.{ "for-each-ref", "refs/remotes" });
    defer std.testing.allocator.free(refs);
    try std.testing.expectEqualStrings("", refs);
}

test "fetch (#451): a remote that fails is said; git.autofetch fetches on its own in a trusted folder, quietly" {
    var r: Rig = undefined;
    try r.init(fake_ssh);
    defer r.deinit();
    try gitDo(r.dst, &.{ "remote", "set-url", "origin", "example.org:/no/such/repo" });
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.settle();
    try std.testing.expect(std.mem.startsWith(u8, r.h.view.notice.text(), "Couldn't fetch origin: "));
    var url: [std.fs.max_path_bytes]u8 = undefined;
    try gitDo(r.dst, &.{ "remote", "set-url", "origin", try std.fmt.bufPrint(&url, "example.org:{s}", .{r.srv}) });
    r.h.view.notice.len = 0;
    r.h.view.options.git_autofetch = true;
    // Not in a folder that isn't trusted.
    try r.h.frame();
    try std.testing.expect(!r.h.view.fetcher.busy());
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    try r.h.frame();
    try std.testing.expect(r.h.view.fetcher.busy());
    try r.settle();
    try std.testing.expectEqualStrings("", r.h.view.notice.text());
    const got = try git(r.dst, &.{ "for-each-ref", "--format=%(refname)", "refs/remotes" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("refs/remotes/origin/main\n", got);
    // Not again until it's due.
    try r.h.frame();
    try std.testing.expect(!r.h.view.fetcher.busy());
}

test "fetch (#469): trust taken back stops a fetch that started trusted" {
    var r: Rig = undefined;
    try r.init(slow_ssh);
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    try harness.runJsonForTest(&r.h.view, "{\"fetch\": {}}");
    try r.h.frame();
    try std.testing.expect(r.h.view.fetcher.busy());
    try r.h.view.trust.set(std.testing.allocator, r.dst, false);
    try r.settle();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "isn't trusted") != null);
}

test "push (#469): the status bar's button says it cancels the push" {
    var r: Rig = undefined;
    try r.init(slow_ssh);
    defer r.deinit();
    r.h.view.status_bar_shown = true;
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.h.frame();
    try r.h.frame();
    const b = nodeWith(&r.h.ui, .button, "Pushing to origin") orelse return error.TestNoProgress;
    try std.testing.expectEqualStrings("Press to cancel the push", b.description);
    r.h.view.fetcher.cancel();
    try r.settle();
}

test "fetch (#469): an autofetch due while a push runs asks for no frames till that ends" {
    var r: Rig = undefined;
    try r.init(fake_ssh);
    defer r.deinit();
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    r.h.view.options.git_autofetch = true;
    try r.h.frame(); // the status read, the autofetch started
    try r.settle();
    const J = std.meta.Child(std.meta.Child(@TypeOf(r.h.view.fetcher.job)));
    var j: J = .{ .gpa = std.testing.allocator, .io = std.testing.io, .root = &.{}, .env = undefined, .places = undefined, .home = null, .xdg = null, .trusted = false, .quiet = true, .ssh_program = &.{}, .wake = undefined, .op = .push };
    r.h.view.fetcher.job = &j;
    defer r.h.view.fetcher.job = null;
    r.h.view.fetcher.last_auto_ms = -1_000_000_000; // long due
    var f = try r.h.built();
    _ = &f;
    if (f.redraw_in) |ms| try std.testing.expect(ms > 0);
}

test "push (#469): an upstream remote that isn't configured stops the push; origin isn't taken in its place" {
    var r: Rig = undefined;
    try r.init(fake_ssh);
    defer r.deinit();
    try gitDo(r.dst, &.{ "config", "branch.main.remote", "private" });
    try gitDo(r.dst, &.{ "config", "branch.main.merge", "refs/heads/main" });
    try gitDo(r.dst, &.{ "commit", "-q", "--allow-empty", "-m", "local" });
    try harness.runJsonForTest(&r.h.view, "{\"push\": {}}");
    try r.settle();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "private") != null);
    const theirs = try git(r.srv, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(theirs);
    const ours = try git(r.dst, &.{ "rev-parse", "main" });
    defer std.testing.allocator.free(ours);
    try std.testing.expect(!std.mem.eql(u8, theirs, ours));
}

test "fetch (#469): an autofetch that couldn't update the branch checked out says so" {
    var r: Rig = undefined;
    try r.init(fake_ssh);
    defer r.deinit();
    try gitDo(r.dst, &.{ "branch", "-M", "main" });
    try gitDo(r.dst, &.{ "config", "remote.origin.fetch", "+refs/heads/main:refs/heads/main" });
    r.h.view.notice.len = 0;
    try r.h.view.trust.set(std.testing.allocator, r.dst, true);
    r.h.view.options.git_autofetch = true;
    try r.h.frame();
    try std.testing.expect(r.h.view.fetcher.busy());
    try r.settle();
    if (std.mem.indexOf(u8, r.h.view.notice.text(), "checked out") == null) {
        std.debug.print("notice: {s}\n", .{r.h.view.notice.text()});
        return error.TestUnexpectedResult;
    }
}
