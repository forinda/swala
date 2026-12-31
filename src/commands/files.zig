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
        .name = "reload_from_disk",
        .title = "File: Reload from Disk",
        .description = "Read the file shown again from disk, as one undo step: unsaved edits dropped, Ctrl+Z brings them back (#567).",
        .run = simple(reloadFromDisk),
        // It drops the person's unsaved edits: theirs to ask for.
        .who = .person,
    },
    .{
        .name = "compare_with_disk",
        .title = "File: Compare with Disk",
        .description = "Show the file's text beside what's on disk now (#567).",
        .run = simple(compareWithDisk),
    },
    .{
        .name = "reveal_in_file_manager",
        .title = "Reveal in File Manager",
        .description = "Show the file or folder in the desktop's file manager (the OpenURI portal). `path` (from the folder open, or absolute inside it) else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
        .keys = &.{"ctrl+alt+r"},
    },
    .{
        .name = "open_in_terminal",
        .title = "Open in Integrated Terminal",
        .description = "A new terminal in the folder, or the folder holding the file: `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .person,
        .in_fields = true,
    },
    .{
        .name = "find_in_folder",
        .title = "Find in Folder…",
        .description = "Project search shown, its files field set to the folder (or the file's folder): `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
        .keys = &.{"shift+alt+f"},
    },
    .{
        .name = "open_changes",
        .title = "Open Changes",
        .description = "Open the file with its diff against Git's HEAD: `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
    },
    .{
        .name = "show_file_history",
        .title = "Git: Show File History",
        .description = "List the commits that changed a file or folder, newest first, as git log -- <path> gives them from HEAD; one chosen opens its change (a folder's: the commit in Review Changes). `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
    },
    .{
        .name = "mention_in_composer",
        .title = "Mention in Composer",
        .description = "The file or folder put in the composer's message as an @-mention, the composer shown: `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
    },
    .{
        .name = "cut_file",
        .title = "Cut File",
        .description = "Take the file or folder for Paste to move: `path` else the explorer's selected row while it has the keys, else the file shown. Ctrl+X in the explorer. An agent's only in a trusted folder.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "copy_file",
        .title = "Copy File",
        .description = "Take the file or folder for Paste to copy: `path` else the explorer's selected row while it has the keys, else the file shown. Ctrl+C in the explorer. An agent's only in a trusted folder.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "paste_file",
        .title = "Paste File",
        .description = "Move what Cut File took, or copy what Copy File took, into the folder (`path`, else the selected row's folder): a name taken there asks Replace or Keep Both (a copy into its own folder is named … copy); a move carries open tabs, breakpoints and language servers along. Replace sends what was there to the trash. Ctrl+V in the explorer. An agent's only in a trusted folder.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "copy_path",
        .title = "Copy Path",
        .description = "Copy the file's or folder's absolute path: `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
        .keys = &.{"ctrl+alt+c"},
    },
    .{
        .name = "copy_relative_path",
        .title = "Copy Relative Path",
        .description = "Copy the file's or folder's path from the folder open: `path` else the explorer's selected row while it has the keys, else the file shown.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .anyone,
        .in_fields = true,
        .keys = &.{"ctrl+shift+alt+c"},
    },
    .{
        .name = "rename_file",
        .title = "Rename File…",
        .description = "Rename the file or folder (`path`, else the explorer's selected row while it has the keys, else the file shown) to `name`; none: the explorer's name field asks. Open tabs, breakpoints and language servers follow. F2 in the explorer. An agent's only in a trusted folder.",
        .args = spec.schema(struct { path: []const u8 = "", name: []const u8 = "" }),
        .run = fileItem,
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "delete_file",
        .title = "Delete File",
        .description = "Move the file or folder to the trash, asked first (`path`, else the explorer's selected row while it has the keys, else the file shown); its tabs close. Refused while an open file in it has unsaved edits, or when the trash is on another disk. Delete in the explorer. An agent's only in a trusted folder.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = fileItem,
        .who = .trusted_folder,
        .in_fields = true,
    },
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
        .name = "save_as",
        .title = "Save As…",
        .description = "Save the file shown under another name or place, through the window's save dialog (starting at its folder and name); the tab is that file from then on. Only from swala's own window: refused for agents and `--remote`.",
        .run = saveAs,
        .who = .person,
        .in_fields = true,
        .keys = &.{"ctrl+shift+s"},
    },
    .{
        .name = "save_all",
        .title = "Save All",
        .description = "Save every file with unsaved changes; a file refused (changed on disk since, no room) is said and the rest still saved. Untitled files are asked about one save dialog at a time, for the person; an agent's are left. Answers the files saved, those not saved and why, and the untitled ones (saved, not_saved, untitled).",
        .run = saveAll,
        .in_fields = true,
        .keys = &.{"ctrl+alt+s"},
    },
    .{
        .name = "close_folder",
        .title = "Close Folder",
        .description = "Close the folder open: its tabs close (Save Changes? asks about unsaved ones; Cancel keeps all), the Welcome tab shows, and swala started with no arguments opens no folder until one is opened again. Only from swala's own window: refused for agents and `--remote`.",
        .run = closeFolder,
        .who = .person,
        .in_fields = true,
        .keys = &.{"ctrl+k f"},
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
        .description = "Ask the desktop's open dialog for files; each one chosen opens in a tab. Needs xdg-desktop-portal on Linux.",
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
        .name = "new_window",
        .title = "New Window",
        .description = "Start another swala window with nothing open (the Welcome tab), as a process of its own. Only from swala's own window: refused for agents and `--remote`; Linux only.",
        .run = simple(View.newWindow),
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+n"},
        .shown = View.canStartWindows,
    },
    .{
        .name = "open_folder_in_new_window",
        .title = "Open Folder in New Window…",
        .description = "Open a folder in a new swala window (`path`: absolute or inside the folder open; else the explorer menu's folder row; else ask the folder dialog). This window's own folder is refused. Only from swala's own window; Linux only.",
        .args = spec.schema(struct { path: []const u8 = "" }),
        .run = folderWindow,
        .who = .person,
        .in_fields = true,
        .shown = View.canStartWindows,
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
        .name = "toggle_secondary_side_bar",
        .title = "Toggle Secondary Side Bar",
        .description = "Show or hide the secondary side bar, right of the editor, with the view it hid (#497); hidden, the text gets the keys. Its width and whether it shows are kept with the folder.",
        .run = simple(View.toggleSecondarySideBar),
        // The terminal may live there (#497 review): the person's.
        .who = .person,
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+alt+b"},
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
    .{
        .name = "image_toggle_text",
        .title = "Image: Open as Text",
        .description = "The SVG image shown as its text (its source, colored), or as its picture again (#499). Other images have no text to show.",
        .run = image,
        .in_fields = true,
        .shown = svgShown,
    },
    .{
        .name = "image_info",
        .title = null,
        .description = "The image shown: {kind, width, height, bytes, zoom, fitted, decoding, as_text, why}; refused when the file shown isn't an image.",
        .run = image,
        .action = false,
    },
    .{
        .name = "audio_info",
        .title = null,
        .description = "The sound shown (#659): {kind, rate, channels, bytes, duration_ms, position_ms, playing, sound_server, decoding, why}; refused when the file shown isn't a sound.",
        .run = image,
        .action = false,
    },
    .{
        .name = "video_info",
        .title = null,
        .description = "The video shown (#655): {kind, codec, width, height, bytes, duration_ms, position_ms, playing, captions, decoding, why}; refused when the file shown isn't a video.",
        .run = image,
        .action = false,
    },
};

