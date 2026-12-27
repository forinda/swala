// SPDX-License-Identifier: MIT

//! A snippet being filled in (#558): one author's tab stops after
//! `expand_snippet` put a snippet in at each selection. Each stop's
//! ranges (every instance, every mirror) are a pair of anchors, so they
//! follow edits by anyone; the stop shown has all its ranges selected, so
//! typing goes into each at once (the editor's multi-cursor typing). Tab
//! (`next_tab_stop`) goes on by number, `$0` last, which ends it;
//! Shift+Tab back. It also ends at `end_snippet`, an undo or redo, or a
//! selection leaving the snippet's extent.
//!
//! Anchors: the stop shown grows at both ends (start biased left, end
//! right); the others don't grow into it (all right after it, all left
//! before it), so typing at the end of `${1:a}${2:b}`'s first stop
//! doesn't grow the second. Stops nested in one whose text changed are
//! dropped when Tab leaves it, as VS Code does.

const std = @import("std");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const snippet = @import("snippet.zig");

const Range = struct { number: u16, parent: ?u16, from: Buffer.Anchor, to: Buffer.Anchor };

pub const Session = struct {
    ranges: std.ArrayList(Range) = .empty,
    /// The stop numbers in Tab's order: ascending, `$0` last.
    order: std.ArrayList(u16) = .empty,
    /// Where in `order` it is.
    at: usize = 0,
    /// The snippets' whole extent (left and right biased).
    start: Buffer.Anchor,
    end: Buffer.Anchor,
    /// The shown stop's text in every instance when it was shown,
    /// hashed (`textsOf`; nested stops dropped when it changed).
    shown_texts: u64 = 0,

    fn deinit(se: *Session, gpa: std.mem.Allocator, b: *Buffer) void {
        for (se.ranges.items) |r| {
            b.removeAnchor(r.from);
            b.removeAnchor(r.to);
        }
        b.removeAnchor(se.start);
        b.removeAnchor(se.end);
        se.ranges.deinit(gpa);
        se.order.deinit(gpa);
    }

    /// Where it is: the stop shown, 1-based, of how many (the end, `$0`,
    /// not counted: reaching it ends the session).
    pub fn place(se: *const Session) struct { stop: usize, of: usize } {
        return .{ .stop = se.at + 1, .of = se.order.items.len - 1 };
    }
};

/// What `insert` is given: the instances' variables and how many bytes
/// before each selection it takes in too (a completion's typed prefix);
/// `extra` edits (a completion's imports) made in the same undo step.
pub const Options = struct { vars: snippet.Vars = .{}, back: usize = 0, extra: []const Buffer.Edit = &.{} };

/// How far back `insert` looks for a line's start, for its indentation.
pub const max_indent_scan = 4096;
/// Most bytes of indentation copied after a snippet's line breaks.
pub const max_indent = 256;

/// Ends `author`'s session, if any.
pub fn end(e: *Editor, author: Buffer.Author) void {
    var kv = e.snippet_sessions.fetchRemove(author) orelse return;
    kv.value.deinit(e.gpa, &e.buffer);
}

/// `author`'s session, if one is on.
pub fn of(e: *const Editor, author: Buffer.Author) ?*const Session {
    return e.snippet_sessions.getPtr(author);
}

