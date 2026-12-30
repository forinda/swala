// SPDX-License-Identifier: MIT

//! The editor core, with no window: a buffer, each author's selections,
//! and the commands that change them. Everything that edits goes through
//! `run`: keys (once bound, #66), the command palette, tests, agents and
//! remote peers drive the same model the view draws (the Design page, "AI
//! agents and collaboration").
//!
//! A command is a name with structured arguments: a `Command` value, or
//! the same as JSON (`runJson`), `{"move": {"motion": "down", "extend":
//! true}}`, for callers outside the process (the debug server, #99).
//! Each author has their own selections, so an agent's cursors aren't the
//! user's.

const Editor = @This();
const std = @import("std");
pub const Buffer = @import("Buffer.zig");
const selection = @import("selection.zig");
const find = @import("find.zig");
const snippet = @import("snippet.zig");
const snippet_session = @import("snippet_session.zig");
const Regex = @import("regex/Regex.zig");
const text_commands = @import("text_commands.zig");
const lines = @import("lines.zig");
pub const decoration = @import("decorations.zig");
pub const conflicts = @import("conflicts.zig");
pub const Selections = selection.Selections;
pub const Motion = selection.Motion;

/// Every command, by name, with its arguments.
pub const Command = union(enum) {
    /// Move every caret; `extend` selects.
    move: struct { motion: Motion, extend: bool = false },
    /// Type `text` at every selection.
    insert: struct { text: []const u8 },
    /// Backspace, or Delete when `forward`.
    delete: struct { forward: bool = false },
    /// Add a cursor below the last caret, or above the first when `up`.
    add_cursor: struct { up: bool = false },
    /// Add a cursor at byte offset `at` (clamped): Alt+click.
    add_cursor_at: struct { at: usize },
    /// Ctrl+D (#441): with one empty selection, select the word at the
    /// caret; else add the next occurrence of the last selection's text
    /// (case-sensitive, wrapping, ones selected already skipped).
    add_next_match: struct {},
    /// Ctrl+K Ctrl+D: the last selection added moves on to the next
    /// occurrence instead.
    skip_match: struct {},
    /// Keep only the first selection.
    collapse: struct {},
    /// One selection from `tail` to `head` (byte offsets, clamped).
    select: struct { tail: usize, head: usize },
    select_all: struct {},
    undo: struct {},
    redo: struct {},
    /// Look for `query` from now on (find.zig) and select the next match
    /// from the first selection's start.
    find: struct { query: []const u8, regex: bool = false, case_sensitive: bool = false, whole_word: bool = false },
    /// Select the next match after the first selection, wrapping.
    find_next: struct {},
    /// Select the match before the first selection, wrapping.
    find_previous: struct {},
    /// One selection per match.
    select_all_matches: struct {},
    /// Replace the selected match with `with` (`$1`, `${name}`: groups;
    /// `$$`: a `$`), then select the next one.
    replace: struct { with: []const u8 },
    /// Replace every match with `with`, as one undo step.
    replace_all: struct { with: []const u8 },
    /// Replaces `source`'s decorations (decorations.zig) with `items`:
    /// underlines, highlights and hints over ranges of the text.
    decorate: struct { source: []const u8, items: []const decoration.Input },
    /// Drops `source`'s decorations.
    clear_decorations: struct { source: []const u8 },
    /// Select the next error, warning or info decoration after the first
    /// selection's start, wrapping.
    next_problem: struct {},
    /// Select the one before the first selection's start, wrapping.
    previous_problem: struct {},
    /// The caret to the next merge conflict's `<<<<<<<` line after the
    /// first selection's start, wrapping (#429, conflicts.zig).
    next_conflict: struct {},
    /// The caret to the conflict before it, wrapping.
    previous_conflict: struct {},
    /// Each merge conflict holding a caret becomes its current side (ours,
    /// HEAD's), as one undo step; none: `NoConflict`.
    accept_current: struct {},
    /// Each one holding a caret becomes its incoming side (theirs).
    accept_incoming: struct {},
    /// Each one holding a caret becomes its current side, then its incoming.
    accept_both: struct {},

    // Snippets (#558): VS Code's snippet syntax (`snippet.zig`).
    /// Put `body` in at each selection, one undo step, and fill in its
    /// tab stops (`snippet_session.zig`); `back` bytes before each
    /// selection replaced too (a completion's typed prefix). `file_name`,
    /// `clipboard`, `now_s` and `zone_min` fill its variables; `crlf` its
    /// line breaks; `extra` edits made with it (a completion's imports).
    expand_snippet: struct { body: []const u8, back: usize = 0, file_name: []const u8 = "", clipboard: ?[]const u8 = null, now_s: ?i64 = null, zone_min: i16 = 0, crlf: bool = false, extra: []const Buffer.Edit = &.{} },
    /// The snippet's next tab stop (Tab); `$0` ends it.
    next_tab_stop: struct {},
    /// Its tab stop before (Shift+Tab).
    previous_tab_stop: struct {},
    /// Stops filling in the snippet (Escape); the text stays.
    end_snippet: struct {},

    // Selection commands (#3): Kakoune's and Helix's "select, then act".
    // Each acts on all of the author's selections; one that edits is one
    // undo step. A `pattern` is a regular expression (regex/Regex.zig,
    // case-sensitive), matched inside each selection: the text before it
    // is seen (`\b`, `^`), its end is the end (`$`). Empty: the find
    // query's.

    /// Within each selection, select every non-empty match.
    select_matches: struct { pattern: []const u8 = "" },
    /// Split each selection on the matches: the pieces between them,
    /// empty ones dropped. A selection with no match stays whole.
    split_selections: struct { pattern: []const u8 = "" },
    /// A selection per line of each selection, line breaks left out.
    split_lines: struct {},
    /// Keep the selections holding a match.
    keep_matching: struct { pattern: []const u8 = "" },
    /// Drop the selections holding a match.
    drop_matching: struct { pattern: []const u8 = "" },
    /// Replace each match inside the selections with `with` (`$1`,
    /// `${name}`: groups; `$$`: a `$`). `preview`: change nothing, say
    /// what would change (`Summary.preview`).
    replace_in_selections: struct { pattern: []const u8 = "", with: []const u8 = "", preview: bool = false },
    upper_case: struct {},
    lower_case: struct {},
    /// Each word's first letter upper case, the rest lower.
    title_case: struct {},
    /// Remove whitespace at both ends of each selection.
    trim_selections: struct {},
    /// Sort the items: several selections' texts among themselves, or
    /// one selection's lines. By bytes, or `numeric` by the number each
    /// starts with (those without one last).
    sort_selections: struct { numeric: bool = false, reverse: bool = false },
    /// Keep the first of equal items: a later line is removed, a later
    /// selection emptied and dropped.
    unique_selections: struct {},
    /// The items in reverse order.
    reverse_selections: struct {},
    /// Pad with spaces so that the n-th selection of each line starts in
    /// one column.
    align_selections: struct {},
    /// Each item to the next place, the last to the first (`backward`:
    /// the other way).
    rotate_selections: struct { backward: bool = false },
    /// Replace each selection (and type at each caret) `start`, then
    /// `start + step`, ..., with zeros in front up to `width` digits.
    number_selections: struct { start: i64 = 1, step: i64 = 1, width: u8 = 0 },
    /// Each line holding a caret or selection commented out with the
    /// language's line marker at the block's smallest indentation, or
    /// uncommented when all of them already are (#557).
    toggle_line_comment: struct {},
    /// Each selection (an empty one: its line) wrapped in the language's
    /// block markers, or unwrapped when it already is (#557).
    toggle_block_comment: struct {},
};

/// `InvalidPattern`: a `find` query or a pattern that doesn't compile (or
/// none given and no find query).
/// `TooManySources`: a `decorate` from a source past `decoration.max_sources`.
/// `TooManySelections`: a command that would make more than
/// `max_selections`. `TooLarge`: a transform of more than
/// `transform_limit` bytes, or a number past an `i64`. `NothingLeft`: a
/// command that would leave no selection. `NoConflict`: an `accept_*`
/// with no merge conflict at a caret. Each changes nothing.
pub const Error = Buffer.Error || error{ Conflict, InvalidPattern, TooManySources, TooManySelections, TooLarge, NothingLeft, NoConflict, NoCommentMarker, CommentWouldBreak, InvalidSnippet };

/// Most selections a command makes.
pub const max_selections = 100_000;
/// Most bytes a transform reads (`transform_limit`'s default).
pub const max_transform_bytes = 256 << 20;
/// Most edits a replace's preview lists.
pub const max_preview = 100;

/// What a command did: how many selections before and after, and how
/// many places it changed (matches replaced, selections or lines whose
/// text changed; with `preview`, would change).
pub const Summary = struct {
    selections_before: usize,
    selections: usize,
    changed: usize = 0,
    /// A preview's first `max_preview` edits.
    preview: []const PreviewEdit = &.{},
};

/// A language's comment markers (#557): `//`, `/* */`.
pub const Comments = struct {
    line: []const u8 = "",
    block: ?[2][]const u8 = null,
};

/// An edit a preview would make: `old` (at `from`..`to`) becomes `new`.
pub const PreviewEdit = struct { from: usize, to: usize, old: []const u8, new: []const u8 };

/// Whether `cmd` is a selection command, which says what it did
/// (`Summary`, `describe`).
pub fn summarizes(cmd: Command) bool {
    return switch (cmd) {
        .select_matches, .split_selections, .split_lines, .keep_matching, .drop_matching, .replace_in_selections, .upper_case, .lower_case, .title_case, .trim_selections, .sort_selections, .unique_selections, .reverse_selections, .rotate_selections, .align_selections, .number_selections, .accept_current, .accept_incoming, .accept_both => true,
        else => false,
    };
}

/// `sum` in words, for people: "Replaced 41", "2 selections, now 30",
/// "Nothing changed".
pub fn describe(sum: Summary, cmd: Command, buf: []u8) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    const preview = cmd == .replace_in_selections and cmd.replace_in_selections.preview;
    if (sum.changed > 0) {
        const verb: []const u8 = switch (cmd) {
            .replace_in_selections => if (preview) "Would replace" else "Replaced",
            .upper_case => "Upper-cased",
            .lower_case => "Lower-cased",
            .title_case => "Title-cased",
            .trim_selections => "Trimmed",
            .sort_selections, .reverse_selections, .rotate_selections => "Moved",
            .align_selections => "Aligned",
            .number_selections => "Numbered",
            .accept_current, .accept_incoming, .accept_both => "Resolved",
            else => "Changed",
        };
        if (cmd == .unique_selections)
            out.print("Removed {d} {s}", .{ sum.changed, if (sum.changed == 1) "duplicate" else "duplicates" }) catch {}
        else
            out.print("{s} {d}", .{ verb, sum.changed }) catch {};
    }
    if (sum.selections != sum.selections_before) {
        if (sum.changed > 0) out.writeAll("; ") catch {};
        out.print("{d} {s}, now {d}", .{ sum.selections_before, if (sum.selections_before == 1) "selection" else "selections", sum.selections }) catch {};
    }
    if (out.end == 0) out.writeAll("Nothing changed") catch {};
    return out.buffered();
}

/// Why a selection command refused, in words; null for errors that
/// aren't a refusal.
pub fn refusal(err: Error) ?[]const u8 {
    return switch (err) {
        error.NothingLeft => "No selection would be left; nothing changed",
        error.TooManySelections => std.fmt.comptimePrint("Over {d} selections; nothing changed", .{max_selections}),
        error.TooLarge => "Too much text, or a number too big; nothing changed",
        error.InvalidPattern => "Not a pattern, or no find query to use",
        error.NoConflict => "No merge conflict at the caret",
        error.NoCommentMarker => "This file's language has no comment marker for that",
        error.CommentWouldBreak => "The text holds \"--\", which can't be inside an XML or HTML comment; nothing changed",
        error.InvalidSnippet => "Not a snippet body; nothing changed",
        else => null,
    };
}

