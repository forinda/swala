// SPDX-License-Identifier: MIT
//! Blame in the window (#575): the shown file blamed from HEAD on a
//! thread of its own (`git/blame.zig`, cancelled when another file shows
//! or it's read again), its lines matched to the text as it is now
//! (`git/diff.zig`'s hunks of HEAD's text against the buffer's: a line
//! inside a hunk is "Not committed yet"), and shown: at the caret's
//! line's end, muted (`inline_blame`), hidden while typing; in the status
//! bar (author, when), pressed a menu of the commit (Open Commit: Review
//! Changes of it against its parent; Copy ID); `blame` JSON for agents.
//! git blame: https://git-scm.com/docs/git-blame

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const blame = @import("../git/blame.zig");
const diff = @import("../git/diff.zig");
const object = @import("../git/object.zig");
const staging = @import("../staging.zig");
const Rope = @import("../rope.zig").Rope;
const log = std.log.scoped(.blame);

/// How long after an edit the blame stays hidden: typing.
pub const typing_ms = 1200;
/// Files past this aren't blamed.
pub const max_bytes = 16 << 20;

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    serial: u64,
    wake: Rope.Done,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// Null: not in a repository.
    result: blame.Error!?blame.Blame = null,

    fn run(j: *Job) void {
        j.result = read(j);
        j.done.store(true, .release);
        j.wake.call(j.wake.ctx);
    }

    fn read(j: *Job) blame.Error!?blame.Blame {
        var ctx = (staging.Ctx.open(j.gpa, j.io, j.path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable) orelse return null;
        defer ctx.deinit();
        // No object read past the file's own cap (#575 review): an older
        // version past it is a boundary.
        ctx.repo.options.max_object = max_bytes;
        return try blame.blame(j.gpa, &ctx.repo, null, ctx.rel, .{ .stop = &j.stop });
    }

    /// Waits for it and frees it, the result's too.
    fn free(j: *Job) void {
        j.thread.join();
        if (j.result) |r| if (r) |b| {
            var x = b;
            x.deinit();
        } else {} else |_| {}
        j.gpa.free(j.path);
        j.gpa.destroy(j);
    }
};

pub const State = struct {
    job: ?*Job = null,
    /// The file blamed (`Files.Open.serial`) and what came of it.
    serial: ?u64 = null,
    got: ?blame.Blame = null,
    /// HEAD has no such file: every line not committed.
    missing: bool = false,
    /// Read again when next shown (the focus back, a commit).
    stale: bool = false,
    /// Each line of the text now: its line in `got.lines`, or null (not
    /// committed); for the buffer's ops `map_ops`.
    map: std.ArrayList(?u32) = .empty,
    map_ops: ?usize = null,
    /// The shown file (`ops_of`), its ops and when they last moved.
    ops_of: ?u64 = null,
    ops: usize = 0,
    edited_ms: ?i64 = null,
    /// The last frame's time.
    last_ms: i64 = 0,
    /// Seconds since the epoch, for "2 days ago"; set each frame (tests
    /// set it and `clock` false).
    now_s: i64 = 0,
    clock: bool = true,
    menu_open: bool = false,
    /// Moved whenever what `commitAt` answers may have (#576).
    gen: u64 = 0,
    /// Git lenses (#576): the document and ops its symbols were asked
    /// for, and what the lenses were last set from.
    lens_asked: ?[2]u64 = null,
    lens_key: [4]u64 = @splat(0),

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.job) |j| {
            j.stop.store(true, .release);
            j.free();
        }
        if (s.got) |*b| b.deinit();
        s.map.deinit(gpa);
    }

    fn drop(s: *State, gpa: std.mem.Allocator) void {
        s.gen +%= 1;
        if (s.got) |*b| b.deinit();
        s.got = null;
        s.missing = false;
        s.serial = null;
        s.map_ops = null;
        s.map.clearRetainingCapacity();
        _ = gpa;
    }
};

fn stateOf(v: *View) !*State {
    if (v.blame) |s| return s;
    const s = try v.editor.gpa.create(State);
    s.* = .{};
    v.blame = s;
    return s;
}

/// The file shown: its serial and absolute path; null for none, an
/// untitled one or a page.
fn shown(v: *View) ?struct { serial: u64, path: []const u8 } {
    const fs = v.files orelse return null;
    const d = v.document orelse return null;
    for (fs.list.items) |o| if (&o.doc == d) {
        if (o.doc.isUntitled()) return null;
        return .{ .serial = o.serial, .path = o.doc.target };
    };
    return null;
}

