// SPDX-License-Identifier: MIT
//! Debugging (#482's area; E44 #260): breakpoints (#324), so agents and
//! `swala --remote` can set them as F9 and the gutter do (lines are
//! 1-based; an empty path is the shown file), launch configurations
//! started and stopped (#325), and a session driven (#326): continue,
//! pause, steps, restart, the frame shown, variables opened, watches.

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
const runnables = @import("../view/runnables.zig");
const run_file = @import("../view/run_file.zig");
const test_runs = @import("../view/test_runs.zig");
const tasks_view = @import("../view/tasks.zig");
const run_debug = @import("../view/run_debug.zig");
const Session = @import("../debug/Session.zig");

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
        // A condition or log message is code the debugger runs when the
        // person debugs: an agent's only in a trusted folder.
        .who = .trusted_folder,
    },
    .{
        .name = "edit_breakpoint_here",
        .title = "Edit Breakpoint…",
        .description = "Open the Edit Breakpoint dialog on the caret's line: its condition, hit count, log message and whether it's on, filled from the breakpoint there.",
        .run = spec.simple(editHere),
        .who = .person,
        .edits_text = true,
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
        .description = "Start a launch configuration by `name`: the folder's .swala/launch.json (a trusted folder only), or a plugin's default for the shown file's language. None: the only one, else a list to pick from, the one started last first. The person's alone: it runs programs.",
        .args = spec.schema(struct { name: []const u8 = "" }),
        .run = startDebugging,
        // It runs programs (launch.json's, a plugin's adapter): the
        // person's alone, as the terminal is.
        // ponytail: agents debug once a session's program and arguments
        // can be shown to the person to confirm.
        .who = .person,
    },
    .{
        .name = "stop_debugging",
        .title = "Stop Debugging",
        .description = "End the debug session; `terminate` (true by default) ends the program debugged too, when the debugger can.",
        .args = spec.schema(struct { terminate: bool = true }),
        .run = stopDebugging,
        .keys = &.{"shift+f5"},
    },
    .{
        .name = "continue_debugging",
        .title = "Continue",
        .description = "Go on from a pause. With nothing being debugged, at the window, it starts debugging as Start Debugging… does. Answers done (true), or done false and why.",
        .run = stepRun(.@"continue"),
        .key = keyContinue,
        .keys = &.{"f5"},
        .redraw = true,
    },
    .{
        .name = "pause_debugging",
        .title = "Pause",
        .description = "Pause the program being debugged. Answers done (true), or done false and why.",
        .run = stepRun(.pause),
        .key = stepKey(.pause),
        .redraw = true,
    },
    .{
        .name = "step_over",
        .title = "Step Over",
        .description = "Run the paused thread to its next line. Answers done (true), or done false and why.",
        .run = stepRun(.next),
        .key = stepKey(.next),
        .keys = &.{"f10"},
        .repeats = true,
        .redraw = true,
        // While debugging F10 is the debugger's, a menu or field holding
        // the keys too (#485 review); nothing when nothing's debugged.
        .in_fields = true,
    },
    .{
        .name = "step_into",
        .title = "Step Into",
        .description = "Step into the call on the paused line. Answers done (true), or done false and why.",
        .run = stepRun(.stepIn),
        .key = stepKey(.stepIn),
        .keys = &.{"f11"},
        .repeats = true,
        .redraw = true,
    },
    .{
        .name = "step_out",
        .title = "Step Out",
        .description = "Run until the paused function returns. Answers done (true), or done false and why.",
        .run = stepRun(.stepOut),
        .key = stepKey(.stepOut),
        .keys = &.{"shift+f11"},
        .repeats = true,
        .redraw = true,
    },
    .{
        .name = "restart_debugging",
        .title = "Restart Debugging",
        .description = "Start the session again: the debugger's own restart, else stopped and started again.",
        .run = spec.simple(restartDebugging),
        .keys = &.{"ctrl+shift+f5"},
        // It starts programs again: the person's, as start_debugging.
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "run_without_debugging",
        .title = "Run Without Debugging",
        .description = "Run the entry point on the caret's line, else the nearest one above it (a `main` a plugin's runner takes), in a new terminal: with the arguments, environment and folder it was run with last. A trusted folder only.",
        .run = spec.simple(runnables.runAtCaret),
        // It runs the project's code: the person's alone.
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "run_last",
        .title = "Run Last",
        .description = "Run again the entry point run last, the same way.",
        .run = spec.simple(runnables.runLast),
        .keys = &.{"ctrl+f5"},
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "edit_run_configuration",
        .title = "Edit Run Configuration…",
        .description = "Set the arguments, environment and working folder the caret's entry point (else the one run last) runs with, then run it. Kept for this run of swala: the last five.",
        .run = spec.simple(runnables.openEdit),
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "run_task",
        .title = "Run Task…",
        .description = "Pick a task to run in a terminal: the folder's .swala/tasks.json, its package.json scripts, Makefile targets, justfile recipes and build.zig steps.",
        .run = spec.simple(tasks_view.openRunTask),
        .who = .person,
        .redraw = true,
        .opens_palette = true,
    },
    .{
        .name = "run_build_task",
        .title = "Run Build Task",
        .description = "Run the default build task (tasks.json's group build with isDefault), else the only one; else pick one.",
        .run = spec.simple(tasks_view.runBuild),
        .who = .person,
        .keys = &.{"ctrl+shift+b"},
        .redraw = true,
    },
    .{
        .name = "rerun_last_task",
        .title = "Rerun Last Task",
        .description = "Run the task run last again, the same way.",
        .run = spec.simple(tasks_view.rerunLast),
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "terminate_task",
        .title = "Terminate Task",
        .description = "Kill the program the task run last started.",
        .run = spec.simple(tasks_view.terminate),
        .who = .person,
        .over_terminal = true,
        .redraw = true,
    },
    .{
        .name = "rerun_last_test",
        .title = "Rerun Last Test",
        .description = "Run again the test (or the file's tests) run last, the same way.",
        .run = spec.simple(test_runs.rerunLast),
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "rerun_failed_tests",
        .title = "Rerun Failed Tests",
        .description = "Run again the last run's failed test; several, the file's tests when its runner can run them all, else the first of them.",
        .run = spec.simple(test_runs.rerunFailed),
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "run_file",
        .title = "Run File",
        .description = "Run the shown file with its language's command (config.json's runners: python3, node, zig run…) in a terminal tab of its own, saved first (run.save_first); an untitled one through a copy. A trusted folder's only.",
        .run = spec.simple(run_file.runFile),
        .keys = &.{"ctrl+alt+n"},
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "run_selection",
        .title = "Run Selection in REPL",
        .description = "Send the selection, else the caret's line, to the shown file's language's REPL (runners' repl) in a terminal, started the first time.",
        .run = spec.simple(run_file.runSelection),
        .who = .person,
        .redraw = true,
    },
    .{
        .name = "stop_running",
        .title = "Stop Running",
        .description = "Stop what Run File started for the shown file (else the run started last): its process group killed, the terminal kept.",
        .run = spec.simple(run_file.stopRunning),
        .keys = &.{"ctrl+alt+m"},
        .who = .person,
        .redraw = true,
        .over_terminal = true,
    },
    .{
        .name = "toggle_run_and_debug",
        .title = "Toggle Run and Debug",
        .description = "Show the Run and Debug view in the side bar (the call stack, variables, watch expressions, breakpoints), or hide it.",
        .run = spec.simple(toggleView),
        .keys = &.{"ctrl+shift+d"},
        .in_fields = true,
        .redraw = true,
    },
    .{
        .name = "select_frame",
        .title = null,
        .description = "Show frame `index` (from 0, as debug_session lists them) of the paused thread: its file, its scopes and the watches there. `pause` is debug_session's pause serial; another pause's refused. Answers debug_session.",
        .args = spec.schema(struct { pause: u64, index: u32 }),
        .run = selectFrame,
        .action = false,
    },
    .{
        .name = "expand_variable",
        .title = null,
        .description = "Open (`expanded` true, the default) or close variable `node` (an id from debug_session's variables) of pause `pause`: its children asked the first time. Answers debug_session.",
        .args = spec.schema(struct { pause: u64, node: u32, expanded: bool = true }),
        .run = expandVariable,
        .action = false,
    },
    .{
        .name = "add_watch",
        .title = "Add Watch Expression…",
        .description = "Add a watch `expression`, evaluated in the frame shown at each pause, kept for the folder. With none at the window, the Run and Debug view's field takes the keys. Answers the watches.",
        .args = spec.schema(struct { expression: []const u8 = "" }),
        .run = addWatch,
        // The debugger runs it: an agent's only in a trusted folder.
        .who = .trusted_folder,
    },
    .{
        .name = "debug_evaluate",
        .title = "Evaluate in Debug Console…",
        .description = "Evaluate `expression` in the frame shown (none while running), as the Debug Console does: echoed and answered there. Answers the token; the result comes into debug_session's evaluations by it. With none at the window, the console's field takes the keys.",
        .args = spec.schema(struct { expression: []const u8 = "" }),
        .run = debugEvaluate,
        // Code run in the debuggee: an agent's only in a trusted folder.
        .who = .trusted_folder,
    },
    .{
        .name = "toggle_debug_console",
        .title = "Toggle Debug Console",
        .description = "Show the Debug Console in the bottom panel (the program's output and expressions evaluated), its field with the keys, or close the panel when it shows.",
        .run = spec.simple(toggleConsole),
        .keys = &.{"ctrl+shift+y"},
        .in_fields = true,
        // The program may run in a terminal tab: the console a key away.
        .over_terminal = true,
        .redraw = true,
    },
    .{
        .name = "clear_debug_console",
        .title = "Clear Debug Console",
        .description = "Empty the Debug Console.",
        .run = spec.simple(clearConsole),
    },
    .{
        .name = "remove_watch",
        .title = null,
        .description = "Take out watch `index` (from 0). Answers the watches.",
        .args = spec.schema(struct { index: u32 }),
        .run = removeWatch,
        .action = false,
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
        .description = "The debug session as JSON: state (idle, starting, configuring, running, stopped, ending), name, type, stopped (reason, description, thread_id) while stopped, exit_code once told, why when it ended badly; while paused, pause: its serial, threads, frames (id, name, path, line, column), the frame shown, variables loaded (node, name, value, type, expandable, expanded, children) and watches (expression, node or why); evaluations: the last console evaluations (token, expression, result or why, type, expandable).",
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

fn stepRun(comptime kind: Session.Step) spec.Run {
    return &struct {
        fn run(v: *View, c: Call) Error!?[]const u8 {
            if (c.args.count() != 0) return error.BadArguments;
            // Starting from idle is the key's alone (`keyContinue`): a
            // remote client names the local author too, and starting
            // runs programs (`start_debugging` is `.person`). Answered in
            // JSON for every author; the palette says a refusal's why.
            const d = v.debugging orelse return try refusal(c, "Nothing is being debugged");
            d.session.step(kind) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.NotStopped => try refusal(c, if (d.session.state == .idle) "Nothing is being debugged" else "It isn't paused"),
                error.NotRunning => try refusal(c, if (d.session.state == .idle) "Nothing is being debugged" else "It isn't running"),
                error.Busy => try refusal(c, "A step is waiting for the debugger"),
                error.TooMany => try refusal(c, "The debugger has too many requests waiting"),
            };
            return "{\"done\":true}";
        }
    }.run;
}

