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
const md = @import("../markdown.zig");
const md_blocks = @import("../markdown_blocks.zig");

/// `show_hover`'s answer for the caret, whole, in a popup by it
/// (Escape or a press outside closes it): the card the pointer's hover
/// shows too (#367).
pub fn hoverPopup(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, caret: usize, anchor: zui.DrawList.Rect, text_id: zui.Id) !void {
    if (!sv.hover.popup) return;
    const h = sv.hoverAt(doc, caret) orelse {
        sv.hover.popup = false;
        return;
    };
    const c = try Card.of(v, f, h.text.?, h.plain);
    if (try zui.widgets.beginPopup(f, @src(), &sv.hover.popup, anchor, c.w, c.h, .{ .role = .tooltip, .label = "Documentation" })) |pop| {
        const r = pop.rect;
        // The popup's own padding is the card's.
        const pad = @round(f.theme.spacing.sm * f.scale);
        const first = try c.draw(v, f, .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad }, 1);
        v.hover_label = first;
        if (v.hover_focus) f.focus(first);
        v.hover_focus = false;
        try pop.end();
    }
    // Closed with the keys inside (Escape): back to the text.
    if (!sv.hover.popup) if (f.input) |in| if (in.focused == v.hover_label) f.focus(text_id);
}

/// A hover's answer as a card (#367): its Markdown parsed, the leading
/// code block (the signature) in the editor's font over a rule, the
/// rest drawn; about 80 columns wide, at most 60% of the window tall,
/// scrolled past that.
pub const Card = struct {
    blocks: []const md.Block,
    opts: md_blocks.Options,
    content_h: f32,
    w: f32,
    h: f32,

    pub fn of(v: *View, f: *zui.Ui.Frame, text: []const u8, plain: bool) !Card {
        const s = f.scale;
        const pad = @round(f.theme.spacing.md * s);
        const bar = @round(8 * s);
        // Plain text as written (#379 review): one fenced block, never
        // read as Markdown.
        const source = if (plain) blk: {
            const ticks = @max(3, @import("../lsp/Client.zig").longestTicks(text) + 1);
            var b: std.ArrayList(u8) = .empty;
            try b.appendNTimes(f.arena, '`', ticks);
            // `text`: no language's colors (#631).
            try b.print(f.arena, "text\n{s}\n", .{text});
            try b.appendNTimes(f.arena, '`', ticks);
            break :blk b.items;
        } else try unglue(f.arena, text);
        const blocks = try md.parse(f.arena, source);
        // Code in its language's colors (#401), a fence naming none in
        // the file's.
        const colors: ?md_blocks.Colors = if (v.files) |fs| .{ .gpa = v.editor.gpa, .set = fs.set, .cache = &v.code_colors, .language = if (v.syntax) |sy| sy.highlights.language else null } else null;
        const opts: md_blocks.Options = .{ .code_faces = v.faces, .signature = true, .colors = colors };
        const w = @round(@min(f.width * 0.8, 80 * v.geometry.column_w + 2 * pad + bar));
        const content_h = try md_blocks.height(f, blocks, w - 2 * pad - bar, opts);
        return .{ .blocks = blocks, .opts = opts, .content_h = content_h, .w = w, .h = @round(@min(content_h + 2 * pad, f.height * 0.6)) };
    }

    /// Drawn in `r`, scrolled; the first label's id (focused for keys).
    pub fn draw(c: Card, v: *const View, f: *zui.Ui.Frame, r: zui.DrawList.Rect, key: u64) !zui.Id {
        const s = f.scale;
        const pad = @round(f.theme.spacing.md * s);
        const bar = @round(8 * s);
        const sid = f.id(@src(), key);
        const sc = try f.state(zui.Scroll, sid);
        const bounds: zui.Scroll.Bounds = .{ .hit = r, .view = r, .content_w = r.w, .content_h = c.content_h + 2 * pad, .step = 3 * v.geometry.line_h, .bar = bar };
        try sc.update(f, sid, bounds);
        try sc.begin(f, r);
        var opts = c.opts;
        opts.key = key;
        var first: zui.Id = .none;
        opts.first = &first;
        _ = try md_blocks.draw(f, c.blocks, r.x + pad, r.y + pad - @as(f32, @floatCast(sc.y)), r.w - 2 * pad - bar, opts);
        try sc.end(f);
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
        return first;
    }
};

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
/// language server about what's under it; its answer shows whole as a
/// card by what it's about (#367), kept while the pointer is on either
/// (WCAG 1.4.13: to scroll it, select and copy), hidden by a key until
/// the pointer moves.
// ponytail: in the window's own layer, not a surface of its own: zui's
// popups take a grab, its tooltips no input.
pub fn hoverTip(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, text_view: zui.DrawList.Rect) !void {
    for (f.events) |e| switch (e) {
        // Ctrl's state is takeEvents' (`View.ctrl_down`), seen every frame.
        .key => |k| if (k.sym != .control_left and k.sym != .control_right) {
            // Copying the card's text (#379 review): it stays for that.
            if (k.mods.ctrl and (k.sym == .c or k.sym == .insert) and onCard(v, f)) continue;
            v.resting = false;
            v.hover_tip = null;
            v.tip_hushed = true;
        },
        .text => {
            v.resting = false;
            v.hover_tip = null;
            v.tip_hushed = true;
        },
        else => {},
    };
    const p = f.pointer orelse {
        v.rest_point = null;
        v.hover_tip = null;
        v.preview_word = null;
        return;
    };
    if (v.rest_point == null or v.rest_point.?.x != p.x or v.rest_point.?.y != p.y) {
        if (v.rest_point != null) v.tip_hushed = false;
        v.rest_point = p;
        v.rest_since = f.time_ms;
        v.resting = true;
    }
    // On the card: kept.
    const s = f.scale;
    // Its name scrolled or the text shrunk (a panel opened): no longer
    // in the text, the card goes (review of #413).
    if (v.hover_tip) |t| if (clipTo(t.rect, text_view) == null) {
        v.hover_tip = null;
        v.hover_card = null;
    };
    if (v.hover_tip != null) if (v.hover_card) |cr| {
        const m = @round(6 * s);
        if (p.x >= cr.x - m and p.x < cr.x + cr.w + m and p.y >= cr.y - m and p.y < cr.y + cr.h + m) return try drawTip(v, f, sv, doc, text_view);
    };
    if (p.x < text_view.x or p.x >= text_view.x + text_view.w or p.y < text_view.y or p.y >= text_view.y + text_view.h) {
        v.hover_tip = null;
        return;
    }
    const g = v.geometry;
    const text = &v.editor.buffer.text;
    const row_line = g.lineAt(@as(f64, p.y) - g.line0_y, std.math.maxInt(usize));
    const row_y: f32 = @floatCast(g.y(row_line));
    // The character under the pointer (not the caret place nearest
    // it): half a column to the left, rounded; none past the line's
    // end or below the last line.
    const at = (try v.offsetAt(f, .{ .x = p.x - g.column_w / 2, .y = p.y })).at;
    const ls = text.lineStartAt(at);
    const le = text.lineEndAt(at);
    // Within the line's own height: a change block's gap (#419) maps to
    // the line above it, and HEAD's lines drawn there aren't its text.
    const in_line = p.y >= row_y and p.y < row_y + g.line_h;
    const on_row = in_line and if (text.lineOf(at)) |l| l == row_line else true;
    const x_of = struct {
        fn x(vv: *View, o: usize) f32 {
            return vv.geometry.text_x + @as(f32, @floatFromInt(vv.columnOf(undefined, o) catch 0)) * vv.geometry.column_w;
        }
    }.x;
    const on_glyph = on_row and at < le and p.x < x_of(v, at) + 2 * g.column_w;
    // Ctrl held over a name (#402): underlined as a link, its
    // definition's first lines in a card; Ctrl+click goes there.
    if (v.ctrl_down and on_glyph) {
        const word = @import("../selection.zig").wordAt(&v.editor.buffer, at);
        if (word[1] > word[0]) {
            f.cursor = .pointer;
            const ops = doc.editor.buffer.log.items.len;
            if (v.preview_word == null or !std.mem.eql(usize, &v.preview_word.?, &word) or v.preview_doc != doc or v.preview_ops != ops) {
                v.preview_word = word;
                v.preview_doc = doc;
                v.preview_ops = ops;
                v.def_preview = null;
                if (!try sv.askPreview(doc, word[0])) v.preview_word = null;
            }
            const x0 = x_of(v, word[0]);
            const x1 = x_of(v, word[1]);
            const th = @max(1, @round(f.scale));
            try f.draw(.{ .rect = .{ .bounds = .{ .x = x0, .y = row_y + g.line_h - 2 * th, .w = x1 - x0, .h = th }, .color = f.theme.colors.accent } });
            v.hover_tip = null;
            v.hover_card = null;
            if (v.def_preview) |*pv| if (v.files) |fs| {
                // The definition's file edited since: asked again next frame.
                if (fs.find(pv.path())) |o| if (o.doc.editor.buffer.log.items.len != pv.ops) {
                    v.preview_word = null;
                    v.def_preview = null;
                    return;
                };
                const name: zui.DrawList.Rect = .{ .x = x0, .y = row_y, .w = x1 - x0, .h = g.line_h };
                try @import("peek.zig").drawPreview(v, f, fs, pv, name, text_view);
            };
            return;
        }
    }
    if (!v.ctrl_down) endPreview(v);
    const under = if (on_glyph and !v.tip_hushed and !sv.hover.popup) sv.hoverAt(doc, at) else null;
    if (under) |h| {
        // By what it's about, on this row.
        const a = @max(h.start, ls);
        const b = @min(@max(h.end, a + 1), le);
        const x0 = x_of(v, a);
        const rect: zui.DrawList.Rect = .{ .x = x0, .y = row_y, .w = @max(g.column_w, x_of(v, b) - x0), .h = g.line_h };
        v.hover_tip = if (clipTo(rect, text_view)) |r| .{ .rect = r, .key = @as(u64, h.start) *% 31 +% h.at } else null;
    } else v.hover_tip = null; // off it and off the card
    if (v.hover_tip != null) return try drawTip(v, f, sv, doc, text_view);
    v.hover_card = null;
    // Not while `show_hover` waits or shows.
    if (!on_glyph or !v.resting or sv.hover.popup or (sv.hover.keyboard and sv.hover.text == null and sv.hover.id != null)) return;
    const rested = f.time_ms - v.rest_since;
    if (rested < View.hover_rest_ms) {
        const left: u32 = @intCast(View.hover_rest_ms - rested);
        f.redrawIn(left);
        return;
    }
    v.resting = false; // asked once per rest
    _ = try sv.askHover(doc, at, false);
}

