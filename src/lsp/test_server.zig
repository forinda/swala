// SPDX-License-Identifier: MIT

//! Test-only: a fake language server in the test's own thread (#46).
//! `launch` hands the client two pipes, as a spawned server's stdin and
//! stdout would be: in memory (#670: the same on every system), or
//! Linux pipes (`real_pipes`); the test reads what the client sent (`received`),
//! writes what a server would (`send`), closes either end to play a
//! crash, and moves bytes both ways (`pump`) until nothing moves.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const framing = @import("framing.zig");
const Client = @import("Client.zig");
const pipes = @import("pipes.zig");
const End = pipes.End;

pub const Fake = struct {
    gpa: std.mem.Allocator,
    /// Holds what `received` parses.
    arena: std.heap.ArenaAllocator,
    /// The fake's ends: what the client writes comes in on `in`; what
    /// the fake sends goes out on `out`.
    in: End = .none,
    out: End = .none,
    reader: framing.Reader = .{},
    queued: std.ArrayList(u8) = .empty,
    /// Times the client launched it.
    launches: usize = 0,
    /// The next launches fail so.
    fail: ?Client.LaunchError = null,
    /// Every message `received` gave, across launches.
    seen: std.ArrayList(std.json.Value) = .empty,
    /// What the fake stopped reading: nothing more is read (a hung server).
    deaf: bool = false,
    /// The next launches close the server's stdin at once: gone before
    /// it reads `initialize` (EPIPE on the first write).
    gone_at_start: bool = false,
    /// The next launches pipe a stderr too (#325): its write end.
    with_errors: bool = false,
    err: End = .none,
    /// The next launches use Linux pipes, not pipes in memory (a write
    /// to one whose reader is gone raises SIGPIPE).
    real_pipes: bool = false,

    /// One message a line (#512: an ACP agent), not `Content-Length`
    /// frames.
    lines: bool = false,

    pub fn init(gpa: std.mem.Allocator) Fake {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(f: *Fake) void {
        f.err.close();
        f.closeIn();
        f.closeOut();
        f.reader.deinit(f.gpa);
        f.queued.deinit(f.gpa);
        f.arena.deinit();
    }

    pub fn launch(f: *Fake) Client.Launch {
        return .{ .ctx = f, .call = call };
    }

    fn call(ctx: *anyopaque, argv: []const []const u8, tool: ?*Client.Tool) Client.LaunchError!Client.Pipes {
        // What a real launch would run: the program as set.
        if (tool) |t| if (argv.len > 0 and argv[0].len <= t.ran.len) {
            @memcpy(t.ran[0..argv[0].len], argv[0]);
            t.ran_len = argv[0].len;
        };
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.fail) |e| return e;
        f.closeIn();
        f.closeOut();
        f.reader.buf.clearRetainingCapacity();
        f.reader.taken = 0;
        f.queued.clearRetainingCapacity();
        f.deaf = false;
        const to = try f.pipe();
        const from = f.pipe() catch |e| {
            var x = to;
            x.writes.close();
            x.reads.close();
            return e;
        };
        var errors: End = .none;
        var err_w: End = .none;
        if (f.with_errors) {
            const e = f.pipe() catch |e| {
                var x = to;
                var y = from;
                for ([_]*End{ &x.writes, &x.reads, &y.writes, &y.reads }) |end| end.close();
                return e;
            };
            errors = e.reads;
            err_w = e.writes;
        }
        f.in = to.reads;
        f.out = from.writes;
        f.launches += 1;
        if (f.gone_at_start) f.closeIn();
        if (f.with_errors) {
            f.err.close();
            f.err = err_w;
        }
        return .{ .to_server = to.writes, .from_server = from.reads, .errors = errors };
    }

    const Pair = struct { writes: End, reads: End };

    /// A pipe's two ends: in memory, or Linux's (`real_pipes`).
    fn pipe(f: *Fake) Client.LaunchError!Pair {
        if (f.real_pipes) {
            if (builtin.os.tag != .linux) return error.Failed;
            var fds: [2]i32 = undefined;
            if (linux.errno(linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) return error.Failed;
            return .{ .writes = .{ .fd = fds[1] }, .reads = .{ .fd = fds[0] } };
        }
        const ends = try pipes.memoryPair(f.gpa, 64 << 10);
        return .{ .writes = ends.writes, .reads = ends.reads };
    }

    /// The server's stdout closed: as it crashing.
    pub fn closeOut(f: *Fake) void {
        f.out.close();
    }

    /// The server's stdin closed: the client's writes fail (EPIPE).
    pub fn closeIn(f: *Fake) void {
        f.in.close();
    }

    /// Sends `body` as a message (framed here).
    pub fn send(f: *Fake, body: []const u8) !void {
        if (f.lines) {
            try f.queued.ensureUnusedCapacity(f.gpa, body.len + 1);
            f.queued.appendSliceAssumeCapacity(body);
            f.queued.appendAssumeCapacity('\n');
        } else try framing.write(f.gpa, &f.queued, body);
        f.flush();
    }

    /// Writes `bytes` to its stderr (`with_errors`) as far as it takes.
    pub fn sendErr(f: *Fake, bytes: []const u8) usize {
        return f.err.write(bytes) catch 0;
    }

    /// Reads at most `n` bytes of what the client wrote, dropped (a
    /// server reading slowly).
    pub fn drainSome(f: *Fake, n: usize) usize {
        var buf: [64 << 10]u8 = undefined;
        return f.in.read(buf[0..@min(n, buf.len)]) catch 0;
    }

    /// Sends raw bytes, framed or not.
    pub fn sendRaw(f: *Fake, bytes: []const u8) !void {
        try f.queued.appendSlice(f.gpa, bytes);
        f.flush();
    }

    /// Writes what's queued, to where the pipe is full.
    pub fn flush(f: *Fake) void {
        while (f.out.isOpen() and f.queued.items.len > 0) {
            const rc = f.out.write(f.queued.items) catch break;
            const left = f.queued.items.len - rc;
            std.mem.copyForwards(u8, f.queued.items[0..left], f.queued.items[rc..]);
            f.queued.shrinkRetainingCapacity(left);
        }
    }

    /// Reads what the client wrote; true when anything came.
    pub fn drain(f: *Fake) !bool {
        if (!f.in.isOpen() or f.deaf) return false;
        var buf: [64 << 10]u8 = undefined;
        var any = false;
        while (true) {
            const rc = f.in.read(&buf) catch break;
            if (rc == 0) break;
            try f.reader.feed(f.gpa, buf[0..rc]);
            any = true;
        }
        return any;
    }

    /// Every message the client sent since last asked, parsed (valid
    /// until `deinit`). Read with `pump` first.
    pub fn received(f: *Fake) ![]std.json.Value {
        _ = try f.drain();
        var out: std.ArrayList(std.json.Value) = .empty;
        const a = f.arena.allocator();
        if (f.lines) {
            const buf = &f.reader.buf;
            while (std.mem.indexOfScalar(u8, buf.items, '\n')) |nl| {
                try out.append(a, try std.json.parseFromSliceLeaky(std.json.Value, a, buf.items[0..nl], .{}));
                buf.replaceRangeAssumeCapacity(0, nl + 1, &.{});
            }
        } else while (try f.reader.next()) |body| try out.append(a, try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}));
        try f.seen.appendSlice(a, out.items);
        return out.items;
    }

    /// The messages received whose method is `method`.
    pub fn named(f: *Fake, msgs: []const std.json.Value, method: []const u8) ![]std.json.Value {
        var out: std.ArrayList(std.json.Value) = .empty;
        for (msgs) |m| if (m.object.get("method")) |n| if (std.mem.eql(u8, n.string, method)) try out.append(f.arena.allocator(), m);
        return out.items;
    }
};

