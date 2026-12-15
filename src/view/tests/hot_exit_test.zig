// SPDX-License-Identifier: MIT

//! Hot exit (#141): quitting keeps unsaved text as backups, no dialog;
//! the next run restores it with the session.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const session = @import("../../session.zig");
const hot_exit = @import("../../hot_exit.zig");

fn withStore(h: *Harness, p: *ProjectFixture) !void {
    try p.init(h);
    try p.withFiles(h);
    h.view.open_file = null;
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
}

fn abs(buf: []u8, h: *Harness, name: []const u8) ![]const u8 {
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &root);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ root[0..n], name });
}

fn typeText(h: *Harness, text: []const u8) !void {
    h.w.inject(.{ .text = .init(text) });
    try h.frame();
}

/// The first run: a.txt edited, an untitled file typed in, then quit.
fn firstRun(h: *Harness, p: *ProjectFixture) !void {
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, h, "a.txt")));
    try h.frame();
    try typeText(h, "edited ");
    try h.view.newFile();
    try h.frame();
    try typeText(h, "scratch");
    h.askClose();
    try h.frame();
    _ = p;
}

/// A second run on the same folder and state; restores the session.
fn secondRun(h2: *Harness, p2: *ProjectFixture, h: *const Harness) !void {
    try withStore(h2, p2);
    h2.view.project.root = h.view.project.root;
    h2.view.recent_store = h.view.recent_store;
    try std.testing.expect(try session.restore(&h2.view));
}

fn untitledText(h2: *Harness) ![]const u8 {
    for (h2.view.files.?.list.items) |o| if (o.doc.isUntitled()) return o.doc.editor.text(std.testing.allocator);
    return error.TestNoUntitled;
}

test "hot exit (#141): quit asks nothing; the next run has the unsaved text and the untitled file back" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try firstRun(&h, &p);
    try std.testing.expect(h.view.closing);
    try std.testing.expect(!h.view.close_dialog);
    // The file on disk is untouched.
    var buf: [64]u8 = undefined;
    const on_disk = try p.tmp.dir.readFile(std.testing.io, "a.txt", &buf);
    try std.testing.expect(std.mem.indexOf(u8, on_disk, "edited") == null);
    // The backups are the user's alone.
    if (@import("builtin").os.tag != .windows) {
        var dbuf: [32]u8 = undefined;
        var nbuf: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&nbuf, "{s}/0", .{hot_exit.dirOf(&dbuf, h.view.project.root)});
        const st = try p.tmp.dir.statFile(std.testing.io, name, .{});
        try std.testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
        const dst = try p.tmp.dir.statFile(std.testing.io, hot_exit.dirOf(&dbuf, h.view.project.root), .{});
        try std.testing.expectEqual(0o700, dst.permissions.toMode() & 0o777);
        const top = try p.tmp.dir.statFile(std.testing.io, "backups", .{});
        try std.testing.expectEqual(0o700, top.permissions.toMode() & 0o777);
    }
    h.view.show(&h.editor, null, null) catch {};

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    var a: ?*@import("../../files.zig").Files.Open = null;
    for (h2.view.files.?.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), "a.txt")) {
        a = o;
    };
    const text = try a.?.doc.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "edited ") != null);
    try std.testing.expect(a.?.doc.modified());
    const u = try untitledText(&h2);
    defer std.testing.allocator.free(u);
    try std.testing.expectEqualStrings("scratch", u);
    // Nothing flagged: the file didn't change.
    try std.testing.expectEqual(0, h2.view.notice.len);
}

test "hot exit (#141): a file changed on disk since is flagged, and a save doesn't overwrite it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try firstRun(&h, &p);
    h.view.show(&h.editor, null, null) catch {};
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed elsewhere, longer\n" });

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    try std.testing.expect(std.mem.indexOf(u8, h2.view.notice.text(), "changed on disk") != null);
    for (h2.view.files.?.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), "a.txt")) {
        try std.testing.expectError(error.ChangedOnDisk, o.doc.save());
    };
}

test "hot exit (#141): off in the settings, quit asks as before" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    h.view.options.hot_exit = false;
    try firstRun(&h, &p);
    try std.testing.expect(!h.view.closing);
    try std.testing.expect(h.view.close_dialog);
    h.view.show(&h.editor, null, null) catch {};
}
