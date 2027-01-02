// SPDX-License-Identifier: MIT

//! The diff view (#24): opened by `open_diff` and a change bar, rows read
//! by screen readers, inline and side by side, folds opened by Enter,
//! Enter on a line going there, Escape closing it.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

fn settle(h: *Harness) !void {
    var n: usize = 0;
    try h.frame();
    while (h.view.git_marks.busy() or !h.view.git_marks.current(h.view.editor.buffer.changes)) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try h.frame();
    }
    try h.frame();
}

/// The fixture's same.txt shown, compared with a HEAD of 30 lines
/// ("l0" to "l29") set here, its line 16 changed in the text.
fn setUp(h: *Harness, p: *harness.ProjectFixture, tmp: *std.testing.TmpDir, path_buf: []u8) !void {
    try setUpWith(h, p, tmp, path_buf, "l15");
}

/// setUp with HEAD's line 16 `head15` in place of "l15".
fn setUpWith(h: *Harness, p: *harness.ProjectFixture, tmp: *std.testing.TmpDir, path_buf: []u8, head15: []const u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/same.txt", .{root})));
    errdefer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(700, 500, 1);
    try settle(h);
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(std.testing.allocator);
    for (0..30) |i| if (i == 15) try base.print(std.testing.allocator, "{s}\n", .{head15}) else try base.print(std.testing.allocator, "l{d}\n", .{i});
    const m = &h.view.git_marks;
    std.testing.allocator.free(m.base.?);
    m.base = try std.testing.allocator.dupe(u8, base.items);
    var head_line: [256]u8 = undefined;
    const text = try std.mem.replaceOwned(u8, std.testing.allocator, base.items, try std.fmt.bufPrint(&head_line, "{s}\n", .{head15}), "changed 15\n");
    defer std.testing.allocator.free(text);
    try h.view.run(.{ .select = .{ .tail = 0, .head = h.view.editor.buffer.len() } });
    try h.view.run(.{ .insert = .{ .text = text } });
    try settle(h);
}

test "diff view (#24): open_diff shows the change inline, unchanged runs folded; side by side pairs the lines; Escape closes it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list, "Changes since HEAD") orelse return error.TestNoList;
    _ = nodeOf(&h.ui, .list_item, "12 unchanged lines, folded") orelse return error.TestNoFold;
    _ = nodeOf(&h.ui, .list_item, "Line 16 removed: l15") orelse return error.TestNoRow;
    _ = nodeOf(&h.ui, .list_item, "Line 16 added: changed 15") orelse return error.TestNoRow;
    _ = nodeOf(&h.ui, .list_item, "Line 15: l14") orelse return error.TestNoRow;
    // The keys on the rows: Home to the fold, Enter opens it.
    h.key(.home, .{});
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list_item, "Line 1: l0") orelse return error.TestFoldNotOpened;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .list_item, "12 unchanged lines, folded"));
    h.clickNode(.tab, "Split");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list_item, "Line 16 removed: l15; Line 16 added: changed 15") orelse return error.TestNoPair;
    _ = nodeOf(&h.ui, .list_item, "Line 1: l0; Line 1: l0") orelse return error.TestNoPair;
    // An edit: its hunks a frame or more away, none laid out meanwhile
    // (the last ones were for the text before).
    // (No diff started here, so the frame sees them stale.)
    const background = h.view.project.background;
    h.view.project.background = null;
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try h.view.run(.{ .insert = .{ .text = "new\n" } });
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Comparing…") orelse return error.TestNotWaiting;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .list, "Changes since HEAD"));
    h.view.project.background = background;
    try settle(&h);
    _ = nodeOf(&h.ui, .list_item, "Line 1 added: new") orelse return error.TestNoRow;
    // Escape: closed, the keys back on the text.
    h.view.diff_view.focus_list = true;
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .list, "Changes since HEAD"));
}

