// SPDX-License-Identifier: MIT

//! Stashes from Source Control (#431): Stash (its dialog: a message,
//! "Include untracked files", "Keep staged changes"), Stash Staged, and
//! a listed stash's Apply, Pop and Drop (asked first: "Drop Stash?").
//! The list is swala's own reader (`git/stash.zig`); writing runs git's
//! own commands (https://git-scm.com/docs/git-stash) on a thread of
//! their own (`format.Job`), their output in Output's "Git" channel.
//! git takes its own locks (`index.lock`, `refs/stash.lock`); before it
//! runs swala checks what git can't know: the folder is trusted (git
//! runs programs a repository's config names, its filters and
//! fsmonitor), no open file has unsaved edits (the stash would take the
//! file on disk, not the text), and the stash named is still the one
//! listed (a stash made or dropped since moves the `stash@{n}`s). Open
//! files are read again once it's done. A conflict on apply or pop is
//! said; git keeps the stash then.
//!
//! `show_stash` shows a stash's changes in Review Changes, read-only.
// ponytail: git's commands until swala writes commits (#328) and checks
// out (#421) itself; one at a time; apply and pop don't restore the
// index (`--index`), as git's default.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Repo = @import("../git/Repo.zig");
const stash = @import("../git/stash.zig");
const object = @import("../git/object.zig");
const format = @import("../format.zig");
const env_probe = @import("../env_probe.zig");
const SourceControl = @import("../scm_panel.zig").SourceControl;

const log = std.log.scoped(.swala);

/// A stash's message, at most this long.
pub const max_message = 1000;
/// git's run, at most.
pub const timeout_ms = 120_000;

pub const Op = enum { push, apply, pop, drop };

pub const State = struct {
    /// The Stash dialog shows.
    asking: bool = false,
    message: std.ArrayList(u8) = .empty,
    untracked: bool = false,
    keep_index: bool = false,
    focus_field: bool = false,
    /// "Drop Stash?" asked about this one.
    drop: ?SourceControl.StashPick = null,
    drop_open: bool = false,
    drop_message: std.ArrayList(u8) = .empty,
    /// git running, and what for.
    job: ?*format.Job = null,
    op: Op = .push,
    index: u32 = 0,
    /// git's program; null: found on the folder's PATH (tests set it).
    program: ?[]const u8 = null,
    /// `refs/stash` before a push: unmoved after, nothing was stashed.
    before: ?object.Oid = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.job) |j| j.deinit();
        s.message.deinit(gpa);
        s.drop_message.deinit(gpa);
        s.* = undefined;
    }

    /// "Drop Stash?" closed unanswered.
    pub fn forget(s: *State) void {
        s.drop = null;
        s.drop_open = false;
        s.drop_message.clearRetainingCapacity();
        // Stash Changes asked in the old folder too (#478 review).
        s.asking = false;
        s.focus_field = false;
    }

    pub fn busy(s: *const State) bool {
        return s.job != null;
    }
};

/// What `stash` is asked for: git's `stash push` options.
pub const Push = struct {
    message: []const u8 = "",
    include_untracked: bool = false,
    keep_index: bool = false,
    staged: bool = false,
};

/// The commands of this file, by name.
pub const names = [_][]const u8{ "stash", "stash_apply", "stash_pop", "stash_drop", "show_stash" };

