// SPDX-License-Identifier: MIT

//! Branches (#421): listed with their upstreams, made, renamed, deleted;
//! HEAD pointed at one; how far two commits are apart. A ref is a file
//! under the git folder or a line of `packed-refs`
//! (https://git-scm.com/docs/gitrepository-layout,
//! https://git-scm.com/docs/git-pack-refs), written as git writes one: to
//! `<name>.lock`, created exclusively, then renamed over it
//! (https://git-scm.com/docs/api-lockfile; a lock held is `Locked`). A
//! branch's upstream is `branch.<name>.remote` and `.merge` in the
//! repository's config
//! (https://git-scm.com/docs/git-config#Documentation/git-config.txt-branchltnamegtremote).
//! Ahead and behind are counted as git's `rev-list --left-right --count`
//! does, walking both histories newest first until what's left is
//! reachable from both (https://git-scm.com/docs/git-rev-list).
// ponytail: no reflog written but a commit's (`appendReflog`, #328): a
// branch's `logs/` file is moved or deleted with it; a remote's fetch refspec isn't read (its branches are
// `refs/remotes/<remote>/<branch>`); config subsections are matched case
// aside, and a branch name with `"` is refused (it would need quoting).

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const git_config = @import("../project/git_config.zig");

const Oid = object.Oid;
const glog = std.log.scoped(.git);

/// At most this many branches are listed (local and remote apart).
pub const max_refs = 10_000;
/// At most this many commits are walked counting ahead and behind.
pub const max_walk = 20_000;
/// The config file read and rewritten at most this big.
pub const max_config = 1 << 20;

pub const Error = Repo.Error || error{
    /// Another process holds the ref's (or config's, or HEAD's) lock.
    Locked,
    /// Not a name a branch can have.
    BadName,
    /// A branch of that name is there (or a folder of branches, or one
    /// it would sit under).
    Exists,
    /// The ref moved since it was read.
    Changed,
    /// The branch is checked out (here or in a linked worktree).
    CheckedOut,
    Unwritable,
};

pub const Branch = struct {
    /// "main", "feature/x"; a remote's "origin/main".
    name: []const u8,
    oid: Oid,
    /// The ref it tracks ("refs/remotes/origin/main"), when it has one.
    upstream: ?[]const u8 = null,
    /// Where the upstream is, when it's there.
    upstream_oid: ?Oid = null,
};

pub const Branches = struct {
    arena: std.heap.ArenaAllocator,
    /// By name.
    local: []Branch,
    /// By name ("origin/main"); a remote's `HEAD` left out.
    remote: []Branch,

    pub fn deinit(b: *Branches) void {
        b.arena.deinit();
    }

    pub fn findLocal(b: Branches, name: []const u8) ?Branch {
        for (b.local) |x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }
};

/// The repository's branches, local and remote, each local one with its
/// upstream from the config.
pub fn list(gpa: std.mem.Allocator, repo: *Repo) Error!Branches {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var local: std.ArrayList(Branch) = .empty;
    var remote: std.ArrayList(Branch) = .empty;
    try loose(a, repo, "refs/heads", &local);
    try loose(a, repo, "refs/remotes", &remote);
    try packed_(a, repo, &local, &remote);
    for ([_]*std.ArrayList(Branch){ &local, &remote }) |l| std.mem.sort(Branch, l.items, {}, byName);
    const config = readConfig(a, repo) catch "";
    for (local.items) |*b| {
        const up = upstreamOf(a, config, b.name) orelse continue;
        b.upstream = up;
        b.upstream_oid = repo.resolve(up) catch null;
    }
    return .{ .arena = arena, .local = local.items, .remote = remote.items };
}

/// The local tags (`refs/tags/*`, #465) by name ("v1.0"), loose over
/// packed, in `a`.
pub fn tags(a: std.mem.Allocator, repo: *Repo) Error![]Branch {
    var out: std.ArrayList(Branch) = .empty;
    try loose(a, repo, "refs/tags", &out);
    const path = try std.fmt.allocPrint(a, "{s}/packed-refs", .{repo.common_dir});
    const text = std.Io.Dir.cwd().readFileAlloc(repo.io, path, a, .limited(256 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return error.Unreadable,
    };
    const loose_n = out.items.len;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        if (line.len < 42 or line[40] != ' ') return error.Malformed;
        const name = line[41..];
        if (!std.mem.startsWith(u8, name, "refs/tags/") or !Repo.validRefName(name) or out.items.len >= max_refs) continue;
        const oid = object.parseHex(line[0..40]) orelse return error.Malformed;
        const short = name["refs/tags/".len..];
        const shadowed = for (out.items[0..loose_n]) |b| {
            if (std.mem.eql(u8, b.name, short)) break true;
        } else false;
        if (!shadowed) try out.append(a, .{ .name = short, .oid = oid });
    }
    std.mem.sort(Branch, out.items, {}, byName);
    return out.items;
}

fn byName(_: void, x: Branch, y: Branch) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

/// Loose refs under `prefix`, their names without it, each folder in
/// turn; a ref that doesn't read is left out.
fn loose(a: std.mem.Allocator, repo: *Repo, prefix: []const u8, out: *std.ArrayList(Branch)) Error!void {
    var todo: std.ArrayList([]const u8) = .empty;
    try todo.append(a, prefix);
    while (todo.pop()) |folder| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ repo.common_dir, folder });
        var dir = std.Io.Dir.cwd().openDir(repo.io, path, .{ .iterate = true }) catch continue;
        defer dir.close(repo.io);
        var it = dir.iterate();
        while (it.next(repo.io) catch null) |e| {
            const name = try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, e.name });
            switch (e.kind) {
                .directory => try todo.append(a, name),
                .file => {
                    if (out.items.len >= max_refs) return;
                    if (!Repo.validRefName(name)) continue;
                    var buf: [512]u8 = undefined;
                    const text = dir.readFile(repo.io, e.name, &buf) catch continue;
                    const oid = object.parseHex(std.mem.trimEnd(u8, text, " \t\r\n")) orelse continue; // a symbolic ref: origin/HEAD
                    try out.append(a, .{ .name = name[prefix.len + 1 ..], .oid = oid });
                },
                else => {},
            }
        }
    }
}

/// `packed-refs`' branches a loose ref doesn't shadow.
fn packed_(a: std.mem.Allocator, repo: *Repo, local: *std.ArrayList(Branch), remote: *std.ArrayList(Branch)) Error!void {
    const path = try std.fmt.allocPrint(a, "{s}/packed-refs", .{repo.common_dir});
    const text = std.Io.Dir.cwd().readFileAlloc(repo.io, path, a, .limited(256 << 20)) catch |e| return switch (e) {
        error.FileNotFound => {},
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.Unreadable,
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        if (line.len < 42 or line[40] != ' ') return error.Malformed;
        const name = line[41..];
        const oid = object.parseHex(line[0..40]) orelse return error.Malformed;
        if (!Repo.validRefName(name)) continue;
        const into, const short = if (std.mem.startsWith(u8, name, "refs/heads/"))
            .{ local, name["refs/heads/".len..] }
        else if (std.mem.startsWith(u8, name, "refs/remotes/"))
            .{ remote, name["refs/remotes/".len..] }
        else
            continue;
        if (into.items.len >= max_refs) continue;
        const shadowed = for (into.items) |b| {
            if (std.mem.eql(u8, b.name, short)) break true;
        } else false;
        if (!shadowed) try into.append(a, .{ .name = short, .oid = oid });
    }
}

/// The repository's `config`, at most `max_config` bytes.
pub fn readConfig(a: std.mem.Allocator, repo: *Repo) ![]u8 {
    const path = try std.fmt.allocPrint(a, "{s}/config", .{repo.common_dir});
    return std.Io.Dir.cwd().readFileAlloc(repo.io, path, a, .limited(max_config));
}

