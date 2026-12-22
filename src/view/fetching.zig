// SPDX-License-Identifier: MIT

//! Fetch from Source Control (#451): the `fetch` command fetches every
//! remote of the project's repository (`git/fetch.zig`) on a thread of
//! its own, never holding up a frame. While it runs the status bar says
//! what the server reports ("Fetching origin: Receiving objects 40%"),
//! a button that cancels it, as does the Fetch button in Source
//! Control, which reads Cancel Fetch meanwhile. When it ends, what moved
//! is said in a notice and Source Control is read again: the branch's
//! ↑↓ and "Fetched just now" under its button (from `FETCH_HEAD`'s time).
//!
//! `git.autofetch` fetches every `autofetch_ms` (3 minutes, as VS Code's
//! `git.autofetchPeriod`) while a trusted folder in a repository is
//! open, saying only a failure.
//!
//! What runs programs comes from the user, or from the folder only when
//! it's trusted (#152): `GIT_SSH_COMMAND`, `core.sshCommand` and
//! `credential.helper` from the user's git config files, and from the
//! repository's own config only in a trusted folder.
// ponytail: every remote, one after another; no picking one (`git fetch
// <remote>`) until the remotes view (#454); `GIT_SSH` (a program, not a
// command) isn't read.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Repo = @import("../git/Repo.zig");
const fetch = @import("../git/fetch.zig");
const credential = @import("../git/credential.zig");
const git_config = @import("../project/git_config.zig");
const protocol = @import("../git/protocol.zig");
const push = @import("../git/push.zig");

const log = std.log.scoped(.swala);

/// How often `git.autofetch` fetches.
pub const autofetch_ms: i64 = 3 * 60 * 1000;

