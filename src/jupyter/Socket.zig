// SPDX-License-Identifier: MIT

//! One ZMTP 3.1 connection to a kernel's channel over loopback TCP
//! (#321): connected without blocking (tried again every `retry_ms`
//! while the kernel isn't listening yet), the greeting and `READY`
//! exchanged, then messages both ways. A DEALER for shell, control,
//! stdin and heartbeat (the kernel's are ROUTERs), a SUB for iopub,
//! subscribed to everything once ready.
//! https://rfc.zeromq.org/spec/37/ (ZMTP 3.1), https://rfc.zeromq.org/spec/28/ (socket types)
//!
//! Never blocks: the caller `pump`s it each frame (connects, writes)
//! and takes what came with `receive`, at most `max_read` bytes a
//! frame. What the peer sends is untrusted: a broken greeting, a peer
//! of the wrong type, a frame past zmtp's limits, an `ERROR` or the
//! connection closing ends it (`dead`, `why`); messages are queued
//! only until `max_out` waits unwritten.
//!
//! On Windows (#681) a Winsock socket through `lsp/winsock.zig`, its
//! network events on an event of its own (`event`, one a socket: a read
//! resets it) that zui's `Sources` watches.
// ponytail: one connection per socket, to one peer, as Jupyter's
// channels are; IPv4 loopback only (the connection file's `ip`).

const Socket = @This();
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const zmtp = @import("zmtp.zig");
const winsock = @import("../lsp/winsock.zig");

const windows = builtin.os.tag == .windows;

const log = std.log.scoped(.jupyter);

pub const Kind = enum { dealer, sub };

pub const State = enum {
    /// Not opened, or over.
    dead,
    /// Waiting to connect (again): the kernel isn't listening yet.
    idle,
    /// A TCP connection being made.
    connecting,
    /// Connected; greetings and `READY` being exchanged.
    greeting,
    /// Messages go both ways.
    ready,
};

/// Most bytes waiting to be written: a kernel that stops reading past
/// it is given up.
pub const max_out = 64 << 20;
/// Most bytes read in one frame's `receive`s.
pub const max_read = 4 << 20;
/// How long between tries to connect, in milliseconds.
pub const retry_ms = 100;
/// Longest identity sent in `READY`.
pub const max_identity = 32;
pub const max_why = 160;

kind: Kind,
identity_buf: [max_identity]u8 = undefined,
identity_len: usize = 0,
port: u16 = 0,
fd: i32 = -1,
/// Windows: the connection, and the event its network events set (made
/// at the first `open`, closed at `deinit`).
sock: if (windows) ?winsock.Socket else void = if (windows) null else {},
event: ?*anyopaque = null,
state: State = .dead,
reader: zmtp.Reader = .{},
/// The greeting and `READY`, written first.
hello: std.ArrayList(u8) = .empty,
hello_written: usize = 0,
/// Messages, written once the peer is ready.
out: std.ArrayList(u8) = .empty,
written: usize = 0,
/// When the next try to connect may go (idle); null: now.
retry_at: ?i64 = null,
read_left: usize = max_read,
/// `max_out`; less in tests.
out_limit: usize = max_out,
why_buf: [max_why]u8 = undefined,
why_len: usize = 0,

pub fn init(kind: Kind, identity: []const u8) Socket {
    std.debug.assert(identity.len <= max_identity);
    var s: Socket = .{ .kind = kind };
    @memcpy(s.identity_buf[0..identity.len], identity);
    s.identity_len = identity.len;
    return s;
}

pub fn deinit(s: *Socket, gpa: std.mem.Allocator) void {
    s.close();
    if (windows) if (s.event) |e| winsock.closeEvent(e);
    s.reader.deinit(gpa);
    s.hello.deinit(gpa);
    s.out.deinit(gpa);
    s.* = undefined;
}

/// Connects to `port` on 127.0.0.1, from the next `pump`.
pub fn open(s: *Socket, port: u16) void {
    s.close();
    s.port = port;
    s.state = .idle;
    s.retry_at = null;
    s.out.clearRetainingCapacity();
    s.written = 0;
    s.why_len = 0;
}

