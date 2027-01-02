// SPDX-License-Identifier: MIT

//! The environment programs start with (#150). Started from the desktop,
//! swala didn't come through the user's shell, so what its rc files set
//! (PATH additions from rustup, nvm, mise, direnv…) isn't in its own
//! environment. As VS Code and Zed do, swala asks the login shell:
//!
//!     $SHELL -l -i -c 'printf __SWALA_ENV__; env -0'
//!
//! with `SWALA_RESOLVING_ENVIRONMENT=1` set (an rc file can skip heavy
//! setup), on a thread of its own, given up after `timeout_ms`. What
//! follows the marker is the environment, NUL-separated (rc files'
//! output before it is skipped). Once for the app in `$HOME`, and once
//! per trusted project in its folder (`Env.forProject`), so direnv,
//! mise and asdf apply per project.
//!
//! Merged, later winning: swala's own environment < the login shell's <
//! the project's < the `env` setting (`config.zig`: the user's, then a
//! trusted folder's). A swala started from a terminal keeps its own
//! environment: it came through the shell already.
// ponytail: POSIX shells only (`-l -i -c` and `env -0`); fish and nu
// take the same flags, csh doesn't. A second launch handing off to the
// running one doesn't pass its environment yet: zui's single instance
// sends it from 0.6 (`Ui.send_environment`).

const std = @import("std");
const builtin = @import("builtin");
const Map = std.process.Environ.Map;
const log = std.log.scoped(.swala);

/// What the shell writes before the environment.
pub const marker = "__SWALA_ENV__";
/// The command the shell runs.
pub const command = "printf '%s' " ++ marker ++ "; env -0";
/// Given up after this long: the shell is killed.
pub const timeout_ms = 10_000;
/// Said in the window after this long (`Probe.slow`).
pub const slow_ms = 3_000;
/// Most bytes of output read.
pub const max_output = 1 << 20;

/// Variables of the shell's own, not passed on.
const skipped = [_][]const u8{ "SHLVL", "PWD", "OLDPWD", "_", "SWALA_RESOLVING_ENVIRONMENT" };

/// The environment after `marker` in `out`: `KEY=value` entries ended by
/// NULs. Null when the marker isn't there.
pub fn parse(gpa: std.mem.Allocator, out: []const u8) error{OutOfMemory}!?Map {
    const at = std.mem.indexOf(u8, out, marker) orelse return null;
    var map: Map = .init(gpa);
    errdefer map.deinit();
    var it = std.mem.splitScalar(u8, out[at + marker.len ..], 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        if (key.len == 0 or std.mem.indexOfScalar(u8, key, '\n') != null) continue;
        for (skipped) |s| {
            if (std.mem.eql(u8, s, key)) break;
        } else try map.put(key, entry[eq + 1 ..]);
    }
    return map;
}

