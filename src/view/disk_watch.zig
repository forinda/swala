// SPDX-License-Identifier: MIT
//! Open files changed on disk by another program (#567), as VS Code
//! does: one with no unsaved edits read again (`Document.reload`, one
//! undo step, so carets and marks elsewhere stay and language servers
//! get the change), one with edits kept and said once (Reload, Compare),
//! a deleted one's tab marked and its text kept. Looked at when the
//! window gets the focus back and every `poll_ms` while it has it; a
//! file is read only when its stamp (`Document.Disk`) moved.
// ponytail: a stat per open file each poll; a file watcher (inotify)
// when many files are open or a 2 s lag matters.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Document = @import("../Document.zig");
const Files = @import("../files.zig").Files;

const log = std.log.scoped(.swala);

/// How often the open files' stamps are looked at while the window has
/// the focus.
pub const poll_ms = 2000;

/// A clean file at most this big is read again in the frame; a bigger
/// one is said with Reload, so a growing log doesn't stall each poll.
// ponytail: read and diffed on the frame thread; a worker over a
// snapshot (dropped when the buffer moved) lifts this limit.
pub const sync_max = 4 << 20;

/// Each open file's stamp compared with the disk's; see the header.
pub fn check(v: *View) error{OutOfMemory}!void {
    const fs = v.files orelse return;
    for (fs.list.items) |o| try checkOne(v, o);
}

fn checkOne(v: *View, o: *Files.Open) error{OutOfMemory}!void {
    const d = &o.doc;
    if (d.isUntitled() or o.stand_in or o.preview_only) return;
    // Not through a link, as `reload` reads it.
    const st = d.dir.statFile(d.io, d.target, .{ .follow_symlinks = false }) catch |e| {
        if (e == error.FileNotFound) d.deleted = true;
        return;
    };
    // A folder, a link or a device where the file was isn't the file back:
    // still deleted, so its text counts as unsaved.
    if (st.kind != .file) {
        d.deleted = true;
        return;
    }
    d.deleted = false;
    const now: Document.Disk = .of(st);
    // A chmod moves no stamp: kept for a deleted file made again.
    if (st.inode == d.disk.inode) d.permissions = st.permissions;
    if (std.meta.eql(now, d.disk)) return;
    // Clean (edits undone back to the save too, #606 review): read again,
    // unless a reload of this change failed (past `max_reload`).
    if (!d.modified() and st.size <= sync_max) {
        if (o.disk_tried) |t| if (std.meta.eql(t, now)) return;
        d.reload() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                o.disk_tried = now;
                log.info("{f}: changed on disk, not read again: {t}", .{ std.unicode.fmtUtf8(d.path), e });
            },
        };
        return;
    }
    // Said already.
    if (o.disk_said) |said| if (std.meta.eql(said, now)) return;
    o.disk_said = now;
    sayChanged(v, o);
}

/// The notice for `o` changed on disk: Reload, Compare.
pub fn sayChanged(v: *View, o: *Files.Open) void {
    const name = std.fs.path.basename(o.doc.path);
    if (o.doc.modified())
        v.say(.warning, "{s} changed on disk, and you have unsaved edits. Reload drops them; Compare shows both.", .{name})
    else
        v.say(.warning, "{s} changed on disk. Reload reads it again; Compare shows both.", .{name});
    v.notice.disk = o.serial;
}

/// `take`, a failure said in the window.
pub fn act(v: *View, serial: u64, k: usize) void {
    take(v, serial, k) catch |e| {
        const name = if (v.files) |fs| if (fs.bySerial(serial)) |o| std.fs.path.basename(o.doc.path) else "The file" else "The file";
        v.say(.warning, "{s} couldn't be {s}: {s}.", .{ name, if (k == 0) "read again" else "compared", whyOf(e) });
    };
}

fn whyOf(e: anyerror) []const u8 {
    return switch (e) {
        error.TooLarge, error.StreamTooLong => "it's over 64 MiB",
        error.NotAFile => "it isn't a regular file there now",
        error.FileNotFound => "it's gone",
        else => @errorName(e),
    };
}

/// Each frame: `check` when the window got the focus back, and every
/// `poll_ms` while it has it.
pub fn frame(v: *View, f: *zui.Ui.Frame, focus_back: bool) error{OutOfMemory}!void {
    const fs = v.files orelse return;
    if (fs.list.items.len == 0 or !f.focused) return;
    if (focus_back or f.time_ms - v.disk_checked_ms >= poll_ms) {
        try check(v);
        v.disk_checked_ms = f.time_ms;
    }
    f.redrawIn(@intCast(@max(1, v.disk_checked_ms + poll_ms - f.time_ms)));
}

/// The notice's Reload (`k` 0: the disk's text, the edits one undo
/// away) or Compare (1: yours beside the disk's) for the file opened as
/// `serial`.
pub fn take(v: *View, serial: u64, k: usize) !void {
    const fs = v.files orelse return;
    const o = fs.bySerial(serial) orelse return;
    const d = &o.doc;
    if (k == 0) {
        o.disk_said = null;
        return d.reload();
    }
    // As `reload` reads it: not through a link, only a regular file.
    const st = d.dir.statFile(d.io, d.target, .{ .follow_symlinks = false }) catch return error.NotAFile;
    if (st.kind != .file) return error.NotAFile;
    if (st.size > Document.max_reload) return error.TooLarge;
    const disk = try d.dir.readFileAlloc(d.io, d.target, d.gpa, .limited(Document.max_reload));
    defer d.gpa.free(disk);
    const b = &d.editor.buffer;
    const mine = try b.text.dupe(d.gpa, 0, b.len());
    defer d.gpa.free(mine);
    try v.showOpen(o);
    var title_buf: [300]u8 = undefined;
    try v.diff_view.openCompare(v.editor.gpa, mine, disk, .{
        .k = 0,
        .n = 1,
        .line = 0,
        .current = "Yours",
        .incoming = "On disk",
        .title = std.fmt.bufPrint(&title_buf, "{s}: yours and on disk", .{std.fs.path.basename(d.path)}) catch "Yours and on disk",
        .serial = v.openingSerial(),
    });
}
