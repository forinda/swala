// SPDX-License-Identifier: MIT

//! Regions' own colors (#357): the title bar, activity bar, side bar,
//! bottom panel and status bar, as VS Code's workbench colors
//! (`titleBar.activeBackground`, `activityBar.background`,
//! `sideBar.background`, `panel.background`, `statusBar.background`;
//! https://code.visualstudio.com/api/references/theme-color) set them.
//! A theme file's `ui.<region>` gives a region's background,
//! foreground, border, and the activity bar's active item and badge;
//! what it leaves out is the window's `surface` and text colors.
//!
//! A region is drawn under a copy of the frame's theme with its colors
//! in (`Scope`), so zui's widgets inside it follow. Text is raised,
//! keeping its hue, to read at 4.5:1 on the region's background (7:1
//! under high contrast).

const std = @import("std");
const zui = @import("zui");

/// The parts of the window a theme can color apart.
pub const Region = enum { title_bar, activity_bar, side_bar, secondary_side_bar, panel, status_bar };

/// One region's colors; null: the window's.
pub const Colors = struct {
    background: ?zui.Color = null,
    foreground: ?zui.Color = null,
    border: ?zui.Color = null,
    /// The activity bar's open view: its bar.
    active: ?zui.Color = null,
    /// The activity bar's counts.
    badge: ?zui.Color = null,

    /// The keys a theme file's `ui.<region>` takes.
    pub const keys = [_][]const u8{ "background", "foreground", "border", "active", "badge" };
};

/// Every region's colors.
pub const Regions = std.EnumArray(Region, Colors);

/// The secondary side bar's colors (#496): a theme's
/// `ui.secondary_side_bar` when it sets any, else the side bar's.
pub fn secondaryOf(r: Regions) Colors {
    const own = r.get(.secondary_side_bar);
    return if (std.meta.eql(own, Colors{})) r.get(.side_bar) else own;
}

/// A copy of `base` with `c` in. Nothing set: `base` itself.
pub fn themed(base: zui.Theme, c: Colors) zui.Theme {
    var t = base;
    if (c.border) |b| t.colors.border = b;
    if (c.active) |a| {
        t.colors.accent = a;
        // What's drawn on it: black or white, whichever reads.
        const white = zui.Color.hex(0xffffff);
        const black = zui.Color.hex(0x000000);
        t.colors.on_accent = if (zui.Theme.contrast(white, a) >= zui.Theme.contrast(black, a)) white else black;
        // A badge's or button's text on it reads (#379 review): the
        // color moved away from that text when too close.
        const need: f32 = if (base.level == .aaa) 7 else 4.5;
        t.colors.accent = @import("theme.zig").raised(a, t.colors.on_accent, need);
    }
    if (c.background == null and c.foreground == null) return t;
    const raised = @import("theme.zig").raised;
    // See-through: what shows is it over the window (#379 review).
    const bg = @import("theme.zig").over(c.background orelse base.colors.surface, base.colors.background);
    const min: f32 = if (base.level == .aaa) 7 else 4.5;
    t.colors.surface = bg;
    t.colors.control = bg;
    t.colors.text = raised(c.foreground orelse base.colors.text, bg, min);
    t.colors.text_muted = raised(t.colors.text.mix(bg, 0.35), bg, min);
    t.colors.control_hover = bg.mix(t.colors.text, 0.12);
    return t;
}

/// A region drawn under its colors: `begin` points the frame at a
/// themed copy, `end` back at the theme it had.
pub const Scope = struct {
    theme: zui.Theme,
    was: *const zui.Theme,

    /// `s` must stay where it is until `end`.
    pub fn begin(s: *Scope, f: *zui.Ui.Frame, c: Colors) void {
        s.was = f.theme;
        s.theme = themed(f.theme.*, c);
        f.theme = &s.theme;
    }

    pub fn end(s: *Scope, f: *zui.Ui.Frame) void {
        f.theme = s.was;
    }
};

test "themed (#357): nothing set changes nothing" {
    const base = zui.Theme.dark;
    const t = themed(base, .{});
    try std.testing.expectEqual(base.colors, t.colors);
}

test "themed (#357): a background in; the text raised to read on it, 7:1 under high contrast; a readable foreground kept" {
    var base = zui.Theme.light;
    const navy = zui.Color.hex(0x1e1e5a);
    var t = themed(base, .{ .background = navy });
    try std.testing.expectEqual(navy, t.colors.surface);
    try std.testing.expectEqual(navy, t.colors.control);
    try std.testing.expect(zui.Theme.contrast(t.colors.text, navy) >= 4.5);
    try std.testing.expect(zui.Theme.contrast(t.colors.text_muted, navy) >= 4.5);
    t = themed(base, .{ .background = navy, .foreground = .hex(0xffffff) });
    try std.testing.expectEqual(zui.Color.hex(0xffffff), t.colors.text);
    base.level = .aaa;
    t = themed(base, .{ .background = navy, .foreground = .hex(0x8080a0) });
    try std.testing.expect(zui.Theme.contrast(t.colors.text, navy) >= 7);
    try std.testing.expect(zui.Theme.contrast(t.colors.text_muted, navy) >= 7);
}

test "themed (#357): border and active in as given" {
    const t = themed(zui.Theme.dark, .{ .border = .hex(0x123456), .active = .hex(0xff8800) });
    try std.testing.expectEqual(zui.Color.hex(0x123456), t.colors.border);
    try std.testing.expectEqual(zui.Color.hex(0xff8800), t.colors.accent);
}

test "themed (#379 review): a see-through background read as it shows over the window's; text raised against that" {
    var base = zui.Theme.dark;
    base.colors.background = .hex(0x000000);
    const t = themed(base, .{ .background = .hexa(0xffffff00), .foreground = .hex(0x000000) });
    try std.testing.expectEqual(@as(u8, 255), t.colors.surface.a);
    try std.testing.expect(zui.Theme.contrast(t.colors.text, t.colors.surface) >= 4.5);
}

test "themed (#379 review): a badge or accent too faint for its text raised: 4.5:1, 7:1 under high contrast" {
    var base = zui.Theme.dark;
    base.level = .aaa;
    const t = themed(base, .{ .active = .hex(0x777777) });
    try std.testing.expect(zui.Theme.contrast(t.colors.accent, t.colors.on_accent) >= 7);
    base.level = .aa;
    const u = themed(base, .{ .active = .hex(0x777777) });
    try std.testing.expect(zui.Theme.contrast(u.colors.accent, u.colors.on_accent) >= 4.5);
}

test "the secondary side bar (#496): the side bar's colors unless a theme sets its own" {
    var r: Regions = .initFill(.{});
    r.set(.side_bar, .{ .background = .hex(0x112233) });
    try std.testing.expectEqual(zui.Color.hex(0x112233), secondaryOf(r).background.?);
    r.set(.secondary_side_bar, .{ .foreground = .hex(0xffffff) });
    try std.testing.expectEqual(@as(?zui.Color, null), secondaryOf(r).background);
    try std.testing.expectEqual(zui.Color.hex(0xffffff), secondaryOf(r).foreground.?);
}
