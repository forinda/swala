// SPDX-License-Identifier: MIT

//! File history (#578): `show_file_history` lists the commits that
//! changed a file or folder (`git/file_log.zig`, as `git log -- <path>`),
//! newest first, in the palette. A file's commit opens as a diff of that
//! commit's change to it (the diff view's compare); a folder's opens the
//! commit's changes in Review Changes. While a revision is shown:
//! `older_revision`/`newer_revision` (Alt+PageDown, Alt+PageUp) step
//! through the list, `compare_revision_with_working` puts it beside the
//! text now, `restore_revision` puts its text in the file (asked first;
//! one undo step, not saved). Read on a thread, a newer ask cancelling
//! the older.
//!
//! ponytail: the palette, not a side bar list; a revision is read in the
//! diff view, not opened as a read-only tab of its own.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Rope = @import("../rope.zig").Rope;
const Repo = @import("../git/Repo.zig");
const file_log = @import("../git/file_log.zig");
const object = @import("../git/object.zig");
const blaming = @import("blaming.zig");

/// A revision's text past this isn't shown.
pub const max_bytes = blaming.max_bytes;

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    folder: bool,
    wake: Rope.Done,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    result: file_log.Error!?file_log.Log = null,

    fn run(j: *Job) void {
        j.result = read(j);
        j.done.store(true, .release);
        j.wake.call(j.wake.ctx);
    }

    fn read(j: *Job) file_log.Error!?file_log.Log {
        var repo, const rel = (try open(j.gpa, j.io, j.path, j.folder)) orelse return null;
        defer repo.deinit();
        defer j.gpa.free(rel);
        return try file_log.log(j.gpa, &repo, null, rel, .{ .stop = &j.stop });
    }

    fn free(j: *Job) void {
        j.thread.join();
        if (j.result) |r| if (r) |l| {
            var x = l;
            x.deinit();
        } else {} else |_| {}
        j.gpa.free(j.path);
        j.gpa.destroy(j);
    }
};

/// The repository `path` is in and its path there (`/`-separated, ""
/// its top); null outside one.
fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, folder: bool) file_log.Error!?struct { Repo, []u8 } {
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buf[0 .. std.Io.Dir.cwd().realPathFile(io, path, &real_buf) catch return null];
    var repo = (Repo.discover(gpa, io, if (folder) real else std.fs.path.dirname(real) orelse real, .{}) catch return error.Unreadable) orelse return null;
    errdefer repo.deinit();
    repo.options.max_object = max_bytes;
    const tree = repo.work_tree orelse return null;
    // Both real paths: the work tree a prefix of it.
    const t = std.mem.trimEnd(u8, tree, "/\\");
    if (!std.mem.startsWith(u8, real, t) or (real.len > t.len and !std.fs.path.isSep(real[t.len]))) {
        repo.deinit();
        return null;
    }
    const rel = try gpa.dupe(u8, std.mem.trimStart(u8, real[t.len..], "/\\"));
    if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, rel, '\\', '/');
    return .{ repo, rel };
}

pub const State = struct {
    job: ?*Job = null,
    got: ?file_log.Log = null,
    /// What it's of: an absolute path, a file or a folder.
    path: std.ArrayList(u8) = .empty,
    folder: bool = false,
    /// The entry the diff view shows, while it's the compare opened for
    /// it (`compare`).
    shown: ?usize = null,
    compare: ?*const anyopaque = null,
    /// "Restore This Version?" open.
    asking: bool = false,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.job) |j| {
            j.stop.store(true, .release);
            j.free();
        }
        if (s.got) |*l| l.deinit();
        s.path.deinit(gpa);
    }
};

fn stateOf(v: *View) !*State {
    if (v.file_history) |s| return s;
    const s = try v.editor.gpa.create(State);
    s.* = .{};
    v.file_history = s;
    return s;
}

