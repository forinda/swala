// SPDX-License-Identifier: MIT

//! Committing (#328), from scratch as staging is: the index's stage-0
//! entries written as tree objects (https://git-scm.com/book/en/v2/Git-Internals-Git-Objects:
//! `<mode> <name>\0<20-byte id>` each, in git's order, a folder sorting
//! as its name and `/`), the tree and HEAD's commit as a commit object
//! (https://git-scm.com/docs/signature-format: `tree`, `parent`,
//! `author` and `committer` lines, a blank line, the message), then the
//! branch moved through its lock (https://git-scm.com/docs/api-lockfile)
//! and a reflog line appended to it and to HEAD's
//! (https://git-scm.com/docs/git-reflog). The objects are written first
//! and the ref last, by a rename: a crash anywhere leaves the branch as
//! it was (the objects then only unreachable, which `git gc` drops).
//!
//! As `git commit -m`: the message cleaned up as `--cleanup=whitespace`
//! (`cleanup`), refused empty; nothing staged refused ("nothing to
//! commit"), as are a detached HEAD, a merge, rebase, cherry-pick or
//! revert under way (`sequence.zig`: those are finished with git's
//! `--continue`), and unmerged paths. `amend` replaces HEAD's commit:
//! its parents and author kept, a new committer.
//!
//! Hooks (https://git-scm.com/docs/githooks) are the caller's to run:
//! `hook` finds one (`core.hooksPath`, else the git folder's `hooks/`).
// ponytail: no `GIT_AUTHOR_*`/`GIT_COMMITTER_*` environment, no
// `i18n.commitEncoding`, no signing (`commit.gpgSign`); the zone is
// libc's (`localZone`), +0000 on Windows. An index entry with
// `intent_to_add` is left out of the tree, as git does.

const std = @import("std");
const builtin = @import("builtin");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const index = @import("index.zig");
const write = @import("write.zig");
const refs = @import("refs.zig");
const sequence = @import("sequence.zig");

const Oid = object.Oid;

/// A commit's message, at most this big.
pub const max_message = 1 << 20;

pub const Error = refs.Error || write.Error || error{
    /// HEAD isn't on a branch.
    Detached,
    /// A merge, rebase, cherry-pick or revert is under way.
    InProgress,
    /// The index has paths in conflict.
    Unmerged,
    /// The tree is HEAD's (or empty on a branch with no commit yet).
    NothingToCommit,
    /// The message is empty once cleaned up.
    EmptyMessage,
    /// `amend` on a branch with no commit.
    NoCommitToAmend,
    /// A name or email with `<`, `>` or a control character, or empty.
    BadIdentity,
    /// An index entry names an object the repository hasn't got.
    Missing,
};

/// Who and when: `Name <email> <time> <zone>`.
pub const Signature = struct {
    name: []const u8,
    email: []const u8,
    /// Seconds since the epoch.
    time: i64,
    /// Minutes east of UTC.
    zone: i16,

    pub fn valid(s: Signature) bool {
        return field(s.name) and field(s.email);
    }

    fn field(t: []const u8) bool {
        if (t.len == 0 or t.len > 1000 or !std.unicode.utf8ValidateSlice(t)) return false;
        for (t) |c| if (c < 0x20 or c == '<' or c == '>' or c == 0x7f) return false;
        return true;
    }

    pub fn format(s: Signature, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const z: u16 = @abs(s.zone);
        try w.print("{s} <{s}> {d} {c}{d:0>2}{d:0>2}", .{ s.name, s.email, s.time, @as(u8, if (s.zone < 0) '-' else '+'), z / 60, z % 60 });
    }
};

pub const Options = struct {
    /// The message as typed; cleaned up here.
    message: []const u8,
    committer: Signature,
    /// HEAD's commit replaced: its parents and author kept. An empty
    /// message keeps its message too.
    amend: bool = false,
    /// HEAD as it was when the commit was asked for (before its hooks
    /// ran): `Changed` when the branch or its commit differ now.
    expect: ?Expect = null,

    pub const Expect = struct {
        /// `refs/heads/` off.
        branch: []const u8,
        /// Null: the branch was unborn.
        parent: ?Oid,
    };
};

