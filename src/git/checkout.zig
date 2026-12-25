// SPDX-License-Identifier: MIT

//! The work tree and index moved from one commit's tree to another's
//! (#421), as `git switch` moves them
//! (https://git-scm.com/docs/git-switch,
//! https://git-scm.com/docs/git-read-tree#_two_tree_merge): a path that
//! differs between the two is written as the new tree has it, or
//! deleted; a path that doesn't keeps what's there, local changes and
//! all. Refused, with the paths, when that would lose work: a path to
//! change that has local changes (staged or not), an untracked file or
//! folder where the new tree puts one, an unmerged index, a submodule
//! that differs. Files are written beside their place and renamed over
//! it, so a link there is replaced, never followed; the index through
//! `index.lock` (write.zig), its new entries with no stat data, so git
//! compares their content.
// ponytail: git also goes ahead when the local change already is what
// the new tree has, and merges local changes on request (`--merge`);
// here both are refused. No filters or line-ending conversion
// (`.gitattributes`), as status.zig.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const index = @import("index.zig");
const write = @import("write.zig");
const status_ = @import("status.zig");

const Oid = object.Oid;
const TreeFile = status_.TreeFile;

/// A folder in the way is looked into at most this many entries deep.
pub const max_in_the_way = 10_000;

pub const Error = status_.Error || write.Error || error{Unwritable};

pub const Why = enum {
    /// It has local changes, staged or not.
    changed,
    /// An untracked file or folder is where the new tree puts one.
    in_the_way,
    /// A submodule that differs.
    submodule,
    /// The index has merge stages for it.
    unmerged,
    /// A path no checkout writes (#421): `..`, `.git` in any case, a
    /// backslash, or one under a link or file the tree also has. Only a
    /// crafted tree has these.
    unsafe,
};

pub const Blocked = struct { path: []const u8, why: Why };

pub const Change = struct {
    path: []const u8,
    /// What the old tree has there; null: nothing.
    from: ?TreeFile,
    /// What the new tree has there; null: nothing.
    to: ?TreeFile,
    /// A sparse (skip-worktree) file not in the work tree when planned:
    /// still absent is as planned (#469).
    absent: bool = false,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    /// By path.
    changes: []Change,
    /// By path; the plan can't be applied while any is.
    blocked: []Blocked,
    index_version: u32,
    /// The index as it was read.
    entries: []const index.Entry,

    pub fn deinit(p: *Plan) void {
        p.arena.deinit();
    }
};

/// What moving from `from` (HEAD's commit, null when unborn) to `to`
/// changes, and what it would lose.
pub fn plan(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, from: ?Oid, to: Oid) Error!Plan {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const old = if (from) |f| try status_.commitFiles(a, repo, f) else &.{};
    const new = try status_.commitFiles(a, repo, to);
    const idx = try repo.readIndex(a);
    const entries: []const index.Entry = if (idx) |i| i.entries else &.{};
    var blocked: std.ArrayList(Blocked) = .empty;
    for (entries, 0..) |e, i| if (e.stage != 0 and (i == 0 or !std.mem.eql(u8, entries[i - 1].path, e.path)))
        try blocked.append(a, .{ .path = e.path, .why = .unmerged });
    var changes: std.ArrayList(Change) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len or j < new.len) {
        const order: std.math.Order = if (i == old.len) .gt else if (j == new.len) .lt else std.mem.order(u8, old[i].path, new[j].path);
        switch (order) {
            .lt => {
                try changes.append(a, .{ .path = old[i].path, .from = old[i], .to = null });
                i += 1;
            },
            .gt => {
                try changes.append(a, .{ .path = new[j].path, .from = null, .to = new[j] });
                j += 1;
            },
            .eq => {
                if (old[i].mode != new[j].mode or !std.mem.eql(u8, &old[i].oid, &new[j].oid))
                    try changes.append(a, .{ .path = old[i].path, .from = old[i], .to = new[j] });
                i += 1;
                j += 1;
            },
        }
    }
    const version = if (idx) |x| x.version else 2;
    if (changes.items.len == 0 or blocked.items.len > 0)
        return .{ .arena = arena, .changes = changes.items, .blocked = blocked.items, .index_version = version, .entries = entries };
    // Local changes, against HEAD: the tracked paths only.
    var st = try status_.status(gpa, io, repo, .{ .untracked = false });
    defer st.deinit();
    var local: std.StringHashMapUnmanaged(void) = .empty;
    for (st.entries) |e| try local.put(a, try a.dupe(u8, e.path), {});
    const root = repo.work_tree orelse return error.NoWorkTree;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return error.Unreadable;
    defer dir.close(io);
    // Entries status trusts without looking (assume-unchanged,
    // skip-worktree): their files read and hashed, as git switch does.
    const config = status_.Config.read(gpa, io, repo);
    for (entries) |e| if (e.stage == 0 and (e.assume_valid or e.skip_worktree)) {
        if (differsOnDisk(io, dir, e, config)) try local.put(a, e.path, {});
    };
    // Paths out of the work tree, from either tree: refused before
    // anything else is looked at.
    for (changes.items) |c| {
        const tree = if (c.to != null) new else old;
        if (!safe(c.path, tree)) try blocked.append(a, .{ .path = c.path, .why = .unsafe });
    }
    if (blocked.items.len > 0)
        return .{ .arena = arena, .changes = changes.items, .blocked = blocked.items, .index_version = version, .entries = entries };
    for (changes.items) |*c| if (c.from != null) if (entryAt(entries, c.path)) |e| if (e.skip_worktree) {
        // Only a path that isn't there is absent: a folder that can't be
        // searched says nothing (#469).
        _ = dir.statFile(io, c.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => c.absent = true,
            else => {},
        };
    };
    for (changes.items) |c| {
        if ((c.from != null and isGitlink(c.from.?.mode)) or (c.to != null and isGitlink(c.to.?.mode))) {
            try blocked.append(a, .{ .path = c.path, .why = .submodule });
        } else if (local.contains(c.path)) {
            try blocked.append(a, .{ .path = c.path, .why = .changed });
        } else if (c.from == null and try inTheWay(io, dir, c.path, old, changes.items)) {
            try blocked.append(a, .{ .path = c.path, .why = .in_the_way });
        }
    }
    return .{ .arena = arena, .changes = changes.items, .blocked = blocked.items, .index_version = version, .entries = entries };
}

