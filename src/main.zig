// SPDX-License-Identifier: MIT

//! swala: the editor application, built on zui.
//!
//! `swala <file>` opens the file for editing in a window (`view.zig`):
//! line numbers, scrolling, carets and selections, keys and clicks;
//! Ctrl+S saves (`Document.zig`). The file is mapped, not
//! read (`rope.Rope.fromFile`), so any size opens at once; line numbers
//! show once its lines are counted in the background. With no file, an
//! untitled document, which Ctrl+S saves where the desktop's save dialog
//! says; with several, the first, the rest named in the window.

const std = @import("std");
const zui = @import("zui");
const build_options = @import("build_options");
const log = @import("log.zig");
const View = @import("view.zig").View;
const Document = @import("Document.zig");
const languages = @import("syntax/languages.zig");
const themeMod = @import("theme.zig");
const configMod = @import("config.zig");
const watchMod = @import("watch.zig");
const Watch = watchMod.Watch;
const Keymap = @import("keymap.zig").Keymap;
const remote = @import("remote.zig");
const commands = @import("commands.zig");
const Buffer = @import("Buffer.zig");
const Files = @import("files.zig").Files;
const Servers = @import("lsp/Servers.zig");

/// `swala --remote <command> [json]`: runs a command in the running
/// swala (`list_commands` lists them); the exit status says whether it ran.
fn remoteMain(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, rest: []const [*:0]const u8) u8 {
    if (rest.len < 1 or rest.len > 2) {
        std.debug.print("usage: swala --remote <command> [json arguments]\n       swala --remote list_commands\n", .{});
        return 2;
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = remote.socketPath(&buf, env.get("SWALA_SOCKET"), env.get("XDG_RUNTIME_DIR")) orelse {
        std.debug.print("swala: no socket: set XDG_RUNTIME_DIR or SWALA_SOCKET\n", .{});
        return 1;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = std.mem.span(rest[0]);
    const reply = blk: {
        if (std.mem.eql(u8, name, "list_commands")) break :blk remote.call(a, io, path, "list_commands", null);
        var params: std.json.ObjectMap = .empty;
        params.put(a, "name", .{ .string = name }) catch return 1;
        if (rest.len == 2) {
            const args = std.json.parseFromSliceLeaky(std.json.Value, a, std.mem.span(rest[1]), .{}) catch {
                std.debug.print("swala: the arguments aren't JSON: {s}\n", .{rest[1]});
                return 2;
            };
            params.put(a, "args", args) catch return 1;
        }
        break :blk remote.call(a, io, path, "run_command", .{ .object = params });
    } catch |e| {
        std.debug.print("swala: no swala answering at {s} ({t})\n", .{ path, e });
        return 1;
    };
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{}) catch {
        std.debug.print("swala: a reply that isn't JSON\n", .{});
        return 1;
    };
    if (value == .object) if (value.object.get("error")) |err| {
        const message = if (err == .object) err.object.get("message") else null;
        std.debug.print("swala: {s}\n", .{if (message != null and message.? == .string) message.?.string else "failed"});
        return 1;
    };
    if (value == .object) if (value.object.get("result")) |r| if (r != .null) {
        var out: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writer(io, &out);
        w.interface.print("{f}\n", .{std.json.fmt(r, .{ .whitespace = .indent_2 })}) catch {};
        w.interface.flush() catch {};
    };
    return 0;
}
const crash = @import("syntax/crash.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");

/// swala's app id (reverse DNS, as the Desktop Entry spec names
/// `.desktop` files): set on the window, so desktops show the icon and
/// name of `share/applications/io.github.forinda.swala.desktop` and group
/// the window with its launcher.
pub const app_id = "io.github.forinda.swala";

/// Every message is compiled in; `log.logFn` filters at run time.
pub const std_options: std.Options = .{ .log_level = .debug, .logFn = log.logFn };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const args = init.minimal.args.vector;
    if (args.len >= 2 and std.mem.eql(u8, std.mem.span(args[1]), "--remote")) {
        std.process.exit(remoteMain(gpa, io, env, args[2..]));
    }
    if (args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), "--version")) {
        try std.Io.File.stdout().writeStreamingAll(io, "swala " ++ build_options.version ++ "\n");
        return;
    }
    log.init(io, env, if (args.len >= 2) std.mem.span(args[1]) else null);
    defer log.deinit();
    // No file (a launcher with nothing chosen): an untitled document,
    // saved through the save dialog.
    const path: ?[]const u8 = if (args.len >= 2) std.mem.span(args[1]) else null;
    // A launcher passes every file chosen (`Exec=swala %F`).
    // ponytail: one file a window, the rest named in the window (and the
    // log); opening them all comes with switching between files.
    if (args.len > 2) std.log.warn("opening {s} only: swala opens one file at a time ({d} more not opened)", .{ path.?, args.len - 2 });
    // Made before the document: its line counter wakes the frame loop
    // when done (the document goes first, its counter joined).
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const wake: @import("rope.zig").Rope.Done = .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call };

    // Settings: config.json in ~/.config/swala (config.zig), watched for
    // changes while swala runs.
    var config_buf: [std.fs.max_path_bytes]u8 = undefined;
    var config_dir: ?std.Io.Dir = if (configMod.configDir(&config_buf, env.get("XDG_CONFIG_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().openDir(io, p, .{}) catch null
    else
        null;
    defer if (config_dir) |*dir| dir.close(io);
    // Taken before loading: an edit made before the watches start is seen.
    const config_seen = if (config_dir) |dir| watchMod.stamp(io, dir, configMod.file_name) else null;
    const keys_seen = if (config_dir) |dir| watchMod.stamp(io, dir, Keymap.file_name) else null;
    var config = try configMod.Config.load(gpa, io, config_dir);
    defer config.deinit();

    // Fonts: `font` in config.json, or $SWALA_FONT for one run: tried
    // left to right per character, as family names, .ttf/.ttc paths or
    // `monospace`; the bundled mono font is always in the list (last
    // unless the setting names it earlier). SWALA_FONT_DISCOVERY=off
    // skips scanning system fonts.
    const d = zui.fonts.discovery;
    const setting = env.get("SWALA_FONT") orelse config.font;
    const discover = !std.mem.eql(u8, env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and d.wantsCatalog(setting);
    var catalog: ?d.Catalog = null;
    defer if (catalog) |*c| c.deinit();
    if (discover) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const dirs = try d.linuxDirs(arena.allocator(), .{
            .home = env.get("HOME"),
            .xdg_data_home = env.get("XDG_DATA_HOME"),
            .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
        });
        catalog = try d.scan(gpa, io, dirs);
    }
    var sources: std.ArrayList(d.Source) = .empty;
    defer sources.deinit(gpa);
    try d.resolve(gpa, if (catalog) |*c| c else null, setting, .bundled_mono, &sources);
    var loaded = try d.load(gpa, io, sources.items, env.get("HOME"));
    defer loaded.deinit();

    // The theme: `theme` in config.json: dark (the default), light, or a
    // theme file's name (<name>.json in ~/.config/swala/themes; see
    // theme.zig).
    if (env.get("SWALA_THEME") != null) std.log.warn("SWALA_THEME is no longer read: set \"theme\" in config.json", .{});
    var themes_buf: [std.fs.max_path_bytes]u8 = undefined;
    var themes_dir: ?std.Io.Dir = if (themeMod.themesDir(&themes_buf, env.get("XDG_CONFIG_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().openDir(io, p, .{}) catch null
    else
        null;
    var theme = themeMod.pick(gpa, io, themes_dir, config.theme);
    defer theme.deinit();
    if (themes_dir) |*dir| dir.close(io);
    themes_dir = null;
    ui.theme = theme.ui;
    const faces = try gpa.alloc(zui.text.Face, loaded.fonts.items.len);
    defer gpa.free(faces);
    for (faces, loaded.fonts.items) |*face, *font| face.* = .{ .font = font, .id = try ui.glyphs.addFont(font.*) };
    // The bundled sans for widgets (the find bar), then the text's
    // fonts for what it lacks.
    const sans = try zui.Font.parse(zui.fonts.sans);
    const ui_faces = try gpa.alloc(zui.text.Face, faces.len + 1);
    defer gpa.free(ui_faces);
    ui_faces[0] = .{ .font = &sans, .id = try ui.glyphs.addFont(sans) };
    @memcpy(ui_faces[1..], faces);
    ui.faces = ui_faces;

    // Syntax highlighting, for the languages swala has grammars for
    // (by the file's extension, else its first line): parsed on a worker
    // thread, which wakes the frame loop when a tree is in (files.zig).
    //
    // Safety limits (#259): files over $SWALA_SYNTAX_MAX_MB (16) and
    // parses over $SWALA_SYNTAX_BUDGET_MS (3000) are colored by a small
    // lexer instead; a grammar that crashed swala (its flag left in
    // ~/.local/state/swala) isn't run again until the flag is deleted.
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    var state_dir: ?std.Io.Dir = if (crash.stateDir(&state_buf, env.get("XDG_STATE_HOME"), env.get("HOME"))) |p|
        std.Io.Dir.cwd().createDirPathOpen(io, p, .{ .open_options = .{ .iterate = true } }) catch |e| blk: {
            std.log.warn("{s}: {t}; grammars' crash flags not kept", .{ p, e });
            break :blk null;
        }
    else
        null;
    defer if (state_dir) |*dir| dir.close(io);
    var flags: crash.Flags = .init(io, state_dir);
    // Ctrl-C mid-parse isn't a crash: the handler removes our flags.
    var flag_names: crash.Names = undefined;
    if (state_dir) |dir| {
        var names: [languages.all.len][]const u8 = undefined;
        for (&names, languages.all) |*n, l| n.* = l.names[0];
        flag_names.init(dir, flags.pid, &names);
        flag_names.install();
    }
    if (state_dir != null) flags.path = crash.stateDir(&state_buf, env.get("XDG_STATE_HOME"), env.get("HOME")).?;
    var set = highlight.Set.init(gpa, &theme);
    set.flags = &flags;
    defer set.deinit();

    // The files open: the one named, then those project search opens.
    // Documents go after the view and the frame loop (declared before).
    var files: Files = .{ .gpa = gpa, .io = io, .dir = std.Io.Dir.cwd(), .wake = wake, .config = &config, .set = &set, .parsing = .{
        .max_bytes = envNumber(env, "SWALA_SYNTAX_MAX_MB", Background.default_max_bytes >> 20) << 20,
        .budget_ms = envNumber(env, "SWALA_SYNTAX_BUDGET_MS", Background.default_budget_ms),
        .flags = &flags,
    } };
    defer files.deinit();
    const opened = if (path) |p| files.open(p) catch |e| {
        std.debug.print("swala: cannot read {s}: {s}\n", .{ p, @errorName(e) });
        std.process.exit(1);
    } else try files.untitled();
    try files.parse(opened);
    var view = try View.init(gpa, faces, &opened.doc.editor);
    defer view.deinit();
    try view.show(&opened.doc.editor, &opened.doc, opened.syntax());
    // Project search (Ctrl+Shift+F) in the working folder, on threads.
    view.project.background = .{ .io = io, .wake = wake };
    view.files = &files;
    // Language servers for the files open (#46), in the working folder.
    var io_servers = io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = if (std.Io.Dir.cwd().realPathFile(io, ".", &root_buf)) |n| root_buf[0..n] else |_| "/";
    var servers = try Servers.init(gpa, &config, &files, Servers.processLaunch(&io_servers), root);
    defer servers.deinit();
    view.servers = &servers;
    if (args.len > 2) sayNotOpened(&view, path.?, args[2..]);

    var title_buf: [256]u8 = undefined;
    const title = opened.doc.title(&title_buf) catch "swala";
    var diag: zui.Window.Diagnostics = .{};
    var window = zui.Window.openFromEnv(gpa, env, title, &diag) catch |e| {
        var err_buf: [512]u8 = undefined;
        var err_out = std.Io.File.stderr().writer(io, &err_buf);
        noWindow(&err_out.interface, io, e, env, diag) catch {};
        err_out.interface.flush() catch {};
        std.process.exit(1);
    };
    window.setComposeEnv(.{
        .xcomposefile = env.get("XCOMPOSEFILE"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
        .home = env.get("HOME"),
        .lc_all = env.get("LC_ALL"),
        .lc_ctype = env.get("LC_CTYPE"),
        .lang = env.get("LANG"),
    });
    defer window.close();
    // Desktops show the desktop entry's name and icon for the window.
    window.setAppId(app_id) catch |e| std.log.warn("app id not set: {t}", .{e});
    // Started by a launcher (StartupNotify): its token brings the window
    // to the front (xdg-activation), else the desktop may only say "ready".
    if (env.get("XDG_ACTIVATION_TOKEN")) |token| window.activate(token) catch |e| std.log.warn("not activated: {t}", .{e});
    // Narrower, the find bar's controls leave the window (forinda/z-ui#627).
    window.setLimits(.{ .min_width = 240, .min_height = 120 }) catch |e| std.log.warn("window limits not set: {t}", .{e});
    // Screen readers (Orca) read the window when the accessibility bus
    // is there (zui's AT-SPI bridge; none: logged at info).
    var a11y = try zui.atspi.Bridge.open(gpa, env, "swala");
    defer if (a11y) |*b| b.deinit();
    ui.accessibility = if (a11y) |*b| b else null;
    // The desktop's settings (portals): high contrast (the window's
    // colors; the syntax colors stay the theme's: #55),
    // reduced motion, caret blink, double-click time. The theme stays
    // config.json's.
    // ponytail: the desktop's dark or light style and its accent aren't
    // followed (zui follows both or neither): the syntax colors are
    // resolved once from the theme (highlight.Set); a "theme": "system"
    // would rebuild them when the desktop changes.
    ui.follow_system = false;
    try ui.connectDesktop(env);
    // Built with -Ddebug-server: tests and agents drive swala over a socket.
    var debug: zui.DebugServer = undefined;
    if (build_options.debug_server) {
        var debug_path: [108]u8 = undefined;
        const dir = env.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        const p = try std.fmt.bufPrint(&debug_path, "{s}/swala-{d}.sock", .{ dir, std.os.linux.getpid() });
        debug = try zui.DebugServer.listen(gpa, p);
        ui.debug = &debug;
        std.log.info("debug server listening on {s}", .{p});
    }
    defer if (build_options.debug_server) debug.deinit();
    // keymap.json over the default keys (keymap.zig).
    const keys = try Keymap.load(gpa, io, config_dir);
    view.keymap.deinit();
    view.keymap = keys;
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .dir = config_dir, .language = opened.languageName(), .files = &files, .servers = &servers };
    view.open_file = .{ .ctx = &app, .call = App.openFile };
    try app.apply();
    const wake_ui: @import("watch.zig").Done = .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call };
    const watch: ?*Watch = if (config_dir) |dir| try Watch.start(gpa, io, dir, configMod.file_name, 1000, config_seen, wake_ui) else null;
    defer if (watch) |w| w.stop(gpa);
    const watch_keys: ?*Watch = if (config_dir) |dir| try Watch.start(gpa, io, dir, Keymap.file_name, 1000, keys_seen, wake_ui) else null;
    defer if (watch_keys) |w| w.stop(gpa);
    app.watch = watch;
    app.watch_keys = watch_keys;

    // Commands from other programs (`swala --remote`, remote.zig): run on
    // the server's thread while no frame is being built.
    var remote_buf: [std.fs.max_path_bytes]u8 = undefined;
    const server: ?*remote.Server = if (remote.socketPath(&remote_buf, env.get("SWALA_SOCKET"), env.get("XDG_RUNTIME_DIR"))) |p|
        remote.Server.start(gpa, io, p, app.handler(&ui)) catch |e| switch (e) {
            error.InUse => blk: {
                std.log.info("remote: another swala serves {s}", .{p});
                break :blk null;
            },
            else => blk: {
                std.log.warn("remote: not serving {s}: {t}", .{ p, e });
                break :blk null;
            },
        }
    else
        null;
    defer if (server) |s| s.stop();
    try ui.run(io, &window, &app, App.build);
}

/// The frame loop's app: the view, and config.json reloaded when it
/// changes.
const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    view: *View,
    config: *configMod.Config,
    dir: ?std.Io.Dir,
    /// The document's language, for its tab width.
    language: ?[]const u8,
    watch: ?*Watch = null,
    /// keymap.json's.
    watch_keys: ?*Watch = null,
    /// Held while a frame is built or a remote command runs.
    lock: std.Io.Mutex = .init,
    /// Wakes the frame loop after a remote command.
    ui: ?*zui.Ui = null,
    /// The files open (null in tests of the app's settings).
    files: ?*Files = null,
    /// Their language servers: polled before the view, sent the
    /// frame's edits after it.
    servers: ?*Servers = null,

    /// Shows `path` (opened if it isn't): `View.open_file`.
    fn openFile(ctx: *anyopaque, path: []const u8) bool {
        const app: *App = @ptrCast(@alignCast(ctx));
        const fs = app.files orelse return false;
        const o = fs.open(path) catch |e| {
            std.log.warn("{s}: not opened: {t}", .{ path, e });
            return false;
        };
        fs.parse(o) catch |e| std.log.warn("{s}: not parsed: {t}", .{ path, e });
        app.view.show(&o.doc.editor, &o.doc, o.syntax()) catch |e| {
            std.log.warn("{s}: not shown: {t}", .{ path, e });
            return false;
        };
        app.language = o.languageName();
        app.apply() catch |e| std.log.warn("{s}: options not applied: {t}", .{ path, e });
        return true;
    }

    fn handler(app: *App, ui: *zui.Ui) remote.Handler {
        app.ui = ui;
        return .{ .ctx = app, .list = commands.list_json, .run = runRemote };
    }

    fn runRemote(ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) remote.Reply {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        defer if (app.ui) |u| u.wake();
        const result = commands.run(app.view, arena, author, name, args) catch |e| return .{ .failure = switch (e) {
            error.UnknownCommand => "no such command (list_commands lists them)",
            error.BadArguments => "arguments that don't fit the command (list_commands has their schema)",
            error.NotSaved => "not saved (see swala's log)",
            error.Untitled => "untitled: not saved; swala's window asks where to save it",
            error.NotStarted => "the search or replace couldn't run (see swala's log)",
            error.Busy => "the search is still running (project_results says when it's done)",
            error.Conflict => "someone else changed that text since; skipped",
            error.InvalidPattern => "a pattern that doesn't compile, or none and no find query to use",
            error.NothingLeft => "no selection would be left; nothing changed",
            error.TooManySelections => std.fmt.comptimePrint("over {d} selections; nothing changed", .{@import("Editor.zig").max_selections}),
            error.TooLarge => "too much text, or a number too big; nothing changed",
            error.OutOfMemory => "out of memory",
            else => "the command failed",
        } };
        return .{ .result = result };
    }

    /// Puts the config's options in the view.
    fn apply(app: *App) !void {
        var o = app.config.options;
        o.tab_width = app.config.tabWidthFor(app.language);
        try app.view.setOptions(o);
    }

    fn build(app: *App, f: *zui.Ui.Frame) !void {
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        if (app.servers) |s| try s.poll(f);
        try app.buildView(f);
        if (app.servers) |s| try s.flush(f);
    }

    fn buildView(app: *App, f: *zui.Ui.Frame) !void {
        if (app.watch) |w| if (w.take()) try app.reload();
        if (app.watch_keys) |w| if (w.take()) {
            var keys = try Keymap.load(app.gpa, app.io, app.dir);
            if (!keys.usable) {
                keys.deinit();
                std.log.warn("{s}: keeping the keys in use", .{Keymap.file_name});
                return app.view.build(f);
            }
            app.view.keymap.deinit();
            app.view.keymap = keys;
            std.log.info("{s}: reloaded", .{Keymap.file_name});
        };
        try app.view.build(f);
    }

    /// Reads config.json again: options apply now; a new font or theme
    /// from the next start.
    // ponytail: font and theme are set up once (glyph cache, highlight
    // styles resolved per theme); applying them live needs both rebuilt.
    fn reload(app: *App) !void {
        var fresh = try configMod.Config.load(app.gpa, app.io, app.dir);
        if (!fresh.usable) {
            fresh.deinit();
            std.log.warn("{s}: keeping the settings in use", .{configMod.file_name});
            return;
        }
        if (!std.mem.eql(u8, fresh.font, app.config.font) or !std.mem.eql(u8, fresh.theme, app.config.theme))
            std.log.info("{s}: the font and theme change when swala starts again", .{configMod.file_name});
        app.config.deinit();
        app.config.* = fresh;
        try app.apply();
        std.log.info("{s}: reloaded", .{configMod.file_name});
    }
};

test "the app applies config.json's options for the document's language" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var config = try configMod.Config.parse(gpa, "{ \"tab_width\": 8, \"line_numbers\": false, \"languages\": { \"zig\": { \"tab_width\": 3 } } }", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .dir = null, .language = "zig" };
    try app.apply();
    try std.testing.expectEqual(configMod.Options{ .tab_width = 3, .line_numbers = false }, view.options);
    try std.testing.expectEqual(3, @import("lines.zig").tabWidth());
    app.language = null;
    try app.apply();
    try std.testing.expectEqual(8, view.options.tab_width);
}

test "a reload of a broken config.json keeps the settings in use" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 3 }" });
    var config = try configMod.Config.load(gpa, std.testing.io, tmp.dir);
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .dir = tmp.dir, .language = null };
    try app.apply();
    // Saved half-written: the 3 stays.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": " });
    try app.reload();
    try std.testing.expectEqual(3, view.options.tab_width);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 5 }" });
    try app.reload();
    try std.testing.expectEqual(5, view.options.tab_width);
}

