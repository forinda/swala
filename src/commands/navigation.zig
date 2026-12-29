// SPDX-License-Identifier: MIT
//! Moving around (#482's area): go to line or file, editor groups, focus.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const input = @import("../view/input.zig");

pub const commands = [_]Spec{
    .{
        .name = "quick_open",
        .title = "Go to File",
        .description = "Open the palette on the project's files (ignore rules apply), matched as typed: the one chosen opens in a tab. A prefix typed first switches its list: > commands, : a line, @ the file's symbols, # the workspace's, ? the prefixes.",
        .run = simple(View.quickOpen),
        .in_fields = true,
        .over_terminal = true,
        .opens_palette = true,
        .key = keyQuickOpen,
        .keys = &.{"ctrl+p"},
    },
    .{
        .name = "go_to_line",
        .title = "Go to Line…",
        .description = "Open the palette with : typed, for a line number and a column after a colon (:12:5): the line shown as you type, Enter moves the caret there.",
        .run = simple(View.goToLine),
        .in_fields = true,
        .opens_palette = true,
        .keys = &.{"ctrl+g"},
    },
    .{
        .name = "split_editor",
        .title = "Split Editor",
        .description = "The shown file in a new editor group right of the active one, which gets the keys; each group has its own tabs, and closing its last tab closes it. At most 4 groups.",
        .run = simple(splitEditor),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+backslash"},
    },
    .{
        .name = "split_editor_down",
        .title = "Split Editor Down",
        .description = "The shown file in a new editor group below the active one, in its column, which gets the keys. At most 4 groups.",
        .run = simple(splitTo(.down)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
    },
    .{
        .name = "split_editor_up",
        .title = "Split Editor Up",
        .description = "The shown file in a new editor group above the active one, in its column, which gets the keys. At most 4 groups.",
        .run = simple(splitTo(.up)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
    },
    .{
        .name = "split_editor_left",
        .title = "Split Editor Left",
        .description = "The shown file in a new editor group left of the active one's column, which gets the keys. At most 4 groups.",
        .run = simple(splitTo(.left)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
    },
    .{
        .name = "focus_group_1",
        .title = "Focus First Editor Group",
        .description = "The keys to the first editor group.",
        .run = simple(focusGroup(0)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+1"},
    },
    .{
        .name = "focus_group_2",
        .title = "Focus Second Editor Group",
        .description = "The keys to the second editor group, if there is one.",
        .run = simple(focusGroup(1)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+2"},
    },
    .{
        .name = "focus_group_3",
        .title = "Focus Third Editor Group",
        .description = "The keys to the third editor group, if there is one.",
        .run = simple(focusGroup(2)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+3"},
    },
    .{
        .name = "focus_group_4",
        .title = "Focus Fourth Editor Group",
        .description = "The keys to the fourth editor group, if there is one.",
        .run = simple(focusGroup(3)),
        .in_fields = true,
        .moves = true,
        .redraw = true,
        .keys = &.{"ctrl+4"},
    },
    .{
        .name = "toggle_tab_moves_focus",
        .title = "Toggle Tab Key Moves Focus",
        .description = "Make Tab move the focus between regions instead of typing a tab, or type it again.",
        .run = simple(toggleTabMovesFocus),
        .in_fields = true,
        .keys = &.{"ctrl+m"},
    },
    .{
        .name = "show_accessibility_help",
        .title = "Show Accessibility Help",
        .description = "Say the keys for moving between regions, the command palette and Tab's mode.",
        .run = simple(showAccessibilityHelp),
        .in_fields = true,
        .keys = &.{"shift+alt+f1"},
    },
};

fn splitEditor(v: *View) !void {
    if (try @import("../view/groups.zig").split(v)) v.group_focus = true;
}

fn splitTo(comptime side: @import("../view/groups.zig").Side) fn (*View) error{OutOfMemory}!void {
    return struct {
        fn run(v: *View) error{OutOfMemory}!void {
            if (try @import("../view/groups.zig").splitTo(v, side)) v.group_focus = true;
        }
    }.run;
}

fn focusGroup(comptime k: usize) fn (*View) error{}!void {
    return struct {
        fn run(v: *View) error{}!void {
            @import("../view/groups.zig").focus(v, k);
        }
    }.run;
}

fn toggleTabMovesFocus(v: *View) error{}!void {
    input.toggleTabMovesFocus(v);
}

fn showAccessibilityHelp(v: *View) error{}!void {
    input.showAccessibilityHelp(v);
}

/// Quick open from a key: the palette on the files, a folder or none.
fn keyQuickOpen(v: *View, _: []const u8) Error!void {
    try v.openPalette(.files);
}
