// SPDX-License-Identifier: MIT

//! A merge, rebase, cherry-pick, revert, `git am` or bisect under way
//! (#428): Source Control's bar (`SourceControl.operationBar`, from
//! `git/sequence.zig`) and its Continue, Skip and Abort, also the
//! commands `continue_operation`, `skip_operation`, `abort_operation`.
//! They run git's own commands for now (`git rebase --continue`, `git
//! merge --abort`, `git bisect reset` …,
//! https://git-scm.com/docs/git-rebase), through `stashes.startGit`:
//! only in a trusted folder, git on the folder's PATH, its output in
//! Output's "Git" channel, `GIT_EDITOR=true` so a continue takes the
//! message git prepared. Continue is refused while files are in
//! conflict; any of them while a file has unsaved edits (git would take
//! the file on disk). Open files are read again after, and Source
//! Control with them.
// ponytail: git's commands until swala applies commits itself; one at a
// time; a bisect has only Abort here (good, bad and skip are git's).

const std = @import("std");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Repo = @import("../git/Repo.zig");
const sequence = @import("../git/sequence.zig");
const format = @import("../format.zig");
const stashes = @import("stashes.zig");

pub const Action = @import("../scm_panel.zig").SourceControl.OpAction;

pub const State = struct {
    job: ?*format.Job = null,
    action: Action = .proceed,
    op: sequence.Op = .merge,
    /// git's program; null: found on the folder's PATH (tests set it).
    program: ?[]const u8 = null,

    pub fn deinit(s: *State) void {
        if (s.job) |j| j.deinit();
        s.* = undefined;
    }

    pub fn busy(s: *const State) bool {
        return s.job != null;
    }
};

/// The commands of this file, by name.
pub const names = [_][]const u8{ "continue_operation", "skip_operation", "abort_operation" };

pub fn handles(name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Runs one of `names`; no arguments. An agent's only in a trusted
/// folder.
pub fn run(v: *View, author: Buffer.Author, name: []const u8, args: std.json.Value) error{ OutOfMemory, BadArguments, NotAllowed }!void {
    if (args.object.count() != 0) return error.BadArguments;
    if (author != Buffer.local) {
        var repo = openRepo(v) orelse return error.NotAllowed;
        defer repo.deinit();
        if (!stashes.repoTrusted(v, &repo)) return error.NotAllowed;
    }
    const action: Action = if (std.mem.eql(u8, name, "continue_operation")) .proceed else if (std.mem.eql(u8, name, "skip_operation")) .skip else .abort;
    return act(v, action);
}

fn openRepo(v: *View) ?Repo {
    if (!v.hasProject()) return null;
    const io = (v.project.background orelse return null).io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(io, v.project.root, &buf) catch return null];
    return (Repo.discover(v.editor.gpa, io, abs, .{}) catch null) orelse null;
}

pub fn word(op: sequence.Op) []const u8 {
    return switch (op) {
        .merge => "merge",
        .rebase => "rebase",
        .cherry_pick => "cherry-pick",
        .revert => "revert",
        .bisect => "bisect",
        .am => "git am",
    };
}

/// git's arguments for `action` on `op`; null when it has none.
pub fn argsFor(op: sequence.Op, action: Action) ?[]const []const u8 {
    const verb: []const u8 = switch (op) {
        .merge => "merge",
        .rebase => "rebase",
        .cherry_pick => "cherry-pick",
        .revert => "revert",
        .am => "am",
        .bisect => return if (action == .abort) &.{ "bisect", "reset" } else null,
    };
    return switch (action) {
        .proceed => switch (op) {
            .merge => &.{ "merge", "--continue" },
            .rebase => &.{ "rebase", "--continue" },
            .cherry_pick => &.{ "cherry-pick", "--continue" },
            .revert => &.{ "revert", "--continue" },
            .am => &.{ "am", "--continue" },
            .bisect => unreachable,
        },
        .skip => if (std.mem.eql(u8, verb, "merge")) null else switch (op) {
            .rebase => &.{ "rebase", "--skip" },
            .cherry_pick => &.{ "cherry-pick", "--skip" },
            .revert => &.{ "revert", "--skip" },
            .am => &.{ "am", "--skip" },
            else => unreachable,
        },
        .abort => switch (op) {
            .merge => &.{ "merge", "--abort" },
            .rebase => &.{ "rebase", "--abort" },
            .cherry_pick => &.{ "cherry-pick", "--abort" },
            .revert => &.{ "revert", "--abort" },
            .am => &.{ "am", "--abort" },
            .bisect => unreachable,
        },
    };
}

