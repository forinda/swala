// SPDX-License-Identifier: MIT

//! Notices and saving (#57), and closing with unsaved changes (#60). (#124: out of view.zig)

const std = @import("std");
const zui = @import("zui");
const Document = @import("../../Document.zig");
const Editor = @import("../../Editor.zig");
const harness = @import("../test_harness.zig");
const Buffer = Editor.Buffer;
const FakePortal = harness.FakePortal;
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const SaveApp = harness.SaveApp;
const nodeOf = harness.nodeOf;
const nodeWith = harness.nodeWith;

test "#57: a notice shows over the text as a status, until it's closed" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    try h.frame();
    const line0 = h.view.geometry.line0_y;
    h.view.say(.info, "Opened {s} only: {s} not opened.", .{ "a.txt", "b.txt" });
    try h.frame();
    _ = nodeOf(&h.ui, .status, "Opened a.txt only: b.txt not opened.") orelse return error.TestExpectedNotice;
    // In the corner (#274): the text stays where it was.
    try std.testing.expectEqual(line0, h.view.geometry.line0_y);
    // Typing still goes to the text.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("xabc", t);
    h.clickNode(.button, "Close");
    try h.frame();
    try std.testing.expectEqual(null, nodeWith(&h.ui, .status, "Opened"));
    // The keys stay the text's.
    h.w.inject(.{ .text = .init("y") });
    try h.frame();
    const t2 = try h.contents();
    defer std.testing.allocator.free(t2);
    try std.testing.expectEqualStrings("xyabc", t2);
}

test "#57: Escape in the text closes a notice (no Tab reaches it: Tab indents); the next is the text's" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    try h.view.runLocal(.{ .add_cursor_at = .{ .at = 3 } });
    h.view.say(.warning, "Untitled isn't saved.", .{});
    try h.frame();
    _ = nodeOf(&h.ui, .alert, "Untitled isn't saved.") orelse return error.TestExpectedNotice;
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .alert, "Untitled isn't saved."));
    try std.testing.expectEqual(2, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(1, (try h.view.editor.selectionsOf(Buffer.local)).list.items.len);
}

test "#57: Ctrl+S on an untitled document asks where (the save dialog) and saves there" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    try h.frame();
    try std.testing.expectEqualStrings("● Untitled — swala", h.w.title());

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/notes.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    h.key(.s, .{ .ctrl = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame(); // the window as it is now
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("notes", try tmp.dir.readFile(std.testing.io, "notes.txt", &buf));
    try std.testing.expectEqualStrings("notes.txt — swala", h.w.title());
    try std.testing.expectEqual(null, h.view.save_as);
}

test "#57: a save dialog cancelled leaves the text untitled; one that failed says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    try h.frame();

    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 1, .uri = "" };
    h.key(.s, .{ .ctrl = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame(); // the window as it is now
    try std.testing.expectEqualStrings("● Untitled — swala", h.w.title());
    try std.testing.expectEqual(null, nodeWith(&h.ui, .alert, "Untitled"));
    try std.testing.expectEqual(null, h.view.save_as);

    // Asked again; the dialog fails: said in the window.
    app = .{ .view = &h.view, .portal = &portal, .response = 2, .uri = "" };
    h.key(.s, .{ .ctrl = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame(); // the window as it is now
    try std.testing.expectEqualStrings("● Untitled — swala", h.w.title());
    _ = nodeWith(&h.ui, .alert, "Untitled isn't saved") orelse return error.TestExpectedNotice;
}

test "#57: Ctrl+S on an untitled document with no file dialog says so in the window; the text stays" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    h.w.inject(.{ .text = .init("notes") });
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("● Untitled — swala", h.w.title());
    const n = nodeWith(&h.ui, .alert, "Untitled isn't saved") orelse return error.TestExpectedNotice;
    try std.testing.expect(std.mem.indexOf(u8, n.label, "file dialog") != null);
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("notes", t);
}

test "#57 review: an untitled document with changes isn't left for another file" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, p.tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "notes" } });
    try std.testing.expect(!try h.view.openMatch(.{ .path = "a.txt", .start = 0, .end = 1 }));
    try std.testing.expectEqual(0, p.opened.items.len);
    try std.testing.expectEqual(.warning, h.view.notice.severity);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "Untitled") != null);
    // Unchanged, nothing is lost: it opens.
    try h.view.runLocal(.{ .undo = .{} });
    try std.testing.expect(try h.view.openMatch(.{ .path = "a.txt", .start = 0, .end = 1 }));
}

