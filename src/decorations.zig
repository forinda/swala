// SPDX-License-Identifier: MIT

//! Decorations (#2): ranges of the text marked by someone other than the
//! person typing (an agent, a linter, later a language server): a wavy
//! underline for an error, a warning or a note, a straight one for a
//! hint, a background for a highlight, with a message shown on hover and
//! read by screen readers with the caret, and a short hint after the
//! line's end. Headless: the view draws them (`view.zig`).
//!
//! Each source (`"lsp"`, `"agent-7"`) has its own set, replaced whole by
//! the `decorate` command and dropped by `clear_decorations`; sets from
//! other sources stay. A command's items are untrusted: clamped to the
//! text, cut to limits, their text made valid UTF-8. Items are offsets
//! in the text as it was when the set was given, moved through later
//! edits as `find.Finder` moves its matches (`Buffer.follow`: typing at
//! either edge doesn't grow one). Colors are the theme's, by tone: a
//! command never gives one, so every decoration keeps the theme's
//! contrast (WCAG 1.4.11, 3:1 for the underlines; high contrast follows).
//! The model is LSP's diagnostics (`publishDiagnostics` replaces a
//! document's whole set from one server):
//! https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_publishDiagnostics
// ponytail: offsets moved by `follow`, as find's matches are; anchors
// once the buffer is a CRDT (E16).

const std = @import("std");
const zui = @import("zui");
const Buffer = @import("Buffer.zig");
const log = std.log.scoped(.swala);

/// How a decoration looks; the theme picks its color.
pub const Tone = enum {
    /// A wavy underline in the theme's error color.
    @"error",
    /// A wavy underline in the theme's warning color.
    warning,
    /// A wavy underline in the accent.
    info,
    /// A straight underline, muted.
    hint,
    /// A background behind the text.
    highlight,

    /// How much it matters, for the gutter's one marker a line (the
    /// worst wins): 0 for tones with no marker.
    pub fn rank(t: Tone) u2 {
        return switch (t) {
            .@"error" => 3,
            .warning => 2,
            .info => 1,
            .hint, .highlight => 0,
        };
    }
};

/// One decoration as a command gives it (untrusted).
pub const Input = struct {
    /// Byte offsets; in either order, clamped to the text.
    from: usize,
    to: usize,
    tone: Tone = .info,
    /// Shown on hover and read by screen readers with the caret in it.
    message: []const u8 = "",
    /// Short text drawn after the line's end, muted.
    hint: []const u8 = "",
};

/// A decoration as kept: ordered, clamped, its text cleaned.
pub const Item = struct {
    start: usize,
    end: usize,
    tone: Tone,
    message: []const u8,
    hint: []const u8,
};

/// Most sources at once.
pub const max_sources = 32;
/// Most items a source keeps; past it the rest are left out.
pub const max_items = 10_000;
/// Longest message, in bytes (cut at a character).
pub const max_message = 4096;
/// Longest hint, in bytes (cut at a character).
pub const max_hint = 256;

pub const Error = error{
    OutOfMemory,
    /// `max_sources` already have decorations: clear one first.
    TooManySources,
};

