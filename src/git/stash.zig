// SPDX-License-Identifier: MIT

//! Stashes (#431), read from scratch: `refs/stash` and its reflog
//! (`logs/refs/stash`), one line per stash, the newest last, as `git
//! stash list` reads them (https://git-scm.com/docs/git-stash,
//! https://git-scm.com/docs/gitrepository-layout#Documentation/gitrepository-layout.txt-logs).
//! A line is `<old> <new> <name> <<email>> <time> <zone>\t<message>`;
//! stash@{0} is the last. A stash is a merge commit: its first parent
//! the commit it was made on, its second the index then, a third the
//! untracked files when they were included; its tree the work tree.
//! `changes` lists what it changed against its first parent, as `git
//! stash show --name-status --no-renames` does.
//!
//! Untrusted input: the reflog is bounded (`max_reflog`, `max_stashes`)
//! and a line that doesn't read refuses the whole list, so an index here
//! is always git's `stash@{n}`.
// ponytail: writing a stash (push, apply, pop, drop) is git's own
// commands for now (`view/stashes.zig`), until swala writes commits
// (#328) and checkouts (#421) itself; no rename detection in `changes`.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const status = @import("status.zig");
const index_file = @import("index.zig");

const Oid = object.Oid;

/// The reflog read at most this big,
pub const max_reflog = 16 << 20;
/// and at most this many stashes in it.
pub const max_stashes = 10_000;
/// The latest time a stash may say it was made: 9999-12-31.
pub const max_time = 253402300799;

pub const Stash = struct {
    /// n of `stash@{n}`: 0 the newest.
    index: u32,
    oid: Oid,
    /// The reflog's message: "WIP on main: 1a2b3c4 subject" or "On main:
    /// what was typed".
    message: []const u8,
    /// The branch it was made on, from the message; "(no branch)" when
    /// detached; null when the message doesn't say.
    branch: ?[]const u8,
    /// When it was made, seconds since the epoch.
    time: i64,
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    stashes: []Stash = &.{},

    pub fn deinit(l: *List) void {
        l.arena.deinit();
    }
};

pub const Error = status.Error;

/// The repository's stashes, newest first; none when it has no
/// `refs/stash`.
pub fn list(gpa: std.mem.Allocator, repo: *Repo) Error!List {
    var out: List = .{ .arena = .init(gpa) };
    errdefer out.arena.deinit();
    if ((try repo.resolve("refs/stash")) == null) return out;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/logs/refs/stash", .{repo.common_dir}) catch return error.Unreadable;
    const text = std.Io.Dir.cwd().readFileAlloc(repo.io, path, gpa, .limited(max_reflog)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => out,
        else => error.Unreadable,
    };
    defer gpa.free(text);
    out.stashes = try parse(out.arena.allocator(), text);
    return out;
}

/// The reflog's lines as stashes, newest first; `Malformed` when any
/// line doesn't read (or there are more than `max_stashes`).
pub fn parse(a: std.mem.Allocator, text: []const u8) Error![]Stash {
    var n: usize = 0;
    for (text) |c| n += @intFromBool(c == '\n');
    if (text.len > 0 and text[text.len - 1] != '\n') return error.Malformed;
    if (n > max_stashes) return error.Malformed;
    const out = try a.alloc(Stash, n);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var k: usize = 0;
    while (lines.next()) |line| {
        if (k == n) break; // the empty piece after the last newline
        // Newest last in the file: stash@{0} is the last line.
        out[n - 1 - k] = try parseLine(a, line, @intCast(n - 1 - k));
        k += 1;
    }
    return out;
}