/// Says on `w` why swala's window can't open (`err`, from
/// `zui.Window.openFromEnv` in `env`): what's wrong on one line, what to
/// do on the next. zui's `NoDisplay` and `ConnectionRefused` each cover two
/// cases, told apart here by the environment and the socket's path.
fn noWindow(w: *std.Io.Writer, io: std.Io, err: anyerror, env: *const std.process.Environ.Map, diag: zui.Window.Diagnostics) !void {
    const runtime_dir = env.get("XDG_RUNTIME_DIR");
    const display = env.get("WAYLAND_DISPLAY");
    var buf: [108]u8 = undefined;
    const socket = zui.wayland.Connection.socketPath(&buf, runtime_dir, display) catch null;
    switch (err) {
        error.NoDisplay => if (runtime_dir == null)
            try w.writeAll("swala: XDG_RUNTIME_DIR is not set, so there is no Wayland session here (SSH, a TTY, a container).\n" ++
                "  Run swala in your desktop session, or set XDG_RUNTIME_DIR (/run/user/<uid>) and WAYLAND_DISPLAY.\n")
        else
            try w.writeAll("swala: WAYLAND_DISPLAY is not set, so there is no Wayland session here (X11, a TTY, SSH).\n" ++
                "  swala needs Wayland: log in to a Wayland session (GNOME, KDE Plasma, Sway) and run it there.\n"),
        error.ConnectionRefused => if (socket) |path| {
            if (std.Io.Dir.cwd().access(io, path, .{})) |_|
                try w.print("swala: nothing answers at the Wayland socket {s}: the compositor has stopped.\n" ++
                    "  Restart your session, or set WAYLAND_DISPLAY to a running compositor's socket.\n", .{path})
            else |_|
                try w.print("swala: there is no Wayland socket at {s}: no compositor runs there.\n" ++
                    "  Set WAYLAND_DISPLAY to your session's socket (in $XDG_RUNTIME_DIR, wayland-0 for most).\n", .{path});
        } else try w.writeAll("swala: no compositor answers at the Wayland socket.\n" ++
            "  Set WAYLAND_DISPLAY to a running compositor's socket.\n"),
        error.NameTooLong => try w.writeAll("swala: the Wayland socket's path is longer than a socket allows (107 bytes).\n" ++
            "  Shorten XDG_RUNTIME_DIR or WAYLAND_DISPLAY.\n"),
        error.MissingGlobal => try w.print("swala: the compositor lacks {s}, which swala needs for its window.\n" ++
            "  Run swala on a compositor that has it (GNOME, KDE Plasma, Sway and most others do).\n", .{diag.missing_global orelse "an interface"}),
        // ponytail: a socket that isn't ours (EACCES) is zui's Unexpected,
        // logged by zui; forinda/z-ui#632 gives it a name.
        else => try w.print("swala: cannot open a window: {t}.\n" ++
            "  Run swala in a Wayland desktop session; SWALA_LOG=debug says more.\n", .{err}),
    }
}

