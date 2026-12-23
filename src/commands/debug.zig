// SPDX-License-Identifier: MIT
//! Debugging (#482's area; E44 #260): breakpoints (#324), so agents and
//! `swala --remote` can set them as F9 and the gutter do. Lines are
//! 1-based; an empty path is the shown file.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const bp_view = @import("../view/breakpoints.zig");
const model = @import("../breakpoints.zig");

pub const commands = [_]Spec{
    .{
        .name = "toggle_breakpoint",
        .title = "Toggle Breakpoint",
        .description = "Set a breakpoint on a line, or take out the one there: `path` (absolute; empty: the shown file) and `line` (from 1; 0 or none: each caret's line). Answers each line and whether one is there now.",
        .args = spec.schema(struct { path: []const u8 = "", line: u32 = 0 }),
        .run = toggle,
        .key = keyToggle,
        .keys = &.{"f9"},
        .edits_text = true,
        .redraw = true,
    },
    .{
        .name = "edit_breakpoint",
        .title = null,
        .description = "Set a breakpoint's `condition`, `hit_condition`, `log_message` or `enabled` (only those given change), on `line` (from 1) of `path` (absolute; empty: the shown file), added when none is there. Answers it as `list_breakpoints` does.",
        .args = spec.schema(struct { path: []const u8 = "", line: u32, condition: []const u8 = "", hit_condition: []const u8 = "", log_message: []const u8 = "", enabled: bool = true }),
        .run = edit,
        .action = false,
    },
    .{
        .name = "remove_all_breakpoints",
        .title = "Remove All Breakpoints",
        .description = "Take out every breakpoint, in every file.",
        .run = spec.simple(removeAll),
    },
    .{
        .name = "list_breakpoints",
        .title = null,
        .description = "Every breakpoint as JSON: id, path, line (from 1), enabled, condition, hit_condition, log_message, state (none, verified, unverified) and why when unverified.",
        .run = list,
        .action = false,
    },
};

fn keyToggle(v: *View, _: []const u8) Error!void {
    try bp_view.toggleAtCarets(v);
}

fn removeAll(v: *View) Error!void {
    v.breakpoints.removeAll();
}

/// `path` (or the shown file's) and `line` (from 1, 0 none) from the
/// arguments.
fn where(v: *View, c: Call) Error!struct { path: []const u8, line: ?u32 } {
    var path: []const u8 = "";
    var line: ?u32 = null;
    var it = c.args.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (std.mem.eql(u8, k, "path")) {
            if (val != .string) return error.BadArguments;
            path = val.string;
        } else if (std.mem.eql(u8, k, "line")) {
            if (val != .integer or val.integer < 0 or val.integer > std.math.maxInt(u32)) return error.BadArguments;
            if (val.integer > 0) line = @intCast(val.integer - 1);
        }
    }
    if (path.len == 0) path = bp_view.shownPath(v) orelse return error.BadArguments;
    if (!std.fs.path.isAbsolute(path)) return error.BadArguments;
    return .{ .path = path, .line = line };
}

fn toggle(v: *View, c: Call) Error!?[]const u8 {
    var it = c.args.iterator();
    while (it.next()) |e| if (!std.mem.eql(u8, e.key_ptr.*, "path") and !std.mem.eql(u8, e.key_ptr.*, "line")) return error.BadArguments;
    const w = try where(v, c);
    const Out = struct { path: []const u8, line: u32, on: bool };
    var out: std.ArrayList(Out) = .empty;
    if (w.line) |line| {
        try out.append(c.arena, .{ .path = w.path, .line = line + 1, .on = try toggleOne(v, w.path, line) });
    } else {
        // Each caret's line, in the shown file.
        const shown = bp_view.shownPath(v) orelse return error.BadArguments;
        if (!std.mem.eql(u8, shown, w.path)) return error.BadArguments;
        const b = &v.editor.buffer;
        const sel = try v.editor.selectionsOf(c.author);
        for (0..sel.list.items.len) |i| {
            const line: u32 = @intCast(@min(b.text.lineOf(sel.caret(b, i)) orelse 0, std.math.maxInt(u32)));
            const seen = for (out.items) |o| {
                if (o.line == line + 1) break true;
            } else false;
            if (!seen) try out.append(c.arena, .{ .path = w.path, .line = line + 1, .on = try toggleOne(v, w.path, line) });
        }
    }
    return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .breakpoints = out.items }, .{})});
}

fn toggleOne(v: *View, path: []const u8, line: u32) Error!bool {
    return bp_view.toggle(v, path, line) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooMany, error.NotAbsolute => error.BadArguments,
    };
}

fn edit(v: *View, c: Call) Error!?[]const u8 {
    const w = try where(v, c);
    const line = w.line orelse return error.BadArguments;
    var fields: model.Fields = .{};
    var it = c.args.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (std.mem.eql(u8, k, "path") or std.mem.eql(u8, k, "line")) continue;
        if (std.mem.eql(u8, k, "enabled")) {
            if (val != .bool) return error.BadArguments;
            fields.enabled = val.bool;
            continue;
        }
        if (val != .string) return error.BadArguments;
        if (std.mem.eql(u8, k, "condition")) fields.condition = val.string else if (std.mem.eql(u8, k, "hit_condition")) fields.hit_condition = val.string else if (std.mem.eql(u8, k, "log_message")) fields.log_message = val.string else return error.BadArguments;
    }
    _ = bp_view.edit(v, w.path, line, fields) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany, error.NotAbsolute => return error.BadArguments,
    };
    return try one(v, c.arena, w.path, line);
}

/// The breakpoint on `line` of `path`, as `list_breakpoints` says it.
fn one(v: *View, arena: std.mem.Allocator, path: []const u8, line: u32) Error!?[]const u8 {
    const all = try v.breakpoints.listJson(arena);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, all, .{}) catch return error.OutOfMemory;
    for (parsed.array.items) |item| {
        const o = item.object;
        if (std.mem.eql(u8, o.get("path").?.string, path) and o.get("line").?.integer == line + 1)
            return try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(item, .{})});
    }
    return null;
}

fn list(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try v.breakpoints.listJson(c.arena);
}
