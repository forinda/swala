// SPDX-License-Identifier: MIT

//! Jupyter's wire protocol (#321): a message is ZMTP frames, routing
//! ids first, then `<IDS|MSG>`, the HMAC-SHA256 signature in hex, and
//! four JSON frames: header, parent header, metadata, content (binary
//! buffers may follow). The signature covers the four JSON frames in
//! that order, keyed by the connection file's `key`.
//! https://jupyter-client.readthedocs.io/en/stable/messaging.html#the-wire-protocol
//!
//! What a kernel sends is untrusted: a message whose signature isn't
//! right is refused (`BadSignature`, compared in constant time); one
//! without the delimiter, frames or a header naming its type is
//! `Malformed`.

const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const delimiter = "<IDS|MSG>";
/// A signature's length in hex.
pub const sig_len = Hmac.mac_length * 2;
/// The protocol version swala speaks.
pub const version = "5.3";

/// The HMAC-SHA256 of `parts` under `key`, in lowercase hex.
pub fn sign(key: []const u8, parts: *const [4][]const u8) [sig_len]u8 {
    return std.fmt.bytesToHex(mac(key, parts), .lower);
}

fn mac(key: []const u8, parts: *const [4][]const u8) [Hmac.mac_length]u8 {
    var h = Hmac.init(key);
    for (parts) |p| h.update(p);
    var out: [Hmac.mac_length]u8 = undefined;
    h.final(&out);
    return out;
}

/// Whether `sig` (hex) is `parts`' signature under `key`; compared in
/// constant time.
pub fn verify(key: []const u8, sig: []const u8, parts: *const [4][]const u8) bool {
    if (sig.len != sig_len) return false;
    var given: [Hmac.mac_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, sig) catch return false;
    return std.crypto.timing_safe.eql([Hmac.mac_length]u8, given, mac(key, parts));
}

/// A message's frames, split at the delimiter.
pub const Message = struct {
    identities: []const []const u8,
    signature: []const u8,
    /// Header, parent header, metadata, content.
    parts: [4][]const u8,
    buffers: []const []const u8,
};

/// `frames` split; `Malformed` without the delimiter or the five
/// frames after it.
pub fn split(frames: []const []const u8) error{Malformed}!Message {
    const at = for (frames, 0..) |f, i| {
        if (std.mem.eql(u8, f, delimiter)) break i;
    } else return error.Malformed;
    if (frames.len - at < 6) return error.Malformed;
    return .{
        .identities = frames[0..at],
        .signature = frames[at + 1],
        .parts = frames[at + 2 ..][0..4].*,
        .buffers = frames[at + 6 ..],
    };
}

/// What swala reads of a message.
pub const Decoded = struct {
    /// The header as sent: the parent header of an answer to it.
    header: []const u8,
    msg_type: []const u8,
    msg_id: []const u8,
    /// The request it answers or follows; null for none.
    parent_id: ?[]const u8,
    content: std.json.Value,
    buffers: []const []const u8,
};

pub const DecodeError = error{ Malformed, BadSignature, OutOfMemory };

/// `frames` checked against `key` and read, in `arena`.
pub fn decode(arena: std.mem.Allocator, key: []const u8, frames: []const []const u8) DecodeError!Decoded {
    const m = try split(frames);
    if (!verify(key, m.signature, &m.parts)) return error.BadSignature;
    const head = try object(arena, m.parts[0]);
    const parent = try object(arena, m.parts[1]);
    return .{
        .header = m.parts[0],
        .msg_type = str(head, "msg_type") orelse return error.Malformed,
        .msg_id = str(head, "msg_id") orelse return error.Malformed,
        .parent_id = str(parent, "msg_id"),
        .content = try object(arena, m.parts[3]),
        .buffers = m.buffers,
    };
}

fn object(arena: std.mem.Allocator, text: []const u8) DecodeError!std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .duplicate_field_behavior = .use_last }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    return if (v == .object) v else error.Malformed;
}

/// `v`'s string field `key`, or null.
pub fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

