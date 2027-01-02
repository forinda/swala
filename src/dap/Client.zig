// SPDX-License-Identifier: MIT

//! One debug adapter session (#323, E44 #260): swala is the client of a
//! Debug Adapter Protocol adapter (lldb-dap, debugpy, js-debug, delve),
//! spoken to over the adapter's stdin and stdout or a TCP connection to
//! one that listens. Messages are framed as the Language Server
//! Protocol's are (`Content-Length`, `lsp/framing.zig`, bounded); each
//! carries a `seq`, and a response names the request it answers by
//! `request_seq`.
//! https://microsoft.github.io/debug-adapter-protocol/specification
//!
//! The session: `start` (stdio) or `connect` (TCP) sends `initialize`;
//! its answer gives the adapter's capabilities (`Heard.capabilities`);
//! then `launch` or `attach`; the adapter's `initialized` event is when
//! breakpoints go (#324) and `configurationDone` follows; `disconnect`
//! ends it. Any other request goes through `request` and comes back as a
//! `Heard.response`; events as their own `Heard`s.
//!
//! Never blocks: the fds are nonblocking; the caller reads when the
//! adapter's output is readable (`readable`), writes while output waits
//! (`wantsWrite`, `writable`), and calls `tick` each frame: a request not
//! answered within its time is given up (`Heard.timed_out`), an
//! `initialize` or a connection that doesn't come ends the session
//! (`Heard.gone`), a `disconnect` not answered closes it anyway
//! (`Heard.ended`). Everything the adapter sends is untrusted: a stream
//! that can't be framed, a body that isn't a DAP message, or output it
//! stops reading (`max_out`) ends the session: never the editor.
// ponytail: Linux and Windows (#679: an adapter's pipes as the language
// servers', `lsp/pipes.zig`; a port through `lsp/winsock.zig`, its event
// in `sock_event`). Of the adapter's reverse requests `runInTerminal` is heard
// (#327: `Heard.run_in_terminal`, answered by `answer`), only from an
// adapter swala started: over TCP another local user could be listening
// on the port (allowed once the listener's owner is checked: its uid in
// /proc/net/tcp, on Windows `GetExtendedTcpTable`'s pid); `startDebugging`
// (child sessions) is refused.

const Client = @This();
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const framing = @import("../lsp/framing.zig");
const lsp = @import("../lsp/Client.zig");
const winsock = @import("../lsp/winsock.zig");
const windows = builtin.os.tag == .windows;

const log = std.log.scoped(.dap);

/// Starting an adapter: as language servers are started.
pub const Launch = lsp.Launch;
pub const Pipes = lsp.Pipes;
pub const LaunchError = lsp.LaunchError;
/// Starts an adapter's program with its stdin and stdout piped.
pub const spawn = lsp.spawn;

pub const State = enum {
    /// Not started, or over: `start` or `connect` again.
    dead,
    /// A TCP connection being made; `initialize` waits.
    connecting,
    /// `initialize` sent, its answer awaited.
    initializing,
    /// `initialize` answered: requests go.
    ready,
    /// `disconnect` sent: closed once it's answered or its time is up.
    disconnecting,
};

/// What the adapter says it does (`initialize`'s answer), as far as
/// swala asks.
pub const Capabilities = struct {
    configuration_done: bool = false,
    terminate: bool = false,
    terminate_debuggee: bool = false,
    restart: bool = false,
    conditional_breakpoints: bool = false,
    hit_conditional_breakpoints: bool = false,
    log_points: bool = false,
    function_breakpoints: bool = false,
    evaluate_for_hovers: bool = false,
    set_variable: bool = false,
};

/// Why a session ended badly, in words (`Heard.gone`).
pub const max_why = 160;

/// Whether `path`, from the adapter, names a file on this machine by an
/// absolute path, on `os`: POSIX's `/…`; on Windows only a drive's
/// (`C:\…` or `C:/…`), never a share (`\\host\share`, `//host/share`),
/// a device or `\\?\` path, or a rooted one without a drive: touching a
/// share would send the user's Windows credentials to its host (#679).
pub fn localAbsolute(os: std.Target.Os.Tag, path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null or path.len > std.fs.max_path_bytes) return false;
    if (os != .windows) return std.fs.path.isAbsolutePosix(path);
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or (path[2] != '\\' and path[2] != '/')) return false;
    // No other drive or stream named further in (`C:\a:b`).
    return std.mem.indexOfScalarPos(u8, path, 2, ':') == null;
}
/// Whether `path` (absolute and local, `localAbsolute`) and every link
/// on the way to it, a link's target and the links in that too, stay on
/// this machine: on Windows each folder on the way read as a link
/// without following it first, so a link to a share is refused before
/// anything reaches the share (#698 review). Elsewhere always true; a
/// part not there ends the walk (nothing more to follow). At most
/// `max_hops` links.
pub fn localAllTheWay(io: std.Io, path: []const u8) bool {
    if (builtin.os.tag != .windows) return true;
    if (!localAbsolute(.windows, path)) return false;
    var cur_buf: [std.fs.max_path_bytes]u8 = undefined;
    // `.` and `..` taken out first, as Windows does before it opens a
    // path: `C:\missing\..\x` is `C:\x` (#702 review).
    var cur: []const u8 = normal(&cur_buf, path) orelse return false;
    var hops: usize = 0;
    // The prefix checked so far ends at `at`: the drive's root first.
    var at: usize = 3;
    while (at < cur.len) {
        while (at < cur.len and (cur[at] == '\\' or cur[at] == '/')) at += 1;
        const end = std.mem.indexOfAnyPos(u8, cur, at, "\\/") orelse cur.len;
        if (end == at) break;
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.cwd().readLink(io, cur[0..end], &target_buf) catch |e| switch (e) {
            error.NotLink => {
                at = end;
                continue;
            },
            error.FileNotFound => return true,
            else => return false,
        };
        hops += 1;
        if (hops > max_hops) return false;
        const target = target_buf[0..n];
        // A share or device (`\\host\share`, `\\?\UNC\…`, `//host`).
        if (target.len >= 2 and (target[0] == '\\' or target[0] == '/') and (target[1] == '\\' or target[1] == '/')) return false;
        var next_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rest = cur[end..];
        // Where the link leads: absolute (it must be a drive's), rooted on
        // this drive (`\x`), or relative to the link's folder.
        const next = if (target.len >= 2 and target[1] == ':')
            std.fmt.bufPrint(&next_buf, "{s}{s}", .{ target, rest }) catch return false
        else if (target.len > 0 and (target[0] == '\\' or target[0] == '/'))
            std.fmt.bufPrint(&next_buf, "{s}{s}{s}", .{ cur[0..2], target, rest }) catch return false
        else
            std.fmt.bufPrint(&next_buf, "{s}\\{s}{s}", .{ std.fs.path.dirnameWindows(cur[0..end]) orelse cur[0..3], target, rest }) catch return false;
        cur = normal(&cur_buf, next) orelse return false;
        if (!localAbsolute(.windows, cur)) return false;
        at = 3;
    }
    return true;
}

