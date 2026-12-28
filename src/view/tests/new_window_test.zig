// SPDX-License-Identifier: MIT

//! New Window and Open Folder in New Window (#552): swala started again
//! through `View.window_launcher`, faked here to record what it's given;
//! this window's folder and tabs stay as they are.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const FakePortal = harness.FakePortal;
const View = @import("../../view.zig").View;
const nw = @import("../../new_window.zig");
const commands = @import("../../commands.zig");
const nodeOf = harness.nodeOf;

/// Records each start's arguments; `fail` refuses them.
const Fake = struct {
    arena: std.heap.ArenaAllocator,
    starts: std.ArrayList([]const []const u8) = .empty,
    token: bool = false,
    fail: bool = false,

    fn launcher(f: *Fake) nw.Launcher {
        return .{ .ctx = f, .call = call };
    }

    fn call(ctx: *anyopaque, args: []const []const u8, env: *const std.process.Environ.Map) nw.Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.fail) return error.SpawnFailed;
        const a = f.arena.allocator();
        const copy = try a.alloc([]const u8, args.len);
        for (copy, args) |*c, x| c.* = try a.dupe(u8, x);
        try f.starts.append(a, copy);
        if (env.contains("XDG_ACTIVATION_TOKEN")) f.token = true;
    }
};

fn setUp(h: *Harness, p: *ProjectFixture, fake: *Fake) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try p.tmp.dir.createDirPath(std.testing.io, "-dash");
    try p.tmp.dir.createDirPath(std.testing.io, "a b");
    fake.* = .{ .arena = .init(std.testing.allocator) };
    h.view.window_launcher = fake.launcher();
    try h.w.resize(700, 400, 1);
    try h.frame();
}

test "new window (#552): Ctrl+Shift+N starts swala again with nothing named; this window stays as it was" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    const root = try std.testing.allocator.dupe(u8, h.view.project.root);
    defer std.testing.allocator.free(root);
    h.key(.n, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    const got = fake.starts.items[0];
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings("--new-window", got[1]);
    // zui's launch token in its environment (z-ui#1040): its window
    // comes to the front.
    try std.testing.expect(fake.token);
    try std.testing.expectEqualStrings(root, h.view.project.root);
}

test "new window (zui#1040): no launch token made, it starts without one" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    h.w.launch_refuse = true;
    h.key(.n, .{ .ctrl = true, .shift = true });
    for (0..4) |_| try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    try std.testing.expect(!fake.token);
}

test "new window (zui#1040): a start that fails while waiting for its token is said" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    fake.fail = true;
    h.key(.n, .{ .ctrl = true, .shift = true });
    for (0..4) |_| try h.frame();
    try std.testing.expectEqual(0, fake.starts.items.len);
    var said = false;
    for (h.ui.semantics) |n| if (std.mem.indexOf(u8, n.label, "Couldn't open a new window") != null) {
        said = true;
    };
    try std.testing.expect(said);
}

test "open folder in new window (#552): a path after --, a name with a dash too; a file, a missing folder and this window's own refused" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dash = real_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "-dash", &real_buf)];
    var args: std.json.ObjectMap = .empty;
    try args.put(a, "path", .{ .string = "-dash" });
    try std.testing.expectEqual(null, try commands.run(&h.view, a, @import("../../Buffer.zig").local, "open_folder_in_new_window", .{ .object = args }));
    // Started once its launch token comes (zui#1040), frames later.
    for (0..3) |_| try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    try std.testing.expectEqualStrings("--", fake.starts.items[0][2]);
    try std.testing.expectEqualStrings(dash, fake.starts.items[0][3]);
    // This window's own folder by "." (relative to it, #588 review):
    // refused for being open here, not for not being there.
    for ([_][2][]const u8{ .{ "a.txt", "isn't a folder" }, .{ "none", "isn't a folder" }, .{ ".", "open in this window" } }) |c| {
        args.putAssumeCapacity("path", .{ .string = c[0] });
        const why = (try commands.run(&h.view, a, @import("../../Buffer.zig").local, "open_folder_in_new_window", .{ .object = args })) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, why, "refused") != null);
        try std.testing.expect(std.mem.indexOf(u8, why, c[1]) != null);
    }
    for (0..3) |_| try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
}

test "new window (#552): an agent's or a remote client's refused, nothing started" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "new_window", "open_folder_in_new_window" }) |name| {
        try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, name, null));
        // A remote client, whatever author it names.
        try std.testing.expect(commands.remoteRefusal(&h.view, commands.find(name).?, .user) != null);
    }
    try std.testing.expectEqual(0, fake.starts.items.len);
}