gpa: std.mem.Allocator,
buffer: Buffer,
/// Each author's selections, made on first use (a cursor at the start).
selections: std.AutoHashMapUnmanaged(Buffer.Author, Selections) = .empty,
/// The last `find`'s matches (one query, shared by every author).
finder: find.Finder,
/// Most bytes a transform reads; past it, `TooLarge`.
transform_limit: usize = max_transform_bytes,
/// How many matches the last `select_all_matches` selected (its own
/// scan of the text, not the background search's list).
selected_matches: usize = 0,
/// The selection Ctrl+D added last (#441): where its author's next
/// Ctrl+D searches from, while the text is as it was then.
last_added: ?LastAdded = null,
/// A `find_next` or `find_previous` waiting for a background search to
/// reach its match (`syncFind`).
find_pending: ?struct { author: Buffer.Author, forward: bool, step: bool } = null,
/// The language's comment markers (#557), set by whoever knows its
/// language (`Files.open`); none: the comment commands refuse.
comments: Comments = .{},
/// Underlines, highlights and hints others put on the text (`decorate`).
decorations: decoration.Decorations,
/// Code lenses (#570): labels above lines that run a command.
lenses: @import("lenses.zig").Lenses,
/// The values its language conceals shown (#220): Show Values, per file.
values_shown: bool = false,
/// Each author's snippet being filled in (#558).
snippet_sessions: std.AutoHashMapUnmanaged(Buffer.Author, snippet_session.Session) = .empty,

pub fn init(gpa: std.mem.Allocator, initial: []const u8) error{OutOfMemory}!Editor {
    return .{ .gpa = gpa, .buffer = try Buffer.init(gpa, 0, initial), .finder = .init(gpa), .decorations = .init(gpa), .lenses = .init(gpa) };
}

/// An editor over `initial`, which it takes (a file's mapped rope, say).
pub fn fromRope(gpa: std.mem.Allocator, initial: Buffer.Rope) Editor {
    return .{ .gpa = gpa, .buffer = .fromRope(gpa, 0, initial), .finder = .init(gpa), .decorations = .init(gpa), .lenses = .init(gpa) };
}

pub fn deinit(e: *Editor) void {
    var it = e.selections.valueIterator();
    while (it.next()) |s| s.deinit(&e.buffer);
    snippet_session.deinitAll(e);
    e.selections.deinit(e.gpa);
    e.finder.deinit();
    e.decorations.deinit();
    e.lenses.deinit();
    e.buffer.deinit();
}

/// Runs `command` as `author`. `error.Conflict`: undo or redo of a change
/// someone else has since edited over (it is dropped, see Buffer.undo).
pub fn run(e: *Editor, author: Buffer.Author, command: Command) Error!void {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    _ = try e.runSummary(arena.allocator(), author, command);
}

/// `run`, saying what the command did; a preview's texts in `arena`.
pub fn runSummary(e: *Editor, arena: std.mem.Allocator, author: Buffer.Author, command: Command) Error!Summary {
    const before = (try e.selectionsOf(author)).list.items.len;
    var sum = try e.runCommand(arena, author, command);
    snippet_session.check(e, author, command);
    sum.selections_before = before;
    sum.selections = (try e.selectionsOf(author)).list.items.len;
    return sum;
}

fn runCommand(e: *Editor, arena: std.mem.Allocator, author: Buffer.Author, command: Command) Error!Summary {
    const none: Summary = .{ .selections_before = 0, .selections = 0 };
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    // Anything but typing ends a run of typing (one undo step per run).
    if (command != .insert) b.endTyping(author);
    // A find waiting for its match is given up by any other command.
    switch (command) {
        .find, .find_next, .find_previous => {},
        else => e.find_pending = null,
    }
    switch (command) {
        .move => |m| try s.move(b, m.motion, m.extend),
        .insert => |i| try s.insert(b, author, i.text),
        .delete => |d| try s.delete(b, author, d.forward),
        .add_cursor => |a| try s.addCursor(b, a.up),
        .add_cursor_at => |a| try s.addCursorAt(b, a.at),
        .add_next_match => try e.nextMatch(author, s, b, false),
        .skip_match => try e.nextMatch(author, s, b, true),
        .collapse => s.collapse(b),
        .select => |r| try s.set(b, r.tail, r.head),
        .select_all => try s.set(b, 0, b.len()),
        .undo => _ = try s.undo(b, author),
        .redo => _ = try s.redo(b, author),
        .find => |q| {
            e.finder.set(b, .{ .pattern = q.query, .regex = q.regex, .case_sensitive = q.case_sensitive, .whole_word = q.whole_word }, null) catch |err| {
                e.find_pending = null;
                return err;
            };
            try e.goToMatch(author, true, false);
        },
        .find_next => try e.goToMatch(author, true, true),
        .find_previous => try e.goToMatch(author, false, true),
        .select_all_matches => {
            const spans = try e.allMatches(e.gpa, false);
            defer e.gpa.free(spans);
            const ranges = try e.gpa.alloc([2]usize, spans.len);
            defer e.gpa.free(ranges);
            for (spans, ranges) |sp, *r| r.* = .{ sp.start, sp.end };
            try s.setAll(b, ranges);
            e.selected_matches = spans.len;
        },
        .replace => |r| try e.replaceOne(author, r.with),
        .replace_all => |r| try e.replaceAll(author, r.with),
        .decorate => |d| {
            _ = e.decorations.sync(b);
            try e.decorations.set(b, d.source, d.items);
        },
        .clear_decorations => |d| e.decorations.clear(d.source),
        .next_problem, .previous_problem => {
            _ = e.decorations.sync(b);
            const from, _ = s.range(b, 0);
            const forward = command == .next_problem;
            var best: ?[2]usize = null; // the nearest past `from` that way
            var wrap: ?[2]usize = null; // else the first (last) of all
            var it = e.decorations.in(0, b.len());
            while (it.next()) |d| {
                if (d.tone.rank() == 0) continue;
                const r: [2]usize = .{ d.start, d.end };
                if (forward) {
                    if (d.start > from and (best == null or d.start < best.?[0])) best = r;
                    if (wrap == null or d.start < wrap.?[0]) wrap = r;
                } else {
                    if (d.start < from and (best == null or d.start > best.?[0])) best = r;
                    if (wrap == null or d.start > wrap.?[0]) wrap = r;
                }
            }
            // ponytail: a walk over every decoration; a search from the
            // caret in each source's sorted items if it shows.
            if (best orelse wrap) |r| try s.set(b, r[0], r[1]);
        },
        .next_conflict, .previous_conflict => try e.goToConflict(s, b, command == .next_conflict),
        .toggle_line_comment => return e.toggleLineComment(author),
        .toggle_block_comment => return e.toggleBlockComment(author),
        .accept_current => return e.acceptConflicts(author, s, b, .current),
        .accept_incoming => return e.acceptConflicts(author, s, b, .incoming),
        .accept_both => return e.acceptConflicts(author, s, b, .both),
        .expand_snippet => |x| {
            var diag: snippet.Diagnostic = .{};
            const parsed = snippet.parse(arena, x.body, &diag) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidSnippet => error.InvalidSnippet,
            };
            try snippet_session.insert(e, author, parsed, .{ .back = x.back, .extra = x.extra, .vars = .{ .file_name = x.file_name, .clipboard = x.clipboard, .now_s = x.now_s, .zone_min = x.zone_min, .crlf = x.crlf } });
        },
        .next_tab_stop => try snippet_session.step(e, author, true),
        .previous_tab_stop => try snippet_session.step(e, author, false),
        .end_snippet => snippet_session.end(e, author),
        .select_matches, .split_selections, .split_lines, .keep_matching, .drop_matching => try e.reselect(author, command),
        .replace_in_selections => |r| return e.replaceInSelections(arena, author, r.pattern, r.with, r.preview),
        .upper_case, .lower_case, .title_case, .trim_selections, .number_selections, .align_selections => return e.eachSelection(author, command),
        .sort_selections, .unique_selections, .reverse_selections, .rotate_selections => return e.items(author, command),
    }
    return none;
}

/// Whether `text` is at `at` in `r`.
fn holdsAt(r: *const Buffer.Rope, at: usize, want: []const u8) bool {
    if (at + want.len > r.len()) return false;
    for (want, 0..) |c, i| if (r.byteAt(at + i) != c) return false;
    return true;
}

/// A line's text without its indentation and trailing whitespace (a
/// CRLF's CR too); empty when blank.
fn lineText(r: *const Buffer.Rope, start: usize) [2]usize {
    var end = r.lineEndAt(start);
    var from = start;
    while (from < end and (r.byteAt(from) == ' ' or r.byteAt(from) == '\t')) from += 1;
    while (end > from and (r.byteAt(end - 1) == ' ' or r.byteAt(end - 1) == '\t' or r.byteAt(end - 1) == '\r')) end -= 1;
    return .{ from, end };
}

/// How many bytes to take away at each end of `from..to` to unwrap it,
/// the markers inside it with a space after `open` and before `close`;
/// null when it isn't wrapped.
fn wrappedIn(r: *const Buffer.Rope, from: usize, to: usize, open: []const u8, close: []const u8) ?[2]usize {
    if (to - from < open.len + close.len or !holdsAt(r, from, open) or !holdsAt(r, to - close.len, close)) return null;
    const after = open.len + @intFromBool(to - from > open.len + close.len and holdsAt(r, from + open.len, " "));
    const inner_end = to - close.len;
    const before = close.len + @intFromBool(inner_end > from + after and holdsAt(r, inner_end - 1, " "));
    return .{ after, before };
}

/// How many bytes before `from` and after `to` are the markers around
/// it (`/* ` and ` */` just outside a selection); null when they aren't.
fn wrappedAround(r: *const Buffer.Rope, from: usize, to: usize, open: []const u8, close: []const u8) ?[2]usize {
    const sp_open = from > open.len and r.byteAt(from - 1) == ' ' and holdsAt(r, from - 1 - open.len, open);
    const before = if (sp_open) open.len + 1 else if (from >= open.len and holdsAt(r, from - open.len, open)) open.len else return null;
    const sp_close = to < r.len() and r.byteAt(to) == ' ' and holdsAt(r, to + 1, close);
    const after = if (sp_close) close.len + 1 else if (holdsAt(r, to, close)) close.len else return null;
    return .{ before, after };
}

/// `toggle_line_comment` (#557): each caret's lines a block (blocks
/// sharing a line joined), commented at its smallest indentation unless
/// every line holding text already is, then uncommented; one edit. A
/// language with block markers only wraps each line's text in them.
fn toggleLineComment(e: *Editor, author: Buffer.Author) Error!Summary {
    const marker = e.comments.line;
    const pair = e.comments.block;
    if (marker.len == 0 and pair == null) return error.NoCommentMarker;
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    const r = &b.text;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    // Each block's first and last line starts, in order, joined.
    const spans = try a.alloc([2]usize, s.list.items.len);
    for (spans, 0..) |*sp, i| {
        const from, const to = s.range(b, i);
        // A selection ending at a line's start leaves that line out.
        const last = if (to > from and r.byteAt(to - 1) == '\n') to - 1 else to;
        sp.* = .{ r.lineStartAt(from), r.lineStartAt(last) };
    }
    std.mem.sort([2]usize, spans, {}, struct {
        fn lt(_: void, x: [2]usize, y: [2]usize) bool {
            return x[0] < y[0];
        }
    }.lt);
    var blocks: std.ArrayList([2]usize) = try .initCapacity(a, spans.len);
    var read: usize = 0;
    for (spans) |sp| {
        if (blocks.items.len > 0 and sp[0] <= blocks.items[blocks.items.len - 1][1]) {
            const last = &blocks.items[blocks.items.len - 1];
            last[1] = @max(last[1], sp[1]);
        } else blocks.appendAssumeCapacity(sp);
    }
    for (blocks.items) |bl| read += r.lineEndAt(bl[1]) - bl[0];
    if (read > e.transform_limit) return error.TooLarge;
    const with_space = try std.mem.concat(a, u8, &.{ marker, " " });
    const opening = if (pair) |p| try std.mem.concat(a, u8, &.{ p[0], " " }) else "";
    const closing = if (pair) |p| try std.mem.concat(a, u8, &.{ " ", p[1] }) else "";
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var changed: usize = 0;
    for (blocks.items) |bl| {
        // First pass: the smallest indentation, and whether all are.
        var least: usize = std.math.maxInt(usize);
        var all = true;
        var any = false;
        var start = bl[0];
        while (true) {
            const t = lineText(r, start);
            if (t[1] > t[0]) {
                any = true;
                least = @min(least, t[0] - start);
                const done = if (marker.len > 0) holdsAt(r, t[0], marker) else wrappedIn(r, t[0], t[1], pair.?[0], pair.?[1]) != null;
                if (!done) all = false;
            }
            if (start >= bl[1]) break;
            start = r.nextLineStart(start) orelse break;
        }
        if (!any) continue;
        changed += 1;
        start = bl[0];
        while (true) {
            const t = lineText(r, start);
            if (t[1] > t[0]) {
                if (marker.len == 0) {
                    if (all) {
                        const cut = wrappedIn(r, t[0], t[1], pair.?[0], pair.?[1]).?;
                        try edits.append(a, .{ .from = t[0], .to = t[0] + cut[0], .text = "" });
                        try edits.append(a, .{ .from = t[1] - cut[1], .to = t[1], .text = "" });
                    } else {
                        try refuseBreaking(a, r, t[0], t[1], pair.?[1]);
                        try edits.append(a, .{ .from = t[0], .to = t[0], .text = opening });
                        try edits.append(a, .{ .from = t[1], .to = t[1], .text = closing });
                    }
                } else if (all) {
                    const n = marker.len + @intFromBool(holdsAt(r, t[0] + marker.len, " "));
                    try edits.append(a, .{ .from = t[0], .to = t[0] + n, .text = "" });
                } else try edits.append(a, .{ .from = start + least, .to = start + least, .text = with_space });
            }
            if (start >= bl[1]) break;
            start = r.nextLineStart(start) orelse break;
        }
    }
    if (edits.items.len > 0) try b.edit(author, edits.items);
    return .{ .selections_before = 0, .selections = 0, .changed = changed };
}

