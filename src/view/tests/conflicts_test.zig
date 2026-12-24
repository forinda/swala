// SPDX-License-Identifier: MIT

//! Merge conflicts in the text (#429): each side tinted, the markers
//! muted, Accept current, incoming or both and Compare on the block's
//! first line, its lines marked in the gutter, the keys.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("../../Editor.zig");
const harness = @import("../test_harness.zig");
const diff_colors = @import("../../diff_colors.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const expectContents = harness.expectContents;

const one = "a\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> feat\nb\n";

fn wide(h: *Harness) !void {
    h.w.close();
    h.w = try .open(std.testing.allocator, 900, 400, 1);
    try h.frame();
}

/// Whether a rect of `color` covers line `line`'s row.
fn filled(f: *const zui.Ui.Frame, h: *Harness, line: usize, color: zui.Color) bool {
    const top: f32 = @floatCast(h.view.geometry.y(line));
    for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, color)) {
        const r = cmd.rect.bounds;
        if (@abs(r.y - top) < 0.5 and r.w > 100) return true;
    };
    return false;
}

test "conflicts (#429): the current side tinted green, the incoming blue, the marker lines left plain" {
    var h: Harness = undefined;
    try h.init(one);
    defer h.deinit();
    const f = try h.built(); // 300 by 120: the first 6 lines
    const dc = diff_colors.resolve(.{}, &zui.Theme.dark);
    try std.testing.expect(filled(&f, &h, 2, dc.current_line));
    try std.testing.expect(filled(&f, &h, 4, dc.incoming_line));
    for ([_]usize{ 0, 1, 3, 5, 6 }) |line| {
        try std.testing.expect(!filled(&f, &h, line, dc.current_line));
        try std.testing.expect(!filled(&f, &h, line, dc.incoming_line));
    }
    // Kept through an edit: a line typed into the current side is tinted too.
    try h.editor.run(Editor.Buffer.local, .{ .select = .{ .tail = 19, .head = 19 } });
    try h.editor.run(Editor.Buffer.local, .{ .insert = .{ .text = "\nmore" } });
    const f2 = try h.built();
    try std.testing.expect(filled(&f2, &h, 3, dc.current_line));
    try std.testing.expect(!filled(&f2, &h, 4, dc.current_line)); // =======, moved down
}

test "conflicts (#429): Accept incoming on the block's first line resolves it in one undo step; Accept both, Accept current" {
    inline for (.{
        .{ "Accept current", "a\nours\nb\n" },
        .{ "Accept incoming", "a\ntheirs\nb\n" },
        .{ "Accept both", "a\nours\ntheirs\nb\n" },
    }) |w| {
        var h: Harness = undefined;
        try h.init(one);
        defer h.deinit();
        try wide(&h);
        try std.testing.expect(nodeOf(&h.ui, .group, "Conflict 1 of 1") != null);
        const b = nodeOf(&h.ui, .button, w[0]).?.bounds;
        // On the <<<<<<< line.
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(h.view.geometry.y(1))), b.y, 1);
        h.clickNode(.button, w[0]);
        try h.frame();
        try expectContents(&h, w[1]);
        try std.testing.expect(nodeOf(&h.ui, .group, "Conflict 1 of 1") == null);
        h.key(.z, .{ .ctrl = true });
        try h.frame();
        try expectContents(&h, one);
    }
}

test "conflicts (#429): the gutter marks each block's lines; its first marker named, a click takes the caret there" {
    var h: Harness = undefined;
    try h.init(one ++ one);
    defer h.deinit();
    try wide(&h);
    const m = nodeOf(&h.ui, .button, "Conflict 2 of 2, lines 9 to 13").?;
    try std.testing.expect(nodeOf(&h.ui, .button, "Conflict 1 of 2, lines 2 to 6") != null);
    h.click(.{ .x = m.bounds.x + m.bounds.w / 2, .y = m.bounds.y + m.bounds.h / 2 });
    try h.frame();
    try std.testing.expectEqual(.{ one.len + 2, one.len + 2 }, h.range(0));
}

