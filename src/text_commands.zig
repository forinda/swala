// SPDX-License-Identifier: MIT

//! What the selection commands do to text, apart from any buffer: case
//! mapping, trimming, sorting, numbering, and the "items" a sort, unique,
//! reverse or rotate works on. Pure functions over slices, so each is
//! tested alone; `Editor` turns their results into one edit.
//!
//! Case follows Unicode's simple mappings (one code point to one, no
//! `ß` to `SS`, no language rules): https://www.unicode.org/reports/tr44/
//! (UnicodeData.txt's fields 12 and 13). Title case is per word, a word
//! being letters, marks, digits and the apostrophe (Unicode general
//! categories, `zui.text.category`). Sort order is by bytes, which for
//! UTF-8 is code point order; no locale collation.

const std = @import("std");
const zui = @import("zui");
const class = @import("regex/class.zig");

const utf8 = zui.text.utf8;
const Category = zui.text.category.Category;

pub const Case = enum { upper, lower, title };

/// `text` with its letters in `case`, appended to `out`. Bytes that aren't
/// UTF-8 are copied as they are.
pub fn changeCase(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, case: Case) error{OutOfMemory}!void {
    var i: usize = 0;
    var in_word = false;
    while (i < text.len) {
        const d = utf8.decode(text[i..]);
        if (d.cp == utf8.replacement and !std.mem.startsWith(u8, text[i..], "\u{FFFD}")) {
            try out.appendSlice(gpa, text[i..][0..d.len]); // not UTF-8: as it is
            i += d.len;
            in_word = false;
            continue;
        }
        const word = isWordPart(d.cp);
        const to = switch (case) {
            .upper => upper(d.cp),
            .lower => lower(d.cp),
            .title => if (word and !in_word) upper(d.cp) else lower(d.cp),
        };
        in_word = word;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(to, &buf) catch unreachable; // a mapping of a scalar is one
        try out.appendSlice(gpa, buf[0..n]);
        i += d.len;
    }
}

fn isWordPart(cp: u21) bool {
    if (cp == '\'' or cp == 0x2019) return true; // don't, l’été
    return switch (zui.text.category.of(cp)) {
        .lu, .ll, .lt, .lm, .lo, .mn, .mc, .me, .nd => true,
        else => false,
    };
}

// ponytail: case from the regex's case-folding orbits (each code point's
// case equivalents) and general categories, with the few places they
// differ from UnicodeData's simple mappings fixed by hand. zui has the
// mappings (text/case.zig) but doesn't export them in v0.5.0
// (forinda/z-ui#635); use them once it does.

/// The simple uppercase of `cp`, or `cp`.
pub fn upper(cp: u21) u21 {
    switch (cp) {
        0x131 => return 'I', // dotless i: its case pair isn't a fold
        0xDF => return 0xDF, // ß: no simple uppercase (ẞ only lowercases to it)
        else => {},
    }
    return pick(cp, .lu);
}

/// The simple lowercase of `cp`, or `cp`.
pub fn lower(cp: u21) u21 {
    if (cp == 0x130) return 'i'; // İ
    return pick(cp, .ll);
}

/// `cp` if it is of category `want`, else the smallest code point of that
/// category among its case equivalents (skipping the lowercase forms that
/// are no letter's lowercase: µ, ς), else `cp`.
fn pick(cp: u21, want: Category) u21 {
    const cat = zui.text.category.of(cp);
    if (cat == want) return cp;
    if (cat != .lu and cat != .ll and cat != .lt) return cp;
    var best: ?u21 = null;
    var at = class.orbitNext(cp) orelse return cp;
    var steps: usize = 0;
    while (at != cp and steps < 8) : (steps += 1) {
        if (zui.text.category.of(at) == want and at != 0xB5 and at != 0x3C2) {
            if (best == null or at < best.?) best = at;
        }
        at = class.orbitNext(at) orelse break;
    }
    return best orelse cp;
}

/// The bytes `std.ascii.isWhitespace` takes, at the ends of `text`.
pub fn trimmed(text: []const u8) struct { usize, usize } {
    var from: usize = 0;
    var to = text.len;
    while (from < to and std.ascii.isWhitespace(text[from])) from += 1;
    while (to > from and std.ascii.isWhitespace(text[to - 1])) to -= 1;
    return .{ from, to };
}

/// The number `text` starts with (after spaces): an optional sign,
/// digits, an optional fraction (".5" too). Null when it doesn't start with one.
pub fn leadingNumber(text: []const u8) ?f64 {
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    const start = i;
    if (i < text.len and (text[i] == '-' or text[i] == '+')) i += 1;
    const int_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    var any = i > int_start;
    if (i + 1 < text.len and text[i] == '.' and std.ascii.isDigit(text[i + 1])) {
        i += 1;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        any = true;
    }
    if (!any) return null;
    return std.fmt.parseFloat(f64, text[start..i]) catch null;
}

