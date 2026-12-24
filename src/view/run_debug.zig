// SPDX-License-Identifier: MIT

//! The Run and Debug view (#326, E44 #260), in the side bar in the
//! explorer's place (`toggle_run_and_debug` Ctrl+Shift+D, the activity
//! bar's button; shown at the first session's start): a toolbar (Continue
//! or Pause, Step Over, Step Into, Step Out, Restart, Stop; with nothing
//! running Start Debugging… and Open launch.json), a field adding a
//! watch expression, then one tree list of folding sections: Call Stack
//! (the stopped thread's frames), Variables (the frame's scopes, opened
//! a level at a time: `Session.expand`), Watch (each expression's value,
//! `Session.setWatches`) and Breakpoints (every file's, Edit and Remove).
//! Enter on a frame shows it, on a breakpoint its line; Right and Left
//! open and close; Space turns a breakpoint on or off; Delete removes a
//! watch or a breakpoint. Watch expressions are kept per folder in the
//! state folder (`sessions/<hash>.watch.json`), never in the project: a
//! watch is code the debugger runs.
// ponytail: the rows are made again each frame from the session (at most
// `Pause.max_nodes` and the breakpoints' `max_total`); kept and rebuilt on
// `Session.changes` if a frame shows it.
// ponytail: other threads are listed by name only; their frames when a
// thread can be opened.

const std = @import("std");
const zui = @import("zui");
const w = zui.widgets;
const lucide = zui.icons.lucide;
const View = @import("../view.zig").View;
const debugging = @import("debugging.zig");
const Session = @import("../debug/Session.zig");
const Pause = Session.Pause;
const bp_view = @import("breakpoints.zig");
const model = @import("../breakpoints.zig");
const session_file = @import("../session.zig");
const log = std.log.scoped(.debug);
const clean = @import("../decorations.zig").clean;

pub const Section = enum { call_stack, variables, watch, breakpoints };

/// What the view keeps between frames.
pub const State = struct {
    folded: std.EnumArray(Section, bool) = .initFill(false),
    selected: usize = 0,
    /// The watch field's text.
    field: std.ArrayList(u8) = .empty,
    /// Give the field the keys next frame (`add_watch` with none).
    focus_field: bool = false,
    /// Give the tree the keys next frame (the view opened by a key).
    focus_list: bool = false,
    /// The tree's id last frame, for F6 (`input.nextRegion`).
    list_id: zui.Id = .none,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.field.deinit(gpa);
    }
};

/// `toggle_run_and_debug`: the view in the side bar, or hidden.
pub fn toggle(v: *View) void {
    if (v.debug_shown) {
        v.debug_shown = false;
        return;
    }
    show(v);
    if (debugging.of(v)) |d| {
        d.view.focus_list = true;
    } else |_| {}
}

/// The view shown (the other side bar views hidden).
pub fn show(v: *View) void {
    v.explorer.shown = false;
    v.scm.shown = false;
    v.outline_shown = false;
    v.plugins_shown = false;
    v.debug_shown = true;
}

pub const Row = union(enum) {
    section: Section,
    message: []const u8,
    thread: usize,
    frame: usize,
    node: u32,
    watch_failed: struct { index: usize, why: []const u8 },
    watch: struct { index: usize, node: ?u32 },
    breakpoint: struct { path: []const u8, line: u32 },
};

