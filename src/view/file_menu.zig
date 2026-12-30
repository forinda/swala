// SPDX-License-Identifier: MIT

//! The menu of a file or folder (#531), one builder wherever one is
//! shown (the explorer's rows now; tabs, Source Control's and Search's
//! rows later, #532): the same items in one order, what doesn't apply
//! where it opens off, not left out. Each item is a command
//! (`commands/files.zig`) acting on a path inside the folder open: the
//! one the menu was opened on, else the explorer's selected row while
//! the explorer has the keys, else the file shown. The file operations
//! themselves are `file_ops.zig`'s; here they're asked about (Delete,
//! a name taken), done, and followed: open tabs, breakpoints and the
//! language servers move with a renamed or moved file, the explorer and
//! Source Control read again.
//! What needs a frame (the clipboard, the file manager) waits for the
//! next one (`frame`).
// ponytail: one path at a time; several selected rows when the tree
// selects several.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const file_ops = @import("../file_ops.zig");
const keymap = @import("../keymap.zig");
const Files = @import("../files.zig").Files;
const log = std.log.scoped(.files);

/// What the menu offers, in its order.
pub const Item = enum {
    new_file,
    new_folder,
    reveal,
    terminal,
    new_window,
    find_in_folder,
    open_changes,
    file_history,
    mention,
    cut,
    copy,
    paste,
    copy_path,
    copy_relative_path,
    rename,
    delete,

    /// Its command (and keymap action).
    pub fn command(i: Item) []const u8 {
        return switch (i) {
            .new_file => "new_file_in_explorer",
            .new_folder => "new_folder_in_explorer",
            .reveal => "reveal_in_file_manager",
            .terminal => "open_in_terminal",
            .new_window => "open_folder_in_new_window",
            .find_in_folder => "find_in_folder",
            .open_changes => "open_changes",
            .file_history => "show_file_history",
            .mention => "mention_in_composer",
            .cut => "cut_file",
            .copy => "copy_file",
            .paste => "paste_file",
            .copy_path => "copy_path",
            .copy_relative_path => "copy_relative_path",
            .rename => "rename_file",
            .delete => "delete_file",
        };
    }

    pub fn label(i: Item) []const u8 {
        return switch (i) {
            .new_file => "New File…",
            .new_folder => "New Folder…",
            .reveal => "Reveal in File Manager",
            .terminal => "Open in Integrated Terminal",
            .new_window => "Open in New Window",
            .find_in_folder => "Find in Folder…",
            .open_changes => "Open Changes",
            .file_history => "Show File History",
            .mention => "Mention in Composer",
            .cut => "Cut",
            .copy => "Copy",
            .paste => "Paste",
            .copy_path => "Copy Path",
            .copy_relative_path => "Copy Relative Path",
            .rename => "Rename…",
            .delete => "Delete",
        };
    }
};

/// The menu's rows: items, null a separator.
pub const layout = [_]?Item{ .new_file, .new_folder, null, .reveal, .terminal, .new_window, .find_in_folder, null, .open_changes, .file_history, .mention, null, .cut, .copy, .paste, null, .copy_path, .copy_relative_path, null, .rename, .delete };

/// Where a menu was opened: what's off there.
pub const Where = enum { explorer, tab };

/// A path inside the folder open, `/`-separated from its root ("" the
/// root itself).
pub const Target = struct { rel: []const u8, folder: bool };

/// What `frame` does for a command run without one.
const Pending = union(enum) {
    none,
    copy: []u8,
    reveal: []u8,
};

/// A question the window asks before acting.
pub const Ask = union(enum) {
    /// Delete: to the trash.
    delete: []u8,
    /// A paste whose name is taken where it goes: what, and how.
    taken: struct { into: []u8, from: []u8, cut: bool },
};