/// Whether `e`'s file differs from its entry (a skip-worktree file not
/// there doesn't: git leaves those out of the work tree).
fn differsOnDisk(io: std.Io, dir: std.Io.Dir, e: index.Entry, config: status_.Config) bool {
    if (e.skip_worktree) {
        _ = dir.statFile(io, e.path, .{ .follow_symlinks = false }) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => false,
            else => true,
        };
    }
    return status_.changedOnDisk(io, dir, e, config);
}

/// A path a checkout may write or delete: one git would (`index.validPath`),
/// no backslash (a separator on Windows), and no folder above it that's
/// a file or link in the same tree (a link there would take the write
/// elsewhere).
/// `.git` as NTFS and HFS+ also read it is refused on every system, as
/// git does by default (`core.protectNTFS`; `protectHFS` on macOS): a
/// work tree may be shared with one.
fn safe(path: []const u8, tree: []const TreeFile) bool {
    if (!index.validPath(path) or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (ntfsDotGit(part) or hfsDotGit(part)) return false;
    var k: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, k, '/')) |slash| : (k = slash + 1) {
        if (findFile(tree, path[0..slash])) return false;
    }
    return true;
}

/// NTFS's `.git`: `.git` or its short name `git~1`, any case, then only
/// dots and spaces (dropped at a name's end), or `:` (a stream) and
/// anything (git's `is_ntfs_dotgit`).
pub fn ntfsDotGit(part: []const u8) bool {
    const rest = if (part.len >= 4 and std.ascii.eqlIgnoreCase(part[0..4], ".git"))
        part[4..]
    else if (part.len >= 5 and std.ascii.eqlIgnoreCase(part[0..5], "git~1"))
        part[5..]
    else
        return false;
    for (rest) |c| switch (c) {
        '.', ' ' => {},
        ':' => return true,
        else => return false,
    };
    return true;
}

/// HFS+'s `.git`: `.git`, any case, once the code points HFS+ ignores
/// are left out (git's `is_hfs_dotgit`: U+200C–U+200F, U+202A–U+202E,
/// U+206A–U+206F, U+FEFF).
pub fn hfsDotGit(part: []const u8) bool {
    var buf: [4]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < part.len) {
        if (part.len - i >= 3) {
            const a = part[i];
            const b = part[i + 1];
            const c = part[i + 2];
            const ignorable = (a == 0xE2 and b == 0x80 and ((c >= 0x8C and c <= 0x8F) or (c >= 0xAA and c <= 0xAE))) or
                (a == 0xE2 and b == 0x81 and c >= 0xAA and c <= 0xAF) or
                (a == 0xEF and b == 0xBB and c == 0xBF);
            if (ignorable) {
                i += 3;
                continue;
            }
        }
        if (n == buf.len) return false;
        buf[n] = part[i];
        n += 1;
        i += 1;
    }
    return n == 4 and std.ascii.eqlIgnoreCase(buf[0..4], ".git");
}

fn findFile(tree: []const TreeFile, path: []const u8) bool {
    var lo: usize = 0;
    var hi: usize = tree.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, tree[mid].path, path)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return true,
        }
    }
    return false;
}

/// No folder above `path` on disk is a link or file: written or deleted
/// through it, the change would land elsewhere (git's
/// `has_symlink_leading_path`).
fn plainParents(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    var k: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, k, '/')) |slash| : (k = slash + 1) {
        const st = dir.statFile(io, path[0..slash], .{ .follow_symlinks = false }) catch return true; // not there: made as a folder
        if (st.kind != .directory) return false;
    }
    return true;
}

fn isGitlink(mode: u32) bool {
    return mode & 0o170000 == 0o160000;
}