/// `toggle_block_comment` (#557): each selection, or an empty one's
/// line without its indentation, wrapped in the block markers, or
/// unwrapped when it starts and ends with them (or, for a selection,
/// they're just around it); ranges sharing text joined; one edit. A
/// selection stays on its text; a caret on its character.
fn toggleBlockComment(e: *Editor, author: Buffer.Author) Error!Summary {
    const pair = e.comments.block orelse return error.NoCommentMarker;
    const open, const close = pair;
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    const r = &b.text;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const opening = try std.mem.concat(a, u8, &.{ open, " " });
    const closing = try std.mem.concat(a, u8, &.{ " ", close });
    // Each range, and the caret of an empty selection it came from.
    const Item = struct { from: usize, to: usize, caret: ?usize };
    var picked: std.ArrayList(Item) = try .initCapacity(a, s.list.items.len);
    for (0..s.list.items.len) |i| {
        const from, const to = s.range(b, i);
        if (from < to) {
            picked.appendAssumeCapacity(.{ .from = from, .to = to, .caret = null });
        } else {
            const t = lineText(r, r.lineStartAt(from));
            picked.appendAssumeCapacity(.{ .from = t[0], .to = t[1], .caret = from });
        }
    }
    std.mem.sort(Item, picked.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return x.from < y.from or x.from == y.from and x.to < y.to;
        }
    }.lt);
    var joined: std.ArrayList(Item) = try .initCapacity(a, picked.items.len);
    for (picked.items) |it| {
        if (joined.items.len > 0) {
            const last = &joined.items[joined.items.len - 1];
            if (it.from < last.to or it.from == last.from) {
                last.to = @max(last.to, it.to);
                if (it.caret == null) last.caret = null;
                continue;
            }
        }
        joined.appendAssumeCapacity(it);
    }
    var read: usize = 0;
    for (joined.items) |it| read += it.to - it.from;
    if (read > e.transform_limit) return error.TooLarge;
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var after_sel: std.ArrayList([2]usize) = try .initCapacity(a, joined.items.len);
    var changed: usize = 0;
    var shift: isize = 0;
    for (joined.items) |it| {
        if (it.from == it.to) {
            const c: usize = @intCast(@as(isize, @intCast(it.caret.?)) + shift);
            after_sel.appendAssumeCapacity(.{ c, c });
            continue;
        }
        changed += 1;
        const from_i: isize = @intCast(it.from);
        if (wrappedIn(r, it.from, it.to, open, close)) |cut| {
            try edits.append(a, .{ .from = it.from, .to = it.from + cut[0], .text = "" });
            try edits.append(a, .{ .from = it.to - cut[1], .to = it.to, .text = "" });
            const inner = it.to - it.from - cut[0] - cut[1];
            const at: usize = @intCast(from_i + shift);
            if (it.caret) |c| {
                // Through the edits: one outside the text (its line's
                // trailing spaces) keeps its place (#568 review).
                const moved: usize = if (c < it.from)
                    @intCast(@as(isize, @intCast(c)) + shift)
                else if (c > it.to)
                    @intCast(@as(isize, @intCast(c)) + shift - @as(isize, @intCast(cut[0] + cut[1])))
                else
                    at + @min(inner, c -| (it.from + cut[0]));
                after_sel.appendAssumeCapacity(.{ moved, moved });
            } else after_sel.appendAssumeCapacity(.{ at, at + inner });
            shift -= @intCast(cut[0] + cut[1]);
        } else if (it.caret == null and wrappedAround(r, it.from, it.to, open, close) != null) {
            const cut = wrappedAround(r, it.from, it.to, open, close).?;
            try edits.append(a, .{ .from = it.from - cut[0], .to = it.from, .text = "" });
            try edits.append(a, .{ .from = it.to, .to = it.to + cut[1], .text = "" });
            const at: usize = @intCast(from_i - @as(isize, @intCast(cut[0])) + shift);
            after_sel.appendAssumeCapacity(.{ at, at + (it.to - it.from) });
            shift -= @intCast(cut[0] + cut[1]);
        } else {
            try refuseBreaking(a, r, it.from, it.to, close);
            try edits.append(a, .{ .from = it.from, .to = it.from, .text = opening });
            try edits.append(a, .{ .from = it.to, .to = it.to, .text = closing });
            const at: usize = @intCast(from_i + shift + @as(isize, @intCast(opening.len)));
            if (it.caret) |c| {
                const moved: usize = if (c < it.from)
                    @intCast(@as(isize, @intCast(c)) + shift)
                else if (c > it.to)
                    @intCast(@as(isize, @intCast(c)) + shift + @as(isize, @intCast(opening.len + closing.len)))
                else
                    at + (c - it.from);
                after_sel.appendAssumeCapacity(.{ moved, moved });
            } else after_sel.appendAssumeCapacity(.{ at, at + (it.to - it.from) });
            shift += @intCast(opening.len + closing.len);
        }
    }
    if (edits.items.len == 0) return .{ .selections_before = 0, .selections = 0 };
    try b.edit(author, edits.items);
    try s.setAll(b, after_sel.items);
    return .{ .selections_before = 0, .selections = 0, .changed = changed };
}

/// An XML or HTML comment (`-->`) can't hold `--` (#568 review): text
/// that does refused before anything changes.
fn refuseBreaking(a: std.mem.Allocator, r: *const Buffer.Rope, from: usize, to: usize, close: []const u8) Error!void {
    if (!std.mem.eql(u8, close, "-->")) return;
    const t = try r.dupe(a, from, to);
    if (std.mem.indexOf(u8, t, "--") != null) return error.CommentWouldBreak;
}

/// The caret to the next (or previous) conflict's start from the first
/// selection's start, wrapping.
fn goToConflict(e: *Editor, s: *Selections, b: *Buffer, forward: bool) Error!void {
    var list: std.ArrayList(conflicts.Conflict) = .empty;
    defer list.deinit(e.gpa);
    try conflicts.find(e.gpa, &b.text, &list);
    if (list.items.len == 0) return;
    const from, _ = s.range(b, 0);
    var pick: ?usize = null;
    for (list.items) |c| {
        if (forward and c.start > from) {
            pick = c.start;
            break;
        }
        if (!forward and c.start < from) pick = c.start;
    }
    const at = pick orelse if (forward) list.items[0].start else list.items[list.items.len - 1].start;
    try s.set(b, at, at);
}

/// Every conflict holding one of `s`'s carets replaced by `side`, as one
/// undo step; each caret then at its block's place.
fn acceptConflicts(e: *Editor, author: Buffer.Author, s: *Selections, b: *Buffer, side: conflicts.Side) Error!Summary {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(conflicts.Conflict) = .empty;
    try conflicts.find(a, &b.text, &list);
    // The blocks holding a caret, each once, in order.
    const held = try a.alloc(bool, list.items.len);
    @memset(held, false);
    var n: usize = 0;
    for (0..s.list.items.len) |k| if (conflicts.holding(list.items, s.caret(b, k))) |i| {
        if (!held[i]) n += 1;
        held[i] = true;
    };
    if (n == 0) return error.NoConflict;
    const edits = try a.alloc(Buffer.Edit, n);
    const carets = try a.alloc([2]usize, n);
    var k: usize = 0;
    var shift: isize = 0;
    for (list.items, held) |c, h| if (h) {
        const with = try conflicts.resolved(a, &b.text, c, side);
        edits[k] = .{ .from = c.start, .to = c.end, .text = with };
        const at: usize = @intCast(@as(isize, @intCast(c.start)) + shift);
        carets[k] = .{ at, at };
        shift += @as(isize, @intCast(with.len)) - @as(isize, @intCast(c.end - c.start));
        k += 1;
    };
    try b.edit(author, edits);
    try s.setAll(b, carets);
    return .{ .selections_before = 0, .selections = 0, .changed = n };
}

/// A rope seen only up to `end`: a selection's text for a regex, the text
/// before it still read (`\b`, lookbehind of `^`), its end the end.
const Clipped = struct {
    rope: *const Buffer.Rope,
    end: usize,

    pub fn len(c: *const Clipped) usize {
        return c.end;
    }

    pub fn leafAt(c: *const Clipped, pos: usize) struct { []const u8, usize } {
        const leaf, const base = c.rope.leafAt(pos);
        return .{ leaf[0..@min(leaf.len, c.end - base)], base };
    }
};

/// The regex `pattern` names (`own`, freed by the caller), or the find
/// query's when empty.
fn patternRe(e: *Editor, pattern: []const u8, own: *?Regex) Error!*const Regex {
    if (pattern.len == 0) {
        if (e.finder.re) |*re| return re;
        return error.InvalidPattern;
    }
    own.* = try find.compile(e.gpa, .{ .pattern = pattern, .regex = true, .case_sensitive = true }, null);
    return &own.*.?;
}

/// The selection commands that only change which text is selected.
// ponytail: matching runs on the frame thread, as `allMatches` does
// (here and in `replaceInSelections`, its preview too): a huge selection
// blocks for a scan. On the Finder's worker if it shows.
fn reselect(e: *Editor, author: Buffer.Author, command: Command) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    const pattern = switch (command) {
        .select_matches => |c| c.pattern,
        .split_selections => |c| c.pattern,
        .keep_matching => |c| c.pattern,
        .drop_matching => |c| c.pattern,
        else => "",
    };
    var own: ?Regex = null;
    defer if (own) |*re| re.deinit(e.gpa);
    var m: ?Regex.Matcher = if (command == .split_lines) null else try .init(e.gpa, try e.patternRe(pattern, &own), .{ .captures = false });
    defer if (m) |*x| x.deinit();
    var ranges: std.ArrayList([2]usize) = .empty;
    defer ranges.deinit(e.gpa);
    for (s.list.items, 0..) |sel, i| {
        const from, const to = s.range(b, i);
        var hay: Clipped = .{ .rope = &b.text, .end = to };
        switch (command) {
            .select_matches => if (from < to) {
                var it = m.?.iterator(&hay, from);
                while (try it.next()) |sp| if (sp.end > sp.start) try add(e.gpa, &ranges, .{ sp.start, sp.end });
            },
            .split_selections => {
                if (from == to) try add(e.gpa, &ranges, .{ from, to }) else {
                    var at = from;
                    var it = m.?.iterator(&hay, from);
                    while (try it.next()) |sp| {
                        if (sp.end == sp.start) continue;
                        if (sp.start > at) try add(e.gpa, &ranges, .{ at, sp.start });
                        at = sp.end;
                    }
                    if (to > at) try add(e.gpa, &ranges, .{ at, to });
                }
            },
            .split_lines => {
                if (from == to) try add(e.gpa, &ranges, .{ from, to }) else {
                    var at = from;
                    while (true) {
                        const next = b.text.nextLineStartBefore(at, to);
                        var end = if (next) |n| n - 1 else to;
                        if (next != null and end > at and b.text.byteAt(end - 1) == '\r') end -= 1;
                        try add(e.gpa, &ranges, .{ at, end });
                        at = next orelse break;
                        if (at >= to) break;
                    }
                }
            },
            .keep_matching, .drop_matching => {
                const holds = try m.?.find(&hay, from) != null;
                if (holds == (command == .keep_matching)) try add(e.gpa, &ranges, .{ b.offset(sel.tail), b.offset(sel.head) });
            },
            else => unreachable,
        }
    }
    if (ranges.items.len == 0) return error.NothingLeft;
    try s.setAll(b, ranges.items);
}

