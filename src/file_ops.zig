// SPDX-License-Identifier: MIT

//! What the explorer's menu does to files and folders (#531), headless:
//! rename, move, copy and the trash, on paths inside the folder open
//! (relative to it, as `explorer.zig`'s), never through a link on the
//! way, never `.git` or under it. The trash is the user's home trash as
//! the FreeDesktop.org Trash specification says
//! (https://specifications.freedesktop.org/trash-spec/latest/): the item
//! renamed into `$XDG_DATA_HOME/Trash/files/`, a `.trashinfo` written
//! first beside it in `info/`.
// ponytail: only the home trash; a file on another disk is refused
// (`CrossDevice`) where the spec would use that disk's `$topdir/.Trash`.
// ponytail: checked, then done: a link put on the way in between is
// followed (as `Explorer.make`); openat with O_NOFOLLOW per part when
// that matters.

const std = @import("std");
const Io = std.Io;

pub const Error = error{
    OutOfMemory,
    /// Not a path inside the folder: empty, absolute, `..`.
    Outside,
    /// `.git`, or under it.
    Git,
    /// A folder on the way is a link.
    Link,
    /// The name is taken where it would go.
    Exists,
    /// It isn't there.
    NotFound,
    /// A folder into itself, or under itself.
    IntoItself,
    /// The trash is on another disk.
    CrossDevice,
    /// The name can't be used (`refusal` says why).
    BadName,
    /// Anything else the system refused.
    Failed,
};

/// Why `name` can't be a file's or folder's own name, in words; null
/// when it can.
pub fn refusal(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "Type a name.";
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return "A name can't have a slash, a backslash or a NUL.";
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return "A name can't be . or ..";
    if (@import("acp/fs.zig").guarded(name) != null) return "A name can't be .git or .swala (in any case).";
    return null;
}

/// Checks `rel`: inside the folder, not `.git` or under it, no link on
/// the way (the last part may be a link: it's what's acted on). Errors
/// `NotFound` when it isn't there.
pub fn check(io: Io, root: Io.Dir, rel: []const u8) Error!void {
    if (rel.len == 0 or std.fs.path.isAbsolute(rel)) return error.Outside;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.Outside;
        // swala's own folders, in any spelling a disk may fold to them.
        if (@import("acp/fs.zig").guarded(part) != null) return error.Git;
    }
    var end: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel, end, '/')) |slash| : (end = slash + 1) {
        const st = root.statFile(io, rel[0..slash], .{ .follow_symlinks = false }) catch |e| return switch (e) {
            error.FileNotFound, error.NotDir => error.NotFound,
            else => error.Failed,
        };
        if (st.kind == .sym_link) return error.Link;
    }
    _ = root.statFile(io, rel, .{ .follow_symlinks = false }) catch |e| return switch (e) {
        error.FileNotFound, error.NotDir => error.NotFound,
        else => error.Failed,
    };
}

/// Checks a folder `rel` things go into: the root (empty) or as `check`.
fn checkFolder(io: Io, root: Io.Dir, rel: []const u8) Error!void {
    if (rel.len == 0) return;
    try check(io, root, rel);
    const st = root.statFile(io, rel, .{ .follow_symlinks = false }) catch return error.Failed;
    if (st.kind != .directory) return error.Failed;
}

fn exists(io: Io, root: Io.Dir, rel: []const u8) Error!bool {
    _ = root.statFile(io, rel, .{ .follow_symlinks = false }) catch |e| return switch (e) {
        error.FileNotFound => false,
        else => error.Failed,
    };
    return true;
}

fn join(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    return if (dir.len == 0) gpa.dupe(u8, name) else std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
}

/// The folder holding `rel` ("" for the root).
pub fn parentOf(rel: []const u8) []const u8 {
    return std.fs.path.dirname(rel) orelse "";
}

