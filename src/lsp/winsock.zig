// SPDX-License-Identifier: MIT

//! A TCP connection on Windows that never blocks (#679): a Winsock
//! socket tied to an event by `WSAEventSelect`, which Winsock sets when
//! the connection is made or fails, when there's something to read, when
//! there's room to write after a write was refused, and when the peer
//! closes. zui's `Sources.watchFd` watches the event, so the window wakes;
//! each read resets it first and whatever comes after sets it again.
//! Used for a debug adapter listening on a port (`debugServer`). std's
//! sockets on Windows are AFD handles that connect by blocking, and
//! Winsock calls don't take them.
//! https://learn.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-wsaeventselect
// ponytail: zui has no TCP stream yet (forinda/z-ui#1122; its
// `debug/sock.zig` is a private twin of this): this file and the Linux
// connect in `dap/Client.zig` go once it ships. One event for reading,
// writing and the connection: a wake reads and writes both. An IP
// address only, no name looked up.

const std = @import("std");
const builtin = @import("builtin");

/// A socket and the event its network events set (borrowed: its
/// owner's, which outlives it).
pub const Socket = struct { handle: usize, event: *anyopaque };

pub const Error = error{Failed};

/// An event for `connect`, manual-reset, not set; `closeEvent` it.
pub fn makeEvent() ?*anyopaque {
    return win.CreateEventW(null, 1, 0, null);
}

pub fn closeEvent(e: *anyopaque) void {
    _ = win.CloseHandle(e);
}

var started = std.atomic.Value(bool).init(false);

/// Winsock 2.2 started once for the process, never cleaned up.
fn startup() bool {
    if (started.load(.acquire)) return true;
    var data: [512]u8 = undefined;
    if (win.WSAStartup(0x0202, &data) != 0) return false;
    started.store(true, .release);
    return true;
}

/// Starts connecting to `addr`, the socket's events set on `event`; a
/// connection made or refused is told by `connectResult`. Only what
/// fails at once (no socket, a bad address) is an error.
pub fn connect(addr: std.Io.net.IpAddress, event: *anyopaque) Error!Socket {
    if (!startup()) return error.Failed;
    const family: i32 = switch (addr) {
        .ip4 => win.AF_INET,
        .ip6 => win.AF_INET6,
    };
    // Not inherited: the adapter's debuggee and the terminals' shells
    // never hold it.
    const s = win.WSASocketW(family, win.SOCK_STREAM, win.IPPROTO_TCP, null, 0, win.WSA_FLAG_OVERLAPPED | win.WSA_FLAG_NO_HANDLE_INHERIT);
    if (s == win.INVALID_SOCKET) return error.Failed;
    // Nonblocking from here on (WSAEventSelect makes it so).
    if (win.WSAEventSelect(s, event, win.FD_READ | win.FD_WRITE | win.FD_CONNECT | win.FD_CLOSE) != 0) {
        _ = win.closesocket(s);
        return error.Failed;
    }
    const rc = switch (addr) {
        .ip4 => |a| blk: {
            const sa: win.SockaddrIn = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = a.bytes };
            break :blk win.connect(s, &sa, @sizeOf(win.SockaddrIn));
        },
        .ip6 => |a| blk: {
            const sa: win.SockaddrIn6 = .{ .port = std.mem.nativeToBig(u16, a.port), .flowinfo = a.flow, .addr = a.bytes };
            break :blk win.connect(s, &sa, @sizeOf(win.SockaddrIn6));
        },
    };
    if (rc != 0 and win.WSAGetLastError() != win.WSAEWOULDBLOCK) {
        _ = win.closesocket(s);
        return error.Failed;
    }
    return .{ .handle = s, .event = event };
}

pub const Connect = union(enum) { pending, connected, failed: i32 };

