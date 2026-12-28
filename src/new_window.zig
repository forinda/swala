// SPDX-License-Identifier: MIT
//! Another swala window (#552): this program started again as a process
//! of its own, `--new-window` and an optional folder after `--`, in
//! swala's own environment less what belongs to this process alone (the
//! launcher's activation token, already used by this window; git's
//! variables for the repository a `--wait` swala was started in).
//!
//! The token: https://wayland.app/protocols/xdg-activation-v1 (a token
//! is used once). git's list: `local_repo_env` in git's `environment.c`.

// ponytail: a process per window: fonts, plugins and language servers
// are loaded twice; story 3 of #551 opens windows in-process.
// ponytail: Linux only (zui opens windows on Wayland and X11 only);
// elsewhere `std.process.executablePath` and that system's spawn.

const std = @import("std");
const builtin = @import("builtin");
const ssh = @import("git/ssh.zig");

/// Why a window couldn't start.
pub const Error = error{ OutOfMemory, Unsupported, SpawnFailed };

/// Whether this system can start a window (zui opens windows on Linux's
/// Wayland and X11 only).
pub const supported = builtin.os.tag == .linux;

/// The program and its arguments: `/proc/self/exe --new-window`, and
/// `-- <folder>` with one (a name starting with `-` stays a name). In an
/// AppImage (`appimage`, its `$APPIMAGE` when absolute) the AppImage
/// itself: `/proc/self/exe` is inside the first window's mount, gone
/// when it closes.
pub fn argv(arena: std.mem.Allocator, appimage: ?[]const u8, folder: ?[]const u8) error{OutOfMemory}![]const []const u8 {
    const exe = if (appimage) |a| (if (std.fs.path.isAbsolute(a)) try arena.dupe(u8, a) else "/proc/self/exe") else "/proc/self/exe";
    const f = folder orelse return arena.dupe([]const u8, &.{ exe, "--new-window" });
    return arena.dupe([]const u8, &.{ exe, "--new-window", "--", try arena.dupe(u8, f) });
}

/// What isn't passed on: the activation token (spent by this window)
/// and git's repository variables.
const dropped = [_][]const u8{ "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID" } ++ ssh.Conn.local_repo_env;

/// A copy of `process` less `dropped`; the caller deinits it.
pub fn environ(gpa: std.mem.Allocator, process: *const std.process.Environ.Map) error{OutOfMemory}!std.process.Environ.Map {
    var m = try process.clone(gpa);
    for (dropped) |k| _ = m.swapRemove(k);
    return m;
}

/// How a window is started: `Spawner`'s, or a test's.
/// A window asked for, waiting for zui's launch token (z-ui#1040) so it
/// comes to the front: its arguments and environment in an arena of its
/// own; started when the token comes, none can be made, or after
/// `token_ms`.
pub const Waiting = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,
    env: std.process.Environ.Map,
    /// The token asked for (`Frame.launchToken`), once asked.
    request: ?u32 = null,
    asked_ms: i64 = 0,
};

/// How long a start waits for its token before going without.
pub const token_ms = 1000;

/// Starts waiting at once; more start without a token.
pub const max_waiting = 4;

pub const Launcher = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, argv: []const []const u8, env: *const std.process.Environ.Map) Error!void,

    /// Starts one.
    pub fn start(l: Launcher, args: []const []const u8, env: *const std.process.Environ.Map) Error!void {
        return l.call(l.ctx, args, env);
    }
};

