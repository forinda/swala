// SPDX-License-Identifier: MIT

//! Snippets in the window (#558): `insert_snippet` (by name, else the
//! palette's `.snippets` list of those offered in the shown file's
//! language), the snippets as completion rows (`rows`), and the keys of
//! a snippet being filled in: Tab and Shift+Tab its tab stops, Escape
//! ends it (`key`, before the keymap's, after completion's). A body
//! using `$CLIPBOARD` waits for the clipboard's text (zui's paste is
//! read in the background), else its default. The snippets themselves
//! are `snippets.zig`'s, set by the app (`View.snippet_set`).

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");
const Buffer = Editor.Buffer;
const snippet = @import("../snippet.zig");
const snippets = @import("../snippets.zig");
const snippet_session = @import("../snippet_session.zig");

/// A snippet waiting for the clipboard's text: put in only where it was
/// asked for, the text, the file and the caret as they were.
pub const Pending = struct {
    arena: std.heap.ArenaAllocator,
    body: []const u8,
    back: usize,
    extra: []const Buffer.Edit,
    /// The read was asked for (else the next frame asks).
    asked: bool = false,
    /// When it was asked (`Frame.time_ms`); past `wait_ms` its default.
    since_ms: i64 = 0,
    doc: ?*const @import("../Document.zig"),
    changes: usize,
    /// Every selection as it was (`selectionsHash`).
    selections: u64,
};

/// How long a snippet waits for the clipboard before using
/// `$CLIPBOARD`'s default (an empty clipboard sends no answer).
pub const wait_ms = 1000;

/// The shown file's language names (plain text: none).
pub fn languageOf(v: *const View) []const []const u8 {
    const sy = v.syntax orelse return &.{};
    return sy.highlights.language.names;
}

/// The snippets offered in the shown file, in the set's order.
pub fn offered(v: *const View, gpa: std.mem.Allocator, out: *std.ArrayList(*const snippets.Snippet)) error{OutOfMemory}!void {
    const set = v.snippet_set orelse return;
    try set.forLanguage(gpa, languageOf(v), out);
}

/// Puts `body` in at the selections (replacing `back` bytes before each
/// too), as the person; one using `$CLIPBOARD` read first, waiting
/// when the read is in the background.
pub fn expand(v: *View, f: ?*zui.Ui.Frame, body: []const u8, back: usize) Editor.Error!void {
    return expandWith(v, f, body, back, &.{});
}

/// `expand` with `extra` edits in the same undo step (a completion's
/// imports; not kept while waiting for the clipboard).
pub fn expandWith(v: *View, f: ?*zui.Ui.Frame, body: []const u8, back: usize, extra: []const Buffer.Edit) Editor.Error!void {
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diag: snippet.Diagnostic = .{};
    const p = snippet.parse(arena.allocator(), body, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSnippet => {
            v.say(.warning, "Not a snippet: {s} (column {d})", .{ diag.why, diag.column });
            return;
        },
    };
    if (snippet.uses(p, "CLIPBOARD")) {
        if (f) |fr| if (try fr.paste()) |text| return run(v, Buffer.local, body, back, text, extra);
        // Read in the next frame's `frame` (or come as a paste event).
        dropPending(v);
        var pa: std.heap.ArenaAllocator = .init(gpa);
        errdefer pa.deinit();
        const pal = pa.allocator();
        const kept = try pal.alloc(Buffer.Edit, extra.len);
        for (kept, extra) |*k, x| k.* = .{ .from = x.from, .to = x.to, .text = try pal.dupe(u8, x.text) };
        const kept_body = try pal.dupe(u8, body);
        // The arena copied last: it holds what was allocated above.
        v.snippet_pending = .{ .arena = pa, .body = kept_body, .back = back, .extra = kept, .asked = f != null, .since_ms = if (f) |fr| fr.time_ms else 0, .doc = v.document, .changes = v.editor.buffer.changes, .selections = selectionsHash(v) };
        if (f) |fr| fr.redrawIn(wait_ms);
        return;
    }
    return run(v, Buffer.local, body, back, null, extra);
}