/// Puts `p` in at each of `author`'s selections (each its own instance:
/// the selection its `TM_SELECTED_TEXT`, its line's indentation after
/// each line break), one undo step, and starts a session at its first
/// stop; a snippet with `$0` alone, or with more ranges than
/// `Editor.max_selections`, starts none (the caret at `$0`).
pub fn insert(e: *Editor, author: Buffer.Author, p: snippet.Parsed, o: Options) Editor.Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    const r = &b.text;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    // Others' edits may have brought selections together: one instance
    // each, as typing (#568 review).
    s.normalize(b);
    const n = s.list.items.len;
    // Each instance: its edit and its stops, relative to its text.
    const Instance = struct { edit: Buffer.Edit, stops: []const snippet.Stop };
    const inst = try a.alloc(Instance, n);
    var selected: usize = 0;
    var last_to: usize = 0;
    // What all instances write together, at most.
    var budget: snippet.Budget = .{ .bytes = @min(e.transform_limit, snippet.max_output * @max(1, n)), .steps = snippet.max_steps * 4 };
    for (inst, 0..) |*in, i| {
        var from, const to = s.range(b, i);
        from = @max(from -| o.back, last_to); // never into the one before
        // Not inside a character (an agent's `back`).
        while (from > last_to and from < b.len() and r.byteAt(from) & 0xC0 == 0x80) from -= 1;
        last_to = to;
        selected += to - from;
        if (selected > e.transform_limit) return error.TooLarge;
        var vars = o.vars;
        vars.selected = try r.dupe(a, from, to);
        vars.line = r.lineOf(from);
        // The line's indentation, looked for a bounded way back.
        var line_start = from;
        while (line_start > 0 and from - line_start < max_indent_scan and r.byteAt(line_start - 1) != '\n') line_start -= 1;
        var ind = line_start;
        while (ind < from and ind - line_start < max_indent and (r.byteAt(ind) == ' ' or r.byteAt(ind) == '\t')) ind += 1;
        const indent = if (line_start == 0 or r.byteAt(line_start - 1) == '\n') try r.dupe(a, line_start, ind) else "";
        const x = snippet.expand(a, p, vars, indent, &budget) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
        };
        in.* = .{ .edit = .{ .from = from, .to = to, .text = x.text }, .stops = x.stops };
    }
    // The extra edits (a completion's imports) with them, one undo step;
    // any out of the text, or overlapping an instance: none of them.
    var extra = o.extra;
    for (extra) |x| if (x.from > x.to or x.to > b.len()) {
        extra = &.{};
        break;
    };
    for (extra) |x| for (inst) |in| {
        if (x.from < in.edit.to and in.edit.from < x.to or (x.from == x.to and x.from > in.edit.from and x.from < in.edit.to)) extra = &.{};
    };
    const Tagged = struct { edit: Buffer.Edit, inst: ?usize };
    var all: std.ArrayList(Tagged) = .empty;
    for (inst, 0..) |in, i| try all.append(a, .{ .edit = in.edit, .inst = i });
    for (extra) |x| try all.append(a, .{ .edit = x, .inst = null });
    std.mem.sort(Tagged, all.items, {}, struct {
        fn lt(_: void, x: Tagged, y: Tagged) bool {
            return x.edit.from < y.edit.from or (x.edit.from == y.edit.from and x.inst == null and y.inst != null);
        }
    }.lt);
    for (all.items[1..], 0..) |t, k| if (t.edit.from < all.items[k].edit.to) {
        if (extra.len == 0) return error.InvalidEdit;
        return insert(e, author, p, .{ .vars = o.vars, .back = o.back });
    };
    const edits = try a.alloc(Buffer.Edit, all.items.len);
    // Each instance's stops, at their places in the text after the edit.
    var stops: std.ArrayList(snippet.Stop) = .empty;
    var shift: isize = 0;
    var first_from: usize = 0;
    var end_at: usize = 0;
    var seen_first = false;
    for (all.items, edits) |t, *ed| {
        ed.* = t.edit;
        const base: usize = @intCast(@as(isize, @intCast(t.edit.from)) + shift);
        if (t.inst) |i| {
            if (!seen_first) first_from = base;
            seen_first = true;
            end_at = base + t.edit.text.len;
            for (inst[i].stops) |st| try stops.append(a, .{ .number = st.number, .from = base + st.from, .to = base + st.to, .parent = st.parent });
        }
        shift += @as(isize, @intCast(t.edit.text.len)) - @as(isize, @intCast(t.edit.to - t.edit.from));
    }
    // The session on until this one is sure to go in (#568 review: one
    // refused keeps it).
    end(e, author);
    try b.edit(author, edits);
    // Only `$0`, or too many ranges: no session; the caret(s) at `$0`.
    var numbers: std.ArrayList(u16) = .empty;
    for (stops.items) |st| if (std.mem.indexOfScalar(u16, numbers.items, st.number) == null) try numbers.append(a, st.number);
    if (numbers.items.len <= 1 or stops.items.len > Editor.max_selections) {
        try selectNumber(a, s, b, stops.items, 0);
        return;
    }
    var se: Session = .{ .start = try b.addAnchor(first_from, .left), .end = undefined };
    se.end = b.addAnchor(end_at, .right) catch |err| {
        b.removeAnchor(se.start);
        return err;
    };
    // Its anchors let go on failure until the map holds it.
    var held = false;
    errdefer if (!held) se.deinit(e.gpa, b);
    std.mem.sort(u16, numbers.items, {}, struct {
        fn lt(_: void, x: u16, y: u16) bool {
            return (if (x == 0) std.math.maxInt(u32) else @as(u32, x)) < (if (y == 0) std.math.maxInt(u32) else @as(u32, y));
        }
    }.lt);
    try se.order.appendSlice(e.gpa, numbers.items);
    try se.ranges.ensureTotalCapacity(e.gpa, stops.items.len);
    for (stops.items) |st| {
        const fa = try b.addAnchor(st.from, .right);
        const ta = b.addAnchor(st.to, .right) catch |err| {
            b.removeAnchor(fa);
            return err;
        };
        se.ranges.appendAssumeCapacity(.{ .number = st.number, .parent = st.parent, .from = fa, .to = ta });
    }
    try e.snippet_sessions.put(e.gpa, author, se);
    held = true;
    show(e, author, 0) catch |err| {
        end(e, author);
        return err;
    };
}