test "diff view (#24): a change bar opens it at that change; Enter on a line goes there in the text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // The change in view, its bar clicked.
    try h.view.run(.{ .select = .{ .tail = 60, .head = 60 } });
    try h.frame();
    h.clickNode(.button, "Changed line 16");
    try h.frame();
    // The bar shows the old lines in place (#419); Open diff from there.
    h.clickNode(.button, "Open diff");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    const row = nodeOf(&h.ui, .list_item, "Line 16 removed: l15") orelse return error.TestNoRow;
    try std.testing.expect(row.state.selected);
    // Down to the added line, Enter: the caret on line 16 of the text.
    h.key(.down, .{});
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
    try std.testing.expectEqual(15, h.view.editor.buffer.text.lineOf(h.caret()).?);
}

fn expectText(h: *Harness, want: []const u8) !void {
    const got = try h.contents();
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn baseText(out: *std.ArrayList(u8)) !void {
    for (0..30) |i| try out.print(std.testing.allocator, "l{d}\n", .{i});
}

test "revert_change (#156): the change at the caret back to HEAD's lines, one undo step; on a line not changed nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(std.testing.allocator);
    try baseText(&base);
    const changed = try h.contents();
    defer std.testing.allocator.free(changed);
    // On line 1: not in a change, nothing.
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try harness.runJsonForTest(&h.view, "{\"revert_change\": {}}");
    try expectText(&h, changed);
    // On line 16 (the change).
    try h.view.run(.{ .select = .{ .tail = 52, .head = 52 } });
    h.key(.z, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectText(&h, base.items);
    h.key(.z, .{ .ctrl = true });
    try h.frame();
    try expectText(&h, changed);
}

test "revert_change (#156): in the diff view, the selected row's change; the view stays, its rows the text's again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(std.testing.allocator);
    try baseText(&base);
    try h.view.run(.{ .select = .{ .tail = 60, .head = 60 } });
    try h.frame();
    h.clickNode(.button, "Changed line 16");
    try h.frame();
    // The bar shows the old lines in place (#419); Open diff from there.
    h.clickNode(.button, "Open diff");
    try h.frame();
    try h.frame();
    // A change's first row says which change it is and how to revert it.
    const row = nodeOf(&h.ui, .list_item, "Line 16 removed: l15") orelse return error.TestNoRow;
    try std.testing.expectEqualStrings("Change 1 of 1, Ctrl+Alt+Z reverts it", row.description);
    h.key(.down, .{});
    try h.frame(); // the row chosen before the key acts on it
    h.key(.z, .{ .ctrl = true, .alt = true });
    try h.frame();
    try expectText(&h, base.items);
    try std.testing.expect(h.view.diff_view.shown);
    try settle(&h);
    _ = nodeOf(&h.ui, .label, "No changes since HEAD.") orelse return error.TestStillChanged;
}

test "diff view (#24): its page is filled, so the text drawn there before doesn't show through" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    // Below the rows, where the text's lines were: the background only.
    const bmp = h.w.bitmap();
    const back = zui.Bitmap.pack(zui.Theme.dark.colors.background);
    var y: i32 = 400;
    while (y < 470) : (y += 1) {
        var x: i32 = @intFromFloat(h.view.geometry.text_x);
        while (x < 650) : (x += 1) try std.testing.expectEqual(back, bmp.get(x, y));
    }
}

test "diff view (#414): an added line's fill is green, not the accent; a theme's ui.diff.added is used" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    const row = for (h.ui.semantics) |n| {
        if (std.mem.startsWith(u8, n.label, "Line 16 added")) break n;
    } else return error.TestNoAddedRow;
    // Right of the text, in the row: the fill alone.
    const x: i32 = @intFromFloat(row.bounds.x + row.bounds.w - 8);
    const y: i32 = @intFromFloat(row.bounds.y + row.bounds.h / 2);
    const px = rgb(h.w.bitmap().get(x, y));
    try std.testing.expect(px[1] > px[0] and px[1] > px[2]);
    // The theme's own color (here a red, to tell it apart).
    h.view.diff_colors = .{ .added = .hex(0xff0000) };
    try h.frame();
    const own = rgb(h.w.bitmap().get(x, y));
    try std.testing.expect(own[0] > own[1] and own[0] > own[2]);
}

/// An opaque pixel's red, green and blue.
fn rgb(p: u32) [3]u8 {
    return .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
}

