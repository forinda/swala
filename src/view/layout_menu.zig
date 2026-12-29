// SPDX-License-Identifier: MIT

//! The title row's layout buttons (#533), as VS Code's: the side bar,
//! the panel and the secondary side bar, each a pressed toggle while it
//! shows, its key in its tooltip; then Customize Layout…, a menu of the
//! window's pieces (`config.Options.Chrome`), each checked while it
//! shows, and the panel's position. `layout.title_buttons` and
//! `layout.customize_button` hide them.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const keymap = @import("../keymap.zig");
const Options = @import("../config.zig").Options;
const PanelPosition = @import("../config.zig").PanelPosition;
const layout_cmds = @import("../commands/layout.zig");

/// What the menu's state is between frames.
pub const State = struct {
    open: bool = false,
    /// Under Customize Layout's button, last drawn.
    anchor: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    owner: zui.Id = .none,
    /// Opened by its button: the keys go back to it on close; else
    /// (the command, View's item) back where they were.
    from_button: bool = false,
};

const Toggle = struct { icon: zui.icons.Icon, label: []const u8, action: keymap.Action };

const toggles = [_]Toggle{
    .{ .icon = zui.icons.lucide.panel_left, .label = "Toggle Primary Side Bar", .action = .toggle_explorer },
    .{ .icon = zui.icons.lucide.panel_bottom, .label = "Toggle Panel", .action = .toggle_panel },
    .{ .icon = zui.icons.lucide.panel_right, .label = "Toggle Secondary Side Bar", .action = .toggle_secondary_side_bar },
};

fn shown(v: *const View, i: usize) bool {
    return switch (i) {
        // Any side view: the bar is there.
        0 => v.explorer.shown or v.project.open or v.scm.shown or v.outline_shown or v.plugins_shown or v.debug_shown or v.composer_shown,
        1 => v.dock.open,
        else => v.secondary.shown,
    };
}

/// The buttons' width in a row `h` tall.
/// The side view shown, as the action that shows it.
fn sideView(v: *const View) keymap.Action {
    if (v.project.open) return .open_project_search;
    if (v.scm.shown) return .toggle_source_control;
    if (v.outline_shown) return .toggle_outline;
    if (v.plugins_shown) return .show_plugins;
    if (v.debug_shown) return .toggle_run_and_debug;
    if (v.composer_shown) return .toggle_composer;
    return .toggle_explorer;
}

pub fn width(v: *const View, h: f32) f32 {
    var n: f32 = 0;
    if (v.options.chrome.title_buttons) n += toggles.len;
    if (v.options.chrome.customize_button) n += 1;
    return n * h;
}

/// The buttons right-aligned in `rect` (a button's side its height);
/// one pressed runs its action next frame (`View.menu_action`).
pub fn buttons(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
    const side = rect.h;
    const inner = @round(5 * f.scale);
    var x = rect.x + rect.w - width(v, side);
    if (x < rect.x) return;
    if (v.options.chrome.title_buttons) for (toggles, 0..) |t, i| {
        const r: zui.DrawList.Rect = .{ .x = x, .y = rect.y, .w = side, .h = side };
        const b: zui.DrawList.Rect = .{ .x = r.x + inner, .y = r.y + inner, .w = r.w - 2 * inner, .h = r.h - 2 * inner };
        if (try zui.widgets.iconButton(f, @src(), b, t.icon, t.label, .{ .key = i, .variant = .flat })) {
            // Any side view showing: the bar hidden, whichever it is, and
            // that view the one shown again next (Search needs a folder).
            if (i == 0 and shown(v, 0)) {
                v.side_last = sideView(v);
                v.hideSideViews();
            } else v.menu_action = if (i == 0) (if (v.side_last == .open_project_search and v.project.root.len == 0) .toggle_explorer else v.side_last) else t.action;
            f.redrawIn(0);
        }
        const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        node.role = .toggle_button;
        node.state.pressed = shown(v, i);
        const tip = try tipOf(v, f, t.label, @tagName(t.action));
        node.description = tip;
        // Pressed: an accent bar under it, as the editor actions mark theirs.
        if (node.state.pressed) try f.draw(.{ .rect = .{ .bounds = .{ .x = b.x, .y = b.y + b.h, .w = b.w, .h = @round(2 * f.scale) }, .color = f.theme.colors.accent } });
        try zui.widgets.tooltip(f, @src(), r, node.description, .{ .key = i });
        x += side;
    };
    if (v.options.chrome.customize_button) {
        const r: zui.DrawList.Rect = .{ .x = x, .y = rect.y, .w = side, .h = side };
        const b: zui.DrawList.Rect = .{ .x = r.x + inner, .y = r.y + inner, .w = r.w - 2 * inner, .h = r.h - 2 * inner };
        const src = @src();
        v.layout_menu.owner = f.id(src, 0);
        v.layout_menu.anchor = r;
        if (try zui.widgets.iconButton(f, src, b, zui.icons.lucide.layout_template, "Customize Layout…", .{ .variant = .flat })) {
            v.layout_menu.open = true;
            v.layout_menu.from_button = true;
            f.redrawIn(0);
        }
        const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        node.state.has_popup = true;
        node.state.expandable = true;
        node.state.expanded = v.layout_menu.open;
        try zui.widgets.tooltip(f, @src(), r, "Customize Layout…", .{});
    }
}

fn tipOf(v: *const View, f: *zui.Ui.Frame, label: []const u8, action: []const u8) ![]const u8 {
    var kb: [64]u8 = undefined;
    const keys = v.keymap.shortcut(&kb, action) orelse return label;
    return std.fmt.allocPrint(f.arena, "{s} ({s})", .{ label, keys });
}

/// `customize_layout`: the menu under its button, or under the title
/// row's end when the button is hidden.
pub fn open(v: *View) void {
    v.layout_menu.open = true;
    v.layout_menu.from_button = false;
}

const positions = [_]PanelPosition{ .bottom, .left, .right };

/// The menu, while open: a choice toggles its piece or moves the panel.
pub fn build(v: *View, f: *zui.Ui.Frame) !void {
    if (!v.layout_menu.open) return;
    const n = Options.chrome_keys.len;
    const subs = try f.arena.alloc(zui.widgets.MenuItem, positions.len);
    for (positions, subs) |p, *it| it.* = .{ .label = switch (p) {
        .bottom => "Bottom",
        .left => "Left",
        .right => "Right",
    }, .checked = v.dock.position == p };
    const items = try f.arena.alloc(zui.widgets.MenuItem, n + 2);
    for (0..n) |i| items[i] = .{ .label = layout_cmds.labelOf(i), .checked = v.options.chromeAt(i) };
    items[n] = .{ .separator = true };
    items[n + 1] = .{ .label = "Panel Position", .items = subs };
    var a = v.layout_menu.anchor;
    // The button hidden (the command, the palette): under the row's end.
    if (a.w == 0 or !v.options.chrome.customize_button) a = .{ .x = f.client.x + f.client.w - 1, .y = f.client.y, .w = 1, .h = zui.widgets.controlHeight(f) };
    const back: zui.Id = if (v.layout_menu.from_button) v.layout_menu.owner else .none;
    const pick = (try zui.widgets.popupMenu(f, back, a, &v.layout_menu.open, items, .{ .label = "Customize Layout" })) orelse return;
    f.redrawIn(0);
    if (pick.item < n) {
        v.toggleChrome(pick.item);
    } else if (pick.item == n + 1) if (pick.sub) |k| v.movePanel(positions[k]);
}
