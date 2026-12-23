// SPDX-License-Identifier: MIT

//! The font pickers (#399): `select_font` and `select_ui_font` list the
//! installed families in the palette, the one in use highlighted; Enter
//! writes it to the user's config.json (`font`, its fallback kept;
//! `ui_font`), as the settings window's Font rows do. The view lists and
//! reports; the app (main.zig) fills `names` when `wanted` and writes
//! `chosen`.
// ponytail: no preview as the theme picker's: a font loaded per
// highlighted row stays mapped until exit (`Startup.setFont`); one once
// zui can drop a font from its glyph cache.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;

/// Which font is picked.
pub const Which = enum { editor, ui };

pub const FontPick = struct {
    /// Asked for: the app lists the families and opens it.
    wanted: ?Which = null,
    /// Open in the palette, on this font.
    which: Which = .editor,
    /// The families as listed, the first the default (`monospace`,
    /// "Inter (default)"); in `arena`.
    names: []const []const u8 = &.{},
    /// The family in use, highlighted on opening.
    initial: ?usize = null,
    /// Picked, for the app to write.
    chosen: ?usize = null,
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(p: *FontPick) void {
        if (p.arena) |*a| a.deinit();
        p.* = .{};
    }

    /// An allocator for the listing, the last one's freed.
    pub fn listing(p: *FontPick, gpa: std.mem.Allocator) std.mem.Allocator {
        if (p.arena) |*a| _ = a.reset(.retain_capacity) else p.arena = .init(gpa);
        return p.arena.?.allocator();
    }
};

/// `select_font`: the app is asked for the families.
pub fn selectFont(v: *View) error{OutOfMemory}!void {
    v.font_pick.wanted = .editor;
}

/// `select_ui_font`: the same for the interface's font.
pub fn selectUiFont(v: *View) error{OutOfMemory}!void {
    v.font_pick.wanted = .ui;
}

/// Opens the palette on the listed families (the app, once it listed them).
pub fn open(v: *View, which: Which) !void {
    try v.openPalette(.fonts);
    v.palette_query.clearRetainingCapacity();
    v.font_pick.which = which;
}

/// The palette over the families; the one chosen becomes `chosen`.
pub fn build(v: *View, f: *zui.Ui.Frame) !void {
    const p = &v.font_pick;
    const items = try f.arena.alloc(zui.widgets.PaletteItem, p.names.len);
    for (p.names, items, 0..) |n, *it, i| it.* = .{ .label = n, .detail = if (p.initial == i) "Current" else "" };
    if (try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{
        .label = if (p.which == .editor) "Editor font" else "Interface font",
        .placeholder = if (p.which == .editor) "Select the editor's font" else "Select the interface's font",
        .return_focus = v.palette_return,
        .initial = p.initial,
    })) |i| p.chosen = i;
    if (!v.palette_open) v.palette_mode = .commands;
}