test "diff view (#415): the header says what the file is, its counts, whether it's staged; Roll back file and Stage file act on it whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Modified") orelse return error.TestNoStatus;
    _ = nodeOf(&h.ui, .label, "same.txt") orelse return error.TestNoName;
    _ = nodeOf(&h.ui, .label, "1 added, 1 removed") orelse return error.TestNoCounts;
    _ = nodeOf(&h.ui, .label, "Not staged") orelse return error.TestNoChip;
    _ = nodeOf(&h.ui, .tab, "Unified") orelse return error.TestNoUnified;
    _ = nodeOf(&h.ui, .tab, "Split") orelse return error.TestNoSplit;
    _ = nodeOf(&h.ui, .label, "1 change") orelse return error.TestNoFooter;
    // Roll back file: HEAD's text, unsaved, one undo step.
    h.clickNode(.button, "Roll back file");
    try h.frame();
    try settle(&h);
    const all = try std.testing.allocator.alloc(u8, h.view.editor.buffer.len());
    defer std.testing.allocator.free(all);
    _ = h.view.editor.buffer.text.copy(0, all);
    try std.testing.expectEqualStrings(h.view.git_marks.base.?, all);
    try h.view.run(.{ .undo = .{} });
    try settle(&h);
    try std.testing.expect(h.view.git_marks.hunks.len == 1);
    // Stage file, once saved: the chip says so.
    try h.view.document.?.save();
    try h.frame();
    h.clickNode(.button, "Stage file");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Staged") orelse return error.TestNotStaged;
    _ = nodeOf(&h.ui, .button, "Unstage file") orelse return error.TestNoUnstage;
}

test "diff view (#416): each change a card under its @@ header, its Roll back and Stage acting on it alone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(900, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    // The header row, read with its place; git's line ranges and the
    // line above the change starting a name (git's default funcname).
    const head = for (h.ui.semantics) |n| {
        if (n.role == .list_item and std.mem.startsWith(u8, n.label, "Change 1 of 1")) break n;
    } else return error.TestNoHeader;
    try std.testing.expectEqualStrings("Change 1 of 1: @@ -16 +16 @@", head.label);
    _ = nodeOf(&h.ui, .button, "Stage change 1") orelse return error.TestNoStage;
    // Roll back: the change gone, one undo step.
    h.clickNode(.button, "Roll back change 1");
    try h.frame();
    try settle(&h);
    try std.testing.expectEqual(@as(usize, 0), h.view.git_marks.hunks.len);
    try h.view.run(.{ .undo = .{} });
    try settle(&h);
    try std.testing.expectEqual(@as(usize, 1), h.view.git_marks.hunks.len);
    // Stage, once saved: the index has it.
    try h.view.document.?.save();
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Stage change 1");
    try h.frame();
    try h.frame();
    try std.testing.expect(@import("../stage.zig").stagedOf(&h.view) == .all);
}

test "diff view: a card's Roll back and Stage read as buttons unhovered: an edge 3:1 on the card's header, in dark, light and high contrast" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const names = [_][]const u8{ "dark", "light", "dark_high_contrast" };
    for ([_]zui.Theme{ zui.Theme.dark, zui.Theme.light, zui.Theme.dark.highContrast() }, 0..) |theme, ti| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        h.ui.theme = theme;
        h.ui.follow_system = false;
        var p: harness.ProjectFixture = undefined;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        try setUp(&h, &p, &tmp, &path_buf);
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        try h.w.resize(900, 500, 1);
        try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
        try h.frame();
        try h.frame();
        for ([_][]const u8{ "Stage change 1", "Roll back change 1" }) |name| {
            const b = (nodeOf(&h.ui, .button, name) orelse return error.TestNoButton).bounds;
            // Along its left side, its edge.
            var best: f32 = 1;
            const y: i32 = @intFromFloat(b.y + b.h / 2);
            for (0..4) |dx| {
                const px = h.w.bitmap().get(@as(i32, @intFromFloat(b.x)) + @as(i32, @intCast(dx)), y);
                best = @max(best, zui.Theme.contrast(.hex(@truncate(px)), theme.colors.surface));
            }
            try std.testing.expect(best >= 3);
        }
        const head = for (h.ui.semantics) |n| {
            if (n.role == .list_item and std.mem.startsWith(u8, n.label, "Change 1 of 1")) break n.bounds;
        } else return error.TestNoHeader;
        const view = h.w.bitmap().view(@intFromFloat(head.x), @intFromFloat(head.y), @intFromFloat(head.x + head.w), @intFromFloat(head.y + head.h));
        var name_buf: [96]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(view, try std.fmt.bufPrint(&name_buf, "src/testdata/golden/diff_card_{s}.png", .{names[ti]}));
    }
}

