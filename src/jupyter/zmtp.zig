// SPDX-License-Identifier: MIT

//! ZMTP 3.1, the ZeroMQ wire protocol, as far as Jupyter's kernels need
//! it (#321): the 64-byte greeting, the NULL mechanism's handshake
//! (`READY` with its properties), frames short and long, commands, and
//! messages of several frames. Only the bytes: `Socket.zig` moves them.
//! https://rfc.zeromq.org/spec/37/ (ZMTP 3.1), https://rfc.zeromq.org/spec/23/
//!
//! What the peer sends is untrusted: every length is checked against
//! what's there and against the limits (`max_frame`, `max_message`,
//! `max_parts`, `max_command`) as soon as its header is in, before its
//! bytes arrive; anything else is `Malformed`.
// ponytail: the NULL mechanism only (Jupyter's kernels on loopback use
// it); PLAIN and CURVE when a remote kernel needs them.

const std = @import("std");

/// The greeting's length, in both directions.
pub const greeting_len = 64;
/// Largest frame taken: an image output, base64'd, fits.
pub const max_frame: u64 = 64 << 20;
/// Largest message, its frames together.
pub const max_message: u64 = 64 << 20;
/// Most frames in a message (Jupyter's six, routing ids, buffers).
pub const max_parts = 64;
/// Largest command body (`READY` and its properties, `ERROR`).
pub const max_command = 4096;

pub const flag_more: u8 = 0x01;
pub const flag_long: u8 = 0x02;
pub const flag_command: u8 = 0x04;

pub const Error = error{
    /// Not ZMTP, or ZMTP broken.
    Malformed,
    /// A frame, message or command past its limit.
    TooLarge,
    /// ZMTP before 3.0, or a mechanism other than NULL.
    Unsupported,
};

/// What the peer's greeting says.
pub const Greeting = struct { major: u8, minor: u8, as_server: bool };

/// A command: its name and the bytes after it.
pub const Command = struct { name: []const u8, data: []const u8 };

pub const Item = union(enum) {
    greeting: Greeting,
    command: Command,
    /// The frames of one message, slices of the reader's buffer: good
    /// until the next `feed`.
    message: []const []const u8,
};

/// swala's greeting: version 3.1, NULL.
pub fn greeting() [greeting_len]u8 {
    var g: [greeting_len]u8 = @splat(0);
    g[0] = 0xff;
    g[9] = 0x7f;
    g[10] = 3;
    g[11] = 1;
    @memcpy(g[12..16], "NULL");
    return g;
}

/// The peer's greeting, checked.
pub fn parseGreeting(g: *const [greeting_len]u8) Error!Greeting {
    if (g[0] != 0xff or g[9] & 0x01 == 0) return error.Malformed;
    if (g[10] < 3) return error.Unsupported;
    const mechanism = g[12..32];
    if (!std.mem.eql(u8, mechanism[0..4], "NULL")) return error.Unsupported;
    for (mechanism[4..]) |b| if (b != 0) return error.Unsupported;
    return .{ .major = g[10], .minor = g[11], .as_server = g[32] != 0 };
}

