// SPDX-License-Identifier: MIT
//! Breakpoints (#324, E44 #260): per file, by line, kept through edits
//! and per folder, as the Debug Adapter Protocol's `setBreakpoints` sends
//! them (https://microsoft.github.io/debug-adapter-protocol/specification#Requests_SetBreakpoints).
//!
//! A file's breakpoints are its lines; while it's open each is also its
//! line's start in the text, followed op by op through the buffer's log
//! (`follow`): typing above moves it, a line break at its start moves it
//! down (`Buffer.lineStartThrough`), a line joined into the one above
//! takes it along. A line deleted hides its breakpoint, and the undo that
//! brings the text back brings it back on its line (the hiding op's
//! group, `Buffer.invertsGroup`); redo hides it again.
//!
//! Conditions, hit counts and log messages are text a debugger runs: kept
//! in swala's state folder (the view's), never in the project, where a
//! cloned repository could plant them. What's persisted is parsed
//! defensively (`parse`): a bad item is left out, never a panic.

const std = @import("std");
const Buffer = @import("Buffer.zig");
const decorations = @import("decorations.zig");
const Capabilities = @import("dap/Client.zig").Capabilities;

/// Most breakpoints in one file.
pub const max_per_file = 500;
/// Most breakpoints in all.
pub const max_total = 10_000;
/// Longest condition, hit condition or log message (one line).
pub const max_text = 1024;
/// Longest reason an adapter gives for not binding one.
pub const max_why = 160;
/// Largest persisted file read.
pub const max_file = 4 << 20;
/// Most files persisted.
pub const max_files = 2_000;

/// What a debugging session said of a breakpoint.
pub const State = union(enum) {
    /// No session has it.
    none,
    verified,
    /// Not bound, and why (owned).
    unverified: []const u8,
};

pub const Breakpoint = struct {
    /// Ours, stable for the run.
    id: u32,
    /// 0-based, as of the last `follow`.
    line: u32,
    enabled: bool = true,
    condition: []const u8 = "",
    hit_condition: []const u8 = "",
    log_message: []const u8 = "",
    state: State = .none,
    /// The adapter's id for it, once a session answered.
    adapter_id: ?i64 = null,

    /// What kind it is, as the gutter shows and says it.
    pub fn kind(bp: *const Breakpoint) enum { plain, conditional, logpoint } {
        if (bp.log_message.len > 0) return .logpoint;
        if (bp.condition.len > 0 or bp.hit_condition.len > 0) return .conditional;
        return .plain;
    }
};

/// What `edit` sets: null keeps what's there.
pub const Fields = struct {
    condition: ?[]const u8 = null,
    hit_condition: ?[]const u8 = null,
    log_message: ?[]const u8 = null,
    enabled: ?bool = null,
};

pub const Error = error{ OutOfMemory, TooMany, NotAbsolute };

/// A breakpoint hidden with its deleted line: back when an undo of
/// `group` inserts `len` bytes at `at` (where they were removed, followed
/// through the edits since), `off` into them.
const Hidden = struct { bp: Breakpoint, group: u32, at: usize, off: usize, len: usize };

/// Most breakpoints hidden in a file at once: the oldest let go past it.
pub const max_hidden = max_per_file;

const File = struct {
    path: []u8,
    /// Sorted by line, one a line.
    list: std.ArrayList(Breakpoint) = .empty,
    /// Each one's line start in the text, while `since` is set.
    starts: std.ArrayList(usize) = .empty,
    hidden: std.ArrayList(Hidden) = .empty,
    /// The open document's (`Files`' serial) the starts are for.
    serial: u64 = 0,
    /// The buffer's log length the starts are for; null: not attached,
    /// the lines are what counts.
    since: ?usize = null,
};

/// The `setBreakpoints` arguments for one file (DAP), lines 1-based.
pub const SetBreakpoints = struct {
    source: struct { path: []const u8, name: []const u8 },
    breakpoints: []const Source,
    lines: []const u32,
    sourceModified: bool,

    pub const Source = struct {
        line: u32,
        condition: ?[]const u8 = null,
        hitCondition: ?[]const u8 = null,
        logMessage: ?[]const u8 = null,
    };
};

/// What was sent, to read the answer against (`answer`).
pub const Sent = struct { path: []const u8, ids: []const u32, generation: u64 };

