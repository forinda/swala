// SPDX-License-Identifier: MIT

//! The explorer side bar (#120): the project's folders and files as a
//! tree, in zui's list with tree rows (WAI-ARIA's treeview: Up and Down
//! move, Right opens a folder, Left closes it, Enter opens a file).
//!
//! What it lists is what project search reads (`project/walk.zig`): ignore
//! rules applied, `.git` left out, hidden files listed. Each folder's
//! children are folders first, then files, by name, case aside (as VS
//! Code and Nautilus sort). Only open folders' children are rows. As
//! VS Code and Zed (#147): a chain of single folders is one row (`a/b/c`),
//! the file shown is revealed (its folders opened, its row selected), and
//! letters typed in the tree select the next row starting with them.
// ponytail: the whole tree is walked on the frame (about 160 ms on
// angular's 11,729 files), not each folder as it opens, nor on a thread
// (#626); nothing watches the disk: the tree is read again when the
// window gets the focus back and after Save As (`refresh`), then only
// when it's shown, the bar shown again keeping it otherwise (#607).

const std = @import("std");
const zui = @import("zui");
const walk = @import("project/walk.zig");

const log = std.log.scoped(.swala);

const naming_src = namingSrc();
fn namingSrc() std.builtin.SourceLocation {
    return @src();
}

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

/// A row's indent, and where its label starts in its node's path.
const RowInfo = struct { depth: u16, from: u32 };

/// How long apart typed letters still add up (GTK's type-ahead).
const type_ms = 1000;

