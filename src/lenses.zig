// SPDX-License-Identifier: MIT

//! Code lenses (#570): short labels above a line ("Run | Debug",
//! "3 references") that run a command when pressed. Each source (a
//! language server's `lsp:<language>`) replaces its own set whole, as
//! `decorations.zig`'s sources do and as LSP's `textDocument/codeLens`
//! answers (https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_codeLens),
//! and the lenses follow edits by their line's start
//! (`Buffer.followLineStart`: a line break typed before it moves it down
//! with its line). A lens holds its command as the JSON the server sent
//! (`command`, empty while it isn't resolved yet) and the lens itself
//! (`raw`, sent back by `codeLens/resolve`).
// ponytail: offsets moved by `follow`, as decorations are; anchors once
// the buffer is a CRDT (E16).

const std = @import("std");
const Buffer = @import("Buffer.zig");
const decorations = @import("decorations.zig");

const log = std.log.scoped(.lenses);

/// A lens as a source gives it: the start of its line, in the text as
/// it is at `set`.
pub const Input = struct {
    line_start: usize,
    title: []const u8,
    /// The command as JSON; empty: not resolved yet.
    command: []const u8 = "",
    /// The lens as JSON, for `codeLens/resolve`.
    raw: []const u8 = "",
};

pub const Lens = struct {
    /// The start of its line.
    at: usize,
    title: []const u8,
    command: []const u8,
    raw: []const u8,
};

/// Most lenses a source keeps.
pub const max_lenses = 10_000;
/// Most bytes of a title.
pub const max_title = 256;
/// Most bytes of a lens's command or raw JSON kept; past it the lens
/// shows but can't be run or resolved.
pub const max_json = 16 << 10;
/// Most sources at once.
pub const max_sources = 16;

pub const Error = error{ OutOfMemory, TooManySources };

/// A lens by its source's set and its place in it.
pub const Ref = struct { set: usize, index: usize };