/// Says in the window that only `first` was opened, naming the files in
/// `rest` (as many as fit, the others counted).
fn sayNotOpened(view: *View, first: []const u8, rest: []const [*:0]const u8) void {
    var names_buf: [320]u8 = undefined;
    var names: std.Io.Writer = .fixed(&names_buf);
    var named: usize = 0;
    // As given (two files of one name in two folders read apart), and
    // shown even when not UTF-8 (Linux allows any bytes).
    for (rest) |p| {
        const name = std.mem.span(p);
        // Room kept for ", and 999 more".
        if (names.buffered().len + name.len * 3 + 2 > names_buf.len - 16) break;
        if (named > 0) names.writeAll(", ") catch unreachable;
        names.print("{f}", .{std.unicode.fmtUtf8(name)}) catch unreachable;
        named += 1;
    }
    if (named == 0)
        names.print("{d} files", .{rest.len}) catch unreachable
    else if (named < rest.len)
        names.print(", and {d} more", .{rest.len - named}) catch unreachable;
    view.say(.info, "Opened {f} only: swala opens one file at a time. Not opened: {s}.", .{ std.unicode.fmtUtf8(first), names.buffered() });
}

/// Environment variable `name` as a whole number, else `default` (with
/// a warning when it's set but not one).
fn envNumber(env: *const std.process.Environ.Map, name: []const u8, default: u64) u64 {
    const v = env.get(name) orelse return default;
    return std.fmt.parseInt(u64, v, 10) catch {
        std.log.warn("{s}={s}: not a whole number; using {d}", .{ name, v, default });
        return default;
    };
}

