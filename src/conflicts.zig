// SPDX-License-Identifier: MIT

//! Merge conflicts in a text (#429): the blocks git leaves where a merge,
//! a rebase or a cherry-pick couldn't join two sides, between its markers:
//!
//!     <<<<<<< HEAD           the current side (ours) follows
//!     |||||||  base          the common ancestor's, with diff3 (optional)
//!     =======                the incoming side (theirs) follows
//!     >>>>>>> feature        the end
//!
//! Markers are read as git's rerere reads them (`is_cmarker` in git's
//! rerere.c): seven of the character at a line's start, then a space for
//! `<` and `>` (a label follows), whitespace for `|` and `=`. A block is
//! found only whole: one with no `=======` or no end is plain text, and a
//! `<<<<<<<` inside an open block starts it again there. The text is
//! untrusted (any file can hold marker-like lines): the scan is bounded
//! by `max_bytes` and `max_conflicts`, and reads nothing out of range.
//!
//! Headless: the view tints the sides and draws the actions; the
//! editor's `accept_*` commands put a side in a block's place (`resolved`).
//! Spec: https://git-scm.com/docs/git-merge#_how_conflicts_are_presented
// ponytail: found again from the whole text after each change (a scan
// of its lines, `max_bytes` at most), not moved through edits; marker
// size 7 only (git's `conflict-marker-size` attribute isn't read).

const std = @import("std");
const Rope = @import("rope.zig").Rope;

/// Texts longer than this aren't scanned: no conflicts.
pub const max_bytes = 16 << 20;
/// Most blocks found; the rest are left as text.
pub const max_conflicts = 10_000;
/// A marker's length.
pub const marker_len = 7;

/// One block, as byte offsets of line starts in the text.
pub const Conflict = struct {
    /// The `<<<<<<<` line.
    start: usize,
    /// The current side's first line.
    ours: usize,
    /// The `|||||||` line, with diff3's base.
    base: ?usize = null,
    /// The `=======` line.
    sep: usize,
    /// The incoming side's first line.
    theirs: usize,
    /// The `>>>>>>>` line.
    close: usize,
    /// After the `>>>>>>>` line's break (the text's end when it has none).
    end: usize,
    /// The `>>>>>>>` line ends the text with no break: `end` is on it.
    unbroken: bool = false,

    /// The current side's bytes.
    pub fn current(c: Conflict) [2]usize {
        return .{ c.ours, c.base orelse c.sep };
    }

    /// The incoming side's bytes.
    pub fn incoming(c: Conflict) [2]usize {
        return .{ c.theirs, c.close };
    }
};

/// One text's blocks, kept until its text changes (the view's).
pub const Cache = struct {
    list: std.ArrayList(Conflict) = .empty,
    /// What they were found for: the editor, its opening, its change count.
    owner: ?*const anyopaque = null,
    serial: u64 = 0,
    changes: usize = 0,

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        c.list.deinit(gpa);
    }
};

/// Which side a block is resolved to.
pub const Side = enum { current, incoming, both };

/// What a line is, for the view.
pub const Part = enum { start_marker, current, base_marker, base, sep_marker, incoming, end_marker };

/// The blocks in `text`, in order, into `out` (cleared first); none when
/// the text is longer than `max_bytes`.
pub fn find(gpa: std.mem.Allocator, text: *const Rope, out: *std.ArrayList(Conflict)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    const len = text.len();
    if (len > max_bytes) return;
    const State = enum { none, ours, base, theirs };
    var state: State = .none;
    var open: Conflict = undefined;
    var at: usize = 0;
    while (at < len and out.items.len < max_conflicts) {
        const next = text.nextLineStart(at);
        const after = next orelse len;
        if (markerAt(text, at)) |m| switch (m) {
            '<' => {
                state = .ours;
                open = .{ .start = at, .ours = after, .sep = 0, .theirs = 0, .close = 0, .end = 0 };
            },
            '|' => if (state == .ours) {
                open.base = at;
                state = .base;
            },
            '=' => if (state == .ours or state == .base) {
                open.sep = at;
                open.theirs = after;
                state = .theirs;
            },
            '>' => {
                if (state == .theirs) {
                    open.close = at;
                    open.end = after;
                    var last: [1]u8 = undefined;
                    open.unbroken = after == len and !std.mem.eql(u8, text.copy(after - 1, &last), "\n");
                    try out.append(gpa, open);
                }
                state = .none;
            },
            else => unreachable,
        };
        at = next orelse break;
    }
}

