// SPDX-License-Identifier: MIT

//! Tasks (#574): `.swala/tasks.json` as VS Code's subset
//! (https://code.visualstudio.com/docs/editor/tasks-appendix): a version
//! 2.0.0 object of `tasks`, each a `label`, `type` shell or process, a
//! `command` and `args`, `options.cwd`/`options.env`, `group` build or
//! test (a string, or `{ "kind", "isDefault" }`), `problemMatcher` a
//! regex with named groups `file` and `line` (and lint.zig's others) for
//! problems in the output; read defensively as launch.json is. And the
//! tasks a folder has without one (`detect`): package.json's `scripts`
//! (`npm run <name>`), a Makefile's targets, a justfile's recipes,
//! build.zig's `b.step("<name>"` steps (`zig build <name>`), each with
//! the line it's on, for lenses.
//!
//! ponytail: named problem matchers (`$tsc`, `$gcc`) and VS Code's
//! pattern objects aren't read (passed over, warned); `dependsOn`,
//! `presentation`, `runOptions` neither. build.zig's steps are read from
//! its text, not `zig build -l` (no program run to list them).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const jsonc = @import("jsonc.zig");
const log = std.log.scoped(.tasks);

/// `.swala/tasks.json`, at most.
pub const max_file = 1 << 20;
/// A file read for tasks (package.json, Makefile…), at most.
pub const max_detect_file = 1 << 20;
/// Tasks kept from one file, at most.
pub const max_tasks = 200;
/// A label, at most.
pub const max_label = 200;
pub const file_name = "tasks.json";

pub const Kind = enum { shell, process };
pub const Group = enum { none, build, @"test" };
pub const Source = enum { folder, npm, make, just, zig };
pub const Var = struct { name: []const u8, value: []const u8 };

pub const Task = struct {
    label: []const u8,
    kind: Kind = .shell,
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    env: []const Var = &.{},
    group: Group = .none,
    default: bool = false,
    /// A regex with `file` and `line` groups over the output.
    pattern: ?[]const u8 = null,
    source: Source = .folder,
    /// Where a detected task is in its file (for its lens).
    at: usize = 0,
};

pub const Parsed = struct { list: []const Task = &.{}, why: ?[]const u8 = null };

/// `text` as tasks.json: refused whole when it isn't a JSON object or
/// `tasks` isn't a list; an item that isn't a task left out, warned.
pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    var place: jsonc.Place = .{ .line = 0, .column = 0 };
    const v = jsonc.parse(arena, text, &place) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return .{ .why = try std.fmt.allocPrint(arena, "tasks.json, line {d}, column {d}: not JSON", .{ place.line, place.column }) },
    };
    if (v != .object) return .{ .why = "tasks.json: not a JSON object" };
    const items = v.object.get("tasks") orelse return .{};
    if (items != .array) return .{ .why = "tasks.json: tasks: not a list" };
    var out: std.ArrayList(Task) = .empty;
    for (items.array.items, 0..) |item, i| {
        if (out.items.len == max_tasks) {
            log.warn("tasks.json: over {d} tasks; the rest left out", .{max_tasks});
            break;
        }
        if (try taskOf(arena, item)) |t| try out.append(arena, t) else log.warn("tasks.json: tasks[{d}]: not a task (a one-line label, a command, type shell or process); left out", .{i});
    }
    return .{ .list = out.items };
}

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const x = o.get(k) orelse return null;
    return if (x == .string) x.string else null;
}

