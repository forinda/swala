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

/// A snippet waiting for the clipboard's text.
pub const Pending = struct { body: []u8, back: usize, asked: bool = false };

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
        if (f) |fr| if (try fr.paste()) |text| return run(v, body, back, text, extra);
        // Read in the next frame's `frame` (or come as a paste event).
        dropPending(v);
        v.snippet_pending = .{ .body = try gpa.dupe(u8, body), .back = back, .asked = f != null };
        return;
    }
    return run(v, body, back, null, extra);
}

/// Each frame: a snippet waiting for the clipboard asks for it (one
/// put in without a frame: a command's, a completion row's).
pub fn frame(v: *View, f: *zui.Ui.Frame) Editor.Error!void {
    const p = &(v.snippet_pending orelse return);
    if (p.asked) return;
    p.asked = true;
    if (try f.paste()) |text| _ = try pasted(v, text);
}

/// The clipboard's text come (null: none): the snippet waiting put in.
pub fn pasted(v: *View, text: ?[]const u8) Editor.Error!bool {
    const p = v.snippet_pending orelse return false;
    v.snippet_pending = null;
    defer v.editor.gpa.free(p.body);
    try run(v, p.body, p.back, text, &.{});
    return true;
}

/// Lets go of a snippet waiting for the clipboard.
pub fn dropPending(v: *View) void {
    const p = v.snippet_pending orelse return;
    v.editor.gpa.free(p.body);
    v.snippet_pending = null;
}

fn run(v: *View, body: []const u8, back: usize, clipboard: ?[]const u8, extra: []const Buffer.Edit) Editor.Error!void {
    const doc = v.document;
    const name = if (doc) |d| (if (d.isUntitled()) "" else std.fs.path.basename(d.path)) else "";
    const io = if (v.project.background) |bg| bg.io else null;
    const now: ?i64 = if (io) |i| std.Io.Clock.real.now(i).toSeconds() else null;
    const zone: i16 = if (now) |t| @import("../git/commit.zig").localZone(t) else 0;
    try v.run(.{ .expand_snippet = .{ .body = body, .back = back, .file_name = name, .clipboard = clipboard, .now_s = now, .zone_min = zone, .crlf = if (doc) |d| d.eol == .crlf else false, .extra = extra } });
}

/// A key while a snippet is being filled in: whether it took it.
/// Escape ends it and goes on (Vim leaves insert mode too).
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
        .escape => if (mods == 0) try v.run(.{ .end_snippet = .{} }),
        else => {},
    }
    return false;
}

/// Where the snippet being filled in is, for the text's node: "Snippet,
/// tab stop 2 of 3"; null when none is.
pub fn where(v: *const View, buf: []u8) ?[]const u8 {
    const se = snippet_session.of(v.editor, Buffer.local) orelse return null;
    const p = se.place();
    return std.fmt.bufPrint(buf, "Snippet, tab stop {d} of {d}", .{ p.stop, p.of }) catch null;
}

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
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "Snippet", .placeholder = if (items.len == 0) "No snippets for this file's language" else "Insert a snippet", .return_focus = v.palette_return }) orelse return;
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
