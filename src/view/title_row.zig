// SPDX-License-Identifier: MIT

//! The window's top row (#135). Where swala draws its own frame (GNOME:
//! no server-side decorations), one row as VS Code, GNOME Builder and
//! JetBrains IDEs have: swala's logo and the menu bar on the left, the
//! window's title in the middle, the window buttons where the desktop's
//! button layout puts them (GNOME's `button-layout`: the right by
//! default, some or all before the logo), the
//! blank space a drag area (drag moves, double click maximizes, right
//! click opens the window menu; zui's `dragArea`). Where the desktop
//! draws the frame (KDE), or in full screen, the row is the menu bar
//! alone. Titles read `● file — folder — swala` (VS Code's).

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
pub fn height(v: *const View, f: *const zui.Ui.Frame) f32 {
    if (f.faces.len == 0) return 0;
    if (ownFrame(f)) return zui.widgets.titleBarHeight(f);
    // The desktop's frame: the row is the menu bar's, and the layout
    // buttons' (#533); with neither, none.
    if (!v.options.chrome.menu_bar and layout_menu.width(v, 1) == 0) return 0;
    return menu_bar.height(f);
}

const layout_menu = @import("layout_menu.zig");

/// The window's title: what's shown, its folder, swala.
pub fn title(v: *const View, arena: std.mem.Allocator) ![]const u8 {
    // No file open (#411): the folder, swala.
    if (@import("tabs.zig").emptyShown(v)) {
        if (v.project.root.len == 0 or std.mem.eql(u8, v.project.root, ".")) return "swala";
        return std.fmt.allocPrint(arena, "{s} — swala", .{std.fs.path.basename(v.project.root)});
    }
    const what = if (v.welcome_shown) "Welcome" else if (v.about_shown) v.aboutLabel() else if (v.settings_shown) "Settings" else if (v.document) |d| blk: {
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
    // In the title bar's colors (#357).
    // ponytail: the menus' dropdowns take them too: zui's menuBar has no
    // style for its popups apart from its bar.
    var scope: @import("../region.zig").Scope = undefined;
    scope.begin(f, v.regions.get(.title_bar));
    defer scope.end(f);
    const line = @max(1, @round(f.scale));
    if (!ownFrame(f)) {
        const lw = layout_menu.width(v, rect.h);
        // The row's fill under the buttons too (the menu bar paints its own).
        try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
        try layout_menu.buttons(v, f, rect);
        // ponytail: the menu bar hidden (`menu_bar`, #533) isn't drawn, so
        // Alt and F10 don't reach it; the palette has its items. zui's
        // menuBar showing itself on Alt would bring VS Code's "toggle".
        const chosen = if (v.options.chrome.menu_bar) try menu_bar.build(f, .{ .x = rect.x, .y = rect.y, .w = @max(0, rect.w - lw), .h = rect.h }, &v.keymap, state) else null;
        try divider.horizontal(f, rect.x, rect.y + rect.h - line, rect.w);
        return chosen;
    }
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
    // Built first, so the menus and buttons over it take their clicks.
    try zui.widgets.dragArea(f, @src(), rect, .{});
    // The buttons the desktop puts at the start, before the logo.
    const start = try zui.widgets.windowControlsStart(f, @src(), rect, .{});
    // The buttons first: the menus get the room they leave (#171).
    const controls = try zui.widgets.windowControls(f, @src(), rect, .{});
    // The layout buttons left of the window buttons (#533), clear of
    // those at the start too (#588 review).
    const lw = layout_menu.width(v, rect.h);
    if (lw > 0 and rect.w - start - controls - lw > 0) try layout_menu.buttons(v, f, .{ .x = rect.x + start, .y = rect.y, .w = rect.w - start - controls, .h = rect.h });
    const used = controls + lw;
    const end = rect.x + rect.w - used;
    const logo = @round(rect.h - 12 * s);
    const lx = rect.x + start + 8 * s;
    // Too narrow for the logo and the "…" menu: the logo goes first, then
    // the menus, never over the buttons.
    const with_logo = lx + logo + 4 * s;
    const show_logo = menu_bar.fit(f, @max(0, end - with_logo)).width <= end - with_logo;
    if (show_logo) if (zui.media.svg.parse(f.arena, welcome.logo_svg, .{})) |doc| {
        try doc.draw(.{ .x = lx, .y = rect.y + (rect.h - logo) / 2, .w = logo, .h = logo }, f);
    } else |_| {};
    const menus_x = if (show_logo) with_logo else rect.x + start;
    const room = @max(0, end - menus_x);
    const fits = if (v.options.chrome.menu_bar) menu_bar.fit(f, room).width else 0;
    const menus_w = if (fits <= room) fits else 0;
    const entry = if (menus_w > 0) try menu_bar.build(f, .{ .x = menus_x, .y = rect.y, .w = menus_w, .h = rect.h }, &v.keymap, state) else null;
    // Centred in the row, clear of the menus on the left and the buttons
    // on the right.
    const side = @max(menus_x + menus_w - rect.x, used);
    const middle: zui.DrawList.Rect = .{ .x = rect.x + side, .y = rect.y, .w = rect.w - 2 * side, .h = rect.h };
    if (middle.w > 0) try zui.widgets.label(f, middle, try title(v, f.arena), .{ .@"align" = .center, .color = if (f.focused) f.theme.colors.text else f.theme.colors.text_muted });
    // The region line under the row (#169), last: the menus' own
    // background would cover it.
    try divider.horizontal(f, rect.x, rect.y + rect.h - line, rect.w);
    return entry;
}