/// The file shown's absolute path; null for none or an untitled one.
fn shownPath(v: *View) ?[]const u8 {
    const d = v.document orelse return null;
    if (d.isUntitled() or v.files == null) return null;
    return d.target;
}

/// `show_file_history`: `path`'s history (else the file shown's), read,
/// then listed.
pub fn show(v: *View, path_arg: ?[]const u8) !void {
    const gpa = v.editor.gpa;
    const bg = v.project.background orelse return;
    const path = path_arg orelse shownPath(v) orelse return v.say(.info, "Open a file in a repository for its history.", .{});
    const st = std.Io.Dir.cwd().statFile(bg.io, path, .{}) catch return v.say(.info, "{s} can't be read.", .{std.fs.path.basename(path)});
    const s = try stateOf(v);
    if (s.job) |j| {
        j.stop.store(true, .release);
        j.free();
        s.job = null;
    }
    if (s.got) |*l| l.deinit();
    s.got = null;
    s.shown = null;
    s.compare = null;
    s.path.clearRetainingCapacity();
    try s.path.appendSlice(gpa, path);
    s.folder = st.kind == .directory;
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{ .gpa = gpa, .io = bg.io, .path = try gpa.dupe(u8, path), .folder = s.folder, .wake = bg.wake };
    j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch {
        gpa.free(j.path);
        gpa.destroy(j);
        return v.say(.info, "The history couldn't be read: no thread.", .{});
    };
    s.job = j;
    try v.openPalette(.file_history);
}

/// A finished read taken.
fn take(v: *View, s: *State) void {
    const j = s.job orelse return;
    if (!j.done.load(.acquire)) return;
    s.job = null;
    const res = j.result;
    j.result = null;
    j.free();
    if (res) |r| {
        if (r) |l| s.got = l else v.say(.info, "{s} isn't in a git repository.", .{std.fs.path.basename(s.path.items)});
    } else |e| switch (e) {
        error.Cancelled => {},
        error.NotFound => v.say(.info, "The repository has no commit yet.", .{}),
        else => v.say(.info, "The history couldn't be read ({t}).", .{e}),
    }
}

/// The palette of commits.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    const s = v.file_history orelse return;
    take(v, s);
    const entries = if (s.got) |l| l.entries else &.{};
    const busy = s.job != null;
    const items = try f.arena.alloc(zui.widgets.PaletteItem, if (busy) 1 else entries.len);
    if (busy) items[0] = .{ .label = "Reading the history…" } else for (entries, items) |e, *it| {
        const c = &e.commit;
        it.* = .{
            .label = try std.fmt.allocPrint(f.arena, "{s} {s}", .{ object.hex(c.oid)[0..7], c.summary }),
            .detail = try std.fmt.allocPrint(f.arena, "{s}, {s}", .{ c.author, if (v.blame) |bs| blaming.ago(f.arena, bs, c) else "" }),
        };
    }
    const name = std.fs.path.basename(s.path.items);
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = try std.fmt.allocPrint(f.arena, "History of {s}", .{name}), .placeholder = "Open a commit's change", .return_focus = v.palette_return }) orelse return;
    if (busy) return;
    try openAt(v, chosen);
}

/// Entry `i` shown: a file's change in it in the diff view, a folder's
/// commit in Review Changes.
pub fn openAt(v: *View, i: usize) !void {
    const s = v.file_history orelse return;
    const l = s.got orelse return;
    if (i >= l.entries.len) return;
    const e = &l.entries[i];
    if (s.folder) return blaming.openCommit(v, e.commit.oid);
    const gpa = v.editor.gpa;
    const before = try blobText(v, e.before) orelse return;
    defer gpa.free(before);
    const after = try blobText(v, e.after) orelse return;
    defer gpa.free(after);
    const hex = object.hex(e.commit.oid);
    var title_buf: [300]u8 = undefined;
    var cur_buf: [16]u8 = undefined;
    try v.diff_view.openCompare(gpa, before, after, .{
        .k = 0,
        .n = 1,
        .line = 0,
        .current = std.fmt.bufPrint(&cur_buf, "{s}^", .{hex[0..7]}) catch "Before",
        .incoming = hex[0..7],
        .title = std.fmt.bufPrint(&title_buf, "{s} at {s}: {s}", .{ std.fs.path.basename(s.path.items), hex[0..7], e.commit.summary }) catch null,
        .serial = v.openingSerial(),
    });
    s.shown = i;
    s.compare = v.diff_view.compare;
}

