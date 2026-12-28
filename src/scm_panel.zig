// SPDX-License-Identifier: MIT

//! The Source Control view (#168), in the side bar in the explorer's
//! place, as VS Code's Source Control, Zed's Git panel and JetBrains'
//! Commit window: what changed in the project's repository, from swala's
//! own reader (`git/status.zig`), under "Staged Changes" and "Changes",
//! each file with its status letter and folder. A file chosen (click,
//! Enter) opens. A tree for screen readers: the two groups, their files.
//!
//! Under the branch row, the commit message box and Commit, with Amend
//! (#328, `Box`; Ctrl+Enter in the box commits: `view/committing.zig`).
//!
//! Read again when the view opens, after a save, and when the window
//! gets the focus back (`stale`), on a thread of its own (`poll`): a
//! frame never waits for it.
// ponytail: diffs are the diff view and Review Changes (#24, #156). A
// read asked for while one runs waits for it to end, not cancelled.

const std = @import("std");
const zui = @import("zui");
const Repo = @import("git/Repo.zig");
const git_status = @import("git/status.zig");
const walk = @import("project/walk.zig");
const icons = @import("icons.zig");
const staging = @import("staging.zig");
const diff = @import("git/diff.zig");
const refs = @import("git/refs.zig");
const stash = @import("git/stash.zig");
const worktree = @import("git/worktree.zig");
const sequence = @import("git/sequence.zig");

const log = std.log.scoped(.swala);