pub const Result = struct {
    oid: Oid,
    /// The branch moved (`refs/heads/` off).
    branch_buf: [256]u8 = undefined,
    branch_len: usize = 0,
    /// It had no commit before.
    initial: bool = false,

    pub fn branch(r: *const Result) []const u8 {
        return r.branch_buf[0..r.branch_len];
    }
};

/// The minutes east of UTC at `time` where swala runs: libc's local
/// time (`TZ`, else `/etc/localtime`), as git takes it.
pub fn localZone(time: i64) i16 {
    switch (builtin.os.tag) {
        .linux, .macos => {
            if (!builtin.link_libc) return 0;
            const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
            const c = struct {
                extern "c" fn localtime_r(t: *const std.c.time_t, out: *Tm) ?*Tm;
            };
            const t: std.c.time_t = @intCast(time);
            var tm: Tm = undefined;
            if (c.localtime_r(&t, &tm) == null) return 0;
            return @intCast(std.math.clamp(@divTrunc(tm.gmtoff, 60), -24 * 60, 24 * 60));
        },
        else => return 0,
    }
}

/// `text` as `git commit --cleanup=whitespace` leaves it: each line's
/// trailing spaces gone, blank lines at the start and end gone, runs of
/// blank lines made one, a newline at the end; empty when nothing's
/// left. In `a`.
pub fn cleanup(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var blank = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r\x0b\x0c");
        if (line.len == 0) {
            blank = out.items.len > 0;
            continue;
        }
        if (blank) try out.append(a, '\n');
        blank = false;
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

/// The index's stage-0 entries (sorted, as the index keeps them) written
/// as trees; the top one's id. Every entry's object must be there (a
/// submodule's commit aside), as `git write-tree` checks.
pub fn writeTree(r: *Repo, entries: []const index.Entry) Error!Oid {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(r.gpa);
    return (try subtree(r, entries, 0, &buf)) orelse write.writeObject(r, .tree, "");
}

/// The tree of `entries`, all under the folder their first `prefix`
/// bytes name; null when none is written (a folder of only intent-to-add
/// entries, left out as git does). `scratch` reused down the folders (each
/// level's bytes after its parent's).
fn subtree(r: *Repo, entries: []const index.Entry, prefix: usize, scratch: *std.ArrayList(u8)) Error!?Oid {
    const start = scratch.items.len;
    defer scratch.shrinkRetainingCapacity(start);
    var last: []const u8 = "";
    var i: usize = 0;
    while (i < entries.len) {
        const e = entries[i];
        if (e.stage != 0) return error.Unmerged;
        const rest = e.path[prefix..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            const dir = rest[0..slash];
            var j = i + 1;
            while (j < entries.len) : (j += 1) {
                const p = entries[j].path;
                if (p.len <= prefix + slash or p[prefix + slash] != '/' or !std.mem.eql(u8, p[prefix..][0..slash], dir)) break;
            }
            if (dir.len == 0 or std.mem.eql(u8, dir, last)) return error.Malformed;
            const below = entries[i..j];
            i = j;
            last = dir;
            const oid = (try subtree(r, below, prefix + slash + 1, scratch)) orelse continue;
            try scratch.print(r.gpa, "40000 {s}\x00", .{dir});
            try scratch.appendSlice(r.gpa, &oid);
            continue;
        }
        i += 1;
        if (e.intent_to_add) continue;
        switch (e.mode) {
            0o100644, 0o100755, 0o120000 => if (!(try r.has(e.oid))) return error.Missing,
            0o160000 => {},
            else => return error.Malformed,
        }
        if (rest.len == 0 or std.mem.eql(u8, rest, last)) return error.Malformed;
        try scratch.print(r.gpa, "{o} {s}\x00", .{ e.mode, rest });
        try scratch.appendSlice(r.gpa, &e.oid);
        last = rest;
    }
    if (scratch.items.len == start) return null;
    return try write.writeObject(r, .tree, scratch.items[start..]);
}

/// Commits the index on HEAD's branch: the trees and the commit written,
/// then the branch moved under its lock and HEAD's (a checkout meanwhile
/// waits), then the reflogs.
pub fn commit(gpa: std.mem.Allocator, r: *Repo, o: Options) Error!Result {
    if (!o.committer.valid()) return error.BadIdentity;
    if (o.message.len > max_message) return error.TooLarge;
    var out: Result = .{ .oid = undefined };
    var hb: [512]u8 = undefined;
    const head = try r.head(&hb);
    const branch = head.branch orelse return error.Detached;
    if (std.mem.startsWith(u8, branch, "refs/")) return error.Detached;
    if (sequence.inProgress(r.io, r.git_dir)) |op| if (op != .bisect) return error.InProgress;
    if (branch.len > out.branch_buf.len - "refs/heads/".len) return error.BadName;
    @memcpy(out.branch_buf[0..branch.len], branch);
    out.branch_len = branch.len;
    var rb: [300]u8 = undefined;
    const ref = std.fmt.bufPrint(&rb, "refs/heads/{s}", .{out.branch()}) catch return error.BadName;

    var head_lock = try refs.Held.head(r);
    defer head_lock.drop(r);
    var ref_lock = try refs.Held.ref(r, ref);
    defer ref_lock.drop(r);
    // HEAD as it is under the locks.
    var hb2: [512]u8 = undefined;
    const still = try r.head(&hb2);
    if (still.branch == null or !std.mem.eql(u8, still.branch.?, out.branch())) return error.Changed;
    const parent = try r.resolve(ref);
    if (o.expect) |x| {
        if (!std.mem.eql(u8, x.branch, out.branch())) return error.Changed;
        if ((x.parent == null) != (parent == null)) return error.Changed;
        if (x.parent != null and !std.mem.eql(u8, &x.parent.?, &parent.?)) return error.Changed;
    }
    out.initial = parent == null;
    if (o.amend and parent == null) return error.NoCommitToAmend;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // HEAD's commit: its tree, and for an amend its parents, author and
    // message.
    var old_tree: ?Oid = null;
    var old_parents: []const u8 = "";
    var old_author: ?[]const u8 = null;
    var old_message: []const u8 = "";
    if (parent) |p| {
        const obj = (try r.read(a, p)) orelse return error.Malformed;
        if (obj.kind != .commit) return error.Malformed;
        const c = try object.Commit.parse(obj.data);
        old_tree = c.tree;
        old_parents = c.parents.rest;
        const head_end = std.mem.indexOf(u8, obj.data, "\n\n") orelse obj.data.len;
        var lines = std.mem.splitScalar(u8, obj.data[0..head_end], '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "author ")) {
            old_author = line["author ".len..];
        };
        old_message = if (head_end + 2 <= obj.data.len) obj.data[head_end + 2 ..] else "";
    }
    var message = try cleanup(a, o.message);
    if (message.len == 0 and o.amend) message = try cleanup(a, old_message);
    if (message.len == 0) return error.EmptyMessage;

    var x = (r.readIndex(gpa) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    }) orelse index.Index{ .version = 2, .entries = &.{}, .arena = .init(gpa) };
    defer x.deinit();
    for (x.entries) |e| if (e.stage != 0) return error.Unmerged;
    const tree = try writeTree(r, x.entries);
    if (!o.amend) {
        if (old_tree) |t| {
            if (std.mem.eql(u8, &t, &tree)) return error.NothingToCommit;
        } else if (std.mem.eql(u8, &tree, &object.hash(.tree, ""))) return error.NothingToCommit;
    }

    var text: std.Io.Writer.Allocating = .init(a);
    const w = &text.writer;
    w.print("tree {s}\n", .{&object.hex(tree)}) catch return error.OutOfMemory;
    if (o.amend) {
        w.writeAll(old_parents) catch return error.OutOfMemory;
    } else if (parent) |p| w.print("parent {s}\n", .{&object.hex(p)}) catch return error.OutOfMemory;
    if (o.amend and old_author != null) {
        w.print("author {s}\n", .{old_author.?}) catch return error.OutOfMemory;
    } else w.print("author {f}\n", .{o.committer}) catch return error.OutOfMemory;
    w.print("committer {f}\n\n{s}", .{ o.committer, message }) catch return error.OutOfMemory;
    out.oid = try write.writeObject(r, .commit, text.written());

    // The reflogs' text made first: nothing fails once the branch moves.
    const subject = message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len];
    const verb = if (o.amend) "commit (amend)" else if (parent == null) "commit (initial)" else "commit";
    const why = try std.fmt.allocPrint(a, "{s}: {s}", .{ verb, subject });
    const who = try std.fmt.allocPrint(a, "{f}", .{o.committer});
    try ref_lock.writeRef(r, ref, out.oid, if (parent) |p| .{ .is = p } else .absent);
    // The reflogs once the branch has moved; one that can't be written
    // leaves the commit made (git says it and goes on too).
    refs.appendReflog(r, ref, parent, out.oid, who, why);
    refs.appendReflog(r, "HEAD", parent, out.oid, who, why);
    return out;
}