pub const Breakpoints = struct {
    gpa: std.mem.Allocator,
    files: std.ArrayList(File) = .empty,
    next_id: u32 = 1,
    /// Moves on any change, lines moved by edits too: what persisting
    /// and sending watch.
    generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Breakpoints {
        return .{ .gpa = gpa };
    }

    pub fn deinit(bs: *Breakpoints) void {
        for (bs.files.items) |*f| bs.freeFile(f);
        bs.files.deinit(bs.gpa);
        bs.* = undefined;
    }

    fn freeBp(bs: *Breakpoints, bp: *Breakpoint) void {
        for ([_][]const u8{ bp.condition, bp.hit_condition, bp.log_message }) |t| if (t.len > 0) bs.gpa.free(t);
        if (bp.state == .unverified) bs.gpa.free(bp.state.unverified);
        bp.state = .none;
    }

    fn freeHidden(bs: *Breakpoints, f: *File) void {
        for (f.hidden.items) |*h| bs.freeBp(&h.bp);
        f.hidden.clearRetainingCapacity();
    }

    fn freeFile(bs: *Breakpoints, f: *File) void {
        for (f.list.items) |*bp| bs.freeBp(bp);
        bs.freeHidden(f);
        f.list.deinit(bs.gpa);
        f.starts.deinit(bs.gpa);
        f.hidden.deinit(bs.gpa);
        bs.gpa.free(f.path);
    }

    fn fileOf(bs: *const Breakpoints, path: []const u8) ?*File {
        for (bs.files.items) |*f| if (std.mem.eql(u8, f.path, path)) return f;
        return null;
    }

    fn fileFor(bs: *Breakpoints, path: []const u8) Error!*File {
        if (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path) or !plain(path)) return error.NotAbsolute;
        if (bs.fileOf(path)) |f| return f;
        // As many as `parse` reads back.
        var holding: usize = 0;
        for (bs.files.items) |f| holding += @intFromBool(f.list.items.len > 0);
        if (holding >= max_files) return error.TooMany;
        const owned = try bs.gpa.dupe(u8, path);
        errdefer bs.gpa.free(owned);
        try bs.files.append(bs.gpa, .{ .path = owned });
        return &bs.files.items[bs.files.items.len - 1];
    }

    /// Moves an open file's breakpoints through the edits made since the
    /// last call; attaches them to the text (lines to line starts) when
    /// `serial` is another document or the lines weren't known before.
    pub fn follow(bs: *Breakpoints, path: []const u8, serial: u64, b: *const Buffer) error{OutOfMemory}!void {
        const f = bs.fileOf(path) orelse return;
        if (f.since == null or f.serial != serial) return bs.attach(f, serial, b);
        try bs.advance(f, b);
    }

    /// Lines to line starts (`follow`), once the text's lines are known.
    // ponytail: edits made before a big file's lines are counted aren't
    // followed: breakpoints attach to the text as it is then.
    fn attach(bs: *Breakpoints, f: *File, serial: u64, b: *const Buffer) error{OutOfMemory}!void {
        // Detached first: another document's starts and log length never
        // apply to this one.
        f.since = null;
        f.starts.clearRetainingCapacity();
        bs.freeHidden(f);
        const total = b.text.lineCount() orelse return;
        try f.starts.resize(bs.gpa, f.list.items.len);
        for (f.list.items, f.starts.items) |*bp, *st| {
            const line = @min(bp.line, total - 1);
            if (line != bp.line) bs.generation += 1;
            bp.line = @intCast(line);
            st.* = b.text.lineStart(line) orelse b.text.len();
        }
        bs.dedupe(f);
        f.since = b.log.items.len;
        f.serial = serial;
    }

    /// One on a line: the lower id kept.
    fn dedupe(bs: *Breakpoints, f: *File) void {
        const attached = f.since != null or f.starts.items.len == f.list.items.len;
        // Sorted by line, then id: insertion sort (few, nearly sorted).
        var i: usize = 1;
        while (i < f.list.items.len) : (i += 1) {
            var k = i;
            while (k > 0) : (k -= 1) {
                const x = f.list.items[k - 1];
                const y = f.list.items[k];
                if (x.line < y.line or (x.line == y.line and x.id < y.id)) break;
                f.list.items[k - 1] = y;
                f.list.items[k] = x;
                if (attached and f.starts.items.len == f.list.items.len) {
                    const t = f.starts.items[k - 1];
                    f.starts.items[k - 1] = f.starts.items[k];
                    f.starts.items[k] = t;
                }
            }
        }
        i = 1;
        while (i < f.list.items.len) {
            if (f.list.items[i].line == f.list.items[i - 1].line) {
                bs.freeBp(&f.list.items[i]);
                _ = f.list.orderedRemove(i);
                if (f.starts.items.len > i) _ = f.starts.orderedRemove(i);
                bs.generation += 1;
            } else i += 1;
        }
    }

    // ponytail: every op against every breakpoint of the file (a sweep
    // through each op's text, not one per breakpoint); an offset tree if
    // 500 breakpoints through a large replace shows in a frame.
    fn advance(bs: *Breakpoints, f: *File, b: *const Buffer) error{OutOfMemory}!void {
        const since = f.since.?;
        const ops = b.log.items[@min(since, b.log.items.len)..];
        if (ops.len == 0) return;
        // Room for every move between shown and hidden first: running out
        // of memory never leaves ops half applied.
        const total = f.list.items.len + f.hidden.items.len;
        try f.hidden.ensureTotalCapacity(bs.gpa, total);
        try f.list.ensureTotalCapacity(bs.gpa, total);
        try f.starts.ensureTotalCapacity(bs.gpa, total);
        for (ops) |op| {
            // Those hidden before this op, then this op's moves (which
            // may hide more, after them; the oldest dropped past the cap).
            var old = f.hidden.items.len;
            old -= @min(old, bs.sweep(f, op));
            // Back with the undo of what hid them: the inverting op
            // inserting the removed bytes where they were removed (`at`,
            // in the text before it); the rest followed through it.
            const undone = if (old > 0) b.invertsGroup(op.group) else null;
            var k: usize = 0;
            while (k < old) {
                const h = &f.hidden.items[k];
                if (undone != null and h.group == undone.? and h.at == op.at and h.len == op.inserted.len) {
                    const back = op.at + h.off;
                    var w: usize = 0;
                    while (w < f.starts.items.len and f.starts.items[w] < back) w += 1;
                    f.list.insertAssumeCapacity(w, h.bp);
                    f.starts.insertAssumeCapacity(w, back);
                    _ = f.hidden.orderedRemove(k);
                    old -= 1;
                    bs.generation += 1;
                } else {
                    h.at = Buffer.through(h.at, .left, op);
                    k += 1;
                }
            }
        }
        f.since = b.log.items.len;
        const known = b.text.linesKnown();
        // Lines counted on from the one before, the starts being in order:
        // the text read once, not up to a block per breakpoint.
        var prev: usize = 0;
        var prev_line: usize = 0;
        for (f.list.items, f.starts.items) |*bp, *st| {
            st.* = b.text.lineStartAt(st.*);
            if (!known) continue;
            const here = if (st.* >= prev) prev_line + b.text.newlinesBetween(prev, st.*) else b.text.lineOf(st.*) orelse bp.line;
            prev = st.*;
            prev_line = here;
            const line: u32 = @intCast(@min(here, std.math.maxInt(u32)));
            if (line != bp.line) {
                bp.line = line;
                bs.generation += 1;
            }
        }
        bs.dedupe(f);
    }

    /// Each line start through `op`, in order. One inside the replaced
    /// text goes to the same line of the new text (a formatter's or a
    /// reload's one op keeps every line it keeps); hidden when the new
    /// text has fewer lines, or when a line starting at the op lost its
    /// line break and got none.
    /// Returns how many hidden were let go.
    fn sweep(bs: *Breakpoints, f: *File, op: Buffer.Op) usize {
        var dropped: usize = 0;
        const end = op.at + op.removed.len;
        var w: usize = 0;
        // Newlines counted in removed[0..rpos]; passed in inserted[0..ipos].
        var rn: usize = 0;
        var rpos: usize = 0;
        var ik: usize = 0;
        var ipos: usize = 0;
        for (f.list.items, f.starts.items) |bp, pos| {
            var to: ?usize = null;
            if (pos > op.at and pos < end) {
                const off = pos - op.at;
                rn += std.mem.count(u8, op.removed[rpos..off], "\n");
                rpos = off;
                while (ik < rn) {
                    const nl = std.mem.indexOfScalarPos(u8, op.inserted, ipos, '\n') orelse break;
                    ik += 1;
                    ipos = nl + 1;
                }
                // That line there, with text of its own (not the end of
                // the new text a removed last line leaves).
                if (ik == rn and ipos < op.inserted.len) to = op.at + ipos;
            } else if (pos == op.at and op.removed.len > 0) {
                const lost = std.mem.indexOfScalar(u8, op.removed, '\n') != null and std.mem.indexOfScalar(u8, op.inserted, '\n') == null;
                if (!lost) to = Buffer.lineStartThrough(pos, op);
            } else to = Buffer.lineStartThrough(pos, op);
            if (to) |t| {
                f.list.items[w] = bp;
                f.starts.items[w] = t;
                w += 1;
                continue;
            }
            // Hidden; the oldest let go past `max_hidden`.
            if (f.hidden.items.len == max_hidden) {
                bs.freeBp(&f.hidden.items[0].bp);
                _ = f.hidden.orderedRemove(0);
                dropped += 1;
            }
            f.hidden.appendAssumeCapacity(.{ .bp = bp, .group = op.group, .at = op.at, .off = pos - op.at, .len = op.removed.len });
            bs.generation += 1;
        }
        f.list.items.len = w;
        f.starts.items.len = w;
        return dropped;
    }

    /// Adds one on `line` or removes the one there; whether one is there
    /// now. `b`: the file's buffer when it's open.
    pub fn toggle(bs: *Breakpoints, path: []const u8, line: u32, b: ?*const Buffer) Error!bool {
        const f = try bs.fileFor(path);
        if (b) |buf| if (f.since != null) try bs.advance(f, buf);
        for (f.list.items, 0..) |*bp, i| if (bp.line == line) {
            bs.freeBp(bp);
            _ = f.list.orderedRemove(i);
            if (f.starts.items.len > i) _ = f.starts.orderedRemove(i);
            bs.generation += 1;
            return false;
        };
        _ = try bs.add(f, line, b);
        return true;
    }

    fn add(bs: *Breakpoints, f: *File, line: u32, b: ?*const Buffer) Error!*Breakpoint {
        if (f.list.items.len >= max_per_file or bs.count() >= max_total) return error.TooMany;
        // Its start only while the starts line up with the list (attached
        // to this text); else lines count and the next `follow` attaches.
        const attached = f.since != null and b != null and b.?.text.linesKnown() and f.starts.items.len == f.list.items.len;
        if (f.since != null and !attached) {
            f.since = null;
            f.starts.clearRetainingCapacity();
        }
        var k: usize = 0;
        while (k < f.list.items.len and f.list.items[k].line < line) k += 1;
        try f.list.ensureUnusedCapacity(bs.gpa, 1);
        if (attached) try f.starts.ensureUnusedCapacity(bs.gpa, 1);
        f.list.insertAssumeCapacity(k, .{ .id = bs.next_id, .line = line });
        if (attached) f.starts.insertAssumeCapacity(k, b.?.text.lineStart(line) orelse b.?.text.len());
        bs.next_id +%= 1;
        bs.generation += 1;
        return &f.list.items[k];
    }

    /// Sets what `fields` gives on the breakpoint on `line`, added when
    /// none is there.
    pub fn edit(bs: *Breakpoints, path: []const u8, line: u32, fields: Fields, b: ?*const Buffer) Error!*const Breakpoint {
        // Every text cleaned first: out of memory changes nothing.
        var texts: [3]?[]const u8 = .{ null, null, null };
        errdefer for (texts) |t| if (t) |x| if (x.len > 0) bs.gpa.free(x);
        inline for (.{ "condition", "hit_condition", "log_message" }, 0..) |name, k| if (@field(fields, name)) |t| {
            texts[k] = try cleaned(bs.gpa, t);
        };
        const f = try bs.fileFor(path);
        if (b) |buf| if (f.since != null) try bs.advance(f, buf);
        const bp = for (f.list.items) |*x| {
            if (x.line == line) break x;
        } else try bs.add(f, line, b);
        inline for (.{ "condition", "hit_condition", "log_message" }, 0..) |name, k| if (texts[k]) |owned| {
            const old = @field(bp, name);
            if (old.len > 0) bs.gpa.free(old);
            @field(bp, name) = owned;
        };
        texts = .{ null, null, null };
        if (fields.enabled) |on| bp.enabled = on;
        bs.generation += 1;
        return bp;
    }

    /// The breakpoint on `line`, if any.
    pub fn at(bs: *const Breakpoints, path: []const u8, line: u32) ?*const Breakpoint {
        const f = bs.fileOf(path) orelse return null;
        for (f.list.items) |*bp| if (bp.line == line) return bp;
        return null;
    }

    /// A file's breakpoints, by line (not those hidden).
    pub fn of(bs: *const Breakpoints, path: []const u8) []const Breakpoint {
        const f = bs.fileOf(path) orelse return &.{};
        return f.list.items;
    }

    /// The files holding breakpoints, by path.
    pub fn paths(bs: *const Breakpoints, out: [][]const u8) [][]const u8 {
        var n: usize = 0;
        for (bs.files.items) |f| if (f.list.items.len > 0 and n < out.len) {
            out[n] = f.path;
            n += 1;
        };
        return out[0..n];
    }

    /// Whether `path` holds any (shown or hidden): worth following.
    pub fn holds(bs: *const Breakpoints, path: []const u8) bool {
        const f = bs.fileOf(path) orelse return false;
        return f.list.items.len > 0 or f.hidden.items.len > 0;
    }

    /// A file saved under another path: its breakpoints go with it.
    pub fn rename(bs: *Breakpoints, from: []const u8, to: []const u8) error{OutOfMemory}!void {
        if (bs.fileOf(from) == null or std.mem.eql(u8, from, to)) return;
        const owned = try bs.gpa.dupe(u8, to);
        for (bs.files.items, 0..) |*old, k| if (std.mem.eql(u8, old.path, to)) {
            bs.freeFile(old);
            _ = bs.files.swapRemove(k);
            break;
        };
        const f = bs.fileOf(from).?;
        bs.gpa.free(f.path);
        f.path = owned;
        bs.generation += 1;
    }

    pub fn removeAll(bs: *Breakpoints) void {
        for (bs.files.items) |*f| bs.freeFile(f);
        bs.files.clearRetainingCapacity();
        bs.generation += 1;
    }

    /// How many in all.
    pub fn count(bs: *const Breakpoints) usize {
        var n: usize = 0;
        for (bs.files.items) |f| n += f.list.items.len;
        return n;
    }

    /// Every breakpoint as JSON (`list_breakpoints`), lines 1-based.
    pub fn listJson(bs: *const Breakpoints, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(Out) = .empty;
        for (bs.files.items) |f| for (f.list.items) |*bp| try out.append(arena, outOf(f.path, bp));
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out.items, .{ .emit_null_optional_fields = false })});
    }

    fn setState(bs: *Breakpoints, bp: *Breakpoint, to: State) error{OutOfMemory}!void {
        const owned: State = switch (to) {
            .unverified => |why| .{ .unverified = try cleaned(bs.gpa, why[0..@min(why.len, 4 * max_why)]) },
            else => to,
        };
        if (bp.state == .unverified) bs.gpa.free(bp.state.unverified);
        bp.state = owned;
        if (bp.state == .unverified and bp.state.unverified.len > max_why) {
            // Cut at a character.
            var n: usize = max_why;
            while (n > 0 and bp.state.unverified[n] & 0xc0 == 0x80) n -= 1;
            const cut = try bs.gpa.dupe(u8, bp.state.unverified[0..n]);
            bs.gpa.free(bp.state.unverified);
            bp.state = .{ .unverified = cut };
        }
    }

    /// The `setBreakpoints` arguments for `path`, and what was sent; a
    /// condition, hit count or log message the adapter can't do is left
    /// out, its breakpoint unverified saying so (sent plain it would stop
    /// every time).
    pub fn arguments(bs: *Breakpoints, arena: std.mem.Allocator, path: []const u8, caps: Capabilities, modified: bool) error{OutOfMemory}!struct { args: SetBreakpoints, sent: Sent } {
        var list: std.ArrayList(SetBreakpoints.Source) = .empty;
        var nums: std.ArrayList(u32) = .empty;
        var ids: std.ArrayList(u32) = .empty;
        if (bs.fileOf(path)) |f| for (f.list.items) |*bp| {
            if (!bp.enabled) continue;
            const why: ?[]const u8 = if (bp.condition.len > 0 and !caps.conditional_breakpoints)
                "This debugger doesn't do conditions"
            else if (bp.hit_condition.len > 0 and !caps.hit_conditional_breakpoints)
                "This debugger doesn't do hit counts"
            else if (bp.log_message.len > 0 and !caps.log_points)
                "This debugger doesn't do logpoints"
            else
                null;
            if (why) |w| {
                try bs.setState(bp, .{ .unverified = w });
                continue;
            }
            try list.append(arena, .{
                .line = bp.line + 1,
                .condition = if (bp.condition.len > 0) try arena.dupe(u8, bp.condition) else null,
                .hitCondition = if (bp.hit_condition.len > 0) try arena.dupe(u8, bp.hit_condition) else null,
                .logMessage = if (bp.log_message.len > 0) try arena.dupe(u8, bp.log_message) else null,
            });
            try nums.append(arena, bp.line + 1);
            try ids.append(arena, bp.id);
        };
        const p = try arena.dupe(u8, path);
        return .{
            .args = .{ .source = .{ .path = p, .name = std.fs.path.basename(p) }, .breakpoints = list.items, .lines = nums.items, .sourceModified = modified },
            .sent = .{ .path = p, .ids = ids.items, .generation = bs.generation },
        };
    }

    /// The adapter's answer to what `sent` was: each verified or not,
    /// moved to the line it bound to when nothing changed since.
    // ponytail: a move detaches the file from its text (attached again
    // from lines at the next `follow`): edits typed between the last
    // follow and the answer aren't followed.
    pub fn answer(bs: *Breakpoints, sent: Sent, success: bool, body: ?std.json.Value) error{OutOfMemory}!void {
        const f = bs.fileOf(sent.path) orelse return;
        const entries: []const std.json.Value = if (body) |v| (if (v == .object) (if (v.object.get("breakpoints")) |l| (if (l == .array) l.array.items else &.{}) else &.{}) else &.{}) else &.{};
        const same = sent.generation == bs.generation;
        var moved = false;
        for (sent.ids, 0..) |id, i| {
            const bp = for (f.list.items) |*x| {
                if (x.id == id) break x;
            } else continue;
            if (!success) {
                try bs.setState(bp, .{ .unverified = "The debugger refused them" });
                continue;
            }
            const e = if (i < entries.len and entries[i] == .object) entries[i].object else {
                try bs.setState(bp, .{ .unverified = "The debugger didn't answer for it" });
                continue;
            };
            const verified = if (e.get("verified")) |v| v == .bool and v.bool else false;
            if (verified) try bs.setState(bp, .verified) else {
                const msg = if (e.get("message")) |m| (if (m == .string) m.string else "") else "";
                try bs.setState(bp, .{ .unverified = if (msg.len > 0) msg else "Not bound by the debugger" });
            }
            if (e.get("id")) |v| if (v == .integer) {
                bp.adapter_id = v.integer;
            };
            if (verified and same) if (e.get("line")) |v| if (v == .integer and v.integer >= 1 and v.integer <= std.math.maxInt(u32)) {
                const to: u32 = @intCast(v.integer - 1);
                const taken = for (f.list.items) |x| {
                    if (x.line == to and x.id != bp.id) break true;
                } else false;
                if (!taken and to != bp.line) {
                    bp.line = to;
                    moved = true;
                }
            };
        }
        if (moved) {
            f.since = null;
            f.starts.clearRetainingCapacity();
            bs.freeHidden(f);
            bs.dedupe(f);
            bs.generation += 1;
        }
    }

    /// No session: every state back to none.
    pub fn forgetSession(bs: *Breakpoints) void {
        for (bs.files.items) |*f| {
            for (f.list.items) |*bp| bs.forgetState(bp);
            for (f.hidden.items) |*h| bs.forgetState(&h.bp);
        }
    }

    fn forgetState(bs: *Breakpoints, bp: *Breakpoint) void {
        if (bp.state == .unverified) bs.gpa.free(bp.state.unverified);
        bp.state = .none;
        bp.adapter_id = null;
    }

    /// What `write` wrote; whatever doesn't read is left out (logged).
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Breakpoints {
        var bs: Breakpoints = .init(gpa);
        errdefer bs.deinit();
        if (text.len > max_file) {
            log.warn("breakpoints: the file is over {d} bytes: none read", .{max_file});
            return bs;
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (text.len > 0) log.warn("breakpoints: not JSON: none read", .{});
                return bs;
            },
        };
        if (root != .object) return bs;
        const version = root.object.get("version") orelse return bs;
        if (version != .integer or version.integer != 1) {
            log.warn("breakpoints: not version 1: none read", .{});
            return bs;
        }
        const files = root.object.get("files") orelse return bs;
        if (files != .array) return bs;
        for (files.array.items[0..@min(files.array.items.len, max_files)]) |fv| {
            if (fv != .object) continue;
            const pv = fv.object.get("path") orelse continue;
            if (pv != .string or !std.fs.path.isAbsolute(pv.string) or !plain(pv.string) or pv.string.len > std.fs.max_path_bytes) continue;
            if (bs.fileOf(pv.string) != null) continue; // the first
            const lv = fv.object.get("breakpoints") orelse continue;
            if (lv != .array) continue;
            const f = bs.fileFor(pv.string) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            for (lv.array.items) |bv| {
                if (bv != .object) continue;
                const line = bv.object.get("line") orelse continue;
                if (line != .integer or line.integer < 1 or line.integer > std.math.maxInt(u32)) continue;
                var fields: Fields = .{};
                var ok = true;
                inline for (.{ "condition", "hit_condition", "log_message" }) |name| if (bv.object.get(name)) |t| {
                    if (t != .string or !plain(t.string)) ok = false else @field(fields, name) = t.string;
                };
                if (bv.object.get("enabled")) |e| {
                    if (e != .bool) ok = false else fields.enabled = e.bool;
                }
                if (!ok) continue;
                const l: u32 = @intCast(line.integer - 1);
                if (bs.at(f.path, l) != null) continue;
                _ = bs.add(f, l, null) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => break,
                };
                _ = bs.edit(f.path, l, fields, null) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        }
        bs.generation = 0;
        return bs;
    }

    /// Every file's breakpoints as JSON, version 1, lines 1-based.
    pub fn write(bs: *const Breakpoints, w: *std.Io.Writer) !void {
        try w.writeAll("{\"version\":1,\"files\":[");
        var first = true;
        for (bs.files.items) |f| {
            if (f.list.items.len == 0) continue;
            if (!first) try w.writeAll(",");
            first = false;
            try w.print("{{\"path\":{f},\"breakpoints\":[", .{std.json.fmt(f.path, .{})});
            for (f.list.items, 0..) |bp, i| {
                if (i > 0) try w.writeAll(",");
                try w.print("{f}", .{std.json.fmt(.{ .line = bp.line + 1, .enabled = bp.enabled, .condition = bp.condition, .hit_condition = bp.hit_condition, .log_message = bp.log_message }, .{})});
            }
            try w.writeAll("]}");
        }
        try w.writeAll("]}\n");
    }
};