pub const SourceControl = struct {
    /// In the side bar (the explorer hidden meanwhile).
    shown: bool = false,
    /// Rows count lines added and removed (`scm.counts`, #533).
    counts: bool = true,
    /// To be read again: `poll` starts a read.
    stale: bool = true,
    /// The last press on a row, for a double click (#489).
    /// The last press on a file's row: the file and group it was (a row's
    /// index moves when the status is read again or a group folds).
    last_press: ?struct { file: u64, ms: u32 } = null,
    /// The last status read; null before the first.
    status: ?Read = null,
    /// The read under way, on a thread of its own.
    job: ?*Job = null,
    selected: usize = 0,
    list_id: zui.Id = .none,
    /// Groups folded (#420): Staged, Unstaged; Stashes (#431);
    /// Worktrees (#444); Merge Changes (#429).
    folded: [5]bool = .{ false, false, false, false, false },
    /// How untracked files are found (tests leave the user's global
    /// ignore file out).
    walk_options: walk.Options = .{ .hidden = true, .git = true },
    /// Where the branch button was last drawn (#421); null when none.
    branch_at: ?zui.DrawList.Rect = null,
    /// A fetch under way (#451): the Fetch button reads Cancel Fetch.
    fetching: bool = false,
    /// What runs while `fetching` (#453): "fetch", "push", "pull",
    /// "sync"; the others say it's why they're off. `verb` the same for
    /// the Cancel button ("Cancel Pull").
    doing: []const u8 = "fetch",
    verb: []const u8 = "Fetch",
    /// Now, in seconds since the epoch, for "Fetched 3 min ago"; set by
    /// the view each frame.
    now_s: i64 = 0,
    /// The commit message box and Commit (#328).
    box: Box = .{},

    pub const Box = struct {
        /// The view's, set each frame before `build`.
        gpa: ?std.mem.Allocator = null,
        message: std.ArrayList(u8) = .empty,
        /// Its undo; made with `gpa` when first drawn.
        history: ?zui.widgets.TextHistory = null,
        amend: bool = false,
        /// A commit's hook running: Commit is off meanwhile.
        busy: bool = false,
        /// git continuing or aborting an operation (#428): its buttons
        /// are off meanwhile.
        op_busy: bool = false,
        /// The box to take the focus next frame.
        focus: bool = false,

        fn deinit(b: *Box) void {
            if (b.gpa) |g| b.message.deinit(g);
            if (b.history) |*h| h.deinit();
        }
    };

    pub const Group = enum { staged, unstaged, stashes, worktrees, merge };

    pub const Row = struct {
        /// A group's title ("Staged 2") or a file's path from the work
        /// tree.
        text: []const u8,
        /// A file's absolute path; empty for a group.
        full: []const u8 = "",
        /// The status letter (M, A, D, T, C, U); 0 for a group.
        code: u8 = 0,
        /// The group it's in, or is.
        group: Group,
        /// Lines added and removed (#420): HEAD to the index in Staged,
        /// the index to the file in Unstaged; null when not counted (a
        /// link, a file past `max_counted`).
        added: ?u32 = null,
        removed: ?u32 = null,
        /// A group's files, for its header.
        files: u32 = 0,
        /// A stash's row (#431): its place in `Read.stashes`.
        stash: ?u32 = null,
        /// A worktree's row (#444): its place in `Read.worktrees`.
        worktree: ?u32 = null,
        /// A conflicted file's row (#429): git's two letters ("UU"), and
        /// the merge conflicts left in the file on disk (null: not read).
        xy: [2]u8 = .{ 0, 0 },
        conflicts: ?u32 = null,
        /// A conflicted file deleted from the work tree: resolved as its
        /// deletion once marked (DU, UD).
        gone: bool = false,
    };

    /// Files bigger than this aren't counted (#420).
    pub const max_counted = 4 << 20;
    /// At most this many files counted in a read.
    pub const max_count_files = 2000;

    /// A status, made into rows.
    pub const Read = struct {
        arena: std.heap.ArenaAllocator,
        rows: []Row = &.{},
        /// How many files changed: the activity bar's badge.
        changed: usize = 0,
        /// The project isn't in a repository (or it can't be read).
        no_repo: bool = false,
        /// HEAD's branch (#421); null when detached or unread.
        branch: ?[]const u8 = null,
        /// HEAD's commit, abbreviated, when detached.
        detached: ?[]const u8 = null,
        /// The branch's upstream, short ("origin/main"), when it has one.
        upstream: ?[]const u8 = null,
        /// How far the branch is from its upstream, when both are there
        /// and the walk ended.
        apart: ?refs.Apart = null,
        /// When the repository was last fetched (#451): `FETCH_HEAD`'s
        /// time, seconds since the epoch.
        fetched_s: ?i64 = null,
        /// The repository's stashes (#431), newest first.
        stashes: []const stash.Stash = &.{},
        /// The repository's worktrees (#444), the main one first, when
        /// it has more than one; which is the folder open's.
        worktrees: []const worktree.Worktree = &.{},
        current_worktree: ?usize = null,
        /// A merge, rebase, cherry-pick, revert or bisect under way
        /// (#428): which, and in words ("Rebasing feat/x onto main · 3
        /// of 7").
        op: ?sequence.Op = null,
        operation: []const u8 = "",
        /// Files in conflict (unmerged in the index).
        conflicts: u32 = 0,
        /// Each changed file's letter, and each folder holding one the
        /// strongest of theirs (`stronger`), by its path from the folder
        /// open, `/`-separated (#519): the explorer's marks.
        marks: std.StringHashMapUnmanaged(u8) = .empty,
    };

    /// What the operation bar asks for (#428).
    pub const OpAction = enum { proceed, skip, abort };

    const Job = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        root: []u8,
        walk_options: walk.Options,
        wake: Done,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        result: error{OutOfMemory}!Read = error.OutOfMemory,

        fn run(j: *Job) void {
            j.result = read(j.gpa, j.io, j.root, j.walk_options);
            j.done.store(true, .release);
            j.wake.call(j.wake.ctx);
        }

        /// Waits for the thread and frees the job; the read's result,
        /// taken now that the thread is done.
        fn finish(j: *Job) error{OutOfMemory}!Read {
            j.thread.join();
            const result = j.result;
            j.gpa.free(j.root);
            j.gpa.destroy(j);
            return result;
        }
    };

    pub const Done = @import("rope.zig").Rope.Done;

    pub fn deinit(s: *SourceControl) void {
        if (s.job) |j| if (j.finish()) |r| {
            var arena = r.arena;
            arena.deinit();
        } else |_| {};
        if (s.status) |*r| r.arena.deinit();
        s.box.deinit();
        s.* = undefined;
    }

    /// Another folder is open: the old one's rows go (their buttons would
    /// act on its repository), read again when shown.
    pub fn forget(s: *SourceControl) void {
        if (s.status) |*r| r.arena.deinit();
        s.status = null;
        s.selected = 0;
        s.stale = true;
    }

    pub fn rows(s: *const SourceControl) []const Row {
        return if (s.status) |r| r.rows else &.{};
    }

    /// Files changed in the last status read; 0 outside a repository.
    pub fn changed(s: *const SourceControl) usize {
        return if (s.status) |r| r.changed else 0;
    }

    /// A read under way.
    pub fn busy(s: *const SourceControl) bool {
        return s.job != null;
    }

    /// Takes a finished read, and starts one when `stale` (one at a time:
    /// asked again meanwhile, the next starts after it). Never waits.
    pub fn poll(s: *SourceControl, gpa: std.mem.Allocator, io: std.Io, root: []const u8, wake: Done) void {
        if (s.job) |j| {
            if (!j.done.load(.acquire)) return;
            s.job = null;
            // Read for another folder than the one open now: dropped.
            const mine = std.mem.eql(u8, j.root, root);
            if (j.finish()) |r| {
                if (mine) {
                    if (s.status) |*old| old.arena.deinit();
                    s.status = r;
                    if (s.selected >= r.rows.len) s.selected = 0;
                } else {
                    var arena = r.arena;
                    arena.deinit();
                    s.stale = true;
                }
            } else |_| log.warn("source control: out of memory reading the status", .{});
        }
        if (!s.stale) return;
        const j = gpa.create(Job) catch return;
        j.* = .{ .gpa = gpa, .io = io, .root = gpa.dupe(u8, root) catch {
            gpa.destroy(j);
            return;
        }, .walk_options = s.walk_options, .wake = wake };
        j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch |e| {
            log.warn("source control: no thread to read the status: {t}", .{e});
            gpa.free(j.root);
            gpa.destroy(j);
            return;
        };
        s.job = j;
        s.stale = false;
    }

    /// The status of the repository `root` is in, as rows. On a thread
    /// of its own: `gpa` must be thread-safe.
    pub fn read(gpa: std.mem.Allocator, io: std.Io, root: []const u8, walk_options: walk.Options) error{OutOfMemory}!Read {
        var out: Read = .{ .arena = .init(gpa) };
        errdefer out.arena.deinit();
        const a = out.arena.allocator();
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs = abs_buf[0 .. std.Io.Dir.cwd().realPathFile(io, root, &abs_buf) catch {
            out.no_repo = true;
            return out;
        }];
        var repo = (Repo.discover(gpa, io, abs, .{}) catch |e| {
            log.info("source control: {s}: {t}", .{ root, e });
            out.no_repo = true;
            return out;
        }) orelse {
            out.no_repo = true;
            return out;
        };
        defer repo.deinit();
        readBranch(gpa, a, &repo, &out) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => log.info("source control: the branch: {t}", .{e}),
        };
        var st = git_status.status(gpa, io, &repo, .{ .walk = walk_options }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.info("source control: {s}: {t}", .{ root, e });
                out.no_repo = true;
                return out;
            },
        };
        defer st.deinit();
        const tree = repo.work_tree orelse abs;
        var list: std.ArrayList(Row) = .empty;
        var staged: usize = 0;
        var rest: usize = 0;
        var merging: usize = 0;
        for (st.entries) |e| {
            if (e.unmerged()) {
                merging += 1;
                continue;
            }
            if (e.staged != .none and e.staged != .untracked) staged += 1;
            if (e.unstaged != .none or e.staged == .untracked) rest += 1;
        }
        out.changed = st.entries.len;
        try readMarks(a, &out.marks, st.entries, repo.work_tree orelse abs, abs);
        // AA and DD too (both added, both deleted): `Entry.unmerged`.
        out.conflicts = @intCast(@min(merging, std.math.maxInt(u32)));
        if (try sequence.read(a, io, repo.git_dir)) |seq| {
            out.op = seq.op;
            // The rebase's onto by a branch there, as people name it.
            var onto: ?[]const u8 = null;
            if (seq.onto) |o| if (refs.list(gpa, &repo)) |bl| {
                var l = bl;
                defer l.deinit();
                for (l.local) |b| if (std.mem.eql(u8, &b.oid, &o)) {
                    onto = try a.dupe(u8, b.name);
                    break;
                };
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            out.operation = try sequence.describe(a, seq, onto, out.branch);
        }
        // Staged first, then the rest: changes not staged and files git
        // doesn't track (VS Code's "U").
        // Blobs past the cap refused before they're inflated (counting
        // reads nothing bigger).
        repo.options.max_object = max_counted;
        // An index that can't be read isn't an empty one: no counts then
        // (#469). None at all (a new repository) is empty.
        var unreadable = false;
        var index = repo.readIndex(gpa) catch blk: {
            unreadable = true;
            break :blk null;
        };
        defer if (index) |*x| x.deinit();
        var counter: Counter = .{ .gpa = gpa, .io = io, .repo = &repo, .index = if (index) |*x| x else null, .tree = tree, .head = st.head, .done = if (unreadable) max_count_files else 0 };
        // Conflicted files first (#429), as VS Code's Merge Changes.
        if (merging > 0) {
            try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Merge Changes {d}", .{merging}), .group = .merge, .files = @intCast(merging) });
            for (st.entries) |e| if (e.unmerged()) {
                var row = try fileRow(a, tree, e.path, 'C', .merge);
                row.xy = .{ @backingInt(e.staged), @backingInt(e.unstaged) };
                row.conflicts = conflictsOnDisk(gpa, io, row.full);
                if (row.conflicts == null) row.gone = if (std.Io.Dir.cwd().statFile(io, row.full, .{ .follow_symlinks = false })) |_| false else |err| err == error.FileNotFound;
                try list.append(a, row);
            };
        }
        if (staged > 0) {
            try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Staged {d}", .{staged}), .group = .staged, .files = @intCast(staged) });
            for (st.entries) |e| if (!e.unmerged() and e.staged != .none and e.staged != .untracked) {
                var row = try fileRow(a, tree, e.path, letter(e.staged), .staged);
                counter.count(&row, e.path);
                try list.append(a, row);
            };
        }
        if (rest > 0) {
            try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Unstaged {d}", .{rest}), .group = .unstaged, .files = @intCast(rest) });
            for (st.entries) |e| if (!e.unmerged() and (e.unstaged != .none or e.staged == .untracked)) {
                const code: u8 = if (e.staged == .untracked) 'U' else letter(e.unstaged);
                var row = try fileRow(a, tree, e.path, code, .unstaged);
                counter.count(&row, e.path);
                try list.append(a, row);
            };
        }
        // The stashes (#431), after the changes; one that can't be read
        // leaves them out (said in the log).
        if (stash.list(gpa, &repo)) |sl| {
            var l = sl;
            defer l.deinit();
            const copy = try a.alloc(stash.Stash, l.stashes.len);
            for (l.stashes, copy) |x, *y| y.* = .{ .index = x.index, .oid = x.oid, .message = try a.dupe(u8, x.message), .branch = if (x.branch) |b| try a.dupe(u8, b) else null, .time = x.time };
            out.stashes = copy;
            if (copy.len > 0) {
                try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Stashes {d}", .{copy.len}), .group = .stashes, .files = @intCast(copy.len) });
                for (copy, 0..) |x, i| try list.append(a, .{ .text = x.message, .code = 'S', .group = .stashes, .stash = @intCast(i) });
            }
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => log.info("source control: the stashes: {t}", .{e}),
        }
        // The worktrees (#444), when there's more than one.
        {
            var wl = try worktree.list(a, &repo);
            if (wl.worktrees.len > 1) {
                out.worktrees = wl.worktrees;
                out.current_worktree = worktree.currentOf(io, abs, wl.worktrees);
                try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Worktrees {d}", .{wl.worktrees.len}), .group = .worktrees, .files = @intCast(wl.worktrees.len) });
                for (wl.worktrees, 0..) |w, i| try list.append(a, .{ .text = std.fs.path.basename(w.path), .code = 'W', .group = .worktrees, .worktree = @intCast(i) });
            } else wl.deinit();
        }
        out.rows = list.items;
        return out;
    }

    /// HEAD's branch, its upstream and how far apart they are, into `out`.
    fn readBranch(gpa: std.mem.Allocator, a: std.mem.Allocator, repo: *Repo, out: *Read) !void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&path_buf, "{s}/FETCH_HEAD", .{repo.git_dir})) |path| {
            if (std.Io.Dir.cwd().statFile(repo.io, path, .{})) |st| {
                out.fetched_s = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
            } else |_| {}
        } else |_| {}
        var buf: [512]u8 = undefined;
        const head = try repo.head(&buf);
        const name = head.branch orelse {
            if (head.oid) |o| out.detached = try a.dupe(u8, object_hex(o)[0..7]);
            return;
        };
        out.branch = try a.dupe(u8, name);
        var list = try refs.list(gpa, repo);
        defer list.deinit();
        const b = list.findLocal(name) orelse return;
        const up = b.upstream orelse return;
        out.upstream = try a.dupe(u8, shortRef(up));
        const up_oid = b.upstream_oid orelse return;
        out.apart = try refs.apart(gpa, repo, b.oid, up_oid);
    }

    /// The merge conflicts in the file at `full` (#429): a regular file
    /// within `max_counted`, never through a link; null when not read.
    fn conflictsOnDisk(gpa: std.mem.Allocator, io: std.Io, full: []const u8) ?u32 {
        const st = std.Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch return null;
        if (st.kind != .file or st.size > max_counted) return null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(max_counted + 1)) catch return null;
        defer gpa.free(bytes);
        var rope = @import("rope.zig").Rope.init(gpa, bytes) catch return null;
        defer rope.deinit();
        const n = @import("conflicts.zig").count(gpa, &rope) catch return null;
        return @intCast(n);
    }

    fn fileRow(a: std.mem.Allocator, tree: []const u8, path: []const u8, code: u8, group: Group) !Row {
        return .{ .text = try a.dupe(u8, path), .full = try std.fs.path.join(a, &.{ tree, path }), .code = code, .group = group };
    }

    /// Counts rows' lines added and removed, against one index read and
    /// HEAD's files as the status flattened them (#470: each looked up by
    /// binary search, no tree walked per file).
    const Counter = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        repo: *Repo,
        index: ?*const @import("git/index.zig").Index,
        tree: []const u8,
        head: []const staging.TreeFile,
        done: usize = 0,

        fn count(c: *Counter, row: *Row, rel: []const u8) void {
            if (c.done >= max_count_files) return;
            c.done += 1;
            var arena: std.heap.ArenaAllocator = .init(c.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const old, const new = c.texts(a, row.*, rel) catch return;
            if (old.len > max_counted or new.len > max_counted) return;
            const hunks = diff.lines(a, old, new, .{}) catch return;
            var added: u32 = 0;
            var removed: u32 = 0;
            for (hunks) |h| {
                added += h.b_len;
                removed += h.a_len;
            }
            row.added = added;
            row.removed = removed;
        }

        /// The row's text before and after: HEAD's and the index's in
        /// Staged, the index's and the file's in Unstaged ("" for none).
        fn texts(c: *Counter, a: std.mem.Allocator, row: Row, rel: []const u8) ![2][]const u8 {
            const index_text: []const u8 = if (c.index) |x| (if (try staging.sortedEntryOf(x, rel)) |e| try staging.blobIn(c.repo, a, e.oid) else "") else "";
            if (row.group == .staged) {
                const head_text: []const u8 = if (try staging.headEntryOf(c.head, rel)) |e| try staging.blobIn(c.repo, a, e.oid) else "";
                return .{ head_text, index_text };
            }
            if (row.code == 'T') return error.NotText;
            // Only a regular file within the cap is read: never a FIFO or
            // a device (a read that waits forever), nor through a link.
            if (row.code != 'D') {
                const st = try std.Io.Dir.cwd().statFile(c.io, row.full, .{ .follow_symlinks = false });
                if (st.kind != .file or st.size > max_counted) return error.NotText;
            }
            const file: []const u8 = if (row.code == 'D') "" else std.Io.Dir.cwd().readFileAlloc(c.io, row.full, a, .limited(max_counted + 1)) catch |e| switch (e) {
                error.StreamTooLong => return error.TooBig,
                else => return e,
            };
            return .{ if (row.code == 'U') "" else index_text, file };
        }
    };

    /// What the view was asked to do (paths in `f.arena`).
    pub const Outcome = union(enum) {
        /// A file chosen: opened with its changes (#24).
        open: []const u8,
        /// A file double-clicked or Alt+Entered (#489): its text, no diff.
        open_text: []const u8,
        /// A row's button (#420), for the file at this path.
        stage: File,
        unstage: File,
        roll_back: File,
        /// A group's buttons.
        stage_all,
        unstage_all,
        roll_back_all,
        /// The branch button (#421): the picker, under this rect.
        branches: zui.DrawList.Rect,
        /// Fetch (#451), and Cancel Fetch while one runs.
        fetch,
        cancel_fetch,
        /// Push, or Publish Branch when it has no upstream (#452).
        push,
        /// Push Tags (#465).
        push_tags,
        /// Pull and Sync (#453); Publish Branch in Sync's place without
        /// an upstream.
        pull,
        sync,
        publish,
        /// The … menu's Stash… (the dialog) and Stash Staged (#431).
        /// Commit pressed, or Ctrl+Enter in the message box (#328).
        commit,
        /// The operation bar's Continue, Skip or Abort (#428).
        operation: OpAction,
        stash_ask,
        stash_staged,
        /// A stash row's buttons, and the row chosen (its changes shown).
        stash_apply: StashPick,
        stash_pop: StashPick,
        stash_drop: StashPick,
        show_stash: StashPick,
        /// A worktree chosen (#444): its folder opened, unless gone.
        open_worktree: struct { path: []const u8, unopenable: bool, current: bool },
        /// The … menu's Remotes… (#454): the popup, under this rect.
        remotes: zui.DrawList.Rect,
    };

    /// A stash, by its `stash@{n}` and the commit it was when listed.
    pub const StashPick = struct { index: u32, oid: @import("git/object.zig").Oid };

    pub const File = struct { full: []const u8, rel: []const u8, code: u8 };

    /// What Sync will do (#453), as last fetched: "Pull 1, then push 2",
    /// "Pull 1", "Push 2"; "Sync" when level or not known.
    pub fn syncLabel(a: std.mem.Allocator, apart: ?refs.Apart) ![]const u8 {
        const ap = apart orelse return "Sync";
        if (ap.behind > 0 and ap.ahead > 0) return std.fmt.allocPrint(a, "Pull {d}, then push {d}", .{ ap.behind, ap.ahead });
        if (ap.behind > 0) return std.fmt.allocPrint(a, "Pull {d}", .{ap.behind});
        if (ap.ahead > 0) return std.fmt.allocPrint(a, "Push {d}", .{ap.ahead});
        return "Sync";
    }

    /// A button just drawn off: why, as its description (a disabled
    /// widget has no region for its tooltip to describe).
    fn offWhy(f: *zui.Ui.Frame, why: []const u8) !void {
        if (why.len == 0) return;
        f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = why;
    }

    /// The rows shown: a folded group's files left out (#420).
    fn shownRows(s: *const SourceControl, a: std.mem.Allocator) ![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        for (s.rows(), 0..) |r, i| if (r.code == 0 or !s.folded[@backingInt(r.group)]) try out.append(a, @intCast(i));
        return out.items;
    }

    /// The view in `rect`, and what it was asked to do.
    pub fn build(s: *SourceControl, f: *zui.Ui.Frame, whole: zui.DrawList.Rect, diff_colors: @import("diff_colors.zig").Colors) !?Outcome {
        const c = f.theme.colors;
        try f.draw(.{ .rect = .{ .bounds = whole, .color = c.surface } });
        const no_repo = if (s.status) |r| r.no_repo else false;
        // The branch button along the top (#421).
        var rect = whole;
        s.branch_at = null;
        if (!no_repo) if (s.status) |st| if (st.op != null) {
            if (try s.operationBar(f, &rect, st)) |act| return .{ .operation = act };
        };
        if (!no_repo) if (s.status) |st| if (st.branch != null or st.detached != null) {
            const h = zui.widgets.controlHeight(f);
            var bar: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = h };
            // Fetch at the row's end (#451), then Sync (or Publish
            // Branch) and Pull before it (#453).
            var fetch_asked: ?Outcome = null;
            // The … menu at the row's end: Remotes… (#454), Stash… and
            // Stash Staged (#431), Push Tags (#465, detached too); all but
            // Remotes… off while a job runs.
            if (bar.w > 5 * h) {
                const mw = @round(h * 1.5);
                const mb: zui.DrawList.Rect = .{ .x = bar.x + bar.w - mw, .y = bar.y, .w = mw, .h = h };
                const items = [_]zui.widgets.MenuItem{ .{ .label = "Remotes…" }, .{ .label = "Stash…", .disabled = s.fetching }, .{ .label = "Stash Staged", .disabled = s.fetching }, .{ .label = "Push Tags", .disabled = s.fetching } };
                if (try zui.widgets.menuButton(f, @src(), mb, "", &items, .{ .icon = zui.icons.lucide.ellipsis, .label = "More Actions", .variant = .flat })) |pick|
                    fetch_asked = switch (pick.item) {
                        0 => .{ .remotes = bar },
                        1 => .stash_ask,
                        2 => .stash_staged,
                        else => .push_tags,
                    };
                try zui.widgets.tooltip(f, @src(), mb, "More Actions", .{});
                bar.w -= mw;
            }
            if (bar.w > 4 * h) {
                const b: zui.DrawList.Rect = .{ .x = bar.x + bar.w - h, .y = bar.y, .w = h, .h = h };
                const label = if (s.fetching) try std.fmt.allocPrint(f.arena, "Cancel {s}", .{s.verb}) else "Fetch";
                if (try zui.widgets.iconButton(f, @src(), b, if (s.fetching) zui.icons.lucide.x else zui.icons.lucide.refresh_cw, label, .{ .variant = .flat })) fetch_asked = if (s.fetching) .cancel_fetch else .fetch;
                try zui.widgets.tooltip(f, @src(), b, label, .{});
                bar.w -= h;
                // On a branch: off, saying why, while a job runs.
                const why = if (s.fetching) try std.fmt.allocPrint(f.arena, "A {s} is under way", .{s.doing}) else "";
                if (st.branch != null and bar.w > 4 * h) {
                    const sb: zui.DrawList.Rect = .{ .x = bar.x + bar.w - h, .y = bar.y, .w = h, .h = h };
                    const slabel = if (st.upstream == null) "Publish Branch" else try syncLabel(f.arena, st.apart);
                    const sicon = if (st.upstream == null) zui.icons.lucide.cloud_upload else zui.icons.lucide.arrow_down_up;
                    if (try zui.widgets.iconButton(f, @src(), sb, sicon, slabel, .{ .variant = .flat, .disabled = s.fetching, .busy = s.fetching and (std.mem.eql(u8, s.doing, "sync") or st.upstream == null and std.mem.eql(u8, s.doing, "push")) })) fetch_asked = if (st.upstream == null) .publish else .sync;
                    try offWhy(f, why);
                    try zui.widgets.tooltip(f, @src(), sb, if (why.len > 0) try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ slabel, why }) else slabel, .{});
                    bar.w -= h;
                }
                if (st.branch != null and st.upstream != null and bar.w > 4 * h) {
                    const pb: zui.DrawList.Rect = .{ .x = bar.x + bar.w - h, .y = bar.y, .w = h, .h = h };
                    const behind = if (st.apart) |ap| ap.behind else 0;
                    const plabel = if (behind > 0) try std.fmt.allocPrint(f.arena, "Pull {d}", .{behind}) else "Pull";
                    if (try zui.widgets.iconButton(f, @src(), pb, zui.icons.lucide.arrow_down, plabel, .{ .variant = .flat, .disabled = s.fetching, .busy = s.fetching and std.mem.eql(u8, s.doing, "pull") })) fetch_asked = .pull;
                    try offWhy(f, why);
                    try zui.widgets.tooltip(f, @src(), pb, if (why.len > 0) try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ plabel, why }) else plabel, .{});
                    bar.w -= h;
                }
            }
            s.branch_at = bar;
            if (try branchButton(f, bar, st)) |at| return .{ .branches = at };
            if (fetch_asked) |o| return o;
            rect.y += h;
            rect.h = @max(0, rect.h - h);
            // What it tracks and when it was last fetched, under the
            // button (#453): "Tracks origin/main · fetched 3 min ago".
            if (st.fetched_s != null or st.upstream != null) {
                const small = zui.widgets.controlHeight(f) * 0.75;
                const pad = @round(8 * f.scale);
                var ab: [32]u8 = undefined;
                const ago = if (st.fetched_s) |t| @import("view/fetching.zig").ago(&ab, s.now_s - t) else "";
                const text = if (st.upstream) |up|
                    if (ago.len > 0) try std.fmt.allocPrint(f.arena, "Tracks {s} \u{00b7} fetched {s}", .{ up, ago }) else try std.fmt.allocPrint(f.arena, "Tracks {s}", .{up})
                else
                    try std.fmt.allocPrint(f.arena, "Fetched {s}", .{ago});
                if (rect.w > 2 * pad) try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = rect.w - 2 * pad, .h = small }, text, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
                rect.y += small;
                rect.h = @max(0, rect.h - small);
            }
        };
        if (!no_repo) if (s.status) |st| if (st.branch != null or st.detached != null) {
            if (try s.commitBox(f, &rect)) return .commit;
        };
        if (no_repo or s.rows().len == 0) {
            const pad = @round(12 * f.scale);
            try f.beginNode(.{ .role = .group, .label = "Source Control", .bounds = rect });
            defer f.endNode();
            if (rect.w > 2 * pad) try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = rect.w - 2 * pad, .h = zui.widgets.controlHeight(f) }, if (no_repo) "No Git repository" else if (s.status == null) "Reading the repository…" else "No changes", .{ .color = c.text_muted });
            return null;
        }
        const shown = try s.shownRows(f.arena);
        if (s.selected >= shown.len) s.selected = shown.len -| 1;
        var asked: ?Outcome = null;
        var l = try zui.widgets.beginList(f, @src(), rect, shown.len, &s.selected, .{ .label = "Source Control", .tree = true });
        s.list_id = l.id;
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            const r = s.rows()[shown[row.index]];
            const node = &f.semantics.nodes.items[row.node];
            const pad = @round(4 * f.scale);
            // Clear of the list's scrollbar (zui's 10 px) while rows overflow.
            // ponytail: zui's `Row.inner` says this once swala is on a zui
            // that has it.
            const bar: f32 = if (@as(f32, @floatFromInt(shown.len)) * row.rect.h > rect.h) @round(10 * f.scale) else 0;
            const end = row.rect.x + row.rect.w - pad - bar;
            const btn = row.rect.h;
            if (r.code == 0) {
                node.label = r.text;
                const content = try row.disclosure(0, if (s.folded[@backingInt(r.group)]) .closed else .open);
                // The group's buttons, always there.
                const Btn = struct { text: []const u8, out: Outcome };
                const buttons: []const Btn = switch (r.group) {
                    .staged => &.{.{ .text = "Unstage all", .out = .unstage_all }},
                    .unstaged => &.{ .{ .text = "Roll back all", .out = .roll_back_all }, .{ .text = "Stage all", .out = .stage_all } },
                    .stashes, .worktrees, .merge => &.{},
                };
                var x = end;
                var k: usize = buttons.len;
                const small = f.theme.text_sizes.caption;
                while (k > 0) {
                    k -= 1;
                    const w = @ceil(zui.text.width(f.faces, buttons[k].text, small * f.scale)) + 4 * pad;
                    if (x - w < content.x + content.w / 3) break;
                    x -= w;
                    if (try zui.widgets.button(f, @src(), .{ .x = x, .y = row.rect.y, .w = w, .h = row.rect.h }, buttons[k].text, .{ .key = @as(u64, @backingInt(r.group)) * 4 + k, .variant = .flat })) asked = buttons[k].out;
                }
                try zui.widgets.label(f, .{ .x = content.x + pad, .y = content.y, .w = @max(0, x - content.x - 2 * pad), .h = content.h }, r.text, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
                continue;
            }
            if (r.stash) |k| {
                if (try stashRow(s, f, row, r, k, end, btn, shown[row.index])) |o| asked = o;
                continue;
            }
            if (r.worktree) |k| {
                try worktreeRow(s, f, row, r, k);
                continue;
            }
            const name = std.fs.path.basename(r.text);
            const dir = std.fs.path.dirname(r.text) orelse "";
            node.label = name;
            var desc: std.ArrayList(u8) = .empty;
            try desc.appendSlice(f.arena, codeWord(r.code));
            if (r.group == .merge) {
                try desc.print(f.arena, " ({s})", .{mergeWord(r.xy)});
                if (r.gone) try desc.appendSlice(f.arena, ", deleted") else if (r.conflicts) |n| if (n == 0) try desc.appendSlice(f.arena, ", resolved") else try desc.print(f.arena, ", {d} conflict{s} left", .{ n, if (n == 1) "" else "s" });
            }
            if (r.added) |n| if (n > 0) try desc.print(f.arena, ", {d} added", .{n});
            if (r.removed) |n| if (n > 0) try desc.print(f.arena, ", {d} removed", .{n});
            if (dir.len > 0) try desc.print(f.arena, ", in {s}", .{dir});
            node.description = desc.items;
            const content = try row.disclosure(1, .leaf);
            const size = @round(16 * f.scale);
            var x = content.x + pad;
            var right = end;
            // On the row under the pointer or the one selected: its buttons.
            const hot = if (f.pointer) |p| p.x >= row.rect.x and p.x < row.rect.x + row.rect.w and p.y >= row.rect.y and p.y < row.rect.y + row.rect.h else false;
            const n_acts: f32 = if (r.group == .unstaged) 2 else 1;
            if ((hot or row.index == s.selected) and content.w > (n_acts + 2) * btn) {
                const file: File = .{ .full = r.full, .rel = r.text, .code = r.code };
                const Act = struct { icon: zui.icons.Icon, verb: []const u8, out: Outcome };
                const acts: []const Act = switch (r.group) {
                    .staged => &.{.{ .icon = zui.icons.lucide.minus, .verb = "Unstage", .out = .{ .unstage = file } }},
                    .unstaged => &.{ .{ .icon = zui.icons.lucide.undo_2, .verb = "Roll back", .out = .{ .roll_back = file } }, .{ .icon = zui.icons.lucide.plus, .verb = "Stage", .out = .{ .stage = file } } },
                    // Once none are left (#429): git's "mark resolved".
                    .merge => if (r.conflicts == 0 or r.gone) &.{.{ .icon = zui.icons.lucide.check, .verb = "Mark resolved", .out = .{ .stage = file } }} else &.{},
                    .stashes, .worktrees => &.{},
                };
                var k: usize = acts.len;
                while (k > 0) {
                    k -= 1;
                    right -= btn;
                    const named = if (r.group == .merge) try std.fmt.allocPrint(f.arena, "Mark {s} resolved", .{name}) else try std.fmt.allocPrint(f.arena, "{s} {s}", .{ acts[k].verb, name });
                    if (try zui.widgets.iconButton(f, @src(), .{ .x = right, .y = row.rect.y, .w = btn, .h = btn }, acts[k].icon, named, .{ .key = @as(u64, shown[row.index]) * 4 + k })) asked = acts[k].out;
                }
            }
            // The letter at the end in its color, then the counts.
            const letter_w = @round(16 * f.scale);
            if (content.w > size + letter_w + 3 * pad) {
                right -= letter_w;
                try zui.widgets.label(f, .{ .x = right, .y = content.y, .w = letter_w, .h = content.h }, &.{r.code}, .{ .color = letterColor(f.theme, diff_colors, r.code), .@"align" = .center });
                try zui.widgets.icon(f, .{ .x = x, .y = content.y + @round((content.h - size) / 2), .w = size, .h = size }, icons.file(name, false, false), .{ .color = c.text_muted });
                x += size + pad;
            }
            const small = f.theme.text_sizes.caption;
            // A conflicted file's conflicts left (#429), where counts go.
            if (r.group == .merge) if (r.conflicts) |n| {
                const t = if (n == 0) "resolved" else try std.fmt.allocPrint(f.arena, "{d} left", .{n});
                const w = @ceil(zui.text.width(f.faces, t, small * f.scale));
                const name_need = @min(@ceil(zui.text.width(f.faces, name, f.theme.text_sizes.body * f.scale)), 96 * f.scale);
                if (right - w - 2 * pad >= x + name_need) {
                    right -= w + pad;
                    try zui.widgets.label(f, .{ .x = right, .y = content.y, .w = w, .h = content.h }, t, .{ .size = small, .color = if (n == 0) c.text_muted else diff_colors.removed_text });
                }
            };
            // "+12 −3", both or neither, while the name keeps its room.
            if (s.counts and r.added != null and r.removed != null) {
                const parts = [_]struct { n: u32, sign: []const u8, color: zui.Color }{
                    .{ .n = r.removed.?, .sign = "\u{2212}", .color = diff_colors.removed },
                    .{ .n = r.added.?, .sign = "+", .color = diff_colors.added },
                };
                var texts: [2][]const u8 = .{ "", "" };
                var total: f32 = 0;
                for (parts, 0..) |part, k| if (part.n > 0) {
                    texts[k] = try std.fmt.allocPrint(f.arena, "{s}{d}", .{ part.sign, part.n });
                    total += @ceil(zui.text.width(f.faces, texts[k], small * f.scale)) + pad;
                };
                const name_need = @min(@ceil(zui.text.width(f.faces, name, f.theme.text_sizes.body * f.scale)), 96 * f.scale);
                if (right - total - pad >= x + name_need) for (parts, texts) |part, t| if (t.len > 0) {
                    const w = @ceil(zui.text.width(f.faces, t, small * f.scale));
                    right -= w + pad;
                    try zui.widgets.label(f, .{ .x = right, .y = content.y, .w = w, .h = content.h }, t, .{ .size = small, .color = part.color });
                };
            }
            const room = @max(0, right - pad - x);
            const name_w = @min(room, @ceil(zui.text.width(f.faces, name, f.theme.text_sizes.body * f.scale)));
            // A deleted file's name muted and struck through.
            const gone = r.code == 'D';
            try zui.widgets.label(f, .{ .x = x, .y = content.y, .w = name_w, .h = content.h }, name, .{ .color = if (gone) c.text_muted else null });
            if (gone) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = @round(content.y + content.h / 2), .w = name_w, .h = @max(1, @round(f.scale)) }, .color = c.text_muted } });
            if (dir.len > 0 and room - name_w > 2 * pad)
                try zui.widgets.label(f, .{ .x = x + name_w + 2 * pad, .y = content.y, .w = room - name_w - 2 * pad, .h = content.h }, dir, .{ .color = c.text_muted, .size = small });
        }
        const res = try l.end();
        if (asked) |o| return o;
        // A group's arrow, Left and Right fold and unfold it.
        if (res.toggle orelse res.expand orelse res.collapse) |i| if (i < shown.len) {
            const r = s.rows()[shown[i]];
            if (r.code == 0) {
                const g = @backingInt(r.group);
                s.folded[g] = if (res.toggle != null) !s.folded[g] else res.collapse != null;
                return null;
            }
        };
        // Alt+Enter on the list (#489): zui's list leaves keys with Alt
        // held to the app.
        const alt_enter = for (f.events, 0..) |e, n| {
            if (e == .key and e.key.pressed and !e.key.repeat and e.key.sym == .enter and e.key.mods.alt and !e.key.mods.ctrl and f.targets.len == f.events.len and f.targets[n] == s.list_id) break true;
        } else false;
        const picked = res.pressed orelse res.activated orelse (if (alt_enter) s.selected else return null);
        if (picked >= shown.len) return null;
        const r = s.rows()[shown[picked]];
        // A group's header folds or unfolds it.
        if (r.code == 0) {
            s.folded[@backingInt(r.group)] = !s.folded[@backingInt(r.group)];
            return null;
        }
        // A stash chosen: its changes shown (#431).
        if (r.stash) |k| {
            const x = s.status.?.stashes[k];
            return .{ .show_stash = .{ .index = x.index, .oid = x.oid } };
        }
        // A worktree chosen: its folder opened (#444).
        if (r.worktree) |k| {
            const st = s.status.?;
            const w = st.worktrees[k];
            return .{ .open_worktree = .{ .path = try f.arena.dupe(u8, w.path), .unopenable = w.prunable or w.bare, .current = st.current_worktree == k } };
        }
        // A double click (two presses on one row within the desktop's
        // time, by the events' clock) or Alt+Enter: the text (#489).
        var text = false;
        if (res.pressed) |_| {
            var ms: u32 = 0;
            for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.button == .left) {
                ms = e.pointer_button.time;
            };
            const file = std.hash.Wyhash.hash(@backingInt(r.group), r.full);
            text = if (s.last_press) |lp| lp.file == file and ms -% lp.ms <= (f.system.double_click_ms orelse 400) else false;
            s.last_press = if (text) null else .{ .file = file, .ms = ms };
        } else if (alt_enter) text = true;
        const path = try f.arena.dupe(u8, r.full);
        return if (text) .{ .open_text = path } else .{ .open = path };
    }

    /// A stash's row (#431): its message, when it was made, and on the
    /// row hovered or selected Apply, Pop and Drop.
    /// The bar of an operation under way (#428), at the top of `rect`:
    /// what it is, the files still in conflict, and Continue (once none
    /// are), Skip (a rebase, cherry-pick, revert or `git am`) and Abort.
    fn operationBar(s: *SourceControl, f: *zui.Ui.Frame, rect: *zui.DrawList.Rect, st: Read) !?OpAction {
        const c = f.theme.colors;
        const h = zui.widgets.controlHeight(f);
        const pad = @round(8 * f.scale);
        if (rect.w < 4 * h or rect.h < 2 * h + pad) return null;
        const op = st.op.?;
        const said = if (st.conflicts > 0)
            try std.fmt.allocPrint(f.arena, "{s} \u{00b7} {d} file{s} in conflict", .{ st.operation, st.conflicts, if (st.conflicts == 1) "" else "s" })
        else
            st.operation;
        const bar: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = 2 * h + pad / 2 };
        try f.draw(.{ .rect = .{ .bounds = bar, .color = c.surface.mix(c.accent, 0.12) } });
        try f.beginNode(.{ .role = .group, .label = said, .bounds = bar });
        defer f.endNode();
        try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = rect.w - 2 * pad, .h = h }, said, .{});
        const Btn = struct { text: []const u8, act: OpAction };
        const continues = op != .bisect;
        const skips = op == .rebase or op == .cherry_pick or op == .revert or op == .am;
        var btns: [3]Btn = undefined;
        var n: usize = 0;
        if (continues) {
            btns[n] = .{ .text = "Continue", .act = .proceed };
            n += 1;
        }
        if (skips) {
            btns[n] = .{ .text = "Skip", .act = .skip };
            n += 1;
        }
        btns[n] = .{ .text = "Abort", .act = .abort };
        n += 1;
        var x = rect.x + pad;
        const y = rect.y + h;
        var asked: ?OpAction = null;
        for (btns[0..n], 0..) |b, k| {
            const w = @ceil(zui.text.width(f.faces, b.text, f.theme.text_sizes.body * f.scale)) + 3 * pad;
            if (x + w > rect.x + rect.w - pad) break;
            const blocked = b.act == .proceed and st.conflicts > 0;
            const off = s.box.op_busy or blocked;
            if (try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = w, .h = h - pad / 2 }, b.text, .{ .key = k, .kind = if (b.act == .proceed) .primary else .normal, .disabled = off, .busy = s.box.op_busy })) asked = b.act;
            try offWhy(f, if (s.box.op_busy) "git is running" else if (blocked) try std.fmt.allocPrint(f.arena, "Resolve and stage the {d} file{s} in conflict first", .{ st.conflicts, if (st.conflicts == 1) "" else "s" }) else "");
            x += w + pad;
        }
        rect.y += bar.h;
        rect.h = @max(0, rect.h - bar.h);
        return if (s.box.op_busy) null else asked;
    }

    /// The message box and the row under it (Commit, Amend), at the top
    /// of `rect`, which loses their height; true when Commit is asked
    /// for (pressed, or Ctrl+Enter in the box).
    fn commitBox(s: *SourceControl, f: *zui.Ui.Frame, rect: *zui.DrawList.Rect) !bool {
        const gpa = s.box.gpa orelse return false;
        const h = zui.widgets.controlHeight(f);
        const pad = @round(8 * f.scale);
        const gap = @round(4 * f.scale);
        const area_h = @round(h * 2.5);
        if (rect.w < 4 * h or rect.h < area_h + h + 3 * gap) return false;
        const x = rect.x + pad;
        const w = rect.w - 2 * pad;
        var y = rect.y + gap;
        if (s.box.history == null) s.box.history = .init(gpa);
        const area = try zui.widgets.textArea(f, @src(), .{ .x = x, .y = y, .w = w, .h = area_h }, gpa, &s.box.message, .{
            .label = "Commit message",
            .placeholder = "Message (Ctrl+Enter to commit)",
            .max_len = @import("git/commit.zig").max_message,
            .history = &s.box.history.?,
        });
        if (s.box.focus) {
            f.focus(area.id);
            s.box.focus = false;
        }
        y += area_h + gap;
        const empty = std.mem.trim(u8, s.box.message.items, " \t\r\n").len == 0;
        const off = s.box.busy or (empty and !s.box.amend);
        const label = if (s.box.amend) "Amend" else "Commit";
        const cw = @min(w / 2, @max(@ceil(zui.text.width(f.faces, "Commit", f.theme.text_sizes.body * f.scale)) + 4 * pad, 96 * f.scale));
        const pressed = try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = cw, .h = h }, label, .{ .kind = .primary, .disabled = off, .busy = s.box.busy });
        try offWhy(f, if (s.box.busy) "A commit's hook is running" else if (off) "Type a message first" else "");
        try zui.widgets.tooltip(f, @src(), .{ .x = x, .y = y, .w = cw, .h = h }, if (s.box.amend) "Amend the last commit (Ctrl+Enter)" else "Commit what's staged (Ctrl+Enter)", .{});
        if (w - cw - pad > 3 * h) _ = try zui.widgets.checkbox(f, @src(), .{ .x = x + cw + pad, .y = y, .w = w - cw - pad, .h = h }, "Amend", &s.box.amend, .{});
        y += h + gap;
        rect.h = @max(0, rect.h - (y - rect.y));
        rect.y = y;
        return (pressed or area.submitted) and !s.box.busy;
    }

    fn stashRow(s: *SourceControl, f: *zui.Ui.Frame, row: anytype, r: Row, k: u32, end: f32, btn: f32, key: u32) !?Outcome {
        const c = f.theme.colors;
        const x = s.status.?.stashes[k];
        const node = &f.semantics.nodes.items[row.node];
        var ab: [32]u8 = undefined;
        const when = @import("view/fetching.zig").ago(&ab, since(s.now_s, x.time));
        node.label = try std.fmt.allocPrint(f.arena, "stash@{{{d}}}: {s}", .{ x.index, r.text });
        node.description = try std.fmt.allocPrint(f.arena, "Stash, made {s}", .{when});
        const content = try row.disclosure(1, .leaf);
        const pad = @round(4 * f.scale);
        var right = end;
        var asked: ?Outcome = null;
        const hot = if (f.pointer) |p| p.x >= row.rect.x and p.x < row.rect.x + row.rect.w and p.y >= row.rect.y and p.y < row.rect.y + row.rect.h else false;
        if ((hot or row.index == s.selected) and content.w > 5 * btn) {
            const pick: StashPick = .{ .index = x.index, .oid = x.oid };
            const Act = struct { icon: zui.icons.Icon, verb: []const u8, out: Outcome };
            const acts = [_]Act{
                .{ .icon = zui.icons.lucide.archive_restore, .verb = "Apply", .out = .{ .stash_apply = pick } },
                .{ .icon = zui.icons.lucide.arrow_up_from_line, .verb = "Pop", .out = .{ .stash_pop = pick } },
                .{ .icon = zui.icons.lucide.trash_2, .verb = "Drop", .out = .{ .stash_drop = pick } },
            };
            var n: usize = acts.len;
            while (n > 0) {
                n -= 1;
                right -= btn;
                const named = try std.fmt.allocPrint(f.arena, "{s} stash@{{{d}}}", .{ acts[n].verb, x.index });
                const b: zui.DrawList.Rect = .{ .x = right, .y = row.rect.y, .w = btn, .h = btn };
                if (try zui.widgets.iconButton(f, @src(), b, acts[n].icon, named, .{ .key = @as(u64, key) * 4 + n })) asked = acts[n].out;
                try zui.widgets.tooltip(f, @src(), b, named, .{ .key = @as(u64, key) * 4 + n });
            }
        }
        const small = f.theme.text_sizes.caption;
        const ww = @ceil(zui.text.width(f.faces, when, small * f.scale));
        if (right - ww - 2 * pad > content.x + 48 * f.scale) {
            right -= ww + pad;
            try zui.widgets.label(f, .{ .x = right, .y = content.y, .w = ww, .h = content.h }, when, .{ .color = c.text_muted, .size = small });
        }
        try zui.widgets.icon(f, .{ .x = content.x + pad, .y = content.y + @round((content.h - 16 * f.scale) / 2), .w = @round(16 * f.scale), .h = @round(16 * f.scale) }, zui.icons.lucide.archive, .{ .color = c.text_muted });
        const x0 = content.x + 2 * pad + @round(16 * f.scale);
        try zui.widgets.label(f, .{ .x = x0, .y = content.y, .w = @max(0, right - pad - x0), .h = content.h }, r.text, .{});
        return asked;
    }
};

