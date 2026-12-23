// SPDX-License-Identifier: MIT
//! Debugging (#482's area; E44 #260): breakpoints (#324), so agents and
//! `swala --remote` can set them as F9 and the gutter do (lines are
//! 1-based; an empty path is the shown file), and launch configurations
//! started and stopped (#325).

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const bp_view = @import("../view/breakpoints.zig");
const model = @import("../breakpoints.zig");
const debugging = @import("../view/debugging.zig");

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
    .{
        .name = "start_debugging",
        .title = "Start Debugging…",
        .description = "Start a launch configuration by `name`: the folder's .swala/launch.json (a trusted folder only), or a plugin's default for the shown file's language. None: the one started last, else the only one, else (at the window) a list to pick from. Answers the session as debug_session does, or why it didn't start.",
        .args = spec.schema(struct { name: []const u8 = "" }),
        .run = startDebugging,
        .who = .trusted_folder,
    },
    .{
        .name = "stop_debugging",
        .title = "Stop Debugging",
        .description = "End the debug session; `terminate` (true by default) ends the program debugged too, when the debugger can.",
        .args = spec.schema(struct { terminate: bool = true }),
        .run = stopDebugging,
    },
    .{
        .name = "list_launch_configurations",
        .title = null,
        .description = "The launch configurations offered as JSON: name, type, request (launch, attach), source (folder, plugin), plugin, gated (true: waits for the folder to be trusted), and why the folder's launch.json was refused when it was.",
        .run = listConfigurations,
        .action = false,
    },
    .{
        .name = "debug_session",
        .title = null,
        .description = "The debug session as JSON: state (idle, starting, configuring, running, stopped, ending), name, type, stopped (reason, description, thread_id) while stopped, exit_code once told, why when it ended badly.",
        .run = session,
        .action = false,
    },
    .{
        .name = "open_launch_json",
        .title = "Open launch.json",
        .description = "Open the folder's .swala/launch.json, made with no configurations first when there's none.",
        .run = spec.simple(openLaunchJson),
    },
};

fn openLaunchJson(v: *View) Error!void {
    try debugging.openLaunchJson(v);
}

fn startDebugging(v: *View, c: Call) Error!?[]const u8 {
    var name: []const u8 = "";
    if (c.args.get("name")) |n| {
        if (n != .string) return error.BadArguments;
        name = n.string;
    }
    // The window: picked in the palette when there's a choice, said.
    if (c.author == Buffer.local) {
        try debugging.request(v, name);
        return null;
    }
    const got = try debugging.offered(v, c.arena);
    const d = try debugging.of(v);
    const want = if (name.len > 0) name else d.last.items;
    const chosen = for (got.list) |x| {
        if (want.len > 0 and std.mem.eql(u8, x.name, want)) break x;
    } else if (name.len == 0 and got.list.len == 1) got.list[0] else return error.BadArguments;
    if (try debugging.start(v, c.arena, chosen)) |why|
        return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .started = false, .why = why }, .{})});
    return try d.session.json(c.arena);
}

fn stopDebugging(v: *View, c: Call) Error!?[]const u8 {
    var terminate = true;
    if (c.args.get("terminate")) |t| {
        if (t != .bool) return error.BadArguments;
        terminate = t.bool;
    }
    const d = v.debugging orelse return null;
    try d.session.stop(terminate);
    return null;
}

fn listConfigurations(v: *View, c: Call) Error!?[]const u8 {
    const got = try debugging.offered(v, c.arena);
    const Out = struct { name: []const u8, type: []const u8, request: []const u8, source: []const u8, plugin: []const u8, gated: bool };
    const out = try c.arena.alloc(Out, got.list.len);
    for (got.list, out) |x, *o| o.* = .{ .name = x.name, .type = x.type, .request = @tagName(x.request), .source = @tagName(x.source), .plugin = x.plugin, .gated = debugging.gated(v, x) };
    return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .configurations = out, .why = got.why }, .{})});
}

fn session(v: *View, c: Call) Error!?[]const u8 {
    const d = try debugging.of(v);
    return try d.session.json(c.arena);
}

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
    if (line) |l| if (bp_view.openBuffer(v, path)) |o| {
        if (o.b.text.lineCount()) |n| if (l >= n) return error.BadArguments;
    };
    return .{ .path = path, .line = line };
}

fn toggle(v: *View, c: Call) Error!?[]const u8 {
    var it = c.args.iterator();
    while (it.next()) |e| if (!std.mem.eql(u8, e.key_ptr.*, "path") and !std.mem.eql(u8, e.key_ptr.*, "line")) return error.BadArguments;
    const w = try where(v, c);
    const Out = struct { path: []const u8, line: u32, on: bool };
    var out: std.ArrayList(Out) = .empty;
    const at: []const u32 = if (w.line) |line| &.{line} else at: {
        // Each caret's line, in the shown file.
        const shown = bp_view.shownPath(v) orelse return error.BadArguments;
        if (!std.mem.eql(u8, shown, w.path)) return error.BadArguments;
        break :at bp_view.caretLines(v, c.arena, c.author) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotCounted => return error.BadArguments,
        };
    };
    // All or nothing: past the limits, refused before any changes.
    _ = bp_view.toggleLines(v, c.arena, w.path, at) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany, error.NotAbsolute => return error.BadArguments,
    };
    for (at) |l| try out.append(c.arena, .{ .path = w.path, .line = l + 1, .on = v.breakpoints.at(w.path, l) != null });
    return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .breakpoints = out.items }, .{})});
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
    const bp = v.breakpoints.at(path, line) orelse return null;
    return try model.json(arena, path, bp);
}

fn list(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try v.breakpoints.listJson(c.arena);
}
