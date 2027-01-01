// SPDX-License-Identifier: MIT

//! The ends of a server's pipes (#670): what a language server, debug
//! adapter or agent is spoken to through, read and written without ever
//! blocking. An end is a Linux fd (a pipe, or a socket both ways), a
//! stream of a child started through zui's `Sources.spawn` (Windows:
//! zui reads its stdout and stderr overlapped and wakes the window;
//! forinda/z-ui#1064), a Windows TCP connection (`winsock.zig`, #679:
//! a debug adapter's port), or a pipe in memory (the tests' fake server,
//! on every system).
//! https://learn.microsoft.com/en-us/windows/win32/ipc/anonymous-pipes

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const zui = @import("zui");
const Sources = zui.Sources;
pub const winsock = @import("winsock.zig");
const windows = builtin.os.tag == .windows;

pub const ReadError = error{ WouldBlock, Failed };
pub const WriteError = error{ WouldBlock, Broken, Failed };

/// A child of zui's `Sources`, and which of its streams an end is
/// (null: its stdin).
pub const Child = struct { sources: *Sources, process: Sources.Process, stream: ?Sources.Stream };

/// A test's pipe in memory, as a Linux pipe behaves: at most `cap`
/// waiting, a write past it `WouldBlock`; its reader gone, writes
/// `Broken`; its writer gone, reads 0 once drained. Freed once both its
/// ends are closed, whichever holder goes first.
pub const Memory = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    cap: usize = 64 << 10,
    reader_gone: bool = false,
    writer_gone: bool = false,
};

/// One end of a pipe.
pub const End = union(enum) {
    none,
    fd: i32,
    child: Child,
    /// Windows: a TCP connection (#679), both ways.
    socket: winsock.Socket,
    /// A pipe in memory, its writing end (`writes`) or its reading end.
    memory: struct { pipe: *Memory, writes: bool },

    /// Reads what's there into `buf`: 0 at its end, `WouldBlock` while
    /// nothing is. Never blocks.
    pub fn read(e: *End, buf: []u8) ReadError!usize {
        switch (e.*) {
            .none => return 0,
            .fd => |fd| while (true) {
                const rc = linux.read(fd, buf.ptr, buf.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => return rc,
                    .AGAIN => return error.WouldBlock,
                    .INTR => continue,
                    else => return error.Failed,
                }
            },
            // ponytail: zui holds 4 KiB of a child's output and reads
            // more at its next tick, so a 1 MiB answer takes about 256
            // frames; forinda/z-ui#1111 reads on as the buffer empties.
            .child => |c| return c.sources.read(c.process, c.stream orelse return 0, buf) catch |err| switch (err) {
                error.WouldBlock => error.WouldBlock,
                error.NoPipe => 0,
                error.ReadFailed => error.Failed,
            },
            .socket => |s| return if (windows) winsock.recv(s, buf) else unreachable,
            .memory => |m| {
                const p = m.pipe;
                if (p.bytes.items.len == 0) return if (p.writer_gone) 0 else error.WouldBlock;
                const n = @min(buf.len, p.bytes.items.len);
                @memcpy(buf[0..n], p.bytes.items[0..n]);
                p.bytes.replaceRangeAssumeCapacity(0, n, &.{});
                return n;
            },
        }
    }

    /// Writes what fits now; returns how much went. Never blocks.
    pub fn write(e: *End, bytes: []const u8) WriteError!usize {
        switch (e.*) {
            .none => return error.Broken,
            .fd => |fd| while (true) {
                const rc = linux.write(fd, bytes.ptr, bytes.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => return rc,
                    .AGAIN => return error.WouldBlock,
                    .INTR => continue,
                    .PIPE => return error.Broken,
                    else => return error.Failed,
                }
            },
            // A full pipe (`PIPE_NOWAIT`) takes what fits.
            // ponytail: a child's stdin is heard writable again only
            // `Sources.stdin_retry_ms` after it was full, so a server
            // takes 1 MiB in about 3 s; forinda/z-ui#1111's overlapped
            // writes lift it.
            .child => |c| return c.sources.write(c.process, bytes) catch |err| switch (err) {
                error.WouldBlock => error.WouldBlock,
                error.BrokenPipe, error.NoPipe => error.Broken,
                error.WriteFailed => error.Failed,
            },
            .socket => |s| return if (windows) winsock.send(s, bytes) else unreachable,
            .memory => |m| {
                const p = m.pipe;
                if (p.reader_gone) return error.Broken;
                const n = @min(bytes.len, p.cap -| p.bytes.items.len);
                if (n == 0) return if (bytes.len == 0) 0 else error.WouldBlock;
                p.bytes.appendSlice(p.gpa, bytes[0..n]) catch return error.Failed;
                return n;
            },
        }
    }

    /// Closed, `.none` after. A child's stdin is closed (it reads to its
    /// end); its stdout and stderr close with it (`Pipes.end`).
    pub fn close(e: *End) void {
        switch (e.*) {
            .none => {},
            .fd => |fd| _ = linux.close(fd),
            .child => |c| if (c.stream == null) c.sources.closeStdin(c.process),
            .socket => |s| if (windows) winsock.close(s) else unreachable,
            .memory => |m| {
                const p = m.pipe;
                if (m.writes) p.writer_gone = true else p.reader_gone = true;
                if (p.writer_gone and p.reader_gone) {
                    p.bytes.deinit(p.gpa);
                    p.gpa.destroy(p);
                }
            },
        }
        e.* = .none;
    }

    /// Its fd, what Linux's `Sources` watches; -1 unless `.fd`.
    pub fn fdOf(e: End) i32 {
        return switch (e) {
            .fd => |fd| fd,
            else => -1,
        };
    }

    pub fn isOpen(e: End) bool {
        return e != .none;
    }
};

