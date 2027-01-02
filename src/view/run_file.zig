// SPDX-License-Identifier: MIT

//! Run File and Run Selection (#572), as VS Code's Code Runner
//! (https://github.com/formulahendry/vscode-code-runner): the shown
//! file's language's `runners` command (config.json, `config.LanguageRunner`)
//! run through `/bin/sh -c` (cmd.exe on Windows, #686: `fillCmd`) in a
//! terminal tab of its own, one per file
//! (a second run closes the first's tab); the selection, or the caret's
//! line, sent to the language's REPL, one terminal per language started
//! on first use. Both only in a trusted folder, the person's alone.
//! `stop_running` kills the run's process group.
//!
//! Variables are launch.json's (`launch.fillArg`), each value quoted for
//! the shell. An untitled file runs through a copy in
//! `$XDG_RUNTIME_DIR/swala/run/` (`%LOCALAPPDATA%\\swala\\run\\` on
//! Windows), named for its language.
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

/// What cmd.exe can't take in a value or a command: said in `why`.
fn cmdRefusal(s: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, s, '"') != null) return "cmd.exe can't quote a value holding a double quote";
    if (std.mem.indexOfAny(u8, s, "\r\n\x00") != null) return "cmd.exe runs one line: a line break or NUL can't go in it";
    // Characters Windows' best fit turns into `"` or `\\` for a program
    // reading its command line as ANSI ("WorstFit").
    for (best_fit) |q| if (std.mem.indexOf(u8, s, q) != null) return "a value holding a character Windows may turn into a quote or backslash (such as U+FF02) can't be passed safely";
    return null;
}

// ponytail: a fixed list, not the code page's own conversion
// (`WideCharToMultiByte`): add characters as they're found.
const best_fit = [_][]const u8{ "\u{FF02}", "\u{02BA}", "\u{030E}", "\u{2033}", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{301D}", "\u{301E}", "\u{301F}", "\u{FF3C}", "\u{2216}", "\u{00A5}", "\u{20A9}" };

/// `value` held for a reference a `"` follows: its trailing backslashes
/// doubled, so `"C:\"` reaches a program as `C:\`, not `C:"`.
fn beforeQuote(a: std.mem.Allocator, value: []const u8) error{OutOfMemory}![]const u8 {
    var n: usize = 0;
    while (n < value.len and value[value.len - 1 - n] == '\\') n += 1;
    if (n == 0) return value;
    const out = try a.alloc(u8, value.len + n);
    @memcpy(out[0..value.len], value);
    @memset(out[value.len..], '\\');
    return out;
}

/// `fill` for cmd.exe (#686, Windows): each `${…}` a `%SWALA_VAR_<n>%`
/// reference in double quotes (the template's own, else a pair put
/// around it). cmd expands `%…%` before it splits the line at `&`, `|`,
/// `<`, `>` and doesn't expand what it put in again, so a value in
/// quotes stays one word and is never run (delayed expansion is off:
/// `shellArgv`'s `/v:off`). Only `"` opens and closes quotes; `^` outside
/// them escapes the next byte. Refused (`error.Unsupported`, `why`): a
/// value holding `"`, a line break or NUL in the template or a value. An
/// empty value is no reference (cmd leaves an unset `%X%` as written).
// ponytail: a value holding `"` can't be quoted for cmd.exe and is
// refused; a template that passes a reference to a batch file `call`ed
// or inside `for`/`if` is read again there: the template's own cmd.
pub fn fillCmd(a: std.mem.Allocator, template: []const u8, map: *const std.process.Environ.Map, vars: launch.Vars, why: *[]const u8) (launch.ResolveError || error{OutOfMemory})!Filled {
    if (std.mem.indexOfAny(u8, template, "\r\n\x00") != null) {
        why.* = "cmd.exe runs one line: a line break or NUL can't go in it";
        return error.Unsupported;
    }
    var out: std.ArrayList(u8) = .empty;
    var env: std.ArrayList(env_probe.Var) = .empty;
    // The template's own quotes, and a pair opened here around a run of
    // references outside them (adjacent ones share it, #686 review).
    var quoted = false;
    var ours = false;
    // The reference written last, while nothing else has been since: a
    // quote written next has its value's trailing backslashes doubled.
    var last: ?usize = null;
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        if (c == '$' and i + 1 < template.len and template[i + 1] == '{') if (std.mem.indexOfScalarPos(u8, template, i, '}')) |end| {
            if (env.items.len == max_vars) {
                why.* = "too many variables";
                return error.Unsupported;
            }
            const value = try launch.fillArg(a, template[i .. end + 1], map, vars, why);
            if (cmdRefusal(value)) |w| {
                why.* = w;
                return error.Unsupported;
            }
            i = end + 1;
            if (!quoted and !ours) {
                // A program reads `\"` as a quote: the template's
                // backslashes before the one opened here doubled.
                try doubleTrailing(a, &out);
                try out.append(a, '"');
                ours = true;
            }
            if (value.len > 0) {
                const name = try std.fmt.allocPrint(a, var_prefix ++ "{d}", .{env.items.len});
                try env.append(a, .{ .name = name, .value = value });
                try out.print(a, "%{s}%", .{name});
                last = env.items.len - 1;
            }
            const next_ref = i + 1 < template.len and template[i] == '$' and template[i + 1] == '{' and std.mem.indexOfScalarPos(u8, template, i, '}') != null;
            if (ours and !next_ref) {
                try closeQuote(a, &out, env.items, &last);
                ours = false;
            }
            continue;
        };
        if (!quoted and c == '^' and i + 1 < template.len) {
            try out.appendSlice(a, template[i .. i + 2]);
            last = null;
            i += 2;
            continue;
        }
        if (c == '"') {
            quoted = !quoted;
            try closeQuote(a, &out, env.items, &last);
        } else {
            try out.append(a, c);
            last = null;
        }
        i += 1;
    }
    if (quoted) {
        why.* = "its double quotes don't pair up, so what follows would be outside them";
        return error.Unsupported;
    }
    return .{ .text = out.items, .env = env.items };
}