/// How many blocks `text` holds (as `find`).
pub fn count(gpa: std.mem.Allocator, text: *const Rope) error{OutOfMemory}!usize {
    var list: std.ArrayList(Conflict) = .empty;
    defer list.deinit(gpa);
    try find(gpa, text, &list);
    return list.items.len;
}

/// The marker character the line at `at` starts with, or null.
fn markerAt(text: *const Rope, at: usize) ?u8 {
    var buf: [marker_len + 1]u8 = undefined;
    const got = text.copy(at, &buf);
    if (got.len <= marker_len) return null;
    const ch = got[0];
    if (ch != '<' and ch != '>' and ch != '|' and ch != '=') return null;
    for (got[0..marker_len]) |b| if (b != ch) return null;
    const after = got[marker_len];
    const ok = if (ch == '<' or ch == '>') after == ' ' else std.ascii.isWhitespace(after);
    return if (ok) ch else null;
}

/// The block holding `offset` (from its `<<<<<<<` line's start to its
/// end; the end too when the `>>>>>>>` line ends the text unbroken).
pub fn holding(list: []const Conflict, offset: usize) ?usize {
    for (list, 0..) |c, i| {
        if (offset < c.start) return null;
        if (offset < c.end or (offset == c.end and c.unbroken)) return i;
    }
    return null;
}

/// What the line starting at `line_start` is in `c`, or null when it
/// isn't in it.
pub fn partOf(c: Conflict, line_start: usize) ?Part {
    if (line_start < c.start or line_start >= c.end) return null;
    if (line_start == c.start) return .start_marker;
    if (line_start == c.close) return .end_marker;
    if (line_start == c.sep) return .sep_marker;
    if (c.base) |b| {
        if (line_start == b) return .base_marker;
        if (line_start > b and line_start < c.sep) return .base;
    }
    if (line_start < c.sep) return .current;
    return .incoming;
}

/// The text block `c` of `text` becomes for `side`, in `gpa`.
pub fn resolved(gpa: std.mem.Allocator, text: *const Rope, c: Conflict, side: Side) error{OutOfMemory}![]u8 {
    const cur = c.current();
    const inc = c.incoming();
    return switch (side) {
        .current => text.dupe(gpa, cur[0], cur[1]),
        .incoming => text.dupe(gpa, inc[0], inc[1]),
        .both => both: {
            const out = try gpa.alloc(u8, (cur[1] - cur[0]) + (inc[1] - inc[0]));
            _ = text.copy(cur[0], out[0 .. cur[1] - cur[0]]);
            _ = text.copy(inc[0], out[cur[1] - cur[0] ..]);
            break :both out;
        },
    };
}

const testing = std.testing;

fn found(text: []const u8) ![]Conflict {
    var r = try Rope.init(testing.allocator, text);
    defer r.deinit();
    var list: std.ArrayList(Conflict) = .empty;
    try find(testing.allocator, &r, &list);
    return list.toOwnedSlice(testing.allocator);
}

test "conflicts (#429): a block found, its sides; diff3's base; two blocks" {
    const text = "a\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> feat\nb\n";
    const list = try found(text);
    defer testing.allocator.free(list);
    try testing.expectEqual(1, list.len);
    const c = list[0];
    try testing.expectEqual(2, c.start);
    try testing.expectEqualStrings("ours\n", text[c.current()[0]..c.current()[1]]);
    try testing.expectEqualStrings("theirs\n", text[c.incoming()[0]..c.incoming()[1]]);
    try testing.expectEqualStrings("b\n", text[c.end..]);
    try testing.expectEqual(Part.start_marker, partOf(c, c.start).?);
    try testing.expectEqual(Part.current, partOf(c, c.ours).?);
    try testing.expectEqual(Part.sep_marker, partOf(c, c.sep).?);
    try testing.expectEqual(Part.incoming, partOf(c, c.theirs).?);
    try testing.expectEqual(Part.end_marker, partOf(c, c.close).?);
    try testing.expectEqual(null, partOf(c, 0));
    try testing.expectEqual(null, partOf(c, c.end));

    const d3 = "<<<<<<< ours\nx\n||||||| base\nb\n=======\ny\n>>>>>>> theirs\n<<<<<<< ours\n=======\nz\n>>>>>>> t";
    const two = try found(d3);
    defer testing.allocator.free(two);
    try testing.expectEqual(2, two.len);
    try testing.expectEqualStrings("x\n", d3[two[0].current()[0]..two[0].current()[1]]);
    try testing.expectEqual(Part.base_marker, partOf(two[0], two[0].base.?).?);
    try testing.expectEqual(Part.base, partOf(two[0], two[0].base.? + "||||||| base\n".len).?);
    // The last one: an empty current side, no newline at the end.
    try testing.expectEqual(two[1].ours, two[1].sep);
    try testing.expectEqual(d3.len, two[1].end);
}

