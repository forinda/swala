// SPDX-License-Identifier: MIT

//! Review Changes (#156): every changed file's changes against HEAD in
//! one list, in the text's place, as Zed's project diff and VS Code's
//! multi-file diff editor: a header per file ("src/a.zig: 3 added, 1
//! removed"), then its lines inline (old over new, unchanged runs folded
//! past the context), as the diff view's.
//!
//! The files are Source Control's (its status read); each one's text is
//! the open document's when it is open (unsaved changes count), else the
//! file on disk, against HEAD's (`git_marks.readBase`), read and diffed on
//! a thread of its own: a frame never waits for it. Added and untracked
//! files are all added lines, deleted ones all removed; a change of mode
//! alone, a symbolic link, a binary file or one past `max_bytes` shows
//! nothing.
//!
//! Enter on a row opens its file there (a header: at its first change).
//! `revert_change` on a change's row puts it back to HEAD's lines in its
//! file, opened, unsaved: undo brings it back. Escape closes the view.
// ponytail: against HEAD, as the diff view, with each change marked
// staged when the index holds it whole (#202: `stage_change` and the
// rest, `stage.zig`); not split into staged and unstaged lists. No syntax colors or
// changed-word marks here (the diff view of one file has them); folds
// aren't opened in place (Enter goes to the file).

const std = @import("std");
const zui = @import("zui");
const diff = @import("../git/diff.zig");
const git_marks = @import("../git_marks.zig");
const staging = @import("../staging.zig");
const diff_view = @import("diff_view.zig");
const Rope = @import("../rope.zig").Rope;
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Rect = zui.DrawList.Rect;

const log = std.log.scoped(.swala);

/// Files larger than this aren't compared.
pub const max_bytes = 1 << 20;

pub const File = struct {
    /// Absolute.
    path: []const u8,
    /// From the work tree, as Source Control shows it.
    rel: []const u8,
    base: []const u8,
    now: []const u8,
    /// Where each line starts in `base`, `now`, and their ends.
    a_starts: []const u32,
    b_starts: []const u32,
    hunks: []const diff.Hunk,
    /// Per hunk: whole in the index already (#202).
    staged: []const bool = &.{},

    /// Lines as the diff counts them: none after a last newline.
    fn lineCount(line_starts: []const u32) u32 {
        return @intCast(line_starts.len - 1);
    }
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    files: []File = &.{},
};

const Input = struct {
    path: []const u8,
    rel: []const u8,
    /// The open document's text, if the file is open.
    text: ?Rope,
    crlf: bool,
};

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    inputs: []Input,
    wake: Rope.Done,
    /// A stash's changes instead (#431), in the repository `root` is in.
    stash: ?@import("../git/object.zig").Oid = null,
    /// `stash` is a commit (#575).
    commit: bool = false,
    root: []u8 = &.{},
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: error{OutOfMemory}!Result = error.OutOfMemory,

    fn run(j: *Job) void {
        j.result = if (j.stash) |oid| compareStash(j.gpa, j.io, j.root, oid, j.commit) else compare(j.gpa, j.io, j.inputs);
        j.done.store(true, .release);
        j.wake.call(j.wake.ctx);
    }

    fn finish(j: *Job) error{OutOfMemory}!Result {
        j.thread.join();
        for (j.inputs) |*in| if (in.text) |*t| t.deinit();
        for (j.inputs) |in| {
            j.gpa.free(in.path);
            j.gpa.free(in.rel);
        }
        j.gpa.free(j.inputs);
        j.gpa.free(j.root);
        const r = j.result;
        j.gpa.destroy(j);
        return r;
    }
};

/// Tests: how many times `compare` read an index.
var index_reads: usize = 0;