/// `path` with `.` and `..` resolved as Windows does (lexically), in
/// `buf`; null past it.
fn normal(buf: *[std.fs.max_path_bytes]u8, path: []const u8) ?[]const u8 {
    var scratch: [2 * std.fs.max_path_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const out = std.fs.path.resolveAllocWindows(fba.allocator(), &.{path}) catch return null;
    if (out.len > buf.len) return null;
    @memcpy(buf[0..out.len], out);
    return buf[0..out.len];
}

/// Most links `localAllTheWay` follows.
pub const max_hops = 40;

/// Most requests waiting for an answer.
pub const max_pending = 1024;
/// Longest command name a request may have.
pub const max_command = 48;
/// Most bytes waiting to be written: an adapter that stops reading past
/// it is given up.
pub const max_out = 64 << 20;
/// Most bytes read in one `readable`: an adapter that never stops
/// writing still lets frames be drawn.
pub const max_read = 4 << 20;
/// Longest `output` event's text kept, in bytes (cut at a character).
pub const max_output = 64 << 10;
/// A `runInTerminal`'s bounds (#327): arguments, their bytes together,
/// environment entries, the tab's title.
pub const max_run_args = 256;
pub const max_run_bytes = 256 << 10;
pub const max_run_env = 256;
pub const max_run_title = 128;

/// An adapter's `runInTerminal`, checked: run `args` (the program first,
/// never through a shell) in `cwd` with `env` over the environment.
pub const RunRequest = struct {
    seq: i64,
    /// `kind: "external"`: swala has none; run in a tab all the same.
    external: bool = false,
    title: []const u8 = "",
    /// Absolute.
    cwd: []const u8,
    /// At least one: the program.
    args: []const []const u8,
    /// A null value unsets.
    env: []const struct { name: []const u8, value: ?[]const u8 } = &.{},
};
/// How long `initialize`, a TCP connection, `launch`/`attach`, any other
/// request and `disconnect` may take, in milliseconds.
pub const initialize_ms = 10_000;
pub const connect_ms = 5_000;
pub const launch_ms = 30_000;
pub const request_ms = 10_000;
pub const disconnect_ms = 2_000;

/// What came in, in the caller's arena.
pub const Heard = union(enum) {
    /// `initialize` answered: requests go; `launch` or `attach` next.
    capabilities: Capabilities,
    /// The adapter's `initialized` event: breakpoints, then
    /// `configurationDone`.
    initialized,
    /// A request's answer. `body` is null when it sent none.
    response: struct { seq: u64, command: []const u8, success: bool, message: []const u8 = "", body: ?std.json.Value = null },
    /// A request with no answer in its time: given up, its answer dropped
    /// if it comes later.
    timed_out: struct { seq: u64, command: []const u8 },
    stopped: struct { reason: []const u8, thread_id: ?i64 = null, all_threads: bool = false, description: []const u8 = "", text: []const u8 = "" },
    output: struct { category: []const u8, text: []const u8 },
    exited: struct { code: ?i64 },
    terminated,
    /// Any other event, its body as sent.
    event: struct { name: []const u8, body: ?std.json.Value = null },
    /// The adapter asks for its program run in a terminal (#327): to be
    /// answered by `answer` (`processId`) or refused.
    run_in_terminal: RunRequest,
    /// Closed as asked (`disconnect`).
    ended,
    /// Closed otherwise: the adapter went away, broke the protocol or
    /// didn't answer `initialize`; why, in words.
    gone: []const u8,
};

const Pending = struct {
    command_buf: [max_command]u8,
    command_len: u8,
    timeout_ms: u32,
    /// When `tick` first saw it: its time counts from there.
    since: ?i64 = null,

    fn command(p: *const Pending) []const u8 {
        return p.command_buf[0..p.command_len];
    }
};

gpa: std.mem.Allocator,
state: State = .dead,
pid: ?linux.pid_t = null,
/// Its process as a child of zui's `Sources` (Windows), else null.
child: ?lsp.Pipes.Proc = null,
/// The adapter's input and output: one socket for TCP.
to: lsp.End = .none,
from: lsp.End = .none,
reader: framing.Reader = .{},
out: std.ArrayList(u8) = .empty,
/// Bytes of `out` already written.
written: usize = 0,
next_seq: u64 = 1,
pending: std.AutoArrayHashMapUnmanaged(u64, Pending) = .empty,
caps: Capabilities = .{},
/// A connection's start, as `tick` first saw it.
connect_since: ?i64 = null,
/// How the session ended, to be told by the next `readable` or `tick`.
told: ?enum { ended, gone } = null,
why_buf: [max_why]u8 = undefined,
why_len: usize = 0,
/// `max_out`; less in tests.
out_limit: usize = max_out,
/// The adapter's stderr when piped (#325), `.none` otherwise; what it
/// wrote, read by `readErrors`, waits in `errors` to be taken.
err: lsp.End = .none,
errors: std.ArrayList(u8) = .empty,
/// `initialize` says `supportsRunInTerminalRequest`, and the request is
/// heard (#327): an adapter swala started, not one over TCP.
run_in_terminal: bool = false,
/// Windows: the event a connection's socket sets (#679), made at the
/// first `connect` and kept until `deinit`, so what watches it never
/// holds a closed handle.
sock_event: ?*anyopaque = null,

pub fn init(gpa: std.mem.Allocator) Client {
    return .{ .gpa = gpa };
}

/// Frees everything; the adapter is killed if it still runs.
pub fn deinit(c: *Client) void {
    c.close();
    c.reader.deinit(c.gpa);
    c.out.deinit(c.gpa);
    c.pending.deinit(c.gpa);
    c.errors.deinit(c.gpa);
    if (windows) if (c.sock_event) |e| winsock.closeEvent(e);
    c.* = undefined;
}

/// Starts the adapter `argv` through `launch` and sends `initialize` for
/// `adapter_id` (the adapter's type: "lldb-dap", "debugpy").
pub fn start(c: *Client, launcher: Launch, argv: []const []const u8, adapter_id: []const u8) (LaunchError || error{OutOfMemory})!void {
    std.debug.assert(c.state == .dead);
    ignoreSigpipe();
    const p = try launcher.call(launcher.ctx, argv, launcher.tool);
    c.reset();
    c.pid = p.pid;
    c.child = p.child;
    c.to = p.to_server;
    c.from = p.from_server;
    c.err = p.errors;
    c.state = .initializing;
    c.run_in_terminal = true;
    try c.initialize(adapter_id);
}

pub const ConnectError = error{ OutOfMemory, Refused, Failed };

/// Connects to an adapter listening at `addr` (an IP address: no name
/// looked up, which could block) and sends `initialize` once connected.
pub fn connect(c: *Client, addr: std.Io.net.IpAddress, adapter_id: []const u8) ConnectError!void {
    std.debug.assert(c.state == .dead);
    if (windows) return c.connectWindows(addr, adapter_id);
    ignoreSigpipe();
    const family: u32 = switch (addr) {
        .ip4 => linux.AF.INET,
        .ip6 => linux.AF.INET6,
    };
    const rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Failed;
    const fd: i32 = @intCast(rc);
    const result = switch (addr) {
        .ip4 => |a| blk: {
            const sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) };
            break :blk linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
        },
        .ip6 => |a| blk: {
            const sa: linux.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, a.port), .flowinfo = a.flow, .addr = a.bytes, .scope_id = 0 };
            break :blk linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in6));
        },
    };
    const connected = switch (linux.errno(result)) {
        .SUCCESS => true,
        .INPROGRESS => false,
        .CONNREFUSED => {
            _ = linux.close(fd);
            return error.Refused;
        },
        else => |e| {
            log.info("adapter's address: {t}", .{e});
            _ = linux.close(fd);
            return error.Failed;
        },
    };
    c.reset();
    c.run_in_terminal = false;
    c.to = .{ .fd = fd };
    c.from = .{ .fd = fd };
    c.state = if (connected) .initializing else .connecting;
    try c.initialize(adapter_id);
}

/// Windows: a Winsock socket connecting, its events on `sock_event`; a
/// refusal comes later, through `writable` (Windows retries a refused
/// loopback connection for about 2 s).
fn connectWindows(c: *Client, addr: std.Io.net.IpAddress, adapter_id: []const u8) ConnectError!void {
    const ev = c.sock_event orelse winsock.makeEvent() orelse return error.Failed;
    c.sock_event = ev;
    const s = winsock.connect(addr, ev) catch return error.Failed;
    c.reset();
    c.run_in_terminal = false;
    c.to = .{ .socket = s };
    c.from = .{ .socket = s };
    c.state = .connecting;
    try c.initialize(adapter_id);
}

fn reset(c: *Client) void {
    c.reader.buf.clearRetainingCapacity();
    c.reader.taken = 0;
    c.out.clearRetainingCapacity();
    c.written = 0;
    c.pending.clearRetainingCapacity();
    c.caps = .{};
    c.connect_since = null;
    c.told = null;
    c.why_len = 0;
}