/// The real launcher: the program spawned in a process group of its own
/// (a Ctrl+C or hangup in this swala's terminal doesn't reach it), its
/// stdio /dev/null (a background group writing to the terminal can be
/// stopped, a caller's pipe would stay open; logs go to `SWALA_LOG_FILE`);
/// its pid reaped once it ends (`reap`, each frame).
// ponytail: polled each frame; a pidfd watched in zui's `Sources` would
// reap it at once.
pub const Spawner = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    pids: std.ArrayList(std.os.linux.pid_t) = .empty,

    /// The launcher calling `spawn`.
    pub fn launcher(s: *Spawner) Launcher {
        return .{ .ctx = s, .call = call };
    }

    fn call(ctx: *anyopaque, args: []const []const u8, env: *const std.process.Environ.Map) Error!void {
        const s: *Spawner = @ptrCast(@alignCast(ctx));
        if (!supported) return error.Unsupported;
        try s.pids.ensureUnusedCapacity(s.gpa, 1);
        const child = std.process.spawn(s.io, .{ .argv = args, .environ_map = env, .pgid = 0, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return error.SpawnFailed;
        if (child.id) |pid| s.pids.appendAssumeCapacity(pid);
    }

    /// The windows that ended, reaped.
    pub fn reap(s: *Spawner) void {
        if (!supported) return;
        var kept: usize = 0;
        for (s.pids.items) |pid| {
            var status: i32 = 0;
            const r = std.os.linux.wait4(pid, &status, std.os.linux.W.NOHANG, null);
            if (std.os.linux.errno(r) == .SUCCESS and r == 0) {
                s.pids.items[kept] = pid;
                kept += 1;
            }
        }
        s.pids.shrinkRetainingCapacity(kept);
    }

    /// The list let go; windows still open go on (init reaps them).
    pub fn deinit(s: *Spawner) void {
        s.pids.deinit(s.gpa);
    }
};

const testing = std.testing;

test "new window (#552): the arguments, a folder after --" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = try argv(a, null, null);
    try testing.expectEqual(2, none.len);
    try testing.expectEqualStrings("/proc/self/exe", none[0]);
    try testing.expectEqualStrings("--new-window", none[1]);
    // In an AppImage, the AppImage; a relative `$APPIMAGE` not trusted.
    try testing.expectEqualStrings("/opt/swala.AppImage", (try argv(a, "/opt/swala.AppImage", null))[0]);
    try testing.expectEqualStrings("/proc/self/exe", (try argv(a, "swala.AppImage", null))[0]);
    for ([_][]const u8{ "/tmp/a b", "-x" }) |f| {
        const got = try argv(a, null, f);
        try testing.expectEqual(4, got.len);
        try testing.expectEqualStrings("--", got[2]);
        try testing.expectEqualStrings(f, got[3]);
    }
}

test "new window (#552): the environment less the activation token and git's repository variables" {
    var src: std.process.Environ.Map = .init(testing.allocator);
    defer src.deinit();
    for ([_][2][]const u8{ .{ "XDG_ACTIVATION_TOKEN", "t" }, .{ "DESKTOP_STARTUP_ID", "d" }, .{ "GIT_DIR", "/r/.git" }, .{ "GIT_INDEX_FILE", "i" }, .{ "GIT_WORK_TREE", "/r" }, .{ "PATH", "/usr/bin" }, .{ "HOME", "/h" }, .{ "WAYLAND_DISPLAY", "wayland-0" }, .{ "DISPLAY", ":0" }, .{ "XDG_RUNTIME_DIR", "/run/user/1" } }) |kv| try src.put(kv[0], kv[1]);
    var m = try environ(testing.allocator, &src);
    defer m.deinit();
    for ([_][]const u8{ "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID", "GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE" }) |k| try testing.expect(!m.contains(k));
    for ([_][]const u8{ "PATH", "HOME", "WAYLAND_DISPLAY", "DISPLAY", "XDG_RUNTIME_DIR" }) |k| try testing.expect(m.contains(k));
    try testing.expectEqual(10, src.count()); // the source as it was
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, from: *const std.process.Environ.Map) !void {
            var x = try environ(gpa, from);
            x.deinit();
        }
    }.run, .{&src});
}

test "new window (#552): the spawner reaps a window that ended" {
    if (!supported) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var s: Spawner = .{ .io = testing.io, .gpa = testing.allocator };
    defer s.deinit();
    try s.launcher().start(&.{ "/bin/sh", "-c", "exit 0" }, &env);
    try testing.expectEqual(1, s.pids.items.len);
    const pid = s.pids.items[0];
    var tries: usize = 0;
    while (s.pids.items.len > 0 and tries < 200) : (tries += 1) {
        s.reap();
        if (s.pids.items.len > 0) try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(0, s.pids.items.len);
    var status: i32 = 0;
    try testing.expectEqual(.CHILD, std.os.linux.errno(std.os.linux.wait4(pid, &status, std.os.linux.W.NOHANG, null)));
}
