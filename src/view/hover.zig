// SPDX-License-Identifier: MIT

//! What the view says about the caret (#124, out of view.zig): a language
//! server's hover answer in a popup, and the decorations' messages at a
//! place, as read and drawn.

const std = @import("std");
const zui = @import("zui");
const Document = @import("../Document.zig");
const Editor = @import("../Editor.zig");
const Servers = @import("../lsp/Servers.zig");
const Buffer = Editor.Buffer;
const View = @import("../view.zig").View;
const clipTo = @import("draw.zig").clipTo;

/// `show_hover`'s answer for the caret, whole, in a popup by it
/// (Escape or a press outside closes it).
// ponytail: plain text, as the server wrote it (Markdown's marks show);
// taller than 60% of the window, it's cut (no scrolling).
pub fn hoverPopup(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, caret: usize, anchor: zui.DrawList.Rect, text_id: zui.Id) !void {
    if (!sv.hover.popup) return;
    const h = sv.hoverAt(doc, caret) orelse {
        sv.hover.popup = false;
        return;
    };
    const text = try plainHover(f.arena, h.text.?);
    const s = f.scale;
    const pad = @round(f.theme.spacing.sm * s);
    const bar = @round(8 * s);
    const w = @round(@min(f.width * 0.8, 560 * s));
    const c = try zui.widgets.richLabelContent(f, text, &.{}, .{});
    const content_h: f64 = c.height(c.ctx, w - 2 * pad - bar);
    const height: f32 = @floatCast(@round(@min(content_h + 2 * pad, f.height * 0.6)));
    if (try zui.widgets.beginPopup(f, @src(), &sv.hover.popup, anchor, w, height, .{ .role = .tooltip, .label = "Documentation" })) |r| {
        const view: zui.DrawList.Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        const sid = f.id(@src(), 0);
        const sc = try f.state(zui.Scroll, sid);
        const bounds: zui.Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = content_h, .step = 3 * v.geometry.line_h, .bar = bar };
        try sc.update(f, sid, bounds);
        try sc.begin(f, view);
        const res = try zui.widgets.richLabel(f, @src(), .{ .x = view.x, .y = view.y - @as(f32, @floatCast(sc.y)), .w = @max(0, view.w - bar), .h = @floatCast(content_h) }, text, &.{}, .{ .selectable = true });
        try sc.end(f);
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
        v.hover_label = res.id;
        if (v.hover_focus) f.focus(res.id);
        v.hover_focus = false;
        try zui.widgets.endPopup(f);
    }
    // Closed with the keys inside (Escape): back to the text.
    if (!sv.hover.popup) if (f.input) |in| if (in.focused == v.hover_label) f.focus(text_id);
}

/// A hover's text as read and shown: Markdown's code fences left out.
// ponytail: other Markdown marks stay (`**`, `#`); a renderer is #626's.
pub fn plainHover(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOf(u8, text, "```") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "```")) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    return out.items;
}

/// The first line of `text` with words: not blank, not a Markdown code
/// fence ("```zig").
pub fn firstTextLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "```")) continue;
        return line;
    }
    return std.mem.trim(u8, text, " \t\r\n");
}

/// The messages and hints of the decorations at `at`, for screen readers
/// and drawn after the caret's line: "error: expected ';'; hint: = 3",
/// at most `max_message` bytes (the first always, cut if need be).
pub fn decorationsAt(arena: std.mem.Allocator, e: *const Editor, at: usize) error{OutOfMemory}![]const u8 {
    const max = Editor.decoration.max_message;
    var out: std.ArrayList(u8) = .empty;
    var it = e.decorations.in(at, at);
    while (it.next()) |d| {
        for ([_]struct { []const u8, []const u8 }{ .{ @tagName(d.tone), d.message }, .{ "hint", d.hint } }) |part| {
            const word, const text = part;
            if (text.len == 0) continue;
            const sep: []const u8 = if (out.items.len > 0) "; " else "";
            const room = max -| (out.items.len + sep.len + word.len + 2);
            if (room == 0 or (out.items.len > 0 and text.len > room)) return out.items;
            try out.print(arena, "{s}{s}: {s}", .{ sep, word, cutText(text, room) });
        }
    }
    return out.items;
}

