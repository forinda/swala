// SPDX-License-Identifier: MIT

//! The window's side of debugging (#325, E44 #260): the configurations
//! offered (the folder's `.swala/launch.json`, then plugins' defaults for
//! the shown file's language), picked in the palette's `.launch` mode or
//! by name; one resolved and started as a `debug/Session.zig`, polled each
//! frame, what happens said in the window ("Debugging Run tests", "Paused
//! on line 12 of main.zig: breakpoint", "Debugging Run tests ended (exit
//! 3)"). #326: a stop shows its frame's file with the caret on its line,
//! the line highlighted (decorations' `debug` source, its message read
//! with the caret there) until it goes on; `step`, `restart` (the
//! adapter's, else stopped and started again); the Run and Debug view is
//! `run_debug.zig`.
// ponytail: an adapter not installed says its install_hint; offering its
// download once the download bar takes adapters as well as servers.
// ponytail: `${selectedText}` is the first selection's text only, at most
// `max_selected`.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const launch = @import("../debug/launch.zig");
const Session = @import("../debug/Session.zig");
const dap = @import("../dap/Client.zig");
const tool_path = @import("../tool_path.zig");
const bp_view = @import("breakpoints.zig");
const position = @import("../lsp/position.zig");
const log = std.log.scoped(.debug);
const Output = @import("../output.zig").Output;
const Profile = @import("../config.zig").Profile;

/// `${selectedText}` at most.
pub const max_selected = 4096;

fn selected(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const b = &v.editor.buffer;
    const sel = try v.editor.selectionsOf(Buffer.local);
    if (sel.list.items.len == 0) return "";
    const from, const to = sel.range(b, 0);
    if (to - from > max_selected) return "";
    return b.text.copy(from, try arena.alloc(u8, to - from));
}

/// What the view keeps for debugging, made on first use.
pub const Debugging = struct {
    session: Session,
    /// The palette's rows, read when it opened.
    rows_arena: std.heap.ArenaAllocator,
    rows: []const launch.Configuration = &.{},
    /// The configuration started last this run.
    last: std.ArrayList(u8) = .empty,
    /// How the adapter's program is chosen; lives while it starts.
    tool: tool_path.Tool = .{},
    /// Tests: adapters started here instead of the servers' spawner.
    launcher: ?dap.Launch = null,
    /// The file whose line is highlighted as paused ("": none), the
    /// line (from 0) and why.
    paused_path: std.ArrayList(u8) = .empty,
    paused_line: u32 = 0,
    /// Stopped to start again (the adapter has no `restart`), in the
    /// folder `restart_root` (another stop or a folder switch clears it).
    restart_after: bool = false,
    restart_root: std.ArrayList(u8) = .empty,
    /// The Run and Debug view's own (#326).
    view: @import("run_debug.zig").State = .{},
    /// The Edit Breakpoint dialog (#326).
    edit: @import("edit_breakpoint.zig").State = .{},
    /// The Debug Console (#327): its transcript (the session writes it),
    /// the field's text, what was typed before (newest last, at most
    /// `max_history`, this run only) and where Up/Down are in it.
    console: Output,
    field: std.ArrayList(u8) = .empty,
    history: std.ArrayList([]u8) = .empty,
    history_at: ?usize = null,
    /// The field takes the keys next frame.
    focus_field: bool = false,
    /// A session started this run: the console's tab is listed.
    console_listed: bool = false,
    /// The value under the pointer while paused (#327): the expression
    /// asked (token), and its answer once come.
    hover: Hover = .{},

    fn deinit(d: *Debugging, gpa: std.mem.Allocator) void {
        d.console.deinit();
        d.field.deinit(gpa);
        for (d.history.items) |x| gpa.free(x);
        d.history.deinit(gpa);
        d.hover.expression.deinit(gpa);
        d.hover.text.deinit(gpa);
        d.session.deinit();
        d.rows_arena.deinit();
        d.last.deinit(gpa);
        d.paused_path.deinit(gpa);
        d.restart_root.deinit(gpa);
        d.view.deinit(gpa);
        d.edit.deinit(gpa);
    }
};

/// The Debug Console's history's length (#327).
// ponytail: in memory, not kept between runs (the session file could
// hold it, as watches).
pub const max_history = 100;

