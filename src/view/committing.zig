// SPDX-License-Identifier: MIT

//! Committing from Source Control (#328): the message box along its top
//! and Commit (Ctrl+Enter in the box), with Amend; the `commit` command.
//! The commit is swala's own (`git/commit.zig`); the author and
//! committer are `user.name` and `user.email` from the user's git config
//! files and the repository's (none: said, with how to set them).
//!
//! The repository's `pre-commit` and `commit-msg` hooks
//! (https://git-scm.com/docs/githooks) run as `git commit` runs them:
//! pre-commit before the tree is written, in the work tree, with
//! `GIT_INDEX_FILE`; commit-msg with a file of the commit's own in the
//! git folder (`COMMIT_EDITMSG.swala-<random>`: another window's commit
//! never shares it) holding the message, read back after (a hook may
//! edit it) and deleted; either exiting
//! non-zero stops the commit, its words in Output's "Git" channel. Each
//! on a thread of its own (`format.Job`), at most `hook_ms`. A hook is a
//! program the repository holds: run only in a trusted folder; one there
//! in a folder that isn't trusted refuses the commit (never skipped
//! unsaid: skipping is `git commit --no-verify`'s, the person's own
//! choice in a terminal).
// ponytail: `prepare-commit-msg` and `post-commit` aren't run, nor git's
// `commit.template`; hooks on Windows aren't run (they need git's sh),
// so a repository with one refuses there. The commit itself runs on the
// frame (trees for an index of 100,000 files take some milliseconds).

const std = @import("std");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Repo = @import("../git/Repo.zig");
const object = @import("../git/object.zig");
const commit = @import("../git/commit.zig");
const sequence = @import("../git/sequence.zig");
const format = @import("../format.zig");
const fetching = @import("fetching.zig");
const stashes = @import("stashes.zig");

const log = std.log.scoped(.swala);

/// A hook's run, at most (git has no limit; a stuck one shouldn't hold
/// the commit forever).
pub const hook_ms = 600_000;

pub const Step = enum { pre_commit, commit_msg };

pub const State = struct {
    /// A hook running, and which.
    job: ?*format.Job = null,
    step: Step = .pre_commit,
    /// What's being committed while the hooks run.
    message: std.ArrayList(u8) = .empty,
    amend: bool = false,
    /// The message came from Source Control's box: emptied once done,
    /// unless typed in since (`sent`, the box's text when asked).
    from_box: bool = false,
    sent: std.ArrayList(u8) = .empty,
    /// HEAD's branch and commit when asked: the commit is refused when
    /// either moved while the hooks ran.
    head_branch: std.ArrayList(u8) = .empty,
    head_oid: ?object.Oid = null,
    /// The repository it's for: a folder switched meanwhile drops it.
    git_dir: std.ArrayList(u8) = .empty,
    /// The commit-msg hook's path, when there's one to run next.
    msg_hook: std.ArrayList(u8) = .empty,
    /// The message file commit-msg is given, in the git folder.
    msg_name_buf: [40]u8 = undefined,
    msg_name_len: usize = 0,
    /// The repository's work tree and git folders, real paths: trusted
    /// while a hook runs, else it's stopped (`untrusted`).
    trusted_paths: [3]std.ArrayList(u8) = .{ .empty, .empty, .empty },
    untrusted: bool = false,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        // A hook is stopped, not waited for (up to `hook_ms`): nothing's
        // written until it ends.
        if (s.job) |j| {
            j.cancel();
            j.deinit();
        }
        s.message.deinit(gpa);
        s.sent.deinit(gpa);
        s.head_branch.deinit(gpa);
        s.git_dir.deinit(gpa);
        s.msg_hook.deinit(gpa);
        for (&s.trusted_paths) |*p| p.deinit(gpa);
        s.* = undefined;
    }

    pub fn busy(s: *const State) bool {
        return s.job != null;
    }
};

