// SPDX-License-Identifier: MIT
//! The terminal (#482's area): a shell with the keys, the person's to open.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");

pub const commands = [_]Spec{
    .{
        .name = "toggle_terminal",
        .title = "View: Toggle Terminal",
        .description = "Show the terminal dock and give its terminal the keys (one opened if none is), or hide it and give the text the keys back.",
        .run = simple(View.toggleTerminal),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+grave"},
    },
    .{
        .name = "new_terminal",
        .title = "Terminal: Create New Terminal",
        .description = "Open another terminal in the dock: the shell in the folder open, in the environment language servers get.",
        .run = simple(View.newTerminal),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+grave"},
    },
    .{
        .name = "split_terminal",
        .title = "Terminal: Split Terminal",
        .description = "Open another terminal beside the shown one in its tab of the dock, running its profile; with none open, the first.",
        .run = simple(View.splitTerminal),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+5"},
    },
    .{
        .name = "focus_next_terminal_split",
        .title = "Terminal: Focus Next Split",
        .description = "Give the keys to the next terminal of the shown split tab, wrapping (Alt+Right over a split tab).",
        .run = simple(View.focusNextTerminalSplit),
        .who = .person,
        .over_terminal = true,
    },
    .{
        .name = "focus_previous_terminal_split",
        .title = "Terminal: Focus Previous Split",
        .description = "Give the keys to the previous terminal of the shown split tab, wrapping (Alt+Left over a split tab).",
        .run = simple(View.focusPreviousTerminalSplit),
        .who = .person,
        .over_terminal = true,
    },
    .{
        .name = "new_terminal_with_profile",
        .title = "Terminal: Create New Terminal (With Profile)…",
        .description = "Pick a terminal profile (terminal.profiles, else the shells in /etc/shells) in the palette and open a terminal running it.",
        .run = simple(View.newTerminalWithProfile),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .opens_palette = true,
    },
    .{
        .name = "kill_terminal",
        .title = "Terminal: Kill the Active Terminal",
        .description = "Close the active terminal, its shell hung up; closing the last hides the panel.",
        .run = simple(View.killTerminal),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
    },
};
