// SPDX-License-Identifier: MIT

//! The activity bar (#164): a strip down the window's left edge, as VS
//! Code, Zed and JetBrains IDEs have, with a button per view: Explorer,
//! Search, Source Control, Plugins (#348) and Problems at the top, Settings at the bottom. A click runs
//! the view's action as its shortcut would; each has a tooltip naming
//! the shortcut. An open view's button is marked by an accent bar on its
//! left and read as a pressed toggle button. The buttons are flat on
//! the strip until hovered.

const std = @import("std");
const zui = @import("zui");
const keymap = @import("../keymap.zig");
const View = @import("../view.zig").View;
const icons = @import("../icons.zig");

const Item = struct { label: []const u8, icon: zui.icons.Icon, action: keymap.Action };

const top = [_]Item{
    .{ .label = "Explorer", .icon = icons.ui(.explorer), .action = .toggle_explorer },
    .{ .label = "Search", .icon = icons.ui(.search), .action = .open_project_search },
    .{ .label = "Source Control", .icon = icons.ui(.source_control), .action = .toggle_source_control },
    .{ .label = "Run and Debug", .icon = zui.icons.lucide.bug_play, .action = .toggle_run_and_debug },
    // Only while a composer is on (#514).
    .{ .label = "Composer", .icon = zui.icons.lucide.bot, .action = .toggle_composer },
    .{ .label = "Plugins", .icon = zui.icons.lucide.blocks, .action = .show_plugins },
    // Only while it lives in the primary side bar (#497).
    .{ .label = "Terminal", .icon = zui.icons.lucide.terminal, .action = .toggle_terminal },
    .{ .label = "Problems", .icon = icons.ui(.problems), .action = .toggle_problems },
};
const bottom = [_]Item{
    .{ .label = "Settings", .icon = icons.ui(.settings), .action = .open_settings },
};

/// The strip's width.
pub fn width(f: *const zui.Ui.Frame) f32 {
    return if (f.faces.len == 0) 0 else @round(44 * f.scale);
}

/// Whether the view `a` opens is open.
fn isOpen(v: *const View, a: keymap.Action) ?bool {
    return switch (a) {
        .toggle_explorer => v.explorer.shown,
        .toggle_source_control => v.scm.shown,
        .toggle_run_and_debug => v.debug_shown,
        .toggle_composer => v.composer_shown,
        .show_plugins => v.plugins_shown,
        .open_project_search => v.project.open,
        .toggle_terminal => v.terminals.shown,
        .toggle_problems => v.problems.open,
        .open_settings => v.settings_shown,
        else => null,
    };
}

fn viewOf(a: keymap.Action) ?@import("../config.zig").ViewId {
    return switch (a) {
        .toggle_explorer => .explorer,
        .open_project_search => .search,
        .toggle_source_control => .source_control,
        .toggle_run_and_debug => .run_and_debug,
        .toggle_composer => .composer,
        .show_plugins => .plugins,
        .toggle_terminal => .terminal,
        else => null,
    };
}

/// A count in the theme's badge color (#357), else the accent.
pub fn countBadge(v: *const View, f: *zui.Ui.Frame, r: zui.DrawList.Rect, count: usize, label: []const u8) !void {
    var scope: @import("../region.zig").Scope = undefined;
    scope.begin(f, .{ .active = v.regions.get(.activity_bar).badge });
    defer scope.end(f);
    _ = try zui.widgets.badge(f, r, .{ .count = @intCast(@min(count, std.math.maxInt(u32))) }, .{ .label = label });
}