pub const Fetcher = struct {
    job: ?*Job = null,
    /// When `git.autofetch` last started one (`Frame.time_ms`).
    last_auto_ms: ?i64 = null,
    /// The program run for SSH remotes (tests: a fake one).
    ssh_program: []const u8 = "ssh",

    pub fn deinit(fe: *Fetcher) void {
        if (fe.job) |j| {
            j.cancel.cancel();
            j.finish();
        }
        fe.* = undefined;
    }

    pub fn busy(fe: *const Fetcher) bool {
        return fe.job != null;
    }

    /// What the fetch under way says, in `buf`; empty when none.
    pub fn progress(fe: *const Fetcher, buf: []u8) []const u8 {
        const j = fe.job orelse return "";
        while (!j.lock.tryLock()) std.atomic.spinLoopHint();
        defer j.lock.unlock();
        const n = @min(buf.len, j.progress_len);
        @memcpy(buf[0..n], j.progress_buf[0..n]);
        return buf[0..n];
    }

    /// Asks the fetch under way to stop.
    pub fn cancel(fe: *Fetcher) void {
        if (fe.job) |j| j.cancel.cancel();
    }

    /// What the job under way does: "fetch" or "push".
    pub fn doing(fe: *const Fetcher) []const u8 {
        const j = fe.job orelse return "fetch";
        return if (j.op == .fetch) "fetch" else "push";
    }
};

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []u8,
    env: std.process.Environ.Map,
    places: git_config.Places,
    home: ?[]u8,
    xdg: ?[]u8,
    trusted: bool,
    /// Autofetch: success said nothing.
    quiet: bool,
    op: Op = .fetch,
    /// `delete_remote`'s remote-tracking branch ("origin/feature"), the
    /// remote and branch it was confirmed as, and the commit confirmed.
    target_buf: [256]u8 = undefined,
    target_len: usize = 0,
    del_remote_buf: [64]u8 = undefined,
    del_remote_len: usize = 0,
    del_branch_buf: [256]u8 = undefined,
    del_branch_len: usize = 0,
    confirmed: @import("../git/object.zig").Oid = @splat(0),
    ssh_program: []u8,
    wake: @import("../rope.zig").Rope.Done,
    thread: std.Thread = undefined,
    cancel: fetch.Cancel = .{},
    /// Stopped because the folder's trust (or the folder) went: said so.
    untrusted: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    lock: std.atomic.Mutex = .unlocked,
    progress_buf: [160]u8 = undefined,
    progress_len: usize = 0,
    /// The remote being fetched, for the progress line.
    remote_buf: [64]u8 = undefined,
    remote_len: usize = 0,
    said_buf: [600]u8 = undefined,
    said_len: usize = 0,
    tone: Tone = .info,

    const Tone = enum { info, warning, none };

    fn run(j: *Job) void {
        switch (j.op) {
            .fetch => j.work() catch |e| j.say(.warning, "Fetch failed: {t}.", .{e}),
            .push, .force_push, .push_tags, .delete_remote => j.pushWork() catch |e| j.say(.warning, "Push failed: {t}.", .{e}),
        }
        j.done.store(true, .release);
        j.wake.call(j.wake.ctx);
    }

    fn say(j: *Job, tone: Tone, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&j.said_buf, fmt, args) catch &j.said_buf;
        j.said_len = t.len;
        j.tone = tone;
    }

    fn setProgress(j: *Job, text: []const u8) void {
        while (!j.lock.tryLock()) std.atomic.spinLoopHint();
        defer j.lock.unlock();
        var w: std.Io.Writer = .fixed(&j.progress_buf);
        w.print("{s} {s}", .{ if (j.op == .fetch) "Fetching" else "Pushing to", j.remote_buf[0..j.remote_len] }) catch {};
        if (text.len > 0) w.print(": {s}", .{text}) catch {};
        j.progress_len = w.buffered().len;
    }

    /// A server's progress: its last line, between CRs and LFs.
    fn heard(ctx: *anyopaque, text: []const u8) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        var last: []const u8 = "";
        var it = std.mem.tokenizeAny(u8, text, "\r\n");
        while (it.next()) |piece| {
            const t = std.mem.trim(u8, piece, " ,");
            if (t.len > 0) last = t;
        }
        if (last.len > 0) j.setProgress(last);
    }

    /// Pushes the branch checked out (#452): to its upstream's remote, else
    /// origin, else the only one; Publish when it has no upstream. The
    /// tags go there too (#465); a remote branch is deleted on the remote
    /// its remote-tracking ref maps from.
    fn pushWork(j: *Job) !void {
        var repo = (Repo.discover(j.gpa, j.io, j.root, .{}) catch null) orelse return j.say(.warning, "Nothing to push: this folder isn't in a Git repository.", .{});
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(j.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const remotes = try fetch.remotes(a, &repo);
        if (remotes.len == 0) return j.say(.warning, "Nowhere to push: this repository has no remotes.", .{});
        var hb: [512]u8 = undefined;
        var branch: []const u8 = "";
        var remote: fetch.Remote = undefined;
        if (j.op == .delete_remote) {
            // The remote and branch it maps from now, as confirmed.
            const target = j.target_buf[0..j.target_len];
            const want_remote = j.del_remote_buf[0..j.del_remote_len];
            const want_branch = j.del_branch_buf[0..j.del_branch_len];
            const tracking = try std.fmt.allocPrint(a, "refs/remotes/{s}", .{target});
            switch (try push.sourceOf(a, remotes, tracking)) {
                .found => |f| {
                    if (!std.mem.eql(u8, f.remote.name, want_remote) or !std.mem.eql(u8, f.branch, want_branch))
                        return j.say(.warning, "Not deleted: {s} maps from {s} on {s} now, not {s} on {s} as asked.", .{ target, f.branch, f.remote.name, want_branch, want_remote });
                    remote = f.remote;
                    branch = f.branch;
                },
                .none => return j.say(.warning, "Not deleted: {s} isn't a branch of any remote's, as their fetch refspecs say.", .{target}),
                .ambiguous => return j.say(.warning, "Not deleted: more than one remote branch maps to {s}.", .{target}),
            }
        } else {
            const head = repo.head(&hb) catch return j.say(.warning, "Nothing to push: HEAD doesn't read.", .{});
            if (head.branch) |b| branch = b else if (j.op != .push_tags) return j.say(.warning, "Nothing to push: HEAD isn't on a branch (detached).", .{});
            const config = @import("../git/refs.zig").readConfig(a, &repo) catch "";
            // The branch's own remote when it names one, and only that one:
            // origin or the only remote stand in only when it names none
            // (#469).
            const named = if (branch.len > 0) try git_config.get(a, config, try std.fmt.allocPrint(a, "branch \"{s}\"", .{branch}), "remote") else null;
            const want = named orelse "origin";
            remote = for (remotes) |r| {
                if (std.mem.eql(u8, r.name, want)) break r;
            } else if (named != null)
                return j.say(.warning, "Not pushed: {s}'s upstream is on {s}, which isn't one of this repository's remotes.", .{ branch, want })
            else if (remotes.len == 1) remotes[0] else return j.say(.warning, "Not pushed: {s} has no upstream and there's no remote named origin; set its upstream first.", .{if (branch.len > 0) branch else "HEAD"});
        }
        const repo_config = if (j.trusted) try std.fmt.allocPrint(a, "{s}/config", .{repo.common_dir}) else null;
        const helpers = try credential.helpers(a, j.io, j.places, repo_config);
        const command = try sshCommand(a, j.io, &j.env, j.places, repo_config);
        // push.default runs nothing and sends nothing: the repository's
        // own config counts in an untrusted folder too. push.pushOption
        // sends what it says to the server: the folder's own only once
        // it's trusted.
        const own_config = try std.fmt.allocPrint(a, "{s}/config", .{repo.common_dir});
        const defaults = try configValues(a, j.io, j.places, own_config, "push", "default");
        const default: push.Default = if (defaults.len == 0) .simple else push.Default.parse(defaults[defaults.len - 1]) orelse blk: {
            log.info("push.default {s} isn't one swala knows: simple", .{defaults[defaults.len - 1]});
            break :blk .simple;
        };
        // An empty one clears those before it, as git's.
        const all_options = try configValues(a, j.io, j.places, repo_config, "push", "pushOption");
        var first: usize = 0;
        for (all_options, 0..) |o, i| if (o.len == 0) {
            first = i + 1;
        };
        j.remote_len = @min(remote.name.len, j.remote_buf.len);
        @memcpy(j.remote_buf[0..j.remote_len], remote.name[0..j.remote_len]);
        j.setProgress("");
        var p: push.Push = .{ .arena = .init(j.gpa) };
        defer p.deinit();
        const opts: push.Options = .{ .force = j.op == .force_push, .default = default, .push_options = all_options[first..], .transport = .{
            .ssh = .{ .command = command, .program = j.ssh_program, .environ = &j.env },
            .http = .{ .helpers = helpers, .environ = &j.env },
            .progress = .{ .ctx = j, .say = heard },
            .cancel = &j.cancel,
        } };
        (switch (j.op) {
            .push_tags => push.pushTags(j.gpa, j.io, &repo, remote, opts, &p),
            .delete_remote => push.deleteBranch(j.gpa, j.io, &repo, remote, branch, j.confirmed, opts, &p),
            else => push.pushBranch(j.gpa, j.io, &repo, remote, branch, opts, &p),
        }) catch |e| return switch (e) {
            error.Cancelled => if (j.untrusted.load(.acquire)) j.say(.warning, "Push stopped: the folder isn't trusted now.", .{}) else j.say(.info, "Push cancelled.", .{}),
            error.OutOfMemory => error.OutOfMemory,
            error.Unsupported, error.Failed => j.say(.warning, "Couldn't {s} {s}: {s}.", .{ if (j.op == .delete_remote) "delete on" else "push to", remote.name, p.why() }),
        };
        switch (j.op) {
            .push_tags => switch (p.how) {
                .pushed => if (p.rejected > 0)
                    j.say(.warning, "Pushed {d} tag{s} to {s}; {d} not: {s}.", .{ p.updated, if (p.updated == 1) "" else "s", remote.name, p.rejected, p.why() })
                else
                    j.say(.info, "Pushed {d} tag{s} to {s}.", .{ p.updated, if (p.updated == 1) "" else "s", remote.name }),
                .up_to_date => j.say(.info, "The tags are up to date with {s}: nothing to push.", .{remote.name}),
                .refused => j.say(.warning, "Tags not pushed: {s}.", .{p.why()}),
            },
            .delete_remote => switch (p.how) {
                .pushed => j.say(.info, "Deleted {s} on {s}.", .{ branch, remote.name }),
                .up_to_date, .refused => j.say(.warning, "Not deleted: {s}.", .{p.why()}),
            },
            else => switch (p.how) {
                .pushed => if (p.published)
                    j.say(.info, "Published {s} to {s}: it tracks {s}/{s} now.", .{ branch, remote.name, remote.name, branch })
                else
                    j.say(.info, "Pushed {s} to {s}.", .{ branch, remote.name }),
                .up_to_date => j.say(.info, "{s} is up to date with {s}: nothing to push.", .{ branch, remote.name }),
                .refused => j.say(.warning, "Not pushed: {s}.", .{p.why()}),
            },
        }
    }

    fn work(j: *Job) !void {
        var repo = (Repo.discover(j.gpa, j.io, j.root, .{}) catch null) orelse return j.say(.warning, "Nothing to fetch: this folder isn't in a Git repository.", .{});
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(j.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const remotes = try fetch.remotes(a, &repo);
        if (remotes.len == 0) return j.say(.warning, "Nothing to fetch: this repository has no remotes.", .{});
        const repo_config = if (j.trusted) try std.fmt.allocPrint(a, "{s}/config", .{repo.common_dir}) else null;
        const helpers = try credential.helpers(a, j.io, j.places, repo_config);
        const command = try sshCommand(a, j.io, &j.env, j.places, repo_config);
        var made: usize = 0;
        var moved: usize = 0;
        var refused: std.ArrayList([]const u8) = .empty;
        var held: std.ArrayList([]const u8) = .empty;
        var failed: std.ArrayList(u8) = .empty;
        var fetched: usize = 0;
        for (remotes) |remote| {
            j.remote_len = @min(remote.name.len, j.remote_buf.len);
            @memcpy(j.remote_buf[0..j.remote_len], remote.name[0..j.remote_len]);
            j.setProgress("");
            var f: fetch.Fetch = .{ .arena = .init(j.gpa) };
            defer f.deinit();
            fetch.fetch(j.gpa, j.io, &repo, remote, .{
                .ssh = .{ .command = command, .program = j.ssh_program, .environ = &j.env },
                .http = .{ .helpers = helpers, .environ = &j.env },
                .progress = .{ .ctx = j, .say = heard },
                .cancel = &j.cancel,
            }, &f) catch |e| switch (e) {
                error.Cancelled => return if (j.untrusted.load(.acquire)) j.say(.warning, "Fetch stopped: the folder isn't trusted now.", .{}) else j.say(.info, "Fetch cancelled.", .{}),
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported, error.Failed => {
                    if (failed.items.len > 0) try failed.appendSlice(a, "; ");
                    try failed.print(a, "{s}: {s}", .{ remote.name, f.why() });
                    continue;
                },
            };
            fetched += 1;
            for (f.updates) |u| switch (u.how) {
                .created => made += 1,
                .fast_forward, .forced => moved += 1,
                .refused => try refused.append(a, try a.dupe(u8, @import("../scm_panel.zig").shortRef(u.name))),
                .checked_out => try held.append(a, try a.dupe(u8, @import("../scm_panel.zig").shortRef(u.name))),
                .unchanged => {},
            };
        }
        var w: std.Io.Writer = .fixed(&j.said_buf);
        if (made + moved == 0 and refused.items.len == 0 and held.items.len == 0 and failed.items.len == 0) {
            w.writeAll("Fetched: everything was up to date.") catch {};
        } else if (fetched > 0) {
            w.writeAll("Fetched:") catch {};
            var any = false;
            if (moved > 0) {
                w.print(" {d} branch{s} updated", .{ moved, if (moved == 1) "" else "es" }) catch {};
                any = true;
            }
            if (made > 0) {
                w.print("{s} {d} new", .{ if (any) "," else "", made }) catch {};
                any = true;
            }
            if (!any) w.writeAll(" nothing new") catch {};
            w.writeAll(".") catch {};
        }
        if (refused.items.len > 0) {
            w.print(" Not updated, as it isn't a fast-forward and its refspec has no +: {s}", .{refused.items[0]}) catch {};
            if (refused.items.len > 1) w.print(" and {d} more", .{refused.items.len - 1}) catch {};
            w.writeAll(".") catch {};
        }
        if (held.items.len > 0) {
            w.print(" Not updated, as it's checked out: {s}", .{held.items[0]}) catch {};
            if (held.items.len > 1) w.print(" and {d} more", .{held.items.len - 1}) catch {};
            w.writeAll(".") catch {};
        }
        if (failed.items.len > 0) w.print("{s}Couldn't fetch {s}.", .{ if (w.buffered().len > 0) " " else "", failed.items }) catch {};
        j.said_len = w.buffered().len;
        j.tone = if (failed.items.len > 0 or refused.items.len > 0 or held.items.len > 0) .warning else if (j.quiet) .none else .info;
    }

    /// Waits for the thread and frees the job.
    fn finish(j: *Job) void {
        j.thread.join();
        j.env.deinit();
        j.gpa.free(j.root);
        j.gpa.free(j.ssh_program);
        if (j.home) |h| j.gpa.free(h);
        if (j.xdg) |x| j.gpa.free(x);
        j.gpa.destroy(j);
    }
};

/// Every `key` of `[section]` in the user's git config files then
/// `repo_config`'s, in order (#465).
fn configValues(a: std.mem.Allocator, io: std.Io, places: git_config.Places, repo_config: ?[]const u8, section: []const u8, key: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ((try configFiles(a, places, repo_config)).items) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(git_config.max_file)) catch continue;
        try out.appendSlice(a, try git_config.all(a, text, section, key));
    }
    return out.items;
}