/// `out`'s trailing backslashes doubled, before a quote is written.
fn doubleTrailing(a: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    var n: usize = 0;
    while (n < out.items.len and out.items[out.items.len - 1 - n] == '\\') n += 1;
    try out.appendNTimes(a, '\\', n);
}

/// A `"` written, the value written just before it (`last`) given its
/// trailing backslashes doubled.
fn closeQuote(a: std.mem.Allocator, out: *std.ArrayList(u8), env: []env_probe.Var, last: *?usize) error{OutOfMemory}!void {
    if (last.*) |k| env[k].value = try beforeQuote(a, env[k].value.?);
    last.* = null;
    try out.append(a, '"');
}

/// `appendWords` for cmd.exe (#686): each word a quoted reference, with
/// `fillCmd`'s refusals.
pub fn appendWordsCmd(a: std.mem.Allocator, filled: Filled, more: []const []const u8, why: *[]const u8) (error{ OutOfMemory, Unsupported })!Filled {
    var out: std.ArrayList(u8) = .fromOwnedSlice(try a.dupe(u8, filled.text));
    var env: std.ArrayList(env_probe.Var) = .fromOwnedSlice(try a.dupe(env_probe.Var, filled.env));
    for (more) |w| {
        if (cmdRefusal(w)) |r| {
            why.* = r;
            return error.Unsupported;
        }
        if (w.len == 0) {
            try out.appendSlice(a, " \"\"");
            continue;
        }
        const name = try std.fmt.allocPrint(a, var_prefix ++ "{d}", .{env.items.len});
        try env.append(a, .{ .name = name, .value = try beforeQuote(a, w) });
        try out.print(a, " \"%{s}%\"", .{name});
    }
    return .{ .text = out.items, .env = env.items };
}

/// `fill` for this system's shell: `/bin/sh`'s, or cmd.exe's on
/// Windows (`fillCmd`).
pub fn fillShell(a: std.mem.Allocator, template: []const u8, map: *const std.process.Environ.Map, vars: launch.Vars, why: *[]const u8) (launch.ResolveError || error{OutOfMemory})!Filled {
    return if (builtin.os.tag == .windows) fillCmd(a, template, map, vars, why) else fill(a, template, map, vars, why);
}

/// `appendWords` for this system's shell.
pub fn appendShellWords(a: std.mem.Allocator, filled: Filled, more: []const []const u8, why: *[]const u8) (error{ OutOfMemory, Unsupported })!Filled {
    return if (builtin.os.tag == .windows) appendWordsCmd(a, filled, more, why) else appendWords(a, filled, more);
}