/// A worktree's row (#444): its folder's name, its branch, the current
/// one marked with a check.
fn worktreeRow(s: *SourceControl, f: *zui.Ui.Frame, row: anytype, r: SourceControl.Row, k: u32) !void {
    const c = f.theme.colors;
    const st = s.status.?;
    const w = st.worktrees[k];
    const current = st.current_worktree == k;
    const node = &f.semantics.nodes.items[row.node];
    node.label = r.text;
    node.description = try @import("view/worktrees.zig").describe(f.arena, w, current);
    const content = try row.disclosure(1, .leaf);
    const pad = @round(4 * f.scale);
    const size = @round(16 * f.scale);
    try zui.widgets.icon(f, .{ .x = content.x + pad, .y = content.y + @round((content.h - size) / 2), .w = size, .h = size }, if (current) zui.icons.lucide.check else zui.icons.lucide.folder_git, .{ .color = if (current) c.accent else c.text_muted });
    const x0 = content.x + 2 * pad + size;
    const head = if (w.bare) "bare" else if (w.branch) |b| b else if (w.oid) |o| try f.arena.dupe(u8, @import("git/object.zig").hex(o)[0..7]) else "";
    const small = f.theme.text_sizes.caption;
    const hw = @ceil(zui.text.width(f.faces, head, small * f.scale));
    var right = content.x + content.w - pad;
    if (right - hw - pad > x0 + 48 * f.scale) {
        right -= hw;
        try zui.widgets.label(f, .{ .x = right, .y = content.y, .w = hw, .h = content.h }, head, .{ .color = c.text_muted, .size = small });
        right -= pad;
    }
    try zui.widgets.label(f, .{ .x = x0, .y = content.y, .w = @max(0, right - x0), .h = content.h }, r.text, .{ .color = if (w.prunable) c.text_muted else c.text });
}

