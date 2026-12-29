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
    .{
        .name = "cancel_server_download",
        .title = "Plugins: Cancel Language Server Download",
        .description = "Stop the language server download running by itself (#599): not tried again until retry_server_downloads, Reload Plugins or a restart.",
        .run = simple(cancelServerDownload),
        .in_fields = true,
    },
    .{
        .name = "retry_server_downloads",
        .title = "Plugins: Retry Language Server Downloads",
        .description = "Try again the language server downloads that failed or were cancelled this run (#599).",
        .run = simple(retryServerDownloads),
        .in_fields = true,
    },
};

const download_bar = @import("../view/download_bar.zig");

fn cancelServerDownload(v: *View) Error!void {
    v.server_download.cancel_asked = true;
}

fn retryServerDownloads(v: *View) Error!void {
    download_bar.retryFailed(v);
}

fn listPlugins(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    const s = &v.suggestion;
    return std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{
        .installed = s.installed,
        .suggested = s.shown.items,
        .showing = if (s.revealed) if (s.current) |e| e.id else null else null,
    }, .{})}) catch return error.OutOfMemory;
}