/// A blob's text, owned; "" for none; null (said) when it can't be read
/// or is binary.
fn blobText(v: *View, oid: ?object.Oid) !?[]u8 {
    const gpa = v.editor.gpa;
    const id = oid orelse return try gpa.dupe(u8, "");
    const s = v.file_history.?;
    const bg = v.project.background orelse return null;
    var repo, const rel = (open(gpa, bg.io, s.path.items, false) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) orelse {
        v.say(.info, "The repository can't be read.", .{});
        return null;
    };
    defer repo.deinit();
    gpa.free(rel);
    const o = (repo.read(gpa, id) catch null) orelse {
        v.say(.info, "That version can't be read (it may be past {d} MiB).", .{max_bytes >> 20});
        return null;
    };
    defer o.deinit(gpa);
    if (std.mem.indexOfScalar(u8, o.data[0..@min(o.data.len, 8000)], 0) != null) {
        v.say(.info, "That version is binary.", .{});
        return null;
    }
    return try gpa.dupe(u8, o.data);
}

/// The entry the diff view shows, or why none (said).
fn current(v: *View) ?usize {
    const s = v.file_history orelse return none(v);
    const i = s.shown orelse return none(v);
    const c: ?*const anyopaque = v.diff_view.compare;
    if (!v.diff_view.shown or c != s.compare) return none(v);
    return i;
}

fn none(v: *View) ?usize {
    v.say(.info, "No revision shown: Show File History first.", .{});
    return null;
}

/// `older_revision` (`by` 1) and `newer_revision` (-1).
pub fn step(v: *View, by: isize) !void {
    const i = current(v) orelse return;
    const n = v.file_history.?.got.?.entries.len;
    const to = @as(isize, @intCast(i)) + by;
    if (to < 0) return v.say(.info, "This is the newest revision.", .{});
    if (to >= n) return v.say(.info, "This is the oldest revision.", .{});
    try openAt(v, @intCast(to));
}

pub fn older(v: *View) !void {
    return step(v, 1);
}

pub fn newer(v: *View) !void {
    return step(v, -1);
}

/// The file opened; false (said) when it can't be.
fn openFile(v: *View) !bool {
    const s = v.file_history.?;
    if (try v.openFile(s.path.items)) return true;
    v.say(.info, "{s} can't be opened.", .{std.fs.path.basename(s.path.items)});
    return false;
}

/// `compare_revision_with_working`: the revision beside the text now.
pub fn compareWithWorking(v: *View) !void {
    const i = current(v) orelse return;
    const s = v.file_history.?;
    const e = &s.got.?.entries[i];
    const gpa = v.editor.gpa;
    const rev = try blobText(v, e.after) orelse return;
    defer gpa.free(rev);
    if (!try openFile(v)) return;
    const b = &v.editor.buffer;
    const now = try b.text.dupe(gpa, 0, b.len());
    defer gpa.free(now);
    const hex = object.hex(e.commit.oid);
    var title_buf: [300]u8 = undefined;
    try v.diff_view.openCompare(gpa, rev, now, .{
        .k = 0,
        .n = 1,
        .line = 0,
        .current = hex[0..7],
        .incoming = "Working file",
        .title = std.fmt.bufPrint(&title_buf, "{s}: {s} and the working file", .{ std.fs.path.basename(s.path.items), hex[0..7] }) catch null,
        .serial = v.openingSerial(),
    });
    s.shown = i;
    s.compare = v.diff_view.compare;
}

