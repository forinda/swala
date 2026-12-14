// SPDX-License-Identifier: MIT

//! The Welcome tab (#122): what swala shows with nothing opened yet, as
//! other editors do (VS Code's Welcome, Zed's, GNOME Builder's): the
//! logo, name and version; Start, the ways in (New File, Open File…,
//! Open Folder…, Go to File, Command Palette), each with the keys the
//! keymap binds to it; and the folders and files opened lately
//! (recent.zig), a folder opening as the project. Every entry is a link
//! (Tab moves through them, Enter or a click follows one); each section
//! a group named by its title for screen readers.
// ponytail: zui has no heading role yet; sections are named groups.

const std = @import("std");
const zui = @import("zui");
const build_options = @import("build_options");
const keymap = @import("../keymap.zig");
const Recent = @import("../recent.zig").Recent;
const View = @import("../view.zig").View;

/// The ways in, in order.
pub const start = [_]struct { label: []const u8, action: keymap.Action }{
    .{ .label = "New File", .action = .new_file },
    .{ .label = "Open File…", .action = .open_file },
    .{ .label = "Open Folder…", .action = .open_folder },
    .{ .label = "Go to File", .action = .quick_open },
    .{ .label = "Command Palette", .action = .open_palette },
};

/// What the page was asked to do this frame.
pub const Choice = union(enum) {
    action: keymap.Action,
    /// An entry of `View.recent`, by index.
    recent: usize,
};

const logo_svg = @embedFile("logo");

/// The page in `rect`; the first entry followed this frame, if any.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, km: *const keymap.Keymap, recent: *const Recent) !?Choice {
    try f.add(.{ .rect = .{ .rect = rect, .color = f.theme.colors.background } });
    if (f.faces.len == 0) return null;
    try f.add(.{ .push_clip = rect });
    defer f.add(.pop_clip) catch {};
    const s = f.scale;
    const body = f.theme.text.body * s;
    const line = @ceil(zui.text.lineMetricsFor(f.faces, "Ag", body).height) + 6 * s;
    const x = rect.x + 48 * s;
    const w = @max(0, rect.w - 96 * s);
    var y = rect.y + 32 * s;
    var choice: ?Choice = null;

    // The logo, then the name and version beside it.
    const logo = 48 * s;
    if (zui.media.svg.parse(f.arena, logo_svg, .{})) |doc| {
        try doc.draw(.{ .x = x, .y = y, .w = logo, .h = logo }, f);
    } else |_| {}
    const title_size = f.theme.text.title * s;
    const name_h = @ceil(zui.text.lineMetricsFor(f.faces, "Ag", title_size).height);
    try zui.widgets.label(f, .{ .x = x + logo + 16 * s, .y = y + (logo - name_h - line) / 2, .w = w, .h = name_h }, "swala", .{ .size = f.theme.text.title });
    try zui.widgets.label(f, .{ .x = x + logo + 16 * s, .y = y + (logo - name_h - line) / 2 + name_h, .w = w, .h = line }, "Version " ++ build_options.version, .{ .color = f.theme.colors.text_muted });
    y += logo + 24 * s;

    try beginSection(f, x, &y, w, line, start.len, "Start");
    for (start, 0..) |it, i| {
        var buf: [64]u8 = undefined;
        const keys = km.shortcut(&buf, @tagName(it.action)) orelse "";
        const text = if (keys.len > 0) try std.fmt.allocPrint(f.arena, "{s}  {s}", .{ it.label, keys }) else it.label;
        if (try link(f, .{ .x = x, .y = y, .w = w, .h = line }, text, it.label.len, i) and choice == null) choice = .{ .action = it.action };
        y += line;
    }
    f.endNode();

    // Folders, then files, each most recent first.
    for ([_]@import("../recent.zig").Kind{ .folder, .file }) |kind| {
        var count: usize = 0;
        for (recent.items()) |*e| count += @intFromBool(e.kind == kind);
        if (count == 0) continue;
        y += line / 2;
        try beginSection(f, x, &y, w, line, count, if (kind == .folder) "Recent Folders" else "Recent Files");
        defer f.endNode();
        for (recent.items(), 0..) |*e, i| {
            if (e.kind != kind) continue;
            const path = e.path();
            const name = std.fs.path.basename(path);
            const dir = std.fs.path.dirname(path) orelse "";
            const text = try std.fmt.allocPrint(f.arena, "{s}  {s}", .{ name, dir });
            if (try link(f, .{ .x = x, .y = y, .w = w, .h = line }, text, name.len, start.len + i) and choice == null) choice = .{ .recent = i };
            y += line;
        }
    }
    return choice;
}

/// A section's title, then its group of `n` entries begun (the
/// caller ends it).
fn beginSection(f: *zui.Ui.Frame, x: f32, y: *f32, w: f32, line: f32, n: usize, text: []const u8) !void {
    try zui.widgets.label(f, .{ .x = x, .y = y.*, .w = w, .h = line }, text, .{ .color = f.theme.colors.text_muted });
    y.* += line;
    try f.beginNode(.{ .role = .group, .label = text, .bounds = .{ .x = x, .y = y.*, .w = w, .h = line * @as(f32, @floatFromInt(n)) } });
}

/// `text` whose first `n` bytes are a link, the rest muted (keys, a
/// folder); true when followed.
fn link(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, text: []const u8, n: usize, key: usize) !bool {
    const spans = [_]zui.widgets.RichSpan{
        .{ .start = 0, .end = @intCast(n), .link = text[0..n] },
        .{ .start = @intCast(n), .end = @intCast(text.len), .color = f.theme.colors.text_muted },
    };
    const r = try zui.widgets.richLabel(f, @src(), rect, text, spans[0..if (n < text.len) 2 else 1], .{ .key = key });
    return r.activated.len > 0;
}
