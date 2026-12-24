// SPDX-License-Identifier: MIT

//! Peek Definition (#402, VS Code's Alt+F12): the definition's lines in
//! a panel over the text below the caret's line, in their language's
//! colors, without leaving the file. The wheel scrolls it; Escape closes
//! it; Enter or a double click opens the definition as F12 does. A
//! labelled `region` taking the keys when it opens.
//!
//! Spec: https://code.visualstudio.com/docs/editing/editingevolved#_peek
// ponytail: one answer, the first of a server's list; several beside it
// once `Client`'s definition reply keeps them all.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;

/// The definition peeked at: where, and the first line shown.
pub const Peek = struct {
    buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    start: usize = 0,
    end: usize = 0,
    /// The target's ops when the answer came (Ctrl+hover's card): its
    /// offsets hold only while they're the same.
    ops: usize = 0,
    /// Lines scrolled from the one shown first (two above the
    /// definition's), up or down.
    scroll: isize = 0,
    /// The keys go to it next frame.
    focus: bool = true,
    /// The last press's time, for a double click.
    last_press: u32 = 0,

    pub fn path(p: *const Peek) []const u8 {
        return p.buf[0..p.path_len];
    }
};

/// Lines shown at a time, at most.
pub const max_lines = 12;
/// The most bytes of them read.
const max_bytes = 16 << 10;

/// `peek_definition`: the definition at the caret asked for, to be
/// peeked at when it comes (`Servers.Jump.peek`).
pub fn peekDefinition(v: *View) @import("../Editor.zig").Error!void {
    return peekDefinitionAs(v, @import("../Buffer.zig").local);
}

/// `peek_definition` at `author`'s caret (an agent's own).
pub fn peekDefinitionAs(v: *View, author: u32) @import("../Editor.zig").Error!void {
    const sv = v.servers orelse return v.say(.info, "No language server is set for this file.", .{});
    const doc = v.document orelse return v.say(.info, "No language server is running for this file.", .{});
    const caret = (try v.editor.selectionsOf(author)).caret(&v.editor.buffer, 0);
    if (!try sv.askDefinition(doc, caret)) return v.sayServers(sv);
    sv.definition.?.peek = true;
    // The reply checked against the asker's caret, not the person's.
    sv.definition.?.author = author;
}