const log = std.log.scoped(.breakpoints);

/// One breakpoint as `list_breakpoints` says it. Paths and texts are
/// UTF-8 (`fileFor`, `cleaned`).
const Out = struct { id: u32, path: []const u8, line: u32, enabled: bool, condition: []const u8, hit_condition: []const u8, log_message: []const u8, state: []const u8, why: ?[]const u8 };

fn outOf(path: []const u8, bp: *const Breakpoint) Out {
    return .{
        .id = bp.id,
        .path = path,
        .line = bp.line + 1,
        .enabled = bp.enabled,
        .condition = bp.condition,
        .hit_condition = bp.hit_condition,
        .log_message = bp.log_message,
        .state = @tagName(bp.state),
        .why = if (bp.state == .unverified) bp.state.unverified else null,
    };
}

/// `bp` of `path` as JSON, as `list_breakpoints` lists it.
pub fn json(arena: std.mem.Allocator, path: []const u8, bp: *const Breakpoint) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(outOf(path, bp), .{ .emit_null_optional_fields = false })});
}

/// No control characters: one line, as written.
fn plain(text: []const u8) bool {
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// `text` cleaned as `decorations.clean` does, at most `max_text`, owned.
fn cleaned(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (text.len == 0) return "";
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const c = try decorations.clean(arena.allocator(), text, max_text);
    return if (c.len == 0) "" else gpa.dupe(u8, c);
}

const testing = std.testing;
const local = Buffer.local;
const agent: Buffer.Author = 7;

fn lines(bs: *const Breakpoints, path: []const u8, out: []u32) []u32 {
    const list = bs.of(path);
    for (list, out[0..list.len]) |bp, *o| o.* = bp.line;
    return out[0..list.len];
}

fn expectLines(bs: *const Breakpoints, path: []const u8, want: []const u32) !void {
    var buf: [64]u32 = undefined;
    try testing.expectEqualSlices(u32, want, lines(bs, path, &buf));
}

/// The text's start of `line` (0-based).
fn lineAt(b: *const Buffer, line: usize) usize {
    return b.text.lineStart(line).?;
}

test "limits (#484 review): a file past max_files holding breakpoints refused, as parse reads no more back" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    var buf: [32]u8 = undefined;
    for (0..max_files) |i| _ = try bs.toggle(try std.fmt.bufPrint(&buf, "/f{d}", .{i}), 0, null);
    try testing.expectError(error.TooMany, bs.toggle("/one-more", 0, null));
}

