// SPDX-License-Identifier: MIT

//! Blame annotations in the gutter (#577), as an editor's "Annotate":
//! with `toggle_blame_annotations` a column left of the line numbers
//! names each line's author and date from the file's blame
//! (`blaming.zig`), lines of one commit grouped (the first one named, a
//! flat button opening the commit; the rest a bar), each shaded by its
//! commit's age among the file's (newer warmer: the theme's muted text
//! toward its warning color, raised to 3:1 on the background).

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const blaming = @import("blaming.zig");
const blame = @import("../git/blame.zig");

/// The column's width in digits.
pub const columns = 22;

/// The column's width: none while off.
pub fn width(v: *View, digit: f32) f32 {
    return if (v.blame_annotations) @round(columns * digit) else 0;
}

/// `toggle_blame_annotations`.
pub fn toggle(v: *View) !void {
    v.blame_annotations = !v.blame_annotations;
    v.say(.info, "Blame annotations {s}.", .{if (v.blame_annotations) "on" else "off"});
}

/// Draws the column in `rect` for lines `first`..`end`, line `i`'s top
/// at `top(i)`.
pub fn draw(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, first: usize, end: usize, line0: f64, line_h: f32, size: f32) !void {
    if (!v.blame_annotations or rect.w <= 0) return;
    const s = v.blame orelse return;
    const got = if (s.got) |*g| g else {
        try zui.widgets.label(f, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = line_h }, if (s.missing) "Not in git" else "Reading blame…", .{ .size = size * 0.9, .color = f.theme.colors.text_muted });
        return;
    };
    var oldest: i64 = std.math.maxInt(i64);
    var newest: i64 = std.math.minInt(i64);
    for (got.commits) |c| {
        oldest = @min(oldest, c.time);
        newest = @max(newest, c.time);
    }
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};
    const bg = f.theme.colors.background;
    const bar_w = @max(2, @round(3 * f.scale));
    var prev: ?At = null;
    for (first..end) |line| {
        const at = try blaming.commitAt(v, line) orelse {
            prev = null;
            continue;
        };
        const y: f32 = @floatCast(line0 + v.geometry.below(line));
        const shade = switch (at) {
            .uncommitted => f.theme.colors.accent,
            .commit => |c| ageColor(f, c.time, oldest, newest),
        };
        try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = y, .w = bar_w, .h = line_h }, .color = theme.raised(shade, bg, 3) } });
        const same = if (prev) |p| p.eql(at) else false;
        prev = .of(at);
        if (same and line != first) continue;
        const label = try labelOf(f.arena, s, at);
        if (try zui.widgets.button(f, @src(), .{ .x = rect.x + bar_w + 2, .y = y, .w = rect.w - bar_w - 4, .h = line_h }, label, .{ .key = line, .variant = .flat, .style = .{ .text_size = size * 0.9, .padding = 2 } })) switch (at) {
            .commit => |c| blaming.openCommit(v, c.oid),
            .uncommitted => v.say(.info, "Line {d} isn't committed yet.", .{line + 1}),
        };
    }
}

const theme = @import("../theme.zig");

/// A line's blame, comparable to the next line's.
const At = union(enum) {
    commit: @import("../git/object.zig").Oid,
    uncommitted,

    fn of(a: blaming.At) At {
        return switch (a) {
            .commit => |c| .{ .commit = c.oid },
            .uncommitted => .uncommitted,
        };
    }

    fn eql(x: At, y: blaming.At) bool {
        const o = of(y);
        return switch (x) {
            .uncommitted => o == .uncommitted,
            .commit => |c| o == .commit and std.mem.eql(u8, &c, &o.commit),
        };
    }
};

/// "Ada · 2 days ago", the author cut to fit.
pub fn labelOf(a: std.mem.Allocator, s: *const blaming.State, at: blaming.At) ![]const u8 {
    return switch (at) {
        .uncommitted => "You · not committed",
        .commit => |c| try std.fmt.allocPrint(a, "{s} · {s}", .{ cutTo(c.author, 10), blaming.ago(a, s, c) }),
    };
}

fn cutTo(t: []const u8, n: usize) []const u8 {
    if (t.len <= n) return t;
    var k = n;
    while (k > 0 and t[k] & 0xC0 == 0x80) k -= 1;
    return t[0..k];
}

/// The muted text color toward the warning color as `time` nears the
/// newest of the file's commits.
fn ageColor(f: *zui.Ui.Frame, time: i64, oldest: i64, newest: i64) zui.Color {
    const span = newest -| oldest;
    const t: f32 = if (span <= 0) 1 else @floatCast(@as(f64, @floatFromInt(time -| oldest)) / @as(f64, @floatFromInt(span)));
    return zui.Color.mix(f.theme.colors.text_muted, f.theme.colors.warningColor(), std.math.clamp(t, 0, 1));
}
