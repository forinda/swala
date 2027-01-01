// SPDX-License-Identifier: MIT

//! Run and Debug on entry points (#571, E33 #569): the shown file's
//! runnables (its language's runnables query, `highlight.runnablesIn`)
//! that an enabled plugin's runner takes (`plugin.Runner`, by tag) become
//! code lenses of source `run` above their lines (`Editor.lenses`, the
//! lens row of #570): Run, and Debug when the runner has a `debug`
//! template. Run starts the runner's command in a new terminal
//! (`Terminals.openRunFor(.runner, …)`, no shell: the arguments typed
//! reach it as words); Debug starts a session from the template
//! (`debugging.start`). Each run is kept as a temporary configuration
//! (`runs.Recent`: the last 5, this run) with the arguments, environment
//! and folder it was given (Edit Run Configuration…), so a second Run, or
//! Run Last, runs it the same way. Runs only in a folder open and
//! trusted, and only for the person: a runner runs the project's code.
// ponytail: no ▶ in the gutter yet (the lens row and the keyboard's
// Show Code Lens Actions carry Run); no build step before Debug (a
// compiled language's program is the one built last) until tasks.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const lenses = @import("../lenses.zig");
const run_file = @import("run_file.zig");
const test_runs = @import("test_runs.zig");
const tasks_view = @import("tasks.zig");
const runs = @import("../runs.zig");
const launch = @import("../debug/launch.zig");
const highlight = @import("../syntax/highlight.zig");
const env_probe = @import("../env_probe.zig");
const bp_view = @import("breakpoints.zig");

/// The lenses' source.
pub const source = "run";
/// Runnables a file shows, at most; a file past `max_query_bytes` none.
pub const max_runnables = 1000;
pub const max_query_bytes = 64 << 20;
/// The query asks the bytes around the lines shown, in steps of this
/// (and as much again each side): scrolling within it asks nothing new.
/// A whole 1 MB file's query is tens of ms; a window's, well under one.
pub const window = 32 << 10;

pub const State = struct {
    recent: runs.Recent = .{},
    /// The editor, the tree's ops, the enabled plugins and the window the
    /// lenses were made for: made again when any moves.
    key: [6]u64 = .{ 0, 0, 0, 0, 0, 0 },
    /// The run waiting in the terminal's slot.
    token: u64 = 0,
    // The dialog.
    open: bool = false,
    focus: bool = false,
    args: std.ArrayList(u8) = .empty,
    env: std.ArrayList(u8) = .empty,
    cwd: std.ArrayList(u8) = .empty,
    /// The configuration edited: file, tag and symbol, NUL-separated.
    editing: std.ArrayList(u8) = .empty,
    why: []const u8 = "",
    // Run File and Run Selection (#572, `run_file.zig`): the run waiting
    // in the slot, each file's run's terminal and each language's REPL,
    // by `Term.number`; the one started last.
    pending: ?run_file.Pending = null,
    file_runs: std.ArrayList(run_file.FileRun) = .empty,
    repls: std.ArrayList(run_file.Repl) = .empty,
    last_run: ?u32 = null,
    /// The last test run and its results (#573, `test_runs.zig`); moved
    /// whenever they change, for the lenses.
    last_test: ?test_runs.Last = null,
    results_gen: u64 = 0,
    /// Tasks (#574, `tasks.zig`): the one run last, Run Task's list, the
    /// editor and ops the task lenses were made for.
    task: ?tasks_view.Last = null,
    task_rows: ?std.heap.ArenaAllocator = null,
    task_list: []const @import("../tasks.zig").Task = &.{},
    task_key: [2]u64 = .{ 0, 0 },

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.task) |*l| l.deinit();
        if (s.task_rows) |*r| r.deinit();
        if (s.last_test) |*l| l.deinit();
        if (s.pending) |*p| p.text.deinit(gpa);
        s.file_runs.deinit(gpa);
        s.repls.deinit(gpa);
        s.recent.deinit(gpa);
        s.args.deinit(gpa);
        s.env.deinit(gpa);
        s.cwd.deinit(gpa);
        s.editing.deinit(gpa);
    }
};

/// The view's state, made on first use.
pub fn of(v: *View) error{OutOfMemory}!*State {
    if (v.runs) |s| return s;
    const s = try v.editor.gpa.create(State);
    s.* = .{};
    v.runs = s;
    return s;
}

/// What a lens of `source` carries.
const Action = struct { tag: []const u8, symbol: []const u8, debug: bool = false, all: bool = false };

fn enabledPlugins(v: *const View) []const *const @import("../plugin.zig").Plugin {
    return if (v.files) |fs| fs.config.enabled else &.{};
}

