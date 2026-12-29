// SPDX-License-Identifier: MIT
//! The bottom dock (#369): one panel along the bottom, a tab per panel
//! (Problems with its count, References while there are some, Output,
//! Search with a folder open, Terminal, the Debug Console once a session
//! started, each plugin's panel), one shown at a time; the shown panel's
//! actions at the strip's right, then Maximize and Hide. Its height and
//! last tab kept in the folder's session; `toggle_panel` (Ctrl+J) hides
//! it and brings it back on that tab. As VS Code's panel:
//! https://code.visualstudio.com/docs/getstarted/userinterface#_panel
//!
//! The panels keep their own open flags (`ProblemsPanel.open` and its
//! `tab`, `ProjectPanel.open`, `Terminals.shown`, `PluginPanels.shown`):
//! `show` and `hide` set them, and `sync` each frame makes one that
//! opened itself (a debugger's program in a terminal, Output from a
//! notice) the one shown, the others hidden.
//
// ponytail: the tabs don't move or close and the panels stay at the
// bottom; zui's `beginDock` once it has an app's actions in the strip,
// the edges allowed and panels that don't close (a zui issue), with
// #149's side areas.
const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const lucide = zui.icons.lucide;
const View = @import("../view.zig").View;
const ProblemsPanel = @import("../problems_panel.zig").ProblemsPanel;

/// A panel of the dock.
pub const Tab = enum { problems, references, output, terminal, debug_console, plugin, composer };

/// Whether `id` lives in the panel (#497): else its flag isn't the dock's.
fn here(v: *const View, id: @import("../config.zig").ViewId) bool {
    return v.places.get(id) == .panel;
}

/// What the session keeps of the dock's tab: a plugin's panel by its
/// plugin's id and its index among that plugin's panels.
pub const Saved = struct { tab: Tab, plugin: []const u8 = "", index: usize = 0 };

/// Most panels a plugin's id names (`Saved.index`).
pub const max_saved_index = 64;

/// `panel <name>` or `panel plugin <id> <index>`; null when it isn't one.
pub fn parseSaved(text: []const u8) ?Saved {
    var it = std.mem.splitScalar(u8, text, ' ');
    const name = it.next() orelse return null;
    const tab = std.meta.stringToEnum(Tab, name) orelse return null;
    if (tab != .plugin) return if (it.next() == null) .{ .tab = tab } else null;
    const id = it.next() orelse return null;
    if (!@import("../plugin.zig").validId(id)) return null;
    const index = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
    if (index >= max_saved_index or it.next() != null) return null;
    return .{ .tab = .plugin, .plugin = id, .index = index };
}

pub fn writeSaved(s: Saved, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (s.tab == .plugin) return out.print("panel plugin {s} {d}\n", .{ s.plugin, s.index });
    try out.print("panel {t}\n", .{s.tab});
}

/// Which panel's open flag is up (at most one, `sync` makes it so).
const Flags = struct {
    problems: ?ProblemsPanel.Tab = null,
    terminal: bool = false,
    composer: bool = false,
    plugin: ?usize = null,
};