/// Something untracked where `path` goes, or at a folder above it: a
/// file there that isn't the old tree's (to be deleted), or a folder
/// holding more than the old tree's files.
fn inTheWay(io: std.Io, dir: std.Io.Dir, path: []const u8, old: []const TreeFile, changes: []const Change) !bool {
    // The folders above it.
    var k: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, k, '/')) |slash| : (k = slash + 1) {
        const above = path[0..slash];
        const st = dir.statFile(io, above, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) continue;
        if (!removed(above, changes)) return true;
    }
    const st = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .directory) return true;
    // A folder: in the way unless what's in it is all the old tree's,
    // deleted before the file is written.
    var tracked: usize = 0;
    for (old) |f| if (f.path.len > path.len and std.mem.startsWith(u8, f.path, path) and f.path[path.len] == '/') {
        tracked += 1;
    };
    // (An empty one is taken away when the file is written.)
    return (countFiles(io, dir, path) orelse return true) != tracked;
}

/// Whether `path` is deleted by the change (the old tree's, not the
/// new's).
fn removed(path: []const u8, changes: []const Change) bool {
    for (changes) |c| if (std.mem.eql(u8, c.path, path)) return c.from != null and c.to == null;
    return false;
}

/// The files and links under `path`; null past `max_in_the_way`.
fn countFiles(io: std.Io, root: std.Io.Dir, path: []const u8) ?usize {
    var top = root.openDir(io, path, .{ .iterate = true }) catch return null;
    defer top.close(io);
    var walker = top.walk(std.heap.page_allocator) catch return null;
    defer walker.deinit();
    var n: usize = 0;
    var seen: usize = 0;
    while (walker.next(io) catch return null) |e| {
        seen += 1;
        if (seen > max_in_the_way) return null;
        if (e.kind != .directory) n += 1;
    }
    return n;
}

/// The plan carried out: deletions, then writes, then the index. A plan
/// with anything blocked isn't.
/// The stage-0 entry for `path` in `entries` (sorted by path), if any.
fn entryAt(entries: []const index.Entry, path: []const u8) ?index.Entry {
    var lo: usize = 0;
    var hi = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].path, path)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => {
                // Stages sort after each other under one path.
                var i = mid;
                while (i > 0 and std.mem.eql(u8, entries[i - 1].path, path)) i -= 1;
                while (i < entries.len and std.mem.eql(u8, entries[i].path, path)) : (i += 1) if (entries[i].stage == 0) return entries[i];
                return null;
            },
        }
    }
    return null;
}

pub fn apply(io: std.Io, repo: *Repo, p: *const Plan) Error!void {
    std.debug.assert(p.blocked.len == 0);
    const gpa = repo.gpa;
    const root = repo.work_tree orelse return error.NoWorkTree;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return error.Unreadable;
    defer dir.close(io);
    // The index locked first, and still the one planned against: another
    // writer holding it, or one that wrote since, stops this before any
    // file changes.
    var lock = try write.Lock.take(repo);
    defer lock.drop(repo);
    {
        var now = (repo.readIndex(gpa) catch return error.Unreadable) orelse index.Index{ .version = p.index_version, .entries = &.{}, .arena = .init(gpa) };
        defer now.arena.deinit();
        if (now.version != p.index_version or !sameEntries(now.entries, p.entries)) return error.Changed;
    }
    // Every blob the new tree needs read once before anything is deleted:
    // one missing stops it with the work tree untouched.
    for (p.changes) |c| if (c.to) |t| {
        const blob = (try repo.read(gpa, t.oid)) orelse return error.Malformed;
        defer blob.deinit(gpa);
        if (blob.kind != .blob) return error.Malformed;
    };
    // Each path still as the plan saw it, under the lock and before the
    // first write: a file saved since (no index.lock needed for that) or
    // made where a new one goes stops it (#469).
    // ponytail: a save in the moment between this and its write is still
    // lost; a copy of each replaced file kept until the switch is done
    // would bring it back.
    const config = status_.Config.read(gpa, io, repo);
    for (p.changes) |c| {
        if (c.from != null) {
            const e = entryAt(p.entries, c.path) orelse return error.Changed;
            // Sparse and not there when planned, nor now: as planned
            // (git leaves those out of the work tree). Gone since, or
            // there now, is checked.
            if (c.absent) if (dir.statFile(io, c.path, .{ .follow_symlinks = false })) |_| {} else |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return error.Changed,
            };
            if (status_.changedOnDisk(io, dir, e, config)) return error.Changed;
        } else if (dir.statFile(io, c.path, .{ .follow_symlinks = false })) |st| {
            // A folder there is the old tree's, emptied first (the plan
            // checked what's in it).
            if (st.kind != .directory) return error.Changed;
        } else |_| {}
    }
    for (p.changes) |c| if (c.from != null and c.to == null) {
        if (!plainParents(io, dir, c.path)) return error.Unwritable;
        dir.deleteFile(io, c.path) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return error.Unwritable,
        };
        prune(io, dir, c.path);
    };
    // A folder of the old tree's files where a file goes is gone once
    // they are.
    for (p.changes) |c| if (c.to) |t| {
        const blob = (try repo.read(gpa, t.oid)) orelse return error.Malformed;
        defer blob.deinit(gpa);
        if (blob.kind != .blob) return error.Malformed;
        try place(io, dir, c.path, blob.data, t.mode);
    };
    // The index: the changed paths' entries replaced.
    var entries: std.ArrayList(index.Entry) = .empty;
    defer entries.deinit(gpa);
    var k: usize = 0;
    for (p.entries) |e| {
        while (k < p.changes.len and std.mem.order(u8, p.changes[k].path, e.path) == .lt) : (k += 1) {}
        if (k < p.changes.len and std.mem.eql(u8, p.changes[k].path, e.path)) continue;
        try entries.append(gpa, e);
    }
    for (p.changes) |c| if (c.to) |t| try entries.append(gpa, .{
        .ctime_s = 0,
        .ctime_ns = 0,
        .mtime_s = 0,
        .mtime_ns = 0,
        .dev = 0,
        .ino = 0,
        .mode = t.mode,
        .uid = 0,
        .gid = 0,
        .size = 0,
        .oid = t.oid,
        .stage = 0,
        .assume_valid = false,
        .skip_worktree = false,
        .intent_to_add = false,
        .path = c.path,
    });
    std.mem.sort(index.Entry, entries.items, {}, struct {
        fn lt(_: void, x: index.Entry, y: index.Entry) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);
    try lock.commit(repo, p.index_version, entries.items);
}

