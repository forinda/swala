// SPDX-License-Identifier: MIT

//! Breakpoints in the window (#324): F9, the gutter's icon column, their
//! labels, the commands agents run, kept per folder.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const session = @import("../../session.zig");
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");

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

/// The harness on a folder with `text` in `f.txt`, shown.
fn opened(h: *Harness, p: *ProjectFixture, text: []const u8, path_buf: []u8) ![]const u8 {
    try h.init("");
    try withStore(h, p);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = text });
    const path = try abs(path_buf, h, "f.txt");
    try std.testing.expect(try h.view.openFile(path));
    try h.frame();
    return h.view.document.?.target;
}

fn caretTo(h: *Harness, at: usize) !void {
    try h.view.editor.run(Buffer.local, .{ .select = .{ .tail = at, .head = at } });
}

test "breakpoints (#324): F9 sets one on the caret's line, a labelled marker in the gutter; F9 again takes it out" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    _ = try opened(&h, &p, "a\nb\nc\nd\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try caretTo(&h, 4); // line 3
    h.key(.f9, .{});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 3") orelse return error.TestExpectedMarker;
    h.key(.f9, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Breakpoint on line 3"));
}

test "breakpoints (#324): two carets, two lines toggled; typing a line above moves the marker down" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    _ = try opened(&h, &p, "a\nb\nc\nd\ne\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try caretTo(&h, 0);
    try h.view.editor.run(Buffer.local, .{ .add_cursor_at = .{ .at = 4 } });
    h.key(.f9, .{});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 1") orelse return error.TestExpectedMarker;
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 3") orelse return error.TestExpectedMarker;
    try caretTo(&h, 0);
    try h.view.editor.run(Buffer.local, .{ .insert = .{ .text = "top\n" } });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 2") orelse return error.TestExpectedMarker;
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 4") orelse return error.TestExpectedMarker;
}

test "breakpoints (#324): a click left of the numbers sets one; a click on it takes it out; a click on a number still selects the line" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    _ = try opened(&h, &p, "a\nb\nc\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.click(.{ .x = 2, .y = h.at(1, 0).y });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 2") orelse return error.TestExpectedMarker;
    h.clickNode(.button, "Breakpoint on line 2");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Breakpoint on line 2"));
    // The number "3": its line selected, no breakpoint.
    const f = try h.built();
    const number_x = for (f.list.commands.items) |cmd| {
        if (cmd == .glyph and cmd.glyph.x < h.view.geometry.text_x - h.view.geometry.column_w and cmd.glyph.y >= h.view.geometry.line0_y + 2 * h.view.geometry.line_h) break cmd.glyph.x + 2;
    } else return error.TestExpectedNumber;
    h.click(.{ .x = number_x, .y = h.at(2, 0).y });
    try h.frame();
    try std.testing.expectEqual(.{ 4, 6 }, h.range(0));
    try std.testing.expectEqual(0, h.view.breakpoints.count());
}

test "breakpoints (#324): on a line with an error, one marker naming both" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    _ = try opened(&h, &p, "one\nabcdefgh\nthree\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.editor.run(7, .{ .decorate = .{ .source = "test", .items = &.{.{ .from = 6, .to = 9, .tone = .@"error", .message = "expected ';'" }} } });
    try caretTo(&h, 5);
    h.key(.f9, .{});
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 2; Error: expected ';'") orelse return error.TestExpectedMarker;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Error on line 2: expected ';'"));
}

test "breakpoints (#324): an untitled file says to save first; nothing set" {
    var h: Harness = undefined;
    try h.init("a\nb\n");
    defer h.deinit();
    h.key(.f9, .{});
    try h.frame();
    try std.testing.expectEqual(0, h.view.breakpoints.count());
}

test "breakpoints (#324): agents set, edit, list and take them out by path and line" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    const path = try opened(&h, &p, "a\nb\nc\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const agent: Buffer.Author = 9;
    const J = struct {
        fn v(ar: std.mem.Allocator, t: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, ar, t, .{});
        }
    };
    const set = try std.fmt.allocPrint(a, "{{\"path\":{f},\"line\":2}}", .{std.json.fmt(path, .{})});
    const out = (try commands.run(&h.view, a, agent, "toggle_breakpoint", try J.v(a, set))).?;
    try std.testing.expect(std.mem.indexOf(u8, out, "\"line\":2,\"on\":true") != null);
    const edit = try std.fmt.allocPrint(a, "{{\"path\":{f},\"line\":2,\"condition\":\"x > 1\"}}", .{std.json.fmt(path, .{})});
    const got = (try commands.run(&h.view, a, agent, "edit_breakpoint", try J.v(a, edit))).?;
    try std.testing.expect(std.mem.indexOf(u8, got, "\"condition\":\"x > 1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"enabled\":true") != null);
    const all = (try commands.run(&h.view, a, agent, "list_breakpoints", try J.v(a, "{}"))).?;
    try std.testing.expect(std.mem.indexOf(u8, all, "\"line\":2") != null);
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, agent, "toggle_breakpoint", try J.v(a, "{\"path\":\"rel.txt\",\"line\":1}")));
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, agent, "toggle_breakpoint", try J.v(a, "{\"line\":-1}")));
    _ = try commands.run(&h.view, a, agent, "remove_all_breakpoints", try J.v(a, "{}"));
    try std.testing.expectEqual(0, h.view.breakpoints.count());
}

test "breakpoints (#324): kept per folder: the next run on it has them; a broken file reads as none" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    _ = try opened(&h, &p, "a\nb\nc\n", &buf);
    defer h.deinit();
    defer p.deinit();
    try caretTo(&h, 2);
    h.key(.f9, .{});
    try h.frame();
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
    _ = try session.restore(&h2.view);
    defer h2.view.show(&h2.editor, null, null) catch {};
    try std.testing.expectEqual(1, h2.view.breakpoints.count());

    // Broken: none, and no panic.
    var name: [64]u8 = undefined;
    const file = try std.fmt.bufPrint(&name, "sessions/{x:0>16}.breakpoints.json", .{std.hash.Wyhash.hash(0, h.view.project.root)});
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "{\"version\":1,\"files\":[{\"path\":3" });
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    _ = try session.restore(&h2.view);
    try std.testing.expectEqual(0, h2.view.breakpoints.count());
}