/// The branch, and its distance from its upstream ("main ↑2 ↓1"), as a
/// flat button after a branch icon; the rect to open the picker under
/// when pressed.
fn branchButton(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, st: SourceControl.Read) !?zui.DrawList.Rect {
    const c = f.theme.colors;
    const pad = @round(8 * f.scale);
    const size = @round(16 * f.scale);
    const name = st.branch orelse st.detached.?;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(f.arena, name);
    var desc: std.ArrayList(u8) = .empty;
    if (st.branch == null) try desc.appendSlice(f.arena, "Detached at this commit");
    if (st.apart) |ap| {
        if (ap.ahead > 0) try text.print(f.arena, " \u{2191}{d}", .{ap.ahead});
        if (ap.behind > 0) try text.print(f.arena, " \u{2193}{d}", .{ap.behind});
        const up = st.upstream.?;
        if (ap.ahead > 0 and ap.behind > 0) {
            try desc.print(f.arena, "{d} ahead of and {d} behind {s}", .{ ap.ahead, ap.behind, up });
        } else if (ap.ahead > 0) {
            try desc.print(f.arena, "{d} ahead of {s}", .{ ap.ahead, up });
        } else if (ap.behind > 0) {
            try desc.print(f.arena, "{d} behind {s}", .{ ap.behind, up });
        } else try desc.print(f.arena, "Up to date with {s}", .{up});
    }
    if (rect.w < size + 3 * pad) return null;
    try zui.widgets.icon(f, .{ .x = rect.x + pad, .y = rect.y + @round((rect.h - size) / 2), .w = size, .h = size }, zui.icons.lucide.git_branch, .{ .color = c.text_muted });
    const x = rect.x + 2 * pad + size;
    const w = @min(rect.w - (x - rect.x) - pad, @ceil(zui.text.width(f.faces, text.items, f.theme.text_sizes.body * f.scale)) + 2 * pad);
    const b: zui.DrawList.Rect = .{ .x = x - pad, .y = rect.y, .w = w, .h = rect.h };
    const pressed = try zui.widgets.button(f, @src(), b, text.items, .{ .variant = .flat });
    // Named for screen readers in words, not arrows.
    const nodes = f.semantics.nodes.items;
    if (nodes.len > 0 and nodes[nodes.len - 1].role == .button) {
        nodes[nodes.len - 1].label = try std.fmt.allocPrint(f.arena, "Branch {s}", .{name});
        nodes[nodes.len - 1].description = desc.items;
    }
    return if (pressed) b else null;
}