/// Every source's lenses over one buffer.
pub const Lenses = struct {
    gpa: std.mem.Allocator,
    sets: std.ArrayList(Set) = .empty,
    /// Moved by every change to the lenses (set, clear, resolve, a
    /// sync that moved any): what views cache by.
    gen: u64 = 0,
    /// Moved when a set is given, cleared or dropped (not by `sync` or
    /// `resolve`): which lines hold lenses changes only with it or an
    /// edit adding or removing a line break.
    sets_gen: u64 = 0,
    /// Most `follow`s one `sync` makes for a set: past it the set is
    /// dropped for its source to send again (as decorations).
    work_limit: usize = 1 << 24,
    /// The view's cache of which lines hold lenses (`view/code_lens.zig`'s
    /// `rows`), kept here so each editor has its own: a view's
    /// `Geometry.lens_lines` points into it, valid while this lives.
    rows: std.ArrayList(u32) = .empty,
    /// `sets_gen` and the op count `rows` was worked out at; null: never.
    rows_key: ?[2]u64 = null,

    const Set = struct {
        arena: std.heap.ArenaAllocator,
        source: []const u8,
        /// Sorted by `at`, then as given.
        lenses: []Lens,
        since: usize,
        /// `gen` when the set was given: a resolve for an older set is
        /// dropped.
        given: u64,
    };

    pub fn init(gpa: std.mem.Allocator) Lenses {
        return .{ .gpa = gpa };
    }

    pub fn deinit(l: *Lenses) void {
        for (l.sets.items) |*s| s.arena.deinit();
        l.sets.deinit(l.gpa);
        l.rows.deinit(l.gpa);
        l.* = undefined;
    }

    /// Replaces `source`'s lenses with `items` (none clears them):
    /// line starts clamped to `b`'s text and moved to a line's start,
    /// titles cleaned (`decorations.clean`), at most `max_lenses`,
    /// sorted by line (stable). On an error nothing changes.
    pub fn set(l: *Lenses, b: *const Buffer, source: []const u8, items: []const Input) Error!void {
        if (items.len == 0) return l.clear(source);
        const found = l.find(source);
        if (found == null and l.sets.items.len >= max_sources) return error.TooManySources;
        if (found == null) try l.sets.ensureUnusedCapacity(l.gpa, 1);
        var arena: std.heap.ArenaAllocator = .init(l.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const kept = try a.alloc(Lens, @min(items.len, max_lenses));
        for (kept, items[0..kept.len]) |*k, in_| k.* = .{
            .at = b.text.lineStartAt(@min(in_.line_start, b.len())),
            .title = try decorations.clean(a, in_.title, max_title),
            .command = if (in_.command.len <= max_json) try a.dupe(u8, in_.command) else "",
            .raw = if (in_.raw.len <= max_json) try a.dupe(u8, in_.raw) else "",
        };
        std.mem.sort(Lens, kept, {}, struct {
            fn lessThan(_: void, p: Lens, q: Lens) bool {
                return p.at < q.at;
            }
        }.lessThan);
        const name = try a.dupe(u8, source); // before the arena is copied
        l.gen +%= 1;
        l.sets_gen +%= 1;
        const new: Set = .{ .arena = arena, .source = name, .lenses = kept, .since = b.log.items.len, .given = l.gen };
        if (found) |i| {
            l.sets.items[i].arena.deinit();
            l.sets.items[i] = new;
        } else l.sets.appendAssumeCapacity(new);
    }

    /// Drops `source`'s lenses.
    pub fn clear(l: *Lenses, source: []const u8) void {
        const i = l.find(source) orelse return;
        l.sets.items[i].arena.deinit();
        _ = l.sets.orderedRemove(i);
        l.gen +%= 1;
        l.sets_gen +%= 1;
    }

    fn find(l: *const Lenses, source: []const u8) ?usize {
        for (l.sets.items, 0..) |s, i| if (std.mem.eql(u8, s.source, source)) return i;
        return null;
    }

    /// The set `source` has now, as `given`: what a resolve carries back.
    pub fn givenOf(l: *const Lenses, source: []const u8) ?u64 {
        return l.sets.items[l.find(source) orelse return null].given;
    }

    /// `source`'s lenses (empty when none).
    pub fn of(l: *const Lenses, source: []const u8) []const Lens {
        return l.sets.items[l.find(source) orelse return &.{}].lenses;
    }

    /// A resolved lens's title and command, into lens `index` of
    /// `source`'s set: dropped when that set was replaced since (`given`
    /// differs) or the lens isn't there.
    pub fn resolve(l: *Lenses, source: []const u8, given: u64, index: usize, title: []const u8, command: []const u8) error{OutOfMemory}!void {
        const s = &l.sets.items[l.find(source) orelse return];
        if (s.given != given or index >= s.lenses.len) return;
        const a = s.arena.allocator();
        const lens = &s.lenses[index];
        if (title.len > 0) lens.title = try decorations.clean(a, title, max_title);
        lens.command = if (command.len <= max_json) try a.dupe(u8, command) else "";
        l.gen +%= 1;
    }

    /// Moves every set through the edits made to `b` since; true when
    /// anything moved. A lens stays on its line's start: a line break
    /// typed before its line moves it down; its line joined to the one
    /// above takes it along.
    pub fn sync(l: *Lenses, b: *const Buffer) bool {
        const now = b.log.items.len;
        var moved = false;
        var i: usize = 0;
        while (i < l.sets.items.len) {
            const s = &l.sets.items[i];
            if (s.since == now) {
                i += 1;
                continue;
            }
            if (s.lenses.len *| (now - s.since) > l.work_limit) {
                log.info("lenses from {s}: too many edits to follow; dropped until sent again", .{s.source});
                s.arena.deinit();
                _ = l.sets.orderedRemove(i);
                l.sets_gen +%= 1;
                moved = true;
                continue;
            }
            i += 1;
            for (s.lenses) |*lens| lens.at = b.text.lineStartAt(b.followLineStart(lens.at, s.since));
            s.since = now;
            if (s.lenses.len > 0) moved = true;
        }
        if (moved) l.gen +%= 1;
        return moved;
    }

    pub fn any(l: *const Lenses) bool {
        for (l.sets.items) |s| if (s.lenses.len > 0) return true;
        return false;
    }

    /// The lenses whose line starts at `line_start`, in source order then
    /// as given: one row.
    pub fn onLine(l: *const Lenses, line_start: usize, out: *std.ArrayList(Ref), gpa: std.mem.Allocator) error{OutOfMemory}!void {
        out.clearRetainingCapacity();
        for (l.sets.items, 0..) |s, si| {
            var lo: usize = 0;
            var hi: usize = s.lenses.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (s.lenses[mid].at < line_start) lo = mid + 1 else hi = mid;
            }
            while (lo < s.lenses.len and s.lenses[lo].at == line_start) : (lo += 1) try out.append(gpa, .{ .set = si, .index = lo });
        }
    }

    pub fn get(l: *const Lenses, r: Ref) Lens {
        return l.sets.items[r.set].lenses[r.index];
    }

    pub fn sourceOf(l: *const Lenses, r: Ref) []const u8 {
        return l.sets.items[r.set].source;
    }

    /// The line starts holding a lens, sorted, each once (into `out`).
    pub fn lineStarts(l: *const Lenses, out: *std.ArrayList(usize), gpa: std.mem.Allocator) error{OutOfMemory}!void {
        out.clearRetainingCapacity();
        for (l.sets.items) |s| for (s.lenses) |lens| try out.append(gpa, lens.at);
        std.mem.sort(usize, out.items, {}, std.sort.asc(usize));
        var n: usize = 0;
        for (out.items) |x| if (n == 0 or out.items[n - 1] != x) {
            out.items[n] = x;
            n += 1;
        };
        out.shrinkRetainingCapacity(n);
    }
};

const testing = std.testing;

