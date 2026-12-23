// SPDX-License-Identifier: MIT

//! Which operation git has under way in a repository, from the files it
//! leaves in the git folder while one stops for the person
//! (https://git-scm.com/docs/gitrepository-layout): `MERGE_HEAD` (a
//! merge), `rebase-merge/` or `rebase-apply/` (a rebase; `rebase-apply/`
//! with `applying` is `git am`), `CHERRY_PICK_HEAD`, `REVERT_HEAD`,
//! `BISECT_LOG`; picks or reverts of several stopped between two,
//! `sequencer/todo`'s first verb. Each is per worktree: the worktree's own git folder.
//!
//! `read` (#428) tells more, as `git status` does: a rebase's step and
//! steps (`rebase-merge/msgnum` and `end`, `rebase-apply/next` and
//! `last`), the branch rebased (`head-name`), what onto (`onto`) and the
//! commit being applied (`REBASE_HEAD`, else `stopped-sha` or
//! `original-commit`); a merge's branch (`MERGE_MSG`'s first line, "Merge
//! branch 'x'") and commit (`MERGE_HEAD`); the commit a cherry-pick or
//! revert applies. Untrusted: each file read at most `max_file` bytes, a
//! value that doesn't read left out (null), never an error.

const std = @import("std");
const object = @import("object.zig");
const Repo = @import("Repo.zig");

const Oid = object.Oid;

/// Each file read at most this big.
pub const max_file = 4096;

pub const Op = enum {
    merge,
    rebase,
    cherry_pick,
    revert,
    bisect,
    /// `git am`, applying mailed patches (`rebase-apply/applying`).
    am,
};

/// The operation under way in `git_dir`, if any; a rebase first (a
/// cherry-pick or a merge may stop inside one), bisect last (anything
/// may run while bisecting).
pub fn inProgress(io: std.Io, git_dir: []const u8) ?Op {
    if (there(io, git_dir, "rebase-merge")) return .rebase;
    if (there(io, git_dir, "rebase-apply")) return if (there(io, git_dir, "rebase-apply/applying")) .am else .rebase;
    if (there(io, git_dir, "MERGE_HEAD")) return .merge;
    if (there(io, git_dir, "CHERRY_PICK_HEAD")) return .cherry_pick;
    if (there(io, git_dir, "REVERT_HEAD")) return .revert;
    // Picks or reverts of several, stopped between two (one committed by
    // hand): the sequencer's todo says which, as `git status` reads it.
    var b: [max_file]u8 = undefined;
    if (line(io, git_dir, "sequencer", "todo", &b)) |l| {
        const verb = l[0 .. std.mem.indexOfAny(u8, l, " \t") orelse l.len];
        if (std.mem.eql(u8, verb, "pick") or std.mem.eql(u8, verb, "p")) return .cherry_pick;
        if (std.mem.eql(u8, verb, "revert")) return .revert;
    }
    if (there(io, git_dir, "BISECT_LOG")) return .bisect;
    return null;
}

fn there(io: std.Io, git_dir: []const u8, name: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ git_dir, name }) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// An operation under way, as `read` finds it.
pub const State = struct {
    op: Op,
    /// A rebase's (or `git am`'s) step, from 1, and how many.
    step: ?u32 = null,
    total: ?u32 = null,
    /// The branch rebased, `refs/heads/` off.
    branch: ?[]const u8 = null,
    /// What it's rebased onto.
    onto: ?Oid = null,
    /// The commit being applied (a rebase's, a cherry-pick's, a
    /// revert's), or merged.
    commit: ?Oid = null,
    /// What's merged, by name, from `MERGE_MSG` ("feat/y").
    merging: ?[]const u8 = null,
};