test "diff view (#417): Shift selects lines in a change; the card stages or rolls back only those" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(900, 500, 1);
    // HEAD's "l15" replaced by "x" and "y".
    const v = &h.view;
    const at = v.lines.start(15);
    try v.run(.{ .select = .{ .tail = at, .head = v.lines.start(16) } });
    try v.run(.{ .insert = .{ .text = "x\ny\n" } });
    try settle(&h);
    // Opened at the change, as a click on its change bar does.
    v.diff_view.open(15);
    try h.frame();
    try h.frame();
    // Opened at a change: no range left from before (one row selected).
    try std.testing.expect(nodeOf(&h.ui, .label, "1 line selected") == null);
    // The removed line, then Shift+Down: it and "x".
    h.clickNode(.list_item, "Line 16 removed: l15");
    try h.frame();
    h.key(.down, .{ .shift = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "2 lines selected") orelse return error.TestNoCount;
    // Roll back lines: "l15" back, "x" gone, "y" kept; one undo step.
    h.clickNode(.button, "Roll back lines");
    try h.frame();
    try settle(&h);
    const got = try std.testing.allocator.alloc(u8, v.lines.start(17) - v.lines.start(14));
    defer std.testing.allocator.free(got);
    _ = v.editor.buffer.text.copy(v.lines.start(14), got);
    try std.testing.expectEqualStrings("l14\nl15\ny\n", got);
    try v.run(.{ .undo = .{} });
    try settle(&h);
    // Stage lines, saved: the index has "l15" removed and "x" added, not "y".
    try v.document.?.save();
    try h.frame();
    try h.frame();
    h.clickNode(.list_item, "Line 16 removed: l15");
    try h.frame();
    h.key(.down, .{ .shift = true });
    try h.frame();
    try h.frame();
    var before = (try @import("../../staging.zig").Ctx.open(std.testing.allocator, std.testing.io, v.document.?.path)).?;
    defer before.deinit();
    const was = try before.indexText();
    h.clickNode(.button, "Stage lines");
    try h.frame();
    // The lines staged (which ones git agrees with: staging.zig's tests;
    // this fixture's HEAD isn't the base the view was given).
    try std.testing.expect(std.mem.startsWith(u8, &v.notice.buf, "Staged lines in same.txt."));
    var c = (try @import("../../staging.zig").Ctx.open(std.testing.allocator, std.testing.io, v.document.?.path)).?;
    defer c.deinit();
    try std.testing.expect(!std.mem.eql(u8, was, try c.indexText()));
}

test "diff view (#418): Guided: the two sides titled, a band per change with » rolling back and + staging" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(1000, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.tab, "Guided");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.mode == .guided);
    // Kept for next time: the app writes it as diff.layout.
    try std.testing.expect(h.view.diff_view.layout_changed);
    _ = nodeOf(&h.ui, .label, "HEAD · the last commit") orelse return error.TestNoOld;
    _ = nodeOf(&h.ui, .label, "Working tree · your file") orelse return error.TestNoNew;
    _ = nodeOf(&h.ui, .button, "Stage change 1") orelse return error.TestNoStage;
    // Each side its own line: HEAD's "l15" left, "changed 15" right.
    _ = nodeOf(&h.ui, .list_item, "Line 16 removed: l15; Line 16 added: changed 15") orelse return error.TestNoRow;
    h.clickNode(.button, "Roll back change 1: put the committed lines back");
    try h.frame();
    try settle(&h);
    try std.testing.expectEqual(@as(usize, 0), h.view.git_marks.hunks.len);
}

