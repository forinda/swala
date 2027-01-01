// SPDX-License-Identifier: MIT

//! A terminal's pseudoterminal and the shell on it (#91), through Linux
//! syscalls alone (pty(7), credentials(7)):
//!
//! - the pair: `/dev/ptmx` opened `O_RDWR | O_NOCTTY | O_CLOEXEC`,
//!   unlocked (`TIOCSPTLCK` 0), its replica `/dev/pts/<TIOCGPTN>`;
//! - the child: forked, its own session (`setsid`), the replica its
//!   controlling terminal (`TIOCSCTTY`) and its stdin, stdout and stderr,
//!   every other descriptor closed (`close_range`), signals back to their
//!   defaults and none blocked, then `execve`; nothing allocated after the
//!   fork, everything it needs made before;
//! - the size: `TIOCSWINSZ` on the primary, rows, columns and pixels;
//! - I/O: the primary non-blocking, read and written without waiting;
//! - the end: `wait4` without waiting (`reap`), the status kept; `hangup`
//!   sends SIGHUP to the child's process group.
//!
//! `std.process.spawn` makes no session or controlling terminal, hence the
//! fork here. https://man7.org/linux/man-pages/man7/pty.7.html
// ponytail: Linux here, Windows in `conpty.zig` (#671, `Pty` picks);
// macOS (posix_openpt) wants its own. zui's `Sources.spawn` makes no
// session or controlling terminal, so the fork stays here; a zui child on
// a pseudo-terminal is the upgrade (forinda/z-ui#1115), its exit watching
// (pidfd) replacing `reap`'s polling.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// The terminal's size in cells and pixels.
pub const Size = struct { rows: u16, cols: u16, width: u16 = 0, height: u16 = 0 };

/// A child's process id (Windows: its id, as `GetProcessId` gives it).
pub const Pid = i32;

/// How the child ended: an exit code (Windows' are 32 bits) or a signal.
pub const Exit = union(enum) { code: u32, signal: u8 };

/// Why `spawn` failed: no pty pair (`NoPty`), no child (`SpawnFailed`: a
/// fork or an argv[0] not absolute), not Linux nor Windows with a
/// pseudo-console (`Unsupported`).
pub const Error = error{ OutOfMemory, NoPty, SpawnFailed, Unsupported, Script };

/// What the shell starts with.
pub const Options = struct {
    /// The program and its arguments; argv[0] an absolute path.
    argv: []const []const u8,
    /// The environment, `TERM`, `COLORTERM` and `TERM_PROGRAM` laid over it.
    env: ?*const std.process.Environ.Map = null,
    /// Its working folder; null: swala's.
    cwd: ?[]const u8 = null,
    size: Size = .{ .rows = 24, .cols = 80 },
    /// Windows: the event a finished read sets (manual reset, shared by
    /// a panel's terminals); null: none, the frame looks each turn.
    event: ?*anyopaque = null,
    /// Windows: what it starts ends when its job's handle closes
    /// (`KILL_ON_JOB_CLOSE`): a run's program, not a person's shell.
    end_with_job: bool = false,
};

/// The shell on its terminal: Linux's pty, or Windows' pseudo-console.
pub const Pty = if (builtin.os.tag == .windows) @import("conpty.zig").Pty else Posix;

