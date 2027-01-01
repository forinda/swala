// SPDX-License-Identifier: MIT

//! Running tasks (#574, `tasks.zig`): Run Task's palette (`.tasks`: the
//! folder's `.swala/tasks.json`, then what its package.json, Makefile,
//! justfile and build.zig hold), Run Build Task (Ctrl+Shift+B: the
//! default build task, else the only build one, else the palette), Rerun
//! Last Task, Terminate Task; each in a terminal tab of its own through
//! the runner's slot (`Terminals.openRunFor(.runner, …)`), only in a
//! trusted folder (`runnables.refusal`). A task with a pattern keeps its
//! output; once it ends, the lines naming an open file become that
//! file's decorations of source `task` (`lint.problems`), listed in the
//! Problems panel. Lenses (source `tasks`) above each script of a
//! package.json, each target of a Makefile, recipe of a justfile and
//! step of a build.zig shown, run in that file's folder.
//!
//! ponytail: problems only in files open (the Problems panel lists open
//! files'); a closed file's are counted in the notice.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const View = @import("../view.zig").View;
const tasks = @import("../tasks.zig");
const runs = @import("../runs.zig");
const launch = @import("../debug/launch.zig");
const lenses = @import("../lenses.zig");
const lint = @import("../lint.zig");
const env_probe = @import("../env_probe.zig");
const runnables = @import("runnables.zig");
const bp_view = @import("breakpoints.zig");

/// The lenses' source.
pub const source = "tasks";
/// Decorations' source for a task's problems.
pub const problems_source = "task";
/// A task's output kept for its problems, at most (its last bytes).
pub const capture_limit = 1 << 20;

/// The task run last (or running): its own copy.
pub const Last = struct {
    arena: std.heap.ArenaAllocator,
    task: tasks.Task,
    /// Where it ran: the folder its problems' relative paths are from.
    cwd: []const u8,
    token: u64,
    capture: ?u32 = null,
    term: ?u32 = null,
    done: bool = false,

    pub fn deinit(l: *Last) void {
        l.arena.deinit();
    }
};

/// What Run Task offers: the folder's tasks.json's, then those found.
pub fn offered(v: *View, a: std.mem.Allocator) error{OutOfMemory}![]const tasks.Task {
    if (!v.hasProject()) return &.{};
    const fs = v.files orelse return &.{};
    var out: std.ArrayList(tasks.Task) = .empty;
    if (try tasks.read(a, fs.io, v.project.root)) |p| {
        if (p.why) |why| v.say(.warning, "{s}", .{why});
        try out.appendSlice(a, p.list);
    }
    try out.appendSlice(a, try tasks.detect(a, fs.io, v.project.root));
    return out.items;
}

/// `run_task`: the palette of tasks.
pub fn openRunTask(v: *View) !void {
    if (runnables.refusal(v, null)) |why| return v.say(.info, "{s}", .{why});
    const s = try runnables.of(v);
    if (s.task_rows) |*r| r.deinit();
    s.task_rows = .init(v.editor.gpa);
    s.task_list = try offered(v, s.task_rows.?.allocator());
    if (s.task_list.len == 0) return v.say(.info, "No tasks here: add .swala/tasks.json, or a package.json, Makefile, justfile or build.zig.", .{});
    try v.openPalette(.tasks);
}

/// `run_build_task`: the default build task, else the only one, else
/// the palette.
pub fn runBuild(v: *View) !void {
    if (runnables.refusal(v, null)) |why| return v.say(.info, "{s}", .{why});
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const list = try offered(v, arena.allocator());
    var only: ?tasks.Task = null;
    var builds: usize = 0;
    for (list) |t| if (t.group == .build) {
        if (t.default) return runTask(v, t, null);
        builds += 1;
        only = t;
    };
    if (builds == 1) return runTask(v, only.?, null);
    try openRunTask(v);
}

/// The palette in `.tasks` mode.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    const s = try runnables.of(v);
    const items = try f.arena.alloc(zui.widgets.PaletteItem, s.task_list.len);
    for (s.task_list, items) |t, *it| it.* = .{ .label = t.label, .detail = detailOf(t) };
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "Task", .placeholder = "Select a task to run", .return_focus = v.palette_return }) orelse return;
    try runTask(v, s.task_list[chosen], null);
}

