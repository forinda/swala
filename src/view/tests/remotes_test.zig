// SPDX-License-Identifier: MIT

//! Remotes (#454): Source Control's … menu and `manage_remotes` open the
//! Remotes popup; remotes listed with their URLs, added, renamed and
//! removed (asked first) from it and as commands, checked against git.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;
const refs = @import("../../git/refs.zig");
const commands = @import("../../commands.zig");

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

    /// Opens the popup from Source Control's … menu.
    fn open(r: *Rig) !void {
        _ = nodeOf(&r.h.ui, .button, "More Actions") orelse return error.TestNoMenu;
        r.h.clickNode(.button, "More Actions");
        try r.h.frame();
        try r.h.frame();
        _ = nodeOf(&r.h.ui, .menuitem, "Remotes…") orelse return error.TestNoMenuItem;
        r.h.clickNode(.menuitem, "Remotes…");
        for (0..3) |_| try r.h.frame();
    }

    fn typeEnter(r: *Rig, text: []const u8) !void {
        r.h.key(.a, .{ .ctrl = true });
        r.h.w.inject(.{ .text = .init(text) });
        try r.h.frame();
        r.h.key(.enter, .{});
        try r.h.frame();
        try r.h.frame();
    }
};

const field = "Find a remote, or type a name to add one";

test "remotes (#454): the … menu opens Remotes: each remote with its fetch and push URLs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    std.testing.allocator.free(try git(r.root, &.{ "remote", "add", "up", "https://example.com/up.git" }));
    std.testing.allocator.free(try git(r.root, &.{ "remote", "set-url", "--push", "up", "ssh://git@example.com/up.git" }));
    // A password in a URL is never shown (screen readers, screenshots).
    std.testing.allocator.free(try git(r.root, &.{ "remote", "add", "sec", "https://me:hunter2@example.com/s.git" }));
    try r.open();
    _ = nodeOf(&r.h.ui, .text_input, field) orelse return error.TestNoField;
    try std.testing.expectEqualStrings("Fetch https://***@example.com/s.git, push https://***@example.com/s.git", (nodeOf(&r.h.ui, .list_item, "sec") orelse return error.TestNoRow).description);
    for (r.h.ui.semantics) |n| try std.testing.expect(std.mem.indexOf(u8, n.label, "hunter2") == null and std.mem.indexOf(u8, n.description, "hunter2") == null);
    try std.testing.expectEqualStrings("Fetch /nowhere, push /nowhere", (nodeOf(&r.h.ui, .list_item, "origin") orelse return error.TestNoRow).description);
    try std.testing.expectEqualStrings("Fetch https://example.com/up.git, push ssh://git@example.com/up.git", (nodeOf(&r.h.ui, .list_item, "up") orelse return error.TestNoRow).description);
    r.h.key(.escape, .{});
    try r.h.frame();
    try std.testing.expect(nodeOf(&r.h.ui, .text_input, field) == null);
}

test "remotes (#454): added (a URL that runs a helper refused), renamed, removed (asked) from the popup" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    // Added: a name, Enter, its URL, Enter.
    try r.open();
    try r.typeEnter("fork");
    _ = nodeOf(&r.h.ui, .text_input, "URL for fork") orelse return error.TestNoUrlField;
    try r.typeEnter("ext::sh -c touch% /tmp/x");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "isn't one swala adds") != null);
    _ = nodeOf(&r.h.ui, .text_input, "URL for fork") orelse return error.TestNoUrlField;
    try r.typeEnter("https://example.com/fork.git");
    try expectGit(r.root, &.{ "remote", "get-url", "fork" }, "https://example.com/fork.git\n");
    try expectGit(r.root, &.{ "config", "remote.fork.fetch" }, "+refs/heads/*:refs/remotes/fork/*\n");
    // Renamed: the row's Rename, the new name, Enter.
    try r.open();
    r.h.hoverNode(.list_item, "origin");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Rename origin");
    try r.h.frame();
    try r.typeEnter("upstream");
    try expectGit(r.root, &.{"remote"}, "fork\nupstream\n");
    try expectGit(r.root, &.{ "config", "branch.main.remote" }, "upstream\n");
    try expectGit(r.root, &.{ "for-each-ref", "--format=%(refname)", "refs/remotes" }, "refs/remotes/upstream/HEAD\nrefs/remotes/upstream/main\nrefs/remotes/upstream/old\n");
    // Removed: asked first; Cancel keeps it.
    try r.open();
    r.h.hoverNode(.list_item, "upstream");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Remove upstream");
    try r.h.frame();
    try r.h.frame();
    _ = nodeWith(&r.h.ui, .dialog, "Remove Remote") orelse return error.TestNoDialog;
    r.h.clickNode(.button, "Cancel");
    try r.h.frame();
    try expectGit(r.root, &.{"remote"}, "fork\nupstream\n");
    try r.open();
    r.h.hoverNode(.list_item, "upstream");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Remove upstream");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Remove");
    try r.h.frame();
    try expectGit(r.root, &.{"remote"}, "fork\n");
    try expectGit(r.root, &.{ "for-each-ref", "--format=%(refname)", "refs/remotes" }, "");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Removed upstream") != null);
}

