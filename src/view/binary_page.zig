// SPDX-License-Identifier: MIT

//! A binary file's page (#396), in its text's place: its name, its
//! size, that it isn't shown, and Open Anyway. Text is told from binary
//! as git does (`Document.looks_binary`: a NUL in its first 8000 bytes)
//! or by `.gitattributes` (`binary`, `-text`), so an image or a program
//! opened by mistake isn't drawn as a screen of stray bytes. Open Anyway
//! shows the text as any other file's, for as long as the file is open.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Document = @import("../Document.zig");

/// Whether `v` shows its document as this page: binary, not opened
/// anyway, and no other page over it.
pub fn shown(v: *const View) bool {
    const d = v.document orelse return false;
    return d.binary() and !d.shown_anyway and !v.pageShown() and !@import("image_view.zig").shown(v);
}

/// The page over `rect`; Open Anyway shows the text (said, for a file
/// `.gitattributes` marks binary, that editing it may damage it).
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
    const d = v.document orelse return;
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.background } });
    const name = std.fs.path.basename(d.path);
    const label = try std.fmt.allocPrint(f.arena, "{f}: binary file", .{std.unicode.fmtUtf8(name)});
    try f.beginNode(.{ .role = .region, .label = label, .bounds = rect });
    defer f.endNode();
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(f.theme.spacing.xl * s);
    const w = @max(0, @min(rect.w - 2 * pad, 520 * s));
    const x = rect.x + @max(pad, (rect.w - w) / 2);
    // A quarter down, else as high as fits Open Anyway (review of #413):
    // name, size, words, the button and their gaps.
    const total = 4 * ch + @round(28 * s);
    var y = rect.y + @max(0, @min(@max(pad, rect.h / 4), rect.h - total));
    const title = try std.fmt.allocPrint(f.arena, "{f}", .{std.unicode.fmtUtf8(name)});
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, title, .{ .size = f.theme.text_sizes.title * s });
    y += ch + @round(4 * s);
    const size = try std.fmt.allocPrint(f.arena, "{Bi:.1}", .{d.editor.buffer.text.len()});
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, size, .{ .color = c.text_muted });
    y += ch + @round(8 * s);
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, "This file is binary and isn't shown.", .{});
    y += ch + @round(16 * s);
    const bw = @ceil(zui.text.width(f.faces, "Open Anyway", f.theme.text_sizes.body * s)) + 2 * @round(f.theme.spacing.lg * s);
    if (try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = bw, .h = ch }, "Open Anyway", .{})) {
        d.shown_anyway = true;
        if (d.marked_binary) v.say(.warning, "{f} is marked binary in .gitattributes: editing it may damage it.", .{std.unicode.fmtUtf8(name)});
        f.redrawIn(0);
    }
}
