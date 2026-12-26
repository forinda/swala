// SPDX-License-Identifier: MIT

//! A change against HEAD shown in place (#419): a change bar clicked, or
//! `show_change`, opens a block under the change's first line with HEAD's
//! lines (read-only, − and the removed color, syntax colored), a header
//! saying which change it is and what it replaced, Previous and Next
//! change, Roll back, Stage, Open diff and Hide. The text moves down to
//! make room: `View.Geometry`'s gap. Escape, Hide or an edit in the change
//! closes it.
//!
//! Design: board D of the swala design canvas's "Source control" page.

const std = @import("std");
const zui = @import("zui");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const diff = @import("../git/diff.zig");
const diff_view = @import("diff_view.zig");

/// HEAD's lines shown at most; past them a row says how many more.
pub const max_old = 40;

/// The change shown: its place in the hunks, HEAD's side of it, and the
/// text's change count when it opened (any edit closes it).
// ponytail: an edit anywhere closes it, not only one in the change; an
// edit's range checked against the change's lines would keep it open.
pub const Block = struct {
    k: u32,
    a: u32,
    a_len: u32,
    changes: usize,
};

/// Opens the block at change `k` (of the shown file's hunks).
pub fn open(v: *View, k: u32) void {
    const hunks = v.git_marks.hunks;
    if (k >= hunks.len) return;
    const h = hunks[k];
    v.change_block = .{ .k = k, .a = h.a, .a_len = h.a_len, .changes = v.editor.buffer.changes };
}

/// The block's change now, or null (closed) once the text was edited or
/// the change is gone.
pub fn sync(v: *View) ?diff.Hunk {
    const blk = v.change_block orelse return null;
    const m = &v.git_marks;
    if (v.editor.buffer.changes != blk.changes or blk.k >= m.hunks.len or m.hunks[blk.k].a != blk.a or m.hunks[blk.k].a_len != blk.a_len) {
        v.change_block = null;
        return null;
    }
    return m.hunks[blk.k];
}

/// The line the block goes under: the change's first, or for lines
/// deleted the one above where they were.
pub fn lineOf(h: diff.Hunk, count: usize) usize {
    const line = if (h.b_len == 0) h.b -| 1 else h.b;
    return @min(line, count -| 1);
}

/// The header's height.
pub fn headerHeight(f: *const zui.Ui.Frame, line_h: f32) f32 {
    return @max(line_h, zui.widgets.controlHeight(f));
}

/// The block's height for change `h`.
pub fn height(f: *const zui.Ui.Frame, line_h: f32, h: diff.Hunk) f64 {
    const shown = @min(h.a_len, max_old);
    const more: u32 = @intFromBool(h.a_len > max_old);
    return headerHeight(f, line_h) + @as(f64, @floatFromInt(shown + more)) * line_h;
}

/// "Change 2 of 3 · 2 lines from the last commit, replaced by 6".
fn headerText(arena: std.mem.Allocator, k: usize, n: usize, h: diff.Hunk) ![]const u8 {
    const plural = struct {
        fn s(x: u32) []const u8 {
            return if (x == 1) "" else "s";
        }
    }.s;
    return if (h.a_len == 0)
        std.fmt.allocPrint(arena, "Change {d} of {d} · {d} line{s} added", .{ k + 1, n, h.b_len, plural(h.b_len) })
    else if (h.b_len == 0)
        std.fmt.allocPrint(arena, "Change {d} of {d} · {d} line{s} from the last commit, deleted", .{ k + 1, n, h.a_len, plural(h.a_len) })
    else
        std.fmt.allocPrint(arena, "Change {d} of {d} · {d} line{s} from the last commit, replaced by {d}", .{ k + 1, n, h.a_len, plural(h.a_len), h.b_len });
}

/// What a button asked.
pub const Act = enum { previous, next, roll_back, stage, open_diff, hide };

