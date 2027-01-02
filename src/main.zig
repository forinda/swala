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
const builtin = @import("builtin");
const zui = @import("zui");
const build_options = @import("build_options");
const suggest_bar = @import("view/suggest_bar.zig");
const plugin_install = @import("plugin_install.zig");
const plugin_index = @import("plugin_index.zig");
const log = @import("log.zig");
const Output = @import("output.zig").Output;
const plugin = @import("plugin.zig");
const plugin_cli = @import("plugin_cli.zig");
const icons = @import("icons.zig");
const iconSet = @import("icon_set.zig");
const languages = @import("syntax/languages.zig");
const suggest = @import("suggest.zig");
const View = @import("view.zig").View;
const configMod = @import("config.zig");
const watchMod = @import("watch.zig");
const themeMod = @import("theme.zig");
const SettingsWindow = @import("settings_window.zig").Window;
const env_probe = @import("env_probe.zig");
const layersMod = @import("layers.zig");
const Watch = watchMod.Watch;
const Keymap = @import("keymap.zig").Keymap;
const remote = @import("remote.zig");
const profiles = @import("terminal/profiles.zig");
const info = @import("info.zig");
const commands = @import("commands.zig");
const Buffer = @import("Buffer.zig");
const Files = @import("files.zig").Files;
const Servers = @import("lsp/Servers.zig");
const startup = @import("startup.zig");
const Startup = startup.Startup;

/// `swala --remote <command> [json]`: runs a command in the running
/// swala (`list_commands` lists them); the exit status says whether it ran.
fn remoteMain(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, rest: []const [*:0]const u8) u8 {
    if (rest.len < 1 or rest.len > 2) {
        std.debug.print("usage: swala --remote <command> [json arguments]\n       swala --remote list_commands\n", .{});
        return 2;
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = remote.socketPathIn(&buf, env) orelse {
        std.debug.print("swala: no socket: set {s} or SWALA_SOCKET\n", .{if (builtin.os.tag == .windows) "LOCALAPPDATA" else "XDG_RUNTIME_DIR"});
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

/// What the build says of itself (build.zig's options).
pub const build_info: info.Build = .{
    .version = build_options.version,
    .commit = build_options.commit,
    .date = build_options.build_date,
    .zui = build_options.zui_version,
    .tree_sitter = build_options.tree_sitter_version,
    .ghostty = build_options.ghostty_version,
};

/// `swala --info [--json] [--color always|never|auto]` (#317): swala,
/// its build and the system, with the art; the running swala's rows when
/// one answers over `--remote`.
fn infoMain(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, rest: []const [*:0]const u8) u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const flags = blk: {
        var list: std.ArrayList([]const u8) = .empty;
        for (rest) |r| list.append(a, std.mem.span(r)) catch return 1;
        break :blk info.parseFlags(list.items) orelse {
            std.debug.print("usage: swala --info [--json] [--color always|never|auto]\n", .{});
            return 2;
        };
    };
    var rows: std.ArrayList(info.Row) = .empty;
    gather(a, io, env, &rows) catch return 1;
    const stdout = std.Io.File.stdout();
    var buf: [4096]u8 = undefined;
    var w = stdout.writer(io, &buf);
    const title = "swala " ++ build_options.version;
    if (flags.json) {
        info.json(&w.interface, title, rows.items) catch return 1;
    } else {
        const tty = stdout.isTty(io) catch false;
        info.render(&w.interface, title, rows.items, info.pickColor(flags, tty, env), columns(stdout, env)) catch return 1;
    }
    w.interface.flush() catch return 1;
    return 0;
}

/// Every row `--info` prints: the build's, the system's, and the
/// running swala's when one answers.
fn gather(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, rows: *std.ArrayList(info.Row)) !void {
    try info.buildRows(a, rows, build_info);
    var root = std.Io.Dir.cwd().openDir(io, "/", .{}) catch null;
    defer if (root) |*r| r.close(io);
    const linux = builtin.os.tag == .linux;
    if (root) |r| try info.systemRows(a, io, rows, .{
        .root = r,
        .env = env,
        .parent = if (linux) std.os.linux.getppid() else null,
        .shell_version = if (linux) shellVersion(a, io, env) else null,
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = remote.socketPathIn(&path_buf, env) orelse return;
    // A swala stopped or busy: its rows left out, the rest printed.
    const reply = remote.callWithin(a, io, path, "info", null, info_ms) catch return;
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{}) catch return;
    if (value != .object) return;
    const result = value.object.get("result") orelse return;
    if (result != .array) return;
    for (result.array.items) |item| {
        if (item != .object) continue;
        const k = item.object.get("key") orelse continue;
        const l = item.object.get("label") orelse continue;
        const v = item.object.get("value") orelse continue;
        if (k != .string or l != .string or v != .string) continue;
        try rows.append(a, .{ .key = k.string, .label = l.string, .value = v.string });
    }
}

/// How long `--info` waits for the running swala's rows.
const info_ms = 1000;

/// `$SHELL --version`'s version, in at most half a second.
fn shellVersion(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    const sh = env.get("SHELL") orelse return null;
    if (!std.fs.path.isAbsolute(sh)) return null;
    const out = @import("format.zig").probe(a, io, &.{ sh, "--version" }, 500) orelse return null;
    return info.versionIn(out);
}

/// The terminal's width: `TIOCGWINSZ` on stdout, else `$COLUMNS`, else 80.
fn columns(stdout: std.Io.File, env: *const std.process.Environ.Map) usize {
    if (builtin.os.tag == .linux) {
        var ws: std.posix.winsize = undefined;
        const linux = std.os.linux;
        if (linux.errno(linux.ioctl(stdout.handle, linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS and ws.col > 0) return ws.col;
    }
    if (env.get("COLUMNS")) |c| {
        const n = std.fmt.parseInt(usize, c, 10) catch 0;
        if (n > 0) return n;
    }
    return 80;
}

/// swala's app id (reverse DNS, as the Desktop Entry spec names
/// `.desktop` files): set on the window, so desktops show the icon and
/// name of `share/applications/io.github.forinda.swala.desktop` and group
/// the window with its launcher.
pub const app_id = "io.github.forinda.swala";

/// Every message is compiled in; `log.logFn` filters at run time.
pub const std_options: std.Options = .{ .log_level = .debug, .logFn = log.logFn };

/// `swala --help` (#388).
pub const usage =
    \\usage: swala [options] [file | folder]...
    \\
    \\  swala                     the Welcome tab, or the folder's tabs from last time
    \\  swala <folder>            that folder as the project
    \\  swala <file>...           each file in a tab, the first shown
    \\  swala -- <file>...        files whose names start with -
    \\  swala --wait <file>...    open them, return once they're closed
    \\                            (git's editor: core.editor "swala --wait")
    \\  swala -n [<folder>]       a new window: the folder, or the Welcome tab
    \\                            (the last folder isn't reopened)
    \\
    \\options:
    \\  -h, --help                this text
    \\  -n, --new-window          a window of its own, nothing reopened
    \\  --version                 swala's version
    \\  --info [--json] [--color always|never|auto]
    \\                            the build, the system and a running swala's state
    \\  --remote <command> [json] run a command in the running swala
    \\  --remote list_commands    the commands it takes
    \\  --plugin check <folder>...           check plugins as swala reads them
    \\  --plugin install|update|remove <id>  plugins from the index
    \\  --plugin list                        the plugins installed
    \\
    \\environment:
    \\  SWALA_LOG=<scope>=<level>,...  log levels (err, warn, info, debug)
    \\  SWALA_LOG_FILE=<path>          where log lines go
    \\  SWALA_FONT=<family>            the editor's font, over config.json
    \\
    \\docs: https://swala.forinda.org/
    \\
;

/// What the command line asks for, once the modes before it are past.
const Arg = union(enum) {
    help,
    /// An option swala doesn't have.
    unknown: []const u8,
    /// Files or a folder to open (`--` left out).
    files: []const [*:0]const u8,
    /// `--wait` (#427): files to open, returning once they're closed
    /// (`--` left out).
    wait: []const [*:0]const u8,
    /// `-n`, `--new-window` (#552): a window of its own, given what to
    /// open (`--` left out) or nothing: the Welcome tab, the last folder
    /// not restored.
    new_window: []const [*:0]const u8,
};

/// Reads `args` (the program's name left out): only the first can be an
/// option; `--` makes the rest names, a lone `-` is one.
fn firstArg(args: []const [*:0]const u8) Arg {
    if (args.len == 0) return .{ .files = args };
    const first = std.mem.span(args[0]);
    if (std.mem.eql(u8, first, "--")) return .{ .files = args[1..] };
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) return .help;
    if (std.mem.eql(u8, first, "--wait")) {
        const rest = args[1..];
        return .{ .wait = if (rest.len > 0 and std.mem.eql(u8, std.mem.span(rest[0]), "--")) rest[1..] else rest };
    }
    if (std.mem.eql(u8, first, "--new-window") or std.mem.eql(u8, first, "-n")) {
        const rest = args[1..];
        return .{ .new_window = if (rest.len > 0 and std.mem.eql(u8, std.mem.span(rest[0]), "--")) rest[1..] else rest };
    }
    if (first.len > 1 and first[0] == '-') return .{ .unknown = first };
    return .{ .files = args };
}

/// `names` with the program's name `first` in front, as `main` reads
/// them; the caller frees it.
fn withProgram(gpa: std.mem.Allocator, first: [*:0]const u8, names: []const [*:0]const u8) ![]const [*:0]const u8 {
    const out = try gpa.alloc([*:0]const u8, names.len + 1);
    out[0] = first;
    @memcpy(out[1..], names);
    return out;
}

/// How often `swala --wait` asks the running swala whether its files
/// are still open, and how long it waits for an answer.
const wait_poll_ms = 200;
const wait_answer_ms = 10_000;

/// `swala --wait <file>...` (#427), as git runs its editor: each file
/// must be one that can be read (1 if not, saying which; 2 for a
/// folder). With a swala answering at the `--remote` socket, the files
/// open as tabs there and this returns once none of them is open there
/// any more (0; that swala gone counts as closed) or once one couldn't
/// be opened (1). Null when none answers: `main` opens a window of its
/// own, closed once the files are.
// ponytail: asked every `wait_poll_ms`; a reply held until the tabs
// close would hold up every other remote client (one at a time).
fn waitMain(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, names: []const [*:0]const u8) !?u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (names.len > remote.max_wait) {
        std.debug.print("swala: --wait takes at most {d} files\n", .{remote.max_wait});
        return 2;
    }
    var paths: std.json.Array = .init(a);
    for (names) |n| {
        const name = std.mem.span(n);
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, name, a) catch |e| {
            std.debug.print("swala: cannot read {s}: {t}\n", .{ name, e });
            return 1;
        };
        const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch |e| {
            std.debug.print("swala: cannot read {s}: {t}\n", .{ name, e });
            return 1;
        };
        if (st.kind == .directory) {
            std.debug.print("swala: --wait opens files, and {s} is a folder\n", .{name});
            return 2;
        }
        try paths.append(.{ .string = real });
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const socket = remote.socketPathIn(&buf, env) orelse return null;
    return waitRemote(gpa, io, socket, paths);
}

/// `waitMain`'s part over the socket at `path` (#427): null when no
/// swala answers there.
fn waitRemote(gpa: std.mem.Allocator, io: std.Io, path: []const u8, paths: std.json.Array) !?u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "paths", .{ .array = paths });
    const reply = remote.callWithin(a, io, path, "open", .{ .object = params }, wait_answer_ms) catch |e| switch (e) {
        error.Timeout => {
            std.debug.print("swala: the swala at {s} didn't answer\n", .{path});
            return 1;
        },
        else => return null,
    };
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{}) catch return 1;
    const serials = if (value == .object) if (value.object.get("result")) |r| if (r == .object) r.object.get("serials") else null else null else null;
    if (serials == null or serials.? != .array) {
        const err = if (value == .object) value.object.get("error") else null;
        const message = if (err != null and err.? == .object) err.?.object.get("message") else null;
        std.debug.print("swala: {s}\n", .{if (message != null and message.? == .string) message.?.string else "the files weren't opened"});
        return 1;
    }
    var ask: std.json.ObjectMap = .empty;
    try ask.put(a, "serials", serials.?);
    var poll: std.heap.ArenaAllocator = .init(gpa);
    defer poll.deinit();
    while (true) {
        try io.sleep(.fromMilliseconds(wait_poll_ms), .awake);
        _ = poll.reset(.retain_capacity);
        const left = remote.callWithin(poll.allocator(), io, path, "waiting", .{ .object = ask }, wait_answer_ms) catch |e| switch (e) {
            error.Timeout => continue, // busy: asked again
            else => return 0, // gone: its window closed
        };
        const v = std.json.parseFromSliceLeaky(std.json.Value, poll.allocator(), left, .{}) catch return 0;
        const n = if (v == .object) v.object.get("result") else null;
        if (n == null or n.? != .integer or n.?.integer <= 0) return 0;
    }
}

/// The process's arguments as NUL-terminated UTF-8 strings, on every system.
fn argvOf(arena: std.mem.Allocator, args: std.process.Args) ![]const [*:0]const u8 {
    if (builtin.os.tag != .windows) return args.vector;
    const all = try args.toSlice(arena);
    const out = try arena.alloc([*:0]const u8, all.len);
    for (all, out) |a, *o| o.* = a.ptr;
    return out;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    // #615: swala's folders on Windows, as XDG's variables (`layers`).
    if (builtin.os.tag == .windows) {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.process.executableDirPath(io, &dir_buf) catch 0;
        try layersMod.windowsPlaces(env, dir_buf[0..n]);
    }
    // Every system's arguments as UTF-8 (Windows hands over one UTF-16
    // command line, `args.vector` isn't argv there).
    const argv = try argvOf(init.arena.allocator(), init.minimal.args);
    // #580: glibc or musl, before any plugin is read (their downloads).
    @import("lsp/download.zig").libc = @import("lsp/download.zig").detectLibc(io, "");
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--remote")) {
        std.process.exit(remoteMain(gpa, io, env, argv[2..]));
    }
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--info")) {
        return infoMain(gpa, io, env, argv[2..]);
    }
    if (argv.len == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--version")) {
        try std.Io.File.stdout().writeStreamingAll(io, "swala " ++ build_options.version ++ "\n");
        return 0;
    }
    // `swala --plugin check <folder>...` (#97): each plugin checked as
    // swala reads it and as the plugins repo takes it; 1 on any problem.
    if (argv.len >= 3 and std.mem.eql(u8, std.mem.span(argv[1]), "--plugin") and std.mem.eql(u8, std.mem.span(argv[2]), "check")) {
        log.init(io, env, null);
        defer log.deinit();
        var bad: usize = 0;
        // `--shipped` (#513): read as swala's own, a composer's `default`
        // allowed; else as a user's, as the plugins repo takes them.
        const shipped = argv.len > 3 and std.mem.eql(u8, std.mem.span(argv[3]), "--shipped");
        const folders = argv[@as(usize, 3) + @intFromBool(shipped) ..];
        for (folders) |arg| {
            const folder = std.mem.trimEnd(u8, std.mem.span(arg), "/");
            const n = try plugin.check(gpa, io, folder, build_options.version, &plugin.targets, if (shipped) .distribution else .user);
            std.debug.print("{s}: {s}\n", .{ folder, if (n == 0) "ok" else "problems above" });
            bad += n;
        }
        if (folders.len == 0) std.debug.print("usage: swala --plugin check [--shipped] <folder>...\n", .{});
        return if (bad == 0 and folders.len > 0) 0 else 1;
    }
    // `swala --plugin probe <library> <symbol>` (#362): a grammar tried,
    // its queries on stdin; what swala runs before it loads one.
    if (argv.len == 5 and std.mem.eql(u8, std.mem.span(argv[1]), "--plugin") and std.mem.eql(u8, std.mem.span(argv[2]), "probe")) {
        return @import("syntax/probe.zig").childMain(gpa, io, std.mem.span(argv[3]), std.mem.span(argv[4]));
    }
    // `swala --plugin install|update|remove <id>`, `--plugin list` (#98).
    if (argv.len >= 3 and argv.len <= 4 and std.mem.eql(u8, std.mem.span(argv[1]), "--plugin")) {
        log.init(io, env, null);
        defer log.deinit();
        return if (try pluginCommand(gpa, io, env, std.mem.span(argv[2]), if (argv.len == 4) std.mem.span(argv[3]) else null)) 0 else 1;
    }
    const args_all = argv;
    // `swala --wait` (#427) with no swala running: this one's window
    // closes once its files are closed.
    var waiting = false;
    // `--new-window` (#552): what's named, or nothing reopened.
    var fresh = false;
    const args: []const [*:0]const u8 = switch (firstArg(args_all[1..])) {
        .help => {
            try std.Io.File.stdout().writeStreamingAll(io, usage);
            return 0;
        },
        .unknown => |opt| {
            std.debug.print("swala: unknown option {s}; swala --help lists them\n", .{opt});
            return 2;
        },
        .wait => |names| blk: {
            if (names.len == 0) {
                std.debug.print("usage: swala --wait <file>...\n", .{});
                return 2;
            }
            if (try waitMain(gpa, io, env, names)) |code| return code;
            waiting = true;
            break :blk try withProgram(gpa, args_all[0], names);
        },
        .new_window => |names| blk: {
            fresh = true;
            break :blk try withProgram(gpa, args_all[0], names);
        },
        // The program's name kept in front, as below reads it.
        .files => |names| if (names.len + 1 == args_all.len) args_all else try withProgram(gpa, args_all[0], names),
    };
    defer if (args.ptr != args_all.ptr) gpa.free(args);
    // Each part of the start timed from here (startup.zig).
    const phases: startup.Phases = .begin(io);
    log.init(io, env, if (args.len >= 2) std.mem.span(args[1]) else null);
    defer log.deinit();
    // The Output panel's channels (#361): swala's own lines from here on,
    // until every thread that logs has ended (the defers after these).
    var out: Output = .init(gpa);
    defer out.deinit();
    log.setOutput(&out);
    defer log.setOutput(null);
    // No file (a launcher with nothing chosen): an untitled document,
    // saved through the save dialog.
    // `swala <folder>`: that folder is the project, nothing opened in it
    // (an untitled document).
    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
    const folder = if (args.len >= 2) folderArg(io, std.mem.span(args[1]), &folder_buf) else null;
    const path: ?[]const u8 = if (args.len >= 2 and folder == null) std.mem.span(args[1]) else null;
    // A launcher passes every file chosen (`Exec=swala %F`): the first
    // shown, the rest opened in tabs behind it (below).
    // Made before the document: its line counter wakes the frame loop
    // when done (the document goes first, its counter joined).
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    // Settings, fonts, theme, syntax, the file, the view and its keys
    // (startup.zig); config.json and keymap.json are watched for changes
    // while swala runs.
    // #362: a plugin's grammar library tried in a child (this program,
    // `--plugin probe`) before it's loaded here; answers kept in the cache
    // folder. Set before anything opens a file.
    var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
    // #672: on Windows the exe's own path (no /proc there).
    var probe_exe: [std.fs.max_path_bytes]u8 = undefined;
    var probe_argv: [3][]const u8 = .{ "/proc/self/exe", "--plugin", "probe" };
    const probes = (builtin.os.tag == .linux or builtin.os.tag == .windows) and languages.Library.loads_grammars;
    if (comptime builtin.os.tag == .windows) {
        if (std.process.executablePath(io, &probe_exe)) |n| probe_argv[0] = probe_exe[0..n] else |_| probe_argv[0] = "";
    }
    if (comptime probes) if (probe_argv[0].len > 0) {
        const cache: ?[]const u8 = if (startup.cacheDir(&probe_buf, env.get("XDG_CACHE_HOME"), env.get("HOME"))) |d|
            std.fmt.bufPrint(probe_buf[d.len..], "{s}/grammars.txt", .{d}) catch null
        else
            null;
        languages.prober = .{ .io = io, .argv = &probe_argv, .cache = cache };
    };
    var s: Startup = undefined;
    s.init(gpa, io, env, &ui, path, phases, true) catch |e| switch (e) {
        error.CannotOpen => {
            std.debug.print("swala: cannot read {s}: {s}\n", .{ path.?, @errorName(s.open_error) });
            std.process.exit(1);
        },
        else => return e,
    };
    defer s.deinit();
    const view = &s.view;
    // Language servers for the files open (#46), in the working folder.
    const io_servers = io;
    // The project is the folder named (`swala <folder>`, `swala .`), else
    // none (#122): the working folder isn't taken for one. With no
    // arguments, the Welcome tab.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    // ponytail: with no project the language servers start in the file's
    // folder (the working one with none); per-file roots (the nearest
    // build file) would be better.
    const cwd_root = if (std.Io.Dir.cwd().realPathFile(io, if (path) |p| std.fs.path.dirname(p) orelse "." else ".", &root_buf)) |n| root_buf[0..n] else |_| "/";
    // No arguments: the last folder opened, if it's still there (#138),
    // unless Close Folder closed it (#636).
    const last: ?[]const u8 = if (args.len < 2 and !fresh and !view.recent.closed) for (view.recent.items()) |*e| {
        if (e.kind != .folder) continue;
        std.Io.Dir.cwd().access(io, e.path(), .{}) catch continue;
        break try gpa.dupe(u8, e.path());
    } else null else null;
    defer if (last) |l| gpa.free(l);
    const project = folder orelse last;
    const root = project orelse cwd_root;
    try startProject(view, project, folder != null);
    // The environment programs start with (#150): swala's own, the
    // login shell's once read (servers wait for it), each trusted
    // project's.
    var penv: env_probe.Env = .{ .gpa = gpa, .process = try env.clone(gpa) };
    defer penv.deinit();
    s.files.env = &penv;
    defer s.files.env = null;
    // #670: on Windows servers are the window's `Sources` children (servers
    // go before the Ui: `servers.deinit` runs first).
    var spawner: Servers.Spawner = .{ .io = io_servers, .gpa = gpa, .env = &penv, .config = &s.config, .sources = &ui.sources };
    var servers = try Servers.init(gpa, &s.config, &s.files, spawner.launch(), root);
    // #259: swala's own runtimes beside the user's plugins.
    var runtimes_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (plugin.userRoot(&runtimes_buf, s.places)) |plugins_dir| if (std.fs.path.dirname(plugins_dir)) |data| {
        servers.runtimes = std.fmt.bufPrint(runtimes_buf[plugins_dir.len..], "{s}/runtimes", .{data}) catch null;
    };
    // #505: schemas fetched from the web kept in the cache folder; a
    // `file:` schema read in the plugins' folders too.
    var schema_cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (startup.cacheDir(&schema_cache_buf, env.get("XDG_CACHE_HOME"), env.get("HOME"))) |c|
        servers.schema_cache = std.fmt.bufPrint(schema_cache_buf[c.len..], "{s}/schemas", .{c}) catch null;
    // #633: `${storage}`, a plugin server's own folder per project.
    var storage_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (@import("syntax/crash.zig").stateDir(&storage_buf, env.get("XDG_STATE_HOME"), env.get("HOME"))) |st|
        servers.storage = std.fmt.bufPrint(storage_buf[st.len..], "{s}/storage", .{st}) catch null;
    var share_arena: std.heap.ArenaAllocator = .init(gpa);
    defer share_arena.deinit();
    {
        const rs = try plugin.roots(share_arena.allocator(), s.places);
        const paths = try share_arena.allocator().alloc([]const u8, rs.len);
        for (rs, paths) |r, *o| o.* = r.path;
        servers.schema_share = paths;
    }
    defer servers.deinit();
    const probe: ?*env_probe.Probe = if (env_probe.wanted(io, env)) env_probe.Probe.start(gpa, io, env.get("SHELL").?, env.get("HOME") orelse "/", env, env_probe.timeout_ms, nowMs(io), .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            @as(*zui.Ui, @ptrCast(@alignCast(ctx))).wake();
        }
    }.call }) catch |e| blk: {
        std.log.info("the login shell's environment not read: {t}", .{e});
        break :blk null;
    } else null;
    servers.hold = probe != null;
    // Ended here if the start fails before `App` takes it (its thread
    // wakes `ui`, which goes after it).
    var probe_owned = probe;
    defer if (probe_owned) |p| if (p.finish()) |map| {
        var m = map;
        m.deinit();
    } else |_| {};
    view.servers = &servers;
    view.output = &out;
    servers.output = &out;
    view.plugin_panels.output = &out;
    // The project's session (#138): its tabs back; with no arguments and
    // none, the Welcome tab.
    // Views where `layout.views` puts them first (#497 review), so the
    // session's side views come back in their own places.
    view.places = s.config.options.views;
    const restored = try @import("session.zig").restore(view);
    if (args.len < 2 and !restored) try view.showWelcome();
    // What's New after an update (#586): version.txt in the state folder
    // remembered every run; the notes shown unless turned off.
    // Looked at by Startup.init before this run wrote any state; not
    // as git's editor (`--wait`), which leaves it for a run of its own.
    if (s.state_dir) |d| if (!waiting) {
        @import("release_notes.zig").remember(io, d, build_options.version);
        switch (s.upgrade) {
            .none => {},
            .since => |since| if (s.config.options.release_notes_show_on_update) try view.openNotes(since, false, path != null),
        }
    };
    if (args.len > 2) {
        const failed = try s.files.openAll(gpa, args[2..]);
        defer gpa.free(failed);
        if (waiting and failed.len > 0) {
            std.debug.print("swala: cannot read {s}\n", .{failed[0]});
            return 1;
        }
        if (failed.len > 0) sayNotOpened(view, failed);
    }
    // #427: the files `--wait` waits for, by their openings' serials.
    var wait_for: std.ArrayList(u64) = .empty;
    defer wait_for.deinit(gpa);
    if (waiting) for (args[1..]) |name| if (s.files.find(std.mem.span(name))) |o| try wait_for.append(gpa, o.serial);
    // None of them open (the session closed them?): nothing to wait for,
    // and git would read a file no one saw.
    if (waiting and wait_for.items.len == 0) {
        std.debug.print("swala: cannot open {s}\n", .{args[1]});
        return 1;
    }

    // The file shown now: the session (#138) may have closed the one
    // opened first (`s.opened`), so it isn't read past here.
    const shown: ?*Files.Open = for (s.files.list.items) |o| {
        if (view.document == &o.doc) break o;
    } else null;
    var title_buf: [256]u8 = undefined;
    const title = if (view.welcome_shown or shown == null) "swala" else shown.?.doc.title(&title_buf) catch "swala";
    var diag: WindowDiagnostics = .{};
    var window = zui.Window.openFromEnv(gpa, env, title, &diag) catch |e| {
        var err_buf: [512]u8 = undefined;
        var err_out = std.Io.File.stderr().writer(io, &err_buf);
        noWindow(&err_out.interface, io, e, env, diag) catch {};
        err_out.interface.flush() catch {};
        // Returned, not exited: the defers stop a parse under way, so its
        // grammar's crash flag comes down (else the next start wouldn't
        // run that grammar).
        return 1;
    };
    // XCompose's dead keys and compose sequences: Wayland's and X11's
    // (Windows composes in its own input method).
    if (builtin.os.tag == .linux) window.setComposeEnv(.{
        .xcomposefile = env.get("XCOMPOSEFILE"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
        .home = env.get("HOME"),
        .lc_all = env.get("LC_ALL"),
        .lc_ctype = env.get("LC_CTYPE"),
        .lang = env.get("LANG"),
    });
    // The cursor theme: X11 draws themed cursors only from it (without,
    // the window shows the X server's root cursor, a crosshair on some);
    // Wayland when the compositor lacks cursor-shape-v1.
    if (builtin.os.tag == .linux) {
        // ponytail: zui exports no name for its `xcursor.Env`; taken from
        // `setCursorEnv`'s parameter (the same type on both backends).
        const CursorEnv = @typeInfo(@TypeOf(zui.wayland.Window.setCursorEnv)).@"fn".param_types[1].?;
        const cursor_env: CursorEnv = .{
            .theme = env.get("XCURSOR_THEME"),
            .size = env.get("XCURSOR_SIZE"),
            .path = env.get("XCURSOR_PATH"),
            .home = env.get("HOME"),
            .xdg_data_home = env.get("XDG_DATA_HOME"),
            .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
        };
        switch (window) {
            inline else => |*w| w.setCursorEnv(cursor_env) catch |e| std.log.scoped(.swala).warn("cursor theme not set: {t}", .{e}),
        }
    }
    defer window.close();
    // Desktops show the desktop entry's name and icon for the window.
    // ponytail: on Windows no app id, activation token or minimum height:
    // zui's Win32 window has none of the three (Windows groups windows by
    // the exe); a zui issue for its setLimits when a short window matters.
    if (builtin.os.tag == .linux) {
        window.setAppId(app_id) catch |e| std.log.warn("app id not set: {t}", .{e});
        // Started by a launcher (StartupNotify): its token brings the window
        // to the front (xdg-activation), else the desktop may only say "ready".
        if (env.get("XDG_ACTIVATION_TOKEN")) |token| window.activate(token) catch |e| std.log.warn("not activated: {t}", .{e});
        window.setLimits(.{ .min_height = 120 }) catch |e| std.log.warn("window limits not set: {t}", .{e});
    }
    s.phases.mark(io, .window);
    // Screen readers (Orca) read the window when the accessibility bus
    // is there (zui's AT-SPI bridge; none: logged at info).
    // ponytail: none on Windows: zui's Ui has no UI Automation bridge yet
    // (forinda/z-ui#331).
    var a11y: ?zui.atspi.Bridge = if (builtin.os.tag == .linux) try zui.atspi.Bridge.open(gpa, env, "swala") else null;
    defer if (a11y) |*b| b.deinit();
    if (builtin.os.tag == .linux) ui.accessibility = if (a11y) |*b| b else null;
    // The desktop's settings (portals): high contrast (the window's
    // colors; the syntax colors stay the theme's: #55),
    // reduced motion, caret blink, double-click time. The theme stays
    // config.json's.
    // ponytail: the desktop's dark or light style and its accent aren't
    // followed (zui follows both or neither): the syntax colors are
    // resolved once from the theme (highlight.Set); a "theme": "system"
    // would rebuild them when the desktop changes.
    ui.follow_system = false;
    // One row for the logo, menus, title and window buttons where swala
    // draws the frame (#135).
    ui.title_bar = .app;
    try ui.connectDesktop(env);
    // Built with -Ddebug-server: tests and agents drive swala over a socket.
    var debug: zui.DebugServer = undefined;
    // ponytail: Linux only (its socket in XDG_RUNTIME_DIR by pid).
    if (build_options.debug_server and builtin.os.tag == .linux) {
        var debug_path: [108]u8 = undefined;
        const dir = env.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        const p = try std.fmt.bufPrint(&debug_path, "{s}/swala-{d}.sock", .{ dir, std.os.linux.getpid() });
        debug = try zui.DebugServer.listen(gpa, p);
        ui.debug = &debug;
        std.log.info("debug server listening on {s}", .{p});
    }
    defer if (build_options.debug_server) debug.deinit();
    // New windows (#552): swala started again, each reaped once it ends.
    var windows: @import("new_window.zig").Spawner = .{ .io = io, .gpa = gpa };
    defer windows.deinit();
    view.window_launcher = windows.launcher();
    // Audio pages (#659) reach the sound server as the desktop's apps do.
    view.audio_options.env = .{ .pulse_server = env.get("PULSE_SERVER"), .pulse_runtime_path = env.get("PULSE_RUNTIME_PATH"), .xdg_runtime_dir = env.get("XDG_RUNTIME_DIR"), .pulse_cookie = env.get("PULSE_COOKIE"), .xdg_config_home = env.get("XDG_CONFIG_HOME"), .home = env.get("HOME") };
    var app: App = .{ .windows = &windows, .gpa = gpa, .io = io, .view = view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = if (shown) |o| o.languageName() else null, .files = &s.files, .ui = &ui, .phases = &s.phases, .servers = &servers, .themes = &s.themes, .theme = &s.theme, .startup = &s, .user_path = s.layers.user_path, .penv = &penv, .probe = probe, .spawner = &spawner, .shell = env_probe.projectShell(env), .env = env };
    defer app.settings.deinit(gpa);
    defer if (app.families) |fs| gpa.free(fs);
    // Its watch stopped before the Ui it wakes goes (#483).
    defer app.project.deinit(io, gpa);
    defer if (app.snippet_set) |*ss| ss.deinit();
    if (waiting) {
        app.wait = wait_for;
        wait_for = .empty;
    }
    defer if (app.wait) |*w| w.deinit(gpa);
    probe_owned = null; // the app's now
    defer app.stopProbe();
    // For timing a start (hyperfine): the run ends once the first frame
    // is shown.
    app.exit_after_first = std.mem.eql(u8, env.get("SWALA_STARTUP_EXIT") orelse "", "1");
    view.shown = .{ .ctx = &app, .call = App.shown };
    try app.setPanels();
    try app.apply();
    app.useIcons();
    defer app.dropIcons();
    if (shown) |o| try app.suggestFor(o);
    const wake_ui: @import("watch.zig").Done = .{ .ctx = &ui, .call = struct {
        fn call(ctx: *anyopaque) void {
            const u: *zui.Ui = @ptrCast(@alignCast(ctx));
            u.wake();
        }
    }.call };
    const watch: ?*Watch = if (s.layers.len > 0) try Watch.start(gpa, io, s.layers.dirs(), configMod.file_name, 1000, s.config_seen, wake_ui) else null;
    defer if (watch) |w| w.stop(gpa);
    const watch_keys: ?*Watch = if (s.layers.len > 0) try Watch.start(gpa, io, s.layers.dirs(), Keymap.file_name, 1000, s.keys_seen, wake_ui) else null;
    defer if (watch_keys) |w| w.stop(gpa);
    app.watch = watch;
    app.watch_keys = watch_keys;
    // The plugins folders (#275): plugins installed from the command line
    // while swala runs.
    var roots_arena: std.heap.ArenaAllocator = .init(gpa);
    defer roots_arena.deinit();
    const plugin_roots = blk: {
        const rs = try plugin.roots(roots_arena.allocator(), s.places);
        const paths = try roots_arena.allocator().alloc([]const u8, rs.len);
        for (rs, paths) |r, *x| x.* = r.path;
        break :blk paths;
    };
    const watch_plugins = try Watch.startPlugins(gpa, io, plugin_roots, 1000, s.plugins_seen, wake_ui);
    defer watch_plugins.stop(gpa);
    app.watch_plugins = watch_plugins;

    // Run File's copies of untitled files a swala that's gone left (#689).
    @import("view/run_file.zig").sweepCopies(io, env);

    // Commands from other programs (`swala --remote`, remote.zig): run on
    // the server's thread while no frame is being built.
    var remote_buf: [std.fs.max_path_bytes]u8 = undefined;
    const server: ?*remote.Server = if (remote.socketPathIn(&remote_buf, env)) |p|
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
    defer if (server) |srv| srv.stop();
    // git's editor for a rebase started here (#430): this swala, reached
    // through the socket it serves; a path a shell can't take quoted, none.
    var editor_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    var sock_abs_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    if (server != null) {
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.process.executablePath(io, &exe_buf)) |n| {
            if (std.mem.indexOfScalar(u8, exe_buf[0..n], '\'') == null) if (std.fmt.bufPrint(&editor_buf, "'{s}' --wait", .{exe_buf[0..n]})) |cmd| {
                // Absolute: git runs the editor in the repository's folder,
                // not this one (#684 review).
                const sock = remote.socketPathIn(&remote_buf, env).?;
                if (std.fs.path.isAbsolute(sock)) {
                    app.view.git_editor = cmd;
                    app.view.remote_socket = sock;
                } else if (std.Io.Dir.cwd().realPathFile(io, ".", &sock_abs_buf)) |cwd_len| {
                    if (std.fmt.bufPrint(sock_abs_buf[cwd_len..], "{c}{s}", .{ std.fs.path.sep, sock })) |tail| {
                        app.view.git_editor = cmd;
                        app.view.remote_socket = sock_abs_buf[0 .. cwd_len + tail.len];
                    } else |_| {}
                } else |_| {}
            } else |_| {};
        } else |e| std.log.info("rebase: swala's own path unknown ({t}): no rebase from here", .{e});
    }
    s.phases.mark(io, .servers);
    // A close is the view's to answer: "Save Changes?" when a document
    // has unsaved changes (#60).
    ui.confirm_close = true;
    try ui.run(io, &window, &app, App.build);
    app.startupDone();
    return 0;
}

