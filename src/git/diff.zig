// SPDX-License-Identifier: MIT

//! Line diffs between two texts (#22), and word diffs within lines.
//!
//! Lines are interned to numbers first (equal lines, equal numbers), and
//! the common head and tail trimmed. `histogram` (the default, as git's
//! `diff.algorithm=histogram`) splits the rest around its rarest line
//! found in both, the run of equal lines around it kept whole, which
//! keeps a moved function's lines together where Myers would match its
//! braces; a region with no line rare enough (`max_occurrences`) is
//! Myers'. `myers` is Myers' O(ND) algorithm in linear space (E. Myers,
//! "An O(ND) Difference Algorithm and Its Variations", 1986, §4b: the
//! middle snake, as diff-match-patch's `bisect`), on an explicit stack.
//! `max_cost` bounds the edit distance a region is searched to: past it
//! the region is one change, a coarser diff instead of seconds.
//!
//! `words` diffs two lines by words, runs of spaces and single other
//! characters, for the changed parts within a changed line.
// ponytail: no slider heuristics (git's indent heuristic): an insertion
// between equal lines may show a line off where a reader would put it;
// the counting stays right. Histogram's anchor search counts its region
// again at each split (quadratic when anchors split off a line at a
// time); past `histogram_work` lines counted per line diffed, the rest is
// Myers'.

const std = @import("std");

/// A changed stretch: `a_len` lines of `a` from line `a` replaced by
/// `b_len` lines of `b` from line `b` (0-based). One of the lengths may
/// be 0 (an insertion, a deletion).
pub const Hunk = struct { a: u32, a_len: u32, b: u32, b_len: u32 };

pub const Algorithm = enum { myers, histogram };

pub const Options = struct {
    algorithm: Algorithm = .histogram,
    /// The most edits a region is searched for before it is taken as one
    /// change.
    max_cost: u32 = 4096,
};

/// Lines (each with its `\n`, the last without one if the text doesn't
/// end with it) past this are not diffed: one hunk of all.
pub const max_lines = 1 << 24;

/// The hunks turning `a` into `b`, in order, owned by `gpa`.
pub fn lines(gpa: std.mem.Allocator, a: []const u8, b: []const u8, opts: Options) error{OutOfMemory}![]Hunk {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const s = scratch.allocator();
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    const ta = try intern(s, &ids, a, nextLine);
    const tb = try intern(s, &ids, b, nextLine);
    return tokens(gpa, s, ta, tb, ids.count(), opts);
}

/// A line diff's line ending where `t` does from `start`.
fn nextLine(t: []const u8, start: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, t, start, '\n')) |e| e + 1 else t.len;
}

/// `t` cut by `next` into pieces, each as a number: equal pieces, equal
/// numbers (`ids` holds them).
fn intern(s: std.mem.Allocator, ids: *std.StringHashMapUnmanaged(u32), t: []const u8, next: fn ([]const u8, usize) usize) error{OutOfMemory}![]u32 {
    var out: std.ArrayList(u32) = .empty;
    var start: usize = 0;
    while (start < t.len) {
        const end = next(t, start);
        const got = try ids.getOrPut(s, t[start..end]);
        if (!got.found_existing) got.value_ptr.* = ids.count() - 1;
        try out.append(s, got.value_ptr.*);
        start = end;
    }
    return out.items;
}

/// A region of both sequences still to diff.
const Region = struct { a0: u32, a1: u32, b0: u32, b1: u32, myers: bool };

/// Lines (or words) seen more often than this in a region are no anchor
/// for histogram (git's limit).
const max_occurrences = 64;

/// Lines histogram may count, per line of both sequences, before the
/// regions left are Myers'.
const histogram_work = 32;

