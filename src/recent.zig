// SPDX-License-Identifier: MIT

//! The files and folders opened lately (#122), for the Welcome tab:
//! the last `max`, most recent first, kept in swala's state folder
//! (`$XDG_STATE_HOME/swala`, else `~/.local/state/swala`) as
//! `recent.txt`, one per line: `file /abs/path` or `folder /abs/path`,
//! and `closed` first when Close Folder left none open (#636).
//! Read at start (lines that aren't one of those, and paths gone since,
//! left out), written whole on each change (a temporary file, then a
//! rename). Nothing allocated: the list is fixed storage.
//!
//! A file inside the folder open isn't listed: the folder stands for it,
//! as VS Code, Zed and Sublime list a workspace and not its files (#265,
//! `View.noteRecent`). A file inside a listed folder is left out when the
//! list is read, so lists written before that clean themselves.

const std = @import("std");
const builtin = @import("builtin");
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
    /// Close Folder left no folder open (#636): swala started with no
    /// arguments brings none back, until a folder is opened again.
    closed: bool = false,

    /// Close Folder (#636): no folder is brought back at the next start.
    pub fn close(r: *Recent) void {
        if (r.closed) return;
        r.closed = true;
        r.changed = true;
    }

    pub fn items(r: *const Recent) []const Entry {
        return r.entries[0..r.len];
    }

    /// Puts `path` (absolute, one line) first, moving it up if it's
    /// there already, the oldest dropped past `max`. Others are left out.
    /// A folder takes out the files listed inside it or any folder listed
    /// (#265), as reading the list back would.
    pub fn add(r: *Recent, kind: Kind, path: []const u8) void {
        if (!usable(path)) return;
        if (kind == .folder) r.closed = false;
        r.remove(path);
        // A folder's files go first: they may make room for it, and
        // the oldest is dropped only if they don't.
        if (kind == .folder) {
            r.dropInside(path);
            r.dropInsideFolders();
        }
        if (r.len == max) r.len -= 1;
        std.mem.copyBackwards(Entry, r.entries[1 .. r.len + 1], r.entries[0..r.len]);
        r.entries[0].kind = kind;
        r.entries[0].len = @intCast(path.len);
        @memcpy(r.entries[0].buf[0..path.len], path);
        r.len += 1;
        r.changed = true;
    }

    /// Takes out the files listed inside `folder`.
    fn dropInside(r: *Recent, folder: []const u8) void {
        var i: usize = 0;
        while (i < r.len) {
            const e = &r.entries[i];
            if (e.kind == .file and inside(folder, e.path())) {
                std.mem.copyForwards(Entry, r.entries[i .. r.len - 1], r.entries[i + 1 .. r.len]);
                r.len -= 1;
                r.changed = true;
            } else i += 1;
        }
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
            if (std.mem.eql(u8, line, "closed")) {
                r.closed = true;
                continue;
            }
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
        r.dropInsideFolders();
        return r;
    }

    /// Takes out the files inside a folder the list holds (#265): the
    /// folder stands for them, as a list swala wrote before 0.5 may not
    /// have it.
    fn dropInsideFolders(r: *Recent) void {
        var i: usize = 0;
        while (i < r.len) {
            const e = &r.entries[i];
            const covered = e.kind == .file and for (r.items()) |*f| {
                if (f.kind == .folder and inside(f.path(), e.path())) break true;
            } else false;
            if (covered) {
                std.mem.copyForwards(Entry, r.entries[i .. r.len - 1], r.entries[i + 1 .. r.len]);
                r.len -= 1;
            } else i += 1;
        }
    }

    fn find(r: *const Recent, path: []const u8) bool {
        for (r.items()) |*e| if (std.mem.eql(u8, e.path(), path)) return true;
        return false;
    }

    pub fn write(r: *const Recent, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.closed) try w.writeAll("closed\n");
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

/// Whether `path` is inside `folder` (both absolute and real, as kept):
/// below it by whole names, not `folder` itself, and not a sibling whose
/// name only starts the same (`/code/app2` isn't in `/code/app`).
/// On Windows names are compared in any ASCII case, as the system
/// does (`c:\p` is `C:\p`, #670).
pub fn inside(folder: []const u8, path: []const u8) bool {
    return insideOn(builtin.os.tag, folder, path);
}

/// `inside` as on `os`.
pub fn insideOn(os: std.Target.Os.Tag, folder: []const u8, path: []const u8) bool {
    if (folder.len == 0 or path.len <= folder.len) return false;
    const start = path[0..folder.len];
    if (!(if (os == .windows) std.ascii.eqlIgnoreCase(start, folder) else std.mem.eql(u8, start, folder))) return false;
    const sep = struct {
        fn of(o: std.Target.Os.Tag, c: u8) bool {
            return c == '/' or (o == .windows and c == '\\');
        }
    }.of;
    return sep(os, folder[folder.len - 1]) or sep(os, path[folder.len]);
}

test "#670 review: inside, in any case on Windows only" {
    try std.testing.expect(insideOn(.windows, "C:\\p", "c:\\p\\s.json"));
    try std.testing.expect(!insideOn(.linux, "/P", "/p/s.json"));
    try std.testing.expect(insideOn(.linux, "/p", "/p/s.json"));
    try std.testing.expect(!insideOn(.windows, "C:\\p", "C:\\p2\\s.json"));
    try std.testing.expect(!insideOn(.windows, "C:\\p", "C:\\p"));
}

