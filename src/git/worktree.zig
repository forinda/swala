// SPDX-License-Identifier: MIT

//! A repository's worktrees (#444), read from scratch as `git worktree
//! list` reads them (https://git-scm.com/docs/git-worktree,
//! https://git-scm.com/docs/gitrepository-layout#Documentation/gitrepository-layout.txt-worktrees):
//! the main one, the common git folder's work tree (its folder less
//! `/.git`, or the git folder itself when bare), then each linked one
//! under `<common>/worktrees/<id>/`, sorted by path: `gitdir` (the path
//! of its `.git` file), `HEAD` (a branch or a detached commit), `locked`
//! (its reason, maybe empty). A linked one whose `.git` file is gone is
//! prunable, unless it's locked, as git says.
//!
//! `locate` tells, without opening the repository (no packs), whether a
//! folder is in a linked worktree and which is the main one: for the
//! status bar, read often.
//!
//! Untrusted input: at most `max_worktrees` read, each file at most
//! `max_file` bytes; an entry whose files don't read is left out.
// ponytail: `core.worktree` and `worktree.useRelativePaths`' relative
// `gitdir` files read only as git writes them by default (absolute); no
// `git worktree add`/`remove` (later, not #444).

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");

const Oid = object.Oid;

/// At most this many worktrees read.
pub const max_worktrees = 256;
/// Each of a worktree's files read at most this big.
pub const max_file = std.fs.max_path_bytes + 64;

pub const Worktree = struct {
    /// Its folder, absolute.
    path: []const u8,
    /// HEAD's branch ("main"); null when detached or bare.
    branch: ?[]const u8 = null,
    /// HEAD's commit; null on a branch with no commit yet, or bare.
    oid: ?Oid = null,
    /// The main worktree (the first).
    main: bool = false,
    /// A bare repository's main entry: no work tree to open.
    bare: bool = false,
    /// Locked (`git worktree lock`), and why (maybe empty).
    locked: ?[]const u8 = null,
    /// Its folder is gone: `git worktree prune` would remove it.
    prunable: bool = false,
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    /// The main worktree first, then the linked ones by path.
    worktrees: []Worktree = &.{},

    pub fn deinit(l: *List) void {
        l.arena.deinit();
    }
};

pub const Error = error{OutOfMemory};

/// The repository's worktrees: the main one, then the linked ones.
pub fn list(gpa: std.mem.Allocator, repo: *Repo) Error!List {
    var out: List = .{ .arena = .init(gpa) };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    var all: std.ArrayList(Worktree) = .empty;
    try all.append(a, try mainOf(a, repo));
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&buf, "{s}/worktrees", .{repo.common_dir}) catch {
        out.worktrees = all.items;
        return out;
    };
    if (std.Io.Dir.cwd().openDir(repo.io, dir_path, .{ .iterate = true })) |dir_| {
        var dir = dir_;
        defer dir.close(repo.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (it.next(repo.io) catch null) |e| {
            if (n >= max_worktrees) break;
            n += 1;
            if (e.kind != .directory or !validId(e.name)) continue;
            if (try linked(a, repo, dir_path, e.name)) |w| try all.append(a, w);
        }
    } else |_| {}
    std.mem.sort(Worktree, all.items[1..], {}, struct {
        fn lt(_: void, x: Worktree, y: Worktree) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);
    out.worktrees = all.items;
    return out;
}

/// A worktree's id as git makes one: a folder name, no separators.
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 255 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |c| if (c == '/' or c == '\\' or c < 0x20) return false;
    return true;
}

fn mainOf(a: std.mem.Allocator, repo: *Repo) Error!Worktree {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const real = if (std.Io.Dir.cwd().realPathFile(repo.io, repo.common_dir, &rb)) |n| rb[0..n] else |_| repo.common_dir;
    var w: Worktree = .{ .path = "", .main = true };
    w.bare = isBare(a, repo);
    w.path = try a.dupe(u8, if (w.bare) real else if (std.mem.endsWith(u8, real, "/.git")) real[0 .. real.len - 5] else real);
    if (!w.bare) try readHead(a, repo, repo.common_dir, &w);
    return w;
}