/// A ref's short name: "origin/main" for refs/remotes/origin/main.
pub fn shortRef(name: []const u8) []const u8 {
    for ([_][]const u8{ "refs/heads/", "refs/remotes/" }) |p| if (std.mem.startsWith(u8, name, p)) return name[p.len..];
    return name;
}

fn object_hex(o: @import("git/object.zig").Oid) [40]u8 {
    return @import("git/object.zig").hex(o);
}

test "the status's marks (#519): each changed file's letter by its path from the folder open; its folders the strongest of theirs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the fixture's links
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try git_status.writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    const opts: walk.Options = .{ .hidden = true, .git = true, .global = .{} };
    var r = try SourceControl.read(std.testing.allocator, io, root, opts);
    defer r.arena.deinit();
    const want = [_]struct { []const u8, ?u8 }{
        .{ "modified.txt", 'M' },  .{ "both.txt", 'M' }, .{ "added.txt", 'A' },         .{ "deleted.txt", 'D' },
        .{ "untracked.txt", 'U' }, .{ "newdir", 'U' },   .{ "newdir/a", 'U' },          .{ "newdir/a/b.txt", 'U' },
        .{ "same.txt", null },     .{ "dir", null },     .{ "dir/sub/deep.txt", null },
    };
    for (want) |w| try std.testing.expectEqual(w[1], r.marks.get(w[0]));
    // A folder inside the repository: paths from it, nothing outside.
    var sub_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sub_buf, "{s}/newdir", .{root});
    var s = try SourceControl.read(std.testing.allocator, io, sub, opts);
    defer s.arena.deinit();
    try std.testing.expectEqual('U', s.marks.get("a/b.txt").?);
    try std.testing.expectEqual('U', s.marks.get("a").?);
    try std.testing.expectEqual(null, s.marks.get("untracked.txt"));
    try std.testing.expectEqual(null, s.marks.get("newdir"));
}