/// The image viewer's (#499).
fn image(v: *View, c: Call) Error!?[]const u8 {
    const iv = @import("../view/image_view.zig");
    if (c.args.count() != 0) return error.BadArguments;
    if (std.mem.eql(u8, c.name, "image_info")) return try iv.info(v, c.arena);
    if (std.mem.eql(u8, c.name, "video_info")) return try iv.videoInfo(v, c.arena);
    if (std.mem.eql(u8, c.name, "audio_info")) return try iv.audioInfo(v, c.arena);
    iv.toggleText(v) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotAnImage => {
            v.say(.info, "Only SVG images open as text.", .{});
            return error.NotAnImage;
        },
    };
    return null;
}

/// In the palette only while an SVG shows, as its picture or its text.
fn svgShown(v: *const View) bool {
    const d = v.document orelse return false;
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(d.path), ".svg");
}

fn save(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    if (!v.saveNow()) return if (v.document != null and v.document.?.isUntitled()) error.Untitled else error.NotSaved;
    return null;
}

fn saveAs(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    v.saveAsShown();
    return null;
}

fn saveAll(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    const done = try v.saveAll(c.arena, c.author == Buffer.local);
    return try std.json.Stringify.valueAlloc(c.arena, done, .{});
}

fn closeFolder(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    v.closeFolder();
    return null;
}

