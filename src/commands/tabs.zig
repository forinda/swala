// SPDX-License-Identifier: MIT
//! Tabs (#482's area): moving between, closing, reopening.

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
        .name = "next_tab",
        .title = "Next Tab",
        .description = "Show the next open file's tab, wrapping round.",
        .run = simple(View.nextTab),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .keys = &.{"ctrl+pagedown"},
    },
    .{
        .name = "previous_tab",
        .title = "Previous Tab",
        .description = "Show the previous open file's tab, wrapping round.",
        .run = simple(View.previousTab),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .keys = &.{"ctrl+pageup"},
    },
    .{
        .name = "switch_tab",
        .title = "Switch to Last Used Tab",
        .description = "Show the file used before the one shown; pressed again while Ctrl is held, one further back.",
        .run = simple(View.switchTabForward),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .key = keySwitchTab,
        .keys = &.{"ctrl+tab"},
    },
    .{
        .name = "switch_tab_back",
        .title = "Switch to Least Recently Used Tab",
        .description = "Show the open file used longest ago; pressed again while Ctrl is held, the next newer.",
        .run = simple(View.switchTabBack),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .key = keySwitchTabBack,
        .keys = &.{"ctrl+shift+tab"},
    },
    .{
        .name = "reopen_closed_tab",
        .title = "Reopen Closed Tab",
        .description = "Open again the file whose tab was closed last.",
        .run = simple(View.reopenClosedTab),
        .in_fields = true,
        .keys = &.{"ctrl+shift+t"},
    },
    .{
        .name = "close_tab",
        .title = "Close Tab",
        .description = "Close the file shown; with unsaved changes the window asks first (Save, Discard or Cancel).",
        .run = simple(View.closeShownTab),
        .in_fields = true,
        .keys = &.{"ctrl+w"},
    },
    .{
        .name = "close_other_tabs",
        .title = "Close Other Tabs",
        .description = "Close every tab of the editor group but the one shown; one with unsaved changes asks first, and the rest wait.",
        .run = simple(View.closeOtherTabs),
        .in_fields = true,
    },
    .{
        .name = "close_tabs_to_right",
        .title = "Close Tabs to the Right",
        .description = "Close the tabs right of the one shown; one with unsaved changes asks first, and the rest wait.",
        .run = simple(View.closeTabsToRight),
        .in_fields = true,
    },
    .{
        .name = "close_all_tabs",
        .title = "Close All Tabs",
        .description = "Close every tab of the editor group; one with unsaved changes asks first, and the rest wait.",
        .run = simple(View.closeAllTabs),
        .in_fields = true,
        .keys = &.{"ctrl+k ctrl+w"},
    },
};

/// Ctrl+Tab walks the tabs used while Ctrl is held.
fn keySwitchTab(v: *View, _: []const u8) Error!void {
    try v.switchTab(false);
}

fn keySwitchTabBack(v: *View, _: []const u8) Error!void {
    try v.switchTab(true);
}
