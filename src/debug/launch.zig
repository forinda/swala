// SPDX-License-Identifier: MIT

//! Launch configurations (#325, E44 #260): a folder's
//! `.swala/launch.json`, VS Code's launch.json
//! (https://code.visualstudio.com/docs/debugtest/debugging-configuration),
//! and plugins' default ones (`plugin.Debugger.configurations`), resolved
//! into the debugger to start and the `launch` or `attach` request's
//! arguments (https://microsoft.github.io/debug-adapter-protocol/specification#Requests_Launch).
//!
//! launch.json comes with a repository: it's read defensively (JSONC,
//! bounded), and a folder's configurations run only in a trusted folder
//! (#152): each names a program and its arguments. A plugin's defaults run
//! for the person anywhere, as plugins' language servers do.
// ponytail: no `${input:…}`, `${command:…}`, compounds or tasks
// (preLaunchTask): a configuration using a variable swala doesn't fill is
// refused naming it, the rest passed over; when there are tasks.
// ponytail: read again each time it's used, not watched; a watch once the
// Run and Debug view (#326) lists them.

const std = @import("std");
const Io = std.Io;
const jsonc = @import("../jsonc.zig");
const config = @import("../config.zig");
const plugin = @import("../plugin.zig");
const tool_path = @import("../tool_path.zig");
const Map = std.process.Environ.Map;
const log = std.log.scoped(.debug);

pub const file_name = "launch.json";
/// launch.json is read at most this far.
pub const max_file = 1 << 20;
/// Configurations kept from a file; the rest left out.
pub const max_configurations = 64;
/// Longest name, in bytes: one line.
pub const max_name = 128;

pub const Source = enum { folder, plugin };
pub const Request = enum { launch, attach };

/// One configuration, its strings in the arena it was read into.
pub const Configuration = struct {
    name: []const u8,
    /// The debugger it's for ("lldb-dap", "debugpy").
    type: []const u8,
    request: Request,
    source: Source,
    /// The plugin a default came from.
    plugin: []const u8 = "",
    /// `debugServer`: an adapter already listening on this loopback
    /// port, connected to instead of started.
    port: ?u16 = null,
    /// The whole object: the request's arguments once filled in.
    body: std.json.Value,
};

/// What a launch.json says: `why` set when it was refused whole.
pub const Parsed = struct {
    list: []const Configuration = &.{},
    why: []const u8 = "",
};

/// `text` as launch.json: refused whole when it isn't a JSON object (with
/// its line and column) or `configurations` isn't a list; an item that
/// isn't a configuration left out, warned.
pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    var place: jsonc.Place = .{ .line = 0, .column = 0 };
    const v = jsonc.parse(arena, text, &place) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return .{ .why = try std.fmt.allocPrint(arena, "launch.json, line {d}, column {d}: not JSON", .{ place.line, place.column }) },
    };
    if (v != .object) return .{ .why = "launch.json: not a JSON object" };
    for ([_][]const u8{ "compounds", "inputs" }) |k| if (v.object.get(k) != null)
        log.warn("launch.json: {s}: not something swala does yet; passed over", .{k});
    const items = v.object.get("configurations") orelse return .{};
    if (items != .array) return .{ .why = "launch.json: configurations: not a list" };
    var out: std.ArrayList(Configuration) = .empty;
    for (items.array.items, 0..) |item, i| {
        if (out.items.len == max_configurations) {
            log.warn("launch.json: over {d} configurations; the rest left out", .{max_configurations});
            break;
        }
        if (configOf(item, .folder, null, "")) |c| try out.append(arena, c) else log.warn("launch.json: configurations[{d}]: not a configuration (a one-line name, a type, request launch or attach, debugServer a port); left out", .{i});
    }
    return .{ .list = out.items };
}

