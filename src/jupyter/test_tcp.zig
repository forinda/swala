// SPDX-License-Identifier: MIT

//! Test-only: loopback TCP that never waits, for the fake kernel and
//! `Socket.zig`'s tests (#681): Linux's sockets, Winsock's on Windows
//! (`lsp/winsock.zig`, one event for all, never waited on: a test reads
//! when it likes).
//! https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsaeventselect
// ponytail: a shim over two systems' calls; goes once zui has a TCP
// stream (forinda/z-ui#1122, as `lsp/winsock.zig`).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const winsock = @import("../lsp/winsock.zig");

const windows = builtin.os.tag == .windows;

var event: ?*anyopaque = null;

fn theEvent() ?*anyopaque {
    if (event == null) event = winsock.makeEvent();
    return event;
}

/// A loopback TCP listener.
pub const Listener = struct {
    inner: if (windows) winsock.Listener else i32,
    port: u16,

    /// On 127.0.0.1 at `port` (0: any free one).
    pub fn open(port: u16) error{Failed}!Listener {
        if (windows) {
            const l = try winsock.Listener.openAt(port);
            return .{ .inner = l, .port = l.port };
        }
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(rc) != .SUCCESS) return error.Failed;
        const l: i32 = @intCast(rc);
        errdefer _ = linux.close(l);
        const one: i32 = 1;
        _ = linux.setsockopt(l, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&one), 4);
        var sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (linux.errno(linux.bind(l, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.Failed;
        if (linux.errno(linux.listen(l, 4)) != .SUCCESS) return error.Failed;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        _ = linux.getsockname(l, @ptrCast(&sa), &len);
        return .{ .inner = l, .port = std.mem.bigToNative(u16, sa.port) };
    }

    /// A connection waiting, else null; small writes go at once.
    pub fn accept(l: Listener) ?Conn {
        if (windows) {
            const s = l.inner.acceptNow(theEvent() orelse return null) orelse return null;
            return .{ .inner = s };
        }
        const rc = linux.accept4(l.inner, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return null;
        const fd: i32 = @intCast(rc);
        const one: i32 = 1;
        _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&one), @sizeOf(i32));
        return .{ .inner = fd };
    }

    /// Stops listening.
    pub fn close(l: Listener) void {
        if (windows) l.inner.close() else _ = linux.close(l.inner);
    }
};

/// One accepted connection, nonblocking.
pub const Conn = struct {
    inner: if (windows) winsock.Socket else i32,

    /// What's there into `buf`: null while nothing is, 0 once closed.
    pub fn read(c: Conn, buf: []u8) ?usize {
        if (windows) return winsock.recv(c.inner, buf) catch |e| switch (e) {
            error.WouldBlock => null,
            error.Failed => 0,
        };
        const rc = linux.read(c.inner, buf.ptr, buf.len);
        return switch (linux.errno(rc)) {
            .SUCCESS => rc,
            .AGAIN, .INTR => null,
            else => 0,
        };
    }

    /// Writes what fits now; how much went (0: none, or gone).
    pub fn write(c: Conn, bytes: []const u8) usize {
        if (windows) return winsock.send(c.inner, bytes) catch 0;
        const rc = linux.sendto(c.inner, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
        return if (linux.errno(rc) == .SUCCESS) rc else 0;
    }

    /// Closes the connection.
    pub fn close(c: Conn) void {
        if (windows) winsock.close(c.inner) else _ = linux.close(c.inner);
    }
};
