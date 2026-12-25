// SPDX-License-Identifier: MIT

//! What swala and the programs it runs say, kept for the Output panel
//! (#361): channels by name ("swala" for swala's own log lines, one per
//! language server for its stderr, one per plugin), each its last
//! `max_bytes` of whole lines. Text is made readable on the way in:
//! ANSI escape sequences (CSI, OSC, the rest of ESC's two-byte ones)
//! and control characters but tab and newline left out, bytes that
//! aren't UTF-8 made U+FFFD, a line past `max_line` cut. Appended from
//! any thread (the log's), read by the window's.
//!
//! Escape sequences: ECMA-48 (https://ecma-international.org/publications-and-standards/standards/ecma-48/).
// ponytail: a channel past `max_bytes` drops its oldest quarter at
// once (a copy of what's kept), not a ring; channels are never removed
// while swala runs, at most `max_channels`.

const std = @import("std");

/// Each channel's text is at most this many bytes.
pub const max_bytes = 256 << 10;
/// A line is cut here; the rest of it dropped.
pub const max_line = 2000;
/// At most this many channels; more are dropped.
pub const max_channels = 64;
/// A channel's name is at most this long.
pub const max_name = 96;

/// The text a channel had when read (`Output.read`), and its
/// generation: a reader that has it keeps its copy.
pub const Read = struct { text: []u8, generation: u64 };

const Channel = struct {
    name: []u8,
    text: std.ArrayList(u8) = .empty,
    /// Moves on each change: readers compare it.
    generation: u64 = 1,
    plain: Plain = .{},
};

/// A program's output made plain text as it comes, in pieces: escape
/// sequences and controls but tab and line feed left out, what isn't
/// UTF-8 U+FFFD, a line cut at `max_line` ("…"). Also the composer's
/// agent terminals' (#516).
pub const Plain = struct {
    /// An escape sequence open across pieces.
    esc: Esc = .none,
    /// A UTF-8 sequence's first bytes, the rest to come.
    pending: [4]u8 = undefined,
    pending_len: u8 = 0,
    /// Bytes on the last line so far; past `max_line` the rest dropped.
    line: usize = 0,

    const Esc = enum { none, esc, csi, osc, osc_esc };

    /// `bytes` made plain onto `text`.
    pub fn feed(c: *Plain, gpa: std.mem.Allocator, text: *std.ArrayList(u8), bytes: []const u8) error{OutOfMemory}!void {
        try text.ensureUnusedCapacity(gpa, @min(bytes.len, max_bytes) + 8);
        for (bytes) |b| {
            switch (c.esc) {
                .none => {},
                .esc => {
                    c.esc = switch (b) {
                        '[' => .csi,
                        ']' => .osc,
                        else => .none,
                    };
                    continue;
                },
                .csi => {
                    if (b >= 0x40 and b <= 0x7e) c.esc = .none;
                    continue;
                },
                .osc => {
                    if (b == 0x07) c.esc = .none else if (b == 0x1b) c.esc = .osc_esc;
                    continue;
                },
                .osc_esc => {
                    c.esc = if (b == '\\') .none else .osc;
                    continue;
                },
            }
            if (c.pending_len > 0) {
                if (b & 0xc0 == 0x80) {
                    c.pending[c.pending_len] = b;
                    c.pending_len += 1;
                    const want = std.unicode.utf8ByteSequenceLength(c.pending[0]) catch unreachable;
                    if (c.pending_len < want) continue;
                    const seq = c.pending[0..want];
                    c.pending_len = 0;
                    try c.put(gpa, text, if (std.unicode.utf8ValidateSlice(seq)) seq else "\u{FFFD}");
                    continue;
                }
                c.pending_len = 0;
                try c.put(gpa, text, "\u{FFFD}");
            }
            switch (b) {
                0x1b => c.esc = .esc,
                '\n' => {
                    try text.append(gpa, '\n');
                    c.line = 0;
                },
                '\t' => try c.put(gpa, text, "\t"),
                0...0x08, 0x0a + 1...0x1a, 0x1c...0x1f, 0x7f => {},
                0x20...0x7e => try c.put(gpa, text, &.{b}),
                else => {
                    // A lead byte: the rest to come; else not UTF-8.
                    _ = std.unicode.utf8ByteSequenceLength(b) catch {
                        try c.put(gpa, text, "\u{FFFD}");
                        continue;
                    };
                    c.pending[0] = b;
                    c.pending_len = 1;
                },
            }
        }
    }

    /// `bytes` (a character) onto the last line, unless it's past
    /// `max_line`: then "…" once.
    fn put(c: *Plain, gpa: std.mem.Allocator, text: *std.ArrayList(u8), bytes: []const u8) error{OutOfMemory}!void {
        if (c.line > max_line) return;
        if (c.line + bytes.len > max_line) {
            try text.appendSlice(gpa, "…");
            c.line = max_line + 1;
            return;
        }
        try text.appendSlice(gpa, bytes);
        c.line += bytes.len;
    }
};

