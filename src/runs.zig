// SPDX-License-Identifier: MIT

//! Runs of entry points (#571), headless: what a runner (a plugin's
//! `contributes.runners`, `plugin.Runner`) runs for a runnable a grammar's
//! runnables query found, and the run configurations kept for running it
//! again (JetBrains' temporary ones: the last `max_recent`, this run).
//! The words typed for arguments and environment are split as a shell
//! would, quotes but no escapes or expansion: they reach the program as
//! they are (`Terminals.openRunFor` starts it with no shell).
//! `view/runnables.zig` shows and runs them.
// ponytail: configurations live in memory only; saved into
// `.swala/launch.json` once it has a shape for a run without a debugger
// and jsonc can edit inside a list.

const std = @import("std");
const plugin = @import("plugin.zig");
const launch = @import("debug/launch.zig");

const Map = std.process.Environ.Map;

/// Configurations kept, at most: the oldest dropped.
pub const max_recent = 5;
/// Bytes of arguments or environment typed, at most, and words.
pub const max_args = 4096;
pub const max_words = 128;
/// A configuration's name, at most.
pub const max_name = 128;

/// A run configuration: a runnable and what it was last run with.
pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    /// "Run main (a.zig)".
    name: []const u8,
    /// The runner's plugin, and its tag.
    plugin: []const u8,
    tag: []const u8,
    /// The file, absolute, and the runnable's symbol.
    file: []const u8,
    symbol: []const u8,
    /// As typed: `splitWords`' and `parseEnv`'s input.
    args: []const u8 = "",
    env: []const u8 = "",
    /// Absolute.
    cwd: []const u8,

    /// The arguments, environment and folder replaced (checked by the
    /// caller).
    pub fn set(c: *Config, args: []const u8, env: []const u8, cwd: []const u8) error{OutOfMemory}!void {
        const a = c.arena.allocator();
        const new_args = try a.dupe(u8, args);
        const new_env = try a.dupe(u8, env);
        const new_cwd = try a.dupe(u8, cwd);
        c.args = new_args;
        c.env = new_env;
        c.cwd = new_cwd;
    }
};

/// What a configuration is made of.
pub const New = struct { name: []const u8, plugin: []const u8, tag: []const u8, file: []const u8, symbol: []const u8, cwd: []const u8 };

/// The configurations, the latest first.
pub const Recent = struct {
    list: std.ArrayList(*Config) = .empty,

    pub fn deinit(r: *Recent, gpa: std.mem.Allocator) void {
        for (r.list.items) |c| free(gpa, c);
        r.list.deinit(gpa);
    }

    fn free(gpa: std.mem.Allocator, c: *Config) void {
        c.arena.deinit();
        gpa.destroy(c);
    }

    /// The one for this runnable, moved to the front; null when none.
    pub fn find(r: *Recent, file: []const u8, tag: []const u8, symbol: []const u8) ?*Config {
        for (r.list.items, 0..) |c, i| {
            if (!std.mem.eql(u8, c.file, file) or !std.mem.eql(u8, c.tag, tag) or !std.mem.eql(u8, c.symbol, symbol)) continue;
            std.mem.copyBackwards(*Config, r.list.items[1 .. i + 1], r.list.items[0..i]);
            r.list.items[0] = c;
            return c;
        }
        return null;
    }

    /// A new configuration at the front, the oldest past `max_recent`
    /// dropped; out of memory changes nothing.
    pub fn note(r: *Recent, gpa: std.mem.Allocator, n: New) error{OutOfMemory}!*Config {
        try r.list.ensureUnusedCapacity(gpa, 1);
        const c = try gpa.create(Config);
        c.arena = .init(gpa);
        errdefer free(gpa, c);
        const a = c.arena.allocator();
        c.name = try a.dupe(u8, n.name[0..@min(n.name.len, max_name)]);
        c.plugin = try a.dupe(u8, n.plugin);
        c.tag = try a.dupe(u8, n.tag);
        c.file = try a.dupe(u8, n.file);
        c.symbol = try a.dupe(u8, n.symbol);
        c.cwd = try a.dupe(u8, n.cwd);
        c.args = "";
        c.env = "";
        r.list.insertAssumeCapacity(0, c);
        if (r.list.items.len > max_recent) free(gpa, r.list.pop().?);
        return c;
    }

    /// The one run last.
    pub fn last(r: *const Recent) ?*Config {
        return if (r.list.items.len > 0) r.list.items[0] else null;
    }
};

pub const WordsError = error{ OutOfMemory, Unclosed, TooLong };