fn caretOf(v: *View) usize {
    return (v.editor.selectionsOf(Buffer.local) catch return 0).caret(&v.editor.buffer, 0);
}

/// Every selection's ends, hashed: whether any moved (#568 review).
fn selectionsHash(v: *View) u64 {
    const s = v.editor.selectionsOf(Buffer.local) catch return 0;
    var h: std.hash.Wyhash = .init(0);
    h.update(std.mem.asBytes(&s.list.items.len));
    for (0..s.list.items.len) |i| {
        const r = s.range(&v.editor.buffer, i);
        h.update(std.mem.asBytes(&r[0]));
        h.update(std.mem.asBytes(&r[1]));
        const c = s.caret(&v.editor.buffer, i);
        h.update(std.mem.asBytes(&c));
    }
    return h.final();
}

/// Each frame: a snippet waiting for the clipboard asks for it (one
/// put in without a frame: a command's, a completion row's), or past
/// `wait_ms` goes in with `$CLIPBOARD`'s default.
pub fn frame(v: *View, f: *zui.Ui.Frame) Editor.Error!void {
    const p = &(v.snippet_pending orelse return);
    if (!p.asked) {
        p.asked = true;
        p.since_ms = f.time_ms;
        if (try f.paste()) |text| _ = try pasted(v, text) else f.redrawIn(wait_ms);
        return;
    }
    if (f.time_ms -| p.since_ms >= wait_ms) _ = try pasted(v, null) else f.redrawIn(@intCast(wait_ms - (f.time_ms - p.since_ms)));
}

/// The clipboard's text come (null: none): the snippet waiting put in,
/// unless the file, its text or the caret moved meanwhile.
pub fn pasted(v: *View, text: ?[]const u8) Editor.Error!bool {
    var p = v.snippet_pending orelse return false;
    v.snippet_pending = null;
    defer p.arena.deinit();
    if (v.document != p.doc or v.editor.buffer.changes != p.changes or selectionsHash(v) != p.selections) {
        _ = v.toasts.show("Snippet not put in: the text changed while the clipboard was read", .{});
        return true;
    }
    // Something (Settings, an image) shown over the text meanwhile: not
    // put in where it can't be seen (#568 review).
    if (@import("input.zig").textHidden(v)) {
        _ = v.toasts.show("Snippet not put in: the text was hidden while the clipboard was read", .{});
        return true;
    }
    try run(v, Buffer.local, p.body, p.back, text, p.extra);
    return true;
}

/// Lets go of a snippet waiting for the clipboard.
pub fn dropPending(v: *View) void {
    var p = v.snippet_pending orelse return;
    p.arena.deinit();
    v.snippet_pending = null;
}

/// `body` put in as `author`, the shown file's name, the time and its
/// line endings filling it in.
pub fn run(v: *View, author: Buffer.Author, body: []const u8, back: usize, clipboard: ?[]const u8, extra: []const Buffer.Edit) Editor.Error!void {
    const doc = v.document;
    const name = if (doc) |d| (if (d.isUntitled()) "" else std.fs.path.basename(d.path)) else "";
    const io = if (v.project.background) |bg| bg.io else null;
    const now: ?i64 = if (io) |i| std.Io.Clock.real.now(i).toSeconds() else null;
    const zone: i16 = if (now) |t| @import("../git/commit.zig").localZone(t) else 0;
    const cmd: Editor.Command = .{ .expand_snippet = .{ .body = body, .back = back, .file_name = name, .clipboard = clipboard, .now_s = now, .zone_min = zone, .crlf = if (doc) |d| d.eol == .crlf else false, .extra = extra } };
    if (author == Buffer.local) try v.run(cmd) else try v.editor.run(author, cmd);
}