/// The view's part: the menu's target, what's cut or copied, a question.
pub const State = struct {
    /// The path the menu was opened on.
    opened: ?[]u8 = null,
    /// The item picked's path, until it runs (next frame).
    target: ?[]u8 = null,
    /// What Cut or Copy took, and which.
    clip: ?[]u8 = null,
    clip_cut: bool = false,
    pending: Pending = .none,
    ask: ?Ask = null,
    /// `realRoot`'s answer and the root it's for.
    real_of: std.ArrayList(u8) = .empty,
    real_root: [std.fs.max_path_bytes]u8 = undefined,
    real_len: usize = 0,
    /// The trash's data folder (`$XDG_DATA_HOME`'s place); null: from
    /// swala's environment. Tests set it.
    trash_home: ?[]const u8 = null,
    /// The question's dialog open (zui's `beginDialog` closes it).
    ask_open: bool = false,
    /// The tab a tab's menu opened on (#532), by its file's serial.
    tab: ?u64 = null,
    /// The page tab the strip's menu is on (#608), when on one.
    page: ?@import("tabs.zig").Page = null,
    /// The group whose strip `page` is in (its key): each group's strip
    /// reads and clears only its own.
    page_group: u32 = 0,
    /// Copy Breadcrumbs Path waiting for the symbols (#532): the file's
    /// serial and the symbols' serial when asked.
    crumbs: ?struct { serial: u64, symbols: u64, id: u64 } = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.target) |t| gpa.free(t);
        if (s.opened) |t| gpa.free(t);
        if (s.clip) |c| gpa.free(c);
        s.real_of.deinit(gpa);
        s.setPending(gpa, .none);
        s.setAsk(gpa, null);
        s.* = .{};
    }

    pub fn setPending(s: *State, gpa: std.mem.Allocator, p: Pending) void {
        switch (s.pending) {
            .none => {},
            inline .copy, .reveal => |x| gpa.free(x),
        }
        s.pending = p;
    }

    fn setAsk(s: *State, gpa: std.mem.Allocator, a: ?Ask) void {
        if (s.ask) |old| switch (old) {
            .delete => |x| gpa.free(x),
            .taken => |t| {
                gpa.free(t.into);
                gpa.free(t.from);
            },
        };
        s.ask = a;
        s.ask_open = a != null;
    }
};

fn rootDir(v: *View) ?std.Io.Dir {
    const bg = v.project.background orelse return null;
    if (v.project.root.len == 0) return null;
    return std.Io.Dir.cwd().openDir(bg.io, v.project.root, .{}) catch null;
}

fn ioOf(v: *View) ?std.Io {
    return if (v.project.background) |bg| bg.io else null;
}

/// `path` (absolute inside the folder, or relative to it) as a path
/// from the folder's root; null when it isn't inside.
pub fn relOf(v: *View, path: []const u8) ?[]const u8 {
    if (v.project.root.len == 0) return null;
    if (!std.fs.path.isAbsolute(path)) return std.mem.trim(u8, path, "/");
    return under_root(path, v.project.root) orelse under_root(path, realRoot(v) orelse return null);
}

fn under_root(path: []const u8, root: []const u8) ?[]const u8 {
    if (sameSep(path, root)) return "";
    if (path.len > root.len and sameSep(path[0..root.len], root) and std.fs.path.isSep(path[root.len])) return path[root.len + 1 ..];
    return null;
}

/// Equal paths, `\` and `/` the same (Windows' real paths have `\`,
/// the explorer's `/`).
fn sameSep(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y and !(std.fs.path.isSep(x) and std.fs.path.isSep(y))) return false;
    return true;
}

/// The folder open's real path (documents' `target`s are real), kept
/// until the folder changes.
pub fn realRootOf(v: *View) ?[]const u8 {
    return realRoot(v);
}

fn realRoot(v: *View) ?[]const u8 {
    const st = &v.file_menu;
    if (st.real_of.items.len > 0 and std.mem.eql(u8, st.real_of.items, v.project.root)) return st.real_root[0..st.real_len];
    const io = ioOf(v) orelse return null;
    const n = std.Io.Dir.cwd().realPathFile(io, v.project.root, &st.real_root) catch return null;
    st.real_of.clearRetainingCapacity();
    st.real_of.appendSlice(v.editor.gpa, v.project.root) catch return null;
    st.real_len = n;
    return st.real_root[0..n];
}

