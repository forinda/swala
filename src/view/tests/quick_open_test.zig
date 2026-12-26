// SPDX-License-Identifier: MIT

//! Quick open (#118): Ctrl+P lists the project's files, fuzzy-matched as
//! typed; Enter opens the one chosen in a tab.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;

fn shown(h: *Harness) []const u8 {
    return h.view.document.?.path;
}

/// The project's a.txt and src/b.zig, a.txt shown in a tab; files.zig
/// opens what's chosen.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    try p.withFiles(h);
    h.view.open_file = null;
    // Not listed: ignored.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.log", .data = "" });
    const a = try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root}));
    try h.view.showOpen(a);
    try h.w.resize(600, 400, 1);
    try h.frame();
}

test "quick open: Ctrl+P lists the project's files, ignored ones left out; typing filters, Enter opens one in a tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.p, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    _ = nodeOf(&h.ui, .label, "a.txt") orelse return error.TestExpectedFile;
    _ = nodeOf(&h.ui, .label, "src/b.zig") orelse return error.TestExpectedFile;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .label, "x.log"));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .label, "Save")); // no commands
    h.w.inject(.{ .text = .init("bz") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    try std.testing.expect(std.mem.endsWith(u8, shown(&h), "src/b.zig"));
    _ = nodeOf(&h.ui, .tab, "b.zig") orelse return error.TestExpectedTab;
    _ = nodeOf(&h.ui, .tab, "a.txt") orelse return error.TestExpectedTab;
    // The keys are the text's.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expect(h.view.document.?.modified());
}

test "quick open: a file already open keeps its selections" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.runLocal(.{ .select = .{ .tail = 4, .head = 7 } });
    h.key(.p, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("bz") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    h.key(.p, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("a.txt") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(std.mem.endsWith(u8, shown(&h), "a.txt"));
    try std.testing.expectEqual(.{ 4, 7 }, h.range(0));
}

test "quick open and the command palette are one at a time, each with its own list and its prefix (#347)" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.p, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("a") });
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    try std.testing.expectEqualStrings(">", h.view.palette_query.items);
    h.w.inject(.{ .text = .init("save") });
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Save") orelse return error.TestExpectedCommands;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .label, "a.txt"));
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
    h.key(.p, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("", h.view.palette_query.items);
    _ = nodeOf(&h.ui, .label, "a.txt") orelse return error.TestExpectedFile;
}

test "quick open: Go › Go to File in the menu bar, and the palette's Go to File" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.menuitem, "Go");
    try h.frame();
    h.clickNode(.menuitem, "Go to File");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    _ = nodeOf(&h.ui, .label, "src/b.zig") orelse return error.TestExpectedFile;
    h.key(.escape, .{});
    try h.frame();
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("go to file") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    _ = nodeOf(&h.ui, .label, "src/b.zig") orelse return error.TestExpectedFile;
}
