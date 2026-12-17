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

test "session (#182): written through a temporary file of its own, not one every swala shares" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    // Where a fixed temporary name would go, something else is.
    try p.tmp.dir.createDirPath(std.testing.io, "sessions/.new");
    var b1: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b1, &h, "a.txt")));
    try h.frame(); // written
    defer h.view.show(&h.editor, null, null) catch {};
    var name_buf: [64]u8 = undefined;
    var buf: [4096]u8 = undefined;
    const text = try p.tmp.dir.readFile(std.testing.io, session.nameOf(&name_buf, h.view.project.root), &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "a.txt") != null);
}

test "session (#182): one that can't be read is left alone, not replaced by the tabs open now" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warning is expected
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    var name_buf: [64]u8 = undefined;
    const name = session.nameOf(&name_buf, h.view.project.root);
    try p.tmp.dir.createDirPath(std.testing.io, "sessions");
    // Past what's read (more on Windows, whose paths are longer):
    // restore can't read it.
    const big = try std.testing.allocator.alloc(u8, session.max_file + 1);
    defer std.testing.allocator.free(big);
    @memset(big, '#');
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = big });
    try std.testing.expect(!try session.restore(&h.view));
    var b1: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b1, &h, "a.txt")));
    try h.frame();
    defer h.view.show(&h.editor, null, null) catch {};
    const st = try p.tmp.dir.statFile(std.testing.io, name, .{});
    try std.testing.expectEqual(@as(u64, session.max_file + 1), st.size);
}

test "session (#188): editor groups come back, each its tabs and file, the active one with the keys" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "c" });
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b1, &h, "a.txt")));
    try std.testing.expect(try h.view.openFile(try abs(&b2, &h, "c.txt")));
    h.key(.backslash, .{ .ctrl = true }); // c.txt split right
    try h.frame();
    try h.frame();
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try h.frame(); // written: the first group active
    h.view.show(&h.editor, null, null) catch {};

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try withStore(&h2, &p2);
    defer p2.deinit();
    h2.view.project.root = h.view.project.root;
    h2.view.recent_store = h.view.recent_store;
    try std.testing.expect(try session.restore(&h2.view));
    defer h2.view.show(&h2.editor, null, null) catch {};
    try std.testing.expectEqual(2, h2.view.groups.items.len);
    try std.testing.expectEqual(0, h2.view.group);
    try std.testing.expectEqual(2, h2.view.tabs.items.len);
    try std.testing.expectEqualStrings("c.txt", std.fs.path.basename(h2.view.document.?.path));
    const other = h2.view.groups.items[1].saved.?;
    try std.testing.expectEqual(1, other.tabs.items.len);
    try std.testing.expectEqualStrings("c.txt", std.fs.path.basename(other.document.?.path));
    try std.testing.expectEqual(2, h2.view.files.?.list.items.len);
}

test "session (#266): the side bar's width and the bottom panes' heights come back with the folder" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    var b1: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b1, &h, "a.txt")));
    h.view.explorer.fraction = 0.3;
    h.view.pane_sizes[1] = 0.45;
    try h.frame(); // written
    h.view.show(&h.editor, null, null) catch {};

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try withStore(&h2, &p2);
    defer p2.deinit();
    h2.view.project.root = h.view.project.root;
    h2.view.recent_store = h.view.recent_store;
    try std.testing.expect(try session.restore(&h2.view));
    defer h2.view.show(&h2.editor, null, null) catch {};
    try std.testing.expectEqual(0.3, h2.view.explorer.fraction);
    try std.testing.expectEqual(0.45, h2.view.pane_sizes[1]);
    try std.testing.expect(std.math.isNan(h2.view.pane_sizes[0]));
}