/// One run of the shell, on a thread of its own.
pub const Probe = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: [5][]const u8,
    shell: []u8,
    cwd: []u8,
    /// The environment the shell starts with.
    base: Map,
    timeout_ms: u64,
    started_ms: i64,
    wake: ?Wake,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    /// Once `done`: the environment, or why there's none.
    result: Error!Map = error.Failed,

    pub const Wake = struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void };
    pub const Error = error{ OutOfMemory, Timeout, Failed };

    /// Runs `shell` in `cwd` with `base` (copied) and
    /// `SWALA_RESOLVING_ENVIRONMENT=1`; `wake` is called when it's done.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, shell: []const u8, cwd: []const u8, base: *const Map, timeout: u64, now_ms: i64, wake: ?Wake) !*Probe {
        const p = try gpa.create(Probe);
        errdefer gpa.destroy(p);
        const own_shell = try gpa.dupe(u8, shell);
        errdefer gpa.free(own_shell);
        const own_cwd = try gpa.dupe(u8, cwd);
        errdefer gpa.free(own_cwd);
        var env = try base.clone(gpa);
        errdefer env.deinit();
        try env.put("SWALA_RESOLVING_ENVIRONMENT", "1");
        p.* = .{ .gpa = gpa, .io = io, .argv = .{ own_shell, "-l", "-i", "-c", command }, .shell = own_shell, .cwd = own_cwd, .base = env, .timeout_ms = timeout, .started_ms = now_ms, .wake = wake };
        p.thread = try std.Thread.spawn(.{}, run, .{p});
        return p;
    }

    fn run(p: *Probe) void {
        p.result = p.read();
        p.done.store(true, .release);
        if (p.wake) |w| w.call(w.ctx);
    }

    fn read(p: *Probe) Error!Map {
        // One deadline for the whole run: output that keeps coming
        // doesn't put it off, and once the output ends the shell is
        // killed, not waited for (an rc file that closes its output and
        // hangs).
        const deadline: std.Io.Timeout = .{ .deadline = .fromNow(p.io, .{ .raw = .fromMilliseconds(@intCast(p.timeout_ms)), .clock = .awake }) };
        var child = std.process.spawn(p.io, .{
            .argv = &p.argv,
            .cwd = .{ .path = p.cwd },
            .environ_map = &p.base,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |e| {
            log.info("{s}: the environment not read: {t}", .{ p.shell, e });
            return error.Failed;
        };
        defer child.kill(p.io);
        var streams_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
        var multi: std.Io.File.MultiReader = undefined;
        multi.init(p.gpa, p.io, streams_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer multi.deinit();
        while (multi.fill(1024, deadline)) |_| {
            if (multi.reader(0).buffered().len > max_output or multi.reader(1).buffered().len > max_output) {
                log.info("{s}: past {d} bytes of output", .{ p.shell, max_output });
                return error.Failed;
            }
        } else |e| switch (e) {
            error.EndOfStream => {},
            error.Timeout => return error.Timeout,
            else => {
                log.info("{s}: the environment not read: {t}", .{ p.shell, e });
                return error.Failed;
            },
        }
        multi.checkAnyError() catch |e| {
            log.info("{s}: its output not read: {t}", .{ p.shell, e });
            return error.Failed;
        };
        return try parse(p.gpa, multi.reader(0).buffered()) orelse {
            log.info("{s}: no environment in its output", .{p.shell});
            return error.Failed;
        };
    }

    pub fn finished(p: *const Probe) bool {
        return p.done.load(.acquire);
    }

    /// Running past `slow_ms`.
    pub fn slow(p: *const Probe, now_ms: i64) bool {
        return !p.finished() and now_ms - p.started_ms >= slow_ms;
    }

    /// Waits for the thread (done already, or `timeout_ms` at most) and
    /// frees the probe; the result is the caller's.
    pub fn finish(p: *Probe) Error!Map {
        p.thread.join();
        const r = p.result;
        p.base.deinit();
        p.gpa.free(p.shell);
        p.gpa.free(p.cwd);
        p.gpa.destroy(p);
        return r;
    }
};

/// The environments programs start with: swala's own, the login shell's
/// once read, each project's.
pub const Env = struct {
    gpa: std.mem.Allocator,
    /// swala's own environment (`main`'s).
    process: Map,
    /// The login shell's, once read; null before or when it couldn't be.
    login: ?Map = null,
    /// Each trusted project's, by its folder.
    projects: std.StringArrayHashMapUnmanaged(Map) = .empty,

    pub fn deinit(e: *Env) void {
        e.process.deinit();
        if (e.login) |*m| m.deinit();
        for (e.projects.keys(), e.projects.values()) |k, *m| {
            e.gpa.free(k);
            m.deinit();
        }
        e.projects.deinit(e.gpa);
    }

    /// Forgets `root`'s environment (its trust taken back).
    pub fn removeProject(e: *Env, root: []const u8) void {
        const kv = e.projects.fetchSwapRemove(root) orelse return;
        e.gpa.free(kv.key);
        var m = kv.value;
        m.deinit();
    }

    /// Keeps `project`'s environment (taking `map`).
    pub fn putProject(e: *Env, root: []const u8, map: Map) error{OutOfMemory}!void {
        var m = map;
        errdefer m.deinit();
        const got = try e.projects.getOrPut(e.gpa, root);
        if (got.found_existing) {
            got.value_ptr.deinit();
        } else got.key_ptr.* = e.gpa.dupe(u8, root) catch |err| {
            _ = e.projects.swapRemove(root);
            return err;
        };
        got.value_ptr.* = m;
    }

    /// The environment for a program run in `root`: swala's own, the
    /// login shell's, `root`'s, then `vars` (the `env` setting: a null
    /// value unsets). The caller owns it.
    pub fn merged(e: *const Env, gpa: std.mem.Allocator, root: ?[]const u8, vars: []const Var) error{OutOfMemory}!Map {
        var out = try e.process.clone(gpa);
        errdefer out.deinit();
        if (e.login) |*m| try out.putAll(m);
        if (root) |r| if (e.projects.getPtr(r)) |m| try out.putAll(m);
        for (vars) |v| if (v.value) |val| try out.put(v.name, val) else {
            _ = out.orderedRemove(v.name);
        };
        return out;
    }
};

/// One variable of the `env` setting: a null value unsets it.
pub const Var = struct { name: []const u8, value: ?[]const u8 };

/// `name` found in `map`'s PATH: an absolute path to run, or `name` as
/// it is when it has a slash or isn't found (the spawn then says). On
/// Windows PATH's entries are split by `;` and a name without an
/// extension is looked for with each of `PATHEXT`'s (#669), as cmd.exe
/// does; one with an extension as it is; a drive's folders only, never
/// a share's (#698 review).
pub fn which(buf: []u8, io: std.Io, map: *const Map, name: []const u8) []const u8 {
    const windows = builtin.os.tag == .windows;
    if (std.mem.indexOfScalar(u8, name, '/') != null or (windows and std.mem.indexOfScalar(u8, name, '\\') != null)) return name;
    const path = map.get("PATH") orelse return name;
    const exts = if (!windows) "" else if (std.fs.path.extension(name).len > 0) "" else map.get("PATHEXT") orelse ".COM;.EXE;.BAT;.CMD";
    var it = std.mem.splitScalar(u8, path, if (windows) ';' else ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        // On Windows a drive's folder only: looking in a share sends the
        // user's credentials to its host (#698 review).
        if (windows and !@import("dap/Client.zig").localAllTheWay(io, dir)) continue;
        var ext_it = std.mem.splitScalar(u8, exts, ';');
        while (ext_it.next()) |ext| {
            if (windows and exts.len > 0 and ext.len == 0) continue;
            const full = std.fmt.bufPrint(buf, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, ext }) catch continue;
            // Nor the program a link to one (#702 review).
            if (windows and !@import("dap/Client.zig").localAllTheWay(io, full)) continue;
            const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
            if (st.kind != .file) continue;
            if (comptime !std.Io.File.Permissions.has_executable_bit) return full;
            // One this user may run, as a shell's search does: an execute bit
            // for others alone doesn't do (#353 review).
            std.Io.Dir.cwd().access(io, full, .{ .execute = true }) catch continue;
            return full;
        }
    }
    return name;
}

/// Whether to ask the login shell at all: not when swala came from a
/// terminal (its environment is the shell's already), nor inside a
/// probe (an rc file starting swala), nor off Linux and macOS.
pub fn wanted(io: std.Io, env: *const Map) bool {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
    if (env.get("SWALA_RESOLVING_ENVIRONMENT") != null) return false;
    if (env.get("SHELL") == null) return false;
    return !(std.Io.File.stdin().isTty(io) catch false);
}

/// The shell to ask in each trusted project, from a terminal too
/// (direnv, mise and asdf set things per folder); null where there's
/// none to ask.
pub fn projectShell(env: *const Map) ?[]const u8 {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
    if (env.get("SWALA_RESOLVING_ENVIRONMENT") != null) return null;
    return env.get("SHELL");
}

const testing = std.testing;

test "env: the environment after the marker, NUL-separated; the shell's own variables and rc noise left out" {
    var m = (try parse(testing.allocator, "Welcome!\nnoise=1\n" ++ marker ++ "PATH=/opt/x:/usr/bin\x00MULTI=a\nb\x00SHLVL=2\x00=bad\x00junk\x00EMPTY=\x00")).?;
    defer m.deinit();
    try testing.expectEqualStrings("/opt/x:/usr/bin", m.get("PATH").?);
    try testing.expectEqualStrings("a\nb", m.get("MULTI").?);
    try testing.expectEqualStrings("", m.get("EMPTY").?);
    try testing.expectEqual(null, m.get("SHLVL"));
    try testing.expectEqual(null, m.get("noise"));
    try testing.expectEqual(3, m.count());
    try testing.expectEqual(null, try parse(testing.allocator, "no marker here"));
}

test "env: merged later winning: own < login shell's < the project's < the setting (null unsets)" {
    var e: Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer e.deinit();
    try e.process.put("PATH", "/usr/bin");
    try e.process.put("HOME", "/home/u");
    try e.process.put("GONE", "x");
    e.login = .init(testing.allocator);
    try e.login.?.put("PATH", "/home/u/.cargo/bin:/usr/bin");
    var proj: Map = .init(testing.allocator);
    try proj.put("PATH", "/p/.venv/bin:/home/u/.cargo/bin:/usr/bin");
    try e.putProject("/p", proj);
    var m = try e.merged(testing.allocator, "/p", &.{ .{ .name = "RUST_LOG", .value = "debug" }, .{ .name = "GONE", .value = null } });
    defer m.deinit();
    try testing.expectEqualStrings("/p/.venv/bin:/home/u/.cargo/bin:/usr/bin", m.get("PATH").?);
    try testing.expectEqualStrings("/home/u", m.get("HOME").?);
    try testing.expectEqualStrings("debug", m.get("RUST_LOG").?);
    try testing.expectEqual(null, m.get("GONE"));
    var other = try e.merged(testing.allocator, "/q", &.{});
    defer other.deinit();
    try testing.expectEqualStrings("/home/u/.cargo/bin:/usr/bin", other.get("PATH").?);
}

/// A fake login shell in `dir`: `body` runs, then the command it's given.
fn fakeShell(dir: std.Io.Dir, name: []const u8, body: []const u8) !void {
    var buf: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "#!/bin/sh\n{s}\nexec /bin/sh -c \"$4\"\n", .{body});
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
    try dir.setFilePermissions(testing.io, name, .executable_file, .{});
}

