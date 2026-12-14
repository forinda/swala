// SPDX-License-Identifier: MIT

//! The files and folders opened lately (#122), for the Welcome tab:
//! the last `max`, most recent first, kept in swala's state folder
//! (`$XDG_STATE_HOME/swala`, else `~/.local/state/swala`) as
//! `recent.txt`, one per line: `file /abs/path` or `folder /abs/path`.
//! Read at start (lines that aren't one of those, and paths gone since,
//! left out), written whole on each change (a temporary file, then a
//! rename). Nothing allocated: the list is fixed storage.

const std = @import("std");
const log = std.log.scoped(.swala);

/// Most entries kept.
pub const max = 10;
/// The file's name in the state folder.
pub const file_name = "recent.txt";
/// Most bytes read from it: `max` lines of the longest paths, and room.
const max_file = max * (std.fs.max_path_bytes + 8) + 1024;

pub const Kind = enum { file, folder };

pub const Entry = struct {
    kind: Kind,
    len: u16,
    buf: [std.fs.max_path_bytes]u8,

    pub fn path(e: *const Entry) []const u8 {
        return e.buf[0..e.len];
    }
};

pub const Recent = struct {
    entries: [max]Entry = undefined,
    len: usize = 0,
    /// Changed since last saved.
    changed: bool = false,

    pub fn items(r: *const Recent) []const Entry {
        return r.entries[0..r.len];
    }

    /// Puts `path` (absolute, one line) first, moving it up if it's
    /// there already, the oldest dropped past `max`. Others are left out.
    pub fn add(r: *Recent, kind: Kind, path: []const u8) void {
        if (!usable(path)) return;
        r.remove(path);
        if (r.len == max) r.len -= 1;
        std.mem.copyBackwards(Entry, r.entries[1 .. r.len + 1], r.entries[0..r.len]);
        r.entries[0].kind = kind;
        r.entries[0].len = @intCast(path.len);
        @memcpy(r.entries[0].buf[0..path.len], path);
        r.len += 1;
        r.changed = true;
    }

    /// Takes `path` out, if it's there.
    pub fn remove(r: *Recent, path: []const u8) void {
        for (r.entries[0..r.len], 0..) |*e, i| if (std.mem.eql(u8, e.path(), path)) {
            std.mem.copyForwards(Entry, r.entries[i .. r.len - 1], r.entries[i + 1 .. r.len]);
            r.len -= 1;
            r.changed = true;
            return;
        };
    }

    /// The list `text` holds, in order; lines that aren't `file /path`
    /// or `folder /path` left out, as are those past `max`.
    pub fn parse(text: []const u8) Recent {
        var r: Recent = .{};
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (r.len == max) break;
            const kind: Kind, const rest = if (std.mem.startsWith(u8, line, "file "))
                .{ .file, line[5..] }
            else if (std.mem.startsWith(u8, line, "folder "))
                .{ .folder, line[7..] }
            else
                continue;
            if (!usable(rest) or r.find(rest)) continue;
            r.entries[r.len].kind = kind;
            r.entries[r.len].len = @intCast(rest.len);
            @memcpy(r.entries[r.len].buf[0..rest.len], rest);
            r.len += 1;
        }
        return r;
    }

    fn find(r: *const Recent, path: []const u8) bool {
        for (r.items()) |*e| if (std.mem.eql(u8, e.path(), path)) return true;
        return false;
    }

    pub fn write(r: *const Recent, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (r.items()) |*e| try w.print("{t} {s}\n", .{ e.kind, e.path() });
    }

    /// The list kept in `dir`, those gone since left out; empty when
    /// there's none or it can't be read.
    pub fn load(io: std.Io, dir: std.Io.Dir) Recent {
        var buf: [max_file]u8 = undefined;
        const text = dir.readFile(io, file_name, &buf) catch |e| {
            if (e != error.FileNotFound) log.info("{s}: {t}; no recent files", .{ file_name, e });
            return .{};
        };
        var r = parse(text);
        var i: usize = 0;
        while (i < r.len) {
            std.Io.Dir.cwd().access(io, r.entries[i].path(), .{}) catch {
                r.remove(r.entries[i].path());
                continue;
            };
            i += 1;
        }
        r.changed = false;
        return r;
    }

    /// Writes the list to `dir` (a temporary file renamed over the old).
    pub fn save(r: *Recent, io: std.Io, dir: std.Io.Dir) void {
        var buf: [max_file]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        r.write(&w) catch unreachable; // `max_file` holds `max` of the longest
        const tmp = file_name ++ ".new";
        dir.writeFile(io, .{ .sub_path = tmp, .data = w.buffered() }) catch |e| {
            log.warn("{s}: {t}; recent files not kept", .{ file_name, e });
            return;
        };
        dir.rename(tmp, dir, file_name, io) catch |e| {
            log.warn("{s}: {t}; recent files not kept", .{ file_name, e });
            return;
        };
        r.changed = false;
    }
};