fn sameEntries(a: []const index.Entry, b: []const index.Entry) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        // Every field the new index carries over: a flag set since (by
        // `git update-index`) isn't lost by writing the old entry back.
        if (!std.mem.eql(u8, x.path, y.path) or !std.mem.eql(u8, &x.oid, &y.oid) or x.mode != y.mode or x.stage != y.stage or
            x.assume_valid != y.assume_valid or x.skip_worktree != y.skip_worktree or x.intent_to_add != y.intent_to_add) return false;
    }
    return true;
}

/// `data` put at `path` as `mode` has it (a file, executable or not, or a
/// link to `data`), through a name of its own renamed over the path.
fn place(io: std.Io, dir: std.Io.Dir, path: []const u8, data: []const u8, mode: u32) Error!void {
    if (!plainParents(io, dir, path)) return error.Unwritable;
    if (std.fs.path.dirname(path)) |d| dir.createDirPath(io, d) catch return error.Unwritable;
    var rand: [8]u8 = undefined;
    io.random(&rand);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    // A short name of its own: the file's name may already be as long
    // as a name can be.
    const tmp = if (std.fs.path.dirname(path)) |d|
        std.fmt.bufPrint(&tmp_buf, "{s}/.swala-{x}", .{ d, rand }) catch return error.Unwritable
    else
        std.fmt.bufPrint(&tmp_buf, ".swala-{x}", .{rand}) catch return error.Unwritable;
    if (mode & 0o170000 == 0o120000) {
        dir.symLink(io, data, tmp, .{}) catch return error.Unwritable;
    } else {
        const perms: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(if (mode & 0o111 != 0) 0o755 else 0o644) else .default_file;
        dir.writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true, .permissions = perms } }) catch {
            dir.deleteFile(io, tmp) catch {};
            return error.Unwritable;
        };
    }
    removeEmptyFolders(io, dir, path); // empty folders in its place
    dir.rename(tmp, dir, path, io) catch {
        dir.deleteFile(io, tmp) catch {};
        return error.Unwritable;
    };
}

/// The folders `path` leaves empty removed, up to the work tree.
/// `path` taken away when it's a folder of empty folders, the deepest
/// first (one with a file in it stays: the plan found it in the way).
fn removeEmptyFolders(io: std.Io, dir: std.Io.Dir, path: []const u8) void {
    // A real folder only, never one through a link (swapped in since the
    // plan, it would take the deletions out of the work tree); the walk
    // below doesn't follow links either.
    if (!plainParents(io, dir, path)) return;
    const st = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return;
    if (st.kind != .directory) return;
    var top = dir.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    var folders: std.ArrayList([]u8) = .empty;
    defer {
        for (folders.items) |f| std.heap.page_allocator.free(f);
        folders.deinit(std.heap.page_allocator);
    }
    {
        defer top.close(io);
        var walker = top.walk(std.heap.page_allocator) catch return;
        defer walker.deinit();
        var seen: usize = 0;
        while (walker.next(io) catch return) |e| {
            seen += 1;
            if (seen > max_in_the_way or e.kind != .directory) return;
            const copy = std.heap.page_allocator.dupe(u8, e.path) catch return;
            folders.append(std.heap.page_allocator, copy) catch {
                std.heap.page_allocator.free(copy);
                return;
            };
        }
        std.mem.sort([]u8, folders.items, {}, struct {
            fn deeper(_: void, x: []u8, y: []u8) bool {
                return x.len > y.len;
            }
        }.deeper);
        for (folders.items) |f| top.deleteDir(io, f) catch return;
    }
    dir.deleteDir(io, path) catch {};
}