/// The rows, in the order drawn.
pub fn rows(v: *View, arena: std.mem.Allocator, st: *const State) error{OutOfMemory}![]Row {
    var out: std.ArrayList(Row) = .empty;
    const s: ?*Session = if (v.debugging) |d| &d.session else null;
    const p: ?*Pause = if (s) |x| x.paused() else null;
    inline for (.{ Section.call_stack, Section.variables, Section.watch, Section.breakpoints }) |sec| {
        try out.append(arena, .{ .section = sec });
        if (!st.folded.get(sec)) switch (sec) {
            .call_stack => if (p) |x| {
                if (x.threads == .loaded and x.threads.loaded.len > 1) for (x.threads.loaded, 0..) |t, i| if (t.id != x.thread_id) try out.append(arena, .{ .thread = i });
                switch (x.frames) {
                    .loaded => |fs| for (0..fs.len) |i| try out.append(arena, .{ .frame = i }),
                    .failed => |why| try out.append(arena, .{ .message = why }),
                    else => try out.append(arena, .{ .message = "Loading…" }),
                }
            } else try out.append(arena, .{ .message = if (s != null and s.?.state != .idle) "Running" else "Not debugging" }),
            .variables => if (p) |x| switch (x.scopes) {
                .loaded => |r| for (r.first..r.first + r.count) |i| try nodeRows(arena, &out, x, @intCast(i)),
                .failed => |why| try out.append(arena, .{ .message = why }),
                .loading => try out.append(arena, .{ .message = "Loading…" }),
                .not_asked => {},
            },
            .watch => if (s) |x| for (x.watches.items, 0..) |_, i| {
                const got: Pause.Load(u32) = if (p) |y| (if (i < y.watches.len) y.watches[i] else .not_asked) else .not_asked;
                switch (got) {
                    .loaded => |n| {
                        try out.append(arena, .{ .watch = .{ .index = i, .node = n } });
                        try childRows(arena, &out, p.?, n);
                    },
                    .failed => |why| try out.append(arena, .{ .watch_failed = .{ .index = i, .why = why } }),
                    else => try out.append(arena, .{ .watch = .{ .index = i, .node = null } }),
                }
            },
            .breakpoints => for (v.breakpoints.files.items) |file| for (file.list.items) |bp| try out.append(arena, .{ .breakpoint = .{ .path = file.path, .line = bp.line } }),
        };
    }
    return out.items;
}

fn nodeRows(arena: std.mem.Allocator, out: *std.ArrayList(Row), p: *const Pause, i: u32) error{OutOfMemory}!void {
    try out.append(arena, .{ .node = i });
    try childRows(arena, out, p, i);
}

fn childRows(arena: std.mem.Allocator, out: *std.ArrayList(Row), p: *const Pause, i: u32) error{OutOfMemory}!void {
    const n = p.nodes.items[i];
    if (!n.expanded) return;
    switch (n.children) {
        .loaded => |r| for (r.first..r.first + r.count) |c| try nodeRows(arena, out, p, @intCast(c)),
        .failed => |why| try out.append(arena, .{ .message = why }),
        .loading => try out.append(arena, .{ .message = "Loading…" }),
        .not_asked => {},
    }
}

fn sectionTitle(s: Section) []const u8 {
    return switch (s) {
        .call_stack => "Call Stack",
        .variables => "Variables",
        .watch => "Watch",
        .breakpoints => "Breakpoints",
    };
}

/// A row read aloud, as drawn.
pub fn text(v: *View, arena: std.mem.Allocator, r: Row) error{OutOfMemory}![]const u8 {
    const s: ?*Session = if (v.debugging) |d| &d.session else null;
    const p: ?*Pause = if (s) |x| x.paused() else null;
    return switch (r) {
        .section => |sec| sectionTitle(sec),
        .message => |m| m,
        .thread => |i| try std.fmt.allocPrint(arena, "Thread {s}", .{p.?.threads.loaded[i].name}),
        .frame => |i| blk: {
            const fr = p.?.frames.loaded[i];
            break :blk if (fr.hasSource())
                try std.fmt.allocPrint(arena, "{s}, {s} line {d}", .{ fr.name, try clean(arena, std.fs.path.basename(fr.path), 256), fr.line })
            else
                try std.fmt.allocPrint(arena, "{s}, no source", .{fr.name});
        },
        .node => |i| nodeText(arena, p.?.nodes.items[i]),
        .watch => |x| if (x.node) |n| nodeText(arena, p.?.nodes.items[n]) else try std.fmt.allocPrint(arena, "{s}: not available", .{s.?.watches.items[x.index]}),
        .watch_failed => |x| try std.fmt.allocPrint(arena, "{s}: {s}", .{ s.?.watches.items[x.index], x.why }),
        .breakpoint => |b| blk: {
            const bp = v.breakpoints.at(b.path, b.line) orelse break :blk "";
            break :blk try std.fmt.allocPrint(arena, "{s}, {s}", .{ std.fs.path.basename(b.path), try bp_view.label(arena, bp, null) });
        },
    };
}