test "set (#570): sorted by line, each at its line's start, titles cleaned, long JSON not kept, at most max_lenses, a set replaced whole" {
    var b = try Buffer.init(testing.allocator, 0, "one\ntwo\nthree\n");
    defer b.deinit();
    var l: Lenses = .init(testing.allocator);
    defer l.deinit();
    const long_buf: [max_json + 1]u8 = @splat('x');
    const long: []const u8 = &long_buf;
    try l.set(&b, "lsp:zig", &.{
        .{ .line_start = 9, .title = "Run\ttest\u{202e}", .command = "{\"command\":\"a\"}" },
        .{ .line_start = 0, .title = "3 references", .command = long, .raw = long },
    });
    const got = l.of("lsp:zig");
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(0, got[0].at);
    try testing.expectEqualStrings("", got[0].command);
    try testing.expectEqual(8, got[1].at); // line 2's start
    try testing.expectEqualStrings("Run test ", got[1].title);
    const many = try testing.allocator.alloc(Input, max_lenses + 1);
    defer testing.allocator.free(many);
    @memset(many, .{ .line_start = 4, .title = "x" });
    try l.set(&b, "lsp:zig", many);
    try testing.expectEqual(max_lenses, l.of("lsp:zig").len);
    try l.set(&b, "lsp:zig", &.{});
    try testing.expect(!l.any());
}

test "set (#570): out of memory changes nothing" {
    var b = try Buffer.init(testing.allocator, 0, "one\ntwo\n");
    defer b.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, buf: *Buffer) !void {
            var l: Lenses = .init(gpa);
            defer l.deinit();
            try l.set(buf, "a", &.{.{ .line_start = 0, .title = "old" }});
            l.set(buf, "a", &.{.{ .line_start = 4, .title = "new", .command = "{}" }}) catch |e| {
                try testing.expectEqualStrings("old", l.of("a")[0].title);
                return e;
            };
        }
    }.run, .{&b});
}

test "sync (#570): a lens follows its line: a line break typed above or at its start moves it down, typing in the line keeps it, a joined line takes it, undo brings it back" {
    var b = try Buffer.init(testing.allocator, 0, "fn a() {}\nfn b() {}\n");
    defer b.deinit();
    var l: Lenses = .init(testing.allocator);
    defer l.deinit();
    try l.set(&b, "s", &.{.{ .line_start = 10, .title = "Run" }}); // "fn b"
    try b.edit(0, &.{.{ .from = 10, .to = 10, .text = "\n" }}); // a blank line before fn b
    try testing.expect(l.sync(&b));
    try testing.expectEqual(11, l.of("s")[0].at);
    try b.edit(0, &.{.{ .from = 13, .to = 13, .text = "x" }}); // inside the line
    _ = l.sync(&b);
    try testing.expectEqual(11, l.of("s")[0].at);
    try b.edit(0, &.{.{ .from = 9, .to = 11, .text = "" }}); // its line joined to fn a's
    _ = l.sync(&b);
    try testing.expectEqual(0, l.of("s")[0].at);
    _ = try b.undo(0);
    _ = l.sync(&b);
    try testing.expect(!l.sync(&b)); // nothing since
    l.work_limit = 1;
    try b.edit(0, &.{.{ .from = 0, .to = 0, .text = "a" }});
    try b.edit(0, &.{.{ .from = 0, .to = 0, .text = "b" }});
    try testing.expect(l.sync(&b));
    try testing.expect(!l.any()); // dropped past the limit
}

test "resolve (#570): fills a lens of the set it was asked for; a set replaced since drops it" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\n");
    defer b.deinit();
    var l: Lenses = .init(testing.allocator);
    defer l.deinit();
    try l.set(&b, "s", &.{.{ .line_start = 2, .title = "…" }});
    const given = l.givenOf("s").?;
    try l.resolve("s", given, 0, "2 references", "{\"command\":\"x\"}");
    try testing.expectEqualStrings("2 references", l.of("s")[0].title);
    try testing.expectEqualStrings("{\"command\":\"x\"}", l.of("s")[0].command);
    try l.set(&b, "s", &.{.{ .line_start = 2, .title = "…" }});
    try l.resolve("s", given, 0, "old", "{}");
    try testing.expectEqualStrings("…", l.of("s")[0].title);
    try l.resolve("s", l.givenOf("s").?, 5, "past", "{}"); // no such lens
}

test "onLine and lineStarts (#570): two sources on one line, one row in source order" {
    var b = try Buffer.init(testing.allocator, 0, "a\nb\nc\n");
    defer b.deinit();
    var l: Lenses = .init(testing.allocator);
    defer l.deinit();
    try l.set(&b, "one", &.{ .{ .line_start = 2, .title = "Run" }, .{ .line_start = 2, .title = "Debug" } });
    try l.set(&b, "two", &.{ .{ .line_start = 2, .title = "2 refs" }, .{ .line_start = 4, .title = "1 ref" } });
    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(testing.allocator);
    try l.onLine(2, &refs, testing.allocator);
    try testing.expectEqual(3, refs.items.len);
    try testing.expectEqualStrings("Run", l.get(refs.items[0]).title);
    try testing.expectEqualStrings("Debug", l.get(refs.items[1]).title);
    try testing.expectEqualStrings("two", l.sourceOf(refs.items[2]));
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(testing.allocator);
    try l.lineStarts(&starts, testing.allocator);
    try testing.expectEqualSlices(usize, &.{ 2, 4 }, starts.items);
}
