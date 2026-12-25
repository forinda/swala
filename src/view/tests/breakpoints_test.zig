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
    try std.testing.expectEqualStrings("Breakpoint set on line 3", h.view.notice.text());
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
    h.view.notice.revealed = false; // the card would cover the small window's gutter
    try h.frame();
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
    try std.testing.expectEqualStrings("Save the file first to set a breakpoint", h.view.notice.text());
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
    // A condition is code a debugger runs: an agent's only in a trusted folder.
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, a, agent, "edit_breakpoint", try J.v(a, edit)));
    try h.view.trust.set(std.testing.allocator, "/", true);
    const got = (try commands.run(&h.view, a, agent, "edit_breakpoint", try J.v(a, edit))).?;
    try std.testing.expect(std.mem.indexOf(u8, got, "\"condition\":\"x > 1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"enabled\":true") != null);
    const all = (try commands.run(&h.view, a, agent, "list_breakpoints", try J.v(a, "{}"))).?;
    try std.testing.expect(std.mem.indexOf(u8, all, "\"line\":2") != null);
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, agent, "toggle_breakpoint", try J.v(a, "{\"path\":\"rel.txt\",\"line\":1}")));
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, agent, "toggle_breakpoint", try J.v(a, "{\"line\":-1}")));
    // Past the end of the open file.
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, agent, "toggle_breakpoint", try J.v(a, "{\"line\":100000}")));
    _ = try commands.run(&h.view, a, agent, "remove_all_breakpoints", try J.v(a, "{}"));
    try std.testing.expectEqual(0, h.view.breakpoints.count());
}

test "breakpoints (#324): kept per folder: the next run on it has them; a broken file reads as none" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    const path = try opened(&h, &p, "a\nb\nc\n", &buf);
    defer h.deinit();
    defer p.deinit();
    _ = try @import("../breakpoints.zig").toggle(&h.view, path, 1);
    // Not at the first look after the change: a second after it (more
    // may come). Called here, not through frames: no clock in it.
    @import("../breakpoints.zig").persist(&h.view, false);
    var name: [64]u8 = undefined;
    const file = try std.fmt.bufPrint(&name, "sessions/{x:0>16}.breakpoints.json", .{std.hash.Wyhash.hash(0, h.view.project.root)});
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, file, .{}));
    try std.testing.expect(h.view.breakpoints_dirty_ms != null);
    // A quit or a folder switch writes at once.
    _ = session.syncNow(&h.view);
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
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "{\"version\":1,\"files\":[{\"path\":3" });
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    _ = try session.restore(&h2.view);
    try std.testing.expectEqual(0, h2.view.breakpoints.count());
}

test "breakpoints (#324): Enter on a conditional breakpoint's marker takes it out and says what it had; markers go in line order" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    const path = try opened(&h, &p, "one\nabcdefgh\nthree\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    _ = try h.view.breakpoints.edit(path, 2, .{ .condition = "x > 1" }, null);
    try h.view.editor.run(7, .{ .decorate = .{ .source = "test", .items = &.{.{ .from = 0, .to = 1, .tone = .@"error", .message = "bad" }} } });
    try h.frame();
    try h.frame();
    // The error on line 1 first, then the breakpoint on line 3.
    var seen: [2][]const u8 = undefined;
    var n: usize = 0;
    for (h.ui.semantics) |node| if (node.role == .button and (std.mem.startsWith(u8, node.label, "Error on line") or std.mem.indexOf(u8, node.label, "reakpoint on line") != null)) {
        if (n < 2) seen[n] = node.label;
        n += 1;
    };
    try std.testing.expectEqual(2, n);
    try std.testing.expect(std.mem.startsWith(u8, seen[0], "Error on line 1"));
    try std.testing.expectEqualStrings("Conditional breakpoint on line 3: x > 1", seen[1]);
    const marker = nodeOf(&h.ui, .button, "Conditional breakpoint on line 3: x > 1").?;
    h.ui.input.focused = marker.id;
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.breakpoints.count());
    try std.testing.expectEqualStrings("Breakpoint removed from line 3 (it had: x > 1)", h.view.notice.text());
}