/// The selections set to every range of stop `number` in `stops`.
fn selectNumber(a: std.mem.Allocator, s: anytype, b: *Buffer, stops: []const snippet.Stop, number: u16) !void {
    var sel: std.ArrayList([2]usize) = .empty;
    for (stops) |st| if (st.number == number) try sel.append(a, .{ st.from, st.to });
    sortRanges(sel.items);
    if (sel.items.len > 0) try s.setAll(b, sel.items);
}

fn sortRanges(rs: [][2]usize) void {
    std.mem.sort([2]usize, rs, {}, struct {
        fn lt(_: void, x: [2]usize, y: [2]usize) bool {
            return x[0] < y[0];
        }
    }.lt);
}

/// Stop `order[at]` shown: its ranges selected, anchors biased so only
/// it grows.
fn show(e: *Editor, author: Buffer.Author, at: usize) Editor.Error!void {
    const se = e.snippet_sessions.getPtr(author).?;
    const b = &e.buffer;
    se.at = at;
    const number = se.order.items[at];
    // Its ranges grow at both ends, and so do those of the stops it's
    // nested in; the others don't grow into them (#558 review).
    var sel: std.ArrayList([2]usize) = .empty;
    defer sel.deinit(e.gpa);
    for (se.ranges.items) |rg| if (rg.number == number) try sel.append(e.gpa, spanOf(b, rg));
    sortRanges(sel.items);
    // The stops it's nested in, by number.
    var outer: std.ArrayList(u16) = .empty;
    defer outer.deinit(e.gpa);
    var grew = true;
    var depth: usize = 0;
    for (se.ranges.items) |rg| if (rg.number == number) if (rg.parent) |pn| if (std.mem.indexOfScalar(u16, outer.items, pn) == null) try outer.append(e.gpa, pn);
    while (grew and depth < snippet.max_depth) : (depth += 1) {
        grew = false;
        for (se.ranges.items) |rg| if (std.mem.indexOfScalar(u16, outer.items, rg.number) != null) if (rg.parent) |pn| if (std.mem.indexOfScalar(u16, outer.items, pn) == null) {
            try outer.append(e.gpa, pn);
            grew = true;
        };
    }
    for (se.ranges.items) |*rg| {
        const from, const to = spanOf(b, rg.*);
        var fb: Buffer.Bias = .right;
        var tb: Buffer.Bias = .left;
        if (rg.number == number or (std.mem.indexOfScalar(u16, outer.items, rg.number) != null and holds(sel.items, from, to))) {
            fb = .left;
            tb = .right;
        } else if (from == to) {
            // Empty: kept together, before what's typed at a shown
            // range's start, after what's typed at its end.
            fb = if (startsAt(sel.items, from)) .left else .right;
            tb = fb;
        }
        try rebias(b, &rg.from, from, fb);
        try rebias(b, &rg.to, to, tb);
    }
    sortRanges(sel.items);
    se.shown_texts = textsOf(se, b, number);
    const s = try e.selectionsOf(author);
    if (sel.items.len > 0) try s.setAll(b, sel.items);
    // `$0` reached: done.
    if (number == 0) end(e, author);
}

/// A range's bytes now. Its ends' biases differ, so an edit by anyone
/// can leave its start past its end: read as empty there (#558 review).
fn spanOf(b: *const Buffer, rg: Range) [2]usize {
    const from = b.offset(rg.from);
    return .{ from, @max(from, b.offset(rg.to)) };
}