/// The operation under way in `git_dir` and what's known of it; null
/// when none. Strings in `a`.
pub fn read(a: std.mem.Allocator, io: std.Io, git_dir: []const u8) error{OutOfMemory}!?State {
    const op = inProgress(io, git_dir) orelse return null;
    var st: State = .{ .op = op };
    var b: [max_file]u8 = undefined;
    switch (op) {
        .rebase, .am => {
            const merge_backend = there(io, git_dir, "rebase-merge");
            const dir = if (merge_backend) "rebase-merge" else "rebase-apply";
            st.step, st.total = steps(io, git_dir, dir, &b);
            if (line(io, git_dir, dir, "head-name", &b)) |h| if (std.mem.startsWith(u8, h, "refs/heads/") and Repo.validRefName(h) and printable(h)) {
                st.branch = try a.dupe(u8, h["refs/heads/".len..]);
            };
            if (line(io, git_dir, dir, "onto", &b)) |o| st.onto = object.parseHex(o);
            st.commit = oidIn(io, git_dir, "", "REBASE_HEAD", &b) orelse
                oidIn(io, git_dir, dir, if (merge_backend) "stopped-sha" else "original-commit", &b);
        },
        .merge => {
            st.commit = oidIn(io, git_dir, "", "MERGE_HEAD", &b);
            if (line(io, git_dir, "", "MERGE_MSG", &b)) |m| if (mergedName(m)) |n| {
                st.merging = try a.dupe(u8, n);
            };
        },
        .cherry_pick => st.commit = oidIn(io, git_dir, "", "CHERRY_PICK_HEAD", &b),
        .revert => st.commit = oidIn(io, git_dir, "", "REVERT_HEAD", &b),
        .bisect => {},
    }
    return st;
}

/// The branch a merge message names: "Merge branch 'x'", "Merge
/// remote-tracking branch 'origin/x'", "Merge branch 'x' into y"; null
/// for another message.
pub fn mergedName(m: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Merge branch '", "Merge remote-tracking branch '" }) |p| if (std.mem.startsWith(u8, m, p)) {
        const rest = m[p.len..];
        const end = std.mem.indexOfScalar(u8, rest, '\'') orelse return null;
        const name = rest[0..end];
        if (name.len == 0 or !printable(name)) return null;
        return name;
    };
    return null;
}

fn printable(t: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(t)) return false;
    for (t) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// A rebase's step and steps from `dir` (`msgnum`/`end`, `next`/`last`).
fn steps(io: std.Io, git_dir: []const u8, dir: []const u8, b: []u8) struct { ?u32, ?u32 } {
    const merge_backend = std.mem.eql(u8, dir, "rebase-merge");
    const step = if (line(io, git_dir, dir, if (merge_backend) "msgnum" else "next", b)) |t| std.fmt.parseInt(u32, t, 10) catch null else null;
    const total = if (line(io, git_dir, dir, if (merge_backend) "end" else "last", b)) |t| std.fmt.parseInt(u32, t, 10) catch null else null;
    return .{ step, total };
}

/// The first line of `<git_dir>/<dir>/<name>` (`dir` empty: the git
/// folder's own), in `b`; null when it's not there or past `max_file`.
fn line(io: std.Io, git_dir: []const u8, dir: []const u8, name: []const u8, b: []u8) ?[]const u8 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = (if (dir.len > 0) std.fmt.bufPrint(&pb, "{s}/{s}/{s}", .{ git_dir, dir, name }) else std.fmt.bufPrint(&pb, "{s}/{s}", .{ git_dir, name })) catch return null;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, b, 0) catch return null;
    if (n == b.len) return null;
    const text = b[0..n];
    return std.mem.trimEnd(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], "\r ");
}

fn oidIn(io: std.Io, git_dir: []const u8, dir: []const u8, name: []const u8, b: []u8) ?Oid {
    return object.parseHex(line(io, git_dir, dir, name, b) orelse return null);
}

/// The branch a rebase or `git am` is on (HEAD is detached meanwhile),
/// written to `w`; null when there's none, or it doesn't read.
pub fn rebasing(io: std.Io, git_dir: []const u8, w: *std.Io.Writer) ?[]const u8 {
    const dir = if (there(io, git_dir, "rebase-merge")) "rebase-merge" else if (there(io, git_dir, "rebase-apply")) "rebase-apply" else return null;
    var b: [max_file]u8 = undefined;
    const h = line(io, git_dir, dir, "head-name", &b) orelse return null;
    if (!std.mem.startsWith(u8, h, "refs/heads/") or !Repo.validRefName(h) or !printable(h)) return null;
    const start = w.end;
    w.writeAll(h["refs/heads/".len..]) catch return null;
    return w.buffered()[start..];
}

