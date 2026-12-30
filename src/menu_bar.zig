// SPDX-License-Identifier: MIT

//! The window's menu bar (#116): File, Edit, Selection, View, Go and Run,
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

/// The menus, in order; titles with their mnemonic after `&`. Items
/// ending in "…" ask for more: the commands with no pattern open the
/// pattern prompt (`PromptKind.of`).
pub const menus = [_]Menu{
    .{ .title = "&File", .items = &.{
        act("New", .new_file),
        act("New Window", .new_window),
        act("Open…", .open_file),
        act("Open Folder…", .open_folder),
        act("Open Folder in New Window…", .open_folder_in_new_window),
        sep,
        act("Save", .save),
        act("Save As…", .save_as),
        act("Save All", .save_all),
        sep,
        act("Close Tab", .close_tab),
        act("Close Folder", .close_folder),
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
        cmd("Toggle Line Comment", .{ .toggle_line_comment = .{} }),
        cmd("Toggle Block Comment", .{ .toggle_block_comment = .{} }),
        sep,
        act("Find", .open_find),
        act("Replace", .open_replace),
        act("Find in Project", .open_project_search),
    } },
    .{ .title = "&Selection", .items = &.{
        cmd("Add Cursor Below", .{ .add_cursor = .{} }),
        cmd("Select All Matches", .{ .select_all_matches = .{} }),
        cmd("Split Selections into Lines", .{ .split_lines = .{} }),
        cmd("Select Matching…", .{ .select_matches = .{} }),
        cmd("Split Selections…", .{ .split_selections = .{} }),
        act("Pipe Through Command…", .pipe_selections),
        cmd("Keep Selections Matching…", .{ .keep_matching = .{} }),
        cmd("Drop Selections Matching…", .{ .drop_matching = .{} }),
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
        sep,
        act("Explorer", .toggle_explorer),
        act("Source Control", .toggle_source_control),
        act("Plugins", .show_plugins),
        act("Outline", .toggle_outline),
        act("Run and Debug", .toggle_run_and_debug),
        act("Composer", .toggle_composer),
        act("Secondary Side Bar", .toggle_secondary_side_bar),
        sep,
        act("Panel", .toggle_panel),
        act("Panel Position…", .move_panel),
        act("Move View…", .move_view),
        act("Problems", .toggle_problems),
        act("Output", .toggle_output),
        act("Debug Console", .toggle_debug_console),
        act("Terminal", .toggle_terminal),
        sep,
        act("Customize Layout…", .customize_layout),
        sep,
        act("Color Theme…", .select_theme),
    } },
    .{ .title = "&Go", .items = &.{
        act("Go to File", .quick_open),
        act("Go to Line…", .go_to_line),
        act("Go to Symbol in File…", .go_to_symbol),
        act("Go to Symbol in Workspace…", .go_to_workspace_symbol),
        act("Go to Definition", .go_to_definition),
        act("Peek Definition", .peek_definition),
        act("Show Hover", .show_hover),
        act("Find References", .find_references),
        act("Rename Symbol…", .rename_symbol),
        act("Code Actions…", .code_actions),
        act("Format Document", .format_document),
        sep,
        act("Next Tab", .next_tab),
        act("Previous Tab", .previous_tab),
        act("Reopen Closed Tab", .reopen_closed_tab),
        sep,
        cmd("Next Problem", .{ .next_problem = .{} }),
        cmd("Previous Problem", .{ .previous_problem = .{} }),
    } },
    // Alt+U: Alt+R is the find bar's regex toggle.
    .{ .title = "R&un", .items = &.{
        act("Start Debugging…", .start_debugging),
        act("Stop Debugging", .stop_debugging),
        act("Restart Debugging", .restart_debugging),
        sep,
        act("Run Without Debugging", .run_without_debugging),
        act("Run Last", .run_last),
        act("Edit Run Configuration…", .edit_run_configuration),
        act("Run File", .run_file),
        act("Run Selection in REPL", .run_selection),
        act("Stop Running", .stop_running),
        act("Rerun Last Test", .rerun_last_test),
        act("Rerun Failed Tests", .rerun_failed_tests),
        act("Run Task…", .run_task),
        act("Run Build Task", .run_build_task),
        act("Rerun Last Task", .rerun_last_task),
        act("Terminate Task", .terminate_task),
        sep,
        act("Continue", .continue_debugging),
        act("Pause", .pause_debugging),
        act("Step Over", .step_over),
        act("Step Into", .step_into),
        act("Step Out", .step_out),
        sep,
        act("Toggle Breakpoint", .toggle_breakpoint),
        act("Edit Breakpoint…", .edit_breakpoint_here),
        act("Remove All Breakpoints", .remove_all_breakpoints),
        sep,
        act("Add Watch Expression…", .add_watch),
        act("Open launch.json", .open_launch_json),
    } },
    .{ .title = "&Help", .items = &.{
        act("Welcome", .show_welcome),
        act("What's New", .show_release_notes),
        act("About swala", .show_about),
    } },
};