/// The panel under `caret` (its line's rect) within `area` (the text's
/// view); closed when its file isn't open any more.
pub fn build(v: *View, f: *zui.Ui.Frame, text_id: zui.Id, area: zui.DrawList.Rect, caret: zui.DrawList.Rect) !void {
    const p = &(v.peek orelse return);
    const fs = v.files orelse return;
    const o = fs.find(p.path()) orelse {
        v.peek = null;
        return;
    };
    const text = &o.doc.editor.buffer.text;
    const def_line = text.lineOf(@min(p.start, text.len())) orelse 0;
    const lines = (text.lineOf(text.len()) orelse def_line) + 1;

    const s = f.scale;
    const pad = @round(f.theme.spacing.sm * s);
    const head_h = @round(f.theme.text_sizes.body * 1.6 * s);
    const line_h = caret.h;
    // Below the caret's line, else above; within the text: as many
    // lines as fit, at most `max_lines`.
    const below = area.y + area.h - (caret.y + caret.h);
    const room = @max(below, caret.y - area.y);
    const fit: usize = @intFromFloat(@max(0, @min(@as(f32, max_lines), @floor((room - head_h - pad) / line_h))));
    if (fit == 0) return;
    const first_i: isize = @as(isize, @intCast(def_line)) - 2 + p.scroll;
    const first: usize = @intCast(std.math.clamp(first_i, 0, @as(isize, @intCast(lines -| 1))));
    p.scroll = @as(isize, @intCast(first)) - (@as(isize, @intCast(def_line)) - 2);
    const from = text.lineStart(first) orelse 0;
    const to = text.lineStart(first + fit) orelse text.len();
    var bytes: [max_bytes]u8 = undefined;
    const shown = std.mem.trimEnd(u8, wholeChars(text.copy(from, bytes[0..@min(max_bytes, to -| from)])), "\n");
    const n: f32 = @floatFromInt(@max(1, std.mem.count(u8, shown, "\n") + 1));
    const h = head_h + n * line_h + pad;
    const y = if (below >= h) caret.y + caret.h else caret.y - h;
    const r: zui.DrawList.Rect = .{ .x = area.x, .y = y, .w = area.w, .h = h };

    try f.pushLayer(.popup);
    defer f.popLayer() catch {};
    const c = f.theme.colors;
    try f.draw(.{ .shadow = .{ .bounds = r, .color = .hexa(0x00000040), .blur = 12 * s, .radius = .all(0) } });
    try f.draw(.{ .rect = .{ .bounds = r, .color = c.surface } });
    try f.draw(.{ .border = .{ .bounds = r, .color = c.accent, .width = @max(1, @round(s)), .radius = .all(0) } });
    const id = f.id(@src(), 0);
    const it = try f.interact(id, r, .{ .click = true, .focus = true, .scroll = true, .block = true });
    if (p.focus) {
        p.focus = false;
        f.focus(id);
    }
    const name = std.fs.path.basename(p.path());
    const label = try std.fmt.allocPrint(f.arena, "Peek: {s}, line {d}", .{ name, def_line + 1 });
    try f.beginNode(.{ .id = id, .role = .region, .label = label, .value = shown, .read_only = true, .bounds = r });
    defer f.endNode();
    f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = "Enter opens it, Escape closes";
    _ = it;
    try zui.widgets.label(f, .{ .x = r.x + pad, .y = r.y, .w = r.w - 2 * pad, .h = head_h }, label, .{ .color = c.text_muted });

    // Its lines in the editor's font and the language's colors.
    const lang = @import("../syntax/languages.zig").detect(p.path(), shown);
    const spans = try @import("../markdown_blocks.zig").codeSpans(v.editor.gpa, fs.set, &v.code_colors, lang, shown);
    const faces = f.faces;
    f.faces = v.faces;
    defer f.faces = faces;
    const body: zui.DrawList.Rect = .{ .x = r.x + pad, .y = r.y + head_h, .w = r.w - 2 * pad, .h = r.h - head_h - pad };
    // The definition's line marked.
    const mark_y = body.y + @as(f32, @floatFromInt(def_line -| first)) * line_h;
    if (def_line >= first and mark_y + line_h <= body.y + body.h)
        try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = mark_y, .w = r.w, .h = line_h }, .color = c.selection.fade(0.5) } });
    _ = try zui.widgets.richLabel(f, @src(), body, shown, spans, .{ .size = v.textSize() });

    // Its keys and the wheel.
    for (f.events, 0..) |e, i| if (i < f.targets.len and f.targets[i] == id) switch (e) {
        .scroll => |sc| p.scroll += @intFromFloat(@round(if (sc.steps_y != 0) sc.steps_y * 3 else sc.y / line_h)),
        .key => |k| if (k.pressed) switch (k.sym) {
            .escape => return close(v, f, text_id),
            .enter, .kp_enter => return open(v, f, text_id),
            .up => p.scroll -= 1,
            .down => p.scroll += 1,
            .page_up => p.scroll -= max_lines,
            .page_down => p.scroll += max_lines,
            else => {},
        },
        .pointer_button => |pb| if (pb.pressed and pb.button == .left) {
            if (pb.time -% p.last_press < 500 and p.last_press != 0) return open(v, f, text_id);
            p.last_press = @max(1, pb.time);
        },
        else => {},
    };
}

/// Closed, the keys back to the text.
fn close(v: *View, f: *zui.Ui.Frame, text_id: zui.Id) void {
    v.peek = null;
    f.focus(text_id);
    f.redrawIn(0);
}

/// The definition opened, as F12 would.
fn open(v: *View, f: *zui.Ui.Frame, text_id: zui.Id) !void {
    const p = v.peek orelse return;
    v.peek = null;
    f.focus(text_id);
    if (try v.openAt(p.path(), false, p.start, p.end)) v.reveal_editor = v.editor;
    f.redrawIn(0);
}

/// `t` without a character the byte limit cut in two at its end.
fn wholeChars(t: []const u8) []const u8 {
    var i = t.len;
    while (i > 0 and t.len - i < 4) {
        i -= 1;
        if (t[i] & 0xc0 == 0x80) continue;
        const n = std.unicode.utf8ByteSequenceLength(t[i]) catch return t;
        return if (i + n > t.len) t[0..i] else t;
    }
    return t;
}