/// What a command acts on: its `path` argument, else the menu's target,
/// else the explorer's selected row while it has the keys, else the
/// file shown. Null with none.
pub fn targetOf(v: *View, arena: std.mem.Allocator, path_arg: []const u8) !?Target {
    if (!v.hasProject()) return null;
    var rel: []const u8 = undefined;
    if (path_arg.len > 0) {
        rel = relOf(v, path_arg) orelse return null;
    } else if (v.file_menu.target) |t| {
        rel = t;
    } else if (v.explorer.shown and v.explorer.has_keys) {
        rel = v.explorer.selectedPath() orelse return null;
    } else {
        const doc = v.document orelse return null;
        if (doc.isUntitled()) return null;
        rel = relOf(v, doc.target) orelse return null;
    }
    rel = try arena.dupe(u8, rel);
    const io = ioOf(v) orelse return null;
    var root = rootDir(v) orelse return null;
    defer root.close(io);
    // Inside the folder, there, through no link and not in .git: an
    // agent's path is untrusted.
    if (rel.len > 0) file_ops.check(io, root, rel) catch return null;
    const folder = rel.len == 0 or if (root.statFile(io, rel, .{ .follow_symlinks = false })) |st| st.kind == .directory else |_| false;
    return .{ .rel = rel, .folder = folder };
}

/// The folder a target names, or holds it.
fn folderOf(t: Target) []const u8 {
    return if (t.folder) t.rel else file_ops.parentOf(t.rel);
}

fn abs(v: *View, arena: std.mem.Allocator, rel: []const u8) ![]u8 {
    const root = realRoot(v) orelse v.project.root;
    return if (rel.len == 0) arena.dupe(u8, root) else std.fmt.allocPrint(arena, "{s}/{s}", .{ root, rel });
}

/// Why an item can't act on `t` where its menu opened; null when it can.
pub fn offWhy(v: *View, item: Item, t: Target, where: Where) ?[]const u8 {
    const root = t.rel.len == 0;
    return switch (item) {
        .new_file, .new_folder => if (where != .explorer) "only in the explorer" else null,
        .open_changes => if (t.folder) "a folder has no diff" else if (v.scm.status == null) "not in a git repository" else null,
        .mention => if (!@import("composer.zig").available(v)) "no composer is on" else null,
        .delete => if (root) "the folder open itself" else if (!file_ops.Trash.here) "no trash on this system yet" else null,
        .cut, .rename => if (root) "the folder open itself" else if (where != .explorer and item == .cut) "only in the explorer" else null,
        .copy => if (root) "the folder open itself" else null,
        .paste => if (v.file_menu.clip == null) "nothing cut or copied" else if (where != .explorer) "only in the explorer" else null,
        .copy_relative_path => if (root) "the folder open itself" else null,
        .terminal => if (@import("builtin").os.tag != .linux) "no terminal here" else null,
        .new_window => if (!t.folder) "only a folder" else if (root) "the folder open itself" else if (!v.canStartWindows()) @import("input.zig").cant else null,
        else => null,
    };
}

fn menuSrc() std.builtin.SourceLocation {
    return @src();
}
const menu_src = menuSrc();