test "forgetSession (#484 review): a hidden one's state forgotten too, back with undo as none" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 0, null);
    try bs.setState(&bs.files.items[0].list.items[0], .{ .unverified = "why" });
    bs.files.items[0].list.items[0].adapter_id = 4;
    const bp = bs.files.items[0].list.pop().?;
    try bs.files.items[0].hidden.append(testing.allocator, .{ .bp = bp, .group = 0, .at = 0, .off = 0, .len = 0 });
    bs.forgetSession();
    const h = bs.files.items[0].hidden.items[0].bp;
    try testing.expect(h.state == .none);
    try testing.expect(h.adapter_id == null);
}

test "toggle: added and taken out, by line, per file; a relative path refused" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    try testing.expect(try bs.toggle("/a.zig", 5, null));
    try testing.expect(try bs.toggle("/a.zig", 2, null));
    try testing.expect(try bs.toggle("/b.zig", 2, null));
    try expectLines(&bs, "/a.zig", &.{ 2, 5 });
    try testing.expect(!try bs.toggle("/a.zig", 5, null));
    try expectLines(&bs, "/a.zig", &.{2});
    try expectLines(&bs, "/b.zig", &.{2});
    try testing.expectEqual(2, bs.count());
    try testing.expectError(error.NotAbsolute, bs.toggle("a.zig", 1, null));
}

