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

    fn deinit(d: *Debugging, gpa: std.mem.Allocator) void {
        d.session.deinit();
        d.rows_arena.deinit();
        d.last.deinit(gpa);
        d.paused_path.deinit(gpa);
        d.restart_root.deinit(gpa);
        d.view.deinit(gpa);
        d.edit.deinit(gpa);
    }
};

/// The view's debugging state, made on first use.
pub fn of(v: *View) error{OutOfMemory}!*Debugging {
    if (v.debugging) |d| return d;
    const gpa = v.editor.gpa;
    const d = try gpa.create(Debugging);
    d.* = .{ .session = .init(gpa), .rows_arena = .init(gpa) };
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
    if (d.session.state == .idle) return;
    const said = try d.session.poll(f.arena, f.time_ms, &v.breakpoints, v.output, .{ .ctx = v, .call = modifiedAt });
    for (said) |s| switch (s) {
        .started => {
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