/// Reads ZMTP from bytes as they come: the greeting first, then
/// commands and messages.
pub const Reader = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Bytes of `buf` read already.
    taken: usize = 0,
    greeted: bool = false,
    parts: [max_parts][]const u8 = undefined,

    pub fn deinit(r: *Reader, gpa: std.mem.Allocator) void {
        r.buf.deinit(gpa);
        r.* = undefined;
    }

    /// Adds `bytes`; what `next` gave before is no longer good.
    pub fn feed(r: *Reader, gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!void {
        if (r.taken > 0) {
            const left = r.buf.items.len - r.taken;
            std.mem.copyForwards(u8, r.buf.items[0..left], r.buf.items[r.taken..]);
            r.buf.shrinkRetainingCapacity(left);
            r.taken = 0;
        }
        try r.buf.appendSlice(gpa, bytes);
    }

    /// The next whole item, or null until more bytes come.
    pub fn next(r: *Reader) Error!?Item {
        const b = r.buf.items;
        if (!r.greeted) {
            // Refused as soon as it can't be ZMTP, not 64 bytes later.
            if (b.len > r.taken and b[r.taken] != 0xff) return error.Malformed;
            if (b.len - r.taken < greeting_len) return null;
            const g = try parseGreeting(b[r.taken..][0..greeting_len]);
            r.taken += greeting_len;
            r.greeted = true;
            return .{ .greeting = g };
        }
        // A message is taken only once all its frames are in: until then
        // its frames stay where they are, read again from its start.
        var at = r.taken;
        var n: usize = 0;
        var total: u64 = 0;
        while (true) {
            if (b.len - at < 1) return null;
            const flags = b[at];
            if (flags & ~(flag_more | flag_long | flag_command) != 0) return error.Malformed;
            const head: usize = if (flags & flag_long != 0) 9 else 2;
            if (b.len - at < head) return null;
            const size: u64 = if (flags & flag_long != 0) std.mem.readInt(u64, b[at + 1 ..][0..8], .big) else b[at + 1];
            const command = flags & flag_command != 0;
            if (command) {
                if (flags & flag_more != 0 or n > 0) return error.Malformed;
                if (size > max_command) return error.TooLarge;
            } else {
                if (size > max_frame) return error.TooLarge;
                total += size;
                if (total > max_message or n == max_parts) return error.TooLarge;
            }
            if (b.len - at - head < size) return null;
            const body = b[at + head ..][0..@intCast(size)];
            at += head + body.len;
            if (command) {
                if (body.len < 1) return error.Malformed;
                // Widened first: 1 + a 255-byte length overflows a u8.
                const name_len: usize = body[0];
                if (name_len == 0 or name_len > body.len - 1) return error.Malformed;
                r.taken = at;
                return .{ .command = .{ .name = body[1..][0..name_len], .data = body[1 + name_len ..] } };
            }
            r.parts[n] = body;
            n += 1;
            if (flags & flag_more == 0) {
                r.taken = at;
                return .{ .message = r.parts[0..n] };
            }
        }
    }
};

/// `READY`'s properties swala reads.
pub const Properties = struct { socket_type: ?[]const u8 = null, identity: ?[]const u8 = null };

/// A `READY` command's properties: name (1 byte of length), value (4).
pub fn parseProperties(data: []const u8) Error!Properties {
    var p: Properties = .{};
    var at: usize = 0;
    while (at < data.len) {
        const name_len: usize = data[at];
        if (name_len == 0 or data.len - at - 1 < name_len) return error.Malformed;
        const name = data[at + 1 ..][0..name_len];
        at += 1 + name_len;
        if (data.len - at < 4) return error.Malformed;
        const value_len = std.mem.readInt(u32, data[at..][0..4], .big);
        at += 4;
        if (data.len - at < value_len) return error.Malformed;
        const value = data[at..][0..value_len];
        at += value_len;
        // Property names aren't case-sensitive (RFC 37).
        if (std.ascii.eqlIgnoreCase(name, "Socket-Type")) p.socket_type = value;
        if (std.ascii.eqlIgnoreCase(name, "Identity")) p.identity = value;
    }
    return p;
}

/// An `ERROR` command's reason ("" when it has none it can say).
pub fn parseError(data: []const u8) []const u8 {
    if (data.len < 1) return "";
    const len: usize = data[0];
    if (len > data.len - 1) return "";
    return data[1..][0..len];
}

/// One frame of `body`, flagged.
pub fn writeFrame(gpa: std.mem.Allocator, out: *std.ArrayList(u8), flags: u8, body: []const u8) error{OutOfMemory}!void {
    try out.ensureUnusedCapacity(gpa, 9 + body.len);
    if (body.len > 255) {
        out.appendAssumeCapacity(flags | flag_long);
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, body.len, .big);
        out.appendSliceAssumeCapacity(&size);
    } else {
        out.appendAssumeCapacity(flags & ~flag_long);
        out.appendAssumeCapacity(@intCast(body.len));
    }
    out.appendSliceAssumeCapacity(body);
}

/// A command frame: name, then `data`.
pub fn writeCommand(gpa: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, data: []const u8) error{OutOfMemory}!void {
    std.debug.assert(name.len > 0 and name.len < 256); // swala's own names
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.ensureTotalCapacity(gpa, 1 + name.len + data.len);
    body.appendAssumeCapacity(@intCast(name.len));
    body.appendSliceAssumeCapacity(name);
    body.appendSliceAssumeCapacity(data);
    try writeFrame(gpa, out, flag_command, body.items);
}

