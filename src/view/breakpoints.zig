// SPDX-License-Identifier: MIT
//! Breakpoints in the window (#324): F9 on the carets' lines, a click in
//! the gutter's icon column, each a labelled marker ("Breakpoint on line
//! 12"); the open files' breakpoints followed through their edits each
//! frame (`syncAll`); kept per folder in the state folder beside its
//! session (`sessions/<hash>.breakpoints.json`), never in the project:
//! conditions and log messages are code a debugger runs. The model is
//! `../breakpoints.zig`.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const model = @import("../breakpoints.zig");
const session = @import("../session.zig");
const hover = @import("hover.zig");

const log = std.log.scoped(.breakpoints);

/// The shown file's path, when it has one.
pub fn shownPath(v: *const View) ?[]const u8 {
    const doc = v.document orelse return null;
    if (doc.isUntitled() or !std.fs.path.isAbsolute(doc.target)) return null;
    return doc.target;
}

/// The open document at `path` and its serial, if open.
pub fn openBuffer(v: *View, path: []const u8) ?Open {
    return openAt(v, path);
}

pub const Open = struct { b: *const Buffer, serial: u64 };

fn openAt(v: *View, path: []const u8) ?Open {
    if (v.document) |doc| if (std.mem.eql(u8, doc.target, path)) {
        const serial = if (v.files) |fs| (for (fs.list.items) |o| {
            if (&o.doc == doc) break o.serial;
        } else 0) else 0;
        return .{ .b = &doc.editor.buffer, .serial = serial };
    };
    const fs = v.files orelse return null;
    for (fs.list.items) |o| if (std.mem.eql(u8, o.doc.target, path)) return .{ .b = &o.doc.editor.buffer, .serial = o.serial };
    return null;
}

/// Each open file's breakpoints moved through its edits since last
/// frame. Files without any cost a lookup.
pub fn syncAll(v: *View) error{OutOfMemory}!void {
    if (v.breakpoints.files.items.len == 0) return;
    if (v.files) |fs| {
        for (fs.list.items) |o| if (v.breakpoints.holds(o.doc.target)) try v.breakpoints.follow(o.doc.target, o.serial, &o.doc.editor.buffer);
    } else if (shownPath(v)) |p| if (v.breakpoints.holds(p)) try v.breakpoints.follow(p, 0, &v.editor.buffer);
}

/// Toggles one on `line` of `path`, following the text first when it's
/// open.
pub fn toggle(v: *View, path: []const u8, line: u32) model.Error!bool {
    const open = openAt(v, path);
    if (open) |o| try v.breakpoints.follow(path, o.serial, o.b);
    const on = try v.breakpoints.toggle(path, line, if (open) |o| o.b else null);
    attachNow(v, path, open);
    return on;
}

/// A file's first breakpoint attached to its open text at once, not at
/// the next frame's `syncAll`: an edit later in this frame moves it.
/// Out of memory, it's left detached for `syncAll` to attach: the change
/// made stands and isn't reported as failed (#484 review).
fn attachNow(v: *View, path: []const u8, open: ?Open) void {
    if (open) |o| v.breakpoints.follow(path, o.serial, o.b) catch {};
}

/// Sets `fields` on the breakpoint on `line` of `path` (added when
/// none), following the text first when it's open.
pub fn edit(v: *View, path: []const u8, line: u32, fields: model.Fields) model.Error!*const model.Breakpoint {
    const open = openAt(v, path);
    if (open) |o| try v.breakpoints.follow(path, o.serial, o.b);
    const id = (try v.breakpoints.edit(path, line, fields, if (open) |o| o.b else null)).id;
    attachNow(v, path, open);
    // Attaching sorts the list (and keeps one a line): found again by
    // its id, else the one kept on the last line.
    const list = v.breakpoints.of(path);
    for (list) |*bp| if (bp.id == id) return bp;
    return &list[list.len - 1];
}

/// What toggling some lines did, said in words (`say`).
pub const Toggled = struct {
    set: usize = 0,
    removed: usize = 0,
    /// The one line toggled (from 0), when one was.
    line: u32 = 0,
    /// A removed breakpoint's condition or log message, said so it can
    /// be typed again (there's no undo for breakpoints).
    lost: []const u8 = "",
};

/// The carets' lines of `author` in the shown text, each once, in order.
pub fn caretLines(v: *View, arena: std.mem.Allocator, author: Buffer.Author) error{ OutOfMemory, NotCounted }![]u32 {
    const b = &v.editor.buffer;
    if (!b.text.linesKnown()) return error.NotCounted;
    const sel = try v.editor.selectionsOf(author);
    var out: std.ArrayList(u32) = .empty;
    for (0..sel.list.items.len) |i| {
        const line: u32 = @intCast(@min(b.text.lineOf(sel.caret(b, i)) orelse 0, std.math.maxInt(u32)));
        // Selections are in text order: a line twice is twice in a row.
        if (out.items.len > 0 and out.items[out.items.len - 1] == line) continue;
        try out.append(arena, line);
    }
    return out.items;
}

