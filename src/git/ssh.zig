// SPDX-License-Identifier: MIT

//! git over SSH, the client's side (#450,
//! https://git-scm.com/docs/git#Documentation/git.txt-codeGITSSHCOMMANDcode,
//! https://git-scm.com/docs/protocol-v2#_ssh_and_file_transport): the
//! protocol of `protocol.zig` over the system's `ssh`, so the user's agent,
//! keys, `known_hosts` and `~/.ssh/config` are what's used; swala holds
//! no keys.
//!
//! The URL is `ssh://[user@]host[:port]/path` or git's scp-like
//! `[user@]host:path`. The remote runs `git-upload-pack '<path>'` (or
//! `git-receive-pack`), the path in single quotes as git quotes it. A
//! host, user or path starting with `-` is refused (it would be read as
//! an option: CVE-2017-1000117), and so is any control character.
//!
//! `ssh` runs with `BatchMode=yes` (no prompt in a window that can't
//! answer one), `-o SendEnv=GIT_PROTOCOL` and `GIT_PROTOCOL=version=2`
//! in its environment. A command of the user's (`GIT_SSH_COMMAND`,
//! `core.sshCommand`: the caller passes it, from a trusted folder only)
//! runs as git runs it: `sh -c '<command> "$@"' <command> <args>`.
//!
//! What `ssh` says on stderr (at most `max_err`) explains a failure:
//! a refused key, an unknown host key, a name that doesn't resolve are
//! said with what to do.
// ponytail: ssh's stderr is read once it's done (`explain`): one that
// writes more than a pipe holds while working would stall (ssh writes
// little there; the remote's progress comes over side-band).
// ponytail: OpenSSH's options only (no `ssh.variant`, PuTTY's `plink`
// `-P`); no fallback to v0 when the server ignores `GIT_PROTOCOL`
// (`protocol.Session` says so).

const std = @import("std");
const builtin = @import("builtin");
const http = @import("http.zig");

pub const max_err = 4096;

pub const Error = error{ OutOfMemory, InvalidUrl, Spawn };

/// An SSH remote, its parts borrowed from the URL.
pub const Url = struct {
    user: ?[]const u8 = null,
    host: []const u8,
    port: ?u16 = null,
    path: []const u8,
};

/// `ssh://[user@]host[:port]/path`, or `[user@]host:path`; null when
/// it's neither (a local path, another scheme).
pub fn parseUrl(url: []const u8) error{InvalidUrl}!?Url {
    var u: Url = undefined;
    if (cutPrefix(url, &.{ "ssh://", "git+ssh://", "ssh+git://" })) |rest| {
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidUrl;
        u = try authority(rest[0..slash]);
        u.path = rest[slash..];
        // `/~user/…` is the user's home on the other side, as git sends it.
        if (std.mem.startsWith(u8, u.path, "/~")) u.path = u.path[1..];
    } else if (std.mem.indexOf(u8, url, "://") != null) {
        return null;
    } else {
        // scp-like: a colon before any slash, the host more than a drive
        // letter.
        // A bracketed host may follow a user (`git@[::1]:repo`, #469):
        // the path's colon is the first after its `]`.
        const at_end = if (std.mem.indexOfScalar(u8, url, '@')) |at| (if (std.mem.indexOfScalar(u8, url[0..at], ':') == null) at + 1 else 0) else 0;
        const colon = (if (at_end < url.len and url[at_end] == '[') blk: {
            const close = std.mem.indexOfScalarPos(u8, url, at_end, ']') orelse return null;
            break :blk std.mem.indexOfScalarPos(u8, url, close, ':');
        } else std.mem.indexOfScalar(u8, url, ':')) orelse return null;
        if (std.mem.indexOfScalar(u8, url[0..colon], '/') != null) return null;
        if (colon <= 1) return null;
        u = try authority(url[0..colon]);
        if (u.port != null) return error.InvalidUrl;
        u.path = url[colon + 1 ..];
    }
    if (u.path.len == 0 or u.path.len == 1 and u.path[0] == '/') return error.InvalidUrl;
    // Option-like parts and controls: refused.
    for ([_]?[]const u8{ u.user, u.host, u.path }) |part| if (part) |x| {
        if (x.len == 0 or x[0] == '-') return error.InvalidUrl;
        for (x) |ch| if (ch < 0x20 or ch == 0x7f) return error.InvalidUrl;
    };
    if (std.mem.indexOfAny(u8, u.host, " \t") != null) return error.InvalidUrl;
    return u;
}