/// `READY` with Socket-Type and, when given, Identity.
pub fn writeReady(gpa: std.mem.Allocator, out: *std.ArrayList(u8), socket_type: []const u8, identity: ?[]const u8) error{OutOfMemory}!void {
    var props: std.ArrayList(u8) = .empty;
    defer props.deinit(gpa);
    try property(gpa, &props, "Socket-Type", socket_type);
    if (identity) |id| try property(gpa, &props, "Identity", id);
    try writeCommand(gpa, out, "READY", props.items);
}

fn property(gpa: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) error{OutOfMemory}!void {
    try out.append(gpa, @intCast(name.len));
    try out.appendSlice(gpa, name);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(value.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, value);
}

/// A message of `parts`, each but the last flagged MORE.
/// All or nothing: what `out` held before is kept, a part's frame
/// failing leaves no half message after it.
pub fn writeMessage(gpa: std.mem.Allocator, out: *std.ArrayList(u8), parts: []const []const u8) error{OutOfMemory}!void {
    const before = out.items.len;
    errdefer out.shrinkRetainingCapacity(before);
    for (parts, 0..) |p, i| try writeFrame(gpa, out, if (i + 1 < parts.len) flag_more else 0, p);
}

// --- tests

const testing = std.testing;

/// A stream as a peer would send it: greeting, READY, then a two-frame
/// message, a long frame, PING and an empty message.
fn goodStream(gpa: std.mem.Allocator) !std.ArrayList(u8) {
    var s: std.ArrayList(u8) = .empty;
    errdefer s.deinit(gpa);
    try s.appendSlice(gpa, &greeting());
    try writeReady(gpa, &s, "ROUTER", "id-1");
    try writeMessage(gpa, &s, &.{ "<IDS|MSG>", "abc" });
    try writeMessage(gpa, &s, &.{&@as([300]u8, @splat('x'))});
    try writeCommand(gpa, &s, "PING", "\x00\x0actx");
    try writeMessage(gpa, &s, &.{""});
    return s;
}

/// Everything read from `stream` fed `step` bytes at a time, counted:
/// greetings, commands, messages, their frames.
fn readAll(gpa: std.mem.Allocator, stream: []const u8, step: usize) !struct { greetings: usize = 0, commands: usize = 0, messages: usize = 0, frames: usize = 0 } {
    var r: Reader = .{};
    defer r.deinit(gpa);
    var n: @typeInfo(@typeInfo(@TypeOf(readAll)).@"fn".return_type.?).error_union.payload = .{};
    var at: usize = 0;
    while (at < stream.len) {
        const end = @min(stream.len, at + step);
        try r.feed(gpa, stream[at..end]);
        at = end;
        while (try r.next()) |item| switch (item) {
            .greeting => n.greetings += 1,
            .command => n.commands += 1,
            .message => |m| {
                n.messages += 1;
                n.frames += m.len;
            },
        };
    }
    return n;
}

test "zmtp (#321): the greeting is 3.1 NULL and reads back; old versions and other mechanisms refused" {
    const g = greeting();
    try testing.expectEqual(64, g.len);
    const got = try parseGreeting(&g);
    try testing.expectEqual(3, got.major);
    try testing.expectEqual(1, got.minor);
    try testing.expect(!got.as_server);
    var old = g;
    old[10] = 2;
    try testing.expectError(error.Unsupported, parseGreeting(&old));
    var curve = g;
    @memcpy(curve[12..17], "CURVE");
    try testing.expectError(error.Unsupported, parseGreeting(&curve));
    var junk = g;
    junk[0] = 'G'; // "GET / HTTP"...
    try testing.expectError(error.Malformed, parseGreeting(&junk));
    var no_7f = g;
    no_7f[9] = 0;
    try testing.expectError(error.Malformed, parseGreeting(&no_7f));
    // A mechanism name padded with something other than zeros.
    var padded = g;
    padded[20] = ' ';
    try testing.expectError(error.Unsupported, parseGreeting(&padded));
    // A later 3.x is spoken as 3.1.
    var later = g;
    later[11] = 7;
    try testing.expectEqual(7, (try parseGreeting(&later)).minor);
}

