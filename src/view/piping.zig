// SPDX-License-Identifier: MIT
//! Pipe selections through a command (#53), as Kakoune's `|` and Helix's
//! `pipe`: `pipe_selections {argv, filter}` runs `argv` once per
//! selection, the selection's text on its stdin, with no shell (no `$`,
//! globs or backticks). Without `filter` each selection becomes the
//! command's stdout; with it, the selections whose command exits 0 are
//! kept and the rest dropped. Off by default: config.json's `pipe`
//! (`off`, `user`, `agents`) says who may (config.zig's `Pipe`).
//!
//! Each run is a `format.Job` (its own process group, killed whole past
//! `timeout_ms`; stdin written on a thread of its own while stdout is
//! read; output at most `format.max_output`), at most `max_running` at a
//! time, off the frame. The result goes in through anchors once every
//! run is done, as one undo step: a selection whose text changed
//! meanwhile is skipped. `pipe_result` says what was replaced, kept,
//! skipped and failed.

const std = @import("std");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const format = @import("../format.zig");
const Pipe = @import("../config.zig").Pipe;

/// Selections piped at once, at most.
pub const max_selections = 256;
/// Programs running at once, at most.
pub const max_running = 8;
/// One selection's text, at most.
pub const max_input = 4 << 20;
/// A whole run, at most.
pub const timeout_ms = format.timeout_ms;
/// Arguments, at most.
pub const max_args = 64;

pub const Error = error{ OutOfMemory, NotAllowed, BadArguments, NotStarted, TooLarge, Busy };

/// What a finished run did, for `pipe_result` and the window.
pub const Result = struct {
    replaced: usize = 0,
    kept: usize = 0,
    dropped: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    /// The first failure's words (a program not found, a timeout, its
    /// stderr's first line).
    why_buf: [160]u8 = undefined,
    why_len: usize = 0,
    done: bool = false,

    pub fn why(r: *const Result) []const u8 {
        return r.why_buf[0..r.why_len];
    }
};

const Item = struct {
    from: Buffer.Anchor,
    to: Buffer.Anchor,
    input: []u8,
    job: ?*format.Job = null,
    finished: bool = false,
    /// Its stdout when it worked (owned), else null.
    out: ?[]u8 = null,
    code: ?u8 = null,
};

/// One `pipe_selections` under way.
pub const Run = struct {
    gpa: std.mem.Allocator,
    author: Buffer.Author,
    filter: bool,
    /// The document's open file (`Files.Open.serial`).
    serial: u64,
    argv: []const []const u8,
    arena: std.heap.ArenaAllocator,
    items: []Item,
    next: usize = 0,
    result: Result = .{},

    fn deinit(r: *Run, b: ?*Buffer) void {
        for (r.items) |*it| {
            if (it.job) |j| {
                j.cancel();
                j.deinit();
            }
            if (it.out) |o| r.gpa.free(o);
            if (b) |buf| {
                buf.removeAnchor(it.from);
                buf.removeAnchor(it.to);
            }
        }
        r.arena.deinit();
        r.gpa.destroy(r);
    }
};

/// Who may: `pipe` against the caller (the window's person, or an agent
/// or remote client: any other author).
pub fn allowed(p: Pipe, author: Buffer.Author) bool {
    return switch (p) {
        .off => false,
        .user => author == Buffer.local,
        .agents => true,
    };
}

/// A command line split into its words, as a shell would without
/// expanding anything: spaces between words, `'…'` taken as written,
/// `"…"` with `\"` and `\\`, a backslash outside quotes taking the next
/// byte. Null for an unclosed quote, nothing at all, or past `max_args`.
pub fn splitArgs(a: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?[]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        switch (c) {
            ' ', '\t', '\n' => if (in_word) {
                try words.append(a, try cur.toOwnedSlice(a));
                in_word = false;
            },
            '\'' => {
                in_word = true;
                const end = std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse return null;
                try cur.appendSlice(a, line[i + 1 .. end]);
                i = end;
            },
            '"' => {
                in_word = true;
                i += 1;
                while (true) : (i += 1) {
                    if (i >= line.len) return null;
                    if (line[i] == '"') break;
                    if (line[i] == '\\' and i + 1 < line.len and (line[i + 1] == '"' or line[i + 1] == '\\')) i += 1;
                    try cur.append(a, line[i]);
                }
            },
            '\\' => {
                in_word = true;
                if (i + 1 >= line.len) return null;
                i += 1;
                try cur.append(a, line[i]);
            },
            else => {
                in_word = true;
                try cur.append(a, c);
            },
        }
        if (words.items.len > max_args) return null;
    }
    if (in_word) try words.append(a, try cur.toOwnedSlice(a));
    if (words.items.len == 0 or words.items.len > max_args) return null;
    return try words.toOwnedSlice(a);
}

