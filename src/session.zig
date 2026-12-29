// SPDX-License-Identifier: MIT

//! A folder's session (#138): the files open in its tabs, the one shown
//! and whether the explorer showed, kept in swala's state folder (never
//! in the project) as `sessions/<hash of the folder's path>.txt`, one
//! line each: `file /abs/path` (then `backup <n> <size> <mtime> <inode>`
//! when its unsaved text is backed up, #141, #330; then `pinned` when
//! its tab is, #532), `untitled <n>`,
//! `shown <index>`, `explorer`, `search` (#488: Search in the side bar;
//! an older session's `panel search` read as it); editor groups (#188): `group` starts
//! the next group's tabs (`group below`, #609: stacked under the one
//! before, in its column), `shown` is within its group, `active <n>`
//! the group with the keys. Written when
//! it changes (`sync`, after every frame: so before Open Folder closes
//! the old folder's tabs, and before quitting), read when the folder
//! becomes the project (`restore`: at start, on Open Folder); files gone
//! since are left out. With no arguments swala opens the last folder
//! (the first in the recent list) and its session.
// ponytail: carets, scroll and folds aren't kept.

const std = @import("std");
const View = @import("view.zig").View;
const hot_exit = @import("hot_exit.zig");
const dock = @import("view/dock.zig");
const log = std.log.scoped(.swala);

/// Most files kept.
pub const max_files = 64;
/// Most bytes read.
pub const max_file = max_files * (std.fs.max_path_bytes + 8) + 256;

/// One tab: its file, and its unsaved text kept at a quit (#141).
pub const Tab = struct {
    /// Absolute; empty for an untitled file (which has a backup).
    path: []const u8,
    backup: ?Backup = null,
    /// Its editor group, from 0.
    group: u8 = 0,
    /// Pinned (#532): first in its strip, left by the closes.
    pinned: bool = false,
};

/// Most editor groups kept.
pub const max_groups = @import("view/groups.zig").max;

/// A tab's unsaved text, `backups/<folder hash>/<n>` in the state
/// folder (`hot_exit.zig`); for a file, the file as it was on disk then.
pub const Backup = struct {
    n: u32,
    disk: ?Disk = null,
};

pub const Disk = @import("Document.zig").Disk;