fn cutPrefix(s: []const u8, prefixes: []const []const u8) ?[]const u8 {
    for (prefixes) |p| if (std.ascii.startsWithIgnoreCase(s, p)) return s[p.len..];
    return null;
}

/// `[user@]host[:port]`, a host in brackets for IPv6.
fn authority(a: []const u8) error{InvalidUrl}!Url {
    var u: Url = .{ .host = "", .path = "" };
    var rest = a;
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| {
        u.user = rest[0..at];
        rest = rest[at + 1 ..];
    }
    var port: ?[]const u8 = null;
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidUrl;
        u.host = rest[1..close];
        const after = rest[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.InvalidUrl;
            port = after[1..];
        }
    } else if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
        u.host = rest[0..colon];
        port = rest[colon + 1 ..];
    } else u.host = rest;
    if (u.host.len == 0) return error.InvalidUrl;
    if (port) |p| u.port = std.fmt.parseInt(u16, p, 10) catch return error.InvalidUrl;
    return u;
}

pub const Options = struct {
    /// `GIT_SSH_COMMAND` or `core.sshCommand`, run through the shell.
    command: ?[]const u8 = null,
    /// The program when there's no command.
    program: []const u8 = "ssh",
    /// The environment `ssh` runs in (its agent's socket, `HOME`,
    /// `PATH`); `GIT_PROTOCOL` is added.
    environ: *const std.process.Environ.Map,
};