fn prune(io: std.Io, dir: std.Io.Dir, path: []const u8) void {
    var d = std.fs.path.dirname(path);
    while (d) |folder| : (d = std.fs.path.dirname(folder)) {
        dir.deleteDir(io, folder) catch return;
    }
}

// Tests: against git.

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false", "-c", "init.defaultBranch=main" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git {s}: {s}\n", .{ args[0], res.stderr });
        testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn gitDo(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free((try git(dir, args)) orelse return error.SkipZigTest);
}

/// main: keep, edit, gone, dir/deep, run.sh (not executable), link → keep.
/// side: keep, edit changed, new, dir a file, run.sh executable, link →
/// edit, folder/inner.
fn writeTwoBranches(tmp: std.Io.Dir, root: []const u8) !void {
    try gitDo(root, &.{ "init", "-q" });
    try tmp.writeFile(testing.io, .{ .sub_path = "keep", .data = "keep\n" });
    try tmp.writeFile(testing.io, .{ .sub_path = "edit", .data = "one\n" });
    try tmp.writeFile(testing.io, .{ .sub_path = "gone", .data = "gone\n" });
    try tmp.createDirPath(testing.io, "dir");
    try tmp.writeFile(testing.io, .{ .sub_path = "dir/deep", .data = "deep\n" });
    try tmp.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "echo\n" });
    try tmp.symLink(testing.io, "keep", "link", .{});
    try gitDo(root, &.{ "add", "." });
    try gitDo(root, &.{ "commit", "-q", "-m", "main" });
    try gitDo(root, &.{ "checkout", "-q", "-b", "side" });
    try tmp.writeFile(testing.io, .{ .sub_path = "edit", .data = "two\n" });
    try gitDo(root, &.{ "rm", "-q", "gone" });
    try gitDo(root, &.{ "rm", "-q", "-r", "dir" });
    try tmp.writeFile(testing.io, .{ .sub_path = "dir", .data = "a file now\n" });
    try tmp.writeFile(testing.io, .{ .sub_path = "new", .data = "new\n" });
    try tmp.createDirPath(testing.io, "folder");
    try tmp.writeFile(testing.io, .{ .sub_path = "folder/inner", .data = "inner\n" });
    try tmp.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "echo\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.setFilePermissions(testing.io, "run.sh", .fromMode(0o755), .{});
    try tmp.deleteFile(testing.io, "link");
    try tmp.symLink(testing.io, "edit", "link", .{});
    try gitDo(root, &.{ "add", "-A" });
    try gitDo(root, &.{ "commit", "-q", "-m", "side" });
    try gitDo(root, &.{ "checkout", "-q", "main" });
}

fn oidOf(r: *Repo, name: []const u8) !Oid {
    return (try r.resolve(name)).?;
}

test "switched as git switch would: files changed, added, deleted, a folder made a file, a mode and a link; git status clean, nothing left over" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    // A local change on a path both have alike is carried over.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep", .data = "kept edit\n" });
    var p = try plan(testing.allocator, testing.io, &r, main, side);
    defer p.deinit();
    try testing.expectEqual(0, p.blocked.len);
    try apply(testing.io, &r, &p);
    try @import("refs.zig").setHead(&r, "side", null);
    const st = (try git(root, &.{ "status", "--porcelain", "--untracked-files=all" })).?;
    defer testing.allocator.free(st);
    try testing.expectEqualStrings(" M keep\n", st);
    var rb: [64]u8 = undefined;
    try testing.expectEqualStrings("a file now\n", try tmp.dir.readFile(testing.io, "dir", &rb));
    try testing.expectEqualStrings("edit", rb[0..try tmp.dir.readLink(testing.io, "link", &rb)]);
    const run = try tmp.dir.statFile(testing.io, "run.sh", .{});
    try testing.expect(run.permissions.toMode() & 0o100 != 0);
    // And back: the folder made again, the file it was gone.
    var back = try plan(testing.allocator, testing.io, &r, side, main);
    defer back.deinit();
    try testing.expectEqual(0, back.blocked.len);
    try apply(testing.io, &r, &back);
    try @import("refs.zig").setHead(&r, "main", null);
    const st2 = (try git(root, &.{ "status", "--porcelain", "--untracked-files=all" })).?;
    defer testing.allocator.free(st2);
    try testing.expectEqualStrings(" M keep\n", st2);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "folder", .{}));
    const fsck = (try git(root, &.{ "fsck", "--no-progress" })).?;
    testing.allocator.free(fsck);
}

test "refused with the paths, nothing touched: a change to a path that differs, staged or not; an untracked file where one goes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "edit", .data = "mine\n" }); // unstaged
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "gone", .data = "staged\n" });
    try gitDo(root, &.{ "add", "gone" }); // staged
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new", .data = "untracked\n" }); // in the way
    try tmp.dir.createDirPath(testing.io, "folder/inner"); // a folder where a file goes
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "folder/inner/x", .data = "x\n" });
    var p = try plan(testing.allocator, testing.io, &r, main, side);
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (p.blocked) |b| try got.print(testing.allocator, "{s} {t}\n", .{ b.path, b.why });
    try testing.expectEqualStrings("edit changed\nfolder/inner in_the_way\ngone changed\nnew in_the_way\n", got.items);
    // git refuses the same.
    const argv = [_][]const u8{ "git", "switch", "-q", "side" };
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &argv, .cwd = .{ .path = root } });
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    try testing.expect(res.term.exited != 0);
}