/// Each input against HEAD; those with no line changed left out. On a
/// thread of its own: `gpa` thread-safe.
fn compare(gpa: std.mem.Allocator, io: std.Io, inputs: []const Input) error{OutOfMemory}!Result {
    var out: Result = .{ .arena = .init(gpa) };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    var files: std.ArrayList(File) = .empty;
    var indexes: Indexes = .{};
    defer indexes.deinit(gpa);
    for (inputs) |in| {
        var crlf = in.crlf;
        const now: []const u8 = if (in.text) |t| blk: {
            if (t.len() > max_bytes) continue;
            break :blk try t.dupe(a, 0, t.len());
        } else std.Io.Dir.cwd().readFileAlloc(io, in.path, a, .limited(max_bytes + 1)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => "", // deleted
            else => continue, // too large, or not a file that can be read
        };
        if (in.text == null and std.mem.indexOf(u8, now, "\r\n") != null) crlf = true;
        const text = if (crlf and in.text == null) try lf(a, now) else now;
        const base_owned = git_marks.readBase(gpa, io, in.path, crlf).text;
        defer if (base_owned) |b| gpa.free(b);
        const base = try a.dupe(u8, base_owned orelse "");
        if (binary(base) or binary(text) or std.mem.eql(u8, base, text)) continue;
        const hunks = try diff.lines(a, base, text, .{});
        if (hunks.len == 0) continue;
        const staged = try stagedOf(gpa, io, a, &indexes, in.path, crlf, text, hunks);
        try files.append(a, .{
            .path = try a.dupe(u8, in.path),
            .rel = try a.dupe(u8, in.rel),
            .base = base,
            .now = text,
            .a_starts = try starts(a, base),
            .b_starts = try starts(a, text),
            .hunks = hunks,
            .staged = staged,
        });
    }
    out.files = files.items;
    return out;
}

/// A stash's changes (#431), each file's text before (the commit it was
/// made on) and after (the stash); its untracked files too when the
/// repository's `stash.showIncludeUntracked` says so, as `git stash
/// show`. Links, submodules, binary files and those past `max_bytes`
/// show nothing. On a thread of its own: `gpa` thread-safe.
fn compareStash(gpa: std.mem.Allocator, io: std.Io, root: []const u8, oid: @import("../git/object.zig").Oid, commit: bool) error{OutOfMemory}!Result {
    var out: Result = .{ .arena = .init(gpa) };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    var repo = (@import("../git/Repo.zig").discover(gpa, io, root, .{ .max_object = max_bytes }) catch return out) orelse return out;
    defer repo.deinit();
    const tree = repo.work_tree orelse return out;
    const untracked = @import("stashes.zig").showUntracked(gpa, &repo);
    const stash = @import("../git/stash.zig");
    const got = if (commit) stash.commitChanges(a, &repo, oid) else stash.changes(a, &repo, oid, untracked);
    const changes = got catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.info("review: the stash's changes: {t}", .{e});
            return out;
        },
    };
    var files: std.ArrayList(File) = .empty;
    for (changes) |c| {
        const base = textOf(&repo, a, c.old) catch continue;
        const now = textOf(&repo, a, c.new) catch continue;
        if (binary(base) or binary(now) or std.mem.eql(u8, base, now)) continue;
        const hunks = try diff.lines(a, base, now, .{});
        if (hunks.len == 0) continue;
        try files.append(a, .{
            .path = try std.fs.path.join(a, &.{ tree, c.path }),
            .rel = c.path,
            .base = base,
            .now = now,
            .a_starts = try starts(a, base),
            .b_starts = try starts(a, now),
            .hunks = hunks,
        });
    }
    out.files = files.items;
    return out;
}

/// A regular file's text from the repository; "" for none.
fn textOf(repo: *@import("../git/Repo.zig"), a: std.mem.Allocator, file: ?@import("../git/status.zig").TreeFile) ![]const u8 {
    const t = file orelse return "";
    if (t.mode != 0o100644 and t.mode != 0o100755) return error.NotText;
    return staging.blobIn(repo, a, t.oid);
}