/// The shown file's runnables around bytes `from..to` (the lines shown)
/// as lenses of `source`, made again when its tree, the editor, the
/// plugins or the window change; none without a tree.
pub fn refresh(v: *View, from: usize, to: usize) error{OutOfMemory}!void {
    const b = &v.editor.buffer;
    const syn = v.syntax orelse return v.editor.lenses.clear(source);
    const hl = syn.highlights;
    const tree = hl.tree orelse return;
    const text = hl.text orelse return;
    const enabled = enabledPlugins(v);
    const step = from / window;
    const gen: u64 = if (v.runs) |s| s.results_gen else 0;
    const key: [6]u64 = .{ @intFromPtr(v.editor), hl.ops, @intFromPtr(enabled.ptr), enabled.len, step << 32 | (to / window + 1 - step), gen };
    if (v.runs) |s| if (std.mem.eql(u64, &s.key, &key)) return;
    // Nothing runs without a runner: no state made for files that can't.
    const any = for (enabled) |p| {
        if (p.runners.len > 0) break true;
    } else false;
    if (!any) {
        v.editor.lenses.clear(source);
        if (v.runs) |s| s.key = key;
        return;
    }
    const s = try of(v);
    s.key = key;
    if (text.len() > max_query_bytes) return v.editor.lenses.clear(source);
    const h = hl.set.highlighter(hl.language) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return v.editor.lenses.clear(source),
    };
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var found: std.ArrayList(highlight.Runnable) = .empty;
    // The window in the tree's text: edits since move it a little, the
    // margin covers that.
    const lo = (step -| 1) * window;
    const hi = (to / window + 2) * window;
    try h.runnablesIn(a, &tree, &text, lo, hi, max_runnables, &found);
    var items: std.ArrayList(lenses.Input) = .empty;
    var tests: std.ArrayList(test_runs.Placed) = .empty;
    const results = test_runs.current(v);
    // Run All once a file, on its first test whose runner has it (#573).
    var all_done = false;
    for (found.items) |r| {
        const got = runs.runnerFor(enabled, r.tag) orelse continue;
        // Where the tree's text had it, moved through edits since.
        const at = b.followLineStart(text.lineStartAt(@min(r.start, text.len())), hl.ops);
        const is_test = test_runs.isTest(r.tag);
        if (is_test and !all_done and got.runner.all != null) {
            all_done = true;
            const all = try std.json.Stringify.valueAlloc(a, Action{ .tag = r.tag, .symbol = "", .all = true }, .{});
            const title = if (results) |l| if (l.symbol.len == 0) t: {
                const n = l.counts();
                break :t try std.fmt.allocPrint(a, "Run All ({d} passed, {d} failed)", .{ n[0], n[1] });
            } else "Run All" else "Run All";
            try items.append(a, .{ .line_start = at, .title = title, .command = all });
        }
        if (is_test) try tests.append(a, .{ .at = at, .symbol = r.symbol });
        const status: ?runs.Status = if (is_test) if (results) |l| l.statusOf(r.symbol) else null else null;
        const go = try std.json.Stringify.valueAlloc(a, Action{ .tag = r.tag, .symbol = r.symbol }, .{});
        const run_title: []const u8 = if (!is_test) "Run" else if (status) |st| (if (st == .passed) "Run Test (passed)" else "Run Test (failed)") else "Run Test";
        try items.append(a, .{ .line_start = at, .title = run_title, .command = go });
        if (got.runner.debug != null) {
            const dbg = try std.json.Stringify.valueAlloc(a, Action{ .tag = r.tag, .symbol = r.symbol, .debug = true }, .{});
            try items.append(a, .{ .line_start = at, .title = if (is_test) "Debug Test" else "Debug", .command = dbg });
        }
    }
    try test_runs.decorate(v, a, tests.items);
    v.editor.lenses.set(b, source, items.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// A lens of `source` pressed: run or debug it; why not, else null.
pub fn press(v: *View, lens: lenses.Lens) error{OutOfMemory}!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const act = std.json.parseFromSliceLeaky(Action, arena.allocator(), lens.command, .{}) catch return "That lens can't run.";
    try run(v, act.tag, if (act.all) "" else act.symbol, act.debug);
    return null;
}