/// One connection: `ssh` running the remote's service, its stdout read
/// and its stdin written.
pub const Conn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    rbuf: [64 << 10]u8 = undefined,
    wbuf: [64 << 10]u8 = undefined,
    in: std.Io.File.Reader = undefined,
    out: std.Io.File.Writer = undefined,
    why_buf: [512]u8 = undefined,
    why_len: usize = 0,
    waited: bool = false,
    /// What it says on stderr, read on a thread of its own while it runs
    /// (Linux), so a full pipe never holds it up (#469).
    tail: Tail = .{},
    drainer: ?std.Thread = null,
    /// The host, for what `why` says to do.
    host_buf: [256]u8 = undefined,
    host_len: usize = 0,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, url: Url, service: http.Service, opts: Options) Error!*Conn {
        var cmd_buf: [8192]u8 = undefined;
        const remote = remoteCommand(&cmd_buf, service, url.path) catch return error.InvalidUrl;
        var host_buf: [1024]u8 = undefined;
        const user_host = if (url.user) |user|
            std.fmt.bufPrint(&host_buf, "{s}@{s}", .{ user, url.host }) catch return error.InvalidUrl
        else
            url.host;
        var port_buf: [8]u8 = undefined;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        const wrapped = if (opts.command) |c| try std.mem.concat(gpa, u8, &.{ c, " \"$@\"" }) else null;
        defer if (wrapped) |w| gpa.free(w);
        if (opts.command) |c| {
            try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", wrapped.?, c });
        } else try argv.append(gpa, opts.program);
        try argv.appendSlice(gpa, &.{ "-o", "BatchMode=yes", "-o", "SendEnv=GIT_PROTOCOL" });
        if (url.port) |p| try argv.appendSlice(gpa, &.{ "-p", std.fmt.bufPrint(&port_buf, "{d}", .{p}) catch unreachable });
        try argv.appendSlice(gpa, &.{ user_host, remote });
        var env = try opts.environ.clone(gpa);
        defer env.deinit();
        try env.put("GIT_PROTOCOL", "version=2");
        return start(gpa, io, argv.items, &env, url.host);
    }

    /// A remote on this machine (#463): git's own `git-upload-pack
    /// <path>` (or `git-receive-pack`) from the environment's `PATH`,
    /// over the same pipes as ssh, as git's local transport runs it: no
    /// shell, `GIT_PROTOCOL=version=2`, and the variables that would
    /// point it at another repository (`GIT_DIR`, …) left out.
    pub fn openLocal(gpa: std.mem.Allocator, io: std.Io, path: []const u8, service: http.Service, environ: *const std.process.Environ.Map) Error!*Conn {
        if (path.len == 0 or path[0] == '-') return error.InvalidUrl;
        for (path) |ch| if (ch < 0x20 or ch == 0x7f) return error.InvalidUrl;
        var env = try environ.clone(gpa);
        defer env.deinit();
        for (local_repo_env) |k| _ = env.swapRemove(k);
        try env.put("GIT_PROTOCOL", "version=2");
        return start(gpa, io, &.{ service.name(), path }, &env, "the local repository");
    }

    /// What git's local transport unsets (`local_repo_env`).
    pub const local_repo_env = [_][]const u8{ "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_OBJECT_DIRECTORY", "GIT_DIR", "GIT_WORK_TREE", "GIT_IMPLICIT_WORK_TREE", "GIT_GRAFT_FILE", "GIT_INDEX_FILE", "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE", "GIT_PREFIX", "GIT_SHALLOW_FILE", "GIT_COMMON_DIR" };

    /// `argv` spawned with its three pipes, stderr read on a thread.
    fn start(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, env: *const std.process.Environ.Map, host: []const u8) Error!*Conn {
        const c = try gpa.create(Conn);
        errdefer gpa.destroy(c);
        c.* = .{
            .gpa = gpa,
            .io = io,
            .child = std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Spawn,
            },
            .host_len = @min(host.len, 256),
        };
        @memcpy(c.host_buf[0..c.host_len], host[0..c.host_len]);
        c.in = c.child.stdout.?.readerStreaming(io, &c.rbuf);
        c.out = c.child.stdin.?.writerStreaming(io, &c.wbuf);
        if (comptime builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const fd = c.child.stderr.?.handle;
            const flags = linux.fcntl(fd, linux.F.GETFL, 0);
            _ = linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
            // Without the reader a chatty ssh could block the exchange:
            // stopped and refused (#469).
            c.drainer = std.Thread.spawn(.{}, drainLoop, .{ c, fd }) catch {
                if (c.child.id) |pid| std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                _ = c.child.wait(io) catch {};
                return error.Spawn;
            };
        }
        return c;
    }

    /// The last `max_err` bytes ssh wrote on stderr.
    const Tail = struct {
        buf: [max_err]u8 = undefined,
        len: usize = 0,
        lock: std.atomic.Mutex = .unlocked,
        stop: std.atomic.Value(bool) = .init(false),

        fn push(t: *Tail, piece: []const u8) void {
            while (!t.lock.tryLock()) std.atomic.spinLoopHint();
            defer t.lock.unlock();
            keepLast(&t.buf, &t.len, piece);
        }
    };

    /// stderr read as it comes until it ends or `tail.stop` is set; then
    /// what's there already is read and it's done, whoever else holds
    /// the pipe open (a wrapper's background process).
    /// `fd`: ssh's stderr, closed only after this has been joined.
    fn drainLoop(c: *Conn, fd: std.posix.fd_t) void {
        const linux = std.os.linux;
        var rb: [4096]u8 = undefined;
        while (true) {
            const stopping = c.tail.stop.load(.acquire);
            var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, if (stopping) 0 else 50);
            // A batch at most: the stop flag is looked at again between
            // batches, so stderr that never runs dry doesn't hold it
            // (#469).
            var reads: usize = 0;
            while (reads < 64) : (reads += 1) {
                const rc = linux.read(fd, &rb, rb.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) return;
                        c.tail.push(rb[0..rc]);
                    },
                    .INTR => continue,
                    else => break,
                }
            }
            if (stopping) return;
        }
    }

    /// The drainer stopped (ssh has exited) and joined.
    fn finish(c: *Conn) void {
        c.tail.stop.store(true, .release);
        if (c.drainer) |t| t.join();
        c.drainer = null;
    }

    /// Waits for ssh to exit, not reaping it; past `grace` ms it's sent
    /// SIGTERM, then SIGKILL: an abandoned exchange doesn't wait on it
    /// forever (#469). Linux; elsewhere a plain wait follows.
    fn awaitExit(c: *Conn, grace: i64) void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const pid = c.child.id orelse return;
        const started = std.Io.Timestamp.now(c.io, .awake);
        var sent: u8 = 0;
        while (true) {
            var info = std.mem.zeroes(linux.siginfo_t);
            const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
            switch (linux.errno(rc)) {
                .SUCCESS => if (std.mem.readInt(i32, std.mem.asBytes(&info)[0..4], .little) != 0) return,
                .INTR => continue,
                else => return,
            }
            const ms = started.untilNow(c.io, .awake).toMilliseconds();
            if (ms >= grace * (@as(i64, sent) + 1) and sent < 2) {
                std.posix.kill(pid, if (sent == 0) std.posix.SIG.TERM else std.posix.SIG.KILL) catch {};
                sent += 1;
            }
            c.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    pub fn reader(c: *Conn) *std.Io.Reader {
        return &c.in.interface;
    }

    pub fn writer(c: *Conn) *std.Io.Writer {
        return &c.out.interface;
    }

    /// What `ssh` said, in words with what to do; empty when it said
    /// nothing.
    pub fn why(c: *Conn) []const u8 {
        return c.why_buf[0..c.why_len];
    }

    /// Reads what `ssh` said (for `why`) once its output ended or failed.
    /// `cancel` (a `*fetch.Cancel` or null) forgets ssh's pid before it's
    /// reaped (#469).
    pub fn explain(c: *Conn, cancel: anytype) void {
        if (c.waited) return;
        // Its input ended, ssh ends once the other side does; what it
        // said is read to its end.
        if (c.child.stdin) |f| f.close(c.io);
        c.child.stdin = null;
        var err: [max_err]u8 = undefined;
        var n: usize = 0;
        if (c.drainer != null) {
            c.closeOutput();
            c.awaitExit(grace_ms);
            if (@TypeOf(cancel) != @TypeOf(null)) if (cancel) |x| x.forget();
            // Joined before the wait closes the fd it reads.
            c.finish();
            _ = c.child.wait(c.io) catch {};
            n = c.tail.len;
            @memcpy(err[0..n], c.tail.buf[0..n]);
        } else {
            n = c.drain(&err);
            if (@TypeOf(cancel) != @TypeOf(null)) if (cancel) |x| x.forget();
            _ = c.child.wait(c.io) catch {};
        }
        c.waited = true;
        c.say(err[0..n]);
    }

    /// How long an exchange's end waits for ssh to exit by itself.
    const grace_ms = 1000;

    fn closeOutput(c: *Conn) void {
        if (c.child.stdout) |f| f.close(c.io);
        c.child.stdout = null;
    }

    /// Our end of its stdout closed (more output fails rather than
    /// blocking it), then its stderr read to the end: its last
    /// `keep.len` bytes into `keep` (where ssh says why), the rest
    /// dropped, so an ssh saying more than a pipe holds still gets to
    /// exit (#469). Returns how many were kept.
    fn drain(c: *Conn, keep: []u8) usize {
        if (c.child.stdout) |f| f.close(c.io);
        c.child.stdout = null;
        const err_file = c.child.stderr orelse return 0;
        var n: usize = 0;
        var rb: [4096]u8 = undefined;
        while (true) {
            const got = err_file.readStreaming(c.io, &.{&rb}) catch break;
            if (got == 0) break;
            keepLast(keep, &n, rb[0..got]);
        }
        return n;
    }

    fn say(c: *Conn, text: []const u8) void {
        const host = c.host_buf[0..c.host_len];
        const t = if (std.mem.indexOf(u8, text, "Permission denied") != null)
            std.fmt.bufPrint(&c.why_buf, "{s} refused your SSH key: load it into your agent (ssh-add) or name it in ~/.ssh/config", .{host})
        else if (std.mem.indexOf(u8, text, "Host key verification failed") != null)
            std.fmt.bufPrint(&c.why_buf, "{s}'s host key isn't known yet: run `ssh {s}` once in a terminal to check it and accept it", .{ host, host })
        else if (std.mem.indexOf(u8, text, "Could not resolve hostname") != null)
            std.fmt.bufPrint(&c.why_buf, "can't find {s}: check the remote's URL", .{host})
        else blk: {
            // Its last line that says something, kept printable.
            var last: []const u8 = "";
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |l| {
                const x = std.mem.trim(u8, l, " \r\t");
                if (x.len > 0) last = x;
            }
            var w: std.Io.Writer = .fixed(&c.why_buf);
            for (last[0..@min(last.len, 300)]) |ch| w.writeByte(if (ch >= 0x20 and ch < 0x7f) ch else '?') catch break;
            break :blk @as(error{NoSpaceLeft}![]u8, w.buffered());
        };
        c.why_len = if (t) |x| x.len else |_| c.why_buf.len;
    }

    /// Its stdin closed, the process waited for, freed.
    pub fn close(c: *Conn) void {
        c.closeThen(null);
    }

    /// Closed, `cancel`'s pid forgotten between ssh's exit and its reap:
    /// until then a cancel can still end an ssh that doesn't exit, and
    /// after it no signal reaches a pid used again (on Linux, the exit
    /// waited for without reaping, `WNOWAIT`).
    // ponytail: elsewhere the pid is forgotten after the reap: a cancel in
    // that moment could signal a reused pid; pidfds or kqueue would close it.
    pub fn closeThen(c: *Conn, cancel: anytype) void {
        if (!c.waited) {
            if (c.child.stdin) |f| f.close(c.io);
            c.child.stdin = null;
            if (c.drainer != null) {
                c.closeOutput();
                c.awaitExit(grace_ms);
            } else _ = c.drain(&.{});
            if (@TypeOf(cancel) != @TypeOf(null)) if (cancel) |x| x.forget();
            c.finish();
            _ = c.child.wait(c.io) catch {};
        } else if (@TypeOf(cancel) != @TypeOf(null)) if (cancel) |x| x.forget();
        c.finish();
        c.gpa.destroy(c);
    }
};