fn refusal(c: Call, why: []const u8) Error!?[]const u8 {
    return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .done = false, .why = why }, .{})});
}

fn stepKey(comptime kind: Session.Step) spec.Key {
    return &struct {
        fn key(v: *View, _: []const u8) Error!void {
            // Nothing debugged: nothing (F10 is the menu bar's then).
            const d = v.debugging orelse return;
            if (d.session.state == .idle) return;
            try debugging.step(v, kind);
        }
    }.key;
}

fn keyContinue(v: *View, _: []const u8) Error!void {
    if (v.debugging == null or v.debugging.?.session.state == .idle) return debugging.request(v, "");
    try debugging.step(v, .@"continue");
}

fn restartDebugging(v: *View) Error!void {
    try debugging.restart(v);
}

fn toggleView(v: *View) Error!void {
    run_debug.toggle(v);
}

fn pauseOf(v: *View, c: Call) Error!*Session.Pause {
    const d = v.debugging orelse return error.BadArguments;
    const p = d.session.paused() orelse return error.BadArguments;
    const serial = c.args.get("pause") orelse return error.BadArguments;
    if (serial != .integer or serial.integer != p.serial) return error.BadArguments;
    return p;
}

fn index(c: Call, key: []const u8) Error!u32 {
    const x = c.args.get(key) orelse return error.BadArguments;
    if (x != .integer or x.integer < 0 or x.integer > std.math.maxInt(u32)) return error.BadArguments;
    return @intCast(x.integer);
}