/// The user's git config files, then `repo_config`.
fn configFiles(a: std.mem.Allocator, places: git_config.Places, repo_config: ?[]const u8) !std.ArrayList([]const u8) {
    var files: std.ArrayList([]const u8) = .empty;
    if (places.home) |home| if (std.fs.path.isAbsolute(home)) {
        // An empty or relative XDG_CONFIG_HOME is as if unset (#469).
        const xdg = if (places.xdg_config_home) |x| if (x.len > 0 and std.fs.path.isAbsolute(x)) x else null else null;
        try files.append(a, if (xdg) |x| try std.fs.path.join(a, &.{ x, "git", "config" }) else try std.fs.path.join(a, &.{ home, ".config", "git", "config" }));
        try files.append(a, try std.fs.path.join(a, &.{ home, ".gitconfig" }));
    };
    if (repo_config) |r| try files.append(a, r);
    return files;
}

/// `GIT_SSH_COMMAND`, else the last `core.sshCommand` of the user's git
/// config files then (given only when trusted) the repository's.
fn sshCommand(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, places: git_config.Places, repo_config: ?[]const u8) !?[]const u8 {
    if (env.get("GIT_SSH_COMMAND")) |c| if (c.len > 0) return c;
    const files = try configFiles(a, places, repo_config);
    var found: ?[]const u8 = null;
    for (files.items) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(git_config.max_file)) catch continue;
        const values = try git_config.all(a, text, "core", "sshCommand");
        if (values.len > 0) found = if (values[values.len - 1].len > 0) values[values.len - 1] else null;
    }
    return found;
}