/// `piece` appended to `keep[0..n.*]`, only the last `keep.len` bytes kept.
fn keepLast(keep: []u8, n: *usize, piece: []const u8) void {
    if (keep.len == 0) return;
    if (piece.len >= keep.len) {
        @memcpy(keep, piece[piece.len - keep.len ..]);
        n.* = keep.len;
        return;
    }
    const drop = (n.* + piece.len) -| keep.len;
    if (drop > 0) {
        std.mem.copyForwards(u8, keep[0 .. n.* - drop], keep[drop..n.*]);
        n.* -= drop;
    }
    @memcpy(keep[n.*..][0..piece.len], piece);
    n.* += piece.len;
}

const testing = std.testing;
const protocol = @import("protocol.zig");
const object = @import("object.zig");
const index_pack = @import("index_pack.zig");
const Repo = @import("Repo.zig");

test "URLs: ssh:// and scp-like, user and port; local paths aren't; option-like parts and controls refused" {
    const a = (try parseUrl("ssh://git@example.org:2222/srv/r.git")).?;
    try testing.expectEqualStrings("git", a.user.?);
    try testing.expectEqualStrings("example.org", a.host);
    try testing.expectEqual(@as(?u16, 2222), a.port);
    try testing.expectEqualStrings("/srv/r.git", a.path);
    const b = (try parseUrl("git@github.com:forinda/swala.git")).?;
    try testing.expectEqualStrings("git", b.user.?);
    try testing.expectEqualStrings("github.com", b.host);
    try testing.expectEqualStrings("forinda/swala.git", b.path);
    const c = (try parseUrl("ssh://host/~/r.git")).?;
    try testing.expect(c.user == null and c.port == null);
    try testing.expectEqualStrings("~/r.git", c.path); // git's `/~` home form
    const v6 = (try parseUrl("ssh://[::1]:22/r.git")).?;
    try testing.expectEqualStrings("::1", v6.host);
    for ([_][]const u8{ "/local/path", "./r.git", "https://x.org/r.git", "file:///r.git", "C:/x", "r.git" }) |u|
        try testing.expect((try parseUrl(u)) == null);
    for ([_][]const u8{ "ssh://-oProxyCommand=evil/r", "-oProxyCommand=evil:r", "ssh://-u@host/r", "host:-r", "ssh://host:99999/r", "ssh://ho\nst/r", "ssh://host/r\x00", "ssh:///r", "ssh://host" }) |u|
        try testing.expectError(error.InvalidUrl, parseUrl(u));
}