fn oneLine(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn taskOf(arena: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!?Task {
    if (v != .object) return null;
    const o = v.object;
    const label = str(o, "label") orelse return null;
    if (label.len == 0 or label.len > max_label or !oneLine(label)) return null;
    const command = str(o, "command") orelse return null;
    if (command.len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) return null;
    var t: Task = .{ .label = label, .command = command };
    if (str(o, "type")) |ty| {
        if (std.mem.eql(u8, ty, "process")) t.kind = .process else if (!std.mem.eql(u8, ty, "shell")) return null;
    }
    if (o.get("args")) |a| {
        if (a != .array) return null;
        const args = try arena.alloc([]const u8, a.array.items.len);
        for (a.array.items, args) |x, *y| {
            if (x != .string or std.mem.indexOfScalar(u8, x.string, 0) != null) return null;
            y.* = x.string;
        }
        t.args = args;
    }
    if (o.get("options")) |opt| if (opt == .object) {
        t.cwd = str(opt.object, "cwd");
        if (opt.object.get("env")) |e| if (e == .object) {
            var env: std.ArrayList(Var) = .empty;
            var it = e.object.iterator();
            while (it.next()) |kv| {
                const name = kv.key_ptr.*;
                if (kv.value_ptr.* != .string or name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null or std.mem.indexOfScalar(u8, kv.value_ptr.string, 0) != null) continue;
                try env.append(arena, .{ .name = name, .value = kv.value_ptr.string });
            }
            t.env = env.items;
        };
    };
    if (o.get("group")) |g| {
        const kind = if (g == .string) g.string else if (g == .object) str(g.object, "kind") orelse "" else "";
        if (std.mem.eql(u8, kind, "build")) t.group = .build else if (std.mem.eql(u8, kind, "test")) t.group = .@"test";
        if (g == .object) if (g.object.get("isDefault")) |d| {
            t.default = d == .bool and d.bool;
        };
    }
    if (str(o, "problemMatcher")) |p| {
        if (p.len > 0 and p[0] == '$') log.warn("tasks.json: {s}: problemMatcher {s}: named matchers aren't read yet; write a pattern", .{ label, p }) else if (p.len > 0 and p.len <= 1024) t.pattern = p;
    } else if (o.get("problemMatcher") != null) log.warn("tasks.json: {s}: problemMatcher: only a pattern (a string) is read yet", .{label});
    return t;
}

/// `.swala/tasks.json` in `root`: null when there's none; refused (in
/// `why`) when it or `.swala` is a link, or it's past `max_file`.
pub fn read(arena: std.mem.Allocator, io: Io, root: []const u8) error{OutOfMemory}!?Parsed {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = @import("settings_window.zig").folderDirFor(&buf, io, root, file_name) catch |e| switch (e) {
        error.Link => return .{ .why = ".swala/tasks.json: a link; not read" },
        else => return .{ .why = try std.fmt.allocPrint(arena, ".swala/tasks.json: {t}", .{e}) },
    };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, file_name }) catch return .{ .why = ".swala/tasks.json: path too long" };
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file)) catch |e| switch (e) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .why = try std.fmt.allocPrint(arena, ".swala/tasks.json: over {d} KiB; not read", .{max_file >> 10}) },
        else => return .{ .why = try std.fmt.allocPrint(arena, ".swala/tasks.json: {t}", .{e}) },
    };
    return try parse(arena, text);
}

/// The detectors' file names, and the source each gives.
pub const detected_files = [_]struct { name: []const u8, source: Source }{
    .{ .name = "package.json", .source = .npm },
    // GNU make's order: the first there is the one it reads.
    .{ .name = "GNUmakefile", .source = .make },
    .{ .name = "makefile", .source = .make },
    .{ .name = "Makefile", .source = .make },
    .{ .name = "justfile", .source = .just },
    .{ .name = "Justfile", .source = .just },
    .{ .name = "build.zig", .source = .zig },
};

/// The source a file of `name` (a base name) gives tasks, if any.
pub fn sourceOf(name: []const u8) ?Source {
    for (detected_files) |d| if (std.mem.eql(u8, d.name, name)) return d.source;
    return null;
}

/// The tasks `text` (a file of `source`) holds, labelled as VS Code's
/// ("npm: build", "make: all", "just: test", "zig: run").
pub fn detectIn(arena: std.mem.Allocator, source: Source, text: []const u8) error{OutOfMemory}![]const Task {
    var out: std.ArrayList(Task) = .empty;
    switch (source) {
        .folder => {},
        .npm => try npmScripts(arena, text, &out),
        .make, .just => {
            var start: usize = 0;
            while (start < text.len and out.items.len < max_tasks) {
                const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
                const line = text[start..end];
                if (if (source == .make) makeTarget(line) else justRecipe(line)) |name| {
                    const prefix = if (source == .make) "make" else "just";
                    try out.append(arena, .{ .label = try std.fmt.allocPrint(arena, "{s}: {s}", .{ prefix, name }), .kind = .process, .command = prefix, .args = try arena.dupe([]const u8, &.{name}), .source = source, .at = start });
                }
                start = end + 1;
            }
        },
        .zig => {
            const needle = "b.step(\"";
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, text, i, needle)) |at| : (i = at + needle.len) {
                if (out.items.len == max_tasks) break;
                const from = at + needle.len;
                const close = std.mem.indexOfScalarPos(u8, text, from, '"') orelse break;
                const name = text[from..close];
                if (!plainName(name)) continue;
                const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |n| n + 1 else 0;
                try out.append(arena, .{ .label = try std.fmt.allocPrint(arena, "zig: {s}", .{name}), .kind = .process, .command = "zig", .args = try arena.dupe([]const u8, &.{ "build", name }), .source = .zig, .at = line_start });
            }
        },
    }
    return out.items;
}

