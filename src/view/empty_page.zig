// SPDX-License-Identifier: MIT

//! The empty editor group's page (#411): what shows in the text's place
//! when no file is open in it, as VS Code's empty editor group does. The
//! view still has a document behind it, a stand-in (`Files.Open.stand_in`)
//! that is never a tab and goes once a file shows; this page says what
//! to do next, the ways in from the Welcome page (`welcome.start`) with
//! their keys. Closing the last tab leaves this, never the Welcome tab
//! or an untitled file nobody asked for (Ctrl+N makes one).

const std = @import("std");
const zui = @import("zui");
const keymap = @import("../keymap.zig");
const welcome = @import("welcome.zig");

/// The page over `rect`; the way in followed, if one was.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, km: *const keymap.Keymap) !?keymap.Action {
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.background } });
    try f.beginNode(.{ .role = .region, .label = "No file open", .bounds = rect });
    defer f.endNode();
    const line = @round(28 * s);
    const w = @max(0, @min(rect.w - 32 * s, 360 * s));
    const x = rect.x + @max(16 * s, (rect.w - w) / 2);
    const n: f32 = @floatFromInt(welcome.start.len + 1);
    var y = rect.y + @max(16 * s, (rect.h - n * line) / 2);
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = line }, "No file open", .{ .color = c.text_muted });
    y += line;
    var choice: ?keymap.Action = null;
    for (welcome.start, 0..) |it, i| {
        var buf: [64]u8 = undefined;
        const keys = km.shortcut(&buf, @tagName(it.action)) orelse "";
        if (try welcome.entry(f, .{ .x = x, .y = y, .w = w, .h = line }, it.label, keys, 100 + i) and choice == null) choice = it.action;
        y += line;
    }
    return choice;
}

/// The explorer with no folder open: what it's for and Open Folder (as
/// VS Code's). Returns whether Open Folder was pressed; `id` is set to
/// the button's (the side bar's F6 stop), given the keys when `focus`
/// is set (cleared).
pub fn explorer(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, id: *zui.Id, focus: *bool) !bool {
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    try f.beginNode(.{ .role = .region, .label = "Explorer", .bounds = rect });
    defer f.endNode();
    const pad = @round(12 * s);
    const line = @round(24 * s);
    const w = @max(0, rect.w - 2 * pad);
    var y = rect.y + pad;
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = y, .w = w, .h = line }, "No folder open", .{});
    y += line;
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = y, .w = w, .h = line }, "Open one to see its files here.", .{ .color = c.text_muted });
    y += line + @round(8 * s);
    const src = @src();
    id.* = f.id(src, 0);
    if (focus.*) {
        f.focus(id.*);
        focus.* = false;
    }
    return zui.widgets.button(f, src, .{ .x = rect.x + pad, .y = y, .w = @min(w, @round(160 * s)), .h = @round(28 * s) }, "Open Folder", .{});
}