/// Toggles each of `lines` in `path`; refused whole (`TooMany`) when the
/// ones it would add pass the limits.
pub fn toggleLines(v: *View, arena: std.mem.Allocator, path: []const u8, lines_: []const u32) model.Error!Toggled {
    const open = openAt(v, path);
    if (open) |o| try v.breakpoints.follow(path, o.serial, o.b);
    var adding: usize = 0;
    for (lines_) |l| {
        if (v.breakpoints.at(path, l) == null) adding += 1;
    }
    if (v.breakpoints.of(path).len + adding > model.max_per_file or v.breakpoints.count() + adding > model.max_total) return error.TooMany;
    var t: Toggled = .{};
    for (lines_) |l| {
        if (v.breakpoints.at(path, l)) |bp| if (bp.kind() != .plain) {
            t.lost = try arena.dupe(u8, if (bp.log_message.len > 0) bp.log_message else if (bp.condition.len > 0) bp.condition else bp.hit_condition);
        };
        if (try v.breakpoints.toggle(path, l, if (open) |o| o.b else null)) t.set += 1 else t.removed += 1;
        t.line = l;
    }
    attachNow(v, path, open);
    return t;
}

/// Says what toggling did, for those who can't see the gutter.
pub fn sayToggled(v: *View, t: Toggled) void {
    const lost = hover.cutText(t.lost, 80);
    if (t.set + t.removed == 1) {
        if (t.set == 1) return v.say(.info, "Breakpoint set on line {d}", .{t.line + 1});
        if (t.lost.len > 0) return v.say(.info, "Breakpoint removed from line {d} (it had: {s})", .{ t.line + 1, lost });
        return v.say(.info, "Breakpoint removed from line {d}", .{t.line + 1});
    }
    v.say(.info, "Breakpoints set on {d} lines, removed from {d}", .{ t.set, t.removed });
}

/// F9: each caret's line toggled once, said in words.
pub fn toggleAtCarets(v: *View) !void {
    const path = shownPath(v) orelse return v.say(.info, "Save the file first to set a breakpoint", .{});
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const at = caretLines(v, arena.allocator(), Buffer.local) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotCounted => return v.say(.info, "Breakpoints can be set once the file's lines are counted", .{}),
    };
    const t = toggleLines(v, arena.allocator(), path, at) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany => return v.say(.warning, "At most {d} breakpoints in a file", .{model.max_per_file}),
        error.NotAbsolute => return,
    };
    sayToggled(v, t);
}

/// A breakpoint's label, as the gutter says it; `problem` the line's
/// worst decoration in words, if any.
pub fn label(arena: std.mem.Allocator, bp: *const model.Breakpoint, problem: ?[]const u8) error{OutOfMemory}![]const u8 {
    const line = bp.line + 1;
    const what: []const u8 = switch (bp.kind()) {
        .plain => try std.fmt.allocPrint(arena, "Breakpoint on line {d}", .{line}),
        .conditional => if (bp.condition.len > 0 and bp.hit_condition.len > 0)
            try std.fmt.allocPrint(arena, "Conditional breakpoint on line {d}: {s}, hit count {s}", .{ line, hover.cutText(bp.condition, 80), hover.cutText(bp.hit_condition, 40) })
        else if (bp.condition.len > 0)
            try std.fmt.allocPrint(arena, "Conditional breakpoint on line {d}: {s}", .{ line, hover.cutText(bp.condition, 80) })
        else
            try std.fmt.allocPrint(arena, "Breakpoint on line {d}, hit count {s}", .{ line, hover.cutText(bp.hit_condition, 40) }),
        .logpoint => try std.fmt.allocPrint(arena, "Logpoint on line {d}: {s}", .{ line, hover.cutText(bp.log_message, 80) }),
    };
    const state: []const u8 = if (!bp.enabled) ", disabled" else switch (bp.state) {
        .unverified => |why| try std.fmt.allocPrint(arena, ", not bound: {s}", .{hover.cutText(why, 80)}),
        else => "",
    };
    return if (problem) |p| std.fmt.allocPrint(arena, "{s}{s}; {s}", .{ what, state, p }) else std.fmt.allocPrint(arena, "{s}{s}", .{ what, state });
}

const disc = "M19 12C19 15.866 15.866 19 12 19C8.134 19 5 15.866 5 12C5 8.134 8.134 5 12 5C15.866 5 19 8.134 19 12Z";
const rhombus = "M12 4L20 12L12 20L4 12Z";
const outline: zui.icons.Shape = .{ .d = "", .stroke = .{ .width = 2, .join = .round, .cap = .round } };