/// `text` as words: split on spaces and tabs, a quoted part ('…' or "…")
/// kept whole (the quotes taken off); no escapes, no expansion.
pub fn splitWords(a: std.mem.Allocator, text: []const u8) WordsError![]const []const u8 {
    if (text.len > max_args) return error.TooLong;
    var out: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quote: ?u8 = null;
    for (text) |ch| {
        if (quote) |q| {
            if (ch == q) quote = null else try word.append(a, ch);
            continue;
        }
        switch (ch) {
            ' ', '\t', '\n', '\r' => if (in_word) {
                if (out.items.len == max_words) return error.TooLong;
                try out.append(a, try word.toOwnedSlice(a));
                in_word = false;
            },
            '\'', '"' => {
                quote = ch;
                in_word = true;
            },
            else => {
                try word.append(a, ch);
                in_word = true;
            },
        }
    }
    if (quote != null) return error.Unclosed;
    if (in_word) {
        if (out.items.len == max_words) return error.TooLong;
        try out.append(a, try word.toOwnedSlice(a));
    }
    return out.items;
}

/// A variable of a run's environment.
pub const Var = struct { name: []const u8, value: []const u8 };

/// `text` as `NAME=value` words (`splitWords`): a name of letters,
/// digits and `_`, not starting with a digit; no NUL anywhere.
pub fn parseEnv(a: std.mem.Allocator, text: []const u8) (WordsError || error{BadName})![]const Var {
    if (std.mem.indexOfScalar(u8, text, 0) != null) return error.BadName;
    const words = try splitWords(a, text);
    const out = try a.alloc(Var, words.len);
    for (words, out) |w, *v| {
        const eq = std.mem.indexOfScalar(u8, w, '=') orelse return error.BadName;
        const name = w[0..eq];
        if (!validName(name)) return error.BadName;
        v.* = .{ .name = name, .value = w[eq + 1 ..] };
    }
    return out;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

/// A runner's command made a program's arguments: an argument that is
/// `${args}` alone becomes `words`, one each (never filled: they're the
/// person's as typed); the others filled as launch.json's strings
/// (`launch.fillArg`, strict; why in words).
pub fn argv(a: std.mem.Allocator, command: []const []const u8, words: []const []const u8, map: *const Map, vars: launch.Vars, why: *[]const u8) launch.ResolveError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (command) |arg| {
        if (std.mem.eql(u8, arg, "${args}")) {
            try out.appendSlice(a, words);
            continue;
        }
        try out.append(a, try launch.fillArg(a, arg, map, vars, why));
    }
    return out.items;
}

/// A runner's `debug` template as a launch request's body: its keys
/// kept, then `name`, `request` launch, `args`, `env` and `cwd` set
/// (filled later with the rest by `launch.resolve`).
pub fn debugBody(a: std.mem.Allocator, template: std.json.Value, name: []const u8, words: []const []const u8, env: []const Var, cwd: []const u8) error{OutOfMemory}!std.json.Value {
    var o: std.json.ObjectMap = .empty;
    var it = template.object.iterator();
    while (it.next()) |e| try o.put(a, e.key_ptr.*, e.value_ptr.*);
    try o.put(a, "name", .{ .string = name });
    try o.put(a, "request", .{ .string = "launch" });
    var args: std.json.Array = .init(a);
    for (words) |w| try args.append(.{ .string = w });
    try o.put(a, "args", .{ .array = args });
    if (env.len > 0) {
        var e: std.json.ObjectMap = .empty;
        for (env) |v| try e.put(a, v.name, .{ .string = v.value });
        try o.put(a, "env", .{ .object = e });
    }
    try o.put(a, "cwd", .{ .string = cwd });
    return .{ .object = o };
}

/// A test's result (#573).
pub const Status = enum { passed, failed };
pub const TestResult = struct { name: []const u8, status: Status };

/// A status word's result: `pass…`, `ok`, `success` passed; `fail…`,
/// `error`, `not ok`, `panic` failed (any case); else none (skipped…).
pub fn statusOf(word: []const u8) ?Status {
    const w = std.mem.trim(u8, word, " \t");
    const passed = [_][]const u8{ "pass", "ok", "success", "✓", "√" };
    const failed = [_][]const u8{ "fail", "error", "not ok", "panic", "✗", "×" };
    for (failed) |x| if (std.ascii.startsWithIgnoreCase(w, x)) return .failed;
    for (passed) |x| if (std.ascii.startsWithIgnoreCase(w, x)) return .passed;
    return null;
}

/// Output lines read for results, at most.
pub const max_result_lines = 100_000;