/// A shell on a pty: the primary end owned here (closed by `deinit`), the
/// child to be reaped by `reap` (or `reapPid` once this is gone).
pub const Posix = struct {
    /// The primary end: what the child writes is read here.
    primary: i32,
    pid: linux.pid_t,
    exit: ?Exit = null,

    /// The shell started on a new pty.
    pub fn spawn(gpa: std.mem.Allocator, opts: Options) Error!Posix {
        if (builtin.os.tag != .linux) return error.Unsupported;
        if (opts.argv.len == 0 or !std.fs.path.isAbsolute(opts.argv[0])) return error.SpawnFailed;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // All the child needs, made before the fork.
        const argv = try a.allocSentinel(?[*:0]const u8, opts.argv.len, null);
        for (opts.argv, argv) |s, *d| d.* = try a.dupeSentinel(u8, s, 0);
        const envp = try environ(a, opts.env);
        const cwd: ?[*:0]const u8 = if (opts.cwd) |c| try a.dupeSentinel(u8, c, 0) else null;

        const primary = sys(linux.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0)) catch return error.NoPty;
        errdefer _ = linux.close(primary);
        var unlock: c_int = 0;
        _ = sys(linux.ioctl(primary, linux.T.IOCSPTLCK, @intFromPtr(&unlock))) catch return error.NoPty;
        var n: c_uint = 0;
        _ = sys(linux.ioctl(primary, linux.T.IOCGPTN, @intFromPtr(&n))) catch return error.NoPty;
        const replica = try std.fmt.allocPrintSentinel(a, "/dev/pts/{d}", .{n}, 0);
        setSize(primary, opts.size);

        const pid = sys(linux.fork()) catch return error.SpawnFailed;
        if (pid == 0) child(replica, argv, envp, cwd);
        const flags = linux.fcntl(primary, linux.F.GETFL, 0);
        _ = linux.fcntl(primary, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
        return .{ .primary = primary, .pid = pid };
    }

    /// The bytes the child wrote, up to `buf.len`; 0: none now.
    /// `error.Closed`: it's gone (every replica closed).
    pub fn read(p: *Posix, buf: []u8) error{Closed}!usize {
        const r = linux.read(p.primary, buf.ptr, buf.len);
        return switch (linux.errno(r)) {
            .SUCCESS => if (r == 0) error.Closed else r,
            .AGAIN, .INTR => 0,
            else => error.Closed, // EIO: the replica's last holder is gone
        };
    }

    /// Writes what it can of `bytes` without waiting; how much.
    pub fn write(p: *Posix, bytes: []const u8) usize {
        const r = linux.write(p.primary, bytes.ptr, bytes.len);
        return if (linux.errno(r) == .SUCCESS) r else 0;
    }

    /// The terminal's size told to the child (`TIOCSWINSZ`, and so
    /// SIGWINCH); a failure is ignored: the child keeps the old size.
    pub fn resize(p: *Posix, size: Size) void {
        setSize(p.primary, size);
    }

    /// The child's end if it has ended (kept in `exit`); never waits.
    pub fn reap(p: *Posix) ?Exit {
        if (p.exit) |e| return e;
        var status: i32 = 0;
        const r = linux.wait4(p.pid, &status, linux.W.NOHANG, null);
        if (linux.errno(r) != .SUCCESS or r == 0) return null;
        const s: u32 = @bitCast(status);
        p.exit = if (s & 0x7f == 0) .{ .code = @truncate(s >> 8) } else .{ .signal = @truncate(s & 0x7f) };
        return p.exit;
    }

    /// Whether child `pid` has ended and is reaped now (or was already:
    /// no such child); never waits. For a child whose `Pty` is gone.
    pub fn reapPid(pid: Pid) bool {
        var status: i32 = 0;
        const r = linux.wait4(pid, &status, linux.W.NOHANG, null);
        return linux.errno(r) != .SUCCESS or r != 0;
    }

    /// SIGHUP to the child's process group, as a terminal closing does.
    pub fn hangup(p: *Posix) void {
        if (p.exit == null) _ = linux.kill(-p.pid, .HUP);
    }

    /// SIGKILL to the child's process group (#516: an agent's `kill`).
    pub fn kill(p: *Posix) void {
        if (p.exit == null) _ = linux.kill(-p.pid, .KILL);
    }

    /// Whether output waits that a read would take: never said here,
    /// the primary fd is watched.
    pub fn hasOutput(p: *const Posix) bool {
        _ = p;
        return false;
    }

    /// Never: its end is told as soon as it's reaped.
    pub fn settling(p: *const Posix) bool {
        _ = p;
        return false;
    }

    /// What the frame watches: the primary end (readable).
    pub fn waitable(p: *const Posix) i32 {
        return p.primary;
    }

    /// Closes the primary end (the child sees its terminal hang up).
    pub fn deinit(p: *Posix) void {
        _ = linux.close(p.primary);
        p.* = undefined;
    }
};