pub const SortOptions = struct { numeric: bool = false, reverse: bool = false };

/// Sorts `items` in place, stably: by bytes, or `numeric` by the number
/// each starts with (those without one after the numbers, in their
/// order); `reverse` the other way (still stable, numbers still first).
pub fn sort(items: [][]const u8, opts: SortOptions) void {
    const Ctx = struct {
        opts: SortOptions,
        fn less(c: @This(), a: []const u8, b: []const u8) bool {
            if (c.opts.numeric) {
                const x = leadingNumber(a);
                const y = leadingNumber(b);
                if (x == null or y == null) return x != null and y == null;
                return if (c.opts.reverse) x.? > y.? else x.? < y.?;
            }
            const order = std.mem.order(u8, a, b);
            return if (c.opts.reverse) order == .gt else order == .lt;
        }
    };
    std.sort.block([]const u8, items, Ctx{ .opts = opts }, Ctx.less);
}

/// Moves each item to the next place (the last to the first), or with
/// `backward` to the one before.
pub fn rotate(items: [][]const u8, backward: bool) void {
    if (items.len < 2) return;
    if (backward) std.mem.rotate([]const u8, items, 1) else std.mem.rotate([]const u8, items, items.len - 1);
}

/// `value` in decimal, zeros in front up to `width` digits (a minus sign
/// in front of them).
pub fn formatNumber(buf: []u8, value: i64, width: u8) []const u8 {
    var digits: [20]u8 = undefined;
    const mag = std.fmt.bufPrint(&digits, "{d}", .{@abs(value)}) catch unreachable;
    var n: usize = 0;
    if (value < 0) {
        buf[0] = '-';
        n = 1;
    }
    var pad = @as(usize, width) -| mag.len;
    while (pad > 0) : (pad -= 1) {
        buf[n] = '0';
        n += 1;
    }
    @memcpy(buf[n..][0..mag.len], mag);
    return buf[0 .. n + mag.len];
}

/// The longest `formatNumber` writes.
pub const max_number_len = 1 + 255 + 20;