fn add(gpa: std.mem.Allocator, ranges: *std.ArrayList([2]usize), r: [2]usize) Error!void {
    if (ranges.items.len >= max_selections) return error.TooManySelections;
    try ranges.append(gpa, r);
}

/// Replaces the matches of `pattern` inside `author`'s selections with
/// `with`: one edit, one undo step. With `preview`, changes nothing.
fn replaceInSelections(e: *Editor, arena: std.mem.Allocator, author: Buffer.Author, pattern: []const u8, with: []const u8, preview: bool) Error!Summary {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    var own: ?Regex = null;
    defer if (own) |*re| re.deinit(e.gpa);
    const re = try e.patternRe(pattern, &own);
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var m = try Regex.Matcher.init(a, re, .{});
    defer m.deinit();
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var shown: std.ArrayList(PreviewEdit) = .empty;
    var count: usize = 0;
    var bytes: usize = 0;
    for (0..s.list.items.len) |i| {
        const from, const to = s.range(b, i);
        if (from == to) continue;
        var hay: Clipped = .{ .rope = &b.text, .end = to };
        var it = m.iterator(&hay, from);
        while (try it.next()) |sp| {
            const new = try find.expand(a, with, re, &m, &b.text);
            // What's matched counts too (at least a byte each): a short
            // replacement of many matches is as much work.
            bytes += new.len + @max(1, sp.end - sp.start);
            if (bytes > e.transform_limit) return error.TooLarge;
            count += 1;
            if (count > max_selections) return error.TooManySelections;
            if (preview) {
                if (shown.items.len < max_preview) try shown.append(arena, .{ .from = sp.start, .to = sp.end, .old = try b.text.dupe(arena, sp.start, sp.end), .new = try arena.dupe(u8, new) });
            } else try edits.append(a, .{ .from = sp.start, .to = sp.end, .text = new });
        }
    }
    if (!preview) try b.edit(author, edits.items);
    return .{ .selections_before = 0, .selections = 0, .changed = count, .preview = shown.items };
}

/// The text of each of `author`'s selections, in `a`; `TooLarge` past
/// `transform_limit` bytes in all.
fn selectionTexts(e: *Editor, a: std.mem.Allocator, s: *const Selections) Error![][]const u8 {
    const b = &e.buffer;
    var total: usize = 0;
    for (0..s.list.items.len) |i| {
        const from, const to = s.range(b, i);
        total += to - from;
    }
    if (total > e.transform_limit) return error.TooLarge;
    const out = try a.alloc([]const u8, s.list.items.len);
    for (out, 0..) |*t, i| {
        const from, const to = s.range(b, i);
        t.* = try b.text.dupe(a, from, to);
    }
    return out;
}

/// Case, trim, number and align: each selection on its own, one edit.
fn eachSelection(e: *Editor, author: Buffer.Author, command: Command) Error!Summary {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const n = s.list.items.len;
    // Every number first: one past an i64 changes nothing.
    if (command == .number_selections) {
        const c = command.number_selections;
        _ = std.math.add(i64, c.start, std.math.mul(i64, c.step, @intCast(n - 1)) catch return error.TooLarge) catch return error.TooLarge;
    }
    const texts: []const []const u8 = switch (command) {
        .number_selections, .align_selections => &.{},
        else => try e.selectionTexts(a, s),
    };
    const pads: []const usize = if (command == .align_selections) try e.alignPads(a, s) else &.{};
    var edits: std.ArrayList(Buffer.Edit) = try .initCapacity(a, n * 2);
    var changed: usize = 0;
    for (0..n) |i| {
        const from, const to = s.range(b, i);
        const edits_before = edits.items.len;
        defer changed += @intFromBool(edits.items.len > edits_before);
        switch (command) {
            .upper_case, .lower_case, .title_case => {
                var out: std.ArrayList(u8) = .empty;
                try text_commands.changeCase(a, &out, texts[i], switch (command) {
                    .upper_case => .upper,
                    .lower_case => .lower,
                    else => .title,
                });
                if (!std.mem.eql(u8, out.items, texts[i])) edits.appendAssumeCapacity(.{ .from = from, .to = to, .text = out.items });
            },
            .trim_selections => {
                const keep_from, const keep_to = text_commands.trimmed(texts[i]);
                if (keep_from > 0) edits.appendAssumeCapacity(.{ .from = from, .to = from + keep_from, .text = "" });
                if (keep_to < texts[i].len and keep_to > keep_from) edits.appendAssumeCapacity(.{ .from = from + keep_to, .to = to, .text = "" });
            },
            .number_selections => |c| {
                const buf = try a.alloc(u8, text_commands.max_number_len);
                const value = c.start + c.step * @as(i64, @intCast(i)); // checked above
                edits.appendAssumeCapacity(.{ .from = from, .to = to, .text = text_commands.formatNumber(buf, value, c.width) });
            },
            .align_selections => if (pads[i] > 0) {
                const spaces = try a.alloc(u8, pads[i]);
                @memset(spaces, ' ');
                edits.appendAssumeCapacity(.{ .from = from, .to = from, .text = spaces });
            },
            else => unreachable,
        }
    }
    try b.edit(author, edits.items);
    s.normalize(b); // trimmed away, a selection may meet the next
    return .{ .selections_before = 0, .selections = 0, .changed = changed };
}

/// The spaces to put before each selection so that the n-th of each
/// line starts in one column (tabs as drawn).
fn alignPads(e: *Editor, a: std.mem.Allocator, s: *const Selections) Error![]usize {
    const b = &e.buffer;
    const n = s.list.items.len;
    const from = try a.alloc(usize, n);
    const nth = try a.alloc(usize, n); // which on its line
    for (0..n) |i| {
        from[i] = s.range(b, i)[0];
        const same = i > 0 and b.text.lineStartAt(from[i]) == b.text.lineStartAt(from[i - 1]);
        nth[i] = if (same) nth[i - 1] + 1 else 0;
    }
    // Round by round (every line's first, then second...). Each column
    // is measured from where the selection before on its line now starts
    // (`at`: padded), not the line's start: a tab after it moves with
    // the padding, and a line of many selections is read once.
    const order = try a.alloc(usize, n);
    for (order, 0..) |*o, i| o.* = i;
    std.sort.block(usize, order, nth, struct {
        fn less(k: []usize, x: usize, y: usize) bool {
            return k[x] < k[y];
        }
    }.less);
    const col = try a.alloc(usize, n);
    const at = try a.alloc(usize, n);
    const pads = try a.alloc(usize, n);
    var r: usize = 0;
    while (r < n) {
        var end = r;
        var target: usize = 0;
        while (end < n and nth[order[end]] == nth[order[r]]) : (end += 1) {
            const i = order[end];
            const first = nth[i] == 0;
            var c: lines.Clusters = .init(&b.text, if (first) b.text.lineStartAt(from[i]) else from[i - 1], from[i]);
            var x: usize = if (first) 0 else at[i - 1];
            while (c.next()) |g| x = lines.advance(x, g);
            col[i] = x;
            target = @max(target, x);
        }
        for (order[r..end]) |i| {
            pads[i] = target - col[i];
            at[i] = target;
        }
        r = end;
    }
    return pads;
}

/// Sort, unique, reverse, rotate: over the items, several selections'
/// texts or one selection's lines.
fn items(e: *Editor, author: Buffer.Author, command: Command) Error!Summary {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const texts = try e.selectionTexts(a, s);
    if (texts.len == 1) {
        var l = try text_commands.Lines.split(a, texts[0]);
        const old = try a.dupe([]const u8, l.items);
        try permute(a, &l.items, command);
        var out: std.ArrayList(u8) = .empty;
        try l.join(a, &out);
        if (std.mem.eql(u8, out.items, texts[0])) return .{ .selections_before = 0, .selections = 0 };
        const from, const to = s.range(b, 0);
        try b.edit(author, &.{.{ .from = from, .to = to, .text = out.items }});
        // Lines removed, or lines now different.
        var changed = old.len - l.items.len;
        if (changed == 0) for (old, l.items) |x, y| {
            changed += @intFromBool(!std.mem.eql(u8, x, y));
        };
        return .{ .selections_before = 0, .selections = 0, .changed = changed };
    }
    // Unique: the later of equal texts are emptied and their selections
    // dropped.
    const kept = try a.alloc(bool, texts.len);
    @memset(kept, true);
    if (command == .unique_selections) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (texts, kept) |t, *keep| keep.* = !(try seen.getOrPut(a, t)).found_existing;
    }
    var now: std.ArrayList([]const u8) = try .initCapacity(a, texts.len);
    for (texts, kept) |t, keep| if (keep) now.appendAssumeCapacity(t);
    if (command != .unique_selections) try permute(a, &now.items, command);
    var edits: std.ArrayList(Buffer.Edit) = try .initCapacity(a, texts.len);
    var k: usize = 0;
    for (texts, kept, 0..) |t, keep, i| {
        const new: []const u8 = if (!keep) "" else blk: {
            defer k += 1;
            break :blk now.items[k];
        };
        if (!std.mem.eql(u8, new, t)) {
            const from, const to = s.range(b, i);
            edits.appendAssumeCapacity(.{ .from = from, .to = to, .text = new });
        }
    }
    // The selections to keep, taken before the edit: their anchors.
    const keep_sel = try a.alloc(selection.Selection, now.items.len);
    {
        var j: usize = 0;
        for (s.list.items, kept) |sel, keep| if (keep) {
            keep_sel[j] = sel;
            j += 1;
        };
    }
    try b.edit(author, edits.items);
    if (command == .unique_selections and now.items.len < texts.len) {
        const ranges = try a.alloc([2]usize, now.items.len);
        for (keep_sel, ranges) |sel, *rg| rg.* = .{ b.offset(sel.tail), b.offset(sel.head) };
        try s.setAll(b, ranges);
    }
    return .{ .selections_before = 0, .selections = 0, .changed = edits.items.len };
}

/// Sorts, uniques, reverses or rotates `list` (shortened by unique).
fn permute(a: std.mem.Allocator, list: *[][]const u8, command: Command) Error!void {
    switch (command) {
        .sort_selections => |c| text_commands.sort(list.*, .{ .numeric = c.numeric, .reverse = c.reverse }),
        .unique_selections => list.* = list.*[0..try text_commands.unique(a, list.*)],
        .reverse_selections => std.mem.reverse([]const u8, list.*),
        .rotate_selections => |c| text_commands.rotate(list.*, c.backward),
        else => unreachable,
    }
}

/// Selects the next (`forward`) or previous match from `author`'s first
/// selection; `step`: past a selection that is a match already (else
/// from its start). With the search still running and its match not in
/// yet, `syncFind` selects it when it comes.
fn goToMatch(e: *Editor, author: Buffer.Author, forward: bool, step: bool) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    _ = try e.finder.sync(b);
    if (e.finder.query == null) return;
    const from, const to = s.range(b, 0);
    const on_match = step and e.finder.at(from, to) != null;
    const i = if (forward) e.finder.next(if (on_match) from + 1 else from) else e.finder.previous(from);
    // Nothing yet: wait for the search, unless it's over.
    const at = i orelse {
        e.find_pending = if (e.finder.done) null else .{ .author = author, .forward = forward, .step = step };
        return;
    };
    const m = e.finder.matches.items[at];
    e.find_pending = null;
    try s.set(b, m.start, m.end);
}

/// Brings the find matches up to date (edits, a background search's
/// results) and selects a match a `find_next` was waiting for. True when
/// the matches changed. The view calls it every frame.
pub fn syncFind(e: *Editor) Error!bool {
    const changed = try e.finder.sync(&e.buffer);
    if (changed) if (e.find_pending) |p| try e.goToMatch(p.author, p.forward, p.step);
    return changed;
}