/// Starts piping `author`'s selections in the shown file through `argv`.
pub fn start(v: *View, author: Buffer.Author, argv: []const []const u8, filter: bool) Error!void {
    const fs = v.files orelse return error.NotAllowed;
    if (!allowed(fs.config.pipe, author)) return error.NotAllowed;
    if (argv.len == 0 or argv.len > max_args) return error.BadArguments;
    // The program named; its arguments may be empty ('').
    if (argv[0].len == 0) return error.BadArguments;
    for (argv) |x| if (std.mem.indexOfScalar(u8, x, 0) != null) return error.BadArguments;
    if (v.piping) |r| if (!r.result.done) return error.Busy;
    // A page over the text (Settings, Welcome): the person's selections
    // there aren't what they see (#484 review).
    if (author == Buffer.local and @import("input.zig").textHidden(v)) return error.NotStarted;
    const doc = v.document orelse return error.NotStarted;
    const o = fs.find(doc.target) orelse return error.NotStarted;
    const b = &v.editor.buffer;
    const s = v.editor.selectionsOf(author) catch return error.OutOfMemory;
    const n = s.list.items.len;
    if (n > max_selections) return error.TooLarge;
    for (0..n) |i| {
        const from, const to = s.range(b, i);
        if (to - from > max_input) return error.TooLarge;
    }
    // The program found as a formatter's is: PATH's absolute folders in
    // the folder's environment.
    const cwd: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const prog = format.program(&buf, v.editor.gpa, fs.io, fs.env, cwd, fs.config.env, argv[0]) orelse {
        v.say(.warning, "{s} wasn't found on PATH; nothing piped.", .{argv[0]});
        return error.BadArguments;
    };
    const gpa = v.editor.gpa;
    const r = try gpa.create(Run);
    r.* = .{ .gpa = gpa, .author = author, .filter = filter, .serial = o.serial, .argv = &.{}, .arena = .init(gpa), .items = &.{} };
    errdefer r.deinit(null);
    const a = r.arena.allocator();
    const copy = try a.alloc([]const u8, argv.len);
    for (argv, copy) |x, *y| y.* = try a.dupe(u8, x);
    copy[0] = try a.dupe(u8, prog);
    r.argv = copy;
    const items = try a.alloc(Item, n);
    // Only those made are the run's: its `deinit` reads each.
    var made: usize = 0;
    errdefer for (items[0..made]) |it| {
        b.removeAnchor(it.from);
        b.removeAnchor(it.to);
    };
    for (items, 0..) |*it, i| {
        const from, const to = s.range(b, i);
        const input = try b.text.dupe(a, from, to);
        const fa = try b.addAnchor(from, .right);
        const ta = b.addAnchor(to, .left) catch |e| {
            b.removeAnchor(fa);
            return e;
        };
        it.* = .{ .from = fa, .to = ta, .input = input };
        made += 1;
        r.items = items[0..made];
    }
    // Started before it's the view's: a failure here leaves none.
    try pump(v, r);
    if (v.piping) |old| old.deinit(&v.editor.buffer);
    v.piping = r;
}

/// Starts runs while fewer than `max_running` run.
fn pump(v: *View, r: *Run) error{OutOfMemory}!void {
    const fs = v.files orelse return;
    var running: usize = 0;
    for (r.items) |it| running += @intFromBool(it.job != null);
    const cwd: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
    var env = try format.envFor(r.gpa, fs.env, cwd, fs.config.env);
    defer if (env) |*e| e.deinit();
    while (running < max_running and r.next < r.items.len) : (r.next += 1) {
        const it = &r.items[r.next];
        it.job = format.Job.start(r.gpa, fs.io, r.argv, cwd, it.input, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, .{ .any_exit = true, .env = if (env) |*e| e else null, .timeout_ms = timeout_ms }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                it.finished = true;
                note(&r.result, "couldn't start {s}", .{std.fs.path.basename(r.argv[0])});
                continue;
            },
        };
        running += 1;
    }
}