/// The pointer's card, below what it's about (above when there's no
/// room), in the window.
fn drawTip(v: *View, f: *zui.Ui.Frame, sv: *Servers, doc: *Document, area: zui.DrawList.Rect) !void {
    const t = v.hover_tip.?;
    const h = sv.hoverAt(doc, sv.hover.at) orelse {
        v.hover_tip = null;
        v.hover_card = null;
        return;
    };
    var c = try Card.of(v, f, h.text.?, h.plain);
    const s = f.scale;
    const gap = @round(f.theme.spacing.xs * s);
    // Below the name, else above; too tall for either, on the side with
    // more room, cut to it (scrolled): always in the text's `area`, never
    // over the panels, tabs or status bar around it (#397, #379 review).
    const top = @max(0, area.y);
    const bottom = @min(f.height, area.y + area.h);
    const below = bottom - (t.rect.y + t.rect.h + gap);
    const above = t.rect.y - gap - top;
    var y = t.rect.y + t.rect.h + gap;
    if (c.h > below) {
        if (c.h <= above) {
            y = t.rect.y - gap - c.h;
        } else if (above > below) {
            c.h = @max(0, above);
            y = top;
        } else c.h = @max(0, below);
    }
    // Across: by the name, moved left to stay in the area (or the window,
    // were the card wider than the area).
    const right = @min(f.width, area.x + area.w);
    const left = if (c.w <= right - area.x) area.x else 0;
    const r: zui.DrawList.Rect = .{ .x = @max(left, @min(t.rect.x, right - c.w)), .y = @max(top, y), .w = c.w, .h = c.h };
    v.hover_card = r;
    try f.pushLayer(.popup);
    defer f.popLayer() catch {};
    const radius = f.theme.radii.md * s;
    const col = f.theme.colors;
    try f.draw(.{ .shadow = .{ .bounds = r, .color = .hexa(0x00000040), .blur = 16 * s, .radius = .all(radius) } });
    try f.draw(.{ .rect = .{ .bounds = r, .color = col.surface, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = r, .color = if (f.theme.level == .aaa) col.border else col.control_hover, .width = @max(1, @round(s)), .radius = .all(radius) } });
    const id = f.id(@src(), t.key);
    _ = try f.interact(id, r, .{ .block = true });
    try f.beginNode(.{ .id = id, .role = .tooltip, .label = "Documentation", .bounds = r });
    defer f.endNode();
    _ = try c.draw(v, f, r, t.key);
}