/// The last repository's index, read once for all its files (they come
/// by folder, so a repository's mostly together).
const Indexes = struct {
    git_dir: ?[]u8 = null,
    index: ?staging.Index = null,
    /// Its read failed: none for this repository's files.
    failed: bool = false,

    fn of(ix: *Indexes, gpa: std.mem.Allocator, c: *staging.Ctx) error{OutOfMemory}!?*const staging.Index {
        if (ix.git_dir == null or !std.mem.eql(u8, ix.git_dir.?, c.repo.git_dir)) {
            ix.deinit(gpa);
            ix.git_dir = try gpa.dupe(u8, c.repo.git_dir);
            index_reads += 1;
            ix.index = c.repo.readIndex(gpa) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            ix.failed = ix.index == null;
        }
        if (ix.failed) return null;
        return &ix.index.?;
    }

    fn deinit(ix: *Indexes, gpa: std.mem.Allocator) void {
        if (ix.index) |*x| x.deinit();
        if (ix.git_dir) |d| gpa.free(d);
        ix.* = .{};
    }
};

/// Which of `hunks` (HEAD to `now`) the index holds whole: no change
/// from the index to `now` touches its lines (#202).
fn stagedOf(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, indexes: *Indexes, path: []const u8, crlf: bool, now: []const u8, hunks: []const diff.Hunk) error{OutOfMemory}![]const bool {
    const out = try a.alloc(bool, hunks.len);
    @memset(out, false);
    var c = (staging.Ctx.open(gpa, io, path) catch return out) orelse return out;
    defer c.deinit();
    const x = (try indexes.of(gpa, &c)) orelse return out;
    const raw = c.indexTextIn(x) catch return out;
    const index_text = if (crlf) try lf(a, raw) else raw;
    marks(hunks, try diff.lines(a, index_text, now, .{}), out);
    return out;
}

/// Each HEAD→now hunk staged when no index→now hunk (`unstaged`) touches
/// its lines of now (a deletion: the line it sits before). A line the
/// index has and now hasn't, at either edge of the hunk, touches it too:
/// that line is the hunk's taking out, not staged.
fn marks(hunks: []const diff.Hunk, unstaged: []const diff.Hunk, out: []bool) void {
    for (hunks, out) |h, *s| {
        s.* = for (unstaged) |u| {
            const touches = if (u.b_len == 0)
                h.b <= u.b and u.b <= h.b + h.b_len
            else
                u.b < h.b + @max(h.b_len, 1) and h.b < u.b + u.b_len;
            if (touches) break false;
        } else true;
    }
}

test "review (#202): a change is staged when nothing between the index and the text touches its lines" {
    const head_now = [_]diff.Hunk{ .{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }, .{ .a = 6, .a_len = 1, .b = 6, .b_len = 1 }, .{ .a = 9, .a_len = 1, .b = 9, .b_len = 0 } };
    // The index has the second change and the deletion; the first not.
    const index_now = [_]diff.Hunk{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }};
    var out: [3]bool = undefined;
    marks(&head_now, &index_now, &out);
    try std.testing.expectEqualSlices(bool, &.{ false, true, true }, &out);
    // The deletion not staged: the index still has the line there.
    marks(&head_now, &.{.{ .a = 9, .a_len = 1, .b = 9, .b_len = 0 }}, &out);
    try std.testing.expectEqualSlices(bool, &.{ true, true, false }, &out);
}

fn lf(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, text, "\r\n", "\n");
}

/// As git guesses: a NUL in the first 8000 bytes.
fn binary(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text[0..@min(text.len, 8000)], 0) != null;
}

/// Where each line of `text` starts, and its end.
fn starts(a: std.mem.Allocator, text: []const u8) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    try out.append(a, 0);
    for (text, 0..) |c, i| if (c == '\n') try out.append(a, @intCast(i + 1));
    if (out.items[out.items.len - 1] != text.len) try out.append(a, @intCast(text.len));
    return out.items;
}

/// Line `i` of `text` (by `s`, its starts), newline and all; empty past
/// its end.
fn lineAt(text: []const u8, s: []const u32, i: u32) []const u8 {
    if (i + 1 >= s.len) return "";
    return text[s[i]..s[i + 1]];
}

