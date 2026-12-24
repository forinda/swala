// SPDX-License-Identifier: MIT

//! The Edit Breakpoint dialog (#326, from #324; E44 #260): a
//! breakpoint's condition, hit count and log message, and whether it's
//! on, for the person (agents have `edit_breakpoint`). Opened on the
//! caret's line (`edit_breakpoint_here`, Run › Edit Breakpoint…) or on a
//! breakpoint row of the Run and Debug view (F2), filled from the
//! breakpoint there; nothing is added before Save. An empty field clears
//! its value; Remove takes the breakpoint out; Escape and Cancel change
//! nothing. Each field holds at most `breakpoints.max_text` bytes.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const bp_view = @import("breakpoints.zig");
const model = @import("../breakpoints.zig");

pub const State = struct {
    open: bool = false,
    path: std.ArrayList(u8) = .empty,
    line: u32 = 0,
    condition: std.ArrayList(u8) = .empty,
    hit: std.ArrayList(u8) = .empty,
    log: std.ArrayList(u8) = .empty,
    enabled: bool = true,
    /// One is there now: Remove offered.
    exists: bool = false,
    /// That one's id: found again where edits moved it.
    id: u32 = 0,
    focus: bool = false,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.path.deinit(gpa);
        s.condition.deinit(gpa);
        s.hit.deinit(gpa);
        s.log.deinit(gpa);
    }
};

fn fill(gpa: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    list.clearRetainingCapacity();
    try list.appendSlice(gpa, text);
}

/// Opens the dialog on `line` (from 0) of `path`.
pub fn openOn(v: *View, path: []const u8, line: u32) error{OutOfMemory}!void {
    const s = &(try @import("debugging.zig").of(v)).edit;
    const gpa = v.editor.gpa;
    try fill(gpa, &s.path, path);
    s.line = line;
    const bp = v.breakpoints.at(path, line);
    try fill(gpa, &s.condition, if (bp) |b| b.condition else "");
    try fill(gpa, &s.hit, if (bp) |b| b.hit_condition else "");
    try fill(gpa, &s.log, if (bp) |b| b.log_message else "");
    s.enabled = if (bp) |b| b.enabled else true;
    s.exists = bp != null;
    s.id = if (bp) |b| b.id else 0;
    s.open = true;
    s.focus = true;
}

/// `edit_breakpoint_here`: the dialog on the first caret's line.
pub fn openHere(v: *View) !void {
    const path = bp_view.shownPath(v) orelse return v.say(.info, "Save the file first to set a breakpoint", .{});
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const lines = bp_view.caretLines(v, arena.allocator(), Buffer.local) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotCounted => return v.say(.info, "Its lines are still being counted: try again in a moment", .{}),
    };
    if (lines.len == 0) return;
    try openOn(v, path, lines[0]);
}

/// The dialog, while open.
pub fn dialog(v: *View, f: *zui.Ui.Frame) !void {
    const d = v.debugging orelse return;
    const s = &d.edit;
    if (!s.open) return;
    const gpa = v.editor.gpa;
    const sc = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * sc);
    const pad = @round(f.theme.spacing.lg * sc);
    const w = @min(f.width, 480 * sc);
    const h = 2 * pad + ctrl + 4 * (ctrl + gap) + pad;
    const title = try std.fmt.allocPrint(f.arena, "Edit Breakpoint on Line {d}", .{s.line + 1});
    const dlg = try zui.widgets.beginDialog(f, @src(), &s.open, w, h, .{ .title = title }) orelse return;
    const r = dlg.rect;
    var y = r.y;
    const cond = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.condition, .{ .label = "Condition", .placeholder = "Condition: stop when it's true", .max_len = model.max_text });
    if (s.focus) {
        f.focus(cond.id);
        s.focus = false;
    }
    y += ctrl + gap;
    const hit = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.hit, .{ .label = "Hit count", .placeholder = "Hit count: stop after this many hits", .max_len = model.max_text });
    y += ctrl + gap;
    const logm = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.log, .{ .label = "Log message", .placeholder = "Log message: say this and go on ({x} for values)", .max_len = model.max_text });
    y += ctrl + gap;
    _ = try zui.widgets.checkbox(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, "Enabled", &s.enabled, .{});
    const bw = @min(110 * sc, @max(0, (r.w - 2 * gap) / 3));
    const by = r.y + r.h - ctrl;
    const remove = s.exists and try zui.widgets.button(f, @src(), .{ .x = r.x, .y = by, .w = bw, .h = ctrl }, "Remove", .{});
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = by, .w = bw, .h = ctrl }, "Cancel", .{});
    const save = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = by, .w = bw, .h = ctrl }, "Save", .{ .kind = .primary }) or cond.submitted or hit.submitted or logm.submitted;
    if (remove or cancel or save) s.open = false;
    try dlg.end();
    if (!remove and !save) return;
    // The one opened on, wherever edits (anyone's) moved it since.
    if (s.exists) {
        try bp_view.syncAll(v);
        s.line = for (v.breakpoints.of(s.path.items)) |bp| {
            if (bp.id == s.id) break bp.line;
        } else return v.say(.info, "That breakpoint was removed meanwhile: nothing changed", .{});
    }
    if (remove) {
        _ = try bp_view.toggle(v, s.path.items, s.line);
        return v.say(.info, "Removed the breakpoint on line {d}", .{s.line + 1});
    }
    const got = bp_view.edit(v, s.path.items, s.line, .{ .condition = s.condition.items, .hit_condition = s.hit.items, .log_message = s.log.items, .enabled = s.enabled }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany => return v.say(.warning, "At most {d} breakpoints in a file", .{model.max_per_file}),
        error.NotAbsolute => return,
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    v.say(.info, "{s}", .{try bp_view.label(arena.allocator(), got, null)});
}
