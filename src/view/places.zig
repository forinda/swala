// SPDX-License-Identifier: MIT
//! Where each view lives (#497): the primary side bar left of the
//! editor, the secondary side bar right of it, or the panel; moved with
//! `move_view` (Move View… in the palette, a view's Move to… menu) and
//! kept as `layout.views` in config.json, as VS Code's "Move View":
//! https://code.visualstudio.com/docs/configure/custom-layout#_drag-and-drop-views-and-panels
//!
//! A view's own flag (`explorer.shown`, `project.open`, `scm.shown`,
//! `outline_shown`, `debug_shown`, `composer_shown`, `plugins_shown`,
//! `terminals.shown`) says it shows, wherever it lives; one shows in a
//! side bar at a time (`clearFor`, `sync`), the panel's dock keeps its
//! own one. A view keeps its state when it moves: it draws into any rect
//! from state on `View`.
//
// ponytail: no drag and drop of views (their tabs, activity bar icons)
// yet: an in-window drag onto the docks with targets highlighted, a
// follow-up story. A dock's last view (`View.place_last`) isn't kept in
// the session.
const std = @import("std");
const zui = @import("zui");
const config = @import("../config.zig");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");
const icons = @import("../icons.zig");

/// A view that can move (`config.ViewId`).
pub const ViewId = config.ViewId;
/// Where a view lives: a side bar or the panel (`config.ViewPlace`).
pub const Place = config.ViewPlace;
/// Whether a view may live at a place: the panel only the terminal's
/// and the composer's.
pub const allowed = config.viewAllowed;

/// The views the side bars show, in the order the activity bar lists them.
pub const order = [_]ViewId{ .explorer, .search, .source_control, .run_and_debug, .composer, .plugins, .outline, .terminal };

/// Where `id` lives now.
pub fn placeOf(v: *const View, id: ViewId) Place {
    return v.places.get(id);
}

/// Whether `id` shows, wherever it lives (its own flag).
pub fn isShown(v: *const View, id: ViewId) bool {
    return switch (id) {
        .explorer => v.explorer.shown,
        .search => v.project.open,
        .source_control => v.scm.shown,
        .outline => v.outline_shown,
        .run_and_debug => v.debug_shown,
        .composer => v.composer_shown,
        .plugins => v.plugins_shown,
        .terminal => v.terminals.shown,
    };
}

/// The view showing at `p`, a side bar (the first, before `sync`).
pub fn inPlace(v: *const View, p: Place) ?ViewId {
    for (order) |id| if (placeOf(v, id) == p and isShown(v, id)) return id;
    return null;
}

/// `id`'s flag down.
fn lower(v: *View, id: ViewId) void {
    switch (id) {
        .explorer => v.explorer.hide(),
        .search => v.project.open = false,
        .source_control => v.scm.shown = false,
        .outline => v.outline_shown = false,
        .run_and_debug => v.debug_shown = false,
        .composer => v.composer_shown = false,
        .plugins => v.plugins_shown = false,
        .terminal => v.terminals.shown = false,
    }
}

/// `id`'s flag up where it lives now, nothing else done: what it holds
/// kept, no command of its replayed (#606 review). In the panel, the
/// dock shown on it without the keys.
fn raise(v: *View, id: ViewId) void {
    if (placeOf(v, id) == .panel) return @import("dock.zig").showQuiet(v, tabOf(id));
    clearFor(v, id);
    switch (id) {
        .explorer => v.explorer.shown = true,
        .search => v.project.open = true,
        .source_control => v.scm.shown = true,
        .outline => v.outline_shown = true,
        .run_and_debug => v.debug_shown = true,
        .composer => v.composer_shown = true,
        .plugins => v.plugins_shown = true,
        .terminal => v.terminals.shown = true,
    }
}

/// `id` hidden: in the panel, the dock hidden when it shows it; in a
/// side bar, the keys back to the text (it may have had them).
pub fn hide(v: *View, id: ViewId) void {
    if (!isShown(v, id)) return;
    if (placeOf(v, id) == .panel) {
        const dock = @import("dock.zig");
        if (dock.shows(v, tabOf(id))) return dock.hide(v);
    }
    lower(v, id);
    if (v.bar_keys.get(placeOf(v, id))) v.group_focus = true;
}

/// After the side bars are built: which of them holds the keys (the
/// focused node inside its rect).
pub fn noteKeys(v: *View, f: *const zui.Ui.Frame, primary: ?zui.DrawList.Rect, secondary: ?zui.DrawList.Rect) void {
    v.bar_keys = .initFill(false);
    const in = f.input orelse return;
    if (in.focused == .none) return;
    for (f.semantics.nodes.items) |n| if (n.id == in.focused) {
        const x = n.bounds.x + n.bounds.w / 2;
        const y = n.bounds.y + n.bounds.h / 2;
        for ([_]struct { Place, ?zui.DrawList.Rect }{ .{ .primary, primary }, .{ .secondary, secondary } }) |pr| if (pr[1]) |r| {
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) v.bar_keys.set(pr[0], true);
        };
        return;
    };
}