/// An absolute path on one line that fits.
fn usable(path: []const u8) bool {
    return path.len > 1 and path.len <= std.fs.max_path_bytes and std.fs.path.isAbsolute(path) and
        std.mem.indexOfAny(u8, path, "\n\r\x00") == null;
}

const testing = std.testing;

test "add: most recent first, moved up when opened again, at most max" {
    var r: Recent = .{};
    r.add(.file, "/a");
    r.add(.folder, "/p");
    r.add(.file, "/a");
    try testing.expectEqualStrings("/a", r.items()[0].path());
    try testing.expectEqual(.folder, r.items()[1].kind);
    try testing.expectEqual(2, r.len);
    var name: [8]u8 = undefined;
    for (0..12) |i| r.add(.file, try std.fmt.bufPrint(&name, "/f{d}", .{i}));
    try testing.expectEqual(max, r.len);
    try testing.expectEqualStrings("/f11", r.items()[0].path());
    try testing.expectEqualStrings("/f2", r.items()[max - 1].path());
    r.add(.file, "relative"); // left out
    r.add(.file, "/two\nlines");
    try testing.expectEqualStrings("/f11", r.items()[0].path());
}

test "parse: what write wrote; malformed lines, duplicates and those past max left out" {
    var r: Recent = .{};
    r.add(.folder, "/code/app");
    r.add(.file, "/code/app/main.zig");
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try r.write(&w);
    try testing.expectEqualStrings("file /code/app/main.zig\nfolder /code/app\n", w.buffered());
    const back = Recent.parse(w.buffered());
    try testing.expectEqual(2, back.len);
    try testing.expectEqual(.folder, back.items()[1].kind);
    try testing.expectEqualStrings("/code/app", back.items()[1].path());
    const odd = Recent.parse("file relative\nfolder\nbogus /x\nfile /a\r\nfile /b\nfile /b\n\x00\xff\nfile /c");
    try testing.expectEqual(2, odd.len); // "/a\r" left out, "/b" once
    try testing.expectEqualStrings("/b", odd.items()[0].path());
    try testing.expectEqualStrings("/c", odd.items()[1].path());
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..20) |i| try many.print(testing.allocator, "file /f{d}\n", .{i});
    try testing.expectEqual(max, Recent.parse(many.items).len);
}

test "save and load: kept across runs, paths gone since left out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "" });
    var p: [2][std.fs.max_path_bytes]u8 = undefined;
    var r: Recent = .{};
    r.add(.file, try std.fmt.bufPrint(&p[0], "{s}/gone.txt", .{root}));
    r.add(.file, try std.fmt.bufPrint(&p[1], "{s}/kept.txt", .{root}));
    r.add(.folder, root);
    r.save(io, tmp.dir);
    try testing.expect(!r.changed);
    const back = Recent.load(io, tmp.dir);
    try testing.expectEqual(2, back.len);
    try testing.expectEqualStrings(root, back.items()[0].path());
    try testing.expectEqualStrings(p[1][0 .. root.len + 9], back.items()[1].path());
    // None kept yet: empty.
    var none = testing.tmpDir(.{});
    defer none.cleanup();
    try testing.expectEqual(0, Recent.load(io, none.dir).len);
}