pub const Session = struct {
    tabs: [max_files]Tab = undefined,
    len: usize = 0,
    /// Each group's shown tab, by its index among the group's.
    shown: [max_groups]?usize = @splat(null),
    /// Groups there are (each has a tab).
    groups: u8 = 1,
    /// Each group stacked under the one before it (#609).
    below: [max_groups]bool = @splat(false),
    /// The group with the keys.
    active: u8 = 0,
    explorer: bool = false,
    /// Search in the side bar (#488).
    search: bool = false,
    /// The side bar's width and the dock's height (#266, #369), as
    /// fractions; null when not resized.
    sizes: [2]?f32 = @splat(null),
    /// The dock's tab shown last (#369); it starts hidden.
    panel: ?dock.Saved = null,
    /// The secondary side bar (#496): null hidden; open, its width as a
    /// fraction, or null when not resized.
    secondary: ??f32 = null,
    /// The panel's width on the left or right (#495), as a fraction;
    /// null when not resized.
    panel_width: ?f32 = null,

    pub fn items(s: *const Session) []const Tab {
        return s.tabs[0..s.len];
    }

    /// What `text` holds; unknown lines and tabs past `max_files` left
    /// out, as is a `shown` past the tabs. Slices point into `text`.
    pub fn parse(text: []const u8) Session {
        var s: Session = .{};
        var shown: [max_groups]?usize = @splat(null);
        var group: u8 = 0;
        var active: u8 = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "file ")) {
                const p = line[5..];
                if (s.len < max_files and std.fs.path.isAbsolute(p)) {
                    s.tabs[s.len] = .{ .path = p, .group = group };
                    s.len += 1;
                }
            } else if (std.mem.startsWith(u8, line, "untitled ")) {
                const n = std.fmt.parseInt(u32, line[9..], 10) catch continue;
                if (s.len < max_files) {
                    s.tabs[s.len] = .{ .path = "", .backup = .{ .n = n }, .group = group };
                    s.len += 1;
                }
            } else if (std.mem.startsWith(u8, line, "backup ")) {
                // The file just before: its backup, and its file then.
                if (s.len == 0) continue;
                const t = &s.tabs[s.len - 1];
                if (t.path.len == 0 or t.backup != null) continue;
                var f = std.mem.splitScalar(u8, line[7..], ' ');
                const n = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
                const size = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
                const mtime = std.fmt.parseInt(i96, f.next() orelse continue, 10) catch continue;
                const inode = std.fmt.parseInt(std.Io.File.INode, f.next() orelse continue, 10) catch continue;
                t.backup = .{ .n = n, .disk = .{ .size = size, .mtime = .{ .nanoseconds = mtime }, .inode = inode } };
            } else if (std.mem.eql(u8, line, "pinned")) {
                // The file just before (#532).
                if (s.len > 0) s.tabs[s.len - 1].pinned = true;
            } else if (std.mem.startsWith(u8, line, "shown ")) {
                shown[group] = std.fmt.parseInt(usize, line[6..], 10) catch null;
            } else if (std.mem.eql(u8, line, "group") or std.mem.eql(u8, line, "group below")) {
                // Only after a tab of the one before: no empty groups.
                if (group + 1 < max_groups and s.len > 0 and s.tabs[s.len - 1].group == group) {
                    group += 1;
                    s.below[group] = line.len > 5;
                }
            } else if (std.mem.startsWith(u8, line, "active ")) {
                active = std.fmt.parseInt(u8, line[7..], 10) catch 0;
            } else if (std.mem.eql(u8, line, "explorer")) s.explorer = true //
            else if (std.mem.eql(u8, line, "search") or std.mem.eql(u8, line, "panel search")) s.search = true //
            else if (std.mem.startsWith(u8, line, "sizes ")) s.sizes = sizesOf(line[6..]) //
            else if (std.mem.startsWith(u8, line, "secondary ")) s.secondary = fraction(std.fmt.parseFloat(f32, line[10..]) catch 0) //
            else if (std.mem.startsWith(u8, line, "panel_width ")) s.panel_width = fraction(std.fmt.parseFloat(f32, line[12..]) catch 0) //
            else if (std.mem.startsWith(u8, line, "panel ")) s.panel = dock.parseSaved(line[6..]);
        }
        s.groups = if (s.len == 0) 1 else s.tabs[s.len - 1].group + 1;
        for (0..s.groups) |g| if (shown[g]) |i| if (i < s.count(@intCast(g))) {
            s.shown[g] = i;
        };
        if (active < s.groups) s.active = active;
        return s;
    }

    /// Tabs in group `g`.
    pub fn count(s: *const Session, g: u8) usize {
        var n: usize = 0;
        for (s.items()) |t| n += @intFromBool(t.group == g);
        return n;
    }

    pub fn write(s: *const Session, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var group: u8 = 0;
        for (s.items()) |t| {
            if (t.group != group) {
                if (s.shown[group]) |i| try w.print("shown {d}\n", .{i});
                group = t.group;
                try w.writeAll(if (s.below[group]) "group below\n" else "group\n");
            }
            if (t.path.len == 0) {
                if (t.backup) |b| try w.print("untitled {d}\n", .{b.n});
                if (t.backup != null and t.pinned) try w.writeAll("pinned\n");
                continue;
            }
            try w.print("file {s}\n", .{t.path});
            if (t.backup) |b| if (b.disk) |d| try w.print("backup {d} {d} {d} {d}\n", .{ b.n, d.size, d.mtime.nanoseconds, d.inode });
            if (t.pinned) try w.writeAll("pinned\n");
        }
        if (s.shown[group]) |i| try w.print("shown {d}\n", .{i});
        if (s.active > 0) try w.print("active {d}\n", .{s.active});
        if (s.explorer) try w.writeAll("explorer\n");
        if (s.search) try w.writeAll("search\n");
        for (s.sizes) |x| if (x != null) {
            try w.writeAll("sizes");
            // Hundredths of a percent: a drag rewrites the file only as
            // often as that changes.
            // ponytail: still a write per frame while dragging; written
            // on the drag's end once zui's splitN says when one ends.
            for (s.sizes) |y| if (y) |v| try w.print(" {d}", .{@round(v * 1e4) / 1e4}) else try w.writeAll(" -");
            try w.writeAll("\n");
            break;
        };
        if (s.panel) |p| try dock.writeSaved(p, w);
        if (s.secondary) |x| if (x) |v| try w.print("secondary {d}\n", .{@round(v * 1e4) / 1e4}) else try w.writeAll("secondary -\n");
        if (s.panel_width) |x| try w.print("panel_width {d}\n", .{@round(x * 1e4) / 1e4});
    }
};