/// The pointer on the card shown.
fn onCard(v: *const View, f: *const zui.Ui.Frame) bool {
    const r = v.hover_card orelse return false;
    const p = f.pointer orelse return false;
    return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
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
    const path = j.buf[0..j.path.len];
    // Ctrl+hover's (#402): kept for the card while that name's under
    // the pointer in the document it was asked in; else dropped quietly.
    if (j.preview) |at| {
        if (v.preview_word) |w| if (w[0] == at and v.document != null and v.preview_doc == @as(?*const Document, v.document.?) and v.document.?.editor.buffer.log.items.len == v.preview_ops) {
            v.def_preview = .{ .start = j.start, .end = j.end, .path_len = path.len };
            @memcpy(v.def_preview.?.buf[0..path.len], path);
            if (v.files) |fs| if (fs.find(path)) |o| {
                v.def_preview.?.ops = o.doc.editor.buffer.log.items.len;
            };
        };
        return false;
    }
    if (f.input) |in| if (in.focused != .none and in.focused != text) {
        v.say(.info, "The definition came after the focus moved on; press F12 again to go there.", .{});
        return false;
    };
    // Peeked at (#402): its panel under the caret, the file left as it is.
    if (j.peek) {
        v.peek = .{ .start = j.start, .end = j.end, .path_len = path.len };
        @memcpy(v.peek.?.buf[0..path.len], path);
        return false;
    }
    const here = if (v.files) |fs|
        (if (fs.find(path)) |o| v.document == &o.doc else false)
    else if (v.document) |d| std.mem.eql(u8, d.target, path) else false;
    return v.openAt(path, here, j.start, j.end);
}

