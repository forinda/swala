// SPDX-License-Identifier: MIT

//! The Language Server Protocol's base protocol (#46): each message is a
//! header section, `Content-Length: N` and maybe other headers, each line
//! ended by "\r\n", an empty line, then N bytes of JSON.
//! https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#baseProtocol
//!
//! What a server sends is untrusted: `Reader` takes bytes as they come
//! and hands out whole bodies, bounded (`max_header`, `max_body`, checked
//! before anything is allocated for a body). A header it can't read is
//! `Malformed`, a body too big `TooLarge`; either way the stream can't
//! be trusted to find the next message, so the caller closes it.

const std = @import("std");

/// Most bytes of a header section, its empty line included.
pub const max_header = 4096;
/// Most bytes of a body.
pub const max_body = 16 << 20;

pub const Error = error{
    /// No `Content-Length` or two, a value that isn't digits, a line not
    /// ended by "\r\n", or a header section past `max_header`.
    Malformed,
    /// A `Content-Length` past `max_body`.
    TooLarge,
};

/// Bytes in, whole bodies out.
pub const Reader = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Bytes at the front of `buf` already handed out.
    taken: usize = 0,

    pub fn deinit(r: *Reader, gpa: std.mem.Allocator) void {
        r.buf.deinit(gpa);
        r.* = undefined;
    }

    /// Adds `bytes` after what came before. The body `next` handed out
    /// last is gone after it.
    pub fn feed(r: *Reader, gpa: std.mem.Allocator, bytes: []const u8) (Error || error{OutOfMemory})!void {
        // What was handed out goes first: the buffer holds at most one
        // message in the making.
        if (r.taken > 0) {
            const left = r.buf.items.len - r.taken;
            std.mem.copyForwards(u8, r.buf.items[0..left], r.buf.items[r.taken..]);
            r.buf.shrinkRetainingCapacity(left);
            r.taken = 0;
        }
        // `next` refuses a header or body past the limits before reading
        // more; this bounds what a caller feeding without `next` keeps:
        // one message in the making, and the piece fed after it. What
        // was buffered is counted, not what comes: a whole message at the
        // limit followed by the next's start in one read is good (#353
        // review).
        if (r.buf.items.len > max_header + max_body) return error.TooLarge;
        try r.buf.appendSlice(gpa, bytes);
    }

    /// The next whole body, valid until the next `feed`; null until one
    /// is in. An error is for good: the stream is lost.
    pub fn next(r: *Reader) Error!?[]const u8 {
        const rest = r.buf.items[r.taken..];
        const scan = rest[0..@min(rest.len, max_header)];
        const found = std.mem.indexOf(u8, scan, "\r\n\r\n");
        // A header line ended by a bare newline is refused at once (no
        // waiting for an empty line that never comes); the body's
        // newlines are its own.
        const head = if (found) |e| scan[0 .. e + 2] else scan;
        for (head, 0..) |c, i| if (c == '\n' and (i == 0 or head[i - 1] != '\r')) return error.Malformed;
        const end = found orelse {
            if (rest.len >= max_header) return error.Malformed;
            return null;
        };
        var length: ?u64 = null;
        var lines = std.mem.splitSequence(u8, scan[0..end], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Malformed;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], "Content-Length")) continue; // Content-Type, others
            if (length != null) return error.Malformed;
            // HTTP's optional whitespace around the value; then digits only.
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (value.len == 0) return error.Malformed;
            var n: u64 = 0;
            for (value) |c| {
                if (c < '0' or c > '9') return error.Malformed;
                n = std.math.mul(u64, n, 10) catch return error.Malformed;
                n = std.math.add(u64, n, c - '0') catch return error.Malformed;
            }
            length = n;
        }
        const len = length orelse return error.Malformed;
        if (len > max_body) return error.TooLarge;
        const start = end + 4;
        if (rest.len - start < len) return null;
        const body = rest[start..][0..@intCast(len)];
        r.taken += start + body.len;
        return body;
    }
};

/// Appends `body` to `out` as one message.
pub fn write(gpa: std.mem.Allocator, out: *std.ArrayList(u8), body: []const u8) error{OutOfMemory}!void {
    var head: [64]u8 = undefined;
    const h = std.fmt.bufPrint(&head, "Content-Length: {d}\r\n\r\n", .{body.len}) catch unreachable;
    try out.ensureUnusedCapacity(gpa, h.len + body.len);
    out.appendSliceAssumeCapacity(h);
    out.appendSliceAssumeCapacity(body);
}

const testing = std.testing;

/// Every body in `stream`, fed `step` bytes at a time, into `out`.
fn bodies(gpa: std.mem.Allocator, stream: []const u8, step: usize, out: *std.ArrayList([]u8)) !void {
    var r: Reader = .{};
    defer r.deinit(gpa);
    var at: usize = 0;
    while (at < stream.len) {
        const n = @min(step, stream.len - at);
        try r.feed(gpa, stream[at..][0..n]);
        at += n;
        while (try r.next()) |b| try out.append(gpa, try gpa.dupe(u8, b));
    }
}

fn freeAll(gpa: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |b| gpa.free(b);
    list.deinit(gpa);
}