/// The hook `name` ("pre-commit") git would run: in `hooks_path`
/// (`core.hooksPath`: `~/` the home folder's, relative the work tree's,
/// empty none),
/// else the common git folder's `hooks/`; null when it isn't there or
/// isn't executable (git passes over those too). In `a`.
pub fn hook(a: std.mem.Allocator, r: *const Repo, name: []const u8, hooks_path: ?[]const u8, home: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const dir = if (hooks_path) |hp| blk: {
        // Set empty: git runs none (it looks for "/<name>").
        if (hp.len == 0) return null;
        if (std.mem.startsWith(u8, hp, "~/")) break :blk try std.fs.path.join(a, &.{ home orelse return null, hp[2..] });
        if (std.fs.path.isAbsolute(hp)) break :blk hp;
        break :blk try std.fs.path.join(a, &.{ r.work_tree orelse r.git_dir, hp });
    } else try std.fs.path.join(a, &.{ r.common_dir, "hooks" });
    const path = try std.fs.path.join(a, &.{ dir, name });
    const st = std.Io.Dir.cwd().statFile(r.io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        if (st.permissions.toMode() & 0o111 == 0) return null;
    }
    return path;
}

// Tests: against git itself.

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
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

fn expectGit(dir: []const u8, args: []const []const u8, want: []const u8) !void {
    const got = (try git(dir, args)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    git_dir: []u8 = "",
    r: Repo = undefined,

    /// A repository with one commit by git of `a.txt` (or none).
    fn init(f: *Fixture, first: bool) !void {
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.root = f.buf[0..try f.tmp.dir.realPathFile(testing.io, ".", &f.buf)];
        try gitDo(f.root, &.{ "init", "-q" });
        if (first) {
            try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
            try gitDo(f.root, &.{ "add", "." });
            try gitDo(f.root, &.{ "commit", "-q", "-m", "first" });
        }
        f.git_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.git", .{f.root});
        f.r = try Repo.open(testing.allocator, testing.io, f.git_dir, f.root, .{});
    }

    fn deinit(f: *Fixture) void {
        f.r.deinit();
        testing.allocator.free(f.git_dir);
        f.tmp.cleanup();
    }

    /// The repository opened afresh (what's cached dropped).
    fn reopen(f: *Fixture) !void {
        f.r.deinit();
        f.r = try Repo.open(testing.allocator, testing.io, f.git_dir, f.root, .{});
    }
};

const me: Signature = .{ .name = "Ada Lovelace", .email = "ada@example.org", .time = 1_700_000_000, .zone = 150 };

test "a tree written from the index is git's own write-tree, names that sort around a folder too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(true);
    defer f.deinit();
    for ([_][]const u8{ "a.b", "a/x", "a/y/z", "a0", "a-b", "b/c/d/e", "exec.sh" }) |p| {
        if (std.fs.path.dirname(p)) |d| try f.tmp.dir.createDirPath(testing.io, d);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = p, .data = p });
    }
    try gitDo(f.root, &.{ "update-index", "--add", "a.b", "a/x", "a/y/z", "a0", "a-b", "b/c/d/e", "exec.sh" });
    try gitDo(f.root, &.{ "update-index", "--chmod=+x", "exec.sh" });
    try f.tmp.dir.symLink(testing.io, "a.txt", "link", .{});
    try gitDo(f.root, &.{ "add", "link" });
    try f.reopen();
    var x = (try f.r.readIndex(testing.allocator)).?;
    defer x.deinit();
    const ours = try writeTree(&f.r, x.entries);
    const theirs = (try git(f.root, &.{"write-tree"})).?;
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, theirs, "\n"), &object.hex(ours));
}