/// Each test's result in a run's `output` by `pattern` (its `test` and
/// `status` groups; checked by plugin.zig), in the order first seen, a
/// test seen again taking its last status; at most `max` tests.
pub fn results(a: std.mem.Allocator, output: []const u8, pattern: []const u8, max: usize) error{OutOfMemory}![]const TestResult {
    const Regex = @import("regex/Regex.zig");
    var re = Regex.compile(a, pattern, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    defer re.deinit(a);
    const g_test = re.groupNamed("test") orelse return &.{};
    const g_status = re.groupNamed("status") orelse return &.{};
    var m = try Regex.Matcher.init(a, &re, .{});
    defer m.deinit();
    var out: std.ArrayList(TestResult) = .empty;
    var it = std.mem.splitScalar(u8, output, '\n');
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        if (n == max_result_lines) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var hay: @import("regex/input.zig").Bytes = .{ .bytes = line };
        _ = try m.find(&hay, 0) orelse continue;
        const ts = m.group(g_test) orelse continue;
        const ss = m.group(g_status) orelse continue;
        const name = std.mem.trim(u8, line[ts.start..ts.end], " \t");
        const status = statusOf(line[ss.start..ss.end]) orelse continue;
        if (name.len == 0) continue;
        const seen = for (out.items) |*r| {
            if (std.mem.eql(u8, r.name, name)) break r;
        } else null;
        if (seen) |r| {
            r.status = status;
        } else if (out.items.len < max) {
            try out.append(a, .{ .name = try a.dupe(u8, name), .status = status });
        }
    }
    return out.items;
}

/// `debugBody` with `${test}` and `${symbol}` in the template's strings
/// (nested too) the runnable's `symbol` (#573): a debugger's filter.
pub fn debugBodyFor(a: std.mem.Allocator, template: std.json.Value, name: []const u8, words: []const []const u8, env: []const Var, cwd: []const u8, symbol: []const u8) error{OutOfMemory}!std.json.Value {
    return debugBody(a, try named(a, template, symbol), name, words, env, cwd);
}

fn named(a: std.mem.Allocator, v: std.json.Value, symbol: []const u8) error{OutOfMemory}!std.json.Value {
    return switch (v) {
        .string => |t| .{ .string = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, t, "${test}", symbol), "${symbol}", symbol) },
        .array => |arr| blk: {
            var out: std.json.Array = try .initCapacity(a, arr.items.len);
            for (arr.items) |x| out.appendAssumeCapacity(try named(a, x, symbol));
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| try out.put(a, e.key_ptr.*, try named(a, e.value_ptr.*, symbol));
            break :blk .{ .object = out };
        },
        else => v,
    };
}

/// The first enabled plugin's runner of `tag`.
pub fn runnerFor(enabled: []const *const plugin.Plugin, tag: []const u8) ?struct { plugin: []const u8, runner: *const plugin.Runner } {
    for (enabled) |p| for (p.runners) |*r| if (std.mem.eql(u8, r.tag, tag)) return .{ .plugin = p.id, .runner = r };
    return null;
}

const testing = std.testing;

test "splitWords (#571): spaces split, quotes keep a part whole; unclosed and too long refused; no prefix of a hostile text panics" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try splitWords(a, "  a 'b c'  d\"e f\"g \"\" ");
    try testing.expectEqual(4, w.len);
    try testing.expectEqualStrings("a", w[0]);
    try testing.expectEqualStrings("b c", w[1]);
    try testing.expectEqualStrings("de fg", w[2]);
    try testing.expectEqualStrings("", w[3]);
    try testing.expectEqual(0, (try splitWords(a, "")).len);
    try testing.expectError(error.Unclosed, splitWords(a, "a 'b"));
    const long: [max_args + 1]u8 = @splat('x');
    try testing.expectError(error.TooLong, splitWords(a, &long));
    const many: [max_words * 2 + 2]u8 = @splat(' ');
    var buf = many;
    for (0..max_words + 1) |k| buf[k * 2] = 'x';
    try testing.expectError(error.TooLong, splitWords(a, &buf));
    const hostile = "a\"b 'c\" d' \"\x00\xff '";
    for (0..hostile.len + 1) |n| _ = splitWords(a, hostile[0..n]) catch {};
}

test "parseEnv (#571): NAME=value words; a word without =, a bad name or NUL refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try parseEnv(a, "A=1 B_2=\"two words\" C=");
    try testing.expectEqual(3, e.len);
    try testing.expectEqualStrings("B_2", e[1].name);
    try testing.expectEqualStrings("two words", e[1].value);
    try testing.expectEqualStrings("", e[2].value);
    for ([_][]const u8{ "A", "=1", "1A=x", "A-B=x", "A=\x00" }) |bad| try testing.expectError(error.BadName, parseEnv(a, bad));
}

test "argv (#571): variables filled, ${args} alone spliced word by word and never filled; an unknown variable or no file refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: Map = .init(a);
    var why: []const u8 = "";
    const vars: launch.Vars = .{ .root = "/w", .file = "/w/a.zig", .symbol = "main" };
    const got = try argv(a, &.{ "zig", "run", "${file}", "--", "${args}", "${workspaceFolder}:${symbol}" }, &.{ "x y", "${file}" }, &map, vars, &why);
    const want = [_][]const u8{ "zig", "run", "/w/a.zig", "--", "x y", "${file}", "/w:main" };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, y| try testing.expectEqualStrings(x, y);
    try testing.expectError(error.Unsupported, argv(a, &.{"${nope}"}, &.{}, &map, vars, &why));
    try testing.expect(std.mem.indexOf(u8, why, "nope") != null);
    try testing.expectError(error.NeedsFile, argv(a, &.{"${file}"}, &.{}, &map, .{ .root = "/w" }, &why));
}