const good = "Content-Length: 7\r\n\r\n{\"a\":1}" ++
    "content-type: application/vscode-jsonrpc; charset=utf-8\r\nCONTENT-LENGTH:2\r\nX-Other: y\r\n\r\n[]" ++
    "Content-Length: 0\r\n\r\n";

test "a message at the limit and the next one's start in the same read: both bodies" {
    const gpa = testing.allocator;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const big = try gpa.alloc(u8, max_body);
    defer gpa.free(big);
    @memset(big, ' ');
    big[0] = '[';
    big[big.len - 1] = ']';
    try write(gpa, &stream, big);
    // The next one 8 KiB: past `max_header` beyond the first.
    const next = try gpa.alloc(u8, 8 << 10);
    defer gpa.free(next);
    @memset(next, ' ');
    next[0] = '[';
    next[next.len - 1] = ']';
    try write(gpa, &stream, next);
    var got: std.ArrayList([]u8) = .empty;
    defer freeAll(gpa, &got);
    try bodies(gpa, stream.items, 64 << 10, &got);
    try testing.expectEqual(2, got.items.len);
    try testing.expectEqual(max_body, got.items[0].len);
    try testing.expectEqual(next.len, got.items[1].len);
}

test "two messages in one feed, then byte by byte: the same bodies; header names in any case" {
    const gpa = testing.allocator;
    for ([_]usize{ good.len, 1, 3 }) |step| {
        var got: std.ArrayList([]u8) = .empty;
        defer freeAll(gpa, &got);
        try bodies(gpa, good, step, &got);
        try testing.expectEqual(3, got.items.len);
        try testing.expectEqualStrings("{\"a\":1}", got.items[0]);
        try testing.expectEqualStrings("[]", got.items[1]);
        try testing.expectEqualStrings("", got.items[2]);
    }
}

test "newlines in a body (pretty JSON) are the body's, fed whole or byte by byte" {
    const stream = "Content-Length: 9\r\n\r\n{\n\"a\":1\n}Content-Length: 2\r\n\r\n{}";
    for ([_]usize{ stream.len, 1 }) |step| {
        var out: std.ArrayList([]u8) = .empty;
        defer freeAll(testing.allocator, &out);
        try bodies(testing.allocator, stream, step, &out);
        try testing.expectEqual(2, out.items.len);
        try testing.expectEqualStrings("{\n\"a\":1\n}", out.items[0]);
    }
}

test "write frames a body so a reader reads it back" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try write(gpa, &out, "{\"x\":\"é\"}");
    try testing.expectEqualStrings("Content-Length: 10\r\n\r\n{\"x\":\"é\"}", out.items);
}

fn expectFails(want: anyerror, stream: []const u8) !void {
    var r: Reader = .{};
    defer r.deinit(testing.allocator);
    const got = blk: {
        r.feed(testing.allocator, stream) catch |e| break :blk e;
        while (r.next() catch |e| break :blk e) |_| {}
        return error.TestExpectedError;
    };
    try testing.expectEqual(want, got);
}

test "malformed headers: no length, two, signs, hex, spaces inside, overflow, bare newlines, a header too long" {
    try expectFails(error.Malformed, "Content-Type: x\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: +2\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: -2\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: 0x10\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: 1 2\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: \r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: 99999999999999999999\r\n\r\n{}");
    try expectFails(error.Malformed, "Content-Length: 2\n\n{}");
    try expectFails(error.Malformed, "Content-Length: 2\r\nno colon\r\n\r\n{}");
    try expectFails(error.TooLarge, "Content-Length: 16777217\r\n\r\n");
    const long = "X: " ++ @as([max_header]u8, @splat('a')) ++ "\r\n";
    try expectFails(error.Malformed, long);
    // At the limit, a body is fine (none is allocated before it's in).
    var r: Reader = .{};
    defer r.deinit(testing.allocator);
    try r.feed(testing.allocator, "Content-Length: 16777216\r\n\r\n");
    try testing.expectEqual(null, try r.next());
}

test "every prefix and every byte flip of a good stream: no panic, only an error or bodies" {
    const gpa = testing.allocator;
    var copy: [good.len]u8 = undefined;
    for (0..good.len + 1) |n| {
        var got: std.ArrayList([]u8) = .empty;
        defer freeAll(gpa, &got);
        try bodies(gpa, good[0..n], 5, &got);
    }
    for (0..good.len) |i| for ([_]u8{ 0x00, 0x01, 0x0a, 0x0d, 0x20, 0x30, 0x39, 0x3a, 0x80, 0xff }) |x| {
        copy = good.*;
        copy[i] ^= x;
        var got: std.ArrayList([]u8) = .empty;
        defer freeAll(gpa, &got);
        bodies(gpa, &copy, 7, &got) catch |e| switch (e) {
            error.Malformed, error.TooLarge => {},
            else => return e,
        };
    };
}

fn readAll(gpa: std.mem.Allocator) !void {
    var r: Reader = .{};
    defer r.deinit(gpa);
    try r.feed(gpa, good[0..10]);
    _ = try r.next();
    try r.feed(gpa, good[10..]);
    var n: usize = 0;
    while (try r.next()) |_| n += 1;
    if (n != 3) return error.TestUnexpectedResult;
}

test "out of memory anywhere while reading: an error, nothing leaked" {
    try testing.checkAllAllocationFailures(testing.allocator, readAll, .{});
}