fn selectFrame(v: *View, c: Call) Error!?[]const u8 {
    _ = try pauseOf(v, c);
    const d = v.debugging.?;
    d.session.selectFrame(try index(c, "index")) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooMuch => try refusal(c, "This pause holds too much: step to see another frame"),
        else => error.BadArguments,
    };
    // The person's view follows; an agent's carets aren't moved.
    if (c.author == Buffer.local) try debugging.showSelected(v);
    return try d.session.json(c.arena);
}

fn expandVariable(v: *View, c: Call) Error!?[]const u8 {
    _ = try pauseOf(v, c);
    const d = v.debugging.?;
    var open = true;
    if (c.args.get("expanded")) |x| {
        if (x != .bool) return error.BadArguments;
        open = x.bool;
    }
    d.session.expand(try index(c, "node"), open) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadArguments,
    };
    return try d.session.json(c.arena);
}

fn addWatch(v: *View, c: Call) Error!?[]const u8 {
    var e: []const u8 = "";
    if (c.args.get("expression")) |x| {
        if (x != .string) return error.BadArguments;
        e = std.mem.trim(u8, x.string, " \t");
    }
    if (e.len == 0) {
        if (c.author != Buffer.local) return error.BadArguments;
        run_debug.show(v);
        (try debugging.of(v)).view.focus_field = true;
        return null;
    }
    if (e.len > Session.max_watch or !std.unicode.utf8ValidateSlice(e)) return error.BadArguments;
    try run_debug.addWatch(v, e);
    return try run_debug.watchesJson(v, c.arena);
}

