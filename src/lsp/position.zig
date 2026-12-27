// SPDX-License-Identifier: MIT

//! Positions as the Language Server Protocol counts them (#46): a line
//! (from 0) and a character within it, in UTF-16 code units unless the
//! server and client agreed on UTF-8 (bytes).
//! https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#position
//!
//! Positions from a server are untrusted: a line past the end is the
//! text's end, a character past the line is the line's end, one inside a
//! surrogate pair or a UTF-8 sequence is that character's start. A byte
//! that isn't UTF-8 is U+FFFD, as it is sent: one UTF-16 unit, three
//! UTF-8 ones. Only the one
//! line is read.
// ponytail: lines end at "\n" ("\r\n" too: the "\r" isn't on the line),
// not at a lone "\r", which LSP also counts. A position walks its line
// from the start: a 100 MB line costs that much per position (`Sweep`:
// positions in order walk it once).

const std = @import("std");
const Rope = @import("../rope.zig").Rope;

/// Units a character counts as: its UTF-8 bytes, its UTF-16 units, or
/// one (`code_points`: linters' columns, #102).
pub const Encoding = enum { utf8, utf16, code_points };

pub const Position = struct { line: u32, character: u32 };

/// The position of `at` (clamped to the text) in `text`.
pub fn of(text: *const Rope, at: usize, enc: Encoding) Position {
    const to = @min(at, text.len());
    const line = text.lineOf(to) orelse slowLineOf(text, to);
    var c: Cursor = .{ .text = text, .at = text.lineStartAt(to) };
    var units: u64 = 0;
    while (c.at < to) {
        const ch = c.char(to);
        if (c.at + ch.len > to) break; // `at` inside a character: before it
        c.at += ch.len;
        units += ch.units(enc);
    }
    return .{ .line = std.math.lossyCast(u32, line), .character = std.math.lossyCast(u32, units) };
}

/// The offset in `text` of `p`, clamped as the file's header says.
pub fn offset(text: *const Rope, p: Position, enc: Encoding) usize {
    var sw: Sweep = .{ .text = text, .enc = enc };
    return sw.offset(p);
}

/// `offset` of each of `ps` into `out`, in any order: sorted and walked
/// with one `Sweep`, so a line is walked once however many positions
/// are on it (an edit of thousands of places on one long line).
pub fn offsets(gpa: std.mem.Allocator, text: *const Rope, ps: []const Position, enc: Encoding, out: []usize) error{OutOfMemory}!void {
    const order = try gpa.alloc(u32, ps.len);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, ps, struct {
        fn lt(p: []const Position, a: u32, b: u32) bool {
            return p[a].line < p[b].line or (p[a].line == p[b].line and p[a].character < p[b].character);
        }
    }.lt);
    var sw: Sweep = .{ .text = text, .enc = enc };
    for (order) |i| out[i] = sw.offset(ps[i]);
}

/// `offset` for many positions: one in order (by line, then character)
/// after another goes on from where the last stopped, so positions
/// sorted walk each line once; out of order, it starts the line over.
pub const Sweep = struct {
    text: *const Rope,
    enc: Encoding,
    line: ?u32 = null,
    /// Where the walk stopped, the units before it, and the line's end.
    at: usize = 0,
    units: u64 = 0,
    end: usize = 0,

    pub fn offset(sw: *Sweep, p: Position) usize {
        if (sw.line != p.line or p.character < sw.units) {
            // A few lines on: walked to from here, not looked up (a
            // lookup scans its 1 MiB block from the start).
            const start = if (sw.line != null and p.line > sw.line.? and p.line - sw.line.? <= max_step)
                forward(sw.text, sw.end, p.line - sw.line.?)
            else
                sw.text.lineStart(p.line) orelse slowLineStart(sw.text, p.line);
            sw.* = .{ .text = sw.text, .enc = sw.enc, .line = p.line, .at = start, .end = sw.text.lineEndAt(start) };
        }
        var c: Cursor = .{ .text = sw.text, .at = sw.at };
        var units = sw.units;
        const end = sw.end;
        const enc = sw.enc;
        while (c.at < end) {
            const ch = c.char(end);
            if (units + ch.units(enc) > p.character) break;
            units += ch.units(enc);
            c.at += ch.len;
        }
        sw.at = c.at;
        sw.units = units;
        return c.at;
    }
};

/// One character: its bytes, and its units in each encoding (a 4-byte
/// one is two UTF-16 units; a stray byte is sent as U+FFFD: one UTF-16
/// unit, three UTF-8 ones).
const Char = struct {
    len: u3,
    u8s: u3,
    u16s: u2,

    const ascii: Char = .{ .len = 1, .u8s = 1, .u16s = 1 };
    const stray: Char = .{ .len = 1, .u8s = 3, .u16s = 1 };

    fn units(ch: Char, enc: Encoding) u3 {
        return switch (enc) {
            .utf8 => ch.u8s,
            .utf16 => ch.u16s,
            .code_points => 1,
        };
    }
};

