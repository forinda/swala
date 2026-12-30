// SPDX-License-Identifier: MIT

//! Which program a tool runs, and with what (#151; Zed's
//! `lsp.<server>.binary`, VS Code's `${…}` variables). One precedence:
//!
//! 1. `binary.path` in a trusted folder's settings, then the user's
//!    (config.zig's layers: the higher layer's `binary` wins);
//! 2. the program found on the merged environment's `PATH`
//!    (`env_probe.which`), unless `ignore_system_path`;
//! 3. a plugin's own copy (its `bin/`).
//!
//! A path given and wrong is said and not fallen back from
//! (`error.NotThere`); one found on `PATH` is taken.
// ponytail: "found" means an executable file, not a run of it (`--version`
// and its answer); a found program that fails to start is the server's
// restart and give-up path, not a fallback to the plugin's copy.

const std = @import("std");
const env_probe = @import("env_probe.zig");
const Map = std.process.Environ.Map;

/// How a server's program is chosen and run: config.zig's `Binary`, as
/// the server keeps it.
pub const Tool = struct {
    /// Variables over the merged environment; null unsets.
    env: []const env_probe.Var = &.{},
    /// argv[0] is `binary.path`: used as it is.
    explicit: bool = false,
    /// `PATH` isn't looked in.
    ignore_system_path: bool = false,
    /// argv[0] is a plugin's own copy: `PATH`'s wins over it.
    bundled: bool = false,
    /// The Node that runs a plugin's own copy (#259: `"runtime": "node"`):
    /// put before it when it's that copy that runs, not `PATH`'s program.
    node: ?[]const u8 = null,
    /// The Java that runs a plugin's own copy (#604: `"runtime": "java"`):
    /// argv[0] (the copy, `${runtime}` in the manifest) becomes it, and
    /// `${package}` the copy's unpacked folder (`<copy>.pkg`). `PATH` isn't
    /// looked in: a system wrapper of the same name takes other options.
    java: ?[]const u8 = null,
    /// The layer `binary` came from ("user", "folder"), or empty.
    from: []const u8 = "",
    /// Set when it starts: the program run, for the status bar.
    ran: [std.fs.max_path_bytes]u8 = undefined,
    ran_len: usize = 0,

    pub fn program(t: *const Tool) []const u8 {
        return t.ran[0..t.ran_len];
    }
};

/// `text` with `${env:NAME}` (from `map`, empty when unset),
/// `${workspaceFolder}` (`root`, empty without one) and `${userHome}`
/// (`HOME`) filled in; anything else kept as written.
pub fn fill(gpa: std.mem.Allocator, text: []const u8, map: *const Map, root: ?[]const u8) error{OutOfMemory}![]u8 {
    return fillWith(gpa, text, map, root, null) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unknown => unreachable, // not strict
    };
}

/// More variables for `fillWith` (#325: a launch configuration's
/// `${file}`, `${lineNumber}`…): `get` answers a name, null when it
/// isn't one. `strict`: a `${…}` no one knows is `error.Unknown`, its
/// name in `unknown`.
pub const Extra = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, name: []const u8) ?[]const u8,
    strict: bool = false,
    unknown: ?*[]const u8 = null,
};

/// `fill` with `extra`'s variables too. What a variable is filled in
/// with is never filled in again.
pub fn fillWith(gpa: std.mem.Allocator, text: []const u8, map: *const Map, root: ?[]const u8, extra: ?Extra) error{ OutOfMemory, Unknown }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "${")) if (std.mem.indexOfScalarPos(u8, text, i, '}')) |end| {
            const name = text[i + 2 .. end];
            const value: ?[]const u8 = if (std.mem.startsWith(u8, name, "env:"))
                map.get(name[4..]) orelse ""
            else if (std.mem.eql(u8, name, "workspaceFolder"))
                root orelse ""
            else if (std.mem.eql(u8, name, "userHome"))
                map.get("HOME") orelse ""
            else if (extra) |x|
                x.get(x.ctx, name)
            else
                null;
            if (value) |v| {
                try out.appendSlice(gpa, v);
                i = end + 1;
                continue;
            }
            if (extra) |x| if (x.strict) {
                if (x.unknown) |u| u.* = name;
                return error.Unknown;
            };
        };
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