/// Lines `from .. from + n` of `text`.
fn linesAt(text: []const u8, s: []const u32, from: u32, n: u32) []const u8 {
    const last: u32 = @intCast(s.len - 1);
    return text[s[@min(from, last)]..s[@min(from + n, last)]];
}

/// A row: a file's header, or one of its lines (a fold too).
const Row = struct {
    file: u32,
    line: ?diff_view.Line = null,
};

pub const Review = struct {
    shown: bool = false,
    /// To be read again: the next frame starts a read once Source
    /// Control's status is in.
    stale: bool = true,
    result: ?Result = null,
    job: ?*Job = null,
    selected: usize = 0,
    focus_list: bool = false,
    list_id: zui.Id = .none,
    /// Whether the list held the keyboard focus the last frame it was
    /// drawn (#478 review): an `open` from outside hands it to the text
    /// only then.
    held_focus: bool = false,
    /// The change the selected row is in: file and hunk.
    selected_change: ?[2]u32 = null,
    /// The file the selected row is in (#202: `stage_file`).
    selected_file: ?u32 = null,
    /// A stash's changes shown, read-only (#431), in place of HEAD's.
    stash: ?Stashed = null,

    /// A stash, or (`commit`, #575) a commit against its first parent.
    pub const Stashed = struct { oid: @import("../git/object.zig").Oid, index: u32, commit: bool = false };

    pub fn deinit(r: *Review) void {
        if (r.job) |j| if (j.finish()) |res| {
            var arena = res.arena;
            arena.deinit();
        } else |_| {};
        if (r.result) |*res| res.arena.deinit();
        r.* = undefined;
    }

    /// Shows it, read anew, the keys on its rows.
    pub fn open(r: *Review) void {
        r.shown = true;
        r.stale = true;
        r.focus_list = true;
        if (r.stash != null) r.forget();
    }

    /// A stash's changes shown (#431), read-only.
    pub fn openStash(r: *Review, s: Stashed) void {
        r.forget();
        r.open();
        r.stash = s;
    }

    /// What was read dropped (the other kind's rows aren't these; or
    /// another folder's). A read under way is dropped when it ends.
    pub fn forget(r: *Review) void {
        r.stash = null;
        if (r.result) |*res| res.arena.deinit();
        r.result = null;
        r.selected = 0;
    }

    /// A read under way.
    pub fn busy(r: *const Review) bool {
        return r.job != null;
    }

    /// Takes a finished read; starts one when stale and Source Control's
    /// status is in.
    fn poll(r: *Review, v: *View) void {
        const gpa = v.editor.gpa;
        const bg = v.project.background orelse return;
        if (r.job) |j| {
            if (!j.done.load(.acquire)) return;
            r.job = null;
            const was_stash = j.stash;
            if (j.finish()) |res| {
                // Read for the other kind (a stash, HEAD's): dropped.
                const same = if (was_stash) |o| if (r.stash) |s| std.mem.eql(u8, &o, &s.oid) else false else r.stash == null;
                if (same) {
                    if (r.result) |*old| old.arena.deinit();
                    r.result = res;
                } else {
                    var arena = res.arena;
                    arena.deinit();
                    r.stale = true;
                }
            } else |_| log.warn("review: out of memory comparing the files", .{});
        }
        if (!r.stale) return;
        if (r.stash) |st| {
            const root = gpa.dupe(u8, v.project.root) catch return;
            const j = gpa.create(Job) catch {
                gpa.free(root);
                return;
            };
            j.* = .{ .gpa = gpa, .io = bg.io, .inputs = &.{}, .wake = bg.wake, .stash = st.oid, .commit = st.commit, .root = root };
            j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch |e| {
                log.warn("review: no thread: {t}", .{e});
                gpa.free(root);
                gpa.destroy(j);
                return;
            };
            r.job = j;
            r.stale = false;
            return;
        }
        // A fresh status first.
        v.scm.poll(gpa, bg.io, v.project.root, bg.wake);
        if (v.scm.busy() or v.scm.stale or v.scm.status == null) return;
        const inputs = inputsOf(v) catch return;
        const j = gpa.create(Job) catch {
            freeInputs(gpa, inputs);
            return;
        };
        j.* = .{ .gpa = gpa, .io = bg.io, .inputs = inputs, .wake = bg.wake };
        j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch |e| {
            log.warn("review: no thread: {t}", .{e});
            freeInputs(gpa, inputs);
            gpa.destroy(j);
            return;
        };
        r.job = j;
        r.stale = false;
    }
};