fn nodeText(arena: std.mem.Allocator, n: Pause.Node) error{OutOfMemory}![]const u8 {
    if (n.value.len == 0 and n.type.len == 0) return n.name;
    if (n.type.len == 0) return std.fmt.allocPrint(arena, "{s} = {s}", .{ n.name, n.value });
    return std.fmt.allocPrint(arena, "{s} = {s}, {s}", .{ n.name, n.value, n.type });
}

fn depthOf(v: *View, r: Row) usize {
    const p = if (v.debugging) |d| d.session.paused() else null;
    return switch (r) {
        .section => 0,
        .node => |i| 1 + @as(usize, p.?.nodes.items[i].depth) + @intFromBool(isWatchTree(p.?, i)),
        else => 1,
    };
}

/// Whether node `i` hangs under a watch (one level deeper than a scope's).
fn isWatchTree(p: *const Pause, i: u32) bool {
    var at = i;
    var guard: usize = 0;
    while (p.nodes.items[at].parent) |up| : (guard += 1) {
        if (guard > Pause.max_depth + 1) break;
        at = up;
    }
    for (p.watches) |x| if (x == .loaded and x.loaded == at) return true;
    return false;
}

fn nodeOf(v: *View, r: Row) ?*Pause.Node {
    const p = (v.debugging orelse return null).session.paused() orelse return null;
    const i = switch (r) {
        .node => |i| i,
        .watch => |x| x.node orelse return null,
        else => return null,
    };
    return &p.nodes.items[i];
}

fn nodeIndex(r: Row) ?u32 {
    return switch (r) {
        .node => |i| i,
        .watch => |x| x.node,
        else => null,
    };
}

fn shape(v: *View, st: *const State, r: Row) w.ListRow.Node {
    return switch (r) {
        .section => |sec| if (st.folded.get(sec)) .closed else .open,
        else => if (nodeOf(v, r)) |n| (if (!n.expandable()) .leaf else if (n.expanded) .open else .closed) else .leaf,
    };
}