pub const Hover = struct {
    token: u64 = 0,
    /// The pause and frame it was asked in.
    serial: u64 = 0,
    epoch: u64 = 0,
    /// The expression asked and where it is in the text.
    expression: std.ArrayList(u8) = .empty,
    from: usize = 0,
    to: usize = 0,
    /// Its answer ("a.b: i32 = 3"), once come; `failed`: none to show.
    text: std.ArrayList(u8) = .empty,
    come: bool = false,
    failed: bool = false,
    /// Where the pointer rests (offset) and since when.
    rest_at: ?usize = null,
    rest_since: i64 = 0,
    /// The buffer's `changes` when asked: an edit since drops the value
    /// (its offsets no longer name the text).
    changes: usize = 0,
    /// The document it's about: another shown drops it.
    doc: usize = 0,
    /// A key or typing hid it, until the pointer moves (WCAG 1.4.13).
    hushed: bool = false,
    rest_point: ?zui.Event.Point = null,
};

/// The view's debugging state, made on first use.
pub fn of(v: *View) error{OutOfMemory}!*Debugging {
    if (v.debugging) |d| return d;
    const gpa = v.editor.gpa;
    const d = try gpa.create(Debugging);
    d.* = .{ .session = .init(gpa), .rows_arena = .init(gpa), .console = .init(gpa) };
    d.session.console = &d.console;
    v.debugging = d;
    return d;
}

/// Frees it, ending a session on (its adapter killed).
pub fn deinit(v: *View) void {
    const d = v.debugging orelse return;
    d.deinit(v.editor.gpa);
    v.editor.gpa.destroy(d);
    v.debugging = null;
}

/// What can be started now, and why the folder's launch.json gave none
/// when it's broken.
pub fn offered(v: *View, arena: std.mem.Allocator) error{OutOfMemory}!struct { list: []const launch.Configuration, why: []const u8 } {
    var folder: launch.Parsed = .{};
    if (v.hasProject()) if (v.files) |fs| {
        if (try launch.read(arena, fs.io, v.project.root)) |p| folder = p;
    };
    const enabled = if (v.files) |fs| fs.config.enabled else &.{};
    return .{ .list = try launch.offered(arena, folder.list, enabled, shownLanguage(v)), .why = folder.why };
}

fn shownLanguage(v: *View) ?[]const u8 {
    const doc = v.document orelse return null;
    const fs = v.files orelse return null;
    for (fs.list.items) |o| if (&o.doc == doc) return o.languageName();
    return null;
}

/// Whether `c` waits for the folder to be trusted.
pub fn gated(v: *const View, c: launch.Configuration) bool {
    return c.source == .folder and !v.trust.trusts(v.project.root);
}

/// Starts `c`; null when it started, else why not, in words (in `arena`).
pub fn start(v: *View, arena: std.mem.Allocator, c: launch.Configuration) error{OutOfMemory}!?[]const u8 {
    // #615, #679: Linux and Windows only, as the language servers.
    if (!@import("../lsp/Servers.zig").here) return "Debugging isn't " ++ @import("../lsp/Servers.zig").not_here ++ " yet";
    const d = try of(v);
    if (d.session.state != .idle) return try busy(arena, d);
    const fs = v.files;
    var map = if (fs) |x| if (x.env) |e| try e.merged(arena, v.project.root, x.config.env) else try @import("fetching.zig").fallbackEnv(arena) else try @import("fetching.zig").fallbackEnv(arena);
    const b = &v.editor.buffer;
    const line: u32 = if (b.text.linesKnown()) l: {
        const sel = try v.editor.selectionsOf(Buffer.local);
        break :l @intCast(@min((b.text.lineOf(sel.caret(b, 0)) orelse 0) + 1, std.math.maxInt(u32)));
    } else 1;
    const vars: launch.Vars = .{ .root = if (v.hasProject()) v.project.root else null, .file = bp_view.shownPath(v), .line = line, .selected = try selected(v, arena) };
    const enabled = if (fs) |x| x.config.enabled else &.{};
    var why: []const u8 = "";
    const r = launch.resolve(arena, c, enabled, &map, vars, !gated(v, c), &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return why,
    };
    const argv: []const []const u8 = if (r.debugger) |dbg| dbg.command else &.{};
    var launcher: dap.Launch = d.launcher orelse if (v.servers) |s| s.launch else return "Debuggers can't be started here";
    d.tool = .{};
    if (r.debugger) |dbg| if (argv.len > 0 and std.fs.path.isAbsolute(argv[0])) {
        // The plugin's own copy: PATH's program wins over it; a Node
        // program run by the Node servers use.
        d.tool.bundled = true;
        if (dbg.runtime == .node) if (v.servers) |s| {
            d.tool.node = s.nodePath();
        };
    };
    launcher.tool = &d.tool;
    d.session.start(launcher, argv, r, c.name, c.type) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => try busy(arena, d),
        error.NotFound, error.NotThere => if (r.debugger.?.install_hint.len > 0)
            try std.fmt.allocPrint(arena, "{s} isn't installed: {s}", .{ std.fs.path.basename(argv[0]), r.debugger.?.install_hint })
        else
            try std.fmt.allocPrint(arena, "{s} isn't installed", .{std.fs.path.basename(argv[0])}),
        error.Failed => try std.fmt.allocPrint(arena, "{s} couldn't be started", .{if (argv.len > 0) std.fs.path.basename(argv[0]) else c.type}),
        error.Refused => try std.fmt.allocPrint(arena, "Nothing listens on port {d}", .{r.port orelse 0}),
    };
    d.last.clearRetainingCapacity();
    try d.last.appendSlice(v.editor.gpa, c.name);
    return null;
}