fn parseLine(a: std.mem.Allocator, line: []const u8, index: u32) Error!Stash {
    if (line.len < 83 or line[40] != ' ' or line[81] != ' ') return error.Malformed;
    _ = object.parseHex(line[0..40]) orelse return error.Malformed;
    const oid = object.parseHex(line[41..81]) orelse return error.Malformed;
    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.Malformed;
    const who = line[82..tab];
    // "Name <email> 1700000000 +0000": the time after the last '>'.
    const close = std.mem.lastIndexOfScalar(u8, who, '>') orelse return error.Malformed;
    var it = std.mem.tokenizeScalar(u8, who[close + 1 ..], ' ');
    const time = std.fmt.parseInt(i64, it.next() orelse return error.Malformed, 10) catch return error.Malformed;
    if (time < 0 or time > max_time) return error.Malformed;
    const zone = it.next() orelse return error.Malformed;
    if (it.next() != null or zone.len != 5 or (zone[0] != '+' and zone[0] != '-')) return error.Malformed;
    const message = line[tab + 1 ..];
    if (!std.unicode.utf8ValidateSlice(message)) return error.Malformed;
    for (message) |c| if (c < 0x20 and c != '\t') return error.Malformed;
    return .{ .index = index, .oid = oid, .message = try a.dupe(u8, message), .branch = if (branchOf(message)) |b| try a.dupe(u8, b) else null, .time = time };
}

/// The branch git names in a stash's message: "WIP on <branch>: …" or
/// "On <branch>: …".
pub fn branchOf(message: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, message, "WIP on ")) message[7..] else if (std.mem.startsWith(u8, message, "On ")) message[3..] else return null;
    const colon = std.mem.indexOf(u8, rest, ": ") orelse (if (std.mem.endsWith(u8, rest, ":")) rest.len - 1 else return null);
    if (colon == 0) return null;
    return rest[0..colon];
}

/// What a stash changed, by path.
pub const Change = struct {
    path: []const u8,
    /// A (added), M (modified), D (deleted), T (type changed), as git's
    /// `--name-status`.
    code: u8,
    /// Before (the stash's first parent) and after; null where there's
    /// none.
    old: ?status.TreeFile = null,
    new: ?status.TreeFile = null,
};

/// The stash `oid`'s changes against the commit it was made on, sorted
/// by path; its untracked files too (as added) when `untracked` and it
/// has them. Everything in `a`.
pub fn changes(a: std.mem.Allocator, repo: *Repo, oid: Oid, untracked: bool) Error![]Change {
    const commit = (try repo.read(a, oid)) orelse return error.Malformed;
    if (commit.kind != .commit) return error.Malformed;
    var parents = (try object.Commit.parse(commit.data)).parents;
    const base = parents.next() orelse return error.Malformed;
    const index_commit = parents.next() orelse return error.Malformed;
    _ = index_commit;
    const third = parents.next();
    const before = try status.commitFiles(a, repo, base);
    var after = try status.commitFiles(a, repo, oid);
    if (untracked) if (third) |u| {
        const extra = try status.commitFiles(a, repo, u);
        if (extra.len > 0) {
            const all = try a.alloc(status.TreeFile, after.len + extra.len);
            @memcpy(all[0..after.len], after);
            @memcpy(all[after.len..], extra);
            std.mem.sort(status.TreeFile, all, {}, byPath);
            after = all;
        }
    };
    return between(a, before, after);
}

/// What commit `oid` changed against its first parent (none: an empty
/// tree), as `git show --name-status --no-renames` lists it (#575: Open
/// Commit).
pub fn commitChanges(a: std.mem.Allocator, repo: *Repo, oid: Oid) Error![]Change {
    const commit = (try repo.read(a, oid)) orelse return error.Malformed;
    if (commit.kind != .commit) return error.Malformed;
    var parents = (try object.Commit.parse(commit.data)).parents;
    const before: []const status.TreeFile = if (parents.next()) |p| try status.commitFiles(a, repo, p) else &.{};
    return between(a, before, try status.commitFiles(a, repo, oid));
}