fn initialize(c: *Client, adapter_id: []const u8) error{OutOfMemory}!void {
    _ = c.send("initialize", .{
        .clientID = "swala",
        .clientName = "swala",
        .adapterID = adapter_id,
        .locale = "en",
        .linesStartAt1 = true,
        .columnsStartAt1 = true,
        .pathFormat = "path",
        .supportsVariableType = true,
        .supportsRunInTerminalRequest = c.run_in_terminal,
        .supportsStartDebuggingRequest = false,
    }, initialize_ms) catch |e| switch (e) {
        error.OutOfMemory => {
            c.close();
            return error.OutOfMemory;
        },
        // The first request: never past these.
        error.TooMany, error.NotReady => unreachable,
    };
}

pub const RequestError = error{
    OutOfMemory,
    /// `max_pending` requests wait already.
    TooMany,
    /// No session, or one that isn't past `initialize` (or is closing).
    NotReady,
};

/// Sends `command` with `arguments` (any JSON-able value, null for none),
/// answered by a `Heard.response` with its seq, or `Heard.timed_out`
/// after `timeout_ms`. Returns the request's seq.
pub fn request(c: *Client, command: []const u8, arguments: anytype, timeout_ms: u32) RequestError!u64 {
    if (c.state != .ready) return error.NotReady;
    return c.send(command, arguments, timeout_ms);
}

/// `launch` with the configuration's arguments (#325 makes them).
pub fn launch(c: *Client, arguments: std.json.Value) RequestError!u64 {
    return c.request("launch", arguments, launch_ms);
}

/// `attach` with the configuration's arguments.
pub fn attach(c: *Client, arguments: std.json.Value) RequestError!u64 {
    return c.request("attach", arguments, launch_ms);
}

/// `configurationDone`, when the adapter does it: after `initialized`
/// and the breakpoints. Null when it doesn't.
pub fn configurationDone(c: *Client) RequestError!?u64 {
    if (!c.caps.configuration_done) return null;
    return try c.request("configurationDone", null, request_ms);
}

/// Ends the session: `disconnect` sent (the debuggee ended too when
/// `terminate_debuggee` and the adapter can), then closed once it's
/// answered or `disconnect_ms` pass (`Heard.ended`). Before `initialize`
/// is answered, closed at once.
pub fn disconnect(c: *Client, terminate_debuggee: bool) error{OutOfMemory}!void {
    switch (c.state) {
        .dead, .disconnecting => return,
        .connecting, .initializing => return c.finish(.ended, ""),
        .ready => {},
    }
    const sent = if (c.caps.terminate_debuggee)
        c.send("disconnect", .{ .terminateDebuggee = terminate_debuggee }, disconnect_ms)
    else
        c.send("disconnect", null, disconnect_ms);
    _ = sent catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany, error.NotReady => return c.finish(.ended, ""),
    };
    if (c.state == .ready) c.state = .disconnecting;
}

/// Whether output waits to be written (or a connection to be made):
/// watch the adapter's input.
pub fn wantsWrite(c: *const Client) bool {
    return c.state == .connecting or (c.state != .dead and c.written < c.out.items.len);
}

/// Each frame, with the time in milliseconds: requests past their time
/// given up, and how the session ended told.
pub fn tick(c: *Client, now_ms: i64, out: *std.ArrayList(Heard), arena: std.mem.Allocator) error{OutOfMemory}!void {
    defer c.tell(arena, out) catch {};
    if (c.state == .connecting) {
        const since = c.connect_since orelse now_ms;
        c.connect_since = since;
        if (now_ms - since > connect_ms) return c.finish(.gone, "the adapter didn't accept the connection in time");
    }
    var i: usize = 0;
    while (i < c.pending.count()) {
        const seq = c.pending.keys()[i];
        const p = &c.pending.values()[i];
        const since = p.since orelse now_ms;
        p.since = since;
        if (now_ms - since <= p.timeout_ms) {
            i += 1;
            continue;
        }
        const command = try arena.dupe(u8, p.command());
        c.pending.orderedRemoveAt(i);
        if (std.mem.eql(u8, command, "initialize")) return c.finish(.gone, "the adapter didn't answer initialize in time");
        if (std.mem.eql(u8, command, "disconnect")) return c.finish(.ended, "");
        log.info("{s} ({d}) not answered in {d} ms; given up", .{ command, seq, p.timeout_ms });
        try out.append(arena, .{ .timed_out = .{ .seq = seq, .command = command } });
    }
    try c.tell(arena, out);
}

/// Reads what the adapter wrote, to where it would block (at most
/// `max_read`), and adds what it means to `out` (in `arena`).
pub fn readable(c: *Client, arena: std.mem.Allocator, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    defer c.tell(arena, out) catch {};
    if (c.state == .dead or c.state == .connecting) return;
    var buf: [64 << 10]u8 = undefined;
    var total: usize = 0;
    while (total < max_read) {
        const rc = c.from.read(&buf) catch |e| switch (e) {
            error.WouldBlock => break,
            error.Failed => return c.finishFmt(.gone, "reading the adapter: {t}", .{e}),
        };
        if (rc == 0) return c.finish(if (c.state == .disconnecting) .ended else .gone, "the adapter closed its output");
        total += rc;
        try c.take(arena, buf[0..rc], out);
        if (c.state == .dead) return;
    }
    try c.tell(arena, out);
}

/// `bytes` as read from the adapter: framed, each message handled.
pub fn take(c: *Client, arena: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    c.reader.feed(c.gpa, bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return c.finishFmt(.gone, "the adapter sent a message too big ({t})", .{e}),
    };
    while (c.state != .dead) {
        const body = (c.reader.next() catch |e| return c.finishFmt(.gone, "the adapter sent what isn't a message ({t})", .{e})) orelse break;
        try c.handle(arena, body, out);
    }
}

/// Writes what waits, to where it would block; a connection being made
/// is checked first. An adapter gone, or one not reading while
/// `out_limit` waits, ends the session.
pub fn writable(c: *Client) void {
    if (windows and c.state == .connecting) switch (winsock.connectResult(c.to.socket)) {
        .pending => return,
        .connected => c.state = .initializing,
        .failed => |code| return c.finishFmt(.gone, "couldn't connect to the adapter: {s}", .{winsock.words(code)}),
    };
    if (!windows and c.state == .connecting) {
        // Linux says no error while the connection is still being made:
        // it's made once the socket is writable (#353 review).
        var pfd = [_]linux.pollfd{.{ .fd = c.to.fdOf(), .events = linux.POLL.OUT, .revents = 0 }};
        const ready = linux.poll(&pfd, 1, 0);
        if (linux.errno(ready) != .SUCCESS or ready == 0) return;
        var err: i32 = 0;
        var len: linux.socklen_t = @sizeOf(i32);
        if (linux.errno(linux.getsockopt(c.to.fdOf(), linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&err), &len)) != .SUCCESS) return c.finish(.gone, "the adapter's connection failed");
        if (err == @backingInt(linux.E.INPROGRESS)) return;
        if (err != 0) return c.finishFmt(.gone, "couldn't connect to the adapter: {t}", .{@as(linux.E, @fromBackingInt(@intCast(err)))});
        c.state = .initializing;
    }
    while (c.state != .dead and c.written < c.out.items.len) {
        const left = c.out.items[c.written..];
        c.written += c.to.write(left) catch |e| switch (e) {
            error.WouldBlock => break,
            error.Broken, error.Failed => return c.finishFmt(.gone, "writing to the adapter: {t}", .{e}),
        };
    }
    if (c.written == c.out.items.len) {
        c.out.clearRetainingCapacity();
        c.written = 0;
    } else if (c.out.items.len - c.written > c.out_limit) {
        c.finishFmt(.gone, "the adapter stopped reading ({d} bytes waiting)", .{c.out.items.len - c.written});
    }
}

/// Closes the session without a word: the adapter killed if it's
/// swala's, the connection closed. Nothing is told.
pub fn close(c: *Client) void {
    // What it wrote last is kept for `errors`: why it went away.
    c.readErrors();
    var p: lsp.Pipes = .{ .to_server = c.to, .from_server = c.from, .errors = c.err, .pid = c.pid, .child = c.child };
    p.end();
    c.to = .none;
    c.from = .none;
    c.err = .none;
    c.pid = null;
    c.child = null;
    c.state = .dead;
    c.pending.clearRetainingCapacity();
    c.out.clearRetainingCapacity();
    c.written = 0;
}