test "a folder's mark is the strongest of its files' (#519): a conflict over a change over an addition" {
    try std.testing.expectEqual('C', stronger('M', 'C'));
    try std.testing.expectEqual('M', stronger('U', 'M'));
    try std.testing.expectEqual('D', stronger('D', 'A'));
    try std.testing.expectEqual('A', stronger('A', 'U'));
}

test "a stash's age never overflows: a time ahead of now, or far from it (#431 review)" {
    var ab: [32]u8 = undefined;
    try std.testing.expectEqualStrings("just now", @import("view/fetching.zig").ago(&ab, since(100, 200)));
    _ = @import("view/fetching.zig").ago(&ab, since(std.math.maxInt(i64), std.math.minInt(i64)));
    _ = @import("view/fetching.zig").ago(&ab, since(std.math.minInt(i64), std.math.maxInt(i64)));
}

/// Seconds from `then` to `now`, saturated (untrusted times).
fn since(now: i64, then: i64) i64 {
    return now -| then;
}

/// A status letter's color (#420): modified yellow, added green, deleted
/// red, untracked the accent; raised for contrast as the diff's colors.
pub fn letterColor(t: *const zui.Theme, dc: @import("diff_colors.zig").Colors, code: u8) zui.Color {
    return switch (code) {
        'M', 'T', 'R' => @import("theme.zig").raised(dc.changed, t.colors.surface, if (t.level == .aaa) 7 else 4.5),
        'A' => dc.added_text,
        'D' => dc.removed_text,
        'U' => @import("theme.zig").raised(t.colors.accent, t.colors.surface, 4.5),
        else => t.colors.text_muted,
    };
}

