// SPDX-License-Identifier: MIT

//! Merge conflicts in the text shown (#429): its blocks (`conflicts.zig`),
//! found again when the text changes; on each block's `<<<<<<<` line,
//! after its text, flat buttons Accept current, Accept incoming, Accept
//! both and Compare (a group "Conflict 2 of 3"), as VS Code's code lenses
//! over a conflict. Accepting runs the editor's `accept_*` command at the
//! block: one undo step. Compare shows the two sides in the diff view,
//! Split. The tinting is `text_pane.zig`'s, the gutter's bars `markers`'.
//!
//! Spec: https://git-scm.com/docs/git-merge#_how_conflicts_are_presented
// ponytail: the buttons go on the marker line, after its label, not on
// a row of their own above the block (a gap per block in the text's
// geometry, `View.Geometry` has one); past the view's right edge they
// are cut, the commands and keys still there.

const std = @import("std");
const zui = @import("zui");
const conflicts = @import("../conflicts.zig");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Editor = @import("../Editor.zig");

/// The text shown's blocks, found again when it changed since.
pub fn of(v: *View) []const conflicts.Conflict {
    const c = &v.conflicts;
    const b = &v.editor.buffer;
    const serial = v.openingSerial();
    if (c.owner != @as(*const anyopaque, v.editor) or c.serial != serial or c.changes != b.changes) {
        conflicts.find(v.editor.gpa, &b.text, &c.list) catch {
            c.list.clearRetainingCapacity();
            c.owner = null;
            return &.{};
        };
        c.owner = v.editor;
        c.serial = serial;
        c.changes = b.changes;
    }
    return c.list.items;
}

/// What a block's button asked.
pub const Act = enum { current, incoming, both, compare };

/// A block's buttons to draw: block `k`, its first line's top `y` and
/// where its text ends, `x`.
pub const Row = struct { k: usize, y: f32, x: f32 };

/// Draws the buttons of `rows` in `view` (the text's), each row `line_h`
/// high; does what one asked.
pub fn drawActions(v: *View, f: *zui.Ui.Frame, view: zui.DrawList.Rect, line_h: f32, rows: []const Row) !void {
    const list = of(v);
    const Btn = struct { text: []const u8, act: Act };
    const buttons = [_]Btn{
        .{ .text = "Accept current", .act = .current },
        .{ .text = "Accept incoming", .act = .incoming },
        .{ .text = "Accept both", .act = .both },
        .{ .text = "Compare", .act = .compare },
    };
    const small = f.theme.text_sizes.caption;
    const pad = @round(6 * f.scale);
    var asked: ?struct { k: usize, act: Act } = null;
    try f.draw(.{ .push_clip = view });
    defer f.draw(.pop_clip) catch {};
    for (rows) |r| {
        if (r.k >= list.len) continue;
        const name = try std.fmt.allocPrint(f.arena, "Conflict {d} of {d}", .{ r.k + 1, list.len });
        var x = @max(r.x, view.x);
        const room = view.x + view.w;
        var w_all: f32 = 0;
        for (buttons) |btn| w_all += @ceil(zui.text.width(f.faces, btn.text, small * f.scale)) + 2 * pad;
        try f.beginNode(.{ .role = .group, .label = name, .bounds = .{ .x = x, .y = r.y, .w = @max(0, @min(w_all, room - x)), .h = line_h } });
        defer f.endNode();
        for (buttons, 0..) |btn, i| {
            const w = @ceil(zui.text.width(f.faces, btn.text, small * f.scale)) + 2 * pad;
            if (x + w > room) break;
            if (try zui.widgets.button(f, @src(), .{ .x = x, .y = r.y, .w = w, .h = line_h }, btn.text, .{ .key = r.k * buttons.len + i, .variant = .flat, .style = .{ .text_size = small, .padding = 6 } })) asked = .{ .k = r.k, .act = btn.act };
            x += w;
        }
    }
    if (asked) |a| try act(v, f, a.k, a.act);
}

/// Does what block `k`'s button `a` asked: the caret to the block, then
/// its `accept_*` (one undo step), or Compare.
pub fn act(v: *View, f: *zui.Ui.Frame, k: usize, a: Act) !void {
    const list = of(v);
    if (k >= list.len) return;
    const c = list[k];
    if (a == .compare) return compare(v, c, k, list.len);
    try v.run(.{ .select = .{ .tail = c.start, .head = c.start } });
    const cmd: Editor.Command = switch (a) {
        .current => .{ .accept_current = .{} },
        .incoming => .{ .accept_incoming = .{} },
        .both => .{ .accept_both = .{} },
        .compare => unreachable,
    };
    _ = v.runLocalSummary(f.arena, cmd) catch |e| if (Editor.refusal(e) == null) return e;
    v.focus_text = true;
}

/// The block at the caret (or the first after it) in the diff view, its
/// current side against its incoming one, Split: `compare_conflict`.
pub fn compareAtCaret(v: *View) !void {
    const list = of(v);
    if (list.len == 0) {
        v.say(.info, "No merge conflicts in this file.", .{});
        return;
    }
    const b = &v.editor.buffer;
    const caret = (try v.editor.selectionsOf(Editor.Buffer.local)).caret(b, 0);
    const k = conflicts.holding(list, caret) orelse for (list, 0..) |c, i| {
        if (c.start >= caret) break i;
    } else 0;
    try compare(v, list[k], k, list.len);
}

fn compare(v: *View, c: conflicts.Conflict, k: usize, n: usize) !void {
    const gpa = v.editor.gpa;
    const b = &v.editor.buffer;
    const cur = c.current();
    const inc = c.incoming();
    const ours = try b.text.dupe(gpa, cur[0], cur[1]);
    defer gpa.free(ours);
    const theirs = try b.text.dupe(gpa, inc[0], inc[1]);
    defer gpa.free(theirs);
    var raw: [2][64]u8 = undefined;
    const label = labelOf(b, c.start, "<<<<<<< ", &raw[0]);
    const in_label = labelOf(b, c.close, ">>>>>>> ", &raw[1]);
    var lb: [2][96]u8 = undefined;
    try v.diff_view.openCompare(gpa, ours, theirs, .{
        .k = @intCast(k),
        .n = @intCast(n),
        .line = @intCast(b.text.lineOf(c.start) orelse 0),
        .current = std.fmt.bufPrint(&lb[0], "Current · {s}", .{label}) catch "Current",
        .incoming = std.fmt.bufPrint(&lb[1], "Incoming · {s}", .{in_label}) catch "Incoming",
        .serial = v.openingSerial(),
    });
}

/// A marker line's label ("HEAD", "feature") in `out`, at most its
/// length, only printable ASCII kept (untrusted text); "" for none.
fn labelOf(b: *const Editor.Buffer, at: usize, marker: []const u8, out: []u8) []const u8 {
    var raw: [72]u8 = undefined;
    const got = b.text.copy(at, raw[0..@min(raw.len, marker.len + out.len)]);
    if (got.len <= marker.len) return "";
    var n: usize = 0;
    for (got[marker.len..]) |ch| {
        if (ch == '\n' or ch == '\r') break;
        if (ch < 0x20 or ch >= 0x7f) continue;
        out[n] = ch;
        n += 1;
    }
    return out[0..n];
}