/// Every source's decorations over one buffer.
pub const Decorations = struct {
    gpa: std.mem.Allocator,
    sets: std.ArrayList(Set) = .empty,
    /// Most `follow`s one `sync` makes for a set (its items × the edits
    /// since): past it the set is dropped for its source to send again,
    /// rather than holding up a frame (a replace of 100,000 matches).
    work_limit: usize = 1 << 24,

    pub const Set = struct {
        /// Owns the source's name, its items' texts and the items.
        arena: std.heap.ArenaAllocator,
        source: []const u8,
        /// Sorted by start.
        items: []Item,
        /// The buffer's log length the items' offsets are for.
        since: usize,
        /// The longest item: `in` looks back this far.
        max_len: usize,
    };

    pub fn init(gpa: std.mem.Allocator) Decorations {
        return .{ .gpa = gpa };
    }

    pub fn deinit(d: *Decorations) void {
        for (d.sets.items) |*s| s.arena.deinit();
        d.sets.deinit(d.gpa);
        d.* = undefined;
    }

    /// Replaces `source`'s decorations with `items` (an empty list clears
    /// them): clamped to `b`'s text, ends ordered, cut to the limits,
    /// text that isn't UTF-8 replaced (U+FFFD) and control characters
    /// made spaces; sorted by start. On an error nothing changes.
    pub fn set(d: *Decorations, b: *const Buffer, source: []const u8, items: []const Input) Error!void {
        if (items.len == 0) return d.clear(source);
        const found = d.find(source);
        if (found == null and d.sets.items.len >= max_sources) return error.TooManySources;
        if (found == null) try d.sets.ensureUnusedCapacity(d.gpa, 1);
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const len = b.len();
        const kept = try a.alloc(Item, @min(items.len, max_items));
        var longest: usize = 0;
        for (kept, items[0..kept.len]) |*k, in_| {
            const x = boundary(b, @min(in_.from, len));
            const y = boundary(b, @min(in_.to, len));
            k.* = .{
                .start = @min(x, y),
                .end = @max(x, y),
                .tone = in_.tone,
                .message = try clean(a, in_.message, max_message),
                .hint = try clean(a, in_.hint, max_hint),
            };
            longest = @max(longest, k.end - k.start);
        }
        std.mem.sort(Item, kept, {}, struct {
            fn lessThan(_: void, p: Item, q: Item) bool {
                // Ties by end: an empty item first, where `sync` keeps it.
                return p.start < q.start or (p.start == q.start and p.end < q.end);
            }
        }.lessThan);
        const name = try a.dupe(u8, source);
        const new: Set = .{ .arena = arena, .source = name, .items = kept, .since = b.log.items.len, .max_len = longest };
        if (found) |i| {
            d.sets.items[i].arena.deinit();
            d.sets.items[i] = new;
        } else d.sets.appendAssumeCapacity(new);
    }

    /// Drops `source`'s decorations.
    pub fn clear(d: *Decorations, source: []const u8) void {
        const i = d.find(source) orelse return;
        d.sets.items[i].arena.deinit();
        _ = d.sets.orderedRemove(i);
    }

    fn find(d: *const Decorations, source: []const u8) ?usize {
        for (d.sets.items, 0..) |s, i| if (std.mem.eql(u8, s.source, source)) return i;
        return null;
    }

    /// Moves every set through the edits made to `b` since it was given
    /// or last moved; true when anything moved. Each item's start goes
    /// after text typed at it and its end before (`Buffer.follow`), so
    /// typing at its edges doesn't grow it; one deleted around is left
    /// empty where it was. `follow` keeps the order: items stay sorted.
    pub fn sync(d: *Decorations, b: *const Buffer) bool {
        const now = b.log.items.len;
        var moved = false;
        var i: usize = 0;
        while (i < d.sets.items.len) {
            const s = &d.sets.items[i];
            if (s.since == now) {
                i += 1;
                continue;
            }
            if (s.items.len *| (now - s.since) > d.work_limit) {
                log.info("decorations from {s}: too many edits to follow; dropped until sent again", .{s.source});
                s.arena.deinit();
                _ = d.sets.orderedRemove(i);
                moved = true;
                continue;
            }
            i += 1;
            var longest: usize = 0;
            for (s.items) |*it| {
                const start = b.follow(it.start, .right, s.since);
                const end = b.follow(it.end, .left, s.since);
                // An empty item with text typed at it: stays before it.
                it.start = @min(start, end);
                it.end = end;
                longest = @max(longest, it.end - it.start);
            }
            s.since = now;
            s.max_len = longest;
            if (s.items.len > 0) moved = true;
        }
        return moved;
    }

    /// Whether any source has a decoration.
    pub fn any(d: *const Decorations) bool {
        for (d.sets.items) |s| if (s.items.len > 0) return true;
        return false;
    }

    // ponytail: one item spanning the whole file makes `max_len` huge, so
    // `in` scans its source from the start: an interval tree if it shows.
    /// Items overlapping `from`..`to` (touching counts: an empty item at
    /// `from`, one ending at `from`), from every source, each source's in
    /// order of their start. Up to date after `sync`.
    pub fn in(d: *const Decorations, from: usize, to: usize) Iterator {
        return .{ .sets = d.sets.items, .from = from, .to = to };
    }

    pub const Iterator = struct {
        sets: []const Set,
        from: usize,
        to: usize,
        set: usize = 0,
        i: ?usize = null,

        pub fn next(it: *Iterator) ?*const Item {
            while (it.set < it.sets.len) {
                const s = &it.sets[it.set];
                // The first that may reach `from`: none starts further back
                // than the longest.
                var i = it.i orelse firstFrom(s.items, it.from -| s.max_len);
                while (i < s.items.len and s.items[i].start <= it.to) : (i += 1) {
                    if (s.items[i].end < it.from) continue;
                    it.i = i + 1;
                    return &s.items[i];
                }
                it.set += 1;
                it.i = null;
            }
            return null;
        }
    };
};

