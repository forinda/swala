// SPDX-License-Identifier: MIT

//! Code lenses in the text (#570): a row of labels above each line that
//! has lenses (`Editor.lenses`), laid out by `View.Geometry.lens_lines`,
//! each label a flat button running its lens through the language
//! server (`Servers.runLens`); `show_code_lens_actions` lists the caret
//! line's in a menu for the keyboard. The lenses are asked for the shown
//! file and resolved when in view (`Servers.askCodeLens`,
//! `resolveLenses`); `code_lens` false drops them.
// ponytail: a row is one line high in the caption size, no " | "
// between labels; labels past the row's width are clipped. A smaller
// row and a "…" menu when that shows.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const lenses = @import("../lenses.zig");
const lines = @import("../lines.zig");

/// The lines with a lens row in the shown text, sorted: none while
/// `code_lens` is off or the lines aren't counted yet. The lenses moved
/// through the frame's edits first.
pub fn rows(v: *View) error{OutOfMemory}![]const u32 {
    const l = &v.editor.lenses;
    const b = &v.editor.buffer;
    if (!v.options.code_lens or !v.lines.known()) return &.{};
    _ = l.sync(b);
    if (!l.any()) return &.{};
    // Each editor keeps its own rows: two groups showing other files
    // don't take turns working them out, and a group's saved geometry
    // points into its own editor's (#570 review).
    // Which lines hold lenses moves only with the sets or a line break
    // typed or removed: typing in a line keeps the rows (1,500 `lineOf`s
    // a frame would cost more than the frame).
    const now = b.log.items.len;
    if (l.rows_key) |k| if (k[0] == l.sets_gen and k[1] <= now) {
        const same = for (b.log.items[k[1]..]) |op| {
            if (std.mem.indexOfScalar(u8, op.removed, '\n') != null or std.mem.indexOfScalar(u8, op.inserted, '\n') != null) break false;
        } else true;
        if (same) {
            l.rows_key = .{ l.sets_gen, now };
            return l.rows.items;
        }
    };
    const gpa = v.editor.gpa;
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(gpa);
    try l.lineStarts(&starts, gpa);
    l.rows.clearRetainingCapacity();
    l.rows_key = null;
    try l.rows.ensureTotalCapacity(gpa, starts.items.len);
    for (starts.items) |at| {
        const line = b.text.lineOf(at) orelse continue;
        const n: u32 = @intCast(@min(line, std.math.maxInt(u32)));
        if (l.rows.items.len > 0 and l.rows.items[l.rows.items.len - 1] >= n) continue;
        l.rows.appendAssumeCapacity(n);
    }
    l.rows_key = .{ l.sets_gen, now };
    return l.rows.items;
}

/// Asks the shown file's lenses, and resolves those in `from`..`to`;
/// off, drops them.
pub fn ask(v: *View, from: usize, to: usize) !void {
    const sv = v.servers orelse return;
    const doc = v.document orelse return;
    if (!v.options.code_lens) {
        if (sv.lens_for != null or v.editor.lenses.any()) sv.dropLenses();
        return;
    }
    try sv.askCodeLens(doc);
    try sv.resolveLenses(doc, from, to);
}

/// The rows of the lines in `range` that have one, over the text.
pub fn draw(v: *View, f: *zui.Ui.Frame, view: zui.DrawList.Rect, range: lines.Range, line0: f64, text_x: f32) !void {
    const g = v.geometry;
    if (g.lens_lines.len == 0) return;
    const l = &v.editor.lenses;
    const small = f.theme.text_sizes.caption;
    const pad = @round(4 * f.scale);
    var refs: std.ArrayList(lenses.Ref) = .empty;
    var asked: ?lenses.Ref = null;
    try f.draw(.{ .push_clip = view });
    defer f.draw(.pop_clip) catch {};
    const first = g.lensRows(range.first -| 1);
    for (g.lens_lines[@min(first, g.lens_lines.len)..]) |line| {
        if (line >= range.end) break;
        if (line < range.first) continue;
        const start = v.lines.start(line);
        try l.onLine(start, &refs, f.arena);
        if (refs.items.len == 0) continue;
        const y: f32 = @floatCast(line0 + g.below(line) - g.line_h);
        var x = text_x + @as(f32, @floatFromInt(indent(v, start))) * g.column_w;
        const name = try std.fmt.allocPrint(f.arena, "Code lenses, line {d}", .{line + 1});
        try f.beginNode(.{ .role = .group, .label = name, .bounds = .{ .x = x, .y = y, .w = @max(0, view.x + view.w - x), .h = g.line_h } });
        defer f.endNode();
        for (refs.items, 0..) |ref, k| {
            const title = titleOf(l.get(ref));
            const w = @ceil(zui.text.width(f.faces, title, small * f.scale)) + 2 * pad;
            if (x > view.x + view.w) break;
            if (try zui.widgets.button(f, @src(), .{ .x = x, .y = y, .w = w, .h = g.line_h }, title, .{ .key = (@as(usize, line) << 8) | @min(k, 255), .variant = .flat, .style = .{ .text_size = small, .padding = 4 } })) asked = ref;
            x += w;
        }
    }
    if (asked) |ref| try say(v, try runRef(v, ref));
}

/// A lens's label: its title, or "…" while it's resolved.
fn titleOf(lens: lenses.Lens) []const u8 {
    return if (lens.title.len > 0) lens.title else "…";
}

/// Columns of the line's leading spaces and tabs (at most 128 bytes
/// looked at): the row starts where its text does.
fn indent(v: *View, start: usize) usize {
    var buf: [128]u8 = undefined;
    const got = v.editor.buffer.text.copy(start, buf[0..@min(buf.len, v.editor.buffer.len() - @min(start, v.editor.buffer.len()))]);
    var cols: usize = 0;
    for (got) |c| switch (c) {
        ' ' => cols += 1,
        '\t' => cols += v.options.tab_width - cols % v.options.tab_width,
        else => break,
    };
    return cols;
}

