// SPDX-License-Identifier: MIT

//! The lines between the window's regions (#169): title row, tabs,
//! panes, panels, status bar. One pixel in one subtle color, a little
//! lighter than the background, as Zed and VS Code draw them: enough to
//! see the bounds, never as bright as a control's edge. zui's split
//! dividers (the side bar's, the bottom panes') rest in the same color.

const zui = @import("zui");

/// The lines' color: the theme's divider color (a theme file's
/// `ui.divider`), else its border at half opacity; the border itself
/// under high contrast.
pub fn color(f: *const zui.Ui.Frame) zui.Color {
    return f.theme.colors.dividerColor();
}

/// A horizontal line along `y` from `x`, `w` long.
pub fn horizontal(f: *zui.Ui.Frame, x: f32, y: f32, w: f32) !void {
    try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = w, .h = @max(1, @round(f.scale)) }, .color = color(f) } });
}

/// A vertical line along `x` from `y`, `h` long.
pub fn vertical(f: *zui.Ui.Frame, x: f32, y: f32, h: f32) !void {
    try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = @max(1, @round(f.scale)), .h = h }, .color = color(f) } });
}