/// The `commit` command: `message` (else Source Control's box) and
/// `amend`, checked (untrusted).
pub fn run(v: *View, author: Buffer.Author, args: std.json.Value) error{ OutOfMemory, BadArguments, NotAllowed }!void {
    var message: ?[]const u8 = null;
    var amend = false;
    var it = args.object.iterator();
    while (it.next()) |kv| {
        const val = kv.value_ptr.*;
        if (std.mem.eql(u8, kv.key_ptr.*, "message")) {
            if (val != .string or val.string.len > commit.max_message or !std.unicode.utf8ValidateSlice(val.string)) return error.BadArguments;
            message = val.string;
        } else if (std.mem.eql(u8, kv.key_ptr.*, "amend")) {
            if (val != .bool) return error.BadArguments;
            amend = val.bool;
        } else return error.BadArguments;
    }
    // An agent commits only in a trusted folder's repository.
    if (author != Buffer.local) {
        var repo = openRepo(v) orelse return error.NotAllowed;
        defer repo.deinit();
        if (!stashes.repoTrusted(v, &repo)) return error.NotAllowed;
    }
    if (message) |m| return request(v, m, amend, false);
    const box = &v.scm.box;
    // Nothing typed: the box shown and focused to type in.
    if (!amend and !box.amend and std.mem.trim(u8, box.message.items, " \t\r\n").len == 0 and v.hasProject()) {
        if (!v.scm.shown) v.toggleSourceControl() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        box.focus = true;
        return v.say(.info, "Type a commit message in Source Control, then Commit (Ctrl+Enter).", .{});
    }
    return request(v, box.message.items, amend or box.amend, true);
}

fn openRepo(v: *View) ?Repo {
    if (!v.hasProject()) return null;
    const io = (v.project.background orelse return null).io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(io, v.project.root, &buf) catch return null];
    return (Repo.discover(v.editor.gpa, io, abs, .{}) catch null) orelse null;
}

/// A commit of `message` asked for: checked, then the hooks started, or
/// committed now when there are none.
pub fn request(v: *View, message: []const u8, amend: bool, from_box: bool) !void {
    const s = &v.committing;
    const gpa = v.editor.gpa;
    if (s.busy()) return v.say(.info, "A commit's hook is still running.", .{});
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository to commit.", .{});
    const bg = v.project.background orelse return;
    var repo = openRepo(v) orelse return v.say(.info, "No Git repository here: nothing to commit.", .{});
    defer repo.deinit();
    const tree = repo.work_tree orelse return v.say(.info, "A bare repository has no index to commit.", .{});
    // What's refused before any hook runs.
    var hb: [512]u8 = undefined;
    const head = repo.head(&hb) catch return v.say(.warning, "HEAD doesn't read: nothing committed.", .{});
    if (head.branch == null) return v.say(.info, "HEAD is detached: switch to a branch (or make one) to commit.", .{});
    if (sequence.inProgress(bg.io, repo.git_dir)) |op| if (op != .bisect)
        return v.say(.info, "A {s} is under way: finish it with Continue (or Abort it) in Source Control.", .{opWord(op)});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cleaned = try commit.cleanup(a, message);
    if (cleaned.len == 0 and !amend) return v.say(.info, "Type a commit message first.", .{});
    _ = identity(v, a, &repo, 0) catch return;
    // The hooks git would run, by `core.hooksPath` as git reads it.
    const repo_config = try std.fs.path.join(a, &.{ repo.common_dir, "config" });
    const paths = try fetching.configValues(a, bg.io, v.project.global_ignore, repo_config, "core", "hooksPath");
    const hooks_path = if (paths.len > 0) paths[paths.len - 1] else null;
    const pre = try commit.hook(a, &repo, "pre-commit", hooks_path, v.project.global_ignore.home);
    const msg = try commit.hook(a, &repo, "commit-msg", hooks_path, v.project.global_ignore.home);
    if (pre != null or msg != null) {
        const which = if (pre != null and msg != null) "pre-commit and commit-msg hooks" else if (pre != null) "a pre-commit hook" else "a commit-msg hook";
        if (@import("builtin").os.tag == .windows) return v.say(.warning, "This repository has {s}, which swala doesn't run on Windows yet: commit with git.", .{which});
        if (!stashes.repoTrusted(v, &repo)) return v.say(.info, "This repository has {s}, programs swala runs only in a trusted folder: trust the folder first (Trust Folder; its work tree and git folder, {s}).", .{ which, tree });
    }
    s.message.clearRetainingCapacity();
    // An amend keeping its message: that message, so commit-msg sees it
    // (and a trailer it adds goes after it), as `git commit --amend`.
    if (cleaned.len == 0 and amend and msg != null) {
        if (head.oid) |oid| if (repo.read(a, oid) catch null) |obj| if (obj.kind == .commit) {
            if (std.mem.indexOf(u8, obj.data, "\n\n")) |i| try s.message.appendSlice(gpa, obj.data[i + 2 ..]);
        };
    }
    if (s.message.items.len == 0) try s.message.appendSlice(gpa, message);
    s.amend = amend;
    s.from_box = from_box;
    s.sent.clearRetainingCapacity();
    if (from_box) try s.sent.appendSlice(gpa, message);
    s.head_branch.clearRetainingCapacity();
    try s.head_branch.appendSlice(gpa, head.branch.?);
    s.head_oid = head.oid;
    s.git_dir.clearRetainingCapacity();
    try s.git_dir.appendSlice(gpa, repo.git_dir);
    s.msg_hook.clearRetainingCapacity();
    if (msg) |m| try s.msg_hook.appendSlice(gpa, m);
    s.untrusted = false;
    for (&s.trusted_paths, [_][]const u8{ tree, repo.git_dir, repo.common_dir }) |*dst, p| {
        dst.clearRetainingCapacity();
        var rb: [std.fs.max_path_bytes]u8 = undefined;
        try dst.appendSlice(gpa, if (std.Io.Dir.cwd().realPathFile(bg.io, p, &rb)) |n| rb[0..n] else |_| p);
    }
    if (pre) |p| return startHook(v, &repo, .pre_commit, p);
    if (msg) |m| return startHook(v, &repo, .commit_msg, m);
    return finish(v, &repo);
}