/// The ref `branch` tracks, from `branch.<name>.remote` and `.merge`:
/// `.merge` through the remote's fetch refspecs (as git's `@{upstream}`:
/// the first with a destination that maps it, negative ones passed
/// over; none mapping it, none). A remote with no fetch refspecs at all:
/// `refs/remotes/<remote>/<branch>`, git's default one.
fn upstreamOf(a: std.mem.Allocator, config: []const u8, branch: []const u8) ?[]const u8 {
    const section = std.fmt.allocPrint(a, "branch \"{s}\"", .{branch}) catch return null;
    const remote = (git_config.get(a, config, section, "remote") catch return null) orelse return null;
    const merge = (git_config.get(a, config, section, "merge") catch return null) orelse return null;
    if (std.mem.eql(u8, remote, ".")) return if (Repo.validRefName(merge)) merge else null;
    if (!std.mem.startsWith(u8, merge, "refs/heads/")) return null;
    const Refspec = @import("fetch.zig").Refspec;
    const rsection = std.fmt.allocPrint(a, "remote \"{s}\"", .{remote}) catch return null;
    const lines = git_config.all(a, config, rsection, "fetch") catch return null;
    var specs: std.ArrayList(Refspec) = .empty;
    for (lines) |l| if (Refspec.parse(l)) |spec| specs.append(a, spec) catch return null;
    const up = if (specs.items.len == 0)
        std.fmt.allocPrint(a, "refs/remotes/{s}/{s}", .{ remote, merge["refs/heads/".len..] }) catch return null
    else blk: {
        // git's upstream lookup, not fetch's selection: negative
        // refspecs and ones with no destination are passed over, never
        // ending it (#478 review).
        const buf = a.alloc(u8, 512) catch return null;
        for (specs.items) |spec| {
            if (spec.negative or spec.dst.len == 0) continue;
            if (spec.map(buf, merge)) |d| break :blk d;
        }
        return null;
    };
    return if (up.len > 0 and Repo.validRefName(up)) up else null;
}

/// A name `git branch` would take (and that needs no quoting in the
/// config).
pub fn validBranchName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200 or name[0] == '-' or std.mem.eql(u8, name, "HEAD")) return false;
    if (std.mem.indexOfScalar(u8, name, '"') != null) return false;
    var buf: [256]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "refs/heads/{s}", .{name}) catch return false;
    return Repo.validRefName(full);
}

// Counting.

pub const Apart = struct {
    /// Commits reachable from the first, not from the second.
    ahead: u32,
    /// From the second, not the first.
    behind: u32,
};

/// How far `a` and `b` are apart; null past `max_walk` commits.
pub fn apart(gpa: std.mem.Allocator, repo: *Repo, a: Oid, b: Oid) Error!?Apart {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var w: Walk = .{ .a = arena.allocator(), .repo = repo };
    try w.add(a, 1);
    try w.add(b, 2);
    var walked: usize = 0;
    // Done once what's left is reachable from both, and a few after
    // that, as git does (`SLOP`): a commit dated before its parent may
    // still be marked from the other side.
    var slop: u32 = 5;
    while (w.queue.items.len > 0) {
        var newest: usize = 0;
        var live = false;
        for (w.queue.items, 0..) |q, i| {
            const m = w.marks.get(q).?;
            if (m.flags != 3) live = true;
            if (m.time > w.marks.get(w.queue.items[newest]).?.time) newest = i;
        }
        if (!live) {
            if (slop == 0) break;
            slop -= 1;
        }
        const oid = w.queue.swapRemove(newest);
        const m = w.marks.getPtr(oid).?;
        if (m.done) continue;
        m.done = true;
        walked += 1;
        if (walked > max_walk) return null;
        const flags = m.flags;
        for (m.parents) |p| try w.add(p, flags);
    }
    // The cut-off may leave a mark short of ancestors walked earlier
    // (their child dated before them): each mark carried down to every
    // ancestor seen until none changes, bounded by what was walked.
    var stack: std.ArrayList(Oid) = .empty;
    var all = w.marks.keyIterator();
    while (all.next()) |k| try stack.append(w.a, k.*);
    while (stack.pop()) |oid| {
        const m = w.marks.get(oid).?;
        for (m.parents) |p| if (w.marks.getPtr(p)) |pm| if (pm.flags | m.flags != pm.flags) {
            pm.flags |= m.flags;
            try stack.append(w.a, p);
        };
    }
    var out: Apart = .{ .ahead = 0, .behind = 0 };
    var it = w.marks.valueIterator();
    while (it.next()) |m| switch (m.flags) {
        1 => out.ahead += 1,
        2 => out.behind += 1,
        else => {},
    };
    return out;
}

/// Whether `ancestor` is `of` or reachable from it; null past
/// `max_walk` commits.
pub fn isAncestor(gpa: std.mem.Allocator, repo: *Repo, ancestor: Oid, of: Oid) Error!?bool {
    const ap = (try apart(gpa, repo, ancestor, of)) orelse return null;
    return ap.ahead == 0;
}

const Walk = struct {
    a: std.mem.Allocator,
    repo: *Repo,
    marks: std.AutoHashMapUnmanaged(Oid, Mark) = .empty,
    queue: std.ArrayList(Oid) = .empty,

    const Mark = struct { flags: u2, done: bool, time: i64, parents: []const Oid };

    /// `oid` marked reachable from `flag`'s side; queued when that's new
    /// to it (again when walked already, so its parents learn it too).
    fn add(w: *Walk, oid: Oid, flag: u2) Error!void {
        if (w.marks.getPtr(oid)) |m| {
            if (m.flags | flag == m.flags) return;
            m.flags |= flag;
            if (m.done) {
                m.done = false;
                try w.queue.append(w.a, oid);
            }
            return;
        }
        // A commit not there (a shallow clone's edge) ends its line.
        const c = (try w.repo.read(w.a, oid)) orelse {
            try w.marks.put(w.a, oid, .{ .flags = flag, .done = true, .time = 0, .parents = &.{} });
            return;
        };
        if (c.kind != .commit) return error.Malformed;
        const parsed = try object.Commit.parse(c.data);
        var parents: std.ArrayList(Oid) = .empty;
        var it = parsed.parents;
        while (it.next()) |p| try parents.append(w.a, p);
        try w.marks.put(w.a, oid, .{ .flags = flag, .done = false, .time = object.Commit.time(c.data) orelse 0, .parents = parents.items });
        try w.queue.append(w.a, oid);
    }
};

// Writing.

/// What the ref must hold for a write to go ahead.
pub const Expect = union(enum) {
    any,
    /// No such ref yet.
    absent,
    is: Oid,
};

/// `name` ("refs/heads/x") set to `oid`, through its lock.
pub fn writeRef(repo: *Repo, name: []const u8, oid: Oid, expect: Expect) Error!void {
    if (!Repo.validRefName(name) or !std.mem.startsWith(u8, name, "refs/")) return error.BadName;
    var lock = try RefLock.take(repo, name);
    defer lock.drop(repo);
    try check(repo, name, expect);
    const hex = object.hex(oid);
    try lock.commit(repo, &(hex ++ "\n".*));
}

fn check(repo: *Repo, name: []const u8, expect: Expect) Error!void {
    const now = try repo.resolve(name);
    switch (expect) {
        .any => {},
        .absent => if (now != null) return error.Exists,
        .is => |want| if (now == null or !std.mem.eql(u8, &now.?, &want)) return error.Changed,
    }
}

