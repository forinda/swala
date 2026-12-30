// SPDX-License-Identifier: MIT

//! Run File and Run Selection (#572), as VS Code's Code Runner
//! (https://github.com/formulahendry/vscode-code-runner): the shown
//! file's language's `runners` command (config.json, `config.LanguageRunner`)
//! run through `/bin/sh -c` in a terminal tab of its own, one per file
//! (a second run closes the first's tab); the selection, or the caret's
//! line, sent to the language's REPL, one terminal per language started
//! on first use. Both only in a trusted folder, the person's alone.
//! `stop_running` kills the run's process group.
//!
//! Variables are launch.json's (`launch.fillArg`), each value quoted for
//! the shell. An untitled file runs through a copy in
//! `$XDG_RUNTIME_DIR/swala/run/`, named for its language.
//!
//! ponytail: a REPL is sent lines as typed, so Python's blank lines inside
//! a block end it there; bracketed paste where the REPL reads it later.
//! ponytail: a missing program is found only as the command's first word.

const std = @import("std");
const builtin = @import("builtin");
const View = @import("../view.zig").View;
const Files = @import("../files.zig").Files;
const Buffer = @import("../Buffer.zig");
const config = @import("../config.zig");
const languages = @import("../syntax/languages.zig");
const launch = @import("../debug/launch.zig");
const env_probe = @import("../env_probe.zig");
const runnables = @import("runnables.zig");

/// What a run waiting in the terminal's slot is for.
pub const Pending = struct {
    token: u64,
    kind: union(enum) { file: u64, repl: Lang },
    /// A REPL's first text, sent once it's started.
    text: std.ArrayList(u8) = .empty,
};

/// A language's name, held (the config's strings go at a reload).
pub const Lang = struct {
    buf: [@import("../plugin.zig").max_id]u8 = undefined,
    len: u8 = 0,

    pub fn of(name: []const u8) Lang {
        var l: Lang = .{ .len = @intCast(@min(name.len, @import("../plugin.zig").max_id)) };
        @memcpy(l.buf[0..l.len], name[0..l.len]);
        return l;
    }

    pub fn slice(l: *const Lang) []const u8 {
        return l.buf[0..l.len];
    }
};

/// A file's run's terminal, and a REPL's.
pub const FileRun = struct { serial: u64, term: u32 };
pub const Repl = struct { lang: Lang, term: u32 };

/// The shown file's tab.
fn shown(v: *View) ?*Files.Open {
    const fs = v.files orelse return null;
    const doc = v.document orelse return null;
    for (fs.list.items) |o| if (&o.doc == doc) return o;
    return null;
}

/// A file's language: its own, else (an untitled file has none) its
/// first line's `#!` or modeline.
fn languageOf(o: *const Files.Open) ?*const languages.Language {
    if (o.language) |l| return l;
    var first: [256]u8 = undefined;
    const t = &o.doc.editor.buffer.text;
    const end = @min(t.lineEndAt(0), first.len);
    return languages.detect("", t.copy(0, first[0..end]));
}

/// The shown file's runner, with its language; null without one.
fn runnerOf(v: *View, o: *const Files.Open) ?struct { lang: *const languages.Language, runner: config.LanguageRunner } {
    const fs = v.files orelse return null;
    const lang = languageOf(o) orelse return null;
    return .{ .lang = lang, .runner = fs.config.runnerFor(lang.names) orelse return null };
}

/// The shown file's language has a run command (the title row's ▶, the
/// context menu).
pub fn canRun(v: *View) bool {
    const o = shown(v) orelse return false;
    const r = runnerOf(v, o) orelse return false;
    const cmd: []const u8 = r.runner.run orelse "";
    return cmd.len > 0;
}

/// `s` quoted for the shell: `'…'`, each `'` as `'\''`.
pub fn quote(a: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (s) |c| if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    try out.append(a, '\'');
    return out.toOwnedSlice(a);
}

/// A shell command filled: its text, and the environment its values
/// come through.
pub const Filled = struct { text: []const u8, env: []const env_probe.Var };