fn note(res: *Result, comptime fmt: []const u8, args: anytype) void {
    if (res.why_len > 0) return;
    res.why_len = if (std.fmt.bufPrint(&res.why_buf, fmt, args)) |t| t.len else |_| res.why_buf.len;
}

/// Each frame: finished runs taken, more started; once all are done the
/// result goes in. The document closed meanwhile: everything stopped
/// and let go.
pub fn poll(v: *View) error{OutOfMemory}!void {
    const r = v.piping orelse return;
    if (r.result.done) return;
    const fs = v.files orelse return;
    const o = fs.bySerial(r.serial) orelse {
        r.deinit(null);
        v.piping = null;
        return;
    };
    for (r.items) |*it| if (it.job) |j| if (j.done()) {
        it.job = null;
        it.finished = true;
        defer j.deinit();
        it.code = j.code;
        switch (j.outcome) {
            .text => |t| {
                if (j.code != null and j.code.? == 0) it.out = try r.gpa.dupe(u8, t) else if (!r.filter) {
                    const line = firstLine(j.errors);
                    if (line.len > 0) note(&r.result, "{s}: {s}", .{ std.fs.path.basename(r.argv[0]), line }) else note(&r.result, "{s} failed (exit {?d})", .{ std.fs.path.basename(r.argv[0]), j.code });
                }
            },
            .failed => |why| note(&r.result, "{s}", .{why}),
        }
    };
    try pump(v, r);
    for (r.items) |it| if (!it.finished) return;
    try finish(v, r, &o.doc.editor);
}

