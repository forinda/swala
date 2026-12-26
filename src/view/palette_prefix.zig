// SPDX-License-Identifier: MIT
//! The palette as one box (#347), as VS Code's quick open: what the
//! query starts with picks its list. None, the folder's files; `>` the
//! commands; `:` go to a line; `@` the file's symbols; `#` the
//! workspace's; `?` these prefixes. Typing or deleting a prefix switches
//! lists at once; each key opens the box with its prefix typed.
//!
//! https://code.visualstudio.com/docs/getstarted/userinterface#_quick-open
//!
//! The other pickers (themes, fonts, profiles, worktrees, TypeScript,
//! launch, pipe) stay lists of their own, as VS Code's.

const std = @import("std");
const zui = @import("zui");
const view_mod = @import("../view.zig");
const View = view_mod.View;
const Mode = view_mod.PaletteMode;

/// A list of the box: its prefix, what it is (the field's label and the
/// status said when it's switched to), and the `?` list's words.
pub const Entry = struct { mode: Mode, prefix: []const u8, label: []const u8, help: []const u8 };

/// The box's lists, files first (no prefix), in the `?` list's order.
pub const entries = [_]Entry{
    .{ .mode = .files, .prefix = "", .label = "Files", .help = "Go to a file" },
    .{ .mode = .commands, .prefix = ">", .label = "Commands", .help = "Run a command" },
    .{ .mode = .line, .prefix = ":", .label = "Go to line", .help = "Go to a line, :line or :line:column" },
    .{ .mode = .symbols, .prefix = "@", .label = "Symbols in the file", .help = "Go to a symbol in the file" },
    .{ .mode = .workspace_symbols, .prefix = "#", .label = "Symbols in the workspace", .help = "Go to a symbol in the workspace" },
    .{ .mode = .help, .prefix = "?", .label = "Palette prefixes", .help = "Show these prefixes" },
};

/// The placeholder of the empty box (the files').
pub const placeholder = "Search files by name (type : to go to a line, > for commands, ? for help)";

/// Whether `mode` is one of the box's lists.
pub fn isBox(mode: Mode) bool {
    return for (entries) |e| {
        if (e.mode == mode) break true;
    } else false;
}

/// The list `query` picks: by its first byte, else the files.
pub fn modeOf(query: []const u8) Mode {
    if (query.len > 0) for (entries[1..]) |e| if (query[0] == e.prefix[0]) return e.mode;
    return .files;
}

/// `mode`'s entry; the files' for a mode not in the box.
pub fn of(mode: Mode) Entry {
    return for (entries) |e| {
        if (e.mode == mode) break e;
    } else entries[0];
}

/// The palette's options for `mode`'s list: its label, its prefix typed
/// when it opens and left out of matching.
pub fn options(v: *const View, mode: Mode) zui.widgets.PaletteOptions {
    const e = of(mode);
    // The files' name says the prefixes: the field's placeholder isn't
    // read when it has a name.
    const label = if (mode == .files) "Files: type > for commands, : to go to a line, @ for symbols, ? for help" else e.label;
    return .{ .label = label, .opening_text = e.prefix, .match_from = e.prefix.len, .return_focus = v.palette_return };
}

/// The `?` list: each prefix and what it does; one chosen opens the box
/// on it (next frame: the palette closes on a choice).
// ponytail: zui's palette closes on every choice, so the box opens again
// a frame later (the focus on the text for that frame); an option to
// keep it open would do it in place.
pub fn buildHelp(v: *View, f: *zui.Ui.Frame) !bool {
    var items: [entries.len]zui.widgets.PaletteItem = undefined;
    // Named in words with the prefix ("> Commands"): a bare symbol may
    // not be read.
    for (entries, &items) |e, *it| it.* = .{ .label = if (e.prefix.len == 0) "Files, no prefix" else try std.fmt.allocPrint(f.arena, "{s} {s}", .{ e.prefix, e.label }), .detail = e.help };
    const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &items, options(v, .help)) orelse return false;
    v.palette_reopen = entries[chosen].mode;
    // The keys the field's till it opens again, and that frame at once.
    f.focus(zui.widgets.paletteFieldId(f, view_mod.palette_src, 0));
    f.redrawIn(0);
    return false;
}

test "modeOf: none the files; > : @ # ? first their lists; a prefix later in the query doesn't count" {
    try std.testing.expectEqual(Mode.files, modeOf(""));
    try std.testing.expectEqual(Mode.files, modeOf("a>b"));
    try std.testing.expectEqual(Mode.commands, modeOf(">x"));
    try std.testing.expectEqual(Mode.line, modeOf(":12"));
    try std.testing.expectEqual(Mode.symbols, modeOf("@"));
    try std.testing.expectEqual(Mode.workspace_symbols, modeOf("#q"));
    try std.testing.expectEqual(Mode.help, modeOf("?"));
    try std.testing.expect(isBox(.line));
    try std.testing.expect(!isBox(.themes));
    try std.testing.expectEqualStrings(">", of(.commands).prefix);
}