/// Ctrl let go (#402): the card's word and answer dropped, its files
/// closed. Each frame, whoever draws the tip (#484 review).
pub fn endPreview(v: *View) void {
    v.preview_word = null;
    v.def_preview = null;
    dropPreviewFiles(v);
}

/// Files opened for a Ctrl+hover's card alone, closed once it's gone;
/// one edited meanwhile (an agent's, a workspace edit) becomes a tab
/// instead, its changes there to save.
pub fn dropPreviewFiles(v: *View) void {
    const fs = v.files orelse return;
    var i = fs.list.items.len;
    while (i > 0) {
        i -= 1;
        const o = fs.list.items[i];
        if (!o.preview_only or v.document == &o.doc) continue;
        if (o.doc.modified()) {
            o.preview_only = false; // `tabs.adopt` takes it
            continue;
        }
        if (v.servers) |sv| sv.forget(&o.doc);
        fs.close(o);
    }
}

/// A hover's Markdown with a fence glued to the end of a line put on a
/// line of its own (#631), when a closing fence follows. tsserver reads
/// a line starting with `@` inside a JSDoc `@example` (a decorator) as a
/// new tag, and typescript-language-server writes the example's first
/// part after its tag: `*@example* — ```ts`, the code's next lines as
/// `*@Service*` then `()`. Inside a fence put right, those tag lines read
/// back as written. Otherwise the text as it was.
// ponytail: the indentation tsserver took off the code after such a tag
// can't be had back.
pub fn unglue(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOf(u8, text, "```") == null and std.mem.indexOf(u8, text, "~~~") == null) return text;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r"));
    // The longest closing fence of ` and of ~ at or after each line, one
    // pass back (#631 review: a search per glued line was quadratic).
    var closers: [2][]usize = undefined;
    for (&closers, [_]u8{ '`', '~' }) |*best, c| {
        best.* = try a.alloc(usize, lines.items.len + 1);
        best.*[lines.items.len] = 0;
        var k = lines.items.len;
        while (k > 0) {
            k -= 1;
            const lt = std.mem.trim(u8, lines.items[k], " \t");
            const n = runOf(lt, c);
            best.*[k] = @max(best.*[k + 1], if (n >= 3 and n == lt.len) n else 0);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var fence: ?struct { char: u8, len: usize, glued: bool, fresh: bool } = null;
    var changed = false;
    var started = false;
    // A put-right fence's lines, written once it closes (`flushHeld`).
    var held: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        const t = std.mem.trim(u8, line, " \t");
        if (fence) |*fc| {
            if (closes(t, fc.char, fc.len)) {
                if (fc.glued) try flushHeld(a, &out, &started, held.items);
                held.clearRetainingCapacity();
                fence = null;
            } else if (fc.glued) {
                if (t.len == 0 and fc.fresh) continue;
                fc.fresh = false;
                if (tagLine(t)) |tag| {
                    var l: std.ArrayList(u8) = .empty;
                    try l.print(a, "@{s}", .{tag.name});
                    if (tag.rest.len > 0) {
                        try l.print(a, " {s}", .{tag.rest});
                    } else if (i + 1 < lines.items.len and std.mem.startsWith(u8, std.mem.trimStart(u8, lines.items[i + 1], " \t"), "(")) {
                        i += 1;
                        try l.appendSlice(a, std.mem.trim(u8, lines.items[i], " \t"));
                    }
                    try held.append(a, l.items);
                } else try held.append(a, line);
                continue;
            }
        } else if (t.len >= 3 and (t[0] == '`' or t[0] == '~') and runOf(t, t[0]) >= 3) {
            fence = .{ .char = t[0], .len = runOf(t, t[0]), .glued = false, .fresh = false };
        } else if (gluedAt(t)) |g| if (closers[@intFromBool(g.char == '~')][i + 1] >= g.len) {
            var head = std.mem.trimEnd(u8, t[0..g.at], " \t");
            if (std.mem.endsWith(u8, head, "\u{2014}")) head = std.mem.trimEnd(u8, head[0 .. head.len - "\u{2014}".len], " \t");
            try newline(a, &out, &started);
            try out.print(a, "{s}\n{s}", .{ head, t[g.at..] });
            fence = .{ .char = g.char, .len = g.len, .glued = true, .fresh = true };
            changed = true;
            continue;
        };
        try newline(a, &out, &started);
        try out.appendSlice(a, line);
    }
    return if (changed) out.items else text;
}