test "zmtp (#321): greeting, READY, messages short and long, a command, an empty frame; whole and byte by byte" {
    const gpa = testing.allocator;
    var s = try goodStream(gpa);
    defer s.deinit(gpa);
    for ([_]usize{ s.items.len, 1, 7, 64 }) |step| {
        const n = try readAll(gpa, s.items, step);
        try testing.expectEqual(1, n.greetings);
        try testing.expectEqual(2, n.commands);
        try testing.expectEqual(3, n.messages);
        try testing.expectEqual(4, n.frames);
    }
    // What each item holds.
    var r: Reader = .{};
    defer r.deinit(gpa);
    try r.feed(gpa, s.items);
    try testing.expectEqual(3, (try r.next()).?.greeting.major);
    const ready = (try r.next()).?.command;
    try testing.expectEqualStrings("READY", ready.name);
    const props = try parseProperties(ready.data);
    try testing.expectEqualStrings("ROUTER", props.socket_type.?);
    try testing.expectEqualStrings("id-1", props.identity.?);
    const m = (try r.next()).?.message;
    try testing.expectEqual(2, m.len);
    try testing.expectEqualStrings("<IDS|MSG>", m[0]);
    try testing.expectEqualStrings("abc", m[1]);
    try testing.expectEqual(300, (try r.next()).?.message[0].len);
    const ping = (try r.next()).?.command;
    try testing.expectEqualStrings("PING", ping.name);
    try testing.expectEqualStrings("\x00\x0actx", ping.data);
    try testing.expectEqualStrings("", (try r.next()).?.message[0]);
    try testing.expectEqual(null, try r.next());
}

test "zmtp (#321): frames as written: short under 256, long from 256, MORE on all but the last" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try writeMessage(gpa, &out, &.{ "ab", "c" });
    try testing.expectEqualSlices(u8, &.{ 0x01, 2, 'a', 'b', 0x00, 1, 'c' }, out.items);
    out.clearRetainingCapacity();
    try writeFrame(gpa, &out, 0, &@as([256]u8, @splat('y')));
    try testing.expectEqualSlices(u8, &.{ 0x02, 0, 0, 0, 0, 0, 0, 1, 0 }, out.items[0..9]);
    try testing.expectEqual(9 + 256, out.items.len);
    out.clearRetainingCapacity();
    try writeCommand(gpa, &out, "READY", "");
    try testing.expectEqualSlices(u8, &.{ 0x04, 6, 5, 'R', 'E', 'A', 'D', 'Y' }, out.items);
    out.clearRetainingCapacity();
    try writeReady(gpa, &out, "DEALER", null);
    try testing.expectEqualSlices(u8, "\x04\x1c\x05READY\x0bSocket-Type\x00\x00\x00\x06DEALER", out.items);
}

fn expectFails(want: Error, stream: []const u8) !void {
    const gpa = testing.allocator;
    var r: Reader = .{};
    defer r.deinit(gpa);
    try r.feed(gpa, stream);
    const got = blk: {
        while (r.next() catch |e| break :blk e) |_| {}
        return error.TestExpectedError;
    };
    try testing.expectEqual(want, got);
}

test "zmtp (#321): broken frames refused: reserved flags, a command flagged MORE or inside a message, names past their body" {
    const g = greeting();
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x08, 0 });
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x80, 0 });
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x05, 1, 0 });
    // A command between a message's frames.
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x01, 1, 'a', 0x04, 2, 1, 'X' });
    // A command with no name, or a name longer than its body.
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x04, 0 });
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x04, 1, 0 });
    try expectFails(error.Malformed, &g ++ [_]u8{ 0x04, 2, 5, 'R' });
    // Properties running past their command.
    try testing.expectError(error.Malformed, parseProperties("\x0bSocket-Type\x00\x00\x00\x09DEALER"));
    try testing.expectError(error.Malformed, parseProperties("\x0bSocket"));
    try testing.expectError(error.Malformed, parseProperties("\x00\x00\x00\x00\x00"));
    try testing.expectEqualStrings("no", parseError("\x02no"));
    try testing.expectEqualStrings("", parseError("\x09no"));
}