/// The lines of one selection's text, as items: split at "\n" ("\r\n"
/// when every line ends so), the line break after the last kept aside
/// (`end`). Slices of `text`, in `gpa`.
pub const Lines = struct {
    items: [][]const u8,
    /// Between items.
    sep: []const u8,
    /// After the last item: the text's final line break, or "".
    end: []const u8,

    pub fn split(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Lines {
        const n_breaks = std.mem.count(u8, text, "\n");
        const crlf = n_breaks > 0 and std.mem.count(u8, text, "\r\n") == n_breaks;
        const sep: []const u8 = if (crlf) "\r\n" else "\n";
        var body = text;
        var end: []const u8 = "";
        if (std.mem.endsWith(u8, body, sep)) {
            body = body[0 .. body.len - sep.len];
            end = sep;
        }
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(gpa);
        var it = std.mem.splitSequence(u8, body, sep);
        while (it.next()) |l| try list.append(gpa, l);
        return .{ .items = try list.toOwnedSlice(gpa), .sep = sep, .end = end };
    }

    pub fn deinit(l: *Lines, gpa: std.mem.Allocator) void {
        gpa.free(l.items);
    }

    /// The items joined back, into `out`.
    pub fn join(l: *const Lines, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        for (l.items, 0..) |item, i| {
            if (i > 0) try out.appendSlice(gpa, l.sep);
            try out.appendSlice(gpa, item);
        }
        try out.appendSlice(gpa, l.end);
    }
};

/// Keeps the first of each item that appears more than once; returns
/// how many are left (at the front of `items`, in order). `seen` holds
/// what it needs.
pub fn unique(gpa: std.mem.Allocator, items: [][]const u8) error{OutOfMemory}!usize {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var n: usize = 0;
    for (items) |item| {
        const got = try seen.getOrPut(gpa, item);
        if (got.found_existing) continue;
        items[n] = item;
        n += 1;
    }
    return n;
}

const testing = std.testing;

fn expectCase(case: Case, in: []const u8, want: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try changeCase(testing.allocator, &out, in, case);
    try testing.expectEqualStrings(want, out.items);
}

test "case: ASCII, Greek, Turkish i, ß kept, bytes that aren't UTF-8 copied" {
    try expectCase(.upper, "hello, World 42", "HELLO, WORLD 42");
    try expectCase(.lower, "HELLO, World", "hello, world");
    try expectCase(.upper, "σίσυφος ς", "ΣΊΣΥΦΟΣ Σ");
    try expectCase(.lower, "ΣΊΣΥΦΟΣ", "σίσυφοσ"); // simple mapping: no final sigma
    try expectCase(.lower, "\u{39C}\u{212A}\u{212B}", "μkå"); // Mu, Kelvin, Angstrom
    try expectCase(.upper, "µ", "Μ"); // micro sign
    try expectCase(.upper, "ıi", "II");
    try expectCase(.lower, "İI", "ii");
    try expectCase(.upper, "straße", "STRAßE");
    try expectCase(.lower, "ẞ", "ß");
    try expectCase(.upper, "a\xffb\xe2\x82c", "A\xffB\xe2\x82C");
    try expectCase(.upper, "ǆ", "Ǆ");
    try expectCase(.lower, "ǅ", "ǆ");
    try expectCase(.upper, "\u{FFFD}x", "\u{FFFD}X");
}

test "title case: each word's first letter, the rest lower" {
    try expectCase(.title, "hello wORLD-foo", "Hello World-Foo");
    try expectCase(.title, "don't stop 3d x_y", "Don't Stop 3d X_Y");
    try expectCase(.title, "élan vital", "Élan Vital");
}

test "trim: spaces, tabs and line breaks at both ends" {
    try testing.expectEqual(.{ 2, 5 }, trimmed("\t abc\n"));
    try testing.expectEqual(.{ 3, 3 }, trimmed(" \n "));
    try testing.expectEqual(.{ 0, 3 }, trimmed("a b"));
}

fn expectSorted(in: []const []const u8, opts: SortOptions, want: []const []const u8) !void {
    const items = try testing.allocator.dupe([]const u8, in);
    defer testing.allocator.free(items);
    sort(items, opts);
    for (want, items) |w, got| try testing.expectEqualStrings(w, got);
}

test "sort: bytes, stable; numeric with numbers first; reverse" {
    try expectSorted(&.{ "b", "a", "B", "a" }, .{}, &.{ "B", "a", "a", "b" });
    try expectSorted(&.{ "b", "a", "c" }, .{ .reverse = true }, &.{ "c", "b", "a" });
    try expectSorted(&.{ "10", "x", "9", " -1.5 kg", "y", "+3" }, .{ .numeric = true }, &.{ " -1.5 kg", "+3", "9", "10", "x", "y" });
    try expectSorted(&.{ "10", "x", "9", "2" }, .{ .numeric = true, .reverse = true }, &.{ "10", "9", "2", "x" });
    try testing.expectEqual(null, leadingNumber("-"));
    try testing.expectEqual(0.5, leadingNumber(".5"));
    try testing.expectEqual(null, leadingNumber("."));
    try testing.expectEqual(3, leadingNumber("3.x"));
}

test "rotate, either way" {
    var items = [_][]const u8{ "a", "b", "c" };
    rotate(&items, false);
    try testing.expectEqualStrings("c", items[0]);
    try testing.expectEqualStrings("a", items[1]);
    rotate(&items, true);
    rotate(&items, true);
    try testing.expectEqualStrings("b", items[0]);
}

test "numbers: zeros in front, the sign before them" {
    var buf: [max_number_len]u8 = undefined;
    try testing.expectEqualStrings("7", formatNumber(&buf, 7, 0));
    try testing.expectEqualStrings("007", formatNumber(&buf, 7, 3));
    try testing.expectEqualStrings("-07", formatNumber(&buf, -7, 2));
    try testing.expectEqualStrings("-9223372036854775808", formatNumber(&buf, std.math.minInt(i64), 0));
}

test "lines: the final line break kept aside; CRLF when every line has one" {
    var l = try Lines.split(testing.allocator, "b\na\n");
    defer l.deinit(testing.allocator);
    try testing.expectEqual(2, l.items.len);
    std.mem.swap([]const u8, &l.items[0], &l.items[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try l.join(testing.allocator, &out);
    try testing.expectEqualStrings("a\nb\n", out.items);

    var c = try Lines.split(testing.allocator, "b\r\na");
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("\r\n", c.sep);
    try testing.expectEqualStrings("a", c.items[1]);
    try testing.expectEqualStrings("", c.end);
}

test "unique keeps the first of each" {
    var items = [_][]const u8{ "a", "b", "a", "c", "b" };
    const n = try unique(testing.allocator, &items);
    try testing.expectEqual(3, n);
    try testing.expectEqualStrings("c", items[2]);
}