pub const Error = error{
    /// `binary.path` isn't an executable file: said, no fallback.
    NotThere,
    /// Nothing to run: `PATH` not looked in and no path or copy.
    NotFound,
    OutOfMemory,
};

/// The environment and arguments to start `argv` (as set: `${…}` not
/// yet filled) with, `tool` saying how: `env` merged into `map`, the
/// program chosen by the precedence above. The arguments are in `a`.
pub fn resolve(a: std.mem.Allocator, io: std.Io, map: *Map, argv: []const []const u8, tool: *Tool, root: ?[]const u8) Error![]const []const u8 {
    for (tool.env) |v| if (v.value) |val| {
        const filled = try fill(a, val, map, root);
        try map.put(v.name, filled);
    } else {
        _ = map.orderedRemove(v.name);
    };
    const out = try a.alloc([]const u8, argv.len);
    // #604: `${package}`, the copy's unpacked folder, before the others
    // are filled in (a value of theirs holding the text stays as it is).
    const pkg: ?[]const u8 = if (tool.bundled and tool.java != null and argv.len > 0) try std.fmt.allocPrint(a, "{s}.pkg", .{argv[0]}) else null;
    for (argv, out, 0..) |arg, *o, i| o.* = try fill(a, if (pkg != null and i > 0) try std.mem.replaceOwned(u8, a, arg, "${package}", pkg.?) else arg, map, root);
    if (out.len == 0) return error.NotFound;
    const executable = struct {
        fn is(i: std.Io, path: []const u8) bool {
            const st = std.Io.Dir.cwd().statFile(i, path, .{}) catch return false;
            // Windows has no execute bit: a file is a program by its name.
            if (builtin.os.tag == .windows) return st.kind == .file;
            return st.kind == .file and st.permissions.toMode() & 0o111 != 0;
        }
    }.is;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (tool.explicit) {
        if (!executable(io, out[0])) return error.NotThere;
    } else if (tool.bundled and tool.java != null) {
        // #604: Java in the copy's place (`${package}` filled above).
        out[0] = tool.java.?;
    } else if (tool.bundled) {
        const found = if (tool.ignore_system_path) "" else env_probe.which(&buf, io, map, std.fs.path.basename(out[0]));
        if (std.fs.path.isAbsolute(found)) {
            out[0] = try a.dupe(u8, found);
        } else if (tool.node) |node| {
            // The plugin's own copy, a Node program: Node runs it.
            const with = try a.alloc([]const u8, out.len + 1);
            with[0] = node;
            @memcpy(with[1..], out);
            const n = @min(node.len, tool.ran.len);
            @memcpy(tool.ran[0..n], node[0..n]);
            tool.ran_len = n;
            return with;
        }
    } else if (tool.ignore_system_path) {
        if (std.mem.indexOfScalar(u8, out[0], '/') == null) return error.NotFound;
    } else {
        const found = env_probe.which(&buf, io, map, out[0]);
        if (found.ptr != out[0].ptr) {
            out[0] = try a.dupe(u8, found);
        } else if (std.mem.indexOfScalar(u8, out[0], '/') == null) {
            // Not on PATH: said now, not by a fork whose exec fails
            // (std's spawn leaves that child a zombie).
            return error.NotFound;
        }
    }
    const n = @min(out[0].len, tool.ran.len);
    @memcpy(tool.ran[0..n], out[0][0..n]);
    tool.ran_len = n;
    return out;
}

const testing = std.testing;
const builtin = @import("builtin");