fn sys(r: usize) error{Failed}!i32 {
    return if (linux.errno(r) == .SUCCESS) @intCast(r) else error.Failed;
}

fn setSize(fd: i32, size: Size) void {
    const ws: std.posix.winsize = .{ .row = size.rows, .col = size.cols, .xpixel = size.width, .ypixel = size.height };
    _ = linux.ioctl(fd, linux.T.IOCSWINSZ, @intFromPtr(&ws));
}

/// `env` with the terminal's own variables over it, as `execve` wants.
fn environ(a: std.mem.Allocator, env: ?*const std.process.Environ.Map) ![:null]?[*:0]const u8 {
    const own = [_][2][]const u8{ .{ "TERM", "xterm-256color" }, .{ "COLORTERM", "truecolor" }, .{ "TERM_PROGRAM", "swala" } };
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    if (env) |m| {
        var it = m.iterator();
        outer: while (it.next()) |e| {
            for (own) |o| if (std.mem.eql(u8, e.key_ptr.*, o[0])) continue :outer;
            try list.append(a, try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }, 0));
        }
    }
    for (own) |o| try list.append(a, try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ o[0], o[1] }, 0));
    return list.toOwnedSliceSentinel(a, null);
}

/// In the forked child: syscalls only, then the program or exit 127.
fn child(replica: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8) noreturn {
    // Signals as a new program expects them: defaults, none blocked.
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .HUP, .INT, .QUIT, .PIPE, .TERM, .CHLD, .TSTP, .TTIN, .TTOU, .WINCH, .ALRM, .USR1, .USR2 }) |sig| _ = linux.sigaction(sig, &dfl, null);
    const none = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
    if (linux.errno(linux.setsid()) != .SUCCESS) linux.exit_group(127);
    const fd_r = linux.openat(linux.AT.FDCWD, replica, .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(fd_r) != .SUCCESS) linux.exit_group(127);
    const fd: i32 = @intCast(fd_r);
    _ = linux.ioctl(fd, linux.T.IOCSCTTY, 0);
    for ([_]i32{ 0, 1, 2 }) |to| if (linux.errno(linux.dup2(fd, to)) != .SUCCESS) linux.exit_group(127);
    _ = linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false });
    // Not started elsewhere: a folder gone is the shell not started.
    if (cwd) |c| if (linux.errno(linux.chdir(c)) != .SUCCESS) linux.exit_group(127);
    _ = linux.execve(argv[0].?, argv, envp);
    linux.exit_group(127);
}

/// The shell to run: `$SHELL` when it's an absolute path to a program,
/// else `/bin/sh`.
pub fn shell(env: ?*const std.process.Environ.Map) []const u8 {
    const m = env orelse return "/bin/sh";
    const s = m.get("SHELL") orelse return "/bin/sh";
    return if (std.fs.path.isAbsolute(s)) s else "/bin/sh";
}

// --- tests

const testing = std.testing;

/// Reads from `p` until `want` shows up in what came (at most 5 s).
fn expectOutput(p: *Pty, got: *std.ArrayList(u8), want: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var waited: usize = 0;
    while (std.mem.indexOf(u8, got.items, want) == null) {
        const n = p.read(&buf) catch break;
        if (n == 0) {
            if (waited > 5000) return error.TestTimeout;
            try testing.io.sleep(.fromMilliseconds(2), .awake);
            waited += 2;
            continue;
        }
        try got.appendSlice(testing.allocator, buf[0..n]);
    }
    if (std.mem.indexOf(u8, got.items, want) == null) {
        std.debug.print("output: {s}\n", .{got.items});
        return error.TestNotSeen;
    }
}