/// Reads what the adapter wrote to its stderr into `errors` (at most
/// `lsp.max_errors` waiting), without blocking.
pub fn readErrors(c: *Client) void {
    lsp.readErrorsFrom(c.gpa, &c.err, &c.errors);
}

/// Why the session ended badly ("" while it runs or when it ended as
/// asked).
pub fn why(c: *const Client) []const u8 {
    return c.why_buf[0..c.why_len];
}

fn finish(c: *Client, how: @TypeOf(c.told), text: []const u8) void {
    const n = @min(text.len, max_why);
    @memcpy(c.why_buf[0..n], text[0..n]);
    c.why_len = n;
    if (how == .gone) log.warn("debug adapter: {s}; stopped", .{text});
    c.close();
    c.told = how;
}

fn finishFmt(c: *Client, how: @TypeOf(c.told), comptime fmt: []const u8, args: anytype) void {
    var buf: [max_why]u8 = undefined;
    c.finish(how, std.fmt.bufPrint(&buf, fmt, args) catch buf[0..]);
}

/// Tells how the session ended, once.
fn tell(c: *Client, arena: std.mem.Allocator, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    const how = c.told orelse return;
    try out.append(arena, switch (how) {
        .ended => .ended,
        .gone => .{ .gone = try arena.dupe(u8, c.why()) },
    });
    c.told = null;
}

// --- what goes out

fn send(c: *Client, command: []const u8, arguments: anytype, timeout_ms: u32) RequestError!u64 {
    if (c.state == .dead) return error.NotReady;
    if (command.len > max_command) unreachable; // swala's own names
    if (c.pending.count() >= max_pending) return error.TooMany;
    try c.pending.ensureUnusedCapacity(c.gpa, 1);
    const seq = c.next_seq;
    var body: std.Io.Writer.Allocating = .init(c.gpa);
    defer body.deinit();
    const w = &body.writer;
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    (if (@TypeOf(arguments) == @TypeOf(null))
        std.json.Stringify.value(.{ .seq = seq, .type = "request", .command = command }, opts, w)
    else
        std.json.Stringify.value(.{ .seq = seq, .type = "request", .command = command, .arguments = arguments }, opts, w)) catch return error.OutOfMemory;
    c.compact();
    try framing.write(c.gpa, &c.out, body.written());
    c.next_seq += 1;
    var p: Pending = .{ .command_buf = undefined, .command_len = @intCast(command.len), .timeout_ms = timeout_ms };
    @memcpy(p.command_buf[0..command.len], command);
    c.pending.putAssumeCapacity(seq, p);
    c.writable();
    return seq;
}

/// Answers the adapter's request `seq` (`command`) with a refusal.
fn refuse(c: *Client, seq: i64, command: []const u8, reason: []const u8) error{OutOfMemory}!void {
    return c.answer(seq, command, false, reason, null);
}

/// Answers the adapter's request `seq` (`command`): `body` on success,
/// `message` (words) on a refusal. Nothing once the session is closed.
pub fn answer(c: *Client, seq: i64, command: []const u8, success: bool, message: []const u8, body_value: anytype) error{OutOfMemory}!void {
    if (!c.to.isOpen()) return;
    var body: std.Io.Writer.Allocating = .init(c.gpa);
    defer body.deinit();
    std.json.Stringify.value(.{
        .seq = c.next_seq,
        .type = "response",
        .request_seq = seq,
        .success = success,
        .command = command,
        .message = message,
        .body = body_value,
    }, .{ .emit_null_optional_fields = false }, &body.writer) catch return error.OutOfMemory;
    c.compact();
    try framing.write(c.gpa, &c.out, body.written());
    c.next_seq += 1;
    c.writable();
}

/// Drops what was written from the front of `out`: an adapter that reads
/// slowly but never catches up doesn't keep every message ever sent
/// (#353 review).
fn compact(c: *Client) void {
    if (c.written == 0) return;
    const left = c.out.items.len - c.written;
    std.mem.copyForwards(u8, c.out.items[0..left], c.out.items[c.written..]);
    c.out.shrinkRetainingCapacity(left);
    c.written = 0;
}

// --- what comes in

fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: std.json.Value, key: []const u8) ?i64 {
    const x = get(v, key) orelse return null;
    return if (x == .integer) x.integer else null;
}

fn flag(v: std.json.Value, key: []const u8) bool {
    const x = get(v, key) orelse return false;
    return x == .bool and x.bool;
}

/// `s` cut to at most `n` bytes, at a character's start.
fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var end = n;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return s[0..end];
}

fn handle(c: *Client, arena: std.mem.Allocator, body: []const u8, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    const msg = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return c.finish(.gone, "the adapter sent what isn't JSON"),
    };
    const kind = str(msg, "type") orelse return c.finish(.gone, "the adapter sent what isn't a DAP message");
    if (std.mem.eql(u8, kind, "response")) return c.response(arena, msg, out);
    if (std.mem.eql(u8, kind, "event")) return c.event(arena, msg, out);
    if (std.mem.eql(u8, kind, "request")) {
        const seq = int(msg, "seq") orelse return c.finish(.gone, "the adapter sent a request without a seq");
        const command = str(msg, "command") orelse "";
        if (std.mem.eql(u8, command, "runInTerminal")) {
            if (!c.run_in_terminal) return c.refuse(seq, command, "swala runs programs only for debuggers it started");
            var reason: []const u8 = "";
            if (try runRequest(arena, seq, get(msg, "arguments") orelse .null, &reason)) |req| return out.append(arena, .{ .run_in_terminal = req });
            log.info("the adapter's runInTerminal refused: {s}", .{reason});
            return c.refuse(seq, command, reason);
        }
        log.info("the adapter asked for {s}; refused", .{cut(command, max_command)});
        return c.refuse(seq, cut(command, max_command), "swala doesn't do this yet");
    }
    log.debug("the adapter sent a {s}; left alone", .{cut(kind, 32)});
}

/// A `runInTerminal`'s arguments checked into a `RunRequest`, in
/// `arena`; null with `why` when refused.
fn runRequest(arena: std.mem.Allocator, seq: i64, args: std.json.Value, reason: *[]const u8) error{OutOfMemory}!?RunRequest {
    if (args != .object) {
        reason.* = "its arguments aren't an object";
        return null;
    }
    if (flag(args, "argsCanBeInterpretedByShell")) {
        reason.* = "swala runs the arguments as a program, not through a shell";
        return null;
    }
    const cwd = str(args, "cwd") orelse {
        reason.* = "it names no folder to run in";
        return null;
    };
    if (!localAbsolute(builtin.os.tag, cwd)) {
        reason.* = "its folder isn't an absolute path";
        return null;
    }
    const list = get(args, "args") orelse .null;
    if (list != .array or list.array.items.len == 0) {
        reason.* = "it names no program";
        return null;
    }
    if (list.array.items.len > max_run_args) {
        reason.* = "it has too many arguments";
        return null;
    }
    const out = try arena.alloc([]const u8, list.array.items.len);
    var bytes: usize = 0;
    for (list.array.items, out) |x, *o| {
        if (x != .string or std.mem.indexOfScalar(u8, x.string, 0) != null) {
            reason.* = "an argument isn't text";
            return null;
        }
        bytes += x.string.len;
        if (bytes > max_run_bytes) {
            reason.* = "its arguments are too long";
            return null;
        }
        o.* = x.string;
    }
    if (out[0].len == 0) {
        reason.* = "it names no program";
        return null;
    }
    const Env = @typeInfo(@FieldType(RunRequest, "env")).pointer.child;
    var env: std.ArrayList(Env) = .empty;
    if (get(args, "env")) |e| if (e != .null) {
        if (e != .object) {
            reason.* = "its environment isn't an object";
            return null;
        }
        if (e.object.count() > max_run_env) {
            reason.* = "its environment is too big";
            return null;
        }
        var it = e.object.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null) {
                reason.* = "an environment name isn't one";
                return null;
            }
            const value: ?[]const u8 = switch (kv.value_ptr.*) {
                .null => null,
                .string => |v| if (std.mem.indexOfScalar(u8, v, 0) != null) {
                    reason.* = "an environment value isn't text";
                    return null;
                } else v,
                else => {
                    reason.* = "an environment value isn't text";
                    return null;
                },
            };
            bytes += name.len + if (value) |v| v.len else 0;
            if (bytes > max_run_bytes) {
                reason.* = "its environment is too big";
                return null;
            }
            try env.append(arena, .{ .name = name, .value = value });
        }
    };
    // The title shown on the tab: printable, one line.
    const raw = cut(str(args, "title") orelse "", max_run_title);
    const title = try @import("../decorations.zig").clean(arena, raw, max_run_title);
    const kind = str(args, "kind") orelse "integrated";
    return .{ .seq = seq, .external = std.mem.eql(u8, kind, "external"), .title = title, .cwd = cwd, .args = out, .env = env.items };
}