/// The explorer's menu over `rect`: a right press on a row selects it
/// first, one below the rows is the folder's root; Shift+F10 or the
/// Menu key acts on the selected row. The item picked runs next frame
/// as its key would (`View.menu_action`), on the row it opened on.
pub fn explorer(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
    const gpa = v.editor.gpa;
    var opened: ?[]const u8 = null;
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.button == .right and e.pointer_button.pressed) {
        const b = e.pointer_button;
        if (b.x < rect.x or b.x >= rect.x + rect.w or b.y < rect.y or b.y >= rect.y + rect.h) continue;
        opened = if (v.explorer.rowAtY(b.y)) |row| blk: {
            v.explorer.selected = row;
            // The keys the tree's, now: the menu opening takes them from it.
            if (v.explorer.list_id != .none) f.focus(v.explorer.list_id);
            break :blk v.explorer.selectedPath() orelse "";
        } else "";
    } else if (e == .key and e.key.pressed and v.explorer.has_keys and ((e.key.sym == .menu and !e.key.mods.shift) or (e.key.sym == .f10 and e.key.mods.shift))) {
        opened = v.explorer.selectedPath() orelse "";
    };
    // The tree's own keys: F2, Delete, Ctrl+X/C/V, on the selected row.
    for (f.events, 0..) |e, i| if (e == .key and e.key.pressed and i < f.targets.len and f.targets[i] == v.explorer.list_id and v.explorer.naming == null) {
        if (treeKey(e.key)) |item| {
            const owned = try gpa.dupe(u8, v.explorer.selectedPath() orelse "");
            if (v.file_menu.target) |old| gpa.free(old);
            v.file_menu.target = owned;
            v.menu_action = actionOf(item);
            f.redrawIn(0);
        }
    };
    if (opened) |rel| {
        const owned = try gpa.dupe(u8, rel);
        if (v.file_menu.opened) |old| gpa.free(old);
        v.file_menu.opened = owned;
    }
    const target_rel = v.file_menu.opened orelse v.explorer.selectedPath() orelse "";
    const root_t: Target = .{ .rel = "", .folder = true };
    const t = if (target_rel.len == 0) root_t else (try targetOf(v, f.arena, target_rel)) orelse root_t;
    var items: [layout.len]zui.widgets.MenuItem = undefined;
    for (layout, &items) |entry, *it| {
        const item = entry orelse {
            it.* = .{ .separator = true };
            continue;
        };
        var buf: [64]u8 = undefined;
        const shortcut = treeShortcut(item) orelse v.keymap.shortcut(&buf, item.command()) orelse "";
        it.* = .{ .label = item.label(), .shortcut = try f.arena.dupe(u8, shortcut), .disabled = offWhy(v, item, t, .explorer) != null };
    }
    if (try zui.widgets.contextMenu(f, menu_src, rect, &items, .{ .label = "Explorer" })) |pick| {
        if (layout[pick.item]) |item| {
            v.menu_action = actionOf(item);
            // New File and New Folder: the field now, in the row's folder.
            if (item == .new_file or item == .new_folder) {
                v.menu_action = null;
                try v.explorer.startNewIn(gpa, if (item == .new_file) .file else .folder, folderOf(t));
                return;
            }
            const owned = try gpa.dupe(u8, target_rel);
            if (v.file_menu.target) |old| gpa.free(old);
            v.file_menu.target = owned;
        }
        f.redrawIn(0); // it runs in the next frame, on `target`
    }
}

/// The item a key on the tree runs.
fn treeKey(k: anytype) ?Item {
    const m = k.mods;
    if (m.alt or m.super) return null;
    if (!m.ctrl and !m.shift) return switch (k.sym) {
        .f2 => .rename,
        .delete => .delete,
        else => null,
    };
    if (m.ctrl and !m.shift) return switch (k.sym) {
        .x => .cut,
        .c => .copy,
        .v => .paste,
        else => null,
    };
    return null;
}

/// The tree's keys, shown in its menu.
fn treeShortcut(item: Item) ?[]const u8 {
    return switch (item) {
        .rename => "F2",
        .delete => "Delete",
        .cut => "Ctrl+X",
        .copy => "Ctrl+C",
        .paste => "Ctrl+V",
        else => null,
    };
}

/// `item`'s keymap action.
pub fn actionOf(item: Item) keymap.Action {
    return switch (item) {
        inline else => |i| @unionInit(keymap.Action, i.command(), {}),
    };
}

/// The menu's target dropped once its item ran (or the menu closed).
pub fn ran(v: *View) void {
    if (v.file_menu.target) |t| v.editor.gpa.free(t);
    v.file_menu.target = null;
}

