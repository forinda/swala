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
const hot_exit = @import("../../hot_exit.zig");
const session = @import("../../session.zig");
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
    try std.testing.expectEqualStrings("Modified", (nodeOf(&h.ui, .tab, "a.txt") orelse return error.TestExpectedTab).description);
    // Again, Discard: the new folder, the changes gone with the tab.
    const dir = try chooseOther(&h, &p, &portal, &abs_buf, &uri_buf);
    h.clickNode(.button, "Discard");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(dir, h.view.project.root);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "a.txt"));
    try std.testing.expect(h.view.document.?.isUntitled());
    try std.testing.expect(!h.view.document.?.modified());
    // The window stays.
    try std.testing.expect(!h.view.closing);
}

test "Open Folder, Discard (#330): the departing folder's backups go, its session names none" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    const root = try std.testing.allocator.dupe(u8, h.view.project.root);
    defer std.testing.allocator.free(root);
    // An untitled file's text: backed up (a.txt's path here is relative).
    try h.view.newFile();
    try h.frame();
    h.w.inject(.{ .text = .init("changed ") });
    try h.frame();
    h.w.advance(hot_exit.delay_ms * 2);
    for (0..500) |_| {
        try h.frame();
        if (h.view.backups.job == null and h.view.backups.rounds > 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    var dbuf: [32]u8 = undefined;
    const dir = hot_exit.dirOf(&dbuf, root);
    try p.tmp.dir.access(std.testing.io, dir, .{});
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    _ = try chooseOther(&h, &p, &portal, &abs_buf, &uri_buf);
    h.clickNode(.button, "Discard");
    try h.frame();
    try h.frame();
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(std.testing.io, dir, .{}));
    var nbuf: [64]u8 = undefined;
    var sbuf: [4096]u8 = undefined;
    const s = try p.tmp.dir.readFile(std.testing.io, session.nameOf(&nbuf, root), &sbuf);
    try std.testing.expect(std.mem.indexOf(u8, s, "backup ") == null);
}

test "Open Folder, Discard (#330 review): when the session can't be written, the folder stays and says why" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
    // Where sessions go, a file: none can be written.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sessions", .data = "" });
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    const root = h.view.project.root;
    try h.view.newFile();
    try h.frame();
    h.w.inject(.{ .text = .init("changed ") });
    try h.frame();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    _ = try chooseOther(&h, &p, &portal, &abs_buf, &uri_buf);
    h.clickNode(.button, "Discard");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(root, h.view.project.root);
    try std.testing.expect(h.view.document.?.modified());
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "session") != null);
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

/// The view, and the portal answering each save dialog with the next of
/// `uris`; an Open Folder dialog with `folder`.
const SaveEach = struct {
    view: *View,
    portal: *FakePortal,
    folder: []const []const u8,
    uris: []const []const u8,
    saved: usize = 0,
    opened: bool = false,

    fn build(app: *SaveEach, f: *zui.Ui.Frame) !void {
        try app.view.build(f);
        if (!app.opened and app.view.open_dialog != null) {
            app.opened = true;
            try app.portal.answerOpen(0, app.folder);
        } else if (app.view.save_as != null and app.saved < app.uris.len) {
            try app.portal.answerSave(0, app.uris[app.saved]);
            app.saved += 1;
        }
    }
};

fn untitledWith(h: *Harness, text: []const u8) !void {
    try h.view.newFile();
    try h.frame();
    h.w.inject(.{ .text = .init(text) });
    try h.frame();
}