test "a folder of only intent-to-add files is left out of the tree, as git write-tree does (#479 review)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(true);
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "new/deep");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "new/deep/n.txt", .data = "n\n" });
    try gitDo(f.root, &.{ "add", "-N", "new/deep/n.txt" });
    try f.reopen();
    var x = (try f.r.readIndex(testing.allocator)).?;
    defer x.deinit();
    const ours = try writeTree(&f.r, x.entries);
    const theirs = (try git(f.root, &.{"write-tree"})).?;
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, theirs, "\n"), &object.hex(ours));
}

test "a commit by swala, as git reads it: log, fsck --strict, status, the reflog" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(true);
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "two\n" });
    try f.tmp.dir.createDirPath(testing.io, "src");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/new.zig", .data = "new\n" });
    try write.stage(&f.r, "a.txt", "two\n", false);
    try write.stage(&f.r, "src/new.zig", "new\n", false);
    const before = (try git(f.root, &.{ "rev-parse", "HEAD" })).?;
    defer testing.allocator.free(before);
    const res = try commit(testing.allocator, &f.r, .{ .message = "\n\nSubject line   \n\n\n\nBody here.\t\n\n", .committer = me });
    try testing.expectEqualStrings("main", res.branch());
    try testing.expect(!res.initial);
    try expectGit(f.root, &.{ "rev-parse", "HEAD" }, &(object.hex(res.oid) ++ "\n".*));
    const log = (try git(f.root, &.{ "log", "-1", "--format=%P%n%an <%ae> %at %ai%n%cn <%ce> %ct%n%B" })).?;
    defer testing.allocator.free(log);
    const want = try std.fmt.allocPrint(testing.allocator, "{s}Ada Lovelace <ada@example.org> 1700000000 2023-11-15 00:43:20 +0230\nAda Lovelace <ada@example.org> 1700000000\nSubject line\n\nBody here.\n\n", .{before});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, log);
    try gitDo(f.root, &.{ "fsck", "--strict", "--no-dangling" });
    try expectGit(f.root, &.{ "status", "--porcelain" }, "");
    try expectGit(f.root, &.{ "reflog", "-1", "--format=%gs", "main" }, "commit: Subject line\n");
    try expectGit(f.root, &.{ "reflog", "-1", "--format=%gs", "HEAD" }, "commit: Subject line\n");
}