/// A target or recipe name: letters, digits, `_ - . /`, not starting
/// with `-` or `.` (no option, no special target).
fn plainName(s: []const u8) bool {
    if (s.len == 0 or s.len > max_label or s[0] == '-' or s[0] == '.') return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/')) return false;
    return true;
}

/// A Makefile line's target (`name: deps`), else null: not a recipe
/// line (a tab first), a variable (`=`, `:=`), a pattern (`%`) or a
/// special target (`.PHONY`). The first of several targets.
fn makeTarget(line: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] == '\t' or line[0] == ' ' or line[0] == '#') return null;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    if (colon + 1 < line.len and (line[colon + 1] == '=' or line[colon + 1] == ':')) return null;
    if (std.mem.indexOfScalar(u8, line[0..colon], '=') != null) return null;
    var words = std.mem.tokenizeAny(u8, line[0..colon], " \t");
    const name = words.next() orelse return null;
    return if (plainName(name)) name else null;
}

/// A justfile line's recipe (`name args: deps`, `@name:`), else null.
fn justRecipe(line: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t' or line[0] == '#' or line[0] == '[') return null;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    if (colon + 1 < line.len and line[colon + 1] == '=') return null;
    var head = line[0..colon];
    if (head.len > 0 and head[0] == '@') head = head[1..];
    var words = std.mem.tokenizeAny(u8, head, " \t");
    const name = words.next() orelse return null;
    // A setting or alias (`set shell := …`, `alias b := build`) has `:=`.
    if (std.mem.eql(u8, name, "set") or std.mem.eql(u8, name, "alias") or std.mem.eql(u8, name, "export") or std.mem.eql(u8, name, "import") or std.mem.eql(u8, name, "mod")) return null;
    return if (plainName(name)) name else null;
}

/// package.json's `scripts`, each where its key is in `text`.
fn npmScripts(arena: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Task)) error{OutOfMemory}!void {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (v != .object) return;
    const scripts = v.object.get("scripts") orelse return;
    if (scripts != .object) return;
    // Where each key is: after `"scripts"`, the first `"<name>"` followed
    // by a colon. ponytail: a name also written inside an earlier script's
    // value lands its lens there.
    const from = std.mem.indexOf(u8, text, "\"scripts\"") orelse 0;
    var it = scripts.object.iterator();
    while (it.next()) |kv| {
        if (out.items.len == max_tasks) break;
        const name = kv.key_ptr.*;
        if (kv.value_ptr.* != .string or name.len == 0 or name.len > max_label or !oneLine(name) or name[0] == '-') continue;
        const quoted = try std.fmt.allocPrint(arena, "\"{s}\"", .{name});
        var at: usize = from;
        var pos = from;
        while (std.mem.indexOfPos(u8, text, pos, quoted)) |p| : (pos = p + 1) {
            const rest = std.mem.trimStart(u8, text[p + quoted.len ..], " \t\r\n");
            if (rest.len > 0 and rest[0] == ':') {
                at = p;
                break;
            }
        }
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |n| n + 1 else 0;
        // On Windows npm is a batch file (`npm.cmd`), which a process
        // task refuses: a shell task there, the name a quoted word (#686).
        const label = try std.fmt.allocPrint(arena, "npm: {s}", .{name});
        if (builtin.os.tag == .windows)
            try out.append(arena, .{ .label = label, .kind = .shell, .command = "npm run", .args = try arena.dupe([]const u8, &.{name}), .source = .npm, .at = line_start })
        else
            try out.append(arena, .{ .label = label, .kind = .process, .command = "npm", .args = try arena.dupe([]const u8, &.{ "run", name }), .source = .npm, .at = line_start });
    }
}

