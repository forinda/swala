// SPDX-License-Identifier: MIT

//! The window's side of debugging (#325, E44 #260): the configurations
//! offered (the folder's `.swala/launch.json`, then plugins' defaults for
//! the shown file's language), picked in the palette's `.launch` mode or
//! by name; one resolved and started as a `debug/Session.zig`, polled each
//! frame, what happens said in the window ("Debugging Run tests", "Paused:
//! breakpoint", "Debugging ended (exit 3)"). The Run and Debug view,
//! stepping and F5 are #326's.
// ponytail: an adapter not installed says its install_hint; offering its
// download once the download bar takes adapters as well as servers.
// ponytail: `${selectedText}` is the first selection's text only.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const launch = @import("../debug/launch.zig");
const Session = @import("../debug/Session.zig");
const dap = @import("../dap/Client.zig");
const tool_path = @import("../tool_path.zig");
const bp_view = @import("breakpoints.zig");
const log = std.log.scoped(.debug);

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

    fn deinit(d: *Debugging, gpa: std.mem.Allocator) void {
        d.session.deinit();
        d.rows_arena.deinit();
        d.last.deinit(gpa);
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
    if (d.session.state != .idle) return try std.fmt.allocPrint(arena, "Debugging {s} already: stop it first", .{d.session.name});
    const fs = v.files;
    var map = if (fs) |x| if (x.env) |e| try e.merged(arena, v.project.root, &.{}) else try @import("fetching.zig").fallbackEnv(arena) else try @import("fetching.zig").fallbackEnv(arena);
    const b = &v.editor.buffer;
    const line: u32 = if (b.text.linesKnown()) l: {
        const sel = try v.editor.selectionsOf(Buffer.local);
        break :l @intCast(@min((b.text.lineOf(sel.caret(b, 0)) orelse 0) + 1, std.math.maxInt(u32)));
    } else 1;
    const vars: launch.Vars = .{ .root = if (v.hasProject()) v.project.root else null, .file = bp_view.shownPath(v), .line = line };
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
        error.Busy => try std.fmt.allocPrint(arena, "Debugging {s} already: stop it first", .{d.session.name}),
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

/// `start_debugging` for the person: `name`'s configuration, else the one
/// started last, else the only one, else the palette to pick from.
pub fn request(v: *View, name: []const u8) error{OutOfMemory}!void {
    const d = try of(v);
    _ = d.rows_arena.reset(.retain_capacity);
    const a = d.rows_arena.allocator();
    const got = try offered(v, a);
    if (got.why.len > 0) v.say(.warning, "{s}", .{got.why});
    d.rows = got.list;
    const want = if (name.len > 0) name else d.last.items;
    if (want.len > 0) for (got.list) |c| if (std.mem.eql(u8, c.name, want)) return startSaid(v, c);
    if (name.len > 0) return v.say(.info, "No launch configuration named {s}", .{name});
    switch (got.list.len) {
        0 => v.say(.info, "Nothing to debug: add a configuration to .swala/launch.json (Open launch.json), or a plugin's debugger for this file's language", .{}),
        1 => try startSaid(v, got.list[0]),
        else => try v.openPalette(.launch),
    }
}

fn startSaid(v: *View, c: launch.Configuration) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    if (try start(v, arena.allocator(), c)) |why| v.say(.warning, "{s}: {s}", .{ c.name, why }) else v.say(.info, "Starting {s}", .{c.name});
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
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "Launch configuration", .placeholder = "Start debugging", .return_focus = v.palette_return }) orelse return;
    try startSaid(v, d.rows[chosen]);
}

/// Each frame, before the view: the session's news said.
pub fn poll(v: *View, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    const d = v.debugging orelse return;
    if (d.session.state == .idle) return;
    const said = try d.session.poll(f.arena, f.time_ms, &v.breakpoints, v.output);
    for (said) |s| switch (s) {
        .started => v.say(.info, "Debugging {s}", .{d.session.name}),
        .paused => |why| v.say(.info, "Paused: {s}", .{why}),
        .ended => |code| if (code) |c| v.say(.info, "Debugging {s} ended (exit {d})", .{ d.session.name, c }) else v.say(.info, "Debugging {s} ended", .{d.session.name}),
        .failed => |why| v.say(.warning, "Debugging {s}: {s}", .{ d.session.name, why }),
    };
    // Its requests' times count with the frames.
    if (d.session.state != .idle) f.redrawIn(250);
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