/// The frame loop's app: the view, and config.json reloaded when it
/// changes.
const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    view: *View,
    config: *configMod.Config,
    /// The theme's variants, and the one drawn (highlighters point at it):
    /// `followScheme` copies the variant the desktop asks for into it.
    themes: ?*themeMod.Pair = null,
    theme: ?*themeMod.Theme = null,
    /// The scheme `theme` was last set for (null: not yet).
    scheme: ?zui.Theme.Scheme = null,
    /// The desktop asks for high contrast, as last followed (#269).
    contrast: bool = false,
    /// The folders settings are read from (layers.zig).
    layers: []const configMod.Layer,
    /// The plugins found at startup (plugin.zig).
    plugins: ?*const @import("plugin.zig").Set = null,
    /// The user's settings folder, there or not (`Layers.user_path`).
    user_path: ?[]const u8 = null,
    /// The settings window (#82).
    settings: SettingsWindow = .{},
    /// The installed font families for the settings' font picker (#267),
    /// made from the catalog when first shown; owned.
    families: ?[]const @import("settings_window.zig").Family = null,
    /// The document's language, for its tab width.
    language: ?[]const u8,
    /// `panel.position` as `apply` last copied it into the view (#495).
    panel_seen: ?configMod.PanelPosition = null,
    /// `layout.views` as `apply` last copied it into the view (#497).
    views_seen: ?configMod.ViewPlaces = null,
    watch: ?*Watch = null,
    /// keymap.json's.
    watch_keys: ?*Watch = null,
    /// How often the folder's `.swala/config.json` is looked at (#483).
    project_watch_ms: i64 = 1000,
    /// The plugins folders (#275).
    watch_plugins: ?*Watch = null,
    /// The snippets offered (#558), read again when their files change
    /// (looked at once a second: `followSnippets`).
    snippet_set: ?@import("snippets.zig").Set = null,
    snippets_checked_ms: i64 = 0,
    /// The folder, trust and plugin files the snippet set was read for.
    snippets_key: u64 = 0,
    /// New windows started (#552), reaped each frame.
    windows: ?*@import("new_window.zig").Spawner = null,
    /// Plugins changed while config.json didn't read (#298 review): the
    /// settings and servers refreshed once it does.
    plugins_pending: bool = false,
    /// Held while a frame is built or a remote command runs.
    lock: std.Io.Mutex = .init,
    /// #427: started by `swala --wait`, the openings (`Files.Open.serial`)
    /// its window waits for: its own, then those other `--wait`s opened
    /// here; once none is open the window closes (`waitOver`). Null in a
    /// swala started otherwise.
    wait: ?std.ArrayList(u64) = null,
    /// The window was asked to close for it, once.
    wait_ended: bool = false,
    /// Wakes the frame loop after a remote command.
    ui: ?*zui.Ui = null,
    /// The files open (null in tests of the app's settings).
    files: ?*Files = null,
    /// What the fonts are loaded into (`Startup.setFont`).
    startup: ?*Startup = null,
    /// Their language servers: polled before the view, sent the
    /// frame's edits after it.
    servers: ?*Servers = null,
    /// The start's phases (startup.zig): logged once the first frame
    /// is shown (null: not timed).
    phases: ?*startup.Phases = null,
    /// `SWALA_STARTUP_EXIT=1`: the run ends once the first frame is
    /// shown, for timing a start from outside (`hyperfine`).
    exit_after_first: bool = false,
    /// The first build began (the `run` phase ended).
    built: bool = false,
    /// The startup line was logged.
    logged: bool = false,
    /// The folder open's own settings layer (`.swala/`, #152).
    project: ProjectLayer = .{},
    /// The environments programs start with (#150); null in tests that
    /// don't read one.
    penv: ?*env_probe.Env = null,
    /// The login shell asked for its environment, running.
    probe: ?*env_probe.Probe = null,
    /// The folder `probe` runs in; null: the app's own (`$HOME`).
    probe_root: ?[]u8 = null,
    /// A trusted folder waiting for its probe.
    want_probe: ?[]u8 = null,
    /// The "reading" note was said.
    probe_said: bool = false,
    /// The language servers' launch: where they start.
    spawner: ?*Servers.Spawner = null,
    /// The shell asked (`$SHELL`), for the project probes.
    shell: ?[]const u8 = null,
    /// swala's environment, for what About says (#317).
    env: ?*const std.process.Environ.Map = null,
    /// `$SHELL --version`'s version, asked once for About; "" for none.
    about_shell: ?[]const u8 = null,
    about_shell_buf: [32]u8 = undefined,

    const ProjectLayer = struct {
        /// The folder last seen open (the view's `project_root`).
        root: ?[]u8 = null,
        /// Its `.swala/`, when there is one.
        dir: ?std.Io.Dir = null,
        /// Its settings that run programs apply (`trust.zig`).
        trusted: bool = false,
        all: [layersMod.max_layers + 1]configMod.Layer = undefined,
        /// The settings without this layer (#345: the settings' User
        /// tab), read when the settings first show after a reload.
        // ponytail: a second read of every layer, a lower layer's
        // mistakes logged twice; `loadWith` keeping each layer's values
        // would serve both tabs from one read.
        user_config: ?configMod.Config = null,
        /// The folder itself, and the watch on its `.swala/config.json`
        /// (#483).
        root_dir: ?[1]std.Io.Dir = null,
        watch: ?*Watch = null,

        fn dropUserConfig(p: *ProjectLayer) void {
            if (p.user_config) |*c| c.deinit();
            p.user_config = null;
        }

        fn deinit(p: *ProjectLayer, io: std.Io, gpa: std.mem.Allocator) void {
            p.dropUserConfig();
            if (p.watch) |w| w.stop(gpa); // before its folder closes
            if (p.root_dir) |*d| d[0].close(io);
            if (p.dir) |*d| d.close(io);
            if (p.root) |r| gpa.free(r);
            p.* = .{};
        }
    };

    /// The layers config.json is read from: the folder open's last.
    fn layersNow(app: *App) []const configMod.Layer {
        // A `.swala/` made since the folder opened (#345: the settings'
        // Folder tab writes it): read from now on.
        if (app.project.dir == null) if (app.project.root) |r| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}/.swala", .{r})) |sub| {
                app.project.dir = std.Io.Dir.cwd().openDir(app.io, sub, .{}) catch null;
            } else |_| {}
        };
        const d = app.project.dir orelse return app.layers;
        const n = @min(app.layers.len, layersMod.max_layers);
        @memcpy(app.project.all[0..n], app.layers[0..n]);
        app.project.all[n] = .{ .dir = d, .path = ".swala", .kind = .project, .trusted = app.project.trusted };
        return app.project.all[0 .. n + 1];
    }

    /// A trusted folder's probe, when one waits and none runs.
    fn startProbe(app: *App) void {
        if (app.probe != null) return;
        const root = app.want_probe orelse return;
        const pe = app.penv orelse return;
        const shell = app.shell orelse return;
        app.want_probe = null;
        const base = if (pe.login) |*m| m else &pe.process;
        app.probe = env_probe.Probe.start(app.gpa, app.io, shell, root, base, env_probe.timeout_ms, nowMs(app.io), if (app.ui) |u| .{ .ctx = u, .call = struct {
            fn call(ctx: *anyopaque) void {
                @as(*zui.Ui, @ptrCast(@alignCast(ctx))).wake();
            }
        }.call } else null) catch |e| {
            std.log.info("{s}: its environment not read: {t}", .{ root, e });
            app.gpa.free(root);
            return;
        };
        app.probe_root = root;
        if (app.servers) |s| s.hold = true;
    }

    /// Takes a finished probe's environment, says a slow or failed one,
    /// starts the next and lets the servers start once none runs. The
    /// milliseconds until a frame should look again, if it should.
    fn pollProbe(app: *App, now_ms: i64) !?u32 {
        const p = app.probe orelse return null;
        if (!p.finished()) {
            if (p.slow(now_ms) and !app.probe_said) {
                app.probe_said = true;
                app.view.say(.info, "Reading the environment from your login shell ({s})…", .{std.fs.path.basename(p.shell)});
            }
            return if (app.probe_said) null else @intCast(@max(1, p.started_ms + env_probe.slow_ms - now_ms));
        }
        app.probe = null;
        const root = app.probe_root;
        app.probe_root = null;
        defer if (root) |r| app.gpa.free(r);
        const said = app.probe_said;
        app.probe_said = false;
        const shell = std.fs.path.basename(p.shell);
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}", .{shell}) catch "the shell";
        if (p.finish()) |map| {
            if (app.penv) |pe| {
                if (root) |r| {
                    // Trust may have been taken back while it ran: a
                    // folder no longer trusted keeps none.
                    if (app.view.trusts(r)) try pe.putProject(r, map) else {
                        var m = map;
                        m.deinit();
                    }
                } else {
                    if (pe.login) |*old| old.deinit();
                    pe.login = map;
                }
            } else {
                var m = map;
                m.deinit();
            }
            if (said) app.view.notice.revealed = false;
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => app.view.say(.warning, "Your login shell ({s}) took over {d} s to give its environment; programs start without what it sets.", .{ name, env_probe.timeout_ms / 1000 }),
            error.Failed => app.view.say(.warning, "Your login shell's ({s}) environment couldn't be read (swala's log says why); programs start without what it sets.", .{name}),
        }
        app.startProbe();
        if (app.probe == null) if (app.servers) |s| s.release();
        return null;
    }

    /// Waits for a probe still running (at most its timeout) and drops
    /// what's left.
    fn stopProbe(app: *App) void {
        if (app.probe) |p| if (p.finish()) |map| {
            var m = map;
            m.deinit();
        } else |_| {};
        app.probe = null;
        if (app.probe_root) |r| app.gpa.free(r);
        if (app.want_probe) |r| app.gpa.free(r);
        app.probe_root = null;
        app.want_probe = null;
    }

    /// Another folder open, or its trust changed: its settings read
    /// again, and the question asked when some wait for its trust.
    fn followProject(app: *App) !void {
        const v = app.view;
        const now = v.project_root;
        const same = if (app.project.root) |r| now != null and std.mem.eql(u8, r, now.?) else now == null;
        if (same and !v.trust_changed) return;
        const trust_changed = v.trust_changed;
        v.trust_changed = false;
        if (!same) {
            // Another folder: its panel position in force whatever was
            // moved in the last (#556 review).
            app.panel_seen = null;
            app.views_seen = null;
            app.project.deinit(app.io, app.gpa);
            if (now) |r| {
                app.project.root = try app.gpa.dupe(u8, r);
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "{s}/.swala", .{r})) |sub| {
                    app.project.dir = std.Io.Dir.cwd().openDir(app.io, sub, .{}) catch null;
                } else |_| {}
                app.watchFolderConfig();
            }
        }
        app.project.trusted = if (now) |r| v.trusts(r) else false;
        if (app.servers) |sv| sv.trusted = app.project.trusted; // #505: remote schemas
        if (app.spawner) |sp| sp.root = app.project.root;
        // The folder's own environment (#150): read when trusted, gone
        // when not.
        if (app.penv) |pe| if (app.project.root) |r| {
            if (!app.project.trusted) {
                pe.removeProject(r);
                // One waiting to start is dropped; one running is
                // checked again when it ends (`pollProbe`).
                if (app.want_probe) |w| if (std.mem.eql(u8, w, r)) {
                    app.gpa.free(w);
                    app.want_probe = null;
                };
            } else if (!pe.projects.contains(r)) {
                if (app.want_probe) |w| app.gpa.free(w);
                app.want_probe = try app.gpa.dupe(u8, r);
                app.startProbe();
            }
        };
        // Another folder, or its trust changed: its settings whatever the
        // last ones were, so a trust taken back never leaves settings
        // made under it in use; failing that, its servers go.
        const reloaded = app.reloadWith(if (!same or trust_changed) .folder else .edit);
        if (std.meta.isError(reloaded) and !app.project.trusted) {
            app.config.language_servers = &.{};
            app.config.add_ons = &.{}; // #403: every server that runs a program
        }
        // Servers started under the last trust stop, and start again from
        // the settings now in force (#182).
        if (trust_changed) if (app.servers) |sv| try sv.restart(if (app.ui) |u| &u.sources else null);
        _ = try reloaded;
        v.askTrust(if (app.project.trusted) &.{} else app.config.gated);
    }

    /// An open file is shown (`View.shown`): its language's options.
    fn shown(ctx: *anyopaque, o: *Files.Open) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.language = o.languageName();
        app.apply() catch |e| std.log.warn("{s}: options not applied: {t}", .{ o.doc.path, e });
        app.suggestFor(o) catch |e| std.log.warn("{s}: no plugin suggested: {t}", .{ o.doc.path, e });
    }

    /// The plugin for a file swala can't color or has no server for (#217).
    fn suggestFor(app: *App, o: *const Files.Open) error{OutOfMemory}!void {
        if (o.doc.isUntitled()) return;
        var ids: [64][]const u8 = undefined;
        var n: usize = 0;
        if (app.plugins) |set| for (set.plugins) |p| {
            if (n == ids.len) break;
            ids[n] = p.id;
            n += 1;
        };
        try @import("view/suggest_bar.zig").consider(app.view, .{
            .name = std.fs.path.basename(o.doc.path),
            .language = o.languageName(),
            .has_server = Servers.setFor(app.config, o) != null,
        }, .{ .installed = ids[0..n], .disabled = app.config.plugins_off }, build_options.version);
    }

    fn handler(app: *App, ui: *zui.Ui) remote.Handler {
        app.ui = ui;
        return .{ .ctx = app, .list = commands.list_json, .run = runRemote, .info = remoteInfo, .open = remoteOpen, .waiting = remoteWaiting };
    }

    /// The running swala's facts (#317), for About and `swala --info`.
    fn running(app: *App, a: std.mem.Allocator) error{OutOfMemory}!info.Running {
        const root = std.Io.Dir.cwd();
        var r: info.Running = .{
            .font = app.config.font,
            .font_size = app.config.options.font_size,
            .theme = switch (app.scheme orelse .dark) {
                .light => app.config.theme.light,
                .dark => app.config.theme.dark,
            },
            .dark = (app.scheme orelse .dark) == .dark,
            .high_contrast = app.contrast,
            .keymap = @tagName(app.config.keymap_preset),
            .home = if (app.env) |e| e.get("HOME") else null,
        };
        if (if (app.env) |e| e.get("SWALA_FONT") else null) |f| if (f.len > 0) {
            r.font = f;
        };
        if (try info.read(a, app.io, root, "/proc/self/status")) |t| r.rss_kib = info.residentKib(t);
        const up = if (try info.read(a, app.io, root, "/proc/uptime")) |t| info.uptime(t) else null;
        if (up) |u| if (try info.read(a, app.io, root, "/proc/self/stat")) |t| {
            r.up_secs = info.processUp(t, u);
        };
        if (app.view.files) |fs| r.files = fs.list.items.len;
        if (app.servers) |svs| {
            var names: std.ArrayList([]const u8) = .empty;
            for (svs.servers.items) |sv| {
                if (sv.client.state != .ready) continue;
                const said = sv.client.serverInfo();
                try names.append(a, if (said.len > 0) try a.dupe(u8, said) else std.fs.path.basename(sv.argv[0]));
            }
            r.servers = names.items;
        }
        var ids: std.ArrayList([]const u8) = .empty;
        for (app.config.enabled) |pl| try ids.append(a, pl.id);
        r.plugins = ids.items;
        var layers: std.ArrayList(info.Layer) = .empty;
        // The most specific first, as people look for theirs.
        // The folder open's own (`.swala/`) too, named under it.
        const all = app.layersNow();
        var i = all.len;
        while (i > 0) {
            i -= 1;
            const l = all[i];
            const path = if (l.kind == .project) if (app.view.project_root) |folder| try std.fs.path.join(a, &.{ folder, l.path }) else l.path else l.path;
            try layers.append(a, .{ .path = path, .kind = @tagName(l.kind) });
        }
        r.layers = layers.items;
        if (app.view.project_root) |folder| {
            r.folder = folder;
            r.trusted = app.view.trust.trusts(folder);
            var repo_opt = @import("git/Repo.zig").discover(app.gpa, app.io, folder, .{}) catch null;
            if (repo_opt) |*repo| {
                defer repo.deinit();
                var buf: [512]u8 = undefined;
                if (repo.head(&buf)) |h| {
                    if (h.branch) |b| r.branch = try a.dupe(u8, b);
                } else |_| {}
            }
        }
        return r;
    }

    fn remoteInfo(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        var rows: std.ArrayList(info.Row) = .empty;
        try info.runningRows(arena, &rows, try app.running(arena));
        return std.json.Stringify.valueAlloc(arena, rows.items, .{});
    }

    /// `open` (#427): each file shown in a tab, as a launch would; a
    /// `--wait` window waits for them too.
    fn remoteOpen(ctx: *anyopaque, arena: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        defer if (app.ui) |u| u.wake();
        const fs = app.files orelse return "this swala has no tabs";
        // Review Changes would hide the file's text (#478 review), and
        // its list held the keys: the text takes them next frame.
        if (app.view.review.shown and app.view.review.held_focus) app.view.focus_text = true;
        app.view.review.shown = false;
        for (paths, serials) |p, *serial| {
            const opened = app.view.openFile(p) catch false;
            const o = (if (opened) fs.find(p) else null) orelse
                return std.fmt.allocPrint(arena, "{s}: not opened (swala's log says why)", .{p}) catch "a file wasn't opened";
            serial.* = o.serial;
            if (app.wait) |*w| w.append(app.gpa, o.serial) catch {};
        }
        return null;
    }

    /// `waiting` (#427): how many of `serials` still have a tab.
    fn remoteWaiting(ctx: *anyopaque, serials: []const u64) usize {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        const fs = app.files orelse return 0;
        var n: usize = 0;
        for (serials) |serial| n += @intFromBool(fs.bySerial(serial) != null);
        return n;
    }

    /// #427: a `--wait` window's files all closed, its close not yet
    /// asked for.
    fn waitOver(app: *const App) bool {
        const w = app.wait orelse return false;
        const fs = app.files orelse return false;
        if (app.wait_ended) return false;
        for (w.items) |serial| if (fs.bySerial(serial) != null) return false;
        return true;
    }

    fn runRemote(ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) remote.Reply {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        defer if (app.ui) |u| u.wake();
        // Each command's `who` (#482): trust given, a shell opened, a
        // force push only at the window; what reaches a remote or runs a
        // repository's hooks only in a trusted folder; piping as config
        // says. A remote client names whatever author it likes, the local
        // one too: this doesn't go by the author.
        if (commands.find(name)) |s| if (commands.remoteRefusal(app.view, s, app.config.pipe)) |why| return .{ .failure = why };
        const result = commands.run(app.view, arena, author, name, args) catch |e| return .{ .failure = switch (e) {
            error.UnknownCommand => "no such command (list_commands lists them)",
            error.NotAllowed => "only the person at swala's window may do that",
            error.BadArguments => "arguments that don't fit the command (list_commands has their schema)",
            error.NotSaved => "not saved (see swala's log)",
            error.Untitled => "untitled: not saved; swala's window asks where to save it",
            error.NotAnImage => "the file shown isn't an image (an SVG, for image_toggle_text)",
            error.NotAVideo => "the file shown isn't a video",
            error.NotAudio => "the file shown isn't a sound",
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
    /// The enabled plugins' panels (#235): a plugin turned off loses its
    /// runner, one turned on again starts fresh.
    fn setPanels(app: *App) !void {
        try app.view.plugin_panels.set(app.gpa, app.io, app.config.enabled);
        try app.view.plugin_panels.useSettings(app.config, if (app.ui) |u| u.clock_ms else 0);
    }

    fn apply(app: *App) !void {
        // The panel's place copied only when the config's changes (#495
        // review): a move since, saved or not, outlives files shown.
        if (app.panel_seen != app.config.options.panel_position) {
            app.panel_seen = app.config.options.panel_position;
            app.view.dock.position = app.config.options.panel_position;
        }
        // The views' places too (#497), each moved to where it lives now.
        if (app.views_seen == null or !std.meta.eql(app.views_seen.?, app.config.options.views)) {
            app.views_seen = app.config.options.views;
            app.view.placeAll(app.config.options.views);
        }
        var o = app.config.options;
        o.tab_width = app.config.tabWidthFor(app.language);
        o.line_height = app.config.lineHeightFor(app.language);
        try app.view.setOptions(o);
    }

    /// Times the start: the frame loop's set-up ends at the first
    /// build; the first frame shown is logged at the next.
    fn timeStartup(app: *App, f: *zui.Ui.Frame) void {
        const p = app.phases orelse return;
        const ui = app.ui orelse return;
        if (!app.built) {
            p.mark(app.io, .run);
            app.built = true;
        }
        if (ui.frames_shown == 0) {
            // ponytail: the next build waits for the compositor's frame
            // callback (a refresh, ~16 ms), which `hyperfine` counts too;
            // the logged times don't.
            if (app.exit_after_first) f.redrawIn(0);
            return;
        }
        app.startupDone();
        if (app.exit_after_first) f.closeWindow();
    }

    /// Logs the start once, if a first frame was shown (`main`, after
    /// the run, when no build came after the first frame).
    fn startupDone(app: *App) void {
        const p = app.phases orelse return;
        const ui = app.ui orelse return;
        // Before the second frame is shown, the last is the first.
        if (app.logged or ui.frames_shown != 1) return;
        app.logged = true;
        p.firstFrame(ui.last_frame);
        std.log.scoped(.startup).info("{f}", .{p.*});
    }

    /// `text`'s sizes with the body at `size` (#366), the others in
    /// proportion; null: as they are.
    /// The installed families for the font pickers (#267), once: the
    /// catalog read first (cached, `startup.catalogFor`) when startup
    /// had no need of it, as with the default `"font": "monospace"`;
    /// none with `SWALA_FONT_DISCOVERY=off`.
    // ponytail: a cold scan runs on the frame that first shows the
    // pickers (the cache makes later runs quick); a thread of its own
    // when that's measured to matter.
    /// Open config.json (#372): the user's file in a tab, made with
    /// `{}` first when there's none (its folder too); never a system
    /// layer's.
    fn openUserConfig(app: *App) !void {
        try app.openConfigIn(app.user_path orelse return);
    }

    /// `dir`'s config.json in a tab, made with `{}` first when there's
    /// none (#345: the folder's `.swala/` too).
    fn openConfigIn(app: *App, dir: []const u8) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, configMod.file_name }) catch return;
        std.Io.Dir.cwd().createDirPath(app.io, dir) catch {};
        if (std.Io.Dir.cwd().createFile(app.io, path, .{ .exclusive = true })) |file| {
            defer file.close(app.io);
            file.writeStreamingAll(app.io, "{}\n") catch {};
        } else |_| {}
        _ = try app.view.openPath(path);
    }

    fn listFamilies(app: *App) !void {
        const s = app.startup orelse return;
        if (s.catalog == null and !std.mem.eql(u8, s.env.get("SWALA_FONT_DISCOVERY") orelse "on", "off"))
            s.catalog = try startup.catalogFor(app.gpa, app.io, s.env);
        if (app.ui) |ui| s.catchUpUiFonts(ui);
        const cat = &(s.catalog orelse return);
        app.families = try @import("settings_window.zig").familiesOf(app.gpa, cat.entries.items);
    }

    fn uiText(text: zui.Theme.TextSizes, size: ?f32) zui.Theme.TextSizes {
        const want = size orelse return text;
        const k = want / text.body;
        var out = text;
        inline for (.{ "caption", "body", "heading", "title" }) |name|
            @field(out, name) = @round(@field(text, name) * k * 2) / 2;
        return out;
    }

    fn build(app: *App, f: *zui.Ui.Frame) !void {
        app.lock.lockUncancelable(app.io);
        defer app.lock.unlock(app.io);
        // Fonts a change replaced (it may run inside a build): let go of
        // before this frame draws anything, the last one that used them
        // over (#592 review).
        if (f.window_id == .main) if (app.startup) |s| if (app.ui) |ui| s.releaseDying(ui);
        if (f.window_id != .main) {
            if (app.settings.id == f.window_id) try app.buildSettings(f, null);
            return;
        }
        // #361, #362: grammars that can't be used, each said once.
        if (app.startup) |st| app.view.reportCrashes(&st.set);
        app.timeStartup(f);
        if (app.followContrast()) f.redrawIn(0);
        app.followScheme(f);
        try app.followProject();
        if (try app.pollProbe(nowMs(app.io))) |ms| f.redrawIn(ms);
        if (app.servers) |s| try s.poll(f);
        try app.listThemePick();
        try app.listFontPick();
        // #356: the shown theme's file icon colors, for the explorer;
        // copied once the scheme, contrast and folder have had their say
        // (each may swap the theme in), so the view draws in the theme
        // it has this frame (#469).
        if (app.theme) |t| {
            @import("icons.zig").colors = t.icons;
            @import("icons.zig").light = f.theme.scheme == .light; // #383
            app.view.regions = t.regions; // #357
            app.view.diff_colors = t.diff; // #414
            // The interface's text size (#366): the theme's in
            // proportion to `ui_font_size`.
            if (app.ui) |ui| ui.theme.text_sizes = uiText(t.ui.text_sizes, app.config.options.ui_font_size);
        }
        // #427: a `--wait` window closes once its files are, as its
        // close button would ("Save Changes?" for the others).
        if (app.waitOver()) {
            app.wait_ended = true;
            f.close_requested = true;
        }
        try app.buildView(f);
        if (app.waitOver()) f.redrawIn(0);
        try app.takeThemePick();
        try app.takeFontPick();
        try app.takeUse();
        // The view wrote settings (#537: a TypeScript version): read again,
        // the servers started anew where they changed.
        if (app.view.settings_wrote) {
            app.view.settings_wrote = false;
            try app.reload();
        }
        // A plugin installed from the suggestion bar: used at once (#100).
        if (app.view.suggestion.changed) {
            app.view.suggestion.changed = false;
            try app.reloadPlugins();
        }
        // The Settings tab's rows (#123), where the view left room.
        if (app.view.settings_area) |r| try app.buildSettings(f, r);
        // The Plugins view and a plugin's details (#348).
        try app.buildPlugins(f);
        // The settings window closed (its close button, the desktop's).
        if (app.view.settings_window) if (app.settings.id) |id| if (!f.windowOpen(id)) {
            app.view.settings_window = false;
        };
        try app.openSettings(f);
        // A folder opened or its trust changed in this frame: its
        // settings before any server starts for its files (#182).
        try app.followProject();
        if (app.servers) |s| try s.flush(f);
        @import("view/debugging.zig").flush(app.view, f);
        @import("view/composer.zig").flush(app.view, f);
    }

    /// The settings' rows: in the tab's `area`, else a frame of their
    /// window. A change written reads config.json again; "Open
    /// config.json" opens it in the main window; the move button moves
    /// them into their window or back into a tab.
    /// The user's config.json was left out as unreadable.
    fn userBroken(app: *const App) bool {
        const n = app.layers.len;
        return n > 0 and app.layers[n - 1].kind == .user and app.config.broken & (@as(u16, 1) << @intCast(@min(n - 1, 15))) != 0;
    }

    /// The plugins installed (found at startup or since), the index,
    /// what's installing: the Plugins view's and the settings' data.
    fn pluginsPage(app: *App) ?@import("settings_window.zig").PluginsPage {
        const s = app.startup orelse return null;
        const sg = &app.view.suggestion;
        return .{
            .installed = s.plugins.plugins,
            .index = if (sg.index) |*i| i else null,
            .root = if (sg.plugins) |p| p.root else null,
            .io = app.io,
            .version = build_options.version,
            .installing = if (sg.installing) |i| i.plugin else null,
            .status = sg.status(),
        };
    }

    /// The Plugins view and a plugin's details tab (#348), where the view
    /// left room; what they ask done. The updates badge counted.
    fn buildPlugins(app: *App, f: *zui.Ui.Frame) !void {
        const v = app.view;
        // Every frame, the view shown or not: zui says a download's end
        // once, and the icon slot waits on it (#379 review).
        v.plugins_state.icons.took(app.gpa, f.downloaded);
        const page = app.pluginsPage() orelse {
            v.plugin_updates = 0;
            return;
        };
        var updates: usize = 0;
        if (page.index) |ix| for (page.installed) |*p| {
            if (@import("plugins_view.zig").offerFor(ix, p) != null) updates += 1;
        };
        v.plugin_updates = updates;
        const pv = @import("plugins_view.zig");
        // #360: the index's icons fetched into the cache folder.
        var icon_buf: [std.fs.max_path_bytes]u8 = undefined;
        const icon_dir: ?[]const u8 = if (app.env) |e| if (startup.cacheDir(&icon_buf, e.get("XDG_CACHE_HOME"), e.get("HOME"))) |d|
            std.fmt.bufPrint(icon_buf[d.len..], "{s}/plugin-icons", .{d}) catch null
        else
            null else null;
        const ctx: pv.Context = .{ .gpa = app.gpa, .io = app.io, .config = app.config, .user_path = app.user_path, .user_broken = app.userBroken(), .page = page, .icon_dir = icon_dir, .code_faces = app.view.faces, .code_colors = if (app.view.files) |fs| .{ .gpa = app.gpa, .set = fs.set, .cache = &app.view.code_colors } else null };
        v.plugin_tab_icon = if (v.plugin_tab) v.plugins_state.tabIcon(f, ctx, v.pluginTabId()) else null;
        var outs: [2]pv.Outcome = .{ .{}, .{} };
        if (v.plugins_area) |r| {
            var scope: @import("region.zig").Scope = undefined;
            scope.begin(f, v.regions.get(.side_bar)); // #357
            defer scope.end(f);
            outs[0] = try v.plugins_state.build(f, r, ctx);
        }
        if (v.plugin_tab_area) |r| outs[1] = try v.plugins_state.buildDetails(f, r, ctx, v.pluginTabId());
        for (outs) |out| {
            if (out.details) |d| {
                const name = for (page.installed) |p| {
                    if (std.mem.eql(u8, p.id, d.id)) break p.name;
                } else if (page.index) |ix| (if (plugin_index.find(ix, d.id)) |e| e.name else d.id) else d.id;
                v.showPluginDetails(d.id, name, d.pin);
                f.redrawIn(0);
            }
            if (out.settings) |id| {
                app.settings.openPluginSettings(id);
                try v.openSettings();
            }
            if (out.readme) |path| if (try v.openPath(path)) {
                v.md_preview_shown = false;
                try v.toggleMarkdownPreview();
            };
            if (out.install) |id| try suggest_bar.installById(v, f, id);
            if (out.remove) |id| try app.removePlugin(id);
            if (out.wrote) try app.reload();
            if (out.themes) |id| {
                const pick = &v.theme_pick;
                pick.only_len = @min(id.len, pick.only_buf.len);
                @memcpy(pick.only_buf[0..pick.only_len], id[0..pick.only_len]);
                pick.wanted = true;
            }
        }
    }

    /// The profiles a new terminal can run (#311), by name, for Settings:
    /// from the config in force now, not the dock's list, which was made
    /// from one a reload may have freed since, in another frame's arena
    /// (#353 review).
    fn profileNames(app: *const App, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        const profs = try profiles.offered(a, app.config.terminal_profiles, app.view.terminals.shell_profiles);
        const names = try a.alloc([]const u8, profs.len);
        for (profs, names) |p, *o| o.* = p.name;
        return names;
    }

    fn buildSettings(app: *App, f: *zui.Ui.Frame, area: ?zui.DrawList.Rect) !void {
        const user_broken = app.userBroken();
        // The Plugins page (#100), with the plugins found at startup or since.
        const page = app.pluginsPage();
        if (app.families == null) try app.listFamilies();
        const prof_names = try app.profileNames(f.arena);
        // #345: the User tab's settings, without the folder's layer.
        const has_folder = app.layersNow().len > app.layers.len;
        if (has_folder and app.project.user_config == null)
            app.project.user_config = try configMod.Config.loadWith(app.gpa, app.io, app.layers, app.plugins);
        const folder_bit: u16 = @as(u16, 1) << @intCast(@min(app.layers.len, 15));
        const ctx: @import("settings_window.zig").Context = .{
            .gpa = app.gpa,
            .io = app.io,
            .config = app.config,
            .user_path = app.user_path,
            .user_broken = user_broken,
            .plugins = page,
            .fonts = app.families orelse &.{},
            .preview_faces = app.view.faces,
            .font_env = if (app.startup) |s| s.env.get("SWALA_FONT") != null else false,
            .profiles = prof_names,
            .icons = &app.view.plugins_state.icons,
            .folder = app.project.root,
            .folder_trusted = app.project.trusted,
            .folder_broken = has_folder and app.config.broken & folder_bit != 0,
            .user_config = if (has_folder) &app.project.user_config.? else null,
            .keymap = &app.view.keymap,
        };
        if (app.view.shortcuts_wanted) {
            app.view.shortcuts_wanted = false;
            app.settings.showShortcuts();
        }
        const out = if (area) |r| try app.settings.build(f, r, ctx, .tab) else try app.settings.buildWindow(f, ctx);
        // Keys recorded in the tab aren't the window's (#583).
        app.view.recording_keys = area != null and app.settings.shortcuts.recording();
        if (out.keymap_wrote) try app.reloadKeys();
        if (out.move) {
            if (area != null) {
                // Into a window of its own: the tab closes.
                app.view.closeSettings();
                app.view.settings_window = true;
                app.view.settings_asked = true;
            } else {
                // Back into the main window, as a tab (the window closed).
                // A frame of the main window asked (#407): zui touches it
                // when another window acts, but not for one closing in
                // that frame, so on a desktop the tab waited for an event.
                app.view.settings_window = false;
                app.view.showSettings();
                if (app.ui) |u| u.wake();
            }
        }
        if (out.show_plugins and !app.view.plugins_shown) try app.view.showPlugins();
        if (out.wrote) try app.reload();
        if (out.install) |id| try suggest_bar.installById(app.view, f, id);
        if (out.remove) |id| try app.removePlugin(id);
        if (out.open_file) try app.openUserConfig();
        if (out.open_folder_file) if (app.project.root) |r| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            // Made through a link no more than a write is (#345).
            if (@import("settings_window.zig").folderDir(&buf, app.io, r)) |dir| try app.openConfigIn(dir) else |e| std.log.warn("settings: .swala/config.json not opened: {t}", .{e});
        };
        if (out.details) |id| if (app.plugins) |set| for (set.plugins) |*p| {
            if (std.mem.eql(u8, p.id, id)) app.view.showPluginDetails(p.id, p.name, true);
        };
    }

    /// When the view asked for the settings (Ctrl+,, the palette): the
    /// themes listed anew from each layer's `themes/`, and their window
    /// opened where they live in one (else the view shows the tab).
    fn openSettings(app: *App, f: *zui.Ui.Frame) !void {
        if (!app.view.settings_asked) return;
        app.view.settings_asked = false;
        var buf: [layersMod.max_layers]std.Io.Dir = undefined;
        const dirs = layersMod.openSub(app.layers, app.io, "themes", &buf);
        defer for (dirs) |*d| d.close(app.io);
        if (app.view.settings_window) {
            try app.settings.open(f, app.gpa, app.io, dirs);
        } else {
            try app.settings.listThemes(app.gpa, app.io, dirs);
            f.redrawIn(0); // the tab's rows with them
        }
    }

    /// The theme's variant for the desktop's color scheme (dark when it
    /// has no preference), switched while swala runs: the next frame is
    /// drawn with it.
    fn followScheme(app: *App, f: *zui.Ui.Frame) void {
        const themes = app.themes orelse return;
        const theme = app.theme orelse return;
        const ui = app.ui orelse return;
        const want: zui.Theme.Scheme = if (ui.system.color_scheme == .light) .light else .dark;
        if (app.scheme == want) return;
        app.scheme = want;
        theme.* = themes.get(want).*;
        ui.theme = theme.ui;
        // Colors copied from the old variant (code blocks' spans) dropped.
        if (app.files) |fs| fs.set.restyle();
        app.followFlag();
        f.redrawIn(0);
    }

    /// The folder's `.swala/config.json` read again when its watch saw it
    /// change (#483); whether it did. A file that doesn't read leaves the
    /// settings in use, said as the user's own is.
    fn followFolderConfig(app: *App) !bool {
        const w = app.project.watch orelse return false;
        if (!w.take()) return false;
        _ = try app.reloadWith(.edit);
        return true;
    }

    /// The folder open's `.swala/config.json` watched (#483), from its
    /// root so a file made or removed is seen too.
    fn watchFolderConfig(app: *App) void {
        const r = app.project.root orelse return;
        const dir = std.Io.Dir.cwd().openDir(app.io, r, .{}) catch return;
        app.project.root_dir = .{dir};
        const name = ".swala/" ++ configMod.file_name;
        const done: ?watchMod.Done = if (app.ui) |u| .{ .ctx = u, .call = struct {
            fn call(ctx: *anyopaque) void {
                @as(*zui.Ui, @ptrCast(@alignCast(ctx))).wake();
            }
        }.call } else null;
        const seen = watchMod.stamp(app.io, &app.project.root_dir.?, name);
        app.project.watch = Watch.start(app.gpa, app.io, &app.project.root_dir.?, name, app.project_watch_ms, seen, done) catch |e| {
            std.log.info("{s}: its .swala/config.json not watched: {t}", .{ r, e });
            return;
        };
    }

    /// The snippets read at first and again when their files, the
    /// folder, its trust or the plugins enabled change (#558).
    fn followSnippets(app: *App) !void {
        const snippets = @import("snippets.zig");
        var files: std.ArrayList(snippets.PluginFile) = .empty;
        defer files.deinit(app.gpa);
        for (app.config.enabled) |p| for (p.snippets) |sf| try files.append(app.gpa, .{ .plugin = p.id, .language = sf.language, .path = sf.path });
        // What the set is read from but the files' stamps: the folder, its
        // trust, the plugins' files and their languages. Changed: read
        // again now, not at the next second (#568 review).
        var h: std.hash.Wyhash = .init(0);
        h.update(app.project.root orelse "");
        h.update(&.{@intFromBool(app.project.trusted)});
        for (files.items) |pf| {
            h.update(pf.plugin);
            h.update(pf.language orelse "\x00");
            h.update(pf.path);
        }
        const key = h.final();
        const now = nowMs(app.io);
        const moved = key != app.snippets_key;
        if (!moved and app.snippet_set != null and now - app.snippets_checked_ms < 1000) return;
        app.snippets_checked_ms = now;
        const layers = app.layersNow();
        if (!moved) if (app.snippet_set) |*old| if (!old.stale(app.io, layers, files.items)) return;
        const fresh = try snippets.Set.load(app.gpa, app.io, layers, files.items);
        if (app.snippet_set) |*old| old.deinit();
        app.snippet_set = fresh;
        app.snippets_key = key;
        // Its rows were the old set's (#568 review): closed, offered
        // again from the new one at the next keystroke.
        if (app.view.completion.snips.len > 0) @import("view/completion.zig").close(app.view);
        app.view.snippet_set = &app.snippet_set.?;
    }

    fn buildView(app: *App, f: *zui.Ui.Frame) !void {
        if (app.windows) |w| w.reap();
        try app.followSnippets();
        if (app.watch) |w| if (w.take()) try app.reload();
        _ = try app.followFolderConfig();
        if (app.watch_keys) |w| if (w.take()) try app.reloadKeys();
        if (app.watch_plugins) |w| if (w.take()) {
            _ = try app.followPlugins(false);
        };
        try app.takePluginReload();
        app.syncTerminals(f);
        if (app.view.aboutShownAnywhere()) try app.fillAbout(f);
        try app.view.build(f);
        app.saveDiffLayout();
        app.savePanelPosition();
        app.saveViewPlaces();
        app.saveChrome();
    }

    /// The window's pieces toggled (#533): each written to the user's
    /// config.json. One a folder sets for itself is written for other
    /// folders and goes back to the folder's, said.
    fn saveChrome(app: *App) void {
        const Options = configMod.Options;
        const toggled = app.view.chrome_toggled;
        if (toggled == 0) return;
        app.view.chrome_toggled = 0;
        for (Options.chrome_keys, 0..) |k, i| if (toggled & (@as(u32, 1) << @intCast(i)) != 0) {
            const on = app.view.chrome_wanted & (@as(u32, 1) << @intCast(i)) != 0;
            const folders = layoutAbove(app.config.from.chrome[i]);
            @import("settings_window.zig").writeSetting(app.gpa, app.io, app.user_path, k[1], if (on) "true" else "false") catch |e| {
                std.log.scoped(.swala).warn("{s} not written: {t}", .{ k[1], e });
                if (folders) {
                    // The folder's own value stays in force (#588 review).
                    app.view.options.setChrome(i, app.config.options.chromeAt(i));
                    app.view.say(.warning, "{s} not saved: config.json couldn't be written ({t}).", .{ k[1], e });
                } else {
                    // Kept for this run (another file shown copies the config's in).
                    app.config.options.setChrome(i, on);
                    app.view.options.setChrome(i, on);
                    app.view.say(.warning, "{s} changed until swala closes: config.json couldn't be written ({t}).", .{ k[1], e });
                }
                continue;
            };
            if (folders) {
                app.view.options.setChrome(i, app.config.options.chromeAt(i));
                app.view.say(.info, "This folder sets its own {s}: written for other folders.", .{k[1]});
            } else {
                app.config.options.setChrome(i, on);
                app.view.options.setChrome(i, on);
            }
        };
    }

    /// `move_panel` moved the panel (#495): kept as `panel.position` in
    /// the user's config.json; in force now unless a folder sets its own.
    fn savePanelPosition(app: *App) void {
        if (!app.view.panel_moved) return;
        app.view.panel_moved = false;
        const p = app.view.dock.position;
        var buf: [16]u8 = undefined;
        const value = std.fmt.bufPrint(&buf, "\"{t}\"", .{p}) catch unreachable;
        @import("settings_window.zig").writeSetting(app.gpa, app.io, app.user_path, "panel.position", value) catch |e| {
            std.log.scoped(.swala).warn("panel.position not written: {t}", .{e});
            return app.view.say(.warning, "The panel moved, but config.json couldn't be written ({t}): it's back where it was next time.", .{e});
        };
        if (layoutAbove(app.config.from.panel_position)) {
            app.view.say(.info, "This folder sets its own panel position: written for other folders.", .{});
        } else {
            app.config.options.panel_position = p;
            app.panel_seen = p;
        }
    }

    /// `move_view` moved a view (#497): every place kept as `layout.views`
    /// in the user's config.json (those not at their defaults); in force
    /// now unless a folder sets its own.
    fn saveViewPlaces(app: *App) void {
        if (!app.view.views_moved) return;
        app.view.views_moved = false;
        if (layoutAbove(app.config.from.views)) {
            // ponytail: not written, so the folder's own map isn't copied
            // into the user's; a move for every folder then goes through
            // config.json by hand.
            return app.view.say(.info, "This folder sets its own view places: the move is for this window only.", .{});
        }
        var aw: std.Io.Writer.Allocating = .init(app.gpa);
        defer aw.deinit();
        writeViews(&aw.writer, app.view.places) catch return;
        @import("settings_window.zig").writeSetting(app.gpa, app.io, app.user_path, "layout.views", aw.written()) catch |e| {
            std.log.scoped(.swala).warn("layout.views not written: {t}", .{e});
            return app.view.say(.warning, "The view moved, but config.json couldn't be written ({t}): it's back where it was next time.", .{e});
        };
        app.config.options.views = app.view.places;
        app.views_seen = app.view.places;
    }

    /// The diff view's layout switch moved (#418): kept as `diff.layout`
    /// in the user's config.json, for the next time it opens.
    fn saveDiffLayout(app: *App) void {
        const d = &app.view.diff_view;
        if (!d.layout_changed) return;
        d.layout_changed = false;
        const value = switch (d.mode) {
            .@"inline" => "\"unified\"",
            .side_by_side => "\"split\"",
            .guided => "\"guided\"",
        };
        @import("settings_window.zig").writeSetting(app.gpa, app.io, app.user_path, "diff.layout", value) catch |e|
            return std.log.scoped(.swala).warn("diff.layout not written: {t}", .{e});
        // In force now, before the watch reads it again (#469): unless a
        // layer over the user's (a folder's own) sets it.
        if (!layoutAbove(app.config.from.diff_layout)) {
            const l: configMod.DiffLayout = switch (d.mode) {
                .@"inline" => .unified,
                .side_by_side => .split,
                .guided => .guided,
            };
            app.config.options.diff_layout = l;
            app.view.options.diff_layout = l;
        }
    }

    /// `places` as `layout.views`' value: the views away from their
    /// defaults, `{}` with none.
    fn writeViews(out: *std.Io.Writer, places: configMod.ViewPlaces) !void {
        try out.writeAll("{");
        var first = true;
        for (std.enums.values(configMod.ViewId)) |id| if (places.get(id) != configMod.view_places_default.get(id)) {
            try out.print("{s} \"{t}\": \"{t}\"", .{ if (first) "" else ",", id, places.get(id) });
            first = false;
        };
        try out.writeAll(if (first) "}" else " }");
    }

    fn layoutAbove(k: ?@import("layers.zig").Kind) bool {
        const kind = k orelse return false;
        return @backingInt(kind) > @backingInt(@import("layers.zig").Kind.user);
    }

    /// The About tab's rows (#317): the build's, the system's (the
    /// window's size for Display), the running swala's; made when it's
    /// shown and again each second while it is.
    fn fillAbout(app: *App, f: *zui.Ui.Frame) !void {
        const v = app.view;
        f.redrawIn(1000);
        if (!v.about_stale and f.time_ms -| v.about_at < 1000) return;
        if (v.about_arena) |*ar| _ = ar.reset(.retain_capacity) else v.about_arena = .init(app.gpa);
        const a = v.about_arena.?.allocator();
        var rows: std.ArrayList(info.Row) = .empty;
        try info.buildRows(a, &rows, build_info);
        var empty: std.process.Environ.Map = .init(a);
        if (std.Io.Dir.cwd().openDir(app.io, "/", .{})) |root_| {
            var root = root_;
            defer root.close(app.io);
            // ponytail: the shell's version once a run (a program run);
            // the terminal isn't looked for up the parents: the window's
            // was started by a desktop, not from one.
            if (app.about_shell == null and builtin.os.tag == .linux) if (app.env) |e| {
                const got = shellVersion(a, app.io, e) orelse "";
                const n = @min(got.len, app.about_shell_buf.len);
                @memcpy(app.about_shell_buf[0..n], got[0..n]);
                app.about_shell = app.about_shell_buf[0..n];
            };
            try info.systemRows(a, app.io, &rows, .{ .root = root, .env = app.env orelse &empty, .shell_version = if (app.about_shell) |sh| if (sh.len > 0) sh else null else null });
        } else |_| {}
        const at = for (rows.items, 0..) |r, i| {
            if (std.mem.eql(u8, r.key, "desktop")) break i + 1;
        } else rows.items.len;
        const zoom = if (f.zoom > 0) f.zoom else 1;
        try rows.insert(a, at, .{ .key = "display", .label = "Display", .value = try std.fmt.allocPrint(a, "{d}x{d} @ {d}x", .{ @as(u32, @intFromFloat(f.width)), @as(u32, @intFromFloat(f.height)), f.scale / zoom }) });
        try info.runningRows(a, &rows, try app.running(a));
        v.about_rows = rows.items;
        v.about_at = f.time_ms;
        v.about_stale = false;
    }

    /// The terminal dock's set-up (#93): where shells start, in what
    /// environment, and the theme's terminal colors (raised to 7:1 under
    /// high contrast, #94), recoloring open terminals when they change.
    fn syncTerminals(app: *App, f: *const zui.Ui.Frame) void {
        const t = &app.view.terminals;
        if (t.gpa == null) {
            t.gpa = app.gpa;
            t.io = app.io;
        }
        if (app.spawner) |sp| {
            t.env = sp.env;
            t.config_env = sp.config.env;
        }
        t.root = app.project.root;
        // Profiles (#311): config.json's, else the shells there are.
        if (t.shells == null) {
            t.shells = .init(app.gpa);
            if (builtin.os.tag == .windows) {
                // #671: from SystemRoot, ProgramFiles, COMSPEC and PATH.
                if (t.env) |e| t.shell_profiles = profiles.detectWindows(t.shells.?.allocator(), app.io, &e.process) catch &.{};
            } else {
                var root = std.Io.Dir.cwd().openDir(app.io, "/", .{}) catch null;
                defer if (root) |*r| r.close(app.io);
                if (root) |r| t.shell_profiles = profiles.detect(t.shells.?.allocator(), app.io, r) catch &.{};
            }
        }
        t.profiles = profiles.offered(f.arena, app.config.terminal_profiles, t.shell_profiles) catch t.shell_profiles;
        t.default_profile = app.config.terminal_default_profile;
        const theme = app.theme orelse return;
        var c = theme.terminalColors();
        if (f.high_contrast and !theme.high_contrast) c = c.raise(7);
        if (t.colors == null or !std.meta.eql(t.colors.?, c)) t.setColors(c);
    }

    /// The theme config.json names, loaded again from the layers'
    /// `themes/` (as at startup: what can't be used is the default's,
    /// warned of), drawn from the next frame in the variant the desktop
    /// asks for; highlighters resolve their captures in it again.
    /// The icon set config.json's `icon_set` names, opened anew (#103);
    /// none: swala's own icons.
    fn useIcons(app: *App) void {
        app.dropIcons();
        const name = app.config.icon_set;
        if (name.len == 0) return;
        const found = iconSet.find(app.config.enabled, name) orelse {
            // Its plugin off or gone (#405): swala's own, and said.
            app.view.say(.info, "The file icons \"{s}\" aren't there (their plugin is off or removed); swala's own are used.", .{name});
            return;
        };
        const set = app.gpa.create(iconSet.Set) catch return;
        set.* = iconSet.Set.open(app.gpa, app.io, found[0], found[1]) catch |e| {
            std.log.warn("icon set {s}: {s}: {t}; swala's own icons are drawn", .{ name, found[1].set, e });
            app.gpa.destroy(set);
            return;
        };
        set.useFileTypes(app.config.file_types);
        icons.set = set;
    }

    fn dropIcons(app: *App) void {
        const set = icons.set orelse return;
        icons.set = null;
        set.deinit();
        app.gpa.destroy(set);
    }

    /// The color theme picker asked for (#264, `select_theme`): the
    /// themes listed as the settings window lists them, the palette opened
    /// on them.
    fn listThemePick(app: *App) !void {
        const pick = &app.view.theme_pick;
        if (!pick.wanted) return;
        pick.wanted = false;
        var buf: [layersMod.max_layers]std.Io.Dir = undefined;
        const dirs = layersMod.openSub(app.layers, app.io, "themes", &buf);
        defer for (dirs) |*d| d.close(app.io);
        try app.settings.listThemes(app.gpa, app.io, dirs);
        const list = try app.settings.themeList(pick.listing(app.gpa), app.config);
        pick.values = list.values;
        pick.names = list.names;
        pick.initial = list.current;
        // One plugin's alone (#405): its Use theme… button.
        if (pick.only()) |id| {
            pick.only_len = 0;
            const a = pick.arena.?.allocator();
            var values: std.ArrayList([]const u8) = .empty;
            var names: std.ArrayList([]const u8) = .empty;
            pick.initial = null;
            for (list.values, list.names[0..list.values.len], 0..) |val, nm, i| {
                if (!(std.mem.startsWith(u8, val, id) and val.len > id.len and val[id.len] == ':')) continue;
                if (list.current == i) pick.initial = values.items.len;
                try values.append(a, val);
                try names.append(a, nm);
            }
            pick.values = values.items;
            pick.names = names.items;
        }
        try app.view.openThemePick();
    }

    /// What the picker asked for: a theme previewed (loaded, nothing
    /// written), chosen (written to the user's config.json, read again)
    /// or let go (config.json's theme back).
    fn takeThemePick(app: *App) !void {
        const pick = &app.view.theme_pick;
        const event = pick.event orelse return;
        pick.event = null;
        const sw = @import("settings_window.zig");
        const choice = sw.themeChoice(app.config.theme);
        const style: sw.Style = if (choice.name != null) choice.style else .follow;
        var arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena.deinit();
        switch (event) {
            .preview => |i| if (i < pick.values.len) app.applyTheme(try sw.themesOf(arena.allocator(), pick.values[i], style)),
            .choose => |i| if (i < pick.values.len) {
                sw.writeSetting(app.gpa, app.io, app.user_path, "theme", try sw.themeValue(arena.allocator(), pick.values[i], style)) catch |e| {
                    app.view.say(.warning, "The theme wasn't saved: {t}.", .{e});
                    app.reloadTheme();
                    return;
                };
                try app.reload();
                // A higher layer (this folder's `.swala/config.json`)
                // may name another: the reload saw no change and kept
                // the preview; what's in force drawn, and said.
                const chosen = try sw.themesOf(arena.allocator(), pick.values[i], style);
                if (!std.mem.eql(u8, chosen.light, app.config.theme.light) or !std.mem.eql(u8, chosen.dark, app.config.theme.dark)) {
                    app.reloadTheme();
                    if (app.config.from.theme == .project)
                        app.view.say(.info, "The theme is saved, but this folder's settings name another; that one is used here.", .{});
                }
            },
            .cancel => app.reloadTheme(),
        }
    }

    /// A plugin's icon set or theme offered in a notice (#405): "Use
    /// Vivid's file icons?", with Use and Not Now.
    fn offerUse(app: *App, p: *const plugin.Plugin, config: *const configMod.Config) void {
        var u: View.Notice.Use = .{ .key = .icon_set };
        const what, const name = if (p.icon_sets.len > 0)
            .{ "file icons", p.icon_sets[0].name }
        else if (p.themes.len > 0) blk: {
            u.key = .theme;
            break :blk .{ "theme", p.themes[0].name };
        } else return;
        const value = std.fmt.bufPrint(&u.buf, "{s}:{s}", .{ p.id, name }) catch return;
        u.len = value.len;
        const now = if (u.key == .icon_set) config.icon_set else config.theme.dark;
        if (std.mem.startsWith(u8, now, p.id) and now.len > p.id.len and now[p.id.len] == ':') return;
        const was = app.view.notice.serial;
        app.view.say(.info, "Use {s}'s {s}?", .{ p.name, what });
        // Refused (a download's Try Again shows): its Use not put on that
        // notice (#606 review).
        if (app.view.notice.serial != was) app.view.notice.use = u;
    }

    /// The notice's Use pressed: the set or theme written, read again.
    fn takeUse(app: *App) !void {
        const u = app.view.use_chosen orelse return;
        app.view.use_chosen = null;
        var arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const sw = @import("settings_window.zig");
        const key, const value = switch (u.key) {
            .icon_set => .{ "icon_set", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(u.value(), .{})}) },
            .theme => .{ "theme", try sw.themeValue(a, u.value(), .follow) },
        };
        sw.writeSetting(app.gpa, app.io, app.user_path, key, value) catch |e| {
            app.view.say(.warning, "It wasn't saved: {t}.", .{e});
            return;
        };
        try app.reload();
    }

    /// A font picker asked for (#399): the installed families listed (the
    /// editor's monospaced ones first unless `monospace` is all there
    /// is), the palette opened on them.
    fn listFontPick(app: *App) !void {
        const pick = &app.view.font_pick;
        const which = pick.wanted orelse return;
        pick.wanted = null;
        if (app.families == null) try app.listFamilies();
        const a = pick.listing(app.gpa);
        var names: std.ArrayList([]const u8) = .empty;
        const sw = @import("settings_window.zig");
        const now = switch (which) {
            .editor => sw.fontParts(app.config.font)[0],
            .ui => app.config.ui_font orelse "",
        };
        try names.append(a, if (which == .editor) "monospace" else "Inter (default)");
        // The default current only when it's what's set: a font file or
        // a family left out of the list marks none.
        pick.initial = if (now.len == 0 or (which == .editor and std.ascii.eqlIgnoreCase(now, "monospace"))) 0 else null;
        for (app.families orelse &.{}) |fam| {
            if (which == .editor and !fam.mono) continue;
            if (std.ascii.eqlIgnoreCase(fam.name, now)) pick.initial = names.items.len;
            try names.append(a, fam.name);
        }
        pick.names = names.items;
        pick.chosen = null;
        try @import("view/font_pick.zig").open(app.view, which);
    }

    /// The family picked written: `font` with its fallback and the rest
    /// kept, or `ui_font` (null for Inter).
    fn takeFontPick(app: *App) !void {
        const pick = &app.view.font_pick;
        const i = pick.chosen orelse return;
        pick.chosen = null;
        if (i >= pick.names.len) return;
        const sw = @import("settings_window.zig");
        var arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const key, const value: ?[]const u8 = switch (pick.which) {
            .editor => blk: {
                const parts = sw.fontParts(app.config.font);
                break :blk .{ "font", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(try sw.fontJoined(a, .{ pick.names[i], parts[1], parts[2] }), .{})}) };
            },
            .ui => .{ "ui_font", if (i == 0) "null" else try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(pick.names[i], .{})}) },
        };
        sw.writeSetting(app.gpa, app.io, app.user_path, key, value) catch |e| {
            app.view.say(.warning, "The font wasn't saved: {t}.", .{e});
            return;
        };
        try app.reload();
    }

    fn reloadTheme(app: *App) void {
        app.applyTheme(app.themeWanted());
    }

    /// The theme to draw (#269): `theme_high_contrast` while the desktop
    /// asks for high contrast and it's there, else `theme` (its colors
    /// raised in high contrast, as zui and `contrasted` do).
    fn themeWanted(app: *App) configMod.Themes {
        if (!app.contrast) return app.config.theme;
        const hc = app.config.theme_high_contrast orelse return app.config.theme;
        var buf: [layersMod.max_layers]std.Io.Dir = undefined;
        const dirs = layersMod.openSub(app.layers, app.io, "themes", &buf);
        defer for (dirs) |*dir| dir.close(app.io);
        // Any layer's: `loadWith` falls back to the machine's and the
        // shipped folders after the user's and the plugins'.
        for ([_]struct { []const u8, zui.Theme.Scheme }{ .{ hc.light, .light }, .{ hc.dark, .dark } }) |ns| if (!themeMod.Pair.there(app.io, dirs, app.config.enabled, ns[0], ns[1])) {
            const name = ns[0];
            std.log.warn("{s}: theme_high_contrast: {s} isn't there; the theme's colors are raised instead", .{ configMod.file_name, name });
            return app.config.theme;
        };
        return hc;
    }

    /// The desktop's contrast followed (#269): the theme switched when it
    /// changed and `theme_high_contrast` is set; true when it changed.
    fn followContrast(app: *App) bool {
        const ui = app.ui orelse return false;
        const want = if (ui.system.contrast) |c| c == .high else false;
        if (want == app.contrast) return false;
        app.contrast = want;
        if (app.config.theme_high_contrast != null) app.reloadTheme();
        return true;
    }

    /// zui raises a theme's colors in high contrast unless it was made for
    /// it (#269): then they're drawn as they are.
    fn followFlag(app: *App) void {
        const ui = app.ui orelse return;
        const theme = app.theme orelse return;
        ui.high_contrast = if (theme.high_contrast) false else null;
    }

    /// The pair `t` names, loaded and swapped in (the highlighters
    /// restyled); config.json's theme stays as it is.
    fn applyTheme(app: *App, t: configMod.Themes) void {
        const pair = app.themes orelse return;
        const theme = app.theme orelse return;
        var buf: [layersMod.max_layers]std.Io.Dir = undefined;
        var own: usize = 0;
        const dirs = layersMod.openSubOwn(app.layers, app.io, "themes", &buf, &own);
        defer for (dirs) |*dir| dir.close(app.io);
        const fresh = themeMod.Pair.loadWith(app.gpa, app.io, dirs, own, app.config.enabled, t.light, t.dark);
        // `theme` and the highlighters point into the old pair: replaced
        // before it goes.
        theme.* = fresh.get(app.scheme orelse .dark).*;
        pair.deinit();
        pair.* = fresh;
        if (app.ui) |ui| ui.theme = theme.ui;
        app.followFlag();
        if (app.files) |fs| fs.set.restyle();
        app.view.contrast_cache.clearRetainingCapacity(); // the old theme's raised colors
        std.log.info("theme {s} / {s}", .{ t.light, t.dark });
    }

    /// The font config.json names, loaded again (`Startup.setFont`);
    /// $SWALA_FONT, set for this run, stays.
    fn reloadFont(app: *App) void {
        const s = app.startup orelse return;
        const ui = app.ui orelse return;
        if (s.env.get("SWALA_FONT") != null) {
            std.log.info("{s}: font: SWALA_FONT is set for this run", .{configMod.file_name});
            return;
        }
        s.setFont(ui, app.config.font) catch |e| {
            std.log.warn("{s}: font {s}: {t}; keeping the one in use", .{ configMod.file_name, app.config.font, e });
            return;
        };
        std.log.info("{s}: font {s}", .{ configMod.file_name, app.config.font });
    }

    /// The interface's font after config.json's `ui_font` changed (#366).
    fn reloadUiFont(app: *App) void {
        const s = app.startup orelse return;
        const ui = app.ui orelse return;
        s.setUiFont(ui, app.config.ui_font) catch |e| {
            std.log.warn("{s}: ui_font: {t}; keeping the one in use", .{ configMod.file_name, e });
            return;
        };
        std.log.info("{s}: ui_font {s}", .{ configMod.file_name, app.config.ui_font orelse "Inter" });
    }

    /// The terminal's font after config.json's `terminal.font` changed
    /// (#310): measured and drawn in it from the next frame, the grid
    /// reflowed and the shells told the new size.
    fn reloadTerminalFont(app: *App) void {
        const s = app.startup orelse return;
        const ui = app.ui orelse return;
        s.setTerminalFont(ui, app.config.terminal_font) catch |e| {
            std.log.warn("{s}: terminal.font: {t}; keeping the one in use", .{ configMod.file_name, e });
            return;
        };
        std.log.info("{s}: terminal.font {s}", .{ configMod.file_name, app.config.terminal_font orelse "the editor's" });
    }

    /// Reads keymap.json again, over the preset config.json names; a
    /// file broken since keeps the keys in use.
    fn reloadKeys(app: *App) !void {
        var keys = try Keymap.load(app.gpa, app.io, app.layers, app.config.keymap_preset);
        if (keys.broken & ~app.view.keymap.broken != 0) {
            keys.deinit();
            std.log.warn("{s}: keeping the keys in use", .{Keymap.file_name});
            return;
        }
        app.view.keymap.deinit();
        app.view.keymap = keys;
        std.log.info("{s}: reloaded", .{Keymap.file_name});
    }

    /// Reads config.json again: options, the theme and the font apply
    /// now.
    fn reload(app: *App) !void {
        // Plugins that came while config.json didn't read: refreshed
        // with it now.
        const pending = app.plugins_pending;
        if (!try app.reloadWith(if (pending) .plugins else .edit) or !pending) return;
        app.plugins_pending = false;
        if (app.servers) |sv| try sv.restart(if (app.ui) |u| &u.sources else null);
    }

    /// The plugins folders scanned again (#275: the watch saw them change,
    /// or `force`d by `reload_plugins`): used when the plugins found differ
    /// from those in use (ids, versions) or when forced, what changed
    /// said; true when they were.
    fn followPlugins(app: *App, force: bool) !bool {
        const s = app.startup orelse return false;
        var fresh = try plugin.scan(app.gpa, app.io, s.places, build_options.version);
        const old = s.plugins.plugins;
        if (!force and samePluginVersions(old, fresh.plugins)) {
            fresh.deinit();
            return false;
        }
        var msg: std.Io.Writer.Allocating = .init(app.gpa);
        defer msg.deinit();
        try describePluginChanges(&msg.writer, old, fresh.plugins);
        s.usePlugins(app.gpa, fresh) catch |e| {
            fresh.deinit();
            return e;
        };
        // config.json not reading just now: the settings in use kept,
        // the refresh waiting for it (`reload`).
        const serial = app.view.notice.serial;
        if (!try app.reloadWith(.plugins)) {
            app.plugins_pending = true;
            return true;
        }
        app.plugins_pending = false;
        // A plugin's icons or theme offered as it came (#405): kept in
        // the summary's notice, its Use with it.
        var offer: ?View.Notice.Use = null;
        var offer_text: [512]u8 = undefined;
        var offer_len: usize = 0;
        if (app.view.notice.serial != serial) if (app.view.notice.use) |u| {
            offer = u;
            offer_len = app.view.notice.len;
            @memcpy(offer_text[0..offer_len], app.view.notice.buf[0..offer_len]);
        };
        if (app.servers) |sv| try sv.restart(if (app.ui) |u| &u.sources else null);
        const summary = msg.written();
        const then = offer_text[0..offer_len];
        const was = app.view.notice.serial;
        if (summary.len > 0) app.view.say(.info, "Plugins: {s}.{s}{s}", .{ summary, if (then.len > 0) " " else "", then }) else app.view.say(.info, "Plugins reloaded.{s}{s}", .{ if (then.len > 0) " " else "", then });
        if (app.view.notice.serial != was) app.view.notice.use = offer;
        return true;
    }

    /// `reload_plugins` asked for in the view.
    fn takePluginReload(app: *App) !void {
        if (!app.view.plugins_reload) return;
        app.view.plugins_reload = false;
        // Grammars a crash flag turned off tried again too: a reload
        // starts afresh (a flag can be left by a swala killed hard).
        if (app.files) |fs| {
            const langs = @import("syntax/languages.zig");
            var back: [langs.max]*const langs.Language = undefined;
            const n = try fs.retryGrammars(&back);
            @import("view/groups.zig").resyncSyntax(app.view, fs);
            for (back[0..n]) |l| if (app.view.crashes_said.fetchRemove(l.names[0])) |kv| app.gpa.free(kv.key);
        }
        // Downloads that failed this run tried again too (#599).
        @import("view/download_bar.zig").retryFailed(app.view);
        _ = try app.followPlugins(true);
    }

    fn samePluginVersions(a: []const plugin.Plugin, b: []const plugin.Plugin) bool {
        if (a.len != b.len) return false;
        // Where it's from too: a user's copy removed brings the
        // distribution's of the same id and version.
        for (a, b) |x, y| if (!std.mem.eql(u8, x.id, y.id) or !std.mem.eql(u8, x.version, y.version) or
            x.source != y.source or !std.mem.eql(u8, x.path, y.path)) return false;
        return true;
    }

    /// "installed a 1.0.0, updated b 1.0 to 2.0, removed c" between the
    /// plugins `old` and `new` (each sorted by id); nothing when only
    /// their files changed.
    fn describePluginChanges(w: *std.Io.Writer, old: []const plugin.Plugin, new: []const plugin.Plugin) !void {
        var first = true;
        const sep = struct {
            fn put(wr: *std.Io.Writer, f: *bool) !void {
                if (!f.*) try wr.writeAll(", ");
                f.* = false;
            }
        };
        for (new) |n| {
            const was = for (old) |o| {
                if (std.mem.eql(u8, o.id, n.id)) break o;
            } else null;
            if (was) |o| {
                if (std.mem.eql(u8, o.version, n.version)) continue;
                try sep.put(w, &first);
                try w.print("updated {s} {s} to {s}", .{ n.id, o.version, n.version });
            } else {
                try sep.put(w, &first);
                try w.print("installed {s} {s}", .{ n.id, n.version });
            }
        }
        for (old) |o| {
            const still = for (new) |n| {
                if (std.mem.eql(u8, o.id, n.id)) break true;
            } else false;
            if (still) continue;
            try sep.put(w, &first);
            try w.print("removed {s}", .{o.id});
        }
    }

    /// Plugins scanned again (#100: one installed, updated or removed):
    /// settings read with them, servers started again from those.
    fn reloadPlugins(app: *App) !void {
        const s = app.startup orelse return;
        try s.rescanPlugins(app.gpa, app.io);
        if (!try app.reloadWith(.plugins)) {
            app.plugins_pending = true;
            return;
        }
        app.plugins_pending = false;
        if (app.servers) |sv| try sv.restart(if (app.ui) |u| &u.sources else null);
    }

    /// Removes the user's plugin `id` (#100: the Plugins page): its
    /// servers stopped first, then the plugins scanned again.
    fn removePlugin(app: *App, id: []const u8) !void {
        const p = app.view.suggestion.plugins orelse return;
        if (app.servers) |sv| try sv.restart(if (app.ui) |u| &u.sources else null);
        plugin_install.remove(p.io, p.root, id) catch |e| {
            suggest_bar.report(app.view, .warning, "{s} wasn't removed: {t}.", .{ id, e });
            return;
        };
        suggest_bar.report(app.view, .info, "Removed {s}.", .{id});
        try app.reloadPlugins();
    }

    fn sameSources(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }

    /// Whether two optional strings are the same.
    fn sameOptional(a: ?[]const u8, b: ?[]const u8) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return std.mem.eql(u8, x, y);
    }

    /// Whether two optional theme pairs name the same themes.
    fn sameThemes(a: ?configMod.Themes, b: ?configMod.Themes) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return std.mem.eql(u8, x.light, y.light) and std.mem.eql(u8, x.dark, y.dark);
    }

    fn samePlugins(a: []const *const plugin.Plugin, b: []const *const plugin.Plugin) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.mem.eql(u8, x.id, y.id)) return false;
        return true;
    }

    /// `reload`; `anew`: whatever broke since (another folder's layer).
    /// Why settings are read again: an edit to a config.json, another
    /// folder (or its trust) whose settings replace the last whatever
    /// they are, plugins scanned again (theme and icons looked up anew).
    const Reload = enum { edit, folder, plugins };

    /// config.json read again from every layer; false when a layer that
    /// read before doesn't now and the settings in use were kept (only
    /// a `.folder` takes them as they are).
    fn reloadWith(app: *App, how: Reload) !bool {
        const anew = how != .edit;
        // Every plugin's languages while it's read; then the enabled ones'
        // (#100: turned on or off), and the list of what's installed.
        if (app.startup) |s| try s.allPluginLanguages();
        defer if (app.startup) |s| {
            s.enabledPluginLanguages(app.config.enabled) catch |e| {
                languages.plugins = &.{};
                std.log.warn("plugins' languages left out: {t}", .{e});
            };
            s.listInstalled(app.config) catch |e| std.log.warn("plugins not listed: {t}", .{e});
            // The plugins' languages made again (a rescan, a plugin turned
            // on or off): open files moved onto them, their highlighting
            // in every group (#606 review).
            if (app.files) |fs| {
                fs.relinkLanguages() catch |e| std.log.warn("open files' languages not followed: {t}", .{e});
                @import("view/groups.zig").resyncSyntax(app.view, fs);
            }
        };
        var fresh = try configMod.Config.loadWith(app.gpa, app.io, app.layersNow(), app.plugins);
        if (how != .folder and fresh.broken & ~app.config.broken != 0) {
            fresh.deinit();
            std.log.warn("{s}: keeping the settings in use", .{configMod.file_name});
            return false;
        }
        const new_font = !std.mem.eql(u8, fresh.font, app.config.font);
        const new_terminal_font = !sameOptional(fresh.terminal_font, app.config.terminal_font);
        const new_ui_font = !sameOptional(fresh.ui_font, app.config.ui_font);
        // Plugins turned on or off, or scanned again, may bring or take
        // the theme (#86).
        const new_theme = anew or !std.mem.eql(u8, fresh.theme.light, app.config.theme.light) or !std.mem.eql(u8, fresh.theme.dark, app.config.theme.dark) or
            !sameThemes(fresh.theme_high_contrast, app.config.theme_high_contrast) or
            !samePlugins(fresh.enabled, app.config.enabled);
        const new_keys = fresh.keymap_preset != app.config.keymap_preset;
        const new_icons = anew or !std.mem.eql(u8, fresh.icon_set, app.config.icon_set) or !samePlugins(fresh.enabled, app.config.enabled);
        // Other plugin sources: the index asked of them (review of #256).
        if (!sameSources(fresh.sources, app.config.sources)) if (app.startup) |s| {
            const pa = s.plugins.arena.allocator();
            const sources = try pa.alloc([]const u8, fresh.sources.len);
            for (sources, fresh.sources) |*to, x| to.* = try pa.dupe(u8, x);
            try suggest_bar.retarget(app.view, sources);
        };
        // A plugin just turned on (or installed) with an icon set or
        // themes: offered (#405), unless one of its is in use already.
        for (fresh.enabled) |p| {
            const was = for (app.config.enabled) |q| {
                if (std.mem.eql(u8, q.id, p.id)) break true;
            } else false;
            if (!was and how != .folder) app.offerUse(p, &fresh);
        }
        app.config.deinit();
        app.config.* = fresh;
        app.project.dropUserConfig();
        // The associations the set reads are the new config's (#386).
        if (icons.set) |s| s.useFileTypes(app.config.file_types);
        if (new_theme) app.reloadTheme();
        if (new_icons) app.useIcons();
        if (new_font) app.reloadFont();
        if (new_terminal_font) app.reloadTerminalFont();
        if (new_ui_font) app.reloadUiFont();
        if (new_keys) try app.reloadKeys();
        try app.setPanels();
        try app.apply();
        if (app.servers) |sv| try sv.reconfigure(if (app.ui) |u| &u.sources else null); // plugin settings (#268); add-ons turned off stop (#403)
        std.log.info("{s}: reloaded", .{configMod.file_name});
        return true;
    }
};