/// Continue, Skip or Abort what's under way now, when it may.
pub fn act(v: *View, action: Action) !void {
    const s = &v.sequencing;
    if (s.busy()) return v.say(.info, "git is still running.", .{});
    // swala's own `git rebase` waits on its todo's tab: nothing else
    // until that tab closes and it goes on.
    if (v.rebasing.job != null) return v.say(.info, "The rebase's todo is open: close its tab to start the rebase, then Continue, Skip or Abort here.", .{});
    var repo = openRepo(v) orelse return v.say(.info, "No Git repository here.", .{});
    defer repo.deinit();
    if (repo.work_tree == null) return v.say(.info, "A bare repository has nothing under way.", .{});
    const op = sequence.inProgress(repo.io, repo.git_dir) orelse {
        v.scm.stale = true;
        return v.say(.info, "Nothing is under way: no merge, rebase, cherry-pick, revert or bisect.", .{});
    };
    const args = argsFor(op, action) orelse return switch (action) {
        .skip => v.say(.info, "A {s} can't be skipped: Continue or Abort it.", .{word(op)}),
        else => v.say(.info, "A bisect goes on with git bisect good or bad; Abort ends it.", .{}),
    };
    if (action == .proceed) {
        const n = conflicts(v.editor.gpa, &repo);
        if (n > 0) return v.say(.info, "{d} file{s} still in conflict: resolve and stage {s}, then Continue.", .{ n, if (n == 1) " is" else "s are", if (n == 1) "it" else "them" });
    }
    if (try stashes.refuseUnsaved(v)) return;
    s.job = (try stashes.startGit(v, &repo, s.program, args, &.{.{ "GIT_EDITOR", "true" }}, "Merges, rebases, cherry-picks and reverts are continued and aborted")) orelse return;
    s.action = action;
    s.op = op;
}

/// Files with conflict stages in the index.
fn conflicts(gpa: std.mem.Allocator, repo: *Repo) u32 {
    var x = (repo.readIndex(gpa) catch return 0) orelse return 0;
    defer x.deinit();
    var n: u32 = 0;
    var last: []const u8 = "";
    for (x.entries) |e| if (e.stage != 0 and !std.mem.eql(u8, e.path, last)) {
        n += 1;
        last = e.path;
    };
    return n;
}

/// Each frame: git's end taken and said, its output in Output's Git
/// channel; open files and Source Control read again.
pub fn poll(v: *View) void {
    const s = &v.sequencing;
    const j = s.job orelse return;
    if (!j.done()) return;
    s.job = null;
    defer j.deinit();
    const text: []const u8 = switch (j.outcome) {
        .text => |t| t,
        .failed => "",
    };
    if (v.output) |out| {
        out.append("Git", text);
        out.append("Git", j.errors);
        if (j.outcome == .failed) out.append("Git", j.outcome.failed);
    }
    v.scm.stale = true;
    v.review.stale = true;
    v.diff_view.staged = null;
    v.git_marks.stale();
    // The status bar's branch and tag read again now, not in 2 s.
    v.worktrees.here_at = null;
    stashes.reloadOpen(v);
    const ok = j.code != null and j.code.? == 0;
    var repo = openRepo(v);
    defer if (repo) |*r| r.deinit();
    const still = if (repo) |*r| sequence.inProgress(r.io, r.git_dir) else null;
    const name = word(s.op);
    const conflict = std.mem.indexOf(u8, text, "CONFLICT") != null or std.mem.indexOf(u8, j.errors, "CONFLICT") != null;
    if (s.action != .abort and still == s.op and conflict)
        return v.say(.warning, "The {s} stopped again at a conflict: resolve it, then Continue.", .{name});
    if (ok and still != s.op) return switch (s.action) {
        .proceed => v.say(.info, "Finished the {s}.", .{name}),
        .skip => v.say(.info, "Skipped; the {s} is finished.", .{name}),
        .abort => v.say(.info, "Aborted the {s}.", .{name}),
    };
    if (ok) return v.say(.info, "The {s} went on and stopped again: see Source Control.", .{name});
    const why = stashes.firstLine(if (j.errors.len > 0) j.errors else if (j.outcome == .failed) j.outcome.failed else text, "see Output's Git channel");
    v.say(.warning, "git {s} failed: {s}", .{ name, why });
}

test "git's arguments for each operation and action" {
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rebase", "--continue" }), argsFor(.rebase, .proceed).?);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "cherry-pick", "--skip" }), argsFor(.cherry_pick, .skip).?);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bisect", "reset" }), argsFor(.bisect, .abort).?);
    try std.testing.expect(argsFor(.merge, .skip) == null);
    try std.testing.expect(argsFor(.bisect, .proceed) == null);
    try std.testing.expect(argsFor(.bisect, .skip) == null);
}