test "conflicts (#429): what isn't a block is text: unterminated, no separator, wrong markers, CRLF read" {
    const cases = [_][]const u8{
        "<<<<<<< HEAD\nours\n=======\ntheirs\n", // no end
        "<<<<<<< HEAD\nours\n>>>>>>> x\n", // no separator
        "<<<<<<<HEAD\n=======\n>>>>>>> x\n", // no space after <
        "<<<<<<<< HEAD\n=======\n>>>>>>> x\n", // eight
        "<<<<<<< HEAD\n========\n>>>>>>> x\n", // eight =
        " <<<<<<< HEAD\n=======\n>>>>>>> x\n", // not at the line's start
        "<<<<<<< HEAD\n=======\n>>>>>>>\n", // no label after >
        "=======\n>>>>>>> x\n", // no start
        "<<<<<<<",
        "",
        "<",
        "<<<<<<< ",
    };
    for (cases) |t| {
        const list = try found(t);
        defer testing.allocator.free(list);
        try testing.expectEqual(0, list.len);
    }
    // A start inside an open block starts it again; CRLF lines.
    const again = try found("<<<<<<< a\r\nx\r\n<<<<<<< b\r\ny\r\n=======\r\nz\r\n>>>>>>> c\r\n");
    defer testing.allocator.free(again);
    try testing.expectEqual(1, again.len);
    try testing.expectEqual("<<<<<<< a\r\nx\r\n".len, again[0].start);
}

test "conflicts (#429): bounded: past max_bytes none; at most max_conflicts" {
    // Every prefix of a block reads nothing out of range.
    const t = "<<<<<<< a\nx\n||||||| b\ny\n=======\nz\n>>>>>>> c\n";
    for (0..t.len + 1) |n| {
        const list = try found(t[0..n]);
        defer testing.allocator.free(list);
        try testing.expect(list.len <= 1);
    }
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..max_conflicts + 5) |_| try big.appendSlice(testing.allocator, "<<<<<<< a\n=======\n>>>>>>> b\n");
    const many = try found(big.items);
    defer testing.allocator.free(many);
    try testing.expectEqual(max_conflicts, many.len);
    try big.appendNTimes(testing.allocator, 'x', max_bytes);
    const none = try found(big.items);
    defer testing.allocator.free(none);
    try testing.expectEqual(0, none.len);
}

test "conflicts (#429): resolved to a side, or both; the block holding an offset" {
    const text = "<<<<<<< HEAD\nours\n||||||| base\nold\n=======\ntheirs\n>>>>>>> feat\nend";
    var r = try Rope.init(testing.allocator, text);
    defer r.deinit();
    var list: std.ArrayList(Conflict) = .empty;
    defer list.deinit(testing.allocator);
    try find(testing.allocator, &r, &list);
    const c = list.items[0];
    inline for (.{ .{ Side.current, "ours\n" }, .{ Side.incoming, "theirs\n" }, .{ Side.both, "ours\ntheirs\n" } }) |w| {
        const got = try resolved(testing.allocator, &r, c, w[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(w[1], got);
    }
    try testing.expectEqual(0, holding(list.items, 0).?);
    try testing.expectEqual(0, holding(list.items, c.end - 1).?);
    try testing.expectEqual(null, holding(list.items, c.end));
    // A block ending the text without a break holds the text's end; with
    // one, the empty line after isn't in it (#479 review).
    inline for (.{ .{ "<<<<<<< a\nx\n=======\ny\n>>>>>>> b", true }, .{ "<<<<<<< a\nx\n=======\ny\n>>>>>>> b\n", false } }) |w| {
        var e = try Rope.init(testing.allocator, w[0]);
        defer e.deinit();
        try find(testing.allocator, &e, &list);
        try testing.expectEqual(w[1], holding(list.items, w[0].len) != null);
    }
}