fn probeWith(tmp: *testing.TmpDir, name: []const u8, timeout: u64) Probe.Error!Map {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0 .. tmp.dir.realPathFile(testing.io, ".", &buf) catch unreachable];
    var shell_buf: [std.fs.max_path_bytes]u8 = undefined;
    const shell = std.fmt.bufPrint(&shell_buf, "{s}/{s}", .{ dir, name }) catch unreachable;
    var base: Map = .init(testing.allocator);
    defer base.deinit();
    try base.put("PATH", "/usr/bin:/bin");
    const p = Probe.start(testing.allocator, testing.io, shell, dir, &base, timeout, 0, null) catch return error.Failed;
    return p.finish();
}

test "env: a fake login shell's environment read, in the folder given, knowing it's a probe" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fakeShell(tmp.dir, "sh-rc", "echo rc noise\nexport FROM_RC=yes\nexport PROBED=\"$SWALA_RESOLVING_ENVIRONMENT\"\nexport WHERE=\"$(pwd)\"");
    var m = try probeWith(&tmp, "sh-rc", timeout_ms);
    defer m.deinit();
    try testing.expectEqualStrings("yes", m.get("FROM_RC").?);
    try testing.expectEqualStrings("1", m.get("PROBED").?);
    try testing.expect(std.mem.endsWith(u8, m.get("WHERE").?, tmp.sub_path[0..]));
    try testing.expectEqual(null, m.get("SWALA_RESOLVING_ENVIRONMENT"));
}