test {
    _ = @import("log.zig");
    _ = @import("theme.zig");
    _ = @import("jsonc.zig");
    _ = @import("config.zig");
    _ = @import("watch.zig");
    _ = @import("commands.zig");
    _ = @import("remote.zig");
    _ = @import("files.zig");
    _ = @import("bench/stats.zig");
    _ = @import("bench/suite.zig");
    _ = @import("find.zig");
    _ = @import("decorations.zig");
    _ = @import("lsp/framing.zig");
    _ = @import("lsp/position.zig");
    // Language servers run on Linux only (pipes and processes by syscall).
    if (@import("builtin").os.tag == .linux) {
        _ = @import("lsp/Client.zig");
        _ = @import("lsp/Servers.zig");
    }
    _ = @import("find_bar.zig");
    _ = @import("syntax/lexer.zig");
    _ = @import("syntax/crash.zig");
    _ = @import("lines.zig");
    _ = @import("view.zig");
    _ = @import("rope.zig");
    if (@import("builtin").os.tag != .windows) _ = @import("mapped.zig"); // POSIX signals
    _ = @import("Buffer.zig");
    _ = @import("selection.zig");
    _ = @import("Editor.zig");
    _ = @import("text_commands.zig");
    _ = @import("Document.zig");
    _ = @import("keymap.zig");
    _ = @import("regex/class.zig");
    _ = @import("regex/syntax.zig");
    _ = @import("regex/compile.zig");
    _ = @import("regex/input.zig");
    _ = @import("regex/pike.zig");
    _ = @import("regex/literals.zig");
    _ = @import("regex/Regex.zig");
    _ = @import("project/glob.zig");
    _ = @import("project/ignore.zig");
    _ = @import("project/walk.zig");
    _ = @import("project/search.zig");
    _ = @import("project/replace.zig");
    _ = @import("syntax/tree_sitter.zig");
    _ = @import("syntax/Syntax.zig");
    _ = @import("syntax/Background.zig");
    _ = @import("syntax/highlight.zig");
    _ = @import("syntax/languages.zig");
}