fn opWord(op: sequence.Op) []const u8 {
    return switch (op) {
        .merge => "merge",
        .rebase => "rebase",
        .cherry_pick => "cherry-pick",
        .revert => "revert",
        .bisect => "bisect",
        .am => "git am",
    };
}

/// The committer now: `user.name` and `user.email`, the last of the
/// user's git config files then the repository's; said and an error when
/// either is missing or can't be written in a commit.
fn identity(v: *View, a: std.mem.Allocator, repo: *Repo, time: i64) !commit.Signature {
    const io = repo.io;
    const repo_config = try std.fs.path.join(a, &.{ repo.common_dir, "config" });
    const names = try fetching.configValues(a, io, v.project.global_ignore, repo_config, "user", "name");
    const emails = try fetching.configValues(a, io, v.project.global_ignore, repo_config, "user", "email");
    const name = if (names.len > 0) names[names.len - 1] else "";
    const email = if (emails.len > 0) emails[emails.len - 1] else "";
    if (name.len == 0 or email.len == 0) {
        v.say(.warning, "Git doesn't know who you are: set your name and email first (git config --global user.name \"Your Name\", and user.email).", .{});
        return error.NoIdentity;
    }
    const sig: commit.Signature = .{ .name = name, .email = email, .time = time, .zone = commit.localZone(time) };
    if (!sig.valid()) {
        v.say(.warning, "Your git user.name or user.email can't go in a commit (a <, > or a control character): set them again.", .{});
        return error.NoIdentity;
    }
    return sig;
}

