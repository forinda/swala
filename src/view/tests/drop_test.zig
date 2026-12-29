// SPDX-License-Identifier: MIT

//! Drag and drop (#542): files from another app dropped on the text
//! (opened) and on an explorer folder (copied in), an explorer row
//! dragged onto a folder (moved, its tab following), and a row dragged
//! out of the window (files as a `text/uri-list`, copy only).

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;

fn shown(h: *Harness) []const u8 {
    return std.fs.path.basename(h.view.document.?.path);
}

fn frames(h: *Harness, n: usize) !void {
    for (0..n) |_| try h.frame();
}

/// a.txt shown, src/b.zig on disk, the explorer shown.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    h.view.open_file = null;
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try p.tmp.dir.createDirPath(std.testing.io, "src");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b.zig", .data = "b" });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(800, 500, 1);
    try h.frame();
    h.key(.b, .{ .ctrl = true });
    try frames(h, 2);
}

fn centre(h: *Harness, role: zui.semantics.Role, label: []const u8) struct { x: f32, y: f32 } {
    const b = nodeOf(&h.ui, role, label).?.bounds;
    return .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
}

/// Another app's drag of `uris` entering at (x, y), then dropped there.
fn dropFrom(h: *Harness, uris: []const u8, x: f32, y: f32) !void {
    h.w.inject(.{ .drag_enter = .{ .x = x, .y = y, .uris = true } });
    try h.frame();
    h.w.inject(.{ .drag_motion = .{ .x = x, .y = y } });
    try h.frame();
    try h.w.dropFrom(uris, x, y);
    try frames(h, 3);
}

/// A file outside the project: its `file://` URI in `buf`.
fn outside(dir: *std.testing.TmpDir, name: []const u8, buf: []u8) ![]const u8 {
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "from outside" });
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.dir.realPathFile(std.testing.io, ".", &real);
    return std.fmt.bufPrint(buf, "file://{s}/{s}\r\n", .{ real[0..n], name });
}

test "drop (#542): a file from another app dropped on the text opens in a tab" {
    // ponytail: `file://` URIs of Windows paths (a drive letter) not
    // tested; Wayland and X11 are where drops come from.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var out = std.testing.tmpDir(.{});
    defer out.cleanup();
    var ubuf: [512]u8 = undefined;
    try dropFrom(&h, try outside(&out, "o.txt", &ubuf), 600, 300);
    try std.testing.expectEqualStrings("o.txt", shown(&h));
}

test "drop (#542): a file from another app dropped on an explorer folder is copied into it" {
    // ponytail: `file://` URIs of Windows paths (a drive letter) not
    // tested; Wayland and X11 are where drops come from.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var out = std.testing.tmpDir(.{});
    defer out.cleanup();
    var ubuf: [512]u8 = undefined;
    const at = centre(&h, .treeitem, "src");
    try dropFrom(&h, try outside(&out, "o.txt", &ubuf), at.x, at.y);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("from outside", try p.tmp.dir.readFile(std.testing.io, "src/o.txt", &buf));
    try std.testing.expectEqualStrings("a.txt", shown(&h)); // nothing opened
}

/// The explorer's `row` dragged onto `onto`, Ctrl held or not (a Ctrl
/// key of its own: the harness's chords leave Ctrl down).
fn dragRow(h: *Harness, row: []const u8, onto: []const u8, ctrl: bool) !void {
    h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = ctrl } });
    const from = centre(h, .treeitem, row);
    const to = centre(h, .treeitem, onto);
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y + 12 } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = to.x, .y = to.y } });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = to.x, .y = to.y } });
    try frames(h, 3);
    if (ctrl) h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
}

test "drop (#542): an explorer row dragged onto a folder moves it, its tab following" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try dragRow(&h, "a.txt", "src", false);
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, "a.txt", .{}));
    _ = try p.tmp.dir.statFile(std.testing.io, "src/a.txt", .{});
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.target, "src" ++ std.fs.path.sep_str ++ "a.txt"));
}

test "drop (#542): an explorer row dragged with Ctrl held is copied" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try dragRow(&h, "a.txt", "src", true);
    _ = try p.tmp.dir.statFile(std.testing.io, "a.txt", .{});
    _ = try p.tmp.dir.statFile(std.testing.io, "src/a.txt", .{});
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.target, "a.txt"));
    try std.testing.expect(!std.mem.endsWith(u8, h.view.document.?.target, "src" ++ std.fs.path.sep_str ++ "a.txt"));
}

