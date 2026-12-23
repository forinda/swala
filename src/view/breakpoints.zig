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
fn openAt(v: *View, path: []const u8) ?struct { b: *const Buffer, serial: u64 } {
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
    return v.breakpoints.toggle(path, line, if (open) |o| o.b else null);
}

/// Sets `fields` on the breakpoint on `line` of `path` (added when
/// none), following the text first when it's open.
pub fn edit(v: *View, path: []const u8, line: u32, fields: model.Fields) model.Error!*const model.Breakpoint {
    const open = openAt(v, path);
    if (open) |o| try v.breakpoints.follow(path, o.serial, o.b);
    return v.breakpoints.edit(path, line, fields, if (open) |o| o.b else null);
}

/// F9: each caret's line toggled once (two carets on a line, once).
pub fn toggleAtCarets(v: *View) !void {
    const path = shownPath(v) orelse return v.say(.info, "Save the file first to set a breakpoint", .{});
    const b = &v.editor.buffer;
    if (!b.text.linesKnown()) return v.say(.info, "Breakpoints can be set once the file's lines are counted", .{});
    const sel = try v.editor.selectionsOf(Buffer.local);
    var done: [64]u32 = undefined;
    var n: usize = 0;
    for (0..sel.list.items.len) |i| {
        const line: u32 = @intCast(@min(b.text.lineOf(sel.caret(b, i)) orelse 0, std.math.maxInt(u32)));
        if (std.mem.indexOfScalar(u32, done[0..n], line) != null) continue;
        if (n == done.len) break;
        done[n] = line;
        n += 1;
        _ = toggle(v, path, line) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooMany => return v.say(.warning, "At most {d} breakpoints in a file", .{model.max_per_file}),
            error.NotAbsolute => return,
        };
    }
}

/// A breakpoint's label, as the gutter says it; `problem` the line's
/// worst decoration in words, if any.
pub fn label(arena: std.mem.Allocator, bp: *const model.Breakpoint, problem: ?[]const u8) error{OutOfMemory}![]const u8 {
    const line = bp.line + 1;
    const what: []const u8 = switch (bp.kind()) {
        .plain => try std.fmt.allocPrint(arena, "Breakpoint on line {d}", .{line}),
        .conditional => try std.fmt.allocPrint(arena, "Conditional breakpoint on line {d}: {s}", .{ line, hover.cutText(if (bp.condition.len > 0) bp.condition else bp.hit_condition, 80) }),
        .logpoint => try std.fmt.allocPrint(arena, "Logpoint on line {d}: {s}", .{ line, hover.cutText(bp.log_message, 80) }),
    };
    const state: []const u8 = if (!bp.enabled) ", disabled" else switch (bp.state) {
        .unverified => |why| try std.fmt.allocPrint(arena, ", not bound: {s}", .{why}),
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
    /// A debugger couldn't bind it: outlines.
    pub const unbound: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{withD(disc)} };
    pub const unbound_log: zui.icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{withD(rhombus)} };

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
    return switch (bp.kind()) {
        .logpoint => if (hollow) icons.unbound_log else icons.logpoint,
        .conditional => if (hollow) icons.unbound else icons.conditional,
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

/// Writes the folder's breakpoints when they changed since last written.
pub fn persist(v: *View) void {
    const store = v.recent_store orelse return;
    if (v.project.root.len == 0 or v.breakpoints.generation == v.breakpoints_written) return;
    var out: std.Io.Writer.Allocating = .init(v.editor.gpa);
    defer out.deinit();
    v.breakpoints.write(&out.writer) catch return;
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    store.dir.createDirPath(store.io, "sessions") catch |e| return log.warn("sessions: {t}; breakpoints not kept", .{e});
    session.write(store.dir, store.io, name, out.written()) catch |e| return log.warn("{s}: {t}; breakpoints not kept", .{ name, e });
    v.breakpoints_written = v.breakpoints.generation;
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

/// A click in the gutter's icon column on `line`: toggled.
pub fn clickAt(v: *View, line: usize) !void {
    const path = shownPath(v) orelse return;
    _ = toggle(v, path, @intCast(@min(line, std.math.maxInt(u32)))) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany => v.say(.warning, "At most {d} breakpoints in a file", .{model.max_per_file}),
        error.NotAbsolute => {},
    };
}