/// `restore_revision`: asked first.
pub fn askRestore(v: *View) !void {
    _ = current(v) orelse return;
    v.file_history.?.asking = true;
}

/// The revision's text put in the file: one undo step, not saved.
pub fn restore(v: *View, author: Buffer.Author) !void {
    const i = current(v) orelse return;
    const s = v.file_history.?;
    const e = &s.got.?.entries[i];
    const gpa = v.editor.gpa;
    if (e.after == null) return v.say(.info, "The file isn't in that commit: nothing to restore.", .{});
    const rev = try blobText(v, e.after) orelse return;
    defer gpa.free(rev);
    if (!try openFile(v)) return;
    const ed = v.editor;
    const old = try ed.buffer.text.dupe(gpa, 0, ed.buffer.len());
    defer gpa.free(old);
    v.diff_view.shown = false;
    const d = @import("../format.zig").smallestEdit(old, rev) orelse return v.say(.info, "The file is that version already.", .{});
    try ed.run(author, .{ .select = .{ .tail = d.from, .head = d.to } });
    try ed.run(author, .{ .insert = .{ .text = d.text } });
    try ed.run(author, .{ .select = .{ .tail = d.from, .head = d.from } });
    v.say(.info, "Restored {s} as at {s} (not saved; undo takes it back).", .{ std.fs.path.basename(s.path.items), object.hex(e.commit.oid)[0..7] });
}

/// Each frame: "Restore This Version?".
pub fn frame(v: *View, f: *zui.Ui.Frame) !void {
    const s = v.file_history orelse return;
    take(v, s);
    if (!s.asking) return;
    const i = s.shown orelse {
        s.asking = false;
        return;
    };
    const e = &s.got.?.entries[i];
    const sc = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * sc);
    const pad = @round(f.theme.spacing.lg * sc);
    const w = @min(f.width, 420 * sc);
    const text_h = 2 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const said = try std.fmt.allocPrint(f.arena, "Replace {s}'s text with its version at {s}? Undo takes it back.", .{ std.fs.path.basename(s.path.items), object.hex(e.commit.oid)[0..7] });
    const dlg = try zui.widgets.beginDialog(f, @src(), &s.asking, w, h, .{ .title = "Restore This Version?" }) orelse return;
    const r = dlg.rect;
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const bw = @min(110 * sc, @max(0, (r.w - gap) / 2));
    const y = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ctrl }, "Restore", .{ .kind = .primary });
    if (cancel or go) s.asking = false;
    try dlg.end();
    if (go) try restore(v, Buffer.local);
}

/// The history read, JSON for agents: {ready, of, folder, commits:
/// [{commit, author, time, summary, added, deleted}]}.
pub fn json(v: *View, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const s = v.file_history orelse return "{\"ready\":false}";
    take(v, s);
    const l = s.got orelse return "{\"ready\":false}";
    var out: std.Io.Writer.Allocating = .init(a);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    writeJson(&w, s, l) catch return error.OutOfMemory;
    return out.written();
}

fn writeJson(w: *std.json.Stringify, s: *const State, l: file_log.Log) !void {
    try w.beginObject();
    try w.objectField("ready");
    try w.write(true);
    try w.objectField("of");
    try w.write(s.path.items);
    try w.objectField("folder");
    try w.write(s.folder);
    try w.objectField("commits");
    try w.beginArray();
    for (l.entries) |e| {
        try w.beginObject();
        try w.objectField("commit");
        try w.write(&object.hex(e.commit.oid));
        try w.objectField("author");
        try w.write(e.commit.author);
        try w.objectField("time");
        try w.write(e.commit.time);
        try w.objectField("summary");
        try w.write(e.commit.summary);
        try w.objectField("added");
        try w.write(e.before == null);
        try w.objectField("deleted");
        try w.write(e.after == null);
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
}
