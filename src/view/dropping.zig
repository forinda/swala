// SPDX-License-Identifier: MIT

//! Drag and drop (#542), through zui's drags (`Frame.dragSource`,
//! `Frame.dropTarget`; drops from other apps as `text/uri-list`, read by
//! `zui.drag.uris`; drags out handed to the platform when they leave the
//! window, as RFC 2483 URI lists of `file://` URIs).
//!
//! - Files dropped on an editor group's text or tabs open there, the last
//!   shown; a folder dropped alone opens as the project (Save Changes?
//!   first).
//! - On an explorer folder (a file's row: its folder; below the rows: the
//!   root): from another app, copied in; an explorer row, moved (Ctrl
//!   copies), as Cut and Paste do (#531): open tabs follow, a name taken
//!   asks.
//! - On the terminal: the paths typed, each quoted for the shell.
//! - On the composer's box: an `@` mention for each inside the folder.
//! - An explorer row dragged out of the window goes as its file, copy
//!   only: never `move`, which would have the other app ask swala to
//!   delete it.
//!
//! A drop is untrusted: only `file://` URIs on this host, decoded, made
//! absolute (`..` resolved), no control characters, at most
//! `max_dropped`; the rest left out and said. A copy in refuses a folder
//! holding where it'd go, and pipes and devices. Nothing dropped is run:
//! a path typed into the terminal never has a control character.
// ponytail: one row drags (the explorer selects one); no picture under
// the pointer; a tab doesn't drag out (zui's strip drags its tabs to
// reorder them).

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const file_menu = @import("file_menu.zig");
const groups = @import("groups.zig");

/// Most paths one drop takes.
pub const max_dropped = 64;

/// What files travel as.
pub const kind = "text/uri-list";
const kinds = [_][]const u8{kind};

/// The view's part.
pub const State = struct {
    /// The explorer row being dragged, from the folder's root.
    from: ?[]u8 = null,
    /// Whether `open` came from the explorer (a folder of it opens
    /// nothing) rather than another app.
    inside: bool = false,
    /// A drop on an editor group, opened in the next frame (the group
    /// made active first): the group and the paths.
    group: usize = 0,
    open: std.ArrayList([]u8) = .empty,
    left_out: usize = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.from) |x| gpa.free(x);
        s.from = null;
        s.clearOpen(gpa);
        s.open.deinit(gpa);
    }

    fn clearOpen(s: *State, gpa: std.mem.Allocator) void {
        for (s.open.items) |p| gpa.free(p);
        s.open.clearRetainingCapacity();
        s.left_out = 0;
        s.inside = false;
    }
};

/// A drop's paths.
pub const Paths = struct { list: []const []const u8, left_out: usize };

/// Whether `p` holds a control character (C0 or DEL): a name a terminal
/// would act on (a line erased, a line sent, bracketed paste ended).
pub fn hasControl(p: []const u8) bool {
    for (p) |c| if (c < 0x20 or c == 0x7f) return true;
    return false;
}

/// The local paths of a dropped `text/uri-list` (untrusted): `file://`
/// on this host, absolute, resolved, without control characters; at
/// most `max_dropped`.
/// Comments aren't counted; anything else left out is.
pub fn pathsOf(arena: std.mem.Allocator, data: []const u8) !Paths {
    var list: std.ArrayList([]const u8) = .empty;
    var left: usize = 0;
    var it = zui.drag.uris(data);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next(&buf)) |u| {
        const p = u.path orelse {
            left += 1;
            continue;
        };
        if (!std.fs.path.isAbsolute(p) or hasControl(p) or list.items.len == max_dropped) {
            left += 1;
            continue;
        }
        try list.append(arena, try std.fs.path.resolve(arena, &.{p}));
    }
    return .{ .list = list.items, .left_out = left };
}