test "follow: typing above moves it, in or below its line doesn't; a line break at its start moves it down" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 2, null);
    try bs.follow("/f", 1, &b);
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "new\n" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{3});
    try b.edit(local, &.{.{ .from = lineAt(&b, 3) + 1, .to = lineAt(&b, 3) + 1, .text = "xx" }});
    try b.edit(local, &.{.{ .from = lineAt(&b, 4), .to = lineAt(&b, 4), .text = "below\n" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{3});
    try b.edit(local, &.{.{ .from = lineAt(&b, 3), .to = lineAt(&b, 3), .text = "\n" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{4});
}

test "follow: a deleted line hides it, undo brings it back on its line, redo hides it again; the next line's stays" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    _ = try bs.toggle("/f", 2, null);
    try bs.follow("/f", 1, &b);
    try b.edit(local, &.{.{ .from = lineAt(&b, 1), .to = lineAt(&b, 2), .text = "" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{1});
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{ 1, 2 });
    _ = try b.redo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{1});
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{ 1, 2 });
}

test "follow: a line joined into the one above takes it along; one there already, one kept" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 2, null);
    try bs.follow("/f", 1, &b);
    // Backspace at line 2's start.
    try b.edit(local, &.{.{ .from = lineAt(&b, 2) - 1, .to = lineAt(&b, 2), .text = "" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{1});
    _ = try bs.toggle("/f", 0, &b);
    try b.edit(local, &.{.{ .from = lineAt(&b, 1) - 1, .to = lineAt(&b, 1), .text = "" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{0});
}

test "follow: an agent's deletion comes back with its undo, not with someone else's" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    try bs.follow("/f", 1, &b);
    try b.edit(agent, &.{.{ .from = lineAt(&b, 1), .to = lineAt(&b, 2), .text = "" }});
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "top\n" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{});
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{});
    _ = try b.undo(agent);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{1});
}