fn response(c: *Client, arena: std.mem.Allocator, msg: std.json.Value, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    const at = int(msg, "request_seq") orelse return c.finish(.gone, "the adapter answered without a request_seq");
    if (at < 1) return; // none of ours
    const seq: u64 = @intCast(at);
    // Not waited for: given up already, or never asked.
    const kv = c.pending.fetchOrderedRemove(seq) orelse return log.debug("an answer to {d}, not waited for; dropped", .{seq});
    const command = try arena.dupe(u8, kv.value.command());
    const success = flag(msg, "success");
    const message = cut(str(msg, "message") orelse "", max_output);
    const b = get(msg, "body");
    if (std.mem.eql(u8, command, "initialize")) {
        if (!success) {
            var buf: [max_why]u8 = undefined;
            return c.finish(.gone, std.fmt.bufPrint(&buf, "the adapter refused initialize: {s}", .{cut(message, 100)}) catch buf[0..]);
        }
        const caps = b orelse .null;
        c.caps = .{
            .configuration_done = flag(caps, "supportsConfigurationDoneRequest"),
            .terminate = flag(caps, "supportsTerminateRequest"),
            .terminate_debuggee = flag(caps, "supportTerminateDebuggee"),
            .restart = flag(caps, "supportsRestartRequest"),
            .conditional_breakpoints = flag(caps, "supportsConditionalBreakpoints"),
            .hit_conditional_breakpoints = flag(caps, "supportsHitConditionalBreakpoints"),
            .log_points = flag(caps, "supportsLogPoints"),
            .function_breakpoints = flag(caps, "supportsFunctionBreakpoints"),
            .evaluate_for_hovers = flag(caps, "supportsEvaluateForHovers"),
            .set_variable = flag(caps, "supportsSetVariable"),
        };
        if (c.state == .initializing) c.state = .ready;
        return out.append(arena, .{ .capabilities = c.caps });
    }
    if (std.mem.eql(u8, command, "disconnect")) return c.finish(.ended, "");
    try out.append(arena, .{ .response = .{ .seq = seq, .command = command, .success = success, .message = message, .body = b } });
}

fn event(c: *Client, arena: std.mem.Allocator, msg: std.json.Value, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    _ = c;
    const name = str(msg, "event") orelse return log.debug("an event without a name; dropped", .{});
    const b = get(msg, "body") orelse .null;
    const h: Heard = if (std.mem.eql(u8, name, "initialized"))
        .initialized
    else if (std.mem.eql(u8, name, "stopped"))
        .{ .stopped = .{
            .reason = cut(str(b, "reason") orelse "", 64),
            .thread_id = int(b, "threadId"),
            .all_threads = flag(b, "allThreadsStopped"),
            .description = cut(str(b, "description") orelse "", max_output),
            .text = cut(str(b, "text") orelse "", max_output),
        } }
    else if (std.mem.eql(u8, name, "output"))
        .{ .output = .{ .category = cut(str(b, "category") orelse "console", 64), .text = cut(str(b, "output") orelse "", max_output) } }
    else if (std.mem.eql(u8, name, "exited"))
        .{ .exited = .{ .code = int(b, "exitCode") } }
    else if (std.mem.eql(u8, name, "terminated"))
        .terminated
    else
        .{ .event = .{ .name = cut(name, 64), .body = get(msg, "body") } };
    try out.append(arena, h);
}

var old: linux.Sigaction = undefined;

/// A write to an adapter gone is EPIPE, not a signal ending swala.
fn ignoreSigpipe() void {
    if (builtin.os.tag != .linux) return;
    _ = linux.sigaction(.PIPE, null, &old);
    if (old.handler.handler != linux.SIG.DFL) return;
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ign, null);
}

// --- tests

const testing = std.testing;

/// A local absolute path's start in tests: on Windows a drive's (#679).
const test_root = if (@import("builtin").os.tag == .windows) "C:/" else "/";
const Fake = @import("../lsp/test_server.zig").Fake;

/// What a test's client and fake adapter share.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    f: Fake,
    c: Client,
    heard: std.ArrayList(Heard) = .empty,
    now: i64 = 1000,

    fn init(r: *Rig) void {
        r.* = .{ .arena = .init(testing.allocator), .f = .init(testing.allocator), .c = .init(testing.allocator) };
    }

    fn deinit(r: *Rig) void {
        r.c.deinit();
        r.f.deinit();
        r.arena.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    /// Bytes moved both ways until nothing moves.
    fn pump(r: *Rig) !void {
        var rounds: usize = 0;
        while (rounds < 10_000) : (rounds += 1) {
            r.f.flush();
            const before = .{ r.heard.items.len, r.f.queued.items.len, r.c.out.items.len - r.c.written, r.c.state };
            try r.c.readable(r.a(), &r.heard);
            r.c.writable();
            try r.c.tick(r.now, &r.heard, r.a());
            r.f.flush();
            const after = .{ r.heard.items.len, r.f.queued.items.len, r.c.out.items.len - r.c.written, r.c.state };
            if (std.meta.eql(before, after)) break;
        }
    }

    /// Time passes by `ms`, then a frame.
    fn wait(r: *Rig, ms: i64) !void {
        r.now += ms;
        try r.pump();
    }

    fn send(r: *Rig, comptime fmt: []const u8, args: anytype) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), fmt, args));
        try r.pump();
    }

    /// The requests the client sent since last asked, `command`'s.
    fn asked(r: *Rig, command: []const u8) ![]std.json.Value {
        var out: std.ArrayList(std.json.Value) = .empty;
        for (try r.f.received()) |m| if (str(m, "command")) |n| if (std.mem.eql(u8, n, command)) try out.append(r.a(), m);
        return out.items;
    }

    /// Answers `msg` (a request) with `body` (JSON).
    fn answer(r: *Rig, msg: std.json.Value, success: bool, body: []const u8) !void {
        try r.send("{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":{},\"command\":\"{s}\",\"body\":{s}}}", .{ int(msg, "seq").?, success, str(msg, "command").?, body });
    }

    /// Started and `initialize` answered with `caps`.
    fn ready(r: *Rig, caps: []const u8) !void {
        try r.c.start(r.f.launch(), &.{"fake-dap"}, "fake");
        try r.pump();
        const init_ = (try r.asked("initialize"))[0];
        try r.answer(init_, true, caps);
        if (r.c.state != .ready) return error.NotReady;
    }

    fn last(r: *Rig) Heard {
        return r.heard.items[r.heard.items.len - 1];
    }
};

const full_caps = "{\"supportsConfigurationDoneRequest\":true,\"supportTerminateDebuggee\":true,\"supportsConditionalBreakpoints\":true}";