pub const Dock = struct {
    /// The tab shown, or shown last while hidden.
    tab: Tab = .problems,
    /// The plugin panel `tab = .plugin` means, by its plugin's id and
    /// its index among that plugin's panels (`pluginPos` finds it in
    /// `PluginPanels.list`, which a reload reorders; the session's is
    /// kept before the plugins' panels are listed).
    plugin_buf: [@import("../plugin.zig").max_id]u8 = undefined,
    plugin_len: usize = 0,
    plugin_index: usize = 0,
    /// Shown this frame.
    open: bool = false,
    /// Its height as a fraction of the room under the bars (#266);
    /// NaN until resized.
    size: f32 = std.math.nan(f32),
    /// Its width on the left or right (#495) as a fraction of the
    /// editor's; NaN until resized.
    width: f32 = std.math.nan(f32),
    /// Where it's laid out (#495): `panel.position` as the app last
    /// copied it, or as `move_panel` moved it since.
    position: @import("../config.zig").PanelPosition = .bottom,
    /// `layoutBottom` laid it out below the text this frame.
    below: bool = false,
    /// It takes the text's room too (`toggle_maximized_panel`).
    maximized: bool = false,
    /// Give the text the keys next frame (it just hid): the view's to do.
    give_back: bool = false,
    /// Where it was last laid out (keys in it: `holdsKeys`); empty hidden.
    rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The tab strip's id (an F6 stop), `.none` hidden.
    strip_id: zui.Id = .none,
    /// The keys were in it last frame (`noteHeld`).
    held: bool = false,
    /// The panels' flags after the last `show`, `hide` or `sync`.
    last: Flags = .{},

    /// The session's name for the tab.
    pub fn saved(d: *const Dock, v: *const View) ?Saved {
        _ = v;
        if (d.tab != .plugin) return .{ .tab = d.tab };
        if (d.plugin_len == 0) return null;
        return .{ .tab = .plugin, .plugin = d.plugin_buf[0..d.plugin_len], .index = d.plugin_index };
    }
};

/// The plugin panel the dock names, by its place in the list now.
pub fn pluginPos(v: *const View) ?usize {
    const d = &v.dock;
    if (d.plugin_len == 0) return null;
    for (v.plugin_panels.list, 0..) |p, i| if (p.index == d.plugin_index and std.mem.eql(u8, p.plugin, d.plugin_buf[0..d.plugin_len])) return i;
    return null;
}

/// The dock names the plugin panel at `i` in the list.
fn notePlugin(v: *View, i: usize) void {
    const p = v.plugin_panels.list[i];
    setPlugin(&v.dock, p.plugin, p.index);
}

fn setPlugin(d: *Dock, id: []const u8, index: usize) void {
    d.plugin_len = @min(id.len, d.plugin_buf.len);
    @memcpy(d.plugin_buf[0..d.plugin_len], id[0..d.plugin_len]);
    d.plugin_index = index;
}

fn flags(v: *const View) Flags {
    return .{
        .problems = if (v.problems.open) v.problems.tab else null,
        .terminal = v.terminals.shown and here(v, .terminal),
        .composer = v.composer_shown and here(v, .composer),
        .plugin = v.plugin_panels.shown,
    };
}

fn ofProblems(t: ProblemsPanel.Tab) Tab {
    return switch (t) {
        .problems => .problems,
        .references => .references,
        .output => .output,
        .debug_console => .debug_console,
    };
}

fn problemsTab(t: Tab) ?ProblemsPanel.Tab {
    return switch (t) {
        .problems => .problems,
        .references => .references,
        .output => .output,
        .debug_console => .debug_console,
        else => null,
    };
}

/// The tab whose panel is up, if any.
pub fn current(v: *const View) ?Tab {
    const fl = flags(v);
    if (fl.problems) |t| return ofProblems(t);
    if (fl.terminal) return .terminal;
    if (fl.composer) return .composer;
    if (fl.plugin != null) return .plugin;
    return null;
}

/// Whether `t` shows (a plugin's panel: any).
pub fn shows(v: *const View, t: Tab) bool {
    return current(v) == t;
}

/// Every panel's flag down but `keep`'s; nothing given back.
fn closeOthers(v: *View, keep: Tab) void {
    if (problemsTab(keep) == null) v.problems.open = false;
    if (keep != .terminal and here(v, .terminal)) v.terminals.shown = false;
    if (keep != .composer and here(v, .composer)) v.composer_shown = false;
    if (keep != .plugin) v.plugin_panels.shown = null;
}