test "breakpoints (#324): disabled, conditional and unbound breakpoints each have a shape of their own" {
    const bp_view = @import("../breakpoints.zig");
    const model = @import("../../breakpoints.zig");
    const plain: model.Breakpoint = .{ .id = 1, .line = 0 };
    var off = plain;
    off.enabled = false;
    var cond = plain;
    cond.condition = "x";
    var unbound_cond = cond;
    unbound_cond.state = .{ .unverified = "no" };
    const shapes = [_]zui.icons.Icon{ bp_view.icon(&plain), bp_view.icon(&off), bp_view.icon(&cond), bp_view.icon(&unbound_cond) };
    for (shapes, 0..) |x, i| for (shapes[0..i]) |y| try std.testing.expect(x.shapes.ptr != y.shapes.ptr);
}

test "breakpoints (#484 review): F9 and Enter above it in one frame: the file's first breakpoint moves down with its line" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    const path = try opened(&h, &p, "a\nb\nc\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try caretTo(&h, 2); // line 2
    h.key(.f9, .{});
    h.key(.home, .{ .ctrl = true });
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.breakpoints.of(path)[0].line);
}

test "breakpoints (#484 review): more than the file can read back isn't written over what's kept; said once" {
    const model = @import("../../breakpoints.zig");
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    const path = try opened(&h, &p, "a\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    _ = try h.view.breakpoints.toggle(path, 0, null);
    _ = session.syncNow(&h.view);
    var name: [64]u8 = undefined;
    const file = try std.fmt.bufPrint(&name, "sessions/{x:0>16}.breakpoints.json", .{std.hash.Wyhash.hash(0, h.view.project.root)});
    const kept = try p.tmp.dir.readFileAlloc(std.testing.io, file, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    // Long conditions on many lines of many files: past max_file.
    const long = try std.testing.allocator.alloc(u8, model.max_text);
    defer std.testing.allocator.free(long);
    @memset(long, '"');
    var pbuf: [32]u8 = undefined;
    for (0..3) |fi| for (0..model.max_per_file) |l| {
        _ = try h.view.breakpoints.edit(try std.fmt.bufPrint(&pbuf, "/big{d}", .{fi}), @intCast(l), .{ .condition = long, .log_message = long }, null);
    };
    _ = session.syncNow(&h.view);
    const now = try p.tmp.dir.readFileAlloc(std.testing.io, file, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(now);
    try std.testing.expectEqualStrings(kept, now);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "not kept") != null);
}

test "breakpoints (#484 review): out of memory anywhere in a first toggle, its answer is what the model holds" {
    const view_bp = @import("../breakpoints.zig");
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        var h: Harness = undefined;
        var p: ProjectFixture = undefined;
        var buf: [512]u8 = undefined;
        const path = try opened(&h, &p, "a\nb\nc\n", &buf);
        defer h.deinit();
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        // The model's own allocations fail from the i-th (it's empty, so
        // the backing allocator frees what this one made).
        var failing: std.testing.FailingAllocator = .init(h.view.breakpoints.gpa, .{ .fail_index = i });
        const was = h.view.breakpoints.gpa;
        h.view.breakpoints.gpa = failing.allocator();
        defer h.view.breakpoints.gpa = was;
        if (view_bp.toggle(&h.view, path, 1)) |on| {
            try std.testing.expect(on);
            try std.testing.expect(h.view.breakpoints.at(path, 1) != null);
        } else |_| try std.testing.expect(h.view.breakpoints.at(path, 1) == null);
        h.view.breakpoints.gpa = was;
        try h.frame();
        if (!failing.has_induced_failure) break;
    }
}

test "breakpoints (#487): a right click in the gutter opens Toggle Breakpoint and Edit Breakpoint… for that line" {
    var h: Harness = undefined;
    var p: ProjectFixture = undefined;
    var buf: [512]u8 = undefined;
    _ = try opened(&h, &p, "a\nb\nc\nd\n", &buf);
    defer h.deinit();
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.frame();
    const at = h.at(2, 0); // line 3
    h.rightClick(.{ .x = 6, .y = at.y });
    try h.frame();
    try h.frame();
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Edit Breakpoint…").?.state.disabled);
    h.clickNode(.menuitem, "Toggle Breakpoint");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Breakpoint on line 3") orelse return error.TestExpectedMarker;
}