/// A line appended to `name`'s reflog (`HEAD`'s in this worktree's git
/// folder, a branch's in the common one): `<old> <new> <who>\t<why>`,
/// `who` a signature (`Name <email> time zone`), the zero id for a ref
/// made; control characters in either made spaces, so it stays one
/// line. Written in a work tree's repository (git's
/// `core.logAllRefUpdates` default) or where the log is there already.
/// Never through a link (a repository may ship `logs/HEAD` linked to a
/// file of the user's): each folder under the git folder must be one,
/// the log a regular file, opened without following links and beneath
/// the git folder. A log that can't or mayn't be written is said in the
/// log and left (git warns and goes on too: the ref has moved).
pub fn appendReflog(repo: *Repo, name: []const u8, old: ?Oid, new: Oid, who: []const u8, why: []const u8) void {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rel = std.fmt.bufPrint(&rb, "logs/{s}", .{name}) catch return;
    var base = std.Io.Dir.cwd().openDir(repo.io, if (std.mem.eql(u8, name, "HEAD")) repo.git_dir else repo.common_dir, .{}) catch return;
    defer base.close(repo.io);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(repo.gpa);
    const zero: Oid = @splat(0);
    line.print(repo.gpa, "{s} {s} ", .{ &object.hex(old orelse zero), &object.hex(new) }) catch return;
    for (who) |c| line.append(repo.gpa, if (c < 0x20 or c == 0x7f) ' ' else c) catch return;
    line.append(repo.gpa, '\t') catch return;
    for (why) |c| line.append(repo.gpa, if (c < 0x20 or c == 0x7f) ' ' else c) catch return;
    line.append(repo.gpa, '\n') catch return;
    // Each folder on the way a folder, not a link; made when missing.
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel, at, '/')) |slash| : (at = slash + 1) {
        const dir = rel[0..slash];
        const st = base.statFile(repo.io, dir, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => blk: {
                if (repo.work_tree == null) return;
                base.createDir(repo.io, dir, .default_dir) catch |ce| return glog.warn("reflog {s}: {t}", .{ name, ce });
                break :blk base.statFile(repo.io, dir, .{ .follow_symlinks = false }) catch return;
            },
            else => return glog.warn("reflog {s}: {t}", .{ name, e }),
        };
        if (st.kind != .directory) return glog.warn("reflog {s}: {s} isn't a folder (a link?): not written", .{ name, dir });
    }
    // A regular file before it's opened: a FIFO would hold the open.
    if (base.statFile(repo.io, rel, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .file) return glog.warn("reflog {s}: not a regular file (a link?): not written", .{name});
    } else |_| {}
    const file = base.openFile(repo.io, rel, .{ .mode = .write_only, .follow_symlinks = false, .resolve_beneath = true }) catch |e| switch (e) {
        error.FileNotFound => if (repo.work_tree == null) return else base.createFile(repo.io, rel, .{ .exclusive = true, .truncate = false, .resolve_beneath = true }) catch |ce| return glog.warn("reflog {s}: {t}", .{ name, ce }),
        else => return glog.warn("reflog {s}: {t} (a link?): not written", .{ name, e }),
    };
    defer file.close(repo.io);
    const st = file.stat(repo.io) catch |e| return glog.warn("reflog {s}: {t}", .{ name, e });
    if (st.kind != .file) return glog.warn("reflog {s}: not a regular file: not written", .{name});
    const len = file.length(repo.io) catch |e| return glog.warn("reflog {s}: {t}", .{ name, e });
    file.writePositionalAll(repo.io, line.items, len) catch |e| glog.warn("reflog {s}: {t}", .{ name, e });
}

/// `name` deleted, loose and packed, with its reflog; folders it leaves
/// empty under `refs/` removed.
pub fn deleteRef(repo: *Repo, name: []const u8, expect: Expect) Error!void {
    if (!Repo.validRefName(name) or !std.mem.startsWith(u8, name, "refs/")) return error.BadName;
    var lock = try RefLock.take(repo, name);
    defer lock.drop(repo);
    try check(repo, name, expect);
    const cwd = std.Io.Dir.cwd();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ repo.common_dir, name }) catch return error.Unwritable;
    // The packed line first: while the loose file is there it's what the
    // ref reads, so a packed-refs lock held leaves the ref as it was.
    try unpack(repo, name);
    cwd.deleteFile(repo.io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return error.Unwritable,
    };
    // Its lock gone before its folders are pruned (it sits in them).
    lock.drop(repo);
    var log_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&log_buf, "{s}/logs/{s}", .{ repo.common_dir, name })) |log| {
        cwd.deleteFile(repo.io, log) catch {};
        pruneFolders(repo, log, "logs/refs");
    } else |_| {}
    pruneFolders(repo, path, "refs");
}

/// Empty folders from `path`'s up to (not including) `<common>/<stop>`
/// removed.
fn pruneFolders(repo: *Repo, path: []const u8, stop: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const top = std.fmt.bufPrint(&buf, "{s}/{s}", .{ repo.common_dir, stop }) catch return;
    var dir = std.fs.path.dirname(path) orelse return;
    while (dir.len > top.len and std.mem.startsWith(u8, dir, top)) {
        std.Io.Dir.cwd().deleteDir(repo.io, dir) catch return; // not empty
        dir = std.fs.path.dirname(dir) orelse return;
    }
}

/// `name`'s line (and its peeled line) taken out of `packed-refs`,
/// through `packed-refs.lock`.
fn unpack(repo: *Repo, name: []const u8) Error!void {
    const gpa = repo.gpa;
    const cwd = std.Io.Dir.cwd();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/packed-refs", .{repo.common_dir}) catch return error.Unwritable;
    var lock = try FileLock.take(repo, path);
    defer lock.drop(repo);
    const text = cwd.readFileAlloc(repo.io, path, gpa, .limited(256 << 20)) catch |e| return switch (e) {
        error.FileNotFound => {},
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
    defer gpa.free(text);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var found = false;
    var skip_peel = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        if (skip_peel and line.len > 0 and line[0] == '^') continue;
        skip_peel = false;
        if (line.len > 41 and line[40] == ' ' and std.mem.eql(u8, std.mem.trimEnd(u8, line[41..], "\r"), name)) {
            found = true;
            skip_peel = true;
            continue;
        }
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    if (found) try lock.commit(repo, out.items);
}

/// HEAD pointed at `branch` (`ref: refs/heads/<branch>`), or at a commit
/// when null.
pub fn setHead(repo: *Repo, branch: ?[]const u8, oid: ?Oid) Error!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/HEAD", .{repo.git_dir}) catch return error.Unwritable;
    var lock = try FileLock.take(repo, path);
    defer lock.drop(repo);
    var text_buf: [300]u8 = undefined;
    const text = if (branch) |b| blk: {
        if (!validBranchName(b)) return error.BadName;
        break :blk std.fmt.bufPrint(&text_buf, "ref: refs/heads/{s}\n", .{b}) catch return error.BadName;
    } else std.fmt.bufPrint(&text_buf, "{s}\n", .{&object.hex(oid orelse return error.BadName)}) catch unreachable;
    try lock.commit(repo, text);
}

/// A lock held across work that must not race the ref (#470: a checkout
/// between reading a branch and moving HEAD or it): taken, the work
/// done, then committed or dropped. Another git meanwhile gets `Locked`.
pub const Held = struct {
    file: FileLock,

    /// HEAD's lock (`<git dir>/HEAD.lock`, this worktree's).
    pub fn head(repo: *Repo) Error!Held {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/HEAD", .{repo.git_dir}) catch return error.Unwritable;
        return .{ .file = try FileLock.take(repo, path) };
    }

    /// Ref `name`'s lock ("refs/heads/x").
    pub fn ref(repo: *Repo, name: []const u8) Error!Held {
        if (!Repo.validRefName(name) or !std.mem.startsWith(u8, name, "refs/")) return error.BadName;
        return .{ .file = (try RefLock.take(repo, name)).file };
    }

    /// HEAD held: pointed at `branch`, or at `oid` when null, as `setHead`.
    pub fn setHead(h: *Held, repo: *Repo, branch: ?[]const u8, oid: ?Oid) Error!void {
        var text_buf: [300]u8 = undefined;
        try h.file.commit(repo, try headText(&text_buf, branch, oid));
    }

    /// A ref held: set to `oid` when it holds what `expect` says.
    pub fn writeRef(h: *Held, repo: *Repo, name: []const u8, oid: Oid, expect: Expect) Error!void {
        try check(repo, name, expect);
        const hex = object.hex(oid);
        try h.file.commit(repo, &(hex ++ "\n".*));
    }

    /// Let go uncommitted (nothing once committed).
    pub fn drop(h: *Held, repo: *Repo) void {
        h.file.drop(repo);
    }
};

fn headText(buf: []u8, branch: ?[]const u8, oid: ?Oid) Error![]const u8 {
    if (branch) |b| {
        if (!validBranchName(b)) return error.BadName;
        return std.fmt.bufPrint(buf, "ref: refs/heads/{s}\n", .{b}) catch error.BadName;
    }
    return std.fmt.bufPrint(buf, "{s}\n", .{&object.hex(oid orelse return error.BadName)}) catch error.BadName;
}

/// A new branch `name` at `oid`.
pub fn createBranch(gpa: std.mem.Allocator, repo: *Repo, name: []const u8, oid: Oid) Error!void {
    if (!validBranchName(name)) return error.BadName;
    try clashCheck(gpa, repo, name, null);
    var buf: [256]u8 = undefined;
    try writeRef(repo, std.fmt.bufPrint(&buf, "refs/heads/{s}", .{name}) catch return error.BadName, oid, .absent);
}