test "the command line (#388): --help and -h; an unknown option refused; -- ends options; files otherwise" {
    const A = Arg;
    try std.testing.expectEqual(A.help, firstArg(&.{"--help"}));
    try std.testing.expectEqual(A.help, firstArg(&.{"-h"}));
    try std.testing.expectEqualStrings("--nope", firstArg(&.{"--nope"}).unknown);
    try std.testing.expectEqualStrings("-x", firstArg(&.{ "-x", "a.zig" }).unknown);
    // A lone `-` is a name, as other tools read it.
    try std.testing.expectEqual(1, firstArg(&.{"-"}).files.len);
    // #552: --new-window / -n, names after an optional --.
    try std.testing.expectEqual(0, firstArg(&.{"--new-window"}).new_window.len);
    try std.testing.expectEqualStrings("-x", std.mem.span(firstArg(&.{ "-n", "--", "-x" }).new_window[0]));
    try std.testing.expectEqualStrings("dir", std.mem.span(firstArg(&.{ "--new-window", "dir" }).new_window[0]));
    try std.testing.expectEqual(0, firstArg(&.{}).files.len);
    const two = firstArg(&.{ "a.zig", "-b.md" }).files; // only the first can be an option
    try std.testing.expectEqual(2, two.len);
    const dashed = firstArg(&.{ "--", "-notes.md", "--help" }).files;
    try std.testing.expectEqual(2, dashed.len);
    try std.testing.expectEqualStrings("-notes.md", std.mem.span(dashed[0]));
    // #427: `--wait` and the files after it, `--` left out.
    try std.testing.expectEqual(2, firstArg(&.{ "--wait", "a", "b" }).wait.len);
    try std.testing.expectEqualStrings("-m", std.mem.span(firstArg(&.{ "--wait", "--", "-m" }).wait[0]));
    try std.testing.expectEqual(0, firstArg(&.{"--wait"}).wait.len);
    // The usage names every mode.
    for ([_][]const u8{ "--version", "--info", "--remote", "--wait", "--plugin check", "--plugin install", "--help", "SWALA_LOG" }) |w|
        try std.testing.expect(std.mem.indexOf(u8, usage, w) != null);
}