test "the desktop entry names swala's app id, its icon and the files it opens" {
    const entry = @embedFile("desktop_entry");
    const has = struct {
        fn line(text: []const u8, want: []const u8) bool {
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |l| if (std.mem.eql(u8, l, want)) return true;
            return false;
        }
    }.line;
    try std.testing.expect(std.mem.startsWith(u8, entry, "[Desktop Entry]\n"));
    try std.testing.expect(has(entry, "Type=Application"));
    try std.testing.expect(has(entry, "Exec=swala %F"));
    try std.testing.expect(has(entry, "Icon=" ++ app_id));
    try std.testing.expect(has(entry, "StartupWMClass=" ++ app_id));
    try std.testing.expect(has(entry, "StartupNotify=true"));
    try std.testing.expect(std.mem.indexOf(u8, entry, "\nCategories=Development;TextEditor;") != null);
    try std.testing.expect(std.mem.indexOf(u8, entry, "\nMimeType=text/plain;") != null);
}

/// Opens a window as `main` does, in `env`, and gives the message for
/// the error it fails with.
fn noWindowFor(buf: []u8, env: *const std.process.Environ.Map) ![]const u8 {
    var diag: zui.Window.Diagnostics = .{};
    var w = zui.Window.openFromEnv(std.testing.allocator, env, "t", &diag) catch |e| {
        var out: std.Io.Writer = .fixed(buf);
        try noWindow(&out, std.testing.io, e, env, diag);
        try expectTwoLines(out.buffered());
        return out.buffered();
    };
    w.close();
    return error.TestUnexpectedResult;
}