fn freeInputs(gpa: std.mem.Allocator, inputs: []Input) void {
    for (inputs) |*in| {
        if (in.text) |*t| t.deinit();
        gpa.free(in.path);
        gpa.free(in.rel);
    }
    gpa.free(inputs);
}

/// Source Control's files, each once, with the open documents' texts.
fn inputsOf(v: *View) error{OutOfMemory}![]Input {
    const gpa = v.editor.gpa;
    var out: std.ArrayList(Input) = .empty;
    errdefer freeInputs(gpa, out.items);
    rows: for (v.scm.rows()) |row| {
        // Groups; a symbolic link turned into a file or back.
        if (row.full.len == 0 or row.code == 'T') continue;
        for (out.items) |in| if (std.mem.eql(u8, in.path, row.full)) continue :rows;
        try out.ensureUnusedCapacity(gpa, 1);
        const path = try gpa.dupe(u8, row.full);
        errdefer gpa.free(path);
        const rel = try gpa.dupe(u8, row.text);
        var in: Input = .{ .path = path, .rel = rel, .text = null, .crlf = false };
        if (v.files) |fs| for (fs.list.items) |o| if (std.mem.eql(u8, o.doc.path, row.full)) {
            in.text = o.doc.editor.buffer.text.clone();
            in.crlf = o.doc.eol == .crlf;
        };
        out.appendAssumeCapacity(in);
    }
    return try out.toOwnedSlice(gpa);
}

/// Where Enter on a row goes.
pub const Go = struct { path: []const u8, line: u32 };