/// `<side> <dock>`, each a fraction strictly between 0 and 1 or `-`;
/// anything else leaves that one unset. Before one dock (#369) the line
/// was `<side> <plugin> <problems> <project> [<terminal>]`: the dock
/// takes the largest of those. Another count leaves them all unset.
fn sizesOf(text: []const u8) [2]?f32 {
    var got: [5]?f32 = @splat(null);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, ' ');
    while (it.next()) |word| : (n += 1) {
        if (n == got.len) return @splat(null);
        const v = std.fmt.parseFloat(f32, word) catch continue;
        if (v > 0 and v < 1) got[n] = v;
    }
    if (n == 2) return .{ got[0], got[1] };
    if (n != 4 and n != 5) return @splat(null);
    var most: ?f32 = null;
    for (got[1..n]) |x| if (x) |v| {
        most = @max(most orelse v, v);
    };
    return .{ got[0], most };
}

/// `x` when it's a fraction strictly between 0 and 1 (#266), else null.
fn fraction(x: f32) ?f32 {
    return if (x > 0 and x < 1) x else null;
}

/// The session file's path in the state folder for the folder `root`.
pub fn nameOf(buf: []u8, root: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "sessions/{x:0>16}.txt", .{std.hash.Wyhash.hash(0, root)}) catch unreachable;
}

/// The view's session now, its paths in `arena`; null without a
/// project or tabs.
/// The session as it is now: each group's tabs, and the backups of
/// their unsaved text (`hot_exit.zig`).
pub fn current(v: *View, buf: *Session) bool {
    if (v.files == null) return false;
    buf.* = .{ .explorer = v.explorer.shown, .search = v.project.open, .groups = 0 };
    buf.sizes[0] = fraction(v.explorer.fraction);
    buf.sizes[1] = fraction(v.dock.size);
    buf.panel_width = fraction(v.dock.width);
    // Problems, the default, not written.
    buf.panel = if (v.dock.tab == .problems) null else v.dock.saved(v);
    if (v.secondary.shown) buf.secondary = fraction(v.secondary.width);
    // A kept group's column: a group under one not kept starts it.
    var column_kept = false;
    for (0..@import("view/groups.zig").count(v)) |k| {
        const active = k == v.group;
        const under = k < v.groups.items.len and v.groups.items[k].below;
        if (!under) column_kept = false;
        const saved = if (active) null else v.groups.items[k].saved;
        const list = if (saved) |s| s.tabs.items else v.tabs.items;
        const shown = if (saved) |s| s.document else v.document;
        const g = buf.groups;
        var n: usize = 0;
        for (list) |o| {
            const kept = v.backups.of(o.serial);
            const untitled = o.doc.isUntitled();
            // An untitled file is kept only with its backup.
            if ((untitled and kept == null) or (!untitled and !std.fs.path.isAbsolute(o.doc.path)) or buf.len == max_files) continue;
            if (shown == &o.doc) buf.shown[g] = n;
            buf.tabs[buf.len] = .{
                .path = if (untitled) "" else o.doc.path,
                .group = g,
                .pinned = o.pinned,
                .backup = if (kept) |b| .{ .n = b.n, .disk = b.disk } else null,
            };
            buf.len += 1;
            n += 1;
        }
        // A group of untitled files alone isn't kept.
        if (n == 0) continue;
        buf.below[g] = under and column_kept;
        column_kept = true;
        if (active) buf.active = g;
        buf.groups += 1;
    }
    buf.groups = @max(1, buf.groups);
    return true;
}