/// `paths` as shell words: each in single quotes (a `'` as `'\''`, a
/// `\` as `'\\'`, so fish reads them as POSIX shells do),
/// with a space after, as VS Code types a drop on its terminal. A path
/// with a control character is left out (`hasControl`): quoting doesn't
/// stop the terminal acting on it.
pub fn shellWords(gpa: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths) |p| {
        if (hasControl(p)) continue;
        try out.append(gpa, '\'');
        // A quote and a backslash each outside the quotes: fish reads `\'`
        // inside single quotes as a quote, POSIX shells as two bytes.
        for (p) |c| switch (c) {
            '\'' => try out.appendSlice(gpa, "'\\''"),
            '\\' => try out.appendSlice(gpa, "'\\\\'"),
            else => try out.append(gpa, c),
        };
        try out.appendSlice(gpa, "' ");
    }
    return out.toOwnedSlice(gpa);
}

/// What a drop left out, said.
fn sayLeftOut(v: *View, n: usize) void {
    if (n > 0) v.say(.info, "{d} dropped item{s} left out: only files on this computer are taken, without control characters in their names.", .{ n, if (n == 1) "" else "s" });
}

/// A target's outline and tint, where a drop would land.
fn highlight(f: *zui.Ui.Frame, r: zui.DrawList.Rect) !void {
    const c = f.theme.colors.accent;
    const w = @max(1, @round(2 * f.scale));
    try f.draw(.{ .rect = .{ .bounds = r, .color = c.fade(0.12) } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y, .w = r.w, .h = w }, .color = c } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y + r.h - w, .w = r.w, .h = w }, .color = c } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x, .y = r.y, .w = w, .h = r.h }, .color = c } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x + r.w - w, .y = r.y, .w = w, .h = r.h }, .color = c } });
}

/// The absolute path of `rel`, a path from the folder's root.
fn absOf(v: *View, arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const root = file_menu.realRootOf(v) orelse v.project.root;
    return if (rel.len == 0) arena.dupe(u8, root) else std.fmt.allocPrint(arena, "{s}/{s}", .{ root, rel });
}

/// What a drop carries: the explorer row dragged, else the drop's URIs.
fn dropped(v: *View, arena: std.mem.Allocator, d: zui.drag.Drop) !Paths {
    if (v.drop.from) |rel| {
        const one = try arena.alloc([]const u8, 1);
        one[0] = try absOf(v, arena, rel);
        return .{ .list = one, .left_out = 0 };
    }
    return pathsOf(arena, d.payload.data);
}

/// The explorer over `rect`: its selected row a drag source, its folders
/// drop targets.
pub fn explorer(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
    const e = &v.explorer;
    const gpa = v.editor.gpa;
    if (e.list_id == .none) return;
    // The row pressed drags (a press below the rows doesn't).
    var held = f.interaction(e.list_id);
    if (held.pressed and e.rowAtY(held.pressed_at.y) == null) held.pressed = false;
    if (e.selectedPath()) |rel| if (rel.len > 0) {
        const uris = try zui.drag.fileUris(f.arena, &.{try absOf(v, f.arena, rel)});
        if (try f.dragSource(e.list_id, held, .{ .kind = kind, .data = uris, .actions = .{ .copy = true } })) {
            if (v.drop.from == null) v.drop.from = try gpa.dupe(u8, rel);
        }
    };
    const d = f.dropTarget(rect, &kinds) orelse return;
    // The folder it lands in: a folder row's, a file row's folder, else
    // the root.
    const row = e.rowAtY(d.at.y);
    var into: []const u8 = "";
    if (row) |k| {
        const n = e.nodes.items[e.rows.items[k]];
        into = if (n.folder) n.path else @import("../file_ops.zig").parentOf(n.path);
    }
    var shown = rect;
    if (into.len > 0) for (e.rows.items, 0..) |k, i| if (std.mem.eql(u8, e.nodes.items[k].path, into)) {
        if (i >= e.first_row and e.row_h > 0) shown = .{ .x = rect.x, .y = e.first_y + @as(f32, @floatFromInt(i - e.first_row)) * e.row_h, .w = rect.w, .h = e.row_h };
        break;
    };
    try highlight(f, shown);
    if (!d.dropped) return;
    f.redrawIn(0);
    if (v.drop.from) |from| {
        // A row onto its own folder, or a folder onto itself: nothing.
        if (std.mem.eql(u8, from, into)) return;
        if (std.mem.eql(u8, @import("../file_ops.zig").parentOf(from), into) and !v.ctrl_down) return;
        _ = try file_menu.paste(v, from, !v.ctrl_down, into, .refuse);
        return;
    }
    const got = try pathsOf(f.arena, d.payload.data);
    sayLeftOut(v, got.left_out);
    if (got.list.len > 0) try file_menu.copyIn(v, got.list, into);
}