test "#57 review: Save As onto a file already open is refused; a save that works closes a save notice" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const open_path = try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root});
    _ = try p.files.?.open(open_path);
    const u = try p.files.?.untitled();
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&u.doc.editor, &u.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "notes" } });
    h.view.saveTo(&u.doc, open_path);
    try std.testing.expect(u.doc.isUntitled());
    try std.testing.expectEqual(.@"error", h.view.notice.severity);
    try std.testing.expect(h.view.notice.revealed);
    const kept = try p.read("a.txt");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("one\ntwo cat\n", kept);

    var new_buf: [192]u8 = undefined;
    h.view.saveTo(&u.doc, try std.fmt.bufPrint(&new_buf, "{s}/new.txt", .{h.view.project.root}));
    try std.testing.expect(!u.doc.isUntitled());
    try std.testing.expect(!h.view.notice.revealed);
}

test "#57 review: a path that isn't UTF-8 doesn't cut the message short" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    try doc.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    h.view.saveTo(&doc, "missing-folder/caf\xe9.txt");
    try std.testing.expect(doc.isUntitled());
    const t = h.view.notice.text();
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
    try std.testing.expect(std.mem.indexOf(u8, t, "caf\u{FFFD}.txt") != null);
    try std.testing.expect(std.mem.endsWith(u8, t, "to try again."));
}

test "#57 review: a notice said before the first frame comes in a later one, so it's announced" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.view.frames_built = 0; // as a view not built yet
    h.view.say(.info, "Opened a.txt only.", .{});
    var f = try h.built();
    _ = &f;
    try std.testing.expectEqual(null, nodeOf(&h.ui, .status, "Opened a.txt only."));
    try std.testing.expect(f.redraw_in != null);
    try h.frame();
    _ = nodeOf(&h.ui, .status, "Opened a.txt only.") orelse return error.TestExpectedNotice;
}

test "#60: closing with nothing changed closes at once" {
    var h: Harness = undefined;
    try h.init("abc");
    defer h.deinit();
    h.askClose();
    try h.frame();
    try std.testing.expect(h.view.closing);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
}

test "#60: Save Changes?: Discard filled in the theme's error color, the message clear of the buttons" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    h.w.close();
    h.w = try .open(std.testing.allocator, 800, 500, 1);
    h.askClose();
    try h.frame();
    const msg = nodeOf(&h.ui, .label, "a.txt has unsaved changes. Closing without saving loses them.") orelse return error.TestExpectedDialog;
    const discard = nodeOf(&h.ui, .button, "Discard").?;
    try std.testing.expect(msg.bounds.y + msg.bounds.h + 8 <= discard.bounds.y);
    // Filled with the error color: some pixel of it is that red.
    const red = zui.Bitmap.pack(h.ui.theme.colors.invalid);
    const bm = h.w.bitmap();
    var found = false;
    const x0: usize = @intFromFloat(discard.bounds.x);
    const y0: usize = @intFromFloat(discard.bounds.y);
    for (y0..y0 + @as(usize, @intFromFloat(discard.bounds.h))) |y| for (x0..x0 + @as(usize, @intFromFloat(discard.bounds.w))) |x| {
        if (bm.pixels[y * bm.stride + x] == red) found = true;
    };
    try std.testing.expect(found);
}

test "#60: closing with changes asks first; Cancel keeps the window and the text" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    h.askClose();
    try h.frame();
    try std.testing.expect(!h.view.closing);
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
    try std.testing.expect(a.doc.modified());
    // Asked again, the dialog comes again; Escape is Cancel.
    h.askClose();
    try h.frame();
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
}

test "#60: the dialog names the changed files, shown or not; Discard closes without saving" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    const b = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/src/b.zig", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try b.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "y" } }); // a replace from the project panel
    h.askClose();
    try h.frame();
    const d = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    _ = d;
    _ = nodeOf(&h.ui, .label, "a.txt and b.zig have unsaved changes. Closing without saving loses them.") orelse return error.TestExpectedNames;
    h.clickNode(.button, "Discard");
    try h.frame();
    try std.testing.expect(h.view.closing);
    const kept = try p.read("a.txt");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("one\ntwo cat\n", kept);
}