/// Why a run can't start here, else null: the folder open must be
/// trusted, and so must `file`'s own folder once its links are resolved
/// (#571 review: a file opened from elsewhere isn't the folder's code).
pub fn refusal(v: *View, file: ?[]const u8) ?[]const u8 {
    // #686: Linux and Windows, as the terminal.
    if (!@import("../lsp/Servers.zig").here) return "Running isn't " ++ @import("../lsp/Servers.zig").not_here ++ " yet.";
    if (!v.hasProject()) return "Open the file's folder and trust it to run it.";
    const trust_why = "Trust this folder to run its code (Trust Folder).";
    if (!v.trust.trusts(v.project.root)) return trust_why;
    const path = file orelse return null;
    const fs = v.files orelse return trust_why;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(fs.io, path, &buf) catch return trust_why;
    const dir = std.fs.path.dirname(buf[0..n]) orelse return trust_why;
    if (!v.trust.trusts(dir)) return "Trust the file's folder to run it (it isn't the folder open).";
    return null;
}

/// The folder switched (`setProject`): its runs and a run waiting
/// dropped, so Run Last never runs another folder's (#571 review).
pub fn forget(v: *View) void {
    if (v.runs) |s| {
        s.deinit(v.editor.gpa);
        v.editor.gpa.destroy(s);
        v.runs = null;
    }
    v.terminals.keepRun(.runner, null);
}

/// Runs (or debugs) the shown file's runnable `tag`/`symbol`: its
/// configuration's arguments if it was run before.
pub fn run(v: *View, tag: []const u8, symbol: []const u8, debug: bool) error{OutOfMemory}!void {
    if (refusal(v, null)) |why| return v.say(.info, "{s}", .{why});
    if (v.document == null) return;
    const file = bp_view.shownPath(v) orelse return v.say(.info, "Save the file first.", .{});
    try runIn(v, file, tag, symbol, debug);
}

/// `run` for `file`'s runnable (#573: a test run again from anywhere),
/// the shown file saved first when it's that one.
pub fn runIn(v: *View, file: []const u8, tag: []const u8, symbol: []const u8, debug: bool) error{OutOfMemory}!void {
    if (refusal(v, file)) |why| return v.say(.info, "{s}", .{why});
    if (v.document) |doc| if (bp_view.shownPath(v)) |shown| if (std.mem.eql(u8, shown, file) and doc.modified() and !v.saveDoc(doc)) return;
    const got = runs.runnerFor(enabledPlugins(v), tag) orelse return v.say(.info, "No plugin runs {s} now.", .{tag});
    const s = try of(v);
    const cfg = s.recent.find(file, tag, symbol) orelse c: {
        var nb: [runs.max_name]u8 = undefined;
        const what = if (symbol.len > 0) symbol else if (test_runs.isTest(tag)) "all tests" else got.runner.title;
        const name = std.fmt.bufPrint(&nb, "Run {s} ({s})", .{ what, std.fs.path.basename(file) }) catch nb[0..];
        break :c try s.recent.note(v.editor.gpa, .{ .name = name, .plugin = got.plugin, .tag = tag, .file = file, .symbol = symbol, .cwd = v.project.root });
    };
    try start(v, cfg, debug);
}

/// Starts `cfg` with its runner.
fn start(v: *View, cfg: *runs.Config, debug: bool) error{OutOfMemory}!void {
    if (refusal(v, cfg.file)) |why| return v.say(.info, "{s}", .{why});
    const got = runs.runnerFor(enabledPlugins(v), cfg.tag) orelse return v.say(.info, "No plugin runs {s} now.", .{cfg.tag});
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const words = runs.splitWords(a, cfg.args) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => v.say(.warning, "Its arguments don't read: {s}", .{wordsWhy(e)}),
    };
    const env = runs.parseEnv(a, cfg.env) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadName => v.say(.warning, "Its environment doesn't read: each word NAME=value", .{}),
        else => v.say(.warning, "Its environment doesn't read: {s}", .{wordsWhy(e)}),
    };
    const fs = v.files;
    var map = if (fs) |x| if (x.env) |e| try e.merged(a, v.project.root, x.config.env) else try @import("fetching.zig").fallbackEnv(a) else try @import("fetching.zig").fallbackEnv(a);
    if (debug) {
        const template = got.runner.debug orelse return v.say(.info, "{s} has no debugger", .{cfg.name});
        const dname = try std.fmt.allocPrint(a, "Debug {s}", .{cfg.name["Run ".len..]});
        const body = try runs.debugBodyFor(a, template, dname, words, env, cfg.cwd, cfg.symbol);
        const why = try @import("debugging.zig").start(v, a, .{ .name = dname, .type = template.object.get("type").?.string, .request = .launch, .source = .plugin, .plugin = cfg.plugin, .body = body });
        if (why) |w| v.say(.info, "{s}", .{w});
        return;
    }
    var why: []const u8 = "";
    const vars: launch.Vars = .{ .root = v.project.root, .file = cfg.file, .symbol = cfg.symbol };
    // A test runner's Run All: its own command (#573).
    const is_test = test_runs.isTest(cfg.tag);
    const command = if (is_test and cfg.symbol.len == 0) got.runner.all orelse return v.say(.info, "{s} can't run all of a file's tests.", .{got.runner.title}) else got.runner.command;
    const argv = runs.argv(a, command, words, &map, vars, &why) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => v.say(.warning, "{s} can't run: {s}", .{ cfg.name, why }),
    };
    if (argv.len == 0) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const io = (fs orelse return).io;
    const program = env_probe.which(&buf, io, &map, argv[0]);
    if (!std.fs.path.isAbsolute(program)) return v.say(.info, "{s} isn't installed", .{argv[0]});
    // A batch file is read by cmd.exe, its arguments too: never started
    // as a program (#686, as the terminal refuses one).
    if (builtin.os.tag == .windows and @import("../terminal/conpty.zig").isScript(program)) return v.say(.info, "{s} is a batch file (.cmd or .bat): a runner can't start one directly", .{std.fs.path.basename(program)});
    const vars_out = try a.alloc(env_probe.Var, env.len);
    for (env, vars_out) |x, *o| o.* = .{ .name = x.name, .value = x.value };
    const s = try of(v);
    s.token +%= 1;
    try v.terminals.openRunFor(.runner, s.token, .{ .name = cfg.name, .path = program, .args = argv[1..], .env = vars_out, .cwd = cfg.cwd }, if (is_test) test_runs.capture_limit else null);
    if (is_test) try test_runs.started(v, s, s.token, cfg);
}