/// The tasks the files at `root`'s top hold (each at most
/// `max_detect_file`, links not followed).
pub fn detect(arena: std.mem.Allocator, io: Io, root: []const u8) error{OutOfMemory}![]const Task {
    var out: std.ArrayList(Task) = .empty;
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch return &.{};
    defer dir.close(io);
    // One file a source, as make and just read one (#686: on Windows
    // `Makefile` and `makefile` are the same file).
    var seen: std.EnumSet(Source) = .empty;
    for (detected_files) |d| {
        if (seen.contains(d.source)) continue;
        const st = dir.statFile(io, d.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        seen.insert(d.source);
        const text = dir.readFileAlloc(io, d.name, arena, .limited(max_detect_file)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try out.appendSlice(arena, try detectIn(arena, d.source, text));
    }
    return out.items;
}

/// The lines of `output` whose `file` group (made absolute from `cwd`)
/// is `path`, joined, for `lint.problems` against that file.
pub fn linesFor(a: std.mem.Allocator, pattern: []const u8, output: []const u8, cwd: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    const Regex = @import("regex/Regex.zig");
    var re = Regex.compile(a, pattern, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    defer re.deinit(a);
    const g = re.groupNamed("file") orelse return "";
    var m = try Regex.Matcher.init(a, &re, .{});
    defer m.deinit();
    var out: std.ArrayList(u8) = .empty;
    const want = try std.fs.path.resolve(a, &.{path});
    var it = std.mem.splitScalar(u8, output, '\n');
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        if (n == 100_000) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var hay: @import("regex/input.zig").Bytes = .{ .bytes = line };
        _ = try m.find(&hay, 0) orelse continue;
        const s = m.group(g) orelse continue;
        const file = std.mem.trim(u8, line[s.start..s.end], " \t");
        // Resolved both sides: `..`, and `/` beside `\` on Windows.
        const abs = try std.fs.path.resolve(a, &.{ cwd, file });
        if (!std.mem.eql(u8, abs, want)) continue;
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    return out.items;
}

/// Whether `pattern` compiles with `file` and `line` groups.
pub fn patternOk(a: std.mem.Allocator, pattern: []const u8) error{OutOfMemory}!bool {
    const Regex = @import("regex/Regex.zig");
    var re = Regex.compile(a, pattern, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer re.deinit(a);
    return re.groupNamed("file") != null and re.groupNamed("line") != null;
}

const testing = std.testing;

test "tasks.json (#574): labels, types, args, options, groups (a string or an object), a pattern; bad items left out; not an object refused" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a,
        \\{ "version": "2.0.0", // comments allowed
        \\  "tasks": [
        \\    { "label": "build", "type": "shell", "command": "zig build", "group": { "kind": "build", "isDefault": true },
        \\      "problemMatcher": "^(?<file>[^:]+):(?<line>\\d+):(?<column>\\d+): (?<severity>\\w+): (?<message>.*)$" },
        \\    { "label": "test", "type": "process", "command": "zig", "args": ["build", "test"], "group": "test",
        \\      "options": { "cwd": "${workspaceFolder}/sub", "env": { "A": "1", "B=": "x", "C": 3 } }, "problemMatcher": "$zig" },
        \\    { "label": "", "command": "x" },
        \\    { "label": "nocmd" },
        \\    { "label": "badtype", "type": "npm", "command": "x" },
        \\    { "label": "two\nlines", "command": "x" },
        \\  ] }
    );
    try testing.expectEqual(null, p.why);
    try testing.expectEqual(2, p.list.len);
    try testing.expectEqual(.build, p.list[0].group);
    try testing.expect(p.list[0].default);
    try testing.expectEqual(.shell, p.list[0].kind);
    try testing.expect(p.list[0].pattern != null);
    try testing.expectEqual(.process, p.list[1].kind);
    try testing.expectEqualStrings("test", p.list[1].args[1]);
    try testing.expectEqual(.@"test", p.list[1].group);
    try testing.expectEqualStrings("${workspaceFolder}/sub", p.list[1].cwd.?);
    try testing.expectEqual(1, p.list[1].env.len);
    try testing.expectEqual(null, p.list[1].pattern);
    try testing.expect((try parse(a, "[1]")).why != null);
    try testing.expect((try parse(a, "{\"tasks\": 3}")).why != null);
    try testing.expect((try parse(a, "{\"tasks\": [")).why != null);
    try testing.expectEqual(0, (try parse(a, "{}")).list.len);
}

test "tasks.json (#574): every prefix and byte flip parses or is refused, never more than it holds" {
    const text =
        \\{"tasks":[{"label":"b","type":"process","command":"zig","args":["build"],"options":{"env":{"A":"1"}},"group":{"kind":"build","isDefault":true},"problemMatcher":"(?<file>a):(?<line>1)"}]}
    ;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var buf: [text.len]u8 = undefined;
    for (0..text.len + 1) |n| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = try parse(arena.allocator(), text[0..n]);
    }
    for (0..text.len) |i| for ([_]u8{ 0, '"', '}', 0xff }) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        @memcpy(&buf, text);
        buf[i] = c;
        const p = try parse(arena.allocator(), &buf);
        try testing.expect(p.list.len <= 1);
    };
}