/// The hunks turning `ta` into `tb` (numbers below `count`), owned by
/// `gpa`; `s` for the work.
fn tokens(gpa: std.mem.Allocator, s: std.mem.Allocator, ta: []const u32, tb: []const u32, count: usize, opts: Options) error{OutOfMemory}![]Hunk {
    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    if (ta.len > max_lines or tb.len > max_lines) {
        try out.append(gpa, .{ .a = 0, .a_len = @intCast(@min(ta.len, max_lines)), .b = 0, .b_len = @intCast(@min(tb.len, max_lines)) });
        return out.toOwnedSlice(gpa);
    }
    const seen = try s.alloc(u32, count);
    @memset(seen, 0);
    const v = try s.alloc(i32, 2 * (ta.len + tb.len + 4));
    var work: usize = histogram_work * (ta.len + tb.len) + 4096;
    var stack: std.ArrayList(Region) = .empty;
    try stack.append(s, .{ .a0 = 0, .a1 = @intCast(ta.len), .b0 = 0, .b1 = @intCast(tb.len), .myers = opts.algorithm == .myers });
    while (stack.pop()) |whole| {
        var r = whole;
        while (r.a0 < r.a1 and r.b0 < r.b1 and ta[r.a0] == tb[r.b0]) {
            r.a0 += 1;
            r.b0 += 1;
        }
        while (r.a0 < r.a1 and r.b0 < r.b1 and ta[r.a1 - 1] == tb[r.b1 - 1]) {
            r.a1 -= 1;
            r.b1 -= 1;
        }
        if (r.a0 == r.a1 and r.b0 == r.b1) continue;
        if (r.a0 == r.a1 or r.b0 == r.b1) {
            try emit(gpa, &out, r);
            continue;
        }
        const a = ta[r.a0..r.a1];
        const b = tb[r.b0..r.b1];
        if (!r.myers and work >= a.len + b.len) {
            work -= a.len + b.len;
            if (anchor(a, b, seen)) |m| {
                // The equal run around the rarest line, the rest each side.
                try stack.append(s, .{ .a0 = r.a0 + m.a + m.len, .a1 = r.a1, .b0 = r.b0 + m.b + m.len, .b1 = r.b1, .myers = false });
                try stack.append(s, .{ .a0 = r.a0, .a1 = r.a0 + m.a, .b0 = r.b0, .b1 = r.b0 + m.b, .myers = false });
                continue;
            }
        }
        const split = bisect(a, b, v, opts.max_cost) orelse {
            try emit(gpa, &out, r);
            continue;
        };
        try stack.append(s, .{ .a0 = r.a0 + split[0], .a1 = r.a1, .b0 = r.b0 + split[1], .b1 = r.b1, .myers = true });
        try stack.append(s, .{ .a0 = r.a0, .a1 = r.a0 + split[0], .b0 = r.b0, .b1 = r.b0 + split[1], .myers = true });
    }
    return out.toOwnedSlice(gpa);
}

/// Region `r` as a hunk, joined to the one before when they touch.
fn emit(gpa: std.mem.Allocator, out: *std.ArrayList(Hunk), r: Region) error{OutOfMemory}!void {
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.a + last.a_len == r.a0 and last.b + last.b_len == r.b0) {
            last.a_len += r.a1 - r.a0;
            last.b_len += r.b1 - r.b0;
            return;
        }
    }
    try out.append(gpa, .{ .a = r.a0, .a_len = r.a1 - r.a0, .b = r.b0, .b_len = r.b1 - r.b0 });
}

/// Histogram's anchor (git's xhistogram): the line of `b` found in `a`
/// least often (at most `max_occurrences`), the first such; its first
/// place in `a`, and the equal run around it. Null when none is.
/// `seen` is all zeros, and left so.
fn anchor(a: []const u32, b: []const u32, seen: []u32) ?struct { a: u32, b: u32, len: u32 } {
    for (a) |x| seen[x] +|= 1;
    defer for (a) |x| {
        seen[x] = 0;
    };
    var best: ?u32 = null;
    var best_count: u32 = max_occurrences + 1;
    for (b, 0..) |x, j| if (seen[x] > 0 and seen[x] < best_count) {
        best = @intCast(j);
        best_count = seen[x];
    };
    var bj = best orelse return null;
    var ai: u32 = @intCast(std.mem.indexOfScalar(u32, a, b[bj]).?);
    while (ai > 0 and bj > 0 and a[ai - 1] == b[bj - 1]) {
        ai -= 1;
        bj -= 1;
    }
    var len: u32 = 0;
    while (ai + len < a.len and bj + len < b.len and a[ai + len] == b[bj + len]) len += 1;
    return .{ .a = ai, .b = bj, .len = len };
}

