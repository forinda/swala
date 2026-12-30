// SPDX-License-Identifier: MIT

//! File › New and Open… (#119): an untitled file in a new tab (Ctrl+N);
//! the desktop's open dialog (Ctrl+O, the FileChooser portal, faked
//! here), each file chosen opened in a tab; without a portal, Open
//! disabled and the key saying why.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const FakePortal = harness.FakePortal;
const View = @import("../../view.zig").View;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;

fn shown(h: *Harness) []const u8 {
    return std.fs.path.basename(h.view.document.?.path);
}

/// a.txt shown in a tab, b.txt and c.txt on disk, not open.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    h.view.open_file = null;
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |name| try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = name });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(600, 300, 1);
    try h.frame();
}

/// The view, and the portal answering the first open dialog it asks for.
const OpenApp = struct {
    view: *View,
    portal: *FakePortal,
    response: u32,
    uris: []const []const u8,
    answered: bool = false,

    pub fn build(app: *OpenApp, f: *zui.Ui.Frame) !void {
        try app.view.build(f);
        if (app.answered or app.view.open_dialog == null) return;
        app.answered = true;
        try app.portal.answerOpen(app.response, app.uris);
    }
};

test "File › New: Ctrl+N opens an untitled file in a tab of its own, the others kept" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.n, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("hi") }); // right after: the new file's
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.document.?.isUntitled());
    // Modified: zui's dot in the tab, read as its description.
    try std.testing.expectEqualStrings("Modified", (nodeOf(&h.ui, .tab, "Untitled") orelse return error.TestExpectedTab).description);
    _ = nodeOf(&h.ui, .tab, "a.txt") orelse return error.TestExpectedTab;
    // From the menu too: another.
    h.clickNode(.menuitem, "File");
    try h.frame();
    h.clickNode(.menuitem, "New");
    try h.frame();
    try h.frame();
    var untitled: usize = 0;
    for (h.ui.semantics) |n| if (n.role == .tab and std.mem.endsWith(u8, n.label, "Untitled")) {
        untitled += 1;
    };
    try std.testing.expectEqual(2, untitled);
}

test "File › New (#615): from the Welcome tab with nothing open, the new file has a tab, selected, before anything is typed" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    // As swala starts with no file named: Welcome, no file open.
    try h.view.showWelcome();
    try h.w.resize(600, 300, 1);
    try h.frame();
    h.key(.n, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.document.?.isUntitled());
    try std.testing.expect(!h.view.welcome_shown);
    const tab = nodeOf(&h.ui, .tab, "Untitled") orelse return error.TestExpectedTab;
    try std.testing.expect(tab.state.selected);
    try std.testing.expect(!(nodeOf(&h.ui, .tab, "Welcome") orelse return error.TestExpectedTab).state.selected);
}

test "File › Open: Ctrl+O asks the open dialog; each file chosen opens in a tab, the last shown" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.key(.o, .{ .ctrl = true });
    try h.frame();
    const asked = h.view.open_dialog orelse return error.TestExpectedDialog;
    // Asked again while it's up: the same dialog, no second.
    h.key(.o, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(asked, h.view.open_dialog.?);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [2][std.fs.max_path_bytes + 16]u8 = undefined;
    const uris = [_][]const u8{
        try std.fmt.bufPrint(&uri_buf[0], "file://{s}/b.txt", .{dir}),
        try std.fmt.bufPrint(&uri_buf[1], "file://{s}/c.txt", .{dir}),
    };
    var app: OpenApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
    try std.testing.expect(app.answered);
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, h.view.open_dialog);
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |name| _ = nodeOf(&h.ui, .tab, name) orelse return error.TestExpectedTab;
}

test "File › Open: cancelled changes nothing; failed says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    for ([_]u32{ 1, 2 }) |response| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        var p: ProjectFixture = undefined;
        var path_buf: [192]u8 = undefined;
        try setUp(&h, &p, &path_buf);
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        var portal: FakePortal = try .init(&h.ui);
        defer portal.deinit();
        h.key(.o, .{ .ctrl = true });
        try h.frame();
        var app: OpenApp = .{ .view = &h.view, .portal = &portal, .response = response, .uris = &.{} };
        try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
        try h.frame();
        try h.frame();
        try std.testing.expectEqual(null, h.view.open_dialog);
        try std.testing.expectEqualStrings("a.txt", shown(&h));
        const said = nodeWith(&h.ui, .alert, "Nothing opened");
        if (response == 1) try std.testing.expectEqual(null, said) else _ = said orelse return error.TestExpectedNotice;
    }
}

test "File › Open without a file dialog: the menu item disabled, Ctrl+O saying why" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.menuitem, "File");
    try h.frame();
    const item = nodeWith(&h.ui, .menuitem, "Open") orelse return error.TestExpectedItem;
    try std.testing.expect(item.state.disabled);
    h.key(.escape, .{});
    try h.frame();
    h.key(.o, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, h.view.open_dialog);
    _ = nodeWith(&h.ui, .alert, "no file dialog") orelse return error.TestExpectedNotice;
}