/// Whether the connection is made, failed (its Winsock error) or still
/// coming. Reading the outcome clears every event recorded with it: once
/// connected the event is set again, so what came with the connection
/// (the adapter's first words, its close) is read at the next wake.
pub fn connectResult(s: Socket) Connect {
    var ne: win.NetworkEvents = undefined;
    if (win.WSAEnumNetworkEvents(s.handle, s.event, &ne) != 0) return .{ .failed = win.WSAGetLastError() };
    if (ne.events & win.FD_CONNECT == 0) return .pending;
    const code = ne.errors[win.FD_CONNECT_BIT];
    if (code != 0) return .{ .failed = code };
    _ = win.SetEvent(s.event);
    return .connected;
}

/// What's there into `buf`: 0 once the peer closed, `WouldBlock` while
/// nothing is. The event reset first.
pub fn recv(s: Socket, buf: []u8) error{ WouldBlock, Failed }!usize {
    _ = win.ResetEvent(s.event);
    const n = win.recv(s.handle, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(i32))), 0);
    if (n >= 0) return @intCast(n);
    return switch (win.WSAGetLastError()) {
        win.WSAEWOULDBLOCK => error.WouldBlock,
        // The peer gone: as its end.
        win.WSAECONNRESET, win.WSAECONNABORTED, win.WSAESHUTDOWN => 0,
        else => error.Failed,
    };
}

/// Writes what fits now; returns how much went.
pub fn send(s: Socket, bytes: []const u8) error{ WouldBlock, Broken, Failed }!usize {
    const n = win.send(s.handle, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(i32))), 0);
    if (n >= 0) return @intCast(n);
    return switch (win.WSAGetLastError()) {
        win.WSAEWOULDBLOCK => error.WouldBlock,
        win.WSAECONNRESET, win.WSAECONNABORTED, win.WSAESHUTDOWN, win.WSAENOTCONN => error.Broken,
        else => error.Failed,
    };
}

/// Closes the socket; its event reset, so nothing wakes for it again.
pub fn close(s: Socket) void {
    _ = win.closesocket(s.handle);
    _ = win.ResetEvent(s.event);
}

/// Small writes (a status, a ping) sent at once, not held back for an
/// acknowledgement (Nagle's algorithm: up to 200 ms on Windows).
pub fn noDelay(s: Socket) void {
    const one: i32 = 1;
    _ = win.setsockopt(s.handle, win.IPPROTO_TCP, win.TCP_NODELAY, &one, @sizeOf(i32));
}

/// Whether a connection's failure is nothing listening there (yet).
pub fn refused(code: i32) bool {
    return code == win.WSAECONNREFUSED;
}

/// A connection's failure in words.
pub fn words(code: i32) []const u8 {
    return switch (code) {
        win.WSAECONNREFUSED => "connection refused",
        win.WSAETIMEDOUT => "timed out",
        win.WSAEHOSTUNREACH, win.WSAENETUNREACH => "no route to it",
        else => "a Winsock error",
    };
}

/// A listener on 127.0.0.1 at a port of its own (tests, and a free port
/// found for a Jupyter kernel).
pub const Listener = struct {
    handle: usize,
    port: u16,

    pub fn open() Error!Listener {
        return openAt(0);
    }

    /// At `port` (0: any free one). No `SO_REUSEADDR`: on Windows it lets
    /// another socket take the port.
    pub fn openAt(port: u16) Error!Listener {
        if (!startup()) return error.Failed;
        const s = win.WSASocketW(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP, null, 0, win.WSA_FLAG_OVERLAPPED | win.WSA_FLAG_NO_HANDLE_INHERIT);
        if (s == win.INVALID_SOCKET) return error.Failed;
        errdefer _ = win.closesocket(s);
        var sa: win.SockaddrIn = .{ .port = std.mem.nativeToBig(u16, port), .addr = .{ 127, 0, 0, 1 } };
        if (win.bind(s, &sa, @sizeOf(win.SockaddrIn)) != 0) return error.Failed;
        if (win.listen(s, 4) != 0) return error.Failed;
        var len: i32 = @sizeOf(win.SockaddrIn);
        if (win.getsockname(s, &sa, &len) != 0) return error.Failed;
        return .{ .handle = s, .port = std.mem.bigToNative(u16, sa.port) };
    }

    /// The next connection (waits for it), its events on `event`.
    pub fn accept(l: Listener, event: *anyopaque) Error!Socket {
        const s = win.accept(l.handle, null, null);
        if (s == win.INVALID_SOCKET) return error.Failed;
        if (win.WSAEventSelect(s, event, win.FD_READ | win.FD_WRITE | win.FD_CLOSE) != 0) {
            _ = win.closesocket(s);
            return error.Failed;
        }
        return .{ .handle = s, .event = event };
    }

    /// A connection waiting, without waiting for one: null when none is
    /// (the listener selected for FD_ACCEPT on `event`, so nonblocking).
    /// The connection's events on `event`, written at once (`noDelay`).
    pub fn acceptNow(l: Listener, event: *anyopaque) ?Socket {
        if (win.WSAEventSelect(l.handle, event, win.FD_ACCEPT) != 0) return null;
        const s = win.accept(l.handle, null, null);
        if (s == win.INVALID_SOCKET) return null;
        // It takes the listener's selection: made the connection's.
        if (win.WSAEventSelect(s, event, win.FD_READ | win.FD_WRITE | win.FD_CLOSE) != 0) {
            _ = win.closesocket(s);
            return null;
        }
        const out: Socket = .{ .handle = s, .event = event };
        noDelay(out);
        return out;
    }

    pub fn close(l: Listener) void {
        _ = win.closesocket(l.handle);
    }
};

