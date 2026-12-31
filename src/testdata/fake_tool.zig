// SPDX-License-Identifier: MIT

//! A fake formatter or linter for `format.zig`'s tests (#669), on every
//! system (a shell script doesn't run on Windows). Its first argument
//! says what it does:
//! - `upper`: stdin to stdout, ASCII letters upper-cased;
//! - `fail`: reads stdin, writes two lines on stderr, exits 2;
//! - `hang`: never answers, gone after 30 s;
//! - `trickle`: a byte every 10 ms, for 30 s;
//! - `orphan`: starts a copy of itself that hangs holding stdin unread
//!   (its own output to nowhere), says `ok` and exits 0.

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = if (args.len > 1) args[1] else "";
    var out = std.Io.File.stdout().writerStreaming(io, &.{});
    var err = std.Io.File.stderr().writerStreaming(io, &.{});
    if (std.mem.eql(u8, mode, "hang")) {
        io.sleep(.fromSeconds(30), .awake) catch {};
        return 0;
    }
    if (std.mem.eql(u8, mode, "trickle")) {
        for (0..3000) |_| {
            out.interface.writeAll("a") catch return 0;
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return 0;
    }
    if (std.mem.eql(u8, mode, "orphan")) {
        var self_buf: [4096]u8 = undefined;
        const n = try std.process.executablePath(io, &self_buf);
        _ = try std.process.spawn(io, .{ .argv = &.{ self_buf[0..n], "hang" }, .stdin = .inherit, .stdout = .ignore, .stderr = .ignore });
        try out.interface.writeAll("ok");
        return 0;
    }
    var in_buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buf);
    if (std.mem.eql(u8, mode, "fail")) {
        _ = in.interface.discardRemaining() catch {};
        try err.interface.writeAll("error: expected ; at 1:5\nmore\n");
        return 2;
    }
    if (std.mem.eql(u8, mode, "upper")) {
        while (true) {
            const chunk = in.interface.peekGreedy(1) catch break;
            var up: [4096]u8 = undefined;
            const n = @min(chunk.len, up.len);
            for (chunk[0..n], up[0..n]) |c, *u| u.* = std.ascii.toUpper(c);
            try out.interface.writeAll(up[0..n]);
            in.interface.toss(n);
        }
        return 0;
    }
    try err.interface.writeAll("fake-tool: upper, fail, hang, trickle or orphan\n");
    return 64;
}
