// SPDX-License-Identifier: MIT
//! Plugins (#482's area): the Plugins view, rescanning, the list.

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
        .name = "list_plugins",
        .title = null,
        .description = "The plugins installed (id, enabled) and those suggested this run for files shown (#217); agents can't install them.",
        .run = listPlugins,
        .action = false,
    },
    .{
        .name = "show_plugins",
        .title = "View: Show Plugins",
        .description = "Show the Plugins view in the side bar: installed plugins and what the index offers, searched; one picked opens its details in a tab.",
        .run = simple(View.showPlugins),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+x"},
    },
    .{
        .name = "reload_plugins",
        .title = "Developer: Reload Plugins",
        .description = "Scan the plugins folders again: plugins installed, updated or removed from the command line, or edited by hand, used at once; the plugins index fetched again.",
        .run = simple(View.reloadPlugins),
        .in_fields = true,
    },
};

fn listPlugins(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    const s = &v.suggestion;
    return std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{
        .installed = s.installed,
        .suggested = s.shown.items,
        .showing = if (s.revealed) if (s.current) |e| e.id else null else null,
    }, .{})}) catch return error.OutOfMemory;
}