/// `v` as a configuration, or null. `type` given: a plugin's default,
/// which takes its debugger's.
fn configOf(v: std.json.Value, source: Source, type_: ?[]const u8, from: []const u8) ?Configuration {
    if (v != .object or config.deeperThan(v, config.max_settings_depth)) return null;
    const o = v.object;
    const name = strOf(o, "name") orelse return null;
    if (name.len == 0 or name.len > max_name or !plain(name)) return null;
    const ty = type_ orelse strOf(o, "type") orelse return null;
    if (!plugin.validId(ty)) return null;
    const req = strOf(o, "request") orelse return null;
    const request: Request = if (std.mem.eql(u8, req, "launch")) .launch else if (std.mem.eql(u8, req, "attach")) .attach else return null;
    var port: ?u16 = null;
    if (o.get("debugServer")) |p| {
        if (p != .integer or p.integer < 1 or p.integer > 65535) return null;
        port = @intCast(p.integer);
    }
    for ([_][]const u8{ "preLaunchTask", "postDebugTask" }) |k| if (o.get(k) != null)
        log.warn("launch.json: {s}: {s}: no tasks in swala yet; passed over", .{ name, k });
    return .{ .name = name, .type = ty, .request = request, .source = source, .plugin = from, .port = port, .body = v };
}

/// `.swala/launch.json` in `root`: null when there's none; refused (in
/// `why`) when it or `.swala` is a link, or it's past `max_file`.
pub fn read(arena: std.mem.Allocator, io: Io, root: []const u8) error{OutOfMemory}!?Parsed {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = @import("../settings_window.zig").folderDirFor(&buf, io, root, file_name) catch |e| switch (e) {
        error.Link => return .{ .why = ".swala/launch.json: a link; not read" },
        else => return .{ .why = try std.fmt.allocPrint(arena, ".swala/launch.json: {t}", .{e}) },
    };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, file_name }) catch return .{ .why = ".swala/launch.json: path too long" };
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file)) catch |e| switch (e) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .why = try std.fmt.allocPrint(arena, ".swala/launch.json: over {d} KiB; not read", .{max_file >> 10}) },
        else => return .{ .why = try std.fmt.allocPrint(arena, ".swala/launch.json: {t}", .{e}) },
    };
    return try parse(arena, text);
}

/// What can be started: the folder's configurations, then each enabled
/// plugin's defaults for `language` (a name once: the folder's first).
pub fn offered(arena: std.mem.Allocator, folder: []const Configuration, enabled: []const *const plugin.Plugin, language: ?[]const u8) error{OutOfMemory}![]const Configuration {
    var out: std.ArrayList(Configuration) = .empty;
    try out.appendSlice(arena, folder);
    const lang = language orelse return out.items;
    for (enabled) |p| for (p.debuggers) |*d| {
        if (!has(d.languages, lang)) continue;
        for (d.configurations) |v| {
            const c = configOf(v, .plugin, d.type, p.id) orelse continue;
            for (out.items) |o| {
                if (std.mem.eql(u8, o.name, c.name)) break;
            } else try out.append(arena, c);
        }
    };
    return out.items;
}

/// The variables a configuration may use, besides `${env:X}`,
/// `${workspaceFolder}` and `${userHome}`.
pub const Vars = struct {
    root: ?[]const u8 = null,
    /// The shown file, absolute; null when there's none (or it's untitled).
    file: ?[]const u8 = null,
    /// The caret's line, from 1.
    line: u32 = 1,
    selected: []const u8 = "",
    /// A runnable's symbol (`main`), for a runner's `${symbol}` (#571).
    symbol: []const u8 = "",
    /// Set when a file variable (`${file}`, `${relativeFile}`…) is read
    /// (#574 review): what's run names the file, so its folder's trust
    /// counts.
    file_read: ?*bool = null,
};

/// A configuration made ready to start.
pub const Resolved = struct {
    /// The debugger to start; null when it listens already (`port`).
    debugger: ?*const plugin.Debugger,
    plugin: []const u8 = "",
    port: ?u16 = null,
    request: Request,
    /// The request's arguments, every string filled in.
    arguments: std.json.Value,
};

pub const ResolveError = error{
    OutOfMemory,
    /// No enabled plugin brings a debugger of its type.
    NoDebugger,
    /// A variable swala doesn't fill (`${input:…}`, `${command:…}`).
    Unsupported,
    /// A `${file…}` variable with no file shown.
    NeedsFile,
    /// The folder's own, in a folder not trusted.
    Untrusted,
};