/// The hook at `path` started for `step`.
fn startHook(v: *View, repo: *Repo, step: Step, path: []const u8) !void {
    const s = &v.committing;
    const gpa = v.editor.gpa;
    const bg = v.project.background orelse return;
    // Trusted now, not only when asked (#328 security review).
    if (!stashes.repoTrusted(v, repo)) return v.say(.warning, "Commit stopped: the folder isn't trusted now.", .{});
    var env = if (v.files) |fs| if (fs.env) |e| try e.merged(gpa, v.project.root, &.{}) else try stashes.fallbackEnv(gpa) else try stashes.fallbackEnv(gpa);
    defer env.deinit();
    stashes.dropRepoEnv(&env);
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("GIT_INDEX_FILE", std.fmt.bufPrint(&ib, "{s}/index", .{repo.git_dir}) catch return error.OutOfMemory);
    // As `git commit -m`: no editor.
    try env.put("GIT_EDITOR", ":");
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    if (step == .commit_msg) {
        var rand: [8]u8 = undefined;
        bg.io.random(&rand);
        s.msg_name_len = (std.fmt.bufPrint(&s.msg_name_buf, "COMMIT_EDITMSG.swala-{x}", .{&rand}) catch unreachable).len;
    }
    const msg_file = std.fmt.bufPrint(&mb, "{s}/{s}", .{ repo.git_dir, s.msg_name_buf[0..s.msg_name_len] }) catch return error.OutOfMemory;
    if (step == .commit_msg) {
        const cleaned = try commit.cleanup(gpa, s.message.items);
        defer gpa.free(cleaned);
        writeMessage(bg.io, repo.git_dir, s.msg_name_buf[0..s.msg_name_len], cleaned) catch |e|
            return v.say(.warning, "The commit message couldn't be written for the commit-msg hook ({t}): nothing committed.", .{e});
    }
    const argv: []const []const u8 = if (step == .commit_msg) &.{ path, msg_file } else &.{path};
    s.job = format.Job.start(gpa, bg.io, argv, repo.work_tree.?, "", .{ .ctx = bg.wake.ctx, .call = bg.wake.call }, .{ .any_exit = true, .env = &env, .timeout_ms = hook_ms }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.say(.warning, "The {s} hook couldn't start ({t}): nothing committed.", .{ hookName(step), e }),
    };
    s.step = step;
    if (v.output) |out| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        if (line.print(gpa, "$ {s}\n", .{path})) out.append("Git", line.items) else |_| {}
    }
}

fn hookName(step: Step) []const u8 {
    return switch (step) {
        .pre_commit => "pre-commit",
        .commit_msg => "commit-msg",
    };
}

/// `<git_dir>/<name>` made `data`: a temporary file of its own,
/// created exclusively, renamed over it, so a link there is replaced,
/// never written through.
fn writeMessage(io: std.Io, git_dir: []const u8, name: []const u8, data: []const u8) !void {
    var rand: [8]u8 = undefined;
    io.random(&rand);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tb, "{s}/COMMIT_EDITMSG.{x}.tmp", .{ git_dir, rand });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ git_dir, name });
    const cwd = std.Io.Dir.cwd();
    cwd.writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true } }) catch |e| {
        cwd.deleteFile(io, tmp) catch {};
        return e;
    };
    cwd.rename(tmp, cwd, path, io) catch |e| {
        cwd.deleteFile(io, tmp) catch {};
        return e;
    };
}

/// Whether the repository the hooks run in is trusted still.
fn trustedNow(v: *const View) bool {
    for (v.committing.trusted_paths) |p| if (!v.trust.trusts(p.items)) return false;
    return true;
}

/// Each frame: a hook stopped when the folder isn't trusted now; its end
/// taken; the next hook, or the commit.
pub fn poll(v: *View) !void {
    const s = &v.committing;
    const j = s.job orelse return;
    if (!s.untrusted and !j.done() and !trustedNow(v)) {
        s.untrusted = true;
        j.cancel();
    }
    if (!j.done()) return;
    s.job = null;
    defer j.deinit();
    // commit-msg's own message file gone once it's read, however it ended.
    var gone_buf: [std.fs.max_path_bytes]u8 = undefined;
    const msg_path: ?[]const u8 = if (s.step == .commit_msg) std.fmt.bufPrint(&gone_buf, "{s}/{s}", .{ s.git_dir.items, s.msg_name_buf[0..s.msg_name_len] }) catch null else null;
    defer if (msg_path) |mp| std.Io.Dir.cwd().deleteFile(j.io, mp) catch {};
    // A hook may have staged or changed files, whatever its end.
    defer changed(v);
    if (v.output) |out| {
        if (j.outcome == .text) out.append("Git", j.outcome.text);
        out.append("Git", j.errors);
        if (j.outcome == .failed) out.append("Git", j.outcome.failed);
    }
    if (s.untrusted or !trustedNow(v)) return v.say(.warning, "Commit stopped: the folder isn't trusted now.", .{});
    const ok = j.code != null and j.code.? == 0 and j.outcome == .text;
    if (!ok) {
        const said = if (j.errors.len > 0) j.errors else if (j.outcome == .failed) j.outcome.failed else j.outcome.text;
        return v.say(.warning, "The {s} hook stopped the commit: {s}", .{ hookName(s.step), stashes.firstLine(said, "see Output's Git channel") });
    }
    var repo = openRepo(v) orelse return v.say(.warning, "The repository can't be read now: nothing committed.", .{});
    defer repo.deinit();
    if (!std.mem.eql(u8, repo.git_dir, s.git_dir.items)) return v.say(.info, "Another folder is open now: nothing committed.", .{});
    if (s.step == .pre_commit and s.msg_hook.items.len > 0) {
        const path = try v.editor.gpa.dupe(u8, s.msg_hook.items);
        defer v.editor.gpa.free(path);
        return startHook(v, &repo, .commit_msg, path);
    }
    if (s.step == .commit_msg) {
        // The message as the hook left it.
        var mb: [std.fs.max_path_bytes]u8 = undefined;
        const msg_file = std.fmt.bufPrint(&mb, "{s}/{s}", .{ repo.git_dir, s.msg_name_buf[0..s.msg_name_len] }) catch return;
        const back = std.Io.Dir.cwd().readFileAlloc(repo.io, msg_file, v.editor.gpa, .limited(commit.max_message)) catch |e|
            return v.say(.warning, "The message the commit-msg hook left can't be read ({t}): nothing committed.", .{e});
        defer v.editor.gpa.free(back);
        s.message.clearRetainingCapacity();
        try s.message.appendSlice(v.editor.gpa, back);
    }
    try finish(v, &repo);
}

