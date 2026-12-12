// SPDX-License-Identifier: MIT

//! The explorer side bar (#120): the project's folders and files as a
//! tree, in zui's list with tree rows (WAI-ARIA's treeview: Up and Down
//! move, Right opens a folder, Left closes it, Enter opens a file).
//!
//! What it lists is what project search reads (`project/walk.zig`): ignore
//! rules applied, `.git` left out, hidden files listed. Each folder's
//! children are folders first, then files, by name, case aside (as VS
//! Code and Nautilus sort). Only open folders' children are rows.
// ponytail: the whole tree is walked when the bar is shown (48 ms on
// angular's 11,729 files), not each folder as it opens; nothing watches
// the disk, so hiding and showing it again is how it catches up. Empty
// folders aren't listed (the walk lists files).

const std = @import("std");
const zui = @import("zui");
const walk = @import("project/walk.zig");

const log = std.log.scoped(.swala);

/// A file or folder of the tree.
const Node = struct {
    name: []const u8,
    /// From the project's root, `/`-separated.
    path: []const u8,
    folder: bool,
    depth: u16,
    open: bool = false,
    /// Indexes of its children in `Explorer.nodes`, sorted.
    children: []const u32 = &.{},
};

pub const Explorer = struct {
    shown: bool = false,
    /// The bar's share of the window's width (zui's `split`).
    fraction: f32 = 0.22,
    /// The tree: node 0 is the root (the project's folder itself).
    nodes: std.ArrayList(Node) = .empty,
    arena: ?std.heap.ArenaAllocator = null,
    /// The rows shown, as node indexes, and the selected row.
    rows: std.ArrayList(u32) = .empty,
    selected: usize = 0,

    pub fn deinit(e: *Explorer, gpa: std.mem.Allocator) void {
        e.nodes.deinit(gpa);
        e.rows.deinit(gpa);
        if (e.arena) |*a| a.deinit();
        e.* = .{};
    }

    /// Shows or hides the bar; shown, the tree is read again from `root`.
    pub fn toggle(e: *Explorer, gpa: std.mem.Allocator, io: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        e.shown = !e.shown;
        if (e.shown) try e.load(gpa, io, root);
    }

    /// The tree of the files under `root`, every folder closed.
    fn load(e: *Explorer, gpa: std.mem.Allocator, io_: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        if (e.arena) |*a| _ = a.reset(.retain_capacity) else e.arena = .init(gpa);
        const a = e.arena.?.allocator();
        e.nodes.clearRetainingCapacity();
        e.selected = 0;
        try e.nodes.append(gpa, .{ .name = "", .path = "", .folder = true, .depth = 0, .open = true });
        const io = io_ orelse return e.flatten(gpa);
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
            log.warn("explorer: {s} not read: {t}", .{ root, err });
            return e.flatten(gpa);
        };
        defer dir.close(io);
        const paths = try walk.files(a, io, dir, .{ .hidden = true }, null);
        // Each folder's node by its path, then its children as found.
        var folders: std.StringHashMapUnmanaged(u32) = .empty;
        var kids: std.ArrayList(std.ArrayList(u32)) = .empty;
        try folders.put(a, "", 0);
        try kids.append(a, .empty);
        for (paths) |path| {
            var parent: u32 = 0;
            var start: usize = 0;
            var depth: u16 = 1;
            while (std.mem.indexOfScalarPos(u8, path, start, '/')) |slash| : (depth += 1) {
                const sub = path[0..slash];
                const got = try folders.getOrPut(a, sub);
                if (!got.found_existing) {
                    got.value_ptr.* = @intCast(e.nodes.items.len);
                    try e.nodes.append(gpa, .{ .name = path[start..slash], .path = sub, .folder = true, .depth = depth });
                    try kids.append(a, .empty);
                    try kids.items[parent].append(a, got.value_ptr.*);
                }
                parent = got.value_ptr.*;
                start = slash + 1;
            }
            const k: u32 = @intCast(e.nodes.items.len);
            try e.nodes.append(gpa, .{ .name = path[start..], .path = path, .folder = false, .depth = depth });
            try kids.append(a, .empty);
            try kids.items[parent].append(a, k);
        }
        for (kids.items, e.nodes.items) |*list, *n| {
            std.mem.sort(u32, list.items, e.nodes.items, before);
            n.children = list.items;
        }
        try e.flatten(gpa);
    }

    /// Folders before files, then by name, case aside.
    fn before(nodes: []const Node, a: u32, b: u32) bool {
        const x = nodes[a];
        const y = nodes[b];
        if (x.folder != y.folder) return x.folder;
        return switch (std.ascii.orderIgnoreCase(x.name, y.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, x.name, y.name) == .lt,
        };
    }

    /// The rows: the root's children, and every open folder's below it.
    fn flatten(e: *Explorer, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        e.rows.clearRetainingCapacity();
        try e.addRows(gpa, 0);
        if (e.selected >= e.rows.items.len) e.selected = e.rows.items.len -| 1;
    }

    fn addRows(e: *Explorer, gpa: std.mem.Allocator, n: u32) error{OutOfMemory}!void {
        for (e.nodes.items[n].children) |k| {
            try e.rows.append(gpa, k);
            if (e.nodes.items[k].open) try e.addRows(gpa, k);
        }
    }

    /// Opens or closes the folder at row `r`, the selection kept on it.
    fn setOpen(e: *Explorer, gpa: std.mem.Allocator, r: usize, open: bool) error{OutOfMemory}!void {
        const n = &e.nodes.items[e.rows.items[r]];
        if (!n.folder or n.open == open) return;
        n.open = open;
        e.selected = r;
        try e.flatten(gpa);
    }

    /// The bar in `rect`; the path (from the project's root) of a file
    /// chosen to open, if any, in `f.arena`.
    pub fn build(e: *Explorer, f: *zui.Ui.Frame, gpa: std.mem.Allocator, rect: zui.DrawList.Rect) !?[]const u8 {
        try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface } });
        var l = try zui.widgets.beginList(f, @src(), rect, e.rows.items.len, &e.selected, .{ .label = "Explorer", .tree = true });
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            const n = e.nodes.items[e.rows.items[row.index]];
            f.semantics.nodes.items[row.node].label = n.name;
            const depth = n.depth -| 1;
            const content = try row.disclosure(depth, if (!n.folder) .leaf else if (n.open) .open else .closed);
            const pad = @round(4 * f.scale);
            try zui.widgets.label(f, .{ .x = content.x + pad, .y = content.y, .w = @max(0, content.w - pad), .h = content.h }, n.name, .{});
        }
        const r = try l.end();
        var chosen: ?[]const u8 = null;
        if (r.toggle) |i| try e.setOpen(gpa, i, !e.nodes.items[e.rows.items[i]].open);
        if (r.expand) |i| try e.setOpen(gpa, i, true);
        if (r.collapse) |i| {
            const n = e.nodes.items[e.rows.items[i]];
            if (n.folder and n.open) try e.setOpen(gpa, i, false) else e.selectParent(i);
        }
        // A press on a row (not its arrow): a folder opens or closes, a
        // file opens; Enter the same.
        const picked = if (r.toggle != null) null else r.pressed orelse r.activated;
        if (picked) |i| if (i < e.rows.items.len) {
            const n = e.nodes.items[e.rows.items[i]];
            if (n.folder) try e.setOpen(gpa, i, !n.open) else chosen = try f.arena.dupe(u8, n.path);
        };
        return chosen;
    }

    fn selectParent(e: *Explorer, r: usize) void {
        const depth = e.nodes.items[e.rows.items[r]].depth;
        var k = r;
        while (k > 0) {
            k -= 1;
            if (e.nodes.items[e.rows.items[k]].depth < depth) {
                e.selected = k;
                return;
            }
        }
    }
};