test "#60: Save saves every changed document, then closes" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    const b = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/src/b.zig", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try b.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "y" } });
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try std.testing.expect(h.view.closing);
    const sa = try p.read("a.txt");
    defer std.testing.allocator.free(sa);
    try std.testing.expectEqualStrings("xone\ntwo cat\n", sa);
    const sb = try p.read("src/b.zig");
    defer std.testing.allocator.free(sb);
    try std.testing.expectEqualStrings("yconst cat = 1;\n", sb);
}

test "#60: Save with an untitled document asks where, saves, then closes; a cancelled dialog keeps the window" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    h.askClose();
    try h.frame();
    _ = nodeOf(&h.ui, .label, "Untitled has unsaved changes. Closing without saving loses them.") orelse return error.TestExpectedNames;

    // The dialog cancelled: the window stays, the text untitled.
    var cancel: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 1, .uri = "" };
    h.clickNode(.button, "Save");
    try h.ui.run(std.testing.io, &h.w, &cancel, SaveApp.build);
    try std.testing.expect(cancel.answered);
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expect(doc.isUntitled());

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/notes.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("notes", try tmp.dir.readFile(std.testing.io, "notes.txt", &buf));
    try std.testing.expect(h.view.closing);
}

test "#60: a save that fails keeps the window, saying why" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    // Another program wrote the file since it was opened.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "theirs, and longer\n" });
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(.@"error", h.view.notice.severity);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "a.txt isn't saved") != null);
    try std.testing.expect(a.doc.modified());
}

test "#60: in the smallest window the dialog's buttons stay inside it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try h.w.resize(240, 120, 1);
    h.askClose();
    try h.frame();
    var buttons: usize = 0;
    for (h.ui.semantics) |n| if (n.role == .button) {
        // The dialog's; the window's own buttons (#533) still inside it.
        buttons += @intFromBool(std.mem.eql(u8, n.label, "Save") or std.mem.eql(u8, n.label, "Discard") or std.mem.eql(u8, n.label, "Cancel"));
        try std.testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= 240);
        try std.testing.expect(n.bounds.y >= 0 and n.bounds.y + n.bounds.h <= 120);
    };
    try std.testing.expectEqual(3, buttons);
}

test "#60 review: Escape closes the dialog only, not the find bar behind it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.askClose();
    try h.frame();
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .dialog, "Save Changes?"));
    try std.testing.expect(h.view.find_bar.find.revealed);
    // Cancel gives the keys back to the find field.
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Cancel");
    try h.frame();
    h.w.inject(.{ .text = .init("q") });
    try h.frame();
    try std.testing.expectEqualStrings("q", h.view.find_bar.find.query.items);
}

test "#60 review: a close cancelled while Save waits for the save dialog doesn't close once it's saved" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.untitled(std.testing.allocator, std.testing.io, tmp.dir);
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();
    h.w.inject(.{ .text = .init("notes") });
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save"); // the save dialog asked, not answered yet
    try h.frame();
    try std.testing.expect(h.view.save_as != null);
    h.askClose(); // asked again, and this time kept
    try h.frame();
    h.clickNode(.button, "Cancel");
    try h.frame();

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/notes.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame();
    try std.testing.expect(!doc.isUntitled()); // saved
    try std.testing.expect(!h.view.closing); // but the window stays
}

test "#60 review: a save error says the file's whole name and goes once a save works" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    // Windows and macOS (APFS) refuse a name that isn't UTF-8.
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "ro", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ro/caf\xe9.txt", .data = "one\n" });
    var doc = try Document.open(std.testing.allocator, std.testing.io, tmp.dir, "ro/caf\xe9.txt");
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    // No room for a temp file beside it: the save fails, until it's writable again.
    try tmp.dir.setFilePermissions(std.testing.io, "ro", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(std.testing.io, "ro", .fromMode(0o700), .{}) catch {};
    h.askClose();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    if (!doc.modified()) return error.SkipZigTest; // running as root: writable anyway
    try std.testing.expect(!h.view.closing);
    try std.testing.expect(h.view.notice.revealed);
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.text(), "caf\u{FFFD}.txt isn't saved: "));
    try std.testing.expect(std.mem.endsWith(u8, h.view.notice.text(), "The window stays open."));
    try tmp.dir.setFilePermissions(std.testing.io, "ro", .fromMode(0o700), .{});
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!doc.modified());
    try std.testing.expect(!h.view.notice.revealed);
}