test "diff view (#469): staged counts the mode; an untracked file can be staged; the staged state is the shown file's, read again on the focus back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const stage = @import("../stage.zig");
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    // untracked.txt: in neither HEAD nor the index.
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&ub, "{s}/untracked.txt", .{root})));
    try std.testing.expectEqual(stage.Staged.none, stage.stagedOf(&h.view));
    // script.sh: the index's mode changed, its blob not: staged.
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&sb, "{s}/script.sh", .{root})));
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "update-index", "--chmod=+x", "script.sh" }, .cwd = .{ .path = root } });
    std.testing.allocator.free(res.stdout);
    std.testing.allocator.free(res.stderr);
    try std.testing.expect(stage.stagedOf(&h.view) != .none);
    // The disk's file not executable: the bit's reversal is unstaged.
    try tmp.dir.setFilePermissions(std.testing.io, "script.sh", .fromMode(0o644), .{});
    try std.testing.expectEqual(stage.Staged.part, stage.stagedOf(&h.view));
    try tmp.dir.setFilePermissions(std.testing.io, "script.sh", .fromMode(0o755), .{});
    try std.testing.expectEqual(stage.Staged.all, stage.stagedOf(&h.view));
    // The header's state is per file: read for the one shown.
    h.view.diff_view.staged = .all;
    h.view.diff_view.staged_at = h.view.editor.buffer.changes;
    h.view.diff_view.staged_doc = null;
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.staged.? != .all or stage.stagedOf(&h.view) == .all);
    // The focus back reads it again.
    h.view.diff_view.staged = .all;
    h.view.was_focused = false;
    try h.frame();
    try std.testing.expect(h.view.diff_view.staged == null or h.view.diff_view.staged.? == stage.stagedOf(&h.view));
}

test "revert_file (#469): an agent's roll back is its own undo step; the person's selection stays" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const Buffer = @import("../../Buffer.zig");
    const v = &h.view;
    try v.run(.{ .select = .{ .tail = 2, .head = 4 } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try @import("../../commands.zig").run(v, arena.allocator(), 7, "revert_file", null);
    const back = try v.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(back);
    try std.testing.expect(std.mem.indexOf(u8, back, "changed 15") == null);
    try std.testing.expectEqual(.{ 2, 4 }, h.range(0));
    try v.editor.run(7, .{ .undo = .{} });
    const again = try v.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(again);
    try std.testing.expect(std.mem.indexOf(u8, again, "changed 15") != null);
    _ = Buffer;
}

test "revert_file (#469): marks read for the file shown before don't roll back the one shown now" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&ub, "{s}/untracked.txt", .{root})));
    const before = try h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(before);
    // The same frame: same.txt's marks, their count as this one's.
    h.view.git_marks.changes = h.view.editor.buffer.changes;
    try harness.runJsonForTest(&h.view, "{\"revert_file\": {}}");
    const after = try h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "revert_file (#469): marks of the file's last opening aren't this opening's, its count of changes the same or not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const path = h.view.document.?.path;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(pb[0..path.len], path);
    const fs = &p.files.?;
    try @import("../tabs.zig").closeTabNow(&h.view, fs.find(pb[0..path.len]).?);
    try h.view.showOpen(try fs.open(pb[0..path.len]));
    const before = try h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(before);
    h.view.git_marks.changes = h.view.editor.buffer.changes;
    try harness.runJsonForTest(&h.view, "{\"revert_file\": {}}");
    const after = try h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "revert_file (#469): nothing rolled back while the text is hidden (Welcome over it)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"show_welcome\": {}}");
    try h.frame();
    try std.testing.expect(@import("../input.zig").textHidden(&h.view));
    try @import("../input.zig").revertFile(&h.view);
    const after = try h.view.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "changed 15") != null);
}

test "diff view (#470): Guided: a change taller than the list keeps its band with its first row scrolled off" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // Lines 3 to 28 replaced: one change of 26 rows, taller than the list.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (0..30) |i| try text.print(std.testing.allocator, "{s}{d}\n", .{ if (i >= 2 and i < 28) "n" else "l", i });
    try h.view.run(.{ .select = .{ .tail = 0, .head = h.view.editor.buffer.len() } });
    try h.view.run(.{ .insert = .{ .text = text.items } });
    try settle(&h);
    try h.w.resize(1000, 300, 1);
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.tab, "Guided");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.mode == .guided);
    h.view.diff_view.reveal = 24;
    for (0..3) |_| try h.frame();
    // Its first row isn't drawn; its band (and its buttons) still is.
    try std.testing.expect(nodeOf(&h.ui, .list_item, "Line 3 removed: l2; Line 3 added: n2") == null);
    _ = nodeOf(&h.ui, .list_item, "Line 25 removed: l24; Line 25 added: n24") orelse return error.TestNotScrolled;
    const back = nodeOf(&h.ui, .button, "Roll back change 1: put the committed lines back") orelse return error.TestNoBand;
    // Its buttons at the list's top, where they can be pressed.
    const list = nodeOf(&h.ui, .list, "Changes since HEAD") orelse return error.TestNoList;
    try std.testing.expect(back.bounds.y >= list.bounds.y and back.bounds.y < list.bounds.y + list.bounds.h);
}