test "detected tasks (#574): package.json's scripts at their keys, Makefile targets, justfile recipes, build.zig's steps; what isn't one passed over" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pkg = "{\n  \"name\": \"x\",\n  \"scripts\": {\n    \"build\": \"tsc\",\n    \"test\": \"node --test\"\n  }\n}\n";
    const npm = try detectIn(a, .npm, pkg);
    try testing.expectEqual(2, npm.len);
    try testing.expectEqualStrings("npm: build", npm[0].label);
    if (builtin.os.tag == .windows) {
        try testing.expectEqual(.shell, npm[0].kind);
        try testing.expectEqualStrings("npm run", npm[0].command);
        try testing.expectEqualStrings("build", npm[0].args[0]);
    } else {
        try testing.expectEqualStrings("npm", npm[0].command);
        try testing.expectEqualStrings("build", npm[0].args[1]);
    }
    try testing.expectEqual(std.mem.indexOf(u8, pkg, "    \"build\"").?, npm[0].at);
    try testing.expectEqual(0, (try detectIn(a, .npm, "{ not json")).len);
    const mk = "CC := cc\nX = 1\n.PHONY: all\nall: main.o\n\tcc -o main\n%.o: %.c\n# x: y\nclean install:\n\trm -f\n";
    const make = try detectIn(a, .make, mk);
    try testing.expectEqual(2, make.len);
    try testing.expectEqualStrings("make: all", make[0].label);
    try testing.expectEqualStrings("make: clean", make[1].label);
    try testing.expectEqual(std.mem.indexOf(u8, mk, "clean").?, make[1].at);
    const jf = "set shell := [\"bash\", \"-c\"]\nalias b := build\nversion := \"1\"\n# a comment\nbuild:\n    zig build\n@test filter='': build\n    zig build test\n[private]\n_x:\n";
    const just = try detectIn(a, .just, jf);
    try testing.expectEqual(3, just.len);
    try testing.expectEqualStrings("just: build", just[0].label);
    try testing.expectEqualStrings("just: test", just[1].label);
    const bz = "pub fn build(b: *std.Build) void {\n    const run = b.step(\"run\", \"Run it\");\n    _ = b.step(\"test\", \"Test\");\n    _ = b.step(\"-bad\", \"x\");\n}\n";
    const zig = try detectIn(a, .zig, bz);
    try testing.expectEqual(2, zig.len);
    try testing.expectEqualStrings("zig: run", zig[0].label);
    try testing.expectEqualStrings("run", zig[0].args[1]);
    try testing.expectEqual(std.mem.indexOf(u8, bz, "    const run").?, zig[0].at);
    try testing.expectEqual(.make, sourceOf("Makefile").?);
    try testing.expectEqual(null, sourceOf("main.zig"));
}

test "problems from a task's output (#574): the lines naming a file (relative to the task's folder or absolute) kept for it; a pattern needs file and line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pattern = "^(?<file>[^:]+):(?<line>\\d+): (?<message>.*)$";
    const out = "src/a.zig:3: bad\n/w/src/b.zig:1: worse\nnoise\nsrc/a.zig:9: again\r\n";
    try testing.expectEqualStrings("src/a.zig:3: bad\nsrc/a.zig:9: again\n", try linesFor(a, pattern, out, "/w", "/w/src/a.zig"));
    try testing.expectEqualStrings("/w/src/b.zig:1: worse\n", try linesFor(a, pattern, out, "/w", "/w/src/b.zig"));
    try testing.expectEqualStrings("./src/../src/a.zig:4: dots\n", try linesFor(a, pattern, "./src/../src/a.zig:4: dots\n", "/w", "/w/src/a.zig"));
    try testing.expect(try patternOk(a, pattern));
    try testing.expect(!try patternOk(a, "^(?<line>\\d+)"));
    try testing.expect(!try patternOk(a, "("));
}

test "detect (#686 review): one make file, the one GNU make reads: GNUmakefile over Makefile" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "GNUmakefile", .data = "gnu:\n\techo g\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Makefile", .data = "plain:\n\techo p\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try detect(arena.allocator(), testing.io, root);
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("make: gnu", got[0].label);
}