pub fn handles(name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Runs a stash command; `args` checked (untrusted).
pub fn run(v: *View, author: Buffer.Author, name: []const u8, args: std.json.Value) error{ OutOfMemory, BadArguments, NotAllowed }!void {
    const o = args.object;
    // An agent's write reaches only a trusted folder's repository, as
    // the person's does (`start` says it to the person).
    if (author != Buffer.local and !std.mem.eql(u8, name, "show_stash")) {
        var repo = openRepo(v) orelse return error.NotAllowed;
        defer repo.deinit();
        if (!repoTrusted(v, &repo)) return error.NotAllowed;
    }
    if (std.mem.eql(u8, name, "stash")) {
        // None given: the dialog asks.
        if (o.count() == 0) return ask(v);
        var p: Push = .{};
        var it = o.iterator();
        while (it.next()) |kv| {
            const val = kv.value_ptr.*;
            const k = kv.key_ptr.*;
            if (std.mem.eql(u8, k, "message")) {
                if (val != .string) return error.BadArguments;
                p.message = val.string;
            } else inline for (.{ "include_untracked", "keep_index", "staged" }) |flag| {
                if (std.mem.eql(u8, k, flag)) {
                    if (val != .bool) return error.BadArguments;
                    @field(p, flag) = val.bool;
                    break;
                }
            } else return error.BadArguments;
        }
        if (!validMessage(p.message)) return error.BadArguments;
        return push(v, p);
    }
    var index: u32 = 0;
    var it = o.iterator();
    while (it.next()) |kv| {
        if (!std.mem.eql(u8, kv.key_ptr.*, "index")) return error.BadArguments;
        const val = kv.value_ptr.*;
        if (val != .integer or val.integer < 0 or val.integer > stash.max_stashes) return error.BadArguments;
        index = @intCast(val.integer);
    }
    const pick = (try listed(v, index)) orelse return;
    if (std.mem.eql(u8, name, "stash_apply")) return act(v, .apply, pick);
    if (std.mem.eql(u8, name, "stash_pop")) return act(v, .pop, pick);
    if (std.mem.eql(u8, name, "stash_drop")) return askDrop(v, pick);
    return show(v, pick);
}

/// A key bound to one of `names`: as the palette runs it, no arguments.
pub fn fromKey(v: *View, name: []const u8) !void {
    run(v, Buffer.local, name, .{ .object = .empty }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadArguments, error.NotAllowed => unreachable, // none given, the person's
    };
}

/// A message git takes as typed: one line, printable, within bounds.
pub fn validMessage(m: []const u8) bool {
    if (m.len > max_message or !std.unicode.utf8ValidateSlice(m)) return false;
    for (m) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// The stash at `index` now, read from the repository; said when none.
fn listed(v: *View, index: u32) !?SourceControl.StashPick {
    var repo = openRepo(v) orelse {
        v.say(.info, "No Git repository here: no stashes.", .{});
        return null;
    };
    defer repo.deinit();
    var l = stash.list(v.editor.gpa, &repo) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            v.say(.warning, "The stashes couldn't be read ({t}).", .{e});
            return null;
        },
    };
    defer l.deinit();
    if (index >= l.stashes.len) {
        if (l.stashes.len == 0) v.say(.info, "There are no stashes.", .{}) else v.say(.info, "There's no stash@{{{d}}}: there are {d}.", .{ index, l.stashes.len });
        return null;
    }
    return .{ .index = index, .oid = l.stashes[index].oid };
}

fn openRepo(v: *View) ?Repo {
    if (!v.hasProject()) return null;
    const io = (v.project.background orelse return null).io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(io, v.project.root, &buf) catch return null];
    return (Repo.discover(v.editor.gpa, io, abs, .{}) catch null) orelse null;
}

/// Whether git may run in `repo`: its work tree and its git folders
/// trusted, not only the folder open (which may be inside the work
/// tree, or a linked worktree of a repository elsewhere).
pub fn repoTrusted(v: *const View, repo: *const Repo) bool {
    const tree = repo.work_tree orelse return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ tree, repo.git_dir, repo.common_dir }) |p| {
        const real = if (std.Io.Dir.cwd().realPathFile(repo.io, p, &buf)) |n| buf[0..n] else |_| return false;
        if (!v.trust.trusts(real)) return false;
    }
    return true;
}