/// A panel that opened itself since the last frame becomes the one
/// shown; the others hide. Several in one frame: the terminal over a
/// plugin's over Search over Problems' tabs.
pub fn sync(v: *View) void {
    const d = &v.dock;
    const now = flags(v);
    var pick: ?Tab = null;
    if (now.problems) |t| if (d.last.problems != t) {
        pick = ofProblems(t);
    };
    if (now.plugin) |i| if (d.last.plugin != i) {
        pick = .plugin;
    };
    if (now.composer and !d.last.composer) pick = .composer;
    if (now.terminal and !d.last.terminal) pick = .terminal;
    if (pick) |t| {
        // A panel holding the keys hidden by one that opened itself
        // (a debugger's terminal, Show Output): the keys to the text.
        if (current(v)) |was| if (was != t and d.held) {
            d.give_back = true;
        };
        closeOthers(v, t);
    }
    if (current(v)) |t| {
        d.tab = t;
        if (t == .plugin) notePlugin(v, v.plugin_panels.shown.?);
        d.open = true;
    } else {
        if (d.open) d.give_back = true;
        d.open = false;
    }
    d.last = flags(v);
}

/// The dock shown on `t`, its panel given the keys (Terminal: a terminal
/// opened when none is).
pub fn show(v: *View, t: Tab) void {
    showFocus(v, t, true);
}

/// `show` without the keys: a view moved into the panel (#606 review).
pub fn showQuiet(v: *View, t: Tab) void {
    showFocus(v, t, false);
}

/// `show`, its panel given the keys only when `focus` (the strip's
/// arrows keep them on the tabs).
fn showFocus(v: *View, t: Tab, focus: bool) void {
    // Living in a side bar (#497): shown there.
    if (t == .terminal and !here(v, .terminal)) return @import("places.zig").showTerminal(v);
    switch (t) {
        .problems, .references => {
            v.problems.open = true;
            v.problems.tab = problemsTab(t).?;
            v.problems.focus_list = true;
        },
        .output => v.problems.showOutput(null),
        .debug_console => v.problems.showConsole(),
        .terminal => if (!v.terminals.shown) {
            v.terminals.shown = true;
            v.terminals.focus_grid = true;
            if (v.terminals.list.items.len == 0) v.terminals.want_new = true;
        },
        .plugin => if (v.plugin_panels.list.len > 0) {
            v.plugin_panels.show(pluginPos(v) orelse 0);
        } else return,
        .composer => {
            if (!here(v, .composer)) return;
            v.composer_shown = true;
            if (v.composer) |c| c.focus_input = focus;
        },
    }
    if (!focus) {
        v.problems.focus_list = false;
        v.terminals.focus_grid = false;
        v.plugin_panels.focus_grid = false;
    }
    v.problems.give_back = false;
    v.terminals.give_back = false;
    v.plugin_panels.give_back = false;
    closeOthers(v, t);
    v.dock.give_back = false;
    sync(v);
}

/// The dock hidden and the keys back to the text; its panels keep what
/// they hold (a search's results, the shells).
pub fn hide(v: *View) void {
    v.problems.open = false;
    if (here(v, .terminal)) v.terminals.shown = false;
    if (here(v, .composer)) v.composer_shown = false;
    v.plugin_panels.shown = null;
    sync(v);
    v.dock.give_back = true;
}

/// `t` hidden when it shows, else shown.
pub fn toggle(v: *View, t: Tab) void {
    if (t == .terminal and !here(v, .terminal)) return @import("places.zig").toggle(v, .terminal) catch {};
    if (shows(v, t) and (t != .plugin or v.plugin_panels.shown == pluginPos(v))) hide(v) else show(v, t);
}

/// `toggle_panel`: hidden, or shown on the tab shown last (Problems when
/// that one isn't there now).
pub fn togglePanel(v: *View) void {
    if (v.dock.open) return hide(v);
    var t = v.dock.tab;
    if (!listedNow(v, t)) t = .problems;
    show(v, t);
}

fn listedNow(v: *const View, t: Tab) bool {
    return switch (t) {
        .references => (if (v.servers) |sv| sv.refs.places.len else 0) > 0,
        .debug_console => if (v.debugging) |dg| dg.console_listed else false,
        .plugin => pluginPos(v) != null,
        .terminal => here(v, .terminal),
        .composer => here(v, .composer) and @import("composer.zig").available(v),
        else => true,
    };
}