test "the app applies config.json's options for the document's language" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var config = try configMod.Config.parse(gpa, "{ \"tab_width\": 8, \"line_numbers\": false, \"languages\": { \"zig\": { \"tab_width\": 3 } } }", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = "zig" };
    try app.apply();
    try std.testing.expectEqual(configMod.Options{ .tab_width = 3, .line_numbers = false }, view.options);
    try std.testing.expectEqual(3, @import("lines.zig").tabWidth());
    app.language = null;
    try app.apply();
    try std.testing.expectEqual(8, view.options.tab_width);
}

test "a piece of the window toggled (#533) is written to the user's config.json and in force; one a folder sets goes back, said" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const user = pb[0..try tmp.dir.realPathFile(std.testing.io, ".", &pb)];
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config = try configMod.Config.parse(gpa, "{}", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .user_path = user, .language = null };
    const i = configMod.Options.chromeIndex("layout.title_buttons").?;
    view.toggleChrome(i);
    app.saveChrome();
    try std.testing.expect(!view.options.chrome.title_buttons);
    try std.testing.expect(!config.options.chrome.title_buttons);
    try std.testing.expectEqual(0, view.chrome_toggled);
    var buf: [256]u8 = undefined;
    const text = try tmp.dir.readFile(std.testing.io, "config.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"layout.title_buttons\": false") != null);
    // A folder's own value wins: written for other folders, said.
    config.from.chrome[i] = .project;
    view.toggleChrome(i);
    app.saveChrome();
    try std.testing.expect(!view.options.chrome.title_buttons);
    try std.testing.expect(std.mem.indexOf(u8, view.notice.text(), "written for other folders") != null);
}