pub const Explorer = struct {
    shown: bool = false,
    /// The tree may be out of date (#607): a refresh came while hidden.
    /// Shown again, it's read only then, or for another folder.
    stale: bool = true,
    /// The folder the tree was read from, by its hash.
    read_from: u64 = 0,
    /// The bar's share of the window's width (zui's `split`).
    fraction: f32 = 0.22,
    /// The tree: node 0 is the root (the project's folder itself).
    nodes: std.ArrayList(Node) = .empty,
    arena: ?std.heap.ArenaAllocator = null,
    /// The rows shown, as node indexes, and the selected row.
    rows: std.ArrayList(u32) = .empty,
    selected: usize = 0,

    /// Per row: its indent and where its label starts in its path (a
    /// compact chain's row shows the chain, #147).
    row_info: std.ArrayList(RowInfo) = .empty,
    /// Type to find (#147): the letters typed lately, and when.
    typed: [64]u8 = undefined,
    typed_len: usize = 0,
    typed_at: i64 = std.math.minInt(i64) / 2,
    /// The file last revealed (from the project's root), kept to reveal
    /// only when the file shown changes.
    revealed: std.ArrayList(u8) = .empty,

    /// The tree's list, for F6 (#140); `.none` until built.
    list_id: zui.Id = .none,
    /// Give the list the keys in its next build (Ctrl+Shift+E, #145).
    focus_list: bool = false,
    /// The file pressed last and when (frame clock): a second press on
    /// it soon after is a double click (#142).
    last_press: ?struct { node: usize, ms: i64 } = null,
    naming: ?Naming = null,
    /// Rename's field submitted (#531): the path and the new name, for
    /// the view to do (`file_menu.renamed`), the field left open until
    /// it's done or refused (`Naming.why`).
    rename_wanted: ?struct { from: []const u8, name: []const u8, left: bool = false } = null,
    /// Whether the tree had the keys when last built (#531: a command
    /// acts on its selected row then).
    has_keys: bool = false,
    /// The rows as last built: the first one drawn, its top, the rows'
    /// height and where they end, for a press's row (`rowAtY`).
    first_row: usize = 0,
    first_y: f32 = 0,
    row_h: f32 = 0,
    rows_end: f32 = 0,
    /// The last press below the rows, for a double click there.
    last_empty_ms: i64 = std.math.minInt(i64) / 2,
    label_buf: [256]u8 = undefined,

    pub fn deinit(e: *Explorer, gpa: std.mem.Allocator) void {
        e.cancelNew(gpa);
        e.nodes.deinit(gpa);
        e.rows.deinit(gpa);
        e.row_info.deinit(gpa);
        e.revealed.deinit(gpa);
        if (e.arena) |*a| a.deinit();
        e.* = .{};
    }

    /// Shows or hides the bar; shown, the tree read from `root` when it
    /// may be out of date (#607: a big folder's walk was each show's
    /// cost), else kept as it was.
    pub fn toggle(e: *Explorer, gpa: std.mem.Allocator, io: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        e.shown = !e.shown;
        e.revealed.clearRetainingCapacity(); // shown again: the file shown revealed
        if (!e.shown or root.len == 0) return; // no folder: nothing to read
        const same = e.read_from == std.hash.Wyhash.hash(0, root) and e.nodes.items.len > 0;
        if (same and !e.stale) return;
        errdefer e.shown = false;
        // The same folder's: read again with its open folders kept.
        if (same) return e.refresh(gpa, io, root);
        try e.load(gpa, io, root);
    }

    /// The tree of the files under `root`, every folder closed.
    fn load(e: *Explorer, gpa: std.mem.Allocator, io_: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        e.stale = true; // until it's read whole
        try e.loadFrom(gpa, io_, root);
        e.stale = false;
        e.read_from = std.hash.Wyhash.hash(0, root);
    }

    fn loadFrom(e: *Explorer, gpa: std.mem.Allocator, io_: ?std.Io, root: []const u8) error{OutOfMemory}!void {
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
        const paths = try walk.files(a, io, dir, .{ .hidden = true, .folders = true }, null);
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
            // A folder listed alone (empty, #355): its node made above.
            if (start == path.len) continue;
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
        e.row_info.clearRetainingCapacity();
        e.addRows(gpa, 0, 0) catch |err| {
            e.rows.clearRetainingCapacity();
            e.row_info.clearRetainingCapacity();
            return err;
        };
        if (e.selected >= e.rows.items.len) e.selected = e.rows.items.len -| 1;
    }

    /// Folder `n`'s children as rows at `depth`, a chain of single
    /// folders as one row (VS Code's compact folders, #147), the
    /// deepest's children below it.
    fn addRows(e: *Explorer, gpa: std.mem.Allocator, n: u32, depth: u16) error{OutOfMemory}!void {
        const parent = e.nodes.items[n].path;
        const from: u32 = if (parent.len == 0) 0 else @intCast(parent.len + 1);
        for (e.nodes.items[n].children) |child| {
            var k = child;
            while (true) {
                const node = e.nodes.items[k];
                if (!node.folder or node.children.len != 1 or !e.nodes.items[node.children[0]].folder) break;
                k = node.children[0];
            }
            try e.rows.ensureUnusedCapacity(gpa, 1);
            try e.row_info.ensureUnusedCapacity(gpa, 1);
            e.rows.appendAssumeCapacity(k);
            e.row_info.appendAssumeCapacity(.{ .depth = depth, .from = from });
            if (e.nodes.items[k].open) try e.addRows(gpa, k, depth + 1);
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

    /// Rows' git marks (#519): Source Control's status, by path from the
    /// folder open, and the colors its letters are drawn in.
    pub const Git = struct {
        marks: *const std.StringHashMapUnmanaged(u8),
        colors: @import("diff_colors.zig").Colors,
    };

    pub fn build(e: *Explorer, f: *zui.Ui.Frame, gpa: std.mem.Allocator, rect_in: zui.DrawList.Rect, io: ?std.Io, root: []const u8, git: ?Git) !?Pick {
        try f.draw(.{ .rect = .{ .bounds = rect_in, .color = f.theme.colors.surface } });
        var rect = rect_in;
        var made: ?Pick = null;
        // New File / New Folder's field above the tree (#355).
        // ponytail: above the tree, not a row in it at its folder.
        if (e.naming != null) {
            const used = try e.buildNaming(f, gpa, rect, io, root, &made);
            rect.y += used;
            rect.h = @max(0, rect.h - used);
        }
        // Letters typed in the tree: type to find (#147).
        if (e.list_id != .none) for (f.events, 0..) |ev, i| {
            if (ev == .text and f.targets[i] == e.list_id) e.typeAhead(ev.text.slice(), f.time_ms);
        };
        var l = try zui.widgets.beginList(f, @src(), rect, e.rows.items.len, &e.selected, .{ .label = "Explorer", .tree = true });
        e.list_id = l.id;
        e.has_keys = if (f.input) |in| in.focused == l.id else false;
        e.row_h = 0;
        if (e.focus_list) {
            f.focus(l.id);
            e.focus_list = false;
        }
        var rows_end = rect.y;
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            rows_end = @max(rows_end, row.rect.y + row.rect.h);
            if (e.row_h == 0) {
                e.first_row = row.index;
                e.first_y = row.rect.y;
                e.row_h = row.rect.h;
            }
            const n = e.nodes.items[e.rows.items[row.index]];
            const name = e.labelOf(row.index);
            f.semantics.nodes.items[row.node].label = name;
            const depth = e.depthOf(row.index);
            const content = try row.disclosure(depth, if (!n.folder) .leaf else if (n.open) .open else .closed);
            const pad = @round(4 * f.scale);
            // Its icon (#153), muted, then its name.
            const size = @round(16 * f.scale);
            var x = content.x + pad;
            if (content.w > size + 2 * pad) {
                // Colored by what it is (#356); a plugin's icon set's
                // icons and the unknown muted.
                const icons = @import("icons.zig");
                const from_set = if (icons.set) |st| st.iconAt(.{ .name = n.name, .path = n.path, .folder = n.folder, .open = n.open, .light = icons.light }) != null else false;
                const color = if (from_set) f.theme.colors.text_muted else icons.colorOf(f.theme, icons.kindOf(n.name, n.folder));
                try zui.widgets.icon(f, .{ .x = x, .y = content.y + @round((content.h - size) / 2), .w = size, .h = size }, icons.fileAt(n.name, n.path, n.folder, n.open), .{ .color = color });
                x += size + pad;
            }
            // Its git status (#519): the name in the letter's color, a
            // file's letter at the row's end, said in its description.
            const scm = @import("scm_panel.zig");
            const mark: ?u8 = if (git) |g| g.marks.get(n.path) else null;
            const color: ?zui.Color = if (mark) |m| scm.letterColor(f.theme, git.?.colors, m) else null;
            var end = content.x + content.w;
            if (mark) |m| {
                f.semantics.nodes.items[row.node].description = if (!n.folder) scm.codeWord(m) else if (m == 'C') "Contains conflicts" else "Contains changes";
                const letter_w = @round(18 * f.scale);
                if (!n.folder and end - x > 2 * letter_w) {
                    end -= letter_w;
                    try zui.widgets.label(f, .{ .x = end, .y = content.y, .w = letter_w, .h = content.h }, (&m)[0..1], .{ .color = color, .@"align" = .center });
                }
            }
            try zui.widgets.label(f, .{ .x = x, .y = content.y, .w = @max(0, end - x), .h = content.h }, name, .{ .color = color });
        }
        const r = try l.end();
        e.rows_end = rows_end;
        // A double click below the rows: New File at the root (#355).
        for (f.events) |ev| if (ev == .pointer_button and ev.pointer_button.pressed and ev.pointer_button.button == .left) {
            const b = ev.pointer_button;
            if (b.x < rect.x or b.x >= rect.x + rect.w or b.y < rows_end or b.y >= rect.y + rect.h) continue;
            if (f.time_ms - e.last_empty_ms <= (f.system.double_click_ms orelse 400)) {
                e.last_empty_ms = std.math.minInt(i64) / 2;
                try e.startNewIn(gpa, .file, "");
            } else e.last_empty_ms = f.time_ms;
        };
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
        return made orelse chosen;
    }

    /// The name field: Enter makes it (a file then opens, in `made`),
    /// Escape closes; why it can't be made said under it. Its height.
    fn buildNaming(e: *Explorer, f: *zui.Ui.Frame, gpa: std.mem.Allocator, rect: zui.DrawList.Rect, io: ?std.Io, root: []const u8, made: *?Pick) !f32 {
        const ws = zui.widgets;
        const n = &e.naming.?;
        const s = f.scale;
        const pad = @round(8 * s);
        const label = n.label(&e.label_buf);
        const opts: ws.FieldOptions = .{ .hint = if (n.renaming) "Enter renames it, Escape cancels." else "Enter makes it, Escape cancels. Slashes make folders.", .@"error" = n.why };
        const w = @max(0, rect.w - 2 * pad);
        const fc = try ws.fieldContent(f, label, try ws.fixedContent(f, w, ws.controlHeight(f)), opts);
        const h = @ceil(fc.height(fc.ctx, w));
        const fr = try ws.beginField(f, @src(), .{ .x = rect.x + pad, .y = rect.y + pad, .w = w, .h = h }, label, opts);
        const field_id = f.id(naming_src, 0);
        if (n.focus) {
            f.focus(field_id);
            n.focus = false;
        }
        var escape = false;
        for (f.events, 0..) |ev, i| if (ev == .key and ev.key.pressed and ev.key.sym == .escape and f.targets[i] == field_id) {
            escape = true;
        };
        const res = try ws.textInput(f, naming_src, fr.control, gpa, &n.text, .{});
        try fr.end();
        if (res.changed) n.why = null;
        // The focus gone elsewhere (#501, as VS Code): empty cancels, a
        // name is taken as Enter takes it; a refusal keeps the field.
        const has = if (f.input) |in| in.focused == field_id else false;
        const left = n.held and !has and !n.focus and !escape;
        n.held = has;
        const empty = std.mem.trim(u8, n.text.items, " \t").len == 0;
        if (left and empty) {
            e.cancelNew(gpa);
            return h + 2 * pad;
        }
        const submitted = res.submitted or (left and n.why == null);
        if (escape) {
            e.cancelNew(gpa);
            e.focus_list = true;
        } else if (submitted and n.renaming) {
            n.why = @import("file_ops.zig").refusal(n.text.items);
            if (n.why == null) e.rename_wanted = .{ .from = n.parent.items, .name = n.text.items, .left = left };
        } else if (submitted) {
            n.why = refusal(n.text.items);
            if (n.why == null) if (io) |io_| {
                const kind = n.kind;
                if (make(gpa, io_, root, n.parent.items, n.text.items, kind)) |path| {
                    defer gpa.free(path);
                    e.cancelNew(gpa);
                    try e.refresh(gpa, io_, root);
                    try e.revealPath(gpa, path);
                    if (kind == .file) made.* = .{ .path = try f.arena.dupe(u8, path), .pin = true } else if (!left) {
                        e.focus_list = true;
                    }
                } else |err| n.why = switch (err) {
                    error.Exists => "Something by that name is there already.",
                    error.Link => "A folder on the way is a link: make it where the link points.",
                    error.OutOfMemory => return error.OutOfMemory,
                    else => "It couldn't be made there.",
                };
            };
        }
        return h + 2 * pad;
    }

    /// Row `r`'s label: its name, or a compact chain's names (`a/b/c`).
    pub fn labelOf(e: *const Explorer, r: usize) []const u8 {
        return e.nodes.items[e.rows.items[r]].path[e.row_info.items[r].from..];
    }

    /// Row `r`'s indent: how many rows above hold it.
    pub fn depthOf(e: *const Explorer, r: usize) u16 {
        return e.row_info.items[r].depth;
    }

    /// The file `file` shown (from the project's root, or absolute: the
    /// tree's file it ends with, the longest): its folders opened and its
    /// row selected. Not in the tree: nothing changes.
    pub fn reveal(e: *Explorer, gpa: std.mem.Allocator, file: []const u8) error{OutOfMemory}!void {
        var found: ?usize = null;
        for (e.nodes.items, 0..) |n, i| {
            if (n.folder or n.path.len == 0) continue;
            const same = std.mem.eql(u8, n.path, file) or (std.mem.endsWith(u8, file, n.path) and file.len > n.path.len and file[file.len - n.path.len - 1] == '/');
            if (same and (found == null or n.path.len > e.nodes.items[found.?].path.len)) found = i;
        }
        const k = found orelse return;
        const path = e.nodes.items[k].path;
        for (e.nodes.items) |*n| {
            if (n.folder and n.path.len > 0 and n.path.len < path.len and path[n.path.len] == '/' and std.mem.startsWith(u8, path, n.path)) n.open = true;
        }
        try e.flatten(gpa);
        if (e.rowOf(@intCast(k))) |row| e.selected = row;
    }

    /// Text typed while the tree has the keys: GTK's and VS Code's type
    /// to find. Letters typed within `type_ms` of each other add up; the
    /// next row (this one, while a search goes on) starting with them,
    /// case aside, is selected, wrapping round.
    pub fn typeAhead(e: *Explorer, text: []const u8, now_ms: i64) void {
        if (now_ms - e.typed_at > type_ms) e.typed_len = 0;
        e.typed_at = now_ms;
        const fresh = e.typed_len == 0;
        for (text) |c| if (e.typed_len < e.typed.len) {
            e.typed[e.typed_len] = std.ascii.toLower(c);
            e.typed_len += 1;
        };
        const want = e.typed[0..e.typed_len];
        const count = e.rows.items.len;
        if (count == 0 or want.len == 0) return;
        const start = if (fresh) e.selected + 1 else e.selected;
        for (0..count) |i| {
            const row = (start + i) % count;
            if (std.ascii.startsWithIgnoreCase(e.labelOf(row), want)) {
                e.selected = row;
                return;
            }
        }
    }

    /// Reads the tree again from `root` (#147: files made or removed
    /// since), its open folders and selected row kept where they still
    /// are.
    pub fn refresh(e: *Explorer, gpa: std.mem.Allocator, io: ?std.Io, root: []const u8) error{OutOfMemory}!void {
        if (!e.shown) {
            e.stale = true; // read when shown next
            return;
        }
        var keep: std.heap.ArenaAllocator = .init(gpa);
        defer keep.deinit();
        const a = keep.allocator();
        var open: std.ArrayList([]const u8) = .empty;
        for (e.nodes.items) |n| if (n.folder and n.open and n.path.len > 0) try open.append(a, try a.dupe(u8, n.path));
        const selected: ?[]const u8 = if (e.nodeAt(e.selected)) |k| try a.dupe(u8, e.nodes.items[k].path) else null;
        try e.load(gpa, io, root);
        for (e.nodes.items) |*n| for (open.items) |p| {
            if (n.folder and std.mem.eql(u8, n.path, p)) n.open = true;
        };
        try e.flatten(gpa);
        if (selected) |p| for (e.rows.items, 0..) |k, row| {
            if (std.mem.eql(u8, e.nodes.items[k].path, p)) e.selected = row;
        };
    }

    /// What New File and New Folder make (#355).
    pub const Kind = enum { file, folder };

    /// New File's or New Folder's name being typed: where it goes (a
    /// folder's path from the root, "" the root), what's typed, and why
    /// it was refused, said under the field.
    pub const Naming = struct {
        kind: Kind,
        parent: std.ArrayList(u8) = .empty,
        text: std.ArrayList(u8) = .empty,
        why: ?[]const u8 = null,
        /// The field takes the keys in its first frame.
        focus: bool = true,
        /// It had the keys last frame: losing them ends it (#501).
        held: bool = false,
        /// Rename (#531): `parent` is the path renamed, `text` its new
        /// name.
        renaming: bool = false,

        fn deinit(n: *Naming, gpa: std.mem.Allocator) void {
            n.parent.deinit(gpa);
            n.text.deinit(gpa);
        }

        /// The field's label: "New file in src", in `buf`.
        pub fn label(n: *const Naming, buf: []u8) []const u8 {
            if (n.renaming) return std.fmt.bufPrint(buf, "Rename {s}", .{n.parent.items}) catch "Rename";
            const what = if (n.kind == .file) "New file in " else "New folder in ";
            const where = if (n.parent.items.len == 0) "the folder's root" else n.parent.items;
            return std.fmt.bufPrint(buf, "{s}{s}", .{ what, where }) catch what;
        }
    };

    /// Why `name` (typed: slashes make folders) can't be made, in words;
    /// null when it can.
    pub fn refusal(name_in: []const u8) ?[]const u8 {
        const name = std.mem.trim(u8, name_in, " \t");
        if (name.len == 0) return "Type a name.";
        if (name[0] == '/' or std.fs.path.isAbsolute(name)) return "A name inside the folder, not an absolute path.";
        if (std.mem.indexOfAny(u8, name, "\\\x00") != null) return "A name can't have a backslash or a NUL.";
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, name, "/"), '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return "A name can't be . or .., or have an empty part.";
        }
        return null;
    }

    pub const MakeError = error{ OutOfMemory, Exists, Refused, Link, Failed };

    /// Makes `name` under `parent` (from `root`): a file (its folders
    /// first) or a folder (and those above it). Its path from the root,
    /// owned by `gpa`. `error.Exists` when it's there already.
    pub fn make(gpa: std.mem.Allocator, io: std.Io, root: []const u8, parent: []const u8, name_in: []const u8, kind: Kind) MakeError![]const u8 {
        if (refusal(name_in) != null) return error.Refused;
        const name = std.mem.trimEnd(u8, std.mem.trim(u8, name_in, " \t"), "/");
        const path = if (parent.len == 0) try gpa.dupe(u8, name) else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ parent, name });
        errdefer gpa.free(path);
        var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return error.Failed;
        defer dir.close(io);
        // Never through a link (#379 review): a folder on the way that is
        // one would put it outside the folder open (a cloned tree's link).
        // ponytail: checked, then made: a link put there in between is
        // followed; openat with O_NOFOLLOW per part when that matters.
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
            const st = dir.statFile(io, path[0..slash], .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return error.Failed,
            };
            if (st.kind == .sym_link) return error.Link;
        }
        if (dir.statFile(io, path, .{ .follow_symlinks = false })) |_| return error.Exists else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.Failed,
        }
        switch (kind) {
            .folder => dir.createDirPath(io, path) catch return error.Failed,
            .file => {
                if (std.fs.path.dirname(path)) |d| dir.createDirPath(io, d) catch return error.Failed;
                const file = dir.createFile(io, path, .{ .exclusive = true }) catch |err| return switch (err) {
                    error.PathAlreadyExists => error.Exists,
                    else => error.Failed,
                };
                file.close(io);
            },
        }
        return path;
    }

    /// Where New File and New Folder put what they make: the selected
    /// folder, a selected file's folder, else the root.
    pub fn parentForNew(e: *const Explorer) []const u8 {
        const k = e.nodeAt(e.selected) orelse return "";
        const n = e.nodes.items[k];
        if (n.folder) return n.path;
        return std.fs.path.dirname(n.path) orelse "";
    }

    /// Every folder closed, the first row selected.
    pub fn collapseAll(e: *Explorer, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        for (e.nodes.items[@min(1, e.nodes.items.len)..]) |*n| n.open = false;
        e.selected = 0;
        try e.flatten(gpa);
    }

    /// New File or New Folder started: its field shown where it goes.
    pub fn startNew(e: *Explorer, gpa: std.mem.Allocator, kind: Kind) error{OutOfMemory}!void {
        try e.startNewIn(gpa, kind, e.parentForNew());
    }

    /// New File or New Folder started in `parent` ("" the root).
    pub fn startNewIn(e: *Explorer, gpa: std.mem.Allocator, kind: Kind, parent: []const u8) error{OutOfMemory}!void {
        var n: Naming = .{ .kind = kind };
        errdefer n.deinit(gpa);
        try n.parent.appendSlice(gpa, parent);
        e.cancelNew(gpa);
        e.naming = n;
    }

    /// The row at `y` (as last built), or null below the rows.
    pub fn rowAtY(e: *const Explorer, y: f32) ?usize {
        if (e.row_h <= 0 or y < e.first_y or y >= e.rows_end) return null;
        const k = e.first_row + @as(usize, @intFromFloat((y - e.first_y) / e.row_h));
        return if (k < e.rows.items.len) k else null;
    }

    /// The selected row's path from the root ("" the root's row).
    pub fn selectedPath(e: *const Explorer) ?[]const u8 {
        const k = e.nodeAt(e.selected) orelse return null;
        return e.nodes.items[k].path;
    }

    /// Rename started on `path` (#531): the field above the tree with
    /// its name, the name before its extension selected.
    pub fn startRename(e: *Explorer, gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!void {
        var n: Naming = .{ .kind = .file, .renaming = true };
        errdefer n.deinit(gpa);
        try n.parent.appendSlice(gpa, path);
        try n.text.appendSlice(gpa, std.fs.path.basename(path));
        e.cancelNew(gpa);
        e.naming = n;
    }

    /// A file or folder made, its folders opened and its row selected.
    pub fn revealPath(e: *Explorer, gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!void {
        for (e.nodes.items) |*n| {
            if (n.folder and n.path.len > 0 and n.path.len < path.len and path[n.path.len] == '/' and std.mem.startsWith(u8, path, n.path)) n.open = true;
        }
        try e.flatten(gpa);
        for (e.rows.items, 0..) |k, row| if (std.mem.eql(u8, e.nodes.items[k].path, path)) {
            e.selected = row;
        };
    }

    /// The field closed, nothing made.
    /// Hidden: a name being typed kept, but not taken as left when it's
    /// shown again (#568 review: the focus wasn't seen leaving).
    pub fn hide(e: *Explorer) void {
        e.shown = false;
        if (e.naming) |*n| n.held = false;
    }

    pub fn cancelNew(e: *Explorer, gpa: std.mem.Allocator) void {
        if (e.naming) |*n| n.deinit(gpa);
        e.naming = null;
    }

    fn selectParent(e: *Explorer, r: usize) void {
        const depth = e.depthOf(r);
        var k = r;
        while (k > 0) {
            k -= 1;
            if (e.depthOf(k) < depth) {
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
    e.stale = true; // as the focus back while hidden: read when shown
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

/// A tree in a temporary folder, the explorer shown on it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [128]u8 = undefined,
    root: []const u8 = "",
    e: Explorer = .{},

    fn init(fx: *Fixture, files: []const []const u8) !void {
        fx.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }) };
        for (files) |name| {
            if (std.fs.path.dirname(name)) |d| try fx.tmp.dir.createDirPath(std.testing.io, d);
            try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "" });
        }
        fx.root = try std.fmt.bufPrint(&fx.root_buf, ".zig-cache/tmp/{s}", .{fx.tmp.sub_path});
        try fx.e.toggle(std.testing.allocator, std.testing.io, fx.root);
    }

    fn deinit(fx: *Fixture) void {
        fx.e.deinit(std.testing.allocator);
        fx.tmp.cleanup();
    }

    /// Row `r` as shown: its label, depth.
    fn row(fx: *const Fixture, r: usize) struct { []const u8, u16 } {
        return .{ fx.e.labelOf(r), fx.e.depthOf(r) };
    }
};