/// The session's tab (`restore`): a plugin's kept by id and index,
/// found once its panels are listed (Problems while it isn't there).
/// Before a folder's session is restored: hidden, on Problems, till it
/// says otherwise; the folder before's panels and tab don't carry over.
pub fn reset(v: *View) void {
    hide(v);
    v.dock.tab = .problems;
    v.dock.plugin_len = 0;
    v.dock.maximized = false;
}

pub fn restore(v: *View, s: Saved) void {
    v.dock.tab = s.tab;
    if (s.tab == .plugin) setPlugin(&v.dock, s.plugin, s.index);
}

/// A tab listed in the strip.
const Item = struct { tab: Tab, plugin: usize = 0 };

/// Most tabs: the fixed ones and each plugin's panel.
pub const max_items = 6 + max_plugin_tabs;
/// Plugin panels listed as tabs at most (a plugin's many panels past it
/// reached through the palette's "Show <title>").
pub const max_plugin_tabs = 16;

fn listed(v: *const View, buf: *[max_items]Item) []Item {
    var n: usize = 0;
    for ([_]Tab{ .problems, .references, .output, .terminal, .debug_console, .composer }) |t| if (listedNow(v, t)) {
        buf[n] = .{ .tab = t };
        n += 1;
    };
    for (0..@min(v.plugin_panels.list.len, max_plugin_tabs)) |i| {
        buf[n] = .{ .tab = .plugin, .plugin = i };
        n += 1;
    }
    return buf[0..n];
}

fn isShown(v: *const View, it: Item) bool {
    return v.dock.open and v.dock.tab == it.tab and (it.tab != .plugin or pluginPos(v) == it.plugin);
}

/// `cycle` from a key at event `ei`: what's typed after it in the frame
/// goes to the strip (nothing), not the panel left (a hidden shell);
/// the panel shown takes the keys next frame.
pub fn cycleFrom(v: *View, f: *zui.Ui.Frame, back: bool, ei: usize) void {
    cycle(v, back);
    if (v.dock.strip_id != .none) f.focusAfter(v.dock.strip_id, ei);
}

/// Ctrl+PageDown / Ctrl+PageUp in the dock: the next or previous tab.
pub fn cycle(v: *View, back: bool) void {
    var buf: [max_items]Item = undefined;
    const items = listed(v, &buf);
    if (items.len == 0) return;
    var at: usize = 0;
    for (items, 0..) |it, i| if (isShown(v, it)) {
        at = i;
    };
    const next = items[if (back) (at + items.len - 1) % items.len else (at + 1) % items.len];
    choose(v, next, true);
}

fn choose(v: *View, it: Item, focus: bool) void {
    if (it.tab == .plugin) notePlugin(v, it.plugin);
    showFocus(v, it.tab, focus);
}

/// Whether the key event `ei` went to a control in the dock (laid out
/// last frame): its tabs move with Ctrl+PageUp/Down there.
pub fn holdsKeys(v: *const View, f: *const zui.Ui.Frame, ei: usize) bool {
    if (ei >= f.targets.len) return false;
    return inDock(v, f, f.targets[ei]);
}

/// Before `sync`: whether the focus is in the dock.
pub fn noteHeld(v: *View, f: *const zui.Ui.Frame) void {
    v.dock.held = if (f.input) |in| inDock(v, f, in.focused) else false;
}

fn inDock(v: *const View, f: *const zui.Ui.Frame, id: zui.Id) bool {
    if (!v.dock.open or id == .none) return false;
    const in = f.input orelse return false;
    const d = v.dock.rect;
    // ponytail: zui's dock's `partAt` copied (last frame's regions);
    // gone with `beginDock` once zui says which area holds a key (the
    // zui issue in this file's header).
    for (in.regions.items) |reg| if (reg.id == id) {
        const cx = reg.rect.x + reg.rect.w / 2;
        const cy = reg.rect.y + reg.rect.h / 2;
        return cx >= d.x and cx < d.x + d.w and cy >= d.y and cy < d.y + d.h;
    };
    return false;
}