/// What zui watches to hear from it: on Windows its event while a
/// connection is made or open, else its descriptor; null when neither.
pub fn handle(s: *const Socket) ?Handle {
    if (windows) return if (s.sock != null) s.event else null;
    return if (s.fd >= 0) s.fd else null;
}

/// What the window watches for a socket: its event on Windows, its fd elsewhere.
pub const Handle = if (windows) *anyopaque else i32;

/// Closes the connection; nothing more goes or comes.
pub fn close(s: *Socket) void {
    if (windows) if (s.sock) |x| {
        winsock.close(x);
        s.sock = null;
    };
    if (s.fd >= 0) _ = linux.close(s.fd);
    s.fd = -1;
    s.state = .dead;
}

/// Why it ended ("" while it runs).
pub fn why(s: *const Socket) []const u8 {
    return s.why_buf[0..s.why_len];
}

/// Whether bytes wait to be written (or a connection to be made).
pub fn wantsWrite(s: *const Socket) bool {
    return switch (s.state) {
        .dead, .idle => false,
        .connecting => true,
        .greeting => s.hello_written < s.hello.items.len,
        .ready => s.written < s.out.items.len,
    };
}

/// Queues a message of `parts`; written once the peer is ready.
pub fn send(s: *Socket, gpa: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}!void {
    if (s.state == .dead) return;
    s.compact();
    try zmtp.writeMessage(gpa, &s.out, parts);
    s.bounded();
}

/// After anything is queued in `out`: a peer leaving more than
/// `out_limit` unread is given up.
fn bounded(s: *Socket) void {
    if (s.out.items.len - s.written > s.out_limit) s.die("the kernel stopped reading ({d} bytes waiting)", .{s.out.items.len - s.written});
}

/// Each frame, with the time in milliseconds: connects (again), writes
/// what waits, and lets `receive` read `max_read` more.
pub fn pump(s: *Socket, gpa: std.mem.Allocator, now_ms: i64) error{OutOfMemory}!void {
    s.read_left = max_read;
    if (s.state == .idle) {
        if (s.retry_at) |at| if (now_ms < at) return;
        try s.connect(gpa);
        if (s.state == .idle) s.retry_at = now_ms + retry_ms;
    }
    if (comptime windows) {
        if (s.state == .connecting) switch (winsock.connectResult(s.sock.?)) {
            .pending => return,
            .connected => s.state = .greeting,
            // Nothing listening yet: told about 2 s later on Windows
            // (its retries of the SYN), so a kernel binding meanwhile is
            // often reached on this same try.
            .failed => |code| if (winsock.refused(code)) return s.later(now_ms) else return s.die("couldn't connect to the kernel: {s}", .{winsock.words(code)}),
        };
    } else if (s.state == .connecting) {
        var pfd = [_]linux.pollfd{.{ .fd = s.fd, .events = linux.POLL.OUT, .revents = 0 }};
        const n = linux.poll(&pfd, 1, 0);
        if (linux.errno(n) != .SUCCESS or n == 0) return;
        var err: i32 = 0;
        var len: linux.socklen_t = @sizeOf(i32);
        if (linux.errno(linux.getsockopt(s.fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&err), &len)) != .SUCCESS) return s.die("the kernel's connection failed", .{});
        if (err == @backingInt(linux.E.INPROGRESS)) return;
        if (err == @backingInt(linux.E.CONNREFUSED)) return s.later(now_ms);
        if (err != 0) return s.die("couldn't connect to the kernel: {t}", .{@as(linux.E, @fromBackingInt(@intCast(err)))});
        s.state = .greeting;
    }
    s.flush();
}

fn later(s: *Socket, now_ms: i64) void {
    if (windows) {
        if (s.sock) |x| winsock.close(x);
        s.sock = null;
    } else _ = linux.close(s.fd);
    s.fd = -1;
    s.state = .idle;
    s.retry_at = now_ms + retry_ms;
}

