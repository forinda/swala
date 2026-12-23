// SPDX-License-Identifier: MIT

//! The color theme picker (#264, VS Code's Preferences: Color Theme): the
//! palette lists the themes, the current one highlighted; each theme
//! highlighted previews in the window, Enter keeps it, Escape puts the
//! one before back. The view lists and reports; the app (main.zig) lists
//! the themes into `ThemePick` when `wanted`, previews, writes and
//! restores (`event`).
//!
//! Spec: https://code.visualstudio.com/docs/getstarted/themes#_selecting-the-color-theme
// ponytail: one flat list, as the settings window's (pairs, plugins'),
// not grouped light and dark, and a theme with one variant isn't listed;
// both once the palette has sections and themes say their variants.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;

/// The picker's themes and what happened in it.
pub const ThemePick = struct {
    /// Asked for (`select_theme`): the app lists the themes and opens it.
    wanted: bool = false,
    /// Only one plugin's themes (#405: its Use theme… button), by id.
    only_buf: [64]u8 = undefined,
    only_len: usize = 0,
    /// Open in the palette, listed.
    active: bool = false,
    /// The themes as config.json's `theme` names them, and as shown; in
    /// `arena`.
    values: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    /// The current theme's index, highlighted on opening.
    initial: ?usize = null,
    /// The one highlighted last frame.
    highlighted: ?usize = null,
    /// What the app does next; null: nothing.
    event: ?Event = null,
    arena: ?std.heap.ArenaAllocator = null,

    pub const Event = union(enum) {
        /// Shown in the window, nothing written.
        preview: usize,
        /// Written to the user's config.json.
        choose: usize,
        /// The theme in config.json back.
        cancel,
    };

    /// The plugin whose themes alone are listed; null: all.
    pub fn only(p: *const ThemePick) ?[]const u8 {
        return if (p.only_len > 0) p.only_buf[0..p.only_len] else null;
    }

    pub fn deinit(p: *ThemePick) void {
        if (p.arena) |*a| a.deinit();
        p.* = .{};
    }

    /// An allocator for the listing, the last one's freed.
    pub fn listing(p: *ThemePick, gpa: std.mem.Allocator) std.mem.Allocator {
        if (p.arena) |*a| _ = a.reset(.retain_capacity) else p.arena = .init(gpa);
        return p.arena.?.allocator();
    }
};

/// `select_theme`: the app is asked for the list.
/// Already open on a preview: nothing (listed again, it would highlight
/// the theme in use while the preview stays drawn).
pub fn selectTheme(v: *View) error{OutOfMemory}!void {
    if (v.theme_pick.active and v.palette_open) return;
    v.theme_pick.wanted = true;
}

/// Opens the palette on the listed themes (the app, once it listed them).
pub fn openThemePick(v: *View) !void {
    try v.openPalette(.themes);
    v.palette_query.clearRetainingCapacity();
    v.theme_pick.active = true;
    v.theme_pick.highlighted = v.theme_pick.initial;
}

/// The palette over the themes; what's highlighted, chosen or let go
/// becomes `event`.
pub fn buildThemePalette(v: *View, f: *zui.Ui.Frame) !void {
    const p = &v.theme_pick;
    const items = try f.arena.alloc(zui.widgets.PaletteItem, p.names.len);
    for (p.names, items, 0..) |n, *it, i| it.* = .{ .label = n, .detail = if (p.initial == i) "Current" else "" };
    var lit: ?usize = p.highlighted;
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{
        .label = "Color theme",
        .placeholder = "Select a color theme",
        .return_focus = v.palette_return,
        .initial = p.initial,
        .highlighted = &lit,
    });
    if (chosen) |i| {
        p.event = .{ .choose = i };
    } else if (!v.palette_open) {
        p.event = .cancel;
    } else if (lit != p.highlighted) if (lit) |i| {
        p.event = .{ .preview = i };
    };
    p.highlighted = lit;
    if (!v.palette_open) {
        p.active = false;
        v.palette_mode = .commands;
    }
}