test "the first commit on an unborn branch, then an amend keeping its author and parents" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(false);
    defer f.deinit();
    try testing.expectError(error.NothingToCommit, commit(testing.allocator, &f.r, .{ .message = "empty", .committer = me }));
    try testing.expectError(error.NoCommitToAmend, commit(testing.allocator, &f.r, .{ .message = "x", .committer = me, .amend = true }));
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try write.stage(&f.r, "a.txt", "one\n", false);
    const first = try commit(testing.allocator, &f.r, .{ .message = "start", .committer = me });
    try testing.expect(first.initial);
    try expectGit(f.root, &.{ "log", "--format=%P|%s" }, "|start\n");
    try expectGit(f.root, &.{ "reflog", "-1", "--format=%gs", "main" }, "commit (initial): start\n");
    // Amended by someone else later: the author stays Ada's.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "b\n" });
    try write.stage(&f.r, "b.txt", "b\n", false);
    var later = me;
    later.name = "Bob";
    later.time += 60;
    const amended = try commit(testing.allocator, &f.r, .{ .message = "", .committer = later, .amend = true });
    try expectGit(f.root, &.{ "log", "--format=%P|%an %at|%cn %ct|%s" }, "|Ada Lovelace 1700000000|Bob 1700000060|start\n");
    try expectGit(f.root, &.{ "ls-tree", "--name-only", "HEAD" }, "a.txt\nb.txt\n");
    try expectGit(f.root, &.{ "rev-parse", "HEAD" }, &(object.hex(amended.oid) ++ "\n".*));
    try expectGit(f.root, &.{ "reflog", "-1", "--format=%gs", "main" }, "commit (amend): start\n");
    try gitDo(f.root, &.{ "fsck", "--strict", "--no-dangling" });
    // Nothing staged now: refused, the branch where it was.
    try testing.expectError(error.NothingToCommit, commit(testing.allocator, &f.r, .{ .message = "again", .committer = me }));
    try testing.expectError(error.EmptyMessage, commit(testing.allocator, &f.r, .{ .message = " \n\t\n", .committer = me }));
}