/// Of two status letters, the one a folder holding both shows (#519).
fn stronger(x: u8, y: u8) u8 {
    const rank = struct {
        fn of(c: u8) u8 {
            return switch (c) {
                'C' => 3,
                'A', 'U' => 1,
                else => 2,
            };
        }
    }.of;
    return if (rank(y) > rank(x)) y else x;
}

/// A status entry's letter in the explorer (#519): a conflict, else
/// untracked, else the work tree's change, else the staged one.
fn markOf(e: git_status.Entry) u8 {
    if (e.unmerged()) return 'C';
    if (e.staged == .untracked) return 'U';
    return if (e.unstaged != .none) letter(e.unstaged) else letter(e.staged);
}

/// `Read.marks` from the entries (paths from the work tree `tree`), for
/// the folder `abs`: its files and the folders holding them.
fn readMarks(a: std.mem.Allocator, marks: *std.StringHashMapUnmanaged(u8), entries: []const git_status.Entry, tree: []const u8, abs: []const u8) error{OutOfMemory}!void {
    // The folder open from the work tree's top: "" when it is the top.
    const from: []const u8 = if (std.mem.eql(u8, tree, abs))
        ""
    else if (abs.len > tree.len and std.mem.startsWith(u8, abs, tree) and abs[tree.len] == '/')
        abs[tree.len + 1 ..]
    else
        return;
    for (entries) |e| {
        var path: []const u8 = e.path;
        if (from.len > 0) {
            if (path.len <= from.len or !std.mem.startsWith(u8, path, from) or path[from.len] != '/') continue;
            path = path[from.len + 1 ..];
        }
        const own = try a.dupe(u8, path);
        const code = markOf(e);
        try marks.put(a, own, code);
        var end = own.len;
        while (std.mem.lastIndexOfScalar(u8, own[0..end], '/')) |slash| : (end = slash) {
            const got = try marks.getOrPut(a, own[0..slash]);
            got.value_ptr.* = if (got.found_existing) stronger(got.value_ptr.*, code) else code;
        }
    }
}

/// A change's letter as shown: git's, but an unmerged path is C (a
/// conflict, as VS Code shows it): U means untracked here.
fn letter(c: git_status.Code) u8 {
    return if (c == .unmerged) 'C' else @backingInt(c);
}

/// An unmerged path's two letters in words (#429), as `git status` says them.
fn mergeWord(xy: [2]u8) []const u8 {
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "DD", "both deleted" },  .{ "AU", "added by us" },   .{ "UD", "deleted by them" },
        .{ "UA", "added by them" }, .{ "DU", "deleted by us" }, .{ "AA", "both added" },
        .{ "UU", "both modified" },
    };
    for (pairs) |pr| if (std.mem.eql(u8, &xy, pr[0])) return pr[1];
    return "unmerged";
}

/// A status letter in words, for screen readers.
pub fn codeWord(code: u8) []const u8 {
    return switch (code) {
        'M' => "Modified",
        'A' => "Added",
        'D' => "Deleted",
        'T' => "Type changed",
        'R' => "Renamed",
        'U' => "Untracked",
        'C' => "Conflict",
        else => "Changed",
    };
}