/// Read anew when next wanted: the repository may have moved.
pub fn stale(v: *View) void {
    if (v.blame) |s| s.stale = true;
}

/// Each frame: a finished read taken, the shown file's read started when
/// it isn't the one blamed (the older cancelled), edits timed.
pub fn frame(v: *View, f: *zui.Ui.Frame) !void {
    const gpa = v.editor.gpa;
    const want = (v.options.inline_blame or v.blame_annotations or v.blame != null or @import("git_lens.zig").wanted(v)) and v.files != null;
    if (!want) return;
    const s = try stateOf(v);
    const bg = v.project.background orelse return;
    if (s.clock) s.now_s = std.Io.Clock.real.now(bg.io).toSeconds();
    s.last_ms = f.time_ms;
    const ops = v.editor.buffer.log.items.len;
    const here_serial: ?u64 = if (shown(v)) |h| h.serial else null;
    if (here_serial != s.ops_of) {
        // Another file shown: not an edit.
        s.ops_of = here_serial;
        s.ops = ops;
        s.edited_ms = null;
    } else if (ops != s.ops) {
        s.ops = ops;
        s.edited_ms = f.time_ms;
    }
    if (s.job) |j| if (j.done.load(.acquire)) {
        s.job = null;
        const serial = j.serial;
        const res = j.result;
        j.result = null;
        j.free();
        if (res) |r| {
            s.drop(gpa);
            s.serial = serial;
            if (r) |b| s.got = b;
            s.gen +%= 1;
        } else |e| switch (e) {
            error.NotFound => {
                s.drop(gpa);
                s.serial = serial;
                s.missing = true;
            },
            error.Cancelled => {},
            else => {
                s.drop(gpa);
                s.serial = serial;
                if (e != error.Binary) log.info("blame: {t}", .{e});
            },
        }
    };
    const here = shown(v) orelse return;
    const fresh = s.serial == here.serial and !s.stale;
    if (fresh) return;
    if (s.job) |j| {
        if (j.serial == here.serial and !s.stale) return;
        j.stop.store(true, .release);
        if (!j.done.load(.acquire)) return; // let go next frame
    }
    if (v.editor.buffer.text.len() > max_bytes) {
        s.drop(gpa);
        s.serial = here.serial;
        return;
    }
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{ .gpa = gpa, .io = bg.io, .path = try gpa.dupe(u8, here.path), .serial = here.serial, .wake = bg.wake };
    j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch |e| {
        log.warn("blame: no thread: {t}", .{e});
        gpa.free(j.path);
        gpa.destroy(j);
        return;
    };
    s.job = j;
    s.stale = false;
    if (s.serial != here.serial) s.drop(gpa);
}

/// `map` made for the text as it is now.
fn remap(v: *View, s: *State) !void {
    const ops = v.editor.buffer.log.items.len;
    if (s.map_ops == ops) return;
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rope = &v.editor.buffer.text;
    var now: []const u8 = try rope.dupe(a, 0, rope.len());
    var base: []const u8 = if (s.got) |b| b.text else "";
    // Line endings aside: a work tree's CRLF over a blob's LF.
    if (std.mem.indexOfScalar(u8, now, '\r') != null or std.mem.indexOfScalar(u8, base, '\r') != null) {
        now = try std.mem.replaceOwned(u8, a, now, "\r\n", "\n");
        base = try std.mem.replaceOwned(u8, a, base, "\r\n", "\n");
    }
    const count = blame.lineCount(now);
    try s.map.resize(gpa, count);
    if (s.got == null) {
        @memset(s.map.items, null);
    } else {
        const hunks = try diff.lines(a, base, now, .{});
        var ai: u32 = 0;
        var bi: u32 = 0;
        for (hunks) |h| {
            while (bi < h.b and bi < count) : (bi += 1) {
                s.map.items[bi] = ai;
                ai += 1;
            }
            while (bi < h.b + h.b_len and bi < count) : (bi += 1) s.map.items[bi] = null;
            ai = h.a + h.a_len;
        }
        while (bi < count) : (bi += 1) {
            s.map.items[bi] = ai;
            ai += 1;
        }
    }
    s.map_ops = ops;
    s.gen +%= 1;
}