/// `core.bare` in the repository's config.
fn isBare(a: std.mem.Allocator, repo: *Repo) bool {
    const text = @import("refs.zig").readConfig(a, repo) catch return false;
    const val = (@import("../project/git_config.zig").get(a, text, "core", "bare") catch return false) orelse return false;
    return std.ascii.eqlIgnoreCase(val, "true") or std.ascii.eqlIgnoreCase(val, "yes") or std.ascii.eqlIgnoreCase(val, "on") or std.mem.eql(u8, val, "1");
}

/// The linked worktree `<dir>/<id>`; null when its files don't read.
fn linked(a: std.mem.Allocator, repo: *Repo, dir: []const u8, id: []const u8) Error!?Worktree {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const git_dir = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, id }) catch return null;
    var tb: [max_file]u8 = undefined;
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    // `gitdir`: its `.git` file's path, one line.
    const gitdir_text = readSmall(repo.io, std.fmt.bufPrint(&fb, "{s}/gitdir", .{git_dir}) catch return null, &tb) orelse return null;
    const dot_git = std.mem.trimEnd(u8, gitdir_text, "\r\n ");
    if (dot_git.len == 0 or !std.fs.path.isAbsolute(dot_git) or !printable(dot_git) or !normal(dot_git)) return null;
    const path = if (std.mem.endsWith(u8, dot_git, "/.git")) dot_git[0 .. dot_git.len - 5] else dot_git;
    var w: Worktree = .{ .path = try a.dupe(u8, if (path.len == 0) "/" else path) };
    var lb: [max_file]u8 = undefined;
    if (readSmall(repo.io, std.fmt.bufPrint(&fb, "{s}/locked", .{git_dir}) catch return null, &lb)) |reason| {
        const r = std.mem.trimEnd(u8, reason, "\r\n");
        w.locked = try a.dupe(u8, if (printable(r)) r else "");
    }
    // Its `.git` file gone: prunable, unless locked.
    if (w.locked == null) std.Io.Dir.cwd().access(repo.io, dot_git, .{}) catch {
        w.prunable = true;
    };
    readHead(a, repo, git_dir, &w) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (w.branch == null and w.oid == null) return null; // a HEAD that doesn't read
    return w;
}

/// HEAD of the git folder `dir` into `w`: its branch and commit.
fn readHead(a: std.mem.Allocator, repo: *Repo, dir: []const u8, w: *Worktree) Error!void {
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    var tb: [512]u8 = undefined;
    const text = readSmall(repo.io, std.fmt.bufPrint(&fb, "{s}/HEAD", .{dir}) catch return, &tb) orelse return;
    const t = std.mem.trimEnd(u8, text, "\r\n ");
    if (std.mem.startsWith(u8, t, "ref: ")) {
        const target = t[5..];
        if (!Repo.validRefName(target) or !std.mem.startsWith(u8, target, "refs/heads/")) return;
        w.branch = try a.dupe(u8, target["refs/heads/".len..]);
        w.oid = repo.resolve(target) catch null;
        return;
    }
    w.oid = object.parseHex(t);
}