/// `into` is the folder `rel` or under it: by name, or by the folders
/// themselves (#556 review: a disk that ignores case spells `src` as
/// `SRC`).
// ponytail: inodes alone, not the device too (std's Stat has none); a
// folder in the project on another disk with the same inode would count.
fn intoItself(io: Io, root: Io.Dir, rel: []const u8, into: []const u8) bool {
    if (std.mem.eql(u8, into, rel) or (std.mem.startsWith(u8, into, rel) and into.len > rel.len and into[rel.len] == '/')) return true;
    const from = root.statFile(io, rel, .{ .follow_symlinks = false }) catch return false;
    if (from.kind != .directory) return false;
    var at = into;
    while (true) {
        const st = root.statFile(io, if (at.len == 0) "." else at, .{ .follow_symlinks = false }) catch return false;
        if (st.inode == from.inode) return true;
        if (at.len == 0) return false;
        at = parentOf(at);
    }
}

/// Renames `rel` to `name` in its folder; the new path, owned by `gpa`.
pub fn rename(gpa: std.mem.Allocator, io: Io, root: Io.Dir, rel: []const u8, name: []const u8) Error![]u8 {
    if (refusal(name) != null) return error.BadName;
    try check(io, root, rel);
    const to = try join(gpa, parentOf(rel), name);
    errdefer gpa.free(to);
    if (std.mem.eql(u8, to, rel)) return to;
    // Only its case changed on a disk that folds case: the same file,
    // by inode. Two files on one that doesn't: taken.
    if (try exists(io, root, to)) {
        const a = root.statFile(io, rel, .{ .follow_symlinks = false }) catch return error.Failed;
        const b = root.statFile(io, to, .{ .follow_symlinks = false }) catch return error.Failed;
        if (!std.ascii.eqlIgnoreCase(to, rel) or a.inode != b.inode) return error.Exists;
    }
    Io.Dir.rename(root, rel, root, to, io) catch |e| return switch (e) {
        error.FileNotFound => error.NotFound,
        else => error.Failed,
    };
    return to;
}

/// What to do when the name is taken where something goes.
pub const Taken = enum {
    /// Refused: `Exists`.
    refuse,
    /// What's there is trashed first (with `trash`), then it goes in.
    replace,
    /// It goes in under a free name (`freeName`).
    keep_both,
};

/// Where `rel` would go in `into` and whether the name is taken there.
pub fn wouldGo(gpa: std.mem.Allocator, io: Io, root: Io.Dir, rel: []const u8, into: []const u8) Error!struct { path: []u8, taken: bool } {
    const to = try join(gpa, into, std.fs.path.basename(rel));
    errdefer gpa.free(to);
    return .{ .path = to, .taken = try exists(io, root, to) };
}

/// Moves `rel` into the folder `into`; the new path, owned by `gpa`.
/// A folder can't go into itself or under itself; a move to where it
/// is gives its own path back.
pub fn move(gpa: std.mem.Allocator, io: Io, root: Io.Dir, trash_dir: ?Trash, rel: []const u8, into: []const u8, taken: Taken) Error![]u8 {
    try check(io, root, rel);
    try checkFolder(io, root, into);
    if (intoItself(io, root, rel, into)) return error.IntoItself;
    if (std.mem.eql(u8, parentOf(rel), into)) return gpa.dupe(u8, rel);
    const to = try place(gpa, io, root, trash_dir, rel, into, taken);
    errdefer gpa.free(to);
    Io.Dir.rename(root, rel, root, to, io) catch |e| return switch (e) {
        error.FileNotFound => error.NotFound,
        else => error.Failed,
    };
    return to;
}

/// Copies `rel` (a file, a link as a link, or a folder and all under it)
/// into the folder `into`; the copy's path, owned by `gpa`. A copy into
/// its own folder takes a free name (`keep_both`) whatever `taken`
/// says. A copy that fails partway leaves what it copied, said by the
/// caller.
pub fn copy(gpa: std.mem.Allocator, io: Io, root: Io.Dir, trash_dir: ?Trash, rel: []const u8, into: []const u8, taken_in: Taken) Error![]u8 {
    try check(io, root, rel);
    try checkFolder(io, root, into);
    if (intoItself(io, root, rel, into)) return error.IntoItself;
    const taken: Taken = if (std.mem.eql(u8, parentOf(rel), into)) .keep_both else taken_in;
    const to = try place(gpa, io, root, trash_dir, rel, into, taken);
    errdefer gpa.free(to);
    try copyTree(io, root, rel, root, to);
    return to;
}