fn busy(arena: std.mem.Allocator, d: *const Debugging) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is being debugged: stop it first (Stop Debugging)", .{d.session.name});
}

/// `start_debugging`: `name`'s configuration, else the only one, else
/// the palette to pick from, the one started last highlighted first. A
/// launch.json that can't be read is said, and nothing started.
pub fn request(v: *View, name: []const u8) error{OutOfMemory}!void {
    // #615: before "nothing to debug", which reads as if a configuration would do.
    if (!@import("../lsp/Servers.zig").here) return v.say(.info, "Debugging isn't " ++ @import("../lsp/Servers.zig").not_here ++ " yet.", .{});
    const d = try of(v);
    _ = d.rows_arena.reset(.retain_capacity);
    const a = d.rows_arena.allocator();
    const got = try offered(v, a);
    d.rows = got.list;
    // The folder's file broken: said, and plugins' defaults still offered
    // (a repository's file can't take them away), in the list so the
    // warning stays to be read.
    if (got.why.len > 0 and name.len == 0) {
        v.say(.warning, "{s}", .{got.why});
        if (got.list.len > 0) try v.openPalette(.launch);
        return;
    }
    if (name.len > 0) {
        for (got.list) |c| if (std.mem.eql(u8, c.name, name)) return startSaid(v, c);
        return v.say(.info, "No launch configuration named {s}", .{name});
    }
    switch (got.list.len) {
        0 => v.say(.info, "Nothing to debug: add a configuration to .swala/launch.json (Open launch.json), or a plugin's debugger for this file's language", .{}),
        1 => try startSaid(v, got.list[0]),
        else => try v.openPalette(.launch),
    }
}

fn startSaid(v: *View, c: launch.Configuration) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    if (try start(v, arena.allocator(), c)) |why| v.say(.warning, "Couldn't start {s}: {s}", .{ c.name, why }) else v.say(.info, "Starting {s}", .{c.name});
}

/// The palette in `.launch` mode: the configurations offered.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    const d = try of(v);
    const items = try f.arena.alloc(zui.widgets.PaletteItem, d.rows.len);
    for (d.rows, items) |c, *it| it.* = .{
        .label = c.name,
        .detail = if (gated(v, c))
            try std.fmt.allocPrint(f.arena, "{s} · .swala/launch.json · Needs a trusted folder", .{c.type})
        else if (c.source == .folder)
            try std.fmt.allocPrint(f.arena, "{s} · .swala/launch.json", .{c.type})
        else
            try std.fmt.allocPrint(f.arena, "{s} · {s}", .{ c.type, c.plugin }),
    };
    const last: ?usize = for (d.rows, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, d.last.items)) break i;
    } else null;
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "Launch configuration", .placeholder = "Start debugging", .return_focus = v.palette_return, .initial = last }) orelse return;
    try startSaid(v, d.rows[chosen]);
}