/// The channels. Safe across threads.
pub const Output = struct {
    gpa: std.mem.Allocator,
    lock: std.atomic.Mutex = .unlocked,
    channels: std.ArrayList(*Channel) = .empty,
    /// Moves when a channel is added: the picker lists them again.
    added: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Output {
        return .{ .gpa = gpa };
    }

    pub fn deinit(o: *Output) void {
        for (o.channels.items) |c| {
            c.text.deinit(o.gpa);
            o.gpa.free(c.name);
            o.gpa.destroy(c);
        }
        o.channels.deinit(o.gpa);
    }

    fn take(o: *Output) void {
        while (!o.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn find(o: *Output, name: []const u8) ?*Channel {
        const n = name[0..@min(name.len, max_name)];
        for (o.channels.items) |c| if (std.mem.eql(u8, c.name, n)) return c;
        return null;
    }

    fn make(o: *Output, name: []const u8) error{OutOfMemory}!?*Channel {
        if (o.channels.items.len >= max_channels) return null;
        try o.channels.ensureUnusedCapacity(o.gpa, 1);
        const c = try o.gpa.create(Channel);
        errdefer o.gpa.destroy(c);
        c.* = .{ .name = try o.gpa.dupe(u8, name[0..@min(name.len, max_name)]) };
        o.channels.appendAssumeCapacity(c);
        o.added +%= 1;
        return c;
    }

    /// Adds `bytes` to the channel `name` (made when new). Never fails:
    /// what can't be kept (out of memory, too many channels) is dropped.
    pub fn append(o: *Output, name: []const u8, bytes: []const u8) void {
        o.take();
        defer o.lock.unlock();
        const c = o.find(name) orelse (o.make(name) catch return) orelse return;
        const before = c.text.items.len;
        o.feed(c, bytes) catch {};
        // Grown is changed, though trimming brings it back to the same
        // length (#379 review).
        const grew = c.text.items.len != before;
        if (c.text.items.len > max_bytes) trim(c);
        if (grew) c.generation +%= 1;
    }

    fn feed(o: *Output, c: *Channel, bytes: []const u8) error{OutOfMemory}!void {
        try c.plain.feed(o.gpa, &c.text, bytes);
    }

    /// The oldest quarter's whole lines dropped.
    fn trim(c: *Channel) void {
        const cut = c.text.items.len - max_bytes * 3 / 4;
        const end = if (std.mem.indexOfScalarPos(u8, c.text.items, cut, '\n')) |i| i + 1 else c.text.items.len;
        c.text.replaceRangeAssumeCapacity(0, end, &.{});
    }

    /// Empties the channel `name`.
    pub fn clear(o: *Output, name: []const u8) void {
        o.take();
        defer o.lock.unlock();
        const c = o.find(name) orelse return;
        c.text.clearRetainingCapacity();
        c.plain.line = 0;
        c.generation +%= 1;
    }

    /// The channel's generation; null when there's none of that name.
    pub fn generation(o: *Output, name: []const u8) ?u64 {
        o.take();
        defer o.lock.unlock();
        return if (o.find(name)) |c| c.generation else null;
    }

    /// A copy of the channel's text, in `gpa`; null when there's none.
    pub fn read(o: *Output, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?Read {
        o.take();
        defer o.lock.unlock();
        const c = o.find(name) orelse return null;
        return .{ .text = try gpa.dupe(u8, c.text.items), .generation = c.generation };
    }

    /// The channels' names in the order they came, in `gpa`.
    pub fn names(o: *Output, gpa: std.mem.Allocator) error{OutOfMemory}![][]u8 {
        o.take();
        defer o.lock.unlock();
        const out = try gpa.alloc([]u8, o.channels.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |x| gpa.free(x);
            gpa.free(out);
        }
        for (o.channels.items) |c| {
            out[n] = try gpa.dupe(u8, c.name);
            n += 1;
        }
        return out;
    }
};

const testing = std.testing;

fn textOf(o: *Output, name: []const u8) ![]u8 {
    const r = (try o.read(testing.allocator, name)) orelse return error.TestNoChannel;
    return r.text;
}

test "output (#361): channels by name, in the order they came; text kept as it came, in pieces" {
    var o: Output = .init(testing.allocator);
    defer o.deinit();
    o.append("swala", "one\n");
    o.append("zls (zig)", "starting");
    o.append("swala", "two\n");
    o.append("zls (zig)", " up\n");
    const ns = try o.names(testing.allocator);
    defer {
        for (ns) |n| testing.allocator.free(n);
        testing.allocator.free(ns);
    }
    try testing.expectEqual(2, ns.len);
    try testing.expectEqualStrings("swala", ns[0]);
    try testing.expectEqualStrings("zls (zig)", ns[1]);
    const t = try textOf(&o, "zls (zig)");
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("starting up\n", t);
    try testing.expect((try o.read(testing.allocator, "nope")) == null);
}

test "output (#361): escape sequences and controls left out, even split across pieces; not UTF-8 made U+FFFD" {
    var o: Output = .init(testing.allocator);
    defer o.deinit();
    o.append("s", "\x1b[31merr\x1b[0m: a\tb\r\n");
    o.append("s", "\x1b]0;title\x07x\x1b]8;;http://e\x1b\\y\x1b");
    o.append("s", "[1");
    o.append("s", "mz\x01\n");
    o.append("s", "bad \xff \xe2");
    o.append("s", "\x82\xac\n"); // € split
    const t = try textOf(&o, "s");
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("err: a\tb\nxyz\nbad \u{FFFD} €\n", t);
}

test "output (#361): bounded: the oldest whole lines dropped past max_bytes, a long line cut; clear empties, generations move" {
    var o: Output = .init(testing.allocator);
    defer o.deinit();
    const g0 = o.generation("s");
    try testing.expect(g0 == null);
    var line: [100]u8 = @splat('a');
    line[99] = '\n';
    for (0..(max_bytes / 100) * 2) |_| o.append("s", &line);
    const t = try textOf(&o, "s");
    defer testing.allocator.free(t);
    try testing.expect(t.len <= max_bytes and t.len > max_bytes / 2);
    try testing.expect(t.len % 100 == 0); // whole lines
    const g1 = o.generation("s").?;
    // A line past max_line: cut, the rest of it dropped.
    const long: [max_line + 500]u8 = @splat('b');
    o.clear("s");
    try testing.expect(o.generation("s").? != g1);
    o.append("s", &long);
    o.append("s", "bbb\nnext\n");
    const u = try textOf(&o, "s");
    defer testing.allocator.free(u);
    try testing.expectEqual(max_line + "…\nnext\n".len, u.len);
    try testing.expect(std.mem.endsWith(u8, u, "…\nnext\n"));
}

test "output (#361): at most max_channels, the rest dropped; nothing leaks out of memory" {
    var o: Output = .init(testing.allocator);
    defer o.deinit();
    var buf: [16]u8 = undefined;
    for (0..max_channels + 5) |i| o.append(try std.fmt.bufPrint(&buf, "c{d}", .{i}), "x\n");
    const ns = try o.names(testing.allocator);
    defer {
        for (ns) |n| testing.allocator.free(n);
        testing.allocator.free(ns);
    }
    try testing.expectEqual(max_channels, ns.len);
    // Out of memory at each allocation in turn: dropped, nothing leaked.
    var fail_at: usize = 0;
    while (fail_at < 16) : (fail_at += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_at });
        var p: Output = .init(failing.allocator());
        defer p.deinit();
        p.append("a", "one\n");
        p.append("b", "two\n");
        p.append("a", "three\n");
    }
}

test "output (#379 review): text that changed though trimming left its length as it was is a new generation" {
    const gpa = std.testing.allocator;
    var o: Output = .init(gpa);
    defer o.deinit();
    // 100-byte lines to just under three quarters, then as many bytes
    // in one go as the trim then takes off the front: the same length.
    var line: [100]u8 = @splat('x');
    line[99] = '\n';
    for (0..1966) |_| o.append("c", &line);
    const got = (try o.read(gpa, "c")).?;
    defer gpa.free(got.text);
    try std.testing.expectEqual(196600, got.text.len);
    const more = try gpa.alloc(u8, 65600);
    defer gpa.free(more);
    for (0..656) |k| {
        @memset(more[k * 100 ..][0..99], 'y');
        more[k * 100 + 99] = '\n';
    }
    o.append("c", more);
    const now = (try o.read(gpa, "c")).?;
    defer gpa.free(now.text);
    try std.testing.expectEqual(got.text.len, now.text.len);
    try std.testing.expect(!std.mem.eql(u8, got.text, now.text));
    try std.testing.expect(now.generation != got.generation);
}