/// `c` ready to start: its debugger (the first enabled plugin's by id)
/// and its arguments filled in from `map` and `vars`. Why it can't be, in
/// words, in `why`.
pub fn resolve(arena: std.mem.Allocator, c: Configuration, enabled: []const *const plugin.Plugin, map: *const Map, vars: Vars, trusted: bool, why: *[]const u8) ResolveError!Resolved {
    if (c.source == .folder and !trusted) {
        why.* = "it needs a trusted folder (Trust Folder, or the trust_folder command): .swala/launch.json names programs to run";
        return error.Untrusted;
    }
    var found: ?*const plugin.Debugger = null;
    var from: []const u8 = "";
    search: for (enabled) |p| for (p.debuggers) |*d| if (std.mem.eql(u8, d.type, c.type)) {
        found = d;
        from = p.id;
        break :search;
    };
    if (found == null and c.port == null) {
        why.* = try std.fmt.allocPrint(arena, "no debugger for \"{s}\": a plugin brings one", .{c.type});
        return error.NoDebugger;
    }
    var f: Filler = .{ .vars = vars };
    var unknown: []const u8 = "";
    const extra: tool_path.Extra = .{ .ctx = &f, .get = Filler.get, .strict = true, .unknown = &unknown };
    const arguments = fillValue(arena, c.body, map, vars.root, extra) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unknown => {
            why.* = try std.fmt.allocPrint(arena, "${{{s}}} isn't a variable swala fills", .{cut(unknown)});
            return error.Unsupported;
        },
    };
    if (f.needs_file) {
        why.* = "it needs a file shown: it uses ${file}";
        return error.NeedsFile;
    }
    return .{ .debugger = found, .plugin = from, .port = c.port, .request = c.request, .arguments = arguments };
}

/// One string filled in as a configuration's are (strict: a variable
/// swala doesn't fill `Unsupported`, a file variable with no file
/// `NeedsFile`; why in words) (#571: a runner's arguments).
pub fn fillArg(arena: std.mem.Allocator, s: []const u8, map: *const Map, vars: Vars, why: *[]const u8) ResolveError![]const u8 {
    var f: Filler = .{ .vars = vars };
    var unknown: []const u8 = "";
    const extra: tool_path.Extra = .{ .ctx = &f, .get = Filler.get, .strict = true, .unknown = &unknown };
    const out = tool_path.fillWith(arena, s, map, vars.root, extra) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unknown => {
            why.* = try std.fmt.allocPrint(arena, "${{{s}}} isn't a variable swala fills", .{cut(unknown)});
            return error.Unsupported;
        },
    };
    if (f.needs_file) {
        why.* = "it needs a file shown: it uses ${file}";
        return error.NeedsFile;
    }
    return out;
}

/// The debug variables, for `tool_path.fillWith`.
const Filler = struct {
    vars: Vars,
    needs_file: bool = false,
    line_buf: [10]u8 = undefined,
    rel_buf: [std.fs.max_path_bytes]u8 = undefined,

    fn get(ctx: *const anyopaque, name: []const u8) ?[]const u8 {
        // fillWith takes a const context; what's set here is ours.
        const f: *Filler = @ptrCast(@alignCast(@constCast(ctx)));
        const v = f.vars;
        if (std.mem.eql(u8, name, "workspaceFolderBasename")) return std.fs.path.basename(v.root orelse "");
        if (std.mem.eql(u8, name, "lineNumber")) return std.fmt.bufPrint(&f.line_buf, "{d}", .{v.line}) catch unreachable;
        if (std.mem.eql(u8, name, "selectedText")) return v.selected;
        if (std.mem.eql(u8, name, "pathSeparator")) return "/";
        if (std.mem.eql(u8, name, "symbol") or std.mem.eql(u8, name, "test")) return v.symbol;
        const file_vars = [_][]const u8{ "file", "fileBasename", "fileBasenameNoExtension", "fileDirname", "fileExtname", "relativeFile", "relativeFileDirname" };
        for (file_vars) |n| {
            if (!std.mem.eql(u8, name, n)) continue;
            if (v.file_read) |p| p.* = true;
            const file = v.file orelse {
                f.needs_file = true;
                return "";
            };
            const base = std.fs.path.basename(file);
            const rel = if (v.root) |r| relativeTo(file, r) else file;
            if (std.mem.eql(u8, n, "file")) return file;
            if (std.mem.eql(u8, n, "fileBasename")) return base;
            if (std.mem.eql(u8, n, "fileBasenameNoExtension")) return base[0 .. base.len - std.fs.path.extension(base).len];
            if (std.mem.eql(u8, n, "fileDirname")) return std.fs.path.dirname(file) orelse "/";
            if (std.mem.eql(u8, n, "fileExtname")) return std.fs.path.extension(base);
            if (std.mem.eql(u8, n, "relativeFile")) return rel;
            return std.fs.path.dirname(rel) orelse ".";
        }
        return null;
    }
};

