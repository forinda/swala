// SPDX-License-Identifier: MIT

//! Editor actions (#395): icon buttons at the end of an editor group's
//! tab strip for what the shown file can do, as VS Code's editor title
//! actions. Markdown's: the preview in the text's place (pressed while
//! it shows) and the preview to the side. More go in `actionsOf`.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const keymap = @import("../keymap.zig");

const Action = struct {
    icon: zui.icons.Icon,
    /// Its label; a toggle's stays the same either way.
    label: []const u8,
    /// Its tooltip, with the key of `action` after it.
    tip: []const u8,
    action: keymap.Action,
    /// A toggle: pressed or not; null for a plain button.
    pressed: ?bool = null,
};

/// The shown file's actions, in the active group.
fn actionsOf(v: *const View, buf: *[2]Action) []const Action {
    if (v.md_preview_shown or v.markdownShown()) {
        buf[0] = .{ .icon = if (v.md_preview_shown) zui.icons.lucide.file_code else zui.icons.lucide.book_open, .label = "Markdown Preview", .tip = if (v.md_preview_shown) "Show Source" else "Open Preview", .action = .markdown_preview_toggle, .pressed = v.md_preview_shown };
        buf[1] = .{ .icon = zui.icons.lucide.columns_2, .label = "Open Preview to the Side", .tip = "Open Preview to the Side", .action = .markdown_preview };
        return buf[0..2];
    }
    return buf[0..0];
}

/// The width the actions take at the end of a strip `h` tall.
pub fn width(v: *const View, h: f32) f32 {
    var buf: [2]Action = undefined;
    return @as(f32, @floatFromInt(actionsOf(v, &buf).len)) * h;
}

/// Draws them right-aligned in `rect` (its height a button's side); the
/// action of one pressed, run as its keys would be.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, key: u64) !?keymap.Action {
    var buf: [2]Action = undefined;
    const acts = actionsOf(v, &buf);
    const s = f.scale;
    const inner = @round(6 * s);
    // The strip's row and its line under it go on under the actions.
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
    try @import("../divider.zig").horizontal(f, rect.x, rect.y + rect.h - @max(1, @round(s)), rect.w);
    var chosen: ?keymap.Action = null;
    // As many as fit in `rect`, the first ones kept (the strip gives
    // them at most half its width).
    const fit: usize = @min(acts.len, @as(usize, @intFromFloat(@max(0, @floor(rect.w / @max(1, rect.h))))));
    for (acts[0..fit], 0..) |a, i| {
        const r: zui.DrawList.Rect = .{ .x = rect.x + rect.w - @as(f32, @floatFromInt(fit - i)) * rect.h, .y = rect.y, .w = rect.h, .h = rect.h };
        const b: zui.DrawList.Rect = .{ .x = r.x + inner, .y = r.y + inner, .w = r.w - 2 * inner, .h = r.h - 2 * inner };
        if (try zui.widgets.iconButton(f, @src(), b, a.icon, a.label, .{ .key = key *% 8 +% i, .variant = .flat })) chosen = a.action;
        // Pressed: an accent bar under it, as the activity bar marks the
        // open view's (a fill would put its icon under 4.5:1).
        if (a.pressed == true) try f.draw(.{ .rect = .{ .bounds = .{ .x = b.x, .y = b.y + b.h, .w = b.w, .h = @round(2 * s) }, .color = f.theme.colors.accent } });
        const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        if (a.pressed) |on| {
            node.role = .toggle_button;
            node.state.pressed = on;
        }
        var kb: [64]u8 = undefined;
        const keys = v.keymap.shortcut(&kb, @tagName(a.action));
        const tip = if (keys) |k| try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ a.tip, k }) else a.tip;
        node.description = tip;
        try zui.widgets.tooltip(f, @src(), r, tip, .{ .key = key *% 8 +% i });
    }
    return chosen;
}