/// What a line is blamed on: a commit, or not committed yet.
pub const At = union(enum) { commit: *const blame.Commit, uncommitted };

/// What line `line` (0-based) of the shown text is blamed on now; null
/// when not known (no blame, being read, past the text).
pub fn commitAt(v: *View, line: usize) error{OutOfMemory}!?At {
    const s = v.blame orelse return null;
    return at(v, s, line);
}

/// "2 days ago" for `c`, in `a`.
pub fn ago(a: std.mem.Allocator, s: *const State, c: *const blame.Commit) []const u8 {
    return agoOf(a, s, c);
}

/// HEAD's line (0-based) for line `line` of the shown text now; null
/// when typed since, past the text, or not known (#577).
pub fn headLine(v: *View, line: usize) error{OutOfMemory}!?u32 {
    const s = v.blame orelse return null;
    const here = shown(v) orelse return null;
    if (s.serial != here.serial or s.got == null) return null;
    try remap(v, s);
    if (line >= s.map.items.len) return null;
    return s.map.items[line];
}

fn at(v: *View, s: *State, line: usize) error{OutOfMemory}!?At {
    const here = shown(v) orelse return null;
    if (s.serial != here.serial) return null;
    if (s.got == null and !s.missing) return null;
    try remap(v, s);
    if (line >= s.map.items.len) return null;
    const orig = s.map.items[line] orelse return .uncommitted;
    const b = s.got.?;
    if (orig >= b.lines.len) return .uncommitted;
    return .{ .commit = &b.commits[b.lines[orig].commit] };
}

/// "Felix, 2 days ago · subject" for the caret's line at its end; null
/// when off, typing (`typing_ms`), or not known.
pub fn inlineText(v: *View, f: *zui.Ui.Frame, caret: usize) !?[]const u8 {
    if (!v.options.inline_blame) return null;
    const s = v.blame orelse return null;
    if (typing(s, f.time_ms)) return null;
    return lineText(v, f.arena, v.editor.buffer.text.lineOf(caret) orelse return null);
}

/// An edit within `typing_ms` of `now_ms`.
pub fn typing(s: *const State, now_ms: i64) bool {
    const at_ms = s.edited_ms orelse return false;
    return now_ms - at_ms < typing_ms;
}

/// Line `line`'s (0-based) blame in words, as `inlineText` shows it.
pub fn lineText(v: *View, a: std.mem.Allocator, line: usize) !?[]const u8 {
    const s = v.blame orelse return null;
    return switch (try at(v, s, line) orelse return null) {
        .uncommitted => "You · Not committed yet",
        .commit => |c| try std.fmt.allocPrint(a, "{s}, {s} · {s}", .{ c.author, agoOf(a, s, c), c.summary }),
    };
}

fn agoOf(a: std.mem.Allocator, s: *const State, c: *const blame.Commit) []const u8 {
    const buf = a.alloc(u8, 32) catch return "";
    return @import("fetching.zig").ago(buf, s.now_s -| c.time);
}

/// The caret's line's commit for the status bar: "Felix, 2 days ago";
/// null when not known or not committed.
pub fn statusText(v: *View, f: *zui.Ui.Frame) !?[]const u8 {
    if (!v.options.inline_blame) return null;
    const s = v.blame orelse return null;
    const line = v.editor.buffer.text.lineOf(try caretOf(v)) orelse return null;
    return switch (try at(v, s, line) orelse return null) {
        .uncommitted => null,
        .commit => |c| try std.fmt.allocPrint(f.arena, "{s}, {s}", .{ c.author, agoOf(f.arena, s, c) }),
    };
}

fn caretOf(v: *View) !usize {
    const sels = try v.editor.selectionsOf(@import("../Buffer.zig").local);
    return if (sels.list.items.len > 0) sels.caret(&v.editor.buffer, 0) else 0;
}

/// The caret's line's commit, for the status bar's menu and its tooltip.
fn caretCommit(v: *View) !?*const blame.Commit {
    const s = v.blame orelse return null;
    const line = v.editor.buffer.text.lineOf(try caretOf(v)) orelse return null;
    return switch (try at(v, s, line) orelse return null) {
        .uncommitted => null,
        .commit => |c| c,
    };
}