/// Copies `name` from the folder `src` (outside the folder open: a drop
/// from another app, #542) into `into`; the copy's path, owned by
/// `gpa`. As `copy`: a link as a link, a folder whole, a name taken by
/// `taken`; a copy that fails partway leaves what it copied. The caller
/// refuses a folder that holds `into` (it would copy into itself).
// ponytail: a relative link keeps its target as written, so from
// another folder it may point elsewhere; resolving or refusing links
// from outside when that matters. The copy runs on the caller's thread,
// unbounded: a worker with progress and Cancel for big folders.
pub fn copyFrom(gpa: std.mem.Allocator, io: Io, root: Io.Dir, trash_dir: ?Trash, src: Io.Dir, name: []const u8, into: []const u8, taken: Taken) Error![]u8 {
    if (refusal(name) != null) return if (@import("acp/fs.zig").guarded(name) != null) error.Git else error.BadName;
    try checkFolder(io, root, into);
    // A file, a link or a folder: not a pipe or a device, which would
    // block or never end.
    const st = src.statFile(io, name, .{ .follow_symlinks = false }) catch return error.NotFound;
    switch (st.kind) {
        .file, .sym_link, .directory => {},
        else => return error.Failed,
    }
    const to = try place(gpa, io, root, trash_dir, name, into, taken);
    errdefer gpa.free(to);
    try copyTree(io, src, name, root, to);
    return to;
}

/// Where `rel` goes in `into` after `taken` is applied.
fn place(gpa: std.mem.Allocator, io: Io, root: Io.Dir, trash_dir: ?Trash, rel: []const u8, into: []const u8, taken: Taken) Error![]u8 {
    const w = try wouldGo(gpa, io, root, rel, into);
    if (!w.taken) return w.path;
    switch (taken) {
        .refuse => {
            gpa.free(w.path);
            return error.Exists;
        },
        .replace => {
            errdefer gpa.free(w.path);
            const t = trash_dir orelse return error.Exists;
            try t.put(gpa, io, root, w.path);
            return w.path;
        },
        .keep_both => {
            gpa.free(w.path);
            return freeName(gpa, io, root, into, std.fs.path.basename(rel));
        },
    }
}

/// A name not taken in `dir` for a copy of `name`: "a copy.txt", then
/// "a copy 2.txt" …; its path, owned by `gpa`.
pub fn freeName(gpa: std.mem.Allocator, io: Io, root: Io.Dir, dir: []const u8, name: []const u8) Error![]u8 {
    // A leading dot isn't an extension (".env copy").
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const cut = if (dot) |d| (if (d == 0) name.len else d) else name.len;
    var n: usize = 1;
    while (n < 10_000) : (n += 1) {
        const candidate = if (n == 1)
            try std.fmt.allocPrint(gpa, "{s} copy{s}", .{ name[0..cut], name[cut..] })
        else
            try std.fmt.allocPrint(gpa, "{s} copy {d}{s}", .{ name[0..cut], n, name[cut..] });
        defer gpa.free(candidate);
        const path = try join(gpa, dir, candidate);
        if (!try exists(io, root, path)) return path;
        gpa.free(path);
    }
    return error.Exists;
}