test "a folder of the old tree's files where the new tree puts a file isn't in the way; one with an untracked file in it is" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dir/extra", .data = "untracked\n" });
    var p = try plan(testing.allocator, testing.io, &r, main, side);
    defer p.deinit();
    try testing.expectEqual(1, p.blocked.len);
    try testing.expectEqualStrings("dir", p.blocked[0].path);
    try testing.expectEqual(Why.in_the_way, p.blocked[0].why);
}

test "nothing touched when index.lock is held or a blob is missing; an empty folder where a file goes; status's skips checked (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    {
        // index.lock held: Locked, every file as it was.
        try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/index.lock", .data = "" });
        defer tmp.dir.deleteFile(testing.io, ".git/index.lock") catch {};
        var p = try plan(testing.allocator, testing.io, &r, main, side);
        defer p.deinit();
        try testing.expectError(error.Locked, apply(testing.io, &r, &p));
        _ = try tmp.dir.statFile(testing.io, "gone", .{});
    }
    {
        // A blob the new tree needs isn't there: refused before a deletion.
        const new_blob = (try git(root, &.{ "rev-parse", "side:new" })).?;
        defer testing.allocator.free(new_blob);
        var ob: [64]u8 = undefined;
        const hex = std.mem.trimEnd(u8, new_blob, "\n");
        const obj = try std.fmt.bufPrint(&ob, ".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
        const saved = try tmp.dir.readFileAlloc(testing.io, obj, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(saved);
        try tmp.dir.deleteFile(testing.io, obj);
        var r2 = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
        defer r2.deinit();
        var p = try plan(testing.allocator, testing.io, &r2, main, side);
        defer p.deinit();
        try testing.expect(std.meta.isError(apply(testing.io, &r2, &p)));
        _ = try tmp.dir.statFile(testing.io, "gone", .{});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = obj, .data = saved });
    }
    {
        // assume-unchanged hides an edit from status; checked all the same.
        try gitDo(root, &.{ "update-index", "--assume-unchanged", "edit" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "edit", .data = "mine\n" });
        var p = try plan(testing.allocator, testing.io, &r, main, side);
        defer p.deinit();
        try testing.expectEqual(1, p.blocked.len);
        try testing.expectEqualStrings("edit", p.blocked[0].path);
        try testing.expectEqual(Why.changed, p.blocked[0].why);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "edit", .data = "one\n" });
        try gitDo(root, &.{ "update-index", "--no-assume-unchanged", "edit" });
    }
    // An empty folder inside the folder a file replaces: taken away too.
    try tmp.dir.createDirPath(testing.io, "dir/empty/deeper");
    var p = try plan(testing.allocator, testing.io, &r, main, side);
    defer p.deinit();
    try testing.expectEqual(0, p.blocked.len);
    try apply(testing.io, &r, &p);
    const st = try tmp.dir.statFile(testing.io, "dir", .{});
    try testing.expectEqual(std.Io.File.Kind.file, st.kind);
}

test "assume-unchanged checked as status would: a FIFO not opened, the executable bit counted (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    try gitDo(root, &.{ "update-index", "--assume-unchanged", "edit" });
    {
        // Only the mode changed.
        try tmp.dir.setFilePermissions(testing.io, "edit", .fromMode(0o755), .{});
        var p = try plan(testing.allocator, testing.io, &r, main, side);
        defer p.deinit();
        try testing.expectEqual(1, p.blocked.len);
        try testing.expectEqualStrings("edit", p.blocked[0].path);
        try tmp.dir.setFilePermissions(testing.io, "edit", .fromMode(0o644), .{});
    }
    {
        // A FIFO in its place: blocked, never opened (it'd wait forever).
        try tmp.dir.deleteFile(testing.io, "edit");
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/edit", .{root}, 0);
        try testing.expectEqual(0, std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o644, 0));
        var p = try plan(testing.allocator, testing.io, &r, main, side);
        defer p.deinit();
        try testing.expectEqual(1, p.blocked.len);
        try testing.expectEqualStrings("edit", p.blocked[0].path);
    }
}

test "an index written since the plan with only a flag changed is refused; a 255-byte name is written (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    // side gets a file with a 255-byte name.
    const long_buf: [255]u8 = @splat('n');
    const long: []const u8 = &long_buf;
    try gitDo(root, &.{ "checkout", "-q", "side" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = long, .data = "long\n" });
    try gitDo(root, &.{ "add", long });
    try gitDo(root, &.{ "commit", "-q", "-m", "long" });
    try gitDo(root, &.{ "checkout", "-q", "main" });
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    {
        var p = try plan(testing.allocator, testing.io, &r, main, side);
        defer p.deinit();
        try gitDo(root, &.{ "update-index", "--assume-unchanged", "keep" });
        try testing.expectError(error.Changed, apply(testing.io, &r, &p));
        try gitDo(root, &.{ "update-index", "--no-assume-unchanged", "keep" });
    }
    var p = try plan(testing.allocator, testing.io, &r, main, side);
    defer p.deinit();
    try apply(testing.io, &r, &p);
    _ = try tmp.dir.statFile(testing.io, long, .{});
}