fn detailOf(t: tasks.Task) []const u8 {
    return switch (t.source) {
        .folder => switch (t.group) {
            .build => ".swala/tasks.json · build",
            .@"test" => ".swala/tasks.json · test",
            .none => ".swala/tasks.json",
        },
        .npm => "package.json",
        .make => "Makefile",
        .just => "justfile",
        .zig => "build.zig",
    };
}

/// Runs `t` in a new terminal tab, from `dir` (else its own `cwd`, else
/// the folder open).
pub fn runTask(v: *View, t: tasks.Task, dir: ?[]const u8) error{OutOfMemory}!void {
    if (runnables.refusal(v, null)) |why| return v.say(.info, "{s}", .{why});
    // A folder given (a file's lens, Rerun Last Task) is trusted now,
    // whatever it was when the run was first asked (#574 review).
    if (dir) |d| if (!dirTrusted(v, d)) return v.say(.info, "Trust the task's folder to run it (it isn't the folder open).", .{});
    const fs = v.files orelse return;
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var map = if (fs.env) |e| try e.merged(a, v.project.root, fs.config.env) else try @import("fetching.zig").fallbackEnv(a);
    var file_read = false;
    const vars: launch.Vars = .{ .root = v.project.root, .file = bp_view.shownPath(v), .file_read = &file_read };
    var why: []const u8 = "";
    const said = "Task {s} can't run: {s}";
    // A shell task's command goes to /bin/sh (cmd.exe on Windows, #686):
    // each variable's value, and each argument, through the environment
    // (`run_file.fillShell`), so a file named `$(…)` or `a&b` is a name
    // (#574 review). A process task's isn't read by a shell.
    const run_file = @import("run_file.zig");
    var shell: run_file.Filled = .{ .text = "", .env = &.{} };
    const command = if (t.kind == .shell) c: {
        shell = run_file.fillShell(a, t.command, &map, vars, &why) catch |e| return fail(v, &arena, e, said, t.label, why);
        break :c shell.text;
    } else launch.fillArg(a, t.command, &map, vars, &why) catch |e| return fail(v, &arena, e, said, t.label, why);
    const args = try a.alloc([]const u8, t.args.len);
    for (t.args, args) |x, *y| y.* = launch.fillArg(a, x, &map, vars, &why) catch |e| return fail(v, &arena, e, said, t.label, why);
    const cwd = if (dir) |d| d else if (t.cwd) |c| launch.fillArg(a, c, &map, vars, &why) catch |e| return fail(v, &arena, e, said, t.label, why) else v.project.root;
    if (!std.fs.path.isAbsolute(cwd)) return fail(v, &arena, error.Unsupported, said, t.label, "its folder isn't absolute");
    var program: []const u8 = "";
    var argv: []const []const u8 = &.{};
    switch (t.kind) {
        .shell => {
            shell = run_file.appendShellWords(a, shell, args, &why) catch |e| return fail(v, &arena, e, said, t.label, why);
            const sh = (try run_file.shellArgv(a, fs.io, &map, shell)) orelse return fail(v, &arena, error.Unsupported, said, t.label, "cmd.exe isn't in the system folder");
            program = sh.path;
            argv = sh.args;
            shell.env = sh.env;
        },
        .process => {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const found = env_probe.which(&buf, fs.io, &map, command);
            if (!std.fs.path.isAbsolute(found)) return fail(v, &arena, error.Unsupported, "{s}: {s} isn't installed", t.label, command);
            // A batch file is read by cmd.exe, arguments and all: not
            // run as a process (#686; make it a shell task).
            if (builtin.os.tag == .windows and @import("../terminal/conpty.zig").isScript(found)) return fail(v, &arena, error.Unsupported, "{s}: {s} is a batch file (.cmd or .bat): make it a shell task", t.label, command);
            program = try a.dupe(u8, found);
            argv = args;
        },
    }
    const env = try a.alloc(env_probe.Var, t.env.len + shell.env.len);
    for (t.env, env[0..t.env.len]) |x, *y| y.* = .{ .name = x.name, .value = launch.fillArg(a, x.value, &map, vars, &why) catch x.value };
    @memcpy(env[t.env.len..], shell.env);
    // A task naming the shown file (any file variable, anywhere: the
    // filler says) runs it: that file's folder must be trusted too
    // (#574 review), as a run's.
    if (file_read) if (runnables.refusal(v, vars.file)) |w| {
        arena.deinit();
        return v.say(.info, "{s}", .{w});
    };
    const s = try runnables.of(v);
    s.token +%= 1;
    const pattern_ok = if (t.pattern) |p| try tasks.patternOk(a, p) else false;
    if (t.pattern != null and !pattern_ok) v.say(.warning, "Task {s}: its problemMatcher needs (?<file>…) and (?<line>…) groups; problems not read", .{t.label});
    try v.terminals.openRunFor(.runner, s.token, .{ .name = t.label, .path = program, .args = argv, .env = env, .cwd = cwd }, if (pattern_ok) capture_limit else null);
    // Kept: its own copy, for Rerun Last Task and its problems.
    drop(v, s);
    var kept = t;
    kept.label = try a.dupe(u8, t.label);
    kept.command = try a.dupe(u8, t.command);
    kept.args = try dupeAll(a, t.args);
    if (t.cwd) |c| kept.cwd = try a.dupe(u8, c);
    if (!pattern_ok) kept.pattern = null else kept.pattern = try a.dupe(u8, t.pattern.?);
    const kept_env = try a.alloc(tasks.Var, t.env.len);
    for (t.env, kept_env) |x, *y| y.* = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
    kept.env = kept_env;
    // Everything allocated before the arena is copied in.
    const kept_cwd = try a.dupe(u8, cwd);
    s.task = .{ .arena = arena, .task = kept, .cwd = kept_cwd, .token = s.token };
}