test "save_all (#636): every modified file saved; one changed on disk refused and said, the rest saved; an agent's untitled one left" {
    const commands = @import("../../commands.zig");
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    const b = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/src/b.zig", .{h.view.project.root}));
    const u = try p.files.?.untitled();
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    for ([_]*@TypeOf(a.*){ a, b, u }) |o| {
        try h.view.show(&o.doc.editor, &o.doc, null);
        try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    }
    // a.txt changed on disk since it was opened: refused.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "from elsewhere, longer\n" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const agent: Buffer.Author = 9;
    const out = (try commands.run(&h.view, arena.allocator(), agent, "save_all", null)).?;
    try std.testing.expectEqualStrings("{\"saved\":1,\"not_saved\":[{\"file\":\"a.txt\",\"why\":\"it changed on disk since it was opened\"}],\"untitled\":1}", out);
    const got = try p.read("src/b.zig");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("xconst cat = 1;\n", got);
    const kept = try p.read("a.txt");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("from elsewhere, longer\n", kept);
    try std.testing.expect(!b.doc.modified());
    try std.testing.expect(a.doc.modified());
    // Said once, summing up; the dialog never asked for an agent.
    try std.testing.expect(h.view.notice.revealed);
    try std.testing.expectEqualStrings("Saved 1 file. a.txt isn't saved: it changed on disk since it was opened. Untitled isn't saved: it needs a name (Save As).", h.view.notice.text());
    try std.testing.expect(!h.view.save_wanted);

    // The person's: the untitled one shown and its save dialog asked for.
    try h.view.show(&a.doc.editor, &a.doc, null);
    _ = try commands.run(&h.view, arena.allocator(), Buffer.local, "save_all", null);
    try std.testing.expect(h.view.save_wanted);
    try std.testing.expectEqual(&u.doc, h.view.document.?);
}

test "save_all (#636): nothing modified says so" {
    const commands = @import("../../commands.zig");
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try commands.run(&h.view, arena.allocator(), Buffer.local, "save_all", null);
    try std.testing.expectEqualStrings("Nothing to save: no file has unsaved changes.", h.view.notice.text());
}

test "save_as (#636): a file saved under another name through the save dialog, starting at its name; the tab is that file from then on" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.show(&a.doc.editor, &a.doc, null);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    var portal: FakePortal = try .init(&h.ui);
    defer portal.deinit();

    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try p.tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/c.txt", .{dir});
    var app: SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    h.key(.s, .{ .ctrl = true, .shift = true });
    try h.ui.run(std.testing.io, &h.w, &app, SaveApp.build);
    try std.testing.expect(app.answered);
    try std.testing.expectEqualStrings("a.txt", portal.asked_name);
    try h.frame();
    const got = try p.read("c.txt");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("xone\ntwo cat\n", got);
    const kept = try p.read("a.txt");
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("one\ntwo cat\n", kept);
    try std.testing.expectEqualStrings("c.txt", std.fs.path.basename(a.doc.path));
    try std.testing.expect(!a.doc.modified());
    try std.testing.expectEqual(null, h.view.save_as);
}

test "close_folder (#636): the folder's tabs closed, no folder open, the Welcome tab shown, the last folder not brought back; unsaved changes asked about first" {
    const commands = @import("../../commands.zig");
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    var path_buf: [192]u8 = undefined;
    const a = try p.files.?.open(try std.fmt.bufPrint(&path_buf, "{s}/a.txt", .{h.view.project.root}));
    defer h.view.show(&h.editor, null, null) catch {}; // before the files go
    try h.view.showOpen(a);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const agent: Buffer.Author = 9;
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), agent, "close_folder", null));

    // Unsaved: asked; Cancel keeps all.
    h.key(.k, .{ .ctrl = true });
    h.key(.f, .{});
    try h.frame();
    _ = nodeOf(&h.ui, .dialog, "Save Changes?") orelse return error.TestExpectedDialog;
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.project.root.len > 0);
    try std.testing.expectEqual(1, p.files.?.list.items.len);

    // Discard: closed.
    _ = try commands.run(&h.view, arena.allocator(), Buffer.local, "close_folder", null);
    try h.frame();
    h.clickNode(.button, "Discard");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("", h.view.project.root);
    for (p.files.?.list.items) |o| try std.testing.expect(o.stand_in); // no file's tab left
    try std.testing.expect(h.view.welcome_shown);
    try std.testing.expect(h.view.recent.closed);
    // A folder opened again: brought back from then on.
    h.view.recent.add(.folder, "/srv/x");
    try std.testing.expect(!h.view.recent.closed);
}