fn debugEvaluate(v: *View, c: Call) Error!?[]const u8 {
    var e: []const u8 = "";
    if (c.args.get("expression")) |x| {
        if (x != .string) return error.BadArguments;
        e = std.mem.trim(u8, x.string, " \t\r\n");
    }
    const d = try debugging.of(v);
    if (e.len == 0) {
        if (c.author != Buffer.local) return error.BadArguments;
        d.console_listed = true;
        v.problems.showConsole();
        d.focus_field = true;
        // The selection or the expression at the caret, ready to evaluate
        // (the keyboard's way to what the pointer's rest shows).
        if (d.field.items.len == 0) try debugging.fillFromCaret(v, d);
        return null;
    }
    if (!std.unicode.utf8ValidateSlice(e)) return error.BadArguments;
    const token = d.session.evaluate(e, .repl) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotRunning => try refusal(c, "Nothing is being debugged"),
        error.TooLong => try refusal(c, "The expression is too long"),
        error.TooMany => try refusal(c, "The debugger has too many requests waiting"),
        error.Unsupported => unreachable,
    };
    return try std.fmt.allocPrint(c.arena, "{{\"token\":{d}}}", .{token});
}

fn toggleConsole(v: *View) Error!void {
    (try debugging.of(v)).console_listed = true;
    @import("../view/dock.zig").toggle(v, .debug_console);
}

fn clearConsole(v: *View) Error!void {
    const d = v.debugging orelse return;
    d.console.clear(Session.console_channel);
}

fn removeWatch(v: *View, c: Call) Error!?[]const u8 {
    try run_debug.removeWatch(v, try index(c, "index"));
    return try run_debug.watchesJson(v, c.arena);
}

fn editHere(v: *View) Error!void {
    try @import("../view/edit_breakpoint.zig").openHere(v);
}

fn openLaunchJson(v: *View) Error!void {
    try debugging.openLaunchJson(v);
}

fn startDebugging(v: *View, c: Call) Error!?[]const u8 {
    var name: []const u8 = "";
    if (c.args.get("name")) |n| {
        if (n != .string) return error.BadArguments;
        name = n.string;
    }
    try debugging.request(v, name);
    return null;
}

fn stopDebugging(v: *View, c: Call) Error!?[]const u8 {
    var terminate = true;
    if (c.args.get("terminate")) |t| {
        if (t != .bool) return error.BadArguments;
        terminate = t.bool;
    }
    const d = v.debugging orelse return nothing(v, c);
    if (d.session.state == .idle) return nothing(v, c);
    d.restart_after = false; // a Stop wins over a restart under way
    try d.session.stop(terminate);
    return null;
}

fn nothing(v: *View, c: Call) ?[]const u8 {
    if (c.author == Buffer.local) v.say(.info, "Nothing is being debugged", .{});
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
