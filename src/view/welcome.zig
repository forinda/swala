// SPDX-License-Identifier: MIT

//! The Welcome tab (#122): what swala shows with nothing opened yet, as
//! other editors do (VS Code's Welcome, Zed's, GNOME Builder's): the
//! logo, name and version; Start, the ways in (New File, Open File…,
//! Open Folder…, Go to File, Command Palette), each with the keys the
//! keymap binds to it, in one centred column; and the folders and files opened lately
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
    /// A recent folder (by index) to open in a new window (#552).
    recent_window: usize,
    /// swala's repository, to open in the browser.
    website,
};

/// swala's home: its repository.
pub const website = "https://github.com/forinda/swala";

pub const logo_svg = @embedFile("logo");

/// The page in `rect`, centred as Neovim's intro and Zed's welcome
/// page are: the logo, name and version over one column of entries,
/// each a link on the left and its keys (or folder) on the right. The
/// first entry followed this frame, if any.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, km: *const keymap.Keymap, recent: *const Recent, windows: bool) !?Choice {
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.background } });
    if (f.faces.len == 0) return null;
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};
    const s = f.scale;
    const body = f.theme.text_sizes.body * s;
    const line = @ceil(zui.text.lineMetricsFor(f.faces, "Ag", body).height) + 8 * s;
    const title_size = f.theme.text_sizes.title * s;
    const name_h = @ceil(zui.text.lineMetricsFor(f.faces, "Ag", title_size).height);
    const logo = 64 * s;

    // The column, and the page's height to centre it.
    const w = @min(@max(0, rect.w - 64 * s), 480 * s);
    const x = rect.x + (rect.w - w) / 2;
    var sections: [2]usize = .{ 0, 0 };
    for (recent.items()) |*e| sections[@intFromBool(e.kind == .file)] += 1;
    const gap = 32 * s; // a separator's room
    var h = logo + 12 * s + name_h + 2 * line + gap + line * @as(f32, start.len + 1);
    for (sections) |n| if (n > 0) {
        h += gap + line * (@as(f32, @floatFromInt(n)) + 1);
    };
    var y = rect.y + @max(32 * s, (rect.h - h) / 2);
    var choice: ?Choice = null;

    if (zui.media.svg.parse(f.arena, logo_svg, .{})) |doc| {
        try doc.draw(.{ .x = rect.x + (rect.w - logo) / 2, .y = y, .w = logo, .h = logo }, f);
    } else |_| {}
    y += logo + 12 * s;
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = name_h }, "swala", .{ .size = f.theme.text_sizes.title, .@"align" = .center });
    y += name_h;
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = line }, "Version " ++ build_options.version, .{ .color = f.theme.colors.text_muted, .@"align" = .center });
    y += line;
    {
        const text = website["https://".len..];
        const tw = @min(w, zui.text.width(f.faces, text, body) + 2 * s);
        const spans = [_]zui.widgets.RichSpan{.{ .start = 0, .end = text.len, .link = website }};
        const r = try zui.widgets.richLabel(f, @src(), .{ .x = x + (w - tw) / 2, .y = y + 4 * s, .w = tw, .h = line - 8 * s }, text, &spans, .{});
        if (r.activated.len > 0) choice = .website;
        y += line;
    }
    try separator(f, x, &y, w, gap);

    try beginSection(f, x, &y, w, line, start.len, "Start");
    for (start, 0..) |it, i| {
        var buf: [64]u8 = undefined;
        const keys = km.shortcut(&buf, @tagName(it.action)) orelse "";
        if (try entry(f, .{ .x = x, .y = y, .w = w, .h = line }, it.label, keys, i) and choice == null) choice = .{ .action = it.action };
        y += line;
    }
    f.endNode();

    // Folders, then files, each most recent first.
    for ([_]@import("../recent.zig").Kind{ .folder, .file }, sections) |kind, count| {
        if (count == 0) continue;
        try separator(f, x, &y, w, gap);
        try beginSection(f, x, &y, w, line, count, if (kind == .folder) "Recent Folders" else "Recent Files");
        defer f.endNode();
        for (recent.items(), 0..) |*e, i| {
            if (e.kind != kind) continue;
            const path = e.path();
            const dir = std.fs.path.dirname(path) orelse "";
            // A folder's "Open in New Window" button at the row's end.
            const btn = if (windows and kind == .folder) line else 0;
            const name = std.fs.path.basename(path);
            if (try entry(f, .{ .x = x, .y = y, .w = w - btn, .h = line }, name, dir, start.len + i) and choice == null) choice = .{ .recent = i };
            if (btn > 0) {
                // Named with its folder too: two `src`s read apart.
                const said = try std.fmt.allocPrint(f.arena, "Open {s} ({s}) in New Window", .{ name, dir });
                const r: zui.DrawList.Rect = .{ .x = x + w - btn, .y = y, .w = btn, .h = line };
                if (try zui.widgets.iconButton(f, @src(), r, zui.icons.lucide.app_window_plus, said, .{ .key = start.len + i, .variant = .flat }) and choice == null) choice = .{ .recent_window = i };
                try zui.widgets.tooltip(f, @src(), r, "Open in New Window", .{ .key = start.len + i });
            }
            y += line;
        }
    }
    return choice;
}

/// A line across the column, in the middle of `gap`.
fn separator(f: *zui.Ui.Frame, x: f32, y: *f32, w: f32, gap: f32) !void {
    try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = @round(y.* + gap / 2), .w = w, .h = @max(1, @round(f.scale)) }, .color = f.theme.colors.border.fade(0.5) } });
    y.* += gap;
}

/// A section's title, then its group of `n` entries begun (the
/// caller ends it).
fn beginSection(f: *zui.Ui.Frame, x: f32, y: *f32, w: f32, line: f32, n: usize, text: []const u8) !void {
    try zui.widgets.label(f, .{ .x = x, .y = y.*, .w = w, .h = line }, text, .{ .color = f.theme.colors.text_muted });
    y.* += line;
    try f.beginNode(.{ .role = .group, .label = text, .bounds = .{ .x = x, .y = y.*, .w = w, .h = line * @as(f32, @floatFromInt(n)) } });
}

/// A link `name` on the left of `rect`, `detail` (keys, a folder)
/// muted on the right in what's left; true when followed.
pub fn entry(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, name: []const u8, detail: []const u8, key: usize) !bool {
    const size = f.theme.text_sizes.body * f.scale;
    const name_w = @min(rect.w, zui.text.width(f.faces, name, size) + 2 * f.scale);
    const spans = [_]zui.widgets.RichSpan{.{ .start = 0, .end = @intCast(name.len), .link = name }};
    const r = try zui.widgets.richLabel(f, @src(), .{ .x = rect.x, .y = rect.y + 4 * f.scale, .w = name_w, .h = rect.h - 8 * f.scale }, name, &spans, .{ .key = key });
    const gap = 24 * f.scale;
    if (detail.len > 0 and rect.w > name_w + gap)
        try zui.widgets.label(f, .{ .x = rect.x + name_w + gap, .y = rect.y, .w = rect.w - name_w - gap, .h = rect.h }, detail, .{ .color = f.theme.colors.text_muted, .@"align" = .end });
    return r.activated.len > 0;
}