/// Status bar words for what's under way in `git_dir`: "REBASING 3/7",
/// "MERGING", "CHERRY-PICKING", "REVERTING", "BISECTING", "AM 2/5";
/// written to `w`; null when nothing is.
pub fn tag(io: std.Io, git_dir: []const u8, w: *std.Io.Writer) ?[]const u8 {
    const op = inProgress(io, git_dir) orelse return null;
    const start = w.end;
    const word = switch (op) {
        .rebase => "REBASING",
        .am => "AM",
        .merge => "MERGING",
        .cherry_pick => "CHERRY-PICKING",
        .revert => "REVERTING",
        .bisect => "BISECTING",
    };
    w.writeAll(word) catch return null;
    if (op == .rebase or op == .am) {
        var b: [max_file]u8 = undefined;
        const step, const total = steps(io, git_dir, if (there(io, git_dir, "rebase-merge")) "rebase-merge" else "rebase-apply", &b);
        if (step != null and total != null) w.print(" {d}/{d}", .{ step.?, total.? }) catch return null;
    }
    return w.buffered()[start..];
}

/// What's under way in words, as Source Control's bar says it:
/// "Rebasing feat/x onto main · 3 of 7", "Merging feat/y into main",
/// "Cherry-picking a1b2c3d", "Reverting a1b2c3d", "Bisecting",
/// "Applying patches · 2 of 5". `onto`: the rebase's onto by name (a
/// branch there), else its commit abbreviated; `branch`: the branch
/// checked out. In `a`.
pub fn describe(a: std.mem.Allocator, st: State, onto: ?[]const u8, branch: ?[]const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const short: ?[40]u8 = if (st.commit) |c| object.hex(c) else null;
    (switch (st.op) {
        .rebase => blk: {
            w.writeAll("Rebasing") catch break :blk error.WriteFailed;
            if (st.branch) |b| w.print(" {s}", .{b}) catch break :blk error.WriteFailed;
            if (onto) |o| {
                w.print(" onto {s}", .{o}) catch break :blk error.WriteFailed;
            } else if (st.onto) |o| w.print(" onto {s}", .{object.hex(o)[0..7]}) catch break :blk error.WriteFailed;
            break :blk {};
        },
        .merge => if (st.merging) |m|
            (if (branch) |b| w.print("Merging {s} into {s}", .{ m, b }) else w.print("Merging {s}", .{m}))
        else if (short) |c| w.print("Merging {s}", .{c[0..7]}) else w.writeAll("Merging"),
        .cherry_pick => if (short) |c| w.print("Cherry-picking {s}", .{c[0..7]}) else w.writeAll("Cherry-picking"),
        .revert => if (short) |c| w.print("Reverting {s}", .{c[0..7]}) else w.writeAll("Reverting"),
        .bisect => w.writeAll("Bisecting"),
        .am => w.writeAll("Applying patches"),
    }) catch return error.OutOfMemory;
    if ((st.op == .rebase or st.op == .am) and st.step != null and st.total != null)
        w.print(" \u{00b7} {d} of {d}", .{ st.step.?, st.total.? }) catch return error.OutOfMemory;
    return out.written();
}

// Tests: states git itself leaves.

const testing = std.testing;

fn gitIn(dir: []const u8, args: []const []const u8, ok: bool) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false", "-c", "core.editor=true" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e;
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);
    const passed = res.term == .exited and res.term.exited == 0;
    if (ok and !passed) return error.GitFailed;
}

fn revParse(dir: []const u8, rev: []const u8) !Oid {
    const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "rev-parse", rev }, .cwd = .{ .path = dir } });
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);
    return object.parseHex(std.mem.trimEnd(u8, res.stdout, "\n")) orelse error.GitFailed;
}