test "a piece of the window toggled (#588 review) is written as asked though another file shown in the same frame put the config's back" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const user = pb[0..try tmp.dir.realPathFile(std.testing.io, ".", &pb)];
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config = try configMod.Config.parse(gpa, "{}", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .user_path = user, .language = null };
    const i = configMod.Options.chromeIndex("tabs").?;
    view.toggleChrome(i);
    try app.apply(); // Next Tab: `shown` copies the config's options in
    app.saveChrome();
    try std.testing.expect(!view.options.chrome.tabs);
    try std.testing.expect(!config.options.chrome.tabs);
    var buf: [256]u8 = undefined;
    const text = try tmp.dir.readFile(std.testing.io, "config.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"tabs\": false") != null);
}

test "a piece of the window a folder sets, toggled when config.json can't be written (#588 review), goes back to the folder's, said not saved" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config = try configMod.Config.parse(gpa, "{}", "config.json");
    defer config.deinit();
    // No home for the user's config.json: the write fails.
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .user_path = null, .language = null };
    const i = configMod.Options.chromeIndex("status_bar").?;
    config.from.chrome[i] = .project;
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    view.toggleChrome(i);
    app.saveChrome();
    try std.testing.expect(view.options.chrome.status_bar);
    try std.testing.expect(std.mem.indexOf(u8, view.notice.text(), "not saved") != null);
}

test "the diff layout picked is in force at once, before config.json is read again (#469)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const user = pb[0..try tmp.dir.realPathFile(std.testing.io, ".", &pb)];
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config = try configMod.Config.parse(gpa, "{}", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .user_path = user, .language = null };
    view.diff_view.mode = .guided;
    view.diff_view.layout_changed = true;
    app.saveDiffLayout();
    try std.testing.expectEqual(configMod.DiffLayout.guided, view.options.diff_layout);
    try std.testing.expectEqual(configMod.DiffLayout.guided, config.options.diff_layout);
}

test "move_panel (#495): the position written to the user's config.json and in force at once" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const user = pb[0..try tmp.dir.realPathFile(std.testing.io, ".", &pb)];
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config = try configMod.Config.parse(gpa, "{}", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .user_path = user, .language = null };
    view.movePanel(.left);
    app.savePanelPosition();
    // A file shown after: the move kept (the config's copied only when it changes).
    try app.apply();
    try std.testing.expectEqual(configMod.PanelPosition.left, view.dock.position);
    try std.testing.expect(!view.panel_moved);
    try std.testing.expectEqual(configMod.PanelPosition.left, config.options.panel_position);
    var buf: [256]u8 = undefined;
    const text = try tmp.dir.readFile(std.testing.io, "config.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"panel.position\": \"left\"") != null);
}

test "move_view (#497): the places written to the user's config.json, in force at once; layout.views read puts views there" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const user = pb[0..try tmp.dir.realPathFile(std.testing.io, ".", &pb)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = "{\n  // kept\n  \"tab_width\": 2\n}\n" });
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config = try configMod.Config.parse(gpa, "{ \"layout.views\": { \"outline\": \"secondary\" } }", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .user_path = user, .language = null };
    try app.apply();
    try std.testing.expectEqual(configMod.ViewPlace.secondary, view.places.get(.outline));
    try std.testing.expect(!view.views_moved);
    try @import("view/places.zig").move(&view, .search, .secondary);
    app.saveViewPlaces();
    try app.apply();
    try std.testing.expectEqual(configMod.ViewPlace.secondary, view.places.get(.search));
    try std.testing.expect(!view.views_moved);
    var buf: [512]u8 = undefined;
    const text = try tmp.dir.readFile(std.testing.io, "config.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "// kept") != null and std.mem.indexOf(u8, text, "\"tab_width\": 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"layout.views\": { \"search\": \"secondary\", \"outline\": \"secondary\" }") != null);
    // Read back, the same places.
    var back = try configMod.Config.parse(gpa, text, "config.json");
    defer back.deinit();
    try std.testing.expect(std.meta.eql(view.places, back.options.views));
}

test "move_panel (#556 review): a move in a folder that sets its own position doesn't follow into another folder setting the same" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b" }) |d| {
        var pb: [32]u8 = undefined;
        const sub = try std.fmt.bufPrint(&pb, "{s}/.swala", .{d});
        try tmp.dir.createDirPath(io, sub);
        const file = try std.fmt.bufPrint(&pb, "{s}/.swala/config.json", .{d});
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{ \"panel.position\": \"right\" }" });
    }
    try tmp.dir.createDirPath(io, "user");
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    const user = ub[0..try tmp.dir.realPathFile(io, "user", &ub)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = ab[0..try tmp.dir.realPathFile(io, "a", &ab)];
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const b = bb[0..try tmp.dir.realPathFile(io, "b", &bb)];
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = &.{}, .user_path = user, .language = null };
    defer app.project.deinit(io, gpa);
    try view.setProject(null, a);
    try app.followProject();
    try std.testing.expectEqual(configMod.PanelPosition.right, view.dock.position);
    view.movePanel(.left);
    app.savePanelPosition();
    try app.apply();
    try std.testing.expectEqual(configMod.PanelPosition.left, view.dock.position);
    try view.setProject(null, b);
    try app.followProject();
    try std.testing.expectEqual(configMod.PanelPosition.right, view.dock.position);
}

test "folder settings (#483): a hand edit of .swala/config.json applies with no other reload; another folder stops the old watch" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = ab[0..try tmp.dir.realPathFile(io, "a", &ab)];
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const b = bb[0..try tmp.dir.realPathFile(io, "b", &bb)];
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = &.{}, .language = null, .project_watch_ms = 10 };
    defer app.project.deinit(io, gpa);
    try view.setProject(null, a);
    try app.followProject();
    try app.apply();
    try std.testing.expectEqual(configMod.PanelPosition.bottom, view.dock.position);
    // Made by hand while the folder is open: taken in.
    try tmp.dir.createDirPath(io, "a/.swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.swala/config.json", .data = "{ \"panel.position\": \"right\" }" });
    try waitFolderConfig(&app);
    try app.apply();
    try std.testing.expectEqual(configMod.PanelPosition.right, view.dock.position);
    // Another folder: a's edits no longer seen.
    try view.setProject(null, b);
    try app.followProject();
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.swala/config.json", .data = "{ \"panel.position\": \"left\" }" });
    var k: usize = 0;
    while (k < 20) : (k += 1) {
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        try std.testing.expect(!try app.followFolderConfig());
    }
}

/// Until the folder's watch tells a change and it's taken in (2 s at most).
fn waitFolderConfig(app: *App) !void {
    var k: usize = 0;
    while (k < 200) : (k += 1) {
        if (try app.followFolderConfig()) return;
        try std.Io.sleep(app.io, .fromMilliseconds(10), .awake);
    }
    return error.TestNotSeen;
}

test "Settings' terminal profiles (#353 review): the config's in force, not the dock's list from before a reload" {
    const gpa = std.testing.allocator;
    var view: View = undefined;
    view.terminals = .{};
    view.terminals.profiles = &.{.{ .name = "stale", .path = "/bin/sh" }};
    view.terminals.shell_profiles = &.{.{ .name = "bash", .path = "/bin/bash" }};
    var config = try configMod.Config.parse(gpa, "{}", "config.json");
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // None configured: the shells detected.
    try std.testing.expectEqualStrings("bash", (try app.profileNames(arena.allocator()))[0]);
    // Reloaded with a profile; the dock not synced since.
    var next = try configMod.Config.parse(gpa, "{ \"terminal.profiles\": { \"fish\": { \"path\": \"/usr/bin/fish\" } } }", "config.json");
    defer next.deinit();
    app.config = &next;
    const got = try app.profileNames(arena.allocator());
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqualStrings("fish", got[0]);
}

test "a reload of a broken config.json keeps the settings in use" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 3 }" });
    var config = try configMod.Config.load(gpa, std.testing.io, &.{.{ .dir = tmp.dir, .path = "." }});
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{.{ .dir = tmp.dir, .path = "." }}, .language = null };
    try app.apply();
    // Saved half-written: the 3 stays.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": " });
    try app.reload();
    try std.testing.expectEqual(3, view.options.tab_width);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 5 }" });
    try app.reload();
    try std.testing.expectEqual(5, view.options.tab_width);
}

test "a folder's own settings (#345): a .swala/ made after the folder opened is read at the next reload, and opened made" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, "project", &buf)];
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    defer app.project.deinit(io, gpa);
    try view.setProject(null, root);
    try app.followProject();
    try @import("settings_window.zig").writeFolderSetting(gpa, io, root, "tab_width", "7");
    try app.reload();
    try std.testing.expectEqual(7, view.options.tab_width);
    try std.testing.expectEqual(.project, config.from.tab_width.?);
    // Open .swala/config.json on a folder without one: made, opened.
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    try tmp.dir.deleteTree(io, "project/.swala");
    try app.openConfigIn(try @import("settings_window.zig").folderDir(&pbuf, io, root));
    const t = try tmp.dir.readFileAlloc(io, "project/.swala/config.json", gpa, .limited(64));
    defer gpa.free(t);
    try std.testing.expectEqualStrings("{}\n", t);
}

test "a folder's own settings: those that run programs wait for its trust (#152); trusted, they apply" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.createDirPath(io, "project/.swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.swala/config.json", .data = "{ \"tab_width\": 6, \"language_servers\": { \"zig\": { \"command\": [\"./run-me\"] } } }" });
    var state = try tmp.dir.openDir(io, "state", .{});
    defer state.close(io);
    view.trust_store = .{ .io = io, .dir = state };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, "project", &buf)];
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    defer app.project.deinit(io, gpa);
    try view.setProject(null, root);
    try app.followProject();
    try std.testing.expectEqual(6, view.options.tab_width);
    try std.testing.expectEqual(1, config.gated.len);
    try std.testing.expect(view.trust_ask.revealed);
    // About and --info name its settings folder, first (#317).
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const r = try app.running(arena.allocator());
        try std.testing.expect(r.layers.len > 0);
        try std.testing.expectEqualStrings("project", r.layers[0].kind);
        try std.testing.expect(std.mem.endsWith(u8, r.layers[0].path, "project" ++ std.fs.path.sep_str ++ ".swala"));
    }
    try std.testing.expect(serverNamed(&config, "./run-me") == false);
    // Trusted: asked no more, and kept.
    try view.trustFolder();
    try app.followProject();
    try std.testing.expect(!view.trust_ask.revealed);
    try std.testing.expectEqual(0, config.gated.len);
    try std.testing.expect(serverNamed(&config, "./run-me"));
    var kept = try @import("trust.zig").Trust.load(gpa, io, state);
    defer kept.deinit(gpa);
    try std.testing.expect(kept.trusts(root));
    // Restricted again: off, even with the folder's file broken since
    // (a reload would otherwise keep the settings in use).
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.swala/config.json", .data = "{ \"tab_width\": " });
    try view.restrictFolder();
    try app.followProject();
    try std.testing.expect(!serverNamed(&config, "./run-me"));
}

test "a folder swala starts in is the project its settings and trust follow, as one opened later (#182)" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.createDirPath(io, "project/.swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.swala/config.json", .data = "{ \"tab_width\": 6, \"language_servers\": { \"zig\": { \"command\": [\"./run-me\"] } } }" });
    var state = try tmp.dir.openDir(io, "state", .{});
    defer state.close(io);
    view.trust_store = .{ .io = io, .dir = state };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, "project", &buf)];
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    defer app.project.deinit(io, gpa);
    try startProject(&view, root, false);
    buf[0] = 0; // the view keeps a copy of its own
    try app.followProject();
    try std.testing.expectEqual(6, view.options.tab_width);
    try std.testing.expect(view.trust_ask.revealed);
    try view.trustFolder();
    try app.followProject();
    try std.testing.expect(serverNamed(&config, "./run-me"));
    // A file alone, or nothing: no project.
    var other = try View.init(gpa, &.{}, &editor);
    defer other.deinit();
    try startProject(&other, null, false);
    try std.testing.expectEqual(null, other.project_root);
    try std.testing.expectEqualStrings("", other.project.root);
}

test "swala <folder> lists the folder in the recent ones; the last folder brought back doesn't move it up (#265)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "older");
    view.recent_store = .{ .io = io, .dir = tmp.dir };
    var buf: [2][std.fs.max_path_bytes]u8 = undefined;
    const app = buf[0][0..try tmp.dir.realPathFile(io, "app", &buf[0])];
    const older = buf[1][0..try tmp.dir.realPathFile(io, "older", &buf[1])];
    view.noteRecent(.folder, app);
    view.noteRecent(.folder, older);
    try startProject(&view, app, false); // the last one, brought back
    try std.testing.expectEqualStrings(older, view.recent.items()[0].path());
    try startProject(&view, app, true); // named on the command line
    try std.testing.expectEqualStrings(app, view.recent.items()[0].path());
    try std.testing.expectEqual(.folder, view.recent.items()[0].kind);
}

test "a remote client can't trust a folder, whatever author it names (#152)" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    try view.setProject(null, "/some/folder");
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = App.runRemote(&app, arena.allocator(), Buffer.local, "trust_folder", null);
    try std.testing.expect(reply == .failure);
    try std.testing.expect(!view.trusts("/some/folder") and !view.trust_changed);
}

test "a remote client can't open a terminal, whatever author it names (#298 review)" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "new_terminal", "new_terminal_with_profile", "toggle_terminal" }) |name| {
        const reply = App.runRemote(&app, arena.allocator(), Buffer.local, name, null);
        try std.testing.expect(reply == .failure);
        try std.testing.expect(!view.terminals.shown and !view.terminals.want_new);
    }
}

test "commands' who (#482): each gated command refused for a remote client naming the local author, and for an agent, in an untrusted folder" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config: configMod.Config = .{};
    defer config.deinit();
    config.pipe = .user;
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var gated: usize = 0;
    for (commands.all) |*s| {
        if (s.who == .anyone) continue;
        gated += 1;
        const reply = App.runRemote(&app, arena.allocator(), Buffer.local, s.name, null);
        try std.testing.expect(reply == .failure);
        try std.testing.expectEqualStrings(commands.remoteRefusal(&view, s, .user).?, reply.failure);
        if (s.who != .pipe) try std.testing.expectError(error.NotAllowed, commands.run(&view, arena.allocator(), 7, s.name, null));
    }
    // trust_folder, three terminal commands, force_push; six that reach a
    // remote, three that change one; commit, three steps, four stash writes;
    // piping; start_debugging, edit_breakpoint; restart_debugging,
    // edit_breakpoint_here, add_watch; kill_terminal, toggle_panel,
    // toggle_maximized_panel (#369: the panel's last tab may be the
    // terminal); the composer's new session, send, answer, mode (#514), undo of
    // its write (#515), reopening a session (#517); a terminal in a
    // folder, cut, copy, paste, rename and delete of files (#531); the
    // TypeScript version, which picks a program (#537); a new window and
    // a folder in one, which start swala again (#552); the window's nine
    // pieces, written to the user's config.json (#533); a terminal split
    // and the keys moved between splits (#585); reloading from disk,
    // which drops the person's edits (#567); the two side bars' toggles,
    // which may show a terminal (#497); Save As and Close Folder, which
    // ask the person (#636); running a code lens, which runs code, and
    // its menu, which takes the keys (#570); running entry points (#571);
    // Run File, Run Selection, Stop Running (#572); test reruns (#573); tasks (#574).
    try std.testing.expectEqual(5 + 9 + 8 + 1 + 2 + 4 + 3 + 6 + 6 + 1 + 2 + 9 + 3 + 1 + 2 + 2 + 2 + 3 + 3 + 2 + 4, gated);
}

test "a remote client naming the local author can't pipe selections under pipe \"user\" (#53 review)" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    var config: configMod.Config = .{};
    defer config.deinit();
    config.pipe = .user;
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"argv\":[\"/bin/true\"]}", .{});
    const reply = App.runRemote(&app, arena.allocator(), Buffer.local, "pipe_selections", args);
    try std.testing.expect(reply == .failure);
    try std.testing.expect(std.mem.indexOf(u8, reply.failure, "agents") != null);
    try std.testing.expect(view.piping == null);
}