/// `at`, or the start of the character it is inside.
fn boundary(b: *const Buffer, at: usize) usize {
    var i = at;
    while (i > 0 and at - i < 3 and i < b.len() and b.text.byteAt(i) & 0xC0 == 0x80) i -= 1;
    return i;
}

/// The first of `items` (sorted) starting at or after `pos`.
fn firstFrom(items: []const Item, pos: usize) usize {
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].start < pos) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// `text` as valid UTF-8 in `arena`, at most `max` bytes (cut at a
/// character): bytes that aren't UTF-8 as U+FFFD, control characters
/// (line breaks, tabs) as spaces: drawn and spoken on one line.
pub fn clean(arena: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, @min(text.len, max));
    var i: usize = 0;
    while (i < text.len) {
        const dc = zui.text.utf8.decode(text[i..]);
        i += dc.len;
        // Bidi embeddings, overrides and isolates out too: another's
        // text can't reorder what's drawn around it.
        const bidi = (dc.cp >= 0x202a and dc.cp <= 0x202e) or (dc.cp >= 0x2066 and dc.cp <= 0x2069);
        const cp: u21 = if (dc.cp < 0x20 or dc.cp == 0x7f or (dc.cp >= 0x80 and dc.cp < 0xa0) or bidi) ' ' else dc.cp;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch 3; // a surrogate: never decoded
        if (out.items.len + n > max) break;
        try out.appendSlice(arena, buf[0..n]);
    }
    return out.items;
}

const testing = std.testing;

fn starts(d: *const Decorations, from: usize, to: usize, out: []usize) []usize {
    var it = d.in(from, to);
    var n: usize = 0;
    while (it.next()) |item| : (n += 1) out[n] = item.start;
    return out[0..n];
}

fn only(d: *const Decorations, source: []const u8) []const Item {
    for (d.sets.items) |s| if (std.mem.eql(u8, s.source, source)) return s.items;
    return &.{};
}

test "set sorts by start; a second set for a source replaces it, other sources are kept" {
    var b = try Buffer.init(testing.allocator, 0, "0123456789");
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    try d.set(&b, "lint", &.{ .{ .from = 6, .to = 8 }, .{ .from = 1, .to = 2, .tone = .@"error", .message = "bad" } });
    try d.set(&b, "agent", &.{.{ .from = 3, .to = 4, .tone = .highlight }});
    const lint = only(&d, "lint");
    try testing.expectEqual(2, lint.len);
    try testing.expectEqual(1, lint[0].start);
    try testing.expectEqualStrings("bad", lint[0].message);
    try testing.expectEqual(6, lint[1].start);
    try d.set(&b, "lint", &.{.{ .from = 9, .to = 9 }});
    try testing.expectEqual(1, only(&d, "lint").len);
    try testing.expectEqual(9, only(&d, "lint")[0].start);
    try testing.expectEqual(1, only(&d, "agent").len);
    d.clear("lint");
    try testing.expectEqual(0, only(&d, "lint").len);
    try testing.expectEqual(1, only(&d, "agent").len);
    d.clear("nobody"); // nothing to clear
}