/// Whether a range of `shown` (sorted) lies within `from`..`to`.
fn holds(shown: []const [2]usize, from: usize, to: usize) bool {
    const i = std.sort.lowerBound([2]usize, shown, from, struct {
        fn order(at: usize, r: [2]usize) std.math.Order {
            return std.math.order(at, r[0]);
        }
    }.order);
    return i < shown.len and shown[i][1] <= to;
}

/// Whether a range of `shown` (sorted) starts at `at`, and isn't empty
/// there (an empty one is typed into at both ends alike).
fn startsAt(shown: []const [2]usize, at: usize) bool {
    const i = std.sort.lowerBound([2]usize, shown, at, struct {
        fn order(x: usize, r: [2]usize) std.math.Order {
            return std.math.order(x, r[0]);
        }
    }.order);
    return i < shown.len and shown[i][0] == at and shown[i][1] > at;
}

fn rebias(b: *Buffer, anchor: *Buffer.Anchor, at: usize, bias: Buffer.Bias) error{OutOfMemory}!void {
    const fresh = try b.addAnchor(at, bias);
    b.removeAnchor(anchor.*);
    anchor.* = fresh;
}

/// Tab: the next stop (`forward`) or the one before; none on: nothing.
pub fn step(e: *Editor, author: Buffer.Author, forward: bool) Editor.Error!void {
    const se = e.snippet_sessions.getPtr(author) orelse return;
    const b = &e.buffer;
    if (forward) {
        // Its text changed: the stops nested in it dropped.
        const number = se.order.items[se.at];
        if (changed(se, b, number)) {
            // Nested in it at any depth (#568 review), found a level a
            // pass; then dropped in one pass; `$0` kept wherever it was
            // (the end).
            var doomed: std.DynamicBitSetUnmanaged = try .initEmpty(e.gpa, snippet.max_stop_number + 1);
            defer doomed.deinit(e.gpa);
            doomed.set(number);
            var depth: usize = 0;
            var grew = true;
            while (grew and depth <= snippet.max_depth) : (depth += 1) {
                grew = false;
                for (se.ranges.items) |rg| if (rg.parent) |pn| if (doomed.isSet(pn) and rg.number != 0 and rg.number != number and !doomed.isSet(rg.number)) {
                    doomed.set(rg.number);
                    grew = true;
                };
            }
            var kept: usize = 0;
            for (se.ranges.items) |rg| {
                const inside = if (rg.parent) |pn| doomed.isSet(pn) else false;
                if (inside and rg.number != 0 and rg.number != number) {
                    b.removeAnchor(rg.from);
                    b.removeAnchor(rg.to);
                } else {
                    se.ranges.items[kept] = rg;
                    kept += 1;
                }
            }
            se.ranges.shrinkRetainingCapacity(kept);
            var seen: std.DynamicBitSetUnmanaged = try .initEmpty(e.gpa, snippet.max_stop_number + 1);
            defer seen.deinit(e.gpa);
            for (se.ranges.items) |rg| seen.set(rg.number);
            const shown_at = se.at;
            var k: usize = 0;
            for (se.order.items, 0..) |num, idx| if (seen.isSet(num)) {
                se.order.items[k] = num;
                k += 1;
            } else if (idx < shown_at) {
                se.at -= 1;
            };
            se.order.shrinkRetainingCapacity(k);
        }
        return show(e, author, @min(se.at + 1, se.order.items.len - 1));
    }
    return show(e, author, se.at -| 1);
}

fn changed(se: *const Session, b: *const Buffer, number: u16) bool {
    return textsOf(se, b, number) != se.shown_texts;
}

/// Every range of stop `number`, each its length and bytes, hashed: an
/// edit in any instance shows (#568 review).
fn textsOf(se: *const Session, b: *const Buffer, number: u16) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (se.ranges.items) |rg| if (rg.number == number) {
        const from, const to = spanOf(b, rg);
        h.update(std.mem.asBytes(&(to - from)));
        var at = from;
        while (at < to) {
            const leaf, const start = b.text.leafAt(at);
            const piece = leaf[at - start .. @min(leaf.len, to - start)];
            if (piece.len == 0) break;
            h.update(piece);
            at += piece.len;
        }
    };
    return h.final();
}