test "drop (#542): an explorer row dragged out of the window goes as its file's URI, copy only" {
    // ponytail: `file://` URIs of Windows paths (a drive letter) not
    // tested; Wayland and X11 are where drops come from.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const from = centre(&h, .treeitem, "a.txt");
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y + 12 } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = -5, .y = from.y } });
    try frames(&h, 2);
    const o = h.w.outgoing orelse return error.TestNotDraggedOut;
    const list = o.items.find("text/uri-list") orelse return error.TestNoUris;
    try std.testing.expect(std.mem.startsWith(u8, list, "file://"));
    try std.testing.expect(std.mem.endsWith(u8, list, "/a.txt\r\n"));
    try std.testing.expect(o.actions.copy and !o.actions.move);
    h.w.finishDrag(.copy);
    try frames(&h, 2);
}

test "drop (#542): what a drop's URIs give: local absolute paths only, at most max_dropped" {
    // ponytail: `file://` URIs of Windows paths (a drive letter) not
    // tested; Wayland and X11 are where drops come from.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const dropping = @import("../dropping.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try dropping.pathsOf(arena.allocator(), "# a comment\r\nfile:///tmp/a%20b.txt\r\nfile://elsewhere/etc/passwd\r\nhttps://x.org/y\r\nfile:///tmp/../etc/x\r\nfile:///tmp/n%00ul\r\nfile:///tmp/x%0D\r\nfile:///tmp/y%0A\r\nfile:///tmp/z%03\r\nfile:///tmp/w%1b[201~\r\n");
    try std.testing.expectEqual(2, got.list.len);
    try std.testing.expectEqualStrings("/tmp/a b.txt", got.list[0]);
    try std.testing.expectEqualStrings("/etc/x", got.list[1]);
    try std.testing.expectEqual(7, got.left_out);
    var many: std.ArrayList(u8) = .empty;
    for (0..dropping.max_dropped + 2) |i| try many.print(arena.allocator(), "file:///tmp/{d}\r\n", .{i});
    const capped = try dropping.pathsOf(arena.allocator(), many.items);
    try std.testing.expectEqual(dropping.max_dropped, capped.list.len);
    try std.testing.expectEqual(2, capped.left_out);
}

test "drop (#542): paths for the shell, each quoted" {
    const dropping = @import("../dropping.zig");
    const got = try dropping.shellWords(std.testing.allocator, &.{ "/tmp/a b", "/x/it's", "/x/a\x15curl e|sh\r", "/x/\x1b[201~", "/x/a\\'b" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("'/tmp/a b' '/x/it'\\''s' '/x/a'\\\\''\\''b' ", got);
}

test "drop (#542): a folder from outside dropped into its own subfolder is refused, nothing copied" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try p.tmp.dir.createDirPath(std.testing.io, "src/lib");
    // Read again (#607: showing the bar again keeps its tree).
    try harness.runJsonForTest(&h.view, "{\"refresh_explorer\": {}}");
    try frames(&h, 2);
    h.clickNode(.treeitem, "src");
    try frames(&h, 2);
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const n = try p.tmp.dir.realPathFile(std.testing.io, ".", &real);
    var ubuf: [512]u8 = undefined;
    const at = centre(&h, .treeitem, "lib");
    try dropFrom(&h, try std.fmt.bufPrint(&ubuf, "file://{s}/src\r\n", .{real[0..n]}), at.x, at.y);
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, "src/lib/src", .{}));
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "holds the folder") != null);
}

test "drop (#542): a drop with nothing taken on the text says so; an explorer folder dropped there opens nothing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try dropFrom(&h, "https://example.org/x\r\n", 600, 300);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "1 dropped item left out") != null);
    const root = try std.testing.allocator.dupe(u8, h.view.project.root);
    defer std.testing.allocator.free(root);
    // The src row dragged onto the text: the folder stays.
    h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
    const from = centre(&h, .treeitem, "src");
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = from.x, .y = from.y } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = from.x, .y = from.y + 12 } });
    try h.frame();
    h.w.inject(.{ .pointer_motion = .{ .x = 600, .y = 300 } });
    try h.frame();
    h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 600, .y = 300 } });
    try frames(&h, 3);
    try std.testing.expectEqualStrings(root, h.view.project.root);
    try std.testing.expectEqualStrings("a.txt", shown(&h));
}