/// The Stash dialog opened.
pub fn ask(v: *View) !void {
    const s = &v.stashes;
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository to stash its changes.", .{});
    s.asking = true;
    s.focus_field = true;
    s.message.clearRetainingCapacity();
}

/// "Drop Stash?" asked about `pick`.
pub fn askDrop(v: *View, pick: SourceControl.StashPick) !void {
    const s = &v.stashes;
    s.drop = pick;
    s.drop_open = true;
    s.drop_message.clearRetainingCapacity();
    if (v.scm.status) |st| for (st.stashes) |x| if (x.index == pick.index and std.mem.eql(u8, &x.oid, &pick.oid)) {
        try s.drop_message.appendSlice(v.editor.gpa, x.message);
    };
}

/// The stash's changes in Review Changes, read-only.
pub fn show(v: *View, pick: SourceControl.StashPick) !void {
    v.review.openStash(.{ .oid = pick.oid, .index = pick.index });
}

/// `git stash push`, its options from `p`.
pub fn push(v: *View, p: Push) !void {
    var args: std.ArrayList([]const u8) = .empty;
    const a = v.editor.gpa;
    defer args.deinit(a);
    var mb: [max_message + 16]u8 = undefined;
    try args.appendSlice(a, &.{ "stash", "push" });
    if (p.include_untracked) try args.append(a, "--include-untracked");
    if (p.keep_index) try args.append(a, "--keep-index");
    if (p.staged) try args.append(a, "--staged");
    if (p.message.len > 0) try args.append(a, std.fmt.bufPrint(&mb, "--message={s}", .{p.message}) catch return error.OutOfMemory);
    try start(v, .push, 0, args.items);
}

/// Apply, pop or drop `pick`, when it's still that stash.
pub fn act(v: *View, op: Op, pick: SourceControl.StashPick) !void {
    var b: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&b, "stash@{{{d}}}", .{pick.index}) catch unreachable;
    // Still the stash it was when listed.
    var repo = openRepo(v) orelse return v.say(.info, "No Git repository here.", .{});
    defer repo.deinit();
    var l = stash.list(v.editor.gpa, &repo) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "The stashes couldn't be read ({t}): nothing done.", .{e}),
    };
    defer l.deinit();
    if (pick.index >= l.stashes.len or !std.mem.eql(u8, &l.stashes[pick.index].oid, &pick.oid)) {
        v.scm.stale = true;
        return v.say(.info, "The stashes changed since they were listed: nothing done; look again.", .{});
    }
    // Apply names it by its commit, which a stash pushed or dropped
    // meanwhile can't move. Pop and drop need its reflog entry.
    // ponytail: between this check and git's own `refs/stash.lock` a
    // stash pushed by another program moves `stash@{n}`; closed when
    // swala deletes the reflog entry itself under that lock (#328).
    const hex = object.hex(pick.oid);
    const verb, const target = switch (op) {
        .apply => .{ "apply", @as([]const u8, &hex) },
        .pop => .{ "pop", name },
        .drop => .{ "drop", name },
        .push => unreachable,
    };
    try start(v, op, pick.index, &.{ "stash", verb, target });
}

/// git started with `args` in the work tree, when it may.
fn start(v: *View, op: Op, index: u32, args: []const []const u8) !void {
    const s = &v.stashes;
    if (s.busy()) return v.say(.info, "A stash command is still running.", .{});
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository first.", .{});
    if (v.project.background == null) return;
    if (op != .drop and try refuseUnsaved(v)) return;
    var repo = openRepo(v) orelse return v.say(.info, "No Git repository here.", .{});
    defer repo.deinit();
    if (repo.work_tree == null) return v.say(.info, "A bare repository has no changes to stash.", .{});
    // Read before git can run: a quick push would be its own before.
    const before = repo.resolve("refs/stash") catch null;
    s.job = (try startGit(v, &repo, s.program, args, &.{}, "Stashes are changed")) orelse return;
    s.op = op;
    s.index = index;
    s.before = before;
}

