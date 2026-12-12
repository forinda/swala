// SPDX-License-Identifier: MIT

//! The window's menu bar (#116): File, Edit, Selection, View and Go,
//! each item an action swala already has (a keymap action or an editor
//! command), shown with the keys bound to it in the keymap, rebinding
//! included. zui's `menuBar` does the rest: hover between menus, F10 or
//! Alt alone to reach the titles, Alt+letter for the `&` mnemonics
//! (https://developer.gnome.org/hig/patterns/controls/menus.html).

const std = @import("std");
const zui = @import("zui");
const keymap = @import("keymap.zig");

/// What an item does.
pub const Entry = union(enum) {
    /// Run as the shortcut bound to it would (`View.act`).
    action: keymap.Action,
    /// Close the window, asking first when something is unsaved.
    quit,
};

const Item = struct {
    label: []const u8 = "",
    entry: ?Entry = null,
    separator: bool = false,
};

const sep: Item = .{ .separator = true };

fn cmd(label: []const u8, c: @import("Editor.zig").Command) Item {
    return .{ .label = label, .entry = .{ .action = .{ .command = c } } };
}

fn act(label: []const u8, a: keymap.Action) Item {
    return .{ .label = label, .entry = .{ .action = a } };
}

const Menu = struct { title: []const u8, items: []const Item };

/// The menus, in order; titles with their mnemonic after `&`.
pub const menus = [_]Menu{
    .{ .title = "&File", .items = &.{
        act("New", .new_file),
        act("Open…", .open_file),
        sep,
        act("Save", .save),
        act("Close Tab", .close_tab),
        sep,
        act("Settings", .open_settings),
        sep,
        .{ .label = "Quit", .entry = .quit },
    } },
    .{ .title = "&Edit", .items = &.{
        cmd("Undo", .{ .undo = .{} }),
        cmd("Redo", .{ .redo = .{} }),
        sep,
        act("Cut", .cut),
        act("Copy", .copy),
        act("Paste", .paste),
        sep,
        cmd("Select All", .{ .select_all = .{} }),
        sep,
        act("Find", .open_find),
        act("Replace", .open_replace),
        act("Find in Project", .open_project_search),
    } },
    .{ .title = "&Selection", .items = &.{
        cmd("Add Cursor Below", .{ .add_cursor = .{} }),
        cmd("Select All Matches", .{ .select_all_matches = .{} }),
        cmd("Split Selections into Lines", .{ .split_lines = .{} }),
        cmd("Keep First Selection", .{ .collapse = .{} }),
        sep,
        cmd("Upper Case", .{ .upper_case = .{} }),
        cmd("Lower Case", .{ .lower_case = .{} }),
        cmd("Title Case", .{ .title_case = .{} }),
        sep,
        cmd("Sort Selections", .{ .sort_selections = .{} }),
        cmd("Unique Selections", .{ .unique_selections = .{} }),
        cmd("Reverse Selections", .{ .reverse_selections = .{} }),
    } },
    .{ .title = "&View", .items = &.{
        act("Command Palette", .open_palette),
        act("Explorer", .toggle_explorer),
        act("Problems", .toggle_problems),
    } },
    .{ .title = "&Go", .items = &.{
        act("Go to File", .quick_open),
        act("Go to Definition", .go_to_definition),
        act("Show Hover", .show_hover),
        sep,
        act("Next Tab", .next_tab),
        act("Previous Tab", .previous_tab),
        sep,
        cmd("Next Problem", .{ .next_problem = .{} }),
        cmd("Previous Problem", .{ .previous_problem = .{} }),
    } },
};

/// What the bar needs to know of the view.
pub const State = struct {
    /// The problems panel is shown (View › Problems checked).
    problems_open: bool,
    /// The explorer is shown (View › Explorer checked).
    explorer_shown: bool = false,
    /// The desktop has a file dialog (File › Open… enabled).
    can_open: bool = true,
};

/// The bar's height: none without the Ui's faces to write its titles
/// in (zui's `menuBar` measures with them).
pub fn height(f: *const zui.Ui.Frame) f32 {
    return if (f.faces.len == 0) 0 else zui.widgets.controlHeight(f);
}

/// The bar in `rect`; the entry chosen this frame, if any.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, km: *const keymap.Keymap, state: State) !?Entry {
    if (rect.h == 0) return null;
    // zui's bar paints only a title lit (hovered, open): the row behind
    // them is the app's, else it shows through.
    try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface } });
    var built: [menus.len]zui.widgets.Menu = undefined;
    for (menus, &built) |m, *b| {
        const items = try f.arena.alloc(zui.widgets.MenuItem, m.items.len);
        for (m.items, items) |it, *out| {
            out.* = .{ .label = it.label, .separator = it.separator };
            const e = it.entry orelse continue;
            if (e == .action) {
                const buf = try f.arena.alloc(u8, 64);
                out.shortcut = km.shortcut(buf, switch (e.action) {
                    .command => |c| @tagName(c),
                    else => |a| @tagName(a),
                }) orelse "";
                if (e.action == .toggle_problems) out.checked = state.problems_open;
                if (e.action == .toggle_explorer) out.checked = state.explorer_shown;
                if (e.action == .open_file) out.disabled = !state.can_open;
            }
        }
        b.* = .{ .label = m.title, .items = items };
    }
    const choice = try zui.widgets.menuBar(f, @src(), rect, &built, .{ .label = "Main Menu" }) orelse return null;
    return menus[choice.menu].items[choice.item].entry;
}

test "every item is a separator or does something, with a label" {
    for (menus) |m| for (m.items) |it| {
        try std.testing.expect(it.separator == (it.entry == null));
        try std.testing.expect(it.separator == (it.label.len == 0));
    };
}