fn connect(s: *Socket, gpa: std.mem.Allocator) error{OutOfMemory}!void {
    if (windows) {
        if (s.event == null) s.event = winsock.makeEvent();
        const e = s.event orelse return s.die("no event for the kernel's channel", .{});
        const x = winsock.connect(.{ .ip4 = .loopback(s.port) }, e) catch return s.die("no socket for the kernel", .{});
        winsock.noDelay(x);
        s.sock = x;
        s.state = .connecting;
    } else {
        try s.connectPosix();
        if (s.state == .idle or s.state == .dead) return;
    }
    s.reader.buf.clearRetainingCapacity();
    s.reader.taken = 0;
    s.reader.greeted = false;
    s.hello.clearRetainingCapacity();
    s.hello_written = 0;
    try s.hello.appendSlice(gpa, &zmtp.greeting());
    try zmtp.writeReady(gpa, &s.hello, switch (s.kind) {
        .dealer => "DEALER",
        .sub => "SUB",
    }, if (s.kind == .dealer and s.identity_len > 0) s.identity_buf[0..s.identity_len] else null);
}

fn connectPosix(s: *Socket) error{OutOfMemory}!void {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return s.die("no socket for the kernel: {t}", .{linux.errno(rc)});
    s.fd = @intCast(rc);
    // Small messages (a status, a ping) go at once.
    const one: i32 = 1;
    _ = linux.setsockopt(s.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&one), @sizeOf(i32));
    const sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, s.port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    s.state = switch (linux.errno(linux.connect(s.fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in)))) {
        .SUCCESS => .greeting,
        .INPROGRESS => .connecting,
        .CONNREFUSED => {
            _ = linux.close(s.fd);
            s.fd = -1;
            return; // idle: tried again
        },
        else => |e| return s.die("couldn't connect to the kernel: {t}", .{e}),
    };
}

/// Writes what waits, to where it would block.
fn flush(s: *Socket) void {
    while (s.state == .greeting or s.state == .ready) {
        const left = if (s.hello_written < s.hello.items.len)
            s.hello.items[s.hello_written..]
        else if (s.state == .ready and s.written < s.out.items.len)
            s.out.items[s.written..]
        else
            break;
        if (windows) {
            const n = winsock.send(s.sock.?, left) catch |e| switch (e) {
                error.WouldBlock => break,
                error.Broken => return s.die("the kernel closed the connection", .{}),
                error.Failed => return s.die("writing to the kernel failed", .{}),
            };
            if (s.hello_written < s.hello.items.len) s.hello_written += n else s.written += n;
            continue;
        }
        // A kernel gone: EPIPE, not SIGPIPE ending swala.
        const rc = linux.sendto(s.fd, left.ptr, left.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => if (s.hello_written < s.hello.items.len) {
                s.hello_written += rc;
            } else {
                s.written += rc;
            },
            .AGAIN => break,
            .INTR => continue,
            else => |e| return s.die("writing to the kernel: {t}", .{e}),
        }
    }
    if (s.written == s.out.items.len) {
        s.out.clearRetainingCapacity();
        s.written = 0;
    }
}

/// Drops what was written from the front of `out`.
fn compact(s: *Socket) void {
    if (s.written == 0) return;
    const left = s.out.items.len - s.written;
    std.mem.copyForwards(u8, s.out.items[0..left], s.out.items[s.written..]);
    s.out.shrinkRetainingCapacity(left);
    s.written = 0;
}

/// The next message the peer sent, read without blocking; null when
/// none is in. Its frames are good until the next `receive`.
pub fn receive(s: *Socket, gpa: std.mem.Allocator) error{OutOfMemory}!?[]const []const u8 {
    while (s.state == .greeting or s.state == .ready) {
        const item = s.reader.next() catch |e| {
            s.die("the kernel sent what isn't ZMTP ({t})", .{e});
            return null;
        };
        if (item) |it| switch (it) {
            .greeting => {},
            .command => |c| try s.command(gpa, c),
            .message => |m| {
                if (s.state != .ready) {
                    s.die("the kernel sent a message before READY", .{});
                    return null;
                }
                return m;
            },
        } else {
            if (s.read_left == 0) return null;
            var buf: [64 << 10]u8 = undefined;
            if (windows) {
                const n = winsock.recv(s.sock.?, buf[0..@min(buf.len, s.read_left)]) catch |e| switch (e) {
                    error.WouldBlock => return null,
                    error.Failed => {
                        s.die("reading the kernel failed", .{});
                        return null;
                    },
                };
                if (n == 0) {
                    s.die("the kernel closed the connection", .{});
                    return null;
                }
                s.read_left -= n;
                try s.reader.feed(gpa, buf[0..n]);
                continue;
            }
            const rc = linux.read(s.fd, &buf, @min(buf.len, s.read_left));
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .AGAIN => return null,
                .INTR => continue,
                // Closed with our bytes unread: closed all the same.
                .CONNRESET => {
                    s.die("the kernel closed the connection", .{});
                    return null;
                },
                else => |e| {
                    s.die("reading the kernel: {t}", .{e});
                    return null;
                },
            }
            if (rc == 0) {
                s.die("the kernel closed the connection", .{});
                return null;
            }
            s.read_left -= rc;
            try s.reader.feed(gpa, buf[0..rc]);
        }
    }
    return null;
}