/// True, and said, when an open file has unsaved edits: git would take
/// the file on disk, not the text.
pub fn refuseUnsaved(v: *View) !bool {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const changed = try v.changedDocs(arena.allocator());
    if (changed.len == 0) return false;
    const first = if (changed[0].isUntitled()) "Untitled" else std.fs.path.basename(changed[0].path);
    if (changed.len == 1) v.say(.info, "Save or undo your edits first: {s} has unsaved changes.", .{first}) else v.say(.info, "Save or undo your edits first: {s} and {d} more have unsaved changes.", .{ first, changed.len - 1 });
    return true;
}

/// git started with `args` in `repo`'s work tree on a thread of its own
/// (`format.Job`, at most `timeout_ms`), when it may: the repository
/// trusted (`repoTrusted`) and git found on the folder's PATH (or
/// `program`). `env` laid over the folder's environment; never asking
/// at a terminal, its words in English. Its command line in Output's
/// "Git" channel. Null when refused, said with `what` ("Stashes are
/// changed": "… by git, which runs programs …").
/// Whether the folder open is trusted, and its repository's work tree
/// and git folders too when it's in one (`repoTrusted`).
/// Fails closed: a repository that can't be read isn't trusted.
pub fn folderTrusted(v: *View) bool {
    if (!v.trust.trusts(v.project.root)) return false;
    const io = (v.project.background orelse return false).io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(io, v.project.root, &buf) catch return false];
    var repo = (Repo.discover(v.editor.gpa, io, abs, .{}) catch return false) orelse return true;
    defer repo.deinit();
    return repoTrusted(v, &repo);
}

/// What points git at another repository than the one its folder is in
/// (swala started from a hook, say): taken out of `env`.
pub fn dropRepoEnv(env: *std.process.Environ.Map) void {
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_IMPLICIT_WORK_TREE", "GIT_PREFIX", "GIT_NAMESPACE" }) |k| _ = env.swapRemove(k);
}

pub fn startGit(v: *View, repo: *Repo, program: ?[]const u8, args: []const []const u8, env_vars: []const [2][]const u8, what: []const u8) !?*format.Job {
    const gpa = v.editor.gpa;
    const bg = v.project.background orelse return null;
    const tree = repo.work_tree orelse return null;
    if (!repoTrusted(v, repo)) {
        v.say(.info, "{s} by git, which runs programs this repository's config names: trust the folder first (Trust Folder; its work tree and git folder, {s}).", .{ what, tree });
        return null;
    }
    var env = if (v.files) |fs| if (fs.env) |e| try e.merged(gpa, v.project.root, &.{}) else try fallbackEnv(gpa) else try fallbackEnv(gpa);
    defer env.deinit();
    dropRepoEnv(&env);
    // Never asking at a terminal there isn't; its words in English, so
    // a conflict reads as one (and Output says what git said).
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("LC_ALL", "C");
    for (env_vars) |kv| try env.put(kv[0], kv[1]);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const found = program orelse blk: {
        const p = env_probe.which(&pb, bg.io, &env, "git");
        if (!std.fs.path.isAbsolute(p)) {
            var lb: [128]u8 = undefined;
            const lower = std.ascii.lowerString(lb[0..@min(what.len, lb.len)], what[0..@min(what.len, lb.len)]);
            v.say(.warning, "git isn't on PATH: {s} by git's own commands for now.", .{lower});
            return null;
        }
        break :blk p;
    };
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, found);
    try argv.appendSlice(gpa, args);
    const job = format.Job.start(gpa, bg.io, argv.items, tree, "", .{ .ctx = bg.wake.ctx, .call = bg.wake.call }, .{ .any_exit = true, .env = &env, .timeout_ms = timeout_ms }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            v.say(.warning, "git couldn't start ({t}).", .{e});
            return null;
        },
    };
    // Said in Output; never failing once git runs (the job is the caller's).
    if (v.output) |out| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        said: {
            line.appendSlice(gpa, "$ git") catch break :said;
            for (args) |x| line.print(gpa, " {s}", .{x}) catch break :said;
            line.append(gpa, '\n') catch break :said;
            out.append("Git", line.items);
        }
    }
    return job;
}

