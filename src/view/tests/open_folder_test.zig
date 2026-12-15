// SPDX-License-Identifier: MIT

//! File › Open Folder… (#121): the desktop's folder dialog (Ctrl+K
//! Ctrl+O, the FileChooser portal in folder mode, faked here); the
//! folder chosen becomes the project, and what's rooted in it follows:
//! quick open, the explorer, project search. The old folder's tabs close
//! first (#136), unsaved changes asked about.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const FakePortal = harness.FakePortal;
const View = @import("../../view.zig").View;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;

/// a.txt shown in a tab; the folder `other/` holding x.txt and y/z.txt.
fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    h.view.open_file = null;
    try p.tmp.dir.createDirPath(std.testing.io, "other/y");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other/x.txt", .data = "x" });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other/y/z.txt", .data = "z" });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(700, 400, 1);
    try h.frame();
}

/// The view, and the portal answering the first dialog it asks for.
const OpenApp = struct {
    view: *View,
    portal: *FakePortal,
    response: u32,
    uris: []const []const u8,
    answered: bool = false,

    /// Builds the view, and answers the first dialog it asks for once.
    pub fn build(app: *OpenApp, f: *zui.Ui.Frame) !void {
        try app.view.build(f);
        if (app.answered or app.view.open_dialog == null) return;
        app.answered = true;
        try app.portal.answerOpen(app.response, app.uris);
    }
};

fn chord(h: *Harness) void {
    h.key(.k, .{ .ctrl = true });
    h.key(.o, .{ .ctrl = true });
}

test "Open Folder: Ctrl+K Ctrl+O asks for a folder; chosen, it is the project: quick open and the explorer list it, the old tabs close" {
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
    // The explorer shown before: it follows too.
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    chord(&h);
    try h.frame();
    try std.testing.expectEqual(.folder, h.view.open_kind);
    _ = h.view.open_dialog orelse return error.TestExpectedDialog;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "other", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const uris = [_][]const u8{try std.fmt.bufPrint(&uri_buf, "file://{s}", .{dir})};
    var app: OpenApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
    try std.testing.expect(app.answered);
    try std.testing.expect(portal.asked_folder);
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(dir, h.view.project.root);
    // The explorer: the new folder's tree.
    _ = nodeOf(&h.ui, .treeitem, "x.txt") orelse return error.TestExpectedRow;
    _ = nodeOf(&h.ui, .treeitem, "y") orelse return error.TestExpectedRow;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .treeitem, "a.txt"));
    // a.txt's tab is gone: an untitled file in its place.
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "a.txt"));
    try std.testing.expectEqual(1, h.view.files.?.list.items.len);
    try std.testing.expect(h.view.document.?.isUntitled());
    // Quick open lists the new folder's files.
    h.key(.p, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.project_files.len);
    try std.testing.expectEqualStrings("x.txt", h.view.project_files[0]);
    try std.testing.expectEqualStrings("y/z.txt", h.view.project_files[1]);
}

test "Open Folder: cancelled changes nothing; failed says so; File › Open Folder… asks too" {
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
        const root = h.view.project.root;
        h.clickNode(.menuitem, "File");
        try h.frame();
        h.clickNode(.menuitem, "Open Folder…");
        try h.frame();
        try h.frame();
        _ = h.view.open_dialog orelse return error.TestExpectedDialog;
        var app: OpenApp = .{ .view = &h.view, .portal = &portal, .response = response, .uris = &.{} };
        try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
        try h.frame();
        try h.frame();
        try std.testing.expectEqual(null, h.view.open_dialog);
        try std.testing.expectEqualStrings(root, h.view.project.root);
        const said = nodeWith(&h.ui, .alert, "No folder opened");
        if (response == 1) try std.testing.expectEqual(null, said) else _ = said orelse return error.TestExpectedNotice;
    }
}

test "Open Folder asked while the open dialog is up waits for it, then asks; quick open shown closes when the project changes" {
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
    try std.testing.expectEqual(.files, h.view.open_kind);
    const first = h.view.open_dialog orelse return error.TestExpectedDialog;
    try h.view.openFolder(); // as `swala --remote open_folder` would
    try h.frame();
    try std.testing.expectEqual(first, h.view.open_dialog.?);
    var app: OpenApp = .{ .view = &h.view, .portal = &portal, .response = 1, .uris = &.{} };
    try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
    try h.frame();
    try h.frame();
    // The open dialog answered (cancelled): the folder dialog's turn.
    const second = h.view.open_dialog orelse return error.TestExpectedFolderDialog;
    try std.testing.expect(second != first);
    try std.testing.expectEqual(.folder, h.view.open_kind);
    // Quick open shown, then the project changes under it: it closes
    // (its list is the old folder's).
    h.key(.p, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.palette_open);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "other", &abs_buf)];
    try h.view.setProject(null, dir);
    try h.frame();
    try std.testing.expect(!h.view.palette_open);
}

/// Chooses `other/` as the folder (Ctrl+K Ctrl+O, the portal's answer).
fn chooseOther(h: *Harness, p: *ProjectFixture, portal: *FakePortal, abs_buf: []u8, uri_buf: []u8) ![]const u8 {
    chord(h);
    try h.frame();
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "other", abs_buf)];
    const uris = [_][]const u8{try std.fmt.bufPrint(uri_buf, "file://{s}", .{dir})};
    var app: OpenApp = .{ .view = &h.view, .portal = portal, .response = 0, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
    try h.frame();
    try h.frame();
    return dir;
}

test "Open Folder with unsaved changes asks first: Cancel keeps the old folder and its tabs, Discard switches" {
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
    const root = h.view.project.root;
    h.w.inject(.{ .text = .init("changed ") });
    try h.frame();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    _ = try chooseOther(&h, &p, &portal, &abs_buf, &uri_buf);
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    try std.testing.expectEqualStrings(root, h.view.project.root); // not yet
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(root, h.view.project.root);
    _ = nodeOf(&h.ui, .tab, "● a.txt") orelse return error.TestExpectedTab;
    // Again, Discard: the new folder, the changes gone with the tab.
    const dir = try chooseOther(&h, &p, &portal, &abs_buf, &uri_buf);
    h.clickNode(.button, "Discard");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(dir, h.view.project.root);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "● a.txt"));
    try std.testing.expect(h.view.document.?.isUntitled());
    try std.testing.expect(!h.view.document.?.modified());
    // The window stays.
    try std.testing.expect(!h.view.closing);
}

test "Open Folder with unsaved changes, Save: saved, then the switch" {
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
    h.w.inject(.{ .text = .init("kept ") });
    try h.frame();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const dir = try chooseOther(&h, &p, &portal, &abs_buf, &uri_buf);
    h.clickNode(.button, "Save");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(dir, h.view.project.root);
    var buf: [64]u8 = undefined;
    const saved = try p.tmp.dir.readFile(std.testing.io, "a.txt", &buf);
    try std.testing.expect(std.mem.startsWith(u8, saved, "kept "));
    try std.testing.expect(!h.view.closing);
}