/// Whether `id` can show now: Search and Source Control need a folder,
/// the Composer a plugin's composer on.
pub fn canShow(v: *const View, id: ViewId) bool {
    return switch (id) {
        .search, .source_control => v.project.root.len > 0,
        .composer => @import("composer.zig").available(v),
        else => true,
    };
}

fn tabOf(id: ViewId) @import("dock.zig").Tab {
    return if (id == .composer) .composer else .terminal;
}

/// Every view at side bar `p` hidden, remembered as the one its toggle
/// brings back.
pub fn hideIn(v: *View, p: Place) void {
    for (order) |id| if (placeOf(v, id) == p and isShown(v, id)) {
        v.place_last.set(p, id);
        lower(v, id);
        if (v.bar_keys.get(p)) v.group_focus = true;
    };
}

/// Before `id` shows: the others in its side bar hidden, the secondary
/// side bar opened for it.
pub fn clearFor(v: *View, id: ViewId) void {
    const p = placeOf(v, id);
    if (p == .panel) return; // the dock's `show` does it
    for (order) |o| if (o != id and placeOf(v, o) == p and isShown(v, o)) lower(v, o);
    if (p == .secondary) v.secondary.shown = true;
}

/// `id` shown where it lives, given the keys as its own command does.
pub fn show(v: *View, id: ViewId) Editor.Error!void {
    const input = @import("input.zig");
    switch (id) {
        // No folder: its Open Folder page.
        .explorer => if (!v.explorer.shown) try input.toggleExplorer(v),
        .search => if (input.hasProject(v)) {
            clearFor(v, .search);
            try v.project.show(v.editor.gpa, v.editor);
        },
        .source_control => if (!v.scm.shown) try input.toggleSourceControl(v),
        .outline => if (!v.outline_shown) try @import("lsp_info.zig").toggleOutline(v),
        .run_and_debug => @import("run_debug.zig").show(v),
        .composer => try @import("composer.zig").show(v),
        .plugins => if (!v.plugins_shown) try v.showPlugins(),
        .terminal => showTerminal(v),
    }
}

/// The terminal shown where it lives, a terminal opened when none is.
pub fn showTerminal(v: *View) void {
    if (placeOf(v, .terminal) == .panel) return @import("dock.zig").show(v, .terminal);
    clearFor(v, .terminal);
    v.terminals.shown = true;
    v.terminals.focus_grid = true;
    if (v.terminals.list.items.len == 0) v.terminals.want_new = true;
}

/// `id` hidden when it shows, else shown.
pub fn toggle(v: *View, id: ViewId) Editor.Error!void {
    if (isShown(v, id)) hide(v, id) else try show(v, id);
}

/// Why a move is refused.
pub const MoveError = error{NotAllowed} || Editor.Error;

/// The person's move (the palette, the Move to… menu, `move_view` run
/// by them): `id` shown where it lands, whether it showed or not, and
/// given the keys where it has a control to take them (`focus`).
pub fn moveShown(v: *View, id: ViewId, to: Place) MoveError!void {
    try move(v, id, to);
    if (!isShown(v, id) and canShow(v, id)) try show(v, id);
    sync(v);
    focus(v, id);
}

/// `id`'s main control given the keys next frame.
// ponytail: Source Control, Outline and Plugins have no flag for it:
// the keys stay with the text there, F6 reaches them.
pub fn focus(v: *View, id: ViewId) void {
    if (!isShown(v, id)) return;
    switch (id) {
        .explorer => v.explorer.focus_list = true,
        .search => v.project.focus_query = true,
        // Made now when it wasn't yet (#606 review): its list is built
        // from it.
        .run_and_debug => if (@import("debugging.zig").of(v)) |d| {
            d.view.focus_list = true;
        } else |_| {},
        .composer => if (v.composer) |c| {
            c.focus_input = true;
        },
        .terminal => v.terminals.focus_grid = true,
        .source_control, .outline, .plugins => {},
    }
}