/// An absolute path on one line that fits.
// ponytail: `/` itself isn't usable (len > 1), so with `/` as the project
// nothing is listed (every file is inside it, the folder refused); accept
// `/` for folders if anyone opens the whole disk as a project.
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
    r.add(.file, "/code/notes.md");
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try r.write(&w);
    try testing.expectEqualStrings("file /code/notes.md\nfolder /code/app\n", w.buffered());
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
    try tmp.dir.createDirPath(io, "app");
    var p: [3][std.fs.max_path_bytes]u8 = undefined;
    var r: Recent = .{};
    r.add(.file, try std.fmt.bufPrint(&p[0], "{s}/gone.txt", .{root}));
    r.add(.file, try std.fmt.bufPrint(&p[1], "{s}/kept.txt", .{root}));
    const app = try std.fmt.bufPrint(&p[2], "{s}/app", .{root});
    r.add(.folder, app);
    r.save(io, tmp.dir);
    try testing.expect(!r.changed);
    const back = Recent.load(io, tmp.dir);
    try testing.expectEqual(2, back.len);
    try testing.expectEqualStrings(app, back.items()[0].path());
    try testing.expectEqualStrings(p[1][0 .. root.len + 9], back.items()[1].path());
    // None kept yet: empty.
    var none = testing.tmpDir(.{});
    defer none.cleanup();
    try testing.expectEqual(0, Recent.load(io, none.dir).len);
}

test "inside (#265): a folder's own files and folders, not a sibling sharing its name's start" {
    try testing.expect(inside("/code/app", "/code/app/main.zig"));
    try testing.expect(inside("/code/app", "/code/app/src/a/b.zig"));
    try testing.expect(!inside("/code/app", "/code/app2/main.zig"));
    try testing.expect(!inside("/code/app", "/code/app"));
    try testing.expect(!inside("/code/app", "/code/ap"));
    try testing.expect(inside("/", "/etc/hosts"));
    try testing.expect(inside("/code/app/", "/code/app/main.zig"));
    try testing.expect(!inside("", "/code/app/main.zig")); // no folder: nothing in it, no index past its end
    // Windows' real paths are written with backslashes.
    if (@import("builtin").os.tag == .windows) {
        try testing.expect(inside("C:\\code\\app", "C:\\code\\app\\main.zig"));
        try testing.expect(!inside("C:\\code\\app", "C:\\code\\app2\\main.zig"));
    }
}

test "add (#265): a folder opened takes out the files listed inside it, as the next start would" {
    var r: Recent = .{};
    r.add(.file, "/code/app/x.zig");
    r.add(.file, "/code/notes.md");
    r.add(.folder, "/code/app");
    try testing.expectEqual(2, r.len);
    try testing.expectEqualStrings("/code/app", r.items()[0].path());
    try testing.expectEqualStrings("/code/notes.md", r.items()[1].path());
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try r.write(&w);
    try testing.expectEqual(r.len, Recent.parse(w.buffered()).len);
}

test "parse (#265): a file inside a listed folder left out, as a list the old swala wrote is read" {
    const r = Recent.parse("file /code/app/a.zig\nfile /code/app/src/b.zig\nfolder /code/app\nfile /code/app2/c.zig\nfile /notes.md\nfolder /code/other\n");
    try testing.expectEqual(4, r.len);
    try testing.expectEqualStrings("/code/app", r.items()[0].path());
    try testing.expectEqualStrings("/code/app2/c.zig", r.items()[1].path());
    try testing.expectEqualStrings("/notes.md", r.items()[2].path());
    try testing.expectEqualStrings("/code/other", r.items()[3].path());
}

test "add (#298 review): a folder's files make room before the oldest is dropped" {
    var r: Recent = .{};
    r.add(.folder, "/Z");
    r.add(.file, "/A/f");
    var buf: [16]u8 = undefined;
    for (0..max - 2) |i| r.add(.file, std.fmt.bufPrint(&buf, "/o{d}", .{i}) catch unreachable);
    try std.testing.expectEqual(max, r.len);
    r.add(.folder, "/A");
    try std.testing.expectEqual(max, r.len);
    try std.testing.expectEqualStrings("/Z", r.items()[max - 1].path());
}

test "recent (#332 review): adding a folder also takes out files inside folders listed already, before the oldest is dropped" {
    var r: Recent = .{};
    r.add(.folder, "/Z");
    for ([_][]const u8{ "/f1", "/f2", "/f3", "/f4", "/f5", "/f6" }) |p| r.add(.file, p);
    r.add(.folder, "/A");
    // Listed while another folder was open: inside /A all the same.
    r.add(.file, "/A/f");
    try testing.expectEqual(9, r.len);
    r.add(.folder, "/C");
    r.add(.folder, "/D");
    try testing.expect(!r.find("/A/f"));
    try testing.expect(r.find("/Z"));
}

test "closed (#636): Close Folder's mark kept in the list, written first; a folder opened takes it away" {
    var r: Recent = .parse("closed\nfolder /srv/a\n");
    try std.testing.expect(r.closed);
    try std.testing.expectEqual(1, r.len);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try r.write(&w);
    try std.testing.expectEqualStrings("closed\nfolder /srv/a\n", w.buffered());
    r.add(.folder, "/srv/b");
    try std.testing.expect(!r.closed);
    r.add(.file, "/srv/c.txt");
    r.close();
    try std.testing.expect(r.closed and r.changed);
}