test "a file saved, deleted or made after the plan stops the switch before any file changes (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const main = try oidOf(&r, "refs/heads/main");
    const side = try oidOf(&r, "refs/heads/side");
    const Case = struct { path: []const u8, data: ?[]const u8 };
    for ([_]Case{
        .{ .path = "edit", .data = "saved since\n" }, // to be replaced
        .{ .path = "gone", .data = "saved since\n" }, // to be deleted
        .{ .path = "new", .data = "made since\n" }, // to be made
    }) |case| {
        var p = try plan(testing.allocator, testing.io, &r, main, side);
        defer p.deinit();
        try testing.expectEqual(0, p.blocked.len);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = case.path, .data = case.data.? });
        try testing.expectError(error.Changed, apply(testing.io, &r, &p));
        const now = try tmp.dir.readFileAlloc(testing.io, case.path, testing.allocator, .limited(64));
        defer testing.allocator.free(now);
        try testing.expectEqualStrings(case.data.?, now);
        _ = try tmp.dir.statFile(testing.io, "dir/deep", .{}); // nothing else touched
        try gitDo(root, &.{ "checkout", "-q", "--", "." });
        tmp.dir.deleteFile(testing.io, "new") catch {};
    }
}

test "a sparse file left out of the work tree and deleted by the switch: switched, not refused (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    try gitDo(root, &.{ "update-index", "--skip-worktree", "gone" });
    try tmp.dir.deleteFile(testing.io, "gone");
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var p = try plan(testing.allocator, testing.io, &r, try oidOf(&r, "refs/heads/main"), try oidOf(&r, "refs/heads/side"));
    defer p.deinit();
    try testing.expectEqual(0, p.blocked.len);
    try apply(testing.io, &r, &p);
}

test "a sparse file that can't be looked at isn't taken as absent: blocked, nothing deleted (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    // main: a and z/b; side: neither.
    try gitDo(root, &.{ "init", "-q" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "a\n" });
    try tmp.dir.createDirPath(testing.io, "z");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "z/b", .data = "b\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep", .data = "k\n" });
    try gitDo(root, &.{ "add", "." });
    try gitDo(root, &.{ "commit", "-q", "-m", "main" });
    try gitDo(root, &.{ "branch", "-q", "-M", "main" });
    try gitDo(root, &.{ "checkout", "-q", "-b", "side" });
    try gitDo(root, &.{ "rm", "-q", "a", "z/b" });
    try gitDo(root, &.{ "commit", "-q", "-m", "side" });
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try gitDo(root, &.{ "update-index", "--skip-worktree", "z/b" });
    try tmp.dir.setFilePermissions(testing.io, "z", .fromMode(0o000), .{});
    defer tmp.dir.setFilePermissions(testing.io, "z", .fromMode(0o755), .{}) catch {};
    // Searchable after all (run as root): nothing to show.
    if (tmp.dir.statFile(testing.io, "z/b", .{})) |_| return error.SkipZigTest else |_| {}
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var p = try plan(testing.allocator, testing.io, &r, try oidOf(&r, "refs/heads/main"), try oidOf(&r, "refs/heads/side"));
    defer p.deinit();
    if (p.blocked.len == 0) apply(testing.io, &r, &p) catch {};
    _ = try tmp.dir.statFile(testing.io, "a", .{});
}

test "a sparse file there when planned and deleted before the switch applies: refused (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeTwoBranches(tmp.dir, root);
    try gitDo(root, &.{ "update-index", "--skip-worktree", "gone" });
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var p = try plan(testing.allocator, testing.io, &r, try oidOf(&r, "refs/heads/main"), try oidOf(&r, "refs/heads/side"));
    defer p.deinit();
    try testing.expectEqual(0, p.blocked.len);
    try tmp.dir.deleteFile(testing.io, "gone");
    try testing.expectError(error.Changed, apply(testing.io, &r, &p));
}

test "a link where a file goes isn't followed when empty folders are taken away (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "outside/empty");
    try tmp.dir.createDirPath(testing.io, "work");
    try tmp.dir.symLink(testing.io, "../outside", "work/lnk", .{});
    var work = try tmp.dir.openDir(testing.io, "work", .{});
    defer work.close(testing.io);
    removeEmptyFolders(testing.io, work, "lnk");
    _ = try tmp.dir.statFile(testing.io, "outside/empty", .{});
}

/// A loose object written as git would (the tests' crafted trees).
fn writeObject(repo: *Repo, kind: object.Kind, data: []const u8) !Oid {
    const oid = object.hash(kind, data);
    const hex = object.hex(oid);
    var head_buf: [64]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "{s} {d}\x00", .{ @tagName(kind), data.len });
    const raw = try std.mem.concat(testing.allocator, u8, &.{ head, data });
    defer testing.allocator.free(raw);
    const z = try write.zlibStored(testing.allocator, raw);
    defer testing.allocator.free(z);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "{s}/objects/{s}", .{ repo.common_dir, hex[0..2] });
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, hex[2..] }), .data = z });
    return oid;
}