const win = if (builtin.os.tag == .windows) struct {
    const HANDLE = *anyopaque;
    const INVALID_SOCKET = std.math.maxInt(usize);
    const AF_INET = 2;
    const AF_INET6 = 23;
    const SOCK_STREAM = 1;
    const IPPROTO_TCP = 6;
    const WSA_FLAG_OVERLAPPED = 0x01;
    const WSA_FLAG_NO_HANDLE_INHERIT = 0x80;
    const FD_READ = 0x01;
    const FD_WRITE = 0x02;
    const FD_CONNECT = 0x10;
    const FD_CONNECT_BIT = 4;
    const FD_CLOSE = 0x20;
    const FD_ACCEPT = 0x08;
    const TCP_NODELAY = 1;
    const WSAEWOULDBLOCK = 10035;
    const WSAECONNREFUSED = 10061;
    const WSAECONNRESET = 10054;
    const WSAECONNABORTED = 10053;
    const WSAESHUTDOWN = 10058;
    const WSAENOTCONN = 10057;
    const WSAETIMEDOUT = 10060;
    const WSAEHOSTUNREACH = 10065;
    const WSAENETUNREACH = 10051;
    const SockaddrIn = extern struct { family: u16 = AF_INET, port: u16, addr: [4]u8, zero: [8]u8 = @splat(0) };
    const SockaddrIn6 = extern struct { family: u16 = AF_INET6, port: u16, flowinfo: u32, addr: [16]u8, scope_id: u32 = 0 };
    const NetworkEvents = extern struct { events: i32, errors: [10]i32 };
    extern "ws2_32" fn WSAStartup(version: u16, data: *[512]u8) callconv(.winapi) i32;
    extern "ws2_32" fn WSASocketW(af: i32, kind: i32, protocol: i32, info: ?*anyopaque, group: u32, flags: u32) callconv(.winapi) usize;
    extern "ws2_32" fn WSAEventSelect(s: usize, event: ?HANDLE, mask: i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAEnumNetworkEvents(s: usize, event: ?HANDLE, out: *NetworkEvents) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn connect(s: usize, addr: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn bind(s: usize, addr: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: usize, addr: ?*anyopaque, len: ?*i32) callconv(.winapi) usize;
    extern "ws2_32" fn getsockname(s: usize, addr: *anyopaque, len: *i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, name: i32, value: *const anyopaque, len: i32) callconv(.winapi) i32;
    extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetEvent(h: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn ResetEvent(h: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) c_int;
} else struct {
    // Not reached off Windows; declared so the file compiles everywhere.
    const HANDLE = *anyopaque;
    const AF_INET = 2;
    const AF_INET6 = 10;
    const WSAECONNREFUSED = 111;
    const WSAETIMEDOUT = 110;
    const WSAEHOSTUNREACH = 113;
    const WSAENETUNREACH = 101;
};