/// `from` in `src` copied to `to` in `root` whole: links as links, a
/// folder with its permissions, pipes and devices left out.
pub fn copyTree(io: Io, src: Io.Dir, from: []const u8, root: Io.Dir, to: []const u8) Error!void {
    const st = src.statFile(io, from, .{ .follow_symlinks = false }) catch return error.Failed;
    switch (st.kind) {
        .sym_link => {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const n = src.readLink(io, from, &buf) catch return error.Failed;
            root.symLink(io, buf[0..n], to, .{}) catch |e| return switch (e) {
                error.PathAlreadyExists => error.Exists,
                else => error.Failed,
            };
        },
        .directory => {
            root.createDir(io, to, st.permissions) catch |e| return switch (e) {
                error.PathAlreadyExists => error.Exists,
                else => error.Failed,
            };
            var dir = src.openDir(io, from, .{ .iterate = true }) catch return error.Failed;
            defer dir.close(io);
            var it = dir.iterate();
            var a_buf: [std.fs.max_path_bytes]u8 = undefined;
            var b_buf: [std.fs.max_path_bytes]u8 = undefined;
            while (it.next(io) catch return error.Failed) |e| {
                const a = std.fmt.bufPrint(&a_buf, "{s}/{s}", .{ from, e.name }) catch return error.Failed;
                const b = std.fmt.bufPrint(&b_buf, "{s}/{s}", .{ to, e.name }) catch return error.Failed;
                try copyTree(io, src, a, root, b);
            }
        },
        .file => {
            if (try exists(io, root, to)) return error.Exists;
            Io.Dir.copyFile(src, from, root, to, io, .{}) catch return error.Failed;
        },
        // Pipes, sockets, devices: left out (they'd block or never end).
        else => {},
    }
}

/// The user's home trash (`$XDG_DATA_HOME/Trash`).
pub const Trash = struct {
    /// `$XDG_DATA_HOME`, else `$HOME/.local/share`: absolute.
    data_home: []const u8,
    /// Seconds since the epoch, and the local zone in minutes east of
    /// UTC, for `DeletionDate`.
    now_s: i64,
    zone_min: i16 = 0,

    /// Whether this system's trash is FreeDesktop's (Linux and the BSDs'
    /// desktops). Elsewhere Delete is off.
    // ponytail: no Recycle Bin (Windows) or ~/.Trash (macOS) yet.
    pub const here = switch (@import("builtin").os.tag) {
        .linux, .freebsd, .openbsd, .netbsd, .dragonfly => true,
        else => false,
    };

    /// From an environment; null when no absolute data folder is known.
    pub fn of(buf: []u8, env: *const std.process.Environ.Map, now_s: i64, zone_min: i16) ?Trash {
        if (env.get("XDG_DATA_HOME")) |d| if (std.fs.path.isAbsolute(d)) return .{ .data_home = d, .now_s = now_s, .zone_min = zone_min };
        const home = env.get("HOME") orelse return null;
        if (!std.fs.path.isAbsolute(home)) return null;
        const d = std.fmt.bufPrint(buf, "{s}/.local/share", .{home}) catch return null;
        return .{ .data_home = d, .now_s = now_s, .zone_min = zone_min };
    }

    /// Puts `rel` (under `root`) in the trash: its `.trashinfo` written
    /// first (exclusively), then it renamed into `files/` under the same
    /// name; a name taken there gets ".2", ".3" … A failure takes the
    /// info back.
    pub fn put(t: Trash, gpa: std.mem.Allocator, io: Io, root: Io.Dir, rel: []const u8) Error!void {
        try check(io, root, rel);
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = root.realPath(io, &abs_buf) catch return error.Failed;
        const abs = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ abs_buf[0..n], rel });
        defer gpa.free(abs);
        const trash_path = try std.fmt.allocPrint(gpa, "{s}/Trash", .{t.data_home});
        defer gpa.free(trash_path);
        var trash = Io.Dir.cwd().createDirPathOpen(io, trash_path, .{}) catch return error.Failed;
        defer trash.close(io);
        trash.createDirPath(io, "files") catch return error.Failed;
        trash.createDirPath(io, "info") catch return error.Failed;
        const base = std.fs.path.basename(rel);
        var k: usize = 1;
        while (k < 10_000) : (k += 1) {
            const name = if (k == 1) try gpa.dupe(u8, base) else try std.fmt.allocPrint(gpa, "{s}.{d}", .{ base, k });
            defer gpa.free(name);
            const info_name = try std.fmt.allocPrint(gpa, "info/{s}.trashinfo", .{name});
            defer gpa.free(info_name);
            const file_name = try std.fmt.allocPrint(gpa, "files/{s}", .{name});
            defer gpa.free(file_name);
            if (try exists(io, trash, file_name)) continue;
            const info = trash.createFile(io, info_name, .{ .exclusive = true }) catch |e| switch (e) {
                error.PathAlreadyExists => continue,
                else => return error.Failed,
            };
            {
                defer info.close(io);
                const text = try t.infoText(gpa, abs);
                defer gpa.free(text);
                info.writeStreamingAll(io, text) catch {
                    trash.deleteFile(io, info_name) catch {};
                    return error.Failed;
                };
            }
            Io.Dir.rename(root, rel, trash, file_name, io) catch |e| {
                trash.deleteFile(io, info_name) catch {};
                return switch (e) {
                    error.CrossDevice => error.CrossDevice,
                    error.FileNotFound => error.NotFound,
                    else => error.Failed,
                };
            };
            return;
        }
        return error.Exists;
    }

    /// A `.trashinfo`: the path percent-encoded as a URL's (RFC 2396),
    /// the local date and time.
    pub fn infoText(t: Trash, gpa: std.mem.Allocator, abs: []const u8) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "[Trash Info]\nPath=");
        for (abs) |c| {
            if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-_.!~*'()", c) != null) {
                try out.append(gpa, c);
            } else try out.print(gpa, "%{X:0>2}", .{c});
        }
        const local: u64 = @intCast(@max(0, t.now_s + @as(i64, t.zone_min) * 60));
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = local };
        const day = epoch.getEpochDay().calculateYearDay();
        const md = day.calculateMonthDay();
        const ds = epoch.getDaySeconds();
        try out.print(gpa, "\nDeletionDate={d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}\n", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() });
        return out.toOwnedSlice(gpa);
    }
};

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: Io.Dir,
    data_buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        try tmp.dir.createDirPath(io, "proj/src/deep");
        try tmp.dir.createDirPath(io, "proj/docs");
        try tmp.dir.createDirPath(io, "proj/.git");
        try tmp.dir.createDirPath(io, "data");
        try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/a.zig", .data = "a" });
        try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/deep/b.zig", .data = "b" });
        try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/a.zig", .data = "other a" });
        try tmp.dir.writeFile(io, .{ .sub_path = "proj/.git/HEAD", .data = "x" });
        try tmp.dir.symLink(io, "../src", "proj/docs/via", .{});
        return .{ .tmp = tmp, .root = try tmp.dir.openDir(io, "proj", .{}) };
    }

    fn deinit(x: *Fixture) void {
        x.root.close(testing.io);
        x.tmp.cleanup();
    }

    fn read(x: *Fixture, rel: []const u8) ![]u8 {
        return x.root.readFileAlloc(testing.io, rel, testing.allocator, .limited(1 << 16));
    }

    fn trash(x: *Fixture) !Trash {
        var abs: [std.fs.max_path_bytes]u8 = undefined;
        const n = try x.tmp.dir.realPath(testing.io, &abs);
        // 2026-12-26T10:20:30 UTC, three hours east.
        return .{ .data_home = try std.fmt.bufPrint(&x.data_buf, "{s}/data", .{abs[0..n]}), .now_s = 1798280430, .zone_min = 180 };
    }
};