/// A branch named `name` or one it would sit under or over ("a" and
/// "a/b" can't both be: one is a file, the other a folder). `except`: the
/// branch being renamed, which goes.
fn clashCheck(gpa: std.mem.Allocator, repo: *Repo, name: []const u8, except: ?[]const u8) Error!void {
    // Every branch looked at, not the listing's first `max_refs`: each
    // folder above the name as a branch, then anything under it.
    var rb: [300]u8 = undefined;
    var k: usize = 0;
    while (k <= name.len) : (k += 1) {
        if (k < name.len and name[k] != '/') continue;
        const at = name[0..k];
        if (except) |e| if (std.mem.eql(u8, at, e)) continue;
        const ref = std.fmt.bufPrint(&rb, "refs/heads/{s}", .{at}) catch return error.BadName;
        if ((repo.resolve(ref) catch null) != null) return error.Exists;
    }
    if (try anyUnder(gpa, repo, name, except)) return error.Exists;
    // A folder left of refs with none in it isn't a clash.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/refs/heads/{s}", .{ repo.common_dir, name }) catch return error.BadName;
    pruneEmpty(repo, path);
}

fn under(child: []const u8, parent: []const u8) bool {
    return child.len > parent.len and std.mem.startsWith(u8, child, parent) and child[parent.len] == '/';
}

/// An empty folder tree at `path` removed (a branch deleted by another
/// tool may leave one).
fn pruneEmpty(repo: *Repo, path: []const u8) void {
    std.Io.Dir.cwd().deleteDir(repo.io, path) catch {};
}

/// Branch `old` renamed `new`: the ref, its upstream's section in the
/// config, HEAD when it named `old`.
pub fn renameBranch(gpa: std.mem.Allocator, repo: *Repo, old: []const u8, new: []const u8) Error!void {
    if (!validBranchName(old) or !validBranchName(new)) return error.BadName;
    if (std.mem.eql(u8, old, new)) return;
    var ob: [256]u8 = undefined;
    var nb: [256]u8 = undefined;
    const old_ref = std.fmt.bufPrint(&ob, "refs/heads/{s}", .{old}) catch return error.BadName;
    const new_ref = std.fmt.bufPrint(&nb, "refs/heads/{s}", .{new}) catch return error.BadName;
    const oid = (try repo.resolve(old_ref)) orelse return error.Changed;
    try clashCheck(gpa, repo, new, old);
    // The config's and HEAD's locks taken first: one held stops it before
    // any ref moves.
    var config = try takeConfig(repo);
    defer config.drop(repo);
    var hb: [512]u8 = undefined;
    const head = repo.head(&hb) catch null;
    const checked_out = if (head) |h| (if (h.branch) |b| std.mem.eql(u8, b, old) else false) else false;
    // Another worktree's HEAD would be left naming a branch gone (#469).
    if (try outElsewhere(repo, old)) return error.CheckedOut;
    var head_lock: ?FileLock = if (checked_out) try takeHead(repo) else null;
    defer if (head_lock) |*l| l.drop(repo);
    const config_text = try prepareConfig(repo, &config, .{ .rename = .{ old, new } });
    defer gpa.free(config_text);
    const nested = under(new, old) or under(old, new);
    try moveRef(repo, old_ref, new_ref, oid, nested);
    // From here a failure puts the branch back as it was (in the order its
    // names allow), and says so when that fails too.
    config.commit(repo, config_text) catch |e| {
        moveRef(repo, new_ref, old_ref, oid, nested) catch return error.Unwritable;
        return e;
    };
    if (head_lock) |*l| {
        var tb: [300]u8 = undefined;
        l.commit(repo, std.fmt.bufPrint(&tb, "ref: refs/heads/{s}\n", .{new}) catch unreachable) catch |e| {
            // HEAD can't follow: the branch (and its config) put back
            // where HEAD names it.
            moveRef(repo, new_ref, old_ref, oid, nested) catch return error.Unwritable;
            editConfig(repo, .{ .rename = .{ new, old } }) catch return error.Unwritable;
            return e;
        };
    }
}

/// The branch at `from` moved to `to` (both at `oid`). `nested` (one's
/// file the other's folder): `from` goes first and comes back if `to`
/// can't be made; else `to` is made first.
fn moveRef(repo: *Repo, from: []const u8, to: []const u8, oid: Oid, nested: bool) Error!void {
    if (nested) {
        try deleteRef(repo, from, .{ .is = oid });
        writeRef(repo, to, oid, .absent) catch |e| {
            writeRef(repo, from, oid, .absent) catch return error.Unwritable;
            return e;
        };
    } else {
        try writeRef(repo, to, oid, .absent);
        deleteRef(repo, from, .{ .is = oid }) catch |e| {
            deleteRef(repo, to, .{ .is = oid }) catch return error.Unwritable;
            return e;
        };
    }
}

/// Whether any branch sits under `name/` (loose or packed), but `except`.
fn anyUnder(gpa: std.mem.Allocator, repo: *Repo, name: []const u8, except: ?[]const u8) Error!bool {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = std.fmt.bufPrint(&pb, "refs/heads/{s}/", .{name}) catch return error.BadName;
    // Packed: every line read.
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const packed_path = std.fmt.bufPrint(&path_buf, "{s}/packed-refs", .{repo.common_dir}) catch return error.Unreadable;
    if (std.Io.Dir.cwd().readFileAlloc(repo.io, packed_path, gpa, .limited(256 << 20))) |text| {
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len <= 41 or line[40] != ' ') continue;
            const ref = std.mem.trimEnd(u8, line[41..], "\r");
            if (!std.mem.startsWith(u8, ref, prefix)) continue;
            if (except) |e| if (std.mem.eql(u8, ref["refs/heads/".len..], e)) continue;
            return true;
        }
    } else |e| switch (e) {
        error.FileNotFound => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    }
    // Loose: a file anywhere in the folder, at most `max_refs` looked at.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/{s}", .{ repo.common_dir, prefix[0 .. prefix.len - 1] }) catch return error.BadName;
    var dir = std.Io.Dir.cwd().openDir(repo.io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(repo.io);
    var walker = dir.walk(gpa) catch return error.OutOfMemory;
    defer walker.deinit();
    var n: usize = 0;
    while (walker.next(repo.io) catch null) |e| : (n += 1) {
        if (n > max_refs) return true; // too many to look through: taken as a clash
        if (e.kind != .file) continue;
        if (std.mem.endsWith(u8, e.basename, ".lock")) continue;
        if (except) |x| {
            var eb: [std.fs.max_path_bytes]u8 = undefined;
            const full = std.fmt.bufPrint(&eb, "{s}/{s}", .{ name, e.path }) catch continue;
            if (std.mem.eql(u8, full, x)) continue;
        }
        return true;
    }
    return false;
}

/// Branch `name` deleted (`expect` as it was listed), its config section
/// with it.
pub fn deleteBranch(repo: *Repo, name: []const u8, expect: Oid) Error!void {
    if (!validBranchName(name)) return error.BadName;
    // The config's lock first: held, nothing is deleted.
    var config = try takeConfig(repo);
    defer config.drop(repo);
    // Never the branch checked out, as it is now (HEAD read again here).
    var hb: [512]u8 = undefined;
    const head = repo.head(&hb) catch null;
    if (head) |h| if (h.branch) |b| if (std.mem.eql(u8, b, name)) return error.CheckedOut;
    if (try outElsewhere(repo, name)) return error.CheckedOut;
    const config_text = try prepareConfig(repo, &config, .{ .drop = name });
    defer repo.gpa.free(config_text);
    var buf: [256]u8 = undefined;
    const ref = std.fmt.bufPrint(&buf, "refs/heads/{s}", .{name}) catch return error.BadName;
    try deleteRef(repo, ref, .{ .is = expect });
    config.commit(repo, config_text) catch |e| {
        writeRef(repo, ref, expect, .absent) catch return error.Unwritable;
        return e;
    };
}

/// Whether a linked worktree (`<common>/worktrees/*/HEAD`) has branch
/// `name` checked out; one whose HEAD can't be read taken as having it.
/// Whether a worktree other than this one has branch `name` checked
/// out (one that can't be read counts).
pub fn checkedOutElsewhere(repo: *Repo, name: []const u8) Error!bool {
    return outElsewhere(repo, name);
}

