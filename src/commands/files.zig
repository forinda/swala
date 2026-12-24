// SPDX-License-Identifier: MIT
//! Files and folders (#482's area): save, new, open, the explorer, trust.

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
        .name = "save",
        .title = "Save",
        .description = "Save the file (refused when it changed on disk since); an untitled one asks where, in the window's save dialog.",
        .run = save,
        .in_fields = true,
        .key = keySave,
        .keys = &.{"ctrl+s"},
    },
    .{
        .name = "new_file",
        .title = "New File",
        .description = "Open an untitled file in a new tab; saving it asks where.",
        .run = simple(View.newFile),
        .in_fields = true,
        .keys = &.{"ctrl+n"},
    },
    .{
        .name = "open_file",
        .title = "Open File…",
        .description = "Ask the desktop's open dialog for files; each one chosen opens in a tab. Needs xdg-desktop-portal.",
        .run = simple(View.openFile_),
        .in_fields = true,
        .keys = &.{"ctrl+o"},
    },
    .{
        .name = "open_folder",
        .title = "Open Folder…",
        .description = "Ask the desktop's folder dialog for a folder and make it the project: project search, quick open, the explorer and the language servers follow it. Open tabs stay.",
        .run = simple(View.openFolder),
        .in_fields = true,
        .keys = &.{"ctrl+k ctrl+o"},
    },
    .{
        .name = "toggle_explorer",
        .title = "Toggle Explorer",
        .description = "Show or hide the explorer: the project's folders and files as a tree (ignore rules apply); a file chosen opens in a tab.",
        .run = simple(View.toggleExplorer),
        .in_fields = true,
        .keys = &.{"ctrl+b"},
    },
    .{
        .name = "focus_explorer",
        .title = "Focus Explorer",
        .description = "Show the explorer and give it the keys.",
        .run = simple(View.focusExplorer),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+e"},
    },
    .{
        .name = "new_file_in_explorer",
        .title = "Explorer: New File",
        .description = "New File in the explorer: a name field under the selected folder; slashes make folders; Enter makes it and opens it.",
        .run = simple(View.newFileInExplorer),
        .in_fields = true,
    },
    .{
        .name = "new_folder_in_explorer",
        .title = "Explorer: New Folder",
        .description = "New Folder in the explorer: a name field under the selected folder; slashes make the folders above it.",
        .run = simple(View.newFolderInExplorer),
        .in_fields = true,
    },
    .{
        .name = "refresh_explorer",
        .title = "Explorer: Refresh",
        .description = "Read the explorer's tree again from the disk.",
        .run = simple(View.refreshExplorer),
        .in_fields = true,
    },
    .{
        .name = "collapse_explorer",
        .title = "Explorer: Collapse All",
        .description = "Close every folder of the explorer.",
        .run = simple(View.collapseExplorer),
        .in_fields = true,
    },
    .{
        .name = "trust_folder",
        .title = "Trust Folder",
        .description = "Trust the folder open: its own settings that run programs (.swala/config.json's language_servers, plugins) apply, now and next time. Only from swala's own window (the palette, a key): refused for agents.",
        .run = simple(View.trustFolder),
        .who = .person,
        .in_fields = true,
    },
    .{
        .name = "restrict_folder",
        .title = "Restrict Folder",
        .description = "Take back the folder open's trust: its own settings that run programs are left out.",
        .run = simple(View.restrictFolder),
        .in_fields = true,
    },
};

fn save(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    if (!v.saveNow()) return if (v.document != null and v.document.?.isUntitled()) error.Untitled else error.NotSaved;
    return null;
}

fn keySave(v: *View, _: []const u8) Error!void {
    v.save(); // the dialog for an untitled one
}