/// `file` relative to `root` when inside it, else as it is; a root ending
/// in its separator (`/`, `C:\\`) too (#684 review).
fn relativeTo(file: []const u8, root: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, file, root) or file.len == root.len or root.len == 0) return file;
    if (std.fs.path.isSep(root[root.len - 1])) return file[root.len..];
    return if (std.fs.path.isSep(file[root.len])) file[root.len + 1 ..] else file;
}

/// `v` with each string filled in; keys and other values as they are.
fn fillValue(arena: std.mem.Allocator, v: std.json.Value, map: *const Map, root: ?[]const u8, extra: tool_path.Extra) error{ OutOfMemory, Unknown }!std.json.Value {
    return switch (v) {
        .string => |s| .{ .string = try tool_path.fillWith(arena, s, map, root, extra) },
        .array => |l| a: {
            var out: std.json.Array = .init(arena);
            try out.ensureTotalCapacity(l.items.len);
            for (l.items) |x| out.appendAssumeCapacity(try fillValue(arena, x, map, root, extra));
            break :a .{ .array = out };
        },
        .object => |o| o: {
            var out: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| try out.put(arena, e.key_ptr.*, try fillValue(arena, e.value_ptr.*, map, root, extra));
            break :o .{ .object = out };
        },
        else => v,
    };
}

fn strOf(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn has(list: []const []const u8, x: []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, l, x)) return true;
    return false;
}