/// `move_view`: `id` lives at `to` from now on, shown there when it
/// showed; the app writes `layout.views` (`View.views_moved`). The keys
/// stay where they were: an agent's move, or `layout.views` read from a
/// folder's config, never gives a shell or the composer's box the keys
/// (#497 review); the person's `moveShown` gives them after.
pub fn move(v: *View, id: ViewId, to: Place) MoveError!void {
    if (!allowed(id, to)) return error.NotAllowed;
    if (placeOf(v, id) == to) return;
    const kept = keepKeys(v);
    defer kept.put(v);
    const was = isShown(v, id);
    // Off the old place first: a side bar it leaves closes with it.
    if (was) hide(v, id);
    // The secondary side bar it showed in closes with it, as when hidden.
    if (was and placeOf(v, id) == .secondary and inPlace(v, .secondary) == null) v.secondary.shown = false;
    v.places.set(id, to);
    v.views_moved = true;
    if (was) raise(v, id);
    sync(v);
}

/// Where the keys go and go back to, kept across a move: an agent's or
/// the config's never moves them (#497 review), nor where a hidden
/// dock gives them back to (#606 review).
const Keys = struct {
    group_focus: bool,
    focus_grid: bool,
    focus_input: bool,
    focus_list: bool,
    focus_query: bool,
    give_back: [4]bool,

    fn put(k: Keys, v: *View) void {
        v.group_focus = k.group_focus;
        v.terminals.focus_grid = k.focus_grid;
        if (v.composer) |c| c.focus_input = k.focus_input;
        v.explorer.focus_list = k.focus_list;
        v.project.focus_query = k.focus_query;
        v.dock.give_back = k.give_back[0];
        v.problems.give_back = k.give_back[1];
        v.terminals.give_back = k.give_back[2];
        v.plugin_panels.give_back = k.give_back[3];
    }
};

fn keepKeys(v: *View) Keys {
    return .{
        .group_focus = v.group_focus,
        .focus_grid = v.terminals.focus_grid,
        .focus_input = if (v.composer) |c| c.focus_input else false,
        .focus_list = v.explorer.focus_list,
        .focus_query = v.project.focus_query,
        .give_back = .{ v.dock.give_back, v.problems.give_back, v.terminals.give_back, v.plugin_panels.give_back },
    };
}

/// `layout.views` applied: every view where it says, those shown before
/// shown after (a swap of two side bars' views keeps both, #606 review),
/// the keys where they were.
pub fn placeAll(v: *View, to: config.ViewPlaces) void {
    const kept = keepKeys(v);
    defer kept.put(v);
    var shown: std.EnumSet(ViewId) = .empty;
    var moved: std.EnumSet(ViewId) = .empty;
    for (std.enums.values(ViewId)) |id| {
        if (placeOf(v, id) == to.get(id) or !allowed(id, to.get(id))) continue;
        moved.insert(id);
        if (isShown(v, id)) {
            shown.insert(id);
            hide(v, id);
        }
    }
    var it = moved.iterator();
    while (it.next()) |id| v.places.set(id, to.get(id));
    var up = shown.iterator();
    while (up.next()) |id| raise(v, id);
    if (inPlace(v, .secondary) == null) v.secondary.shown = false;
    sync(v);
}

/// Each frame, before the window is laid out: a view that showed
/// itself since the last frame (a debugger's program in a terminal)
/// wins its side bar, the others there hidden; the secondary side bar
/// opens for its view and closes when the view it had hides.
pub fn sync(v: *View) void {
    // The Move to… menu's choice, made last frame: after that frame's
    // views were built, so none is built twice in one.
    if (v.move_pending) |m| {
        v.move_pending = null;
        moveShown(v, m.view, m.to) catch |e| v.say(.warning, "{s} couldn't move: {s}", .{ titleOf(m.view), whyOf(e) });
    }
    var now: std.EnumSet(ViewId) = .empty;
    for (order) |id| if (isShown(v, id) and placeOf(v, id) != .panel) now.insert(id);
    for ([_]Place{ .primary, .secondary }) |p| {
        var fresh: ?ViewId = null;
        var count: usize = 0;
        for (order) |id| if (now.contains(id) and placeOf(v, id) == p) {
            count += 1;
            if (fresh == null and !v.places_seen.contains(id)) fresh = id;
        };
        if (count > 1) {
            const keep = fresh orelse inPlace(v, p).?;
            for (order) |id| if (id != keep and now.contains(id) and placeOf(v, id) == p) {
                lower(v, id);
                now.remove(id);
            };
        }
    }
    if (inPlace(v, .secondary) != null) {
        v.secondary.shown = true;
    } else for (order) |id| if (v.places_seen.contains(id) and placeOf(v, id) == .secondary and v.secondary.shown) {
        // Its view hidden (its own toggle): the bar with it.
        v.place_last.set(.secondary, id);
        v.secondary.shown = false;
        break;
    };
    v.places_seen = now;
}

