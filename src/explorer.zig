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

    /// The tree's list, for F6 (#140); `.none` until built.
    list_id: zui.Id = .none,
    /// Give the list the keys in its next build (Ctrl+Shift+E, #145).
    focus_list: bool = false,
    /// The file pressed last and when (frame clock): a second press on
    /// it soon after is a double click (#142).
    last_press: ?struct { node: usize, ms: i64 } = null,

    pub fn deinit(e: *Explorer, gpa: std.mem.Allocator) void {
        e.nodes.deinit(gpa);
        e.rows.deinit(gpa);
        if (e.arena) |*a| a.deinit();
        e.* = .{};
    }

    /// Shows or hides the bar; shown, the tree is read again from `root`.
    pub fn toggle(e: *Explorer, gpa: std.mem.Allocator, io: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        e.shown = !e.shown;
        if (!e.shown) return;
        errdefer e.shown = false;
        try e.load(gpa, io, root);
    }

    /// The tree of the files under `root`, every folder closed.
    fn load(e: *Explorer, gpa: std.mem.Allocator, io_: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        if (e.arena) |*a| _ = a.reset(.retain_capacity) else e.arena = .init(gpa);
        const a = e.arena.?.allocator();
        // The rows name nodes: gone with them, should the load fail.
        e.rows.clearRetainingCapacity();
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
        try e.setOpenNode(gpa, e.rows.items[r], open);
    }

    /// Opens or closes folder node `k`, if a row shows it; the
    /// selection on it.
    fn setOpenNode(e: *Explorer, gpa: std.mem.Allocator, k: u32, open: bool) error{OutOfMemory}!void {
        const r = e.rowOf(k) orelse return;
        const n = &e.nodes.items[k];
        if (!n.folder or n.open == open) return;
        n.open = open;
        e.selected = r; // its row stays: only rows below it change
        try e.flatten(gpa);
    }

    /// The row showing node `k`, if one does.
    fn rowOf(e: *const Explorer, k: u32) ?usize {
        return std.mem.indexOfScalar(u32, e.rows.items, k);
    }

    /// The node at row `i` of the rows as they were built.
    fn nodeAt(e: *const Explorer, i: ?usize) ?u32 {
        const r = i orelse return null;
        return if (r < e.rows.items.len) e.rows.items[r] else null;
    }

    /// The bar in `rect`; the path (from the project's root) of a file
    /// chosen to open, if any, in `f.arena`.
    /// A file chosen: `pin` when for good (Enter, a double click), else
    /// for the preview tab (#142).
    pub const Pick = struct { path: []const u8, pin: bool };

    pub fn build(e: *Explorer, f: *zui.Ui.Frame, gpa: std.mem.Allocator, rect: zui.DrawList.Rect) !?Pick {
        try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.surface } });
        var l = try zui.widgets.beginList(f, @src(), rect, e.rows.items.len, &e.selected, .{ .label = "Explorer", .tree = true });
        e.list_id = l.id;
        if (e.focus_list) {
            f.focus(l.id);
            e.focus_list = false;
        }
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            const n = e.nodes.items[e.rows.items[row.index]];
            f.semantics.nodes.items[row.node].label = n.name;
            const depth = n.depth -| 1;
            const content = try row.disclosure(depth, if (!n.folder) .leaf else if (n.open) .open else .closed);
            const pad = @round(4 * f.scale);
            // Its icon (#153), muted, then its name.
            const size = @round(16 * f.scale);
            var x = content.x + pad;
            if (content.w > size + 2 * pad) {
                try zui.widgets.icon(f, .{ .x = x, .y = content.y + @round((content.h - size) / 2), .w = size, .h = size }, @import("icons.zig").file(n.name, n.folder, n.open), .{ .color = f.theme.colors.text_muted });
                x += size + pad;
            }
            try zui.widgets.label(f, .{ .x = x, .y = content.y, .w = @max(0, content.x + content.w - x), .h = content.h }, n.name, .{});
        }
        const r = try l.end();
        // The result names rows as built; each becomes its node before
        // any of them changes the rows (an arrow click closing a folder
        // and Right in one frame: Right's row may be gone).
        const toggled = e.nodeAt(r.toggle);
        const expand = e.nodeAt(r.expand);
        const collapse = e.nodeAt(r.collapse);
        // A press on a row (not its arrow): a folder opens or closes, a
        // file opens; Enter the same.
        const picked = if (r.toggle != null) null else e.nodeAt(r.pressed orelse r.activated);
        var chosen: ?Pick = null;
        if (toggled) |k| try e.setOpenNode(gpa, k, !e.nodes.items[k].open);
        if (expand) |k| try e.setOpenNode(gpa, k, true);
        if (collapse) |k| {
            const n = e.nodes.items[k];
            if (n.folder and n.open) try e.setOpenNode(gpa, k, false) else if (e.rowOf(k)) |row| e.selectParent(row);
        }
        if (picked) |k| {
            const n = e.nodes.items[k];
            if (n.folder) try e.setOpenNode(gpa, k, !n.open) else {
                const double = r.pressed != null and if (e.last_press) |lp| lp.node == k and f.time_ms - lp.ms <= f.system.double_click_ms orelse 400 else false;
                e.last_press = if (r.pressed != null and !double) .{ .node = k, .ms = f.time_ms } else null;
                chosen = .{ .path = try f.arena.dupe(u8, n.path), .pin = r.pressed == null or double };
            }
        }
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

test "a reload that runs out of memory leaves no rows naming nodes that are gone, and the bar hidden" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "a/b");
    for ([_][]const u8{ "a/x.txt", "a/b/y.txt", "z.txt" }) |name| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "" });
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var fa: std.testing.FailingAllocator = .init(gpa, .{});
    var e: Explorer = .{};
    defer e.deinit(fa.allocator());
    try e.toggle(fa.allocator(), std.testing.io, root);
    try e.setOpen(fa.allocator(), 0, true); // a/ open: more rows than the root alone
    try std.testing.expect(e.rows.items.len > 2);
    e.shown = false;
    // More files than the last tree held: the reload must allocate.
    for (0..64) |k| {
        var name_buf: [16]u8 = undefined;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name_buf, "n{d}.txt", .{k}), .data = "" });
    }
    fa.fail_index = fa.alloc_index;
    fa.resize_fail_index = 0;
    try std.testing.expectError(error.OutOfMemory, e.toggle(fa.allocator(), std.testing.io, root));
    try std.testing.expect(!e.shown);
    for (e.rows.items) |k| try std.testing.expect(k < e.nodes.items.len);
}