test "zmtp (#321 review): a 255-byte command name and a 255-byte property name: read, no overflow" {
    const gpa = testing.allocator;
    const name: [255]u8 = @splat('N');
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    try s.appendSlice(gpa, &greeting());
    // writeCommand asserts swala's own names are short; this one's built by hand.
    var body: [1 + 255 + 3]u8 = undefined;
    body[0] = 255;
    @memcpy(body[1..256], &name);
    @memcpy(body[256..], "abc");
    try writeFrame(gpa, &s, flag_command, &body);
    var r: Reader = .{};
    defer r.deinit(gpa);
    try r.feed(gpa, s.items);
    _ = try r.next();
    const c = (try r.next()).?.command;
    try testing.expectEqual(255, c.name.len);
    try testing.expectEqualStrings("abc", c.data);
    // An ERROR's reason of 255 bytes: read whole; one byte short of it: none.
    var reason: [256]u8 = undefined;
    reason[0] = 255;
    @memset(reason[1..], 'N');
    var props: [1 + 255 + 4 + 1]u8 = undefined;
    props[0] = 255;
    @memcpy(props[1..256], &name);
    @memcpy(props[256..260], &[_]u8{ 0, 0, 0, 1 });
    props[260] = 'v';
    try testing.expectEqual(null, (try parseProperties(&props)).socket_type);
    try testing.expectError(error.Malformed, parseProperties(props[0..256]));
    try testing.expectError(error.Malformed, parseProperties(props[0..259]));
    try testing.expectEqual(255, parseError(&reason).len);
    try testing.expectEqualStrings("", parseError(reason[0..255]));
}

test "zmtp (#321): sizes past the limits refused as soon as the header is in, before their bytes" {
    const g = greeting();
    // A long frame of 2^40 bytes: nine bytes of header are enough.
    try expectFails(error.TooLarge, &g ++ [_]u8{ 0x02, 0, 0, 1, 0, 0, 0, 0, 0 });
    var big: [9]u8 = undefined;
    big[0] = 0x02;
    std.mem.writeInt(u64, big[1..9], max_frame + 1, .big);
    try expectFails(error.TooLarge, &g ++ big);
    // A command past max_command.
    var cmd: [9]u8 = undefined;
    cmd[0] = 0x06;
    std.mem.writeInt(u64, cmd[1..9], max_command + 1, .big);
    try expectFails(error.TooLarge, &g ++ cmd);
    // Too many frames.
    var many: [2 * (max_parts + 1)]u8 = undefined;
    for (0..max_parts + 1) |i| many[2 * i ..][0..2].* = .{ 0x01, 0 };
    try expectFails(error.TooLarge, &g ++ many);
    // At the limit: fine, waiting for its bytes (none allocated ahead).
    var at: [9]u8 = undefined;
    at[0] = 0x02;
    std.mem.writeInt(u64, at[1..9], max_frame, .big);
    var r: Reader = .{};
    defer r.deinit(testing.allocator);
    try r.feed(testing.allocator, &g ++ at);
    _ = try r.next();
    try testing.expectEqual(null, try r.next());
    try testing.expect(r.buf.capacity < 4096);
}

test "zmtp (#321): every prefix and every byte flip of a good stream: no panic, only an error or items" {
    const gpa = testing.allocator;
    var s = try goodStream(gpa);
    defer s.deinit(gpa);
    for (0..s.items.len + 1) |n| _ = readAll(gpa, s.items[0..n], 5) catch |e| switch (e) {
        error.Malformed, error.TooLarge, error.Unsupported => {},
        else => return e,
    };
    const copy = try gpa.dupe(u8, s.items);
    defer gpa.free(copy);
    for (0..s.items.len) |i| for ([_]u8{ 0x01, 0x02, 0x04, 0x08, 0x10, 0x80, 0xff }) |x| {
        @memcpy(copy, s.items);
        copy[i] ^= x;
        _ = readAll(gpa, copy, 11) catch |e| switch (e) {
            error.Malformed, error.TooLarge, error.Unsupported => {},
            else => return e,
        };
        var r: Reader = .{};
        defer r.deinit(gpa);
        try r.feed(gpa, copy);
        while (r.next() catch null) |item| if (item == .command) {
            _ = parseProperties(item.command.data) catch {};
            _ = parseError(item.command.data);
        };
    };
}

test "zmtp (#321): out of memory anywhere while reading: an error, nothing leaked" {
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var s = try goodStream(gpa);
            defer s.deinit(gpa);
            const n = try readAll(gpa, s.items, 9);
            if (n.messages != 3) return error.TestUnexpectedResult;
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}