test "follow: two lines deleted in one step come back in one undo" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\ne\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    _ = try bs.toggle("/f", 3, null);
    try bs.follow("/f", 1, &b);
    try b.edit(local, &.{ .{ .from = lineAt(&b, 1), .to = lineAt(&b, 2), .text = "" }, .{ .from = lineAt(&b, 3), .to = lineAt(&b, 4), .text = "" } });
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{});
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{ 1, 3 });
}

test "follow: reopened (another serial), attached from its lines; lines past the end at the last, the same line once" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    _ = try bs.toggle("/f", 8, null);
    _ = try bs.toggle("/f", 9, null);
    {
        var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\n");
        defer b.deinit();
        try bs.follow("/f", 1, &b);
        try expectLines(&bs, "/f", &.{ 1, 3 });
    }
    var b = try Buffer.init(testing.allocator, 0, "x\ny\nz\nw\n");
    defer b.deinit();
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "q\n" }});
    // A new document: its log isn't the old one's.
    try bs.follow("/f", 2, &b);
    try expectLines(&bs, "/f", &.{ 1, 3 });
}

test "follow: a long line holding one, typed in, leaves it" {
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    big[0] = '\n';
    var b = try Buffer.init(testing.allocator, 0, big);
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    try bs.follow("/f", 1, &b);
    for (0..100) |i| try b.edit(local, &.{.{ .from = 1000 + i, .to = 1000 + i, .text = "y" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{1});
}

test "follow: reopened as a document whose lines aren't counted yet: detached, never the old one's starts" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    _ = try bs.toggle("/f", 3, null);
    {
        var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\ne\nf\n");
        defer b.deinit();
        try bs.follow("/f", 1, &b);
        for (0..20) |_| try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "x\n" }});
        try bs.follow("/f", 1, &b);
    }
    // Another document, its lines not counted (a big file opening).
    var b = try Buffer.init(testing.allocator, 0, "q\nr\n");
    @import("rope.zig").forgetCounts(&b.text);
    defer b.deinit();
    try bs.follow("/f", 2, &b);
    _ = try bs.toggle("/f", 0, &b);
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "z" }});
    try bs.follow("/f", 2, &b);
    // Attached to this text's lines alone: none past its end.
    const last: u32 = @intCast(b.text.lineCount().? - 1);
    for (bs.of("/f")) |bp| try testing.expect(bp.line <= last);
    try testing.expect(bs.of("/f").len >= 1);
}

test "a path that isn't UTF-8 refused" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    try testing.expectError(error.NotAbsolute, bs.toggle("/a\xff.zig", 1, null));
    try testing.expectError(error.NotAbsolute, bs.toggle("/a\nb.zig", 1, null));
}

test "follow: one op over many lines keeping their count (a formatter's, a reload's) keeps every breakpoint on its line" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\ne\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    _ = try bs.toggle("/f", 3, null);
    try bs.follow("/f", 1, &b);
    // Lines 1 to 4 replaced as one op, as `format.smallestEdit` makes.
    try b.edit(local, &.{.{ .from = 0, .to = lineAt(&b, 4), .text = "A\nBB\nC\nDD\n" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{ 1, 3 });
    // One line fewer: what's past the new text's lines is hidden.
    try b.edit(local, &.{.{ .from = 0, .to = lineAt(&b, 4), .text = "A\nBB\nC\n" }});
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{1});
}