/// Runs `item` on `t`; text to say back to an agent, or null.
pub fn run(v: *View, item: Item, t: Target) !?[]const u8 {
    defer ran(v);
    const gpa = v.editor.gpa;
    if (offWhy(v, item, t, .explorer)) |why| {
        v.say(.info, "{s}: {s}", .{ item.label(), why });
        return why;
    }
    switch (item) {
        .new_file, .new_folder, .new_window => unreachable, // their own commands
        .reveal => v.file_menu.setPending(gpa, .{ .reveal = try abs(v, gpa, t.rel) }),
        .terminal => {
            const dir = try abs(v, gpa, folderOf(t));
            defer gpa.free(dir);
            v.terminals.openIn(dir);
        },
        .find_in_folder => {
            @import("places.zig").clearFor(v, .search);
            const p = &v.project;
            try p.show(gpa, v.editor);
            p.files.clearRetainingCapacity();
            const dir = folderOf(t);
            if (dir.len > 0) try p.files.print(gpa, "{s}/", .{dir});
            p.refind = true;
        },
        .open_changes => {
            const path = try abs(v, gpa, t.rel);
            defer gpa.free(path);
            if (try v.openFile(path)) v.diff_view.open(null);
        },
        .file_history => {
            const path = try abs(v, gpa, t.rel);
            defer gpa.free(path);
            try @import("file_history.zig").show(v, path);
        },
        .mention => try @import("composer.zig").mentionPath(v, t.rel),
        .cut, .copy => {
            // The new one first: out of memory keeps the old (#556 review).
            const c = try gpa.dupe(u8, t.rel);
            if (v.file_menu.clip) |old| gpa.free(old);
            v.file_menu.clip = c;
            v.file_menu.clip_cut = item == .cut;
        },
        .paste => {
            const clip = v.file_menu.clip orelse return "nothing cut or copied";
            return paste(v, clip, v.file_menu.clip_cut, folderOf(t), .refuse);
        },
        .copy_path => v.file_menu.setPending(gpa, .{ .copy = try abs(v, gpa, t.rel) }),
        .copy_relative_path => v.file_menu.setPending(gpa, .{ .copy = try gpa.dupe(u8, t.rel) }),
        .rename => {
            if (!v.explorer.shown) try @import("input.zig").toggleExplorer(v);
            try v.explorer.startRename(gpa, t.rel);
        },
        .delete => {
            if (try unsavedUnder(v, t.rel)) |name| {
                v.say(.warning, "Not deleted: {s} has unsaved edits. Save or close it first.", .{name});
                return "it has unsaved edits";
            }
            v.file_menu.setAsk(gpa, .{ .delete = try gpa.dupe(u8, t.rel) });
        },
    }
    return null;
}

/// An open file at or under `rel` with unsaved edits: its name.
fn unsavedUnder(v: *View, rel: []const u8) !?[]const u8 {
    const fs = v.files orelse return null;
    for (fs.list.items) |o| {
        if (o.doc.isUntitled() or !o.doc.modified()) continue;
        const r = relOf(v, o.doc.target) orelse continue;
        if (under(r, rel)) return std.fs.path.basename(o.doc.path);
    }
    return null;
}

/// An open file at or under `rel`: its name.
fn openUnder(v: *View, rel: []const u8) ?[]const u8 {
    const fs = v.files orelse return null;
    for (fs.list.items) |o| {
        if (o.doc.isUntitled() or o.stand_in) continue;
        const r = relOf(v, o.doc.target) orelse continue;
        if (under(r, rel)) return std.fs.path.basename(o.doc.path);
    }
    return null;
}

fn under(path: []const u8, dir: []const u8) bool {
    return sameSep(path, dir) or dir.len == 0 or (path.len > dir.len and sameSep(path[0..dir.len], dir) and std.fs.path.isSep(path[dir.len]));
}

/// Moves (`cut`) or copies `clip` into `into`; a name taken asks.
pub fn paste(v: *View, clip_in: []const u8, cut: bool, into: []const u8, taken: file_ops.Taken) !?[]const u8 {
    const gpa = v.editor.gpa;
    // Owned here: the clip may be dropped below, and the question may
    // be what passed it.
    const clip = try gpa.dupe(u8, clip_in);
    defer gpa.free(clip);
    const io = ioOf(v) orelse return "no folder open";
    var root = rootDir(v) orelse return "no folder open";
    defer root.close(io);
    // A replace over files open here (#556 review): their tabs would
    // show the old text, and saving them would fail.
    if (taken == .replace) {
        var dest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = if (into.len == 0) std.fs.path.basename(clip) else std.fmt.bufPrint(&dest_buf, "{s}/{s}", .{ into, std.fs.path.basename(clip) }) catch return "the path is too long";
        if (openUnder(v, dest)) |name| {
            v.say(.warning, "Not replaced: {s} is open. Close it first.", .{name});
            return "a file it'd replace is open";
        }
    }
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const trash = trashOf(v, &tbuf, io);
    const to = (if (cut) file_ops.move(gpa, io, root, trash, clip, into, taken) else file_ops.copy(gpa, io, root, trash, clip, into, taken)) catch |e| {
        if (e == error.Exists) {
            const into_owned = try gpa.dupe(u8, into);
            errdefer gpa.free(into_owned);
            v.file_menu.setAsk(gpa, .{ .taken = .{ .into = into_owned, .from = try gpa.dupe(u8, clip), .cut = cut } });
            return "the name is taken there: asked";
        }
        const why = whyOf(e);
        v.say(.warning, "Not pasted: {s}.", .{why});
        return why;
    };
    defer gpa.free(to);
    if (cut) {
        try follow(v, clip, to);
        // What was cut, moved: nothing left to paste.
        if (v.file_menu.clip) |c| if (std.mem.eql(u8, c, clip)) {
            gpa.free(c);
            v.file_menu.clip = null;
        };
    }
    try changed(v, to);
    return null;
}