test "Recent (#571): at most max_recent, the oldest dropped; find moves one to the front with its arguments; out of memory changes nothing" {
    const gpa = testing.allocator;
    var r: Recent = .{};
    defer r.deinit(gpa);
    var names: [max_recent + 1][8]u8 = undefined;
    for (0..max_recent + 1) |k| {
        const file = try std.fmt.bufPrint(&names[k], "/f{d}", .{k});
        _ = try r.note(gpa, .{ .name = "Run", .plugin = "p", .tag = "t", .file = file, .symbol = "main", .cwd = "/w" });
    }
    try testing.expectEqual(max_recent, r.list.items.len);
    try testing.expectEqual(null, r.find("/f0", "t", "main"));
    const c = r.find("/f2", "t", "main").?;
    try c.set("a 'b c'", "X=1", "/w/sub");
    try testing.expectEqual(c, r.last().?);
    try testing.expectEqualStrings("a 'b c'", r.find("/f2", "t", "main").?.args);
    try testing.expectEqual(null, r.find("/f2", "t", "other"));
    try testing.checkAllAllocationFailures(gpa, struct {
        fn f(g: std.mem.Allocator) !void {
            var rr: Recent = .{};
            defer rr.deinit(g);
            _ = try rr.note(g, .{ .name = "n", .plugin = "p", .tag = "t", .file = "/f", .symbol = "", .cwd = "/" });
            _ = try rr.note(g, .{ .name = "m", .plugin = "p", .tag = "t", .file = "/g", .symbol = "", .cwd = "/" });
            try rr.find("/f", "t", "").?.set("a", "B=1", "/x");
        }
    }.f, .{});
}

test "debugBody (#571): the template's keys kept; name, request launch, args a list, env an object, cwd set" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const template = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"go\",\"mode\":\"debug\",\"program\":\"${file}\"}", .{});
    const b = try debugBody(a, template, "Debug main", &.{ "x", "y z" }, &.{.{ .name = "A", .value = "1" }}, "/w");
    const o = b.object;
    try testing.expectEqualStrings("go", o.get("type").?.string);
    try testing.expectEqualStrings("${file}", o.get("program").?.string);
    try testing.expectEqualStrings("launch", o.get("request").?.string);
    try testing.expectEqualStrings("Debug main", o.get("name").?.string);
    try testing.expectEqualStrings("y z", o.get("args").?.array.items[1].string);
    try testing.expectEqualStrings("1", o.get("env").?.object.get("A").?.string);
    try testing.expectEqualStrings("/w", o.get("cwd").?.string);
}

test "results (#573): each line the pattern matches a test's result by its status word; others passed over; a test twice its last; at most max" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out =
        \\=== RUN   TestA
        \\--- PASS: TestA (0.00s)
        \\--- FAIL: TestB (0.01s)
        \\    b_test.go:9: wrong
        \\--- ok: TestC
        \\--- FAIL: TestA (0.00s)
        \\--- maybe: TestD
    ;
    const got = try results(a, out, "^--- (?<status>\\w+): (?<test>\\S+)", 10);
    try testing.expectEqual(3, got.len);
    try testing.expectEqualStrings("TestA", got[0].name);
    try testing.expectEqual(.failed, got[0].status);
    try testing.expectEqualStrings("TestB", got[1].name);
    try testing.expectEqual(.failed, got[1].status);
    try testing.expectEqual(.passed, got[2].status);
    try testing.expectEqual(1, (try results(a, out, "^--- (?<status>\\w+): (?<test>\\S+)", 1)).len);
    try testing.expectEqual(.passed, statusOf("PASSED").?);
    try testing.expectEqual(.failed, statusOf("not ok").?);
    try testing.expectEqual(null, statusOf("skipped"));
}

test "debugBody (#573): ${test} and ${symbol} in the template's strings filled with the runnable's name, nested ones too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"lldb\",\"program\":\"${file}\",\"filter\":\"${test}\",\"more\":{\"x\":[\"-k ${symbol}\"]}}", .{});
    const b = try debugBodyFor(a, t, "Debug x", &.{}, &.{}, "/w", "adds");
    try testing.expectEqualStrings("${file}", b.object.get("program").?.string);
    try testing.expectEqualStrings("adds", b.object.get("filter").?.string);
    try testing.expectEqualStrings("-k adds", b.object.get("more").?.object.get("x").?.array.items[0].string);
}