/// The environment variable holding a filled value: `SWALA_VAR_<n>`.
pub const var_prefix = "SWALA_VAR_";
/// Values one command takes, at most.
pub const max_vars = 64;

/// `template` with each `${…}` (filled as launch.json fills it) a
/// reference to an environment variable holding its value (#574
/// review): the shell never parses a value as code, whatever quotes,
/// `$(…)` or backquotes it sits in. A reference is double-quoted outside
/// quotes (one word), bare inside double quotes, and closes and reopens
/// single quotes, as far as the template's quotes are followed (each
/// `$(…)` and backquote a context of its own; a backquote's own escapes
/// not); a wrong guess there splits or keeps a word, never runs one. An unknown
/// variable is `error.Unsupported` (`why` its name).
pub fn fill(a: std.mem.Allocator, template: []const u8, map: *const std.process.Environ.Map, vars: launch.Vars, why: *[]const u8) (launch.ResolveError || error{OutOfMemory})!Filled {
    var out: std.ArrayList(u8) = .empty;
    var env: std.ArrayList(env_probe.Var) = .empty;
    const State = enum { none, single, double };
    var state: State = .none;
    // `$(…)` and backquotes start a context of their own: the state
    // outside each, to go back to at its end.
    var outer: [16]struct { state: State, tick: bool } = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        if (state != .single and depth < outer.len and (c == '`' and !(depth > 0 and outer[depth - 1].tick) or c == '$' and i + 1 < template.len and template[i + 1] == '(')) {
            outer[depth] = .{ .state = state, .tick = c == '`' };
            depth += 1;
            state = .none;
            const n: usize = if (c == '`') 1 else 2;
            try out.appendSlice(a, template[i .. i + n]);
            i += n;
            continue;
        }
        if (state == .none and depth > 0 and (c == ')' and !outer[depth - 1].tick or c == '`' and outer[depth - 1].tick)) {
            depth -= 1;
            state = outer[depth].state;
            try out.append(a, c);
            i += 1;
            continue;
        }
        if (c == '$' and i + 1 < template.len and template[i + 1] == '{') if (std.mem.indexOfScalarPos(u8, template, i, '}')) |end| {
            if (env.items.len == max_vars) {
                why.* = "too many variables";
                return error.Unsupported;
            }
            const value = try launch.fillArg(a, template[i .. end + 1], map, vars, why);
            const name = try std.fmt.allocPrint(a, var_prefix ++ "{d}", .{env.items.len});
            try env.append(a, .{ .name = name, .value = value });
            try out.appendSlice(a, switch (state) {
                .none => try std.fmt.allocPrint(a, "\"${{{s}}}\"", .{name}),
                .double => try std.fmt.allocPrint(a, "${{{s}}}", .{name}),
                .single => try std.fmt.allocPrint(a, "'\"${{{s}}}\"'", .{name}),
            });
            i = end + 1;
            continue;
        };
        switch (state) {
            .none => switch (c) {
                '\'' => state = .single,
                '"' => state = .double,
                '\\' => if (i + 1 < template.len) {
                    try out.appendSlice(a, template[i .. i + 2]);
                    i += 2;
                    continue;
                },
                else => {},
            },
            .single => if (c == '\'') {
                state = .none;
            },
            .double => switch (c) {
                '"' => state = .none,
                '\\' => if (i + 1 < template.len) {
                    try out.appendSlice(a, template[i .. i + 2]);
                    i += 2;
                    continue;
                },
                else => {},
            },
        }
        try out.append(a, c);
        i += 1;
    }
    return .{ .text = out.items, .env = env.items };
}

/// `filled` with `more` values as words after it, each through the
/// environment too.
pub fn appendWords(a: std.mem.Allocator, filled: Filled, more: []const []const u8) error{OutOfMemory}!Filled {
    var out: std.ArrayList(u8) = .fromOwnedSlice(try a.dupe(u8, filled.text));
    var env: std.ArrayList(env_probe.Var) = .fromOwnedSlice(try a.dupe(env_probe.Var, filled.env));
    for (more) |w| {
        const name = try std.fmt.allocPrint(a, var_prefix ++ "{d}", .{env.items.len});
        try env.append(a, .{ .name = name, .value = w });
        try out.print(a, " \"${{{s}}}\"", .{name});
    }
    return .{ .text = out.items, .env = env.items };
}