/// What's wrong on one line, what to do on an indented second: short
/// enough to read in a TTY.
fn expectTwoLines(m: []const u8) !void {
    const first = std.mem.indexOfScalar(u8, m, '\n') orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, m[first + 1 ..], "  "));
    try std.testing.expectEqual(first + 1 + std.mem.indexOfScalar(u8, m[first + 1 ..], '\n').?, m.len - 1);
}

test "no window: a sentence saying what's missing for each reason, from the error it gives" {
    // zui's window is Wayland's only on Linux; elsewhere it has no Diagnostics.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var buf: [1024]u8 = undefined;

    // Over SSH, in a TTY or a container: no XDG_RUNTIME_DIR.
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    var m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: XDG_RUNTIME_DIR is not set"));
    _ = env.swapRemove("WAYLAND_DISPLAY");
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: XDG_RUNTIME_DIR is not set"));

    // An X11 session: a runtime folder, but no WAYLAND_DISPLAY (and no wayland-0).
    try env.put("XDG_RUNTIME_DIR", dir);
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: WAYLAND_DISPLAY is not set"));

    // A name with no socket behind it.
    try env.put("WAYLAND_DISPLAY", "wayland-9");
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: there is no Wayland socket at "));
    try std.testing.expect(std.mem.indexOf(u8, m, "/wayland-9") != null);

    // A socket left behind by a compositor that's gone: refused.
    const linux = std.os.linux;
    const fd: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    _ = try std.fmt.bufPrint(&addr.path, "{s}/wayland-8", .{dir});
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))));
    _ = linux.close(fd);
    try env.put("WAYLAND_DISPLAY", "wayland-8");
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: nothing answers at the Wayland socket "));

    // A name too long for a socket's path.
    const long: [200]u8 = @splat('w');
    try env.put("WAYLAND_DISPLAY", &long);
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: the Wayland socket's path"));

    // A compositor without what swala needs.
    buf = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try noWindow(&out, io, error.MissingGlobal, &env, .{ .missing_global = "xdg_wm_base" });
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "swala: the compositor lacks xdg_wm_base"));
    try expectTwoLines(out.buffered());
}