/// Draws the block for change `h` at `rect` (the text view's width, the
/// gap's height and place), HEAD's lines at `text_x` as the text's.
pub fn draw(v: *View, f: *zui.Ui.Frame, metrics: view_mod.Metrics, rect: zui.DrawList.Rect, text_x: f32, h: diff.Hunk) !?Act {
    const blk = v.change_block orelse return null;
    const c = f.theme.colors;
    const dc = @import("../diff_colors.zig").resolve(v.diff_colors, f.theme);
    const n = v.git_marks.hunks.len;
    const head_h = headerHeight(f, metrics.line_h);
    const name = try std.fmt.allocPrint(f.arena, "Change {d} of {d}", .{ blk.k + 1, n });
    // Clicks in it aren't the text's.
    _ = try f.interact(f.id(@src(), 0), rect, .{ .click = true });
    try f.beginNode(.{ .role = .region, .label = name, .bounds = rect });
    defer f.endNode();
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    const rule = @max(1, @round(f.scale));
    try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rule }, .color = c.border } });
    try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = rect.y + rect.h - rule, .w = rect.w, .h = rule }, .color = c.border } });
    // The header: what it is on the left, its buttons on the right.
    const pad = @round(8 * f.scale);
    var asked: ?Act = null;
    var x = rect.x + rect.w - pad / 2;
    // Previous, Next and Hide as icons (named), at the right end.
    const Icon = struct { icon: zui.icons.Icon, name: []const u8, act: Act };
    const icons = [_]Icon{
        .{ .icon = zui.icons.lucide.x, .name = "Hide the old lines", .act = .hide },
        .{ .icon = zui.icons.lucide.chevron_down, .name = "Next change", .act = .next },
        .{ .icon = zui.icons.lucide.chevron_up, .name = "Previous change", .act = .previous },
    };
    for (icons, 0..) |ic, i| {
        x -= head_h;
        if (try zui.widgets.iconButton(f, @src(), .{ .x = x, .y = rect.y, .w = head_h, .h = head_h }, ic.icon, ic.name, .{ .key = i })) asked = ic.act;
    }
    // Roll back, Stage, Open diff as flat text, while they fit.
    const Btn = struct { text: []const u8, act: Act, color: ?zui.Color = null };
    const buttons = [_]Btn{
        .{ .text = "Roll back", .act = .roll_back, .color = dc.removed },
        .{ .text = "Stage", .act = .stage, .color = c.accent },
        .{ .text = "Open diff", .act = .open_diff },
    };
    var i: usize = buttons.len;
    const small = f.theme.text_sizes.caption;
    while (i > 0) {
        i -= 1;
        const btn = buttons[i];
        const w = @ceil(zui.text.width(f.faces, btn.text, small * f.scale)) + 2 * pad;
        if (x - w < rect.x + rect.w / 4) break;
        x -= w;
        const style: zui.Style = if (btn.color) |col| .{ .colors = .{ .text = diff_view.flatInk(f.theme, col) } } else .{};
        if (try zui.widgets.button(f, @src(), .{ .x = x, .y = rect.y, .w = w, .h = head_h }, btn.text, .{ .key = i, .variant = .flat, .style = style })) asked = btn.act;
    }
    try zui.widgets.label(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, x - rect.x - 2 * pad), .h = head_h }, try headerText(f.arena, blk.k, n, h), .{ .size = small, .color = c.text_muted });
    // HEAD's lines, as the diff view draws them, with − before.
    const base = v.git_marks.base orelse return asked;
    const removed_bg = dc.removed_line;
    const shown = @min(h.a_len, max_old);
    var y = rect.y + head_h;
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};
    for (0..shown) |j| {
        const row: zui.DrawList.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = metrics.line_h };
        try f.draw(.{ .rect = .{ .bounds = row, .color = removed_bg } });
        const baseline = @round(y + metrics.lead + metrics.m.ascent);
        // The sign in the margin left of the text, where the gutter ends.
        try zui.text.run.draw(&f.list, f.arena, try f.textRun(v.faces, "−", metrics.size, .ltr), rect.x + metrics.digit / 4, baseline, dc.removed);
        const text = try diff_view.drawOldLine(v, f, metrics, base, h.a + @as(u32, @intCast(j)), text_x, baseline, rect.x + metrics.digit, rect.x + rect.w);
        try f.describe(.{ .role = .label, .label = try std.fmt.allocPrint(f.arena, "− {s}", .{text}), .bounds = row });
        y += metrics.line_h;
    }
    if (h.a_len > max_old)
        try zui.widgets.label(f, .{ .x = text_x, .y = y, .w = rect.w, .h = metrics.line_h }, try std.fmt.allocPrint(f.arena, "… {d} more lines", .{h.a_len - max_old}), .{ .size = small, .color = c.text_muted });
    return asked;
}

/// The caret to change `k`'s first line (as `hunkAtCaret` finds it), and
/// kept in view.
fn caretTo(v: *View, k: u32) !void {
    const h = v.git_marks.hunks[k];
    const count = v.lines.count();
    const line = if (h.b_len == 0) @min(h.b, count -| 1) else h.b;
    const at = if (line < count) v.lines.start(line) else v.editor.buffer.len();
    try v.run(.{ .select = .{ .tail = at, .head = at } });
    v.reveal_editor = v.editor;
}

/// Does what the block's button `a` asked.
pub fn act(v: *View, a: Act) !void {
    const blk = v.change_block orelse return;
    const n: u32 = @intCast(v.git_marks.hunks.len);
    if (blk.k >= n) return;
    switch (a) {
        .previous, .next => {
            const k = if (a == .next) (blk.k + 1) % n else (blk.k + n - 1) % n;
            open(v, k);
            try caretTo(v, k);
        },
        .roll_back => {
            try caretTo(v, blk.k);
            try @import("input.zig").revertChange(v);
            v.change_block = null;
        },
        .stage => {
            try caretTo(v, blk.k);
            try @import("stage.zig").stageChange(v);
        },
        .open_diff => {
            // An inactive group's block: that group made active once the
            // others are drawn, so the diff is of its file (#478 review).
            if (v.drawing_other) v.group_wanted = v.group;
            v.diff_view.open(v.git_marks.hunks[blk.k].b);
            v.change_block = null;
        },
        .hide => v.change_block = null,
    }
}