fn command(s: *Socket, gpa: std.mem.Allocator, c: zmtp.Command) error{OutOfMemory}!void {
    if (std.mem.eql(u8, c.name, "ERROR")) return s.die("the kernel refused the connection: {s}", .{printable(zmtp.parseError(c.data))});
    if (std.mem.eql(u8, c.name, "READY")) {
        if (s.state == .ready) return s.die("the kernel said READY twice", .{});
        const props = zmtp.parseProperties(c.data) catch return s.die("the kernel sent what isn't ZMTP (Malformed)", .{});
        const peer = props.socket_type orelse "";
        const fits = switch (s.kind) {
            .dealer => eql(peer, "ROUTER") or eql(peer, "DEALER") or eql(peer, "REP"),
            .sub => eql(peer, "PUB") or eql(peer, "XPUB"),
        };
        if (!fits) return s.die("the kernel's channel is a {s}, not what a {s} connects to", .{ printable(peer[0..@min(peer.len, 16)]), switch (s.kind) {
            .dealer => "DEALER",
            .sub => "SUB",
        } });
        s.state = .ready;
        // Everything: the subscription is a message, 1 then the topic.
        if (s.kind == .sub) try s.send(gpa, &.{"\x01"});
        s.flush();
        return;
    }
    if (s.state != .ready) return s.die("the kernel sent {s} before READY", .{printable(c.name[0..@min(c.name.len, 16)])});
    if (std.mem.eql(u8, c.name, "PING")) {
        // TTL (2 bytes), then a context of at most 16 bytes, echoed.
        const context = if (c.data.len > 2) c.data[2..@min(c.data.len, 18)] else "";
        s.compact();
        try zmtp.writeCommand(gpa, &s.out, "PONG", context);
        s.bounded();
        s.flush();
    }
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// `text` when it's all printable ASCII, else "?".
fn printable(text: []const u8) []const u8 {
    for (text) |c| if (c < 0x20 or c > 0x7e) return "?";
    return text;
}

fn die(s: *Socket, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&s.why_buf, fmt, args) catch s.why_buf[0..];
    s.why_len = text.len;
    log.info("kernel channel on port {d}: {s}", .{ s.port, text });
    s.close();
}

// --- tests

const testing = std.testing;
const tcp = @import("test_tcp.zig");

/// A peer listening on loopback, played by hand.
const Peer = struct {
    listener: ?tcp.Listener,
    port: u16,
    conn: ?tcp.Conn = null,
    reader: zmtp.Reader = .{},

    fn init() !Peer {
        const l = try tcp.Listener.open(0);
        return .{ .listener = l, .port = l.port };
    }

    fn deinit(p: *Peer) void {
        if (p.conn) |c| c.close();
        if (p.listener) |l| l.close();
        p.reader.deinit(testing.allocator);
    }

    fn accept(p: *Peer) !void {
        var tries: usize = 0;
        while (tries < 1000) : (tries += 1) {
            if (p.listener.?.accept()) |c| {
                p.conn = c;
                return;
            }
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimeout;
    }

    fn write(p: *Peer, bytes: []const u8) void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = p.conn.?.write(bytes[done..]);
            if (n == 0) break;
            done += n;
        }
    }

    /// The greeting and READY of a peer of `socket_type`.
    fn hello(p: *Peer, socket_type: []const u8) !void {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(testing.allocator);
        try b.appendSlice(testing.allocator, &zmtp.greeting());
        try zmtp.writeReady(testing.allocator, &b, socket_type, null);
        p.write(b.items);
    }

    fn message(p: *Peer, parts: []const []const u8) !void {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(testing.allocator);
        try zmtp.writeMessage(testing.allocator, &b, parts);
        p.write(b.items);
    }

    /// The items the socket sent, read until one is a message (or
    /// `want` items in all): greeting, READY's properties, frames.
    fn take(p: *Peer) !?zmtp.Item {
        var tries: usize = 0;
        while (tries < 1000) : (tries += 1) {
            if (try p.reader.next()) |item| return item;
            var buf: [4096]u8 = undefined;
            if (p.conn.?.read(&buf)) |n| if (n > 0) {
                try p.reader.feed(testing.allocator, buf[0..n]);
                continue;
            };
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return null;
    }
};