/// Runs a lens; why not, else null.
pub fn runRef(v: *View, ref: lenses.Ref) !?[]const u8 {
    // Run and Debug on entry points (#571): swala's own, not a server's.
    if (std.mem.eql(u8, v.editor.lenses.sourceOf(ref), @import("runnables.zig").source)) return @import("runnables.zig").press(v, v.editor.lenses.get(ref));
    // Git lenses (#576): swala's own.
    if (std.mem.eql(u8, v.editor.lenses.sourceOf(ref), @import("git_lens.zig").source)) return @import("git_lens.zig").press(v, v.editor.lenses.get(ref));
    // Tasks' (#574): swala's own too.
    if (std.mem.eql(u8, v.editor.lenses.sourceOf(ref), @import("tasks.zig").source)) return @import("tasks.zig").press(v, v.editor.lenses.get(ref));
    const sv = v.servers orelse return "No language server runs this file's lenses.";
    const doc = v.document orelse return "No file shown.";
    return sv.runLens(doc, v.editor.lenses.sourceOf(ref), ref.index);
}

fn say(v: *View, why: ?[]const u8) !void {
    if (why) |w| v.say(.info, "{s}", .{w});
}

/// The caret line's lenses, in row order (into `out`).
fn caretLine(v: *View, out: *std.ArrayList(lenses.Ref), gpa: std.mem.Allocator) !usize {
    const b = &v.editor.buffer;
    const caret = (try v.editor.selectionsOf(@import("../Buffer.zig").local)).caret(b, 0);
    const at = b.text.lineStartAt(caret);
    try v.editor.lenses.onLine(at, out, gpa);
    return at;
}

/// `show_code_lens_actions`: the caret line's lenses in a menu at the
/// caret; none, said.
pub fn showActions(v: *View) !void {
    var refs: std.ArrayList(lenses.Ref) = .empty;
    defer refs.deinit(v.editor.gpa);
    const at = try caretLine(v, &refs, v.editor.gpa);
    if (refs.items.len == 0 or !v.options.code_lens) return v.say(.info, "No code lenses on this line.", .{});
    v.lens_menu_at = at;
    v.lens_menu_open = true;
}

/// The menu `showActions` opened, at the caret; a choice runs its lens.
pub fn popup(v: *View, f: *zui.Ui.Frame, caret: zui.DrawList.Rect, text_id: zui.Id) !void {
    if (!v.lens_menu_open) return;
    var refs: std.ArrayList(lenses.Ref) = .empty;
    try v.editor.lenses.onLine(v.lens_menu_at, &refs, f.arena);
    if (refs.items.len == 0) {
        v.lens_menu_open = false;
        return;
    }
    const items = try f.arena.alloc(zui.widgets.MenuItem, refs.items.len);
    for (refs.items, items) |ref, *it| it.* = .{ .label = titleOf(v.editor.lenses.get(ref)) };
    const line = (v.editor.buffer.text.lineOf(v.lens_menu_at) orelse 0) + 1;
    const label = try std.fmt.allocPrint(f.arena, "Code lenses on line {d}", .{line});
    if (try zui.widgets.popupMenu(f, text_id, caret, &v.lens_menu_open, items, .{ .label = label })) |pick| {
        v.lens_menu_open = false;
        try say(v, try runRef(v, refs.items[pick.item]));
    }
}

/// Lens `index` of line `line` (from 1), as `code_lenses` lists them,
/// asked by `author`: a Run or Debug of swala's own (#571) only the
/// person's; why not, else null.
pub fn runAt(v: *View, line: usize, index: usize, author: @import("../Buffer.zig").Author) !?[]const u8 {
    const b = &v.editor.buffer;
    if (line == 0) return "No such code lens.";
    const start = b.text.lineStart(line - 1) orelse return "No such code lens.";
    var refs: std.ArrayList(lenses.Ref) = .empty;
    defer refs.deinit(v.editor.gpa);
    try v.editor.lenses.onLine(start, &refs, v.editor.gpa);
    if (index >= refs.items.len) return "No such code lens.";
    const src = v.editor.lenses.sourceOf(refs.items[index]);
    if (author != @import("../Buffer.zig").local and (std.mem.eql(u8, src, @import("runnables.zig").source) or std.mem.eql(u8, src, @import("tasks.zig").source)))
        return "Run and Debug lenses run the project's code: only you can run them.";
    return runRef(v, refs.items[index]);
}

/// The shown file's lenses as JSON: `[{line, index, title, source,
/// resolved}]` by line, `index` within its line (`run_code_lens`'s).
pub fn json(v: *View, arena: std.mem.Allocator) ![]const u8 {
    const l = &v.editor.lenses;
    const b = &v.editor.buffer;
    _ = l.sync(b);
    const Row = struct { line: usize, index: usize, title: []const u8, source: []const u8, resolved: bool };
    var out: std.ArrayList(Row) = .empty;
    var starts: std.ArrayList(usize) = .empty;
    try l.lineStarts(&starts, arena);
    var refs: std.ArrayList(lenses.Ref) = .empty;
    for (starts.items) |at| {
        try l.onLine(at, &refs, arena);
        const line = (b.text.lineOf(at) orelse continue) + 1;
        for (refs.items, 0..) |ref, k| {
            const lens = l.get(ref);
            try out.append(arena, .{ .line = line, .index = k, .title = lens.title, .source = l.sourceOf(ref), .resolved = lens.command.len > 0 });
        }
    }
    return std.json.Stringify.valueAlloc(arena, out.items, .{});
}