test "file ops (#531): paths outside the folder, .git and links on the way refused" {
    var x = try Fixture.init();
    defer x.deinit();
    const io = testing.io;
    try check(io, x.root, "src/a.zig");
    try testing.expectError(error.Outside, check(io, x.root, ""));
    try testing.expectError(error.Outside, check(io, x.root, "/etc/passwd"));
    try testing.expectError(error.Outside, check(io, x.root, "src/../../x"));
    try testing.expectError(error.Git, check(io, x.root, ".git"));
    try testing.expectError(error.Git, check(io, x.root, ".git/HEAD"));
    try testing.expectError(error.Link, check(io, x.root, "docs/via/a.zig"));
    try check(io, x.root, "docs/via"); // the link itself
    try testing.expectError(error.NotFound, check(io, x.root, "src/nope.zig"));
}

test "file ops (#531): rename in its folder; a name taken, a bad name refused" {
    var x = try Fixture.init();
    defer x.deinit();
    const gpa = testing.allocator;
    const io = testing.io;
    const to = try rename(gpa, io, x.root, "src/a.zig", "main.zig");
    defer gpa.free(to);
    try testing.expectEqualStrings("src/main.zig", to);
    const got = try x.read("src/main.zig");
    defer gpa.free(got);
    try testing.expectEqualStrings("a", got);
    try testing.expectError(error.Exists, rename(gpa, io, x.root, "src/main.zig", "deep"));
    try testing.expectError(error.BadName, rename(gpa, io, x.root, "src/main.zig", "a/b"));
    try testing.expectError(error.BadName, rename(gpa, io, x.root, "src/main.zig", ".git"));
    try testing.expectError(error.Git, rename(gpa, io, x.root, ".git/HEAD", "x"));
}