/// Every match of the find query in the text now, in `gpa`; with
/// `captures`, `m` keeps groups (for `replaceAll`, which re-runs it).
// ponytail: searches the whole text at once, also on a huge file
// (blocking); from the background search's list once it is complete
// and the text unchanged since.
/// Ctrl+D's search (#441): the next occurrence of the last selection
/// added (else the one furthest on) after it, wrapping, not one
/// selected already; `skip` moves that selection there instead of
/// adding one.
fn nextMatch(e: *Editor, author: Buffer.Author, s: *Selections, b: *Buffer, skip: bool) !void {
    const sels = s.list.items;
    if (sels.len == 0) return;
    if (!skip and sels.len >= max_selections) return error.TooManySelections;
    const mine: ?[2]usize = if (e.last_added) |la| if (la.author == author and la.ops == b.log.items.len) la.at else null else null;
    if (sels.len == 1) {
        const r = s.range(b, 0);
        if (r[0] == r[1]) {
            const w = selection.wordAt(b, r[0]);
            if (w[0] == w[1]) return;
            try s.set(b, w[0], w[1]);
            e.last_added = .{ .author = author, .at = w, .ops = b.log.items.len };
            return;
        }
    }
    const ranges = try e.gpa.alloc([2]usize, sels.len + 1);
    defer e.gpa.free(ranges);
    // The last one added when it's still selected, else the furthest on.
    var added: ?usize = null;
    var far: usize = 0;
    for (0..sels.len) |i| {
        const r = s.range(b, i);
        ranges[i] = .{ @min(r[0], r[1]), @max(r[0], r[1]) };
        if (mine) |la| if (ranges[i][0] == la[0] and ranges[i][1] == la[1]) {
            added = i;
        };
        if (ranges[i][0] >= ranges[far][0]) far = i;
    }
    const last = added orelse far;
    const base = ranges[last];
    if (base[1] - base[0] == 0 or base[1] - base[0] > max_match) return;
    const needle = try e.gpa.alloc(u8, base[1] - base[0]);
    defer e.gpa.free(needle);
    _ = b.text.copy(base[0], needle);
    // The selections by start, to look a match up among them.
    const sorted = try e.gpa.dupe([2]usize, ranges[0..sels.len]);
    defer e.gpa.free(sorted);
    std.mem.sort([2]usize, sorted, {}, byStart);
    // After it to the end, then from the start: the first not selected.
    var from = base[1];
    var wrapped = false;
    const found = while (true) {
        const at = (try findBytes(e.gpa, b, needle, from, if (wrapped) base[0] else b.len())) orelse {
            if (wrapped) return;
            wrapped = true;
            from = 0;
            continue;
        };
        // `skip` moves the last one: it doesn't stand in the way.
        const taken = overlapsAny(sorted, .{ at, at + needle.len }) and
            !(skip and overlapsOnly(sorted, .{ at, at + needle.len }, base));
        if (!taken) break at;
        from = at + 1;
    };
    var n = sels.len;
    if (skip) ranges[last] = .{ found, found + needle.len } else {
        ranges[n] = .{ found, found + needle.len };
        n += 1;
    }
    std.mem.sort([2]usize, ranges[0..n], {}, byStart);
    try s.setAll(b, ranges[0..n]);
    e.last_added = .{ .author = author, .at = .{ found, found + needle.len }, .ops = b.log.items.len };
}

/// Ctrl+D's longest selection searched for.
pub const max_match = 4096;

const LastAdded = struct {
    author: Buffer.Author,
    at: [2]usize,
    /// The op log's length then: an edit since makes `at` stale.
    ops: usize,
};

/// Whether the only range of `sorted` `m` overlaps is `own`.
fn overlapsOnly(sorted: []const [2]usize, m: [2]usize, own: [2]usize) bool {
    for (sorted) |r| {
        if (r[0] >= m[1]) break;
        const hit = r[0] == m[0] or (r[1] > m[0] and r[0] < m[1]);
        if (hit and !(r[0] == own[0] and r[1] == own[1])) return false;
    }
    return true;
}

fn byStart(_: void, x: [2]usize, y: [2]usize) bool {
    return x[0] < y[0];
}

/// Whether `m` overlaps (or starts where) a range of `sorted` does.
fn overlapsAny(sorted: []const [2]usize, m: [2]usize) bool {
    // The first range starting at or after `m`'s end; those before it
    // may overlap, and only the one just before can (sorted, apart).
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid][0] < m[1]) lo = mid + 1 else hi = mid;
    }
    var i = lo;
    while (i > 0) {
        i -= 1;
        const r = sorted[i];
        if (r[0] == m[0]) return true;
        if (r[1] > m[0] and r[0] < m[1]) return true;
        // Ranges don't overlap each other: once one ends at or before
        // `m`'s start, those further back do too.
        if (r[1] <= m[0]) return false;
    }
    return false;
}

/// Where `needle` first starts in `b` within `from .. to` (its end not
/// past `to`), read in pieces.
fn findBytes(gpa: std.mem.Allocator, b: *const Buffer, needle: []const u8, from: usize, to: usize) !?usize {
    if (needle.len == 0 or to < from + needle.len) return null;
    const piece = 64 * 1024;
    const buf = try gpa.alloc(u8, piece + needle.len);
    defer gpa.free(buf);
    var at = from;
    while (at + needle.len <= to) {
        const end = @min(to, at + piece + needle.len - 1);
        const got = b.text.copy(at, buf[0 .. end - at]);
        if (std.mem.indexOf(u8, got, needle)) |i| return at + i;
        at += piece;
    }
    return null;
}

fn allMatches(e: *Editor, gpa: std.mem.Allocator, captures: bool) error{OutOfMemory}![]find.Span {
    const re = &(e.finder.re orelse return &.{});
    var m = try Regex.Matcher.init(gpa, re, .{ .captures = captures });
    defer m.deinit();
    var out: std.ArrayList(find.Span) = .empty;
    errdefer out.deinit(gpa);
    var it = m.iterator(&e.buffer.text, 0);
    while (try it.next()) |span| try out.append(gpa, span);
    return out.toOwnedSlice(gpa);
}

/// Replaces `author`'s first selection with `with` when it is a match,
/// then selects the next match.
fn replaceOne(e: *Editor, author: Buffer.Author, with: []const u8) Error!void {
    const s = try e.selectionsOf(author);
    const b = &e.buffer;
    _ = try e.finder.sync(b);
    const re = &(e.finder.re orelse return);
    const from, const to = s.range(b, 0);
    if (e.finder.at(from, to) != null) {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        var m = try Regex.Matcher.init(arena.allocator(), re, .{});
        defer m.deinit();
        const found = try m.find(&b.text, from);
        if (found != null and found.?.start == from and found.?.end == to) {
            const replacement = try find.expand(arena.allocator(), with, re, &m, &b.text);
            try s.set(b, from, to);
            try s.insert(b, author, replacement);
            b.endTyping(author);
        }
    }
    try e.goToMatch(author, true, false);
}

/// Replaces every match with `with`, in one edit: one undo step.
fn replaceAll(e: *Editor, author: Buffer.Author, with: []const u8) Error!void {
    const b = &e.buffer;
    const re = &(e.finder.re orelse return);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Regex.Matcher.init(a, re, .{});
    defer m.deinit();
    var edits: std.ArrayList(Buffer.Edit) = .empty;
    var it = m.iterator(&b.text, 0);
    while (try it.next()) |span| {
        try edits.append(a, .{ .from = span.start, .to = span.end, .text = try find.expand(a, with, re, &m, &b.text) });
    }
    if (edits.items.len == 0) return;
    try b.edit(author, edits.items);
    _ = try e.finder.sync(b);
}

/// `run` with the command as JSON: `{"name": {arguments}}`. Anything else
/// (unknown names or fields, missing or mistyped arguments, more than one
/// command) is `error.InvalidCommand` and changes nothing.
pub fn runJson(e: *Editor, author: Buffer.Author, json: []const u8) (Error || error{InvalidCommand})!void {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCommand,
    };
    return e.run(author, try commandFrom(arena.allocator(), value));
}

/// The command `value` (`{"name": {arguments}}`, untrusted) names, its
/// strings in `arena`; `InvalidCommand` for anything else. Numbers must
/// be whole, written without a fraction or exponent: std.json turns
/// `1.8446744073709552e19` into a float that passes its range check for
/// a `usize` and then fails the conversion (a panic).
pub fn commandFrom(arena: std.mem.Allocator, value: std.json.Value) error{ OutOfMemory, InvalidCommand }!Command {
    if (hasFloat(value)) return error.InvalidCommand;
    return std.json.parseFromValueLeaky(Command, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCommand,
    };
}

/// Whether `v` holds a float; commands are at most `max_depth` deep
/// (`decorate`: the command, its arguments, `items`, an item, its
/// fields), so deeper values count as floats too (refused either way,
/// without recursing further).
fn hasFloat(v: std.json.Value) bool {
    return floatWithin(v, 0);
}

const max_depth = 4;

fn floatWithin(v: std.json.Value, depth: usize) bool {
    switch (v) {
        .float, .number_string => return true,
        .object => |o| {
            if (depth >= max_depth) return true;
            for (o.values()) |x| if (floatWithin(x, depth + 1)) return true;
        },
        .array => |a| {
            if (depth >= max_depth) return true;
            for (a.items) |x| if (floatWithin(x, depth + 1)) return true;
        },
        else => {},
    }
    return false;
}

/// `author`'s selections; the first time, one cursor at the start.
pub fn selectionsOf(e: *Editor, author: Buffer.Author) error{OutOfMemory}!*Selections {
    const entry = try e.selections.getOrPut(e.gpa, author);
    if (!entry.found_existing) {
        entry.value_ptr.* = Selections.init(&e.buffer, 0) catch |err| {
            e.selections.removeByPtr(entry.key_ptr);
            return err;
        };
    }
    return entry.value_ptr;
}

/// What `author` has selected, in a new allocation: each non-empty
/// selection's text, in order, one per line ("" when all are carets).
pub fn selectedText(e: *Editor, author: Buffer.Author, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const s = try e.selectionsOf(author);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..s.list.items.len) |i| {
        const from, const to = s.range(&e.buffer, i);
        if (from == to) continue;
        if (out.items.len > 0) try out.append(gpa, '\n');
        const part = try e.buffer.text.dupe(gpa, from, to);
        defer gpa.free(part);
        try out.appendSlice(gpa, part);
    }
    return out.toOwnedSlice(gpa);
}

/// The whole text, in a new allocation.
pub fn text(e: *const Editor, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    return e.buffer.text.dupe(gpa, 0, e.buffer.len());
}

test "selected text: each selection's, in order, one per line; carets give nothing" {
    var e = try Editor.init(testing.allocator, "one two\nthree four\n");
    defer e.deinit();
    const none = try e.selectedText(Buffer.local, testing.allocator);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);

    try e.run(Buffer.local, .{ .select = .{ .tail = 8, .head = 13 } }); // "three"
    try e.run(Buffer.local, .{ .add_cursor_at = .{ .at = 0 } });
    try e.run(Buffer.local, .{ .move = .{ .motion = .word_right, .extend = true } });
    const both = try e.selectedText(Buffer.local, testing.allocator);
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("one\nthree four", both); // the word move extends both
}

const testing = std.testing;

fn expectText(e: *const Editor, want: []const u8) !void {
    const got = try e.text(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "commands edit the buffer without a window" {
    var e = try Editor.init(testing.allocator, "fn main() {\n}\n");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .move = .{ .motion = .line_end } });
    try e.run(me, .{ .insert = .{ .text = "\n    run();" } });
    try expectText(&e, "fn main() {\n    run();\n}\n");
    try e.run(me, .{ .move = .{ .motion = .line_start, .extend = true } });
    try e.run(me, .{ .delete = .{} });
    try expectText(&e, "fn main() {\n\n}\n");
    try e.run(me, .{ .undo = .{} });
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "fn main() {\n}\n");
    try e.run(me, .{ .redo = .{} });
    try expectText(&e, "fn main() {\n    run();\n}\n");
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .insert = .{ .text = "x" } });
    try expectText(&e, "x");
}