test "wholeChars: a character cut at the end left out, whole ones kept" {
    try std.testing.expectEqualStrings("ab", wholeChars("ab\xc3"));
    try std.testing.expectEqualStrings("ab\xc3\xa9", wholeChars("ab\xc3\xa9"));
    try std.testing.expectEqualStrings("a", wholeChars("a\xe2\x82"));
    try std.testing.expectEqualStrings("abc", wholeChars("abc"));
}

/// Lines of a preview card (#402), at most.
pub const preview_lines = 8;

/// Ctrl+hover's card (#402): the definition `p` names, its line and the
/// few after it, colored, under `name` (above it when there's no room)
/// within `area`. Read-only; Ctrl+click on the name goes there.
pub fn drawPreview(v: *View, f: *zui.Ui.Frame, fs: anytype, p: *const Peek, name: zui.DrawList.Rect, area: zui.DrawList.Rect) !void {
    const o = fs.find(p.path()) orelse return;
    const text = &o.doc.editor.buffer.text;
    const def_line = text.lineOf(@min(p.start, text.len())) orelse 0;
    const from = text.lineStart(def_line) orelse 0;
    const to = text.lineStart(def_line + preview_lines) orelse text.len();
    var bytes: [max_bytes]u8 = undefined;
    const all = std.mem.trimEnd(u8, wholeChars(text.copy(from, bytes[0..@min(max_bytes, to -| from)])), "\n");
    const s = f.scale;
    const pad = @round(f.theme.spacing.sm * s);
    const head_h = @round(f.theme.text_sizes.body * 1.6 * s);
    // Below the name, else above: on the side with more room, as many
    // lines as fit there.
    const below = area.y + area.h - (name.y + name.h);
    const above = name.y - area.y;
    const room = @max(below, above);
    const fit: usize = @intFromFloat(@max(0, @floor((room - head_h - pad) / name.h)));
    if (fit == 0) return;
    var shown = all;
    var lines: usize = 1;
    for (all, 0..) |ch, i| if (ch == '\n') {
        if (lines == fit) {
            shown = all[0..i];
            break;
        }
        lines += 1;
    };
    const h = head_h + @as(f32, @floatFromInt(lines)) * name.h + pad;
    const w = @min(area.w, @round(80 * v.geometry.column_w + 2 * pad));
    const y = if (below >= h or below >= above) name.y + name.h else name.y - h;
    const r: zui.DrawList.Rect = .{ .x = @max(area.x, @min(name.x, area.x + area.w - w)), .y = y, .w = w, .h = h };
    try f.pushLayer(.popup);
    defer f.popLayer() catch {};
    const c = f.theme.colors;
    const radius = f.theme.radii.md * s;
    try f.draw(.{ .shadow = .{ .bounds = r, .color = .hexa(0x00000040), .blur = 16 * s, .radius = .all(radius) } });
    try f.draw(.{ .rect = .{ .bounds = r, .color = c.surface, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = r, .color = if (f.theme.level == .aaa) c.border else c.control_hover, .width = @max(1, @round(s)), .radius = .all(radius) } });
    const label = try std.fmt.allocPrint(f.arena, "Definition: {s}, line {d}", .{ std.fs.path.basename(p.path()), def_line + 1 });
    const id = f.id(@src(), 0);
    try f.beginNode(.{ .id = id, .role = .tooltip, .label = label, .value = shown, .read_only = true, .bounds = r });
    defer f.endNode();
    f.semantics.nodes.items[f.semantics.nodes.items.len - 1].description = "Ctrl+click goes there";
    try zui.widgets.label(f, .{ .x = r.x + pad, .y = r.y, .w = r.w - 2 * pad, .h = head_h }, label, .{ .color = c.text_muted });
    const lang = @import("../syntax/languages.zig").detect(p.path(), shown);
    const spans = try @import("../markdown_blocks.zig").codeSpans(v.editor.gpa, fs.set, &v.code_colors, lang, shown);
    const faces = f.faces;
    f.faces = v.faces;
    defer f.faces = faces;
    _ = try zui.widgets.richLabel(f, @src(), .{ .x = r.x + pad, .y = r.y + head_h, .w = r.w - 2 * pad, .h = r.h - head_h - pad }, shown, spans, .{ .size = v.textSize() });
}
