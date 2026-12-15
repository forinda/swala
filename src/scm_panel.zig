// SPDX-License-Identifier: MIT

//! The Source Control view (#168), in the side bar in the explorer's
//! place, as VS Code's Source Control, Zed's Git panel and JetBrains'
//! Commit window: what changed in the project's repository, from swala's
//! own reader (`git/status.zig`), under "Staged Changes" and "Changes",
//! each file with its status letter and folder. A file chosen (click,
//! Enter) opens. A tree for screen readers: the two groups, their files.
//!
//! Read again when the view opens, after a save, and when the window
//! gets the focus back (`stale`), on a thread of its own (`poll`): a
//! frame never waits for it.
// ponytail: no staging or committing yet (#202); diffs are the diff view
// and Review Changes (#24, #156). A read asked for while one runs waits for it to end, not
// cancelled.

const std = @import("std");
const zui = @import("zui");
const Repo = @import("git/Repo.zig");
const git_status = @import("git/status.zig");
const walk = @import("project/walk.zig");
const icons = @import("icons.zig");

const log = std.log.scoped(.swala);

pub const SourceControl = struct {
    /// In the side bar (the explorer hidden meanwhile).
    shown: bool = false,
    /// To be read again: `poll` starts a read.
    stale: bool = true,
    /// The last status read; null before the first.
    status: ?Read = null,
    /// The read under way, on a thread of its own.
    job: ?*Job = null,
    selected: usize = 0,
    list_id: zui.Id = .none,
    /// How untracked files are found (tests leave the user's global
    /// ignore file out).
    walk_options: walk.Options = .{ .hidden = true, .git = true },

    pub const Row = struct {
        /// A group's title ("Staged Changes (2)") or a file's path from
        /// the work tree.
        text: []const u8,
        /// A file's absolute path; empty for a group.
        full: []const u8 = "",
        /// The status letter (M, A, D, T, C, U); 0 for a group.
        code: u8 = 0,
    };

    /// A status, made into rows.
    pub const Read = struct {
        arena: std.heap.ArenaAllocator,
        rows: []Row = &.{},
        /// How many files changed: the activity bar's badge.
        changed: usize = 0,
        /// The project isn't in a repository (or it can't be read).
        no_repo: bool = false,
    };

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
        s.* = undefined;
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
            if (j.finish()) |r| {
                if (s.status) |*old| old.arena.deinit();
                s.status = r;
                if (s.selected >= r.rows.len) s.selected = 0;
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
        for (st.entries) |e| {
            if (e.staged != .none and e.staged != .untracked) staged += 1;
            if (e.unstaged != .none or e.staged == .untracked) rest += 1;
        }
        out.changed = st.entries.len;
        // Staged first, then the rest: changes not staged and files git
        // doesn't track (VS Code's "U").
        if (staged > 0) {
            try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Staged Changes ({d})", .{staged}) });
            for (st.entries) |e| if (e.staged != .none and e.staged != .untracked) {
                try list.append(a, try fileRow(a, tree, e.path, letter(e.staged)));
            };
        }
        if (rest > 0) {
            try list.append(a, .{ .text = try std.fmt.allocPrint(a, "Changes ({d})", .{rest}) });
            for (st.entries) |e| if (e.unstaged != .none or e.staged == .untracked) {
                const code: u8 = if (e.staged == .untracked) 'U' else letter(e.unstaged);
                try list.append(a, try fileRow(a, tree, e.path, code));
            };
        }
        out.rows = list.items;
        return out;
    }

    fn fileRow(a: std.mem.Allocator, tree: []const u8, path: []const u8, code: u8) !Row {
        return .{ .text = try a.dupe(u8, path), .full = try std.fs.path.join(a, &.{ tree, path }), .code = code };
    }

    /// The view in `rect`; the path of a file chosen (absolute), if any,
    /// in `f.arena`.
    pub fn build(s: *SourceControl, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !?[]const u8 {
        const c = f.theme.colors;
        try f.add(.{ .rect = .{ .rect = rect, .color = c.surface } });
        const no_repo = if (s.status) |r| r.no_repo else false;
        if (no_repo or s.rows().len == 0) {
            const pad = @round(12 * f.scale);
            try f.beginNode(.{ .role = .group, .label = "Source Control", .bounds = rect });
            defer f.endNode();
            if (rect.w > 2 * pad) try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = rect.w - 2 * pad, .h = zui.widgets.controlHeight(f) }, if (no_repo) "No Git repository" else if (s.status == null) "Reading the repository…" else "No changes", .{ .color = c.text_muted });
            return null;
        }
        var l = try zui.widgets.beginList(f, @src(), rect, s.rows().len, &s.selected, .{ .label = "Source Control", .tree = true });
        s.list_id = l.id;
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            const r = s.rows()[row.index];
            const node = &f.semantics.nodes.items[row.node];
            const pad = @round(4 * f.scale);
            // Clear of the list's scrollbar (zui's 10 px) while rows overflow.
            // ponytail: zui's `Row.inner` says this once swala is on a zui
            // that has it.
            const bar: f32 = if (@as(f32, @floatFromInt(s.rows().len)) * row.rect.h > rect.h) @round(10 * f.scale) else 0;
            if (r.code == 0) {
                node.label = r.text;
                const content = try row.disclosure(0, .open);
                try zui.widgets.label(f, .{ .x = content.x + pad, .y = content.y, .w = @max(0, content.w - pad - bar), .h = content.h }, r.text, .{ .color = c.text_muted, .size = f.theme.text.small });
                continue;
            }
            const name = std.fs.path.basename(r.text);
            const dir = std.fs.path.dirname(r.text) orelse "";
            node.label = name;
            node.description = try std.fmt.allocPrint(f.arena, "{s}{s}{s}", .{ codeWord(r.code), if (dir.len > 0) ", in " else "", dir });
            const content = try row.disclosure(1, .leaf);
            const size = @round(16 * f.scale);
            var x = content.x + pad;
            // The letter at the end, then the icon, name and folder.
            const letter_w = @round(16 * f.scale);
            const end = content.x + content.w - pad - bar;
            if (content.w > size + letter_w + 3 * pad) {
                try zui.widgets.label(f, .{ .x = end - letter_w, .y = content.y, .w = letter_w, .h = content.h }, &.{r.code}, .{ .color = c.text_muted, .@"align" = .center });
                try zui.widgets.icon(f, .{ .x = x, .y = content.y + @round((content.h - size) / 2), .w = size, .h = size }, icons.file(name, false, false), .{ .color = c.text_muted });
                x += size + pad;
            }
            const room = @max(0, end - letter_w - pad - x);
            const name_w = @min(room, @ceil(zui.text.width(f.faces, name, f.theme.text.body * f.scale)));
            try zui.widgets.label(f, .{ .x = x, .y = content.y, .w = name_w, .h = content.h }, name, .{});
            if (dir.len > 0 and room - name_w > 2 * pad)
                try zui.widgets.label(f, .{ .x = x + name_w + 2 * pad, .y = content.y, .w = room - name_w - 2 * pad, .h = content.h }, dir, .{ .color = c.text_muted, .size = f.theme.text.small });
        }
        const res = try l.end();
        const picked = res.pressed orelse res.activated orelse return null;
        if (picked >= s.rows().len) return null;
        const r = s.rows()[picked];
        if (r.code == 0) return null;
        return try f.arena.dupe(u8, r.full);
    }
};

/// A change's letter as shown: git's, but an unmerged path is C (a
/// conflict, as VS Code shows it): U means untracked here.
fn letter(c: git_status.Code) u8 {
    return if (c == .unmerged) 'C' else @backingInt(c);
}

/// A status letter in words, for screen readers.
fn codeWord(code: u8) []const u8 {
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