/// Moves bytes between `f` and `c` until neither moves any; what the
/// client heard goes to `heard`. Messages the client sent stay for
/// `received` (read here as the pipe fills, so the client never waits).
pub fn pump(f: *Fake, c: *Client, arena: std.mem.Allocator, heard: *std.ArrayList(Client.Heard)) !void {
    var rounds: usize = 0;
    while (rounds < 10_000) : (rounds += 1) {
        f.flush();
        const before = .{ heard.items.len, f.queued.items.len, c.out.items.len - c.written, c.state };
        try c.readable(arena, heard);
        c.writable();
        const read = try f.drain();
        f.flush();
        const after = .{ heard.items.len, f.queued.items.len, c.out.items.len - c.written, c.state };
        if (!read and std.meta.eql(before, after)) break;
    }
}

/// Starts `c` on `f` and answers its `initialize` with `result` (JSON):
/// the client is ready.
pub fn ready(f: *Fake, c: *Client, arena: std.mem.Allocator, result: []const u8) !void {
    try c.start(f.launch(), &.{"fake"}, "file:///project", null);
    var heard: std.ArrayList(Client.Heard) = .empty;
    try pump(f, c, arena, &heard);
    const init = (try f.named(try f.received(), "initialize"))[0];
    try f.send(try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ init.object.get("id").?.integer, result }));
    try pump(f, c, arena, &heard);
    if (c.state != .ready) return error.NotReady;
}