/// What the bar needs to know of the view.
pub const State = struct {
    /// The problems panel is shown (View › Problems checked).
    problems_open: bool,
    /// The bar takes its keys (F10, Alt, Alt+letter); off while the
    /// Keyboard Shortcuts page records them (#583).
    keys: bool = true,
    /// The panel shows Output (#361).
    output_shown: bool = false,
    /// The Debug Console the panel's tab shown (#327).
    console_shown: bool = false,
    /// The explorer is shown (View › Explorer checked).
    explorer_shown: bool = false,
    /// The terminal dock is shown (View › Terminal checked).
    terminal_shown: bool = false,
    /// The bottom panel shows (#369: View › Panel checked).
    panel_shown: bool = false,
    /// The secondary side bar shows (#496).
    secondary_shown: bool = false,
    /// The desktop has a file dialog (File › Open… enabled).
    can_open: bool = true,
    /// New windows can start (#552: Linux, a launcher set).
    can_windows: bool = true,
    /// A folder is open: Close Folder can act (#636).
    has_folder: bool = true,
    /// The text has the keys (Edit's text items act on it; else on the
    /// field with them, `editOp`).
    text_keys: bool = true,
    /// What the shown file's language server does (#261): Go's items
    /// for it enabled only when it does.
    references: bool = false,
    rename: bool = false,
    code_actions: bool = false,
    /// #262: the file's server lists symbols, searches the workspace's,
    /// formats.
    symbols: bool = false,
    workspace_symbols: bool = false,
    formatting: bool = false,
    outline_shown: bool = false,
    /// #514: a composer is on (View › Composer listed), and shown.
    composer: bool = false,
    composer_shown: bool = false,
    /// #326: the debug session's state, Run's items enabled by it; the
    /// bar's F10 off while one is on (F10 steps), Alt still the bar's.
    debug: enum { idle, running, stopped } = .idle,
    debug_shown: bool = false,
};

/// What Edit's item `e` does to a text: with a field (find) having the
/// keys, it's sent there (`zui.Ui.Frame.edit`), enabled only when the
/// field takes it; with the text having them, it acts on the text.
pub fn editOp(e: Entry) ?zui.Ui.EditOp {
    return switch (e) {
        .action => |a| switch (a) {
            .cut => .cut,
            .copy => .copy,
            .paste => .paste,
            .command => |c| switch (c) {
                .select_all => .select_all,
                .undo => .undo,
                .redo => .redo,
                else => null,
            },
            else => null,
        },
        else => null,
    };
}

/// The bar's height: none without the Ui's faces to write its titles
/// in (zui's `menuBar` measures with them).
pub fn height(f: *const zui.Ui.Frame) f32 {
    return if (f.faces.len == 0) 0 else zui.widgets.controlHeight(f);
}

/// A menu's title as the bar shows it: its `&` mnemonic left out when
/// the keymap binds that Alt+letter (the binding wins; zui would open
/// the menu on the same key).
// ponytail: F10 and Alt alone stay the bar's even when bound.
fn title(arena: std.mem.Allocator, t: []const u8, km: *const keymap.Keymap) error{OutOfMemory}![]const u8 {
    const amp = std.mem.indexOfScalar(u8, t, '&') orelse return t;
    if (amp + 1 >= t.len) return t;
    const key = std.meta.stringToEnum(zui.Key, &.{std.ascii.toLower(t[amp + 1])}) orelse return t;
    if (!km.starts(.{ .key = key, .alt = true })) return t;
    return std.mem.concat(arena, u8, &.{ t[0..amp], t[amp + 1 ..] });
}

/// The "…" menu's title, holding the menus that don't fit (#171).
const more_title = "…";

/// A title's width in the bar, as zui's `menuBar` lays them out.
fn titleWidth(f: *const zui.Ui.Frame, t: []const u8) f32 {
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (t) |c| if (c != '&' and n < buf.len) {
        buf[n] = c;
        n += 1;
    };
    return @ceil(zui.text.width(f.faces, buf[0..n], f.theme.text_sizes.body * f.scale)) + 2 * @round(f.theme.spacing.md * f.scale);
}

/// How many menus fit in `w` (the rest under "…") and the bar's width.
pub fn fit(f: *const zui.Ui.Frame, w: f32) struct { shown: usize, width: f32 } {
    var all: f32 = 0;
    for (menus) |m| all += titleWidth(f, m.title);
    if (all <= w) return .{ .shown = menus.len, .width = all };
    var used = titleWidth(f, more_title);
    var shown: usize = 0;
    for (menus) |m| {
        const tw = titleWidth(f, m.title);
        if (used + tw > w) break;
        used += tw;
        shown += 1;
    }
    return .{ .shown = shown, .width = used };
}