/// The status fixture's `rel` shown (no HEAD set here), compared once.
fn openFixture(h: *Harness, p: *harness.ProjectFixture, tmp: *std.testing.TmpDir, rel: []const u8, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try @import("../../git/status.zig").writeWorkTree(tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.log", .data = "l\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/{s}", .{ root, rel })));
    errdefer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(700, 500, 1);
    try settle(h);
}

test "diff view (#486): an untracked file shows its lines added, Untracked; Roll back asks, then deletes it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try openFixture(&h, &p, &tmp, "untracked.txt", &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list_item, "Line 1 added: u") orelse return error.TestNoRow;
    _ = nodeOf(&h.ui, .label, "Untracked") orelse return error.TestNoStatus;
    _ = nodeOf(&h.ui, .label, "1 added, 0 removed") orelse return error.TestNoCounts;
    // Roll back file: asked first; Cancel keeps it.
    h.clickNode(.button, "Roll back file");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Delete") orelse return error.TestNotAsked;
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    try tmp.dir.access(std.testing.io, "untracked.txt", .{});
    // Deleted only in the folder open's repository: the fixture's.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    h.view.project.root = root_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &root_buf)];
    h.clickNode(.button, "Roll back file");
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Delete");
    try h.frame();
    try h.frame();
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "untracked.txt", .{}));
}

test "diff view (#486): a file added to the index shows Added; an ignored one says so, with nothing to compare" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try openFixture(&h, &p, &tmp, "added.txt", &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .list_item, "Line 1 added: added") orelse return error.TestNoRow;
    _ = nodeOf(&h.ui, .label, "Added") orelse return error.TestNoStatus;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/x.log", .{root})));
    try settle(&h);
    h.view.diff_view.open(null);
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Ignored by git: nothing to compare.") orelse return error.TestNoWhy;
}

test "diff view (#486 review): Roll back on a new file opened through a shorter linked folder asks about it by its path in the work tree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try openFixture(&h, &p, &tmp, "same.txt", &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &root_buf)];
    // A link in /tmp to the fixture's newdir/a: "/tmp/<link>/b.txt" is
    // shorter than "newdir/a/b.txt" in the work tree.
    var rnd: [2]u8 = undefined;
    std.testing.io.random(&rnd);
    var link_buf: [32]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "/tmp/s{x}", .{std.mem.readInt(u16, &rnd, .little)});
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().symLink(std.testing.io, try std.fmt.bufPrint(&target_buf, "{s}/newdir/a", .{root}), link, .{ .is_directory = true });
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, link) catch {};
    var file_buf: [64]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&file_buf, "{s}/b.txt", .{link})));
    try settle(&h);
    h.view.project.root = root;
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    h.clickNode(.button, "Roll back file");
    try h.frame();
    try h.frame();
    const a = h.view.scm_ask orelse return error.TestNotAsked;
    try std.testing.expectEqualStrings("newdir/a/b.txt", a.full.items[a.full.items.len - a.rel_len ..]);
    try std.testing.expect(std.mem.startsWith(u8, a.full.items, root));
}

test "diff view (#490 review): Stage file on an untracked file shows it Added, Unstage file Untracked again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try openFixture(&h, &p, &tmp, "untracked.txt", &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Untracked") orelse return error.TestNoStatus;
    h.clickNode(.button, "Stage file");
    try settle(&h);
    _ = nodeOf(&h.ui, .label, "Added") orelse return error.TestNotAdded;
    h.clickNode(.button, "Unstage file");
    try settle(&h);
    _ = nodeOf(&h.ui, .label, "Untracked") orelse return error.TestNotUntracked;
}