/// Each frame, before the view: the session's news said.
pub fn poll(v: *View, f: *zui.Ui.Frame) !void {
    const d = v.debugging orelse return;
    // A program asked for whose request is gone runs nothing (#327 review).
    // Ending (terminated, stopped) counts as gone.
    defer v.terminals.keepRun(.debugger, if (d.session.state == .ending) null else if (d.session.run_waiting) |r| r.token else null);
    if (d.session.state == .idle) return;
    // The terminal's answer to a program asked for (#327).
    if (v.terminals.takeRun(.debugger)) |ran| {
        if (ran.pid) |pid| try d.session.answerRun(ran.token, .{ .pid = pid }) else {
            try d.session.answerRun(ran.token, .{ .failed = ran.why });
            v.say(.warning, "The debugger's program didn't start: {s}", .{ran.why});
        }
    }
    const said = try d.session.poll(f.arena, f.time_ms, &v.breakpoints, v.output, .{ .ctx = v, .call = modifiedAt });
    for (said) |s| switch (s) {
        .started => {
            d.console_listed = true;
            v.say(.info, "Debugging {s}", .{d.session.name});
            // The view shown at the first start of a run (as VS Code's
            // openOnFirstSessionStart).
            if (!v.debug_opened) {
                v.debug_opened = true;
                @import("run_debug.zig").show(v);
            }
        },
        // Said once its frame is known (`show`, `no_source`).
        .paused => {},
        .show => |at| try showFrame(v, d, f.arena, at.path, at.line, at.column, at.reason),
        .no_source => |n| {
            clearPaused(v, d);
            if (n.name.len > 0) v.say(.info, "Paused in {s}, which has no file to show: {s}", .{ n.name, n.reason }) else v.say(.info, "Paused: {s}", .{n.reason});
        },
        .resumed => clearPaused(v, d),
        .refused => |why| v.say(.warning, "{s}", .{why}),
        .ended => |code| {
            clearPaused(v, d);
            if (d.restart_after) {
                d.restart_after = false;
                // Only in the folder it was asked in.
                if (std.mem.eql(u8, d.restart_root.items, v.project.root)) try request(v, d.last.items);
            } else if (code) |c| v.say(.info, "Debugging {s} ended (exit {d})", .{ d.session.name, c }) else v.say(.info, "Debugging {s} ended", .{d.session.name});
        },
        .evaluated => |e| try tookHover(v, d, e.token, e.ok, e.result, e.type),
        .run_in_terminal => |rt| try runInTerminal(v, rt.token, rt.request),
        .failed => |why| {
            clearPaused(v, d);
            d.restart_after = false;
            v.say(.warning, "Debugging {s}: {s}", .{ d.session.name, why });
        },
    };
    // Its requests' times count with the frames, while any waits.
    if (d.session.state != .idle and (d.session.client.pending.count() > 0 or d.session.client.state == .connecting)) f.redrawIn(250);
}

/// Decorations' source for the paused line.
pub const paused_source = "debug";

/// The frame's file shown, the caret at its line and column, the line
/// highlighted: only a regular file at an absolute path is opened.
fn showFrame(v: *View, d: *Debugging, arena: std.mem.Allocator, path: []const u8, line: u32, column: u32, reason: []const u8) !void {
    clearPaused(v, d);
    const name = try @import("../decorations.zig").clean(arena, std.fs.path.basename(path), 256);
    const fs = v.files orelse return v.say(.info, "Paused on line {d} of {s}: {s}", .{ line, name, reason });
    const open = fs.find(path) != null;
    if (!open) {
        const ok = if (fs.dir.statFile(fs.io, path, .{})) |st| st.kind == .file else |_| false;
        if (!ok) return v.say(.info, "Paused on line {d} of {s}, which isn't a file here: {s}", .{ line, name, reason });
    }
    if (!try v.openFile(path)) return v.say(.info, "Paused on line {d} of {s}, which couldn't be opened: {s}", .{ line, name, reason });
    const doc = v.document orelse return;
    const text = &doc.editor.buffer.text;
    if (!text.linesKnown() and line > 1) {
        // Its lines still being counted: the start, and said.
        try v.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
        return v.say(.info, "Paused on line {d} of {s}: {s} (its lines are still being counted)", .{ line, name, reason });
    }
    const l: u32 = if (line > 0) line - 1 else 0;
    const at = position.offset(text, .{ .line = l, .character = if (column > 0) column - 1 else 0 }, .utf16);
    const from = position.offset(text, .{ .line = l, .character = 0 }, .utf16);
    const to = position.offset(text, .{ .line = l + 1, .character = 0 }, .utf16);
    try v.runLocal(.{ .select = .{ .tail = at, .head = at } });
    const message = try std.fmt.allocPrint(arena, "Paused here: {s}", .{reason});
    doc.editor.decorations.set(&doc.editor.buffer, paused_source, &.{.{ .from = from, .to = @max(to, from), .tone = .highlight, .message = message }}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManySources => {},
    };
    try d.paused_path.appendSlice(v.editor.gpa, path);
    d.paused_line = l;
    v.say(.info, "Paused on line {d} of {s}: {s}", .{ line, name, reason });
}