/// No `.` or `..` part: a path that is where its text says (#444
/// review: `<trusted>/../evil` isn't in `<trusted>`).
pub fn normal(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| if (std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    return true;
}

fn printable(s: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// A file's whole text into `buf`; null when it isn't there, can't be
/// read or doesn't fit.
fn readSmall(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    const t = std.Io.Dir.cwd().readFile(io, path, buf) catch return null;
    if (t.len == buf.len) return null; // maybe more
    return t;
}

/// Which of `ws` the folder `root` is in: the one whose folder holds
/// it most closely (a main worktree may hold linked ones in its folder).
pub fn currentOf(io: std.Io, root: []const u8, ws: []const Worktree) ?usize {
    var a: [std.fs.max_path_bytes]u8 = undefined;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const x = a[0 .. std.Io.Dir.cwd().realPathFile(io, root, &a) catch return null];
    var best: ?usize = null;
    var best_len: usize = 0;
    for (ws, 0..) |w, i| {
        if (w.bare or w.prunable) continue;
        const y = b[0 .. std.Io.Dir.cwd().realPathFile(io, w.path, &b) catch continue];
        const inside = std.mem.eql(u8, x, y) or (std.mem.startsWith(u8, x, y) and (y.len == 1 or x[y.len] == '/'));
        if (inside and y.len >= best_len) {
            best = i;
            best_len = y.len;
        }
    }
    return best;
}

/// Where a folder is, read without opening the repository: the branch
/// (or commit) checked out there and, in a linked worktree, the main
/// one's folder.
pub const Here = struct {
    /// HEAD's branch, or its commit's first 7 hex digits when detached.
    head: []const u8,
    detached: bool,
    /// The main worktree's folder when this is a linked one.
    main: ?[]const u8,
    /// What's under way here, as git's prompt says it ("REBASING 3/7",
    /// `sequence.tag`; #428).
    op: ?[]const u8 = null,
};

/// `start`'s worktree, its strings in `buf`; null outside a repository
/// or when what's there doesn't read.
pub fn locate(io: std.Io, start: []const u8, buf: []u8) ?Here {
    var dir = start;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var tb: [max_file]u8 = undefined;
    var w: std.Io.Writer = .fixed(buf);
    // Up to the repository's `.git`, as `Repo.discover`.
    var n: usize = 0;
    const git_dir = while (n < 256) : (n += 1) {
        const dot = std.fmt.bufPrint(&pb, "{s}/.git", .{std.mem.trimEnd(u8, dir, "/")}) catch return null;
        if (std.Io.Dir.cwd().statFile(io, dot, .{})) |st| switch (st.kind) {
            .directory => break dot,
            .file => {
                const text = readSmall(io, dot, &tb) orelse return null;
                const t = std.mem.trimEnd(u8, text, "\r\n ");
                if (!std.mem.startsWith(u8, t, "gitdir: ")) return null;
                const rel = t["gitdir: ".len..];
                const abs = if (std.fs.path.isAbsolute(rel)) rel else std.fmt.bufPrint(&pb, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), rel }) catch return null;
                // `abs` may be `pb` itself: copied out of the way.
                var copy: [std.fs.max_path_bytes]u8 = undefined;
                if (abs.len > copy.len) return null;
                @memcpy(copy[0..abs.len], abs);
                const g = copy[0..abs.len];
                var cb: [std.fs.max_path_bytes]u8 = undefined;
                const common_file = std.fmt.bufPrint(&cb, "{s}/commondir", .{g}) catch return null;
                var ctb: [max_file]u8 = undefined;
                const common_text = readSmall(io, common_file, &ctb) orelse {
                    // A submodule's `.git` file: not a linked worktree.
                    return headOf(io, g, null, &w);
                };
                const c = std.mem.trimEnd(u8, common_text, "\r\n ");
                var mb: [std.fs.max_path_bytes]u8 = undefined;
                const common = if (std.fs.path.isAbsolute(c)) c else std.fmt.bufPrint(&mb, "{s}/{s}", .{ g, c }) catch return null;
                var rb: [std.fs.max_path_bytes]u8 = undefined;
                const real = rb[0 .. std.Io.Dir.cwd().realPathFile(io, common, &rb) catch return null];
                const main = if (std.mem.endsWith(u8, real, "/.git")) real[0 .. real.len - 5] else real;
                w.writeAll(main) catch return null;
                const main_len = main.len;
                var hb: [std.fs.max_path_bytes]u8 = undefined;
                @memcpy(hb[0..g.len], g);
                return headOf(io, hb[0..g.len], buf[0..main_len], &w);
            },
            else => {},
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    } else return null;
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(gb[0..git_dir.len], git_dir);
    return headOf(io, gb[0..git_dir.len], null, &w);
}

/// HEAD of `git_dir` written to `w` after what's there.
fn headOf(io: std.Io, git_dir: []const u8, main: ?[]const u8, w: *std.Io.Writer) ?Here {
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    var tb: [512]u8 = undefined;
    const text = readSmall(io, std.fmt.bufPrint(&fb, "{s}/HEAD", .{git_dir}) catch return null, &tb) orelse return null;
    const t = std.mem.trimEnd(u8, text, "\r\n ");
    const start = w.end;
    if (std.mem.startsWith(u8, t, "ref: refs/heads/")) {
        const name = t["ref: refs/heads/".len..];
        if (!Repo.validRefName(t[5..])) return null;
        w.writeAll(name) catch return null;
        const head = w.buffered()[start..];
        return .{ .head = head, .detached = false, .main = main, .op = @import("sequence.zig").tag(io, git_dir, w) };
    }
    if (object.parseHex(t) == null) return null;
    // A rebase detaches HEAD: the branch it's on said instead.
    if (@import("sequence.zig").rebasing(io, git_dir, w)) |b| return .{ .head = b, .detached = false, .main = main, .op = @import("sequence.zig").tag(io, git_dir, w) };
    w.writeAll(t[0..7]) catch return null;
    const head = w.buffered()[start..];
    return .{ .head = head, .detached = true, .main = main, .op = @import("sequence.zig").tag(io, git_dir, w) };
}

// Tests, against git.

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main" });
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

/// `<root>/main`, a repository, with worktrees `linked` (branch feat),
/// `det` (detached), `locked` (locked, with a reason) and `gone`
/// (removed by hand: prunable).
pub fn writeWorktreeRepo(root: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    try dir.createDirPath(testing.io, "main");
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    const main = try std.fmt.bufPrint(&mb, "{s}/main", .{root});
    try gitDo(main, &.{ "init", "-q" });
    try dir.writeFile(testing.io, .{ .sub_path = "main/a.txt", .data = "a\n" });
    try gitDo(main, &.{ "add", "." });
    try gitDo(main, &.{ "commit", "-q", "-m", "first" });
    try gitDo(main, &.{ "worktree", "add", "-q", "-b", "feat", "../linked" });
    try gitDo(main, &.{ "worktree", "add", "-q", "--detach", "../det" });
    try gitDo(main, &.{ "worktree", "add", "-q", "-b", "lk", "../locked" });
    try gitDo(main, &.{ "worktree", "lock", "--reason", "on a USB disk", "../locked" });
    try gitDo(main, &.{ "worktree", "add", "-q", "-b", "g", "../gone" });
    try dir.deleteTree(testing.io, "gone");
}

/// `list` written as `git worktree list --porcelain` writes it.
fn porcelain(out: *std.ArrayList(u8), l: List) !void {
    for (l.worktrees) |w| {
        try out.print(testing.allocator, "worktree {s}\n", .{w.path});
        if (w.bare) {
            try out.appendSlice(testing.allocator, "bare\n\n");
            continue;
        }
        try out.print(testing.allocator, "HEAD {s}\n", .{if (w.oid) |o| &object.hex(o) else "0000000000000000000000000000000000000000"});
        if (w.branch) |b| try out.print(testing.allocator, "branch refs/heads/{s}\n", .{b}) else try out.appendSlice(testing.allocator, "detached\n");
        if (w.locked) |r| if (r.len > 0) try out.print(testing.allocator, "locked {s}\n", .{r}) else try out.appendSlice(testing.allocator, "locked\n");
        if (w.prunable) try out.appendSlice(testing.allocator, "prunable gitdir file points to non-existent location\n");
        try out.append(testing.allocator, '\n');
    }
}

test "worktrees listed as git worktree list --porcelain: linked, detached, locked, gone" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeWorktreeRepo(root);
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    // From the main worktree and from a linked one: the same list.
    for ([_][]const u8{ "main", "linked" }) |from| {
        const at = try std.fmt.bufPrint(&mb, "{s}/{s}", .{ root, from });
        var r = (try Repo.discover(testing.allocator, testing.io, at, .{})).?;
        defer r.deinit();
        var l = try list(testing.allocator, &r);
        defer l.deinit();
        const want = (try git(at, &.{ "worktree", "list", "--porcelain" })).?;
        defer testing.allocator.free(want);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        try porcelain(&got, l);
        try testing.expectEqualStrings(want, got.items);
        try testing.expectEqual(5, l.worktrees.len);
        try testing.expect(l.worktrees[0].main);
        // The folder open's, by its folder (a folder inside it too).
        const cur = currentOf(testing.io, at, l.worktrees).?;
        try testing.expect(std.mem.endsWith(u8, l.worktrees[cur].path, from));
    }
}