/// Two sorted file lists' differences.
fn between(a: std.mem.Allocator, before: []const status.TreeFile, after: []const status.TreeFile) Error![]Change {
    // Paths git wouldn't write (`..`, absolute, `.git`) refused: they'd
    // be joined to the work tree.
    for ([_][]const status.TreeFile{ before, after }) |files| for (files) |x| if (!index_file.validPath(x.path)) return error.Malformed;
    var out: std.ArrayList(Change) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < before.len or j < after.len) {
        const order: std.math.Order = if (i == before.len) .gt else if (j == after.len) .lt else std.mem.order(u8, before[i].path, after[j].path);
        switch (order) {
            .lt => {
                try out.append(a, .{ .path = before[i].path, .code = 'D', .old = before[i] });
                i += 1;
            },
            .gt => {
                try out.append(a, .{ .path = after[j].path, .code = 'A', .new = after[j] });
                j += 1;
            },
            .eq => {
                const x = before[i];
                const y = after[j];
                if (x.mode & 0o170000 != y.mode & 0o170000) {
                    try out.append(a, .{ .path = x.path, .code = 'T', .old = x, .new = y });
                } else if (x.mode != y.mode or !std.mem.eql(u8, &x.oid, &y.oid)) {
                    try out.append(a, .{ .path = x.path, .code = 'M', .old = x, .new = y });
                }
                i += 1;
                j += 1;
            },
        }
    }
    return out.items;
}

fn byPath(_: void, x: status.TreeFile, y: status.TreeFile) bool {
    return std.mem.order(u8, x.path, y.path) == .lt;
}

// Tests, against git.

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

/// A repository with three stashes: one of the work tree (a change, a
/// deletion), one with a message and an untracked file included, one on
/// a detached HEAD; and changes left in the work tree.
pub fn writeStashRepo(root: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    try gitDo(root, &.{ "init", "-q" });
    try dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "bee\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "c.txt", .data = "sea\n" });
    try gitDo(root, &.{ "add", "." });
    try gitDo(root, &.{ "commit", "-q", "-m", "first" });
    try dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n2\n" });
    try dir.deleteFile(testing.io, "b.txt");
    try gitDo(root, &.{ "stash", "push", "-q" });
    try dir.writeFile(testing.io, .{ .sub_path = "c.txt", .data = "see\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "new\n" });
    try gitDo(root, &.{ "add", "c.txt" });
    try gitDo(root, &.{ "stash", "push", "-q", "--include-untracked", "-m", "with a message" });
    try gitDo(root, &.{ "checkout", "-q", "--detach" });
    try dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "detached\n" });
    try gitDo(root, &.{ "stash", "push", "-q" });
    try gitDo(root, &.{ "checkout", "-q", "main" });
}

test "stashes listed as git stash list lists them: index, message, branch, time" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeStashRepo(root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var l = try list(testing.allocator, &r);
    defer l.deinit();
    const want = (try git(root, &.{ "stash", "list", "--format=%gd %H %ct %gs" })).?;
    defer testing.allocator.free(want);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (l.stashes) |s| try got.print(testing.allocator, "stash@{{{d}}} {s} {d} {s}\n", .{ s.index, &object.hex(s.oid), s.time, s.message });
    try testing.expectEqualStrings(want, got.items);
    try testing.expectEqual(3, l.stashes.len);
    try testing.expectEqualStrings("(no branch)", l.stashes[0].branch.?);
    try testing.expectEqualStrings("main", l.stashes[1].branch.?);
    try testing.expectEqualStrings("On main: with a message", l.stashes[1].message);
    try testing.expectEqualStrings("main", l.stashes[2].branch.?);
}

test "no stashes: none listed; a dropped one gone, as git" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeStashRepo(root);
    try gitDo(root, &.{ "stash", "drop", "-q", "stash@{1}" });
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    {
        var l = try list(testing.allocator, &r);
        defer l.deinit();
        try testing.expectEqual(2, l.stashes.len);
        try testing.expectEqual(1, l.stashes[1].index);
        try testing.expect(std.mem.startsWith(u8, l.stashes[1].message, "WIP on main: "));
    }
    try gitDo(root, &.{ "stash", "clear" });
    var l = try list(testing.allocator, &r);
    defer l.deinit();
    try testing.expectEqual(0, l.stashes.len);
}

