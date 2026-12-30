// SPDX-License-Identifier: MIT

//! Hot exit (#141): quitting keeps unsaved text as backups, no dialog;
//! the next run restores it with the session.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const session = @import("../../session.zig");
const hot_exit = @import("../../hot_exit.zig");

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

fn typeText(h: *Harness, text: []const u8) !void {
    h.w.inject(.{ .text = .init(text) });
    try h.frame();
}

/// The first run: a.txt edited, an untitled file typed in, then quit.
fn firstRun(h: *Harness, p: *ProjectFixture) !void {
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, h, "a.txt")));
    try h.frame();
    try typeText(h, "edited ");
    try h.view.newFile();
    try h.frame();
    try typeText(h, "scratch");
    h.askClose();
    try h.frame();
    _ = p;
}

/// A second run on the same folder and state; restores the session.
fn secondRun(h2: *Harness, p2: *ProjectFixture, h: *const Harness) !void {
    try withStore(h2, p2);
    h2.view.project.root = h.view.project.root;
    h2.view.recent_store = h.view.recent_store;
    try std.testing.expect(try session.restore(&h2.view));
}

/// The session's text, as `sessionText` reads it.
fn sessionOf(buf: []u8, p: *ProjectFixture, root: []const u8) ![]const u8 {
    var nbuf: [64]u8 = undefined;
    return p.tmp.dir.readFile(std.testing.io, session.nameOf(&nbuf, root), buf);
}

fn untitledText(h2: *Harness) ![]const u8 {
    for (h2.view.files.?.list.items) |o| if (o.doc.isUntitled()) return o.doc.editor.text(std.testing.allocator);
    return error.TestNoUntitled;
}

test "hot exit (#141): quit asks nothing; the next run has the unsaved text and the untitled file back" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try firstRun(&h, &p);
    try std.testing.expect(h.view.closing);
    try std.testing.expect(!h.view.close_dialog);
    // The file on disk is untouched.
    var buf: [64]u8 = undefined;
    const on_disk = try p.tmp.dir.readFile(std.testing.io, "a.txt", &buf);
    try std.testing.expect(std.mem.indexOf(u8, on_disk, "edited") == null);
    // The backups are the user's alone.
    if (@import("builtin").os.tag != .windows) {
        var dbuf: [32]u8 = undefined;
        var nbuf: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&nbuf, "{s}/0", .{hot_exit.dirOf(&dbuf, h.view.project.root)});
        const st = try p.tmp.dir.statFile(std.testing.io, name, .{});
        try std.testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
        const dst = try p.tmp.dir.statFile(std.testing.io, hot_exit.dirOf(&dbuf, h.view.project.root), .{});
        try std.testing.expectEqual(0o700, dst.permissions.toMode() & 0o777);
        const top = try p.tmp.dir.statFile(std.testing.io, "backups", .{});
        try std.testing.expectEqual(0o700, top.permissions.toMode() & 0o777);
    }
    h.view.show(&h.editor, null, null) catch {};

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    var a: ?*@import("../../files.zig").Files.Open = null;
    for (h2.view.files.?.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), "a.txt")) {
        a = o;
    };
    const text = try a.?.doc.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "edited ") != null);
    try std.testing.expect(a.?.doc.modified());
    const u = try untitledText(&h2);
    defer std.testing.allocator.free(u);
    try std.testing.expectEqualStrings("scratch", u);
    // Nothing flagged: the file didn't change.
    try std.testing.expectEqual(0, h2.view.notice.len);
}

test "hot exit (#141): a file changed on disk since is flagged, and a save doesn't overwrite it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    try firstRun(&h, &p);
    h.view.show(&h.editor, null, null) catch {};
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed elsewhere, longer\n" });

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    try std.testing.expect(std.mem.indexOf(u8, h2.view.notice.text(), "changed on disk") != null);
    for (h2.view.files.?.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), "a.txt")) {
        try std.testing.expectError(error.ChangedOnDisk, o.doc.save());
    };
}

test "hot exit (#141): off in the settings, quit asks as before" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    h.view.options.hot_exit = false;
    try firstRun(&h, &p);
    try std.testing.expect(!h.view.closing);
    try std.testing.expect(h.view.close_dialog);
    h.view.show(&h.editor, null, null) catch {};
}