test "file ops (#531 review): .git and .swala in any spelling a disk may fold to them refused; a case-only rename onto another file refused" {
    var x = try Fixture.init();
    defer x.deinit();
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ ".GIT", ".git.", ".git ", "git~1", ".swala", ".SWALA", "swala~1" }) |bad| try testing.expect(refusal(bad) != null);
    try x.root.createDirPath(io, ".swala");
    try x.root.writeFile(io, .{ .sub_path = ".swala/config.json", .data = "{}" });
    try x.root.createDirPath(io, ".Git");
    try x.root.writeFile(io, .{ .sub_path = ".Git/HEAD", .data = "x" });
    try testing.expectError(error.Git, check(io, x.root, ".swala/config.json"));
    try testing.expectError(error.Git, check(io, x.root, ".swala"));
    try testing.expectError(error.Git, check(io, x.root, ".Git/HEAD"));
    try testing.expectError(error.Git, move(gpa, io, x.root, null, "src/a.zig", ".swala", .refuse));
    // a.zig and A.zig both there (a disk that keeps case apart): refused.
    // On one that folds case (Windows, macOS) they're one file: skipped.
    const folds = if (x.root.access(io, "src/A.zig", .{})) |_| true else |_| false;
    if (folds) return;
    try x.root.writeFile(io, .{ .sub_path = "src/A.zig", .data = "big A" });
    try testing.expectError(error.Exists, rename(gpa, io, x.root, "src/a.zig", "A.zig"));
    const got = try x.read("src/A.zig");
    defer gpa.free(got);
    try testing.expectEqualStrings("big A", got);
}

test "file ops (#531): move into a folder; into itself refused; a name taken refused, replaced (the old one trashed) or kept both" {
    var x = try Fixture.init();
    defer x.deinit();
    const gpa = testing.allocator;
    const io = testing.io;
    try testing.expectError(error.IntoItself, move(gpa, io, x.root, null, "src", "src/deep", .refuse));
    try testing.expectError(error.IntoItself, move(gpa, io, x.root, null, "src", "src", .refuse));
    try testing.expectError(error.Exists, move(gpa, io, x.root, null, "src/a.zig", "docs", .refuse));
    const kept = try move(gpa, io, x.root, null, "src/a.zig", "docs", .keep_both);
    defer gpa.free(kept);
    try testing.expectEqualStrings("docs/a copy.zig", kept);
    const t = try x.trash();
    const deep = try move(gpa, io, x.root, t, "src/deep", "docs", .refuse);
    defer gpa.free(deep);
    try testing.expectEqualStrings("docs/deep", deep);
    const b = try x.read("docs/deep/b.zig");
    defer gpa.free(b);
    try testing.expectEqualStrings("b", b);
    // Replace: the one there goes to the trash first.
    try x.root.writeFile(io, .{ .sub_path = "src/a.zig", .data = "new a" });
    const replaced = try move(gpa, io, x.root, t, "src/a.zig", "docs", .replace);
    defer gpa.free(replaced);
    const now = try x.read("docs/a.zig");
    defer gpa.free(now);
    try testing.expectEqualStrings("new a", now);
    const old = try x.tmp.dir.readFileAlloc(io, "data/Trash/files/a.zig", gpa, .limited(64));
    defer gpa.free(old);
    try testing.expectEqualStrings("other a", old);
    // Where it is already: its own path.
    const same = try move(gpa, io, x.root, null, "docs/a.zig", "docs", .refuse);
    defer gpa.free(same);
    try testing.expectEqualStrings("docs/a.zig", same);
}