test "the remote command quotes the path as git does" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("git-upload-pack '/srv/it'\\''s.git'", try remoteCommand(&buf, .upload_pack, "/srv/it's.git"));
    try testing.expectEqualStrings("git-receive-pack 'a b'", try remoteCommand(&buf, .receive_pack, "a b"));
}

/// A fake `ssh` in `dir`: logs its arguments and `GIT_PROTOCOL`, then
/// runs the remote command locally, or fails as ssh would.
fn writeFakeSsh(dir: std.Io.Dir, name: []const u8, body: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = body, .flags = .{ .permissions = .executable_file } });
}

const fake_ok =
    \\#!/bin/sh
    \\log="$(dirname "$0")/log"
    \\printf '%s\n' "GIT_PROTOCOL=$GIT_PROTOCOL" "$@" > "$log"
    \\for last; do :; done
    \\exec sh -c "$last"
    \\
;

fn runGit(dir: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var child = std.process.spawn(testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
}

/// The fake `ssh` built from `testdata/fake_ssh.zig` (#464): what the
/// shell scripts above do, on every system.
const fake_ssh = @import("build_options").fake_ssh;

fn testEnv() !std.process.Environ.Map {
    // Windows: the test's own (git's PATH, SystemRoot) for the fake.
    if (comptime builtin.os.tag == .windows) return testing.environ.createMap(testing.allocator);
    var env: std.process.Environ.Map = .init(testing.allocator);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("HOME", "/nonexistent");
    return env;
}

test "ls-refs and a fetch through ssh: its arguments as git gives them, GIT_PROTOCOL set, BatchMode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try tmp.dir.createDirPath(testing.io, "srv");
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const srv = try std.fmt.bufPrint(&sb, "{s}/srv", .{root});
    try runGit(srv, &.{ "init", "-q" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "srv/a", .data = "a\n" });
    try runGit(srv, &.{ "add", "." });
    try runGit(srv, &.{ "commit", "-q", "-m", "one" });
    var env = try testEnv();
    defer env.deinit();
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("FAKE_SSH_LOG", try std.fmt.bufPrint(&lb, "{s}/log", .{root}));
    const program = fake_ssh;
    // The URL's path: on Windows `/C:/…` (#464).
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (comptime builtin.os.tag == .windows) blk: {
        const p = try std.fmt.bufPrint(&path_buf, "/{s}", .{srv});
        std.mem.replaceScalar(u8, p, '\\', '/');
        break :blk p;
    } else srv;
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    const url = (try parseUrl(try std.fmt.bufPrint(&ub, "ssh://me@example.org:2200{s}", .{path}))).?;
    var head: object.Oid = undefined;
    {
        const c = try Conn.open(testing.allocator, testing.io, url, .upload_pack, .{ .program = program, .environ = &env });
        defer c.close();
        var s = try protocol.Session.init(testing.allocator);
        defer s.deinit();
        try s.readCaps(c.reader());
        try s.writeLsRefs(c.writer(), &.{"HEAD"});
        try c.writer().flush();
        head = (try s.readLsRefs(c.reader()))[0].oid.?;
        try s.writeFetch(c.writer(), &.{head}, &.{});
        try c.writer().flush();
        const pack = try s.readFetch(testing.allocator, c.reader(), null);
        defer testing.allocator.free(pack);
        var x = try index_pack.index(testing.allocator, null, pack, .{});
        x.deinit(testing.allocator);
    }
    const log = try tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(4096));
    defer testing.allocator.free(log);
    var want_buf: [1024]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "GIT_PROTOCOL=version=2\n-o\nBatchMode=yes\n-o\nSendEnv=GIT_PROTOCOL\n-p\n2200\nme@example.org\ngit-upload-pack '{s}'\n", .{path});
    try testing.expectEqualStrings(want, log);
}