/// The review in `rect`; where to go once Enter left it.
pub fn build(v: *View, f: *zui.Ui.Frame, metrics: view_mod.Metrics, rect: Rect) !?Go {
    const r = &v.review;
    r.selected_change = null;
    r.selected_file = null;
    r.poll(v);
    const c = f.theme.colors;
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(8 * f.scale);
    try f.beginNode(.{ .role = .group, .label = "Review Changes", .bounds = rect });
    defer f.endNode();
    const close_w = ch;
    // A stash's (#431), read-only.
    const title = if (r.stash) |st| (if (st.commit) try std.fmt.allocPrint(f.arena, "Changes in commit {s}", .{(&@import("../git/object.zig").hex(st.oid))[0..7]}) else try std.fmt.allocPrint(f.arena, "Changes in stash@{{{d}}}", .{st.index})) else "Changes since HEAD";
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - close_w - 2 * pad), .h = ch }, title, .{});
    if (try zui.widgets.iconButton(f, @src(), .{ .x = rect.x + rect.w - close_w, .y = rect.y, .w = close_w, .h = ch }, zui.icons.lucide.x, "Close Review", .{})) {
        r.shown = false;
        return null;
    }
    const body: Rect = .{ .x = rect.x, .y = rect.y + ch, .w = rect.w, .h = @max(0, rect.h - ch) };
    const note: Rect = .{ .x = body.x + pad, .y = body.y, .w = @max(0, body.w - 2 * pad), .h = ch };
    if (v.project.background == null) {
        try zui.widgets.label(f, note, "Open a folder to review its changes.", .{ .color = c.text_muted });
        return null;
    }
    const res = r.result orelse {
        try zui.widgets.label(f, note, "Reading the changes…", .{ .color = c.text_muted });
        return null;
    };
    if (v.scm.status) |st| if (st.no_repo) {
        try zui.widgets.label(f, note, "No Git repository.", .{ .color = c.text_muted });
        return null;
    };
    if (res.files.len == 0) {
        try zui.widgets.label(f, note, if (r.busy() or r.stale) "Reading the changes…" else if (r.stash) |st| (if (st.commit) "This commit changes no text files." else "This stash changes no text files.") else "No changes since HEAD.", .{ .color = c.text_muted });
        return null;
    }
    // The rows: a header per file, then its lines.
    var rows: std.ArrayList(Row) = .empty;
    const none: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var widest: u32 = 0;
    for (res.files, 0..) |file, fi| {
        try rows.append(f.arena, .{ .file = @intCast(fi) });
        const a_count = File.lineCount(file.a_starts);
        const b_count = File.lineCount(file.b_starts);
        widest = @max(widest, @max(a_count, b_count));
        for (try diff_view.layout(f.arena, file.hunks, a_count, b_count, .@"inline", &none, false)) |line| try rows.append(f.arena, .{ .file = @intCast(fi), .line = line });
    }
    var sel = @min(r.selected, rows.items.len - 1);
    var l = try zui.widgets.beginList(f, @src(), body, rows.items.len, &sel, .{ .label = if (r.stash != null) title else "Changes since HEAD in the repository", .row_h = metrics.line_h / f.scale });
    r.list_id = l.id;
    if (r.focus_list) {
        f.focus(l.id);
        r.focus_list = false;
    }
    const digit = metrics.digit;
    const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{widest}));
    const num_w = @round((digits + 1) * digit);
    const sign_w = @round(2 * digit);
    var keys_buf: [64]u8 = undefined;
    const revert_keys = v.keymap.shortcut(&keys_buf, "revert_change");
    while (try l.next()) |row_ref| {
        const row = rows.items[row_ref.index];
        const file = res.files[row.file];
        const node = &f.semantics.nodes.items[row_ref.node];
        const area = row_ref.inner();
        const baseline = area.y + @round((area.h - (metrics.m.ascent + metrics.m.descent)) / 2) + metrics.m.ascent;
        const line = row.line orelse {
            var added: u32 = 0;
            var removed: u32 = 0;
            for (file.hunks) |h| {
                added += h.b_len;
                removed += h.a_len;
            }
            var label: std.ArrayList(u8) = .empty;
            try label.print(f.arena, "{s}:", .{file.rel});
            if (added > 0) try label.print(f.arena, " {d} added", .{added});
            if (removed > 0) try label.print(f.arena, "{s} {d} removed", .{ if (added > 0) "," else "", removed });
            var staged: usize = 0;
            for (file.staged) |s| staged += @intFromBool(s);
            if (staged > 0) try label.print(f.arena, "; {d} of {d} staged", .{ staged, file.hunks.len });
            node.label = label.items;
            try f.draw(.{ .rect = .{ .bounds = area, .color = c.surface } });
            try zui.widgets.label(f, .{ .x = area.x + pad, .y = area.y, .w = @max(0, area.w - pad), .h = area.h }, label.items, .{});
            continue;
        };
        if (line.fold > 0) {
            node.label = try std.fmt.allocPrint(f.arena, "{d} unchanged lines, folded", .{line.fold});
            try zui.widgets.label(f, .{ .x = area.x + num_w * 2 + sign_w, .y = area.y, .w = @max(0, area.w - num_w * 2 - sign_w), .h = area.h }, try std.fmt.allocPrint(f.arena, "⋯ {d} unchanged lines", .{line.fold}), .{ .color = c.text_muted });
            continue;
        }
        const old = line.b == null;
        const n = line.b orelse line.a.?;
        const text = std.mem.trimEnd(u8, if (old) lineAt(file.base, file.a_starts, n) else lineAt(file.now, file.b_starts, n), "\r\n");
        if (line.changed) {
            const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme); // #414
            try f.draw(.{ .rect = .{ .bounds = area, .color = if (old) dc.removed_line else dc.added_line } });
        }
        // A staged change's lines: a bar at their left edge, and
        // "Staged" on its first row (below), as the description says.
        const hunk = if (line.changed) diff_view.hunkOf(file.hunks, line) else null;
        const staged_here = if (hunk) |k| k < file.staged.len and file.staged[k] else false;
        if (staged_here) try f.draw(.{ .rect = .{ .bounds = .{ .x = area.x, .y = area.y, .w = @max(1, @round(3 * f.scale)), .h = area.h }, .color = c.accent } });
        var x = area.x;
        if (line.a) |k| try number(f, metrics, x, baseline, num_w, k + 1, c.text_muted);
        x += num_w;
        if (line.b) |k| try number(f, metrics, x, baseline, num_w, k + 1, c.text_muted);
        x += num_w;
        if (line.changed) try zui.text.run.draw(&f.list, f.arena, try f.textRun(v.faces, if (old) "-" else "+", metrics.size, .ltr), x + digit / 2, baseline, c.text);
        x += sign_w;
        try f.draw(.{ .push_clip = area });
        try v.drawLine(f, text, 0, x, baseline, metrics.size, digit, x, area.x + area.w, &.{});
        try f.draw(.pop_clip);
        const what = if (!line.changed) "" else if (old) " removed" else " added";
        node.label = try std.fmt.allocPrint(f.arena, "Line {d}{s}: {s}", .{ n + 1, what, text });
        // A change's first row: which it is, and how to revert it.
        if (hunk) |k| {
            const prev = rows.items[row_ref.index - 1].line;
            const first = prev == null or !prev.?.changed or diff_view.hunkOf(file.hunks, prev.?) != k;
            const staged = staged_here;
            if (first and staged) {
                const tag = "Staged";
                const tw = @ceil(zui.text.width(f.faces, tag, metrics.size));
                try zui.widgets.label(f, .{ .x = area.x + area.w - tw - pad, .y = area.y, .w = tw + pad, .h = area.h }, tag, .{ .color = c.text_muted });
            }
            if (first) node.description = if (r.stash != null)
                try std.fmt.allocPrint(f.arena, "Change {d} of {d} in {s}", .{ k + 1, file.hunks.len, file.rel })
            else if (revert_keys) |keys|
                try std.fmt.allocPrint(f.arena, "Change {d} of {d} in {s}{s}, {s} reverts it", .{ k + 1, file.hunks.len, file.rel, if (staged) ", staged" else "", keys })
            else
                try std.fmt.allocPrint(f.arena, "Change {d} of {d} in {s}{s}", .{ k + 1, file.hunks.len, file.rel, if (staged) ", staged" else "" });
        }
    }
    const out = try l.end();
    r.selected = sel;
    if (sel < rows.items.len) r.selected_file = rows.items[sel].file;
    if (sel < rows.items.len) if (rows.items[sel].line) |line| if (line.changed) {
        const fi = rows.items[sel].file;
        if (diff_view.hunkOf(res.files[fi].hunks, line)) |k| r.selected_change = .{ fi, k };
    };
    const k = out.activated orelse return null;
    if (k >= rows.items.len) return null;
    const row = rows.items[k];
    const file = res.files[row.file];
    r.shown = false;
    const line = row.line orelse return .{ .path = file.path, .line = file.hunks[0].b };
    return .{
        .path = file.path,
        .line = line.b orelse blk: {
            // A removed line: the new line where it was.
            for (file.hunks) |h| if (line.a.? >= h.a and line.a.? < h.a + h.a_len) break :blk h.b;
            break :blk 0;
        },
    };
}