/// Frames until the backups written in the background are taken in.
fn settle(h: *Harness) !void {
    for (0..500) |_| {
        try h.frame();
        if (h.view.backups.job == null) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    return error.TestBackupsNeverDone;
}

/// The session file's text.
fn sessionText(buf: []u8, h: *Harness, p: *ProjectFixture) ![]const u8 {
    var nbuf: [64]u8 = undefined;
    return p.tmp.dir.readFile(std.testing.io, session.nameOf(&nbuf, h.view.project.root), buf);
}

/// The backups folder's files.
fn backupCount(h: *Harness, p: *ProjectFixture) !usize {
    var dbuf: [32]u8 = undefined;
    var d = p.tmp.dir.openDir(std.testing.io, hot_exit.dirOf(&dbuf, h.view.project.root), .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return 0,
        else => return e,
    };
    defer d.close(std.testing.io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(std.testing.io)) |_| n += 1;
    return n;
}

test "hot exit (#330): unsaved text backed up a while after the last edit, so a crash keeps it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, &h, "a.txt")));
    try h.frame();
    try typeText(&h, "edited ");
    try h.view.newFile();
    try h.frame();
    try typeText(&h, "scratch");
    // Not while typing.
    h.w.advance(hot_exit.delay_ms / 2);
    try settle(&h);
    try std.testing.expectEqual(0, try backupCount(&h, &p));
    try std.testing.expectEqual(0, h.view.backups.rounds);
    h.w.advance(hot_exit.delay_ms);
    try settle(&h);
    try std.testing.expectEqual(1, h.view.backups.rounds);
    try std.testing.expectEqual(2, try backupCount(&h, &p));
    var sbuf: [4096]u8 = undefined;
    const s = try sessionText(&sbuf, &h, &p);
    try std.testing.expect(std.mem.indexOf(u8, s, "backup ") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "untitled ") != null);
    // Nothing more written while nothing changes.
    for (0..3) |_| {
        h.w.advance(hot_exit.delay_ms * 2);
        try settle(&h);
    }
    try std.testing.expectEqual(1, h.view.backups.rounds);
    // A crash: no quit, the next run reads what's on disk.
    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    for (h2.view.files.?.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), "a.txt")) {
        const text = try o.doc.editor.text(std.testing.allocator);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "edited ") != null);
    };
    const u = try untitledText(&h2);
    defer std.testing.allocator.free(u);
    try std.testing.expectEqualStrings("scratch", u);
    // Its first frames keep naming the backups: a second crash keeps them.
    try settle(&h2);
    try std.testing.expectEqual(0, h2.view.backups.rounds);
    var s2buf: [4096]u8 = undefined;
    const s2 = try sessionText(&s2buf, &h2, &p);
    try std.testing.expect(std.mem.indexOf(u8, s2, "untitled ") != null);
    try std.testing.expectEqual(2, try backupCount(&h2, &p));
    // A new file's backup takes a number of its own, past theirs.
    try h2.view.newFile();
    try h2.frame();
    try typeText(&h2, "third");
    h2.w.advance(hot_exit.delay_ms * 2);
    try settle(&h2);
    try std.testing.expectEqual(3, try backupCount(&h2, &p));
}

test "hot exit (#330): a later edit rewrites the backup; a save or a closed tab clears it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, &h, "a.txt")));
    try h.frame();
    try typeText(&h, "one ");
    h.w.advance(hot_exit.delay_ms * 2);
    try settle(&h);
    try std.testing.expectEqual(1, try backupCount(&h, &p));
    try typeText(&h, "two ");
    h.w.advance(hot_exit.delay_ms * 2);
    try settle(&h);
    try std.testing.expectEqual(2, h.view.backups.rounds);
    var dbuf: [32]u8 = undefined;
    var nbuf: [48]u8 = undefined;
    var tbuf: [256]u8 = undefined;
    const name = try std.fmt.bufPrint(&nbuf, "{s}/0", .{hot_exit.dirOf(&dbuf, h.view.project.root)});
    try std.testing.expect(std.mem.indexOf(u8, try p.tmp.dir.readFile(std.testing.io, name, &tbuf), "one two ") != null);
    // Saved: the backup goes, and the session stops naming it.
    h.view.save();
    try settle(&h);
    try std.testing.expectEqual(0, try backupCount(&h, &p));
    var sbuf: [4096]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try sessionText(&sbuf, &h, &p), "backup ") == null);
    // a.txt edited again and an untitled file typed in, both backed up;
    // the untitled file's tab closed unsaved: its backup alone goes.
    try typeText(&h, "three ");
    try h.view.newFile();
    try h.frame();
    try typeText(&h, "scratch");
    h.w.advance(hot_exit.delay_ms * 2);
    try settle(&h);
    try std.testing.expectEqual(2, try backupCount(&h, &p));
    try h.view.closeTabNow(h.view.files.?.list.items[h.view.files.?.list.items.len - 1]);
    try settle(&h);
    try std.testing.expectEqual(1, try backupCount(&h, &p));
}

test "hot exit (#330): turned off, the backups go and nothing is backed up" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, &h, "a.txt")));
    try h.frame();
    try typeText(&h, "one ");
    h.w.advance(hot_exit.delay_ms * 2);
    try settle(&h);
    try std.testing.expectEqual(1, try backupCount(&h, &p));
    // Turned off: the backup there goes, and no other is written.
    h.view.options.hot_exit = false;
    try settle(&h);
    try std.testing.expectEqual(0, try backupCount(&h, &p));
    try typeText(&h, "two ");
    h.w.advance(hot_exit.delay_ms * 2);
    try settle(&h);
    try std.testing.expectEqual(0, try backupCount(&h, &p));
}

