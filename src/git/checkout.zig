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
};

pub const Blocked = struct { path: []const u8, why: Why };

pub const Change = struct {
    path: []const u8,
    /// What the old tree has there; null: nothing.
    from: ?TreeFile,
    /// What the new tree has there; null: nothing.
    to: ?TreeFile,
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
pub fn apply(io: std.Io, repo: *Repo, p: *const Plan) Error!void {
    std.debug.assert(p.blocked.len == 0);
    const gpa = repo.gpa;
    const root = repo.work_tree orelse return error.NoWorkTree;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return error.Unreadable;
    defer dir.close(io);
    for (p.changes) |c| if (c.from != null and c.to == null) {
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
    try write.writeIndex(repo, p.index_version, entries.items);
}

/// `data` put at `path` as `mode` has it (a file, executable or not, or a
/// link to `data`), through a name of its own renamed over the path.
fn place(io: std.Io, dir: std.Io.Dir, path: []const u8, data: []const u8, mode: u32) Error!void {
    if (std.fs.path.dirname(path)) |d| dir.createDirPath(io, d) catch return error.Unwritable;
    var rand: [8]u8 = undefined;
    io.random(&rand);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = std.fs.path.basename(path);
    const tmp = if (std.fs.path.dirname(path)) |d|
        std.fmt.bufPrint(&tmp_buf, "{s}/.{s}.swala-{x}", .{ d, base, rand }) catch return error.Unwritable
    else
        std.fmt.bufPrint(&tmp_buf, ".{s}.swala-{x}", .{ base, rand }) catch return error.Unwritable;
    if (mode & 0o170000 == 0o120000) {
        dir.symLink(io, data, tmp, .{}) catch return error.Unwritable;
    } else {
        const perms: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(if (mode & 0o111 != 0) 0o755 else 0o644) else .default_file;
        dir.writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true, .permissions = perms } }) catch {
            dir.deleteFile(io, tmp) catch {};
            return error.Unwritable;
        };
    }
    dir.deleteDir(io, path) catch {}; // an empty folder in its place
    dir.rename(tmp, dir, path, io) catch {
        dir.deleteFile(io, tmp) catch {};
        return error.Unwritable;
    };
}

/// The folders `path` leaves empty removed, up to the work tree.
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