test "shown again (#607): the tree kept, not walked again; read again once a refresh came while hidden" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "" });
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var e: Explorer = .{};
    defer e.deinit(gpa);
    try e.toggle(gpa, std.testing.io, root);
    try std.testing.expectEqual(@as(usize, 1), e.rows.items.len);
    try e.toggle(gpa, std.testing.io, root); // hidden
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "" });
    // Shown again: as it was (a big folder's walk is the toggle's cost).
    try e.toggle(gpa, std.testing.io, root);
    try std.testing.expectEqual(@as(usize, 1), e.rows.items.len);
    // The focus back while hidden: read when it's shown next.
    try e.toggle(gpa, std.testing.io, root);
    try e.refresh(gpa, std.testing.io, root);
    try std.testing.expectEqual(@as(usize, 1), e.rows.items.len);
    try e.toggle(gpa, std.testing.io, root);
    try std.testing.expectEqual(@as(usize, 2), e.rows.items.len);
}

test "compact folders (#147): a chain of single folders is one row, its names joined; open, its children one level in" {
    var fx: Fixture = undefined;
    try fx.init(&.{ "a/b/c/x.txt", "a/b/c/y.txt", "d/e.txt", "z.txt" });
    defer fx.deinit();
    try std.testing.expectEqual(3, fx.e.rows.items.len);
    try std.testing.expectEqualStrings("a/b/c", fx.row(0)[0]);
    try std.testing.expectEqualStrings("d", fx.row(1)[0]);
    try fx.e.setOpen(std.testing.allocator, 0, true);
    try std.testing.expectEqualStrings("x.txt", fx.row(1)[0]);
    try std.testing.expectEqual(1, fx.row(1)[1]);
    try std.testing.expectEqual(0, fx.row(0)[1]);
}