test "malformed worktree entries are left out; at most max_worktrees read" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeWorktreeRepo(root);
    // A gitdir that isn't a path, one with a newline in it, a HEAD that
    // doesn't read, a gitdir file too long, and an entry that's a file.
    const Bad = struct { id: []const u8, gitdir: []const u8, head: []const u8 };
    const long: [max_file + 10]u8 = @splat('a');
    for ([_]Bad{
        .{ .id = "relative", .gitdir = "not/absolute/.git\n", .head = "ref: refs/heads/main\n" },
        .{ .id = "control", .gitdir = "/tmp/x\x1b/.git\n", .head = "ref: refs/heads/main\n" },
        .{ .id = "nohead", .gitdir = "/tmp/nowhere/.git\n", .head = "garbage\n" },
        .{ .id = "badref", .gitdir = "/tmp/nowhere/.git\n", .head = "ref: refs/heads/../../x\n" },
        .{ .id = "long", .gitdir = &long, .head = "ref: refs/heads/main\n" },
    }) |b| {
        var pb: [256]u8 = undefined;
        try tmp.dir.createDirPath(testing.io, try std.fmt.bufPrint(&pb, "main/.git/worktrees/{s}", .{b.id}));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "main/.git/worktrees/{s}/gitdir", .{b.id}), .data = b.gitdir });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "main/.git/worktrees/{s}/HEAD", .{b.id}), .data = b.head });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/worktrees/afile", .data = "x" });
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    var r = (try Repo.discover(testing.allocator, testing.io, try std.fmt.bufPrint(&mb, "{s}/main", .{root}), .{})).?;
    defer r.deinit();
    var l = try list(testing.allocator, &r);
    defer l.deinit();
    try testing.expectEqual(5, l.worktrees.len);
    for (l.worktrees) |w| try testing.expect(std.mem.indexOf(u8, w.path, "nowhere") == null and std.mem.indexOf(u8, w.path, "\x1b") == null);
    // Past the bound: the rest isn't read.
    for (0..max_worktrees + 4) |i| {
        var pb: [256]u8 = undefined;
        try tmp.dir.createDirPath(testing.io, try std.fmt.bufPrint(&pb, "main/.git/worktrees/w{d}", .{i}));
    }
    var l2 = try list(testing.allocator, &r);
    defer l2.deinit();
    try testing.expect(l2.worktrees.len <= max_worktrees + 1);
}