/// Problems' tab label: "Problems (3)" with any.
fn labelOf(arena: std.mem.Allocator, v: *const View, it: Item, problems: usize) ![]const u8 {
    return switch (it.tab) {
        .problems => if (problems > 0) try std.fmt.allocPrint(arena, "Problems ({d})", .{problems}) else "Problems",
        .references => "References",
        .output => "Output",
        .terminal => "Terminal",
        .debug_console => "Debug Console",
        .plugin => v.plugin_panels.list[it.plugin].title,
        .composer => "Composer",
    };
}

/// The strip along the dock's top: the tabs at its start, the shown
/// panel's actions, Maximize and Hide at its end. The body under it,
/// for the panel; the id the tabs say they control (its `tab_panel`).
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, problems: usize) !struct { body: zui.DrawList.Rect, panel: zui.Id } {
    const s = f.scale;
    const ch = w.controlHeight(f);
    const pad = @round(8 * s);
    const panel_id = f.id(@src(), 0);
    var buf: [max_items]Item = undefined;
    const items = listed(v, &buf);
    var labels: [max_items][]const u8 = undefined;
    var sel: usize = 0;
    for (items, 0..) |it, i| {
        labels[i] = try labelOf(f.arena, v, it, problems);
        if (isShown(v, it)) sel = i;
    }
    // The tabs keep 300 px, or half a narrower strip; the panel's own
    // actions go when they don't fit beside them (their commands stay).
    // ponytail: dropped whole, not shrunk or put in a menu; zui's dock
    // lays this out once swala moves to `beginDock`.
    const fixed_w = 2 * ch + pad;
    var own_w = ownWidth(v, f, ch);
    // Not beside the tabs: on a row of their own under them (#495
    // review: a side panel is narrow), when there's room for both rows.
    var below = false;
    if (own_w > 0 and rect.w - fixed_w - own_w < @min(rect.w / 2, @round(300 * s))) {
        below = rect.w >= @round(160 * s) and rect.h >= 3 * ch;
        if (!below) own_w = 0;
    }
    const tabs_room = @max(0, rect.w - fixed_w - if (below) 0 else own_w);
    const strip: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y, .w = tabs_room, .h = ch };
    const strip_src = @src();
    v.dock.strip_id = if (strip.w > 0) f.id(strip_src, 0) else .none;
    // A click on a tab gives its panel the keys (#298, #379 reviews);
    // the arrows keep them on the tabs.
    var clicked = false;
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.pressed) {
        const px = e.pointer_button.x;
        const py = e.pointer_button.y;
        clicked = clicked or (px >= strip.x and px < strip.x + strip.w and py >= strip.y and py < strip.y + strip.h);
    };
    if (strip.w > 0 and try w.tabs(f, strip_src, strip, labels[0..items.len], &sel, .{ .label = "Panels", .panel = panel_id }) and sel < items.len) choose(v, items[sel], clicked);
    // Left to right, as read: the panel's own, Maximize, Hide.
    const end_x = rect.x + rect.w - pad / 2;
    var x = end_x - 2 * ch;
    const own: zui.DrawList.Rect = if (below)
        .{ .x = rect.x + pad / 2, .y = rect.y + ch, .w = @max(0, rect.w - pad), .h = ch }
    else
        .{ .x = x - own_w, .y = rect.y, .w = @max(0, own_w - pad / 2), .h = ch };
    if (own_w > 0 and v.dock.open) switch (v.dock.tab) {
        .output => if (try v.problems.outputActions(f, own, v.output)) |said| {
            _ = v.toasts.show(said, .{});
        },
        .debug_console => try @import("debug_console.zig").actions(v, f, own),
        .terminal => {
            try terminalActions(v, f, .{ .x = own.x, .y = own.y, .w = @max(0, own.w - ch), .h = own.h });
            try @import("places.zig").moveButton(v, f, @src(), .{ .x = own.x + own.w - ch, .y = own.y, .w = ch, .h = ch }, .terminal);
        },
        .composer => try @import("places.zig").moveButton(v, f, @src(), .{ .x = own.x + own.w - ch, .y = own.y, .w = ch, .h = ch }, .composer),
        else => {},
    };
    const max_label = if (v.dock.maximized) "Restore Panel Size" else "Maximize Panel Size";
    if (try w.iconButton(f, @src(), .{ .x = x, .y = rect.y, .w = ch, .h = ch }, if (v.dock.maximized) lucide.minimize_2 else lucide.maximize_2, max_label, .{ .variant = .flat })) v.dock.maximized = !v.dock.maximized;
    x += ch;
    if (try w.iconButton(f, @src(), .{ .x = x, .y = rect.y, .w = ch, .h = ch }, lucide.x, "Hide Panel", .{ .variant = .flat })) hide(v);
    const top = if (below) 2 * ch else ch;
    return .{ .body = .{ .x = rect.x, .y = rect.y + top, .w = rect.w, .h = @max(0, rect.h - top) }, .panel = panel_id };
}

