// SPDX-License-Identifier: MIT

//! Blame in the window (#575): the shown file's lines blamed from HEAD on
//! a thread, matched to the text as edited ("Not committed yet"), shown at
//! the caret's line's end (hidden while typing) and in the status bar,
//! Open Commit and the `blame` JSON.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const blaming = @import("../blaming.zig");
const Buffer = @import("../../Buffer.zig");
const commands = @import("../../commands.zig");

fn git(root: []const u8, args: []const []const u8, author: []const u8, date: []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    var name_buf: [64]u8 = undefined;
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", try std.fmt.bufPrint(&name_buf, "user.name={s}", .{author}), "-c", "user.email=a@example.org", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(std.testing.allocator, args);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_AUTHOR_DATE", date);
    try env.put("GIT_COMMITTER_DATE", date);
    // None of the user's config: a test of its own.
    try env.put("HOME", root);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root }, .environ_map = &env }) catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e;
    defer std.testing.allocator.free(res.stdout);
    defer std.testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git: {s}\n", .{res.stderr});
        return error.GitFailed;
    }
}

const Rig = struct {
    h: Harness,
    p: harness.ProjectFixture,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    path_buf: [std.fs.max_path_bytes]u8,
    arena: std.heap.ArenaAllocator,

    /// a.txt: "one\ntwo\nthree\n" by Ada on day 0, line 2 changed by Bob
    /// on day 1; it shown, the clock at day 3.
    fn init(r: *Rig) !void {
        r.arena = .init(std.testing.allocator);
        try r.h.init("");
        errdefer r.h.deinit();
        r.h.view.options.inline_blame = true;
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.tmp = std.testing.tmpDir(.{ .iterate = true });
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(std.testing.io, ".", &r.root_buf)];
        try git(r.root, &.{ "init", "-q" }, "Ada", "@100000 +0000");
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
        try git(r.root, &.{ "add", "." }, "Ada", "@100000 +0000");
        try git(r.root, &.{ "commit", "-q", "-m", "first" }, "Ada", "@100000 +0000");
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\nTWO\nthree\n" });
        try git(r.root, &.{ "commit", "-q", "-am", "second\n\nWhy it changed." }, "Bob", "@186400 +0000");
        try r.h.view.setProject(null, r.root);
        try r.h.view.showOpen(try r.p.files.?.open(try std.fmt.bufPrint(&r.path_buf, "{s}/a.txt", .{r.root})));
        try r.h.w.resize(900, 500, 1);
        try r.h.frame();
        const s = r.h.view.blame orelse return error.TestNoBlame;
        s.clock = false;
        s.now_s = 100000 + 3 * 86400;
        try r.settle();
    }

    fn deinit(r: *Rig) void {
        r.h.view.show(&r.h.editor, null, null) catch {};
        r.tmp.cleanup();
        r.p.deinit();
        r.h.deinit();
        r.arena.deinit();
    }

    fn settle(r: *Rig) !void {
        var n: usize = 0;
        try r.h.frame();
        while (r.h.view.blame.?.job != null or r.h.view.blame.?.serial == null) : (n += 1) {
            if (n > 20000) return error.TestTimeout;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            try r.h.frame();
        }
        try r.h.frame();
    }

    fn line(r: *Rig, n: usize) !?[]const u8 {
        return blaming.lineText(&r.h.view, r.arena.allocator(), n);
    }
};

test "blame (#575): each line its last commit's author, age and subject; a line edited since not committed yet, hidden while typing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try std.testing.expectEqualStrings("Ada, 3 days ago · first", (try r.line(0)).?);
    try std.testing.expectEqualStrings("Bob, 2 days ago · second", (try r.line(1)).?);
    try std.testing.expectEqualStrings("Ada, 3 days ago · first", (try r.line(2)).?);
    // Typed on line 1: it's ours now, the others keep theirs, lines
    // after it moved down.
    try r.h.view.run(.{ .select = .{ .tail = 3, .head = 3 } });
    try r.h.view.run(.{ .insert = .{ .text = "!\nnew" } });
    try r.h.frame();
    try std.testing.expect(blaming.typing(r.h.view.blame.?, r.h.view.blame.?.last_ms));
    try std.testing.expectEqualStrings("You · Not committed yet", (try r.line(0)).?);
    try std.testing.expectEqualStrings("You · Not committed yet", (try r.line(1)).?);
    try std.testing.expectEqualStrings("Bob, 2 days ago · second", (try r.line(2)).?);
    try std.testing.expectEqualStrings("Ada, 3 days ago · first", (try r.line(3)).?);
    const s = r.h.view.blame.?;
    try std.testing.expect(!blaming.typing(s, s.edited_ms.? + blaming.typing_ms));
}