/// Where to split `a` and `b` (neither empty, their first and last
/// elements different) so that diffing the halves gives a shortest edit
/// script: the middle snake's end (Myers §4b; diff-match-patch's
/// `bisect`). Null when the shortest script costs more than `max_cost`
/// edits each way. `v` holds at least 2 * (len a + len b + 4).
fn bisect(a: []const u32, b: []const u32, v: []i32, max_cost: u32) ?[2]u32 {
    const n: i32 = @intCast(a.len);
    const m: i32 = @intCast(b.len);
    const max_d: i32 = @divTrunc(n + m + 1, 2);
    const off = max_d;
    const len: usize = @intCast(2 * max_d + 2);
    const v1 = v[0..len];
    const v2 = v[len..][0..len];
    @memset(v1, -1);
    @memset(v2, -1);
    v1[@intCast(off + 1)] = 0;
    v2[@intCast(off + 1)] = 0;
    const delta = n - m;
    const front = @mod(delta, 2) != 0;
    var k1start: i32 = 0;
    var k1end: i32 = 0;
    var k2start: i32 = 0;
    var k2end: i32 = 0;
    var d: i32 = 0;
    while (d < max_d and d <= max_cost) : (d += 1) {
        var k1 = -d + k1start;
        while (k1 <= d - k1end) : (k1 += 2) {
            const k1o: usize = @intCast(off + k1);
            var x1 = if (k1 == -d or (k1 != d and v1[k1o - 1] < v1[k1o + 1])) v1[k1o + 1] else v1[k1o - 1] + 1;
            var y1 = x1 - k1;
            while (x1 < n and y1 < m and a[@intCast(x1)] == b[@intCast(y1)]) {
                x1 += 1;
                y1 += 1;
            }
            v1[k1o] = x1;
            if (x1 > n) {
                k1end += 2;
            } else if (y1 > m) {
                k1start += 2;
            } else if (front) {
                const k2o = off + delta - k1;
                if (k2o >= 0 and k2o < len and v2[@intCast(k2o)] != -1) {
                    if (x1 >= n - v2[@intCast(k2o)]) return splitAt(x1, y1, n, m);
                }
            }
        }
        var k2 = -d + k2start;
        while (k2 <= d - k2end) : (k2 += 2) {
            const k2o: usize = @intCast(off + k2);
            var x2 = if (k2 == -d or (k2 != d and v2[k2o - 1] < v2[k2o + 1])) v2[k2o + 1] else v2[k2o - 1] + 1;
            var y2 = x2 - k2;
            while (x2 < n and y2 < m and a[@intCast(n - x2 - 1)] == b[@intCast(m - y2 - 1)]) {
                x2 += 1;
                y2 += 1;
            }
            v2[k2o] = x2;
            if (x2 > n) {
                k2end += 2;
            } else if (y2 > m) {
                k2start += 2;
            } else if (!front) {
                const k1o = off + delta - k2;
                if (k1o >= 0 and k1o < len and v1[@intCast(k1o)] != -1) {
                    const x1 = v1[@intCast(k1o)];
                    const y1 = off + x1 - k1o;
                    if (x1 >= n - x2) return splitAt(x1, y1, n, m);
                }
            }
        }
    }
    return null;
}

/// A split strictly inside, or null (taken as one change): never a
/// region split into itself.
fn splitAt(x: i32, y: i32, n: i32, m: i32) ?[2]u32 {
    if ((x == 0 and y == 0) or (x == n and y == m)) return null;
    return .{ @intCast(x), @intCast(y) };
}

/// A byte range changed in one of two lines.
pub const Range = struct { start: u32, len: u32 };

/// What changed between lines `a` and `b`, by words: ranges of each
/// (in order, not touching), owned by `gpa`.
pub const Words = struct {
    a: []Range,
    b: []Range,

    pub fn deinit(w: *Words, gpa: std.mem.Allocator) void {
        gpa.free(w.a);
        gpa.free(w.b);
    }
};

/// The words changed between lines `a` and `b` (Myers, uncapped up to
/// `Options.max_cost`), as byte ranges of each.
pub fn words(gpa: std.mem.Allocator, a: []const u8, b: []const u8) error{OutOfMemory}!Words {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const s = scratch.allocator();
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    const ta = try intern(s, &ids, a, nextWord);
    const tb = try intern(s, &ids, b, nextWord);
    const hunks = try tokens(s, s, ta, tb, ids.count(), .{ .algorithm = .myers });
    var ra: std.ArrayList(Range) = .empty;
    errdefer ra.deinit(gpa);
    var rb: std.ArrayList(Range) = .empty;
    errdefer rb.deinit(gpa);
    const sa = try starts(s, a, ta.len);
    const sb = try starts(s, b, tb.len);
    for (hunks) |h| {
        if (h.a_len > 0) try ra.append(gpa, .{ .start = sa[h.a], .len = sa[h.a + h.a_len] - sa[h.a] });
        if (h.b_len > 0) try rb.append(gpa, .{ .start = sb[h.b], .len = sb[h.b + h.b_len] - sb[h.b] });
    }
    const out_a = try ra.toOwnedSlice(gpa);
    errdefer gpa.free(out_a);
    return .{ .a = out_a, .b = try rb.toOwnedSlice(gpa) };
}