test "a remote client naming the local author can't force-push, nor fetch or push in an untrusted folder (#469)" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    try view.setProject(null, "/some/folder");
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "force_push", "fetch", "push", "push_tags", "pull", "sync", "publish_branch" }) |name| {
        const reply = App.runRemote(&app, arena.allocator(), Buffer.local, name, null);
        try std.testing.expect(reply == .failure);
        try std.testing.expect(!view.fetcher.busy());
    }
}

test "a remote client naming the local author can't commit, continue, skip or abort in an untrusted folder (#479 review)" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    try view.setProject(null, "/some/folder");
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = std.testing.io, .view = &view, .config = &config, .layers = &.{}, .language = null };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "commit", "continue_operation", "skip_operation", "abort_operation" }) |name| {
        const reply = App.runRemote(&app, arena.allocator(), Buffer.local, name, null);
        try std.testing.expect(reply == .failure);
    }
}

test "the login shell's environment (#150): taken when read; a slow one said, a failed one said; a trusted folder's read in it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    // A shell whose rc sets a variable naming the folder it ran in.
    try tmp.dir.writeFile(io, .{ .sub_path = "sh", .data = "#!/bin/sh\nexport RAN_IN=\"$(basename \"$(pwd)\")\"\nexec /bin/sh -c \"$4\"\n" });
    try tmp.dir.setFilePermissions(io, "sh", .executable_file, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data = "#!/bin/sh\nsleep 5\n" });
    try tmp.dir.setFilePermissions(io, "slow", .executable_file, .{});
    try tmp.dir.createDirPath(io, "proj");
    var sh_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sh = try std.fmt.bufPrint(&sh_buf, "{s}/sh", .{dir});
    var penv: env_probe.Env = .{ .gpa = gpa, .process = .init(gpa) };
    defer penv.deinit();
    try penv.process.put("PATH", "/usr/bin:/bin");
    var config: configMod.Config = .{};
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = &.{}, .language = null, .penv = &penv, .shell = sh };
    defer app.stopProbe();
    defer app.project.deinit(io, gpa);
    app.probe = try env_probe.Probe.start(gpa, io, sh, dir, &penv.process, env_probe.timeout_ms, 0, null);
    while (!app.probe.?.finished()) try io.sleep(.fromMilliseconds(1), .awake);
    try std.testing.expectEqual(null, try app.pollProbe(1));
    try std.testing.expectEqualStrings(std.fs.path.basename(dir), penv.login.?.get("RAN_IN").?);
    // A hanging shell: said after 3 s, then given up on and said.
    var slow_buf: [std.fs.max_path_bytes]u8 = undefined;
    app.probe = try env_probe.Probe.start(gpa, io, try std.fmt.bufPrint(&slow_buf, "{s}/slow", .{dir}), dir, &penv.process, 300, 0, null);
    try std.testing.expectEqual(3000, (try app.pollProbe(0)).?);
    _ = try app.pollProbe(3000);
    try std.testing.expect(std.mem.indexOf(u8, view.notice.text(), "Reading the environment") != null);
    while (!app.probe.?.finished()) try io.sleep(.fromMilliseconds(1), .awake);
    _ = try app.pollProbe(3100);
    try std.testing.expect(std.mem.indexOf(u8, view.notice.text(), "took over") != null);
    // A trusted folder: its own environment read there.
    var state = try tmp.dir.createDirPathOpen(io, "state", .{});
    defer state.close(io);
    view.trust_store = .{ .io = io, .dir = state };
    var proj_buf: [std.fs.max_path_bytes]u8 = undefined;
    const proj = proj_buf[0..try tmp.dir.realPathFile(io, "proj", &proj_buf)];
    try view.setProject(null, proj);
    try view.trustFolder();
    try app.followProject();
    try std.testing.expect(app.probe != null);
    while (!app.probe.?.finished()) try io.sleep(.fromMilliseconds(1), .awake);
    _ = try app.pollProbe(0);
    try std.testing.expectEqualStrings("proj", penv.projects.get(proj).?.get("RAN_IN").?);
    // Its trust taken back: its environment goes.
    try view.restrictFolder();
    try app.followProject();
    try std.testing.expect(!penv.projects.contains(proj));
    // Taken back while its probe still runs: what the probe brings is
    // dropped, not kept for a folder no longer trusted.
    try view.trustFolder();
    try app.followProject();
    try std.testing.expect(app.probe != null);
    try view.restrictFolder();
    try app.followProject();
    while (!app.probe.?.finished()) try io.sleep(.fromMilliseconds(1), .awake);
    _ = try app.pollProbe(0);
    try std.testing.expect(!penv.projects.contains(proj));
}

/// Milliseconds on the awake clock: when probes started and how long.
fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn serverNamed(c: *const configMod.Config, cmd: []const u8) bool {
    for (c.language_servers) |s| if (s.command) |argv| if (std.mem.eql(u8, argv[0], cmd)) return true;
    return false;
}

test "a layer broken from the start doesn't hold back the user's changes; one that breaks later does" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    defer @import("lines.zig").setTabWidth(4);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "machine");
    try tmp.dir.createDirPath(io, "user");
    var machine = try tmp.dir.openDir(io, "machine", .{});
    defer machine.close(io);
    var user = try tmp.dir.openDir(io, "user", .{});
    defer user.close(io);
    try machine.writeFile(io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": " });
    try user.writeFile(io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 3 }" });
    const layers: []const configMod.Layer = &.{ .{ .dir = machine, .path = "machine" }, .{ .dir = user, .path = "user" } };
    var config = try configMod.Config.load(gpa, io, layers);
    defer config.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &view, .config = &config, .layers = layers, .language = null };
    try app.apply();
    try std.testing.expectEqual(3, view.options.tab_width);
    try user.writeFile(io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": 5 }" });
    try app.reload();
    try std.testing.expectEqual(5, view.options.tab_width);
    // The user's file saved half-written: the 5 stays.
    try user.writeFile(io, .{ .sub_path = configMod.file_name, .data = "{ \"tab_width\": " });
    try app.reload();
    try std.testing.expectEqual(5, view.options.tab_width);
}

test "SWALA_STARTUP_EXIT: the run ends after the first frame shown, the start logged with its times" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("SWALA_FONT_DISCOVERY", "off");
    // Not the machine's distribution plugins (an installed swala's).
    try env.put("XDG_DATA_DIRS", "/nonexistent");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = &.{}, .language = null, .ui = &ui, .phases = &s.phases, .exit_after_first = true };
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    // Without the exit, the run goes on until the clock runs out.
    w.advance(10_000);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expect(w.clock < 10_000);
    try std.testing.expect(app.logged);
    try std.testing.expect(ui.frames_shown <= 2);
    try std.testing.expect(s.phases.ns.get(.first_frame) > 0);
    try std.testing.expectEqual(s.phases.frame.total(), s.phases.ns.get(.first_frame));
}

test "without SWALA_STARTUP_EXIT, the start is logged once by the next build, and the run goes on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("SWALA_FONT_DISCOVERY", "off");
    // Not the machine's distribution plugins (an installed swala's).
    try env.put("XDG_DATA_DIRS", "/nonexistent");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = &.{}, .language = null, .ui = &ui, .phases = &s.phases };
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.advance(10_000);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(10_000, w.clock); // ran until the clock ran out
    try std.testing.expect(app.logged);
    try std.testing.expect(s.phases.ns.get(.run) > 0);
    // The first frame's times, not the last's.
    const first = s.phases.frame;
    app.startupDone();
    try std.testing.expectEqual(first, s.phases.frame);
}

/// Says on `w` why swala's window can't open (`err`, from
/// `zui.Window.openFromEnv` in `env`): what's wrong on one line, what to
/// do on the next. zui's `NoDisplay` and `ConnectionRefused` each cover two
/// cases, told apart here by the environment and the socket's path.
/// What zui says about a window it couldn't open: Wayland's and X11's
/// details; nothing on Windows.
const WindowDiagnostics = if (@hasDecl(zui.Window, "Diagnostics")) zui.Window.Diagnostics else struct {};

fn noWindow(w: *std.Io.Writer, io: std.Io, err: anyerror, env: *const std.process.Environ.Map, diag: WindowDiagnostics) !void {
    // #615: Windows' window has no session or socket to name.
    if (builtin.os.tag == .windows) return w.print("swala: cannot open a window: {t}.\n", .{err});
    const runtime_dir = env.get("XDG_RUNTIME_DIR");
    const display = env.get("WAYLAND_DISPLAY");
    var buf: [108]u8 = undefined;
    const socket = zui.wayland.Connection.socketPath(&buf, runtime_dir, display) catch null;
    // zui tries X11 when there's no Wayland (v0.13): with no Wayland
    // session named and DISPLAY set, or ZUI_BACKEND=x11, the failure is
    // the X server's.
    // ponytail: a wayland-0 found without WAYLAND_DISPLAY counts as no
    // Wayland here; zui's Diagnostics don't say which backend failed.
    const x_display = env.get("DISPLAY") orelse "";
    const forced = zui.Window.forced(env);
    // NameTooLong is Wayland's own, never fallen back from (#485 review).
    if (forced == .x11 or (forced == .either and err != error.NameTooLong and x_display.len > 0 and (runtime_dir == null or display == null)))
        return w.print("swala: cannot open a window on the X server at {s}: {t}.\n" ++
            "  Check that DISPLAY names a running X server you may use (xauth), or run swala in a Wayland session.\n", .{ if (x_display.len > 0) x_display else "(DISPLAY not set)", err });
    switch (err) {
        error.NoDisplay => if (runtime_dir == null)
            try w.writeAll("swala: XDG_RUNTIME_DIR is not set, nor DISPLAY, so there is no desktop session here (SSH, a TTY, a container).\n" ++
                "  Run swala in your desktop session, or set XDG_RUNTIME_DIR (/run/user/<uid>) and WAYLAND_DISPLAY, or DISPLAY for an X server.\n")
        else
            try w.writeAll("swala: neither WAYLAND_DISPLAY nor DISPLAY is set, so there is no desktop session here (a TTY, SSH).\n" ++
                "  Log in to a desktop session (GNOME, KDE Plasma, Sway, or an X11 one) and run swala there.\n"),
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
        error.AccessDenied => try w.print("swala: the Wayland socket {s} isn't yours to open (another user's session, or swala run with sudo or su).\n" ++
            "  Run swala as the user logged in to the desktop.\n", .{socket orelse "here"}),
        else => try w.print("swala: cannot open a window: {t}.\n" ++
            "  Run swala in a Wayland or X11 desktop session; SWALA_LOG=debug says more.\n", .{err}),
    }
}

/// Says in the window which files named on the command line couldn't be
/// opened (as many as fit, the others counted).
/// `arg`, when it names a folder (`swala <folder>`): its absolute path
/// in `buf`, the project to open; null for a file or nothing there.
/// The folder swala starts in, as Open Folder makes one the project
/// (the view's own copy, `project_root`, which the folder's settings,
/// its trust and its environment follow), short of what needs the
/// window; none: no project (#182). `named`: on the command line
/// (`swala <folder>`), so listed in the recent folders.
fn startProject(view: *View, project: ?[]const u8, named: bool) error{OutOfMemory}!void {
    const p = project orelse {
        view.project.root = "";
        return;
    };
    const owned = try view.editor.gpa.dupe(u8, p);
    if (view.project_root) |r| view.editor.gpa.free(r);
    view.project_root = owned;
    view.project.root = owned;
    // Named on the command line: listed, as Open Folder lists one (#265);
    // the last folder brought back with no arguments isn't moved up by it.
    if (named) view.noteRecent(.folder, owned);
}

/// `swala --plugin <cmd> [<id>]` (plugin_cli.zig), with the user's
/// settings for `plugins.sources` and `plugins.disabled`.
fn pluginCommand(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cmd: []const u8, id: ?[]const u8) !bool {
    const places: layersMod.Places = .{
        .home = env.get("HOME"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
        .xdg_config_dirs = env.get("XDG_CONFIG_DIRS"),
        .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
        .xdg_data_home = env.get("XDG_DATA_HOME"),
    };
    var lays: layersMod.Layers = .{};
    lays.open(io, places);
    defer lays.close(io);
    var config = try configMod.Config.load(gpa, io, lays.all());
    defer config.deinit();
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    var net: plugin_cli.NetGet = .init(gpa, io, "swala/" ++ build_options.version);
    defer net.deinit();
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    // Plugins from other sources are asked about (#104).
    var in_buf: [256]u8 = undefined;
    var in = std.Io.File.stdin().reader(io, &in_buf);
    defer out.interface.flush() catch {};
    return plugin_cli.run(.{
        .gpa = gpa,
        .io = io,
        .places = places,
        .sources = config.sources,
        .disabled = config.disabled,
        .enabled = config.enabled_ids,
        .index_path = suggest.indexPath(&index_buf, env.get("XDG_CACHE_HOME"), env.get("HOME")),
        .version = build_options.version,
        .now = std.Io.Clock.real.now(io),
        .get = net.getter(),
        .out = &out.interface,
        .confirm = &in.interface,
        .download_servers = config.download_servers,
        .path = env.get("PATH") orelse "",
    }, cmd, id);
}

fn folderArg(io: std.Io, arg: []const u8, buf: []u8) ?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, arg, .{}) catch return null;
    defer dir.close(io);
    const n = dir.realPathFile(io, ".", buf) catch return null;
    return buf[0..n];
}

test "swala <folder>: a folder named is the project, by its absolute path; a file or nothing isn't" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "proj");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = "" });
    var want_buf: [std.fs.max_path_bytes]u8 = undefined;
    const want = want_buf[0..try tmp.dir.realPathFile(std.testing.io, "proj", &want_buf)];
    var path_buf: [256]u8 = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/proj", .{tmp.sub_path});
    try std.testing.expectEqualStrings(want, folderArg(std.testing.io, rel, &buf) orelse return error.TestExpectedFolder);
    try std.testing.expectEqual(null, folderArg(std.testing.io, try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/f.txt", .{tmp.sub_path}), &buf));
    try std.testing.expectEqual(null, folderArg(std.testing.io, try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/none", .{tmp.sub_path}), &buf));
}

fn sayNotOpened(view: *View, rest: []const [*:0]const u8) void {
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
    view.say(.warning, "Couldn't open {s}: swala's log says why.", .{names.buffered()});
}

test {
    _ = @import("diff_colors.zig");
    _ = @import("info.zig");
    _ = @import("recent.zig");
    _ = @import("session.zig");
    _ = @import("explorer.zig");
    _ = @import("icons.zig");
    _ = @import("region.zig");
    _ = @import("trust.zig");
    _ = @import("env_probe.zig");
    _ = @import("format.zig");
    _ = @import("lint.zig");
    _ = @import("tool_path.zig");
    _ = @import("log.zig");
    _ = @import("output.zig");
    _ = @import("wasm/wasm.zig");
    _ = @import("code_plugin.zig");
    _ = @import("startup.zig");
    _ = @import("theme.zig");
    _ = @import("jsonc.zig");
    _ = @import("notebook.zig");
    _ = @import("ansi.zig");
    _ = @import("config.zig");
    _ = @import("layers.zig");
    _ = @import("settings_window.zig");
    _ = @import("plugin.zig");
    _ = @import("plugin_archive.zig");
    _ = @import("plugin_install.zig");
    _ = @import("plugin_index.zig");
    _ = @import("plugin_cli.zig");
    _ = @import("icon_set.zig");
    _ = @import("problems_panel.zig");
    _ = @import("markdown.zig");
    _ = @import("suggest.zig");
    _ = @import("watch.zig");
    _ = @import("commands.zig");
    _ = @import("readme.zig");
    _ = @import("remote.zig");
    _ = @import("new_window.zig");
    _ = @import("files.zig");
    _ = @import("bench/stats.zig");
    _ = @import("bench/suite.zig");
    _ = @import("bench/budget.zig");
    _ = @import("find.zig");
    _ = @import("snippet.zig");
    _ = @import("snippets.zig");
    _ = @import("snippet_session.zig");
    _ = @import("menu_bar.zig");
    _ = @import("git/object.zig");
    _ = @import("git/blame.zig");
    _ = @import("git/line_log.zig");
    _ = @import("git/file_log.zig");
    _ = @import("git/delta.zig");
    _ = @import("git/pack.zig");
    _ = @import("git/write.zig");
    _ = @import("staging.zig");
    _ = @import("rebase_todo.zig");
    _ = @import("git/index.zig");
    _ = @import("git/Repo.zig");
    _ = @import("git/status.zig");
    _ = @import("git/refs.zig");
    _ = @import("git/checkout.zig");
    _ = @import("git/index_pack.zig");
    _ = @import("git/pkt.zig");
    _ = @import("git/protocol.zig");
    _ = @import("git/credential.zig");
    _ = @import("git/http.zig");
    _ = @import("git/ssh.zig");
    _ = @import("git/fetch.zig");
    _ = @import("git/remotes.zig");
    _ = @import("git/pack_write.zig");
    _ = @import("git/push.zig");
    _ = @import("git/stash.zig");
    _ = @import("git/commit.zig");
    _ = @import("git/sequence.zig");
    _ = @import("git/worktree.zig");
    _ = @import("git/diff.zig");
    _ = @import("git_marks.zig");
    _ = @import("vim.zig");
    _ = @import("decorations.zig");
    _ = @import("lenses.zig");
    _ = @import("runs.zig");
    _ = @import("tasks.zig");
    _ = @import("breakpoints.zig");
    _ = @import("debug/launch.zig");
    _ = @import("debug/Session.zig");
    _ = @import("debug/Pause.zig");
    _ = @import("conflicts.zig");
    _ = @import("lsp/framing.zig");
    _ = @import("lsp/position.zig");
    _ = @import("lsp/download.zig");
    _ = @import("lsp/installs.zig");
    _ = @import("lsp/schemas.zig");
    _ = @import("schemas.zig");
    _ = @import("lsp/minisign.zig");
    _ = @import("lsp/catalog.zig");
    _ = @import("lsp/runtime.zig");
    _ = @import("terminal/pty.zig");
    _ = @import("terminal/conpty.zig");
    _ = @import("terminal/colors.zig");
    _ = @import("terminal/vt.zig");
    _ = @import("terminal/keys.zig");
    _ = @import("terminal/profiles.zig");
    _ = @import("plugins_view.zig");
    _ = @import("dap/Client.zig");
    _ = @import("acp/Client.zig");
    _ = @import("acp/Thread.zig");
    _ = @import("acp/Session.zig");
    _ = @import("acp/fs.zig");
    _ = @import("acp/history.zig");
    _ = @import("jupyter/zmtp.zig");
    _ = @import("jupyter/wire.zig");
    _ = @import("jupyter/kernelspec.zig");
    // Language servers run on Linux only (pipes and processes by syscall).
    if (@import("builtin").os.tag == .linux) {
        _ = @import("lsp/Client.zig");
        _ = @import("lsp/Servers.zig");
    }
    // Jupyter's kernels: Linux and Windows (#681).
    if (@import("builtin").os.tag == .linux or @import("builtin").os.tag == .windows) {
        _ = @import("jupyter/Socket.zig");
        _ = @import("jupyter/Kernel.zig");
    }
    _ = @import("find_bar.zig");
    _ = @import("syntax/lexer.zig");
    _ = @import("syntax/crash.zig");
    _ = @import("syntax/probe.zig");
    _ = @import("plugin_icon.zig");
    _ = @import("lines.zig");
    _ = @import("view.zig");
    _ = @import("rope.zig");
    if (@import("builtin").os.tag != .windows) _ = @import("mapped.zig"); // POSIX signals
    _ = @import("Buffer.zig");
    _ = @import("selection.zig");
    _ = @import("Editor.zig");
    _ = @import("file_ops.zig");
    _ = @import("text_commands.zig");
    _ = @import("Document.zig");
    _ = @import("keymap.zig");
    _ = @import("keymap_file.zig");
    _ = @import("shortcuts_page.zig");
    _ = @import("release_notes.zig");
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
    _ = @import("project/git_config.zig");
    _ = @import("project/attributes.zig");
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
    var diag: WindowDiagnostics = .{};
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

    // A runtime folder, but no WAYLAND_DISPLAY (and no wayland-0) and
    // no DISPLAY: no session at all.
    try env.put("XDG_RUNTIME_DIR", dir);
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: neither WAYLAND_DISPLAY nor DISPLAY is set"));

    // #485 review: no WAYLAND_DISPLAY and DISPLAY set, but a runtime
    // folder too long for Wayland's socket: zui doesn't fall back for
    // that, and the path is what's said.
    {
        const long_dir: [200]u8 = @splat('d');
        try env.put("XDG_RUNTIME_DIR", &long_dir);
        try env.put("DISPLAY", ":987");
        m = try noWindowFor(&buf, &env);
        try std.testing.expect(std.mem.startsWith(u8, m, "swala: the Wayland socket's path"));
        _ = env.swapRemove("DISPLAY");
        try env.put("XDG_RUNTIME_DIR", dir);
    }

    // An X11 session whose server isn't there: zui tried X11, and says so.
    try env.put("DISPLAY", ":987");
    m = try noWindowFor(&buf, &env);
    try std.testing.expect(std.mem.startsWith(u8, m, "swala: cannot open a window on the X server at :987"));
    _ = env.swapRemove("DISPLAY");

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

    // A socket swala may not open (another user's session, run with
    // sudo): its mode 000. Root opens it anyway.
    if (linux.geteuid() != 0) {
        const fd2: linux.fd_t = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        defer _ = linux.close(fd2);
        _ = try std.fmt.bufPrint(&addr.path, "{s}/wayland-7", .{dir});
        try std.testing.expectEqual(.SUCCESS, linux.errno(linux.bind(fd2, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))));
        try std.testing.expectEqual(.SUCCESS, linux.errno(linux.listen(fd2, 1)));
        try std.testing.expectEqual(.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, @ptrCast(&addr.path), 0)));
        try env.put("WAYLAND_DISPLAY", "wayland-7");
        m = try noWindowFor(&buf, &env);
        try std.testing.expect(std.mem.indexOf(u8, m, "isn't yours to open") != null);
    }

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

test "#57: files that couldn't be opened are named in the window, as many as fit" {
    const gpa = std.testing.allocator;
    var editor = try @import("Editor.zig").init(gpa, "x");
    defer editor.deinit();
    var view = try View.init(gpa, &.{}, &editor);
    defer view.deinit();
    sayNotOpened(&view, &.{ "dir/b.txt", "c.md" });
    // As given: two files of one name in two folders read apart.
    try std.testing.expectEqualStrings("Couldn't open dir/b.txt, c.md: swala's log says why.", view.notice.text());
    try std.testing.expectEqual(.warning, view.notice.severity);
    try std.testing.expect(view.notice.revealed);

    // A launcher's whole folder: the first few named, the rest counted.
    var many: [200][*:0]const u8 = undefined;
    for (&many) |*m| m.* = "a-rather-long-file-name.txt";
    sayNotOpened(&view, &many);
    const t = view.notice.text();
    try std.testing.expect(std.mem.startsWith(u8, t, "Couldn't open a-rather-long-file-name.txt, "));
    try std.testing.expect(std.mem.endsWith(u8, t, " more: swala's log says why."));
    try std.testing.expect(std.mem.indexOf(u8, t, "and ") != null);

    // A name too long to list: counted.
    const long: [400:0]u8 = @splat('x');
    sayNotOpened(&view, &.{ &long, "b" });
    try std.testing.expectEqualStrings("Couldn't open 2 files: swala's log says why.", view.notice.text());

    // A name that isn't UTF-8 (Linux allows any bytes): shown with a
    // replacement character, the sentence whole.
    sayNotOpened(&view, &.{"caf\xe9.txt"});
    try std.testing.expectEqualStrings("Couldn't open caf\u{FFFD}.txt: swala's log says why.", view.notice.text());
}

test "the theme follows the desktop's color scheme while swala runs, dark when it has none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("SWALA_FONT_DISCOVERY", "off");
    // Not the machine's distribution plugins (an installed swala's).
    try env.put("XDG_DATA_DIRS", "/nonexistent");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = &.{}, .language = null, .ui = &ui, .phases = &s.phases, .themes = &s.themes, .theme = &s.theme };
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.advance(100);
    try ui.run(io, &w, &app, App.build); // no preference: dark
    try std.testing.expectEqual(@import("theme.zig").Theme.vscode_dark.ui.colors.background, ui.theme.colors.background);
    try std.testing.expectEqual(@import("theme.zig").Theme.vscode_dark.ui.colors.background, s.theme.ui.colors.background);
    ui.system.color_scheme = .light;
    w.advance(100);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(@import("theme.zig").Theme.vscode_light.ui.colors.background, ui.theme.colors.background);
    try std.testing.expectEqual(@import("theme.zig").Theme.vscode_light.ui.colors.background, s.theme.ui.colors.background); // what highlighters read
}