/// Reads the rope a byte at a time, a leaf at a time.
const Cursor = struct {
    text: *const Rope,
    at: usize,
    leaf: []const u8 = &.{},
    base: usize = 0,

    fn byte(c: *Cursor, i: usize) u8 {
        if (i < c.base or i >= c.base + c.leaf.len) c.leaf, c.base = c.text.leafAt(i);
        return c.leaf[i - c.base];
    }

    /// The character at `at`, reading no further than `limit` (> `at`):
    /// a byte that doesn't start a whole, shortest UTF-8 sequence is a
    /// character of its own: one byte, one UTF-16 unit (U+FFFD).
    fn char(c: *Cursor, limit: usize) Char {
        const b0 = c.byte(c.at);
        const n: u3 = switch (b0) {
            0xC2...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF4 => 4,
            0...0x7F => return .ascii,
            else => return .stray,
        };
        if (c.at + n > limit) return .stray;
        // The second byte's range rules out overlong forms, surrogates
        // and code points past U+10FFFF (Unicode's table 3-7).
        const lo: u8, const hi: u8 = switch (b0) {
            0xE0 => .{ 0xA0, 0xBF },
            0xED => .{ 0x80, 0x9F },
            0xF0 => .{ 0x90, 0xBF },
            0xF4 => .{ 0x80, 0x8F },
            else => .{ 0x80, 0xBF },
        };
        const b1 = c.byte(c.at + 1);
        if (b1 < lo or b1 > hi) return .stray;
        for (2..n) |k| if (c.byte(c.at + k) & 0xC0 != 0x80) return .stray;
        return .{ .len = n, .u8s = n, .u16s = if (n == 4) 2 else 1 };
    }
};

/// `lineOf` before the rope's lines are counted: from the start.
fn slowLineOf(text: *const Rope, at: usize) usize {
    var line: usize = 0;
    var start: usize = 0;
    while (text.nextLineStartBefore(start, at)) |next| : (line += 1) start = next;
    return line;
}

/// `lineStart` before the rope's lines are counted: from the start.
/// Lines a `Sweep` walks forward rather than looking the line up.
const max_step = 64;

/// The start of the `n`th line after the one ending at `end`.
fn forward(text: *const Rope, end: usize, n: u32) usize {
    var at = end;
    for (0..n) |_| at = text.nextLineStart(at) orelse return text.len();
    return at;
}

fn slowLineStart(text: *const Rope, line: usize) usize {
    var start: usize = 0;
    for (0..line) |_| start = text.nextLineStart(start) orelse return text.len();
    return start;
}

const testing = std.testing;

test "UTF-16: a surrogate pair is two units; inside it, past the line, past the text, a stray byte" {
    var r = try Rope.init(testing.allocator, "a\u{1F600}b\r\nx\xffy\n");
    defer r.deinit();
    // a=0, 😀=1..5, b=5, \r=6, \n=7, x=8, \xff=9, y=10, \n=11
    try testing.expectEqual(5, offset(&r, .{ .line = 0, .character = 3 }, .utf16));
    try testing.expectEqual(1, offset(&r, .{ .line = 0, .character = 2 }, .utf16)); // inside the pair
    try testing.expectEqual(6, offset(&r, .{ .line = 0, .character = 99 }, .utf16)); // before "\r\n"
    try testing.expectEqual(10, offset(&r, .{ .line = 1, .character = 2 }, .utf16)); // \xff is one
    try testing.expectEqual(12, offset(&r, .{ .line = 2, .character = 0 }, .utf16));
    try testing.expectEqual(12, offset(&r, .{ .line = 99, .character = 5 }, .utf16));
    try testing.expectEqual(Position{ .line = 0, .character = 4 }, of(&r, 6, .utf16));
    try testing.expectEqual(Position{ .line = 1, .character = 2 }, of(&r, 10, .utf16));
    try testing.expectEqual(Position{ .line = 2, .character = 0 }, of(&r, 99, .utf16));
    // Every boundary goes there and back.
    for ([_]usize{ 0, 1, 5, 6, 8, 9, 10, 11, 12 }) |at| try testing.expectEqual(at, offset(&r, of(&r, at, .utf16), .utf16));
}

test "UTF-8: characters are bytes; inside a sequence is its start" {
    var r = try Rope.init(testing.allocator, "\u{e9}t\u{e9}\n\u{1F600}");
    defer r.deinit();
    try testing.expectEqual(2, offset(&r, .{ .line = 0, .character = 2 }, .utf8));
    try testing.expectEqual(3, offset(&r, .{ .line = 0, .character = 4 }, .utf8)); // inside the second é
    try testing.expectEqual(6, offset(&r, .{ .line = 1, .character = 2 }, .utf8)); // inside the emoji
    try testing.expectEqual(Position{ .line = 1, .character = 4 }, of(&r, 10, .utf8));
    try testing.expectEqual(Position{ .line = 0, .character = 3 }, of(&r, 3, .utf8));
}