/// The shell a filled command runs in: `/bin/sh -c`, on Windows
/// System32's cmd.exe `/d /v:off /s /c` (no AutoRun, no delayed
/// expansion, the one command taken as written); null when there's no
/// cmd.exe.
// ponytail: always cmd.exe on Windows (VS Code's Windows shell tasks use
// PowerShell); no `options.shell`.
pub fn shellArgv(a: std.mem.Allocator, io: std.Io, map: *const std.process.Environ.Map, filled: Filled) error{OutOfMemory}!?Shell {
    if (builtin.os.tag != .windows) return .{ .path = "/bin/sh", .args = try a.dupe([]const u8, &.{ "-c", filled.text }), .env = filled.env };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cmd = @import("../terminal/profiles.zig").systemCmd(&buf, io, map) orelse return null;
    // A bare program looked for on PATH only, never in the working
    // folder first (as `env_probe.which`): a `python.bat` in the project
    // isn't run for `python`.
    // cmd.exe runs no batch file without `SystemRoot` (exit 1, nothing
    // said, #680): the one it was found by, whatever the run's own lacks.
    const root = map.get("SystemRoot");
    const env = try a.alloc(env_probe.Var, filled.env.len + 1 + @intFromBool(root != null));
    @memcpy(env[0..filled.env.len], filled.env);
    env[filled.env.len] = .{ .name = "NoDefaultCurrentDirectoryInExePath", .value = "1" };
    if (root) |r| env[filled.env.len + 1] = .{ .name = "SystemRoot", .value = r };
    return .{ .path = try a.dupe(u8, cmd), .args = try a.dupe([]const u8, &.{ "/d", "/v:off", "/s", "/c", filled.text }), .env = env };
}

/// A shell to start: its program, arguments and the variables to set.
pub const Shell = struct { path: []const u8, args: []const []const u8, env: []const env_probe.Var };

/// cmd.exe's own commands (#686): not programs on PATH.
const cmd_builtins = [_][]const u8{ "assoc", "break", "call", "cd", "chdir", "cls", "color", "copy", "date", "del", "dir", "dpath", "echo", "endlocal", "erase", "exit", "for", "ftype", "goto", "if", "keys", "md", "mkdir", "mklink", "move", "path", "pause", "popd", "prompt", "pushd", "rd", "rem", "ren", "rename", "rmdir", "set", "setlocal", "shift", "start", "time", "title", "type", "ver", "verify", "vol" };

/// The program a command starts: its first word, unless that's `cd`
/// (on Windows any of cmd.exe's own commands; then nothing is checked).
fn programOf(cmd: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, cmd, " \t");
    const w = it.next() orelse return null;
    if (std.mem.eql(u8, w, "cd") or std.mem.indexOfAny(u8, w, "$'\"=;&|<>()%^") != null) return null;
    if (builtin.os.tag == .windows) {
        // `@echo`, `echo.`, `cd..`, `cd\`, `dir/b`: cmd's word ends there.
        const bare = std.mem.trimStart(u8, w, "@");
        const word = bare[0 .. std.mem.indexOfAny(u8, bare, ".:\\/") orelse bare.len];
        for (cmd_builtins) |b| if (std.ascii.eqlIgnoreCase(word, b)) return null;
    }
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
/// runtime folder (`%LOCALAPPDATA%` on Windows, #686, the user's own as
/// `--remote`'s socket's); null when there's none (said). Named for this
/// swala's pid and the tab's serial, kept in `o.run_copy` and deleted when
/// the tab closes (`Files.close`); a gone swala's swept at startup
/// (`sweepCopies`, #689).
fn tempCopy(v: *View, a: std.mem.Allocator, o: *Files.Open, lang: *const languages.Language) !?[]const u8 {
    const fs = v.files.?;
    const map = try mergedEnv(v, a);
    const rt = map.get(if (builtin.os.tag == .windows) "LOCALAPPDATA" else "XDG_RUNTIME_DIR") orelse "";
    const local = if (builtin.os.tag == .windows) @import("../dap/Client.zig").localAbsolute(.windows, rt) else std.fs.path.isAbsolute(rt);
    if (!local) {
        v.say(.info, "Save the file first: there's no runtime folder for a copy of it.", .{});
        return null;
    }
    const dir = try std.fs.path.join(a, &.{ rt, "swala", "run" });
    const ext = if (lang.extensions.len > 0) lang.extensions[0] else "";
    const base = try std.fmt.allocPrint(a, copy_prefix ++ "{d}-{d}{s}", .{ @import("../syntax/crash.zig").ownPid(), o.serial, ext });
    const path = try std.fs.path.join(a, &.{ dir, base });
    std.Io.Dir.cwd().createDirPath(fs.io, dir) catch |e| {
        v.say(.warning, "Couldn't make {s}: {t}", .{ dir, e });
        return null;
    };
    _ = o.doc.editor.buffer.text.save(fs.io, std.Io.Dir.cwd(), path, .{}) catch |e| {
        v.say(.warning, "Couldn't write a copy to run: {t}", .{e});
        return null;
    };
    // One copy a tab: one under another name (its language changed since)
    // deleted as this one takes its place (#698 review).
    if (o.run_copy) |old| if (!std.mem.eql(u8, old, path)) {
        const new = try fs.gpa.dupe(u8, path);
        std.Io.Dir.cwd().deleteFile(fs.io, old) catch {};
        fs.gpa.free(old);
        o.run_copy = new;
    };
    if (o.run_copy == null) o.run_copy = try fs.gpa.dupe(u8, path);
    return path;
}

