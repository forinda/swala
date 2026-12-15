// SPDX-License-Identifier: MIT

//! The window's top row (#135). Where swala draws its own frame (GNOME:
//! no server-side decorations), one row as VS Code, GNOME Builder and
//! JetBrains IDEs have: swala's logo and the menu bar on the left, the
//! window's title in the middle, the window buttons on the right, the
//! blank space a drag area (drag moves, double click maximizes, right
//! click opens the window menu; zui's `dragArea`). Where the desktop
//! draws the frame (KDE), or in full screen, the row is the menu bar
//! alone. Titles read `● file — folder — swala` (VS Code's).
// ponytail: the window buttons stay on the right; the desktop's button
// layout needs zui's `windowControlsStart` (forinda/z-ui#667), coming with
// the next zui release.

const divider = @import("../divider.zig");
const std = @import("std");
const zui = @import("zui");
const menu_bar = @import("../menu_bar.zig");
const View = @import("../view.zig").View;
const welcome = @import("welcome.zig");

/// Whether swala draws the window's frame in this frame.
pub fn ownFrame(f: *const zui.Ui.Frame) bool {
    return f.window.decorations == .client and !f.window.state.fullscreen;
}

/// The row's height: a title bar's where swala draws the frame, else
/// the menu bar's.
pub fn height(f: *const zui.Ui.Frame) f32 {
    if (f.faces.len == 0) return 0;
    return if (ownFrame(f)) zui.widgets.titleBarHeight(f) else menu_bar.height(f);
}

/// The window's title: what's shown, its folder, swala.
pub fn title(v: *const View, arena: std.mem.Allocator) ![]const u8 {
    const what = if (v.welcome_shown) "Welcome" else if (v.document) |d| blk: {
        const dot = if (d.modified()) "● " else "";
        // Another program cut the file short (Document.title).
        const shrank = if (d.editor.buffer.text.truncated()) " (shrank on disk)" else "";
        break :blk try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ dot, if (d.isUntitled()) "Untitled" else std.fs.path.basename(d.path), shrank });
    } else "Untitled";
    if (v.project.root.len == 0 or std.mem.eql(u8, v.project.root, ".")) return std.fmt.allocPrint(arena, "{s} — swala", .{what});
    return std.fmt.allocPrint(arena, "{s} — {s} — swala", .{ what, std.fs.path.basename(v.project.root) });
}

/// The row across `rect`; the menu entry chosen this frame, if any.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, state: menu_bar.State) !?menu_bar.Entry {
    if (rect.h == 0) return null;
    const line = @max(1, @round(f.scale));
    if (!ownFrame(f)) {
        const chosen = try menu_bar.build(f, rect, &v.keymap, state);
        try divider.horizontal(f, rect.x, rect.y + rect.h - line, rect.w);
        return chosen;
    }
    const s = f.scale;
    try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface } });
    // The region line under the row (#169).
    try divider.horizontal(f, rect.x, rect.y + rect.h - line, rect.w);
    // Built first, so the menus and buttons over it take their clicks.
    try zui.widgets.dragArea(f, @src(), rect, .{});
    const logo = @round(rect.h - 12 * s);
    const lx = rect.x + 8 * s;
    if (zui.media.svg.parse(f.arena, welcome.logo_svg, .{})) |doc| {
        try doc.draw(.{ .x = lx, .y = rect.y + (rect.h - logo) / 2, .w = logo, .h = logo }, f);
    } else |_| {}
    const menus_x = lx + logo + 4 * s;
    const menus_w = menusWidth(f);
    const entry = try menu_bar.build(f, .{ .x = menus_x, .y = rect.y, .w = @min(menus_w, @max(0, rect.x + rect.w - menus_x)), .h = rect.h }, &v.keymap, state);
    const used = try zui.widgets.windowControls(f, @src(), rect, .{});
    // Centred in the row, clear of the menus on the left and the buttons
    // on the right.
    const side = @max(menus_x + menus_w - rect.x, used);
    const room: zui.DrawList.Rect = .{ .x = rect.x + side, .y = rect.y, .w = rect.w - 2 * side, .h = rect.h };
    if (room.w > 0) try zui.widgets.label(f, room, try title(v, f.arena), .{ .@"align" = .center, .color = if (f.focused) f.theme.colors.text else f.theme.colors.text_muted });
    return entry;
}

/// The menu bar's titles' width, as zui's `menuBar` lays them out.
fn menusWidth(f: *const zui.Ui.Frame) f32 {
    const pad = @round(f.theme.spacing.md * f.scale);
    const size = f.theme.text.body * f.scale;
    var w: f32 = 0;
    for (menu_bar.menus) |m| {
        var buf: [32]u8 = undefined;
        w += @ceil(zui.text.width(f.faces, without(&buf, m.title), size)) + 2 * pad;
    }
    return w;
}

/// `t` without its `&`.
fn without(buf: []u8, t: []const u8) []const u8 {
    var n: usize = 0;
    for (t) |c| if (c != '&') {
        buf[n] = c;
        n += 1;
    };
    return buf[0..n];
}
