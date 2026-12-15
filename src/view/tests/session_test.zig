// SPDX-License-Identifier: MIT

//! A folder's session (#138): its tabs written as they change, opened
//! again by the next run and by Open Folder.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const session = @import("../../session.zig");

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

test "session: two runs: the tabs, the one shown and the explorer come back; a file gone is left out" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "c" });
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    var b3: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b1, &h, "a.txt")));
    try std.testing.expect(try h.view.openFile(try abs(&b2, &h, "c.txt")));
    try std.testing.expect(try h.view.openFile(try abs(&b3, &h, "src/b.zig")));
    try h.view.toggleExplorer();
    try std.testing.expect(try h.view.openFile(try abs(&b2, &h, "c.txt"))); // shown
    try h.frame(); // written
    h.view.show(&h.editor, null, null) catch {};

    // The next run, on the same folder and state.
    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try withStore(&h2, &p2);
    defer p2.deinit();
    h2.view.project.root = h.view.project.root;
    h2.view.recent_store = h.view.recent_store;
    try p.tmp.dir.deleteFile(std.testing.io, "src/b.zig");
    try std.testing.expect(try session.restore(&h2.view));
    defer h2.view.show(&h2.editor, null, null) catch {};
    const list = h2.view.files.?.list.items;
    try std.testing.expectEqual(2, list.len);
    try std.testing.expectEqualStrings("c.txt", std.fs.path.basename(h2.view.document.?.path));
    try std.testing.expect(h2.view.explorer.shown);
}

test "session: none kept for a folder: nothing opened" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try std.testing.expect(!try session.restore(&h.view));
}