/// A header (JSON) for a new message.
pub fn header(arena: std.mem.Allocator, msg_id: []const u8, session: []const u8, msg_type: []const u8, date_text: []const u8) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(arena, .{
        .msg_id = msg_id,
        .session = session,
        .username = "swala",
        .date = date_text,
        .msg_type = msg_type,
        .version = version,
    }, .{});
}

/// The frames of a message to send: delimiter, signature, the four
/// JSON frames. In `arena`.
pub fn encode(arena: std.mem.Allocator, key: []const u8, head: []const u8, parent: []const u8, content: []const u8) error{OutOfMemory}![6][]const u8 {
    const parts = [4][]const u8{ head, parent, "{}", content };
    const sig = try arena.dupe(u8, &sign(key, &parts));
    return .{ delimiter, sig, head, parent, "{}", content };
}

/// `ms` since 1970 as ISO 8601 in UTC, as Jupyter writes dates:
/// `2026-12-23T10:04:05.123Z`.
pub fn date(buf: *[24]u8, ms: i64) []const u8 {
    // Four digits of year: a clock past 9999 says 9999.
    const secs: u64 = @min(253402300799, @as(u64, @intCast(@divFloor(@max(ms, 0), 1000))));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = epoch.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const t = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year,                                    md.month.numeric(),     md.day_index + 1,
        t.getHoursIntoDay(),                         t.getMinutesIntoHour(), t.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(@max(ms, 0), 1000))),
    }) catch unreachable;
}

// --- tests

const testing = std.testing;

const status_parts = [4][]const u8{ "{\"msg_id\":\"m1\",\"msg_type\":\"status\"}", "{}", "{}", "{\"execution_state\":\"idle\"}" };
/// Python's hmac.new(b"secret", digestmod=sha256) over status_parts.
const status_sig = "7d04758fc4c3a3358516288caccf61735421f2de0485569d3203624e5dd19177";

test "wire (#321): signed as jupyter_client signs; checked; a wrong, short, upper-case-mangled or non-hex signature refused" {
    try testing.expectEqualStrings(status_sig, &sign("secret", &status_parts));
    try testing.expect(verify("secret", status_sig, &status_parts));
    // Hex digits in either case are the same bytes.
    var upper: [sig_len]u8 = undefined;
    _ = std.ascii.upperString(&upper, status_sig);
    try testing.expect(verify("secret", &upper, &status_parts));
    try testing.expect(!verify("other", status_sig, &status_parts));
    try testing.expect(!verify("secret", status_sig[0 .. sig_len - 2], &status_parts));
    try testing.expect(!verify("secret", "", &status_parts));
    var flipped = status_sig.*;
    flipped[10] = if (flipped[10] == '0') '1' else '0';
    try testing.expect(!verify("secret", &flipped, &status_parts));
    var not_hex = status_sig.*;
    not_hex[0] = 'g';
    try testing.expect(!verify("secret", &not_hex, &status_parts));
    var changed = status_parts;
    changed[3] = "{\"execution_state\":\"busy\"}";
    try testing.expect(!verify("secret", status_sig, &changed));
}

test "wire (#321): a message split at its delimiter, routing ids and buffers kept; decoded with its parent" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const parent = "{\"msg_id\":\"run-7\",\"msg_type\":\"execute_request\"}";
    const parts = [4][]const u8{ status_parts[0], parent, "{}", status_parts[3] };
    const sig = sign("secret", &parts);
    const frames = [_][]const u8{ "kernel.x.status", delimiter, &sig, parts[0], parts[1], parts[2], parts[3], "\x00bin" };
    const m = try split(&frames);
    try testing.expectEqual(1, m.identities.len);
    try testing.expectEqualStrings("kernel.x.status", m.identities[0]);
    try testing.expectEqualStrings(parent, m.parts[1]);
    try testing.expectEqual(1, m.buffers.len);
    const d = try decode(arena.allocator(), "secret", &frames);
    try testing.expectEqualStrings("status", d.msg_type);
    try testing.expectEqualStrings(status_parts[0], d.header);
    try testing.expectEqualStrings("m1", d.msg_id);
    try testing.expectEqualStrings("run-7", d.parent_id.?);
    try testing.expectEqualStrings("idle", d.content.object.get("execution_state").?.string);
    try testing.expectEqual(1, d.buffers.len);
    // No parent: an empty object.
    const lone = [_][]const u8{ delimiter, status_sig, status_parts[0], status_parts[1], status_parts[2], status_parts[3] };
    try testing.expectEqual(null, (try decode(arena.allocator(), "secret", &lone)).parent_id);
    try testing.expectError(error.BadSignature, decode(arena.allocator(), "other", &lone));
}