test "blame (#575): the status bar names the caret's line's commit, its tooltip the message; Open Commit shows its changes; toggle_inline_blame hides both" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.h.view.status_bar_shown = true;
    try r.h.view.run(.{ .select = .{ .tail = 5, .head = 5 } });
    r.h.w.advance(blaming.typing_ms + 10);
    try r.h.frame();
    try r.h.frame();
    _ = nodeOf(&r.h.ui, .button, "Bob, 2 days ago") orelse return error.TestNoButton;
    const tip = (try blaming.describe(&r.h.view, std.testing.allocator)).?;
    defer std.testing.allocator.free(tip);
    try std.testing.expect(std.mem.startsWith(u8, tip, "second\n\nWhy it changed.\n\nBob <a@example.org>, 2 days ago\n"));
    const oid = r.h.view.blame.?.got.?.commits[r.h.view.blame.?.got.?.lines[1].commit].oid;
    blaming.openCommit(&r.h.view, oid);
    try std.testing.expect(r.h.view.review.shown and r.h.view.review.stash.?.commit);
    try harness.runJsonForTest(&r.h.view, "{\"toggle_inline_blame\": {}}");
    try r.h.frame();
    try std.testing.expect(nodeOf(&r.h.ui, .button, "Bob, 2 days ago") == null);
}

test "blame (#575): the blame command's JSON, line by line, null for a line not committed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.view.run(.{ .select = .{ .tail = 14, .head = 14 } });
    try r.h.view.run(.{ .insert = .{ .text = "four\n" } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const none = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{}", .{});
    const got = (try commands.run(&r.h.view, arena.allocator(), Buffer.local, "blame", none)).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), got, .{});
    const lines = parsed.object.get("lines").?.array.items;
    try std.testing.expectEqual(4, lines.len);
    try std.testing.expectEqualStrings("Ada", lines[0].object.get("author").?.string);
    try std.testing.expectEqualStrings("second", lines[1].object.get("summary").?.string);
    try std.testing.expectEqual(186400, lines[1].object.get("time").?.integer);
    try std.testing.expect(lines[3].object.get("commit").? == .null);
}

test "blame (#575): a file HEAD doesn't have is all not committed; a binary one has none" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "x\n" });
    var b: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.showOpen(try r.p.files.?.open(try std.fmt.bufPrint(&b, "{s}/b.txt", .{r.root})));
    try r.settle();
    try std.testing.expectEqualStrings("You · Not committed yet", (try r.line(0)).?);
    // A binary file, committed: not blamed.
    try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.dat", .data = "x\x00y\n" });
    try git(r.root, &.{ "add", "c.dat" }, "Ada", "@186400 +0000");
    try git(r.root, &.{ "commit", "-q", "-m", "bin" }, "Ada", "@186400 +0000");
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.showOpen(try r.p.files.?.open(try std.fmt.bufPrint(&cb, "{s}/c.dat", .{r.root})));
    try r.settle();
    try std.testing.expect(try r.line(0) == null);
}

fn cmd(r: *Rig, name: []const u8, args: []const u8) !?[]const u8 {
    const a = r.arena.allocator();
    return commands.run(&r.h.view, a, Buffer.local, name, try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}));
}

fn countButtons(r: *Rig, label: []const u8) usize {
    var n: usize = 0;
    for (r.h.ui.semantics) |node| {
        if (node.role == .button and std.mem.eql(u8, node.label, label)) n += 1;
    }
    return n;
}

test "blame annotations (#577): each line's author and age left of the numbers, a commit's run named once; a click opens its commit" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try std.testing.expectEqual(0, countButtons(&r, "Ada · 3 days ago"));
    _ = try cmd(&r, "toggle_blame_annotations", "{}");
    try r.h.frame();
    try r.h.frame();
    // Lines 1 and 3 are Ada's, apart: each named; line 2 Bob's.
    try std.testing.expectEqual(2, countButtons(&r, "Ada · 3 days ago"));
    try std.testing.expectEqual(1, countButtons(&r, "Bob · 2 days ago"));
    r.h.clickNode(.button, "Bob · 2 days ago");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.review.shown and r.h.view.review.stash.?.commit);
    // Two typed lines are ours, one run: named once.
    r.h.view.review.shown = false;
    try r.h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try r.h.view.run(.{ .insert = .{ .text = "x\ny\n" } });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expectEqual(1, countButtons(&r, "You · not committed"));
    _ = try cmd(&r, "toggle_blame_annotations", "{}");
    try r.h.frame();
    try std.testing.expectEqual(0, countButtons(&r, "Bob · 2 days ago"));
}