/// The bar in `rect`; the entry chosen this frame, if any. Menus that
/// don't fit go under a last "…" menu, each a submenu (#171).
// ponytail: zui's menuBar has no folding of its own yet; one level of
// submenus is enough while swala's menus have none.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, km: *const keymap.Keymap, state: State) !?Entry {
    if (rect.h == 0) return null;
    // zui's bar paints only a title lit (hovered, open): the row behind
    // them is the app's, else it shows through.
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
    var built: [menus.len + 1]zui.widgets.Menu = undefined;
    for (menus, built[0..menus.len]) |m, *b| {
        var list: std.ArrayList(zui.widgets.MenuItem) = .empty;
        for (m.items) |it| {
            // The composer's only while one is on (#514).
            if (hidden(it, state)) continue;
            const out = try list.addOne(f.arena);
            out.* = .{ .label = it.label, .separator = it.separator };
            const e = it.entry orelse continue;
            if (e == .action) {
                const buf = try f.arena.alloc(u8, 64);
                out.shortcut = km.shortcut(buf, switch (e.action) {
                    .command => |c| @tagName(c),
                    else => |a| @tagName(a),
                }) orelse "";
                if (e.action == .toggle_problems) out.checked = state.problems_open;
                if (e.action == .toggle_output) out.checked = state.output_shown;
                if (e.action == .toggle_debug_console) out.checked = state.console_shown;
                if (e.action == .toggle_explorer) out.checked = state.explorer_shown;
                if (e.action == .toggle_terminal) out.checked = state.terminal_shown;
                if (e.action == .toggle_panel) out.checked = state.panel_shown;
                if (e.action == .toggle_secondary_side_bar) out.checked = state.secondary_shown;
                if (e.action == .open_file or e.action == .open_folder) out.disabled = !state.can_open;
                if (e.action == .new_window) out.disabled = !state.can_windows;
                if (e.action == .save_as) out.disabled = !state.can_open;
                if (e.action == .close_folder) out.disabled = !state.has_folder;
                if (e.action == .open_folder_in_new_window) out.disabled = !(state.can_open and state.can_windows);
                switch (e.action) {
                    .find_references => out.disabled = !state.references,
                    .rename_symbol => out.disabled = !state.rename,
                    .code_actions => out.disabled = !state.code_actions,
                    .go_to_symbol => out.disabled = !state.symbols,
                    .go_to_workspace_symbol => out.disabled = !state.workspace_symbols,
                    .format_document => out.disabled = !state.formatting,
                    .toggle_outline => out.checked = state.outline_shown,
                    .toggle_run_and_debug => out.checked = state.debug_shown,
                    .toggle_composer => out.checked = state.composer_shown,
                    .stop_debugging, .restart_debugging => out.disabled = state.debug == .idle,
                    .pause_debugging => out.disabled = state.debug != .running,
                    .step_over, .step_into, .step_out => out.disabled = state.debug != .stopped,
                    .continue_debugging => out.disabled = state.debug == .running,
                    else => {},
                }
                if (editOp(e)) |op| out.disabled = !state.text_keys and !f.canEdit(op);
            }
        }
        b.* = .{ .label = try title(f.arena, m.title, km), .items = list.items };
    }
    const shown = fit(f, rect.w).shown;
    var count = menus.len;
    if (shown < menus.len) {
        const folded = try f.arena.alloc(zui.widgets.MenuItem, menus.len - shown);
        for (folded, built[shown..menus.len], menus[shown..]) |*out, b, m| {
            var buf: [32]u8 = undefined;
            var n: usize = 0;
            for (m.title) |c| if (c != '&' and n < buf.len) {
                buf[n] = c;
                n += 1;
            };
            out.* = .{ .label = try f.arena.dupe(u8, buf[0..n]), .items = b.items };
        }
        built[shown] = .{ .label = more_title, .items = folded };
        count = shown + 1;
    }
    const first_node = f.semantics.nodes.items.len;
    // F10 the debugger's while debugging (Step Over); Alt and
    // Alt+letter still the bar's.
    const choice = try zui.widgets.menuBar(f, @src(), rect, built[0..count], .{ .label = "Main Menu", .f10 = state.debug == .idle, .keys = state.keys });
    // Its title is read as "More", not as the ellipsis.
    for (f.semantics.nodes.items[first_node..]) |*n| if (n.role == .menuitem and std.mem.eql(u8, n.label, more_title)) {
        n.label = "More";
    };
    const c = choice orelse return null;
    if (c.menu < shown) return shownItem(menus[c.menu].items, c.item, state).entry;
    const sub = c.sub orelse return null;
    return shownItem(menus[shown + c.item].items, sub, state).entry;
}

/// An item left out of its menu now.
fn hidden(it: Item, state: State) bool {
    const e = it.entry orelse return false;
    return e == .action and e.action == .toggle_composer and !state.composer;
}

/// The `n`th item of `items` as shown, those left out not counted: the
/// bar's index is into what it was given.
fn shownItem(items: []const Item, n: usize, state: State) Item {
    var k: usize = 0;
    for (items) |it| {
        if (hidden(it, state)) continue;
        if (k == n) return it;
        k += 1;
    }
    unreachable; // the bar chose among what it was given
}

test "every item is a separator or does something, with a label" {
    for (menus) |m| for (m.items) |it| {
        try std.testing.expect(it.separator == (it.entry == null));
        try std.testing.expect(it.separator == (it.label.len == 0));
    };
}
