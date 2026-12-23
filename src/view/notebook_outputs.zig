// SPDX-License-Identifier: MIT

//! A code cell's outputs under it in the notebook view (#320): each as
//! its text, in the editor's font, one line at a time and only the lines
//! in view; read by screen readers as a group "Output N of cell M" whose
//! value is the text.

const std = @import("std");
const zui = @import("zui");
const nbm = @import("../notebook.zig");
const View = @import("../view.zig").View;
const Rect = zui.DrawList.Rect;

/// Lines of one output shown, at most; the rest said in a line.
pub const max_lines = 5000;
/// Bytes of an output a screen reader is given, at most.
pub const max_read = 64 << 10;

/// What the view keeps of outputs: nothing yet.
pub const Cache = struct {
    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        _ = c;
        _ = gpa;
    }
    pub fn clear(c: *Cache, gpa: std.mem.Allocator) void {
        _ = c;
        _ = gpa;
    }
};

/// The text of `t` as a screen reader and an agent get it.
pub fn plainText(arena: std.mem.Allocator, t: []const u8) error{OutOfMemory}![]const u8 {
    return arena.dupe(u8, t[0..@min(t.len, max_read)]);
}

fn rowH(v: *const View, f: *zui.Ui.Frame) f32 {
    return @ceil(zui.text.lineMetrics(v.faces[0].font, f.theme.text_sizes.body * f.scale).height);
}

fn linesOf(t: []const u8) usize {
    if (t.len == 0) return 0;
    const n = std.mem.count(u8, t, "\n") + @intFromBool(t[t.len - 1] != '\n');
    return @min(n, max_lines + 1);
}

/// The height cell `c`'s outputs take `w` wide.
pub fn height(v: *const View, f: *zui.Ui.Frame, cache: *Cache, c: *const nbm.Cell, w: f32) error{OutOfMemory}!f32 {
    _ = cache;
    _ = w;
    if (c.kind != .code or c.outputs.items.len == 0) return 0;
    const row = rowH(v, f);
    const pad = @round(f.theme.spacing.sm * f.scale);
    var h: f32 = 0;
    for (c.outputs.items) |o| h += @as(f32, @floatFromInt(@max(linesOf(o.text), 1))) * row + pad;
    return h + pad;
}

/// Cell `c`'s outputs drawn in `r` (only the lines in the clip).
/// `clip`: the part of the window in view.
pub fn draw(v: *const View, f: *zui.Ui.Frame, cache: *Cache, c: *const nbm.Cell, index: usize, r: Rect, clip: Rect) !void {
    _ = cache;
    if (c.kind != .code or c.outputs.items.len == 0) return;
    const row = rowH(v, f);
    const pad = @round(f.theme.spacing.sm * f.scale);
    const size = f.theme.text_sizes.body * f.scale;
    var y = r.y + pad;
    for (c.outputs.items, 0..) |o, k| {
        const n = @max(linesOf(o.text), 1);
        const h = @as(f32, @floatFromInt(n)) * row;
        const box: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = h };
        const label = try std.fmt.allocPrint(f.arena, "Output {d} of cell {d}", .{ k + 1, index + 1 });
        try f.describe(.{ .role = .document, .label = label, .value = try plainText(f.arena, o.text), .bounds = box, .read_only = true, .multiline = true });
        var it = std.mem.splitScalar(u8, o.text, '\n');
        var line_y = y;
        var shown: usize = 0;
        while (it.next()) |line| : (shown += 1) {
            if (shown >= max_lines) break;
            if (line_y > clip.y + clip.h) break;
            if (line_y + row >= clip.y) {
                const m = zui.text.lineMetrics(v.faces[0].font, size);
                try zui.text.run.drawColored(&f.list, f.arena, try f.textRun(v.faces, line, size, .ltr), r.x, line_y + m.ascent, f.theme.colors.text, &.{}, clip.x, clip.x + clip.w);
            }
            line_y += row;
        }
        y += h + pad;
    }
}