/// The view in `rect`; true when it moved the text.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !bool {
    const d = try debugging.of(v);
    const st = &d.view;
    const c = f.theme.colors;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    const s = f.scale;
    const ch = w.controlHeight(f);
    const pad = @round(8 * s);
    var y = rect.y;
    // The toolbar.
    try f.beginNode(.{ .role = .toolbar, .label = "Debug toolbar", .bounds = .{ .x = rect.x, .y = y, .w = rect.w, .h = ch } });
    var moved = false;
    {
        defer f.endNode();
        const ses = &d.session;
        const on = ses.state != .idle;
        const stopped = ses.state == .stopped;
        const B = struct { icon: zui.icons.Icon, label: []const u8, action: []const u8, off: bool };
        const busy = ses.stepping;
        const list: []const B = if (!on) &.{
            .{ .icon = lucide.play, .label = "Start Debugging", .action = "start_debugging", .off = false },
            .{ .icon = lucide.file_cog, .label = "Open launch.json", .action = "open_launch_json", .off = false },
        } else &.{
            if (stopped) B{ .icon = lucide.play, .label = "Continue", .action = "continue_debugging", .off = busy } else B{ .icon = lucide.pause, .label = "Pause", .action = "pause_debugging", .off = busy or ses.state != .running },
            .{ .icon = lucide.redo_dot, .label = "Step Over", .action = "step_over", .off = !stopped or busy },
            .{ .icon = lucide.arrow_down_to_dot, .label = "Step Into", .action = "step_into", .off = !stopped or busy },
            .{ .icon = lucide.arrow_up_from_dot, .label = "Step Out", .action = "step_out", .off = !stopped or busy },
            .{ .icon = lucide.rotate_ccw, .label = "Restart", .action = "restart_debugging", .off = busy },
            .{ .icon = lucide.square, .label = "Stop", .action = "stop_debugging", .off = false },
        };
        for (list, 0..) |b, i| {
            const r: zui.DrawList.Rect = .{ .x = rect.x + pad + @as(f32, @floatFromInt(i)) * ch, .y = y, .w = ch, .h = ch };
            if (r.x + r.w > rect.x + rect.w) break;
            var buf: [64]u8 = undefined;
            const keys = v.keymap.shortcut(&buf, b.action);
            const tip = if (keys) |k| try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ b.label, k }) else b.label;
            // The name without the key; the key in the tooltip.
            if (try w.iconButton(f, @src(), r, b.icon, b.label, .{ .key = i, .variant = .flat, .disabled = b.off })) {
                const km = @import("../keymap.zig");
                v.menu_action = km.Keymap.actionOf(f.arena, .{ .string = b.action }) catch null;
            }
            try w.tooltip(f, @src(), r, tip, .{ .key = i });
        }
    }
    y += ch + pad;
    // The watch field.
    const fr: zui.DrawList.Rect = .{ .x = rect.x + pad, .y = y, .w = @max(0, rect.w - 2 * pad), .h = ch };
    const got = try w.textInput(f, @src(), fr, v.editor.gpa, &st.field, .{ .label = "Watch expression", .placeholder = "Add a watch expression" });
    if (st.focus_field) {
        st.focus_field = false;
        st.focus_list = false;
        f.focus(got.id);
    }
    if (got.submitted) {
        const e = std.mem.trim(u8, st.field.items, " \t");
        if (e.len > 0) {
            try addWatch(v, e);
            st.field.clearRetainingCapacity();
        }
    }
    y += ch + pad;
    // The tree.
    const all = try rows(v, f.arena, st);
    if (all.len == 0) {
        st.list_id = .none;
        return moved;
    }
    var sel = @min(st.selected, all.len - 1);
    var l = try w.beginList(f, @src(), .{ .x = rect.x, .y = y, .w = rect.w, .h = @max(0, rect.y + rect.h - y) }, all.len, &sel, .{ .label = "Run and Debug", .tree = true });
    st.list_id = l.id;
    if (st.focus_list) {
        st.focus_list = false;
        f.focus(l.id);
    }
    const selected_frame = if (d.session.paused()) |p| p.frame else null;
    while (try l.next()) |r| {
        const row = all[r.index];
        const content = try r.disclosure(depthOf(v, row), shape(v, st, row));
        const t = try text(v, f.arena, row);
        const color = switch (row) {
            .section => c.text,
            .message => c.text_muted,
            .watch_failed => c.text_muted,
            else => c.text,
        };
        // The frame shown marked, not by its color alone.
        const marked = row == .frame and selected_frame == row.frame;
        const shown_text = if (marked) try std.fmt.allocPrint(f.arena, "▸ {s}", .{t}) else t;
        // The row read as drawn (the frame shown as "current").
        const node = &f.semantics.nodes.items[r.node];
        node.label = if (marked) try std.fmt.allocPrint(f.arena, "{s}, current", .{t}) else t;
        // What the row's keys do, read after its name.
        node.description = switch (row) {
            .breakpoint => "Enter to go there, Space to turn on or off, Delete to remove, F2 to edit",
            .watch, .watch_failed => "Delete to remove",
            .frame => "Enter to show",
            else => "",
        };
        try w.label(f, .{ .x = content.x + 4 * s, .y = content.y, .w = @max(0, content.w - 8 * s), .h = content.h }, shown_text, .{ .color = color });
    }
    const res = try l.end();
    st.selected = sel;
    if (res.toggle) |k| try toggleRow(v, st, all[k]);
    if (res.expand) |k| if (shape(v, st, all[k]) == .closed) try toggleRow(v, st, all[k]);
    if (res.collapse) |k| if (shape(v, st, all[k]) == .open) try toggleRow(v, st, all[k]);
    if (res.activated orelse res.pressed) |k| if (try activate(v, all[k], res.activated != null)) {
        moved = true;
    };
    // Keys on the list: Space and Delete.
    for (f.events, 0..) |e, ei| {
        if (e != .key or !e.key.pressed or ei >= f.targets.len or f.targets[ei] != l.id) continue;
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super or m.shift) continue;
        switch (e.key.sym) {
            .space => if (all[sel] == .breakpoint) {
                const b = all[sel].breakpoint;
                if (v.breakpoints.at(b.path, b.line)) |bp| {
                    const on = !bp.enabled;
                    _ = try bp_view.edit(v, b.path, b.line, .{ .enabled = on });
                    v.say(.info, "Breakpoint on line {d} turned {s}", .{ b.line + 1, if (on) "on" else "off" });
                }
            },
            .delete => try remove(v, all[sel]),
            .f2 => if (all[sel] == .breakpoint) try @import("edit_breakpoint.zig").openOn(v, all[sel].breakpoint.path, all[sel].breakpoint.line),
            else => {},
        }
    }
    return moved;
}