/// One line of valid UTF-8 without control characters.
fn plain(s: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

/// A name from the file, cut to say in a line.
fn cut(s: []const u8) []const u8 {
    var n = @min(s.len, 60);
    while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

// --- tests

const testing = std.testing;

fn quiet() std.log.Level {
    const l = testing.log_level;
    testing.log_level = .err;
    return l;
}

test "launch.json (#325): configurations read in order, comments and trailing commas allowed, debugServer a port" {
    const l = quiet();
    defer testing.log_level = l;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(),
        \\{ "version": "0.2.0", // VS Code's
        \\  "configurations": [
        \\    { "name": "Run tests", "type": "lldb-dap", "request": "launch", "program": "${workspaceFolder}/t", },
        \\    { "name": "Attach", "type": "debugpy", "request": "attach", "debugServer": 5678, "preLaunchTask": "build" },
        \\  ] }
    );
    try testing.expectEqualStrings("", p.why);
    try testing.expectEqual(2, p.list.len);
    try testing.expectEqualStrings("Run tests", p.list[0].name);
    try testing.expectEqual(.launch, p.list[0].request);
    try testing.expectEqual(.folder, p.list[0].source);
    try testing.expect(p.list[0].port == null);
    try testing.expectEqual(.attach, p.list[1].request);
    try testing.expectEqual(5678, p.list[1].port.?);
}

test "launch.json (#325): not JSON refused with its place; not an object or configurations not a list refused whole; a bad item left out alone" {
    const l = quiet();
    defer testing.log_level = l;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const broken = try parse(a, "{\n  \"configurations\": [ }");
    try testing.expect(std.mem.startsWith(u8, broken.why, "launch.json, line 2"));
    try testing.expectEqualStrings("launch.json: not a JSON object", (try parse(a, "[]")).why);
    try testing.expectEqualStrings("launch.json: configurations: not a list", (try parse(a, "{\"configurations\": 3}")).why);
    try testing.expectEqual(0, (try parse(a, "{}")).list.len);
    const long: [max_name + 1]u8 = @splat('n');
    const opens: [config.max_settings_depth + 2]u8 = @splat('[');
    const closes: [config.max_settings_depth + 2]u8 = @splat(']');
    const text = try std.fmt.allocPrint(a,
        \\{{ "configurations": [
        \\  {{ "type": "x", "request": "launch" }},
        \\  {{ "name": "no type", "request": "launch" }},
        \\  {{ "name": "bad request", "type": "x", "request": "run" }},
        \\  {{ "name": "two\nlines", "type": "x", "request": "launch" }},
        \\  {{ "name": "{s}", "type": "x", "request": "launch" }},
        \\  {{ "name": "port 0", "type": "x", "request": "attach", "debugServer": 0 }},
        \\  {{ "name": "port big", "type": "x", "request": "attach", "debugServer": 70000 }},
        \\  {{ "name": "port text", "type": "x", "request": "attach", "debugServer": "1" }},
        \\  {{ "name": "Bad Type", "type": "Has Spaces", "request": "launch" }},
        \\  {{ "name": "deep", "type": "x", "request": "launch", "a": {s}1{s} }},
        \\  7,
        \\  {{ "name": "ok", "type": "x", "request": "launch" }} ] }}
    , .{ &long, &opens, &closes });
    const p = try parse(a, text);
    try testing.expectEqual(1, p.list.len);
    try testing.expectEqualStrings("ok", p.list[0].name);
    // More than max: the rest left out.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"configurations\":[");
    for (0..max_configurations + 5) |i| try many.print(a, "{s}{{\"name\":\"c{d}\",\"type\":\"x\",\"request\":\"launch\"}}", .{ if (i > 0) "," else "", i });
    try many.appendSlice(a, "]}");
    try testing.expectEqual(max_configurations, (try parse(a, many.items)).list.len);
}

test "launch.json (#325): every prefix and byte flip read without a fault" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = quiet();
    defer testing.log_level = l;
    const text =
        \\{ "configurations": [ { "name": "a", "type": "x", "request": "launch", "args": ["${file}", 1, true, null, {"k": "v"}], "debugServer": 9 } ] }
    ;
    for (0..text.len) |n| _ = try parse(arena.allocator(), text[0..n]);
    var buf: [text.len]u8 = text.*;
    for (0..buf.len) |i| {
        const was = buf[i];
        for ([_]u8{ 0, '"', '{', 0xff, '\\' }) |b| {
            buf[i] = b;
            _ = try parse(arena.allocator(), &buf);
        }
        buf[i] = was;
        _ = arena.reset(.retain_capacity);
    }
}

test "launch.json (#325): read from .swala; a link refused; none is null; past max_file refused unread" {
    const l = quiet();
    defer testing.log_level = l;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(testing.io, ".", &root_buf)];
    try testing.expect(try read(a, testing.io, root) == null);
    try tmp.dir.createDirPath(testing.io, ".swala");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".swala/launch.json", .data = "{\"configurations\":[{\"name\":\"a\",\"type\":\"x\",\"request\":\"launch\"}]}" });
    try testing.expectEqual(1, (try read(a, testing.io, root)).?.list.len);
    const big = try a.alloc(u8, max_file + 1);
    @memset(big, ' ');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".swala/launch.json", .data = big });
    try testing.expect(std.mem.indexOf(u8, (try read(a, testing.io, root)).?.why, "not read") != null);
    try tmp.dir.deleteFile(testing.io, ".swala/launch.json");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "elsewhere.json", .data = "{}" });
    try tmp.dir.symLink(testing.io, "../elsewhere.json", ".swala/launch.json", .{});
    try testing.expectEqualStrings(".swala/launch.json: a link; not read", (try read(a, testing.io, root)).?.why);
}

