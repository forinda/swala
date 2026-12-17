// SPDX-License-Identifier: MIT

//! Keys as a terminal program reads them (#93): xterm's sequences
//! (https://invisible-island.net/xterm/ctlseqs/ctlseqs.html, "PC-Style
//! Function Keys"). Arrows, Home and End are `CSI A` … or, in
//! application cursor mode (DECCKM), `SS3 A` …; with modifiers
//! `CSI 1 ; m A`, m being 1 + Shift 1 + Alt 2 + Ctrl 4. Editing keys and
//! F5 on are `CSI n ~` (`CSI n ; m ~`), F1–F4 `SS3 P` …. Ctrl with a letter
//! is its C0 control, Alt a prefixing ESC. Plain printable keys aren't
//! here: their text is sent as typed.

const std = @import("std");
const zui = @import("zui");

/// The bytes for `key` with `mods`, written into `buf`; null when the key
/// sends nothing of its own (its text is sent, or it's a modifier).
pub fn encode(key: zui.Key, mods: zui.Mods, app_cursor: bool, buf: *[16]u8) ?[]const u8 {
    const m: u8 = 1 + @as(u8, @intFromBool(mods.shift)) + 2 * @as(u8, @intFromBool(mods.alt)) + 4 * @as(u8, @intFromBool(mods.ctrl));
    const cursor: ?u8 = switch (key) {
        .up => 'A',
        .down => 'B',
        .right => 'C',
        .left => 'D',
        .home => 'H',
        .end => 'F',
        .f1 => 'P',
        .f2 => 'Q',
        .f3 => 'R',
        .f4 => 'S',
        else => null,
    };
    if (cursor) |c| {
        const fkey = c >= 'P';
        if (m > 1) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, c }) catch unreachable;
        if (fkey or app_cursor) return std.fmt.bufPrint(buf, "\x1bO{c}", .{c}) catch unreachable;
        return std.fmt.bufPrint(buf, "\x1b[{c}", .{c}) catch unreachable;
    }
    const tilde: ?u8 = switch (key) {
        .insert => 2,
        .delete => 3,
        .page_up => 5,
        .page_down => 6,
        .f5 => 15,
        .f6 => 17,
        .f7 => 18,
        .f8 => 19,
        .f9 => 20,
        .f10 => 21,
        .f11 => 23,
        .f12 => 24,
        else => null,
    };
    if (tilde) |n| {
        if (m > 1) return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ n, m }) catch unreachable;
        return std.fmt.bufPrint(buf, "\x1b[{d}~", .{n}) catch unreachable;
    }
    const esc: []const u8 = if (mods.alt) "\x1b" else "";
    const plain: ?u8 = switch (key) {
        .enter, .kp_enter => '\r',
        .tab => if (mods.shift) return "\x1b[Z" else '\t',
        .backspace => if (mods.ctrl) 0x08 else 0x7f,
        .escape => 0x1b,
        else => null,
    };
    if (plain) |b| return std.fmt.bufPrint(buf, "{s}{c}", .{ esc, b }) catch unreachable;
    // Ctrl with a letter or one of @[\]^_ : its control; Alt: ESC first.
    if (mods.ctrl) {
        const c: ?u8 = switch (key) {
            .a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m, .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z => @as(u8, @intCast(@backingInt(key) - @backingInt(zui.Key.a))) + 1,
            .space, .@"2" => 0,
            .bracket_left, .@"3" => 0x1b,
            .backslash, .@"4" => 0x1c,
            .bracket_right, .@"5" => 0x1d,
            .@"6" => 0x1e,
            .minus, .slash, .@"7" => 0x1f,
            .@"8" => 0x7f,
            else => null,
        };
        if (c) |b| return std.fmt.bufPrint(buf, "{s}{c}", .{ esc, b }) catch unreachable;
        return null;
    }
    // Alt: ESC, then the key's character. The window gives no text with
    // Alt held, so the character comes from the key (a US layout).
    if (mods.alt) if (printable(key, mods.shift)) |ch| return std.fmt.bufPrint(buf, "\x1b{c}", .{ch}) catch unreachable;
    return null;
}

/// The character a printable key types on a US layout, shifted or not.
// ponytail: US layout only; the layout's keysym (zui's key events
// carrying it) for others.
/// Whether a stroke types text (a `text` event of its own follows its
/// press): a character key without Ctrl or Alt.
pub fn typesText(key: zui.Key, ctrl: bool, alt: bool) bool {
    return !ctrl and !alt and printable(key, false) != null;
}

