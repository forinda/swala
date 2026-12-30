// SPDX-License-Identifier: MIT

//! Line history (#577): `show_line_history` lists the commits that
//! changed the selected lines (`git/line_log.zig`, as `git log -L`),
//! newest first, in the palette; one chosen opens its changes (Review
//! Changes, as Open Commit). The selection's lines are taken through the
//! blame's mapping (`blaming.zig`) to HEAD's, so lines edited since are
//! left out. Read on a thread, a newer ask cancelling the older.
//!
//! ponytail: the palette, not a side bar list of its own; each entry
//! opens the whole commit's changes, not only those lines.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Rope = @import("../rope.zig").Rope;
const line_log = @import("../git/line_log.zig");
const object = @import("../git/object.zig");
const blaming = @import("blaming.zig");
const staging = @import("../staging.zig");

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    from: u32,
    to: u32,
    wake: Rope.Done,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    result: line_log.Error!?line_log.History = null,

    fn run(j: *Job) void {
        j.result = read(j);
        j.done.store(true, .release);
        j.wake.call(j.wake.ctx);
    }

    fn read(j: *Job) line_log.Error!?line_log.History {
        var ctx = (staging.Ctx.open(j.gpa, j.io, j.path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable) orelse return null;
        defer ctx.deinit();
        ctx.repo.options.max_object = blaming.max_bytes;
        return try line_log.history(j.gpa, &ctx.repo, null, ctx.rel, j.from, j.to, .{ .stop = &j.stop });
    }

    fn free(j: *Job) void {
        j.thread.join();
        if (j.result) |r| if (r) |h| {
            var x = h;
            x.deinit();
        } else {} else |_| {}
        j.gpa.free(j.path);
        j.gpa.destroy(j);
    }
};

pub const State = struct {
    job: ?*Job = null,
    got: ?line_log.History = null,
    /// What was asked: "a.zig, lines 3 to 5".
    title: [128]u8 = undefined,
    title_len: usize = 0,

    pub fn deinit(s: *State) void {
        if (s.job) |j| {
            j.stop.store(true, .release);
            j.free();
        }
        if (s.got) |*h| h.deinit();
    }
};

/// `show_line_history`: the selection's lines' history, read, then
/// listed.
pub fn show(v: *View) !void {
    if (v.files == null) return v.say(.info, "Open a file in a repository for its lines' history.", .{});
    const bg = v.project.background orelse return;
    const d = v.document orelse return;
    if (d.isUntitled()) return v.say(.info, "Save the file first: an untitled file has no history.", .{});
    const s = v.blame orelse return v.say(.info, "Reading the file's blame; ask again in a moment.", .{});
    if (s.got == null) return v.say(.info, "{s}", .{if (s.missing) "This file isn't in git yet." else "Reading the file's blame; ask again in a moment."});
    // The selection's lines, then HEAD's lines for them.
    const b = &v.editor.buffer;
    const sel = try v.editor.selectionsOf(@import("../Buffer.zig").local);
    const r_start, const r_end = sel.range(b, 0);
    const lo = b.text.lineOf(r_start) orelse 0;
    var hi = b.text.lineOf(r_end) orelse lo;
    // A selection ending at a line's start leaves that line out.
    if (hi > lo and b.text.lineStart(hi) == r_end) hi -= 1;
    var from: ?u32 = null;
    var to: u32 = 0;
    for (lo..hi + 1) |line| {
        // HEAD's line for it; none: typed since.
        const at = try blaming.headLine(v, line) orelse continue;
        if (from == null) from = at;
        to = at + 1;
    }
    const start = from orelse return v.say(.info, "These lines aren't committed yet: they have no history.", .{});
    const ls = try stateOf(v);
    if (ls.job) |j| {
        j.stop.store(true, .release);
        j.free();
        ls.job = null;
    }
    if (ls.got) |*h| h.deinit();
    ls.got = null;
    const title: []const u8 = std.fmt.bufPrint(&ls.title, "{s}, lines {d} to {d}", .{ std.fs.path.basename(d.target), start + 1, to }) catch "";
    ls.title_len = title.len;
    const gpa = v.editor.gpa;
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{ .gpa = gpa, .io = bg.io, .path = try gpa.dupe(u8, d.target), .from = start, .to = to, .wake = bg.wake };
    j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch {
        gpa.free(j.path);
        gpa.destroy(j);
        return v.say(.info, "The history couldn't be read: no thread.", .{});
    };
    ls.job = j;
    try v.openPalette(.line_history);
}

