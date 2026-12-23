// SPDX-License-Identifier: MIT

//! The rebase list (#430): a `git-rebase-todo` (what `git rebase -i`
//! hands its editor, `swala --wait`) shown in the text's place as its
//! rows (`rebase_todo.zig`): each commit's command a dropdown, its id and
//! subject; other lines (`exec`, `break`, `label`, …) as written; comments
//! hidden. Rows are dragged to a new place or moved with Alt+Up and
//! Alt+Down; p, r, e, s, f and d set the selected row's command, as in
//! git's own editor. Every change is an edit of the file's text through
//! its buffer, so undo, save and the text view see one thing; closing the
//! tab hands the file back to git (`--wait`). `rebase_list_toggle` shows
//! the text as written, and the list again.
//!
//! Spec: https://git-scm.com/docs/git-rebase#_interactive_mode
// ponytail: only the active group shows the list; another group showing
// the todo shows its text.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");
const todo = @import("../rebase_todo.zig");
const Rect = zui.DrawList.Rect;

pub const State = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// What `rows` were read from: the text as of `changes`, of the
    /// opening `serial` (a new todo may get a closed one's `Editor`).
    editor: ?*const Editor = null,
    serial: u64 = 0,
    changes: usize = std.math.maxInt(usize),
    text: []const u8 = "",
    parsed: todo.Todo = .{ .rows = &.{}, .more = false },
    selected: usize = 0,
    /// The list's id, as last built.
    list_id: zui.Id = .none,
    /// The editor whose list was given the keys when first shown.
    focused_for: ?*const Editor = null,
    /// The todo shown as its text (`rebase_list_toggle`): its
    /// `Files.Open.serial` (`View.previewKey`), 0 for none.
    text_of: u64 = 0,

    pub fn deinit(s: *State) void {
        s.arena.deinit();
        s.* = .{};
    }
};

/// Whether the file shown is a rebase todo to show as the list.
pub fn shown(v: *const View) bool {
    const d = v.document orelse return false;
    if (v.pageShown() or v.diff_view.shown or v.md_preview_shown) return false;
    if (!std.mem.eql(u8, std.fs.path.basename(d.path), "git-rebase-todo")) return false;
    const key = v.previewKey();
    return key != 0 and key != v.rebase_list.text_of;
}

/// `rebase_list_toggle`: the shown todo's text as written, or its list
/// again.
pub fn toggle(v: *View) Editor.Error!void {
    const s = &v.rebase_list;
    if (shown(v)) {
        s.text_of = v.previewKey();
        v.group_focus = true;
        return;
    }
    const d = v.document orelse return v.say(.info, "Only a rebase's todo (git-rebase-todo) has a list.", .{});
    if (!std.mem.eql(u8, std.fs.path.basename(d.path), "git-rebase-todo")) return v.say(.info, "Only a rebase's todo (git-rebase-todo) has a list.", .{});
    s.text_of = 0;
}

/// Whether key event `k`, bound to `a`, is the list's to run though it
/// was sent to the list, not the text: undo and redo, which act on the
/// text the list shows.
pub fn passes(v: *const View, f: *const zui.Ui.Frame, a: @import("../keymap.zig").Action, k: usize) bool {
    if (k >= f.targets.len or f.targets[k] == .none or f.targets[k] != v.rebase_list.list_id or !shown(v)) return false;
    return switch (a) {
        .command => |c| c == .undo or c == .redo,
        else => false,
    };
}

/// The rows of the shown text, read again if it changed.
fn rows(v: *View) ![]const todo.Row {
    const s = &v.rebase_list;
    const serial = v.openingSerial();
    if (s.editor == v.editor and s.serial == serial and s.changes == v.editor.buffer.changes) return s.parsed.rows;
    _ = s.arena.reset(.retain_capacity);
    const a = s.arena.allocator();
    s.text = try v.editor.text(a);
    s.parsed = try todo.parse(a, s.text);
    if (s.editor != v.editor or s.serial != serial) s.selected = 0;
    s.editor = v.editor;
    s.serial = serial;
    s.changes = v.editor.buffer.changes;
    return s.parsed.rows;
}

/// `e` made in the text as one undo step, the caret on the edited line's
/// start (where the text view shows it).
fn apply(v: *View, e: todo.Edit) !void {
    try v.run(.{ .select = .{ .tail = e.start, .head = e.end } });
    try v.run(.{ .insert = .{ .text = e.text } });
    try v.run(.{ .select = .{ .tail = e.start, .head = e.start } });
}

/// Row `i`'s command set to `c`.
fn setCommand(v: *View, i: usize, c: todo.Command) !void {
    const rs = try rows(v);
    if (i >= rs.len) return;
    if (todo.setCommand(rs[i], c)) |e| try apply(v, e);
}

/// Row `from` moved to index `to`; the selection with it.
fn moveRow(v: *View, from: usize, to: usize) !void {
    const s = &v.rebase_list;
    const rs = try rows(v);
    var a: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer a.deinit();
    const e = try todo.move(a.allocator(), s.text, rs, from, to) orelse return;
    try apply(v, e);
    s.selected = to;
}

/// A row's text for its label: as written, or said when it isn't UTF-8.
fn lineText(s: *const State, r: todo.Row) []const u8 {
    return switch (r.kind) {
        .not_utf8 => "(a line that isn't UTF-8: edit it as text)",
        else => s.text[r.start..r.end],
    };
}