/// The program a command starts: its first word, unless that's `cd`
/// (then nothing is checked).
fn programOf(cmd: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, cmd, " \t");
    const w = it.next() orelse return null;
    if (std.mem.eql(u8, w, "cd") or std.mem.indexOfAny(u8, w, "$'\"=;&|<>()") != null) return null;
    return w;
}

/// `run_file` (Ctrl+Alt+N): the shown file run by its language's
/// `runners` command.
pub fn runFile(v: *View) !void {
    if (runnables.refusal(v, null)) |why| return v.say(.info, "{s}", .{why});
    const o = shown(v) orelse return v.say(.info, "No file to run.", .{});
    const got = runnerOf(v, o) orelse return noRunner(v, o, "run");
    const cmd: []const u8 = got.runner.run orelse "";
    if (cmd.len == 0) return noRunner(v, o, "run");
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const file = if (o.doc.isUntitled()) (try tempCopy(v, a, o, got.lang)) orelse return else f: {
        if (runnables.refusal(v, o.doc.target)) |why| return v.say(.info, "{s}", .{why});
        if (o.doc.modified() and v.options.run_save_first and !v.saveDoc(&o.doc)) return;
        break :f o.doc.target;
    };
    const s = try runnables.of(v);
    // Its last run stopped now, its tab closed once this one's open
    // (`started`; closing the last tab first would hide the dock).
    for (s.file_runs.items) |r| if (r.serial == o.serial) {
        if (v.terminals.byNumber(r.term)) |t| t.pty.kill();
    };
    var nb: [256]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "Run: {s}", .{std.fs.path.basename(file)}) catch "Run";
    try start(v, s, a, cmd, file, name, .{ .token = 0, .kind = .{ .file = o.serial } });
}

fn noRunner(v: *View, o: *const Files.Open, what: []const u8) void {
    const lang = if (languageOf(o)) |l| l.names[0] else return v.say(.info, "This file's language isn't known (a #! line names it), so nothing {s}s it.", .{what});
    if (std.mem.eql(u8, what, "run"))
        v.say(.info, "Nothing runs {s} files: set runners.{s}.run in config.json.", .{ lang, lang })
    else
        v.say(.info, "No REPL for {s}: set runners.{s}.repl in config.json.", .{ lang, lang });
}

/// An untitled file's text in a copy named for its language, under the
/// runtime folder; null when there's none (said).
fn tempCopy(v: *View, a: std.mem.Allocator, o: *const Files.Open, lang: *const languages.Language) !?[]const u8 {
    const fs = v.files.?;
    const map = try mergedEnv(v, a);
    const rt = map.get("XDG_RUNTIME_DIR") orelse "";
    if (!std.fs.path.isAbsolute(rt)) {
        v.say(.info, "Save the file first: there's no runtime folder for a copy of it.", .{});
        return null;
    }
    const dir = try std.fs.path.join(a, &.{ rt, "swala", "run" });
    const ext = if (lang.extensions.len > 0) lang.extensions[0] else "";
    const path = try std.fmt.allocPrint(a, "{s}/untitled-{d}{s}", .{ dir, o.serial, ext });
    std.Io.Dir.cwd().createDirPath(fs.io, dir) catch |e| {
        v.say(.warning, "Couldn't make {s}: {t}", .{ dir, e });
        return null;
    };
    _ = o.doc.editor.buffer.text.save(fs.io, std.Io.Dir.cwd(), path, .{}) catch |e| {
        v.say(.warning, "Couldn't write a copy to run: {t}", .{e});
        return null;
    };
    return path;
}