/// Each open file at or under `from` now at or under `to`: its tab,
/// its breakpoints, its language servers' view of it.
pub fn follow(v: *View, from: []const u8, to: []const u8) !void {
    const fs = v.files orelse return;
    const gpa = v.editor.gpa;
    for (fs.list.items) |o| {
        if (o.doc.isUntitled()) continue;
        const r = relOf(v, o.doc.target) orelse continue;
        if (!under(r, from)) continue;
        const now = try std.fmt.allocPrint(gpa, "{s}/{s}{s}", .{ realRoot(v) orelse v.project.root, to, r[from.len..] });
        defer gpa.free(now);
        const old = try gpa.dupe(u8, o.doc.target);
        defer gpa.free(old);
        // The tab moved first (#556 review): failing, it's said, and its
        // server keeps the file it knows.
        o.doc.movedTo(now) catch |e| {
            log.warn("{f}: its tab not moved with the file: {t}", .{ std.unicode.fmtUtf8(now), e });
            v.say(.warning, "{s} moved, but its tab still names the old place (out of memory): Save As to keep its edits.", .{std.fs.path.basename(now)});
            continue;
        };
        @import("../files.zig").refreshComments(fs, &o.doc);
        if (v.servers) |sv| sv.forget(&o.doc);
        v.breakpoints.rename(old, o.doc.target) catch {};
    }
    // Closed files' breakpoints too: collected first, a rename may
    // drop another file's entry.
    var olds: std.ArrayList([]u8) = .empty;
    defer {
        for (olds.items) |o| gpa.free(o);
        olds.deinit(gpa);
    }
    for (v.breakpoints.files.items) |f| {
        const r = relOf(v, f.path) orelse continue;
        if (under(r, from)) try olds.append(gpa, try gpa.dupe(u8, f.path));
    }
    for (olds.items) |old| {
        const r = relOf(v, old).?;
        const now = try std.fmt.allocPrint(gpa, "{s}/{s}{s}", .{ realRoot(v) orelse v.project.root, to, r[from.len..] });
        defer gpa.free(now);
        try v.breakpoints.rename(old, now);
    }
}

/// Files and folders from outside the folder (absolute `paths`, a drop
/// from another app, #542) copied into `into`; a name taken there keeps
/// both. What was copied and what wasn't said in one notice.
// ponytail: a taken name keeps both, never asked (Replace, Skip) as a
// paste is: the question holds one path from inside the folder.
pub fn copyIn(v: *View, paths: []const []const u8, into: []const u8) !void {
    const gpa = v.editor.gpa;
    const io = ioOf(v) orelse return;
    var root = rootDir(v) orelse return;
    defer root.close(io);
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const trash = trashOf(v, &tbuf, io);
    var copied: usize = 0;
    var last: ?[]u8 = null;
    defer if (last) |l| gpa.free(l);
    var failed: ?struct { name: []const u8, why: []const u8 } = null;
    // Where it lands, real, for the into-itself check.
    const real_root = realRoot(v) orelse return;
    const into_real = try std.fs.path.join(gpa, &.{ real_root, into });
    defer gpa.free(into_real);
    for (paths) |p| {
        const name = std.fs.path.basename(p);
        // A folder that holds where it would go: it'd copy into itself
        // (the folder open, or one above it, too).
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPathFile(io, p, &rbuf)) |n| {
            const real = rbuf[0..n];
            if (std.mem.eql(u8, real, into_real) or (std.mem.startsWith(u8, into_real, real) and (real.len == 1 or into_real[real.len] == '/'))) {
                failed = .{ .name = name, .why = "it holds the folder it was dropped on" };
                continue;
            }
        } else |_| {}
        const dir = std.fs.path.dirname(p) orelse {
            failed = .{ .name = name, .why = "it can't be copied" };
            continue;
        };
        var src = std.Io.Dir.cwd().openDir(io, dir, .{}) catch {
            failed = .{ .name = name, .why = "it can't be read" };
            continue;
        };
        defer src.close(io);
        const to = file_ops.copyFrom(gpa, io, root, trash, src, name, into, .keep_both) catch |e| {
            failed = .{ .name = name, .why = whyOf(e) };
            continue;
        };
        if (last) |l| gpa.free(l);
        last = to;
        copied += 1;
    }
    if (failed) |x| v.say(.warning, "Copied {d} of {d}; {f} not: {s}.", .{ copied, paths.len, std.unicode.fmtUtf8(x.name), x.why });
    if (copied > 0) try changed(v, last);
}