test "reveal (#147): the file's folders open and its row selected" {
    var fx: Fixture = undefined;
    try fx.init(&.{ "a/b/c/x.txt", "d/e.txt", "d/f/g.txt", "z.txt" });
    defer fx.deinit();
    try fx.e.reveal(std.testing.allocator, "d/f/g.txt");
    try std.testing.expectEqualStrings("g.txt", fx.e.labelOf(fx.e.selected));
    try std.testing.expectEqual(2, fx.e.depthOf(fx.e.selected));
    // A path not in the tree changes nothing.
    const before = fx.e.selected;
    try fx.e.reveal(std.testing.allocator, "nope/q.txt");
    try std.testing.expectEqual(before, fx.e.selected);
}

test "type to find (#147): letters typed soon after each other jump to the next row starting with them, case aside" {
    var fx: Fixture = undefined;
    try fx.init(&.{ "alpha.txt", "beta.txt", "Bravo.txt", "charlie.txt" });
    defer fx.deinit();
    fx.e.typeAhead("b", 0);
    try std.testing.expectEqualStrings("beta.txt", fx.e.labelOf(fx.e.selected));
    fx.e.typeAhead("r", 100);
    try std.testing.expectEqualStrings("Bravo.txt", fx.e.labelOf(fx.e.selected));
    // Later, a new search: the next row from here starting with "b" wraps round.
    fx.e.typeAhead("b", 5000);
    try std.testing.expectEqualStrings("beta.txt", fx.e.labelOf(fx.e.selected));
    fx.e.typeAhead("q", 9000);
    try std.testing.expectEqualStrings("beta.txt", fx.e.labelOf(fx.e.selected));
}