/// The `fetch` command: every remote fetched, on a thread; said when
/// one runs already.
pub fn request(v: *View) !void {
    if (v.fetcher.busy()) return v.say(.info, "A fetch is under way: its progress is in the status bar.", .{});
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository to fetch.", .{});
    start(v, false) catch |e| v.say(.warning, "Fetch couldn't start: {t}.", .{e});
}

pub const Op = enum { fetch, push, force_push, push_tags, delete_remote };

/// The `push` command (#452): the branch checked out pushed to its
/// upstream, or published when it has none.
pub fn requestPush(v: *View) !void {
    return requestOp(v, .push);
}

/// `force_push`: pushed over the remote's branch only where it was last
/// fetched (`--force-with-lease`).
pub fn requestForcePush(v: *View) !void {
    return requestOp(v, .force_push);
}

/// `push_tags` (#465): every tag the remote lacks pushed, to where the
/// branch would go.
pub fn requestPushTags(v: *View) !void {
    return requestOp(v, .push_tags);
}

/// The branch picker's Delete on a remote branch (#465), once asked:
/// `name` ("origin/feature") deleted as `branch` on `remote`, as
/// confirmed, only while it's at `confirmed` there.
pub fn requestDeleteRemote(v: *View, name: []const u8, remote: []const u8, branch: []const u8, confirmed: @import("../git/object.zig").Oid) !void {
    if (v.fetcher.busy()) return v.say(.info, "A fetch or push is under way: try again once it's done.", .{});
    if (!v.hasProject()) return;
    if (remote.len > 64 or branch.len > 256) return v.say(.warning, "Not deleted: the name is too long.", .{});
    startOpOn(v, false, .delete_remote, name, .{ .remote = remote, .branch = branch, .confirmed = confirmed }) catch |e| v.say(.warning, "The delete couldn't start: {t}.", .{e});
}