test "an agent drives the editor with JSON commands and its own cursors" {
    var e = try Editor.init(testing.allocator, "a\nb\n");
    defer e.deinit();
    const agent: Buffer.Author = 7;
    try e.run(Buffer.local, .{ .move = .{ .motion = .doc_end } }); // the user's cursor at the end
    try e.runJson(agent, "{\"add_cursor\": {}}"); // the agent's: line 0 and 1
    try e.runJson(agent, "{\"insert\": {\"text\": \"// \"}}");
    try expectText(&e, "// a\n// b\n");
    try testing.expectEqual(2, (try e.selectionsOf(agent)).list.items.len);
    try testing.expectEqual(e.buffer.len(), (try e.selectionsOf(Buffer.local)).caret(&e.buffer, 0));
    try e.runJson(agent, "{\"move\": {\"motion\": \"line_end\", \"extend\": true}}");
    try e.runJson(agent, "{\"collapse\": {}}");
    try e.runJson(agent, "{\"select\": {\"tail\": 0, \"head\": 3}}");
    try e.runJson(agent, "{\"delete\": {}}");
    try expectText(&e, "a\n// b\n");
    try e.run(Buffer.local, .{ .undo = .{} }); // the user has nothing to undo
    try e.runJson(agent, "{\"undo\": {}}");
    try expectText(&e, "// a\n// b\n");
    for ([_][]const u8{ "", "{}", "{\"fly\": {}}", "{\"move\": {\"motion\": \"sideways\"}}", "{\"insert\": {}}", "[1]", "{\"undo\": {}, \"redo\": {}}" }) |bad| {
        try testing.expectError(error.InvalidCommand, e.runJson(agent, bad));
    }
    try expectText(&e, "// a\n// b\n");
}

test "an invalid selection is clamped, not trusted" {
    var e = try Editor.init(testing.allocator, "abc");
    defer e.deinit();
    try e.runJson(Buffer.local, "{\"select\": {\"tail\": 1, \"head\": 999999}}");
    try e.run(Buffer.local, .{ .insert = .{ .text = "Z" } });
    try expectText(&e, "aZ");
}

test "moving the caret ends a run of typing: undo takes back the last run" {
    var e = try Editor.init(testing.allocator, "");
    defer e.deinit();
    for ([_][]const u8{ "a", "b" }) |t| try e.run(Buffer.local, .{ .insert = .{ .text = t } });
    try e.run(Buffer.local, .{ .move = .{ .motion = .doc_start } });
    try e.run(Buffer.local, .{ .insert = .{ .text = "X" } });
    try expectText(&e, "Xab");
    try e.run(Buffer.local, .{ .undo = .{} });
    try expectText(&e, "ab");
}

fn rangesOf(e: *Editor, author: Buffer.Author) ![]const [2]usize {
    const s = try e.selectionsOf(author);
    const out = try testing.allocator.alloc([2]usize, s.list.items.len);
    for (out, 0..) |*o, i| {
        const r = s.range(&e.buffer, i);
        o.* = .{ @min(r[0], r[1]), @max(r[0], r[1]) };
    }
    return out;
}

test "Ctrl+D (#469): another author's Ctrl+D doesn't steer mine; a match overlapping a selection isn't added; past max_selections refused" {
    var e = try Editor.init(testing.allocator, "ab ab ab ab ab");
    defer e.deinit();
    const a: Buffer.Author = 1;
    const b: Buffer.Author = 2;
    try (try e.selectionsOf(a)).set(&e.buffer, 0, 0);
    try e.run(a, .{ .add_next_match = .{} }); // [0,2]
    try e.run(a, .{ .add_next_match = .{} }); // [3,5]
    try e.run(a, .{ .skip_match = .{} }); // [3,5] moved to [6,8]
    try (try e.selectionsOf(b)).set(&e.buffer, 0, 0);
    try e.run(b, .{ .add_next_match = .{} }); // b's [0,2]
    try e.run(a, .{ .add_next_match = .{} }); // after a's [6,8]: [9,11]
    const got = try rangesOf(&e, a);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices([2]usize, &.{ .{ 0, 2 }, .{ 6, 8 }, .{ 9, 11 } }, got);

    var o = try Editor.init(testing.allocator, "aaaa");
    defer o.deinit();
    try (try o.selectionsOf(a)).set(&o.buffer, 0, 2);
    try o.run(a, .{ .add_next_match = .{} });
    const got2 = try rangesOf(&o, a);
    defer testing.allocator.free(got2);
    try testing.expectEqualSlices([2]usize, &.{ .{ 0, 2 }, .{ 2, 4 } }, got2);

    const many = try testing.allocator.alloc(u8, 2 * (max_selections + 1));
    defer testing.allocator.free(many);
    for (0..max_selections + 1) |i| {
        many[2 * i] = 'x';
        many[2 * i + 1] = ' ';
    }
    var m = try Editor.init(testing.allocator, many);
    defer m.deinit();
    const ranges = try testing.allocator.alloc([2]usize, max_selections);
    defer testing.allocator.free(ranges);
    for (ranges, 0..) |*r, i| r.* = .{ 2 * i, 2 * i + 1 };
    try (try m.selectionsOf(a)).setAll(&m.buffer, ranges);
    try testing.expectError(error.TooManySelections, m.run(a, .{ .add_next_match = .{} }));
}

test "add_cursor_at adds a cursor where asked, also as JSON" {
    var e = try Editor.init(testing.allocator, "ab\ncd");
    defer e.deinit();
    try e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 3}}");
    try e.run(Buffer.local, .{ .insert = .{ .text = "X" } });
    const t = try e.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Xab\nXcd", t);
}

test "an editor over a rope it takes" {
    var e: Editor = .fromRope(testing.allocator, try Buffer.Rope.init(testing.allocator, "ab"));
    defer e.deinit();
    try e.run(Buffer.local, .{ .insert = .{ .text = "X" } });
    const t = try e.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Xab", t);
}

test "commands from untrusted JSON: a number with a fraction or exponent is refused, never a panic" {
    var e = try Editor.init(std.testing.allocator, "abc");
    defer e.deinit();
    // 2^64 as a float passes std.json's range check and fails @intFromFloat.
    try std.testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 1.8446744073709552e19}}"));
    try std.testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"select\": {\"tail\": 0, \"head\": 1.0}}"));
    try std.testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 1e2}}"));
    try e.runJson(Buffer.local, "{\"add_cursor_at\": {\"at\": 2}}");
}

fn expectSelected(e: *Editor, author: Buffer.Author, want: []const [2]usize) !void {
    const s = try e.selectionsOf(author);
    try testing.expectEqual(want.len, s.list.items.len);
    for (want, 0..) |w, i| {
        const from, const to = s.range(&e.buffer, i);
        try testing.expectEqual(w, [2]usize{ from, to });
    }
}

test "find selects the next match from the caret; next and previous wrap" {
    var e = try Editor.init(testing.allocator, "cat dog cat dog");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .move = .{ .motion = .right } });
    try e.run(me, .{ .find = .{ .query = "CAT" } });
    try expectSelected(&e, me, &.{.{ 8, 11 }});
    try e.run(me, .{ .find_next = .{} });
    try expectSelected(&e, me, &.{.{ 0, 3 }}); // wrapped
    try e.run(me, .{ .find_previous = .{} });
    try expectSelected(&e, me, &.{.{ 8, 11 }});
    try e.run(me, .{ .find = .{ .query = "d.g", .regex = true } });
    try expectSelected(&e, me, &.{.{ 12, 15 }});
    try testing.expectError(error.InvalidPattern, e.run(me, .{ .find = .{ .query = "(", .regex = true } }));
}

test "a find that found nothing doesn't select text typed later" {
    var e = try Editor.init(testing.allocator, "abc ");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .find = .{ .query = "zz" } });
    try e.run(me, .{ .move = .{ .motion = .doc_end } });
    try e.run(me, .{ .insert = .{ .text = "zz" } });
    _ = try e.syncFind();
    try expectSelected(&e, me, &.{.{ 6, 6 }});
}

test "select all matches: one selection each, typing edits them all" {
    var e = try Editor.init(testing.allocator, "x = 1; x = 2; xx = 3;");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .find = .{ .query = "x", .whole_word = true, .case_sensitive = true } });
    try e.run(me, .{ .select_all_matches = .{} });
    try expectSelected(&e, me, &.{ .{ 0, 1 }, .{ 7, 8 } });
    try e.run(me, .{ .insert = .{ .text = "y" } });
    try expectText(&e, "y = 1; y = 2; xx = 3;");
}

test "replace: the selected match, then on to the next; replace all as one undo step, with groups" {
    var e = try Editor.init(testing.allocator, "a=1 b=2 c=3");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .find = .{ .query = "(\\w)=(\\d)", .regex = true } });
    try expectSelected(&e, me, &.{.{ 0, 3 }});
    try e.run(me, .{ .replace = .{ .with = "$2:$1" } });
    try expectText(&e, "1:a b=2 c=3");
    try expectSelected(&e, me, &.{.{ 4, 7 }}); // the next
    // Not on a match: replace only moves to the next.
    try e.run(me, .{ .select = .{ .tail = 0, .head = 0 } });
    try e.run(me, .{ .replace = .{ .with = "!" } });
    try expectText(&e, "1:a b=2 c=3");
    try expectSelected(&e, me, &.{.{ 4, 7 }});
    try e.run(me, .{ .replace_all = .{ .with = "<$0>" } });
    try expectText(&e, "1:a <b=2> <c=3>");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "1:a b=2 c=3");
    // With nothing to find, they do nothing.
    var plain = try Editor.init(testing.allocator, "abc");
    defer plain.deinit();
    try plain.run(me, .{ .find_next = .{} });
    try plain.run(me, .{ .replace_all = .{ .with = "x" } });
    try expectText(&plain, "abc");
}

test "decorate: an agent's items as JSON, three levels deep; clear_decorations drops them" {
    var e = try Editor.init(testing.allocator, "let x = 1");
    defer e.deinit();
    try e.runJson(7, "{\"decorate\": {\"source\": \"a\", \"items\": [{\"from\": 0, \"to\": 3, \"tone\": \"error\", \"message\": \"no\"}, {\"from\": 4, \"to\": 5}]}}");
    var it = e.decorations.in(0, e.buffer.len());
    const first = it.next().?;
    try testing.expectEqual(.@"error", first.tone);
    try testing.expectEqualStrings("no", first.message);
    try testing.expectEqual(4, it.next().?.start);
    try testing.expectEqual(null, it.next());
    try e.runJson(7, "{\"clear_decorations\": {\"source\": \"a\"}}");
    try testing.expect(!e.decorations.any());
}

test "decorate from untrusted JSON: a float in an item, nesting past the limit, a bad tone are refused" {
    var e = try Editor.init(testing.allocator, "abc");
    defer e.deinit();
    for ([_][]const u8{
        "{\"decorate\": {\"source\": \"a\", \"items\": [{\"from\": 1.8446744073709552e19, \"to\": 1}]}}",
        "{\"decorate\": {\"source\": \"a\", \"items\": [{\"from\": 0, \"to\": 1e2}]}}",
        "{\"decorate\": {\"source\": \"a\", \"items\": [{\"from\": 0, \"to\": 1, \"tone\": \"red\"}]}}",
        "{\"decorate\": {\"source\": \"a\", \"items\": [{\"from\": 0, \"to\": 1, \"message\": {\"a\": [[[[1]]]]}}]}}",
        "{\"decorate\": {\"source\": \"a\", \"items\": [{\"from\": -1, \"to\": 1}]}}",
    }) |bad| try testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, bad));
    try testing.expect(!e.decorations.any());
}

// Selection commands (#3).

/// The buffer's text with `[` `]` around each of `author`'s selections
/// and `|` at carets.
fn expectMarked(e: *Editor, author: Buffer.Author, want: []const u8) !void {
    const s = try e.selectionsOf(author);
    const t = try e.text(testing.allocator);
    defer testing.allocator.free(t);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var i: usize = 0;
    for (0..s.list.items.len) |k| {
        const from, const to = s.range(&e.buffer, k);
        try out.appendSlice(testing.allocator, t[i..from]);
        if (from == to) try out.append(testing.allocator, '|') else {
            try out.append(testing.allocator, '[');
            try out.appendSlice(testing.allocator, t[from..to]);
            try out.append(testing.allocator, ']');
        }
        i = to;
    }
    try out.appendSlice(testing.allocator, t[i..]);
    try testing.expectEqualStrings(want, out.items);
}

/// Runs `command` as the local user; its summary.
fn summarize(e: *Editor, command: Command) !Summary {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got = try e.runSummary(arena.allocator(), Buffer.local, command);
    got.preview = &.{};
    return got;
}

test "select_matches: every match inside each selection; carets and empty matches give none" {
    var e = try Editor.init(testing.allocator, "a=1, b=2; c");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 0, .head = 8 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 10 } }); // a caret: nothing in it
    const sum = try summarize(&e, .{ .select_matches = .{ .pattern = "\\w+" } });
    try testing.expectEqual(Summary{ .selections_before = 2, .selections = 4 }, sum);
    try expectMarked(&e, me, "[a]=[1], [b]=[2]; c");
    // A match running past a selection's end is cut there.
    try e.run(me, .{ .select = .{ .tail = 0, .head = 6 } });
    try e.run(me, .{ .select_matches = .{ .pattern = "\\w+" } });
    try expectMarked(&e, me, "[a]=[1], [b]=2; c");
    // Nothing found, or only empty matches: refused, selections kept.
    try testing.expectError(error.NothingLeft, e.run(me, .{ .select_matches = .{ .pattern = "x*" } }));
    try expectMarked(&e, me, "[a]=[1], [b]=2; c");
    try testing.expectError(error.InvalidPattern, e.run(me, .{ .select_matches = .{ .pattern = "(" } }));
}