test "hot exit (#330): an untitled file split into two groups is one backup: quit keeps it, the next run has one file in both" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.newFile();
    try h.frame();
    try typeText(&h, "scratch");
    h.key(.backslash, .{ .ctrl = true }); // split right
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.groups.items.len);
    // Quit: asks nothing, though the session names the backup twice.
    h.askClose();
    try h.frame();
    try std.testing.expect(h.view.closing);
    try std.testing.expect(!h.view.close_dialog);
    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    var untitled: usize = 0;
    for (h2.view.files.?.list.items) |o| {
        if (o.doc.isUntitled()) untitled += 1;
    }
    try std.testing.expectEqual(1, untitled);
    try std.testing.expectEqual(2, h2.view.groups.items.len);
    try std.testing.expectEqual(h2.view.document.?, h2.view.groups.items[0].saved.?.document.?);
}

test "hot exit (#330): a sweep while a backup is being written leaves it; the next sync sweeps" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, &h, "a.txt")));
    try h.frame();
    try settle(&h);
    // A backup the job has just renamed into place, not yet taken in.
    var dbuf: [32]u8 = undefined;
    var nbuf: [48]u8 = undefined;
    const dir = hot_exit.dirOf(&dbuf, h.view.project.root);
    try p.tmp.dir.createDirPath(std.testing.io, dir);
    const name = try std.fmt.bufPrint(&nbuf, "{s}/7", .{dir});
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "x" });
    const j = try std.testing.allocator.create(hot_exit.Job);
    j.* = .{ .gpa = std.testing.allocator, .io = std.testing.io, .dir = p.tmp.dir, .items = &.{} };
    h.view.backups.job = j;
    hot_exit.sweep(&h.view);
    try std.testing.expectEqual(1, try backupCount(&h, &p));
    // Done: taken in, and swept though the session is the same.
    j.done.store(true, .release);
    try settle(&h);
    try h.frame();
    try std.testing.expectEqual(0, try backupCount(&h, &p));
}

test "hot exit (#330 review): quit writes the session though this run wrote it last (another swala may have since)" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.view.newFile();
    try h.frame();
    try typeText(&h, "scratch");
    h.w.advance(hot_exit.delay_ms * 2);
    try settle(&h);
    var sbuf: [4096]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try sessionOf(&sbuf, &p, h.view.project.root), "untitled ") != null);
    // Another swala on the folder writes its own session.
    var nbuf: [64]u8 = undefined;
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = session.nameOf(&nbuf, h.view.project.root), .data = "" });
    h.askClose();
    try h.frame();
    try std.testing.expect(h.view.closing);
    try std.testing.expect(std.mem.indexOf(u8, try sessionOf(&sbuf, &p, h.view.project.root), "untitled ") != null);
}

test "hot exit (#330 review): a backup made before a save isn't kept after it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, &h, "a.txt")));
    try h.frame();
    try typeText(&h, "A");
    // A job's snapshot of the text as it is, not taken in yet.
    const o = h.view.files.?.list.items[h.view.files.?.list.items.len - 1];
    try std.testing.expect(o.doc.modified());
    const items = try std.testing.allocator.alloc(hot_exit.Job.Item, 1);
    items[0] = .{ .kept = .{ .serial = o.serial, .n = 9, .ops = o.doc.editor.buffer.log.items.len, .disk = o.doc.disk, .saved = o.doc.saved }, .text = o.doc.editor.buffer.text.clone(), .ok = true };
    const j = try std.testing.allocator.create(hot_exit.Job);
    j.* = .{ .gpa = std.testing.allocator, .io = std.testing.io, .dir = p.tmp.dir, .items = items };
    h.view.backups.job = j;
    // Saved, then edited again, before it's taken in.
    h.view.save();
    try typeText(&h, "C");
    j.done.store(true, .release);
    try h.frame();
    try std.testing.expect(h.view.backups.of(o.serial) == null or h.view.backups.of(o.serial).?.n != 9);
}

test "hot exit (#637 review): a file outside the folder comes back held from auto save, one inside doesn't" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try withStore(&h, &p);
    defer p.deinit();
    var out = std.testing.tmpDir(.{});
    defer out.cleanup();
    try out.dir.writeFile(std.testing.io, .{ .sub_path = "rc", .data = "safe\n" });
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const rc = ob[0..try out.dir.realPathFile(std.testing.io, "rc", &ob)];
    try std.testing.expect(try h.view.openFile(rc));
    try h.frame();
    try typeText(&h, "x");
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try abs(&b, &h, "a.txt")));
    try h.frame();
    try typeText(&h, "y");
    h.askClose();
    try h.frame();
    h.view.show(&h.editor, null, null) catch {};

    var h2: Harness = undefined;
    try h2.init("");
    defer h2.deinit();
    var p2: ProjectFixture = undefined;
    try secondRun(&h2, &p2, &h);
    defer p2.deinit();
    defer h2.view.show(&h2.editor, null, null) catch {};
    var seen: usize = 0;
    for (h2.view.files.?.list.items) |o| {
        if (!o.doc.modified()) continue;
        seen += 1;
        try std.testing.expectEqual(std.mem.eql(u8, o.doc.target, rc), o.auto_hold);
    }
    try std.testing.expectEqual(2, seen);
}