/// A key while a snippet is being filled in: whether it took it.
/// Escape ends it, the selections kept; under Vim it goes on too, so
/// insert mode is left.
pub fn key(v: *View, k: zui.Event.Key) Editor.Error!bool {
    if (!k.pressed or snippet_session.of(v.editor, Buffer.local) == null) return false;
    const mods: u8 = @bitCast(k.mods);
    const shift_only: u8 = @bitCast(zui.Mods{ .shift = true });
    switch (k.sym) {
        .tab => if (mods == 0) {
            try v.run(.{ .next_tab_stop = .{} });
            return true;
        } else if (mods == shift_only) {
            try v.run(.{ .previous_tab_stop = .{} });
            return true;
        },
        .escape => if (mods == 0) {
            try v.run(.{ .end_snippet = .{} });
            return !v.options.vim_mode;
        },
        else => {},
    }
    return false;
}

/// Where the snippet being filled in is, for the text's node: "Snippet,
/// tab stop 2 of 3"; once it ends, "Snippet done" until the caret moves;
/// null otherwise.
pub fn where(v: *View, buf: []u8) ?[]const u8 {
    const caret = caretOf(v);
    // Each group's text asks with its own editor: only the one it was
    // said for hears it end (#568 review).
    const owner = @intFromPtr(v.editor);
    if (snippet_session.of(v.editor, Buffer.local)) |se| {
        v.snippet_said = .{ .on = true, .caret = caret, .key = owner };
        const p = se.place();
        return std.fmt.bufPrint(buf, "Snippet, tab stop {d} of {d}", .{ p.stop, p.of }) catch null;
    }
    if (v.snippet_said.key != owner) return null;
    if (v.snippet_said.on) v.snippet_said = .{ .on = false, .done = true, .caret = caret, .key = owner };
    if (v.snippet_said.done and v.snippet_said.caret == caret) return "Snippet done";
    v.snippet_said.done = false;
    return null;
}

/// What the text's node last said of a snippet (`where`).
pub const Said = struct { on: bool = false, done: bool = false, caret: usize = 0, key: usize = 0 };

/// `insert_snippet` by `name` among those offered; false: none is.
pub fn insertNamed(v: *View, f: ?*zui.Ui.Frame, name: []const u8) Editor.Error!bool {
    const set = v.snippet_set orelse return false;
    const sn = set.byName(languageOf(v), name) orelse return false;
    try expand(v, f, sn.body, 0);
    return true;
}

/// The palette in `.snippets` mode.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    var list: std.ArrayList(*const snippets.Snippet) = .empty;
    defer list.deinit(v.editor.gpa);
    try offered(v, v.editor.gpa, &list);
    const items = try f.arena.alloc(zui.widgets.PaletteItem, list.items.len);
    for (list.items, items) |sn, *it| {
        const pre = if (sn.prefixes.len > 0) sn.prefixes[0] else "";
        it.* = .{ .label = sn.name, .detail = if (sn.description.len > 0) try std.fmt.allocPrint(f.arena, "{s} · {s}", .{ pre, sn.description }) else pre };
    }
    const none = "No snippets here: add them in ~/.config/swala/snippets/ (<language>.json or global.json)";
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = if (items.len == 0) none else "Insert Snippet", .placeholder = if (items.len == 0) none else "Insert a snippet", .return_focus = v.palette_return }) orelse return;
    if (@import("input.zig").textHidden(v)) return; // #568 review
    try expand(v, f, list.items[chosen].body, 0);
}

/// The snippets offered, as JSON: `{"language", "snippets":[{name, prefixes, description, source, body}]}`.
pub fn json(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    var list: std.ArrayList(*const snippets.Snippet) = .empty;
    try offered(v, arena, &list);
    const Row = struct { name: []const u8, prefixes: []const []const u8, description: []const u8, source: []const u8, body: []const u8 };
    const rows = try arena.alloc(Row, list.items.len);
    for (list.items, rows) |sn, *r| r.* = .{ .name = sn.name, .prefixes = sn.prefixes, .description = sn.description, .source = if (sn.source == .plugin) try std.fmt.allocPrint(arena, "plugin:{s}", .{sn.plugin}) else @tagName(sn.source), .body = sn.body };
    const names = languageOf(v);
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .language = if (names.len > 0) names[0] else null, .snippets = rows }, .{})});
}