/// The explorer and Source Control read again, `rel` shown.
fn changed(v: *View, rel: ?[]const u8) !void {
    const gpa = v.editor.gpa;
    try v.explorer.refresh(gpa, ioOf(v), v.project.root);
    if (rel) |r| v.explorer.revealPath(gpa, r) catch {};
    v.scm.stale = true;
}

fn whyOf(e: anyerror) []const u8 {
    return switch (e) {
        error.Outside => "it isn't inside the folder open",
        error.Git => "swala doesn't change .git",
        error.Link => "a folder on the way is a link",
        error.Exists => "something by that name is there already",
        error.NotFound => "it isn't there any more",
        error.IntoItself => "a folder can't go into itself",
        error.CrossDevice => "the trash is on another disk",
        error.BadName => "that name can't be used",
        error.OutOfMemory => "out of memory",
        else => "the system refused",
    };
}

/// The user's home trash, from swala's own environment.
fn trashOf(v: *View, buf: []u8, io: std.Io) ?file_ops.Trash {
    if (!file_ops.Trash.here) return null;
    if (v.file_menu.trash_home) |home| return .{ .data_home = home, .now_s = nowS(io), .zone_min = zoneOf(io) };
    const fs = v.files orelse return null;
    const env = fs.env orelse return null;
    return file_ops.Trash.of(buf, &env.process, nowS(io), zoneOf(io));
}