/// After any other command: an undo or redo ends it, as does a
/// selection of `author` outside its extent.
pub fn check(e: *Editor, author: Buffer.Author, command: Editor.Command) void {
    const se = e.snippet_sessions.getPtr(author) orelse return;
    switch (command) {
        .expand_snippet, .next_tab_stop, .previous_tab_stop => return,
        .undo, .redo => return end(e, author),
        else => {},
    }
    const b = &e.buffer;
    const from = b.offset(se.start);
    const to = b.offset(se.end);
    const s = e.selections.getPtr(author) orelse return;
    for (0..s.list.items.len) |i| {
        const x, const y = s.range(b, i);
        if (x < from or y > to) return end(e, author);
    }
}

/// Every session's anchors let go (the editor's `deinit`).
pub fn deinitAll(e: *Editor) void {
    var it = e.snippet_sessions.valueIterator();
    while (it.next()) |se| se.deinit(e.gpa, &e.buffer);
    e.snippet_sessions.deinit(e.gpa);
}

const testing = std.testing;
const me = Buffer.local;

fn expectText(e: *Editor, want: []const u8) !void {
    const got = try e.text(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

fn expectSelected(e: *Editor, want: []const []const u8) !void {
    const s = try e.selectionsOf(me);
    try testing.expectEqual(want.len, s.list.items.len);
    for (want, 0..) |w, i| {
        const from, const to = s.range(&e.buffer, i);
        const got = try e.buffer.text.dupe(testing.allocator, from, to);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(w, got);
    }
}

test "snippet session (#558): Tab by number, $0 last ends it; Shift+Tab back; typing in a stop types in its mirrors; one undo step each" {
    var e = try Editor.init(testing.allocator, "x\n");
    defer e.deinit();
    try e.run(me, .{ .select = .{ .tail = 1, .head = 1 } });
    try e.run(me, .{ .expand_snippet = .{ .body = "for (${1:i} = ${2:0}; $1 < n) {$0}" } });
    try expectText(&e, "xfor (i = 0; i < n) {}\n");
    try expectSelected(&e, &.{ "i", "i" });
    try e.run(me, .{ .insert = .{ .text = "jj" } });
    try expectText(&e, "xfor (jj = 0; jj < n) {}\n");
    try e.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&e, &.{"0"});
    try e.run(me, .{ .previous_tab_stop = .{} });
    try expectSelected(&e, &.{ "jj", "jj" });
    try e.run(me, .{ .next_tab_stop = .{} });
    try e.run(me, .{ .next_tab_stop = .{} });
    try testing.expect(of(&e, me) == null); // $0: done
    const s = try e.selectionsOf(me);
    try testing.expectEqual(23, s.caret(&e.buffer, 0));
    // Undo: the typing, then the snippet.
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "xfor (i = 0; i < n) {}\n");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "x\n");
}

test "snippet session (#558): three carets three instances, Tab selecting stop N in each; adjacent stops don't grow into each other" {
    var e = try Editor.init(testing.allocator, "a\nb\nc\n");
    defer e.deinit();
    try e.run(me, .{ .select = .{ .tail = 1, .head = 1 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 3 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 5 } });
    try e.run(me, .{ .expand_snippet = .{ .body = "${1:p}${2:q}" } });
    try expectText(&e, "apq\nbpq\ncpq\n");
    try expectSelected(&e, &.{ "p", "p", "p" });
    try e.run(me, .{ .move = .{ .motion = .right } }); // collapse to the stop's end
    try e.run(me, .{ .insert = .{ .text = "!" } });
    try expectText(&e, "ap!q\nbp!q\ncp!q\n");
    try e.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&e, &.{ "q", "q", "q" });
}

test "snippet session (#558): a stop's text changed drops those nested in it; the caret leaving ends it; end_snippet ends it; an edit by someone else before it moves it along" {
    var e = try Editor.init(testing.allocator, "\n");
    defer e.deinit();
    try e.run(me, .{ .expand_snippet = .{ .body = "f(${1:a ${2:b}}, ${3:c})" } });
    try e.run(me, .{ .insert = .{ .text = "z" } });
    try e.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&e, &.{"c"}); // 2 gone with 1's text
    // Someone else types before it: the stops move.
    try e.buffer.edit(7, &.{.{ .from = 0, .to = 0, .text = ">>" }});
    try e.run(me, .{ .previous_tab_stop = .{} });
    try expectSelected(&e, &.{"z"});
    try e.run(me, .{ .end_snippet = .{} });
    try testing.expect(of(&e, me) == null);
    try e.run(me, .{ .expand_snippet = .{ .body = "${1:x} $2" } });
    try testing.expect(of(&e, me) != null);
    try e.run(me, .{ .select = .{ .tail = 0, .head = 0 } }); // outside
    try testing.expect(of(&e, me) == null);
}