test "selection commands with no pattern use the find query; without one, InvalidPattern" {
    var e = try Editor.init(testing.allocator, "cat dog cat");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select_all = .{} });
    try testing.expectError(error.InvalidPattern, e.run(me, .{ .select_matches = .{} }));
    try e.run(me, .{ .find = .{ .query = "CAT" } }); // not case-sensitive, as the bar
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .select_matches = .{} });
    try expectMarked(&e, me, "[cat] dog [cat]");
}

test "split_selections: the pieces between matches, empty ones dropped" {
    var e = try Editor.init(testing.allocator, "a, b,,c  x");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 0, .head = 7 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 9 } });
    try e.run(me, .{ .split_selections = .{ .pattern = ",\\s*" } });
    try expectMarked(&e, me, "[a], [b],,[c]  |x");
    // No match: whole.
    try e.run(me, .{ .split_selections = .{ .pattern = ";" } });
    try expectMarked(&e, me, "[a], [b],,[c]  |x");
}

test "split_lines: a selection per line, line breaks left out; carets stay" {
    var e = try Editor.init(testing.allocator, "ab\r\ncd\n\nef\ngh");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 1, .head = 12 } }); // b ... g
    try e.run(me, .{ .add_cursor_at = .{ .at = 14 } });
    const sum = try summarize(&e, .{ .split_lines = .{} });
    try testing.expectEqual(Summary{ .selections_before = 2, .selections = 6 }, sum);
    try expectMarked(&e, me, "a[b]\r\n[cd]\n|\n[ef]\n[g]h|");
    // Ending right after a line break: no empty selection after it.
    try e.run(me, .{ .select = .{ .tail = 0, .head = 4 } });
    try e.run(me, .{ .split_lines = .{} });
    try expectMarked(&e, me, "[ab]\r\ncd\n\nef\ngh");
}

test "keep_matching and drop_matching" {
    var e = try Editor.init(testing.allocator, "TODO a\nb\nTODO c\n");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .split_lines = .{} });
    const kept = try summarize(&e, .{ .keep_matching = .{ .pattern = "TODO" } });
    try testing.expectEqual(Summary{ .selections_before = 3, .selections = 2 }, kept);
    try expectMarked(&e, me, "[TODO a]\nb\n[TODO c]\n");
    try e.run(me, .{ .drop_matching = .{ .pattern = "c$" } }); // $: the selection's end
    try expectMarked(&e, me, "[TODO a]\nb\nTODO c\n");
    try testing.expectError(error.NothingLeft, e.run(me, .{ .drop_matching = .{ .pattern = "TODO" } }));
    try expectMarked(&e, me, "[TODO a]\nb\nTODO c\n");
}

test "anchors inside a selection: the text before it is real, its end is the end" {
    var e = try Editor.init(testing.allocator, "foobar foo");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 3, .head = 10 } }); // "bar foo"
    try e.run(me, .{ .select_matches = .{ .pattern = "\\b\\w+" } }); // "bar" isn't a word start
    try expectMarked(&e, me, "foobar [foo]");
    try e.run(me, .{ .select = .{ .tail = 0, .head = 3 } }); // "foo" of foobar
    try e.run(me, .{ .select_matches = .{ .pattern = "o$" } });
    try expectMarked(&e, me, "fo[o]bar foo");
}

test "past max_selections: refused, nothing changed" {
    const gpa = testing.allocator;
    const n = max_selections + 10;
    const lines_text = try gpa.alloc(u8, n * 2);
    defer gpa.free(lines_text);
    for (0..n) |i| @memcpy(lines_text[i * 2 ..][0..2], "a\n");
    var e = try Editor.init(gpa, lines_text);
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select_all = .{} });
    try testing.expectError(error.TooManySelections, e.run(me, .{ .split_lines = .{} }));
    try testing.expectError(error.TooManySelections, e.run(me, .{ .select_matches = .{ .pattern = "a" } }));
    try testing.expectEqual(1, (try e.selectionsOf(me)).list.items.len);
    try testing.expectEqual(0, e.buffer.log.items.len);
}

test "an agent's selection commands leave the user's selections alone" {
    var e = try Editor.init(testing.allocator, "x y z");
    defer e.deinit();
    const agent: Buffer.Author = 7;
    try e.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 3 } });
    try e.runJson(agent, "{\"select_all\": {}}");
    try e.runJson(agent, "{\"select_matches\": {\"pattern\": \"\\\\w\"}}");
    try e.runJson(agent, "{\"upper_case\": {}}");
    try expectText(&e, "X Y Z");
    try expectMarked(&e, Buffer.local, "X [Y] Z");
    try testing.expectEqual(3, (try e.selectionsOf(agent)).list.items.len);
}

test "replace_in_selections: matches inside the selections only, one undo step; preview changes nothing" {
    var e = try Editor.init(testing.allocator, "a=1 b=2 c=3");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 0, .head = 7 } }); // not c=3
    const changes_before = e.buffer.changes;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const preview = try e.runSummary(arena.allocator(), me, .{ .replace_in_selections = .{ .pattern = "(\\w)=(\\d)", .with = "$2=$1", .preview = true } });
    try testing.expectEqual(2, preview.changed);
    try testing.expectEqual(2, preview.preview.len);
    try testing.expectEqualStrings("b=2", preview.preview[1].old);
    try testing.expectEqualStrings("2=b", preview.preview[1].new);
    try testing.expectEqual(4, preview.preview[1].from);
    try expectText(&e, "a=1 b=2 c=3");
    try testing.expectEqual(changes_before, e.buffer.changes);
    const sum = try summarize(&e, .{ .replace_in_selections = .{ .pattern = "(\\w)=(\\d)", .with = "$2=$1" } });
    try testing.expectEqual(2, sum.changed);
    try expectMarked(&e, me, "[1=a 2=b] c=3"); // the selection covers what replaced its text
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "a=1 b=2 c=3");
    try testing.expectError(error.InvalidPattern, e.run(me, .{ .replace_in_selections = .{ .pattern = "[", .with = "" } }));
}

test "replace_in_selections preview: at most max_preview edits, the full count" {
    const gpa = testing.allocator;
    const t = try gpa.alloc(u8, max_preview * 3);
    defer gpa.free(t);
    @memset(t, 'x');
    var e = try Editor.init(gpa, t);
    defer e.deinit();
    try e.run(Buffer.local, .{ .select_all = .{} });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sum = try e.runSummary(arena.allocator(), Buffer.local, .{ .replace_in_selections = .{ .pattern = "x", .with = "y", .preview = true } });
    try testing.expectEqual(max_preview * 3, sum.changed);
    try testing.expectEqual(max_preview, sum.preview.len);
}

test "case and trim: each selection, one undo step; typing after is a step of its own" {
    var e = try Editor.init(testing.allocator, "  hello wORLD-foo \nstraße");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 0, .head = 18 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 19 } });
    try e.run(me, .{ .move = .{ .motion = .line_end, .extend = true } });
    try testing.expectEqual(2, (try summarize(&e, .{ .title_case = .{} })).changed);
    try expectText(&e, "  Hello World-Foo \nStraße");
    try e.run(me, .{ .upper_case = .{} });
    try expectText(&e, "  HELLO WORLD-FOO \nSTRAßE");
    try e.run(me, .{ .trim_selections = .{} });
    try expectMarked(&e, me, "[HELLO WORLD-FOO]\n[STRAßE]");
    try e.run(me, .{ .lower_case = .{} });
    try e.run(me, .{ .move = .{ .motion = .line_end } });
    try e.run(me, .{ .insert = .{ .text = "!" } });
    try expectText(&e, "hello world-foo!\nstraße!");
    for ([_][]const u8{ "hello world-foo\nstraße", "HELLO WORLD-FOO\nSTRAßE", "  HELLO WORLD-FOO \nSTRAßE", "  Hello World-Foo \nStraße", "  hello wORLD-foo \nstraße" }) |want| {
        try e.run(me, .{ .undo = .{} });
        try expectText(&e, want);
    }
}

test "sort, unique, reverse, rotate: one selection's lines, or several selections' texts" {
    var e = try Editor.init(testing.allocator, "b\n10\na\n9\na\n");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .sort_selections = .{} });
    try expectText(&e, "10\n9\na\na\nb\n");
    try e.run(me, .{ .sort_selections = .{ .numeric = true, .reverse = true } });
    try expectText(&e, "10\n9\na\na\nb\n");
    try e.run(me, .{ .sort_selections = .{ .numeric = true } });
    try expectText(&e, "9\n10\na\na\nb\n");
    try e.run(me, .{ .unique_selections = .{} });
    try expectText(&e, "9\n10\na\nb\n");
    try e.run(me, .{ .reverse_selections = .{} });
    try expectText(&e, "b\na\n10\n9\n");
    try e.run(me, .{ .rotate_selections = .{} });
    try expectText(&e, "9\nb\na\n10\n");
    // Several selections: their texts among themselves.
    try e.run(me, .{ .split_lines = .{} });
    try e.run(me, .{ .rotate_selections = .{ .backward = true } });
    try expectMarked(&e, me, "[b]\n[a]\n[10]\n[9]\n");
    try e.run(me, .{ .sort_selections = .{} });
    try expectMarked(&e, me, "[10]\n[9]\n[a]\n[b]\n");
    try e.run(me, .{ .insert = .{ .text = "a" } });
    try e.run(me, .{ .move = .{ .motion = .left, .extend = true } });
    const sum = try summarize(&e, .{ .unique_selections = .{} });
    try testing.expectEqual(Summary{ .selections_before = 4, .selections = 1, .changed = 3 }, sum);
    try expectMarked(&e, me, "[a]\n\n\n\n");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "a\na\na\na\n");
}

test "align: the n-th selection of each line starts in one column, tabs as drawn" {
    var e = try Editor.init(testing.allocator, "a b c\n\tx y\nlong_name z w");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 2, .head = 3 } }); // b
    for ([_]usize{ 4, 7, 9, 21, 23 }) |at| try e.run(me, .{ .add_cursor_at = .{ .at = at } });
    try e.run(me, .{ .align_selections = .{} });
    try expectMarked(&e, me, "a         [b] |c\n\t      |x |y\nlong_name |z |w");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "a b c\n\tx y\nlong_name z w");
}

test "align: a tab after a padded selection is measured where the padding puts it (review)" {
    var e = try Editor.init(testing.allocator, "xy\tz\nxxxy\tz");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select = .{ .tail = 1, .head = 1 } });
    for ([_]usize{ 3, 8, 10 }) |at| try e.run(me, .{ .add_cursor_at = .{ .at = at } });
    try e.run(me, .{ .align_selections = .{} });
    try expectMarked(&e, me, "x  |y\t|z\nxxx|y\t|z");
}

test "replace in selections: past max_selections matches refused, nothing changed (review)" {
    const n = max_selections + 1;
    const many = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(many);
    @memset(many, 'a');
    var e = try Editor.init(testing.allocator, many);
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select_all = .{} });
    try testing.expectError(error.TooManySelections, e.run(me, .{ .replace_in_selections = .{ .pattern = ".", .with = "" } }));
    try testing.expectEqual(0, e.buffer.log.items.len);
    try testing.expectEqual(n, e.buffer.len());
}

test "number: each selection and caret, zeros in front, a step; overflow refused" {
    var e = try Editor.init(testing.allocator, "x\nx\nx\n");
    defer e.deinit();
    const me = Buffer.local;
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .split_lines = .{} });
    try e.run(me, .{ .number_selections = .{ .start = 9, .step = -2, .width = 3 } });
    try expectMarked(&e, me, "[009]\n[007]\n[005]\n");
    try e.run(me, .{ .move = .{ .motion = .line_end } });
    try e.run(me, .{ .number_selections = .{} });
    try expectText(&e, "0091\n0072\n0053\n");
    try testing.expectError(error.TooLarge, e.run(me, .{ .number_selections = .{ .start = std.math.maxInt(i64) } }));
    try expectText(&e, "0091\n0072\n0053\n");
}