test "refused: a detached HEAD, a merge under way, unmerged paths, a bad identity" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(true);
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "two\n" });
    try write.stage(&f.r, "a.txt", "two\n", false);
    var bad = me;
    bad.email = "a>b";
    try testing.expectError(error.BadIdentity, commit(testing.allocator, &f.r, .{ .message = "m", .committer = bad }));
    try gitDo(f.root, &.{ "checkout", "-q", "--detach" });
    try testing.expectError(error.Detached, commit(testing.allocator, &f.r, .{ .message = "m", .committer = me }));
    try gitDo(f.root, &.{ "checkout", "-q", "main" });
    try gitDo(f.root, &.{ "commit", "-q", "-m", "two" });
    // A conflict: side changes a.txt too.
    try gitDo(f.root, &.{ "checkout", "-q", "-b", "side", "HEAD~1" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "side\n" });
    try gitDo(f.root, &.{ "commit", "-q", "-am", "side" });
    try gitDo(f.root, &.{ "checkout", "-q", "main" });
    // Its conflict expected: run without the helper's words on failure.
    const m = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "merge", "-q", "side" }, .cwd = .{ .path = f.root } });
    testing.allocator.free(m.stdout);
    testing.allocator.free(m.stderr);
    try f.reopen();
    try testing.expectError(error.InProgress, commit(testing.allocator, &f.r, .{ .message = "m", .committer = me }));
    // The merge state gone but the conflict left in the index.
    try f.tmp.dir.deleteFile(testing.io, ".git/MERGE_HEAD");
    try testing.expectError(error.Unmerged, commit(testing.allocator, &f.r, .{ .message = "m", .committer = me }));
}

test "a crash mid-write leaves the branch as it was: its lock held, refused, no reflog line" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(true);
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "two\n" });
    try write.stage(&f.r, "a.txt", "two\n", false);
    const before = (try git(f.root, &.{ "rev-parse", "main" })).?;
    defer testing.allocator.free(before);
    // What a write that stopped leaves: the branch's lock.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/refs/heads/main.lock", .data = "" });
    try testing.expectError(error.Locked, commit(testing.allocator, &f.r, .{ .message = "m", .committer = me }));
    try expectGit(f.root, &.{ "rev-parse", "main" }, before);
    try expectGit(f.root, &.{ "reflog", "-1", "--format=%gs", "main" }, "commit (initial): first\n");
    try f.tmp.dir.deleteFile(testing.io, ".git/refs/heads/main.lock");
    // HEAD's lock too (a checkout under way).
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD.lock", .data = "" });
    try testing.expectError(error.Locked, commit(testing.allocator, &f.r, .{ .message = "m", .committer = me }));
    try expectGit(f.root, &.{ "rev-parse", "main" }, before);
    try f.tmp.dir.deleteFile(testing.io, ".git/HEAD.lock");
    _ = try commit(testing.allocator, &f.r, .{ .message = "m", .committer = me });
    try gitDo(f.root, &.{ "fsck", "--strict", "--no-dangling" });
}

test "cleanup as git commit --cleanup=whitespace" {
    const cases = [_][2][]const u8{
        .{ "", "" },
        .{ " \n\t\n", "" },
        .{ "a", "a\n" },
        .{ "\n\na  \n\n\n\nb\t\n\n", "a\n\nb\n" },
        .{ "# kept\nx", "# kept\nx\n" },
        .{ "a\r\nb", "a\nb\n" },
    };
    for (cases) |c| {
        const got = try cleanup(testing.allocator, c[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}

test "a signature as git writes one; the zone within a day of UTC" {
    var b: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try w.print("{f}", .{Signature{ .name = "A", .email = "a@b", .time = 5, .zone = -330 }});
    try testing.expectEqualStrings("A <a@b> 5 -0530", w.buffered());
    try testing.expect(@abs(localZone(1_700_000_000)) <= 14 * 60);
}

test "the zone is the system's, as date +%z says" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // `date`, run with this process's TZ, for the same moment.
    const t: i64 = 1_700_000_000;
    var b: [32]u8 = undefined;
    const at = try std.fmt.bufPrint(&b, "@{d}", .{t});
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "date", "-d", at, "+%z" } }) catch return error.SkipZigTest;
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);
    const z = std.mem.trimEnd(u8, res.stdout, "\n");
    if (z.len != 5) return error.SkipZigTest;
    const hours = try std.fmt.parseInt(i16, z[1..3], 10);
    const mins = try std.fmt.parseInt(i16, z[3..5], 10);
    const want = (hours * 60 + mins) * @as(i16, if (z[0] == '-') -1 else 1);
    try testing.expectEqual(want, localZone(t));
}

