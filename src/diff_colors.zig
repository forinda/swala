// SPDX-License-Identifier: MIT

//! The colors changes are drawn in (#414): added lines green and removed
//! ones red by default, as every diff tool and the design's source
//! control boards draw them, not the theme's accent (blue in many).
//! A theme file sets its own under `ui.diff` (`added`, `removed`,
//! `changed`, `added_word`, `removed_word`); `resolve` fills in the rest
//! and raises each to be seen: 3:1 on the background for bars, signs and
//! counts (WCAG 1.4.11), 4.5:1 under high contrast. Line fills are the
//! raised color faded (18%), changed words more (45%), unless a theme
//! gives the word colors itself.
//!
//! Merge conflicts' sides (#429): the current one green as added lines,
//! the incoming one blue (`current`, `incoming`), filled as lines are.
//!
//! Used by the diff view, Review Changes, the gutter's change bars and
//! conflict blocks.

const std = @import("std");
const zui = @import("zui");
const theme = @import("theme.zig");

/// What a theme file set; null: the default.
pub const Own = struct {
    added: ?zui.Color = null,
    removed: ?zui.Color = null,
    /// The gutter's bar on a changed line (added and removed both).
    changed: ?zui.Color = null,
    added_word: ?zui.Color = null,
    removed_word: ?zui.Color = null,
    /// A merge conflict's current side (#429) and its incoming one.
    current: ?zui.Color = null,
    incoming: ?zui.Color = null,

    /// The keys of `ui.diff`, as a theme file names them.
    pub const keys = [_][]const u8{ "added", "removed", "changed", "added_word", "removed_word", "current", "incoming" };
};

/// The colors to draw with.
pub const Colors = struct {
    /// Bars and signs: raised to be seen on the background.
    added: zui.Color,
    removed: zui.Color,
    changed: zui.Color,
    /// Counts and status letters: text, raised as text is.
    added_text: zui.Color,
    removed_text: zui.Color,
    /// A changed line's fill.
    added_line: zui.Color,
    removed_line: zui.Color,
    /// The words changed within a line.
    added_word: zui.Color,
    removed_word: zui.Color,
    /// A conflict's sides (#429): bars, and their lines' fills.
    current: zui.Color,
    incoming: zui.Color,
    current_line: zui.Color,
    incoming_line: zui.Color,
};

/// Green for a dark background and for a light one (GitHub's).
const green_dark: zui.Color = .hex(0x3fb950);
const green_light: zui.Color = .hex(0x1a7f37);
/// Blue for a dark background and for a light one (GitHub's).
const blue_dark: zui.Color = .hex(0x58a6ff);
const blue_light: zui.Color = .hex(0x0969da);

/// `own` over the defaults in `t`.
pub fn resolve(own: Own, t: *const zui.Theme) Colors {
    const bg = t.colors.background;
    const min: f32 = if (t.level == .aaa) 4.5 else 3;
    const text_min: f32 = if (t.level == .aaa) 7 else 4.5;
    const light = zui.Theme.contrast(bg, .hex(0x000000)) > zui.Theme.contrast(bg, .hex(0xffffff));
    const added = theme.raised(own.added orelse (if (light) green_light else green_dark), bg, min);
    const removed = theme.raised(own.removed orelse t.colors.invalid, bg, min);
    const changed = theme.raised(own.changed orelse t.colors.warningColor(), bg, min);
    const current = theme.raised(own.current orelse added, bg, min);
    const incoming = theme.raised(own.incoming orelse (if (light) blue_light else blue_dark), bg, min);
    return .{
        .current = current,
        .incoming = incoming,
        .current_line = current.fade(0.18),
        .incoming_line = incoming.fade(0.18),
        .added = added,
        .removed = removed,
        .changed = changed,
        .added_text = theme.raised(added, bg, text_min),
        .removed_text = theme.raised(removed, bg, text_min),
        .added_line = added.fade(0.18),
        .removed_line = removed.fade(0.18),
        .added_word = own.added_word orelse added.fade(0.45),
        .removed_word = own.removed_word orelse removed.fade(0.45),
    };
}

test "diff colors (#414): green and red by default in dark and light, not the accent; a theme's own kept; raised to be seen" {
    const testing = std.testing;
    inline for (.{ zui.Theme.dark, zui.Theme.light }) |t| {
        const c = resolve(.{}, &t);
        // Green: its green channel above red and blue, and not the accent.
        try testing.expect(c.added.g > c.added.r and c.added.g > c.added.b);
        try testing.expect(!std.meta.eql(c.added, t.colors.accent));
        try testing.expect(c.removed.r > c.removed.g);
        try testing.expect(zui.Theme.contrast(c.added, t.colors.background) >= 3);
        try testing.expect(zui.Theme.contrast(c.removed, t.colors.background) >= 3);
        try testing.expectEqual(c.added.fade(0.18), c.added_line);
    }
    // A theme's own: used (raised only when it must be).
    const own: zui.Color = .hex(0x00ffff);
    const c = resolve(.{ .added = own, .added_word = .hex(0x123456) }, &zui.Theme.dark);
    try testing.expectEqual(own, c.added);
    try testing.expectEqual(zui.Color.hex(0x123456), c.added_word);
    // High contrast: 4.5:1.
    var hc = zui.Theme.dark;
    hc.level = .aaa;
    const r = resolve(.{ .added = .hex(0x204020) }, &hc);
    try testing.expect(zui.Theme.contrast(r.added, hc.colors.background) >= 4.5);
}

test "diff colors (#469): the counts' and letters' colors are text's, 4.5:1 (7:1 under high contrast); the bars' stay at 3:1" {
    const testing = std.testing;
    var t = zui.Theme.light;
    const grey: zui.Color = .hex(0x8a8a8a);
    const c = resolve(.{ .added = grey, .removed = grey }, &t);
    try testing.expect(zui.Theme.contrast(c.added_text, t.colors.background) >= 4.5);
    try testing.expect(zui.Theme.contrast(c.removed_text, t.colors.background) >= 4.5);
    try testing.expect(zui.Theme.contrast(c.added, t.colors.background) < 4.5);
    t.level = .aaa;
    const h = resolve(.{ .added = grey, .removed = grey }, &t);
    try testing.expect(zui.Theme.contrast(h.added_text, t.colors.background) >= 7);
}

test "diff colors (#429): a conflict's current side green, its incoming blue, filled as lines; a theme's own; raised" {
    const testing = std.testing;
    inline for (.{ zui.Theme.dark, zui.Theme.light }) |t| {
        const c = resolve(.{}, &t);
        try testing.expectEqual(c.added, c.current);
        try testing.expect(c.incoming.b > c.incoming.r and c.incoming.b > c.incoming.g);
        try testing.expect(zui.Theme.contrast(c.incoming, t.colors.background) >= 3);
        try testing.expectEqual(c.incoming.fade(0.18), c.incoming_line);
    }
    const c = resolve(.{ .current = .hex(0xff00ff), .incoming = .hex(0xffff00) }, &zui.Theme.dark);
    try testing.expectEqual(zui.Color.hex(0xff00ff), c.current);
    try testing.expectEqual(zui.Color.hex(0xffff00), c.incoming);
}