/// A word: a run of letters, digits, `_` and non-ASCII bytes, a run of
/// spaces and tabs, or any other one byte.
fn nextWord(t: []const u8, start: usize) usize {
    const kind = wordKind(t[start]);
    if (kind == 0) return start + 1;
    var end = start + 1;
    while (end < t.len and wordKind(t[end]) == kind) end += 1;
    return end;
}

fn wordKind(c: u8) u2 {
    if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) return 1;
    if (c == ' ' or c == '\t') return 2;
    return 0;
}

/// Where each of `t`'s `count` words starts, and its end last.
fn starts(s: std.mem.Allocator, t: []const u8, count: usize) error{OutOfMemory}![]u32 {
    const out = try s.alloc(u32, count + 1);
    var at: usize = 0;
    for (out[0..count]) |*o| {
        o.* = @intCast(at);
        at = nextWord(t, at);
    }
    out[count] = @intCast(t.len);
    return out;
}

const testing = std.testing;

/// `a`'s lines with `hunks` applied: `b`'s, if the diff is right; also
/// checks that what the hunks leave out is equal in both.
fn apply(gpa: std.mem.Allocator, a: []const u8, b: []const u8, hunks: []const Hunk) ![]u8 {
    const al = try splitForTest(gpa, a);
    defer gpa.free(al);
    const bl = try splitForTest(gpa, b);
    defer gpa.free(bl);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: u32 = 0;
    var j: u32 = 0;
    for (hunks) |h| {
        try testing.expect(h.a >= i and h.b >= j);
        try testing.expectEqual(h.a - i, h.b - j);
        while (i < h.a) : ({
            i += 1;
            j += 1;
        }) {
            try testing.expectEqualStrings(al[i], bl[j]);
            try out.appendSlice(gpa, al[i]);
        }
        for (bl[h.b..][0..h.b_len]) |l| try out.appendSlice(gpa, l);
        i += h.a_len;
        j += h.b_len;
    }
    try testing.expectEqual(al.len - i, bl.len - j);
    while (i < al.len) : (i += 1) try out.appendSlice(gpa, al[i]);
    return out.toOwnedSlice(gpa);
}

fn splitForTest(gpa: std.mem.Allocator, t: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < t.len) {
        const end = if (std.mem.indexOfScalarPos(u8, t, start, '\n')) |e| e + 1 else t.len;
        try out.append(gpa, t[start..end]);
        start = end;
    }
    return out.toOwnedSlice(gpa);
}

fn expectDiff(a: []const u8, b: []const u8, opts: Options, want: []const Hunk) !void {
    const got = try lines(testing.allocator, a, b, opts);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Hunk, want, got);
}

test "lines (#22): equal texts have no hunks; an insertion, a deletion and a change are each one" {
    for ([_]Algorithm{ .myers, .histogram }) |alg| {
        const o: Options = .{ .algorithm = alg };
        try expectDiff("a\nb\nc\n", "a\nb\nc\n", o, &.{});
        try expectDiff("a\nc\n", "a\nb\nc\n", o, &.{.{ .a = 1, .a_len = 0, .b = 1, .b_len = 1 }});
        try expectDiff("a\nb\nc\n", "a\nc\n", o, &.{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 0 }});
        try expectDiff("a\nb\nc\n", "a\nB\nc\n", o, &.{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }});
        try expectDiff("", "x\n", o, &.{.{ .a = 0, .a_len = 0, .b = 0, .b_len = 1 }});
        // The last line without its newline is another line.
        try expectDiff("a\nx", "a\nx\n", o, &.{.{ .a = 1, .a_len = 1, .b = 1, .b_len = 1 }});
    }
}