fn outElsewhere(repo: *Repo, name: []const u8) Error!bool {
    // The worktree in use left out (its HEAD is the caller's to judge),
    // by its real path; the main worktree's HEAD and each linked one's
    // read (#469).
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const self = sb[0 .. std.Io.Dir.cwd().realPathFile(repo.io, repo.git_dir, &sb) catch return true];
    if (try headNames(repo, repo.common_dir, self, name)) return true;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&db, "{s}/worktrees", .{repo.common_dir}) catch return error.Unreadable;
    // None is no linked worktree; one that can't be read might hide one.
    var dir = std.Io.Dir.cwd().openDir(repo.io, dir_path, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => true,
    };
    defer dir.close(repo.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (it.next(repo.io) catch return true) |e| : (n += 1) {
        if (n > max_refs) return true;
        if (e.kind != .directory) continue;
        var wb: [std.fs.max_path_bytes]u8 = undefined;
        const wp = std.fmt.bufPrint(&wb, "{s}/{s}", .{ dir_path, e.name }) catch return true;
        if (try headNames(repo, wp, self, name)) return true;
    }
    return false;
}

/// Whether the git folder `dir` (not `self`, a real path) has HEAD on
/// branch `name`.
fn headNames(repo: *Repo, dir: []const u8, self: []const u8, name: []const u8) Error!bool {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const real = rb[0 .. std.Io.Dir.cwd().realPathFile(repo.io, dir, &rb) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => true,
    }];
    if (std.mem.eql(u8, real, self)) return false;
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const hp = std.fmt.bufPrint(&hb, "{s}/HEAD", .{real}) catch return true;
    var tb: [512]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(repo.io, hp, &tb) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => true,
    };
    const t = std.mem.trimEnd(u8, text, "\r\n ");
    return std.mem.startsWith(u8, t, "ref: refs/heads/") and std.mem.eql(u8, t["ref: refs/heads/".len..], name);
}

/// The repository's `config` locked (`config.lock`).
pub fn takeConfig(repo: *Repo) Error!FileLock {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return FileLock.take(repo, std.fmt.bufPrint(&buf, "{s}/config", .{repo.common_dir}) catch return error.Unwritable);
}

fn takeHead(repo: *Repo) Error!FileLock {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return FileLock.take(repo, std.fmt.bufPrint(&buf, "{s}/HEAD", .{repo.git_dir}) catch return error.Unwritable);
}

/// Branch `name` set to track `upstream` (a remote's "origin/main").
pub fn setUpstream(repo: *Repo, name: []const u8, remote: []const u8, branch: []const u8) Error!void {
    if (!validBranchName(name) or !validBranchName(branch) or remote.len == 0 or std.mem.indexOfAny(u8, remote, "\"\n\\ ") != null) return error.BadName;
    try editConfig(repo, .{ .track = .{ .name = name, .remote = remote, .branch = branch } });
}

const ConfigEdit = union(enum) {
    rename: [2][]const u8,
    drop: []const u8,
    track: struct { name: []const u8, remote: []const u8, branch: []const u8 },
};

/// The config rewritten through `config.lock`.
fn editConfig(repo: *Repo, edit: ConfigEdit) Error!void {
    var lock = try takeConfig(repo);
    defer lock.drop(repo);
    try editConfigHeld(repo, &lock, edit);
}

/// The config rewritten through `lock`, its `config.lock` already held.
fn editConfigHeld(repo: *Repo, lock: *FileLock, edit: ConfigEdit) Error!void {
    const out = try prepareConfig(repo, lock, edit);
    defer repo.gpa.free(out);
    try lock.commit(repo, out);
}

/// The config's text with the edit made, read through `lock`'s path (its
/// lock held): worked out before a ref moves, so a config that can't be
/// read or edited stops the change first (#469).
fn prepareConfig(repo: *Repo, lock: *FileLock, edit: ConfigEdit) Error![]u8 {
    const gpa = repo.gpa;
    const path = lock.path[0..lock.path_len];
    const text = std.Io.Dir.cwd().readFileAlloc(repo.io, path, gpa, .limited(max_config)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
    defer gpa.free(text);
    return edited(gpa, text, edit);
}

/// `text` with the edit made: a `[branch "<name>"]` section's header
/// renamed, or each such section dropped, or the branch's section
/// written anew at the end.
fn edited(gpa: std.mem.Allocator, text: []const u8, edit: ConfigEdit) error{OutOfMemory}![]u8 {
    const target = switch (edit) {
        .rename => |r| r[0],
        .drop => |d| d,
        .track => |t| t.name,
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_target = false;
    var tracked = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0 and t[0] == '[') {
            in_target = isBranchHeader(t, target);
            const tail = headerTail(t);
            if (in_target) switch (edit) {
                .rename => |r| {
                    try writeHeader(gpa, &out, r[1], tail);
                    continue;
                },
                .drop => continue,
                .track => |tr| {
                    // The section kept, its other keys too; the upstream
                    // written under its first header.
                    if (!isComment(tail) and (keyIs(tail, "remote") or keyIs(tail, "merge")))
                        try writeHeader(gpa, &out, tr.name, "")
                    else {
                        try out.appendSlice(gpa, line);
                        try out.append(gpa, '\n');
                    }
                    if (!tracked) try writeTracking(gpa, &out, tr.remote, tr.branch);
                    tracked = true;
                    continue;
                },
            };
        } else if (in_target) switch (edit) {
            .rename => {},
            .drop => continue,
            .track => if (keyIs(t, "remote") or keyIs(t, "merge")) continue,
        };
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    switch (edit) {
        .track => |tr| if (!tracked) {
            try writeHeader(gpa, &out, tr.name, "");
            try writeTracking(gpa, &out, tr.remote, tr.branch);
        },
        else => {},
    }
    return out.toOwnedSlice(gpa);
}

/// `[branch "<name>"]`, the name's `"` and `\\` escaped as git writes
/// them, then `tail` (a comment or key that was after the old header).
fn writeHeader(gpa: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, tail: []const u8) !void {
    try out.appendSlice(gpa, "[branch \"");
    for (name) |c| {
        if (c == '"' or c == '\\') try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
    try out.appendSlice(gpa, "\"]");
    if (tail.len > 0) {
        try out.append(gpa, ' ');
        try out.appendSlice(gpa, tail);
    }
    try out.append(gpa, '\n');
}

fn writeTracking(gpa: std.mem.Allocator, out: *std.ArrayList(u8), remote: []const u8, branch: []const u8) !void {
    try out.appendSlice(gpa, "\tremote = ");
    try writeValue(gpa, out, remote);
    try out.appendSlice(gpa, "\n\tmerge = ");
    const merge = try std.fmt.allocPrint(gpa, "refs/heads/{s}", .{branch});
    defer gpa.free(merge);
    try writeValue(gpa, out, merge);
    try out.append(gpa, '\n');
}

/// A value as git writes it: quoted when a `#` or `;` would start a
/// comment, `"` and `\\` escaped.
pub fn writeValue(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: []const u8) !void {
    const quote = std.mem.indexOfAny(u8, v, "#;\"\\") != null;
    if (quote) try out.append(gpa, '"');
    for (v) |c| {
        if (c == '"' or c == '\\') try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
    if (quote) try out.append(gpa, '"');
}

/// A `key = value` line for `key`, case aside.
fn keyIs(line: []const u8, key: []const u8) bool {
    const end = std.mem.indexOfAny(u8, line, "= \t") orelse line.len;
    return std.ascii.eqlIgnoreCase(line[0..end], key);
}

/// `[branch "<name>"]`, a comment or key after it allowed; the name's quotes
/// read as git reads them (a `]` inside them the name's).
fn isBranchHeader(t: []const u8, name: []const u8) bool {
    const end = git_config.headerEnd(t) orelse return false;
    return git_config.headerIs(t[1..end], "branch", name);
}

/// What follows a header's `]` on its line: a comment, or a key git reads
/// in that section (#469); empty when nothing.
fn headerTail(t: []const u8) []const u8 {
    const end = git_config.headerEnd(t) orelse return "";
    return std.mem.trim(u8, t[end + 1 ..], " \t");
}

fn isComment(tail: []const u8) bool {
    return tail.len == 0 or tail[0] == '#' or tail[0] == ';';
}

/// `<path>.lock` held: created exclusively, renamed over `path` to
/// commit, deleted when dropped uncommitted.
pub const FileLock = struct {
    path: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    lock: [std.fs.max_path_bytes]u8 = undefined,
    lock_len: usize = 0,
    held: bool = false,

    pub fn take(repo: *Repo, path: []const u8) Error!FileLock {
        var l: FileLock = .{};
        if (path.len + 5 > l.lock.len) return error.Unwritable;
        @memcpy(l.path[0..path.len], path);
        l.path_len = path.len;
        const lp = std.fmt.bufPrint(&l.lock, "{s}.lock", .{path}) catch return error.Unwritable;
        l.lock_len = lp.len;
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |d| cwd.createDirPath(repo.io, d) catch return error.Unwritable;
        const file = cwd.createFile(repo.io, lp, .{ .exclusive = true }) catch |e| return switch (e) {
            error.PathAlreadyExists => error.Locked,
            else => error.Unwritable,
        };
        file.close(repo.io);
        l.held = true;
        return l;
    }

    pub fn commit(l: *FileLock, repo: *Repo, data: []const u8) Error!void {
        const cwd = std.Io.Dir.cwd();
        const lp = l.lock[0..l.lock_len];
        cwd.writeFile(repo.io, .{ .sub_path = lp, .data = data }) catch return error.Unwritable;
        cwd.rename(lp, cwd, l.path[0..l.path_len], repo.io) catch return error.Unwritable;
        l.held = false;
    }

    pub fn drop(l: *FileLock, repo: *Repo) void {
        if (l.held) std.Io.Dir.cwd().deleteFile(repo.io, l.lock[0..l.lock_len]) catch {};
        l.held = false;
    }
};

const RefLock = struct {
    file: FileLock,

    fn take(repo: *Repo, name: []const u8) Error!RefLock {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ repo.common_dir, name }) catch return error.Unwritable;
        return .{ .file = try FileLock.take(repo, path) };
    }

    fn commit(l: *RefLock, repo: *Repo, data: []const u8) Error!void {
        return l.file.commit(repo, data);
    }

    fn drop(l: *RefLock, repo: *Repo) void {
        l.file.drop(repo);
    }
};

// Tests: each against git itself.

const testing = std.testing;

/// Runs git in `dir` (null: not installed, the test skipped); its stdout.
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

/// A repository: main with three commits, `side` off the first with two
/// of its own, `topic/a` at main, a remote's branches (one packed),
/// `main` tracking origin/main one commit behind it; committed at fixed
/// times one apart so the walk's order is git's.
pub fn writeBranchRepo(root: []const u8) !void {
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    for ([_][]const u8{ "a", "b", "c" }, 0..) |file, i| {
        if (i == 1) try gitDo(root, &.{ "branch", "side" });
        try commitAt(root, file, &t);
    }
    try gitDo(root, &.{ "checkout", "-q", "side" });
    try commitAt(root, "s1", &t);
    try commitAt(root, "s2", &t);
    try gitDo(root, &.{ "checkout", "-q", "main" });
    try gitDo(root, &.{ "branch", "topic/a" });
    try gitDo(root, &.{ "update-ref", "refs/remotes/origin/main", "main~1" });
    try gitDo(root, &.{ "update-ref", "refs/remotes/origin/old", "side" });
    try gitDo(root, &.{ "pack-refs", "--all" });
    try gitDo(root, &.{ "update-ref", "refs/remotes/origin/main", "main~1" }); // loose too
    try gitDo(root, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    try gitDo(root, &.{ "config", "remote.origin.url", "/nowhere" });
    try gitDo(root, &.{ "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*" });
    try gitDo(root, &.{ "config", "branch.main.remote", "origin" });
    try gitDo(root, &.{ "config", "branch.main.merge", "refs/heads/main" });
}

fn commitAt(root: []const u8, file: []const u8, t: *u32) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = file, .data = file });
    try gitDo(root, &.{ "add", file });
    var c_buf: [64]u8 = undefined;
    var a_buf: [64]u8 = undefined;
    const c = try std.fmt.bufPrint(&c_buf, "GIT_COMMITTER_DATE={d} +0000", .{t.*});
    const au = try std.fmt.bufPrint(&a_buf, "GIT_AUTHOR_DATE={d} +0000", .{t.*});
    t.* += 1;
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "env", c, au, "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", file }, .cwd = .{ .path = root } });
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
}