fn firstLine(t: []const u8) []const u8 {
    const s = std.mem.trim(u8, t, " \t\r\n");
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

fn finish(v: *View, r: *Run, e: *@import("../Editor.zig")) error{OutOfMemory}!void {
    const b = &e.buffer;
    var scratch: std.heap.ArenaAllocator = .init(r.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var keep: std.ArrayList([2]usize) = .empty;
    // The ones it dropped, put back if it drops them all.
    var gone: std.ArrayList([2]usize) = .empty;
    const res = &r.result;
    for (r.items) |it| {
        const from = b.offset(it.from);
        const to = @max(from, b.offset(it.to));
        const now = try b.text.dupe(a, from, to);
        if (!std.mem.eql(u8, now, it.input)) {
            res.skipped += 1;
            if (r.filter) try keep.append(a, .{ from, to });
            continue;
        }
        if (r.filter) {
            if (it.code != null and it.code.? == 0) {
                res.kept += 1;
                try keep.append(a, .{ from, to });
            } else if (it.code == null) {
                res.failed += 1;
                try keep.append(a, .{ from, to });
            } else {
                res.dropped += 1;
                try gone.append(a, .{ from, to });
            }
            continue;
        }
        const out = it.out orelse {
            res.failed += 1;
            continue;
        };
        if (!std.unicode.utf8ValidateSlice(out)) {
            res.failed += 1;
            note(res, "{s} wrote what isn't UTF-8", .{std.fs.path.basename(r.argv[0])});
            continue;
        }
        res.replaced += 1;
        if (!std.mem.eql(u8, out, it.input)) try edits.append(a, .{ .from = from, .to = to, .text = out });
    }
    // A filter none passed: the selections can't all go (there's always
    // one), so all stay, said so.
    const none_left = r.filter and keep.items.len == 0 and res.dropped > 0;
    if (none_left) {
        res.kept += res.dropped;
        res.dropped = 0;
        try keep.appendSlice(a, gone.items);
        note(res, "none exited 0: every selection kept", .{});
    }
    if (edits.items.len > 0) b.edit(r.author, edits.items) catch return error.OutOfMemory;
    if (r.filter and keep.items.len > 0) {
        const s = e.selectionsOf(r.author) catch return error.OutOfMemory;
        s.setAll(b, keep.items) catch return error.OutOfMemory;
    }
    for (r.items) |it| {
        b.removeAnchor(it.from);
        b.removeAnchor(it.to);
    }
    // Their anchors gone: only the result kept.
    for (r.items) |*it| if (it.out) |out| {
        r.gpa.free(out);
        it.out = null;
    };
    r.items = &.{};
    res.done = true;
    if (r.author == Buffer.local) {
        if (none_left) v.say(.info, "None of the {d} selections exited 0: all kept.", .{res.kept}) else if (r.filter) v.say(.info, "Kept {d}, dropped {d}{s}", .{ res.kept, res.dropped, tail(a, res) catch "" }) else v.say(.info, "Replaced {d}{s}", .{ res.replaced, tail(a, res) catch "" });
    }
}

fn tail(a: std.mem.Allocator, res: *const Result) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (res.skipped > 0) try out.print(a, "; skipped {d} edited meanwhile", .{res.skipped});
    if (res.failed > 0) try out.print(a, "; {d} failed: {s}", .{ res.failed, res.why() });
    try out.append(a, '.');
    return out.items;
}

/// `pipe_result`: the last run as JSON.
pub fn resultJson(v: *View, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const r = v.piping orelse return "null";
    const res = &r.result;
    return std.json.Stringify.valueAlloc(a, .{
        .done = res.done,
        .filter = r.filter,
        .replaced = res.replaced,
        .kept = res.kept,
        .dropped = res.dropped,
        .skipped = res.skipped,
        .failed = res.failed,
        .why = res.why(),
    }, .{});
}

/// Stopped and let go (the view closing).
pub fn deinit(v: *View) void {
    const r = v.piping orelse return;
    const b: ?*Buffer = if (v.files) |fs| (if (fs.bySerial(r.serial)) |o| &o.doc.editor.buffer else null) else null;
    r.deinit(b);
    v.piping = null;
}

test "splitArgs: words, quotes and backslashes, no expansion" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = (try splitArgs(a, "jq  -r '.a | .b' \"x \\\"y\\\"\" $HOME a\\ b *")).?;
    const want = [_][]const u8{ "jq", "-r", ".a | .b", "x \"y\"", "$HOME", "a b", "*" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    for ([_][]const u8{ "", "   ", "'open", "\"open", "end\\" }) |bad| try std.testing.expectEqual(null, try splitArgs(a, bad));
    try std.testing.expectEqualStrings("", (try splitArgs(a, "''")).?[0]);
}

test "allowed: off nobody, user the window's person, agents anyone" {
    try std.testing.expect(!allowed(.off, Buffer.local));
    try std.testing.expect(allowed(.user, Buffer.local));
    try std.testing.expect(!allowed(.user, 7));
    try std.testing.expect(allowed(.agents, 7));
}

/// `pipe_selections` from a key or the palette: the palette on a field
/// for the command line, Enter running it.
pub fn ask(v: *View) @import("../Editor.zig").Error!void {
    const fs = v.files orelse return;
    if (!allowed(fs.config.pipe, Buffer.local)) return v.say(.info, "Piping selections is off: set \"pipe\" to \"user\" in config.json to run them through a program.", .{});
    if (v.document == null or @import("input.zig").textHidden(v)) return v.say(.info, "No file is open.", .{});
    try v.openPalette(.pipe);
    v.palette_query.clearRetainingCapacity();
}

/// The palette's two rows: replace each selection with the output, or
/// keep those it exits 0 for.
pub fn build(v: *View, f: *@import("zui").Ui.Frame) !bool {
    const zui = @import("zui");
    const q = v.palette_query.items;
    const argv = try splitArgs(f.arena, q);
    const shown = if (q.len == 0) "a command" else q;
    const items = [_]zui.widgets.PaletteItem{
        .{ .label = try std.fmt.allocPrint(f.arena, "Replace each selection with the output of {s}", .{shown}), .detail = if (argv == null and q.len > 0) "Unclosed quote" else "No shell: quotes group words, nothing expands" },
        .{ .label = try std.fmt.allocPrint(f.arena, "Keep the selections {s} exits 0 for", .{shown}), .detail = "The rest are dropped" },
    };
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &items, .{
        .label = "Pipe selections through a command",
        .placeholder = "A command line, as jq . or sort -n",
        .return_focus = v.palette_return,
    }) orelse return false;
    // The query as the palette left it: keys of this frame applied.
    const words = try splitArgs(f.arena, v.palette_query.items) orelse return false;
    start(v, Buffer.local, words, chosen == 1) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => v.say(.warning, "Not piped: past {d} selections or {d} MiB in one.", .{ max_selections, max_input >> 20 }),
        error.Busy => v.say(.info, "A pipe is still running.", .{}),
        error.BadArguments, error.NotAllowed, error.NotStarted => {},
    };
    return false;
}