/// The status bar's tooltip: the commit's message, author, date and id.
pub fn describe(v: *View, a: std.mem.Allocator) !?[]const u8 {
    const c = try caretCommit(v) orelse return null;
    const id = object.hex(c.oid);
    var buf: [32]u8 = undefined;
    const when = @import("fetching.zig").ago(&buf, v.blame.?.now_s -| c.time);
    return try std.fmt.allocPrint(a, "{s}\n\n{s} <{s}>, {s}\n{s}", .{ std.mem.trim(u8, c.message, "\n"), c.author, c.email, when, &id });
}

/// The status bar's menu, under `anchor`: Open Commit, Copy ID.
pub fn menu(v: *View, f: *zui.Ui.Frame, anchor: zui.DrawList.Rect) !void {
    const s = v.blame orelse return;
    if (!s.menu_open) return;
    const c = try caretCommit(v) orelse {
        s.menu_open = false;
        return;
    };
    const items = [_]zui.widgets.MenuItem{ .{ .label = "Open Commit" }, .{ .label = "Copy ID" } };
    const id = object.hex(c.oid);
    const label = try std.fmt.allocPrint(f.arena, "Commit {s}", .{id[0..7]});
    if (try zui.widgets.popupMenu(f, zui.Id.of(.none, @src(), 0), anchor, &s.menu_open, &items, .{ .label = label })) |pick| {
        s.menu_open = false;
        switch (pick.item) {
            0 => openCommit(v, c.oid),
            else => {
                switch (try f.copy(&id)) {
                    .published => v.say(.info, "Copied {s}.", .{id[0..7]}),
                    .local => v.say(.info, "Copied {s}, for swala only: the desktop's clipboard didn't take it.", .{id[0..7]}),
                    .failed => v.say(.warning, "Couldn't copy the commit's ID: there's no clipboard.", .{}),
                }
            },
        }
    }
}

/// Review Changes of `oid` against its first parent.
pub fn openCommit(v: *View, oid: object.Oid) void {
    v.review.openStash(.{ .oid = oid, .index = 0, .commit = true });
}

/// `toggle_inline_blame`.
pub fn toggle(v: *View) !void {
    v.options.inline_blame = !v.options.inline_blame;
    v.say(.info, "Inline blame {s}.", .{if (v.options.inline_blame) "on" else "off"});
}

/// `blame`: the shown file's lines as `git blame` gives them, JSON:
/// `{"file", "lines": [{"line", "commit", "author", "time", "summary"}]}`
/// (`commit` null: not committed yet); `{"ready": false}` while read.
pub fn json(v: *View, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return jsonOf(v, a) catch |e| switch (e) {
        error.WriteFailed => error.OutOfMemory,
        else => |x| x,
    };
}

fn jsonOf(v: *View, a: std.mem.Allocator) ![]const u8 {
    const here = shown(v) orelse return "{\"ready\":false,\"why\":\"No file shown.\"}";
    const s = try stateOf(v);
    if (s.serial != here.serial or (s.got == null and !s.missing)) return if (s.serial == here.serial) "{\"ready\":true,\"lines\":[]}" else "{\"ready\":false}";
    try remap(v, s);
    var out: std.Io.Writer.Allocating = .init(a);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try w.beginObject();
    try w.objectField("ready");
    try w.write(true);
    try w.objectField("file");
    try w.write(here.path);
    try w.objectField("lines");
    try w.beginArray();
    for (s.map.items, 0..) |m, i| {
        try w.beginObject();
        try w.objectField("line");
        try w.write(i + 1);
        const c: ?*const blame.Commit = if (m) |o| if (s.got) |b| (if (o < b.lines.len) &b.commits[b.lines[o].commit] else null) else null else null;
        try w.objectField("commit");
        if (c) |x| try w.write(&object.hex(x.oid)) else try w.write(null);
        if (c) |x| {
            try w.objectField("author");
            try w.write(x.author);
            try w.objectField("time");
            try w.write(x.time);
            try w.objectField("summary");
            try w.write(x.summary);
        }
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
    return out.written();
}

test "blame (#575 review): how long ago, for a commit dated at either end of time, without overflowing" {
    var s: State = .{ .now_s = std.math.maxInt(i64) };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: blame.Commit = .{ .oid = @splat(0), .time = std.math.minInt(i64) };
    try std.testing.expect(agoOf(arena.allocator(), &s, &c).len > 0);
    s.now_s = std.math.minInt(i64);
    c.time = std.math.maxInt(i64);
    try std.testing.expectEqualStrings("just now", agoOf(arena.allocator(), &s, &c));
}