test "a command of the user's runs through the shell with the arguments after it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try runGit(root, &.{ "init", "-q", "--bare", "srv.git" });
    try writeFakeSsh(tmp.dir, "fake-ssh", fake_ok);
    var env = try testEnv();
    defer env.deinit();
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const command = try std.fmt.bufPrint(&cb, "'{s}/fake-ssh' -i /k", .{root});
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    const url = (try parseUrl(try std.fmt.bufPrint(&ub, "example.org:{s}/srv.git", .{root}))).?;
    const c = try Conn.open(testing.allocator, testing.io, url, .upload_pack, .{ .command = command, .environ = &env });
    defer c.close();
    var s = try protocol.Session.init(testing.allocator);
    defer s.deinit();
    try s.readCaps(c.reader());
    const log = try tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(4096));
    defer testing.allocator.free(log);
    try testing.expect(std.mem.startsWith(u8, log, "GIT_PROTOCOL=version=2\n-i\n/k\n-o\nBatchMode=yes\n"));
}

test "ssh's failures said with what to do: a refused key, an unknown host" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    _ = root;
    var env = try testEnv();
    defer env.deinit();
    const url = (try parseUrl("git@example.org:r.git")).?;
    for ([_]struct { name: []const u8, says: []const u8 }{
        .{ .name = "refused", .says = "ssh-add" },
        .{ .name = "hostkey", .says = "ssh example.org" },
    }) |case| {
        try env.put("FAKE_SSH_MODE", case.name);
        const program = fake_ssh;
        const c = try Conn.open(testing.allocator, testing.io, url, .upload_pack, .{ .program = program, .environ = &env });
        defer c.close();
        var s = try protocol.Session.init(testing.allocator);
        defer s.deinit();
        try testing.expectError(error.EndOfStream, s.readCaps(c.reader()));
        if (comptime builtin.os.tag != .linux) {
            c.explain(null);
            if (std.mem.indexOf(u8, c.why(), case.says) == null) return error.TestUnexpectedResult;
            continue;
        }
        // The cancel's pid let go before ssh is reaped: a cancel after
        // can't signal a process that took its pid (#469).
        const Probe = struct {
            c: *Conn,
            early: bool = false,
            /// Still not reaped: waitid finds it (ECHILD once reaped).
            fn forget(pr: *@This()) void {
                const linux = std.os.linux;
                var info = std.mem.zeroes(linux.siginfo_t);
                const rc = linux.waitid(.PID, pr.c.child.id.?, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
                pr.early = linux.errno(rc) == .SUCCESS;
            }
        };
        var probe: Probe = .{ .c = c };
        c.explain(@as(?*Probe, &probe));
        try testing.expect(probe.early);
        if (std.mem.indexOf(u8, c.why(), case.says) == null) {
            std.debug.print("why: {s}\n", .{c.why()});
            return error.TestUnexpectedResult;
        }
    }
}