test "lines (#22): random edits; the hunks turn a into b, and leave out only equal lines" {
    var prng: std.Random.DefaultPrng = .init(22);
    const r = prng.random();
    const gpa = testing.allocator;
    for (0..300) |_| {
        var a: std.ArrayList(u8) = .empty;
        defer a.deinit(gpa);
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        const n = r.uintLessThan(usize, 40);
        for (0..n) |_| {
            const line = [_]u8{ 'a' + r.uintLessThan(u8, 5), '\n' };
            try a.appendSlice(gpa, &line);
            switch (r.uintLessThan(u8, 6)) {
                0 => {}, // deleted
                1 => try b.appendSlice(gpa, &[_]u8{ 'A' + r.uintLessThan(u8, 5), '\n' }),
                2 => {
                    try b.appendSlice(gpa, &line);
                    try b.appendSlice(gpa, "new\n");
                },
                else => try b.appendSlice(gpa, &line),
            }
        }
        for ([_]Options{ .{ .algorithm = .myers }, .{ .algorithm = .histogram }, .{ .algorithm = .myers, .max_cost = 2 }, .{ .max_cost = 1 } }) |o| {
            const hunks = try lines(gpa, a.items, b.items, o);
            defer gpa.free(hunks);
            const got = try apply(gpa, a.items, b.items, hunks);
            defer gpa.free(got);
            try testing.expectEqualStrings(b.items, got);
        }
    }
}

test "lines (#22): Myers finds the fewest edits; past max_cost a region is one change" {
    const a = "a\nb\nc\na\nb\nb\na\n";
    const b = "c\nb\na\nb\na\nc\n";
    const best = try lines(testing.allocator, a, b, .{ .algorithm = .myers });
    defer testing.allocator.free(best);
    var edits: u32 = 0;
    for (best) |h| edits += h.a_len + h.b_len;
    try testing.expectEqual(5, edits); // Myers' paper's example: D = 5
    try expectDiff("x\n1\n2\n3\ny\n", "x\n4\n5\n6\ny\n", .{ .algorithm = .myers, .max_cost = 1 }, &.{.{ .a = 1, .a_len = 3, .b = 1, .b_len = 3 }});
}

test "lines (#22): histogram anchors on the rarest line: two functions swapped are one moved whole, not their braces matched" {
    const a = "int a() {\n  return 1;\n}\n\nint b() {\n  return 2;\n}\n";
    const b = "int b() {\n  return 2;\n}\n\nint a() {\n  return 1;\n}\n";
    // b() kept, a() and the blank line moved after it; the common last
    // `}` trimmed first slides the insertion up a line (git's indent
    // heuristic would slide it back).
    try expectDiff(a, b, .{}, &.{ .{ .a = 0, .a_len = 4, .b = 0, .b_len = 0 }, .{ .a = 6, .a_len = 0, .b = 2, .b_len = 4 } });
}

test "lines (#22): 20,000 unique lines swapped in pairs (histogram's worst case, a line split off at a time): bounded, the diff still right" {
    const gpa = testing.allocator;
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    const n = 20_000;
    for (0..n) |i| try a.print(gpa, "line {d}\n", .{i});
    for (0..n) |i| try b.print(gpa, "line {d}\n", .{i ^ 1});
    const t0 = std.Io.Clock.awake.now(testing.io).nanoseconds;
    const hunks = try lines(gpa, a.items, b.items, .{});
    defer gpa.free(hunks);
    try testing.expect(std.Io.Clock.awake.now(testing.io).nanoseconds - t0 < 5 * std.time.ns_per_s);
    const got = try apply(gpa, a.items, b.items, hunks);
    defer gpa.free(got);
    try testing.expectEqualStrings(b.items, got);
}

test "lines (#22): out of memory anywhere leaks nothing" {
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const h = try lines(gpa, "a\nb\nc\nd\n", "a\nx\nc\ny\nd\n", .{});
            gpa.free(h);
            var w = try words(gpa, "one two three", "one 2 three");
            w.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "words (#22): the changed words of two lines, spaces and punctuation their own" {
    var w = try words(testing.allocator, "let quick = fox(1);", "let slow = fox(2);");
    defer w.deinit(testing.allocator);
    try testing.expectEqualSlices(Range, &.{ .{ .start = 4, .len = 5 }, .{ .start = 16, .len = 1 } }, w.a);
    try testing.expectEqualSlices(Range, &.{ .{ .start = 4, .len = 4 }, .{ .start = 15, .len = 1 } }, w.b);
    var same = try words(testing.allocator, "same", "same");
    defer same.deinit(testing.allocator);
    try testing.expectEqual(0, same.a.len + same.b.len);
}

test "lines (#22): equal texts, one line or none, have no hunks" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "same\n", "", "a\nb\n", "x" }) |t| {
        const h = try lines(gpa, t, t, .{});
        defer gpa.free(h);
        try std.testing.expectEqual(0, h.len);
    }
}