test "a hook found where git looks: hooks/, core.hooksPath relative or under ~/, executable only" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = .{ .tmp = undefined };
    try f.init(true);
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(null, try hook(a, &f.r, "pre-commit", null, null));
    const exe: std.Io.File.Permissions = .fromMode(0o755);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/hooks/pre-commit", .data = "#!/bin/sh\n", .flags = .{ .permissions = exe } });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/hooks/commit-msg", .data = "#!/bin/sh\n" });
    const found = (try hook(a, &f.r, "pre-commit", null, null)).?;
    try testing.expect(std.mem.endsWith(u8, found, "/.git/hooks/pre-commit"));
    try testing.expect(std.fs.path.isAbsolute(found));
    // Not executable: git passes it over.
    try testing.expectEqual(null, try hook(a, &f.r, "commit-msg", null, null));
    try f.tmp.dir.createDirPath(testing.io, "tools/hooks");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "tools/hooks/commit-msg", .data = "#!/bin/sh\n", .flags = .{ .permissions = exe } });
    const rel = (try hook(a, &f.r, "commit-msg", "tools/hooks", null)).?;
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/tools/hooks/commit-msg", .{f.root}), rel);
    // hooksPath set: hooks/ isn't looked in.
    try testing.expectEqual(null, try hook(a, &f.r, "pre-commit", "tools/hooks", null));
    const home = (try hook(a, &f.r, "commit-msg", "~/hooks", f.root)) orelse null;
    try testing.expectEqual(null, home);
    try testing.expect((try hook(a, &f.r, "commit-msg", "~/tools/hooks", f.root)) != null);
    // Set empty: no hooks at all, as git (#479 review).
    try testing.expectEqual(null, try hook(a, &f.r, "pre-commit", "", null));
}

test "a reflog that's a link is never written through: logs/HEAD, a branch's log or the logs folder linked out (security review)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const out = ob[0..try outside.dir.realPathFile(testing.io, ".", &ob)];
    try outside.dir.writeFile(testing.io, .{ .sub_path = "bashrc", .data = "mine\n" });
    try outside.dir.createDirPath(testing.io, "logs/refs/heads");
    try outside.dir.writeFile(testing.io, .{ .sub_path = "logs/HEAD", .data = "mine\n" });
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const target = try std.fmt.bufPrint(&tb, "{s}/bashrc", .{out});
    for (0..3) |case| {
        var f: Fixture = .{ .tmp = undefined };
        try f.init(true);
        defer f.deinit();
        switch (case) {
            0 => {
                try f.tmp.dir.deleteFile(testing.io, ".git/logs/HEAD");
                try f.tmp.dir.symLink(testing.io, target, ".git/logs/HEAD", .{});
            },
            1 => {
                try f.tmp.dir.deleteFile(testing.io, ".git/logs/refs/heads/main");
                try f.tmp.dir.symLink(testing.io, target, ".git/logs/refs/heads/main", .{});
            },
            else => {
                try f.tmp.dir.deleteTree(testing.io, ".git/logs");
                var lb: [std.fs.max_path_bytes]u8 = undefined;
                try f.tmp.dir.symLink(testing.io, try std.fmt.bufPrint(&lb, "{s}/logs", .{out}), ".git/logs", .{});
            },
        }
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "two\n" });
        try write.stage(&f.r, "a.txt", "two\n", false);
        const prev = testing.log_level;
        testing.log_level = .err;
        defer testing.log_level = prev;
        // The commit made; the line left out.
        _ = try commit(testing.allocator, &f.r, .{ .message = "m", .committer = me });
        try expectGit(f.root, &.{ "log", "-1", "--format=%s" }, "m\n");
        const after = try outside.dir.readFileAlloc(testing.io, "bashrc", testing.allocator, .unlimited);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings("mine\n", after);
        const head = try outside.dir.readFileAlloc(testing.io, "logs/HEAD", testing.allocator, .unlimited);
        defer testing.allocator.free(head);
        try testing.expectEqualStrings("mine\n", head);
        try testing.expectError(error.FileNotFound, outside.dir.access(testing.io, "logs/refs/heads/main", .{}));
    }
}