/// A run copy's name starts so: `untitled-<pid>-<serial><ext>`.
const copy_prefix = "untitled-";

/// At startup: the copies in the run folder (`untitled-<pid>-…`) of a
/// swala that's gone deleted (#689); a live one's, and anything not named
/// as a copy or not a file, left alone.
pub fn sweepCopies(io: std.Io, map: *const std.process.Environ.Map) void {
    const rt = map.get(if (builtin.os.tag == .windows) "LOCALAPPDATA" else "XDG_RUNTIME_DIR") orelse return;
    if (!std.fs.path.isAbsolute(rt)) return;
    // `swala` itself a folder, not a link: `openDir` leaves only the last
    // part unfollowed (#698 review).
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = std.fmt.bufPrint(&home_buf, "{s}{c}swala", .{ rt, std.fs.path.sep }) catch return;
    const home_st = std.Io.Dir.cwd().statFile(io, home, .{ .follow_symlinks = false }) catch return;
    if (home_st.kind != .directory) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}{c}swala{c}run", .{ rt, std.fs.path.sep, std.fs.path.sep }) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    // ponytail: at most `max_swept` a start; the rest at the next.
    var n: usize = 0;
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or !std.mem.startsWith(u8, e.name, copy_prefix)) continue;
        const rest = e.name[copy_prefix.len..];
        const digits = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
        if (digits == 0) continue;
        if (digits < rest.len and rest[digits] == '-') {
            const pid = std.fmt.parseInt(u32, rest[0..digits], 10) catch continue;
            if (pid == 0 or @import("../syntax/crash.zig").procAlive(io, pid)) continue;
        } else {
            // v0.11's `untitled-<serial>.<ext>` (#698 review): no pid to
            // ask, so only one not written for `legacy_s`. A swala of that
            // version rewrites its copy at each run.
            const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
            const now = std.Io.Clock.real.now(io).toSeconds();
            if (now - @as(i64, @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s))) < legacy_s) continue;
        }
        dir.deleteFile(io, e.name) catch {};
        n += 1;
        if (n == max_swept) break;
    }
}

const max_swept = 1000;
/// How long a copy named as v0.11 named them is left before it's swept.
const legacy_s = 24 * 60 * 60;