test "new window (#552): File's items off without a launcher, on with one" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    for ([_]bool{ true, false }) |on| {
        if (!on) h.view.window_launcher = null;
        h.key(.f, .{ .alt = true });
        try h.frame();
        try h.frame();
        try std.testing.expectEqual(!on, nodeOf(&h.ui, .menuitem, "New Window").?.state.disabled);
        // (Off with windows too here: the harness has no folder dialog.)
        if (!on) try std.testing.expect(nodeOf(&h.ui, .menuitem, "Open Folder in New Window…").?.state.disabled);
        h.key(.escape, .{});
        try h.frame();
    }
    // Run anyway (a key): said as a warning, nothing started.
    h.key(.n, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    _ = firstOf(&h.ui, .alert) orelse return error.TestExpectedWarning;
    try std.testing.expectEqual(0, fake.starts.items.len);
}

/// The view, and the portal answering the first dialog it asks for.
const OpenApp = struct {
    view: *View,
    portal: *FakePortal,
    uris: []const []const u8,
    answered: bool = false,

    pub fn build(app: *OpenApp, f: *zui.Ui.Frame) !void {
        try app.view.build(f);
        if (app.answered or app.view.open_dialog == null) return;
        app.answered = true;
        try app.portal.answerOpen(0, app.uris);
    }
};

test "open folder in new window (#552): with no path, the folder dialog; the folder chosen starts a window, this one keeps its folder" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    const root = try std.testing.allocator.dupe(u8, h.view.project.root);
    defer std.testing.allocator.free(root);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "open_folder_in_new_window", null);
    try h.frame();
    try std.testing.expectEqual(.folder_window, h.view.open_kind);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "a b", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const uris = [_][]const u8{try std.fmt.bufPrint(&uri_buf, "file://{s}", .{try percent(arena.allocator(), dir)})};
    var app: OpenApp = .{ .view = &h.view, .portal = &portal, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
    try std.testing.expect(portal.asked_folder);
    try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    try std.testing.expectEqualStrings(dir, fake.starts.items[0][3]);
    try std.testing.expectEqualStrings(root, h.view.project.root);
    _ = nodeOf;
}

/// `path` with its spaces percent-encoded, as a `file://` URI has them.
fn percent(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, path, " ", "%20");
}

test "new window (#552): the explorer's Open in New Window on a folder; off on a file" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    rightClick(&h, "a.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Open in New Window").?.state.disabled);
    h.key(.escape, .{});
    try h.frame();
    // Below the rows: the root, this window's own folder.
    const tree = firstOf(&h.ui, .tree).?.bounds;
    h.rightClick(.{ .x = tree.x + tree.w / 2, .y = tree.y + tree.h - 4 });
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Open in New Window").?.state.disabled);
    h.key(.escape, .{});
    try h.frame();
    // A row gone before its item runs is refused, no dialog.
    h.view.file_menu.target = try h.view.editor.gpa.dupe(u8, "gone");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "open_folder_in_new_window", null)) != null);
    try std.testing.expectEqual(null, h.view.open_wanted);
    try std.testing.expectEqual(null, h.view.file_menu.target);
    rightClick(&h, "-dash");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Open in New Window");
    for (0..3) |_| try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(real_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "-dash", &real_buf)], fake.starts.items[0][3]);
    try std.testing.expectEqual(null, h.view.file_menu.target);
}

fn rightClick(h: *Harness, label: []const u8) void {
    const b = nodeOf(&h.ui, .treeitem, label).?.bounds;
    h.rightClick(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 });
}

test "new window (#552): the Welcome tab's button beside a recent folder; none without a launcher" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other = real_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "a b", &real_buf)];
    h.view.noteRecent(.folder, other);
    try h.view.showWelcome();
    try h.frame();
    const said = try std.fmt.allocPrint(std.testing.allocator, "Open a b ({s}) in New Window", .{std.fs.path.dirname(other).?});
    defer std.testing.allocator.free(said);
    h.clickNode(.button, said);
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    try std.testing.expectEqualStrings(other, fake.starts.items[0][3]);
    h.view.window_launcher = null;
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, said));
}

fn firstOf(ui: *const zui.Ui, role: zui.semantics.Role) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role) return n;
    return null;
}

test "new window (#588 review): the Welcome tab's button works in a group not active" {
    if (!nw.supported) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var fake: Fake = undefined;
    try setUp(&h, &p, &fake);
    defer p.deinit();
    defer fake.arena.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(1400, 500, 1);
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other = real_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "a b", &real_buf)];
    h.view.noteRecent(.folder, other);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.txt", .data = "x" });
    const x = try std.fs.path.join(std.testing.allocator, &.{ h.view.project.root, "x.txt" });
    defer std.testing.allocator.free(x);
    try std.testing.expect(try h.view.openFile(x));
    try h.frame();
    // Welcome in the second group, the first active.
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.group == 1);
    try h.view.showWelcome();
    try h.frame();
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.group);
    const said = try std.fmt.allocPrint(std.testing.allocator, "Open a b ({s}) in New Window", .{std.fs.path.dirname(other).?});
    defer std.testing.allocator.free(said);
    h.clickNode(.button, said);
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, fake.starts.items.len);
    try std.testing.expectEqualStrings(other, fake.starts.items[0][3]);
}