/// What a delete was confirmed as.
const Confirmed = struct { remote: []const u8 = "", branch: []const u8 = "", confirmed: @import("../git/object.zig").Oid = @splat(0) };

fn requestOp(v: *View, op: Op) !void {
    if (v.fetcher.busy()) return v.say(.info, "A fetch or push is under way: its progress is in the status bar.", .{});
    if (!v.hasProject()) return v.say(.info, "Open a folder in a Git repository to push.", .{});
    startOp(v, false, op) catch |e| v.say(.warning, "Push couldn't start: {t}.", .{e});
}

fn start(v: *View, quiet: bool) !void {
    return startOp(v, quiet, .fetch);
}

fn startOp(v: *View, quiet: bool, op: Op) !void {
    return startOpOn(v, quiet, op, "", .{});
}

fn startOpOn(v: *View, quiet: bool, op: Op, target: []const u8, del: Confirmed) !void {
    if (target.len > 256) return error.NameTooLong;
    const bg = v.project.background orelse return error.NoBackground;
    const gpa = v.editor.gpa;
    var env = if (v.files) |fs| if (fs.env) |e| try e.merged(gpa, v.project.root, &.{}) else try fallbackEnv(gpa) else try fallbackEnv(gpa);
    errdefer env.deinit();
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    const root = try gpa.dupe(u8, v.project.root);
    errdefer gpa.free(root);
    const program = try gpa.dupe(u8, v.fetcher.ssh_program);
    errdefer gpa.free(program);
    const home = if (v.project.global_ignore.home) |h| try gpa.dupe(u8, h) else null;
    errdefer if (home) |h| gpa.free(h);
    const xdg = if (v.project.global_ignore.xdg_config_home) |x| try gpa.dupe(u8, x) else null;
    errdefer if (xdg) |x| gpa.free(x);
    j.* = .{
        .gpa = gpa,
        .io = bg.io,
        .root = root,
        .env = env,
        .places = .{ .home = home, .xdg_config_home = xdg },
        .home = home,
        .xdg = xdg,
        .trusted = v.trust.trusts(v.project.root),
        .quiet = quiet,
        .op = op,
        .ssh_program = program,
        .wake = bg.wake,
    };
    @memcpy(j.target_buf[0..target.len], target);
    j.target_len = target.len;
    @memcpy(j.del_remote_buf[0..del.remote.len], del.remote);
    j.del_remote_len = del.remote.len;
    @memcpy(j.del_branch_buf[0..del.branch.len], del.branch);
    j.del_branch_len = del.branch.len;
    j.confirmed = del.confirmed;
    j.setProgress("");
    j.thread = try std.Thread.spawn(.{}, Job.run, .{j});
    v.fetcher.job = j;
}