fn wordsWhy(e: anyerror) []const u8 {
    return switch (e) {
        error.Unclosed => "a quote isn't closed",
        error.TooLong => "too long",
        else => "not words",
    };
}

/// Each frame: a run the terminal couldn't start, said.
pub fn poll(v: *View) void {
    const r = v.terminals.takeRun(.runner) orelse return;
    if (v.runs) |s| if (s.pending) |p| if (p.token == r.token) return run_file.started(v, s, r);
    if (v.runs) |s| if (s.last_test) |l| if (l.token == r.token) return test_runs.ran(v, s, r);
    if (v.runs) |s| if (s.task) |l| if (l.token == r.token) return tasks_view.ran(v, s, r);
    if (r.pid == null and r.why.len > 0) v.say(.warning, "The program didn't start: {s}", .{r.why});
}

/// `run_without_debugging`: the caret's runnable, else the nearest above.
pub fn runAtCaret(v: *View) !void {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const act = (try caretAction(v, arena.allocator())) orelse return v.say(.info, "No entry point here.", .{});
    try run(v, act.tag, act.symbol, false);
}

/// The runnable lens on the caret's line, else the nearest above it.
fn caretAction(v: *View, a: std.mem.Allocator) !?Action {
    const b = &v.editor.buffer;
    const caret = (try v.editor.selectionsOf(Buffer.local)).caret(b, 0);
    var best: ?Action = null;
    for (v.editor.lenses.of(source)) |l| {
        if (l.at > caret) break;
        const act = std.json.parseFromSliceLeaky(Action, a, l.command, .{}) catch continue;
        if (!act.debug and !act.all) best = act;
    }
    return best;
}

/// `run_last`: the configuration run last, again.
pub fn runLast(v: *View) !void {
    const s = v.runs orelse return v.say(.info, "Nothing run yet.", .{});
    const cfg = s.recent.last() orelse return v.say(.info, "Nothing run yet.", .{});
    try start(v, cfg, false);
}

/// `edit_run_configuration`: the dialog on the caret's runnable's
/// configuration (made when it has none), else the one run last.
pub fn openEdit(v: *View) !void {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const s = try of(v);
    const gpa = v.editor.gpa;
    const cfg: *runs.Config = c: {
        if (try caretAction(v, arena.allocator())) |act| if (bp_view.shownPath(v)) |file| {
            if (s.recent.find(file, act.tag, act.symbol)) |c| break :c c;
            const got = runs.runnerFor(enabledPlugins(v), act.tag) orelse break :c null;
            var nb: [runs.max_name]u8 = undefined;
            const what = if (act.symbol.len > 0) act.symbol else got.runner.title;
            const name = std.fmt.bufPrint(&nb, "Run {s} ({s})", .{ what, std.fs.path.basename(file) }) catch nb[0..];
            break :c try s.recent.note(gpa, .{ .name = name, .plugin = got.plugin, .tag = act.tag, .file = file, .symbol = act.symbol, .cwd = v.project.root });
        };
        break :c s.recent.last();
    } orelse return v.say(.info, "No run configuration here: put the caret on an entry point.", .{});
    try fill(gpa, &s.args, cfg.args);
    try fill(gpa, &s.env, cfg.env);
    try fill(gpa, &s.cwd, cfg.cwd);
    s.editing.clearRetainingCapacity();
    try s.editing.print(gpa, "{s}\x00{s}\x00{s}", .{ cfg.file, cfg.tag, cfg.symbol });
    s.why = "";
    s.open = true;
    s.focus = true;
}

