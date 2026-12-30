// SPDX-License-Identifier: MIT

//! Auto save (#637): `save.auto`'s modes, headless, the frame's clock
//! and the window's focus faked.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;

const Rig = struct {
    h: Harness,
    p: ProjectFixture,

    fn init(r: *Rig, mode: @import("../../config.zig").AutoSave) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.options.save_auto = mode;
        r.h.view.options.save_auto_delay_ms = 500;
    }

    fn deinit(r: *Rig) void {
        r.h.view.show(&r.h.editor, null, null) catch {}; // before the files go
        r.p.deinit();
        r.h.deinit();
    }

    fn open(r: *Rig, name: []const u8) !*@import("../../files.zig").Files.Open {
        var buf: [192]u8 = undefined;
        return r.p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ r.h.view.project.root, name }));
    }

    fn type_(r: *Rig, o: *@import("../../files.zig").Files.Open) !void {
        try r.h.view.showOpen(o);
        try r.h.view.runLocal(.{ .insert = .{ .text = "x" } });
    }

    fn disk(r: *Rig, name: []const u8) ![]u8 {
        return r.p.read(name);
    }
};

test "auto save (#637): after_delay saves a file once it has rested save.auto_delay_ms; typing starts the wait over; untitled files never" {
    var r: Rig = undefined;
    try r.init(.after_delay);
    defer r.deinit();
    const a = try r.open("a.txt");
    const u = try r.p.files.?.untitled();
    try r.type_(u);
    try r.type_(a);
    try r.h.frame();
    r.h.w.advance(300);
    try r.h.frame();
    try std.testing.expect(a.doc.modified()); // not yet
    try r.h.view.runLocal(.{ .insert = .{ .text = "y" } });
    try r.h.frame();
    r.h.w.advance(300);
    try r.h.frame();
    try std.testing.expect(a.doc.modified()); // the wait started over
    r.h.w.advance(300);
    try r.h.frame();
    try std.testing.expect(!a.doc.modified());
    const got = try r.disk("a.txt");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("xyone\ntwo cat\n", got);
    try std.testing.expect(u.doc.modified());
    try std.testing.expect(!r.h.view.save_wanted); // no dialog
}

test "auto save (#637): a file changed on disk since isn't saved, said once; tried again only after another edit" {
    var r: Rig = undefined;
    try r.init(.after_delay);
    defer r.deinit();
    const a = try r.open("a.txt");
    try r.type_(a);
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "theirs, longer\n" });
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    try r.h.frame();
    r.h.w.advance(600);
    try r.h.frame();
    try std.testing.expect(a.doc.modified());
    const got = try r.disk("a.txt");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("theirs, longer\n", got);
    try std.testing.expect(r.h.view.notice.revealed);
    const serial = r.h.view.notice.serial;
    r.h.w.advance(600);
    try r.h.frame();
    try std.testing.expectEqual(serial, r.h.view.notice.serial); // not said again
}

test "auto save (#637): on_focus_change saves a file when another tab is shown, and every file when the window loses the focus" {
    var r: Rig = undefined;
    try r.init(.on_focus_change);
    defer r.deinit();
    const a = try r.open("a.txt");
    const b = try r.open("src/b.zig");
    try r.type_(a);
    try r.h.frame();
    r.h.w.advance(5000);
    try r.h.frame();
    try std.testing.expect(a.doc.modified()); // no delay mode
    try r.type_(b); // a's editor left
    try r.h.frame();
    try std.testing.expect(!a.doc.modified());
    try std.testing.expect(b.doc.modified());
    r.h.w.activated = false;
    try r.h.frame();
    try std.testing.expect(!b.doc.modified());
}

test "auto save (#637): on_window_change saves when the window loses the focus, not on a tab change; off saves nothing" {
    var r: Rig = undefined;
    try r.init(.on_window_change);
    defer r.deinit();
    const a = try r.open("a.txt");
    const b = try r.open("src/b.zig");
    try r.type_(a);
    try r.h.frame();
    try r.h.view.showOpen(b);
    try r.h.frame();
    try std.testing.expect(a.doc.modified());
    r.h.w.activated = false;
    try r.h.frame();
    try std.testing.expect(!a.doc.modified());

    r.h.w.activated = true;
    try r.h.frame();
    r.h.view.options.save_auto = .off;
    try r.type_(b);
    try r.h.frame();
    r.h.w.activated = false;
    try r.h.frame();
    try std.testing.expect(b.doc.modified());
}

test "auto save (#637 review): a file held for review (a server's edit outside the folder) or deleted on disk isn't saved; a save of your own lets go of the hold" {
    var r: Rig = undefined;
    try r.init(.after_delay);
    defer r.deinit();
    const a = try r.open("a.txt");
    const b = try r.open("src/b.zig");
    try r.type_(b);
    b.auto_hold = true;
    try r.type_(a);
    a.doc.deleted = true;
    try r.h.frame();
    r.h.w.advance(600);
    try r.h.frame();
    try std.testing.expect(a.doc.modified());
    try std.testing.expect(b.doc.modified());
    const got = try r.disk("src/b.zig");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "x") != 0); // not written
    try b.doc.save();
    try r.h.frame();
    try std.testing.expect(!b.auto_hold);
}
