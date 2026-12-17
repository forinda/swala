// SPDX-License-Identifier: MIT

//! A terminal's colors (#94): the 16 ANSI colors, foreground, background,
//! cursor and selection, per theme variant. A theme file's `terminal`
//! section sets any of them (`theme.zig`); what it leaves out comes from
//! what it inherits, and at the bottom from `forUi`: these presets over
//! the editor's own background and text.
//!
//! The presets are xterm's familiar hues, picked per variant and then
//! raised (`theme.raised`, keeping the hue) until each normal color reads
//! at 4.5:1 on the background (WCAG 1.4.3). Excepted, as terminals use
//! them: the color that matches the background (black on a dark one,
//! white and bright white on a light one) and bright black, dim text.
//! Under the desktop's high contrast `raise` takes them to 7:1.

const std = @import("std");
const zui = @import("zui");
const Color = zui.Color;

pub const names = [_][]const u8{
    "black",        "red",        "green",        "yellow",        "blue",        "magenta",        "cyan",        "white",
    "bright_black", "bright_red", "bright_green", "bright_yellow", "bright_blue", "bright_magenta", "bright_cyan", "bright_white",
};

pub const Colors = struct {
    ansi: [16]Color,
    foreground: Color,
    background: Color,
    cursor: Color,
    selection: Color,

    /// Whether `ansi[i]` is held to the contrast minimum: not the color
    /// matching the background, not bright black.
    pub fn held(c: *const Colors, i: usize) bool {
        if (i == 8) return false;
        return if (dark(c.background)) i != 0 else i != 7 and i != 15;
    }

    /// Every held color raised to read at `min` on the background.
    pub fn raise(c: Colors, min: f32) Colors {
        var out = c;
        for (&out.ansi, 0..) |*a, i| if (c.held(i)) {
            a.* = raised(a.*, c.background, min);
        };
        out.foreground = raised(c.foreground, c.background, min);
        return out;
    }
};

fn dark(bg: Color) bool {
    return zui.Theme.contrast(bg, .hex(0xffffff)) >= zui.Theme.contrast(bg, .hex(0x000000));
}

const raised = @import("../theme.zig").raised;

const dark_preset = [16]u24{ 0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5, 0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xffffff };
const light_preset = [16]u24{ 0x000000, 0xcd3131, 0x00bc00, 0x949800, 0x0451a5, 0xbc05bc, 0x0598bc, 0x555555, 0x666666, 0xcd3131, 0x14ce14, 0xb5ba00, 0x0451a5, 0xbc05bc, 0x0598bc, 0xa5a5a5 };

/// The colors for a window drawn in `ui`: the variant's preset over its
/// background and text, each held color raised to 4.5:1.
pub fn forUi(ui: *const zui.Theme) Colors {
    const bg = ui.colors.background;
    const preset = if (dark(bg)) dark_preset else light_preset;
    var c: Colors = .{
        .ansi = undefined,
        .foreground = ui.colors.text,
        .background = bg,
        .cursor = ui.colors.text,
        .selection = ui.colors.accent,
    };
    c.selection.a = 0x60;
    for (&c.ansi, preset) |*a, p| a.* = .hex(p);
    return c.raise(@import("../theme.zig").min_contrast);
}

const testing = std.testing;

test "terminal colors (#94): every built-in theme's normal colors read at 4.5:1 on its background, light and dark; high contrast at 7:1" {
    const Theme = @import("../theme.zig").Theme;
    for ([_]Theme{ .dark, .light, .vscode_dark, .vscode_light }) |t| {
        const c = forUi(&t.ui);
        for (c.ansi, 0..) |a, i| if (c.held(i)) {
            if (zui.Theme.contrast(a, c.background) < 4.5) {
                std.debug.print("{s} on #{x:0>6}: {d:.2}\n", .{ names[i], @as(u24, c.background.r) << 16 | @as(u24, c.background.g) << 8 | c.background.b, zui.Theme.contrast(a, c.background) });
                return error.TestUnreadable;
            }
        };
        try testing.expect(zui.Theme.contrast(c.foreground, c.background) >= 4.5);
        const hc = c.raise(7);
        for (hc.ansi, 0..) |a, i| if (hc.held(i)) try testing.expect(zui.Theme.contrast(a, hc.background) >= 7);
        // Hues kept: red stays the reddest channel.
        try testing.expect(c.ansi[1].r > c.ansi[1].g and c.ansi[1].r > c.ansi[1].b);
    }
    // Which are held: black on dark, white on light, bright black never.
    const d = forUi(&Theme.dark.ui);
    try testing.expect(!d.held(0) and !d.held(8) and d.held(7));
    const l = forUi(&Theme.light.ui);
    try testing.expect(!l.held(7) and !l.held(15) and !l.held(8) and l.held(0));
}