fn printable(key: zui.Key, shift: bool) ?u8 {
    const pairs = [_]struct { zui.Key, u8, u8 }{
        .{ .@"1", '1', '!' },      .{ .@"2", '2', '@' },         .{ .@"3", '3', '#' },          .{ .@"4", '4', '$' },
        .{ .@"5", '5', '%' },      .{ .@"6", '6', '^' },         .{ .@"7", '7', '&' },          .{ .@"8", '8', '*' },
        .{ .@"9", '9', '(' },      .{ .@"0", '0', ')' },         .{ .space, ' ', ' ' },         .{ .minus, '-', '_' },
        .{ .equal, '=', '+' },     .{ .bracket_left, '[', '{' }, .{ .bracket_right, ']', '}' }, .{ .backslash, '\\', '|' },
        .{ .semicolon, ';', ':' }, .{ .apostrophe, '\'', '"' },  .{ .grave, '`', '~' },         .{ .comma, ',', '<' },
        .{ .period, '.', '>' },    .{ .slash, '/', '?' },
    };
    for (pairs) |p| if (p[0] == key) return if (shift) p[2] else p[1];
    const name = @tagName(key);
    if (name.len == 1 and name[0] >= 'a' and name[0] <= 'z') return if (shift) name[0] - 32 else name[0];
    return null;
}

test "terminal keys (#93): xterm's sequences: arrows in both cursor modes, modifiers, editing and function keys, controls, Alt" {
    var b: [16]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("\x1b[A", encode(.up, .{}, false, &b).?);
    try t.expectEqualStrings("\x1bOA", encode(.up, .{}, true, &b).?);
    try t.expectEqualStrings("\x1b[1;5D", encode(.left, .{ .ctrl = true }, true, &b).?);
    try t.expectEqualStrings("\x1b[1;2H", encode(.home, .{ .shift = true }, false, &b).?);
    try t.expectEqualStrings("\x1bOP", encode(.f1, .{}, false, &b).?);
    try t.expectEqualStrings("\x1b[15~", encode(.f5, .{}, false, &b).?);
    try t.expectEqualStrings("\x1b[3;3~", encode(.delete, .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1b[5~", encode(.page_up, .{}, false, &b).?);
    try t.expectEqualStrings("\r", encode(.enter, .{}, false, &b).?);
    try t.expectEqualStrings("\x7f", encode(.backspace, .{}, false, &b).?);
    try t.expectEqualStrings("\x1b[Z", encode(.tab, .{ .shift = true }, false, &b).?);
    try t.expectEqualStrings("\x03", encode(.c, .{ .ctrl = true }, false, &b).?);
    try t.expectEqualStrings("\x1a", encode(.z, .{ .ctrl = true }, false, &b).?);
    try t.expectEqualStrings("\x00", encode(.space, .{ .ctrl = true }, false, &b).?);
    try t.expectEqualStrings("\x1b\x01", encode(.a, .{ .ctrl = true, .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1bb", encode(.b, .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1bB", encode(.b, .{ .alt = true, .shift = true }, false, &b).?);
    try t.expectEqual(null, encode(.a, .{}, false, &b));
    try t.expectEqual(null, encode(.shift_left, .{ .shift = true }, false, &b));
}

test "terminal keys (#298 review): Alt with Shift sends the shifted symbol; Alt with a named printable key its character" {
    var b: [16]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("\x1b!", encode(.@"1", .{ .alt = true, .shift = true }, false, &b).?);
    try t.expectEqualStrings("\x1b1", encode(.@"1", .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1bA", encode(.a, .{ .alt = true, .shift = true }, false, &b).?);
    try t.expectEqualStrings("\x1b-", encode(.minus, .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1b_", encode(.minus, .{ .alt = true, .shift = true }, false, &b).?);
    try t.expectEqualStrings("\x1b ", encode(.space, .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1b/", encode(.slash, .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1b[", encode(.bracket_left, .{ .alt = true }, false, &b).?);
    try t.expectEqualStrings("\x1b}", encode(.bracket_right, .{ .alt = true, .shift = true }, false, &b).?);
    try t.expectEqualStrings("\x1b.", encode(.period, .{ .alt = true }, false, &b).?);
}