/// The environment when swala's own isn't known (tests).
pub fn fallbackEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    var m: std.process.Environ.Map = .init(gpa);
    errdefer m.deinit();
    try m.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    return m;
}

/// Each frame: git's end taken, said, its output in Output's "Git"
/// channel; open files read again; Source Control read again.
pub fn poll(v: *View) void {
    const s = &v.stashes;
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
    if (s.op != .drop) reloadOpen(v);
    const ok = j.code != null and j.code.? == 0;
    const conflict = std.mem.indexOf(u8, text, "CONFLICT") != null or std.mem.indexOf(u8, j.errors, "CONFLICT") != null;
    var nb: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "stash@{{{d}}}", .{s.index}) catch "";
    if (ok) switch (s.op) {
        .push => if (stashMoved(v, s.before)) v.say(.info, "Stashed your changes.", .{}) else v.say(.info, "Nothing to stash: there are no local changes.", .{}),
        .apply => v.say(.info, "Applied {s}; it's kept.", .{name}),
        .pop => v.say(.info, "Applied and dropped {s}.", .{name}),
        .drop => v.say(.info, "Dropped {s}.", .{name}),
    } else if (conflict and (s.op == .apply or s.op == .pop)) {
        v.say(.warning, "Applied {s} with conflicts: resolve them in Source Control; the stash is kept.", .{name});
    } else {
        const why = firstLine(if (j.errors.len > 0) j.errors else if (j.outcome == .failed) j.outcome.failed else text, "see Output's Git channel");
        v.say(.warning, "git stash {s} failed: {s}", .{ @tagName(s.op), why });
    }
}

/// Whether `refs/stash` isn't `before` now.
fn stashMoved(v: *View, before: ?object.Oid) bool {
    var repo = openRepo(v) orelse return true;
    defer repo.deinit();
    const now = (repo.resolve("refs/stash") catch return true) orelse return before != null;
    return if (before) |b| !std.mem.eql(u8, &b, &now) else true;
}

/// `text`'s first line that says something, printable, cut; else `none`.
pub fn firstLine(text: []const u8, none: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len == 0 or !std.unicode.utf8ValidateSlice(t)) continue;
        return t[0..@min(t.len, 200)];
    }
    return none;
}

/// Each open file with no unsaved edits made the file on disk again.
pub fn reloadOpen(v: *View) void {
    const fs = v.files orelse return;
    for (fs.list.items) |o| {
        if (o.doc.isUntitled() or o.doc.modified()) continue;
        o.doc.reload() catch |e| log.info("stash: {s} not read again: {t}", .{ o.doc.path, e });
    }
}

/// The Stash dialog and "Drop Stash?", while asked.
pub fn dialogs(v: *View, f: *zui.Ui.Frame) !void {
    try stashDialog(v, f);
    try dropDialog(v, f);
}