/// The frame selected in the view shown, as a stop shows its own.
pub fn showSelected(v: *View) !void {
    const d = v.debugging orelse return;
    const p = d.session.paused() orelse return;
    const fr = p.shown() orelse return;
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    if (fr.hasSource()) try showFrame(v, d, arena.allocator(), fr.path, fr.line, fr.column, p.reason) else {
        clearPaused(v, d);
        v.say(.info, "{s} has no file to show", .{fr.name});
    }
}

/// The shown file's paused line (from 0) and why, for the gutter.
// ponytail: the line as it stopped; an edit above it while paused moves
// the highlight (a decoration) but not the arrow.
pub fn pausedLine(v: *View) ?struct { line: u32, reason: []const u8 } {
    const d = v.debugging orelse return null;
    if (d.paused_path.items.len == 0) return null;
    const shown = bp_view.shownPath(v) orelse return null;
    if (!std.mem.eql(u8, shown, d.paused_path.items)) return null;
    const p = d.session.paused() orelse return null;
    return .{ .line = d.paused_line, .reason = p.reason };
}

fn clearPaused(v: *View, d: *Debugging) void {
    defer d.paused_path.clearRetainingCapacity();
    if (d.paused_path.items.len == 0) return;
    const fs = v.files orelse return;
    const o = fs.find(d.paused_path.items) orelse return;
    o.doc.editor.decorations.clear(paused_source);
}

/// Continue, a step or pause, said when it can't be.
pub fn step(v: *View, kind: Session.Step) error{OutOfMemory}!void {
    const d = v.debugging orelse return;
    d.session.step(kind) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStopped => if (d.session.state != .idle) v.say(.info, "{s} is running: pause it first", .{d.session.name}),
        error.NotRunning => if (d.session.state != .idle) v.say(.info, "{s} is paused already", .{d.session.name}),
        error.Busy => {},
        error.TooMany => v.say(.warning, "The debugger has too many requests waiting", .{}),
    };
}

/// Starts the session again: the adapter's `restart`, else stopped and
/// started once it has ended.
pub fn restart(v: *View) error{OutOfMemory}!void {
    const d = v.debugging orelse return v.say(.info, "Nothing is being debugged", .{});
    if (d.session.state == .idle) return v.say(.info, "Nothing is being debugged", .{});
    d.session.restart() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => {
            d.restart_root.clearRetainingCapacity();
            try d.restart_root.appendSlice(v.editor.gpa, v.project.root);
            d.restart_after = true;
            try d.session.stop(true);
        },
        error.NotRunning, error.Busy => {},
        error.TooMany => v.say(.warning, "The debugger has too many requests waiting", .{}),
    };
}

fn modifiedAt(ctx: *anyopaque, path: []const u8) bool {
    const v: *View = @ptrCast(@alignCast(ctx));
    const fs = v.files orelse return false;
    for (fs.list.items) |o| if (std.mem.eql(u8, o.doc.target, path)) return o.doc.modified();
    return false;
}

/// After the view: the adapter's ends watched.
pub fn flush(v: *View, f: *zui.Ui.Frame) void {
    const d = v.debugging orelse return;
    if (f.sources) |s| d.session.watchIn(s);
}

/// What a new launch.json holds.
pub const template =
    \\{
    \\  // Debug configurations: https://swala.forinda.org/guide/configuring
    \\  "version": "0.2.0",
    \\  "configurations": []
    \\}
    \\
;

/// The folder's `.swala/launch.json` in a tab, made from `template`
/// first when there's none.
pub fn openLaunchJson(v: *View) !void {
    if (!v.hasProject()) return v.say(.info, "Open a folder first: launch configurations are a folder's", .{});
    const io = (v.files orelse return).io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = @import("../settings_window.zig").folderDirFor(&buf, io, v.project.root, launch.file_name) catch |e| return v.say(.warning, ".swala/launch.json can't be opened: {t}", .{e});
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, launch.file_name }) catch return;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    if (std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true })) |file| {
        defer file.close(io);
        file.writeStreamingAll(io, template) catch {};
    } else |_| {}
    _ = try v.openPath(path);
}