/// A put-right fence's lines: as they came when any has indentation of
/// its own, else indented by bracket depth (2 spaces), tsserver having
/// taken it off; a line starting with closers at its opener's depth.
// ponytail: brackets inside comments and template strings are counted;
// a language's own indenter when a hover needs it.
/// The deepest a put-right fence is indented, in levels (#631 review:
/// output linear in the text).
const max_indent = 16;

fn flushHeld(a: std.mem.Allocator, out: *std.ArrayList(u8), started: *bool, held: []const []const u8) !void {
    const flat = for (held) |l| {
        if (l.len > 0 and (l[0] == ' ' or l[0] == '\t')) break false;
    } else true;
    // A level per line that opens brackets, holding how many it left
    // open: `f({` is one level, as formatters indent it.
    var levels: std.ArrayList(usize) = .empty;
    for (held) |l| {
        try newline(a, out, started);
        if (!flat) {
            try out.appendSlice(a, l);
            continue;
        }
        var opened: usize = 0;
        var quote: u8 = 0;
        var k: usize = 0;
        // Closers starting the line first: the line sits at what's left.
        while (k < l.len and std.mem.indexOfScalar(u8, "})]", l[k]) != null) : (k += 1) close(&levels, &opened);
        if (l.len > 0) try out.appendNTimes(a, ' ', 2 * @as(usize, @min(levels.items.len, max_indent)));
        try out.appendSlice(a, l);
        while (k < l.len) : (k += 1) {
            const c = l[k];
            if (quote != 0) {
                if (c == '\\') k += 1 else if (c == quote) quote = 0;
            } else switch (c) {
                '\'', '"', '`' => quote = c,
                '{', '(', '[' => opened += 1,
                '}', ')', ']' => close(&levels, &opened),
                else => {},
            }
        }
        if (opened > 0) try levels.append(a, opened);
    }
}

/// A closing bracket: one this line opened, else the innermost level's.
fn close(levels: *std.ArrayList(usize), opened: *usize) void {
    if (opened.* > 0) {
        opened.* -= 1;
    } else if (levels.items.len > 0) {
        levels.items[levels.items.len - 1] -= 1;
        if (levels.items[levels.items.len - 1] == 0) _ = levels.pop();
    }
}