fn keySave(v: *View, _: []const u8) Error!void {
    v.save(); // the dialog for an untitled one
}

/// The file and folder menu's items (#531): `path` (and `rename_file`'s
/// `name`) checked here, the rest in `view/file_menu.zig`.
fn fileItem(v: *View, c: Call) Error!?[]const u8 {
    const fm = @import("../view/file_menu.zig");
    var path: []const u8 = "";
    var name: ?[]const u8 = null;
    var it = c.args.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const x = switch (e.value_ptr.*) {
            .string => |t| t,
            else => return error.BadArguments,
        };
        if (std.mem.eql(u8, k, "path")) path = x else if (std.mem.eql(u8, k, "name") and std.mem.eql(u8, c.name, "rename_file")) name = x else return error.BadArguments;
    }
    const item: fm.Item = for (std.enums.values(fm.Item)) |i| {
        if (std.mem.eql(u8, i.command(), c.name)) break i;
    } else return error.UnknownCommand;
    // An agent's leaves the keys where they are (`run` may move them).
    defer if (c.author != Buffer.local) {
        keepKeys(v);
        v.project.focus_query = false;
        v.terminals.focus_grid = false;
    };
    const t = (try fm.targetOf(v, c.arena, path)) orelse {
        fm.ran(v);
        return try refused(c.arena, "no file or folder inside the folder open");
    };
    if (name) |n| {
        fm.ran(v);
        if (t.rel.len == 0) return try refused(c.arena, "the folder open itself");
        if (try fm.renamed(v, t.rel, n)) |why| return try refused(c.arena, why);
        return null;
    }
    if (try fm.run(v, item, t)) |why| return try refused(c.arena, why);
    return null;
}

const keepKeys = spec.keepKeys;

/// `open_folder_in_new_window` (#552): the path, the explorer's folder
/// row, else the folder dialog.
fn folderWindow(v: *View, c: Call) Error!?[]const u8 {
    var path: []const u8 = "";
    var it = c.args.iterator();
    while (it.next()) |e| {
        if (!std.mem.eql(u8, e.key_ptr.*, "path") or e.value_ptr.* != .string) return error.BadArguments;
        path = e.value_ptr.string;
    }
    // The explorer menu's row; File's item (no row) always asks.
    const fm = @import("../view/file_menu.zig");
    defer fm.ran(v);
    if (path.len == 0 and v.file_menu.target != null) {
        const t = (try fm.targetOf(v, c.arena, "")) orelse return try noWindow(v, c, "that folder isn't there any more");
        if (!t.folder) return try noWindow(v, c, "only a folder opens in a new window");
        path = t.rel;
        if (path.len == 0) return try noWindow(v, c, "that folder is open in this window");
    }
    if (path.len == 0) {
        try v.openFolderInNewWindow();
        return null;
    }
    if (try v.newWindowFor(path)) |why| return try noWindow(v, c, why);
    return null;
}

fn noWindow(v: *View, c: Call, why: []const u8) Error!?[]const u8 {
    @import("../view/input.zig").sayNoWindow(v, why);
    return try refused(c.arena, why);
}

fn refused(a: std.mem.Allocator, why: []const u8) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .refused = why }, .{});
}

fn reloadFromDisk(v: *View) Error!void {
    @import("../view/disk_watch.zig").act(v, v.openingSerial(), 0);
}

fn compareWithDisk(v: *View) Error!void {
    @import("../view/disk_watch.zig").act(v, v.openingSerial(), 1);
}