/// On Windows, `program` (found on `map`'s PATH) when it's a batch file
/// (`.cmd`, `.bat`: npm's shims) run through cmd.exe, it and `args` each
/// one word (`appendWordsCmd`, #680): a pseudo-console can't start one
/// itself. Null for any other program, and everywhere else.
pub fn viaCmd(a: std.mem.Allocator, io: std.Io, map: *const std.process.Environ.Map, program: []const u8, args: []const []const u8, why: *[]const u8) (error{ OutOfMemory, Unsupported })!?Shell {
    if (builtin.os.tag != .windows) return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const found = if (std.fs.path.isAbsolute(program)) program else env_probe.which(&buf, io, map, program);
    // Not found on a drive: never handed to cmd.exe, which would look for
    // it on PATH itself, shares too (#698 review). The terminal says it
    // isn't there.
    if (!std.fs.path.isAbsolute(program) and found.ptr == program.ptr) return null;
    const ext = std.fs.path.extension(found);
    if (!std.ascii.eqlIgnoreCase(ext, ".cmd") and !std.ascii.eqlIgnoreCase(ext, ".bat")) return null;
    const words = try a.alloc([]const u8, args.len + 1);
    words[0] = try a.dupe(u8, found);
    @memcpy(words[1..], args);
    const filled = try appendWordsCmd(a, .{ .text = "", .env = &.{} }, words, why);
    return (try shellArgv(a, io, map, filled)) orelse {
        why.* = "cmd.exe isn't in the system folder";
        return error.Unsupported;
    };
}

/// The environment programs start in (the folder's merged one).
pub fn mergedEnv(v: *View, a: std.mem.Allocator) !std.process.Environ.Map {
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
    const filled = fillShell(a, template, &map, vars, &why) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => v.say(.warning, "{s} can't run: {s}", .{ name, why }),
    };
    if (programOf(template)) |prog| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (!std.fs.path.isAbsolute(env_probe.which(&buf, fs.io, &map, prog)))
            return v.say(.info, "{s} isn't installed (not on the folder's PATH).", .{prog});
    }
    const sh = (try shellArgv(a, fs.io, &map, filled)) orelse return v.say(.warning, "{s} can't run: cmd.exe isn't in the system folder", .{name});
    s.token +%= 1;
    try v.terminals.openRunFor(.runner, s.token, .{ .name = name, .path = sh.path, .args = sh.args, .env = sh.env, .cwd = v.project.root }, null);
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
    // A console's Enter is a carriage return (#686): each line's end one.
    if (builtin.os.tag == .windows) enterEach(&text);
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

/// Each line's end in `text` (LF or CRLF) as one CR: what Enter is to a
/// Windows console.
fn enterEach(text: *std.ArrayList(u8)) void {
    var w: usize = 0;
    for (text.items, 0..) |c, r| {
        if (c == '\r' and r + 1 < text.items.len and text.items[r + 1] == '\n') continue;
        text.items[w] = if (c == '\n') '\r' else c;
        w += 1;
    }
    text.shrinkRetainingCapacity(w);
}

test "enterEach (#686): LF and CRLF line ends as one CR each" {
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(std.testing.allocator);
    try t.appendSlice(std.testing.allocator, "a = 1\r\nb = 2\nc\n");
    enterEach(&t);
    try std.testing.expectEqualStrings("a = 1\rb = 2\rc\r", t.items);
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

test "fillCmd (#686): a value reaches cmd.exe as an environment reference in quotes; a quote, a line break refused; a trailing backslash before a quote doubled" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(gpa);
    defer map.deinit();
    var why: []const u8 = "";
    const file = "C:\\w\\a b&echo pwned>pw.txt %PATH% ^ ! (x).py";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "python \"${file}\"", "python \"%SWALA_VAR_0%\"" },
        .{ "x ${file}", "x \"%SWALA_VAR_0%\"" },
        // `^"` is an escaped quote: still outside quotes after it.
        .{ "echo ^\"${file}", "echo ^\"\"%SWALA_VAR_0%\"" },
        .{ "cd /d \"${fileDirname}\" && gcc \"${fileBasename}\"", "cd /d \"%SWALA_VAR_0%\" && gcc \"%SWALA_VAR_1%\"" },
    };
    for (cases) |c| {
        const f = try fillCmd(a, c[0], &map, .{ .file = file }, &why);
        try std.testing.expectEqualStrings(c[1], f.text);
    }
    const f = try fillCmd(a, "x ${file}", &map, .{ .file = file }, &why);
    try std.testing.expectEqualStrings("SWALA_VAR_0", f.env[0].name);
    try std.testing.expectEqualStrings(file, f.env[0].value.?);
    // A drive's root before a closing quote: `"C:\"` would end as `C:"`.
    const root = try fillCmd(a, "dir \"${workspaceFolder}\" ${workspaceFolder}", &map, .{ .root = "C:\\", .file = file }, &why);
    try std.testing.expectEqualStrings("C:\\\\", root.env[0].value.?);
    try std.testing.expectEqualStrings("C:\\\\", root.env[1].value.?);
    // Inside quotes with more after it: as it is.
    const mid = try fillCmd(a, "\"${workspaceFolder}x.exe\"", &map, .{ .root = "C:\\", .file = file }, &why);
    try std.testing.expectEqualStrings("C:\\", mid.env[0].value.?);
    // An empty value: no reference (cmd would leave `%X%` as written).
    const empty = try fillCmd(a, "x ${selectedText} \"${selectedText}\"", &map, .{ .file = file }, &why);
    try std.testing.expectEqualStrings("x \"\" \"\"", empty.text);
    try std.testing.expectError(error.Unsupported, fillCmd(a, "x ${file}", &map, .{ .file = "C:\\a\"b" }, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "double quote") != null);
    try std.testing.expectError(error.Unsupported, fillCmd(a, "x\r\ny", &map, .{ .file = file }, &why));
    try std.testing.expectError(error.Unsupported, fillCmd(a, "x ${selectedText}", &map, .{ .file = file, .selected = "a\nb" }, &why));
    const words = try appendWordsCmd(a, .{ .text = "x", .env = &.{} }, &.{ "a&b", "", "C:\\" }, &why);
    try std.testing.expectEqualStrings("x \"%SWALA_VAR_0%\" \"\" \"%SWALA_VAR_1%\"", words.text);
    try std.testing.expectEqualStrings("C:\\\\", words.env[1].value.?);
    try std.testing.expectError(error.Unsupported, appendWordsCmd(a, .{ .text = "x", .env = &.{} }, &.{"a\"b"}, &why));
}

