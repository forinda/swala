// SPDX-License-Identifier: MIT

//! pkt-lines, the framing of git's wire protocol (#448,
//! https://git-scm.com/docs/protocol-common#_pkt_line_format): four hex
//! digits of length (its own four included), then that many bytes less
//! four. `0000` is a flush, `0001` a delimiter, `0002` a response's end;
//! `0003` and lengths 1–3 mean nothing and are refused. A line is at most
//! `max_len` bytes with its length.
//!
//! The stream is untrusted: a length that isn't four hex digits, past
//! `max_len`, or past the stream's end is `Malformed`; nothing is read
//! past what the length said.

const std = @import("std");

/// The longest pkt-line, length included (LARGE_PACKET_MAX).
pub const max_len = 65520;
/// The most data a pkt-line carries.
pub const max_data = max_len - 4;

pub const Error = error{ Malformed, EndOfStream, ReadFailed };

/// What a read found.
pub const Packet = union(enum) {
    flush,
    delim,
    response_end,
    /// Its bytes, borrowed from the reader's buffer until the next read.
    data: []const u8,
};

/// The next pkt-line from `r`, its data in `buf` (at least `max_data`).
pub fn read(r: *std.Io.Reader, buf: []u8) Error!Packet {
    var head: [4]u8 = undefined;
    const got = r.readSliceShort(&head) catch return error.ReadFailed;
    if (got == 0) return error.EndOfStream;
    if (got < 4) return error.Malformed;
    var len: usize = 0;
    for (head) |c| len = len * 16 + (std.fmt.charToDigit(c, 16) catch return error.Malformed);
    switch (len) {
        0 => return .flush,
        1 => return .delim,
        2 => return .response_end,
        3 => return error.Malformed,
        else => {},
    }
    if (len > max_len or len - 4 > buf.len) return error.Malformed;
    const data = buf[0 .. len - 4];
    r.readSliceAll(data) catch |e| return switch (e) {
        error.EndOfStream => error.Malformed,
        error.ReadFailed => error.ReadFailed,
    };
    return .{ .data = data };
}

/// `data` as a pkt-line (at most `max_data` bytes).
pub fn write(w: *std.Io.Writer, data: []const u8) error{ WriteFailed, TooLong }!void {
    if (data.len > max_data) return error.TooLong;
    var head: [4]u8 = undefined;
    _ = std.fmt.bufPrint(&head, "{x:0>4}", .{data.len + 4}) catch unreachable;
    try w.writeAll(&head);
    try w.writeAll(data);
}

/// A line of text as a pkt-line with its newline, as git writes them.
pub fn writeLine(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) error{ WriteFailed, TooLong }!void {
    var buf: [max_data]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return error.TooLong;
    return write(w, line);
}

pub fn flush(w: *std.Io.Writer) error{WriteFailed}!void {
    try w.writeAll("0000");
}

pub fn delim(w: *std.Io.Writer) error{WriteFailed}!void {
    try w.writeAll("0001");
}

/// A line's text without its one trailing newline.
pub fn text(data: []const u8) []const u8 {
    return if (data.len > 0 and data[data.len - 1] == '\n') data[0 .. data.len - 1] else data;
}

const testing = std.testing;

test "lines, flush, delimiter and response end read back as written" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeLine(&out.writer, "command={s}", .{"ls-refs"});
    try delim(&out.writer);
    try write(&out.writer, "");
    try flush(&out.writer);
    try out.writer.writeAll("0002");
    try testing.expectEqualStrings("0014command=ls-refs\n000100040000" ++ "0002", out.written());
    var r: std.Io.Reader = .fixed(out.written());
    var buf: [max_data]u8 = undefined;
    try testing.expectEqualStrings("command=ls-refs", text((try read(&r, &buf)).data));
    try testing.expectEqual(Packet.delim, try read(&r, &buf));
    try testing.expectEqualStrings("", (try read(&r, &buf)).data);
    try testing.expectEqual(Packet.flush, try read(&r, &buf));
    try testing.expectEqual(Packet.response_end, try read(&r, &buf));
    try testing.expectError(error.EndOfStream, read(&r, &buf));
}

test "the longest line is taken, one past it refused; lengths that mean nothing refused" {
    var big: [max_data + 1]u8 = @splat('x');
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, big[0..max_data]);
    try testing.expectError(error.TooLong, write(&out.writer, &big));
    var buf: [max_data]u8 = undefined;
    var r: std.Io.Reader = .fixed(out.written());
    try testing.expectEqual(@as(usize, max_data), (try read(&r, &buf)).data.len);
    for ([_][]const u8{ "fff1", "0003", "0001x"[0..4], "000z", "0g10", "-001", "0005" }) |bad| {
        if (std.mem.eql(u8, bad, "0001")) continue;
        var rr: std.Io.Reader = .fixed(bad);
        try testing.expectError(error.Malformed, read(&rr, &buf));
    }
    var short: std.Io.Reader = .fixed("0009ab");
    try testing.expectError(error.Malformed, read(&short, &buf));
    var partial: std.Io.Reader = .fixed("00");
    try testing.expectError(error.Malformed, read(&partial, &buf));
}