fn openRepo(root: []const u8) !Repo {
    return (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
}

test "branches listed as git lists them: loose over packed, a remote's HEAD left out, main's upstream" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    var b = try list(testing.allocator, &r);
    defer b.deinit();
    const want = (try git(root, &.{ "for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads", "refs/remotes" })).?;
    defer testing.allocator.free(want);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (b.local) |x| try got.print(testing.allocator, "{s} {s}\n", .{ x.name, &object.hex(x.oid) });
    for (b.remote) |x| try got.print(testing.allocator, "{s} {s}\n", .{ x.name, &object.hex(x.oid) });
    // git lists origin/HEAD as "origin": a symbolic ref, left out here.
    var want_lines: std.ArrayList(u8) = .empty;
    defer want_lines.deinit(testing.allocator);
    var lines = std.mem.splitScalar(u8, want, '\n');
    while (lines.next()) |l| if (l.len > 0 and !std.mem.startsWith(u8, l, "origin ")) {
        try want_lines.appendSlice(testing.allocator, l);
        try want_lines.append(testing.allocator, '\n');
    };
    try testing.expectEqualStrings(want_lines.items, got.items);
    const main = b.findLocal("main").?;
    try testing.expectEqualStrings("refs/remotes/origin/main", main.upstream.?);
    try testing.expect(b.findLocal("side").?.upstream == null);
}

test "a child dated before its parent's history: the common mark reaches every ancestor walked (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try gitDo(root, &.{ "init", "-q" });
    var t: u32 = 1_700_000_000;
    for ([_][]const u8{ "a0", "a1", "a2", "a3", "a4", "a5", "a6" }) |f| try commitAt(root, f, &t);
    try gitDo(root, &.{ "branch", "a" });
    var early: u32 = 1_600_000_000;
    try commitAt(root, "b", &early);
    var r = try openRepo(root);
    defer r.deinit();
    const a = (try r.resolve("refs/heads/a")).?;
    const b = (try r.resolve("refs/heads/main")).?;
    const got = (try apart(testing.allocator, &r, a, b)).?;
    try testing.expectEqual(@as(u32, 0), got.ahead);
    try testing.expectEqual(@as(u32, 1), got.behind);
    try testing.expect((try isAncestor(testing.allocator, &r, a, b)).?);
}

test "ahead and behind as git rev-list --left-right --count counts them; ancestors" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    const pairs = [_][2][]const u8{ .{ "main", "side" }, .{ "side", "main" }, .{ "main", "origin/main" }, .{ "topic/a", "main" }, .{ "origin/old", "main" } };
    for (pairs) |p| {
        var spec_buf: [64]u8 = undefined;
        const spec = try std.fmt.bufPrint(&spec_buf, "{s}...{s}", .{ p[0], p[1] });
        const want = (try git(root, &.{ "rev-list", "--left-right", "--count", spec })).?;
        defer testing.allocator.free(want);
        const a = try resolveShort(&r, p[0]);
        const b = try resolveShort(&r, p[1]);
        const got = (try apart(testing.allocator, &r, a, b)).?;
        var got_buf: [32]u8 = undefined;
        try testing.expectEqualStrings(std.mem.trimEnd(u8, want, "\n"), try std.fmt.bufPrint(&got_buf, "{d}\t{d}", .{ got.ahead, got.behind }));
    }
    try testing.expect((try isAncestor(testing.allocator, &r, try resolveShort(&r, "origin/main"), try resolveShort(&r, "main"))).?);
    try testing.expect(!(try isAncestor(testing.allocator, &r, try resolveShort(&r, "side"), try resolveShort(&r, "main"))).?);
}