/// main with `a` changed; feat off its first commit with three commits,
/// the second changing `a` too: rebasing or merging conflicts there.
fn conflicting(root: []const u8, tmp: std.Io.Dir) !void {
    try gitIn(root, &.{ "init", "-q" }, true);
    try tmp.writeFile(testing.io, .{ .sub_path = "a", .data = "base\n" });
    try gitIn(root, &.{ "add", "a" }, true);
    try gitIn(root, &.{ "commit", "-qm", "base" }, true);
    try gitIn(root, &.{ "checkout", "-qb", "feat/x" }, true);
    for ([_][]const u8{ "f1", "f2", "f3" }, 0..) |name, i| {
        try tmp.writeFile(testing.io, .{ .sub_path = name, .data = name });
        if (i == 1) try tmp.writeFile(testing.io, .{ .sub_path = "a", .data = "feat\n" });
        try gitIn(root, &.{ "add", "." }, true);
        try gitIn(root, &.{ "commit", "-qm", name }, true);
    }
    try gitIn(root, &.{ "checkout", "-q", "main" }, true);
    try tmp.writeFile(testing.io, .{ .sub_path = "a", .data = "main\n" });
    try gitIn(root, &.{ "commit", "-qam", "main" }, true);
}

test "an operation under way, as git leaves it: rebase (merge and apply), merge, cherry-pick, revert, bisect" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try conflicting(root, tmp.dir);
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    const git_dir = try std.fmt.bufPrint(&gb, "{s}/.git", .{root});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tb: [64]u8 = undefined;
    try testing.expectEqual(null, try read(a, testing.io, git_dir));
    const main = try revParse(root, "main");
    const f2 = try revParse(root, "feat/x~1");
    // A rebase stopping at feat/x's second commit of three: step 2 of 3.
    try gitIn(root, &.{ "checkout", "-q", "feat/x" }, true);
    try gitIn(root, &.{ "rebase", "main" }, false);
    var st = (try read(a, testing.io, git_dir)).?;
    try testing.expectEqual(Op.rebase, st.op);
    try testing.expectEqual(2, st.step.?);
    try testing.expectEqual(3, st.total.?);
    try testing.expectEqualStrings("feat/x", st.branch.?);
    try testing.expectEqualSlices(u8, &main, &st.onto.?);
    try testing.expectEqualSlices(u8, &f2, &st.commit.?);
    var w: std.Io.Writer = .fixed(&tb);
    try testing.expectEqualStrings("REBASING 2/3", tag(testing.io, git_dir, &w).?);
    try gitIn(root, &.{ "rebase", "--abort" }, true);
    // The apply backend: rebase-apply/, `rebasing`.
    try gitIn(root, &.{ "rebase", "--apply", "main" }, false);
    st = (try read(a, testing.io, git_dir)).?;
    try testing.expectEqual(Op.rebase, st.op);
    try testing.expectEqual(2, st.step.?);
    try testing.expectEqual(3, st.total.?);
    try testing.expectEqualStrings("feat/x", st.branch.?);
    try testing.expectEqualSlices(u8, &f2, &st.commit.?);
    try gitIn(root, &.{ "rebase", "--abort" }, true);
    // A merge of feat/x into main.
    try gitIn(root, &.{ "checkout", "-q", "main" }, true);
    try gitIn(root, &.{ "merge", "feat/x" }, false);
    st = (try read(a, testing.io, git_dir)).?;
    try testing.expectEqual(Op.merge, st.op);
    try testing.expectEqualStrings("feat/x", st.merging.?);
    try testing.expectEqualSlices(u8, &(try revParse(root, "feat/x")), &st.commit.?);
    w = .fixed(&tb);
    try testing.expectEqualStrings("MERGING", tag(testing.io, git_dir, &w).?);
    try gitIn(root, &.{ "merge", "--abort" }, true);
    // A cherry-pick, then a revert, each conflicting.
    try gitIn(root, &.{ "cherry-pick", "feat/x~1" }, false);
    st = (try read(a, testing.io, git_dir)).?;
    try testing.expectEqual(Op.cherry_pick, st.op);
    try testing.expectEqualSlices(u8, &f2, &st.commit.?);
    w = .fixed(&tb);
    try testing.expectEqualStrings("CHERRY-PICKING", tag(testing.io, git_dir, &w).?);
    try gitIn(root, &.{ "cherry-pick", "--abort" }, true);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "later\n" });
    try gitIn(root, &.{ "commit", "-qam", "later" }, true);
    try gitIn(root, &.{ "revert", "--no-edit", "HEAD~1" }, false);
    st = (try read(a, testing.io, git_dir)).?;
    try testing.expectEqual(Op.revert, st.op);
    try testing.expectEqualSlices(u8, &main, &st.commit.?);
    try gitIn(root, &.{ "revert", "--abort" }, true);
    try gitIn(root, &.{ "bisect", "start" }, true);
    st = (try read(a, testing.io, git_dir)).?;
    try testing.expectEqual(Op.bisect, st.op);
    w = .fixed(&tb);
    try testing.expectEqualStrings("BISECTING", tag(testing.io, git_dir, &w).?);
}