test "follow: identical lines deleted in one step come back each on its own line" {
    var b = try Buffer.init(testing.allocator, 0, "a\n}\nb\n}\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 1, null);
    _ = try bs.toggle("/f", 3, null);
    try bs.follow("/f", 1, &b);
    try b.edit(local, &.{ .{ .from = lineAt(&b, 1), .to = lineAt(&b, 2), .text = "" }, .{ .from = lineAt(&b, 3), .to = lineAt(&b, 4), .text = "" } });
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{});
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{ 1, 3 });
    // Only the second: back on the second.
    _ = try bs.toggle("/f", 1, &b);
    try b.edit(local, &.{ .{ .from = lineAt(&b, 1), .to = lineAt(&b, 2), .text = "" }, .{ .from = lineAt(&b, 3), .to = lineAt(&b, 4), .text = "" } });
    try bs.follow("/f", 1, &b);
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{3});
}

test "follow: 500 breakpoints through deleting 2 MB at once: each hidden, back with undo, quickly" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..100_000) |_| try text.appendSlice(testing.allocator, "0123456789abcdefghij\n");
    var b = try Buffer.init(testing.allocator, 0, text.items);
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    for (0..max_per_file) |i| _ = try bs.toggle("/f", @intCast(i * 150 + 1), null);
    try bs.follow("/f", 1, &b);
    const start = std.Io.Timestamp.now(std.testing.io, .awake);
    try b.edit(local, &.{.{ .from = 0, .to = b.len(), .text = "" }});
    try bs.follow("/f", 1, &b);
    try testing.expectEqual(0, bs.of("/f").len);
    _ = try b.undo(local);
    try bs.follow("/f", 1, &b);
    const ms = start.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).toMilliseconds();
    try testing.expectEqual(max_per_file, bs.of("/f").len);
    try testing.expectEqual(1, bs.of("/f")[0].line);
    try testing.expect(ms < 2000);
}

test "follow: out of memory part way leaves the places as they were; the next follow lands them right" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\n");
    defer b.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var bs: Breakpoints = .init(failing.allocator());
    defer bs.deinit();
    _ = try bs.toggle("/f", 2, null);
    _ = try bs.toggle("/f", 3, null);
    try bs.follow("/f", 1, &b);
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "x\n" }});
    try b.edit(local, &.{.{ .from = lineAt(&b, 2), .to = lineAt(&b, 3), .text = "" }});
    failing.fail_index = failing.alloc_index;
    _ = bs.follow("/f", 1, &b) catch {};
    failing.fail_index = std.math.maxInt(usize);
    try bs.follow("/f", 1, &b);
    try expectLines(&bs, "/f", &.{ 2, 3 });
}

test "edit: out of memory adds nothing and changes nothing" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var bs: Breakpoints = .init(failing.allocator());
    defer bs.deinit();
    _ = try bs.edit("/f", 1, .{ .condition = "a" }, null);
    failing.fail_index = failing.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, bs.edit("/f", 1, .{ .condition = "b", .log_message = "c" }, null));
    try testing.expectError(error.OutOfMemory, bs.edit("/f", 2, .{ .condition = "b", .log_message = "c" }, null));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqualStrings("a", bs.at("/f", 1).?.condition);
    try testing.expectEqualStrings("", bs.at("/f", 1).?.log_message);
    try testing.expectEqual(null, bs.at("/f", 2));
}

test "limits: 500 a file, text cut at a character and cleaned of line breaks and bytes that aren't UTF-8" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    for (0..max_per_file) |i| _ = try bs.toggle("/f", @intCast(i), null);
    try testing.expectError(error.TooMany, bs.toggle("/f", max_per_file, null));
    var long_buf: [2000]u8 = undefined;
    for (0..1000) |i| @memcpy(long_buf[2 * i ..][0..2], "\u{e9}");
    const long: []const u8 = &long_buf;
    const bp = try bs.edit("/g", 0, .{ .condition = long, .log_message = "a\nb\x00c\xff" }, null);
    try testing.expect(bp.condition.len <= max_text);
    try testing.expect(std.unicode.utf8ValidateSlice(bp.condition));
    try testing.expectEqualStrings("a b c\u{FFFD}", bp.log_message);
}

test "edit: only what's given changes; an added one is enabled" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.edit("/f", 3, .{ .condition = "x > 1" }, null);
    _ = try bs.edit("/f", 3, .{ .enabled = false }, null);
    const bp = bs.at("/f", 3).?;
    try testing.expectEqualStrings("x > 1", bp.condition);
    try testing.expect(!bp.enabled);
    try testing.expectEqual(.conditional, bp.kind());
    _ = try bs.edit("/f", 4, .{ .log_message = "{x}" }, null);
    try testing.expect(bs.at("/f", 4).?.enabled);
    try testing.expectEqual(.logpoint, bs.at("/f", 4).?.kind());
}

test "arguments: lines 1-based from the text now, disabled ones out, what the adapter can't do out and said" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\nd\n");
    defer b.deinit();
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/p/f.zig", 0, null);
    _ = try bs.edit("/p/f.zig", 1, .{ .condition = "x" }, null);
    _ = try bs.edit("/p/f.zig", 2, .{ .enabled = false }, null);
    try bs.follow("/p/f.zig", 1, &b);
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "top\n" }});
    try bs.follow("/p/f.zig", 1, &b);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bare = try bs.arguments(a, "/p/f.zig", .{}, true);
    try testing.expectEqualStrings("f.zig", bare.args.source.name);
    try testing.expectEqual(1, bare.args.breakpoints.len);
    try testing.expectEqual(2, bare.args.breakpoints[0].line);
    try testing.expect(bare.args.sourceModified);
    try testing.expectEqualStrings("This debugger doesn't do conditions", bs.at("/p/f.zig", 2).?.state.unverified);
    const text = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(bare.args, .{ .emit_null_optional_fields = false })});
    try testing.expectEqualStrings("{\"source\":{\"path\":\"/p/f.zig\",\"name\":\"f.zig\"},\"breakpoints\":[{\"line\":2}],\"lines\":[2],\"sourceModified\":true}", text);
    const all = try bs.arguments(a, "/p/f.zig", .{ .conditional_breakpoints = true }, false);
    try testing.expectEqual(2, all.args.breakpoints.len);
    try testing.expectEqualStrings("x", all.args.breakpoints[1].condition.?);
}