test "a stash's changes as git stash show --name-status --no-renames, untracked files too when asked" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeStashRepo(root);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var l = try list(testing.allocator, &r);
    defer l.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (l.stashes) |s| for ([_]bool{ false, true }) |u| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "stash@{{{d}}}", .{s.index});
        const want = (try git(root, if (u) &.{ "stash", "show", "--name-status", "--no-renames", "--include-untracked", name } else &.{ "stash", "show", "--name-status", "--no-renames", "--no-include-untracked", name })).?;
        defer testing.allocator.free(want);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        for (try changes(arena.allocator(), &r, s.oid, u)) |c| try got.print(testing.allocator, "{c}\t{s}\n", .{ c.code, c.path });
        try testing.expectEqualStrings(want, got.items);
    };
    // The one with an untracked file shows it only when asked.
    const with = try changes(arena.allocator(), &r, l.stashes[1].oid, true);
    try testing.expectEqual(2, with.len);
    try testing.expectEqualStrings("new.txt", with[1].path);
}

test "a stash whose tree names a path outside the work tree is refused (#431 review)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeStashRepo(root);
    // A tree with `..` in it, made a stash by hand: git's mktree takes it.
    const blob = (try git(root, &.{ "rev-parse", "HEAD:a.txt" })).?;
    defer testing.allocator.free(blob);
    var tb: [256]u8 = undefined;
    const entry = try std.fmt.bufPrint(&tb, "100644 blob {s}\t..\n", .{std.mem.trimEnd(u8, blob, "\n")});
    var proc = try std.process.spawn(testing.io, .{ .argv = &.{ "git", "mktree" }, .cwd = .{ .path = root }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    try proc.stdin.?.writeStreamingAll(testing.io, entry);
    proc.stdin.?.close(testing.io);
    proc.stdin = null;
    var ob: [64]u8 = undefined;
    var r_ = proc.stdout.?.reader(testing.io, &ob);
    const tree_hex = try r_.interface.takeDelimiterExclusive('\n');
    var hb: [41]u8 = undefined;
    @memcpy(hb[0..40], tree_hex[0..40]);
    _ = try proc.wait(testing.io);
    const w = (try git(root, &.{ "commit-tree", hb[0..40], "-p", "HEAD", "-p", "HEAD", "-m", "evil" })).?;
    defer testing.allocator.free(w);
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.Malformed, changes(arena.allocator(), &r, object.parseHex(w[0..40]).?, true));
}

test "a reflog that doesn't read refuses the list: every prefix and byte flip, never a crash" {
    const good = "0000000000000000000000000000000000000000 1111111111111111111111111111111111111111 t <t@t> 1700000000 +0000\tWIP on main: 1111111 first\n" ++
        "1111111111111111111111111111111111111111 2222222222222222222222222222222222222222 t <t@t> 1700000001 -0130\tOn topic/x: msg\n";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try parse(arena.allocator(), good);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("topic/x", got[0].branch.?);
    try testing.expectEqual(1700000001, got[0].time);
    try testing.expectEqual(1, got[1].index);
    var copy: [good.len]u8 = undefined;
    for (0..good.len) |n| {
        _ = parse(arena.allocator(), good[0..n]) catch {};
        @memcpy(&copy, good);
        copy[n] ^= 0x41;
        _ = parse(arena.allocator(), &copy) catch {};
    }
    try testing.expectError(error.Malformed, parse(arena.allocator(), good[0 .. good.len - 1]));
    try testing.expectError(error.Malformed, parse(arena.allocator(), "x\n"));
    // A time before the epoch, or past any date git writes (#431 review).
    for ([_][]const u8{ "-5", "99999999999999999", "9223372036854775807" }) |t| {
        const line = try std.fmt.allocPrint(arena.allocator(), "0000000000000000000000000000000000000000 1111111111111111111111111111111111111111 t <t@t> {s} +0000\tOn main: x\n", .{t});
        try testing.expectError(error.Malformed, parse(arena.allocator(), line));
    }
    try testing.expectEqualStrings("main", branchOf("WIP on main: abc").?);
    try testing.expect(branchOf("something else") == null);
}