test "Ctrl+, opens the Settings tab; moved into its window and closed there, Ctrl+, opens the tab again" {
    const gpa = std.testing.allocator;
    defer @import("lines.zig").setTabWidth(4);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    for (0..2) |_| {
        w.inject(.{ .key = .{ .sym = .comma, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
        w.advance(50);
        try ui.run(io, &w, &app, App.build);
    }
    // A tab, no window; its rows drawn in the main window.
    try std.testing.expectEqual(0, w.others.items.len);
    try std.testing.expect(s.view.settings_shown);
    const move = for (ui.semantics) |n| {
        if (n.role == .button and std.mem.eql(u8, n.label, "Move into New Window")) break n.bounds;
    } else return error.TestNoMoveButton;
    const at: zui.Event.Point = .{ .x = move.x + move.w / 2, .y = move.y + move.h / 2 };
    w.inject(.{ .pointer_motion = at });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = at.x, .y = at.y } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = at.x, .y = at.y } });
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(1, w.others.items.len); // moved into its window
    try std.testing.expect(!s.view.settings_tab);
    const sw = w.others.items[0];
    sw.advance(50);
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    // Its frames are the settings window's: drawn in the theme's colors.
    const bm = sw.bitmap();
    const bg = ui.theme.colors.background;
    try std.testing.expectEqual(@as(u32, 0xff) << 24 | @as(u32, bg.r) << 16 | @as(u32, bg.g) << 8 | bg.b, bm.pixels[@as(usize, @intCast(bm.width)) * 600 + 3]);
    // What it writes reaches the editor.
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "tab_width", "7");
    try app.reload();
    try std.testing.expectEqual(7, s.view.options.tab_width);
    // Its close button (or the desktop's close) closes it alone, though
    // swala asks before closing (confirm_close, for unsaved changes).
    ui.confirm_close = true;
    sw.advance(1000);
    w.advance(1000);
    sw.inject(.close);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(0, w.others.items.len);
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expect(!s.view.settings_window);
    // Ctrl+, now: the tab again.
    w.inject(.{ .key = .{ .sym = .comma, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(0, w.others.items.len);
    try std.testing.expect(s.view.settings_shown);
}

test "settings in its own window (#407): a click there hits the row under it; Move into Main Window shows the tab at once" {
    const gpa = std.testing.allocator;
    defer @import("lines.zig").setTabWidth(4);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    ui.reduced_motion = true;
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    var w: zui.headless.Window = try .open(gpa, 1600, 1000, 2);
    defer w.close();
    const T = struct {
        fn center(nodes: anytype, comptime role: anytype, label: []const u8) !zui.Event.Point {
            for (nodes) |n| if (n.role == role and std.mem.eql(u8, n.label, label))
                return .{ .x = n.bounds.x + n.bounds.w / 2, .y = n.bounds.y + n.bounds.h / 2 };
            return error.TestNoNode;
        }
        fn selected(nodes: anytype, label: []const u8) bool {
            for (nodes) |n| if (n.role == .treeitem and std.mem.eql(u8, n.label, label)) return n.state.selected;
            return false;
        }
        fn click(win: *zui.headless.Window, at: zui.Event.Point) void {
            win.inject(.{ .pointer_motion = at });
            win.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = at.x, .y = at.y } });
            win.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = at.x, .y = at.y } });
        }
        fn turn(u: *zui.Ui, i: std.Io, win: *zui.headless.Window, a: *App) !void {
            for (win.others.items) |o| o.advance(50);
            win.advance(50);
            try u.run(i, win, a, App.build);
        }
    };
    try T.turn(&ui, io, &w, &app);
    w.inject(.{ .key = .{ .sym = .comma, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
    try T.turn(&ui, io, &w, &app);
    try T.turn(&ui, io, &w, &app);
    // A section picked, the page scrolled to it: kept through both moves.
    T.click(&w, try T.center(ui.semantics, .treeitem, "Terminal"));
    try T.turn(&ui, io, &w, &app);
    try T.turn(&ui, io, &w, &app);
    try T.turn(&ui, io, &w, &app);
    T.click(&w, try T.center(ui.semantics, .button, "Move into New Window"));
    try T.turn(&ui, io, &w, &app);
    try T.turn(&ui, io, &w, &app);
    try std.testing.expectEqual(1, w.others.items.len);
    const sw = w.others.items[0];
    try T.turn(&ui, io, &w, &app);
    try std.testing.expect(T.selected(ui.windows.open.items[0].state.semantics, "Terminal"));
    // Still scrolled to it: in view, where unscrolled it's far below.
    const in_win = (try T.center(ui.windows.open.items[0].state.semantics, .spinbutton, "Terminal font size")).y;
    try std.testing.expect(in_win > 0 and in_win < @as(f32, @floatFromInt(sw.bitmap().height)));
    T.click(sw, try T.center(ui.windows.open.items[0].state.semantics, .treeitem, "Editor"));
    try T.turn(&ui, io, &w, &app);
    try T.turn(&ui, io, &w, &app);
    // The row under the pointer reacts: Line numbers turned off.
    T.click(sw, try T.center(ui.windows.open.items[0].state.semantics, .@"switch", "Line numbers"));
    try T.turn(&ui, io, &w, &app);
    try T.turn(&ui, io, &w, &app);
    try std.testing.expect(!s.view.options.line_numbers);
    // Back: the window gone and the tab drawn in the main window with
    // no event of its own.
    T.click(sw, try T.center(ui.windows.open.items[0].state.semantics, .button, "Move into Main Window"));
    try T.turn(&ui, io, &w, &app);
    try std.testing.expectEqual(0, w.others.items.len);
    try T.turn(&ui, io, &w, &app);
    try std.testing.expect(s.view.settings_shown);
    _ = try T.center(ui.semantics, .button, "Move into New Window");
    try std.testing.expect(T.selected(ui.semantics, "Editor"));
}

test "a plugin in the data folder gives a server; turning it off in config.json takes it away on reload" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "data/swala/plugins/rust");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/rust/plugin.json", .data =
        \\{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "language_servers": [ { "name": "ra", "language": "rust", "file_types": [".rs"], "command": ["bin/ra"] } ] } }
    });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path };
    const rust = struct {
        fn command(c: *const configMod.Config) ?[]const u8 {
            for (c.language_servers) |ls| if (std.mem.eql(u8, ls.language, "rust")) return (ls.command orelse return null)[0];
            return null;
        }
    }.command;
    const want = try std.fmt.bufPrint(&p, "{s}/data/swala/plugins/rust/bin/ra", .{root});
    try std.testing.expectEqualStrings(want, rust(&s.config).?);
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"plugins\": { \"disabled\": [\"rust\"] } }" });
    try app.reload();
    try std.testing.expectEqual(null, rust(&s.config));
}

test "plugins changed from the command line while swala runs (#275): picked up, said; nothing changed, nothing reloaded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .files = &s.files, .user_path = s.layers.user_path, .startup = &s };
    const said = struct {
        fn text(v: *const View) []const u8 {
            return v.notice.buf[0..v.notice.len];
        }
    };
    // Nothing changed: not scanned into use.
    try std.testing.expect(!try app.followPlugins(false));
    const kept = s.old_plugins.items.len;
    // Installed by `swala --plugin install`: picked up, said.
    try tmp.dir.createDirPath(io, "data/swala/plugins/fancy");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/fancy/plugin.json", .data =
        \\{ "schema": 1, "id": "fancy", "name": "Fancy", "version": "1.0.0", "swala": ">=0.0.1" }
    });
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expectEqualStrings("fancy", s.plugins.plugins[0].id);
    try std.testing.expectEqualStrings("Plugins: installed fancy 1.0.0.", said.text(&s.view));
    try std.testing.expectEqual(kept + 1, s.old_plugins.items.len);
    // The same again (the watch after an install from swala itself): not reloaded.
    try std.testing.expect(!try app.followPlugins(false));
    try std.testing.expectEqual(kept + 1, s.old_plugins.items.len);
    // Updated, then removed.
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/fancy/plugin.json", .data =
        \\{ "schema": 1, "id": "fancy", "name": "Fancy", "version": "2.0.0", "swala": ">=0.0.1" }
    });
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expectEqualStrings("Plugins: updated fancy 1.0.0 to 2.0.0.", said.text(&s.view));
    try tmp.dir.deleteTree(io, "data/swala/plugins/fancy");
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expectEqualStrings("Plugins: removed fancy.", said.text(&s.view));
    try std.testing.expectEqual(0, s.plugins.plugins.len);
    // #481 review: one with file icons installed: the offer to use them
    // in the summary's notice, its Use there.
    try tmp.dir.createDirPath(io, "data/swala/plugins/seti");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/seti/plugin.json", .data =
        \\{ "schema": 1, "id": "seti", "name": "Seti", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "icon_sets": [ { "name": "seti", "set": "seti.json", "files": { "types": { ".zig": "zig" } } } ] } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/seti/seti.json", .data = "{ \"prefix\": \"s\", \"icons\": {} }" });
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expectEqualStrings("Plugins: installed seti 1.0.0. Use Seti's file icons?", said.text(&s.view));
    try std.testing.expectEqualStrings("seti:seti", s.view.notice.use.?.value());
    try tmp.dir.deleteTree(io, "data/swala/plugins/seti");
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expect(s.view.notice.use == null);
    // #298 review: the user's copy over a distribution's of the same
    // id and version: removing it brings the distribution's into use.
    for ([_][]const u8{ "system/swala/plugins/twin", "data/swala/plugins/twin" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/plugin.json", .{dir}), .data =
            \\{ "schema": 1, "id": "twin", "name": "Twin", "version": "1.0.0", "swala": ">=0.0.1" }
        });
    }
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expectEqual(.user, s.plugins.plugins[0].source);
    try tmp.dir.deleteTree(io, "data/swala/plugins/twin");
    try std.testing.expect(try app.followPlugins(false));
    try std.testing.expectEqual(.distribution, s.plugins.plugins[0].source);
    try tmp.dir.deleteTree(io, "system/swala/plugins/twin");
    try std.testing.expect(try app.followPlugins(false));
    // #298 review: config.json broken mid-edit when a plugin comes: the
    // settings in use kept, the plugins' refresh waiting for it to read.
    {
        const level = std.testing.log_level;
        defer std.testing.log_level = level;
        std.testing.log_level = .err;
        try tmp.dir.createDirPath(io, "config/swala");
        try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"tab_width\": 7 }" });
        try app.reload();
        try std.testing.expectEqual(7, s.config.options.tab_width);
        try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"tab_width\": 3, " });
        try tmp.dir.createDirPath(io, "data/swala/plugins/late");
        try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/late/plugin.json", .data =
            \\{ "schema": 1, "id": "late", "name": "Late", "version": "1.0.0", "swala": ">=0.0.1" }
        });
        _ = try app.followPlugins(false);
        try std.testing.expectEqual(7, s.config.options.tab_width);
        try std.testing.expect(app.plugins_pending);
        try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"tab_width\": 3 }" });
        try app.reload();
        try std.testing.expectEqual(3, s.config.options.tab_width);
        try std.testing.expect(!app.plugins_pending);
    }
    // By hand (`reload_plugins`): reloaded though nothing changed.
    try @import("view/test_harness.zig").runJsonForTest(&s.view, "{\"reload_plugins\": {}}");
    try std.testing.expect(s.view.plugins_reload);
    const before = s.old_plugins.items.len;
    try app.takePluginReload();
    try std.testing.expect(!s.view.plugins_reload);
    try std.testing.expectEqual(before + 1, s.old_plugins.items.len);
    try std.testing.expectEqualStrings("Plugins reloaded.", said.text(&s.view));
    // A grammar a crash flag turned off (a gone swala's): tried again.
    if (@import("syntax/crash.zig").Flags.supported) if (app.files) |fs| if (fs.set.flags) |fl| if (fl.dir) |d| {
        const level = std.testing.log_level;
        defer std.testing.log_level = level;
        std.testing.log_level = .err; // the crash's warning, on purpose
        try d.writeFile(io, .{ .sub_path = "crashed-json-99999999", .data = "" });
        fs.set.crashed = @splat(null);
        const json = @import("syntax/languages.zig").byName("json").?;
        try std.testing.expect(fs.set.isCrashed(json));
        try @import("view/test_harness.zig").runJsonForTest(&s.view, "{\"reload_plugins\": {}}");
        try app.takePluginReload();
        try std.testing.expect(!fs.set.isCrashed(json));
        try std.testing.expectError(error.FileNotFound, d.access(io, "crashed-json-99999999", .{}));
    };
}

test "plugins installed or removed while swala runs (#100): scanned again, with their servers and languages" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s };
    const has = struct {
        fn server(c: *const configMod.Config) bool {
            for (c.language_servers) |ls| if (std.mem.eql(u8, ls.language, "fancy")) return true;
            return false;
        }
        fn language() bool {
            for (languages.plugins) |l| if (std.mem.eql(u8, l.names[0], "fancy")) return true;
            return false;
        }
    };
    try std.testing.expect(!has.server(&s.config));
    // Installed: there at once.
    try tmp.dir.createDirPath(io, "data/swala/plugins/fancy");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/fancy/plugin.json", .data =
        \\{ "schema": 1, "id": "fancy", "name": "Fancy", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "grammars": [ { "name": "fancy", "file_types": [".fy"], "lexer": { "line_comments": ["//"] } } ],
        \\    "language_servers": [ { "name": "fy", "language": "fancy", "file_types": [".fy"], "command": ["bin/fy"] } ] } }
    });
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"file_types\": { \".fancy2\": \"fancy\" } }" });
    try app.reloadPlugins();
    try std.testing.expect(has.server(&s.config));
    // config.json may name its language (read with every plugin's).
    try std.testing.expectEqual(languages.byName("fancy"), s.config.languageFor("a.fancy2"));
    try std.testing.expect(has.language());
    try std.testing.expectEqualStrings("fancy", s.view.suggestion.installed[0].id);
    // Turned off by a setting: its language goes too.
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"plugins\": { \"disabled\": [\"fancy\"] } }" });
    try app.reload();
    try std.testing.expect(!has.server(&s.config));
    try std.testing.expect(!has.language());
    try std.testing.expect(!s.view.suggestion.installed[0].enabled);
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{}" });
    try app.reload();
    try std.testing.expect(has.language());
    // Removed from the Plugins page: gone, folder and all; one that
    // isn't there said so.
    try app.removePlugin("fancy");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "data/swala/plugins/fancy", .{}));
    try std.testing.expect(!has.server(&s.config));
    try std.testing.expect(!has.language());
    try std.testing.expectEqual(0, s.view.suggestion.installed.len);
}

test "plugin themes (#86): named in config.json, followed as the plugin is turned off and on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // the fallback's warning is expected
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "data/swala/plugins/sea/themes");
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/plugin.json", .data =
        \\{ "schema": 1, "id": "sea", "name": "Sea", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "themes": [ { "name": "ocean", "title": "Ocean", "light": "themes/l.json", "dark": "themes/d.json" } ] } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/themes/l.json", .data = "{ \"inherits\": \"light\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/themes/d.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"background\": \"#000011\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme\": \"sea:ocean\" }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s, .themes = &s.themes, .theme = &s.theme };
    try std.testing.expectEqual(zui.Color.hex(0x000011), s.themes.dark.ui.colors.background);
    // Turned off: the default pair.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme\": \"sea:ocean\", \"plugins\": { \"disabled\": [\"sea\"] } }" });
    try app.reload();
    try std.testing.expectEqual(themeMod.Theme.vscode_dark.ui.colors.background, s.themes.dark.ui.colors.background);
    // On again: its theme.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme\": \"sea:ocean\" }" });
    try app.reload();
    try std.testing.expectEqual(zui.Color.hex(0x000011), s.themes.dark.ui.colors.background);
    // Updated: its new colors.
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/themes/d.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"background\": \"#000022\" } }" });
    try app.reloadPlugins();
    try std.testing.expectEqual(zui.Color.hex(0x000022), s.themes.dark.ui.colors.background);
}

test "select_font, select_ui_font (#399): the installed families listed, the one in use highlighted; picked and written, the fallback kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{\n  // mine\n  \"font\": \"Fira Code, Noto Sans\"\n}\n" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    const fams = [_]@import("settings_window.zig").Family{ .{ .name = "Fira Code", .mono = true }, .{ .name = "Inter", .mono = false }, .{ .name = "JetBrains Mono", .mono = true } };
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s, .themes = &s.themes, .theme = &s.theme, .families = &fams };
    defer app.settings.deinit(gpa);
    const pick = &s.view.font_pick;

    // The editor's: monospace, then the monospaced families.
    try s.view.selectFont();
    try app.listFontPick();
    try std.testing.expect(s.view.palette_open);
    try std.testing.expectEqual(3, pick.names.len);
    try std.testing.expectEqualStrings("monospace", pick.names[0]);
    try std.testing.expectEqualStrings("JetBrains Mono", pick.names[2]);
    try std.testing.expectEqual(1, pick.initial.?);
    pick.chosen = 2;
    try app.takeFontPick();
    try std.testing.expectEqualStrings("JetBrains Mono, Noto Sans", s.config.font);
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try tmp.dir.readFile(io, "config/swala/config.json", &buf), "// mine") != null);

    // The interface's: Inter by default, every family.
    try s.view.selectUiFont();
    try app.listFontPick();
    try std.testing.expectEqual(4, pick.names.len);
    try std.testing.expectEqual(0, pick.initial.?);
    pick.chosen = 2;
    try app.takeFontPick();
    try std.testing.expectEqualStrings("Inter", s.config.ui_font.?);
    // Back to the default: the key null.
    try s.view.selectUiFont();
    try app.listFontPick();
    try std.testing.expectEqual(2, pick.initial.?);
    pick.chosen = 0;
    try app.takeFontPick();
    try std.testing.expect(s.config.ui_font == null);
    // A font file set (#481 review): no family listed is current, the
    // default neither.
    s.config.ui_font = "/fonts/Mine.ttf";
    try s.view.selectUiFont();
    try app.listFontPick();
    try std.testing.expect(pick.initial == null);
    s.config.ui_font = null;
}

test "select_theme (#264): the themes listed, the current one first highlighted; previewed, let go, chosen and written" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "data/swala/plugins/sea/themes");
    try tmp.dir.createDirPath(io, "config/swala/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/plugin.json", .data =
        \\{ "schema": 1, "id": "sea", "name": "Sea", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "themes": [ { "name": "ocean", "title": "Ocean", "light": "themes/l.json", "dark": "themes/d.json" } ] } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/themes/l.json", .data = "{ \"inherits\": \"light\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/sea/themes/d.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"background\": \"#000011\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/paper-light.json", .data = "{ \"inherits\": \"light\", \"title\": \"Paper\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/paper-dark.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"background\": \"#000022\" } }" });
    // A comment that must outlive the write.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{\n  // mine\n  \"theme\": \"paper\"\n}\n" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s, .themes = &s.themes, .theme = &s.theme };
    defer app.settings.deinit(gpa);
    try std.testing.expectEqual(zui.Color.hex(0x000022), s.themes.dark.ui.colors.background);

    s.view.theme_pick.wanted = true;
    try app.listThemePick();
    const pick = &s.view.theme_pick;
    try std.testing.expect(s.view.palette_open);
    try std.testing.expectEqual(3, pick.values.len);
    try std.testing.expectEqualStrings("default", pick.values[0]);
    try std.testing.expectEqualStrings("paper", pick.values[1]);
    try std.testing.expectEqualStrings("sea:ocean", pick.values[2]);
    try std.testing.expectEqualStrings("Paper", pick.names[1]);
    try std.testing.expectEqual(1, pick.initial.?);

    // Previewed: its colors, config.json untouched.
    pick.event = .{ .preview = 2 };
    try app.takeThemePick();
    try std.testing.expectEqual(zui.Color.hex(0x000011), s.themes.dark.ui.colors.background);
    try std.testing.expectEqualStrings("paper", s.config.theme.dark);
    // Let go: the one before.
    pick.event = .cancel;
    try app.takeThemePick();
    try std.testing.expectEqual(zui.Color.hex(0x000022), s.themes.dark.ui.colors.background);
    // Chosen: written, the comment kept, applied.
    pick.event = .{ .choose = 2 };
    try app.takeThemePick();
    try std.testing.expectEqual(zui.Color.hex(0x000011), s.themes.dark.ui.colors.background);
    try std.testing.expectEqualStrings("sea:ocean", s.config.theme.dark);
    const text = try tmp.dir.readFileAlloc(io, "config/swala/config.json", gpa, .limited(4096));
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "// mine") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"sea:ocean\"") != null);

    // #298 review: the folder's own settings name paper: choosing ocean
    // writes the user's, the folder's wins, and paper is drawn, said.
    try tmp.dir.createDirPath(io, "proj/.swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.swala/config.json", .data = "{ \"theme\": \"paper\" }" });
    try s.view.setProject(null, try std.fmt.bufPrint(&p, "{s}/proj", .{root}));
    try app.followProject();
    defer app.project.deinit(io, gpa);
    try std.testing.expectEqual(zui.Color.hex(0x000022), s.themes.dark.ui.colors.background);
    pick.event = .{ .preview = 2 };
    try app.takeThemePick();
    try std.testing.expectEqual(zui.Color.hex(0x000011), s.themes.dark.ui.colors.background);
    pick.event = .{ .choose = 2 };
    try app.takeThemePick();
    try std.testing.expectEqual(zui.Color.hex(0x000022), s.themes.dark.ui.colors.background);
    try std.testing.expect(std.mem.indexOf(u8, s.view.notice.text(), "this folder's settings") != null);
}

test "theme_high_contrast (#269): used while the desktop asks for high contrast, not raised again; the theme back after; missing: raised" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // the missing theme's warning is expected
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "config/swala/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/hc-light.json", .data = "{ \"inherits\": \"light\", \"high_contrast\": true }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/hc-dark.json", .data = "{ \"inherits\": \"dark\", \"high_contrast\": true, \"ui\": { \"background\": \"#000000\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme_high_contrast\": \"hc\" }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s, .themes = &s.themes, .theme = &s.theme, .scheme = .dark };
    const regular = s.themes.dark.ui.colors.background;
    try std.testing.expect(!app.followContrast());
    // Asked for: the high contrast pair, flagged: zui doesn't raise it.
    ui.system.contrast = .high;
    try std.testing.expect(app.followContrast());
    try std.testing.expectEqual(zui.Color.hex(0x000000), s.themes.dark.ui.colors.background);
    try std.testing.expectEqual(false, ui.high_contrast.?);
    try std.testing.expect(!app.followContrast()); // once
    // Off again: the theme before, zui following the desktop again.
    ui.system.contrast = .normal;
    try std.testing.expect(app.followContrast());
    try std.testing.expectEqual(regular, s.themes.dark.ui.colors.background);
    try std.testing.expectEqual(null, ui.high_contrast);
    // A theme that isn't there: the theme, raised (as with none set).
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme_high_contrast\": \"gone\" }" });
    try app.reload();
    ui.system.contrast = .high;
    try std.testing.expect(app.followContrast());
    try std.testing.expectEqual(regular, s.themes.dark.ui.colors.background);
    try std.testing.expectEqual(null, ui.high_contrast);
}

test "theme_high_contrast (#298 review): changed or cleared while in use, followed; a machine's theme or a preset found" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "config/swala/themes");
    try tmp.dir.createDirPath(io, "machine/swala/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/hc.json", .data = "{ \"inherits\": \"dark\", \"high_contrast\": true, \"ui\": { \"background\": \"#000000\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/hc2.json", .data = "{ \"inherits\": \"dark\", \"high_contrast\": true, \"ui\": { \"background\": \"#111111\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "machine/swala/themes/site.json", .data = "{ \"inherits\": \"dark\", \"high_contrast\": true, \"ui\": { \"background\": \"#222222\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme_high_contrast\": \"hc\" }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s, .themes = &s.themes, .theme = &s.theme, .scheme = .dark };
    const regular = s.themes.dark.ui.colors.background;
    ui.system.contrast = .high;
    try std.testing.expect(app.followContrast());
    try std.testing.expectEqual(zui.Color.hex(0x000000), s.themes.dark.ui.colors.background);
    // Another one named while high contrast is on: drawn.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme_high_contrast\": \"hc2\" }" });
    try app.reload();
    try std.testing.expectEqual(zui.Color.hex(0x111111), s.themes.dark.ui.colors.background);
    // One only in the machine's folder: found, drawn.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme_high_contrast\": \"site\" }" });
    try app.reload();
    try std.testing.expectEqual(zui.Color.hex(0x222222), s.themes.dark.ui.colors.background);
    // Cleared: the theme, at once.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{}" });
    try app.reload();
    try std.testing.expectEqual(regular, s.themes.dark.ui.colors.background);
    // zui's presets by name.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme_high_contrast\": \"zui\" }" });
    try app.reload();
    try std.testing.expectEqual(zui.Theme.dark.colors.background, s.themes.dark.ui.colors.background);
}

test "plugin icon sets (#103): named in config.json, followed as it changes and as the plugin is turned off and on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // the missing set's warning is expected
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "data/swala/plugins/seti");
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/seti/plugin.json", .data =
        \\{ "schema": 1, "id": "seti", "name": "Seti", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "icon_sets": [ { "name": "seti", "set": "seti.json", "files": { "types": { ".zig": "zig" } } } ] } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/seti/seti.json", .data =
        \\{ "prefix": "s", "icons": { "zig": { "body": "<path d=\"M0 0h16v16H0z\" fill=\"currentColor\"/>" } } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"icon_set\": \"seti\" }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path, .startup = &s };
    defer app.dropIcons();
    const own = icons.file("x.rs", false, false); // none in the set
    app.useIcons();
    try std.testing.expect(icons.file("main.zig", false, false).shapes.ptr != zui.icons.lucide.file_code.shapes.ptr);
    try std.testing.expectEqual(own.shapes.ptr, icons.file("x.rs", false, false).shapes.ptr);
    // Turned off: swala's own.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"icon_set\": \"seti\", \"plugins\": { \"disabled\": [\"seti\"] } }" });
    try app.reload();
    try std.testing.expectEqual(zui.icons.lucide.file_code.shapes.ptr, icons.file("main.zig", false, false).shapes.ptr);
    // Said (#405): the set named isn't there.
    try std.testing.expect(std.mem.indexOf(u8, s.view.notice.text(), "\"seti\" aren't there") != null);
    // On again: its icons.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"icon_set\": \"seti\" }" });
    try app.reload();
    try std.testing.expect(icons.file("main.zig", false, false).shapes.ptr != zui.icons.lucide.file_code.shapes.ptr);
    // None named: swala's own.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{}" });
    try app.reload();
    try std.testing.expectEqual(zui.icons.lucide.file_code.shapes.ptr, icons.file("main.zig", false, false).shapes.ptr);
    // #405: turned on while another set is in use: offered; Use writes it.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"plugins\": { \"disabled\": [\"seti\"] } }" });
    try app.reload();
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"plugins\": { \"disabled\": [] } }" });
    try app.reload();
    try std.testing.expectEqualStrings("Use Seti's file icons?", s.view.notice.text());
    try std.testing.expectEqualStrings("seti:seti", s.view.notice.use.?.value());
    s.view.use_chosen = s.view.notice.use;
    try app.takeUse();
    try std.testing.expectEqualStrings("seti:seti", s.config.icon_set);
    try std.testing.expect(icons.file("main.zig", false, false).shapes.ptr != zui.icons.lucide.file_code.shapes.ptr);
}