/// The strip in `rect`; the action of the button clicked, if any.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !?keymap.Action {
    if (rect.w == 0) return null;
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    const lw = @max(1, @round(s));
    try @import("../divider.zig").vertical(f, rect.x + rect.w - lw, rect.y, rect.h);
    try f.beginNode(.{ .role = .toolbar, .label = "Views", .bounds = rect });
    defer f.endNode();
    var chosen: ?keymap.Action = null;
    const size = rect.w - lw;
    var slots: usize = 0;
    for (top, 0..) |it, i| {
        if (it.action == .toggle_composer and !@import("composer.zig").available(v)) continue;
        // The primary side bar's views only (#497): one moved elsewhere
        // is reached by its keys and its side bar's header.
        if (viewOf(it.action)) |id| if (v.places.get(id) != .primary) continue;
        const r: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y + @as(f32, @floatFromInt(slots)) * size, .w = size, .h = size };
        slots += 1;
        if (try button(v, f, r, it, i)) chosen = it.action;
    }
    // A button per plugin panel (#235), after the views; as many as fit
    // above the bottom ones.
    const panels = v.plugin_panels.list;
    var shown_panels: usize = 0;
    for (panels, 0..) |panel, i| {
        const y = rect.y + @as(f32, @floatFromInt(slots + i)) * size;
        if (y + size > rect.y + rect.h - @as(f32, @floatFromInt(bottom.len)) * size) break;
        if (try panelButton(f, .{ .x = rect.x, .y = y, .w = size, .h = size }, panel.title, v.plugin_panels.shown == i, top.len + bottom.len + i)) v.plugin_panels.toggle(i);
        shown_panels += 1;
    }
    for (bottom, 0..) |it, i| {
        const r: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y + rect.h - @as(f32, @floatFromInt(bottom.len - i)) * size, .w = size, .h = size };
        if (r.y < rect.y + @as(f32, @floatFromInt(slots + shown_panels)) * size) continue; // no room
        if (try button(v, f, r, it, top.len + i)) chosen = it.action;
    }
    return chosen;
}

/// A plugin panel's button: a puzzle piece, its title the label and
/// tooltip, pressed while it shows.
fn panelButton(f: *zui.Ui.Frame, r: zui.DrawList.Rect, title: []const u8, open: bool, key: usize) !bool {
    const s = f.scale;
    const inner = 6 * s;
    const clicked = try zui.widgets.iconButton(f, @src(), .{ .x = r.x + inner, .y = r.y + inner, .w = r.w - 2 * inner, .h = r.h - 2 * inner }, zui.icons.lucide.puzzle, title, .{ .key = key, .style = .{ .colors = .{ .control = f.theme.colors.surface } } });
    const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
    node.role = .toggle_button;
    node.state.pressed = open;
    if (open) try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y + inner, .w = @round(2 * s), .h = r.h - 2 * inner }, .color = f.theme.colors.accent } });
    try zui.widgets.tooltip(f, @src(), r, title, .{ .key = key });
    return clicked;
}

fn button(v: *const View, f: *zui.Ui.Frame, r: zui.DrawList.Rect, it: Item, key: usize) !bool {
    const s = f.scale;
    const open = isOpen(v, it.action);
    const inner = 6 * s;
    const clicked = try zui.widgets.iconButton(f, @src(), .{ .x = r.x + inner, .y = r.y + inner, .w = r.w - 2 * inner, .h = r.h - 2 * inner }, it.icon, it.label, .{ .key = key, .style = .{ .colors = .{ .control = f.theme.colors.surface } } });
    const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
    if (open) |o| {
        node.role = .toggle_button;
        node.state.pressed = o;
        if (o) try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y + inner, .w = @round(2 * s), .h = r.h - 2 * inner }, .color = f.theme.colors.accent } });
    }
    var buf: [64]u8 = undefined;
    const keys = v.keymap.shortcut(&buf, @tagName(it.action));
    const tip = if (keys) |k| try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ it.label, k }) else it.label;
    try zui.widgets.tooltip(f, @src(), r, tip, .{ .key = key });
    // Source Control's count of changed files (#168), at the bottom
    // right, read with the button.
    if (it.action == .toggle_source_control and v.scm.changed() > 0) {
        const pad = @round(2 * s);
        try countBadge(v, f, .{ .x = r.x, .y = r.y + r.h / 2, .w = r.w - pad, .h = r.h / 2 - pad }, v.scm.changed(), "changed");
    }
    // Plugins with an update offered (#348).
    if (it.action == .show_plugins and v.plugin_updates > 0) {
        const pad = @round(2 * s);
        try countBadge(v, f, .{ .x = r.x, .y = r.y + r.h / 2, .w = r.w - pad, .h = r.h / 2 - pad }, v.plugin_updates, "updates");
    }
    return clicked;
}