fn stashDialog(v: *View, f: *zui.Ui.Frame) !void {
    const s = &v.stashes;
    if (!s.asking) return;
    const gpa = v.editor.gpa;
    const sc = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * sc);
    const pad = @round(f.theme.spacing.lg * sc);
    const w = @min(f.width, 440 * sc);
    const h = 2 * pad + ctrl + 4 * (ctrl + gap) + pad;
    const dlg = try zui.widgets.beginDialog(f, @src(), &s.asking, w, h, .{ .title = "Stash Changes" }) orelse return;
    const r = dlg.rect;
    var y = r.y;
    const field = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.message, .{ .label = "Message", .placeholder = "Message (optional)", .max_len = max_message });
    if (s.focus_field) {
        f.focus(field.id);
        s.focus_field = false;
    }
    y += ctrl + gap;
    _ = try zui.widgets.checkbox(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, "Include untracked files", &s.untracked, .{});
    y += ctrl + gap;
    _ = try zui.widgets.checkbox(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, "Keep staged changes", &s.keep_index, .{});
    const bw = @min(110 * sc, @max(0, (r.w - gap) / 2));
    const by = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = by, .w = bw, .h = ctrl }, "Cancel", .{});
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = by, .w = bw, .h = ctrl }, "Stash", .{ .kind = .primary }) or field.submitted;
    if (cancel or go) s.asking = false;
    try dlg.end();
    if (!go) return;
    if (!validMessage(s.message.items)) return v.say(.info, "A stash's message is one line of text: not stashed.", .{});
    try push(v, .{ .message = s.message.items, .include_untracked = s.untracked, .keep_index = s.keep_index });
}

fn dropDialog(v: *View, f: *zui.Ui.Frame) !void {
    const s = &v.stashes;
    const pick = s.drop orelse return;
    if (!s.drop_open) {
        s.drop = null;
        return;
    }
    const sc = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * sc);
    const pad = @round(f.theme.spacing.lg * sc);
    const w = @min(f.width, 420 * sc);
    const text_h = 2 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const said = if (s.drop_message.items.len > 0)
        try std.fmt.allocPrint(f.arena, "Drop stash@{{{d}}} ({s})? Its changes are lost.", .{ pick.index, s.drop_message.items })
    else
        try std.fmt.allocPrint(f.arena, "Drop stash@{{{d}}}? Its changes are lost.", .{pick.index});
    const dlg = try zui.widgets.beginDialog(f, @src(), &s.drop_open, w, h, .{ .title = "Drop Stash?" }) orelse return;
    const r = dlg.rect;
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const bw = @min(110 * sc, @max(0, (r.w - gap) / 2));
    const y = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ctrl }, "Drop", .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } });
    if (cancel or go) s.drop_open = false;
    try dlg.end();
    if (!go) {
        if (!s.drop_open) s.drop = null;
        return;
    }
    s.drop = null;
    try act(v, .drop, pick);
}

/// Source Control's stash outcomes.
pub fn take(v: *View, o: SourceControl.Outcome) !void {
    switch (o) {
        .stash_ask => try ask(v),
        .stash_staged => try push(v, .{ .staged = true }),
        .stash_apply => |p| try act(v, .apply, p),
        .stash_pop => |p| try act(v, .pop, p),
        .stash_drop => |p| try askDrop(v, p),
        .show_stash => |p| try show(v, p),
        else => {},
    }
}

/// `stash.showIncludeUntracked` from the repository's config (git's
/// default false).
pub fn showUntracked(gpa: std.mem.Allocator, repo: *Repo) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = @import("../git/refs.zig").readConfig(arena.allocator(), repo) catch return false;
    const val = (@import("../project/git_config.zig").get(arena.allocator(), text, "stash", "showIncludeUntracked") catch return false) orelse return false;
    return std.ascii.eqlIgnoreCase(val, "true") or std.ascii.eqlIgnoreCase(val, "yes") or std.ascii.eqlIgnoreCase(val, "on") or std.mem.eql(u8, val, "1");
}

test "a stash's message: one printable line, bounded" {
    try std.testing.expect(validMessage("fix the thing"));
    try std.testing.expect(validMessage(""));
    try std.testing.expect(!validMessage("two\nlines"));
    try std.testing.expect(!validMessage("\x1b[31m"));
    try std.testing.expect(!validMessage("\xff"));
    const long: [max_message + 1]u8 = @splat('x');
    try std.testing.expect(!validMessage(&long));
    try std.testing.expectEqualStrings("b", firstLine("\n  \nb\nc", "none"));
    try std.testing.expectEqualStrings("none", firstLine("", "none"));
}