fn treeEntry(out: *std.ArrayList(u8), mode: []const u8, name: []const u8, oid: Oid) !void {
    try out.print(testing.allocator, "{s} {s}\x00", .{ mode, name });
    try out.appendSlice(testing.allocator, &oid);
}

test "a crafted tree's paths out of the work tree are refused, nothing written: .., .git in any case, a backslash, a path under a link" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var obuf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = obuf[0..try outside.dir.realPathFile(testing.io, ".", &obuf)];
    try writeTwoBranches(tmp.dir, root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const blob = try writeObject(&r, .blob, "pwned\n");
    const link = try writeObject(&r, .blob, out_path);
    var inner: std.ArrayList(u8) = .empty;
    defer inner.deinit(testing.allocator);
    try treeEntry(&inner, "100644", "evil", blob);
    const sub = try writeObject(&r, .tree, inner.items);
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(testing.allocator);
    try treeEntry(&top, "40000", "..", sub);
    try treeEntry(&top, "40000", ".GIT", sub);
    try treeEntry(&top, "120000", "a", link);
    try treeEntry(&top, "40000", "a", sub); // a/evil, through the link
    try treeEntry(&top, "100644", "b\\c", blob);
    try treeEntry(&top, "100644", "fine", blob);
    const tree = try writeObject(&r, .tree, top.items);
    var commit_buf: [128]u8 = undefined;
    const commit = try writeObject(&r, .commit, try std.fmt.bufPrint(&commit_buf, "tree {s}\n\ncrafted\n", .{&object.hex(tree)}));
    var p = try plan(testing.allocator, testing.io, &r, try oidOf(&r, "refs/heads/main"), commit);
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (p.blocked) |b| if (b.why == .unsafe) try got.print(testing.allocator, "{s}\n", .{b.path});
    try testing.expectEqualStrings("../evil\n.GIT/evil\na/evil\nb\\c\n", got.items);
    try testing.expectError(error.FileNotFound, outside.dir.statFile(testing.io, "evil", .{}));
}

test "safe: .git as NTFS and HFS spell it refused on every system, as git's protectNTFS and protectHFS; near misses kept" {
    const bad = [_][]const u8{ ".git. ", "a/.GIT...", ".git::$INDEX_ALLOCATION", "GIT~1", "x/git~1 .", ".g\u{200C}it", "\u{FEFF}.git", ".gi\u{206A}t/x", ".git:stream" };
    for (bad) |p| if (safe(p, &.{})) {
        std.debug.print("taken: {s}\n", .{p});
        return error.TestTaken;
    };
    const good = [_][]const u8{ ".gitignore", ".github/x", "git~10", "a.git", ".git_", "git", ".gitx." };
    for (good) |p| if (!safe(p, &.{})) {
        std.debug.print("refused: {s}\n", .{p});
        return error.TestRefused;
    };
}

test "commitFiles (#504 review): a tree naming one subtree at every entry, level after level, is refused past the limits, not expanded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var below = try write.writeObject(&r, .blob, "x\n");
    var mode: []const u8 = "100644";
    // 16 entries a tree, 3 levels: 4096 files, past 100 entries.
    for (0..3) |_| {
        var tree: std.ArrayList(u8) = .empty;
        defer tree.deinit(testing.allocator);
        for ("abcdefghijklmnop") |c| {
            try tree.print(testing.allocator, "{s} {c}\x00", .{ mode, c });
            try tree.appendSlice(testing.allocator, &below);
        }
        below = try write.writeObject(&r, .tree, tree.items);
        mode = "40000";
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.print(testing.allocator, "tree {s}\nauthor a <a> 0 +0000\ncommitter a <a> 0 +0000\n\nm\n", .{&object.hex(below)});
    const commit = try write.writeObject(&r, .commit, text.items);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.TooLarge, status_.commitFilesWithin(arena.allocator(), &r, commit, .{ .max_entries = 100 }));
    try testing.expectEqual(4096, (try status_.commitFilesWithin(arena.allocator(), &r, commit, .{})).len);
}

test "commitFiles (#507 review): a file at the root counts its name's bytes, no separator" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    const blob = try write.writeObject(&r, .blob, "x\n");
    var tree: std.ArrayList(u8) = .empty;
    defer tree.deinit(testing.allocator);
    try tree.appendSlice(testing.allocator, "100644 a\x00");
    try tree.appendSlice(testing.allocator, &blob);
    const t = try write.writeObject(&r, .tree, tree.items);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.print(testing.allocator, "tree {s}\nauthor a <a> 0 +0000\ncommitter a <a> 0 +0000\n\nm\n", .{&object.hex(t)});
    const commit = try write.writeObject(&r, .commit, text.items);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(1, (try status_.commitFilesWithin(arena.allocator(), &r, commit, .{ .max_path_bytes = 1 })).len);
}