test "conflicts (#429): Ctrl+K N goes to the next, Ctrl+K I takes the incoming side; away from one it says so" {
    var h: Harness = undefined;
    try h.init(one);
    defer h.deinit();
    h.key(.k, .{ .ctrl = true });
    h.key(.n, .{});
    try h.frame();
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
    h.key(.k, .{ .ctrl = true });
    h.key(.i, .{});
    try h.frame();
    try expectContents(&h, "a\ntheirs\nb\n");
    h.key(.k, .{ .ctrl = true });
    h.key(.c, .{});
    try h.frame();
    try expectContents(&h, "a\ntheirs\nb\n");
    try std.testing.expectEqualStrings("No merge conflict at the caret", h.view.toasts.entries[h.view.toasts.len - 1].text());
}

test "conflicts (#429): each file's tab says how many are left" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try p.withFiles(&h);
    h.view.open_file = null;
    var bufs: [2][192]u8 = undefined;
    var open: [2]*@import("../../files.zig").Files.Open = undefined;
    for ([_][]const u8{ "a.txt", "b.txt" }, [_][]const u8{ one, one ++ one }, 0..) |name, data, i| {
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
        open[i] = try p.files.?.open(try std.fmt.bufPrint(&bufs[i], "{s}/{s}", .{ h.view.project.root, name }));
    }
    try h.view.showOpen(open[0]);
    try h.w.resize(900, 300, 1);
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .tab, "a.txt (1 conflict)") != null);
    try std.testing.expect(nodeOf(&h.ui, .tab, "b.txt (2 conflicts)") != null);
    // Resolved: the tab says nothing more.
    h.clickNode(.button, "Accept current");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .tab, "a.txt") != null);
}

test "conflicts (#429): Compare shows the two sides in the diff view, Split; Enter goes back to the block" {
    var h: Harness = undefined;
    try h.init("x\n" ++ "<<<<<<< HEAD\nsame\nours\n=======\nsame\ntheirs\n>>>>>>> feat\n");
    defer h.deinit();
    try wide(&h);
    // A diff shown before of another file's (#489 review): Compare still shows.
    h.view.diff_view.of = 999;
    h.clickNode(.button, "Compare");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    try std.testing.expect(nodeOf(&h.ui, .group, "Conflict 1 of 1: current and incoming") != null);
    try std.testing.expect(nodeOf(&h.ui, .list_item, "Current line 1: same; Incoming line 1: same") != null);
    try std.testing.expect(nodeOf(&h.ui, .list_item, "Current line 2 differs: ours; Incoming line 2 differs: theirs") != null);
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
    try std.testing.expectEqual(.{ 2, 2 }, h.range(0));
    // The command too, at the caret.
    try harness.runJsonForTest(&h.view, "{\"compare_conflict\": {}}");
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown and h.view.diff_view.comparing);
}

fn gitIn(root: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "merge.conflictStyle=merge" });
    try argv.appendSlice(std.testing.allocator, args);
    const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
}

