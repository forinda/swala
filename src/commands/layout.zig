// SPDX-License-Identifier: MIT
//! The window's pieces (#533): a toggle for each switch of
//! `config.Options.Chrome`, written to the user's config.json, and
//! Customize Layout….

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const View = @import("../view.zig").View;
const Options = @import("../config.zig").Options;

/// Each switch's command name, title and what it shows, in
/// `Options.chrome_keys`' order.
const toggles = [_][3][]const u8{
    .{ "toggle_activity_bar", "Toggle Activity Bar", "the activity bar down the window's left edge" },
    .{ "toggle_status_bar", "Toggle Status Bar", "the status bar along the window's bottom" },
    .{ "toggle_menu_bar", "Toggle Menu Bar", "the menu bar along the top (hidden, the Command Palette has its items)" },
    .{ "toggle_tabs", "Toggle Tabs", "the tab strip over each editor (hidden, the title names the file shown, Ctrl+Tab still switches, and the strip's editor title actions and tab menu go with it)" },
    .{ "toggle_title_buttons", "Toggle Layout Buttons", "the title row's layout buttons: side bar, panel, secondary side bar" },
    .{ "toggle_customize_button", "Toggle Customize Layout Button", "the title row's Customize Layout button" },
    .{ "toggle_editor_title_actions", "Toggle Editor Title Actions", "Previous Change, Next Change, Open Changes and Split Editor at the tab strip's end" },
    .{ "toggle_explorer_tools", "Toggle Explorer Header Tools", "New File, New Folder, Refresh and Collapse All over the explorer" },
    .{ "toggle_scm_counts", "Toggle Source Control Counts", "the lines added and removed on Source Control's rows" },
};

comptime {
    std.debug.assert(toggles.len == Options.chrome_keys.len);
}

/// The command name of switch `i`.
pub fn commandOf(i: usize) []const u8 {
    return toggles[i][0];
}

/// The palette's title of switch `i`, "Toggle " left out.
pub fn labelOf(i: usize) []const u8 {
    return toggles[i][1]["Toggle ".len..];
}

fn toggleOf(comptime i: usize) Spec {
    return .{
        .name = toggles[i][0],
        .title = toggles[i][1],
        .description = "Show or hide " ++ toggles[i][2] ++ "; written to the user's config.json (`" ++ Options.chrome_keys[i][1] ++ "`). Only from swala's own window.",
        .run = simple(struct {
            fn run(v: *View) @import("../Editor.zig").Error!void {
                v.toggleChrome(i);
            }
        }.run),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
    };
}

pub const commands = blk: {
    var out: [toggles.len + 1]Spec = undefined;
    for (0..toggles.len) |i| out[i] = toggleOf(i);
    out[toggles.len] = .{
        .name = "customize_layout",
        .title = "Customize Layout…",
        .description = "A menu of the window's pieces, each checked while it shows, and the panel's position; a choice toggles it.",
        .run = simple(View.customizeLayout),
        .in_fields = true,
        .over_terminal = true,
    };
    break :blk out;
};