test "answer: verified or not with why; moved where it bound when nothing changed since; stale or hostile answers bounded" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/f", 0, null);
    _ = try bs.toggle("/f", 4, null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try bs.arguments(a, "/f", .{}, false);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"breakpoints\":[{\"verified\":true,\"id\":3,\"line\":2},{\"verified\":false,\"message\":\"no code\\nhere\"}]}", .{});
    try bs.answer(r.sent, true, body);
    try testing.expectEqual(.verified, std.meta.activeTag(bs.at("/f", 1).?.state));
    try testing.expectEqual(3, bs.at("/f", 1).?.adapter_id.?);
    try testing.expectEqualStrings("no code here", bs.at("/f", 4).?.state.unverified);
    // Sent again, then changed: the line isn't moved.
    const r2 = try bs.arguments(a, "/f", .{}, false);
    _ = try bs.toggle("/f", 9, null);
    const moved = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"breakpoints\":[{\"verified\":true,\"line\":7}]}", .{});
    try bs.answer(r2.sent, true, moved);
    try expectLines(&bs, "/f", &.{ 1, 4, 9 });
    // A failure: every one sent unverified.
    const r3 = try bs.arguments(a, "/f", .{}, false);
    try bs.answer(r3.sent, false, null);
    for (bs.of("/f")) |bp| if (bp.id != 0) try testing.expect(bp.state == .unverified);
    // Hostile bodies.
    const hostile = [_][]const u8{ "3", "{\"breakpoints\":4}", "{\"breakpoints\":[1,2,3,4,5,6]}", "{\"breakpoints\":[{\"verified\":\"yes\",\"line\":-5,\"id\":1e300,\"message\":7}]}" };
    for (hostile) |h| {
        const sent = try bs.arguments(a, "/f", .{}, false);
        try bs.answer(sent.sent, true, try std.json.parseFromSliceLeaky(std.json.Value, a, h, .{}));
    }
    const big = try a.alloc(u8, 1 << 20);
    @memset(big, 'm');
    const sent = try bs.arguments(a, "/f", .{}, false);
    var items: std.json.ObjectMap = .empty;
    try items.put(a, "verified", .{ .bool = false });
    try items.put(a, "message", .{ .string = big });
    var arr: std.json.Array = .init(a);
    try arr.append(.{ .object = items });
    var top: std.json.ObjectMap = .empty;
    try top.put(a, "breakpoints", .{ .array = arr });
    try bs.answer(sent.sent, true, .{ .object = top });
    try testing.expect(bs.of("/f")[0].state.unverified.len <= max_why);
    bs.forgetSession();
    for (bs.of("/f")) |bp| try testing.expect(bp.state == .none);
}

test "persisted: written and read back; what doesn't read left out, every prefix and byte flip" {
    var bs: Breakpoints = .init(testing.allocator);
    defer bs.deinit();
    _ = try bs.toggle("/a.zig", 3, null);
    _ = try bs.edit("/a.zig", 7, .{ .condition = "x > \"1\"", .enabled = false }, null);
    _ = try bs.edit("/b.zig", 0, .{ .hit_condition = ">= 3", .log_message = "{x}" }, null);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try bs.write(&out.writer);
    const text = out.written();
    var back = try Breakpoints.parse(testing.allocator, text);
    defer back.deinit();
    try expectLines(&back, "/a.zig", &.{ 3, 7 });
    try testing.expectEqualStrings("x > \"1\"", back.at("/a.zig", 7).?.condition);
    try testing.expect(!back.at("/a.zig", 7).?.enabled);
    try testing.expectEqualStrings("{x}", back.at("/b.zig", 0).?.log_message);
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const bad = [_][]const u8{
        "",                                                                             "not json",
        "{\"version\":2,\"files\":[]}",                                                 "{\"version\":1,\"files\":[{\"path\":\"rel\",\"breakpoints\":[{\"line\":1}]}]}",
        "{\"version\":1,\"files\":[{\"path\":\"/x\",\"breakpoints\":[{\"line\":0}]}]}", "{\"version\":1,\"files\":[{\"path\":\"/x\",\"breakpoints\":[{\"line\":1,\"condition\":\"a\\nb\"}]}]}",
    };
    for (bad) |t| {
        var x = try Breakpoints.parse(testing.allocator, t);
        defer x.deinit();
        try testing.expectEqual(0, x.count());
    }
    // Two of one path: the first.
    {
        var x = try Breakpoints.parse(testing.allocator, "{\"version\":1,\"files\":[{\"path\":\"/x\",\"breakpoints\":[{\"line\":1}]},{\"path\":\"/x\",\"breakpoints\":[{\"line\":2},{\"line\":3}]}]}");
        defer x.deinit();
        try expectLines(&x, "/x", &.{0});
    }
    for (0..text.len) |n| {
        var x = try Breakpoints.parse(testing.allocator, text[0..n]);
        x.deinit();
    }
    const flipped = try testing.allocator.dupe(u8, text);
    defer testing.allocator.free(flipped);
    for (0..text.len) |i| {
        for ([_]u8{ 0x01, 0x20, 0x80 }) |m| {
            flipped[i] ^= m;
            var x = try Breakpoints.parse(testing.allocator, flipped);
            x.deinit();
            flipped[i] ^= m;
        }
    }
}

test "out of memory: toggle, follow through a hide and an undo, parse and arguments fail cleanly" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(counted: std.mem.Allocator) !void {
            // Growing in place refused: whether it works depends on what
            // earlier runs left in the shared allocator (the JSON arena's).
            var fixed: std.testing.FailingAllocator = .init(counted, .{ .resize_fail_index = 0 });
            const gpa = fixed.allocator();
            var b = try Buffer.init(gpa, 0, "a\nb\nc\n");
            defer b.deinit();
            var bs: Breakpoints = .init(gpa);
            defer bs.deinit();
            _ = try bs.toggle("/f", 1, null);
            _ = try bs.edit("/f", 2, .{ .condition = "x" }, null);
            try bs.follow("/f", 1, &b);
            try b.edit(local, &.{.{ .from = lineAt(&b, 1), .to = lineAt(&b, 2), .text = "" }});
            try bs.follow("/f", 1, &b);
            _ = try b.undo(local);
            try bs.follow("/f", 1, &b);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try bs.arguments(arena.allocator(), "/f", .{}, false);
            var x = try Breakpoints.parse(gpa, "{\"version\":1,\"files\":[{\"path\":\"/x\",\"breakpoints\":[{\"line\":2,\"condition\":\"c\"}]}]}");
            x.deinit();
        }
    }.run, .{});
}