/// The diff open at its change (line 16), the window short (#489).
fn openShort(h: *Harness) !void {
    try h.w.resize(700, 200, 1);
    // The caret on the changed line, the text scrolled to the end.
    try h.view.run(.{ .select = .{ .tail = 60, .head = 60 } });
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
}

/// Line 16 (index 15) is the caret's and in view.
fn expectAtLine16(h: *Harness) !void {
    try std.testing.expect(!h.view.diff_view.shown);
    try std.testing.expectEqual(15, h.view.editor.buffer.text.lineOf(h.caret()).?);
    const y = h.view.geometry.y(15);
    try std.testing.expect(y >= 0 and y < 200);
}

test "diff view (#489): Open File in the header shows the text at the selected row's line, in view, the keys there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try openShort(&h);
    h.key(.down, .{}); // the added line
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Open File");
    try h.frame();
    try h.frame();
    try expectAtLine16(&h);
    // The keys on the text: typing lands there.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expectEqual(@as(u8, 'x'), h.view.editor.buffer.text.byteAt(h.caret() - 1));
}

test "diff view (#489): open_file_from_diff and Ctrl+K O from a removed row land on the change's line; nothing without the diff" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try openShort(&h);
    try std.testing.expect((nodeOf(&h.ui, .list_item, "Line 16 removed: l15") orelse return error.TestNoRow).state.selected);
    try harness.runJsonForTest(&h.view, "{\"open_file_from_diff\": {}}");
    try h.frame();
    try h.frame();
    try expectAtLine16(&h);
    // Without the diff: nothing moves.
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try harness.runJsonForTest(&h.view, "{\"open_file_from_diff\": {}}");
    try h.frame();
    try std.testing.expectEqual(0, h.caret());
    // The key.
    try openShort(&h);
    h.key(.k, .{ .ctrl = true });
    h.key(.o, .{});
    try h.frame();
    try h.frame();
    try expectAtLine16(&h);
}

test "diff view (#489): a double click on a line shows the text there; a single click or two far apart stays" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try openShort(&h);
    // Two clicks a second apart: still the diff.
    h.clickNode(.list_item, "Line 16 added: changed 15");
    try h.frame();
    h.clickNode(.list_item, "Line 16 added: changed 15");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
    // Two presses in back-to-back frames: the text at that line.
    const b = (nodeOf(&h.ui, .list_item, "Line 16 added: changed 15") orelse return error.TestNoRow).bounds;
    const pt: zui.Event.Point = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
    for (0..2) |_| {
        h.w.inject(.{ .pointer_motion = pt });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = pt.x, .y = pt.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = pt.x, .y = pt.y } });
        try h.frame();
    }
    try h.frame();
    try expectAtLine16(&h);
}

test "diff view (#489): Enter on a line far down brings it into view" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try openShort(&h);
    h.key(.down, .{});
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try expectAtLine16(&h);
}

test "diff view (#489): another file shown, from the Explorer, shows its text; the tab says (Changes) while the diff shows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try openShort(&h);
    _ = nodeOf(&h.ui, .tab, "same.txt (Changes)") orelse return error.TestNoChangesTab;
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.treeitem, "a.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "a.txt"));
    // Back to same.txt's tab: its text, not the diff.
    h.clickNode(.tab, "same.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.diff_view.shown);
}

test "diff view (#489 review): a double click on a fold opens it and stays in the diff" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(700, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    var label: ?[]const u8 = null;
    for (h.ui.semantics) |n| if (n.role == .list_item and std.mem.endsWith(u8, n.label, "unchanged lines, folded")) {
        label = n.label;
        break;
    };
    const fold = (nodeOf(&h.ui, .list_item, label orelse return error.TestNoFold) orelse return error.TestNoFold).bounds;
    const pt: zui.Event.Point = .{ .x = fold.x + fold.w / 2, .y = fold.y + fold.h / 2 };
    for (0..2) |_| {
        h.w.inject(.{ .pointer_motion = pt });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = pt.x, .y = pt.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = pt.x, .y = pt.y } });
        try h.frame();
    }
    try h.frame();
    try std.testing.expect(h.view.diff_view.shown);
}