fn resolveShort(r: *Repo, short: []const u8) !Oid {
    var buf: [128]u8 = undefined;
    const name = if (std.mem.indexOfScalar(u8, short, '/') != null and std.mem.startsWith(u8, short, "origin/"))
        try std.fmt.bufPrint(&buf, "refs/remotes/{s}", .{short})
    else
        try std.fmt.bufPrint(&buf, "refs/heads/{s}", .{short});
    return (try r.resolve(name)).?;
}

test "branches made, renamed and deleted as git sees them: packed ones too, HEAD and the config following" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    const main_oid = try resolveShort(&r, "main");
    try createBranch(testing.allocator, &r, "new/one", main_oid);
    try testing.expectError(error.Exists, createBranch(testing.allocator, &r, "new/one", main_oid));
    try testing.expectError(error.Exists, createBranch(testing.allocator, &r, "new", main_oid)); // a folder of branches
    try testing.expectError(error.Exists, createBranch(testing.allocator, &r, "topic/a/b", main_oid)); // under a branch
    try testing.expectError(error.BadName, createBranch(testing.allocator, &r, "bad..name", main_oid));
    try testing.expectError(error.BadName, createBranch(testing.allocator, &r, "-x", main_oid));
    // main renamed while checked out: HEAD and its upstream follow. main
    // is packed (pack-refs --all) and has no loose file.
    try renameBranch(testing.allocator, &r, "main", "trunk");
    try deleteBranch(&r, "topic/a", main_oid); // packed only
    // side deleted, then a branch where its folder would be.
    try testing.expectError(error.Changed, deleteBranch(&r, "side", main_oid));
    try deleteBranch(&r, "new/one", main_oid);
    try createBranch(testing.allocator, &r, "new", main_oid);
    const refs = (try git(root, &.{ "for-each-ref", "--format=%(refname)", "refs/heads" })).?;
    defer testing.allocator.free(refs);
    try testing.expectEqualStrings("refs/heads/new\nrefs/heads/side\nrefs/heads/trunk\n", refs);
    const head = (try git(root, &.{ "symbolic-ref", "HEAD" })).?;
    defer testing.allocator.free(head);
    try testing.expectEqualStrings("refs/heads/trunk\n", head);
    const up = (try git(root, &.{ "rev-parse", "--abbrev-ref", "trunk@{upstream}" })).?;
    defer testing.allocator.free(up);
    try testing.expectEqualStrings("origin/main\n", up);
    const fsck = (try git(root, &.{ "fsck", "--no-progress" })).?;
    testing.allocator.free(fsck);
    // A lock held: refused, nothing changed.
    var lock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock = try std.fmt.bufPrint(&lock_buf, "{s}/.git/refs/heads/side.lock", .{root});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = lock, .data = "" });
    try testing.expectError(error.Locked, deleteBranch(&r, "side", try resolveShort(&r, "side")));
    try std.Io.Dir.cwd().deleteFile(testing.io, lock);
    // Tracking a remote's branch.
    try setUpstream(&r, "side", "origin", "old");
    const side_up = (try git(root, &.{ "rev-parse", "--abbrev-ref", "side@{upstream}" })).?;
    defer testing.allocator.free(side_up);
    try testing.expectEqualStrings("origin/old\n", side_up);
    try setHead(&r, "side", null);
    const head2 = (try git(root, &.{ "symbolic-ref", "HEAD" })).?;
    defer testing.allocator.free(head2);
    try testing.expectEqualStrings("refs/heads/side\n", head2);
}

test "a held lock stops a branch edit before anything moves; deleting keeps the ref whole; nested renames; folders pruned (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    const main = (try r.resolve("refs/heads/main")).?;
    const side = (try r.resolve("refs/heads/side")).?;
    // HEAD.lock held: renaming the branch checked out changes nothing.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD.lock", .data = "" });
    try testing.expectError(error.Locked, renameBranch(testing.allocator, &r, "main", "trunk"));
    try tmp.dir.deleteFile(testing.io, ".git/HEAD.lock");
    try testing.expect((try r.resolve("refs/heads/main")) != null);
    try testing.expect((try r.resolve("refs/heads/trunk")) == null);
    // config.lock held: neither a rename nor a delete happens.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/config.lock", .data = "" });
    try testing.expectError(error.Locked, renameBranch(testing.allocator, &r, "side", "other"));
    try testing.expectError(error.Locked, deleteBranch(&r, "side", side));
    try tmp.dir.deleteFile(testing.io, ".git/config.lock");
    try testing.expect((try r.resolve("refs/heads/side")) != null);
    // A ref loose over a packed one, packed-refs locked: still the loose one.
    try gitDo(root, &.{ "pack-refs", "--all" });
    try gitDo(root, &.{ "update-ref", "refs/heads/side", "main" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/packed-refs.lock", .data = "" });
    try testing.expectError(error.Locked, deleteRef(&r, "refs/heads/side", .{ .is = main }));
    try tmp.dir.deleteFile(testing.io, ".git/packed-refs.lock");
    try testing.expectEqualSlices(u8, &main, &(try r.resolve("refs/heads/side")).?);
    // A branch renamed under its own name and back, as git does.
    try renameBranch(testing.allocator, &r, "side", "side/sub");
    try testing.expectEqualSlices(u8, &main, &(try r.resolve("refs/heads/side/sub")).?);
    try renameBranch(testing.allocator, &r, "side/sub", "side");
    try testing.expectEqualSlices(u8, &main, &(try r.resolve("refs/heads/side")).?);
    // Deleting a/b/c prunes a/b and a.
    try createBranch(testing.allocator, &r, "a/b/c", main);
    try deleteBranch(&r, "a/b/c", main);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, ".git/refs/heads/a", .{}));
    // The branch checked out isn't deleted.
    try testing.expectError(error.CheckedOut, deleteBranch(&r, "main", main));
}

test "Held (#470): HEAD and a ref held across work: another writer Locked meanwhile, committed as setHead and writeRef do, dropped leaves them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    const main = (try r.resolve("refs/heads/main")).?;
    const side = (try r.resolve("refs/heads/side")).?;
    var h = try Held.head(&r);
    defer h.drop(&r);
    try testing.expectError(error.Locked, setHead(&r, "side", null));
    try h.setHead(&r, "side", null);
    const head = (try git(root, &.{ "symbolic-ref", "HEAD" })).?;
    defer testing.allocator.free(head);
    try testing.expectEqualStrings("refs/heads/side\n", head);
    var m = try Held.ref(&r, "refs/heads/main");
    try testing.expectError(error.Locked, writeRef(&r, "refs/heads/main", side, .any));
    try testing.expectError(error.Changed, m.writeRef(&r, "refs/heads/main", side, .{ .is = side }));
    m.drop(&r);
    m = try Held.ref(&r, "refs/heads/main");
    try m.writeRef(&r, "refs/heads/main", side, .{ .is = main });
    m.drop(&r);
    try testing.expectEqualDeep(side, (try r.resolve("refs/heads/main")).?);
    testing.allocator.free((try git(root, &.{ "fsck", "--no-progress" })).?);
}

test "a clash is found past the listing's cap: packed branches all read (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    const main = (try r.resolve("refs/heads/main")).?;
    // A packed-refs file with more branches than the list keeps, `zz` last.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "# pack-refs with: peeled fully-peeled sorted \n");
    for (0..max_refs + 1) |i| try text.print(testing.allocator, "{s} refs/heads/b{d:0>6}\n", .{ &object.hex(main), i });
    try text.print(testing.allocator, "{s} refs/heads/zz\n", .{&object.hex(main)});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/packed-refs", .data = text.items });
    try testing.expectError(error.Exists, createBranch(testing.allocator, &r, "zz/child", main));
}