/// The environment when swala's own isn't known (tests).
fn fallbackEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    var m: std.process.Environ.Map = .init(gpa);
    errdefer m.deinit();
    try m.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    return m;
}

/// Each frame: a finished fetch taken and said, Source Control read
/// again; `git.autofetch`'s next one started when due.
pub fn poll(v: *View, f: *zui.Ui.Frame) void {
    // A job that started trusted holds what trust gave it (the folder's
    // ssh command, its credential helpers): stopped once that's taken
    // back or another folder is open.
    if (v.fetcher.job) |j| if (j.trusted and !j.done.load(.acquire) and !j.untrusted.load(.acquire)) {
        if (!v.hasProject() or !std.mem.eql(u8, v.project.root, j.root) or !v.trust.trusts(v.project.root)) {
            j.untrusted.store(true, .release);
            j.cancel.cancel();
        }
    };
    if (v.fetcher.job) |j| if (j.done.load(.acquire)) {
        v.fetcher.job = null;
        const text = j.said_buf[0..j.said_len];
        switch (j.tone) {
            .info => v.say(.info, "{s}", .{text}),
            .warning => v.say(.warning, "{s}", .{text}),
            .none => {},
        }
        j.finish();
        v.scm.stale = true;
    };
    // Only in a trusted folder: unasked, swala reaches no host a
    // folder's own config names.
    if (!v.options.git_autofetch or !v.hasProject() or !v.trust.trusts(v.project.root)) {
        v.fetcher.last_auto_ms = null;
        return;
    }
    // Only in a repository, as last read.
    const st = v.scm.status orelse return;
    if (st.no_repo) return;
    const due = if (v.fetcher.last_auto_ms) |t| t + autofetch_ms else f.time_ms;
    if (f.time_ms >= due) {
        // Due while a fetch or push runs: its end wakes the window, and
        // that frame starts this one; no frames asked for till then.
        if (v.fetcher.busy()) return;
        v.fetcher.last_auto_ms = f.time_ms;
        start(v, true) catch |e| log.info("autofetch: not started: {t}", .{e});
    }
    const next = (v.fetcher.last_auto_ms orelse f.time_ms) + autofetch_ms - f.time_ms;
    const left: u32 = @intCast(std.math.clamp(next, 0, std.math.maxInt(u31)));
    f.redrawIn(left);
}