fn testPlugins(a: std.mem.Allocator) ![]const *const plugin.Plugin {
    const one = try a.create(plugin.Plugin);
    one.* = .{ .id = "alpha", .name = "A", .version = "1", .path = "/p/alpha", .source = .user, .debuggers = try a.dupe(plugin.Debugger, &.{.{
        .type = "lldb-dap",
        .languages = &.{"zig"},
        .command = &.{"lldb-dap"},
        .configurations = try a.dupe(std.json.Value, &.{try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"Debug the file\",\"request\":\"launch\",\"program\":\"${file}\"}", .{})}),
    }}) };
    const two = try a.create(plugin.Plugin);
    two.* = .{ .id = "beta", .name = "B", .version = "1", .path = "/p/beta", .source = .user, .debuggers = try a.dupe(plugin.Debugger, &.{.{
        .type = "lldb-dap",
        .languages = &.{"zig"},
        .command = &.{"/p/beta/bin/other"},
        .configurations = try a.dupe(std.json.Value, &.{try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"Run tests\",\"request\":\"launch\"}", .{})}),
    }}) };
    return try a.dupe(*const plugin.Plugin, &.{ one, two });
}

test "launch (#325): offered: the folder's, then plugins' defaults for the shown file's language, a name once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plugins = try testPlugins(a);
    const folder = (try parse(a, "{\"configurations\":[{\"name\":\"Run tests\",\"type\":\"lldb-dap\",\"request\":\"launch\"}]}")).list;
    const got = try offered(a, folder, plugins, "zig");
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(.folder, got[0].source);
    try testing.expectEqualStrings("Debug the file", got[1].name);
    try testing.expectEqual(.plugin, got[1].source);
    try testing.expectEqualStrings("alpha", got[1].plugin);
    try testing.expectEqualStrings("lldb-dap", got[1].type);
    try testing.expectEqual(1, (try offered(a, folder, plugins, "python")).len);
    try testing.expectEqual(1, (try offered(a, folder, plugins, null)).len);
}

test "launch (#325): resolve: the first plugin's debugger; strings filled in all the way down; refused in words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plugins = try testPlugins(a);
    var map = Map.init(a);
    try map.put("HOME", "/home/u");
    try map.put("DEBUG", "1");
    const text =
        \\{ "configurations": [
        \\  { "name": "Run", "type": "lldb-dap", "request": "launch", "program": "${fileDirname}/${fileBasenameNoExtension}",
        \\    "args": ["${relativeFile}", "${lineNumber}", 3, true], "env": { "D": "${env:DEBUG}", "W": "${workspaceFolderBasename}" }, "cwd": "${workspaceFolder}" },
        \\  { "name": "Pick", "type": "lldb-dap", "request": "attach", "processId": "${command:pickProcess}" },
        \\  { "name": "None", "type": "gdb", "request": "launch" },
        \\  { "name": "Listening", "type": "gdb", "request": "attach", "debugServer": 4711 },
        \\  { "name": "File", "type": "lldb-dap", "request": "launch", "program": "${file}" } ] }
    ;
    const list = (try parse(a, text)).list;
    const vars: Vars = .{ .root = "/w/proj", .file = "/w/proj/src/main.zig", .line = 12 };
    var why: []const u8 = "";
    const r = try resolve(a, list[0], plugins, &map, vars, true, &why);
    try testing.expectEqualStrings("lldb-dap", r.debugger.?.command[0]);
    try testing.expectEqualStrings("alpha", r.plugin);
    const args = r.arguments.object;
    try testing.expectEqualStrings("/w/proj/src/main", args.get("program").?.string);
    try testing.expectEqualStrings("src/main.zig", args.get("args").?.array.items[0].string);
    try testing.expectEqualStrings("12", args.get("args").?.array.items[1].string);
    try testing.expectEqual(3, args.get("args").?.array.items[2].integer);
    try testing.expectEqualStrings("1", args.get("env").?.object.get("D").?.string);
    try testing.expectEqualStrings("proj", args.get("env").?.object.get("W").?.string);
    try testing.expectEqualStrings("/w/proj", args.get("cwd").?.string);
    // What was read isn't changed.
    try testing.expectEqualStrings("${workspaceFolder}", list[0].body.object.get("cwd").?.string);

    try testing.expectError(error.Unsupported, resolve(a, list[1], plugins, &map, vars, true, &why));
    try testing.expectEqualStrings("${command:pickProcess} isn't a variable swala fills", why);
    try testing.expectError(error.NoDebugger, resolve(a, list[2], plugins, &map, vars, true, &why));
    try testing.expectEqualStrings("no debugger for \"gdb\": a plugin brings one", why);
    const listening = try resolve(a, list[3], plugins, &map, vars, true, &why);
    try testing.expect(listening.debugger == null);
    try testing.expectEqual(4711, listening.port.?);
    try testing.expectError(error.NeedsFile, resolve(a, list[4], plugins, &map, .{ .root = "/w/proj" }, true, &why));
    // Untrusted: the folder's refused, a plugin's default runs.
    try testing.expectError(error.Untrusted, resolve(a, list[0], plugins, &map, vars, false, &why));
    try testing.expect(std.mem.startsWith(u8, why, "it needs a trusted folder"));
    const defaults = try offered(a, &.{}, plugins, "zig");
    const d = try resolve(a, defaults[0], plugins, &map, vars, false, &why);
    try testing.expectEqualStrings("/w/proj/src/main.zig", d.arguments.object.get("program").?.string);
}