fn dupeAll(a: std.mem.Allocator, xs: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, xs.len);
    for (xs, out) |x, *y| y.* = try a.dupe(u8, x);
    return out;
}

/// `runTask`'s refusal: said and its arena freed; out of memory passed
/// on with the arena left to `runTask`'s `errdefer` (#684 review).
fn fail(v: *View, arena: *std.heap.ArenaAllocator, e: anyerror, comptime fmt: []const u8, label: []const u8, why: []const u8) error{OutOfMemory}!void {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    v.say(.warning, fmt, .{ label, why });
    arena.deinit();
}

/// The last task let go of (its capture with it).
pub fn drop(v: *View, s: *runnables.State) void {
    if (s.task) |*l| {
        if (l.capture) |id| v.terminals.dropCapture(id);
        l.deinit();
        s.task = null;
    }
}

/// The slot's answer for the task: its tab, or why it didn't start.
pub fn ran(v: *View, s: *runnables.State, r: @import("terminal_panel.zig").Ran) void {
    const l = &(s.task orelse return);
    const pid = r.pid orelse {
        v.say(.warning, "Task {s} didn't start: {s}", .{ l.task.label, r.why });
        l.done = true;
        return;
    };
    l.capture = r.capture;
    l.term = v.terminals.numberOfPid(pid);
}

/// Each frame: a task with a pattern that ended has its problems read.
pub fn poll(v: *View) error{OutOfMemory}!void {
    const s = v.runs orelse return;
    const l = &(s.task orelse return);
    if (l.done) return;
    const id = l.capture orelse return;
    const c = v.terminals.captureOf(id) orelse return;
    const exit = c.exit orelse return;
    l.done = true;
    defer {
        v.terminals.dropCapture(id);
        l.capture = null;
    }
    const pattern = l.task.pattern orelse return;
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var re = @import("../regex/Regex.zig").compile(a, pattern, null) catch return;
    var count: usize = 0;
    if (v.files) |fs| for (fs.list.items) |o| {
        const doc = &o.doc;
        const b = &doc.editor.buffer;
        const lines = try tasks.linesFor(a, pattern, c.text.items, l.cwd, doc.target);
        const items = try lint.problems(a, &re, &b.text, lines);
        count += items.len;
        doc.editor.decorations.set(b, problems_source, items) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    };
    const ok = exit == .code and exit.code == 0;
    if (count > 0) v.say(.warning, "Task {s}: {d} problem{s} (Problems panel)", .{ l.task.label, count, if (count == 1) "" else "s" }) else if (ok) v.say(.info, "Task {s} finished.", .{l.task.label}) else v.say(.warning, "Task {s} failed.", .{l.task.label});
}