test "refresh (#147): files added since show; open folders and the selection kept" {
    var fx: Fixture = undefined;
    try fx.init(&.{ "d/e.txt", "d/k/m.txt", "z.txt" });
    defer fx.deinit();
    try fx.e.setOpen(std.testing.allocator, 0, true);
    try fx.e.reveal(std.testing.allocator, "z.txt");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "d/new.txt", .data = "" });
    try fx.e.refresh(std.testing.allocator, std.testing.io, fx.root);
    var found = false;
    for (0..fx.e.rows.items.len) |r| {
        if (std.mem.eql(u8, fx.e.labelOf(r), "new.txt")) found = true;
    }
    try std.testing.expect(found);
    try std.testing.expectEqualStrings("z.txt", fx.e.labelOf(fx.e.selected));
}

test "new file and folder (#355): names refused with why; nested paths make their folders; one there already refused" {
    try std.testing.expectEqualStrings("Type a name.", Explorer.refusal("  ").?);
    try std.testing.expectEqualStrings("A name inside the folder, not an absolute path.", Explorer.refusal("/etc/x").?);
    try std.testing.expectEqualStrings("A name can't be . or .., or have an empty part.", Explorer.refusal("a/../b").?);
    try std.testing.expectEqualStrings("A name can't be . or .., or have an empty part.", Explorer.refusal("a//b").?);
    try std.testing.expectEqualStrings("A name can't have a backslash or a NUL.", Explorer.refusal("a\\b").?);
    try std.testing.expectEqual(null, Explorer.refusal("src/lib/util.ts"));
    try std.testing.expectEqual(null, Explorer.refusal("dir/")); // a folder's trailing slash
    var fx: Fixture = undefined;
    try fx.init(&.{ "src/main.zig", "z.txt" });
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const made = try Explorer.make(a, io, fx.root, "src", "lib/util.ts", .file);
    defer a.free(made);
    try std.testing.expectEqualStrings("src/lib/util.ts", made);
    _ = try fx.tmp.dir.statFile(io, "src/lib/util.ts", .{});
    try std.testing.expectError(error.Exists, Explorer.make(a, io, fx.root, "", "z.txt", .file));
    try std.testing.expectError(error.Exists, Explorer.make(a, io, fx.root, "", "src", .folder));
    const dir = try Explorer.make(a, io, fx.root, "", "empty/inner", .folder);
    defer a.free(dir);
    try std.testing.expectEqualStrings("empty/inner", dir);
    // An empty folder made is listed (the walk's folders too).
    try fx.e.refresh(a, io, fx.root);
    try std.testing.expectEqualStrings("empty/inner", fx.row(0)[0]);
}