/// "just now", "4 min ago", "2 h ago", "3 days ago": how long since
/// `seconds` ago.
pub fn ago(buf: []u8, seconds: i64) []const u8 {
    const s = @max(0, seconds);
    return (if (s < 60)
        std.fmt.bufPrint(buf, "just now", .{})
    else if (s < 3600)
        std.fmt.bufPrint(buf, "{d} min ago", .{@divTrunc(s, 60)})
    else if (s < 86400)
        std.fmt.bufPrint(buf, "{d} h ago", .{@divTrunc(s, 3600)})
    else blk: {
        const d = @divTrunc(s, 86400);
        break :blk std.fmt.bufPrint(buf, "{d} day{s} ago", .{ d, if (d == 1) "" else "s" });
    }) catch "";
}

test "ago: just now, minutes, hours, days" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("just now", ago(&buf, 5));
    try std.testing.expectEqualStrings("just now", ago(&buf, -3));
    try std.testing.expectEqualStrings("3 min ago", ago(&buf, 200));
    try std.testing.expectEqualStrings("2 h ago", ago(&buf, 7300));
    try std.testing.expectEqualStrings("1 day ago", ago(&buf, 90000));
    try std.testing.expectEqualStrings("4 days ago", ago(&buf, 4 * 86400));
}

test "sshCommand: an empty or relative XDG_CONFIG_HOME reads ~/.config/git/config (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const home = rb[0..try tmp.dir.realPathFile(std.testing.io, ".", &rb)];
    try tmp.dir.createDirPath(std.testing.io, ".config/git");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/git/config", .data = "[core]\n\tsshCommand = wrap-ssh\n" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(arena.allocator());
    for ([_][]const u8{ "", "relative" }) |x| {
        const got = try sshCommand(arena.allocator(), std.testing.io, &env, .{ .home = home, .xdg_config_home = x }, null);
        try std.testing.expectEqualStrings("wrap-ssh", got orelse "");
    }
}