/// `git-<service> '<path>'`, the path quoted as git's `sq_quote`.
fn remoteCommand(buf: []u8, service: http.Service, path: []const u8) error{NoSpaceLeft}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s} '", .{service.name()}) catch return error.NoSpaceLeft;
    for (path) |ch| switch (ch) {
        '\'', '!' => w.print("'\\{c}'", .{ch}) catch return error.NoSpaceLeft,
        else => w.writeByte(ch) catch return error.NoSpaceLeft,
    };
    w.writeByte('\'') catch return error.NoSpaceLeft;
    return w.buffered();
}

test "scp-like with a user before a bracketed IPv6 host (#469)" {
    const u = (try parseUrl("git@[::1]:repo.git")).?;
    try testing.expectEqualStrings("git", u.user.?);
    try testing.expectEqualStrings("::1", u.host);
    try testing.expectEqualStrings("repo.git", u.path);
    const v = (try parseUrl("[::1]:r.git")).?;
    try testing.expectEqualStrings("::1", v.host);
    try testing.expect(try parseUrl("C:/x/y") == null);
}

test "an ssh that says more than a pipe holds still ends: closed after its answer, or explained (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    // 1 MiB on stderr, then its answer (nothing), then out.
    try writeFakeSsh(tmp.dir, "loud", "#!/bin/sh\nhead -c 1048576 /dev/zero | tr '\\0' x >&2\necho 'Permission denied (publickey).' >&2\nexit 255\n");
    var env = try testEnv();
    defer env.deinit();
    const url = (try parseUrl("git@example.org:r.git")).?;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const program = try std.fmt.bufPrint(&pb, "{s}/loud", .{root});
    {
        const c = try Conn.open(testing.allocator, testing.io, url, .upload_pack, .{ .program = program, .environ = &env });
        c.close();
    }
    const c = try Conn.open(testing.allocator, testing.io, url, .upload_pack, .{ .program = program, .environ = &env });
    defer c.close();
    c.explain(null);
    try testing.expect(std.mem.indexOf(u8, c.why(), "ssh-add") != null);
}