/// Draws the list into `page`, doing what its keys, drags and dropdowns
/// ask; `text_id` is the text's, whose focus the list takes while shown.
pub fn build(v: *View, f: *zui.Ui.Frame, page: Rect, text_id: zui.Id) !void {
    const s = &v.rebase_list;
    const w = zui.widgets;
    const c = f.theme.colors;
    const sc = f.scale;
    try f.draw(.{ .rect = .{ .bounds = page, .color = c.background } });
    const pad = @round(f.theme.spacing.md * sc);
    const ch = w.controlHeight(f);
    var rs = try rows(v);
    var commits: usize = 0;
    for (rs) |r| commits += @intFromBool(r.kind == .commit);

    // The header: what it is, how to use it, the text.
    const head: Rect = .{ .x = page.x + pad, .y = page.y + pad, .w = @max(0, page.w - 2 * pad), .h = ch };
    const bw = @min(@round(120 * sc), head.w / 3);
    if (try w.button(f, @src(), .{ .x = head.x + head.w - bw, .y = head.y, .w = bw, .h = ch }, "Edit as Text", .{ .variant = .flat })) try toggle(v);
    const title = try std.fmt.allocPrint(f.arena, "Rebase: {d} commit{s}. p, r, e, s, f, d set the command; Alt+Up and Alt+Down or a drag move a row.", .{ commits, if (commits == 1) "" else "s" });
    try w.label(f, .{ .x = head.x, .y = head.y, .w = @max(0, head.w - bw - pad), .h = ch }, title, .{ .color = c.text_muted });
    var top = head.y + ch + pad;
    if (s.parsed.more) {
        const more = try std.fmt.allocPrint(f.arena, "Only the first {d} lines are shown here; the rest in the text.", .{todo.max_rows});
        try w.label(f, .{ .x = head.x, .y = top, .w = head.w, .h = ch }, more, .{ .color = c.text_muted });
        top += ch;
    }
    const list_rect: Rect = .{ .x = page.x, .y = top, .w = page.w, .h = @max(0, page.y + page.h - top) };

    var l = try w.beginList(f, @src(), list_rect, rs.len, &s.selected, .{ .label = "Rebase todo", .reorder = true, .row_h = 32 });
    const list_id = l.id;
    s.list_id = list_id;
    var picked: ?struct { row: usize, command: todo.Command } = null;
    const dw = @min(@round(110 * sc), page.w / 3);
    const iw = @round(80 * sc);
    while (l.next() catch |err| {
        _ = try l.end();
        return err;
    }) |row| {
        const r = rs[row.index];
        const node = &f.semantics.nodes.items[row.node];
        const rect = row.inner();
        // Copied: an edit below reads the text again before the frame's
        // nodes are read.
        node.label = try f.arena.dupe(u8, lineText(s, r));
        switch (r.kind) {
            .commit => |cm| {
                node.label = try std.fmt.allocPrint(f.arena, "{s} {s} {s}", .{ cm.command.name(), cm.id, cm.subject });
                var at: usize = @backingInt(cm.command);
                const dd: Rect = .{ .x = rect.x + pad, .y = rect.y + @round((rect.h - ch) / 2), .w = dw, .h = ch };
                const name = try std.fmt.allocPrint(f.arena, "Command for {s} {s}", .{ cm.id, cm.subject });
                if (try w.dropdown(f, @src(), dd, &todo.names, &at, .{ .key = row.index, .label = name })) picked = .{ .row = row.index, .command = @fromBackingInt(@intCast(at)) };
                const x = dd.x + dw + pad;
                const faces = f.faces;
                f.faces = v.faces;
                try w.label(f, .{ .x = x, .y = rect.y, .w = iw, .h = rect.h }, try f.arena.dupe(u8, cm.id), .{ .color = c.text_muted });
                f.faces = faces;
                try w.label(f, .{ .x = x + iw + pad, .y = rect.y, .w = @max(0, rect.x + rect.w - x - iw - 2 * pad), .h = rect.h }, try f.arena.dupe(u8, cm.subject), .{});
            },
            .other, .not_utf8 => {
                const x = rect.x + pad + dw + pad;
                try w.label(f, .{ .x = x, .y = rect.y, .w = @max(0, rect.x + rect.w - x - pad), .h = rect.h }, node.label, .{ .color = c.text_muted });
            },
        }
    }
    const res = try l.end();

    // The list holds the keys while it's shown, not the hidden text:
    // when the todo is first shown, and whenever the text is given them.
    if (s.focused_for != v.editor or f.input.?.focused == text_id) {
        f.focus(list_id);
        s.focused_for = v.editor;
    }
    if (picked) |p| {
        s.selected = p.row;
        try setCommand(v, p.row, p.command);
        f.redrawIn(0);
    }
    if (res.moved) |m| {
        // The list moved its selection to the row's new place already.
        try moveRow(v, m.from, m.to);
        f.redrawIn(0);
    }
    for (f.events, 0..) |e, k| {
        if (e != .key or !e.key.pressed or k >= f.targets.len or f.targets[k] != list_id) continue;
        const m = e.key.mods;
        if (m.ctrl or m.super) continue;
        rs = try rows(v);
        if (s.selected >= rs.len) continue;
        if (m.alt and !m.shift) switch (e.key.sym) {
            .up => if (s.selected > 0) try moveRow(v, s.selected, s.selected - 1),
            .down => if (s.selected + 1 < rs.len) try moveRow(v, s.selected, s.selected + 1),
            else => continue,
        } else if (!m.alt and !m.shift) {
            const letter: u8 = switch (e.key.sym) {
                .p => 'p',
                .r => 'r',
                .e => 'e',
                .s => 's',
                .f => 'f',
                .d => 'd',
                else => continue,
            };
            const cmd = todo.Command.ofKey(letter) orelse continue;
            try setCommand(v, s.selected, cmd);
        } else continue;
        f.redrawIn(0);
    }
}