fn mergedEnv(v: *View, a: std.mem.Allocator) !std.process.Environ.Map {
    const fetching = @import("fetching.zig");
    const fs = v.files orelse return fetching.fallbackEnv(a);
    if (fs.env) |e| return e.merged(a, v.project.root, fs.config.env);
    // No probe (a test): config's `env` still over the fallback.
    var m = try fetching.fallbackEnv(a);
    for (fs.config.env) |x| {
        if (x.value) |val| try m.put(x.name, val) else _ = m.swapRemove(x.name);
    }
    return m;
}

/// `template` filled for `file` and started through the shell in a new
/// terminal, the folder its working one; what comes of it is `pending`'s.
fn start(v: *View, s: *runnables.State, a: std.mem.Allocator, template: []const u8, file: []const u8, name: []const u8, pending: Pending) !void {
    const fs = v.files orelse return;
    var map = try mergedEnv(v, a);
    var why: []const u8 = "";
    const vars: launch.Vars = .{ .root = v.project.root, .file = file };
    const filled = fill(a, template, &map, vars, &why) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => v.say(.warning, "{s} can't run: {s}", .{ name, why }),
    };
    if (programOf(template)) |prog| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (!std.fs.path.isAbsolute(env_probe.which(&buf, fs.io, &map, prog)))
            return v.say(.info, "{s} isn't installed (not on the folder's PATH).", .{prog});
    }
    s.token +%= 1;
    try v.terminals.openRunFor(.runner, s.token, .{ .name = name, .path = "/bin/sh", .args = &.{ "-c", filled.text }, .env = filled.env, .cwd = v.project.root }, null);
    // Taken only once it's asked for: a refusal or an error leaves the
    // caller's text with the caller.
    if (s.pending) |*old| old.text.deinit(v.editor.gpa);
    s.pending = pending;
    s.pending.?.token = s.token;
}

/// What came of the slot's program `r`, started for `s.pending`: its
/// terminal kept as the file's or the language's.
pub fn started(v: *View, s: *runnables.State, r: @import("terminal_panel.zig").Ran) void {
    var pd = s.pending.?;
    s.pending = null;
    const gpa = v.editor.gpa;
    defer pd.text.deinit(gpa);
    const pid = r.pid orelse return v.say(.warning, "The program didn't start: {s}", .{r.why});
    const n = v.terminals.numberOfPid(pid) orelse return;
    s.last_run = n;
    switch (pd.kind) {
        .file => |serial| {
            for (s.file_runs.items) |*x| if (x.serial == serial) {
                // One tab a file: the last run's closed.
                if (x.term != n and v.terminals.byNumber(x.term) != null) v.terminals.kill_number = x.term;
                x.term = n;
                return;
            };
            s.file_runs.append(gpa, .{ .serial = serial, .term = n }) catch {};
        },
        .repl => |lang| {
            s.repls.append(gpa, .{ .lang = lang, .term = n }) catch {};
            if (!v.terminals.sendTo(n, pd.text.items)) v.say(.warning, "Couldn't send it to the REPL.", .{});
        },
    }
}

