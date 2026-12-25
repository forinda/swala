// SPDX-License-Identifier: MIT

//! Test-only: a fake language server in the test's own thread (#46).
//! `launch` hands the client two pipes, as a spawned server's stdin and
//! stdout would be; the test reads what the client sent (`received`),
//! writes what a server would (`send`), closes either end to play a
//! crash, and moves bytes both ways (`pump`) until nothing moves.

const std = @import("std");
const linux = std.os.linux;
const framing = @import("framing.zig");
const Client = @import("Client.zig");

pub const Fake = struct {
    gpa: std.mem.Allocator,
    /// Holds what `received` parses.
    arena: std.heap.ArenaAllocator,
    /// The fake's ends: what the client writes comes in on `in`; what
    /// the fake sends goes out on `out`.
    in: i32 = -1,
    out: i32 = -1,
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
    err: i32 = -1,
    /// One message a line (#512: an ACP agent), not `Content-Length`
    /// frames.
    lines: bool = false,

    pub fn init(gpa: std.mem.Allocator) Fake {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(f: *Fake) void {
        if (f.err >= 0) _ = linux.close(f.err);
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
        var to: [2]i32 = undefined;
        var from: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&to, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) return error.Failed;
        if (linux.errno(linux.pipe2(&from, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) {
            for (to) |fd| _ = linux.close(fd);
            return error.Failed;
        }
        var errors: i32 = -1;
        var err_w: i32 = -1;
        if (f.with_errors) {
            var e: [2]i32 = undefined;
            if (linux.errno(linux.pipe2(&e, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) {
                for (to ++ from) |fd| _ = linux.close(fd);
                return error.Failed;
            }
            errors = e[0];
            err_w = e[1];
        }
        f.in = to[0];
        f.out = from[1];
        f.launches += 1;
        if (f.gone_at_start) f.closeIn();
        if (f.with_errors) {
            if (f.err >= 0) _ = linux.close(f.err);
            f.err = err_w;
        }
        return .{ .to_server = to[1], .from_server = from[0], .errors = errors };
    }

    /// The server's stdout closed: as it crashing.
    pub fn closeOut(f: *Fake) void {
        if (f.out >= 0) _ = linux.close(f.out);
        f.out = -1;
    }

    /// The server's stdin closed: the client's writes fail (EPIPE).
    pub fn closeIn(f: *Fake) void {
        if (f.in >= 0) _ = linux.close(f.in);
        f.in = -1;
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

    /// Sends raw bytes, framed or not.
    pub fn sendRaw(f: *Fake, bytes: []const u8) !void {
        try f.queued.appendSlice(f.gpa, bytes);
        f.flush();
    }

    /// Writes what's queued, to where the pipe is full.
    pub fn flush(f: *Fake) void {
        while (f.out >= 0 and f.queued.items.len > 0) {
            const rc = linux.write(f.out, f.queued.items.ptr, f.queued.items.len);
            if (linux.errno(rc) != .SUCCESS) break;
            const left = f.queued.items.len - rc;
            std.mem.copyForwards(u8, f.queued.items[0..left], f.queued.items[rc..]);
            f.queued.shrinkRetainingCapacity(left);
        }
    }

    /// Reads what the client wrote; true when anything came.
    pub fn drain(f: *Fake) !bool {
        if (f.in < 0 or f.deaf) return false;
        var buf: [64 << 10]u8 = undefined;
        var any = false;
        while (true) {
            const rc = linux.read(f.in, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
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