test "remotes (#454): as commands: manage_remotes opens the popup; list, add, rename, remove; an agent's changes only in a trusted folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try harness.runJsonForTest(&r.h.view, "{\"manage_remotes\": {}}");
    for (0..3) |_| try r.h.frame();
    _ = nodeOf(&r.h.ui, .text_input, field) orelse return error.TestNoPicker;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("[{\"name\":\"origin\",\"url\":\"/nowhere\",\"push_url\":\"/nowhere\"}]", (try commands.run(&r.h.view, a, 7, "list_remotes", null)).?);
    // A password in a URL isn't handed to agents or --remote clients.
    std.testing.allocator.free(try git(r.root, &.{ "remote", "add", "sec", "https://me:hunter2@example.com/s.git" }));
    const listed = (try commands.run(&r.h.view, a, 7, "list_remotes", null)).?;
    try std.testing.expect(std.mem.indexOf(u8, listed, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"url\":\"https://***@example.com/s.git\"") != null);
    std.testing.allocator.free(try git(r.root, &.{ "remote", "remove", "sec" }));
    const add = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\": \"fork\", \"url\": \"https://example.com/f.git\"}", .{});
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, a, 7, "add_remote", add));
    try std.testing.expectError(error.NotAllowed, commands.run(&r.h.view, a, 7, "remove_remote", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\": \"origin\"}", .{})));
    try expectGit(r.root, &.{"remote"}, "origin\n");
    try harness.runJsonForTest(&r.h.view, "{\"add_remote\": {\"name\": \"fork\", \"url\": \"https://example.com/f.git\"}}");
    try expectGit(r.root, &.{ "remote", "get-url", "fork" }, "https://example.com/f.git\n");
    try std.testing.expectError(error.BadArguments, commands.run(&r.h.view, a, 0, "add_remote", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\": \"x\", \"url\": \"-oProxyCommand=x\"}", .{})));
    try harness.runJsonForTest(&r.h.view, "{\"rename_remote\": {\"name\": \"fork\", \"new_name\": \"mine\"}}");
    try expectGit(r.root, &.{"remote"}, "mine\norigin\n");
    try harness.runJsonForTest(&r.h.view, "{\"remove_remote\": {\"name\": \"mine\"}}");
    try expectGit(r.root, &.{"remote"}, "origin\n");
}

test "remotes (#454 review): a removal that changed the config but couldn't delete a ref still tells Source Control, from the popup and as a command" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    // packed-refs.lock held: the config changes, the packed refs stay.
    const lock = try std.fmt.allocPrint(std.testing.allocator, "{s}/.git/packed-refs.lock", .{r.root});
    defer std.testing.allocator.free(lock);
    std.testing.allocator.free(try git(r.root, &.{ "remote", "add", "up", "/up" }));
    std.testing.allocator.free(try git(r.root, &.{ "update-ref", "refs/remotes/up/main", "main" }));
    std.testing.allocator.free(try git(r.root, &.{ "pack-refs", "--all" }));
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = lock, .data = "" });
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, lock) catch {};
    r.h.view.scm.stale = true;
    try settle(&r.h);
    try std.testing.expect(nodeOf(&r.h.ui, .button, "Publish Branch") == null);
    try r.open();
    r.h.hoverNode(.list_item, "origin");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Remove origin");
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Remove");
    try r.h.frame();
    try expectGit(r.root, &.{"remote"}, "up\n");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "couldn't be removed") != null);
    try settle(&r.h);
    _ = nodeOf(&r.h.ui, .button, "Publish Branch") orelse return error.TestNotReadAgain;
    // As a command: main tracking up now.
    std.testing.allocator.free(try git(r.root, &.{ "config", "branch.main.remote", "up" }));
    std.testing.allocator.free(try git(r.root, &.{ "config", "branch.main.merge", "refs/heads/main" }));
    r.h.view.scm.stale = true;
    try settle(&r.h);
    try std.testing.expect(nodeOf(&r.h.ui, .button, "Publish Branch") == null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.NotStarted, commands.run(&r.h.view, a, 0, "remove_remote", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\": \"up\"}", .{})));
    try expectGit(r.root, &.{"remote"}, "");
    try settle(&r.h);
    _ = nodeOf(&r.h.ui, .button, "Publish Branch") orelse return error.TestNotReadAgain;
}