/// `run_selection`: the selection, else the caret's line, sent to the
/// shown file's language's REPL (started first, once per language).
pub fn runSelection(v: *View) !void {
    if (runnables.refusal(v, null)) |why| return v.say(.info, "{s}", .{why});
    const o = shown(v) orelse return v.say(.info, "No file to run.", .{});
    if (!o.doc.isUntitled()) if (runnables.refusal(v, o.doc.target)) |why| return v.say(.info, "{s}", .{why});
    const got = runnerOf(v, o) orelse return noRunner(v, o, "repl");
    const repl: []const u8 = got.runner.repl orelse "";
    if (repl.len == 0) return noRunner(v, o, "repl");
    const gpa = v.editor.gpa;
    var text: std.ArrayList(u8) = .fromOwnedSlice(try v.editor.selectedText(Buffer.local, gpa));
    errdefer text.deinit(gpa);
    if (text.items.len == 0) {
        const b = &v.editor.buffer;
        const caret = (try v.editor.selectionsOf(Buffer.local)).caret(b, 0);
        const line = try b.text.dupe(gpa, b.text.lineStartAt(caret), b.text.lineEndAt(caret));
        defer gpa.free(line);
        try text.appendSlice(gpa, line);
    }
    if (text.items.len == 0 or text.items[text.items.len - 1] != '\n') try text.append(gpa, '\n');
    if (text.items.len > @import("terminal_panel.zig").max_input) {
        text.deinit(gpa);
        return v.say(.info, "That's too much to send at once.", .{});
    }
    const s = try runnables.of(v);
    const lang = got.lang.names[0];
    for (s.repls.items) |x| if (std.mem.eql(u8, x.lang.slice(), lang)) if (v.terminals.byNumber(x.term)) |t| if (!t.ended) {
        defer text.deinit(gpa);
        if (!v.terminals.sendTo(x.term, text.items)) return v.say(.info, "The REPL isn't taking input.", .{});
        v.terminals.shown = true;
        return;
    };
    // Gone ones forgotten, then one started with the text waiting.
    var i: usize = 0;
    while (i < s.repls.items.len) {
        if (std.mem.eql(u8, s.repls.items[i].lang.slice(), lang)) _ = s.repls.swapRemove(i) else i += 1;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var nb: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "REPL: {s}", .{lang}) catch "REPL";
    try start(v, s, arena.allocator(), repl, if (o.doc.isUntitled()) "" else o.doc.target, name, .{ .token = 0, .kind = .{ .repl = .of(lang) }, .text = text });
    // Not asked for (said): its text still ours.
    if (s.pending == null or s.pending.?.text.items.ptr != text.items.ptr) text.deinit(gpa);
}

/// `stop_running` (Ctrl+Alt+M): the shown file's run killed (its
/// process group), else the last one started.
pub fn stopRunning(v: *View) error{}!void {
    const s = v.runs orelse return v.say(.info, "Nothing is running.", .{});
    var n: ?u32 = s.last_run;
    if (shown(v)) |o| for (s.file_runs.items) |r| if (r.serial == o.serial) {
        n = r.term;
    };
    const t = v.terminals.byNumber(n orelse return v.say(.info, "Nothing is running.", .{})) orelse return v.say(.info, "Nothing is running.", .{});
    if (t.ended) return v.say(.info, "It has ended already.", .{});
    t.pty.kill();
    v.say(.info, "Stopped.", .{});
}

test "fill (#574 review): a value reaches the shell as itself, never as code: bare, in quotes, in $(…) and backquotes, after a comment's apostrophe" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(gpa);
    defer map.deinit();
    const nasty = "/w/a b;$(touch pwned)`touch pwned`\"q\" 'p' \\n $HOME!.txt";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "printf %s ${file}", nasty },
        .{ "printf %s \"${file}\"", nasty },
        .{ "printf %s '${file}'", nasty },
        .{ "printf %s \"x\"${file}'y'", "x" ++ nasty ++ "y" },
        .{ "printf %s \"$(printf %s \"${file}\")\"", nasty },
        .{ "printf %s \"$(printf %s ${file})\"", nasty },
        .{ "printf %s \"$(printf %s '${file}')\"", nasty },
        .{ "printf %s \"`printf %s \\\"${file}\\\"`\"", nasty },
        .{ "printf %s ${file} # it's", nasty },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    for (cases) |case| {
        const template, const want = case;
        var why: []const u8 = "";
        const filled = try fill(a, template, &map, .{ .file = nasty }, &why);
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        for (filled.env) |x| try env.put(x.name, x.value.?);
        const res = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", filled.text }, .environ_map = &env, .cwd = .{ .path = dir } });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        // Never run: whatever the template's quotes made of it.
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "pwned", .{}));
        // Where the quotes are followed, it comes back whole: all but a
        // backquote's own escapes (ponytail: `\"` inside backquotes is
        // taken as written, so that reference splits).
        if (std.mem.indexOf(u8, template, "`") == null) try std.testing.expectEqualStrings(want, res.stdout);
    }
    const words = try appendWords(a, .{ .text = "printf %s", .env = &.{} }, &.{"$(touch pwned)"});
    try std.testing.expectEqualStrings("printf %s \"${SWALA_VAR_0}\"", words.text);
}