test "dap (#323): initialize, then the adapter's capabilities; launch, initialized, configurationDone, events, disconnect" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake-dap"}, "lldb-dap");
    try r.pump();
    try testing.expectEqual(.initializing, r.c.state);
    const init_ = (try r.asked("initialize"))[0];
    try testing.expectEqual(1, int(init_, "seq").?);
    try testing.expectEqualStrings("request", str(init_, "type").?);
    const args = get(init_, "arguments").?;
    try testing.expectEqualStrings("lldb-dap", str(args, "adapterID").?);
    try testing.expectEqualStrings("swala", str(args, "clientID").?);
    try testing.expect(flag(args, "linesStartAt1") and flag(args, "columnsStartAt1"));
    try testing.expectEqualStrings("path", str(args, "pathFormat").?);
    // Before initialize is answered: nothing else goes.
    try testing.expectError(error.NotReady, r.c.request("threads", null, request_ms));
    try r.answer(init_, true, full_caps);
    try testing.expectEqual(.ready, r.c.state);
    const caps = r.last().capabilities;
    try testing.expect(caps.configuration_done and caps.terminate_debuggee and caps.conditional_breakpoints);
    try testing.expect(!caps.log_points);

    const program = try std.json.parseFromSliceLeaky(std.json.Value, r.a(), "{\"program\":\"/bin/true\",\"stopOnEntry\":true}", .{});
    const launch_seq = try r.c.launch(program);
    try r.pump();
    const l = (try r.asked("launch"))[0];
    try testing.expectEqual(launch_seq, @as(u64, @intCast(int(l, "seq").?)));
    try testing.expectEqualStrings("/bin/true", str(get(l, "arguments").?, "program").?);
    try r.send("{{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}}", .{});
    try testing.expectEqual(Heard.initialized, r.last());
    const done = (try r.c.configurationDone()).?;
    try r.pump();
    const cd = (try r.asked("configurationDone"))[0];
    try testing.expect(get(cd, "arguments") == null);
    // Answered out of order: each matched by request_seq.
    try r.answer(cd, true, "{}");
    try testing.expectEqual(done, r.last().response.seq);
    try testing.expectEqualStrings("configurationDone", r.last().response.command);
    try r.answer(l, true, "null");
    try testing.expectEqual(launch_seq, r.last().response.seq);
    try testing.expectEqualStrings("launch", r.last().response.command);
    try testing.expect(r.last().response.success);

    // Events.
    try r.send("{{\"seq\":3,\"type\":\"event\",\"event\":\"output\",\"body\":{{\"category\":\"stdout\",\"output\":\"hi\\n\"}}}}", .{});
    try testing.expectEqualStrings("stdout", r.last().output.category);
    try testing.expectEqualStrings("hi\n", r.last().output.text);
    try r.send("{{\"seq\":4,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"breakpoint\",\"threadId\":7,\"allThreadsStopped\":true}}}}", .{});
    try testing.expectEqualStrings("breakpoint", r.last().stopped.reason);
    try testing.expectEqual(7, r.last().stopped.thread_id.?);
    try testing.expect(r.last().stopped.all_threads);
    try r.send("{{\"seq\":5,\"type\":\"event\",\"event\":\"thread\",\"body\":{{\"reason\":\"started\",\"threadId\":8}}}}", .{});
    try testing.expectEqualStrings("thread", r.last().event.name);
    try testing.expectEqual(8, int(r.last().event.body.?, "threadId").?);
    try r.send("{{\"seq\":6,\"type\":\"event\",\"event\":\"exited\",\"body\":{{\"exitCode\":3}}}}", .{});
    try testing.expectEqual(3, r.last().exited.code.?);
    try r.send("{{\"seq\":7,\"type\":\"event\",\"event\":\"terminated\"}}", .{});
    try testing.expectEqual(Heard.terminated, r.last());

    // A request of any other kind, answered with its body.
    const t = try r.c.request("threads", null, request_ms);
    try r.pump();
    const th = (try r.asked("threads"))[0];
    try r.answer(th, true, "{\"threads\":[{\"id\":7,\"name\":\"main\"}]}");
    try testing.expectEqual(t, r.last().response.seq);
    try testing.expectEqual(1, get(r.last().response.body.?, "threads").?.array.items.len);

    // Disconnect: the debuggee asked to end too; closed once answered.
    try r.c.disconnect(true);
    try r.pump();
    try testing.expectEqual(.disconnecting, r.c.state);
    const d = (try r.asked("disconnect"))[0];
    try testing.expect(flag(get(d, "arguments").?, "terminateDebuggee"));
    try r.answer(d, true, "{}");
    try testing.expectEqual(.dead, r.c.state);
    try testing.expectEqual(Heard.ended, r.last());
    try testing.expectEqualStrings("", r.c.why());
}

test "dap (#323): an adapter that never answers never holds the frames: requests given up, initialize and disconnect end it" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // given up: warned
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    // initialize unanswered: gone after its time, not before.
    try r.c.start(r.f.launch(), &.{"fake-dap"}, "fake");
    try r.pump();
    try r.wait(initialize_ms);
    try testing.expectEqual(.initializing, r.c.state);
    try r.wait(1);
    try testing.expectEqual(.dead, r.c.state);
    try testing.expectEqualStrings("the adapter didn't answer initialize in time", r.last().gone);

    // A request unanswered: given up, the session kept; its late answer
    // dropped.
    var s: Rig = undefined;
    s.init();
    defer s.deinit();
    try s.ready("{}");
    const seq = try s.c.request("threads", null, 500);
    try s.pump();
    const th = (try s.asked("threads"))[0];
    try s.wait(501);
    try testing.expectEqual(seq, s.last().timed_out.seq);
    try testing.expectEqualStrings("threads", s.last().timed_out.command);
    try testing.expectEqual(.ready, s.c.state);
    const n = s.heard.items.len;
    try s.answer(th, true, "{}");
    try testing.expectEqual(n, s.heard.items.len);
    // An answer to nothing asked: dropped too.
    try s.send("{{\"seq\":9,\"type\":\"response\",\"request_seq\":4242,\"success\":true,\"command\":\"x\"}}", .{});
    try testing.expectEqual(n, s.heard.items.len);
    // configurationDone: not sent when the adapter doesn't do it.
    try testing.expectEqual(null, try s.c.configurationDone());
    // disconnect unanswered: closed anyway.
    try s.c.disconnect(false);
    try s.pump();
    const d = (try s.asked("disconnect"))[0];
    try testing.expect(get(d, "arguments") == null); // no terminateDebuggee without the capability
    try s.wait(disconnect_ms + 1);
    try testing.expectEqual(.dead, s.c.state);
    try testing.expectEqual(Heard.ended, s.last());
}

test "dap (#323): what isn't DAP ends the session, said; the adapter going away too" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    // Bodies framed by the fake; raw bytes as they are.
    const cases = [_]struct { body: ?[]const u8 = null, raw: []const u8 = "", why: []const u8 }{
        .{ .body = "not", .why = "the adapter sent what isn't JSON" },
        .{ .body = "{}", .why = "the adapter sent what isn't a DAP message" },
        .{ .body = "[]", .why = "the adapter sent what isn't a DAP message" },
        .{ .body = "{\"type\":3}", .why = "the adapter sent what isn't a DAP message" },
        .{ .raw = "Content-Length: x\r\n\r\n", .why = "the adapter sent what isn't a message (Malformed)" },
        .{ .raw = "Content-Length: 99999999999\r\n\r\n", .why = "the adapter sent what isn't a message (TooLarge)" },
        .{ .body = "{\"type\":\"response\",\"success\":true}", .why = "the adapter answered without a request_seq" },
        .{ .body = "{\"type\":\"request\",\"command\":\"runInTerminal\"}", .why = "the adapter sent a request without a seq" },
    };
    for (cases) |cs| {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready("{}");
        if (cs.body) |b| try r.f.send(b) else try r.f.sendRaw(cs.raw);
        try r.pump();
        try testing.expectEqual(.dead, r.c.state);
        try testing.expectEqualStrings(cs.why, r.last().gone);
        try testing.expectEqualStrings(cs.why, r.c.why());
    }
    // initialize refused.
    var q: Rig = undefined;
    q.init();
    defer q.deinit();
    try q.c.start(q.f.launch(), &.{"fake-dap"}, "fake");
    try q.pump();
    try q.answer((try q.asked("initialize"))[0], false, "null");
    try testing.expectEqual(.dead, q.c.state);
    try testing.expect(std.mem.startsWith(u8, q.last().gone, "the adapter refused initialize"));
    // Gone: its output closed.
    var g: Rig = undefined;
    g.init();
    defer g.deinit();
    try g.ready("{}");
    g.f.closeOut();
    try g.pump();
    try testing.expectEqual(.dead, g.c.state);
    try testing.expectEqualStrings("the adapter closed its output", g.last().gone);
    // Not reading: past the limit, given up.
    var d: Rig = undefined;
    d.init();
    defer d.deinit();
    try d.ready("{}");
    d.c.out_limit = 1024;
    d.f.deaf = true;
    while (d.c.state == .ready) _ = try d.c.request("evaluate", .{ .expression = @as([]const u8, &@as([512]u8, @splat('x'))) }, request_ms);
    try d.pump();
    try testing.expect(std.mem.startsWith(u8, d.last().gone, "the adapter stopped reading"));
}