/// Whether `v`'s folder keeps a session (`syncNow` writes one).
pub fn keeps(v: *const View) bool {
    return v.recent_store != null and v.files != null and v.project.root.len > 0 and !v.session_held;
}

/// Writes the project's session when it changed since last written.
pub fn sync(v: *View) void {
    @import("view/breakpoints.zig").persist(v, false);
    _ = syncTabs(v);
}

/// `sync`: whether the session on disk is as it is now. Once written,
/// the backups it no longer names are deleted (`hot_exit.sweep`).
pub fn syncNow(v: *View) bool {
    @import("view/breakpoints.zig").persist(v, true);
    return syncTabs(v);
}

fn syncTabs(v: *View) bool {
    const store = v.recent_store orelse return false;
    if (v.project.root.len == 0 or v.session_held) return false;
    var s: Session = undefined;
    if (!current(v, &s)) return false;
    var text_buf: [max_file]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text_buf);
    s.write(&w) catch return false;
    const text = w.buffered();
    const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, v.project.root), text);
    if (v.session_hash == hash) {
        if (v.backups.sweep_due) hot_exit.sweep(v);
        return true;
    }
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    store.dir.createDirPath(store.io, "sessions") catch |e| {
        log.warn("sessions: {t}; session not kept", .{e});
        return false;
    };
    // A temporary file of its own (another swala may be saving its
    // folder's session meanwhile), renamed over the session.
    write(store.dir, store.io, name, text) catch |e| {
        log.warn("{s}: {t}; session not kept", .{ name, e });
        return false;
    };
    v.session_hash = hash;
    hot_exit.sweep(v);
    return true;
}

pub fn write(dir: std.Io.Dir, io: std.Io, name: []const u8, text: []const u8) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

/// What a folder's session sets, as it is with none (#496 review: a
/// folder without one doesn't take the last folder's).
pub fn reset(v: *View) void {
    dock.reset(v);
    v.dock.width = std.math.nan(f32);
    v.secondary.shown = false;
    v.secondary.width = std.math.nan(f32);
}