/// `s` pumped and read until `cond` holds or 1000 rounds pass; the
/// messages it got, in `arena`.
fn settle(s: *Socket, now: i64, arena: std.mem.Allocator, got: *std.ArrayList([]const []const u8)) !void {
    for (0..50) |_| {
        try s.pump(testing.allocator, now);
        while (try s.receive(testing.allocator)) |m| {
            const copy = try arena.alloc([]const u8, m.len);
            for (m, copy) |f, *c| c.* = try arena.dupe(u8, f);
            try got.append(arena, copy);
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "Socket (#321): a DEALER connects, greets, says READY with its identity, then messages both ways" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList([]const []const u8) = .empty;
    var p = try Peer.init();
    defer p.deinit();
    var s: Socket = .init(.dealer, "sess-1");
    defer s.deinit(testing.allocator);
    s.open(p.port);
    // Queued before the connection: written once the peer is ready.
    try s.send(testing.allocator, &.{ "<IDS|MSG>", "early" });
    try s.pump(testing.allocator, 0);
    try p.accept();
    try settle(&s, 0, arena.allocator(), &got);
    try testing.expectEqual(.greeting, s.state);
    try testing.expectEqual(3, (try p.take()).?.greeting.major);
    const ready = (try p.take()).?.command;
    try testing.expectEqualStrings("READY", ready.name);
    const props = try zmtp.parseProperties(ready.data);
    try testing.expectEqualStrings("DEALER", props.socket_type.?);
    try testing.expectEqualStrings("sess-1", props.identity.?);
    try p.hello("ROUTER");
    try p.message(&.{ "<IDS|MSG>", "reply" });
    try settle(&s, 0, arena.allocator(), &got);
    try testing.expectEqual(.ready, s.state);
    try testing.expectEqualStrings("early", (try p.take()).?.message[1]);
    try testing.expectEqual(1, got.items.len);
    try testing.expectEqualStrings("reply", got.items[0][1]);
    // A PING answered with a PONG of its context.
    var ping: std.ArrayList(u8) = .empty;
    defer ping.deinit(testing.allocator);
    try zmtp.writeCommand(testing.allocator, &ping, "PING", "\x00\x0actx");
    p.write(ping.items);
    try settle(&s, 0, arena.allocator(), &got);
    const pong = (try p.take()).?.command;
    try testing.expectEqualStrings("PONG", pong.name);
    try testing.expectEqualStrings("ctx", pong.data);
}

test "Socket (#321): a SUB subscribes to everything once ready; a kernel not listening yet is tried again" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList([]const []const u8) = .empty;
    // A port nobody listens on, yet.
    var p = try Peer.init();
    defer p.deinit();
    const port = p.port;
    p.listener.?.close();
    p.listener = null;
    var s: Socket = .init(.sub, "");
    defer s.deinit(testing.allocator);
    s.open(port);
    try settle(&s, 0, arena.allocator(), &got);
    // Linux says no at once; Windows about 2 s later (#681), still
    // trying meanwhile: never given up.
    if (windows) try testing.expect(s.state == .connecting or s.state == .idle) else try testing.expectEqual(.idle, s.state);
    // Listening now: tried again after retry_ms, not before.
    p.listener = try tcp.Listener.open(port);
    if (windows) {
        // Reached within 5 s: the same try's SYN again, or the next try.
        var now: i64 = 0;
        var tries: usize = 0;
        while (p.conn == null and tries < 5000) : (tries += 1) {
            now += retry_ms;
            try s.pump(testing.allocator, now);
            try testing.expect(s.state != .dead);
            p.conn = p.listener.?.accept();
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        try testing.expect(p.conn != null);
        // Its greeting written: the connection may have come after the
        // last pump (#698 review).
        try settle(&s, now, arena.allocator(), &got);
    } else {
        try settle(&s, retry_ms - 1, arena.allocator(), &got);
        try testing.expectEqual(.idle, s.state);
        try settle(&s, 2 * retry_ms, arena.allocator(), &got);
        try p.accept();
    }
    _ = try p.take(); // greeting
    const ready = (try p.take()).?.command;
    try testing.expectEqualStrings("SUB", (try zmtp.parseProperties(ready.data)).socket_type.?);
    try testing.expectEqual(null, (try zmtp.parseProperties(ready.data)).identity);
    try p.hello("PUB");
    try settle(&s, 2 * retry_ms, arena.allocator(), &got);
    try testing.expectEqual(.ready, s.state);
    try testing.expectEqualStrings("\x01", (try p.take()).?.message[0]);
}

test "Socket (#321 review): a peer flooding PINGs and never reading is given up, its PONGs bounded" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList([]const []const u8) = .empty;
    var p = try Peer.init();
    defer p.deinit();
    var s: Socket = .init(.dealer, "");
    defer s.deinit(testing.allocator);
    s.out_limit = 4096;
    s.open(p.port);
    try s.pump(testing.allocator, 0);
    try p.accept();
    try p.hello("ROUTER");
    try settle(&s, 0, arena.allocator(), &got);
    try testing.expectEqual(.ready, s.state);
    var pings: std.ArrayList(u8) = .empty;
    defer pings.deinit(testing.allocator);
    for (0..4096) |_| try zmtp.writeCommand(testing.allocator, &pings, "PING", "\x00\x0a0123456789abcdef");
    var rounds: usize = 0;
    while (s.state == .ready and rounds < 20_000) : (rounds += 1) {
        p.write(pings.items);
        try s.pump(testing.allocator, 0);
        while (try s.receive(testing.allocator)) |_| {}
        try testing.expect(s.out.items.len - s.written <= s.out_limit + 64);
    }
    try testing.expectEqual(.dead, s.state);
    try testing.expect(std.mem.startsWith(u8, s.why(), "the kernel stopped reading ("));
}

test "Socket (#321): the wrong peer, an ERROR, a frame too big, a broken greeting or the peer closing end it, said" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList([]const []const u8) = .empty;
    var big: [9]u8 = undefined;
    big[0] = 0x02;
    std.mem.writeInt(u64, big[1..9], 1 << 40, .big);
    var err_cmd: std.ArrayList(u8) = .empty;
    defer err_cmd.deinit(testing.allocator);
    try zmtp.writeCommand(testing.allocator, &err_cmd, "ERROR", "\x06denied");
    const cases = [_]struct { peer: []const u8 = "ROUTER", then: []const u8 = "", raw_greeting: ?[]const u8 = null, close: bool = false, why: []const u8 }{
        .{ .peer = "PUB", .why = "the kernel's channel is a PUB, not what a DEALER connects to" },
        .{ .then = err_cmd.items, .why = "the kernel refused the connection: denied" },
        .{ .then = &big, .why = "the kernel sent what isn't ZMTP (TooLarge)" },
        .{ .raw_greeting = "GET / HTTP/1.1\r\n", .why = "the kernel sent what isn't ZMTP (Malformed)" },
        .{ .close = true, .why = "the kernel closed the connection" },
    };
    for (cases) |c| {
        var p = try Peer.init();
        defer p.deinit();
        var s: Socket = .init(.dealer, "");
        defer s.deinit(testing.allocator);
        s.open(p.port);
        try s.pump(testing.allocator, 0);
        try p.accept();
        if (c.raw_greeting) |g| p.write(g) else try p.hello(c.peer);
        if (c.then.len > 0) p.write(c.then);
        if (c.close) {
            p.conn.?.close();
            p.conn = null;
        }
        try settle(&s, 0, arena.allocator(), &got);
        try testing.expectEqual(.dead, s.state);
        try testing.expectEqualStrings(c.why, s.why());
    }
}