test "envNumber: a whole number, else the default" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("A", "42");
    try env.put("B", "lots");
    try std.testing.expectEqual(42, envNumber(&env, "A", 7));
    try std.testing.expectEqual(7, envNumber(&env, "B", 7));
    try std.testing.expectEqual(7, envNumber(&env, "C", 7));
}

test "#57: files not opened are named in the window, as many as fit" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    sayNotOpened(&view, "dir/a.txt", &.{ "dir/b.txt", "c.md" });
    // As given: two files of one name in two folders read apart.
    try std.testing.expectEqualStrings("Opened dir/a.txt only: swala opens one file at a time. Not opened: dir/b.txt, c.md.", view.notice.text());
    try std.testing.expectEqual(.info, view.notice.severity);
    try std.testing.expect(view.notice.revealed);

    // A launcher's whole folder: the first few named, the rest counted.
    var many: [200][*:0]const u8 = undefined;
    for (&many) |*m| m.* = "a-rather-long-file-name.txt";
    sayNotOpened(&view, "a.txt", &many);
    const t = view.notice.text();
    try std.testing.expect(std.mem.startsWith(u8, t, "Opened a.txt only: swala opens one file at a time. Not opened: a-rather-long-file-name.txt, "));
    try std.testing.expect(std.mem.endsWith(u8, t, " more."));
    try std.testing.expect(std.mem.indexOf(u8, t, "and ") != null);

    // A name too long to list: counted.
    const long: [400:0]u8 = @splat('x');
    sayNotOpened(&view, "a.txt", &.{ &long, "b" });
    try std.testing.expectEqualStrings("Opened a.txt only: swala opens one file at a time. Not opened: 2 files.", view.notice.text());

    // A name that isn't UTF-8 (Linux allows any bytes): shown with a
    // replacement character, the sentence whole.
    sayNotOpened(&view, "a.txt", &.{"caf\xe9.txt"});
    try std.testing.expectEqualStrings("Opened a.txt only: swala opens one file at a time. Not opened: caf\u{FFFD}.txt.", view.notice.text());
}