test "transforms past the byte limit are refused, nothing changed" {
    var e = try Editor.init(testing.allocator, "abcdef");
    defer e.deinit();
    e.transform_limit = 4;
    try e.run(Buffer.local, .{ .select_all = .{} });
    try testing.expectError(error.TooLarge, e.run(Buffer.local, .{ .upper_case = .{} }));
    try testing.expectError(error.TooLarge, e.run(Buffer.local, .{ .sort_selections = .{} }));
    try expectText(&e, "abcdef");
}

test "a summary in words" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("2 selections, now 30", describe(.{ .selections_before = 2, .selections = 30 }, .{ .split_lines = .{} }, &buf));
    try testing.expectEqualStrings("Replaced 41", describe(.{ .selections_before = 1, .selections = 1, .changed = 41 }, .{ .replace_in_selections = .{} }, &buf));
    try testing.expectEqualStrings("Would replace 3", describe(.{ .selections_before = 1, .selections = 1, .changed = 3 }, .{ .replace_in_selections = .{ .preview = true } }, &buf));
    try testing.expectEqualStrings("Removed 3 duplicates; 4 selections, now 1", describe(.{ .selections_before = 4, .selections = 1, .changed = 3 }, .{ .unique_selections = .{} }, &buf));
    try testing.expectEqualStrings("Nothing changed", describe(.{ .selections_before = 1, .selections = 1 }, .{ .upper_case = .{} }, &buf));
    try testing.expectEqualStrings("Upper-cased 2", describe(.{ .selections_before = 2, .selections = 2, .changed = 2 }, .{ .upper_case = .{} }, &buf));
    try testing.expectEqualStrings("Moved 5", describe(.{ .selections_before = 1, .selections = 1, .changed = 5 }, .{ .sort_selections = .{} }, &buf));
    try testing.expect(summarizes(.{ .number_selections = .{} }));
    try testing.expect(!summarizes(.{ .previous_problem = .{} }));
}

test "selection commands from JSON, with their defaults" {
    var e = try Editor.init(testing.allocator, "b a");
    defer e.deinit();
    try e.runJson(Buffer.local, "{\"select_all\": {}}");
    try e.runJson(Buffer.local, "{\"split_selections\": {\"pattern\": \" \"}}");
    try e.runJson(Buffer.local, "{\"sort_selections\": {}}");
    try e.runJson(Buffer.local, "{\"number_selections\": {\"start\": 0, \"width\": 2}}");
    try expectText(&e, "00 01");
    try testing.expectError(error.InvalidCommand, e.runJson(Buffer.local, "{\"number_selections\": {\"width\": 300}}"));
}

test "selection commands run out of memory cleanly" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var e = try Editor.init(gpa, "b=1\na=2\n");
            defer e.deinit();
            try e.run(Buffer.local, .{ .select_all = .{} });
            try e.run(Buffer.local, .{ .split_lines = .{} });
            try e.run(Buffer.local, .{ .replace_in_selections = .{ .pattern = "(\\w)=(\\d)", .with = "$2=$1" } });
            try e.run(Buffer.local, .{ .sort_selections = .{} });
            try e.run(Buffer.local, .{ .select_matches = .{ .pattern = "\\d" } });
            try e.run(Buffer.local, .{ .align_selections = .{} });
            try e.run(Buffer.local, .{ .number_selections = .{} });
            try e.run(Buffer.local, .{ .unique_selections = .{} });
        }
    }.run, .{});
}

test "merge conflicts (#429): accept current, incoming or both, each one undo step; refused away from one" {
    const src = "a\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> feat\nb\n";
    const me = Buffer.local;
    inline for (.{
        .{ Command{ .accept_current = .{} }, "a\nours\nb\n" },
        .{ Command{ .accept_incoming = .{} }, "a\ntheirs\nb\n" },
        .{ Command{ .accept_both = .{} }, "a\nours\ntheirs\nb\n" },
    }) |w| {
        var e = try Editor.init(testing.allocator, src);
        defer e.deinit();
        try e.run(me, .{ .select = .{ .tail = 20, .head = 20 } }); // in "ours"
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const sum = try e.runSummary(arena.allocator(), me, w[0]);
        try testing.expectEqual(1, sum.changed);
        try expectText(&e, w[1]);
        // The caret where the block was.
        try testing.expectEqual(2, (try e.selectionsOf(me)).caret(&e.buffer, 0));
        try e.run(me, .{ .undo = .{} });
        try expectText(&e, src);
        // Away from a block: refused, nothing changed.
        try e.run(me, .{ .select = .{ .tail = 0, .head = 0 } });
        try testing.expectError(error.NoConflict, e.run(me, w[0]));
        try expectText(&e, src);
    }
}

test "merge conflicts (#429): every block holding a caret, in one step; next and previous wrap" {
    const one = "<<<<<<< a\nx\n=======\ny\n>>>>>>> b\n";
    const src = one ++ "mid\n" ++ one ++ "end";
    var e = try Editor.init(testing.allocator, src);
    defer e.deinit();
    const me = Buffer.local;
    const second = one.len + 4;
    try e.run(me, .{ .next_conflict = .{} });
    try testing.expectEqual(second, (try e.selectionsOf(me)).caret(&e.buffer, 0));
    try e.run(me, .{ .next_conflict = .{} });
    try testing.expectEqual(0, (try e.selectionsOf(me)).caret(&e.buffer, 0));
    try e.run(me, .{ .previous_conflict = .{} });
    try testing.expectEqual(second, (try e.selectionsOf(me)).caret(&e.buffer, 0));
    // A caret in each (two in the first: it's resolved once).
    try e.run(me, .{ .select = .{ .tail = 1, .head = 1 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 3 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = second + 12 } });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sum = try e.runSummary(arena.allocator(), me, .{ .accept_incoming = .{} });
    try testing.expectEqual(2, sum.changed);
    try expectText(&e, "y\nmid\ny\nend");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, src);
    // None in the text: next does nothing.
    var plain = try Editor.init(testing.allocator, "abc");
    defer plain.deinit();
    try plain.run(me, .{ .select = .{ .tail = 1, .head = 1 } });
    try plain.run(me, .{ .next_conflict = .{} });
    try testing.expectEqual(1, (try plain.selectionsOf(me)).caret(&plain.buffer, 0));
}

test "toggle line comment (#557): at the block's smallest indentation, blank lines left; again uncomments; tabs, CRLF" {
    const me = Buffer.local;
    inline for (.{
        .{ "a\n  b\n\n  c\n", "// a\n//   b\n\n//   c\n" },
        .{ "\tif x\n\t\ty\n", "\t// if x\n\t// \ty\n" },
        .{ "a\r\nb\r\n", "// a\r\n// b\r\n" },
        // Mixed: commented all over again.
        .{ "// a\nb\n", "// // a\n// b\n" },
    }) |w| {
        var e = try Editor.init(testing.allocator, w[0]);
        defer e.deinit();
        e.comments = .{ .line = "//" };
        try e.run(me, .{ .select_all = .{} });
        try e.run(me, .{ .toggle_line_comment = .{} });
        try expectText(&e, w[1]);
        try e.run(me, .{ .undo = .{} });
        try expectText(&e, w[0]);
    }
    // Uncommented, the space after the marker too; one without it.
    var e = try Editor.init(testing.allocator, "//a\n  // b\n\n");
    defer e.deinit();
    e.comments = .{ .line = "//" };
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .toggle_line_comment = .{} });
    try expectText(&e, "a\n  b\n\n");
    // Only blank lines: nothing.
    try e.run(me, .{ .select = .{ .tail = 7, .head = 8 } });
    try e.run(me, .{ .toggle_line_comment = .{} });
    try expectText(&e, "a\n  b\n\n");
}

test "toggle line comment (#557): several carets each their own block, one undo step; a selection ending at a line's start leaves that line; the caret stays on its text" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "abc\nb\nc\nd\n");
    defer e.deinit();
    e.comments = .{ .line = "#" };
    try e.run(me, .{ .select = .{ .tail = 1, .head = 1 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 6 } }); // at "c"
    try e.run(me, .{ .toggle_line_comment = .{} });
    try expectText(&e, "# abc\nb\n# c\nd\n");
    try testing.expectEqual(3, (try e.selectionsOf(me)).caret(&e.buffer, 0));
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "abc\nb\nc\nd\n");
    // "b\n" selected whole: only line 2.
    try e.run(me, .{ .select = .{ .tail = 4, .head = 6 } });
    try e.run(me, .{ .toggle_line_comment = .{} });
    try expectText(&e, "abc\n# b\nc\nd\n");
}

test "toggle comments (#557): no marker refused, nothing changed" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "a\n");
    defer e.deinit();
    try testing.expectError(error.NoCommentMarker, e.run(me, .{ .toggle_line_comment = .{} }));
    e.comments = .{ .line = "#" };
    try testing.expectError(error.NoCommentMarker, e.run(me, .{ .toggle_block_comment = .{} }));
    try expectText(&e, "a\n");
}

test "toggle block comment (#557): a selection wrapped and unwrapped; an empty one its line's text" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "x = 1;\n  foo();\n");
    defer e.deinit();
    e.comments = .{ .line = "//", .block = .{ "/*", "*/" } };
    try e.run(me, .{ .select = .{ .tail = 4, .head = 5 } });
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "x = /* 1 */;\n  foo();\n");
    try e.run(me, .{ .select = .{ .tail = 4, .head = 11 } });
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "x = 1;\n  foo();\n");
    try e.run(me, .{ .select = .{ .tail = 10, .head = 10 } });
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "x = 1;\n  /* foo(); */\n");
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "x = 1;\n  foo();\n");
    try e.run(me, .{ .undo = .{} });
    try expectText(&e, "x = 1;\n  /* foo(); */\n");
}

test "toggle block comment (#557 review): carets sharing a line wrap it once; a wrapped selection keeps its text selected and unwraps again" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "  foo();\nx = 1;\n");
    defer e.deinit();
    e.comments = .{ .block = .{ "/*", "*/" } };
    try e.run(me, .{ .select = .{ .tail = 3, .head = 3 } });
    try e.run(me, .{ .add_cursor_at = .{ .at = 5 } });
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "  /* foo(); */\nx = 1;\n");
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "  foo();\nx = 1;\n");
    try e.run(me, .{ .select = .{ .tail = 13, .head = 14 } }); // "1"
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "  foo();\nx = /* 1 */;\n");
    const s = try e.selectionsOf(me);
    try testing.expectEqual(.{ 16, 17 }, s.range(&e.buffer, 0));
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "  foo();\nx = 1;\n");
}

test "toggle line comment (#557 review): a language with only block markers wraps each line" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "a\n\n  b\n");
    defer e.deinit();
    e.comments = .{ .block = .{ "<!--", "-->" } };
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .toggle_line_comment = .{} });
    try expectText(&e, "<!-- a -->\n\n  <!-- b -->\n");
    try e.run(me, .{ .select_all = .{} });
    try e.run(me, .{ .toggle_line_comment = .{} });
    try expectText(&e, "a\n\n  b\n");
}

test "toggle block comment (#568 review): a caret in its line's trailing spaces keeps its place through wrapping and unwrapping" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "foo   \n");
    defer e.deinit();
    e.comments = .{ .line = "//", .block = .{ "/*", "*/" } };
    try e.run(me, .{ .select = .{ .tail = 5, .head = 5 } });
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "/* foo */   \n");
    const s = try e.selectionsOf(me);
    try testing.expectEqual(11, s.caret(&e.buffer, 0));
    try e.run(me, .{ .toggle_block_comment = .{} });
    try expectText(&e, "foo   \n");
    try testing.expectEqual(5, (try e.selectionsOf(me)).caret(&e.buffer, 0));
}

test "toggle comments (#568 review): XML's refuse text holding \"--\", line and block alike; nothing changes" {
    const me = Buffer.local;
    var e = try Editor.init(testing.allocator, "<root>a--b</root>\n");
    defer e.deinit();
    e.comments = .{ .line = "", .block = .{ "<!--", "-->" } };
    try e.run(me, .{ .select = .{ .tail = 0, .head = 17 } });
    try testing.expectError(error.CommentWouldBreak, e.run(me, .{ .toggle_block_comment = .{} }));
    try testing.expectError(error.CommentWouldBreak, e.run(me, .{ .toggle_line_comment = .{} }));
    try expectText(&e, "<root>a--b</root>\n");
}