test "tool paths: ${env:X}, ${workspaceFolder} and ${userHome} filled in; others kept" {
    var m: Map = .init(testing.allocator);
    defer m.deinit();
    try m.put("HOME", "/home/u");
    try m.put("SDK", "/opt/sdk");
    const got = try fill(testing.allocator, "${env:SDK}/bin:${workspaceFolder}/x:${userHome}/y:${env:NONE}|${other}|${", &m, "/p");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("/opt/sdk/bin:/p/x:/home/u/y:|${other}|${", got);
    const none = try fill(testing.allocator, "${workspaceFolder}/a", &m, null);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("/a", none);
}

const Rig = struct {
    tmp: testing.TmpDir,
    dir_buf: [std.fs.max_path_bytes]u8 = undefined,
    dir: []const u8 = "",
    path_buf: [std.fs.max_path_bytes * 2]u8 = undefined,
    map: Map,
    arena: std.heap.ArenaAllocator,

    fn init(r: *Rig) !void {
        r.* = .{ .tmp = testing.tmpDir(.{}), .map = .init(testing.allocator), .arena = .init(testing.allocator) };
        for ([_][]const u8{ "sys", "plugin", "sdk" }) |d| {
            try r.tmp.dir.createDirPath(testing.io, d);
            var b: [32]u8 = undefined;
            const p = try std.fmt.bufPrint(&b, "{s}/ls", .{d});
            try r.tmp.dir.writeFile(testing.io, .{ .sub_path = p, .data = "#!/bin/sh\n" });
            try r.tmp.dir.setFilePermissions(testing.io, p, .executable_file, .{});
        }
        r.dir = r.dir_buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &r.dir_buf)];
        try r.map.put("PATH", try std.fmt.bufPrint(&r.path_buf, "/nope:{s}/sys", .{r.dir}));
        try r.map.put("SDK", r.dir);
    }

    fn deinit(r: *Rig) void {
        r.arena.deinit();
        r.map.deinit();
        r.tmp.cleanup();
    }

    fn run(r: *Rig, argv: []const []const u8, tool: *Tool) Error![]const u8 {
        return (try resolve(r.arena.allocator(), testing.io, &r.map, argv, tool, r.dir))[0];
    }
};

test "tool paths: each wins over the next: a path given, PATH, a plugin's own copy" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // A path given: used as given, filled in.
    var given: Tool = .{ .explicit = true };
    try testing.expect(std.mem.endsWith(u8, try r.run(&.{"${env:SDK}/sdk/ls"}, &given), "/sdk/ls"));
    try testing.expectEqualStrings(given.program(), try r.run(&.{"${workspaceFolder}/sdk/ls"}, &given));
    // Wrong: said, not fallen back from to PATH's.
    try testing.expectError(error.NotThere, r.run(&.{"${env:SDK}/sdk/missing"}, &given));
    // A name: PATH's.
    var plain: Tool = .{};
    try testing.expect(std.mem.endsWith(u8, try r.run(&.{ "ls", "--stdio" }, &plain), "/sys/ls"));
    // A plugin's copy: PATH's wins; without it, or PATH not looked in,
    // the copy.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const copy = try std.fmt.bufPrint(&buf, "{s}/plugin/ls", .{r.dir});
    var bundled: Tool = .{ .bundled = true };
    try testing.expect(std.mem.endsWith(u8, try r.run(&.{copy}, &bundled), "/sys/ls"));
    var own: Tool = .{ .bundled = true, .ignore_system_path = true };
    try testing.expectEqualStrings(copy, try r.run(&.{copy}, &own));
    try r.map.put("PATH", "/nope");
    try testing.expectEqualStrings(copy, try r.run(&.{copy}, &bundled));
    // PATH not looked in, no path, no copy: nothing to run.
    var nothing: Tool = .{ .ignore_system_path = true };
    try testing.expectError(error.NotFound, r.run(&.{"ls"}, &nothing));
    // A name PATH doesn't have: not found here, so nothing is forked
    // (std's spawn leaves the child of a failed exec unreaped).
    try r.map.put("PATH", "/nope");
    var missing: Tool = .{};
    try testing.expectError(error.NotFound, r.run(&.{ "vscode-html-language-server", "--stdio" }, &missing));
}