test "dap (#323): the adapter's own requests refused; output cut at a character; too many requests refused" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready("{}");
    try r.send("{{\"seq\":40,\"type\":\"request\",\"command\":\"startDebugging\",\"arguments\":{{}}}}", .{});
    try r.pump();
    var got: ?std.json.Value = null;
    for (try r.f.received()) |m| if (std.mem.eql(u8, str(m, "type").?, "response")) {
        got = m;
    };
    const ans = got.?;
    try testing.expectEqual(40, int(ans, "request_seq").?);
    try testing.expect(!flag(ans, "success"));
    try testing.expectEqualStrings("startDebugging", str(ans, "command").?);
    try testing.expectEqual(.ready, r.c.state);
    // Output past max_output: cut before a character it would split.
    const text = try r.a().alloc(u8, max_output + 1);
    @memset(text, 'a');
    @memcpy(text[max_output - 1 ..][0..2], "é");
    try r.send("{{\"seq\":41,\"type\":\"event\",\"event\":\"output\",\"body\":{{\"output\":\"{s}\"}}}}", .{text});
    try testing.expectEqual(max_output - 1, r.last().output.text.len);
    try testing.expectEqualStrings("console", r.last().output.category);
    // Too many waiting.
    r.c.out_limit = std.math.maxInt(usize);
    r.f.deaf = true;
    for (0..max_pending) |_| _ = try r.c.request("threads", null, request_ms);
    try testing.expectError(error.TooMany, r.c.request("threads", null, request_ms));
}

test "dap (#323): over TCP: connected without blocking, initialize sent; a port nobody listens on refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sock = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(sock));
    const listener: i32 = @intCast(sock);
    defer _ = linux.close(listener);
    var sa: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(listener, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(listener, 1)));
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.getsockname(listener, @ptrCast(&sa), &len)));
    const port = std.mem.bigToNative(u16, sa.port);

    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.connect(.{ .ip4 = .loopback(port) }, "debugpy");
    try testing.expect(r.c.state == .connecting or r.c.state == .initializing);
    if (r.c.state == .connecting) try testing.expect(r.c.wantsWrite());
    const accepted = linux.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
    try testing.expectEqual(.SUCCESS, linux.errno(accepted));
    // The fake's ends: one socket, twice.
    r.f.in = .{ .fd = @intCast(accepted) };
    r.f.out = .{ .fd = @intCast(linux.dup(r.f.in.fd)) };
    try r.pump();
    try testing.expectEqual(.initializing, r.c.state);
    const init_ = (try r.asked("initialize"))[0];
    try testing.expectEqualStrings("debugpy", str(get(init_, "arguments").?, "adapterID").?);
    try r.answer(init_, true, "{}");
    try testing.expectEqual(.ready, r.c.state);
    try r.c.disconnect(false);
    try r.pump();
    try r.answer((try r.asked("disconnect"))[0], true, "{}");
    try testing.expectEqual(Heard.ended, r.last());

    // Nobody there: refused at once or when the connection fails.
    var n: Rig = undefined;
    n.init();
    defer n.deinit();
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    _ = linux.close(listener);
    if (n.c.connect(.{ .ip4 = .loopback(port) }, "debugpy")) {
        try n.pump();
        try testing.expectEqual(.dead, n.c.state);
        try testing.expect(std.mem.startsWith(u8, n.last().gone, "couldn't connect to the adapter"));
    } else |e| try testing.expectEqual(error.Refused, e);
}

test "dap (#679): over TCP on Windows: connected without blocking, initialize sent, answered; a port nobody listens on refused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const l = try winsock.Listener.open();
    var listening = true;
    defer if (listening) l.close();
    const ev = winsock.makeEvent() orelse return error.Failed;
    defer winsock.closeEvent(ev);

    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.connect(.{ .ip4 = .loopback(l.port) }, "debugpy");
    // A loopback connection may be made at once.
    try testing.expect(r.c.state == .connecting or r.c.state == .initializing);
    try testing.expect(r.c.sock_event != null);
    const accepted = try l.accept(ev);
    // The fake's ends: one socket, twice; closed once (its `out` let go
    // of first).
    r.f.in = .{ .socket = accepted };
    r.f.out = .{ .socket = accepted };
    defer r.f.out = .none;
    // The connection told through the event, a moment later.
    var waited: usize = 0;
    while (r.c.state == .connecting and waited < 200) : (waited += 1) {
        try r.pump();
        if (r.c.state == .connecting) try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(.initializing, r.c.state);
    const init_ = blk: {
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            try r.pump();
            const a = try r.asked("initialize");
            if (a.len > 0) break :blk a[0];
            try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
        }
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings("debugpy", str(get(init_, "arguments").?, "adapterID").?);
    try r.answer(init_, true, "{}");
    var tries: usize = 0;
    while (r.c.state != .ready and tries < 200) : (tries += 1) {
        try r.pump();
        if (r.c.state != .ready) try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(.ready, r.c.state);

    // Nobody there: refused when the connection fails (Windows tries a
    // refused loopback port again for about two seconds).
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    const port = l.port;
    l.close();
    listening = false;
    var n: Rig = undefined;
    n.init();
    defer n.deinit();
    try n.c.connect(.{ .ip4 = .loopback(port) }, "debugpy");
    var polls: usize = 0;
    while (n.c.state == .connecting and polls < 500) : (polls += 1) {
        try n.pump();
        if (n.c.state == .connecting) try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    }
    try testing.expectEqual(.dead, n.c.state);
    try testing.expectEqualStrings("couldn't connect to the adapter: connection refused", n.last().gone);
}

test "dap (#679): a real adapter process over stdio (Linux and Windows): initialized, ready, its stderr kept; disconnected, it exits and is reaped" {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: lsp.RealRig = .{ .sources = .init(testing.allocator), .io = testing.io };
    defer rig.sources.deinit();
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    try c.start(rig.spawner(), &.{ @import("build_options").fake_tool, "dap" }, "fake");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var heard: std.ArrayList(Heard) = .empty;
    var clock: i64 = 0;
    var rounds: usize = 0;
    var ended = false;
    var initialized = false;
    var disconnecting = false;
    while (!ended and rounds < 2000) : (rounds += 1) {
        clock += 5;
        _ = rig.sources.tick(clock);
        _ = try rig.sources.take(arena.allocator());
        c.writable();
        try c.readable(arena.allocator(), &heard);
        try c.tick(clock, &heard, arena.allocator());
        for (heard.items) |h| switch (h) {
            .initialized => initialized = true,
            .ended => ended = true,
            else => {},
        };
        heard.clearRetainingCapacity();
        if (initialized and c.state == .ready and !disconnecting) {
            disconnecting = true;
            c.readErrors();
            try testing.expectEqualStrings("starting\n", c.errors.items);
            try c.disconnect(false);
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(initialized);
    try testing.expect(ended);
    try rig.reaped();
}

test "dap (#353 review): a restarted session says no old failure; what was written dropped before more is queued" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready("{}");
    r.f.closeOut();
    try r.pump();
    try testing.expect(r.c.why().len > 0);
    try r.ready("{}");
    try testing.expectEqualStrings("", r.c.why());
    // The adapter not reading: the pipe fills, a message half written.
    r.f.deaf = true;
    while (r.c.written == 0) _ = try r.c.request("evaluate", .{ .expression = @as([]const u8, &@as([512]u8, @splat('x'))) }, request_ms);
    const total = r.c.out.items.len;
    // The next one queued after what's left, the written part dropped:
    // the buffer holds less than before, not all of it and more.
    _ = try r.c.request("threads", null, request_ms);
    try testing.expect(r.c.out.items.len < total);
}

test "dap (#353 review): a TCP connection still being made stays connecting, and ends at connect_ms" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    // A listener whose backlog is full: its next connection waits, the
    // handshake never answered.
    const sock = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(sock));
    const listener: i32 = @intCast(sock);
    defer _ = linux.close(listener);
    var sa: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(listener, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(listener, 0)));
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.getsockname(listener, @ptrCast(&sa), &len)));
    const port = std.mem.bigToNative(u16, sa.port);
    var fillers: [4]i32 = @splat(-1);
    defer for (fillers) |fd| if (fd >= 0) {
        _ = linux.close(fd);
    };
    for (&fillers) |*fd| {
        fd.* = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0));
        _ = linux.connect(fd.*, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
    }
    try r.c.connect(.{ .ip4 = .loopback(port) }, "x");
    // Sending initialize tried writing already: still connecting.
    try testing.expectEqual(.connecting, r.c.state);
    r.c.writable();
    try testing.expectEqual(.connecting, r.c.state);
    try r.c.tick(0, &r.heard, r.a());
    try r.c.tick(connect_ms + 1, &r.heard, r.a());
    try testing.expectEqual(.dead, r.c.state);
    try testing.expectEqualStrings("the adapter didn't accept the connection in time", r.last().gone);
}