test "items follow edits: shifted by an insert before, not grown at their edges, collapsed when deleted around, moved by undo" {
    var b = try Buffer.init(testing.allocator, 0, "let x = 1;");
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    try d.set(&b, "a", &.{ .{ .from = 4, .to = 5 }, .{ .from = 8, .to = 9 } }); // "x", "1"
    try b.edit(0, &.{.{ .from = 0, .to = 0, .text = "  " }}); // before both
    try b.edit(0, &.{.{ .from = 6, .to = 6, .text = "y" }}); // at x's start
    try b.edit(0, &.{.{ .from = 8, .to = 8, .text = "z" }}); // at x's end: "  let yxz = 1;"
    try testing.expect(d.sync(&b));
    var items = only(&d, "a");
    try testing.expectEqual([2]usize{ 7, 8 }, [2]usize{ items[0].start, items[0].end });
    try testing.expectEqual([2]usize{ 12, 13 }, [2]usize{ items[1].start, items[1].end });
    try b.edit(0, &.{.{ .from = 5, .to = 10, .text = "" }}); // "  let= 1;": x deleted around
    try testing.expect(d.sync(&b));
    items = only(&d, "a");
    try testing.expectEqual([2]usize{ 5, 5 }, [2]usize{ items[0].start, items[0].end });
    try testing.expectEqual([2]usize{ 7, 8 }, [2]usize{ items[1].start, items[1].end });
    _ = try b.undo(0); // the text back: the collapsed item stays empty, the other shifts back
    try testing.expect(d.sync(&b));
    items = only(&d, "a");
    try testing.expectEqual(12, items[1].start);
    try testing.expect(items[0].start <= items[0].end);
    try testing.expect(!d.sync(&b)); // nothing since
}

test "in: overlapping items from every source, one starting far before, an empty one at a line end" {
    const text = @as([100]u8, @splat('a')) ++ "\nbcd\n";
    var b = try Buffer.init(testing.allocator, 0, text);
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    try d.set(&b, "long", &.{ .{ .from = 0, .to = 102 }, .{ .from = 1, .to = 2 } });
    try d.set(&b, "short", &.{ .{ .from = 104, .to = 104 }, .{ .from = 50, .to = 60 } });
    var buf: [8]usize = undefined;
    // Line "bcd": 101..104; the long item reaches into it, the empty one at its end.
    try testing.expectEqualSlices(usize, &.{ 0, 104 }, starts(&d, 101, 104, &buf));
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, starts(&d, 2, 2, &buf)); // touching counts
    try testing.expectEqualSlices(usize, &.{ 0, 50 }, starts(&d, 55, 55, &buf));
    try testing.expectEqualSlices(usize, &.{}, starts(&d, 106, 200, &buf));
}

test "untrusted items: ordered, clamped, cut to the limits, made valid UTF-8; too many sources refused" {
    var b = try Buffer.init(testing.allocator, 0, "abcdef");
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    // "x", then é (2 bytes) past the limit: cut between two é.
    var long: [1 + max_message + 2]u8 = undefined;
    long[0] = 'x';
    for (0..(max_message + 2) / 2) |i| @memcpy(long[1 + 2 * i ..][0..2], "é");
    try d.set(&b, "x", &.{
        .{ .from = 4, .to = 2 },
        .{ .from = 5, .to = 99 },
        .{ .from = std.math.maxInt(usize), .to = std.math.maxInt(usize) },
        .{ .from = 0, .to = 1, .message = "a\xffb\nc", .hint = "\x00h" },
        .{ .from = 1, .to = 1, .message = &long },
    });
    const items = only(&d, "x");
    try testing.expectEqual(5, items.len);
    try testing.expectEqualStrings("a\u{FFFD}b c", items[0].message);
    try testing.expectEqualStrings(" h", items[0].hint);
    try testing.expect(items[1].message.len <= max_message);
    try testing.expect(std.unicode.utf8ValidateSlice(items[1].message));
    try testing.expect(items[1].message.len > max_message - 2);
    try testing.expectEqual([2]usize{ 2, 4 }, [2]usize{ items[2].start, items[2].end });
    try testing.expectEqual([2]usize{ 5, 6 }, [2]usize{ items[3].start, items[3].end });
    try testing.expectEqual([2]usize{ 6, 6 }, [2]usize{ items[4].start, items[4].end });

    const many = try testing.allocator.alloc(Input, max_items + 1);
    defer testing.allocator.free(many);
    @memset(many, .{ .from = 0, .to = 1 });
    try d.set(&b, "x", many);
    try testing.expectEqual(max_items, only(&d, "x").len);

    var name: [8]u8 = undefined;
    for (1..max_sources) |i| try d.set(&b, try std.fmt.bufPrint(&name, "s{d}", .{i}), &.{.{ .from = 0, .to = 0 }});
    try testing.expectError(error.TooManySources, d.set(&b, "one more", &.{.{ .from = 0, .to = 0 }}));
    try d.set(&b, "x", &.{.{ .from = 1, .to = 1 }}); // a source that has a set is still replaced
    try d.set(&b, "s1", &.{}); // an empty list clears: room for another
    try d.set(&b, "one more", &.{.{ .from = 0, .to = 0 }});
}