test "plugin panels (#235): a code plugin's panels follow plugins.disabled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "data/swala/plugins/pets");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/pets/plugin.json", .data =
        \\{ "schema": 1, "id": "pets", "name": "Pets", "version": "1.0.0", "swala": ">=0.0.1",
        \\  "contributes": { "wasm": { "module": "pets.wasm", "api": 1, "panels": [ { "id": "pets", "title": "Pets" } ] } } }
    });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .plugins = &s.plugins, .language = null, .ui = &ui, .phases = &s.phases, .user_path = s.layers.user_path };
    try app.reload();
    try std.testing.expectEqual(1, s.view.plugin_panels.list.len);
    try std.testing.expectEqualStrings("Pets", s.view.plugin_panels.list[0].title);
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"plugins\": { \"disabled\": [\"pets\"] } }" });
    try app.reload();
    try std.testing.expectEqual(0, s.view.plugin_panels.list.len);
}

test "a new theme in config.json applies while swala runs: colors and syntax, still following the scheme" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "config/swala/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/sea-dark.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"surface\": \"#101820\" }, \"syntax\": { \"string.special.key\": \"#40a0ff\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/sea-light.json", .data = "{ \"inherits\": \"light\", \"ui\": { \"surface\": \"#f0f0f0\" } }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .themes = &s.themes, .theme = &s.theme, .files = &s.files, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(@import("theme.zig").Theme.vscode_dark.ui.colors.surface, ui.theme.colors.surface);
    const before = s.set.generation;
    // A high contrast color kept for the old theme: dropped by the
    // reload (the theme's address and background may stay the same).
    try s.view.contrast_cache.put(gpa, 0, zui.Color.hex(0x123456));
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "theme", "\"sea\"");
    try app.reload();
    try std.testing.expectEqual(zui.Color.hex(0x101820), ui.theme.colors.surface);
    try std.testing.expectEqual(zui.Color.hex(0x101820), s.theme.ui.colors.surface); // what highlighters read
    try std.testing.expect(s.set.generation != before); // their styles resolved again
    try std.testing.expectEqual(0, s.view.contrast_cache.count());
    try std.testing.expect(s.theme.resolve("string.special.key") != null);
    try std.testing.expectEqual(zui.Color.hex(0x40a0ff), s.theme.style(s.theme.resolve("string.special.key").?).?.color);
    // The desktop turns light: the new theme's light variant.
    ui.system.color_scheme = .light;
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(zui.Color.hex(0xf0f0f0), ui.theme.colors.surface);
}

test "Open config.json (#372): the user's file, made with {} when there's none yet" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .themes = &s.themes, .theme = &s.theme, .files = &s.files, .startup = &s, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "config/swala/config.json", .{}));
    try app.openUserConfig();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("{}\n", try tmp.dir.readFile(io, "config/swala/config.json", &buf));
    try std.testing.expect(std.mem.endsWith(u8, s.view.document.?.path, "config/swala/config.json"));
    // There already: opened as it is.
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"tab_width\": 2 }\n" });
    try app.openUserConfig();
    try std.testing.expectEqualStrings("{ \"tab_width\": 2 }\n", try tmp.dir.readFile(io, "config/swala/config.json", &buf));
}

test "the font pickers (#366): the installed families listed though startup read no catalog (the default font)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    // One installed font: Inter, in the user's fonts folder (Windows':
    // `%LOCALAPPDATA%\Microsoft\Windows\Fonts`, #615).
    const fonts = if (builtin.os.tag == .windows) "local/Microsoft/Windows/Fonts" else "data/fonts";
    if (builtin.os.tag == .windows) {
        try env.put("LOCALAPPDATA", try std.fmt.bufPrint(&p, "{s}\\local", .{root}));
        try env.put("WINDIR", try std.fmt.bufPrint(&p, "{s}\\windows", .{root}));
    }
    try tmp.dir.createDirPath(io, fonts);
    try tmp.dir.writeFile(io, .{ .sub_path = fonts ++ "/Inter.ttf", .data = zui.fonts.sans });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    try std.testing.expect(s.catalog == null); // "monospace" needs none
    try std.testing.expect(!s.ui_with_catalog);
    try std.testing.expect(!s.text_with_catalog);
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .themes = &s.themes, .theme = &s.theme, .files = &s.files, .startup = &s, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    defer if (app.families) |fs| gpa.free(fs);
    try app.listFamilies();
    var found = false;
    for (app.families.?) |f| found = found or std.mem.eql(u8, f.name, "Inter");
    try std.testing.expect(found);
    // #379 review: the interface's fonts made again with the system's
    // fallbacks, now that the catalog is read.
    try std.testing.expect(s.ui_with_catalog);
    // #503: the text's too.
    try std.testing.expect(s.text_with_catalog);
}

test "the interface's fonts (#366): Inter, never the editor's font; ui_font and ui_font_size apply while swala runs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    // The editor's font: a file of its own (the bundled bold mono).
    try tmp.dir.writeFile(io, .{ .sub_path = "text.ttf", .data = zui.fonts.mono_bold });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/text.ttf", .{root});
    var value_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const value = try std.fmt.bufPrint(&value_buf, "{f}", .{std.json.fmt(path, .{})});
    try tmp.dir.createDirPath(io, "config/swala");
    var cfg_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = try std.fmt.bufPrint(&cfg_buf, "{{ \"font\": {s} }}", .{value}) });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .themes = &s.themes, .theme = &s.theme, .files = &s.files, .startup = &s, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    try std.testing.expectEqual(zui.fonts.mono_bold.len, s.view.faces[0].font.data.len); // the text's
    try std.testing.expectEqual(zui.fonts.sans.len, ui.faces[0].font.data.len); // the interface's: Inter
    for (ui.faces) |face| try std.testing.expect(face.font.data.len != zui.fonts.mono_bold.len); // never the text's
    // ui_font names it: then it is the interface's, first; and a size.
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "ui_font", value);
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "ui_font_size", "16");
    try app.reload();
    try std.testing.expectEqual(zui.fonts.mono_bold.len, ui.faces[0].font.data.len);
    try std.testing.expectEqual(zui.fonts.sans.len, ui.faces[1].font.data.len);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(16, ui.theme.text_sizes.body);
    // Taken out: Inter and the theme's sizes again.
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "ui_font", null);
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "ui_font_size", null);
    try app.reload();
    try std.testing.expectEqual(zui.fonts.sans.len, ui.faces[0].font.data.len);
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(zui.Theme.dark.text_sizes.body, ui.theme.text_sizes.body);
}

test "a new font in config.json applies while swala runs: the view's and widgets' faces, glyphs drawn anew" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
    try env.put("SWALA_FONT_DISCOVERY", "off");
    // A font file of its own: the bundled sans, by path.
    try tmp.dir.writeFile(io, .{ .sub_path = "sans.ttf", .data = zui.fonts.sans });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    var app: App = .{ .gpa = gpa, .io = io, .view = &s.view, .config = &s.config, .layers = s.layers.all(), .language = null, .ui = &ui, .phases = &s.phases, .themes = &s.themes, .theme = &s.theme, .files = &s.files, .startup = &s, .user_path = s.layers.user_path };
    defer app.settings.deinit(gpa);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
    try std.testing.expectEqual(zui.fonts.mono.len, s.view.faces[0].font.data.len);
    const clears = ui.glyphs.clears;
    // A JSON string: Windows' backslashes escaped.
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/sans.ttf", .{root});
    const value = try std.fmt.bufPrint(&p, "{f}", .{std.json.fmt(path, .{})});
    try @import("settings_window.zig").writeSetting(gpa, io, app.user_path, "font", value);
    try app.reload();
    try std.testing.expectEqual(zui.fonts.sans.len, s.view.faces[0].font.data.len);
    try std.testing.expectEqual(zui.fonts.sans.len, ui.faces[0].font.data.len); // widgets': the bundled sans (#366)
    try std.testing.expect(ui.glyphs.clears > clears);
    // Drawn with it.
    w.advance(50);
    try ui.run(io, &w, &app, App.build);
}

/// A swala's app over a test harness with files (#427): `open` and
/// `waiting` as `--remote` runs them.
const WaitRig = struct {
    h: @import("view/test_harness.zig").Harness,
    p: @import("view/test_harness.zig").ProjectFixture,
    config: configMod.Config,
    app: App,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,

    fn init(r: *WaitRig) !void {
        try r.h.init("x");
        errdefer r.h.deinit();
        try r.p.init(&r.h);
        errdefer r.p.deinit();
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null; // tabs show files themselves
        r.config = .{};
        r.root = r.root_buf[0..try r.p.tmp.dir.realPathFile(std.testing.io, ".", &r.root_buf)];
        r.app = .{ .gpa = std.testing.allocator, .io = std.testing.io, .view = &r.h.view, .config = &r.config, .layers = &.{}, .language = null, .files = &r.p.files.? };
    }

    fn deinit(r: *WaitRig) void {
        if (r.app.wait) |*w| w.deinit(std.testing.allocator);
        r.config.deinit();
        r.h.view.show(&r.h.editor, null, null) catch {};
        r.p.deinit();
        r.h.deinit();
    }

    fn path(r: *WaitRig, buf: []u8, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ r.root, name });
    }
};

test "--wait over --remote (#427): open shows each file in a tab, as git-commit for COMMIT_EDITMSG; waiting counts those still open" {
    var r: WaitRig = undefined;
    try r.init();
    defer r.deinit();
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "COMMIT_EDITMSG", .data = "\n# Please enter the commit message\n" });
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const msg = try r.path(&b1, "COMMIT_EDITMSG");
    const other = try r.path(&b2, "a.txt");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var serials: [2]u64 = undefined;
    // Review Changes shown (#478 review): closed, so the file's text shows.
    r.h.view.review.shown = true;
    try std.testing.expectEqual(null, App.remoteOpen(&r.app, arena.allocator(), &.{ other, msg }, &serials));
    try std.testing.expect(!r.h.view.review.shown);
    const fs = &r.p.files.?;
    const o = fs.bySerial(serials[1]).?;
    try std.testing.expectEqual(&o.doc, r.h.view.document.?); // the last shown
    try std.testing.expectEqualStrings("git-commit", o.languageName().?);
    try std.testing.expectEqual(2, App.remoteWaiting(&r.app, &serials));
    try r.h.view.closeTabNow(o);
    try std.testing.expectEqual(1, App.remoteWaiting(&r.app, &serials));
    try r.h.view.closeTabNow(fs.bySerial(serials[0]).?);
    try std.testing.expectEqual(0, App.remoteWaiting(&r.app, &serials));
    // One that can't be opened: said, by its path (and logged).
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var b3: [std.fs.max_path_bytes]u8 = undefined;
    const why = App.remoteOpen(&r.app, arena.allocator(), &.{try r.path(&b3, "gone")}, serials[0..1]).?;
    try std.testing.expect(std.mem.indexOf(u8, why, "gone: not opened") != null);
}

test "--wait over --remote (#478 review): Review Changes closed by an open hands the keys to the file's text" {
    var r: WaitRig = undefined;
    try r.init();
    defer r.deinit();
    const harness = @import("view/test_harness.zig");
    // A repository with a change, so Review Changes has its list.
    for ([_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "add", "." },
        &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgSign=false", "commit", "-q", "-m", "one" },
    }) |argv| {
        const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .path = r.root } }) catch return error.SkipZigTest;
        std.testing.allocator.free(res.stdout);
        std.testing.allocator.free(res.stderr);
    }
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed\n" });
    try r.h.view.setProject(null, r.root);
    try harness.runJsonForTest(&r.h.view, "{\"review_changes\": {}}");
    var n: usize = 0;
    while (!r.h.view.review.held_focus) : (n += 1) {
        if (n > 5000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        try r.h.frame();
    }
    try std.testing.expect(r.h.view.review.shown);
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var serials: [1]u64 = undefined;
    try std.testing.expectEqual(null, App.remoteOpen(&r.app, arena.allocator(), &.{try r.path(&b1, "a.txt")}, &serials));
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(harness.nodeOf(&r.h.ui, .document, "text").?.state.focused);
    // Review Changes shown but the keys elsewhere (a terminal, here the
    // explorer's tree): they stay there.
    try harness.runJsonForTest(&r.h.view, "{\"review_changes\": {}}");
    try r.h.frame();
    try harness.runJsonForTest(&r.h.view, "{\"focus_explorer\": {}}");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.review.shown and !r.h.view.review.held_focus);
    try std.testing.expectEqual(null, App.remoteOpen(&r.app, arena.allocator(), &.{try r.path(&b1, "a.txt")}, &serials));
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(!harness.nodeOf(&r.h.ui, .document, "text").?.state.focused);
}

test "--wait's own window (#427): it closes once its files and those others opened in it are closed, asked once" {
    var r: WaitRig = undefined;
    try r.init();
    defer r.deinit();
    const fs = &r.p.files.?;
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const own = try fs.open(try r.path(&b1, "a.txt"));
    try r.h.view.showOpen(own);
    r.app.wait = .empty;
    try r.app.wait.?.append(std.testing.allocator, own.serial);
    try std.testing.expect(!r.app.waitOver());
    // Another `--wait` hands this one a file: waited for too.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var serial: [1]u64 = undefined;
    try std.testing.expectEqual(null, App.remoteOpen(&r.app, arena.allocator(), &.{try r.path(&b2, "src/b.zig")}, &serial));
    try r.h.view.closeTabNow(own);
    try std.testing.expect(!r.app.waitOver());
    try r.h.view.closeTabNow(fs.bySerial(serial[0]).?);
    try std.testing.expect(r.app.waitOver());
    r.app.wait_ended = true;
    try std.testing.expect(!r.app.waitOver());
    // A swala not started by `--wait` never closes for it.
    r.app.wait.?.deinit(std.testing.allocator);
    r.app.wait = null;
    r.app.wait_ended = false;
    try std.testing.expect(!r.app.waitOver());
}

/// Runs git in `root` with the built swala as its editor (`swala --wait`,
/// as `core.editor` names it) talking to the swala at `socket`; meanwhile
/// does git's editing as a person would: once a tab of `name` opens, its
/// text through `edit`, saved and closed. True once git succeeded.
fn gitThroughSwala(r: *WaitRig, exe: []const u8, socket: []const u8, args: []const []const u8, name: []const u8, edit: *const fn (gpa: std.mem.Allocator, text: []const u8) anyerror![]u8) !void {
    const gpa = std.testing.allocator;
    var env = try std.testing.environ.createMap(gpa);
    defer env.deinit();
    // Quoted on Windows: git runs its editor through sh, which would take
    // the path's backslashes for escapes.
    const editor = try std.fmt.allocPrint(gpa, if (builtin.os.tag == .windows) "'{s}' --wait" else "{s} --wait", .{exe});
    defer gpa.free(editor);
    for ([_][]const u8{ "GIT_EDITOR", "VISUAL", "EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_DIR", "GIT_WORK_TREE" }) |k| _ = env.swapRemove(k);
    try env.put("SWALA_SOCKET", socket);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("HOME", r.root); // no user config
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c" });
    const core = try std.fmt.allocPrint(gpa, "core.editor={s}", .{editor});
    defer gpa.free(core);
    try argv.append(gpa, core);
    try argv.appendSlice(gpa, args);
    var child = try std.process.spawn(std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = r.root }, .environ_map = &env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(std.testing.io);
    const fs = &r.p.files.?;
    var n: usize = 0;
    edited: while (true) : (n += 1) {
        if (n > 10_000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        r.app.lock.lockUncancelable(std.testing.io);
        defer r.app.lock.unlock(std.testing.io);
        for (fs.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), name)) {
            const b = &o.doc.editor.buffer;
            const old = try b.text.dupe(gpa, 0, b.len());
            defer gpa.free(old);
            const new = try edit(gpa, old);
            defer gpa.free(new);
            try o.doc.setText(new);
            try o.doc.save();
            try r.h.view.closeTabNow(o);
            break :edited;
        };
    }
    const term = try child.wait(std.testing.io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
}

fn gitOut(root: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try argv.appendSlice(std.testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t" });
    try argv.appendSlice(std.testing.allocator, args);
    const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } });
    defer std.testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn expectGitOut(root: []const u8, args: []const []const u8, want: []const u8) !void {
    const got = try gitOut(root, args);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "git's editor (#427, #673): core.editor \"swala --wait\" for commit, rebase -i, tag and merge, through a running swala" {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    const built = @import("test_options").swala_exe;
    if (built.len == 0) return error.SkipZigTest;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buf[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, built, &exe_buf)];
    var r: WaitRig = undefined;
    try r.init();
    defer r.deinit();
    // The socket: in the test's folder, else the runtime one when that
    // path is too long for a socket.
    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    var socket = try std.fmt.bufPrint(&sock_buf, "{s}/s", .{r.root});
    // On Windows a folder of its own in %LOCALAPPDATA%: a checkout's may
    // let others in, where swala doesn't serve (#673).
    var sock_dir: ?[]const u8 = null;
    defer if (sock_dir) |d| std.Io.Dir.cwd().deleteTree(std.testing.io, d) catch {};
    remote.refuse_elevated = false;
    defer remote.refuse_elevated = true;
    if (builtin.os.tag == .windows) {
        const local = std.testing.environ.getWindows(std.unicode.wtf8ToWtf16LeStringLiteral("LOCALAPPDATA")) orelse return error.SkipZigTest;
        var n = std.unicode.wtf16LeToWtf8(&sock_buf, local);
        var rand: [6]u8 = undefined;
        std.testing.io.random(&rand);
        n += (try std.fmt.bufPrint(sock_buf[n..], "\\swala-test-{x}", .{rand})).len;
        try std.Io.Dir.cwd().createDirPath(std.testing.io, sock_buf[0..n]);
        sock_dir = sock_buf[0..n];
        socket = sock_buf[0 .. n + (try std.fmt.bufPrint(sock_buf[n..], "\\s", .{})).len];
    } else if (socket.len > std.Io.net.UnixAddress.max_len) {
        const run = std.testing.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.SkipZigTest;
        socket = try std.fmt.bufPrint(&sock_buf, "{s}/swala-test-{d}.sock", .{ run, std.os.linux.getpid() });
    }
    const server = try remote.Server.start(std.testing.allocator, std.testing.io, socket, r.app.handler(&r.h.ui));
    defer server.stop();
    const root = r.root;
    for ([_][]const []const u8{ &.{ "init", "-q", "-b", "main" }, &.{ "add", "." }, &.{ "commit", "-q", "-m", "init" } }) |a| std.testing.allocator.free(try gitOut(root, a));
    // A commit's message: written in swala, its comment lines left out.
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "changed\n" });
    try gitThroughSwala(&r, exe, socket, &.{ "commit", "-q", "-a" }, "COMMIT_EDITMSG", struct {
        fn f(gpa: std.mem.Allocator, text: []const u8) anyerror![]u8 {
            try std.testing.expect(std.mem.indexOf(u8, text, "# Please enter the commit message") != null);
            return std.fmt.allocPrint(gpa, "from swala\n{s}", .{text});
        }
    }.f);
    try expectGitOut(root, &.{ "log", "-1", "--format=%s" }, "from swala\n");
    // rebase -i: its todo list, the first pick dropped.
    std.testing.allocator.free(try gitOut(root, &.{ "commit", "-q", "--allow-empty", "-m", "third" }));
    try gitThroughSwala(&r, exe, socket, &.{ "rebase", "-q", "-i", "HEAD~2" }, "git-rebase-todo", struct {
        fn f(gpa: std.mem.Allocator, text: []const u8) anyerror![]u8 {
            try std.testing.expect(std.mem.startsWith(u8, text, "pick "));
            return std.fmt.allocPrint(gpa, "drop {s}", .{text["pick ".len..]});
        }
    }.f);
    try expectGitOut(root, &.{ "log", "--format=%s" }, "third\ninit\n");
    // A tag's message.
    try gitThroughSwala(&r, exe, socket, &.{ "tag", "-a", "v1" }, "TAG_EDITMSG", struct {
        fn f(gpa: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            return gpa.dupe(u8, "tagged in swala\n");
        }
    }.f);
    try expectGitOut(root, &.{ "for-each-ref", "refs/tags/v1", "--format=%(contents:subject)" }, "tagged in swala\n");
    // A merge's message.
    for ([_][]const []const u8{ &.{ "switch", "-q", "-c", "side" }, &.{ "commit", "-q", "--allow-empty", "-m", "side" }, &.{ "switch", "-q", "main" } }) |a| std.testing.allocator.free(try gitOut(root, a));
    try gitThroughSwala(&r, exe, socket, &.{ "merge", "-q", "--no-ff", "--edit", "side" }, "MERGE_MSG", struct {
        fn f(gpa: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            return gpa.dupe(u8, "merged in swala\n");
        }
    }.f);
    try expectGitOut(root, &.{ "log", "-1", "--format=%s" }, "merged in swala\n");
}

test "rebase onto (#430): git rebase -i with this swala as its editor: the todo opens as its list, a row dropped there, its tab closed, git finishes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const built = @import("test_options").swala_exe;
    if (built.len == 0) return error.SkipZigTest;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = exe_buf[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, built, &exe_buf)];
    var r: WaitRig = undefined;
    try r.init();
    defer r.deinit();
    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    var socket = try std.fmt.bufPrint(&sock_buf, "{s}/s", .{r.root});
    // On Windows a folder of its own in %LOCALAPPDATA%: a checkout's may
    // let others in, where swala doesn't serve (#673).
    var sock_dir: ?[]const u8 = null;
    defer if (sock_dir) |d| std.Io.Dir.cwd().deleteTree(std.testing.io, d) catch {};
    remote.refuse_elevated = false;
    defer remote.refuse_elevated = true;
    if (builtin.os.tag == .windows) {
        const local = std.testing.environ.getWindows(std.unicode.wtf8ToWtf16LeStringLiteral("LOCALAPPDATA")) orelse return error.SkipZigTest;
        var n = std.unicode.wtf16LeToWtf8(&sock_buf, local);
        var rand: [6]u8 = undefined;
        std.testing.io.random(&rand);
        n += (try std.fmt.bufPrint(sock_buf[n..], "\\swala-test-{x}", .{rand})).len;
        try std.Io.Dir.cwd().createDirPath(std.testing.io, sock_buf[0..n]);
        sock_dir = sock_buf[0..n];
        socket = sock_buf[0 .. n + (try std.fmt.bufPrint(sock_buf[n..], "\\s", .{})).len];
    } else if (socket.len > std.Io.net.UnixAddress.max_len) {
        const run = std.testing.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.SkipZigTest;
        socket = try std.fmt.bufPrint(&sock_buf, "{s}/swala-rebase-test-{d}.sock", .{ run, std.os.linux.getpid() });
    }
    const server = try remote.Server.start(std.testing.allocator, std.testing.io, socket, r.app.handler(&r.h.ui));
    defer server.stop();
    const root = r.root;
    for ([_][]const []const u8{ &.{ "init", "-q", "-b", "main" }, &.{ "config", "user.name", "t" }, &.{ "config", "user.email", "t@t" }, &.{ "config", "commit.gpgSign", "false" }, &.{ "add", "." }, &.{ "commit", "-q", "-m", "init" } }) |a| std.testing.allocator.free(try gitOut(root, a));
    for ([_][]const u8{ "one", "two" }) |m| std.testing.allocator.free(try gitOut(root, &.{ "commit", "-q", "--allow-empty", "-m", m }));
    try r.h.view.setProject(null, root);
    try r.h.view.trust.set(std.testing.allocator, root, true);
    const editor = try std.fmt.allocPrint(std.testing.allocator, "'{s}' --wait", .{exe});
    defer std.testing.allocator.free(editor);
    r.h.view.git_editor = editor;
    r.h.view.remote_socket = socket;
    try r.h.w.resize(900, 600, 1);
    const onto = try gitOut(root, &.{ "rev-parse", "HEAD~2" });
    defer std.testing.allocator.free(onto);
    try @import("view/rebasing.zig").start(&r.h.view, std.mem.trimEnd(u8, onto, "\n"), "HEAD~2");
    const nodeOf = @import("view/test_harness.zig").nodeOf;
    var n: usize = 0;
    // The todo's tab, its list shown and holding the keys.
    while (true) : (n += 1) {
        if (n > 10_000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        r.app.lock.lockUncancelable(std.testing.io);
        defer r.app.lock.unlock(std.testing.io);
        try r.h.frame();
        if (nodeOf(&r.h.ui, .list, "Rebase todo")) |l| if (l.state.focused) break;
    }
    {
        r.app.lock.lockUncancelable(std.testing.io);
        defer r.app.lock.unlock(std.testing.io);
        r.h.key(.d, .{});
        try r.h.frame();
        try r.h.frame();
        try std.testing.expect(nodeOf(&r.h.ui, .list_item, "drop") == null);
        const text = try r.h.view.editor.text(std.testing.allocator);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.startsWith(u8, text, "drop "));
        r.h.view.save();
        const fs = &r.p.files.?;
        for (fs.list.items) |o| if (std.mem.eql(u8, std.fs.path.basename(o.doc.path), "git-rebase-todo")) {
            try r.h.view.closeTabNow(o);
            break;
        };
    }
    n = 0;
    while (r.h.view.rebasing.job != null) : (n += 1) {
        if (n > 10_000) return error.TestTimeout;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        r.app.lock.lockUncancelable(std.testing.io);
        defer r.app.lock.unlock(std.testing.io);
        try r.h.frame();
    }
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Rebased") != null);
    try expectGitOut(root, &.{ "log", "--format=%s" }, "two\ninit\n");
}