/// Opens the project's session: its files in tabs (those gone left
/// out), the one shown, the explorer. True when a file opened.
pub fn restore(v: *View) !bool {
    const store = v.recent_store orelse return false;
    const fs = v.files orelse return false;
    if (v.project.root.len == 0) return false;
    reset(v);
    try @import("view/breakpoints.zig").load(v);
    try @import("view/run_debug.zig").loadWatches(v);
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    var buf: [max_file + 1]u8 = undefined; // a byte past: too big shows
    // One that's there but can't be read is kept from being replaced
    // by this run's tabs (`session_held`), until a folder's reads.
    v.session_held = false;
    const text = store.dir.readFile(store.io, name, &buf) catch |e| {
        if (e != error.FileNotFound) {
            log.warn("{s}: {t}; its session is left as it is, and this run's not kept", .{ name, e });
            v.session_held = true;
        }
        return false;
    };
    if (text.len > max_file) {
        log.warn("{s}: past {d} bytes; its session is left as it is, and this run's not kept", .{ name, max_file });
        v.session_held = true;
        return false;
    }
    const s = Session.parse(text);
    const Open = @import("files.zig").Files.Open;
    const groups = @import("view/groups.zig");
    // The untitled tab left in their place, untouched, goes.
    const blank = if (fs.list.items.len == 1 and fs.list.items[0].doc.isUntitled() and !fs.list.items[0].doc.modified()) fs.list.items[0] else null;
    var opened: [max_files]?*Open = @splat(null);
    for (s.items(), opened[0..s.len], 0..) |t, *o, i| o.* = if (t.backup) |b| r: {
        // Named again (a tab in two groups): the same file.
        for (s.items()[0..i], opened[0..i]) |e, x| if (e.backup) |eb| if (eb.n == b.n) break :r x;
        // Numbers past those named, read or not: none written over.
        v.backups.next_n = @max(v.backups.next_n, b.n +| 1);
        const back = try hot_exit.restore(v, t.path, b);
        if (back) |x| if (x.doc.modified()) hot_exit.adopt(v, x, b.n);
        break :r back;
    } else fs.open(t.path) catch null; // gone since: left out
    for (s.items(), opened[0..s.len]) |t, o| if (t.pinned) if (o) |x| {
        x.pinned = true;
    };
    if (s.explorer and !v.explorer.shown) try v.toggleExplorer();
    // Search in the side bar (#488), its fields as they were, not focused.
    if (s.search) {
        @import("view/places.zig").clearFor(v, .search);
        v.project.open = true;
    }
    if (s.sizes[0]) |x| v.explorer.fraction = x;
    v.dock.size = s.sizes[1] orelse std.math.nan(f32);
    v.dock.width = s.panel_width orelse std.math.nan(f32);
    if (s.panel) |p| dock.restore(v, p);
    v.secondary.shown = s.secondary != null;
    if (s.secondary) |x| v.secondary.width = x orelse std.math.nan(f32);
    // Each group's tabs; one whose files are all gone isn't made.
    var made: usize = 0;
    var active: ?usize = null;
    // A column's made group: one under a group not made starts a column.
    var column_made = false;
    for (0..s.groups) |gi| {
        const g: u8 = @intCast(gi);
        if (!s.below[g]) column_made = false;
        var shown: ?*Open = null;
        var any: ?*Open = null;
        var n: usize = 0;
        for (s.items(), opened[0..s.len]) |t, o| if (t.group == g) {
            defer n += 1;
            const it = o orelse continue;
            if (any == null) any = it;
            if (s.shown[g] == n) shown = it;
        };
        const first = shown orelse any orelse continue;
        if (made > 0) _ = try groups.add(v, v.groups.items.len -| 1, if (s.below[g] and column_made) .down else .right);
        column_made = true;
        for (s.items(), opened[0..s.len]) |t, o| if (t.group == g) if (o) |it| {
            if (std.mem.indexOfScalar(*Open, v.tabs.items, it) == null) try v.tabs.append(v.editor.gpa, it);
        };
        try v.showOpen(first);
        if (s.active == g) active = made;
        made += 1;
    }
    if (made == 0) return false;
    if (blank) |b| {
        groups.activate(v, 0);
        try v.closeTabNow(b);
    }
    groups.activate(v, active orelse 0);
    v.group_focus = true;
    return true;
}

const testing = std.testing;

test "session: written and read back; unknown lines, relative paths and a shown past the files left out" {
    const s = Session.parse("file /a/x.zig\nfile rel.zig\nwhat\nfile /a/y.zig\nshown 1\nexplorer\n");
    try testing.expectEqual(2, s.len);
    try testing.expectEqualStrings("/a/y.zig", s.items()[1].path);
    try testing.expectEqual(1, s.shown[0].?);
    try testing.expect(s.explorer);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nfile /a/y.zig\nshown 1\nexplorer\n", w.buffered());
    try testing.expectEqual(null, Session.parse("file /a\nshown 3\n").shown[0]);
}

test "session (#496): the secondary side bar open, with its width or none; a width not a fraction kept open, unset; absent: hidden" {
    const s = Session.parse("file /a/x.zig\nsecondary 0.2\n");
    try testing.expectEqual(@as(?f32, 0.2), s.secondary.?);
    var out: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nsecondary 0.2\n", w.buffered());
    try testing.expectEqual(@as(?f32, null), Session.parse("secondary -\n").secondary.?);
    try testing.expectEqual(@as(?f32, null), Session.parse("secondary 3\n").secondary.?);
    try testing.expectEqual(@as(??f32, null), Session.parse("file /a/x.zig\n").secondary);
    var o2: [64]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&o2);
    try Session.parse("secondary -\n").write(&w2);
    try testing.expectEqualStrings("secondary -\n", w2.buffered());
}