fn number(f: *zui.Ui.Frame, metrics: view_mod.Metrics, x: f32, baseline: f32, w: f32, n: u32, color: zui.Color) !void {
    const text = try std.fmt.allocPrint(f.arena, "{d}", .{n});
    const run = try f.textRun(f.faces, text, metrics.size, .ltr);
    try zui.text.run.draw(&f.list, f.arena, run, x + w - run.width - metrics.digit, baseline, color);
}

/// `revert_change` in the review: the selected row's change, in its file
/// (opened), when the file still reads as the review read it.
pub fn revertSelected(v: *View) !void {
    const r = &v.review;
    if (r.stash != null) return v.say(.info, "A stash's changes aren't reverted from here: apply or pop it.", .{});
    const sc = r.selected_change orelse {
        v.say(.info, "No change selected: choose a line of one.", .{});
        return;
    };
    const res = r.result orelse return;
    if (sc[0] >= res.files.len or sc[1] >= res.files[sc[0]].hunks.len) return;
    const file = res.files[sc[0]];
    const h = file.hunks[sc[1]];
    if (!try v.openFile(file.path)) return;
    // The lines the review read, still there?
    const was_now = linesAt(file.now, file.b_starts, h.b, h.b_len);
    const count = v.lines.count();
    const len = v.editor.buffer.len();
    const from = if (h.b < count) v.lines.start(h.b) else len;
    const to = if (h.b + h.b_len < count) v.lines.start(h.b + h.b_len) else len;
    const there = try v.editor.buffer.text.dupe(v.editor.gpa, from, to);
    defer v.editor.gpa.free(there);
    r.shown = true;
    r.focus_list = true;
    r.stale = true;
    if (!std.mem.eql(u8, there, was_now)) {
        v.say(.info, "{s} changed since the review read it; read again.", .{file.rel});
        return;
    }
    try @import("input.zig").revertHunk(v, linesAt(file.base, file.a_starts, h.a, h.a_len), h);
}