fn settle(h: *Harness) !void {
    var n: usize = 0;
    while (h.view.scm.busy() or h.view.scm.stale) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

test "conflicts (#429): Source Control lists conflicted files first under Merge Changes, counts them, and offers Mark resolved once none are left" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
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
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    // A merge of two branches that both changed c.txt; another file changed.
    try gitIn(root, &.{"init"});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "base\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other.txt", .data = "o\n" });
    try gitIn(root, &.{ "add", "." });
    try gitIn(root, &.{ "commit", "-m", "base" });
    try gitIn(root, &.{ "checkout", "-b", "feat" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "theirs\n" });
    try gitIn(root, &.{ "commit", "-am", "theirs" });
    try gitIn(root, &.{ "checkout", "main" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "ours\n" });
    try gitIn(root, &.{ "commit", "-am", "ours" });
    gitIn(root, &.{ "merge", "feat" }) catch {}; // fails: the conflict
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other.txt", .data = "changed\n" });
    h.view.scm.walk_options.global = .{};
    try h.view.setProject(null, root);
    try h.w.resize(900, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    const merge = nodeOf(&h.ui, .treeitem, "Merge Changes 1") orelse return error.TestNoGroup;
    const unstaged = nodeOf(&h.ui, .treeitem, "Unstaged 1") orelse return error.TestNoGroup;
    try std.testing.expect(merge.bounds.y < unstaged.bounds.y);
    const row = nodeOf(&h.ui, .treeitem, "c.txt") orelse return error.TestNoRow;
    try std.testing.expectEqualStrings("Conflict (both modified), 1 conflict left", row.description);
    // Not staged while conflicts are left.
    try std.testing.expect(nodeOf(&h.ui, .button, "Mark c.txt resolved") == null);
    // Opened: the text with its conflict, not the diff view, also when
    // another file's diff was showing (#479 review).
    h.clickNode(.treeitem, "other.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    h.clickNode(.treeitem, "c.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "c.txt"));
    try std.testing.expect(!h.view.diff_view.shown);
    // Compare's sides are c.txt's: another file shown drops them (#479 review).
    try harness.runJsonForTest(&h.view, "{\"compare_conflict\": {}}");
    try h.frame();
    try std.testing.expect(h.view.diff_view.comparing);
    h.clickNode(.treeitem, "other.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.comparing and h.view.diff_view.compare == null);
    h.clickNode(.treeitem, "c.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
    // Resolved and saved: the row says so and offers to mark it resolved.
    try harness.runJsonForTest(&h.view, "{\"select\": {\"tail\": 0, \"head\": 0}}");
    try harness.runJsonForTest(&h.view, "{\"accept_incoming\": {}}");
    try harness.runJsonForTest(&h.view, "{\"save\": {}}");
    try h.frame();
    try settle(&h);
    const done = nodeOf(&h.ui, .treeitem, "c.txt") orelse return error.TestNoRow;
    try std.testing.expectEqualStrings("Conflict (both modified), resolved", done.description);
    h.clickNode(.treeitem, "c.txt"); // selected: its buttons show
    try h.frame();
    h.clickNode(.button, "Mark c.txt resolved");
    try h.frame();
    try settle(&h);
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Merge Changes 1") == null);
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Staged 1") != null);
    var rb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("theirs\n", try tmp.dir.readFile(std.testing.io, "c.txt", &rb));
}

test "conflicts (#479 review): a conflict resolved by deleting the file is marked resolved as its deletion" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // Its row chosen opens the file, gone: said in the log.
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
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
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    // feat deletes c.txt, main changes it: "deleted by them".
    try gitIn(root, &.{"init"});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "base\n" });
    try gitIn(root, &.{ "add", "." });
    try gitIn(root, &.{ "commit", "-m", "base" });
    try gitIn(root, &.{ "checkout", "-b", "feat" });
    try gitIn(root, &.{ "rm", "-q", "c.txt" });
    try gitIn(root, &.{ "commit", "-m", "gone" });
    try gitIn(root, &.{ "checkout", "main" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "ours\n" });
    try gitIn(root, &.{ "commit", "-am", "ours" });
    gitIn(root, &.{ "merge", "feat" }) catch {}; // fails: the conflict
    try tmp.dir.deleteFile(std.testing.io, "c.txt");
    h.view.scm.walk_options.global = .{};
    try h.view.setProject(null, root);
    try h.w.resize(900, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_source_control\": {}}");
    try h.frame();
    try settle(&h);
    const row = nodeOf(&h.ui, .treeitem, "c.txt") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.endsWith(u8, row.description, ", deleted"));
    h.clickNode(.treeitem, "c.txt");
    try h.frame();
    h.clickNode(.button, "Mark c.txt resolved");
    try h.frame();
    try settle(&h);
    try std.testing.expect(nodeOf(&h.ui, .treeitem, "Merge Changes 1") == null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const res = try std.process.run(arena.allocator(), std.testing.io, .{ .argv = &.{ "git", "status", "--porcelain" }, .cwd = .{ .path = root } });
    try std.testing.expectEqualStrings("D  c.txt\n", res.stdout);
}
