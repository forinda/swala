// SPDX-License-Identifier: MIT
//! Go to Line (#193, #347): the palette's `:` list, `:line` or
//! `:line:column`, as VS Code's; `go_to_line` (Ctrl+G) opens it. The line
//! is shown while typed, the caret left where it was until Enter;
//! Escape scrolls back. Lines and columns
//! count from 1, a column in characters; past the end goes to the last
//! line or the line's end. The palette's one row is the query as typed
//! (it always matches itself), what it goes to as its detail.
//!
//! In the find bar Ctrl+G still steps to the next match (zui's find bar
//! takes it, GNOME's way).
// ponytail: zui's find bar has no option to leave Ctrl+G to the app;
// forinda/z-ui#923, then Go to Line from the bar too.

const std = @import("std");
const groups = @import("groups.zig");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");

/// `go_to_line`: the palette opened on the field.
pub fn goToLine(v: *View) Editor.Error!void {
    try v.openPalette(.line);
}

/// Where a query goes: a line and a column, both from 1.
pub const Place = struct { line: usize, column: usize = 1 };

/// `query` read as `line`, `line:column` or `line,column`; null when it
/// isn't one (empty, not digits, 0, too big).
pub fn parse(query: []const u8) ?Place {
    const q = std.mem.trim(u8, query, " \t");
    const cut = std.mem.indexOfAny(u8, q, ":,");
    const line = number(if (cut) |c| q[0..c] else q) orelse return null;
    const column = if (cut) |c| number(q[c + 1 ..]) orelse return null else 1;
    return .{ .line = line, .column = column };
}

fn number(t: []const u8) ?usize {
    const s = std.mem.trim(u8, t, " \t");
    if (s.len == 0) return null;
    const n = std.fmt.parseInt(usize, s, 10) catch return null;
    return if (n == 0) null else n;
}

/// The byte offset `p` names in `v`'s text: the line clamped to the
/// last, the column to the line's end, counted in characters.
pub fn offsetOf(v: *View, p: Place) usize {
    const lines = v.lines.count();
    const i = @min(p.line, @max(1, lines)) - 1;
    const text = &v.editor.buffer.text;
    const to = if (i + 1 < lines) v.lines.start(i + 1) else text.len();
    var at = v.lines.start(i);
    var left = p.column - 1;
    // Leaf by leaf: a character's lead byte says its length, which may
    // run into the next leaf.
    while (left > 0 and at < to) {
        const leaf, const base = text.leafAt(at);
        const end = @min(to, base + leaf.len);
        while (left > 0 and at < end) : (left -= 1) {
            const b = leaf[at - base];
            if (b == '\n' or b == '\r') return at;
            at = @min(to, at + (std.unicode.utf8ByteSequenceLength(b) catch 1));
        }
    }
    return at;
}

/// The palette's row; Enter goes there.
pub fn build(v: *View, f: *zui.Ui.Frame) !bool {
    const opts = @import("palette_prefix.zig").options(v, .line);
    if (v.document == null and v.files != null) {
        const none = [_]zui.widgets.PaletteItem{.{ .label = "No file is shown" }};
        var o = opts;
        o.match_from = v.palette_query.items.len; // shown whatever's typed
        if (try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &none, o) != null) v.say(.info, "No file is shown.", .{});
        return false;
    }
    const lines = @max(1, v.lines.count());
    const q = v.palette_query.items[@min(1, v.palette_query.items.len)..];
    const place = parse(q);
    const detail = if (q.len == 0)
        try std.fmt.allocPrint(f.arena, "Type a line number, 1 to {d}, and a column after a colon", .{lines})
    else if (place) |p|
        try std.fmt.allocPrint(f.arena, "Go to line {d}, column {d}", .{ @min(p.line, lines), p.column })
    else
        "Not a line number";
    const items = [_]zui.widgets.PaletteItem{.{ .label = if (q.len == 0) "Line" else q, .detail = detail }};
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &items, opts) orelse {
        // Shown while typed (drawText scrolls to it, and back after).
        if (v.palette_open) if (place) |p| peek: {
            const key = groups.keyOf(v);
            // Already shown in another group: its scroll is that one's.
            if (v.peek_from != null and v.peek_group != key) break :peek;
            v.peek_line = @min(p.line, lines) - 1;
            v.peek_doc = v.document;
            v.peek_group = key;
        };
        return false;
    };
    _ = chosen;
    const p = place orelse return false;
    v.peek_from = null; // gone to: the scroll stays
    const at = offsetOf(v, p);
    try v.runLocal(.{ .select = .{ .tail = at, .head = at } });
    v.reveal_editor = v.editor;
    return true;
}

test "parse: line, line:column, line,column; anything else none" {
    try std.testing.expectEqual(Place{ .line = 12 }, parse("12").?);
    try std.testing.expectEqual(Place{ .line = 12, .column = 5 }, parse(" 12:5 ").?);
    try std.testing.expectEqual(Place{ .line = 3, .column = 2 }, parse("3,2").?);
    for ([_][]const u8{ "", "0", "x", "12:", "12:0", "-1", "1:2:3", "99999999999999999999999" }) |bad|
        try std.testing.expectEqual(null, parse(bad));
}
