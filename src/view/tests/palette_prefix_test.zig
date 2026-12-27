// SPDX-License-Identifier: MIT
//! The palette as one box (#347): each key opens it with its prefix
//! typed, and typing or deleting a prefix switches its list at once.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const testing = std.testing;

/// The project's a.txt and src/b.zig, a.txt shown.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    try p.withFiles(h);
    h.view.open_file = null;
    const a = try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root}));
    try h.view.showOpen(a);
    try h.w.resize(600, 400, 1);
    try h.frame();
}

fn typeIn(h: *Harness, t: []const u8) !void {
    h.w.inject(.{ .text = .init(t) });
    try h.frame();
    try h.frame();
}

test "#347: each key opens the box with its prefix typed" {
    var h: Harness = undefined;
    try h.init("one\ntwo\n");
    defer h.deinit();
    const keys = [_]struct { k: @import("zui").Key, mods: @import("zui").Mods, prefix: []const u8 }{
        .{ .k = .p, .mods = .{ .ctrl = true, .shift = true }, .prefix = ">" },
        .{ .k = .g, .mods = .{ .ctrl = true }, .prefix = ":" },
        .{ .k = .o, .mods = .{ .ctrl = true, .shift = true }, .prefix = "@" },
        .{ .k = .t, .mods = .{ .ctrl = true }, .prefix = "#" },
        .{ .k = .p, .mods = .{ .ctrl = true }, .prefix = "" },
    };
    for (keys) |k| {
        h.key(k.k, k.mods);
        try h.frame();
        try h.frame();
        try testing.expect(h.view.palette_open);
        try testing.expectEqualStrings(k.prefix, h.view.palette_query.items);
        h.key(.escape, .{});
        try h.frame();
        try h.frame();
        try testing.expect(!h.view.palette_open);
    }
}

test "#347: typing and deleting a prefix switches the list at once, said as a status" {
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
    _ = nodeOf(&h.ui, .label, "src/b.zig") orelse return error.TestExpectedFile;
    try typeIn(&h, ">");
    try testing.expectEqual(.commands, h.view.palette_mode);
    _ = nodeOf(&h.ui, .label, @import("../../commands.zig").palette[0].title) orelse return error.TestExpectedCommand;
    try testing.expectEqual(null, nodeOf(&h.ui, .label, "src/b.zig"));
    var named = false; // the field's name is the list's
    for (h.ui.semantics) |n| if (n.role == .text_input and std.mem.eql(u8, n.label, "Commands")) {
        named = true;
    };
    try testing.expect(named);
    h.key(.backspace, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(.files, h.view.palette_mode);
    _ = nodeOf(&h.ui, .label, "src/b.zig") orelse return error.TestExpectedFile;
    try typeIn(&h, "?");
    try testing.expectEqual(.help, h.view.palette_mode);
    _ = nodeOf(&h.ui, .label, "> Commands") orelse return error.TestExpectedHelp;
    _ = nodeOf(&h.ui, .label, "# Symbols in the workspace") orelse return error.TestExpectedHelp;
    try testing.expect(h.view.palette_open);
}

test "#347: Ctrl+Shift+P while the box lists files puts > in it; what's typed next goes after it" {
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
    try typeIn(&h, "b");
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try testing.expect(h.view.palette_open);
    try testing.expectEqualStrings(">", h.view.palette_query.items);
    try typeIn(&h, "sa");
    try testing.expectEqualStrings(">sa", h.view.palette_query.items);
}

test "#347: ? lists the prefixes; one chosen opens the box on it" {
    var h: Harness = undefined;
    try h.init("one\n");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.backspace, .{});
    try h.frame();
    try typeIn(&h, "?>");
    h.key(.enter, .{});
    try h.frame();
    try h.frame();
    try h.frame();
    try testing.expect(h.view.palette_open);
    try testing.expectEqualStrings(">", h.view.palette_query.items);
    try testing.expectEqual(.commands, h.view.palette_mode);
}