fn fill(gpa: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    list.clearRetainingCapacity();
    try list.appendSlice(gpa, text);
}

/// The configuration the dialog edits, found again.
fn editing(s: *State) ?*runs.Config {
    var it = std.mem.splitScalar(u8, s.editing.items, 0);
    const file = it.next() orelse return null;
    const tag = it.next() orelse return null;
    const symbol = it.next() orelse return null;
    return s.recent.find(file, tag, symbol);
}

/// The Edit Run Configuration dialog, while open: Run keeps what's typed
/// (checked first, a problem said under the fields) and runs it.
pub fn dialog(v: *View, f: *zui.Ui.Frame) !void {
    const s = v.runs orelse return;
    if (!s.open) return;
    const gpa = v.editor.gpa;
    const sc = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * sc);
    const pad = @round(f.theme.spacing.lg * sc);
    const w = @min(f.width, 520 * sc);
    const h = 2 * pad + ctrl + 4 * (ctrl + gap) + pad;
    const cfg = editing(s) orelse {
        s.open = false;
        return;
    };
    const title = try std.fmt.allocPrint(f.arena, "Edit {s}", .{cfg.name});
    const dlg = try zui.widgets.beginDialog(f, @src(), &s.open, w, h, .{ .title = title }) orelse return;
    const r = dlg.rect;
    var y = r.y;
    const args = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.args, .{ .label = "Arguments", .placeholder = "Arguments: words, 'quoted parts' kept whole", .max_len = runs.max_args });
    if (s.focus) {
        f.focus(args.id);
        s.focus = false;
    }
    y += ctrl + gap;
    const env = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.env, .{ .label = "Environment", .placeholder = "Environment: NAME=value …", .max_len = runs.max_args });
    y += ctrl + gap;
    const cwd = try zui.widgets.textInput(f, @src(), .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, gpa, &s.cwd, .{ .label = "Working folder", .placeholder = "Working folder, absolute", .max_len = std.fs.max_path_bytes });
    y += ctrl + gap;
    if (s.why.len > 0) {
        try f.beginNode(.{ .role = .status, .label = s.why, .bounds = .{ .x = r.x, .y = y, .w = r.w, .h = ctrl } });
        f.endNode();
        try zui.widgets.label(f, .{ .x = r.x, .y = y, .w = r.w, .h = ctrl }, s.why, .{ .color = f.theme.colors.invalid });
    }
    const bw = @min(110 * sc, @max(0, (r.w - gap) / 2));
    const by = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = by, .w = bw, .h = ctrl }, "Cancel", .{});
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = by, .w = bw, .h = ctrl }, "Run", .{ .kind = .primary }) or args.submitted or env.submitted or cwd.submitted;
    if (cancel) s.open = false;
    try dlg.end();
    if (!go) return;
    try apply(v, s, cfg);
}

/// The dialog's fields checked and kept on `cfg`, which then runs.
fn apply(v: *View, s: *State, cfg: *runs.Config) !void {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    _ = runs.splitWords(a, s.args.items) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        s.why = if (e == error.Unclosed) "Arguments: a quote isn't closed" else "Arguments: too long";
        return;
    };
    _ = runs.parseEnv(a, s.env.items) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        s.why = "Environment: each word NAME=value";
        return;
    };
    if (!std.fs.path.isAbsolute(s.cwd.items)) {
        s.why = "Working folder: an absolute path";
        return;
    }
    try cfg.set(s.args.items, s.env.items, s.cwd.items);
    s.open = false;
    try start(v, cfg, false);
}

/// For tests: the dialog's Run with these fields.
pub fn applyForTest(v: *View, args: []const u8, env: []const u8, cwd: []const u8) !void {
    const s = v.runs.?;
    const gpa = v.editor.gpa;
    try fill(gpa, &s.args, args);
    try fill(gpa, &s.env, env);
    try fill(gpa, &s.cwd, cwd);
    try apply(v, s, editing(s) orelse return error.NoConfiguration);
}
