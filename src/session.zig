// SPDX-License-Identifier: MIT

//! A folder's session (#138): the files open in its tabs, the one shown
//! and whether the explorer showed, kept in swala's state folder (never
//! in the project) as `sessions/<hash of the folder's path>.txt`, one
//! line each: `file /abs/path` (then `backup <n> <size> <mtime> <inode>`
//! when a quit kept its unsaved text, #141), `untitled <n>`,
//! `shown <index>`, `explorer`. Written when
//! it changes (`sync`, after every frame: so before Open Folder closes
//! the old folder's tabs, and before quitting), read when the folder
//! becomes the project (`restore`: at start, on Open Folder); files gone
//! since are left out. With no arguments swala opens the last folder
//! (the first in the recent list) and its session.
// ponytail: carets, scroll and folds aren't kept; nor splits (none yet).

const std = @import("std");
const View = @import("view.zig").View;
const hot_exit = @import("hot_exit.zig");
const log = std.log.scoped(.swala);

/// Most files kept.
pub const max_files = 64;
/// Most bytes read.
pub const max_file = max_files * (std.fs.max_path_bytes + 8) + 256;

/// One tab: its file, and its unsaved text kept at a quit (#141).
pub const Tab = struct {
    /// Absolute; empty for an untitled file (which has a backup).
    path: []const u8,
    backup: ?Backup = null,
};

/// A tab's unsaved text, `backups/<folder hash>/<n>` in the state
/// folder (`hot_exit.zig`); for a file, the file as it was on disk then.
pub const Backup = struct {
    n: u16,
    disk: ?Disk = null,
};

pub const Disk = @import("Document.zig").Disk;

pub const Session = struct {
    tabs: [max_files]Tab = undefined,
    len: usize = 0,
    shown: ?usize = null,
    explorer: bool = false,

    pub fn items(s: *const Session) []const Tab {
        return s.tabs[0..s.len];
    }

    /// What `text` holds; unknown lines and tabs past `max_files` left
    /// out, as is a `shown` past the tabs. Slices point into `text`.
    pub fn parse(text: []const u8) Session {
        var s: Session = .{};
        var shown: ?usize = null;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "file ")) {
                const p = line[5..];
                if (s.len < max_files and std.fs.path.isAbsolute(p)) {
                    s.tabs[s.len] = .{ .path = p };
                    s.len += 1;
                }
            } else if (std.mem.startsWith(u8, line, "untitled ")) {
                const n = std.fmt.parseInt(u16, line[9..], 10) catch continue;
                if (s.len < max_files) {
                    s.tabs[s.len] = .{ .path = "", .backup = .{ .n = n } };
                    s.len += 1;
                }
            } else if (std.mem.startsWith(u8, line, "backup ")) {
                // The file just before: its backup, and its file then.
                if (s.len == 0) continue;
                const t = &s.tabs[s.len - 1];
                if (t.path.len == 0 or t.backup != null) continue;
                var f = std.mem.splitScalar(u8, line[7..], ' ');
                const n = std.fmt.parseInt(u16, f.next() orelse continue, 10) catch continue;
                const size = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
                const mtime = std.fmt.parseInt(i96, f.next() orelse continue, 10) catch continue;
                const inode = std.fmt.parseInt(std.Io.File.INode, f.next() orelse continue, 10) catch continue;
                t.backup = .{ .n = n, .disk = .{ .size = size, .mtime = .{ .nanoseconds = mtime }, .inode = inode } };
            } else if (std.mem.startsWith(u8, line, "shown ")) {
                shown = std.fmt.parseInt(usize, line[6..], 10) catch null;
            } else if (std.mem.eql(u8, line, "explorer")) s.explorer = true;
        }
        if (shown) |i| if (i < s.len) {
            s.shown = i;
        };
        return s;
    }

    pub fn write(s: *const Session, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (s.items()) |t| {
            if (t.path.len == 0) {
                if (t.backup) |b| try w.print("untitled {d}\n", .{b.n});
                continue;
            }
            try w.print("file {s}\n", .{t.path});
            if (t.backup) |b| if (b.disk) |d| try w.print("backup {d} {d} {d} {d}\n", .{ b.n, d.size, d.mtime.nanoseconds, d.inode });
        }
        if (s.shown) |i| try w.print("shown {d}\n", .{i});
        if (s.explorer) try w.writeAll("explorer\n");
    }
};

/// The session file's path in the state folder for the folder `root`.
pub fn nameOf(buf: []u8, root: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "sessions/{x:0>16}.txt", .{std.hash.Wyhash.hash(0, root)}) catch unreachable;
}

/// The view's session now, its paths in `arena`; null without a
/// project or tabs.
fn current(v: *View, buf: *Session) bool {
    const fs = v.files orelse return false;
    buf.* = .{ .explorer = v.explorer.shown };
    for (fs.list.items) |o| {
        if (o.doc.isUntitled() or !std.fs.path.isAbsolute(o.doc.path) or buf.len == max_files) continue;
        if (v.document == &o.doc) buf.shown = buf.len;
        buf.tabs[buf.len] = .{ .path = o.doc.path };
        buf.len += 1;
    }
    return true;
}

