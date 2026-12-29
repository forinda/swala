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
    .{
        .name = "close_saved_tabs",
        .title = "Close Saved Tabs",
        .description = "Close the editor group's tabs without unsaved edits; pinned tabs stay.",
        .run = simple(tabs.closeSavedTabs),
        .in_fields = true,
    },
    .{
        .name = "keep_open",
        .title = "Keep Open",
        .description = "Make the preview tab, the explorer's file shown in passing, a tab for good.",
        .run = simple(tabs.keepOpenTab),
        .in_fields = true,
        .keys = &.{"ctrl+k enter"},
    },
    .{
        .name = "toggle_pin_tab",
        .title = "Pin or Unpin Tab",
        .description = "Pin the shown tab, or unpin it: pinned tabs come first, have no close button, stay through Close Others, to the Right, Saved and All, and are kept in the session.",
        .run = simple(tabs.togglePinTab),
        .in_fields = true,
        .keys = &.{"ctrl+k shift+enter"},
    },
    .{
        .name = "reveal_in_explorer",
        .title = "Reveal in Explorer",
        .description = "Show the explorer with the shown file's row selected.",
        .run = simple(tabs.revealShownInExplorer),
        .in_fields = true,
    },
    .{
        .name = "move_to_group",
        .title = null,
        .description = "Move the shown tab into editor group `group` (1 to 4), or with 0 into a new group beside the active one (`side`: left, right, up or down; right by default), which gets the keys; a group left with no tab closes.",
        .args = spec.schema(struct { group: u8, side: ?@import("../view/groups.zig").Side = null }),
        .run = moveToGroup,
        .in_fields = true,
    },
    .{
        .name = "copy_breadcrumbs_path",
        .title = "Copy Breadcrumbs Path",
        .description = "Copy the shown file's path and the symbols around the caret (`src/a.zig > Parser > next`), from its language server's document symbols, once they come.",
        .run = copyBreadcrumbs,
    },
};

const tabs = @import("../view/tabs.zig");

fn refused(a: std.mem.Allocator, why: []const u8) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .refused = why }, .{});
}

fn moveToGroup(v: *View, c: Call) Error!?[]const u8 {
    const g = c.args.get("group") orelse return error.BadArguments;
    if (g != .integer or g.integer < 0 or g.integer > @import("../view/groups.zig").max) return error.BadArguments;
    var side: @import("../view/groups.zig").Side = .right;
    if (c.args.get("side")) |sd| {
        // Only a new group has a side (#609).
        if (sd == .null) {} else if (sd != .string or g.integer != 0) return error.BadArguments else side = std.meta.stringToEnum(@import("../view/groups.zig").Side, sd.string) orelse return error.BadArguments;
    }
    if (c.args.count() != 1 + @as(usize, @intFromBool(c.args.get("side") != null))) return error.BadArguments;
    const why = try tabs.moveShownToGroup(v, @intCast(g.integer), side);
    if (c.author != Buffer.local) spec.keepKeys(v);
    return if (why) |w| try refused(c.arena, w) else null;
}

fn copyBreadcrumbs(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return if (try tabs.copyBreadcrumbs(v)) |w| try refused(c.arena, w) else null;
}

/// Ctrl+Tab walks the tabs used while Ctrl is held.
fn keySwitchTab(v: *View, _: []const u8) Error!void {
    try v.switchTab(false);
}

fn keySwitchTabBack(v: *View, _: []const u8) Error!void {
    try v.switchTab(true);
}
