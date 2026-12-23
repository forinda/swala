// SPDX-License-Identifier: MIT

//! The find bar (#243) above the text: zui's (`zui.widgets.findBar`), a
//! query field with its options (match case, whole word, regex), the
//! match count, previous/next, and with Ctrl+H a replacement row. What
//! it asks for runs as editor commands (`find`, `find_next`, `replace`,
//! ...) as the local user; the search is swala's (`find.zig`).
//!
//! Keys in its fields are zui's (Enter next, Shift+Enter previous, F3,
//! Ctrl+G, Alt+C/W/R, Enter in the replacement field replaces one,
//! Ctrl+Alt+Enter there all, Escape closes), and swala's: Ctrl+Alt+Enter
//! in the query field too replaces all while the replacement row shows;
//! Alt+Enter selects every match and goes back to the text.

const std = @import("std");
const zui = @import("zui");
const Editor = @import("Editor.zig");
const Buffer = Editor.Buffer;
const View = @import("view.zig").View;
const Action = @import("keymap.zig").Action;

const w = zui.widgets;

pub const FindBar = struct {
    /// The texts, the options and whether it shows: zui's.
    find: w.Find = .{},
    /// The query doesn't compile.
    invalid: bool = false,
    /// Search again in the next frame built (the query was set by `show`,
    /// or another editor is shown).
    refind: bool = false,
    /// How much of the bar showed in the last frame built (pixels): the
    /// text starts below it.
    shown: f32 = 0,

    pub fn deinit(bar: *FindBar, gpa: std.mem.Allocator) void {
        bar.find.deinit(gpa);
    }

    /// Opens the bar at the frame's event `k` (with the replacement row
    /// when `replace`, without it otherwise), the query field focused with
    /// its text selected and what's typed after `k` sent to it; the query
    /// is the selected text when that is one line.
    pub fn show(bar: *FindBar, f: *zui.Ui.Frame, editor: *Editor, replace: bool, k: usize) !void {
        const gpa = editor.gpa;
        try w.findBarShow(f, src(), options, &bar.find, replace, k);
        bar.find.replacing = replace;
        bar.refind = true;
        const s = try editor.selectionsOf(Buffer.local);
        const from, const to = s.range(&editor.buffer, 0);
        if (to > from and to - from <= 1000) {
            const text = try editor.buffer.text.dupe(gpa, from, to);
            defer gpa.free(text);
            if (std.mem.indexOfScalar(u8, text, '\n') == null) {
                bar.find.query.clearRetainingCapacity();
                try bar.find.query.appendSlice(gpa, text);
            }
        }
    }

    /// Whether the frame's key event `k`, bound to `a`, runs while a
    /// widget other than the text (the bar, the palette, project search)
    /// has the keys: not those about editing text, which are the field's
    /// own, nor keys the bar acts on itself (`takes`) when it has them.
    pub fn passes(bar: *const FindBar, f: *const zui.Ui.Frame, a: Action, k: usize) bool {
        if (bar.takes(f, k)) return false;
        return runsInFields(a);
    }

    /// Whether a binding of `a` runs while a field other than the text
    /// has the keys (the bar, the palette, project search).
    pub fn runsInFields(a: Action) bool {
        return switch (a) {
            .save, .option, .open_find, .open_replace, .open_palette, .open_project_search, .toggle_problems, .toggle_output, .toggle_terminal, .new_terminal, .new_terminal_with_profile, .toggle_panel, .toggle_maximized_panel, .select_theme, .go_to_line, .select_font, .select_ui_font, .reload_plugins, .focus_explorer, .focus_problems, .zoom_in, .zoom_out, .zoom_reset, .window_zoom_in, .window_zoom_out, .window_zoom_reset, .next_change, .previous_change, .show_change, .open_diff, .revert_change, .revert_file, .review_changes, .stage_change, .unstage_change, .stage_file, .unstage_file, .split_editor, .markdown_preview, .markdown_preview_toggle, .trigger_completion, .focus_group_1, .focus_group_2, .focus_group_3, .focus_group_4, .toggle_tab_moves_focus, .toggle_conceal, .show_accessibility_help, .toggle_explorer, .new_file_in_explorer, .new_folder_in_explorer, .refresh_explorer, .collapse_explorer, .toggle_source_control, .switch_branch, .fetch, .push, .force_push, .push_tags, .pull, .sync, .publish_branch, .commit, .continue_operation, .skip_operation, .abort_operation, .stash, .stash_apply, .stash_pop, .stash_drop, .show_stash, .switch_worktree, .show_plugins, .trust_folder, .restrict_folder, .open_settings, .next_tab, .previous_tab, .close_tab, .close_other_tabs, .close_tabs_to_right, .close_all_tabs, .switch_tab, .switch_tab_back, .reopen_closed_tab, .quick_open, .new_file, .open_file, .open_folder, .show_welcome, .show_about, .go_to_symbol, .go_to_workspace_symbol, .toggle_outline => true,
            .manage_remotes, .rebase_list_toggle, .rebase_onto => true,
            .copy, .cut, .paste, .pipe_selections, .go_to_definition, .peek_definition, .show_hover, .find_references, .rename_symbol, .code_actions, .trigger_signature_help, .format_document, .format_selection => false,
            .command => |c| switch (c) {
                .find, .find_next, .find_previous, .select_all_matches, .replace, .replace_all => true,
                else => false,
            },
        };
    }

    /// Whether the bar acts on the frame's key event `k`: zui's keys
    /// (F3 and Ctrl+G step, Alt+C/W/R flip the options, Enter, Escape),
    /// and swala's own Enters (`build`): a binding of the same keys
    /// doesn't run as well.
    fn takes(bar: *const FindBar, f: *const zui.Ui.Frame, k: usize) bool {
        if (w.findBarTakes(f, src(), options, &bar.find, k)) return true;
        if (k >= f.events.len or f.events[k] != .key or f.targets.len != f.events.len) return false;
        const e = f.events[k].key;
        const m = e.mods;
        if (!e.pressed or e.sym != .enter or m.ctrl or m.super) return false;
        return switch (bar.place(f, f.targets[k]) orelse return false) {
            .field => m.alt and !m.shift,
            .replace => m.alt or m.shift,
            .control => false,
        };
    }

    /// Where in the bar widget `id` is; null: not the bar's.
    pub fn place(bar: *const FindBar, f: *const zui.Ui.Frame, id: zui.Id) ?w.FindBarPlace {
        _ = bar;
        return w.findBarOwns(f, src(), options, id);
    }

    /// Whether event `k` was sent to a widget other than the text.
    pub fn took(f: *const zui.Ui.Frame, k: usize, text_id: zui.Id) bool {
        if (f.targets.len != f.events.len) return false;
        const t = f.targets[k];
        return t != .none and t != text_id;
    }

    /// Builds the bar across the top of `rect` (hidden too: it slides
    /// out and gives the focus back) and runs what it's asked to; true
    /// when the selection moved (the view scrolls to it). `text_id`: the
    /// text's region, which Alt+Enter gives the keys to.
    pub fn build(bar: *FindBar, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, v: *View, text_id: zui.Id) !bool {
        var moved = false;
        if (bar.refind and bar.find.revealed) moved = try bar.search(v);
        bar.refind = false;

        var opts = options;
        opts.count = count(v);
        opts.problem = if (bar.invalid) "Invalid pattern" else "";
        const r = try w.findBar(f, src(), rect, v.editor.gpa, &bar.find, opts);
        bar.shown = r.height;

        var zui_selected = false;
        for (r.changes) |c| switch (c) {
            .query, .options => moved = try bar.search(v) or moved,
            .next => {
                try v.runLocal(.{ .find_next = .{} });
                moved = true;
            },
            .previous => {
                try v.runLocal(.{ .find_previous = .{} });
                moved = true;
            },
            .replace => |t| {
                try v.runLocal(.{ .replace = .{ .with = t.replacement } });
                moved = true;
            },
            .replace_all => |t| {
                try v.runLocal(.{ .replace_all = .{ .with = t.replacement } });
                moved = true;
            },
            .select_all => {
                zui_selected = true;
                if (try bar.selectAll(f, v, text_id, null)) return true;
            },
            .closed => return moved,
        };
        if (!bar.find.revealed) return moved;

        // swala's own keys (zui's take the rest: Enter, Shift+Enter,
        // Alt+Enter and Ctrl+Alt+Enter in the query's field,
        // Ctrl+Alt+Enter in the replacement's): in the replacement's,
        // Alt+Enter selects every match and Shift+Enter goes to the
        // previous one; in the query's, Alt+Enter while zui counts no
        // match yet (the background search hasn't published them: zui
        // asks only with a count) selects them by swala's own scan.
        // ponytail: these run after the field took the frame's typing.
        if (f.targets.len != f.events.len) return moved;
        for (f.events, f.targets, 0..) |e, to, k| {
            if (e != .key or !e.key.pressed or e.key.sym != .enter) continue;
            const m = e.key.mods;
            if (bar.place(f, to) == .field) {
                if (m.alt and !m.ctrl and !m.super and !m.shift and !zui_selected)
                    if (try bar.selectAll(f, v, text_id, k)) return true;
                continue;
            }
            if (bar.place(f, to) != .replace) continue;
            if (m.alt and !m.ctrl and !m.super) {
                if (try bar.selectAll(f, v, text_id, k)) return true;
            } else if (m.shift and !m.ctrl and !m.super) {
                try v.runLocal(.{ .find_previous = .{} });
                moved = true;
            }
        }
        return moved;
    }

    /// Selects every match and, when there are some, hides the bar and
    /// sends what's typed after event `k` (null: this frame's last) to
    /// the text. None: the bar stays, its field keeps the keys.
    fn selectAll(bar: *FindBar, f: *zui.Ui.Frame, v: *View, text_id: zui.Id, k: ?usize) !bool {
        try v.runLocal(.{ .select_all_matches = .{} });
        if (v.editor.selected_matches == 0) return false;
        bar.find.revealed = false;
        f.focusAfter(text_id, k orelse f.events.len -| 1);
        return true;
    }

    /// Runs `find` with the query and options; an empty query finds
    /// nothing, a bad regex says so.
    fn search(bar: *FindBar, v: *View) !bool {
        bar.invalid = false;
        if (bar.find.query.items.len == 0) {
            v.editor.finder.clear();
            return false;
        }
        v.runLocal(.{ .find = .{ .query = bar.find.query.items, .regex = bar.find.regex, .case_sensitive = bar.find.match_case, .whole_word = bar.find.whole_word } }) catch |e| switch (e) {
            error.InvalidPattern => {
                bar.invalid = true;
                v.editor.finder.clear();
                return false;
            },
            else => |x| return x,
        };
        return true;
    }
};

/// The bar's options but for those of each frame (`count`, `problem`):
/// what zui's `findBar` and its `owns`, `takes` and `showAt` must be
/// given alike.
const options: w.FindBarOptions = .{ .select_all = true };

/// Where the bar is built: one source location for `findBar` and the
/// calls that name its parts before it's built.
fn src() std.builtin.SourceLocation {
    return @src();
}

/// The matches found and the one selected, for the count ("3 of 12");
/// while a search runs in the background, what it found so far ("3 of
/// at least 12", "Searching").
fn count(v: *View) w.FindCount {
    const fd = &v.editor.finder;
    if (fd.query == null) return .{};
    const n = fd.matches.items.len;
    const searching = !fd.done;
    const s = v.editor.selectionsOf(Buffer.local) catch return .{ .total = n, .searching = searching };
    const from, const to = s.range(&v.editor.buffer, 0);
    return .{ .current = fd.at(from, to), .total = n, .searching = searching };
}