/// `toggle_primary_side_bar` / `toggle_secondary_side_bar`: the side
/// bar's view hidden (remembered), or the one it hid shown again, else
/// the first view living there (the Explorer first on the left).
pub fn toggleBar(v: *View, p: Place) Editor.Error!void {
    if (p == .secondary and v.secondary.shown) {
        const held = v.bar_keys.get(.secondary) or v.secondary.held;
        hideIn(v, .secondary);
        v.secondary.shown = false;
        if (held) v.group_focus = true;
        v.places_seen = .empty;
        return;
    }
    if (p == .primary and inPlace(v, .primary) != null) {
        hideIn(v, .primary);
        return;
    }
    const last = v.place_last.get(p);
    var pick: ?ViewId = null;
    if (last) |l| if (placeOf(v, l) == p and canShow(v, l)) {
        pick = l;
    };
    if (pick == null) for (order) |id| if (placeOf(v, id) == p and canShow(v, id)) {
        pick = id;
        break;
    };
    if (p == .secondary) v.secondary.shown = true;
    if (pick) |id| try show(v, id);
}

/// A view's name, as its heading and in Move View….
pub fn titleOf(id: ViewId) []const u8 {
    return switch (id) {
        .explorer => "Explorer",
        .search => "Search",
        .source_control => "Source Control",
        .outline => "Outline",
        .run_and_debug => "Run and Debug",
        .composer => "Composer",
        .plugins => "Plugins",
        .terminal => "Terminal",
    };
}

/// A place's name, as Move View… lists it.
pub fn placeTitle(p: Place) []const u8 {
    return switch (p) {
        .primary => "Primary Side Bar",
        .secondary => "Secondary Side Bar",
        .panel => "Panel",
    };
}

/// A view's icon, as the activity bar and its header show it.
pub fn iconOf(id: ViewId) zui.icons.Icon {
    const lucide = zui.icons.lucide;
    return switch (id) {
        .explorer => icons.ui(.explorer),
        .search => icons.ui(.search),
        .source_control => icons.ui(.source_control),
        .outline => lucide.list_tree,
        .run_and_debug => lucide.bug_play,
        .composer => lucide.bot,
        .plugins => lucide.blocks,
        .terminal => lucide.terminal,
    };
}

/// The command that shows `id`, for its keys in a tooltip.
pub fn actionOf(id: ViewId) []const u8 {
    return switch (id) {
        .explorer => "toggle_explorer",
        .search => "open_project_search",
        .source_control => "toggle_source_control",
        .outline => "toggle_outline",
        .run_and_debug => "toggle_run_and_debug",
        .composer => "toggle_composer",
        .plugins => "show_plugins",
        .terminal => "toggle_terminal",
    };
}

/// A "Move View" button at `r` (a `has_popup` icon button) opening a
/// menu of the other places `id` can go; a choice moves it.
pub fn moveButton(v: *View, f: *zui.Ui.Frame, comptime src: std.builtin.SourceLocation, r: zui.DrawList.Rect, id: ViewId) !void {
    const own = f.id(src, 0);
    const label = try std.fmt.allocPrint(f.arena, "Move {s} to…", .{titleOf(id)});
    if (try zui.widgets.iconButton(f, src, r, zui.icons.lucide.move, label, .{ .variant = .flat })) {
        v.move_menu = .{ .view = id, .owner = own, .anchor = r };
        f.redrawIn(0);
    }
    const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
    node.state.has_popup = true;
    node.state.expandable = true;
    node.state.expanded = if (v.move_menu) |m| m.owner == own else false;
    try zui.widgets.tooltip(f, @src(), r, label, .{ .key = @backingInt(id) });
}

/// The Move to… menu while open (`View.move_menu`).
pub fn buildMenu(v: *View, f: *zui.Ui.Frame) !void {
    const m = v.move_menu orelse return;
    var targets: [3]Place = undefined;
    var labels: [3]zui.widgets.MenuItem = undefined;
    var n: usize = 0;
    for (std.enums.values(Place)) |p| if (p != placeOf(v, m.view) and allowed(m.view, p)) {
        targets[n] = p;
        labels[n] = .{ .label = switch (p) {
            .primary => "Move to Primary Side Bar",
            .secondary => "Move to Secondary Side Bar",
            .panel => "Move to Panel",
        } };
        n += 1;
    };
    var open = true;
    const pick = try zui.widgets.popupMenu(f, m.owner, m.anchor, &open, labels[0..n], .{ .label = "Move To" });
    if (!open) v.move_menu = null;
    if (pick) |k| {
        v.move_menu = null;
        v.move_pending = .{ .view = m.view, .to = targets[k.item] };
        f.redrawIn(0);
    }
}

/// A failed move in words.
pub fn whyOf(e: MoveError) []const u8 {
    return switch (e) {
        error.NotAllowed => "only the Terminal and the Composer go in the panel",
        error.OutOfMemory => "out of memory",
        else => "it can't show now",
    };
}