test "session (#495): the side panel's width kept on a line of its own; none, or not a fraction, unset; sizes stays two words" {
    const s = Session.parse("file /a/x.zig\nsizes 0.25 0.4\npanel_width 0.3\n");
    try testing.expectEqual(0.3, s.panel_width.?);
    try testing.expectEqual(0.4, s.sizes[1].?);
    var out: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nsizes 0.25 0.4\npanel_width 0.3\n", w.buffered());
    try testing.expectEqual(null, Session.parse("file /a/x.zig\n").panel_width);
    try testing.expectEqual(null, Session.parse("panel_width 1.5\n").panel_width);
    try testing.expectEqual(null, Session.parse("panel_width x\n").panel_width);
}

test "session (#266, #369): the side bar's and the dock's sizes kept; a size not a fraction left unset; an old line of five read" {
    const s = Session.parse("file /a/x.zig\nsizes 0.25 0.4\n");
    try testing.expectEqual(0.25, s.sizes[0].?);
    try testing.expectEqual(0.4, s.sizes[1].?);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nsizes 0.25 0.4\n", w.buffered());
    try testing.expectEqual(null, Session.parse("sizes - 0.3\n").sizes[0]);
    // Before one dock (#369): the side bar's, and the largest pane's.
    const old = Session.parse("sizes 0.25 - 0.3 0.4 0.2\n");
    try testing.expectEqual(0.25, old.sizes[0].?);
    try testing.expectEqual(0.4, old.sizes[1].?);
    try testing.expectEqual(0.3, Session.parse("sizes 0.1 - 0.3 -\n").sizes[1].?);
    for ([_][]const u8{ "sizes 2 nan\n", "sizes 0.5\n", "sizes 0.1 0.2 0.3\n", "sizes 0.1 0.2 0.3 0.4 0.5 0.6\n", "sizes x y\n" }) |t| {
        const bad = Session.parse(t);
        try testing.expectEqual(@as(?f32, null), bad.sizes[1]);
    }
    // None set: no line.
    w = .fixed(&buf);
    try Session.parse("file /a/x.zig\n").write(&w);
    try testing.expectEqualStrings("file /a/x.zig\n", w.buffered());
}

test "session (#369): the dock's tab kept by name; a plugin's by its id and index; anything else left out" {
    try testing.expectEqual(dock.Tab.output, Session.parse("panel output\n").panel.?.tab);
    try testing.expectEqual(dock.Tab.terminal, Session.parse("panel terminal\n").panel.?.tab);
    const pl = Session.parse("panel plugin pets 1\n").panel.?;
    try testing.expectEqual(dock.Tab.plugin, pl.tab);
    try testing.expectEqualStrings("pets", pl.plugin);
    try testing.expectEqual(1, pl.index);
    // #488: Search moved to the side bar; an old `panel search` is it.
    try testing.expect(Session.parse("panel search\n").search);
    try testing.expectEqual(null, Session.parse("panel search\n").panel);
    try testing.expect(Session.parse("search\n").search);
    var sb: [64]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&sb);
    try (Session{ .search = true }).write(&sw);
    try testing.expectEqualStrings("search\n", sw.buffered());
    for ([_][]const u8{ "panel plugin ../x 1\n", "panel plugin pets 99999999999\n", "panel plugin pets\n", "panel bogus\n", "panel \n", "panel plugin\n", "panel output x\n" }) |t|
        try testing.expectEqual(null, Session.parse(t).panel);
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ "panel output\n", "panel plugin pets 1\n", "panel debug_console\n" }) |t| {
        var w: std.Io.Writer = .fixed(&buf);
        try Session.parse(t).write(&w);
        try testing.expectEqualStrings(t, w.buffered());
    }
}