test "ssh's stderr drained while it runs, its life bounded: chatty mid-exchange, a background holder, one that never exits (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    // 1 MiB on stderr before any answer: the exchange waits on stdout.
    try writeFakeSsh(tmp.dir, "chatty", "#!/bin/sh\nhead -c 1048576 /dev/zero | tr '\\0' x >&2\necho 'Permission denied (publickey).' >&2\nexit 255\n");
    // Leaves a process holding stderr after it ends.
    try writeFakeSsh(tmp.dir, "holder", "#!/bin/sh\nsleep 4 >&2 &\necho 'Permission denied (publickey).' >&2\nexit 255\n");
    // Never ends on its own.
    try writeFakeSsh(tmp.dir, "stuck", "#!/bin/sh\nexec sleep 30\n");
    // Leaves a process writing stderr without a pause (gone by itself
    // after 6 s).
    try writeFakeSsh(tmp.dir, "spewer", "#!/bin/sh\ntimeout 6 yes >&2 &\necho 'Permission denied (publickey).' >&2\nexit 255\n");
    var env = try testEnv();
    defer env.deinit();
    const url = (try parseUrl("git@example.org:r.git")).?;
    for ([_][]const u8{ "chatty", "holder", "stuck", "spewer" }) |name| {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const program = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ root, name });
        const started = std.Io.Timestamp.now(testing.io, .awake);
        const c = try Conn.open(testing.allocator, testing.io, url, .upload_pack, .{ .program = program, .environ = &env });
        var s = try protocol.Session.init(testing.allocator);
        defer s.deinit();
        if (!std.mem.eql(u8, name, "stuck")) {
            _ = s.readCaps(c.reader()) catch {};
            c.explain(null);
            if (!std.mem.eql(u8, name, "spewer")) try testing.expect(std.mem.indexOf(u8, c.why(), "ssh-add") != null);
        }
        c.close();
        try testing.expect(started.untilNow(testing.io, .awake).toMilliseconds() < 3500);
    }
}