/// A debugger's `runInTerminal` (#327): its program run in a new
/// terminal tab, the dock shown without taking the keys, said.
// ponytail: one at a time (`Session.run_waiting`); `kind: external`
// runs in a tab too, swala opening no terminal emulator of its own.
fn runInTerminal(v: *View, token: u64, req: dap.RunRequest) error{OutOfMemory}!void {
    const program = req.args[0];
    const Var = @import("../env_probe.zig").Var;
    var vars: [dap.max_run_env]Var = undefined;
    for (req.env, 0..) |e, i| vars[i] = .{ .name = e.name, .value = e.value };
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    // The adapter's words, drawn and spoken: cleaned.
    const base = try @import("../decorations.zig").clean(arena.allocator(), std.fs.path.basename(program), 256);
    const title = if (req.title.len > 0) req.title else base;
    if (v.terminals.gpa == null) {
        // No terminal here (a test's view, a system without one).
        const d = v.debugging orelse return;
        return d.session.answerRun(token, .{ .failed = "swala has no terminal here" });
    }
    try v.terminals.openRun(token, .{ .name = title, .path = program, .args = req.args[1..], .env = vars[0..req.env.len], .cwd = req.cwd });
    v.say(.info, "The debugger runs {s} in a terminal", .{base});
}

/// The Debug Console's field submitted (#327): `expression` evaluated in
/// the frame shown, kept in the history; said when it can't be.
/// False when refused: the field keeps what was typed.
pub fn evaluateInConsole(v: *View, expression: []const u8) error{OutOfMemory}!bool {
    const d = try of(v);
    const e = std.mem.trim(u8, expression, " \t\r\n");
    if (e.len == 0) return true;
    _ = d.session.evaluate(e, .repl) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotRunning => v.say(.info, "Nothing is being debugged: start debugging to evaluate", .{}),
            error.TooLong => v.say(.warning, "The expression is longer than {d} bytes", .{Session.max_expression}),
            error.TooMany => v.say(.warning, "The debugger has too many requests waiting", .{}),
            error.Unsupported => {},
        }
        return false;
    };
    // Kept, the same one twice in a row once.
    const gpa = v.editor.gpa;
    d.history_at = null;
    if (d.history.items.len > 0 and std.mem.eql(u8, d.history.items[d.history.items.len - 1], e)) return true;
    const owned = try gpa.dupe(u8, e);
    errdefer gpa.free(owned);
    try d.history.ensureUnusedCapacity(gpa, 1);
    if (d.history.items.len >= max_history) gpa.free(d.history.orderedRemove(0));
    d.history.appendAssumeCapacity(owned);
    return true;
}

/// The console's field walked through the history: Up older, Down newer
/// (past the newest, empty). False when there's none.
pub fn walkHistory(v: *View, d: *Debugging, older: bool) error{OutOfMemory}!bool {
    const n = d.history.items.len;
    if (n == 0) return false;
    const at: ?usize = if (older)
        (if (d.history_at) |i| (if (i > 0) i - 1 else 0) else n - 1)
    else if (d.history_at) |i| (if (i + 1 < n) i + 1 else null) else return false;
    d.history_at = at;
    d.field.clearRetainingCapacity();
    if (at) |i| try d.field.appendSlice(v.editor.gpa, d.history.items[i]);
    return true;
}

// --- values on hover (#327)

/// The answer to the hover asked, if it's still the one wanted.
fn tookHover(v: *View, d: *Debugging, token: u64, ok: bool, result: []const u8, type_: []const u8) error{OutOfMemory}!void {
    if (token != d.hover.token) return;
    d.hover.come = true;
    d.hover.failed = !ok;
    d.hover.text.clearRetainingCapacity();
    if (!ok) return;
    const gpa = v.editor.gpa;
    try d.hover.text.appendSlice(gpa, d.hover.expression.items);
    if (type_.len > 0) {
        try d.hover.text.appendSlice(gpa, ": ");
        try d.hover.text.appendSlice(gpa, type_);
    }
    try d.hover.text.appendSlice(gpa, " = ");
    try d.hover.text.appendSlice(gpa, result);
}