/// A started server's ends and its process: a Linux pid, or a child of
/// zui's `Sources` (Windows), or neither (a test's fake, a socket).
pub const Pipes = struct {
    to_server: End,
    from_server: End,
    errors: End = .none,
    pid: ?linux.pid_t = null,
    child: ?Proc = null,

    pub const Proc = struct { sources: *Sources, process: Sources.Process };

    /// Every end closed, the process killed: a Linux one reaped
    /// (SIGKILL, then wait4); a `Sources` child ended with its job and
    /// reaped by `Sources` without waiting. `to_server` and
    /// `from_server` may be one socket: closed once.
    pub fn end(p: *Pipes) void {
        if (p.to_server == .fd and p.from_server == .fd and p.to_server.fd == p.from_server.fd) p.from_server = .none;
        if (p.to_server == .socket and p.from_server == .socket and p.to_server.socket.handle == p.from_server.socket.handle) p.from_server = .none;
        p.to_server.close();
        p.from_server.close();
        p.errors.close();
        if (p.pid) |pid| {
            _ = linux.kill(pid, .KILL);
            var status: i32 = 0;
            while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
        }
        if (p.child) |c| c.sources.kill(c.process);
        p.pid = null;
        p.child = null;
    }

    /// Whether its Linux process has exited (reaped then); a `Sources`
    /// child or none: false.
    // ponytail: a `Sources` child's exit is heard only in `Frame.exits`,
    // so a shutdown on Windows doesn't wait for a clean exit.
    pub fn exited(p: *Pipes) bool {
        const pid = p.pid orelse return false;
        var status: i32 = 0;
        const rc = linux.wait4(pid, &status, linux.W.NOHANG, null);
        if (linux.errno(rc) != .SUCCESS or rc == pid) {
            p.pid = null;
            return true;
        }
        return false;
    }
};

/// Windows: `argv` started through `sources` (in a job of its own),
/// stdin and stdout piped, stderr piped or swala's.
pub fn spawnChild(sources: *Sources, io: std.Io, argv: []const []const u8, env: ?*const std.process.Environ.Map, errors: enum { inherit, pipe }) error{ OutOfMemory, Failed }!Pipes {
    const process = sources.spawn(io, argv, .{ .stdin = .pipe, .stdout = .pipe, .stderr = if (errors == .pipe) .pipe else .inherit, .environ = env }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
    return .{
        .to_server = .{ .child = .{ .sources = sources, .process = process, .stream = null } },
        .from_server = .{ .child = .{ .sources = sources, .process = process, .stream = .stdout } },
        .errors = if (errors == .pipe) .{ .child = .{ .sources = sources, .process = process, .stream = .stderr } } else .none,
        .child = .{ .sources = sources, .process = process },
    };
}

/// A pipe in memory's two ends: what's written to the first is read
/// from the second. Close both.
pub fn memoryPair(gpa: std.mem.Allocator, cap: usize) error{OutOfMemory}!struct { writes: End, reads: End } {
    const m = try gpa.create(Memory);
    m.* = .{ .gpa = gpa, .cap = cap };
    return .{ .writes = .{ .memory = .{ .pipe = m, .writes = true } }, .reads = .{ .memory = .{ .pipe = m, .writes = false } } };
}

const testing = std.testing;

test "#670: a pipe in memory holds at most its cap; its reader gone, writes break; its writer gone, reads end once drained" {
    var ends = try memoryPair(testing.allocator, 8);
    defer ends.reads.close();
    try testing.expectEqual(8, try ends.writes.write("0123456789"));
    try testing.expectError(error.WouldBlock, ends.writes.write("x"));
    var buf: [4]u8 = undefined;
    try testing.expectEqual(4, try ends.reads.read(&buf));
    try testing.expectEqualStrings("0123", &buf);
    try testing.expectEqual(4, try ends.reads.read(&buf));
    try testing.expectError(error.WouldBlock, ends.reads.read(&buf));
    try testing.expectEqual(2, try ends.writes.write("ab"));
    ends.writes.close();
    try testing.expectEqual(.none, std.meta.activeTag(ends.writes));
    try testing.expectEqual(2, try ends.reads.read(&buf));
    try testing.expectEqual(0, try ends.reads.read(&buf));
    // The other way round: the reader gone, a write is a broken pipe.
    var two = try memoryPair(testing.allocator, 64);
    two.reads.close();
    try testing.expectError(error.Broken, two.writes.write("x"));
    two.writes.close(); // both closed: freed (the test's allocator checks)
}