fn toggleRow(v: *View, st: *State, r: Row) !void {
    switch (r) {
        .section => |sec| st.folded.set(sec, !st.folded.get(sec)),
        else => {
            const i = nodeIndex(r) orelse return;
            const n = nodeOf(v, r) orelse return;
            const d = v.debugging.?;
            d.session.expand(i, !n.expanded) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        },
    }
}

/// A frame shown or a breakpoint's line; a press on a section folds it.
fn activate(v: *View, r: Row, enter: bool) !bool {
    const d = v.debugging orelse return false;
    switch (r) {
        .frame => |i| {
            d.session.selectFrame(i) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooMuch => {
                    v.say(.warning, "This pause holds too much: step to see another frame", .{});
                    return false;
                },
                else => return false,
            };
            try debugging.showSelected(v);
            return true;
        },
        .breakpoint => |b| {
            if (!enter) return false;
            if (!try v.openFile(b.path)) return false;
            const doc = v.document orelse return false;
            const text_ = &doc.editor.buffer.text;
            const at = text_.lineStart(b.line) orelse 0;
            try v.runLocal(.{ .select = .{ .tail = at, .head = at } });
            return true;
        },
        .section => |sec| if (enter) d.view.folded.set(sec, !d.view.folded.get(sec)),
        else => {},
    }
    return false;
}

fn remove(v: *View, r: Row) !void {
    switch (r) {
        // Only one there: a second Delete in the frame (the same row)
        // adds none back.
        .breakpoint => |b| if (v.breakpoints.at(b.path, b.line) != null) {
            _ = try bp_view.toggle(v, b.path, b.line);
        },
        .watch => |x| {
            try removeWatch(v, x.index);
            v.say(.info, "Removed the watch expression", .{});
        },
        .watch_failed => |x| {
            try removeWatch(v, x.index);
            v.say(.info, "Removed the watch expression", .{});
        },
        else => {},
    }
}

// --- watch expressions

/// `add_watch`: `expression` added (and evaluated now if stopped), kept.
pub fn addWatch(v: *View, expression: []const u8) !void {
    const d = try debugging.of(v);
    const list = d.session.watches.items;
    if (list.len >= Session.max_watches) return v.say(.warning, "At most {d} watch expressions", .{Session.max_watches});
    var next = try v.editor.gpa.alloc([]const u8, list.len + 1);
    defer v.editor.gpa.free(next);
    @memcpy(next[0..list.len], list);
    next[list.len] = expression;
    try d.session.setWatches(next);
    persistWatches(v);
}