test "snippet session (#558): only $0 starts none; a body that doesn't parse changes nothing; variables and the line's indentation" {
    var e = try Editor.init(testing.allocator, "  sel\n");
    defer e.deinit();
    try e.run(me, .{ .select = .{ .tail = 2, .head = 5 } });
    try e.run(me, .{ .expand_snippet = .{ .body = "[$TM_SELECTED_TEXT]\n$TM_FILENAME_BASE $0", .file_name = "m.zig" } });
    try expectText(&e, "  [sel]\n  m \n");
    try testing.expect(of(&e, me) == null);
    try testing.expectEqual(12, (try e.selectionsOf(me)).caret(&e.buffer, 0));
    try testing.expectError(error.InvalidSnippet, e.run(me, .{ .expand_snippet = .{ .body = "${1:x" } }));
    try expectText(&e, "  [sel]\n  m \n");
}

test "snippet session (#558): JSON from an agent" {
    var e = try Editor.init(testing.allocator, "");
    defer e.deinit();
    try e.runJson(me, "{\"expand_snippet\": {\"body\": \"a${1:b}c\"}}");
    try expectText(&e, "abc");
    try expectSelected(&e, &.{"b"});
}

test "snippet session (#558): out of memory anywhere leaks nothing and leaves no half session" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn one(gpa: std.mem.Allocator) !void {
            var e = try Editor.init(gpa, "a\nb\n");
            defer e.deinit();
            try e.run(me, .{ .add_cursor_at = .{ .at = 2 } });
            try e.run(me, .{ .expand_snippet = .{ .body = "f(${1:x}, ${2:y $1})$0" } });
            try e.run(me, .{ .insert = .{ .text = "zz" } });
            try e.run(me, .{ .next_tab_stop = .{} });
            try e.run(me, .{ .previous_tab_stop = .{} });
            try e.run(me, .{ .end_snippet = .{} });
        }
    }.one, .{});
}

test "snippet session (#558 review): adjacent stops in a second instance don't take in what's typed; a parent grows with its child at its edge" {
    var e = try Editor.init(testing.allocator, "\n\n");
    defer e.deinit();
    try e.run(me, .{ .add_cursor_at = .{ .at = 1 } });
    try e.run(me, .{ .expand_snippet = .{ .body = "${2:x}$1" } });
    try e.run(me, .{ .insert = .{ .text = "ab" } });
    try expectText(&e, "xab\nxab\n");
    try e.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&e, &.{ "x", "x" });
    // A child at its parent's end: typed into, the parent holds it.
    var f = try Editor.init(testing.allocator, "");
    defer f.deinit();
    try f.run(me, .{ .expand_snippet = .{ .body = "${1:a $2}|$3" } });
    try f.run(me, .{ .next_tab_stop = .{} });
    try f.run(me, .{ .insert = .{ .text = "x" } });
    try f.run(me, .{ .previous_tab_stop = .{} });
    try expectSelected(&f, &.{"a x"});
    // At its start too.
    var g = try Editor.init(testing.allocator, "");
    defer g.deinit();
    try g.run(me, .{ .expand_snippet = .{ .body = "${1:$2 b}|$3" } });
    try g.run(me, .{ .next_tab_stop = .{} });
    try g.run(me, .{ .insert = .{ .text = "x" } });
    try g.run(me, .{ .previous_tab_stop = .{} });
    try expectSelected(&g, &.{"x b"});
}