fn stateOf(v: *View) !*State {
    if (v.line_history) |s| return s;
    const s = try v.editor.gpa.create(State);
    s.* = .{};
    v.line_history = s;
    return s;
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
        s.got = r;
    } else |e| switch (e) {
        error.Cancelled => {},
        error.NotFound => v.say(.info, "This file isn't in HEAD.", .{}),
        else => v.say(.info, "The history couldn't be read ({t}).", .{e}),
    }
}

/// The palette of commits.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    const s = v.line_history orelse return;
    take(v, s);
    const entries = if (s.got) |h| h.entries else &.{};
    const busy = s.job != null;
    const items = try f.arena.alloc(zui.widgets.PaletteItem, if (busy) 1 else entries.len);
    if (busy) items[0] = .{ .label = "Reading the history…" } else for (entries, items) |e, *it| {
        const c = &e.commit;
        it.* = .{
            .label = try std.fmt.allocPrint(f.arena, "{s} {s}", .{ object.hex(c.oid)[0..7], c.summary }),
            .detail = try std.fmt.allocPrint(f.arena, "{s}, {s}", .{ c.author, if (v.blame) |bs| blaming.ago(f.arena, bs, c) else "" }),
        };
    }
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = try std.fmt.allocPrint(f.arena, "History of {s}", .{s.title[0..s.title_len]}), .placeholder = "Open a commit's changes", .return_focus = v.palette_return }) orelse return;
    if (busy) return;
    blaming.openCommit(v, entries[chosen].commit.oid);
}

/// The history read, JSON for agents: {ready, of, commits: [{commit,
/// author, time, summary, ranges: [[from, to]] (lines from 1)}]}.
pub fn json(v: *View, a: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    const s = v.line_history orelse return "{\"ready\":false}";
    take(v, s);
    const h = s.got orelse return "{\"ready\":false}";
    w.beginObject() catch return error.OutOfMemory;
    w.objectField("ready") catch return error.OutOfMemory;
    w.write(true) catch return error.OutOfMemory;
    w.objectField("of") catch return error.OutOfMemory;
    w.write(s.title[0..s.title_len]) catch return error.OutOfMemory;
    w.objectField("commits") catch return error.OutOfMemory;
    w.beginArray() catch return error.OutOfMemory;
    for (h.entries) |e| {
        w.beginObject() catch return error.OutOfMemory;
        w.objectField("commit") catch return error.OutOfMemory;
        w.write(&object.hex(e.commit.oid)) catch return error.OutOfMemory;
        w.objectField("author") catch return error.OutOfMemory;
        w.write(e.commit.author) catch return error.OutOfMemory;
        w.objectField("time") catch return error.OutOfMemory;
        w.write(e.commit.time) catch return error.OutOfMemory;
        w.objectField("summary") catch return error.OutOfMemory;
        w.write(e.commit.summary) catch return error.OutOfMemory;
        w.objectField("ranges") catch return error.OutOfMemory;
        w.beginArray() catch return error.OutOfMemory;
        for (e.ranges) |r| w.write([2]u32{ r.start + 1, r.end }) catch return error.OutOfMemory;
        w.endArray() catch return error.OutOfMemory;
        w.endObject() catch return error.OutOfMemory;
    }
    w.endArray() catch return error.OutOfMemory;
    w.endObject() catch return error.OutOfMemory;
    return out.written();
}