test "session: a folder's file name is its path's hash, never the path" {
    var buf: [64]u8 = undefined;
    const n = nameOf(&buf, "/home/me/code/app");
    try testing.expect(std.mem.startsWith(u8, n, "sessions/"));
    try testing.expect(std.mem.indexOf(u8, n, "code") == null);
    var buf2: [64]u8 = undefined;
    try testing.expect(!std.mem.eql(u8, n, nameOf(&buf2, "/home/me/code/other")));
}

test "session (#141): backups round trip; a backup line without its file, or malformed, left out" {
    const text = "file /a/x.zig\nbackup 0 12 1700000000123456789 42\nuntitled 1\nbackup 9 1 1 1\nfile /a/y.zig\nbackup x 1 1 1\nshown 1\n";
    const s = Session.parse(text);
    try testing.expectEqual(3, s.len);
    const b = s.items()[0].backup.?;
    try testing.expectEqual(0, b.n);
    try testing.expectEqual(12, b.disk.?.size);
    try testing.expectEqual(1700000000123456789, b.disk.?.mtime.nanoseconds);
    try testing.expectEqual(42, b.disk.?.inode);
    try testing.expectEqualStrings("", s.items()[1].path);
    try testing.expectEqual(1, s.items()[1].backup.?.n);
    try testing.expectEqual(null, s.items()[2].backup);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings("file /a/x.zig\nbackup 0 12 1700000000123456789 42\nuntitled 1\nfile /a/y.zig\nshown 1\n", w.buffered());
}

test "session (#188): editor groups round trip; an empty group, a shown past its group and an active past the groups left out" {
    const text = "file /a/x.zig\nshown 0\ngroup\nfile /a/y.zig\nfile /a/z.zig\nshown 1\nactive 1\n";
    const s = Session.parse(text);
    try testing.expectEqual(3, s.len);
    try testing.expectEqual(2, s.groups);
    try testing.expectEqual(1, s.items()[2].group);
    try testing.expectEqual(1, s.shown[1].?);
    try testing.expectEqual(1, s.active);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings(text, w.buffered());
    const odd = Session.parse("group\nfile /a\ngroup\ngroup\nfile /b\nshown 5\nactive 7\n");
    try testing.expectEqual(2, odd.groups);
    try testing.expectEqual(0, odd.items()[0].group);
    try testing.expectEqual(null, odd.shown[1]);
    try testing.expectEqual(0, odd.active);
}

test "session (#609): a group stacked under the one before round trips; one with no group before, or doubled, read as a plain group or not at all" {
    const text = "file /a/x.zig\ngroup\nfile /a/y.zig\ngroup below\nfile /a/z.zig\n";
    const s = Session.parse(text);
    try testing.expectEqual(3, s.groups);
    try testing.expect(!s.below[1] and s.below[2]);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try testing.expectEqualStrings(text, w.buffered());
    const odd = Session.parse("group below\nfile /a\ngroup below\ngroup below\nfile /b\ngroup below below\nfile /c\n");
    try testing.expectEqual(2, odd.groups);
    try testing.expect(!odd.below[0] and odd.below[1]);
    try testing.expectEqual(1, odd.items()[2].group);
}

test "session (#532): a pinned tab's line after its file, read back; one before any file ignored" {
    const s = Session.parse("pinned\nfile /a\nfile /b\npinned\n");
    try std.testing.expectEqual(2, s.len);
    try std.testing.expect(!s.tabs[0].pinned);
    try std.testing.expect(s.tabs[1].pinned);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try std.testing.expectEqualStrings("file /a\nfile /b\npinned\n", w.buffered());
}

test "session (#532 review): an untitled tab's pin written too" {
    var s: Session = .{};
    s.tabs[0] = .{ .path = "", .backup = .{ .n = 3 }, .pinned = true };
    s.len = 1;
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.write(&w);
    try std.testing.expectEqualStrings("untitled 3\npinned\n", w.buffered());
}