fn setOnce(gpa: std.mem.Allocator, b: *const Buffer) !void {
    var d: Decorations = .init(gpa);
    defer d.deinit();
    try d.set(b, "a", &.{ .{ .from = 0, .to = 2, .message = "m" }, .{ .from = 1, .to = 1, .hint = "h" } });
    try d.set(b, "b", &.{.{ .from = 3, .to = 1 }});
    try d.set(b, "a", &.{.{ .from = 0, .to = 1, .message = "again" }});
    if (only(&d, "a").len != 1 or only(&d, "b").len != 1) return error.TestUnexpectedResult;
}

test "out of memory anywhere in set: an error, nothing leaked" {
    var b = try Buffer.init(testing.allocator, 0, "abcd");
    defer b.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, setOnce, .{&b});
}

test "#2 review: items with the same start stay sorted through typing at it" {
    var b = try Buffer.init(testing.allocator, 0, "0123456789");
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    try d.set(&b, "a", &.{ .{ .from = 5, .to = 8 }, .{ .from = 5, .to = 5, .hint = "x" } });
    try b.edit(0, &.{.{ .from = 5, .to = 5, .text = "y" }});
    _ = d.sync(&b);
    var buf: [4]usize = undefined;
    try testing.expectEqualSlices(usize, &.{5}, starts(&d, 5, 5, &buf));
    try testing.expectEqualSlices(usize, &.{ 5, 6 }, starts(&d, 5, 6, &buf));
}

test "#2 review: ends inside a character are moved back to its start" {
    var b = try Buffer.init(testing.allocator, 0, "a\u{e9};\u{1F600}");
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    try d.set(&b, "a", &.{ .{ .from = 2, .to = 6 }, .{ .from = 7, .to = 7 } });
    const items = only(&d, "a");
    try testing.expectEqual([2]usize{ 1, 4 }, [2]usize{ items[0].start, items[0].end });
    try testing.expectEqual([2]usize{ 4, 4 }, [2]usize{ items[1].start, items[1].end });
}

test "#2 review: a set that would take too long to move through many edits is dropped" {
    var b = try Buffer.init(testing.allocator, 0, "0123456789");
    defer b.deinit();
    var d: Decorations = .init(testing.allocator);
    defer d.deinit();
    d.work_limit = 10;
    try d.set(&b, "big", &.{ .{ .from = 1, .to = 2 }, .{ .from = 3, .to = 4 }, .{ .from = 5, .to = 6 } });
    try d.set(&b, "small", &.{.{ .from = 1, .to = 2 }});
    for (0..4) |_| try b.edit(0, &.{.{ .from = 0, .to = 0, .text = "x" }});
    try testing.expect(d.sync(&b));
    try testing.expectEqual(0, only(&d, "big").len); // 3 items × 4 edits > 10
    try testing.expectEqual(1, only(&d, "small").len); // 4 ≤ 10
}