test "Open Folder (#182): Save with two untitled tabs asks where for each, then switches" {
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
    try untitledWith(&h, "one");
    try untitledWith(&h, "two");
    // A named tab shown when Save is pressed.
    try h.view.showOpen(h.view.files.?.list.items[0]);
    try h.frame();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "other", &abs_buf)];
    var uri_buf: [3][std.fs.max_path_bytes + 16]u8 = undefined;
    const folder = [_][]const u8{try std.fmt.bufPrint(&uri_buf[0], "file://{s}", .{dir})};
    var here_buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = here_buf[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &here_buf)];
    const uris = [_][]const u8{
        try std.fmt.bufPrint(&uri_buf[1], "file://{s}/one.txt", .{here}),
        try std.fmt.bufPrint(&uri_buf[2], "file://{s}/two.txt", .{here}),
    };
    chord(&h);
    try h.frame();
    var app: SaveEach = .{ .view = &h.view, .portal = &portal, .folder = &folder, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, SaveEach.build);
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    var n: usize = 0;
    while (app.saved < 2 or !std.mem.eql(u8, h.view.project.root, dir)) : (n += 1) {
        if (n > 20) return error.TestNotSwitched;
        try h.ui.run(std.testing.io, &h.w, &app, SaveEach.build);
        try h.frame();
    }
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("one", try p.tmp.dir.readFile(std.testing.io, "one.txt", &buf));
    try std.testing.expectEqualStrings("two", try p.tmp.dir.readFile(std.testing.io, "two.txt", &buf));
}

test "Open Folder (#182): a file chosen as the folder changes nothing, and says so" {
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
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "other/x.txt", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const uris = [_][]const u8{try std.fmt.bufPrint(&uri_buf, "file://{s}", .{file})};
    chord(&h);
    try h.frame();
    var app: OpenApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, OpenApp.build);
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings(root, h.view.project.root);
    _ = nodeOf(&h.ui, .tab, "a.txt") orelse return error.TestExpectedTab;
    try std.testing.expect(h.view.notice.revealed);
}

test "Open Folder (#182): a file saved from Untitled on the way out is in the old folder's session" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try p.tmp.dir.createDirPath(std.testing.io, "state");
    var state = try p.tmp.dir.openDir(std.testing.io, "state", .{});
    defer state.close(std.testing.io);
    h.view.recent_store = .{ .io = std.testing.io, .dir = state };
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    const root = try std.testing.allocator.dupe(u8, h.view.project.root);
    defer std.testing.allocator.free(root);
    try untitledWith(&h, "new");
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, "other", &abs_buf)];
    var uri_buf: [2][std.fs.max_path_bytes + 16]u8 = undefined;
    const folder = [_][]const u8{try std.fmt.bufPrint(&uri_buf[0], "file://{s}", .{dir})};
    var here_buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = here_buf[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &here_buf)];
    const uris = [_][]const u8{try std.fmt.bufPrint(&uri_buf[1], "file://{s}/new.txt", .{here})};
    chord(&h);
    try h.frame();
    var app: SaveEach = .{ .view = &h.view, .portal = &portal, .folder = &folder, .uris = &uris };
    try h.ui.run(std.testing.io, &h.w, &app, SaveEach.build);
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try h.ui.run(std.testing.io, &h.w, &app, SaveEach.build);
    try h.frame();
    try std.testing.expectEqualStrings(dir, h.view.project.root);
    var name_buf: [64]u8 = undefined;
    var buf: [4096]u8 = undefined;
    const text = try state.readFile(std.testing.io, @import("../../session.zig").nameOf(&name_buf, root), &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "new.txt") != null);
}

test "Closing an untitled tab (#182), Save: that tab is saved, not another untitled one" {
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
    try untitledWith(&h, "one");
    try untitledWith(&h, "two");
    const fs = h.view.files.?;
    const second = fs.list.items[fs.list.items.len - 1];
    try std.testing.expect(!try h.view.closeTab(second));
    try h.frame();
    var here_buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = here_buf[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &here_buf)];
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const uris = [_][]const u8{try std.fmt.bufPrint(&uri_buf, "file://{s}/saved.txt", .{here})};
    var app: SaveEach = .{ .view = &h.view, .portal = &portal, .folder = &.{}, .uris = &uris, .opened = true };
    h.clickNode(.button, "Save");
    try h.frame();
    for (0..4) |_| {
        try h.ui.run(std.testing.io, &h.w, &app, SaveEach.build);
        try h.frame();
    }
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("two", try p.tmp.dir.readFile(std.testing.io, "saved.txt", &buf));
    for (fs.list.items) |o| if (o.doc.isUntitled()) return;
    return error.TestFirstUntitledGone;
}