pub fn removeWatch(v: *View, index: usize) !void {
    const d = v.debugging orelse return;
    const list = d.session.watches.items;
    if (index >= list.len) return;
    var next = try v.editor.gpa.alloc([]const u8, list.len - 1);
    defer v.editor.gpa.free(next);
    @memcpy(next[0..index], list[0..index]);
    @memcpy(next[index..], list[index + 1 ..]);
    try d.session.setWatches(next);
    persistWatches(v);
}

/// The watches as agents read them.
pub fn watchesJson(v: *View, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const list: []const []const u8 = if (v.debugging) |d| d.session.watches.items else &.{};
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .watches = list }, .{})});
}

fn nameOf(buf: []u8, root: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "sessions/{x:0>16}.watch.json", .{std.hash.Wyhash.hash(0, root)}) catch unreachable;
}

/// Most bytes a watch file is read to.
pub const max_file = 256 << 10;

/// The watch file's expressions: `{"version":1,"watches":[...]}`; what
/// doesn't read left out, at most `Session.max_watches`, each at most
/// `Session.max_watch` bytes.
pub fn parseWatches(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const []const u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (root != .object) return &.{};
    const ver = root.object.get("version") orelse return &.{};
    if (ver != .integer or ver.integer != 1) return &.{};
    const list = root.object.get("watches") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (list.array.items) |e| {
        if (out.items.len == Session.max_watches) break;
        if (e != .string or e.string.len == 0 or e.string.len > Session.max_watch) continue;
        if (!std.unicode.utf8ValidateSlice(e.string)) continue;
        try out.append(arena, e.string);
    }
    return out.items;
}

/// Written now: changes are rare (one a press).
fn persistWatches(v: *View) void {
    const store = v.recent_store orelse return;
    if (v.project.root.len == 0) return;
    const d = v.debugging orelse return;
    var out: std.Io.Writer.Allocating = .init(v.editor.gpa);
    defer out.deinit();
    std.json.Stringify.value(.{ .version = 1, .watches = d.session.watches.items }, .{}, &out.writer) catch return;
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    store.dir.createDirPath(store.io, "sessions") catch |e| return log.warn("sessions: {t}; watches not kept", .{e});
    session_file.write(store.dir, store.io, name, out.written()) catch |e| return log.warn("{s}: {t}; watches not kept", .{ name, e });
}

/// The folder's watches in place of those held (none when its file
/// isn't there or doesn't read).
pub fn loadWatches(v: *View) error{OutOfMemory}!void {
    const store = v.recent_store orelse return;
    if (v.project.root.len == 0) return;
    var name_buf: [64]u8 = undefined;
    const name = nameOf(&name_buf, v.project.root);
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const text_ = store.dir.readFileAlloc(store.io, name, arena.allocator(), .limited(max_file)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (e != error.FileNotFound) log.warn("{s}: {t}; no watches read", .{ name, e });
            if (v.debugging) |d| try d.session.setWatches(&.{});
            return;
        },
    };
    const list = try parseWatches(arena.allocator(), text_);
    if (list.len == 0 and v.debugging == null) return;
    try (try debugging.of(v)).session.setWatches(list);
}

const testing = std.testing;

test "run and debug (#326): a hostile watch file read within its bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(0, (try parseWatches(a, "{")).len);
    try testing.expectEqual(0, (try parseWatches(a, "[\"x\"]")).len);
    try testing.expectEqual(0, (try parseWatches(a, "{\"version\":2,\"watches\":[\"x\"]}")).len);
    const got = try parseWatches(a, "{\"version\":1,\"watches\":[\"a\",3,\"\",\"b\"]}");
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("b", got[1]);
    var w_: std.Io.Writer.Allocating = .init(a);
    try w_.writer.writeAll("{\"version\":1,\"watches\":[");
    for (0..10_000) |i| try w_.writer.print("{s}\"x{d}\"", .{ if (i > 0) "," else "", i });
    try w_.writer.writeAll(",\"");
    try w_.writer.splatByteAll('y', Session.max_watch + 1);
    try w_.writer.writeAll("\"]}");
    try testing.expectEqual(Session.max_watches, (try parseWatches(a, w_.written())).len);
}