test "UTF-8: a stray byte is U+FFFD as sent, three bytes" {
    var r = try Rope.init(testing.allocator, "x\xffy");
    defer r.deinit();
    try testing.expectEqual(Position{ .line = 0, .character = 4 }, of(&r, 2, .utf8));
    try testing.expectEqual(2, offset(&r, .{ .line = 0, .character = 4 }, .utf8));
    try testing.expectEqual(1, offset(&r, .{ .line = 0, .character = 2 }, .utf8)); // inside it
}

test "a sweep over positions in order gives what offset gives, walking each line once" {
    var r = try Rope.init(testing.allocator, "a\u{1F600}b\u{e9}c\nxyz\n\xff\u{e9}");
    defer r.deinit();
    for ([_]Encoding{ .utf8, .utf16 }) |enc| {
        var sw: Sweep = .{ .text = &r, .enc = enc };
        for (0..4) |line| for (0..9) |ch| {
            const p: Position = .{ .line = @intCast(line), .character = @intCast(ch) };
            try testing.expectEqual(offset(&r, p, enc), sw.offset(p));
        };
        // Out of order: still right (started over).
        try testing.expectEqual(offset(&r, .{ .line = 0, .character = 1 }, enc), sw.offset(.{ .line = 0, .character = 1 }));
    }
}

test "a text over several leaves, and one whose lines aren't counted yet" {
    var r = try Rope.init(testing.allocator, "ab\n");
    defer r.deinit();
    var leaves = try r.replace(3, 3, "c\u{1F600}d\nlast");
    defer leaves.deinit();
    var more = try leaves.replace(4, 4, "\u{e9}"); // between "c" and the emoji: another leaf
    defer more.deinit();
    // "ab\nc" "é" "😀d\nlast"
    try testing.expectEqual(Position{ .line = 1, .character = 4 }, of(&more, 10, .utf16));
    try testing.expectEqual(10, offset(&more, .{ .line = 1, .character = 4 }, .utf16));
    try testing.expectEqual(13, offset(&more, .{ .line = 2, .character = 1 }, .utf16));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Mapped (at least `map_from`), so its lines aren't counted yet.
    const big = try testing.allocator.alloc(u8, @import("../rope.zig").map_from);
    defer testing.allocator.free(big);
    @memset(big, 'z');
    const head = "ab\nc\u{e9}\u{1F600}d\nlast";
    @memcpy(big[0..head.len], head);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = big });
    const file = try tmp.dir.openFile(testing.io, "f", .{});
    defer file.close(testing.io);
    var uncounted = try Rope.fromFile(testing.allocator, testing.io, file, .never);
    defer uncounted.deinit();
    // Windows reads the file (no mapping): its lines are counted at once.
    if (@import("builtin").os.tag != .windows) try testing.expect(!uncounted.linesKnown());
    try testing.expectEqual(Position{ .line = 1, .character = 4 }, of(&uncounted, 10, .utf16));
    try testing.expectEqual(10, offset(&uncounted, .{ .line = 1, .character = 4 }, .utf16));
    try testing.expectEqual(13, offset(&uncounted, .{ .line = 2, .character = 1 }, .utf16));
    try testing.expectEqual(big.len, offset(&uncounted, .{ .line = 7, .character = 1 }, .utf16));
}

test "a sweep walking forward a few lines at a time lands where a lookup does" {
    var text: [4000]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 7 == 6) '\n' else if (i % 7 == 2) 0xC3 else if (i % 7 == 3) 0xA9 else 'a';
    var r = try Rope.init(testing.allocator, &text);
    defer r.deinit();
    var sw: Sweep = .{ .text = &r, .enc = .utf16 };
    var line: u32 = 0;
    while (line < 600) : (line += 1 + line % 70) {
        const p: Position = .{ .line = line, .character = 3 };
        try testing.expectEqual(offset(&r, p, .utf16), sw.offset(p));
    }
}

test "offsets: many positions in any order, each where offset puts it" {
    var text: [3000]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 97 == 96) '\n' else if (i % 5 == 2) 0xC3 else if (i % 5 == 3) 0xA9 else 'a';
    var r = try Rope.init(testing.allocator, &text);
    defer r.deinit();
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var ps: [500]Position = undefined;
    for (&ps) |*p| p.* = .{ .line = rand.uintLessThan(u32, 34), .character = rand.uintLessThan(u32, 120) };
    var out: [500]usize = undefined;
    try offsets(testing.allocator, &r, &ps, .utf16, &out);
    for (ps, out) |p, o| try testing.expectEqual(offset(&r, p, .utf16), o);
}