/// Writes the project's session when it changed since last written.
pub fn sync(v: *View) void {
    const store = v.recent_store orelse return;
    if (v.project.root.len == 0 or v.session_held) return;
    var s: Session = undefined;
    if (!current(v, &s)) return;
    var text_buf: [max_file]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text_buf);
    s.write(&w) catch return;
    const text = w.buffered();
    const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, v.project.root), text);
    if (v.session_hash == hash) return;
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    store.dir.createDirPath(store.io, "sessions") catch |e| {
        log.warn("sessions: {t}; session not kept", .{e});
        return;
    };
    // A temporary file of its own (another swala may be saving its
    // folder's session meanwhile), renamed over the session.
    write(store.dir, store.io, name, text) catch |e| {
        log.warn("{s}: {t}; session not kept", .{ name, e });
        return;
    };
    v.session_hash = hash;
}

pub fn write(dir: std.Io.Dir, io: std.Io, name: []const u8, text: []const u8) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

/// Opens the project's session: its files in tabs (those gone left
/// out), the one shown, the explorer. True when a file opened.
pub fn restore(v: *View) !bool {
    const store = v.recent_store orelse return false;
    const fs = v.files orelse return false;
    if (v.project.root.len == 0) return false;
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    var buf: [max_file + 1]u8 = undefined; // a byte past: too big shows
    // One that's there but can't be read is kept from being replaced
    // by this run's tabs (`session_held`), until a folder's reads.
    v.session_held = false;
    const text = store.dir.readFile(store.io, name, &buf) catch |e| {
        if (e != error.FileNotFound) {
            log.warn("{s}: {t}; its session is left as it is, and this run's not kept", .{ name, e });
            v.session_held = true;
        }
        return false;
    };
    if (text.len > max_file) {
        log.warn("{s}: past {d} bytes; its session is left as it is, and this run's not kept", .{ name, max_file });
        v.session_held = true;
        return false;
    }
    const s = Session.parse(text);
    // The untitled tab left in their place, untouched, goes.
    const blank = if (fs.list.items.len == 1 and fs.list.items[0].doc.isUntitled() and !fs.list.items[0].doc.modified()) fs.list.items[0] else null;
    var shown: ?*@import("files.zig").Files.Open = null;
    var any: ?*@import("files.zig").Files.Open = null;
    for (s.items(), 0..) |t, i| {
        const o = (if (t.backup) |b|
            try hot_exit.restore(v, t.path, b)
        else
            fs.open(t.path) catch null) orelse continue; // gone since: left out
        if (any == null) any = o;
        if (s.shown == i) shown = o;
    }
    if (s.explorer and !v.explorer.shown) try v.toggleExplorer();
    const first = shown orelse any orelse return false;
    try v.showOpen(first);
    if (blank) |b| try v.closeTabNow(b);
    return true;
}

const testing = std.testing;

test "session: written and read back; unknown lines, relative paths and a shown past the files left out" {
    const s = Session.parse("file /a/x.zig\nfile rel.zig\nwhat\nfile /a/y.zig\nshown 1\nexplorer\n");
    try testing.expectEqual(2, s.len);
    try testing.expectEqualStrings("/a/y.zig", s.items()[1].path);
    try testing.expectEqual(1, s.shown.?);
    try testing.expect(s.explorer);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nfile /a/y.zig\nshown 1\nexplorer\n", w.buffered());
    try testing.expectEqual(null, Session.parse("file /a\nshown 3\n").shown);
}

test "session: a folder's file name is its path's hash, never the path" {
    var buf: [64]u8 = undefined;
    const n = nameOf(&buf, "/home/me/code/app");
    try testing.expect(std.mem.startsWith(u8, n, "sessions/"));
    try testing.expect(std.mem.indexOf(u8, n, "code") == null);
    var buf2: [64]u8 = undefined;
    try testing.expect(!std.mem.eql(u8, n, nameOf(&buf2, "/home/me/code/other")));
}

test "session (#141): backups round trip; a backup line without its file, or malformed, left out" {
    const text = "file /a/x.zig\nbackup 0 12 1700000000123456789 42\nuntitled 1\nbackup 9 1 1 1\nfile /a/y.zig\nbackup x 1 1 1\nshown 1\n";
    const s = Session.parse(text);
    try testing.expectEqual(3, s.len);
    const b = s.items()[0].backup.?;
    try testing.expectEqual(0, b.n);
    try testing.expectEqual(12, b.disk.?.size);
    try testing.expectEqual(1700000000123456789, b.disk.?.mtime.nanoseconds);
    try testing.expectEqual(42, b.disk.?.inode);
    try testing.expectEqualStrings("", s.items()[1].path);
    try testing.expectEqual(1, s.items()[1].backup.?.n);
    try testing.expectEqual(null, s.items()[2].backup);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nbackup 0 12 1700000000123456789 42\nuntitled 1\nfile /a/y.zig\nshown 1\n", w.buffered());
}