fn nowS(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

fn zoneOf(io: std.Io) i16 {
    return @import("../git/commit.zig").localZone(nowS(io));
}

/// A renamed row (the explorer's field): done, and followed.
pub fn renamed(v: *View, from: []const u8, name: []const u8) !?[]const u8 {
    const gpa = v.editor.gpa;
    const io = ioOf(v) orelse return "no folder open";
    var root = rootDir(v) orelse return "no folder open";
    defer root.close(io);
    const to = file_ops.rename(gpa, io, root, from, name) catch |e| return whyOf(e);
    defer gpa.free(to);
    try follow(v, from, to);
    try changed(v, to);
    return null;
}

/// Delete asked and answered: to the trash, its tabs closed.
fn deleteNow(v: *View, rel: []const u8) !void {
    const gpa = v.editor.gpa;
    const io = ioOf(v) orelse return;
    var root = rootDir(v) orelse return;
    defer root.close(io);
    // Edited while it was asked (an agent's, #556 review): kept.
    if (try unsavedUnder(v, rel)) |name| {
        v.say(.warning, "Not deleted: {s} has unsaved edits made since. Save or close it first.", .{name});
        return;
    }
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const trash = trashOf(v, &tbuf, io) orelse {
        v.say(.warning, "Not deleted: no trash folder (HOME isn't set).", .{});
        return;
    };
    trash.put(gpa, io, root, rel) catch |e| {
        v.say(.warning, "Not deleted: {s}.", .{whyOf(e)});
        return;
    };
    // Its tabs closed (none has unsaved edits: asked before).
    if (v.files) |fs| {
        var i: usize = fs.list.items.len;
        while (i > 0) {
            i -= 1;
            const o = fs.list.items[i];
            if (o.doc.isUntitled()) continue;
            const r = relOf(v, o.doc.target) orelse continue;
            if (under(r, rel)) try @import("tabs.zig").closeEverywhere(v, o);
        }
    }
    if (v.file_menu.clip) |c| if (under(c, rel)) {
        gpa.free(c);
        v.file_menu.clip = null;
    };
    try changed(v, null);
}

/// Each frame: what commands left for one (the clipboard, the file
/// manager), and the window's questions.
pub fn frame(v: *View, f: *zui.Ui.Frame) !void {
    const gpa = v.editor.gpa;
    try @import("tabs.zig").pollCrumbs(v);
    switch (v.file_menu.pending) {
        .none => {},
        .copy => |text| _ = try f.copy(text),
        .reveal => |path| _ = f.openDirectory(path) catch |e| v.say(.warning, "The file manager couldn't be asked to show it ({t}).", .{e}),
    }
    v.file_menu.setPending(gpa, .none);
    const ask = v.file_menu.ask orelse return;
    if (!v.file_menu.ask_open) return v.file_menu.setAsk(gpa, null);
    switch (ask) {
        .delete => |rel| {
            const msg = try std.fmt.allocPrint(f.arena, "{s} goes to the trash; it can be restored from there.", .{rel});
            const r = try dialog(v, f, "Delete?", msg, &.{ "Cancel", "Move to Trash" }, 1);
            if (r) |k_| {
                const k: usize = if (k_ == 1) 0 else 1;
                const keep = try gpa.dupe(u8, rel);
                defer gpa.free(keep);
                v.file_menu.setAsk(gpa, null);
                if (k == 0) try deleteNow(v, keep);
            }
        },
        .taken => |t| {
            const name = std.fs.path.basename(t.from);
            const msg = try std.fmt.allocPrint(f.arena, "{s} is there already in {s}.", .{ name, if (t.into.len == 0) "the folder's root" else t.into });
            const r = try dialog(v, f, "Replace It?", msg, &.{ "Cancel", "Keep Both", "Replace" }, 2);
            if (r) |k_| {
                const k: usize = 2 - k_;
                const into = try gpa.dupe(u8, t.into);
                defer gpa.free(into);
                const from = try gpa.dupe(u8, t.from);
                defer gpa.free(from);
                const cut = t.cut;
                v.file_menu.setAsk(gpa, null);
                if (k < 2) _ = try paste(v, from, cut, into, if (k == 0) .replace else .keep_both);
            }
        },
    }
}

/// A question's dialog: `said`, then `buttons` from the left, the last
/// the default (`danger` drawn in the error color). The index of the
/// one pressed; Escape or the close button the first (Cancel).
fn dialog(v: *View, f: *zui.Ui.Frame, title: []const u8, said: []const u8, buttons: []const []const u8, danger: ?usize) !?usize {
    const s = f.scale;
    const ws = zui.widgets;
    const ctrl = ws.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const pad = @round(f.theme.spacing.lg * s);
    const w = @min(f.width, 440 * s);
    const text_h = 2 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const dlg = try ws.beginDialog(f, @src(), &v.file_menu.ask_open, w, h, .{ .title = title }) orelse return 0;
    const r = dlg.rect;
    try ws.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const n: f32 = @floatFromInt(buttons.len);
    const bw = @min(120 * s, @max(0, (r.w - gap * (n - 1)) / n));
    const y = r.y + r.h - ctrl;
    var x = r.x + r.w - n * bw - (n - 1) * gap;
    var pressed: ?usize = null;
    for (buttons, 0..) |label, k| {
        const last = k + 1 == buttons.len;
        var style: zui.widgets.ButtonOptions = if (danger != null and danger.? == k) .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } } else if (last) .{ .kind = .primary } else .{};
        style.key = k;
        if (try ws.button(f, @src(), .{ .x = x, .y = y, .w = bw, .h = ctrl }, label, style)) pressed = k;
        x += bw + gap;
    }
    try dlg.end();
    if (pressed != null) v.file_menu.ask_open = false;
    return pressed orelse if (!v.file_menu.ask_open) 0 else null;
}