/// The room the shown panel's own actions take.
fn ownWidth(v: *const View, f: *const zui.Ui.Frame, ch: f32) f32 {
    const s = f.scale;
    return if (!v.dock.open) 0 else switch (v.dock.tab) {
        .output => @round(240 * s) + 2 * @round(96 * s) + @round(8 * s),
        .debug_console => 2 * @round(96 * s) + @round(8 * s),
        .terminal => (if (v.terminals.profiles.len > 0) profile_w * s else 0) + 4 * ch + @round(8 * s),
        .composer => ch + @round(8 * s),
        else => 0,
    };
}

/// The profile dropdown's width, logical pixels.
const profile_w = 140;

/// The terminal's: a dropdown opening a terminal with a profile (#585:
/// VS Code's launch profile, its value "Profile…" until one is chosen),
/// New, Split, Kill, right-aligned in `r`; the dropdown left out first
/// where there's no room.
pub fn terminalActions(v: *View, f: *zui.Ui.Frame, r: zui.DrawList.Rect) !void {
    const ch = r.h;
    const p = &v.terminals;
    const pw = @round(profile_w * f.scale);
    if (r.w < 3 * ch) return;
    const with_profiles = p.profiles.len > 0 and r.w >= pw + 3 * ch;
    var x = r.x + r.w - 3 * ch - if (with_profiles) pw else 0;
    if (with_profiles) {
        var names: std.ArrayList([]const u8) = .empty;
        try names.append(f.arena, "Profile…");
        for (p.profiles) |pr| {
            const def = if (p.default_profile) |d| std.mem.eql(u8, d, pr.name) else false;
            try names.append(f.arena, if (def) try std.fmt.allocPrint(f.arena, "{s} (default)", .{pr.name}) else pr.name);
        }
        var sel: usize = 0;
        if (try w.dropdown(f, @src(), .{ .x = x, .y = r.y, .w = pw - @round(4 * f.scale), .h = ch }, names.items, &sel, .{ .label = "New Terminal with Profile" }) and sel > 0) p.openProfile(sel - 1);
        x += pw;
    }
    if (try w.iconButton(f, @src(), .{ .x = x, .y = r.y, .w = ch, .h = ch }, lucide.plus, "New Terminal", .{ .variant = .flat })) p.openNew();
    x += ch;
    if (try w.iconButton(f, @src(), .{ .x = x, .y = r.y, .w = ch, .h = ch }, lucide.columns_2, "Split Terminal", .{ .variant = .flat })) p.openSplit();
    x += ch;
    if (try w.iconButton(f, @src(), .{ .x = x, .y = r.y, .w = ch, .h = ch }, lucide.trash_2, "Kill Terminal", .{ .variant = .flat })) killTerminal(v);
}

/// `kill_terminal`: the active terminal closed, its shell hung up; the
/// last one closing hides the dock.
pub fn killTerminal(v: *View) void {
    if (v.terminals.current()) |t| v.terminals.kill_number = t.number;
}