test "dap (#323): a connection that doesn't come in time ends the session" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    // As connecting stays while the other end says nothing (the clock
    // alone: `tick` looks at no connection).
    const ends = try lsp.pipes.memoryPair(testing.allocator, 4096);
    r.c.state = .connecting;
    r.c.to = ends.writes;
    r.c.from = ends.reads;
    try r.c.tick(0, &r.heard, r.a());
    try r.c.tick(connect_ms, &r.heard, r.a());
    try testing.expectEqual(.connecting, r.c.state);
    try r.c.tick(connect_ms + 1, &r.heard, r.a());
    try testing.expectEqual(.dead, r.c.state);
    try testing.expectEqualStrings("the adapter didn't accept the connection in time", r.last().gone);
}

test "dap (#325): the adapter's stderr read, at most what's kept, and closed with the session" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.f.with_errors = true;
    try r.ready("{}");
    try testing.expect(r.c.err.isOpen());
    var chunk: [16 << 10]u8 = @splat('e');
    var wrote: usize = 0;
    while (wrote < 128 << 10) {
        const rc = r.f.sendErr(&chunk);
        if (rc == 0) {
            r.c.readErrors();
            continue;
        }
        wrote += rc;
    }
    r.c.readErrors();
    try testing.expect(r.c.errors.items.len > 0 and r.c.errors.items.len <= lsp.max_errors);
    r.c.close();
    try testing.expect(!r.c.err.isOpen());
    // Its read end closed: the adapter's writes go nowhere.
    try testing.expectError(error.Broken, r.f.err.write("x"));
}

test "dap (#327): runInTerminal heard from an adapter swala started (said in initialize), answered with the process; refused over TCP and when hostile" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake-dap"}, "fake");
    try r.pump();
    const init_ = (try r.asked("initialize"))[0];
    try testing.expect(flag(get(init_, "arguments").?, "supportsRunInTerminalRequest"));
    try r.answer(init_, true, "{}");
    try r.send("{{\"seq\":7,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{{\"kind\":\"external\",\"title\":\"Node\\u001b[31m\",\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"node\",\"a.js\"],\"env\":{{\"A\":\"1\",\"B\":null}}}}}}", .{});
    const req = r.last().run_in_terminal;
    try testing.expectEqual(7, req.seq);
    try testing.expect(req.external);
    try testing.expectEqualStrings("Node [31m", req.title);
    try testing.expectEqualStrings(test_root ++ "tmp", req.cwd);
    try testing.expectEqual(2, req.args.len);
    try testing.expectEqualStrings("a.js", req.args[1]);
    try testing.expectEqualStrings("A", req.env[0].name);
    try testing.expectEqualStrings("1", req.env[0].value.?);
    try testing.expect(req.env[1].value == null);
    try r.c.answer(req.seq, "runInTerminal", true, "", .{ .processId = @as(i64, 4242) });
    try r.pump();
    const ans = (try r.asked("runInTerminal"))[0];
    try testing.expectEqual(7, int(ans, "request_seq").?);
    try testing.expect(flag(ans, "success"));
    try testing.expectEqual(4242, int(get(ans, "body").?, "processId").?);
    // Hostile ones refused with a reason; the session goes on.
    const bad = [_][]const u8{
        "1",
        "{}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\"}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[]}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[3]}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"\"]}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"a\\u0000b\"]}",
        "{\"cwd\":\"rel\",\"args\":[\"x\"]}",
        "{\"args\":[\"x\"]}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"x\"],\"env\":3}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"x\"],\"env\":{\"A\":3}}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"x\"],\"env\":{\"A=B\":\"1\"}}",
        "{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"x\"],\"argsCanBeInterpretedByShell\":true}",
    };
    for (bad, 0..) |b, i| {
        const before = r.heard.items.len;
        try r.send("{{\"seq\":{d},\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{s}}}", .{ 100 + i, b });
        for (r.heard.items[before..]) |h| try testing.expect(h != .run_in_terminal);
        const got = (try r.asked("runInTerminal"))[0];
        try testing.expect(!flag(got, "success"));
        try testing.expect(str(got, "message").?.len > 0);
        try testing.expectEqual(.ready, r.c.state);
    }
    // Every prefix and byte flip of a good body: no crash, no leak.
    const good = "{\"seq\":9,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"x\"],\"env\":{\"A\":\"1\"}}}";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..good.len) |n| {
        _ = arena.reset(.retain_capacity);
        var reason: []const u8 = "";
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), good[0..n], .{}) catch continue;
        _ = try runRequest(arena.allocator(), 1, get(v, "arguments") orelse .null, &reason);
    }
    var flipped: [good.len]u8 = good.*;
    for (0..good.len) |i| for ([_]u8{ 0, 0x22, 0x7f, 0xff }) |b| {
        _ = arena.reset(.retain_capacity);
        flipped = good.*;
        flipped[i] = b;
        var reason: []const u8 = "";
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), &flipped, .{}) catch continue;
        _ = try runRequest(arena.allocator(), 1, get(v, "arguments") orelse .null, &reason);
    };
}

test "dap (#327): over TCP runInTerminal isn't offered and is refused when asked" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready("{}");
    r.c.run_in_terminal = false; // as connect sets it
    try r.send("{{\"seq\":7,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"x\"]}}}}", .{});
    try testing.expect(r.last() != .run_in_terminal);
    const ans = (try r.asked("runInTerminal"))[0];
    try testing.expect(!flag(ans, "success"));
}

test "dap (#679 review): a local absolute path only: on Windows a drive's, never a share, a device path or a rooted one" {
    const w = std.Target.Os.Tag.windows;
    try testing.expect(localAbsolute(w, "C:\\a\\b.zig"));
    try testing.expect(localAbsolute(w, "c:/a/b.zig"));
    for ([_][]const u8{ "\\\\host\\share\\x", "//host/share/x", "\\\\?\\UNC\\host\\share\\x", "\\\\?\\C:\\x", "\\\\.\\pipe\\x", "\\x", "/x", "C:x", "C:", "C:\\a:b", "a\\b", "C:\\a\x00b" }) |p| try testing.expect(!localAbsolute(w, p));
    try testing.expect(localAbsolute(.linux, "/home/a.zig"));
    try testing.expect(!localAbsolute(.linux, "a.zig"));
    try testing.expect(!localAbsolute(.linux, "/a\x00b"));
}