/// The editor groups (`cols`), the terminal and the composer's box as
/// drop targets, after they're drawn (the highlight over them).
pub fn targets(v: *View, f: *zui.Ui.Frame, cols: []const zui.DrawList.Rect) !void {
    const gpa = v.editor.gpa;
    for (cols, 0..) |col, k| {
        const d = f.dropTarget(col, &kinds) orelse continue;
        try highlight(f, col);
        if (!d.dropped) continue;
        const got = try dropped(v, f.arena, d);
        v.drop.clearOpen(gpa);
        for (got.list) |p| try v.drop.open.append(gpa, try gpa.dupe(u8, p));
        v.drop.left_out = got.left_out;
        v.drop.inside = v.drop.from != null;
        v.drop.group = k;
        f.redrawIn(0);
    }
    const t = &v.terminals;
    if (t.grid_serial == f.serial and t.grid_rect.w > 0) if (f.dropTarget(t.grid_rect, &kinds)) |d| {
        try highlight(f, t.grid_rect);
        if (d.dropped) {
            const got = try dropped(v, f.arena, d);
            var bad: usize = 0;
            for (got.list) |p| bad += @intFromBool(hasControl(p));
            sayLeftOut(v, got.left_out + bad);
            const words = try shellWords(gpa, got.list);
            defer gpa.free(words);
            t.paste(words);
            f.redrawIn(0);
        }
    };
    if (v.composer_shown) if (v.composer) |cm| if (cm.box_serial == f.serial) if (f.dropTarget(cm.box_rect, &kinds)) |d| {
        try highlight(f, cm.box_rect);
        if (d.dropped) {
            const got = try dropped(v, f.arena, d);
            sayLeftOut(v, got.left_out);
            var outside: usize = 0;
            for (got.list) |p| {
                const rel = file_menu.relOf(v, p) orelse {
                    outside += 1;
                    continue;
                };
                try @import("composer.zig").mentionPath(v, rel);
            }
            if (outside > 0) v.say(.info, "{d} dropped item{s} outside the folder open: not mentioned.", .{ outside, if (outside == 1) "" else "s" });
            f.redrawIn(0);
        }
    };
}

/// A drop on an editor group, done in the next frame: the group made
/// active, its files opened (the last shown), a folder alone opened as
/// the project.
pub fn pending(v: *View, f: *zui.Ui.Frame) !void {
    // A drag over (dropped last frame, gone out, cancelled): the row
    // forgotten. Not in the drop's own frame: `dragged` is null there.
    if (f.dragged() == null) if (v.drop.from) |x| {
        v.editor.gpa.free(x);
        v.drop.from = null;
    };
    const gpa = v.editor.gpa;
    if (v.drop.open.items.len == 0) {
        sayLeftOut(v, v.drop.left_out);
        v.drop.left_out = 0;
        return;
    }
    defer v.drop.clearOpen(gpa);
    sayLeftOut(v, v.drop.left_out);
    const fs = v.files orelse return;
    if (v.drop.group != v.group) groups.focus(v, v.drop.group);
    const isDir = struct {
        fn of(io: std.Io, p: []const u8) bool {
            const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch return false;
            return st.kind == .directory;
        }
    }.of;
    const paths = v.drop.open.items;
    // An explorer folder dropped on the text opens nothing (as VS Code);
    // one from another app, alone, opens as the folder.
    if (paths.len == 1 and isDir(fs.io, paths[0])) {
        if (!v.drop.inside) try v.switchFolder(f, paths[0]);
        return;
    }
    var folders: usize = 0;
    for (paths) |p| {
        if (isDir(fs.io, p)) {
            folders += @intFromBool(!v.drop.inside);
            continue;
        }
        _ = try v.openFile(p);
    }
    if (folders > 0) v.say(.info, "{d} folder{s} dropped with files left out: drop a folder alone to open it.", .{ folders, if (folders == 1) "" else "s" });
}