fn waitExit(p: *Pty) !Exit {
    var n: usize = 0;
    while (true) : (n += 1) {
        if (p.reap()) |e| return e;
        if (n > 2500) return error.TestTimeout;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "pty (#91): what's written comes back through the child, its terminal a tty with the terminal's TERM; the exit code kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p = try Pty.spawn(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "test -t 0 && echo tty=$TERM; read line; echo got:$line; exit 3" } });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "tty=xterm-256color");
    _ = p.write("hello\n");
    try expectOutput(&p, &got, "got:hello");
    try testing.expectEqual(Exit{ .code = 3 }, try waitExit(&p));
}

test "pty (#91): the size set seen by the child, and a resize" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p = try Pty.spawn(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "stty size; read x; stty size" }, .size = .{ .rows = 30, .cols = 100 } });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "30 100");
    p.resize(.{ .rows = 12, .cols = 40 });
    _ = p.write("\n");
    try expectOutput(&p, &got, "12 40");
    _ = try waitExit(&p);
}

test "pty (#91): its own session and process group; hangup ends it, even a child ignoring nothing else; a child ignoring SIGHUP outlives it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p = try Pty.spawn(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "echo sid=$(ps -o sid= -p $$ | tr -d ' ') pid=$$; sleep 30" } });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    const want = try std.fmt.allocPrint(testing.allocator, "sid={d} pid={d}", .{ p.pid, p.pid });
    defer testing.allocator.free(want);
    try expectOutput(&p, &got, want);
    p.hangup();
    try testing.expectEqual(Exit{ .signal = 1 }, try waitExit(&p));

    var q = try Pty.spawn(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "trap '' HUP; echo ready; read x; echo after" } });
    defer q.deinit();
    got.clearRetainingCapacity();
    try expectOutput(&q, &got, "ready");
    q.hangup();
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expectEqual(null, q.reap());
    _ = q.write("\n");
    try expectOutput(&q, &got, "after");
    _ = try waitExit(&q);
}

test "pty (#91): the environment given, the terminal's variables over it; the folder; a program that isn't there exits 127" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TERM", "dumb");
    try env.put("SWALA_TEST", "yes");
    var p = try Pty.spawn(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "echo $TERM_PROGRAM:$TERM:$SWALA_TEST:$(pwd):$(env | grep -c ^TERM=)" }, .env = &env, .cwd = "/tmp" });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "swala:xterm-256color:yes:/tmp:1");
    _ = try waitExit(&p);
    var q = try Pty.spawn(testing.allocator, .{ .argv = &.{"/nonexistent/shell"} });
    defer q.deinit();
    try testing.expectEqual(Exit{ .code = 127 }, try waitExit(&q));
    try testing.expectError(error.SpawnFailed, Pty.spawn(testing.allocator, .{ .argv = &.{"sh"} }));
    try testing.expectEqualStrings("/bin/sh", shell(null));
}

test "pty (#91): the environment handed to the shell holds each of the terminal's variables once, over the given ones" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TERM", "dumb");
    try env.put("HOME", "/h");
    const got = try environ(arena.allocator(), &env);
    var terms: usize = 0;
    for (got) |e| {
        const s = std.mem.span(e.?);
        if (std.mem.startsWith(u8, s, "TERM=")) {
            terms += 1;
            try testing.expectEqualStrings("TERM=xterm-256color", s);
        }
    }
    try testing.expectEqual(1, terms);
    try testing.expectEqual(4, got.len);
}

test "pty (#298 review): a folder that isn't there (renamed, deleted) stops the child: no shell started somewhere else" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var p = try Pty.spawn(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .cwd = "/nonexistent/folder" });
    defer p.deinit();
    try testing.expectEqual(Exit{ .code = 127 }, try waitExit(&p));
}