test "config edits keep a section's other keys, quote what git would, find quoted headers (#469)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Tracking keeps `rebase`, and a `#` in a name survives the round trip.
    const text = "[branch \"topic#1\"]\n\trebase = true\n\tremote = old\n";
    const tracked = try edited(a, text, .{ .track = .{ .name = "topic#1", .remote = "origin", .branch = "topic#1" } });
    try testing.expectEqualStrings("true", (try git_config.get(a, tracked, "branch \"topic#1\"", "rebase")).?);
    try testing.expectEqualStrings("origin", (try git_config.get(a, tracked, "branch \"topic#1\"", "remote")).?);
    try testing.expectEqualStrings("refs/heads/topic#1", (try git_config.get(a, tracked, "branch \"topic#1\"", "merge")).?);
    try testing.expectEqualStrings("refs/remotes/origin/topic#1", upstreamOf(a, tracked, "topic#1").?);
    // A quoted merge value names the branch it says.
    try testing.expectEqualStrings("refs/remotes/origin/release", upstreamOf(a, "[branch \"main\"]\n\tremote = \"origin\"\n\tmerge = \"refs/heads/release\"\n", "main").?);
    // A `]` inside the quotes is the name's: renamed and dropped.
    const odd = "[branch \"part]1\"]\n\tremote = origin\n";
    const renamed = try edited(a, odd, .{ .rename = .{ "part]1", "whole" } });
    try testing.expectEqualStrings("origin", (try git_config.get(a, renamed, "branch \"whole\"", "remote")).?);
    const dropped = try edited(a, odd, .{ .drop = "part]1" });
    try testing.expect((try git_config.get(a, dropped, "branch \"part]1\"", "remote")) == null);
}

test "config edits: a branch's section renamed, dropped, written anew; other sections kept" {
    const text = "[core]\n\tbare = false\n[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n[branch \"mainline\"]\n\tremote = x\n";
    const renamed = try edited(testing.allocator, text, .{ .rename = .{ "main", "trunk" } });
    defer testing.allocator.free(renamed);
    try testing.expectEqualStrings("[core]\n\tbare = false\n[branch \"trunk\"]\n\tremote = origin\n\tmerge = refs/heads/main\n[branch \"mainline\"]\n\tremote = x\n", renamed);
    const dropped = try edited(testing.allocator, text, .{ .drop = "main" });
    defer testing.allocator.free(dropped);
    try testing.expectEqualStrings("[core]\n\tbare = false\n[branch \"mainline\"]\n\tremote = x\n", dropped);
    const tracked = try edited(testing.allocator, text, .{ .track = .{ .name = "main", .remote = "up", .branch = "dev" } });
    defer testing.allocator.free(tracked);
    try testing.expectEqualStrings("[core]\n\tbare = false\n[branch \"main\"]\n\tremote = up\n\tmerge = refs/heads/dev\n[branch \"mainline\"]\n\tremote = x\n", tracked);
}

test "config edits find a header with a comment or a key after it on its line (#469)" {
    const text = "[branch \"side\"] # note\n\tmerge = refs/heads/side\n[branch \"two\"] remote = origin\n\tmerge = refs/heads/two\n";
    const renamed = try edited(testing.allocator, text, .{ .rename = .{ "side", "s2" } });
    defer testing.allocator.free(renamed);
    try testing.expectEqualStrings("[branch \"s2\"] # note\n\tmerge = refs/heads/side\n[branch \"two\"] remote = origin\n\tmerge = refs/heads/two\n", renamed);
    const dropped = try edited(testing.allocator, text, .{ .drop = "two" });
    defer testing.allocator.free(dropped);
    try testing.expectEqualStrings("[branch \"side\"] # note\n\tmerge = refs/heads/side\n", dropped);
    const renamed2 = try edited(testing.allocator, text, .{ .rename = .{ "two", "t2" } });
    defer testing.allocator.free(renamed2);
    try testing.expectEqualStrings("[branch \"side\"] # note\n\tmerge = refs/heads/side\n[branch \"t2\"] remote = origin\n\tmerge = refs/heads/two\n", renamed2);
    const tracked = try edited(testing.allocator, text, .{ .track = .{ .name = "two", .remote = "up", .branch = "dev" } });
    defer testing.allocator.free(tracked);
    try testing.expectEqualStrings("[branch \"side\"] # note\n\tmerge = refs/heads/side\n[branch \"two\"]\n\tremote = up\n\tmerge = refs/heads/dev\n", tracked);
}

test "a config that can't be edited stops a rename or delete before any ref moves; a branch another worktree has out isn't deleted (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeBranchRepo(root);
    var r = try openRepo(root);
    defer r.deinit();
    const main_oid = try resolveShort(&r, "main");
    try createBranch(testing.allocator, &r, "spare", main_oid);
    {
        // A config past max_config: read, it'd fail after the refs moved.
        const config = try tmp.dir.readFileAlloc(testing.io, ".git/config", testing.allocator, .unlimited);
        defer testing.allocator.free(config);
        const big = try testing.allocator.alloc(u8, max_config + 2);
        defer testing.allocator.free(big);
        @memset(big, '\n');
        big[0] = '#';
        var f = try tmp.dir.createFile(testing.io, ".git/config", .{});
        try f.writeStreamingAll(testing.io, config);
        try f.writeStreamingAll(testing.io, big);
        f.close(testing.io);
        defer tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/config", .data = config }) catch {};
        try testing.expectError(error.Unreadable, renameBranch(testing.allocator, &r, "spare", "spare2"));
        try testing.expectError(error.Unreadable, deleteBranch(&r, "spare", main_oid));
        try testing.expect(try r.resolve("refs/heads/spare") != null);
        try testing.expect(try r.resolve("refs/heads/spare2") == null);
    }
    var wb: [std.fs.max_path_bytes]u8 = undefined;
    const wt = try std.fmt.bufPrint(&wb, "{s}/wt", .{root});
    try gitDo(root, &.{ "worktree", "add", "-q", wt, "spare" });
    try testing.expectError(error.CheckedOut, deleteBranch(&r, "spare", main_oid));
    try testing.expectError(error.CheckedOut, renameBranch(testing.allocator, &r, "spare", "spare3"));
    try testing.expect(try r.resolve("refs/heads/spare") != null);
    // From the linked worktree: the main worktree's branch is out there;
    // its own branch is its HEAD's, renamed with it.
    var w = try openRepo(wt);
    defer w.deinit();
    try testing.expectError(error.CheckedOut, renameBranch(testing.allocator, &w, "main", "main2"));
    try testing.expectError(error.CheckedOut, deleteBranch(&w, "main", main_oid));
    // The worktree list unreadable: refused, it might name one.
    {
        var gb: [std.fs.max_path_bytes]u8 = undefined;
        const wts = try std.fmt.bufPrint(&gb, "{s}/.git/worktrees", .{root});
        try std.Io.Dir.cwd().setFilePermissions(testing.io, wts, .fromMode(0o000), .{});
        defer std.Io.Dir.cwd().setFilePermissions(testing.io, wts, .fromMode(0o755), .{}) catch {};
        if (std.Io.Dir.cwd().openDir(testing.io, wts, .{ .iterate = true })) |d| {
            var dd = d;
            dd.close(testing.io); // root: nothing to show
        } else |_| try testing.expectError(error.CheckedOut, renameBranch(testing.allocator, &r, "topic/a", "topic/b"));
    }
    try renameBranch(testing.allocator, &w, "spare", "spare4");
    const head = (try git(wt, &.{ "symbolic-ref", "HEAD" })).?;
    defer testing.allocator.free(head);
    try testing.expectEqualStrings("refs/heads/spare4\n", head);
}

test "upstreamOf (#478 review): branch.<name>.merge mapped through the remote's fetch refspecs, as git's @{upstream}" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = "[remote \"origin\"]\n\turl = x\n\tfetch = +refs/heads/main:refs/remotes/origin/integration\n";
    const branch = "[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n";
    try testing.expectEqualStrings("refs/remotes/origin/integration", upstreamOf(a, remote ++ branch, "main").?);
    // No refspec maps it: no remote-tracking ref, no upstream.
    try testing.expect(upstreamOf(a, remote ++ "[branch \"side\"]\n\tremote = origin\n\tmerge = refs/heads/side\n", "side") == null);
    // A local upstream as it is.
    try testing.expectEqualStrings("refs/heads/main", upstreamOf(a, "[branch \"x\"]\n\tremote = .\n\tmerge = refs/heads/main\n", "x").?);
    // A negative refspec, or one with no destination, before the usual
    // one: passed over, as git's @{upstream} (it fetches nothing there,
    // but the upstream is still origin/main).
    for ([_][]const u8{ "^refs/heads/main", "refs/heads/main" }) |first| {
        const c = try std.fmt.allocPrint(a, "[remote \"origin\"]\n\turl = x\n\tfetch = {s}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n", .{first});
        try testing.expectEqualStrings("refs/remotes/origin/main", upstreamOf(a, try std.mem.concat(a, u8, &.{ c, branch }), "main").?);
    }
}