test "wire (#321): malformed messages: no delimiter, too few frames, a header not an object or without its type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, split(&.{ "a", "b", "c", "d", "e", "f" }));
    try testing.expectError(error.Malformed, split(&.{ delimiter, "sig", "{}", "{}", "{}" }));
    try testing.expectError(error.Malformed, split(&.{}));
    const cases = [_][4][]const u8{
        .{ "[]", "{}", "{}", "{}" },
        .{ "{\"msg_id\":\"m\"}", "{}", "{}", "{}" },
        .{ "{\"msg_id\":\"m\",\"msg_type\":3}", "{}", "{}", "{}" },
        .{ "{\"msg_type\":\"status\"}", "{}", "{}", "{}" },
        .{ "not json", "{}", "{}", "{}" },
        .{ status_parts[0], "{}", "{}", "[1" },
        .{ status_parts[0], "7", "{}", "{}" },
    };
    for (cases) |p| {
        const sig = sign("k", &p);
        try testing.expectError(error.Malformed, decode(a, "k", &.{ delimiter, &sig, p[0], p[1], p[2], p[3] }));
    }
}

test "wire (#321): encoded frames decode back, signed; a header with its fields; dates in UTC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z", date(&buf, 0));
    try testing.expectEqualStrings("2026-12-23T10:04:05.123Z", date(&buf, 1798020245123));
    try testing.expectEqualStrings("2000-02-29T23:59:59.999Z", date(&buf, 951868799999));
    try testing.expectEqual(24, date(&buf, std.math.maxInt(i64)).len);
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z", date(&buf, -5));
    const h = try header(a, "id-1", "sess", "execute_request", "2026-12-23T10:04:05.123Z");
    const hv = try std.json.parseFromSliceLeaky(std.json.Value, a, h, .{});
    try testing.expectEqualStrings("id-1", hv.object.get("msg_id").?.string);
    try testing.expectEqualStrings("sess", hv.object.get("session").?.string);
    try testing.expectEqualStrings("execute_request", hv.object.get("msg_type").?.string);
    try testing.expectEqualStrings(version, hv.object.get("version").?.string);
    try testing.expectEqualStrings("swala", hv.object.get("username").?.string);
    try testing.expectEqualStrings("2026-12-23T10:04:05.123Z", hv.object.get("date").?.string);
    const frames = try encode(a, "key", h, "{}", "{\"code\":\"1\"}");
    try testing.expectEqualStrings(delimiter, frames[0]);
    const d = try decode(a, "key", &frames);
    try testing.expectEqualStrings("execute_request", d.msg_type);
    try testing.expectEqualStrings("1", d.content.object.get("code").?.string);
    try testing.expectEqualStrings("{}", frames[4]);
}

test "wire (#321): every prefix of a good message's frames, and each byte flipped: refused or read, never a panic" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = [_][]const u8{ "topic", delimiter, status_sig, status_parts[0], status_parts[1], status_parts[2], status_parts[3] };
    for (0..good.len + 1) |n| _ = decode(a, "secret", good[0..n]) catch {};
    for (0..good.len) |f| for (0..good[f].len) |i| {
        var frames = good;
        const copy = try a.dupe(u8, good[f]);
        copy[i] ^= 0x20;
        frames[f] = copy;
        if (decode(a, "secret", &frames)) |_| {
            // Only a change the signature doesn't cover reads: the topic,
            // or the signature's hex case.
            try testing.expect(f == 0 or f == 2);
        } else |_| {}
    };
}