/// `text` (valid UTF-8) cut to at most `max` bytes, at a character.
pub fn cutText(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

/// A tone in words, for people: "Error", "Warning"...
pub fn toneWord(t: Editor.decoration.Tone) []const u8 {
    return switch (t) {
        .@"error" => "Error",
        .warning => "Warning",
        .info => "Info",
        .hint => "Hint",
        .highlight => "Note",
    };
}

/// Asks the language server where what's at the caret is defined;
/// the answer opens it (`takeFromServers`). Says so when no server
/// can.
pub fn goToDefinition(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const caret = (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
    if (!try sv.askDefinition(doc, caret)) v.sayServers(sv);
}

/// Asks the language server about what's at the caret; its answer
/// shows in a popup there.
pub fn showHover(v: *View) Editor.Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const caret = (try v.editor.selectionsOf(Buffer.local)).caret(&v.editor.buffer, 0);
    // Open there already: the keys go into it (to select, to copy).
    if (sv.hover.popup and sv.hoverAt(doc, caret) != null) {
        v.hover_focus = true;
        return;
    }
    if (!try sv.askHover(doc, caret, true)) v.sayServers(sv);
}

pub fn hoverOpen(v: *const View) bool {
    return if (v.servers) |sv| sv.hover.popup else false;
}

/// The pointer resting on the text past `View.hover_rest_ms` asks the
/// language server about what's under it; its answer's first line
/// shows as a tooltip by what it's about while the pointer stays on
/// it, or on the tooltip.
// ponytail: one line (zui's tooltip: forinda/z-ui#626); the whole
// text is `show_hover`'s. The rest is timed here, not by zui's
// tooltip (its text comes later: forinda/z-ui#634).
pub fn hoverTip(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, text_view: zui.DrawList.Rect) !void {
    for (f.events) |e| switch (e) {
        .key, .text => v.resting = false,
        else => {},
    };
    const p = f.pointer orelse {
        v.rest_point = null;
        v.hover_tip = null;
        return;
    };
    if (v.rest_point == null or v.rest_point.?.x != p.x or v.rest_point.?.y != p.y) {
        v.rest_point = p;
        v.rest_since = f.time_ms;
        v.resting = true;
    }
    if (p.x < text_view.x or p.x >= text_view.x + text_view.w or p.y < text_view.y or p.y >= text_view.y + text_view.h) {
        v.hover_tip = null;
        return;
    }
    const g = v.geometry;
    const text = &v.editor.buffer.text;
    const row = @floor((@as(f64, p.y) - g.line0_y) / g.line_h);
    const row_y: f32 = @floatCast(g.line0_y + row * g.line_h);
    // The character under the pointer (not the caret place nearest
    // it): half a column to the left, rounded; none past the line's
    // end or below the last line.
    const at = (try v.offsetAt(f, .{ .x = p.x - g.column_w / 2, .y = p.y })).at;
    const ls = text.lineStartAt(at);
    const le = text.lineEndAt(at);
    const on_row = if (text.lineOf(at)) |l| @as(f64, @floatFromInt(l)) == row else true;
    const x_of = struct {
        fn x(vv: *View, o: usize) f32 {
            return vv.geometry.text_x + @as(f32, @floatFromInt(vv.columnOf(undefined, o) catch 0)) * vv.geometry.column_w;
        }
    }.x;
    const on_glyph = on_row and at < le and p.x < x_of(v, at) + 2 * g.column_w;
    const under = if (on_glyph) sv.hoverAt(doc, at) else null;
    if (under) |h| {
        // By what it's about, on this row.
        const a = @max(h.start, ls);
        const b = @min(@max(h.end, a + 1), le);
        const x0 = x_of(v, a);
        const rect: zui.DrawList.Rect = .{ .x = x0, .y = row_y, .w = @max(g.column_w, x_of(v, b) - x0), .h = g.line_h };
        v.hover_tip = if (clipTo(rect, text_view)) |r| .{ .rect = r, .key = @as(u64, h.start) *% 31 +% h.at } else null;
    } else if (v.hover_tip) |t| {
        // Off the row the last one showed on (on the tooltip): kept
        // while that answer stands.
        const h = sv.hoverAt(doc, sv.hover.at);
        if ((p.y >= t.rect.y and p.y < t.rect.y + t.rect.h) or h == null or @as(u64, h.?.start) *% 31 +% h.?.at != t.key) v.hover_tip = null;
    }
    if (v.hover_tip) |t| {
        const h = sv.hoverAt(doc, sv.hover.at).?;
        const first = firstTextLine(h.text.?);
        const said = if (first.len > 120 or first.len < h.text.?.len) try std.mem.concat(f.arena, u8, &.{ cutText(first, 120), "…" }) else first;
        try zui.widgets.tooltip(f, @src(), t.rect, said, .{ .widget = .none, .key = t.key, .delay_ms = 0 });
        return;
    }
    // Not while `show_hover` waits or shows.
    if (!on_glyph or !v.resting or sv.hover.popup or (sv.hover.keyboard and sv.hover.text == null and sv.hover.id != null)) return;
    const rested = f.time_ms - v.rest_since;
    if (rested < View.hover_rest_ms) {
        const left: u32 = @intCast(View.hover_rest_ms - rested);
        f.redraw_in = @min(f.redraw_in orelse left, left);
        return;
    }
    v.resting = false; // asked once per rest
    _ = try sv.askHover(doc, at, false);
}

/// What the servers have to say, in the window.
pub fn sayServers(v: *View, sv: *Servers) void {
    const n = sv.notice orelse return;
    sv.notice = null;
    v.say(n.severity, "{s}", .{n.text});
}

/// What the servers sent since the last frame for the view: what
/// they have to say, and a definition to open; true when the
/// selection moved. A definition that comes once the focus left
/// the text (`text`) is said, not gone to (WCAG 3.2.1).
pub fn takeFromServers(v: *View, f: *zui.Ui.Frame, text: zui.Id) !bool {
    const sv = v.servers orelse return false;
    v.sayServers(sv);
    const j = sv.jump orelse return false;
    sv.jump = null;
    if (f.input) |in| if (in.focused != .none and in.focused != text) {
        v.say(.info, "The definition came after the focus moved on; press F12 again to go there.", .{});
        return false;
    };
    const path = j.buf[0..j.path.len];
    const here = if (v.files) |fs|
        (if (fs.find(path)) |o| v.document == &o.doc else false)
    else if (v.document) |d| std.mem.eql(u8, d.target, path) else false;
    return v.openAt(path, here, j.start, j.end);
}