/// `rerun_last_task`.
pub fn rerunLast(v: *View) !void {
    const s = v.runs orelse return v.say(.info, "No task run yet.", .{});
    const l = s.task orelse return v.say(.info, "No task run yet.", .{});
    // The copy outlives the run it's replaced by: taken first.
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var t = l.task;
    t.label = try a.dupe(u8, t.label);
    t.command = try a.dupe(u8, t.command);
    t.args = try dupeAll(a, t.args);
    if (t.cwd) |c| t.cwd = try a.dupe(u8, c);
    if (t.pattern) |p| t.pattern = try a.dupe(u8, p);
    const env = try a.alloc(tasks.Var, t.env.len);
    for (t.env, env) |x, *y| y.* = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
    t.env = env;
    try runTask(v, t, try a.dupe(u8, l.cwd));
}

fn dirTrusted(v: *View, dir: []const u8) bool {
    const fs = v.files orelse return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(fs.io, dir, &buf) catch return false;
    return v.trust.trusts(buf[0..n]);
}

/// `terminate_task`: the last task's program killed.
pub fn terminate(v: *View) error{}!void {
    const s = v.runs orelse return v.say(.info, "No task is running.", .{});
    const l = s.task orelse return v.say(.info, "No task is running.", .{});
    const t = v.terminals.byNumber(l.term orelse return v.say(.info, "No task is running.", .{})) orelse return v.say(.info, "No task is running.", .{});
    if (t.ended) return v.say(.info, "Task {s} has ended already.", .{l.task.label});
    t.pty.kill();
    v.say(.info, "Task {s} terminated.", .{l.task.label});
}

const Action = struct { label: []const u8 };

/// The shown file's task lenses, when it's a package.json, Makefile,
/// justfile or build.zig in the folder open.
pub fn refresh(v: *View) error{OutOfMemory}!void {
    const b = &v.editor.buffer;
    const file = bp_view.shownPath(v) orelse return v.editor.lenses.clear(source);
    const src = tasks.sourceOf(std.fs.path.basename(file)) orelse return v.editor.lenses.clear(source);
    if (!v.hasProject() or !std.mem.startsWith(u8, file, v.project.root)) return v.editor.lenses.clear(source);
    const key: [2]u64 = .{ @intFromPtr(v.editor), b.log.items.len };
    const s = try runnables.of(v);
    if (std.mem.eql(u64, &s.task_key, &key)) return;
    s.task_key = key;
    if (b.len() > tasks.max_detect_file) return v.editor.lenses.clear(source);
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try b.text.dupe(a, 0, b.len());
    var items: std.ArrayList(lenses.Input) = .empty;
    for (try tasks.detectIn(a, src, text)) |t| {
        const go = try std.json.Stringify.valueAlloc(a, Action{ .label = t.label }, .{});
        try items.append(a, .{ .line_start = t.at, .title = if (src == .npm) "Run script" else "Run", .command = go });
    }
    v.editor.lenses.set(b, source, items.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// A task lens pressed: its task (found again in the file's text) run
/// in the file's folder.
pub fn press(v: *View, lens: lenses.Lens) error{OutOfMemory}!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const act = std.json.parseFromSliceLeaky(Action, a, lens.command, .{}) catch return "That lens can't run.";
    const file = bp_view.shownPath(v) orelse return "No file shown.";
    const src = tasks.sourceOf(std.fs.path.basename(file)) orelse return "That lens can't run.";
    if (runnables.refusal(v, file)) |why| return why;
    if (v.document) |doc| if (doc.modified() and !v.saveDoc(doc)) return null;
    const b = &v.editor.buffer;
    if (b.len() > tasks.max_detect_file) return "The file is too big.";
    const text = try b.text.dupe(a, 0, b.len());
    for (try tasks.detectIn(a, src, text)) |t| if (std.mem.eql(u8, t.label, act.label)) {
        try runTask(v, t, std.fs.path.dirname(file) orelse v.project.root);
        return null;
    };
    return "That task is gone from the file.";
}