/// A line break before each line but the first.
fn newline(a: std.mem.Allocator, out: *std.ArrayList(u8), started: *bool) !void {
    if (started.*) try out.append(a, '\n');
    started.* = true;
}

fn runOf(t: []const u8, c: u8) usize {
    var n: usize = 0;
    while (n < t.len and t[n] == c) n += 1;
    return n;
}

fn closes(t: []const u8, c: u8, len: usize) bool {
    const n = runOf(t, c);
    return n >= len and n == t.len;
}

/// A fence opener ending `t` after a space: where it starts.
fn gluedAt(t: []const u8) ?struct { at: usize, char: u8, len: usize } {
    var k = t.len;
    while (k > 0 and (std.ascii.isAlphanumeric(t[k - 1]) or std.mem.indexOfScalar(u8, "_+#.,-", t[k - 1]) != null)) k -= 1;
    if (k == 0 or (t[k - 1] != '`' and t[k - 1] != '~')) return null;
    const c = t[k - 1];
    var start = k;
    while (start > 0 and t[start - 1] == c) start -= 1;
    if (k - start < 3 or start == 0 or (t[start - 1] != ' ' and t[start - 1] != '\t')) return null;
    return .{ .at = start, .char = c, .len = k - start };
}

/// typescript-language-server's tag line: `*@name*`, `*@name* — rest`.
fn tagLine(t: []const u8) ?struct { name: []const u8, rest: []const u8 } {
    if (!std.mem.startsWith(u8, t, "*@")) return null;
    const end = std.mem.indexOfScalarPos(u8, t, 2, '*') orelse return null;
    const name = t[2..end];
    if (name.len == 0) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$') return null;
    var rest = std.mem.trim(u8, t[end + 1 ..], " \t");
    if (std.mem.startsWith(u8, rest, "\u{2014}")) rest = std.mem.trimStart(u8, rest["\u{2014}".len..], " \t");
    return .{ .name = name, .rest = rest };
}

test "unglue (#631): typescript-language-server's @example split at a decorator reads as one code block" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ts = "\n```typescript\nconst AI_PROVIDER: any\n```\nDI token.\n\n*@example* — ```ts  \n\n*@Service*  \n()\nexport class S {\n*@Inject* — (AI) x\n}\n```";
    try std.testing.expectEqualStrings("\n```typescript\nconst AI_PROVIDER: any\n```\nDI token.\n\n*@example*\n```ts\n@Service()\nexport class S {\n  @Inject (AI) x\n}\n```", try unglue(a, ts));
    // Its indentation taken off by tsserver: given back by bracket
    // depth, a closer on its own line at its opener's; strings' brackets
    // not counted. Code with indentation of its own kept as it came.
    const deep = "*@example* — ```ts\n*@Service*\n()\nclass S {\nrun() {\nconst r = f({\nm: [\n{ a: '}' },\n],\n})\nreturn r\n}\n}\n```";
    try std.testing.expectEqualStrings("*@example*\n```ts\n@Service()\nclass S {\n  run() {\n    const r = f({\n      m: [\n        { a: '}' },\n      ],\n    })\n    return r\n  }\n}\n```", try unglue(a, deep));
    const own = "*@example* — ```ts\nif (x) {\n    y()\n}\n```";
    try std.testing.expectEqualStrings("*@example*\n```ts\nif (x) {\n    y()\n}\n```", try unglue(a, own));
    const blocks = try md.parse(a, try unglue(a, ts));
    try std.testing.expectEqual(.code, blocks[blocks.len - 1].kind);
    try std.testing.expectEqualStrings("ts", blocks[blocks.len - 1].lang);
    // No closing fence after it, a fence's own line, prose: as written.
    for ([_][]const u8{
        "Use ``` to fence code.",
        "Write a ```ts block like so.",
        "```\nfoo ```js\n```",
        "*@returns* — the `x`",
    }) |kept| try std.testing.expectEqualStrings(kept, try unglue(a, kept));
}

test "unglue (#631 review): indentation stays linear in the text, however deep the brackets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "*@example* — ```ts\n");
    for (0..20_000) |_| try text.appendSlice(a, "(\n");
    try text.appendSlice(a, "```");
    const out = try unglue(a, text.items);
    try std.testing.expect(out.len <= text.items.len + 20_000 * 2 * max_indent + 64);
}