test "a cherry-pick of several commits stays under way after one is committed: sequencer/todo, as git status says (#479 review)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try conflicting(root, tmp.dir);
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    const git_dir = try std.fmt.bufPrint(&gb, "{s}/.git", .{root});
    // f2 conflicts; f3 waits in the sequencer's todo.
    try gitIn(root, &.{ "cherry-pick", "feat/x~1", "feat/x" }, false);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "both\n" });
    try gitIn(root, &.{ "commit", "-qam", "f2 resolved" }, true);
    try testing.expect(!there(testing.io, git_dir, "CHERRY_PICK_HEAD"));
    try testing.expectEqual(Op.cherry_pick, inProgress(testing.io, git_dir).?);
    try gitIn(root, &.{ "cherry-pick", "--quit" }, true);
    try testing.expectEqual(null, inProgress(testing.io, git_dir));
    // A revert of several the same.
    try gitIn(root, &.{ "revert", "--no-edit", "HEAD", "HEAD~1" }, false);
    if (!there(testing.io, git_dir, "REVERT_HEAD")) return; // both applied cleanly
    try gitIn(root, &.{ "commit", "-qam", "reverted" }, true);
    if (there(testing.io, git_dir, "sequencer/todo")) try testing.expectEqual(Op.revert, inProgress(testing.io, git_dir).?);
}

test "what doesn't read is left out, never an error: hostile files under rebase-merge/" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try tmp.dir.createDirPath(testing.io, "rebase-merge");
    const big: [max_file + 10]u8 = @splat('9');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rebase-merge/msgnum", .data = &big });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rebase-merge/end", .data = "-3\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rebase-merge/onto", .data = "not hex\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rebase-merge/head-name", .data = "refs/heads/a\x1b[31m\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const st = (try read(arena.allocator(), testing.io, root)).?;
    try testing.expectEqual(Op.rebase, st.op);
    try testing.expectEqual(null, st.step);
    try testing.expectEqual(null, st.total);
    try testing.expectEqual(null, st.onto);
    try testing.expectEqual(null, st.branch);
    var tb: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tb);
    try testing.expectEqualStrings("REBASING", tag(testing.io, root, &w).?);
}

test "what's under way in words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c: Oid = .{ 0xa1, 0xb2, 0xc3, 0xd4 } ++ @as([16]u8, @splat(0));
    try testing.expectEqualStrings("Rebasing feat/x onto main \u{00b7} 3 of 7", try describe(a, .{ .op = .rebase, .step = 3, .total = 7, .branch = "feat/x", .onto = c }, "main", null));
    try testing.expectEqualStrings("Rebasing onto a1b2c3d", try describe(a, .{ .op = .rebase, .onto = c }, null, null));
    try testing.expectEqualStrings("Merging feat/y into main", try describe(a, .{ .op = .merge, .merging = "feat/y", .commit = c }, null, "main"));
    try testing.expectEqualStrings("Merging a1b2c3d", try describe(a, .{ .op = .merge, .commit = c }, null, null));
    try testing.expectEqualStrings("Cherry-picking a1b2c3d", try describe(a, .{ .op = .cherry_pick, .commit = c }, null, "main"));
    try testing.expectEqualStrings("Reverting a1b2c3d", try describe(a, .{ .op = .revert, .commit = c }, null, "main"));
    try testing.expectEqualStrings("Bisecting", try describe(a, .{ .op = .bisect }, null, "main"));
    try testing.expectEqualStrings("Applying patches \u{00b7} 2 of 5", try describe(a, .{ .op = .am, .step = 2, .total = 5 }, null, "main"));
}