fn history(r: *Rig, from: usize, to: usize) ![]const u8 {
    const b = &r.h.view.editor.buffer;
    try r.h.view.run(.{ .select = .{ .tail = b.text.lineStart(from).?, .head = b.text.lineStart(to).? + 1 } });
    _ = try cmd(r, "show_line_history", "{}");
    var n: usize = 0;
    while (r.h.view.line_history.?.job != null) : (n += 1) {
        if (n > 20000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try r.h.frame();
    }
    try r.h.frame();
    return (try cmd(r, "line_history", "{}")).?;
}

test "line history (#577): the commits that changed the selected lines, newest first, in the palette; one chosen opens its changes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const two = try history(&r, 1, 1);
    try std.testing.expect(std.mem.indexOf(u8, two, "\"of\":\"a.txt, lines 2 to 2\"") != null);
    const bob = std.mem.indexOf(u8, two, "\"author\":\"Bob\"") orelse return error.TestNoBob;
    const ada = std.mem.indexOf(u8, two, "\"author\":\"Ada\"") orelse return error.TestNoAda;
    try std.testing.expect(bob < ada);
    try std.testing.expect(r.h.view.palette_open and r.h.view.palette_mode == .line_history);
    _ = nodeOf(&r.h.ui, .list_item, "second") orelse {};
    r.h.key(.enter, .{});
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.review.shown and r.h.view.review.stash.?.commit);
    // Line 3 only Ada's.
    const three = try history(&r, 2, 2);
    try std.testing.expect(std.mem.indexOf(u8, three, "\"author\":\"Bob\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, three, "\"author\":\"Ada\"") != null);
    // A line typed since HEAD has none.
    try r.h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try r.h.view.run(.{ .insert = .{ .text = "new\n" } });
    try r.h.frame();
    try r.h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    _ = try cmd(&r, "show_line_history", "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "aren't committed yet") != null);
}

fn fileHistory(r: *Rig, args: []const u8) ![]const u8 {
    _ = try cmd(r, "show_file_history", args);
    var n: usize = 0;
    while (r.h.view.file_history.?.job != null) : (n += 1) {
        if (n > 20000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try r.h.frame();
    }
    try r.h.frame();
    return (try cmd(r, "file_history", "{}")).?;
}

fn compareTitle(r: *Rig) []const u8 {
    const c = r.h.view.diff_view.compare orelse return "";
    return c.info.title orelse "";
}

test "file history (#578): a file's commits in the palette, newest first; one opens its change, older and newer step, compared with the working file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const got = try fileHistory(&r, "{}");
    const bob = std.mem.indexOf(u8, got, "\"summary\":\"second\"") orelse return error.TestNoSecond;
    const ada = std.mem.indexOf(u8, got, "\"summary\":\"first\"") orelse return error.TestNoFirst;
    try std.testing.expect(bob < ada);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"added\":true") != null);
    try std.testing.expect(r.h.view.palette_open and r.h.view.palette_mode == .file_history);
    r.h.key(.enter, .{});
    try r.h.frame();
    try std.testing.expect(r.h.view.diff_view.shown);
    try std.testing.expect(std.mem.endsWith(u8, compareTitle(&r), ": second"));
    _ = try cmd(&r, "older_revision", "{}");
    try std.testing.expect(std.mem.endsWith(u8, compareTitle(&r), ": first"));
    // The first commit added it: against nothing.
    try std.testing.expectEqualStrings("", r.h.view.diff_view.compare.?.a);
    _ = try cmd(&r, "older_revision", "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "oldest") != null);
    _ = try cmd(&r, "newer_revision", "{}");
    try std.testing.expect(std.mem.endsWith(u8, compareTitle(&r), ": second"));
    _ = try cmd(&r, "compare_revision_with_working", "{}");
    try std.testing.expect(std.mem.endsWith(u8, compareTitle(&r), " and the working file"));
    try std.testing.expectEqualStrings("one\nTWO\nthree\n", r.h.view.diff_view.compare.?.a);
    // Closed: no revision shown.
    r.h.view.diff_view.shown = false;
    _ = try cmd(&r, "older_revision", "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "No revision shown") != null);
}

test "file history (#578): Restore This Revision asks first, then puts that version's text in the file as one undo step" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    _ = try fileHistory(&r, "{}");
    r.h.key(.enter, .{});
    try r.h.frame();
    _ = try cmd(&r, "older_revision", "{}");
    _ = try cmd(&r, "restore_revision", "{}");
    try r.h.frame();
    try r.h.frame();
    // Asked: nothing changed yet.
    const b = &r.h.view.editor.buffer;
    try std.testing.expectEqual(@as(usize, 14), b.len());
    r.h.clickNode(.button, "Restore");
    try r.h.frame();
    try r.h.frame();
    const now = try b.text.dupe(std.testing.allocator, 0, b.len());
    defer std.testing.allocator.free(now);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", now);
    try r.h.view.run(.undo);
    const back = try b.text.dupe(std.testing.allocator, 0, b.len());
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings("one\nTWO\nthree\n", back);
}

test "file history (#578): a folder's commits, one opened in Review Changes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const got = try fileHistory(&r, try std.fmt.bufPrint(&buf, "{{\"path\":\"{s}\"}}", .{r.root}));
    try std.testing.expect(std.mem.indexOf(u8, got, "\"folder\":true") != null);
    try std.testing.expectEqual(2, std.mem.count(u8, got, "\"commit\":"));
    r.h.key(.enter, .{});
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.review.shown and r.h.view.review.stash.?.commit);
}