test "env: a shell that hangs is given up on; one that fails or writes no environment gives none" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fakeShell(tmp.dir, "sh-slow", "sleep 5");
    try testing.expectError(error.Timeout, probeWith(&tmp, "sh-slow", 200));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sh-fail", .data = "#!/bin/sh\necho broken rc\nexit 1\n" });
    try tmp.dir.setFilePermissions(testing.io, "sh-fail", .executable_file, .{});
    try testing.expectError(error.Failed, probeWith(&tmp, "sh-fail", timeout_ms));
    try testing.expectError(error.Failed, probeWith(&tmp, "no-such-shell", timeout_ms));
}

test "env (#182): the timeout is the whole run's: a shell that closes its output and hangs, or keeps writing, is given up on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t0 = std.Io.Clock.awake.now(testing.io).nanoseconds;
    try fakeShell(tmp.dir, "sh-closed", "exec >&- 2>&-\nsleep 4");
    try testing.expectError(error.Failed, probeWith(&tmp, "sh-closed", 300));
    try fakeShell(tmp.dir, "sh-chatty", "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do echo x; sleep 0.1; done");
    try testing.expectError(error.Timeout, probeWith(&tmp, "sh-chatty", 300));
    // Both given up on at their timeout, not when they'd have ended.
    const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds - t0, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 2000);
}