test "a gitdir with . or .. parts isn't listed; a .git file past max_path_bytes doesn't read (#444 review)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeWorktreeRepo(root);
    // `<root>/linked/../evil`: there, with a `.git` file, but named
    // through a folder it isn't in.
    try tmp.dir.createDirPath(testing.io, "evil");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "evil/.git", .data = "gitdir: x\n" });
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    try tmp.dir.createDirPath(testing.io, "main/.git/worktrees/evil");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/worktrees/evil/gitdir", .data = try std.fmt.bufPrint(&gb, "{s}/linked/../evil/.git\n", .{root}) });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/worktrees/evil/HEAD", .data = "ref: refs/heads/main\n" });
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    var r = (try Repo.discover(testing.allocator, testing.io, try std.fmt.bufPrint(&mb, "{s}/main", .{root}), .{})).?;
    defer r.deinit();
    var l = try list(testing.allocator, &r);
    defer l.deinit();
    try testing.expectEqual(5, l.worktrees.len);
    for (l.worktrees) |w| try testing.expect(std.mem.indexOf(u8, w.path, "..") == null);
    // A `.git` file naming an absolute gitdir longer than a path can be.
    try tmp.dir.createDirPath(testing.io, "long");
    var text: [9 + std.fs.max_path_bytes + 20]u8 = @splat('a');
    @memcpy(text[0..9], "gitdir: /");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "long/.git", .data = &text });
    var out: [2 * std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(locate(testing.io, try std.fmt.bufPrint(&mb, "{s}/long", .{root}), &out) == null);
}

test "locate: a linked worktree's branch and its main one's folder; the main worktree's; detached" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeWorktreeRepo(root);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    var out: [2 * std.fs.max_path_bytes]u8 = undefined;
    const main = try std.fmt.bufPrint(&mb, "{s}/main", .{root});
    const linked_here = locate(testing.io, try std.fmt.bufPrint(&pb, "{s}/linked", .{root}), &out).?;
    try testing.expectEqualStrings("feat", linked_here.head);
    try testing.expectEqualStrings(main, linked_here.main.?);
    const main_here = locate(testing.io, main, &out).?;
    try testing.expectEqualStrings("main", main_here.head);
    try testing.expect(main_here.main == null);
    const det = locate(testing.io, try std.fmt.bufPrint(&pb, "{s}/det", .{root}), &out).?;
    try testing.expect(det.detached);
    try testing.expectEqual(7, det.head.len);
    try testing.expect(locate(testing.io, "/", &out) == null);
}