/// setUp's file with its changed line 16 made long: 300 `x`s, then END.
fn setUpLong(h: *Harness, p: *harness.ProjectFixture, tmp: *std.testing.TmpDir, path_buf: []u8) !void {
    try setUp(h, p, tmp, path_buf);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (0..30) |i| if (i == 15) {
        try text.appendSlice(std.testing.allocator, "changed 15 ");
        try text.appendNTimes(std.testing.allocator, 'x', 300);
        try text.appendSlice(std.testing.allocator, " END\n");
    } else try text.print(std.testing.allocator, "l{d}\n", .{i});
    try h.view.run(.{ .select = .{ .tail = 0, .head = h.view.editor.buffer.len() } });
    try h.view.run(.{ .insert = .{ .text = text.items } });
    try settle(h);
}

test "diff view (#701): a long line scrolls sideways, by the wheel and Left/Right, as far as its end and no further; a short diff doesn't" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUpLong(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    const d = &h.view.diff_view;
    try std.testing.expectEqual(0, d.scroll_x);
    // The sideways wheel over the rows.
    const list = (nodeOf(&h.ui, .list, "Changes since HEAD") orelse return error.TestNoList).bounds;
    h.w.inject(.{ .pointer_motion = .{ .x = list.x + list.w / 2, .y = list.y + list.h / 2 } });
    h.w.inject(.{ .scroll = .{ .x = 40, .y = 0 } });
    try h.frame();
    try std.testing.expect(d.scroll_x > 0);
    // Right to the end: the last column shown, and no further.
    for (0..200) |_| {
        h.key(.right, .{});
        try h.frame();
    }
    const most = d.scroll_x;
    try std.testing.expect(most > 0);
    h.key(.right, .{});
    try h.frame();
    try std.testing.expectEqual(most, d.scroll_x);
    // The numbers stay: the first row's number is where it was.
    // Left back to the start.
    for (0..200) |_| {
        h.key(.left, .{});
        try h.frame();
    }
    try std.testing.expectEqual(0, d.scroll_x);
    // Split: one offset for both sides.
    h.clickNode(.tab, "Split");
    try h.frame();
    d.focus_list = true; // the switch has the keys
    try h.frame();
    h.key(.right, .{});
    try h.frame();
    try std.testing.expect(d.scroll_x > 0);
    // Opened again: from the start.
    h.key(.escape, .{});
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, d.scroll_x);
}

test "diff view (#701): a short diff doesn't scroll sideways" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    for (0..5) |_| {
        h.key(.right, .{});
        try h.frame();
    }
    try std.testing.expectEqual(0, h.view.diff_view.scroll_x);
}

test "golden (#701): Split scrolled sideways: the numbers and signs stay, the text moves, END in view" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.follow_system = false;
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUpLong(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.tab, "Split");
    try h.frame();
    h.view.diff_view.focus_list = true;
    try h.frame();
    for (0..200) |_| {
        h.key(.right, .{});
        try h.frame();
    }
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/diff_scroll_dark.png");
}

/// As far right as Right goes.
fn mostRight(h: *Harness) !f64 {
    for (0..400) |_| {
        h.key(.right, .{});
        try h.frame();
    }
    return h.view.diff_view.scroll_x;
}

test "diff view (#698 review): HEAD's tabbed line reaches its end at a wider tab width" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUpWith(&h, &p, &tmp, &path_buf, "\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\tx");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const was = h.view.options;
    defer h.view.setOptions(was) catch {};
    var opts = was;
    opts.tab_width = 2;
    try h.view.setOptions(opts);
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    const narrow = try mostRight(&h);
    opts.tab_width = 8;
    try h.view.setOptions(opts);
    try h.frame();
    const wide = try mostRight(&h);
    try std.testing.expect(wide > narrow + 200);
}

test "diff view (#698 review): a long line shown grows the range when the text's width wasn't measured whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUpLong(&h, &p, &tmp, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"open_diff\": {}}");
    try h.frame();
    try h.frame();
    const measured = try mostRight(&h);
    // As a text past `measured` starts: only what was shown counted.
    h.view.widest = 0;
    for (0..400) |_| {
        h.key(.left, .{});
        try h.frame();
    }
    try std.testing.expectEqual(measured, try mostRight(&h));
}