/// The commit made, said; the box emptied when it was the box's.
fn finish(v: *View, repo: *Repo) !void {
    const s = &v.committing;
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = @intCast(@divFloor(std.Io.Clock.real.now(repo.io).nanoseconds, std.time.ns_per_s));
    const who = identity(v, a, repo, now) catch return;
    defer changed(v);
    const res = commit.commit(gpa, repo, .{ .message = s.message.items, .committer = who, .amend = s.amend, .expect = .{ .branch = s.head_branch.items, .parent = s.head_oid } }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => v.say(if (e == error.NothingToCommit or e == error.EmptyMessage) .info else .warning, "Not committed: {s}.", .{refusal(e)}),
    };
    // What git leaves too: the last message, for an editor's next commit.
    if (commit.cleanup(a, s.message.items)) |m| writeMessage(repo.io, repo.git_dir, "COMMIT_EDITMSG", m) catch {} else |_| {}
    if (s.from_box and std.mem.eql(u8, v.scm.box.message.items, s.sent.items)) {
        v.scm.box.message.clearRetainingCapacity();
        if (v.scm.box.history) |*h| h.clear();
        v.scm.box.amend = false;
    }
    const subject = blk: {
        const obj = (repo.read(a, res.oid) catch null) orelse break :blk "";
        const body = if (std.mem.indexOf(u8, obj.data, "\n\n")) |i| obj.data[i + 2 ..] else "";
        break :blk body[0 .. std.mem.indexOfScalar(u8, body, '\n') orelse body.len];
    };
    const short = object.hex(res.oid)[0..7];
    if (s.amend) return v.say(.info, "Amended {s} on {s}: {s}", .{ short, res.branch(), subject });
    v.say(.info, "Committed {s} on {s}: {s}", .{ short, res.branch(), subject });
    @import("blaming.zig").stale(v);
}

fn changed(v: *View) void {
    v.scm.stale = true;
    v.review.stale = true;
    v.diff_view.staged = null;
    v.git_marks.stale();
}

fn refusal(e: anyerror) []const u8 {
    return switch (e) {
        error.NothingToCommit => "nothing is staged (stage changes first)",
        error.EmptyMessage => "the message is empty",
        error.NoCommitToAmend => "there's no commit to amend yet",
        error.Detached => "HEAD is detached",
        error.InProgress => "a merge, rebase, cherry-pick or revert is under way",
        error.Unmerged => "some files are still in conflict: resolve and stage them first",
        error.Locked => "Git holds a lock on the branch or HEAD (another git command running?)",
        error.Changed => "HEAD moved meanwhile",
        error.Missing => "the index names a file whose content isn't in the repository",
        error.BadIdentity => "your git user.name or user.email can't go in a commit",
        error.TooLarge => "the message is too long",
        else => "the repository couldn't be written or read",
    };
}