test "new file and folder (#379 review): never through a link: a folder on the way that's a link is refused, nothing made where it points" {
    var fx: Fixture = undefined;
    try fx.init(&.{ "src/main.zig", "outside/keep.txt" });
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    // "lib" in the project points elsewhere (as a cloned tree can).
    try fx.tmp.dir.symLink(io, "outside", "src/lib", .{ .is_directory = true });
    try std.testing.expectError(error.Link, Explorer.make(a, io, fx.root, "src", "lib/evil.txt", .file));
    try std.testing.expectError(error.Link, Explorer.make(a, io, fx.root, "", "src/lib/deep/x", .folder));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "outside/evil.txt", .{}));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "outside/deep", .{}));
    // The parent itself a link: refused too.
    try std.testing.expectError(error.Link, Explorer.make(a, io, fx.root, "src/lib", "x.txt", .file));
}

test "new file (#355): under the selected folder, a selected file's folder, else the root; collapse all closes every folder" {
    var fx: Fixture = undefined;
    try fx.init(&.{ "a/x.txt", "b/c/y.txt", "b/d.txt", "z.txt" });
    defer fx.deinit();
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("a", fx.e.parentForNew()); // row 0, folder a
    try fx.e.setOpen(a, 0, true);
    fx.e.selected = 1; // a/x.txt
    try std.testing.expectEqualStrings("a", fx.e.parentForNew());
    fx.e.selected = fx.e.rows.items.len - 1; // z.txt
    try std.testing.expectEqualStrings("", fx.e.parentForNew());
    try fx.e.reveal(a, "b/c/y.txt");
    try std.testing.expect(fx.e.rows.items.len > 4);
    try fx.e.collapseAll(a);
    try std.testing.expectEqual(3, fx.e.rows.items.len); // a, b, z.txt
    try std.testing.expectEqual(0, fx.e.selected);
    // Started: the field names where it goes.
    try fx.e.startNew(a, .file);
    try std.testing.expectEqualStrings("New file in a", fx.e.naming.?.label(&fx.e.label_buf));
    fx.e.selected = 2;
    try fx.e.startNew(a, .folder);
    try std.testing.expectEqualStrings("New folder in the folder's root", fx.e.naming.?.label(&fx.e.label_buf));
}