test "launch (#325): parse and resolve out of memory fail cleanly" {
    const l = quiet();
    defer testing.log_level = l;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const p = try parse(a, "{\"configurations\":[{\"name\":\"a\",\"type\":\"x\",\"request\":\"launch\",\"debugServer\":9,\"args\":[\"${file}\",{\"k\":\"${env:H}\"}]}]}");
            var map = Map.init(a);
            var why: []const u8 = "";
            _ = resolve(a, p.list[0], &.{}, &map, .{ .file = "/f" }, true, &why) catch |e| switch (e) {
                error.NoDebugger => {},
                else => |x| return x,
            };
        }
    }.run, .{});
}

test "fillArg (#571): one argument filled as launch.json's strings are, ${symbol} the runnable's; strict" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: Map = .init(a);
    try map.put("HOME", "/home/u");
    var why: []const u8 = "";
    const vars: Vars = .{ .root = "/w", .file = "/w/src/main.zig", .symbol = "main" };
    try std.testing.expectEqualStrings("/w/src/main.zig:main", try fillArg(a, "${file}:${symbol}", &map, vars, &why));
    try std.testing.expectEqualStrings("/w/src", try fillArg(a, "${fileDirname}", &map, vars, &why));
    try std.testing.expectError(error.Unsupported, fillArg(a, "${input:x}", &map, vars, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "input:x") != null);
    try std.testing.expectError(error.NeedsFile, fillArg(a, "${file}", &map, .{ .root = "/w" }, &why));
}

test "fillArg (#684 review): on Windows ${relativeFile} and ${relativeFileDirname} relative to the folder by `\\`" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var map: Map = .init(std.testing.allocator);
    defer map.deinit();
    var why: []const u8 = "";
    const vars: Vars = .{ .root = "C:\\work", .file = "C:\\work\\src\\main.py" };
    try std.testing.expectEqualStrings("src\\main.py", try fillArg(a, "${relativeFile}", &map, vars, &why));
    try std.testing.expectEqualStrings("src", try fillArg(a, "${relativeFileDirname}", &map, vars, &why));
    try std.testing.expectEqualStrings("C:\\workshop\\a.py", try fillArg(a, "${relativeFile}", &map, .{ .root = "C:\\work", .file = "C:\\workshop\\a.py" }, &why));
    try std.testing.expectEqualStrings("work\\a.py", try fillArg(a, "${relativeFile}", &map, .{ .root = "C:\\", .file = "C:\\work\\a.py" }, &why));
}

test "fillArg (#684 review): a folder open at the root: ${relativeFile} relative to it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var map: Map = .init(std.testing.allocator);
    defer map.deinit();
    var why: []const u8 = "";
    try std.testing.expectEqualStrings("w/a.zig", try fillArg(arena.allocator(), "${relativeFile}", &map, .{ .root = "/", .file = "/w/a.zig" }, &why));
}
