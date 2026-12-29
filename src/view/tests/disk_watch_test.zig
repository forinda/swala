// SPDX-License-Identifier: MIT
//! Open files changed on disk by another program (#567): reloaded when
//! they have no unsaved edits, a notice with Reload and Compare when
//! they do, a deleted one's tab marked.

const std = @import("std");
const testing = std.testing;
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const watch = @import("../disk_watch.zig");
const Buffer = @import("../../Buffer.zig");

fn text(r: *LspRig, a: std.mem.Allocator) ![]u8 {
    const b = &r.view.document.?.editor.buffer;
    return b.text.dupe(a, 0, b.len());
}

fn openB(r: *LspRig, body: []const u8) !void {
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = body });
    try testing.expect(try r.view.openFile("b.txt"));
    try r.frame();
}

test "#567: a clean file rewritten in place is reloaded as one undo step" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try openB(&r, "one\ntwo\n");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "one\ntwo\nthree\n" });
    try watch.check(&r.view);
    try testing.expectEqualStrings("one\ntwo\nthree\n", try text(&r, a));
    try testing.expect(!r.view.document.?.modified());
    // Nothing moved: nothing read.
    const changes = r.view.document.?.editor.buffer.changes;
    try watch.check(&r.view);
    try testing.expectEqual(changes, r.view.document.?.editor.buffer.changes);
    try r.view.document.?.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expectEqualStrings("one\ntwo\n", try text(&r, a));
}

test "#567: a clean file replaced by a rename (same size) is reloaded" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try openB(&r, "aaaa\n");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.new", .data = "bbbb\n" });
    try r.tmp.dir.rename("b.new", r.tmp.dir, "b.txt", testing.io);
    try watch.check(&r.view);
    try testing.expectEqualStrings("bbbb\n", try text(&r, arena.allocator()));
}

test "#567: a deleted file's tab says so and keeps its text; back, it's read again" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try openB(&r, "kept\n");
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    try watch.check(&r.view);
    try testing.expectEqualStrings("kept\n", try text(&r, arena.allocator()));
    try r.frame();
    _ = harness.nodeWith(&r.ui, .tab, "b.txt (deleted)") orelse return error.TestNotMarked;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "back\n" });
    try watch.check(&r.view);
    try testing.expectEqualStrings("back\n", try text(&r, arena.allocator()));
    try r.frame();
    try testing.expect(harness.nodeWith(&r.ui, .tab, "(deleted)") == null);
}

test "#567: changed while edited: not reloaded, said once with Reload and Compare" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try openB(&r, "one\n");
    try r.view.document.?.editor.run(Buffer.local, .{ .insert = .{ .text = "mine " } });
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "theirs\n" });
    try watch.check(&r.view);
    try testing.expectEqualStrings("mine one\n", try text(&r, a));
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "b.txt changed on disk") orelse return error.TestNotSaid;
    _ = harness.nodeOf(&r.ui, .button, "Compare") orelse return error.TestNoButton;
    const said = r.view.notice.serial;
    try watch.check(&r.view);
    try testing.expectEqual(said, r.view.notice.serial);
    // Saving still refuses.
    try testing.expectError(error.ChangedOnDisk, r.view.document.?.save());
    // Compare: the disk's text beside yours.
    try r.clickNode(.button, "Compare");
    try r.frame();
    try testing.expect(r.view.diff_view.comparing);
    try testing.expectEqualStrings("theirs\n", r.view.diff_view.compare.?.b);
    r.view.diff_view.comparing = false;
    // Said again, then Reload: the disk's text, the edits one undo away.
    r.view.files.?.bySerial(r.view.openingSerial()).?.disk_said = null;
    try watch.check(&r.view);
    try r.frame();
    try r.clickNode(.button, "Reload");
    try r.frame();
    try testing.expectEqualStrings("theirs\n", try text(&r, a));
    try testing.expect(!r.view.document.?.modified());
}

test "#567 review: a deleted file counts as unsaved and Ctrl+S makes it again" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    try openB(&r, "kept\n");
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    try watch.check(&r.view);
    try testing.expect(r.view.document.?.modified()); // Save Changes? and hot exit keep it
    try r.view.document.?.save();
    const back = try r.tmp.dir.readFileAlloc(testing.io, "b.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("kept\n", back);
    try testing.expect(!r.view.document.?.deleted and !r.view.document.?.modified());
}