/// The expression under `at` in `text`: a selection holding `at` (one
/// line, at most `Session.max_hover_expression`), else the word there
/// with the members before it (`a.b` for `b` in `a.b.c`, `p->q`); null
/// on none.
// ponytail: from the text, not the syntax tree: a word in a comment or a
// string is asked too (the adapter answers it can't).
pub fn hoverExpression(text: []const u8, sel: ?[2]usize, at: usize) ?[2]usize {
    if (sel) |s| if (s[0] < s[1] and s[0] <= at and at < s[1] and s[1] <= text.len) {
        if (s[1] - s[0] > Session.max_hover_expression) return null;
        if (std.mem.indexOfAny(u8, text[s[0]..s[1]], "\r\n") != null) return null;
        return s;
    };
    if (at >= text.len or !isWord(text[at])) return null;
    var to = at;
    while (to < text.len and isWord(text[to])) to += 1;
    var from = at;
    while (true) {
        while (from > 0 and isWord(text[from - 1])) from -= 1;
        // A member: back over `.` or `->` to the word before.
        if (from >= 2 and text[from - 1] == '.' and isWord(text[from - 2])) {
            from -= 1;
            continue;
        }
        if (from >= 3 and text[from - 1] == '>' and text[from - 2] == '-' and isWord(text[from - 3])) {
            from -= 2;
            continue;
        }
        break;
    }
    // Starting with a digit: a number, not a name.
    if (std.ascii.isDigit(text[from])) return null;
    if (to - from > Session.max_hover_expression) return null;
    return .{ from, to };
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

/// While paused, the pointer resting on `at` of the shown text asks its
/// value (once per expression and frame). True when it's this hover's to
/// show (the language server not asked).
pub fn askHover(v: *View, at: usize) error{OutOfMemory}!bool {
    const d = v.debugging orelse return false;
    const p = d.session.paused() orelse return false;
    if (!d.session.client.caps.evaluate_for_hovers) return false;
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const b = &v.editor.buffer;
    // The lines around it: enough for an expression, not the file.
    const lo = at -| Session.max_hover_expression;
    const hi = @min(b.text.len(), at + Session.max_hover_expression);
    const window = try a.alloc(u8, hi - lo);
    _ = b.text.copy(lo, window);
    const sels = try v.editor.selectionsOf(Buffer.local);
    const s0, const s1 = sels.range(b, 0);
    const sel: ?[2]usize = if (s0 >= lo and s1 <= hi and s0 < s1) .{ s0 - lo, s1 - lo } else null;
    const span = hoverExpression(window, sel, at - lo) orelse return false;
    const expr = window[span[0]..span[1]];
    if (!std.unicode.utf8ValidateSlice(expr)) return false;
    const h = &d.hover;
    // The same one in the same frame: what came is kept (and moved to
    // this place: the same name elsewhere has the same value).
    if (h.serial == p.serial and h.epoch == p.epoch and std.mem.eql(u8, h.expression.items, expr)) {
        h.from = lo + span[0];
        h.to = lo + span[1];
        return !h.failed;
    }
    const token = d.session.evaluate(expr, .hover) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const gpa = v.editor.gpa;
    h.token = token;
    h.serial = p.serial;
    h.epoch = p.epoch;
    h.come = false;
    h.failed = false;
    h.text.clearRetainingCapacity();
    h.expression.clearRetainingCapacity();
    try h.expression.appendSlice(gpa, expr);
    h.from = lo + span[0];
    h.to = lo + span[1];
    return true;
}

/// While paused, the value under the resting pointer as a tooltip over
/// its expression (asked after `View.hover_rest_ms`). True when it's
/// shown or asked: the language server's card and decorations' tips
/// give way.
pub fn hoverTip(v: *View, f: *zui.Ui.Frame, text_view: zui.DrawList.Rect) !bool {
    const d = v.debugging orelse return false;
    if (d.session.paused() == null or !d.session.client.caps.evaluate_for_hovers) return false;
    const p = f.pointer orelse {
        d.hover.rest_at = null;
        return false;
    };
    const h = &d.hover;
    if (h.rest_point == null or h.rest_point.?.x != p.x or h.rest_point.?.y != p.y) {
        h.rest_point = p;
        h.hushed = false;
    }
    for (f.events) |e| switch (e) {
        .key => |k| if (k.pressed and k.sym != .control_left and k.sym != .control_right) {
            h.hushed = true;
        },
        .text => h.hushed = true,
        else => {},
    };
    const doc_id = @intFromPtr(v.document);
    if (h.changes != v.editor.buffer.changes or h.doc != doc_id) {
        h.doc = doc_id;
        h.come = false;
        h.expression.clearRetainingCapacity();
        h.changes = v.editor.buffer.changes;
    }
    if (h.hushed) return false;
    if (p.x < text_view.x or p.x >= text_view.x + text_view.w or p.y < text_view.y or p.y >= text_view.y + text_view.h) return false;
    const at = (try v.offsetAt(f, .{ .x = p.x - v.geometry.column_w / 2, .y = p.y })).at;
    if (hoverValue(v, at)) |shown| {
        const g = v.geometry;
        const line = v.editor.buffer.text.lineOf(shown.from) orelse return false;
        const x0 = g.text_x + @as(f32, @floatFromInt(v.columnOf(undefined, shown.from) catch 0)) * g.column_w;
        const x1 = g.text_x + @as(f32, @floatFromInt(v.columnOf(undefined, shown.to) catch 0)) * g.column_w;
        // ponytail: placed by columns, not the laid-out spans: a
        // right-to-left line's value sits by its logical columns.
        const r = @import("draw.zig").clipTo(.{ .x = x0, .y = @floatCast(g.y(line)), .w = @max(g.column_w, x1 - x0), .h = g.line_h }, text_view) orelse return false;
        // Rested already: shown at once.
        try zui.widgets.tooltip(f, @src(), r, shown.text, .{ .widget = .none, .key = d.hover.token, .delay_ms = 0 });
        return true;
    }
    if (d.hover.rest_at != at) {
        d.hover.rest_at = at;
        d.hover.rest_since = f.time_ms;
    }
    const rested = f.time_ms - d.hover.rest_since;
    if (rested < View.hover_rest_ms) {
        f.redrawIn(@intCast(View.hover_rest_ms - rested));
        return false;
    }
    // Asked: the server's card and decorations' tips still show while
    // it waits, and when it fails (its answer redraws).
    _ = try askHover(v, at);
    return false;
}

/// The field filled with the selection, else the expression at the
/// first caret (`hoverExpression`), when there is one.
pub fn fillFromCaret(v: *View, d: *Debugging) !void {
    const b = &v.editor.buffer;
    const sels = try v.editor.selectionsOf(Buffer.local);
    const s0, const s1 = sels.range(b, 0);
    const at = sels.caret(b, 0);
    const lo = at -| Session.max_hover_expression;
    const hi = @min(b.text.len(), at + Session.max_hover_expression);
    const window = try v.editor.gpa.alloc(u8, hi - lo);
    defer v.editor.gpa.free(window);
    _ = b.text.copy(lo, window);
    const sel: ?[2]usize = if (s0 >= lo and s1 <= hi and s0 < s1) .{ s0 - lo, s1 - lo } else null;
    // At the end of a word, the word before the caret.
    const span = hoverExpression(window, sel, at - lo) orelse (if (at > lo) hoverExpression(window, sel, at - lo - 1) else null) orelse return;
    try d.field.appendSlice(v.editor.gpa, window[span[0]..span[1]]);
}

/// The value to show at `at`, once come, for the pause and frame shown.
pub fn hoverValue(v: *View, at: usize) ?struct { text: []const u8, from: usize, to: usize } {
    const d = v.debugging orelse return null;
    const p = d.session.paused() orelse return null;
    const h = &d.hover;
    if (!h.come or h.failed or h.serial != p.serial or h.epoch != p.epoch) return null;
    if (at < h.from or at >= h.to) return null;
    return .{ .text = h.text.items, .from = h.from, .to = h.to };
}

test "debugging (#327): the expression under the pointer: a word, members before it, a selection, none" {
    const t = "x = a.b.c + p->q; 42 \"s\"\n";
    const at = struct {
        fn f(text: []const u8, word: []const u8, k: usize) usize {
            return std.mem.indexOf(u8, text, word).? + k;
        }
    }.f;
    const eq = struct {
        fn f(text: []const u8, got: ?[2]usize, want: []const u8) !void {
            try std.testing.expectEqualStrings(want, text[got.?[0]..got.?[1]]);
        }
    }.f;
    try eq(t, hoverExpression(t, null, 0), "x");
    try eq(t, hoverExpression(t, null, at(t, "b.c", 0)), "a.b");
    try eq(t, hoverExpression(t, null, at(t, "c +", 0)), "a.b.c");
    try eq(t, hoverExpression(t, null, at(t, "a.b", 0)), "a");
    try eq(t, hoverExpression(t, null, at(t, "q;", 0)), "p->q");
    try std.testing.expect(hoverExpression(t, null, at(t, " = ", 0)) == null);
    try std.testing.expect(hoverExpression(t, null, at(t, "42", 0)) == null);
    // A selection holding it, one line.
    try eq(t, hoverExpression(t, .{ 4, 11 }, 6), "a.b.c +");
    try std.testing.expect(hoverExpression(t, .{ 0, t.len }, 6) == null);
    var long: [Session.max_hover_expression + 1]u8 = @splat('a');
    try std.testing.expect(hoverExpression(&long, null, 3) == null);
}