test "env: which finds a program on the merged PATH" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/tool", .data = "#!/bin/sh\n" });
    try tmp.dir.setFilePermissions(testing.io, "bin/tool", .executable_file, .{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/plain", .data = "x" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(testing.io, "bin", &buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var m: Map = .init(testing.allocator);
    defer m.deinit();
    try m.put("PATH", try std.fmt.bufPrint(&path_buf, "relative:/nope:{s}", .{dir}));
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, which(&out, testing.io, &m, "tool"), "/bin/tool"));
    try testing.expectEqualStrings("plain", which(&out, testing.io, &m, "plain"));
    try testing.expectEqualStrings("./x", which(&out, testing.io, &m, "./x"));
}

test "which on Windows (#669): PATH by ';', PATHEXT's extensions, relative entries skipped" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a");
    try tmp.dir.createDirPath(testing.io, "b");
    // An extensionless copy (npm leaves a sh script beside its .cmd) is
    // not what runs; the .cmd is.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/fmt", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/fmt.cmd", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b/lint.exe", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "planted.exe", .data = "" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testing.allocator.dupe(u8, buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)]);
    defer testing.allocator.free(root);
    var map: Map = .init(testing.allocator);
    defer map.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, ".;;{s}\\a;{s}\\b", .{ root, root });
    defer testing.allocator.free(path);
    try map.put("Path", path);
    try map.put("PATHEXT", ".COM;.EXE;.BAT;.CMD");
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(std.ascii.endsWithIgnoreCase(which(&out, testing.io, &map, "fmt"), "\\a\\fmt.cmd"));
    try testing.expect(std.ascii.endsWithIgnoreCase(which(&out, testing.io, &map, "lint"), "\\b\\lint.exe"));
    try testing.expect(std.ascii.endsWithIgnoreCase(which(&out, testing.io, &map, "lint.exe"), "\\b\\lint.exe"));
    // In the folder open ("." on PATH) only: not found, the name back.
    try testing.expectEqualStrings("planted", which(&out, testing.io, &map, "planted"));
    // A path is taken as it is.
    try testing.expectEqualStrings("C:\\x\\fmt", which(&out, testing.io, &map, "C:\\x\\fmt"));
}

test "which on Windows (#698 review): a share on PATH is never looked in" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tool.exe", .data = "" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    // The same folder through this machine's own admin share: reaching a
    // share sends the user's credentials to its host.
    const share = try std.fmt.allocPrint(testing.allocator, "\\\\localhost\\{c}$\\{s}", .{ root[0], root[3..] });
    defer testing.allocator.free(share);
    var map: Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("PATH", share);
    // Only a test when the share answers: else nothing would be found
    // there anyway (#698 review).
    const there = try std.fmt.allocPrint(testing.allocator, "{s}\\tool.exe", .{share});
    defer testing.allocator.free(there);
    _ = std.Io.Dir.cwd().statFile(testing.io, there, .{}) catch return error.SkipZigTest;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("tool", which(&out, testing.io, &map, "tool"));
    // A local folder that's a link to it, or a program that is (#702
    // review): passed over too; a local one found.
    try tmp.dir.createDirPath(testing.io, "bin");
    tmp.dir.symLink(testing.io, share, "far", .{ .is_directory = true }) catch return error.SkipZigTest;
    const there_file = try std.fmt.allocPrint(testing.allocator, "{s}\\tool.exe", .{share});
    defer testing.allocator.free(there_file);
    try tmp.dir.symLink(testing.io, there_file, "bin/tool.exe", .{});
    const far = try std.fmt.allocPrint(testing.allocator, "{s}\\far;{s}\\bin", .{ root, root });
    defer testing.allocator.free(far);
    try map.put("PATH", far);
    try testing.expectEqualStrings("tool", which(&out, testing.io, &map, "tool"));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/ok.exe", .data = "" });
    try testing.expect(std.ascii.endsWithIgnoreCase(which(&out, testing.io, &map, "ok"), "\\bin\\ok.exe"));
}