test "fillCmd (#686): through cmd.exe a file named with &, %, ^, ! and parentheses is a name, never run" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Pty = @import("../terminal/pty.zig").Pty;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    const name = "a b&mkdir pw&(x) %PATH% ^ !.txt";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "hello686\r\n" });
    const file = try std.fs.path.join(a, &.{ dir, name });
    var base = try std.testing.environ.createMap(gpa);
    defer base.deinit();
    const cmd = try std.fs.path.join(a, &.{ base.get("SystemRoot") orelse return error.SkipZigTest, "System32", "cmd.exe" });
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "type ${file}", "hello686" },
        .{ "type \"${file}\"", "hello686" },
        .{ "echo [${file}]& echo end", "%PATH% ^ !.txt\"]" },
        .{ "cd /d ${fileDirname} && type ${fileBasename}", "hello686" },
        // Through a program's own parsing (#686 review): one argument.
        // (split, findstr says it can't open the pieces instead.)
        .{ "findstr /n ^^ ${fileDirname}\\${fileBasename}", "hello686" },
    };
    for (cases) |c| {
        var why: []const u8 = "";
        const filled = try fillCmd(a, c[0], &base, .{ .file = file }, &why);
        var env = try base.clone(gpa);
        defer env.deinit();
        for (filled.env) |x| try env.put(x.name, x.value.?);
        var p = try Pty.spawn(gpa, .{ .argv = &.{ cmd, "/d", "/v:off", "/s", "/c", filled.text }, .env = &env, .size = .{ .rows = 24, .cols = 200 }, .cwd = dir });
        defer p.deinit();
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        var rb: [4096]u8 = undefined;
        for (0..1000) |_| {
            const n = p.read(&rb) catch 0;
            try got.appendSlice(gpa, rb[0..n]);
            if (p.reap() != null) break;
            if (n == 0) try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        if (std.mem.indexOf(u8, got.items, c[1]) == null) {
            std.debug.print("{s}: wanted {s}, got:\n{s}\n", .{ c[0], c[1], got.items });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "pw", .{}));
    }
}