test "review (#156): lines and their starts; a binary text; CRLF made LF" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try starts(a, "a\nbc\nd");
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 5, 6 }, s);
    try std.testing.expectEqualStrings("bc\n", lineAt("a\nbc\nd", s, 1));
    try std.testing.expectEqualStrings("", lineAt("a\nbc\nd", s, 3));
    try std.testing.expectEqualStrings("bc\nd", linesAt("a\nbc\nd", s, 1, 9));
    try std.testing.expect(binary("a\x00b"));
    try std.testing.expect(!binary("ab"));
    try std.testing.expectEqualStrings("a\nb\n", try lf(a, "a\r\nb\r\n"));
}

test "review (#298 review): the index read once per repository, not once per changed file; each file's marks from it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try @import("../git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    var p1: [std.fs.max_path_bytes]u8 = undefined;
    var p2: [std.fs.max_path_bytes]u8 = undefined;
    const inputs = [_]Input{
        .{ .path = try std.fmt.bufPrint(&p1, "{s}/modified.txt", .{root}), .rel = "modified.txt", .text = null, .crlf = false },
        .{ .path = try std.fmt.bufPrint(&p2, "{s}/staged.txt", .{root}), .rel = "staged.txt", .text = null, .crlf = false },
    };
    const before = index_reads;
    var r = try compare(std.testing.allocator, std.testing.io, &inputs);
    defer r.arena.deinit();
    try std.testing.expectEqual(before + 1, index_reads);
    try std.testing.expectEqual(2, r.files.len);
    try std.testing.expectEqualSlices(bool, &.{false}, r.files[0].staged);
    try std.testing.expectEqualSlices(bool, &.{true}, r.files[1].staged);
}

test "review (#298 review): a replacement half staged (its line added, not the old one taken out) isn't staged" {
    // HEAD a b c, index a B b c, now a B c: HEAD→now replaces b with B;
    // index→now takes b out right after it.
    var out: [1]bool = undefined;
    marks(&.{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }}, &.{.{ .a = 2, .a_len = 1, .b = 2, .b_len = 0 }}, &out);
    try std.testing.expect(!out[0]);
    // Whole: the index is now.
    marks(&.{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }}, &.{}, &out);
    try std.testing.expect(out[0]);
    // A deletion two lines on is another change.
    marks(&.{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }}, &.{.{ .a = 3, .a_len = 1, .b = 3, .b_len = 0 }}, &out);
    try std.testing.expect(out[0]);
}