test "tool paths: its variables over the merged environment, filled in; null unsets" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.map.put("GONE", "x");
    var t: Tool = .{ .env = &.{ .{ .name = "RA_LOG", .value = "${workspaceFolder}/log" }, .{ .name = "GONE", .value = null } } };
    const args = try resolve(r.arena.allocator(), testing.io, &r.map, &.{ "ls", "--dir=${workspaceFolder}" }, &t, "/p");
    try testing.expectEqualStrings("/p/log", r.map.get("RA_LOG").?);
    try testing.expectEqual(null, r.map.get("GONE"));
    try testing.expectEqualStrings("--dir=/p", args[1]);
}

test "tool paths (#259): a plugin's own copy with a Node runtime is run by that Node; PATH's program as it is" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "path");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var m: Map = .init(testing.allocator);
    defer m.deinit();
    try m.put("PATH", try std.fmt.allocPrint(a, "{s}/path", .{root}));
    var tool: Tool = .{ .bundled = true, .node = "/rt/bin/node" };
    const got = try resolve(a, testing.io, &m, &.{ "/p/bin/tsls", "--stdio" }, &tool, null);
    try testing.expectEqual(3, got.len);
    try testing.expectEqualStrings("/rt/bin/node", got[0]);
    try testing.expectEqualStrings("/p/bin/tsls", got[1]);
    try testing.expectEqualStrings("/rt/bin/node", tool.program());
    // On PATH: that program, no Node put before it.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "path/tsls", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    const on_path = try resolve(a, testing.io, &m, &.{ "/p/bin/tsls", "--stdio" }, &tool, null);
    try testing.expectEqual(2, on_path.len);
    try testing.expect(std.mem.endsWith(u8, on_path[0], "/path/tsls"));
}

test "resolve (#604): a Java server's copy run by the Java given: argv[0] replaced, ${package} its folder, PATH's program of its name not used" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "path");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "path/jdtls", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var m: Map = .init(testing.allocator);
    defer m.deinit();
    try m.put("PATH", try std.fmt.allocPrint(a, "{s}/path", .{root}));
    var tool: Tool = .{ .bundled = true, .java = "/rt/java/bin/java" };
    const got = try resolve(a, testing.io, &m, &.{ "/h/1/jdtls", "-Xmx1G", "-jar", "${package}/plugins/launcher.jar", "-configuration", "${package}/config_linux" }, &tool, null);
    try testing.expectEqual(6, got.len);
    try testing.expectEqualStrings("/rt/java/bin/java", got[0]);
    try testing.expectEqualStrings("-Xmx1G", got[1]);
    try testing.expectEqualStrings("/h/1/jdtls.pkg/plugins/launcher.jar", got[3]);
    try testing.expectEqualStrings("/h/1/jdtls.pkg/config_linux", got[5]);
    try testing.expectEqualStrings("/rt/java/bin/java", tool.program());
}

test "fillWith (#325): extra variables filled; one no one knows refused when strict, kept otherwise; a value never filled again" {
    const a = std.testing.allocator;
    var map = Map.init(a);
    defer map.deinit();
    try map.put("HOME", "/home/u");
    const X = struct {
        fn get(_: *const anyopaque, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "file")) return "/p/${env:HOME}.py";
            return null;
        }
    };
    const extra: Extra = .{ .ctx = &map, .get = X.get };
    const got = try fillWith(a, "${file} in ${workspaceFolder} at ${userHome}", &map, "/p", extra);
    defer a.free(got);
    try std.testing.expectEqualStrings("/p/${env:HOME}.py in /p at /home/u", got);
    const kept = try fillWith(a, "${input:x}", &map, null, extra);
    defer a.free(kept);
    try std.testing.expectEqualStrings("${input:x}", kept);
    var unknown: []const u8 = "";
    var strict = extra;
    strict.strict = true;
    strict.unknown = &unknown;
    try std.testing.expectError(error.Unknown, fillWith(a, "a ${command:pickProcess} b", &map, null, strict));
    try std.testing.expectEqualStrings("command:pickProcess", unknown);
}