test "#347: @ and # with no language server: the box stays open, its row saying why" {
    var h: Harness = undefined;
    try h.init("one\n");
    defer h.deinit();
    h.key(.o, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try testing.expect(h.view.palette_open);
    _ = nodeOf(&h.ui, .label, "No language server is set for this file.") orelse return error.TestExpectedWhy;
    h.key(.backspace, .{});
    try h.frame();
    try typeIn(&h, "#x");
    try testing.expect(h.view.palette_open);
    _ = nodeOf(&h.ui, .label, "No language server is set for this file.") orelse return error.TestExpectedWhy;
}

test "#347: :12, :12:5, :99999 and :x on a 20-line file" {
    var text: [20 * 6]u8 = undefined;
    for (0..20) |i| @memcpy(text[i * 6 ..][0..6], "line.\n");
    var h: Harness = undefined;
    try h.init(&text);
    defer h.deinit();
    const cases = [_]struct { q: []const u8, at: usize }{
        .{ .q = "12", .at = 11 * 6 },
        .{ .q = "12:5", .at = 11 * 6 + 4 },
        .{ .q = "12:99", .at = 11 * 6 + 5 },
        .{ .q = "99999", .at = 20 * 6 }, // the empty last line
    };
    for (cases) |c| {
        h.key(.g, .{ .ctrl = true });
        try h.frame();
        try typeIn(&h, c.q);
        h.key(.enter, .{});
        try h.frame();
        try testing.expectEqual(c.at, h.caret());
    }
    h.key(.g, .{ .ctrl = true });
    try h.frame();
    try typeIn(&h, "x");
    _ = nodeOf(&h.ui, .label, "Not a line number") orelse return error.TestExpectedWhy;
    h.key(.enter, .{});
    try h.frame();
    try testing.expectEqual(20 * 6, h.caret());
}

test "#347: :150 on a 200-line file shows line 150 while typing, the caret where it was; Escape scrolls back" {
    var text: [200 * 6]u8 = undefined;
    for (0..200) |i| @memcpy(text[i * 6 ..][0..6], "line.\n");
    var h: Harness = undefined;
    try h.init(&text);
    defer h.deinit();
    try h.w.resize(600, 400, 1);
    try h.frame();
    try testing.expectEqual(0, h.view.top_line);
    h.key(.g, .{ .ctrl = true });
    try h.frame();
    try typeIn(&h, "150");
    try h.frame();
    try testing.expectEqual(0, h.caret());
    try testing.expect(h.view.top_line > 120 and h.view.top_line <= 149);
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try h.frame();
    try testing.expect(!h.view.palette_open);
    try testing.expectEqual(0, h.view.top_line);
}

test "#347 review: Ctrl+Shift+P and text in one frame while the box lists files: the text after >" {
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
    try typeIn(&h, "b");
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("sa") });
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings(">sa", h.view.palette_query.items);
    try testing.expect(!h.view.document.?.modified());
}

test "#347 review: what's typed right after a ? row is chosen goes to the box, not the text" {
    var h: Harness = undefined;
    try h.init("one\n");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.key(.backspace, .{});
    try h.frame();
    try typeIn(&h, "?>");
    h.key(.enter, .{});
    try h.frame();
    h.w.inject(.{ .text = .init("sel") });
    try h.frame();
    try h.frame();
    try testing.expect(h.view.palette_open);
    try testing.expectEqualStrings(">sel", h.view.palette_query.items);
    const t = try h.contents();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("one\n", t);
}

test "#347 review: a row saying why, chosen, says it in a notice" {
    var h: Harness = undefined;
    try h.init("one\n");
    defer h.deinit();
    h.key(.o, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "No language server") != null);
}

test "#347 review: the files list's name says the prefixes (the placeholder isn't read)" {
    var h: Harness = undefined;
    try h.init("one\n");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var found = false;
    for (h.ui.semantics) |n| if (std.mem.indexOf(u8, n.label, "> for commands") != null) {
        found = true;
    };
    try testing.expect(found);
}

test "#347 (#556 review): Go to Line's line shown in its own group only: another group made active while it's typed keeps its scroll" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    var text: [200 * 6]u8 = undefined;
    for (0..200) |i| @memcpy(text[i * 6 ..][0..6], "line.\n");
    try p.tmp.dir.writeFile(testing.io, .{ .sub_path = "long.txt", .data = &text });
    var buf: [256]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/long.txt", .{h.view.project.root})));
    try h.w.resize(900, 400, 1);
    try h.frame();
    const groups = @import("../groups.zig");
    try testing.expect(try groups.split(&h.view));
    h.view.group_focus = true; // as Split Right does: the keys to the new group
    try h.frame();
    h.key(.g, .{ .ctrl = true });
    try h.frame();
    try typeIn(&h, "150");
    try testing.expect(h.view.top_line > 120);
    groups.activate(&h.view, 0);
    try h.frame();
    try h.frame();
    try testing.expectEqual(0, h.view.top_line);
}