test "shellArgv (#686 review): cmd.exe looks for a bare program on PATH only, never in the working folder first" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Pty = @import("../terminal/pty.zig").Pty;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(std.testing.io, ".", &buf)];
    // A program of PATH's name planted in the folder.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "hostname.bat", .data = "@echo PLANTED686\r\n" });
    var base = try std.testing.environ.createMap(gpa);
    defer base.deinit();
    var why: []const u8 = "";
    const sh = (try shellArgv(a, std.testing.io, &base, try fillCmd(a, "hostname& echo end686", &base, .{}, &why))).?;
    var env = try base.clone(gpa);
    defer env.deinit();
    for (sh.env) |x| try env.put(x.name, x.value.?);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, sh.path);
    try argv.appendSlice(a, sh.args);
    var p = try Pty.spawn(gpa, .{ .argv = argv.items, .env = &env, .size = .{ .rows = 24, .cols = 200 }, .cwd = dir });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var rb: [4096]u8 = undefined;
    for (0..1000) |_| {
        const n = p.read(&rb) catch 0;
        try got.appendSlice(gpa, rb[0..n]);
        if (p.reap() != null) break;
        if (n == 0) try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(std.mem.indexOf(u8, got.items, "end686") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.items, "PLANTED686") == null);
}

test "fillCmd (#686 review): quotes that don't pair up refused; adjacent references one quoted word; backslashes before a quote it adds doubled; a value's trailing backslash doubled whenever a quote follows; a full-width quote refused" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var map: std.process.Environ.Map = .init(gpa);
    defer map.deinit();
    var why: []const u8 = "";
    const vars: launch.Vars = .{ .root = "C:\\", .file = "C:\\w\\a b.rs" };
    // An unpaired quote would leave what follows outside quotes.
    try std.testing.expectError(error.Unsupported, fillCmd(a, "echo \"building", &map, vars, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "pair") != null);
    // A program reads `\"` as a quote: the template's backslashes before
    // the quote opened for a reference doubled.
    const joined = try fillCmd(a, "x ${fileDirname}\\${fileBasename}", &map, vars, &why);
    try std.testing.expectEqualStrings("x \"%SWALA_VAR_0%\"\\\\\"%SWALA_VAR_1%\"", joined.text);
    // Adjacent references share one pair.
    const adj = try fillCmd(a, "x ${fileDirname}${fileBasename}", &map, vars, &why);
    try std.testing.expectEqualStrings("x \"%SWALA_VAR_0%%SWALA_VAR_1%\"", adj.text);
    // An empty reference between: the root still meets the closing quote.
    const emp = try fillCmd(a, "\"${workspaceFolder}${selectedText}\"", &map, vars, &why);
    try std.testing.expectEqualStrings("C:\\\\", emp.env[0].value.?);
    const emp2 = try fillCmd(a, "${workspaceFolder}${selectedText}", &map, vars, &why);
    try std.testing.expectEqualStrings("C:\\\\", emp2.env[0].value.?);
    try std.testing.expectEqualStrings("\"%SWALA_VAR_0%\"", emp2.text);
    // An empty one alone after a backslash: `\\""`.
    const lone = try fillCmd(a, "x \\${selectedText}", &map, vars, &why);
    try std.testing.expectEqualStrings("x \\\\\"\"", lone.text);
    // U+FF02 becomes `"` for a program reading its command line as ANSI.
    try std.testing.expectError(error.Unsupported, fillCmd(a, "x ${file}", &map, .{ .file = "C:\\a\u{FF02}b" }, &why));
    try std.testing.expectError(error.Unsupported, appendWordsCmd(a, .{ .text = "x", .env = &.{} }, &.{"a\u{FF02}b"}, &why));
    // Others best fit makes a quote or a backslash of.
    try std.testing.expectError(error.Unsupported, fillCmd(a, "x ${file}", &map, .{ .file = "C:\\a\u{02BA}b" }, &why));
    try std.testing.expectError(error.Unsupported, fillCmd(a, "x \"${file}\"", &map, .{ .file = "C:\\ab\u{FF3C}" }, &why));
    try std.testing.expectError(error.Unsupported, appendWordsCmd(a, .{ .text = "x", .env = &.{} }, &.{"a\u{02BA}b"}, &why));
    try std.testing.expectError(error.Unsupported, appendWordsCmd(a, .{ .text = "x", .env = &.{} }, &.{"ab\u{FF3C}"}, &why));
}

test "programOf (#686 review): cmd's own commands in their other spellings aren't looked for on PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    for ([_][]const u8{ "@echo off", "echo.", "echo:x", "cd..", "cd\\", "dir/b", "exit /b 1", "EXIT", "dpath", "keys" }) |c|
        try std.testing.expectEqual(null, programOf(c));
    try std.testing.expectEqualStrings("python.exe", programOf("python.exe x").?);
}