test "snippet session (#558 review): $0 nested in a stop changed stays the end; a snippet shorter than the selections it replaces; back stops at a character's start; extra edits out of the text left out; any time" {
    var e = try Editor.init(testing.allocator, "");
    defer e.deinit();
    try e.run(me, .{ .expand_snippet = .{ .body = "${1:a $0} ${2:b}" } });
    try e.run(me, .{ .insert = .{ .text = "z" } });
    try e.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&e, &.{"b"});
    try e.run(me, .{ .next_tab_stop = .{} });
    try testing.expect(of(&e, me) == null);
    // Two selections of 6 bytes, each replaced by 2.
    var f = try Editor.init(testing.allocator, "longer\nlonger\n");
    defer f.deinit();
    try f.run(me, .{ .select = .{ .tail = 0, .head = 14 } });
    try f.run(me, .{ .select_matches = .{ .pattern = "longer" } });
    try f.run(me, .{ .expand_snippet = .{ .body = "<${1:x}>" } });
    try expectText(&f, "<x>\n<x>\n");
    try expectSelected(&f, &.{ "x", "x" });
    var g = try Editor.init(testing.allocator, "é");
    defer g.deinit();
    try g.run(me, .{ .select = .{ .tail = 2, .head = 2 } });
    try g.run(me, .{ .expand_snippet = .{ .body = "x", .back = 1, .extra = &.{.{ .from = 9, .to = 3, .text = "!" }}, .now_s = std.math.maxInt(i64) } });
    try expectText(&g, "x");
}

test "snippet session (#558 review): a stop whose ends cross after another author's edits reads as empty" {
    var e = try Editor.init(testing.allocator, "");
    defer e.deinit();
    try e.run(me, .{ .expand_snippet = .{ .body = "${1:a}-${2:bc}-${3:d}" } });
    // Another author deletes stop 2's text, then types where it was.
    const other: Buffer.Author = me + 1;
    try e.run(other, .{ .select = .{ .tail = 2, .head = 4 } });
    try e.run(other, .{ .insert = .{ .text = "" } });
    try e.run(other, .{ .insert = .{ .text = "xy" } });
    try e.run(me, .{ .next_tab_stop = .{} });
    try e.run(me, .{ .next_tab_stop = .{} });
    try e.run(me, .{ .previous_tab_stop = .{} });
    try expectText(&e, "a-xy-d");
}

test "snippet session (#568 review): a stop's text changed drops the stops nested in it at any depth; a refused expansion keeps the session on" {
    var e = try Editor.init(testing.allocator, "");
    defer e.deinit();
    try e.run(me, .{ .expand_snippet = .{ .body = "${1:a${2:b${3:c}}}|${4:d}" } });
    try e.run(me, .{ .insert = .{ .text = "z" } });
    try e.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&e, &.{"d"});
    // A second snippet refused (too large): Tab still walks the first.
    var f = try Editor.init(testing.allocator, "");
    defer f.deinit();
    try f.run(me, .{ .expand_snippet = .{ .body = "${1:x}-${2:y}" } });
    const big = try testing.allocator.alloc(u8, snippet.max_output + 1);
    defer testing.allocator.free(big);
    @memset(big, 'q');
    try testing.expectError(error.TooLarge, f.run(me, .{ .expand_snippet = .{ .body = "$CLIPBOARD", .clipboard = big } }));
    try f.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&f, &.{"y"});
}

test "snippet session (#568 review): cursors another author brought together expand once; a parent changed in a later instance drops its children there too" {
    const other: Buffer.Author = me + 1;
    var e = try Editor.init(testing.allocator, "ab");
    defer e.deinit();
    try e.run(me, .{ .select = .{ .tail = 0, .head = 0 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 2 } });
    try e.run(other, .{ .select = .{ .tail = 0, .head = 2 } });
    try e.run(other, .{ .insert = .{ .text = "" } });
    try e.run(me, .{ .expand_snippet = .{ .body = "x" } });
    try expectText(&e, "x");

    var f = try Editor.init(testing.allocator, "\n");
    defer f.deinit();
    try f.run(me, .{ .select = .{ .tail = 0, .head = 0 } });
    try f.run(me, .{ .add_cursor_at = .{ .at = 1 } });
    try f.run(me, .{ .expand_snippet = .{ .body = "${1:a${2:b}}|${3:c}" } });
    try expectText(&f, "ab|c\nab|c");
    try f.run(other, .{ .select = .{ .tail = 5, .head = 7 } });
    try f.run(other, .{ .insert = .{ .text = "z" } });
    try f.run(me, .{ .next_tab_stop = .{} });
    try expectSelected(&f, &.{ "c", "c" });
}