/// Swala's own breakpoint icons: filled (stroked icons can't say "set"
/// apart from "not bound").
pub const icons = struct {
    pub const plain: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = disc }} };
    /// A disc with "=" cut out.
    pub const conditional: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = disc ++ "M8.5 9.25H15.5V11H8.5ZM8.5 13H15.5V14.75H8.5Z", .rule = .even_odd }} };
    pub const logpoint: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = rhombus }} };
    /// Disabled: a ring (not by its color alone).
    pub const disabled: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = disc ++ "M15 12C15 13.657 13.657 15 12 15C10.343 15 9 13.657 9 12C9 10.343 10.343 9 12 9C13.657 9 15 10.343 15 12Z", .rule = .even_odd }} };
    pub const disabled_log: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = rhombus ++ "M12 9L15 12L12 15L9 12Z", .rule = .even_odd }} };
    /// A debugger couldn't bind it: outlines.
    pub const unbound: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{withD(disc)} };
    pub const unbound_log: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{withD(rhombus)} };
    pub const unbound_conditional: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{ withD(disc), withD("M9 10.25H15M9 13.75H15") } };

    fn withD(comptime d: []const u8) zui.icons.Shape {
        var s = outline;
        s.d = d;
        return s;
    }
};

/// A breakpoint's icon: filled when it can stop, an outline when a
/// debugger couldn't bind it.
pub fn icon(bp: *const model.Breakpoint) zui.icons.Icon {
    const hollow = bp.state == .unverified;
    if (!bp.enabled) return if (bp.kind() == .logpoint) icons.disabled_log else icons.disabled;
    return switch (bp.kind()) {
        .logpoint => if (hollow) icons.unbound_log else icons.logpoint,
        .conditional => if (hollow) icons.unbound_conditional else icons.conditional,
        .plain => if (hollow) icons.unbound else icons.plain,
    };
}

/// A breakpoint's color: the error color, muted when disabled.
pub fn color(theme: zui.Theme, bp: *const model.Breakpoint) zui.Color {
    return if (bp.enabled) theme.colors.invalid else theme.colors.text_muted;
}

/// The state folder's file for `root`'s breakpoints.
fn nameOf(buf: []u8, root: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "sessions/{x:0>16}.breakpoints.json", .{std.hash.Wyhash.hash(0, root)}) catch unreachable;
}

/// How long a change waits before it's written (more may come).
pub const persist_delay_ms = 1000;

/// Writes the folder's breakpoints when they changed since last
/// written: `now` at once (a folder switch, a quit), else a second after
/// the first change seen.
pub fn persist(v: *View, now: bool) void {
    const store = v.recent_store orelse return;
    if (v.project.root.len == 0 or v.breakpoints.generation == v.breakpoints_written) {
        v.breakpoints_dirty_ms = null;
        return;
    }
    if (!now) {
        const t = std.Io.Timestamp.now(store.io, .awake).toMilliseconds();
        const since = v.breakpoints_dirty_ms orelse {
            v.breakpoints_dirty_ms = t;
            return;
        };
        if (t - since < persist_delay_ms) return;
    }
    var out: std.Io.Writer.Allocating = .init(v.editor.gpa);
    defer out.deinit();
    v.breakpoints.write(&out.writer) catch return;
    // What `load` couldn't read back isn't written over what it can.
    if (out.written().len > model.max_file) {
        v.breakpoints_written = v.breakpoints.generation; // said once a change
        v.breakpoints_dirty_ms = null;
        return v.say(.warning, "Breakpoints not kept: their conditions and log messages pass {d} MiB; shorten some", .{model.max_file >> 20});
    }
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    store.dir.createDirPath(store.io, "sessions") catch |e| return log.warn("sessions: {t}; breakpoints not kept", .{e});
    session.write(store.dir, store.io, name, out.written()) catch |e| return log.warn("{s}: {t}; breakpoints not kept", .{ name, e });
    v.breakpoints_written = v.breakpoints.generation;
    v.breakpoints_dirty_ms = null;
}

/// The folder's breakpoints in place of those held; none when its file
/// isn't there or doesn't read (logged; written over at the next change).
pub fn load(v: *View) error{OutOfMemory}!void {
    const store = v.recent_store orelse return;
    if (v.project.root.len == 0) return;
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    const text = store.dir.readFileAlloc(store.io, name, v.editor.gpa, .limited(model.max_file)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (e != error.FileNotFound) log.warn("{s}: {t}; no breakpoints read", .{ name, e });
            v.breakpoints.removeAll();
            v.breakpoints_written = v.breakpoints.generation;
            return;
        },
    };
    defer v.editor.gpa.free(text);
    const read = try model.Breakpoints.parse(v.editor.gpa, text);
    v.breakpoints.deinit();
    v.breakpoints = read;
    v.breakpoints_written = v.breakpoints.generation;
}

/// A click in the gutter's icon column on `line`: toggled, said.
pub fn clickAt(v: *View, line: usize) !void {
    const path = shownPath(v) orelse return v.say(.info, "Save the file first to set a breakpoint", .{});
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const one = [1]u32{@intCast(@min(line, std.math.maxInt(u32)))};
    const t = toggleLines(v, arena.allocator(), path, &one) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany => return v.say(.warning, "At most {d} breakpoints in a file", .{model.max_per_file}),
        error.NotAbsolute => return,
    };
    sayToggled(v, t);
}