test "file ops (#531): copy a folder with everything under it, a link as a link; into its own folder a free name" {
    var x = try Fixture.init();
    defer x.deinit();
    const gpa = testing.allocator;
    const io = testing.io;
    const c = try copy(gpa, io, x.root, null, "docs", "src", .refuse);
    defer gpa.free(c);
    try testing.expectEqualStrings("src/docs", c);
    const a = try x.read("src/docs/a.zig");
    defer gpa.free(a);
    try testing.expectEqualStrings("other a", a);
    var lb: [64]u8 = undefined;
    const link = lb[0..try x.root.readLink(io, "src/docs/via", &lb)];
    std.mem.replaceScalar(u8, link, '\\', '/'); // Windows gives `..\\src`
    try testing.expectEqualStrings("../src", link);
    const twin = try copy(gpa, io, x.root, null, "src/a.zig", "src", .refuse);
    defer gpa.free(twin);
    try testing.expectEqualStrings("src/a copy.zig", twin);
    const twin2 = try copy(gpa, io, x.root, null, "src/a.zig", "src", .refuse);
    defer gpa.free(twin2);
    try testing.expectEqualStrings("src/a copy 2.zig", twin2);
    try testing.expectError(error.IntoItself, copy(gpa, io, x.root, null, "src", "src/deep", .refuse));
    // A dot file's name isn't an extension.
    try x.root.writeFile(io, .{ .sub_path = ".env", .data = "" });
    const env = try copy(gpa, io, x.root, null, ".env", "", .refuse);
    defer gpa.free(env);
    try testing.expectEqualStrings(".env copy", env);
}

test "file ops (#531): the trash: a .trashinfo with the path encoded and the local time, the item in files/; a second of the same name numbered" {
    if (!Trash.here) return error.SkipZigTest;
    var x = try Fixture.init();
    defer x.deinit();
    const gpa = testing.allocator;
    const io = testing.io;
    const t = try x.trash();
    try x.root.writeFile(io, .{ .sub_path = "src/a b%.zig", .data = "spaced" });
    try t.put(gpa, io, x.root, "src/a b%.zig");
    try testing.expectError(error.NotFound, check(io, x.root, "src/a b%.zig"));
    const info = try x.tmp.dir.readFileAlloc(io, "data/Trash/info/a b%.zig.trashinfo", gpa, .limited(4096));
    defer gpa.free(info);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try x.root.realPath(io, &abs_buf)];
    const want = try std.fmt.allocPrint(gpa, "[Trash Info]\nPath={s}/src/a%20b%25.zig\nDeletionDate=2026-12-26T13:20:30\n", .{abs});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, info);
    try x.root.writeFile(io, .{ .sub_path = "src/a b%.zig", .data = "again" });
    try t.put(gpa, io, x.root, "src/a b%.zig");
    const second = try x.tmp.dir.readFileAlloc(io, "data/Trash/files/a b%.zig.2", gpa, .limited(64));
    defer gpa.free(second);
    try testing.expectEqualStrings("again", second);
    // A folder goes whole; .git never.
    try t.put(gpa, io, x.root, "src/deep");
    try testing.expectError(error.NotFound, check(io, x.root, "src/deep"));
    try testing.expectError(error.Git, t.put(gpa, io, x.root, ".git"));
}

test "file ops (#531): the trash's folder from the environment: XDG_DATA_HOME, else HOME's .local/share; relative ones not taken" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var buf: [256]u8 = undefined;
    try testing.expect(Trash.of(&buf, &env, 0, 0) == null);
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.local/share", Trash.of(&buf, &env, 0, 0).?.data_home);
    try env.put("XDG_DATA_HOME", "rel");
    try testing.expectEqualStrings("/home/u/.local/share", Trash.of(&buf, &env, 0, 0).?.data_home);
    try env.put("XDG_DATA_HOME", "/d");
    try testing.expectEqualStrings("/d", Trash.of(&buf, &env, 0, 0).?.data_home);
}
