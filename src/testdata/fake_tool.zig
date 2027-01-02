// SPDX-License-Identifier: MIT

//! A fake formatter or linter for `format.zig`'s tests (#669), on every
//! system (a shell script doesn't run on Windows). Its first argument
//! says what it does:
//! - `upper`: stdin to stdout, ASCII letters upper-cased;
//! - `fail`: reads stdin, writes two lines on stderr, exits 2;
//! - `hang`: never answers, gone after 30 s;
//! - `trickle`: a byte every 10 ms, for 30 s;
//! - `orphan`: starts a copy of itself that hangs holding stdin unread
//!   (its own output to nowhere), says `ok` and exits 0;
//! - `lsp` (#670): a language server: says `starting` on stderr,
//!   answers `initialize` with full text sync, and each `didOpen` with
//!   a diagnostic saying how many bytes its text had (`lsp big`: that
//!   message then 1 MiB of `y`); exits 3 at its stdin's end.
//! - `dap` (#679): a debug adapter: says `starting` on stderr, answers
//!   every request with success (`initialize` followed by the
//!   `initialized` event), and exits 0 once `disconnect` is answered, 3
//!   at its stdin's end.
//! - `interrupt` (#681, Windows): a kernel waiting to be interrupted as
//!   ipykernel is there: the event `JPY_INTERRUPT_EVENT` names (a handle
//!   it inherited) waited on, then `interrupted` on stderr (exit 0);
//!   `no event` (exit 2) without one, `timed out` (exit 1) after 20 s.

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = if (args.len > 1) args[1] else "";
    var out = std.Io.File.stdout().writerStreaming(io, &.{});
    var err = std.Io.File.stderr().writerStreaming(io, &.{});
    if (std.mem.eql(u8, mode, "interrupt")) {
        if (@import("builtin").os.tag != .windows) return 2;
        const text = init.environ_map.get("JPY_INTERRUPT_EVENT") orelse {
            try err.interface.writeAll("no event\n");
            return 2;
        };
        const value = std.fmt.parseInt(usize, text, 10) catch {
            try err.interface.writeAll("no event\n");
            return 2;
        };
        const h: std.os.windows.HANDLE = @ptrFromInt(value);
        if (WaitForSingleObject(h, 20_000) != 0) {
            try err.interface.writeAll("timed out\n");
            return 1;
        }
        try err.interface.writeAll("interrupted\n");
        return 0;
    }
    // A program that closes its stderr and goes on running (#698 review).
    if (std.mem.eql(u8, mode, "quiet")) {
        std.Io.File.stderr().close(io);
        io.sleep(.fromSeconds(30), .awake) catch {};
        return 0;
    }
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
    if (std.mem.eql(u8, mode, "dap")) return dap(init.arena.allocator(), &in.interface, &out.interface, &err.interface);
    if (std.mem.eql(u8, mode, "lsp")) return lsp(init.arena.allocator(), &in.interface, &out.interface, &err.interface, args.len > 2 and std.mem.eql(u8, args[2], "big"));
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
    try err.interface.writeAll("fake-tool: upper, fail, hang, trickle, orphan, lsp or dap\n");
    return 64;
}

fn lsp(a: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer, big: bool) !u8 {
    const pad = try a.alloc(u8, if (big) 1 << 20 else 0);
    @memset(pad, 'y');
    try err.writeAll("starting\n");
    while (true) {
        // `Content-Length: N`, then a blank line, then N bytes.
        var len: ?usize = null;
        while (true) {
            const line = in.takeDelimiterInclusive('\n') catch return 3;
            const t = std.mem.trim(u8, line, "\r\n");
            if (t.len == 0) break;
            if (std.mem.startsWith(u8, t, "Content-Length: ")) len = try std.fmt.parseInt(usize, t["Content-Length: ".len..], 10);
        }
        const body = in.readAlloc(a, len orelse return 2) catch return 3;
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        const method = if (msg.object.get("method")) |m| m.string else "";
        var reply: ?[]const u8 = null;
        if (std.mem.eql(u8, method, "initialize")) {
            reply = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"capabilities\":{{\"textDocumentSync\":1}}}}}}", .{msg.object.get("id").?.integer});
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            const doc = msg.object.get("params").?.object.get("textDocument").?.object;
            reply = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"message\":\"{d} bytes{s}\"}}]}}}}", .{ doc.get("uri").?.string, doc.get("text").?.string.len, pad });
        }
        if (reply) |r| {
            try out.print("Content-Length: {d}\r\n\r\n{s}", .{ r.len, r });
            try out.flush();
        }
    }
}

fn dap(a: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    try err.writeAll("starting\n");
    var seq: i64 = 1;
    while (true) {
        var len: ?usize = null;
        while (true) {
            const line = in.takeDelimiterInclusive('\n') catch return 3;
            const t = std.mem.trim(u8, line, "\r\n");
            if (t.len == 0) break;
            if (std.mem.startsWith(u8, t, "Content-Length: ")) len = try std.fmt.parseInt(usize, t["Content-Length: ".len..], 10);
        }
        const body = in.readAlloc(a, len orelse return 2) catch return 3;
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        if (!std.mem.eql(u8, (msg.object.get("type") orelse continue).string, "request")) continue;
        const command = msg.object.get("command").?.string;
        const reply = try std.fmt.allocPrint(a, "{{\"seq\":{d},\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"{s}\",\"body\":{{}}}}", .{ seq, msg.object.get("seq").?.integer, command });
        seq += 1;
        try out.print("Content-Length: {d}\r\n\r\n{s}", .{ reply.len, reply });
        if (std.mem.eql(u8, command, "initialize")) {
            const ev = try std.fmt.allocPrint(a, "{{\"seq\":{d},\"type\":\"event\",\"event\":\"initialized\"}}", .{seq});
            seq += 1;
            try out.print("Content-Length: {d}\r\n\r\n{s}", .{ ev.len, ev });
        }
        try out.flush();
        if (std.mem.eql(u8, command, "disconnect")) return 0;
    }
}

extern "kernel32" fn WaitForSingleObject(h: std.os.windows.HANDLE, ms: u32) callconv(.winapi) u32;