test "#567 (#606 review): a folder where a deleted file was keeps it deleted, so closing still asks" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    try openB(&r, "kept\n");
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    try watch.check(&r.view);
    try r.tmp.dir.createDir(testing.io, "b.txt", .default_dir);
    try watch.check(&r.view);
    try testing.expect(r.view.document.?.deleted and r.view.document.?.modified());
}

test "#567 review: a refused save says why with Reload; Reload's edits come back with undo; commands" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try openB(&r, "one\n");
    try r.view.document.?.editor.run(Buffer.local, .{ .insert = .{ .text = "mine " } });
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "theirs\n" });
    // Not looked at yet: the save finds it.
    try testing.expect(!r.view.saveDoc(r.view.document.?));
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "b.txt changed on disk") orelse return error.TestNotSaid;
    const commands = @import("../../commands.zig");
    _ = try commands.run(&r.view, a, Buffer.local, "reload_from_disk", null);
    try testing.expectEqualStrings("theirs\n", try text(&r, a));
    try r.view.document.?.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expectEqualStrings("mine one\n", try text(&r, a));
    _ = try commands.run(&r.view, a, Buffer.local, "compare_with_disk", null);
    try testing.expect(r.view.diff_view.comparing);
}

test "#567 review: a big clean file is said, not read in the frame; a FIFO in its place isn't compared" {
    // The rig's server runs over Linux pipes.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const big = try arena.allocator().alloc(u8, watch.sync_max + 1);
    @memset(big, 'a');
    try openB(&r, "small\n");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = big });
    try watch.check(&r.view);
    try testing.expectEqualStrings("small\n", try text(&r, arena.allocator()));
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "b.txt changed on disk. Reload reads it again") orelse return error.TestNotSaid;
    if (@import("builtin").os.tag != .linux) return;
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = pb[0..try r.tmp.dir.realPathFile(testing.io, ".", &pb)];
    const fifo = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}/b.txt", .{root}, 0);
    try testing.expectEqual(0, std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o600, 0));
    watch.act(&r.view, r.view.openingSerial(), 1);
    try testing.expect(!r.view.diff_view.comparing);
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "isn't a regular file") orelse return error.TestNotSaid;
}

test "#567 security review: a deleted file made again keeps its permissions; reload_from_disk is the person's" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "secret\n", .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expect(try r.view.openFile("b.txt"));
    try r.frame();
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    try watch.check(&r.view);
    try r.view.document.?.save();
    const st = try r.tmp.dir.statFile(testing.io, "b.txt", .{});
    try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.NotAllowed, @import("../../commands.zig").run(&r.view, arena.allocator(), 7, "reload_from_disk", null));
}

test "#567 security review: a chmod while open is what a deleted file is made again with" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    try openB(&r, "secret\n");
    const f = try r.tmp.dir.openFile(testing.io, "b.txt", .{});
    try f.setPermissions(testing.io, .fromMode(0o600));
    f.close(testing.io);
    try watch.check(&r.view);
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    try watch.check(&r.view);
    try r.view.document.?.save();
    const st = try r.tmp.dir.statFile(testing.io, "b.txt", .{});
    try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
}

test "#567 (#606 review): a deleted file put back and reloaded isn't deleted; edits undone back to the save reload a change said; Compare isn't titled a conflict" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try openB(&r, "one\n");
    // Deleted, put back, reloaded before the next poll.
    try r.tmp.dir.deleteFile(testing.io, "b.txt");
    try watch.check(&r.view);
    try testing.expect(r.view.document.?.deleted);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "back\n" });
    try r.view.document.?.reload();
    try testing.expect(!r.view.document.?.deleted);
    try testing.expect(!r.view.document.?.modified());
    // Changed while edited: said; the edits undone: reloaded at the next poll.
    try r.view.document.?.editor.run(Buffer.local, .{ .insert = .{ .text = "mine " } });
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "theirs!\n" });
    try watch.check(&r.view);
    try testing.expectEqualStrings("mine back\n", try text(&r, a));
    // Compare: titled as yours against the disk's, not a conflict.
    try r.frame();
    try r.clickNode(.button, "Compare");
    try r.frame();
    try testing.expect(harness.nodeWith(&r.ui, .group, "Conflict") == null);
    _ = harness.nodeWith(&r.ui, .group, "b.txt: yours and on disk") orelse return error.TestNoTitle;
    r.view.diff_view.comparing = false;
    try r.frame();
    try r.view.document.?.editor.run(Buffer.local, .undo);
    try testing.expect(!r.view.document.?.modified());
    try watch.check(&r.view);
    try testing.expectEqualStrings("theirs!\n", try text(&r, a));
}
