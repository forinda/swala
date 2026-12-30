// SPDX-License-Identifier: MIT

//! The text's context menu (#487): a right click on the text opens it at
//! the pointer, Shift+F10 or the Menu key under the text (zui's
//! `contextMenu`, https://specifications.freedesktop.org/menu-spec/ for
//! the convention). A right click outside the selections moves the caret
//! there first, as in VS Code. Each item runs a keymap action as its
//! shortcut would, in the next frame (`View.menu_action`, as the menu
//! bar's); items that can't act are off.
// ponytail: an item off says why only by being off; zui's menu items
// have no description yet.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const keymap = @import("../keymap.zig");

fn textSrc() std.builtin.SourceLocation {
    return @src();
}
const text_src = textSrc();

const Entry = struct { label: []const u8, action: keymap.Action };

const entries = [_]?Entry{
    .{ .label = "Cut", .action = .cut },
    .{ .label = "Copy", .action = .copy },
    .{ .label = "Paste", .action = .paste },
    null,
    .{ .label = "Go to Definition", .action = .go_to_definition },
    .{ .label = "Find References", .action = .find_references },
    .{ .label = "Rename Symbol…", .action = .rename_symbol },
    .{ .label = "Code Actions…", .action = .code_actions },
    .{ .label = "Format Document", .action = .format_document },
    null,
    .{ .label = "Run File", .action = .run_file },
    .{ .label = "Run Selection in REPL", .action = .run_selection },
    null,
    .{ .label = "Stage Change", .action = .stage_change },
    .{ .label = "Roll Back Change", .action = .revert_change },
    .{ .label = "Show Line History", .action = .show_line_history },
    .{ .label = "Show File History", .action = .show_file_history },
};

/// The menu over `area`, the text's part of the window (`text_id` its
/// control, given the keys by a right press, as a left one would);
/// `Shift+F10` with the keys on the text opens it under the text.
/// ponytail: by key zui anchors it to the focused control's whole rect, not
/// the caret; pass the caret's rect once `contextMenu` takes an anchor.
pub fn text(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect, text_id: zui.Id) !void {
    const id = f.id(text_src, 0);
    const b = &v.editor.buffer;
    const sels = try v.editor.selectionsOf(Buffer.local);
    // A right press outside every selection: the caret there.
    for (f.events, 0..) |e, n| if (e == .pointer_button and e.pointer_button.button == .right and e.pointer_button.pressed and n < f.targets.len and f.targets[n] == id) {
        const place = try v.offsetAt(f, .{ .x = e.pointer_button.x, .y = e.pointer_button.y });
        const at = place.at;
        const inside = for (0..sels.list.items.len) |i| {
            const r = sels.range(b, i);
            if (r[0] < r[1] and at >= r[0] and at <= r[1]) break true;
        } else false;
        if (!inside) {
            try v.run(.{ .select = .{ .tail = at, .head = at } });
            v.keepEdge(place); // a line's end where pressed past it, as a left press
        }
        f.focus(text_id);
    };
    // Its items' states only while it's open or opening: not each frame.
    if (!v.menu_up and !opening(f, id)) {
        const plain = comptime blk: {
            var all: [entries.len]zui.widgets.MenuItem = undefined;
            for (entries, &all) |entry, *it| it.* = if (entry) |en| .{ .label = en.label } else .{ .separator = true };
            break :blk all;
        };
        _ = try zui.widgets.contextMenu(f, text_src, area, &plain, .{ .label = "Editor" });
        return;
    }
    const selected = for (0..sels.list.items.len) |i| {
        const r = sels.range(b, i);
        if (r[0] < r[1]) break true;
    } else false;
    const caps: @import("../lsp/Client.zig").Capabilities = if (v.servers) |sv| (if (v.document) |d| sv.capsOf(d) orelse .{} else .{}) else .{};
    const change = @import("input.zig").hunkAtCaret(v) != null;
    var items: [entries.len]zui.widgets.MenuItem = undefined;
    for (entries, &items) |entry, *it| {
        const en = entry orelse {
            it.* = .{ .separator = true };
            continue;
        };
        var buf: [64]u8 = undefined;
        const shortcut = v.keymap.shortcut(&buf, @tagName(en.action)) orelse "";
        it.* = .{ .label = en.label, .shortcut = try f.arena.dupe(u8, shortcut), .disabled = switch (en.action) {
            .cut, .copy => !selected,
            .go_to_definition => !caps.definition,
            .find_references => !caps.references,
            .rename_symbol => !caps.rename,
            .code_actions => !caps.code_action,
            .format_document => !(caps.formatting or @import("formatting.zig").hasFormatter(v)),
            .stage_change, .revert_change => !change,
            .run_file, .run_selection => !@import("run_file.zig").canRun(v),
            else => false,
        } };
    }
    if (try zui.widgets.contextMenu(f, text_src, area, &items, .{ .label = "Editor" })) |pick| {
        if (entries[pick.item]) |en| v.menu_action = en.action;
        f.redrawIn(0); // it runs in the next frame
    }
}

/// A right press on `id`, or Shift+F10 or the Menu key, this frame.
fn opening(f: *zui.Ui.Frame, id: zui.Id) bool {
    for (f.events, 0..) |e, n| switch (e) {
        .pointer_button => |p| if (p.button == .right and p.pressed and n < f.targets.len and f.targets[n] == id) return true,
        .key => |k| if (k.pressed and ((k.sym == .menu) or (k.sym == .f10 and k.mods.shift))) return true,
        else => {},
    };
    return false;
}

fn gutterSrc() std.builtin.SourceLocation {
    return @src();
}
const gutter_src = gutterSrc();

/// The gutter's menu over `area` (#487): a right press puts the caret
/// at the start of its line (given the keys, `text_id`), then Toggle
/// Breakpoint and Edit Breakpoint… act there; both off for text not
/// saved to a file (breakpoints are kept by path).
pub fn gutter(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect, text_x: f32, text_id: zui.Id) !void {
    const id = f.id(gutter_src, 0);
    for (f.events, 0..) |e, n| if (e == .pointer_button and e.pointer_button.button == .right and e.pointer_button.pressed and n < f.targets.len and f.targets[n] == id) {
        // At the text's left edge: the pressed line's start.
        const at = (try v.offsetAt(f, .{ .x = text_x, .y = e.pointer_button.y })).at;
        try v.run(.{ .select = .{ .tail = at, .head = at } });
        f.focus(text_id);
    };
    const saved = @import("breakpoints.zig").shownPath(v) != null;
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    const items = [_]zui.widgets.MenuItem{
        .{ .label = "Toggle Breakpoint", .shortcut = try f.arena.dupe(u8, v.keymap.shortcut(&b1, "toggle_breakpoint") orelse ""), .disabled = !saved },
        .{ .label = "Edit Breakpoint…", .shortcut = try f.arena.dupe(u8, v.keymap.shortcut(&b2, "edit_breakpoint_here") orelse ""), .disabled = !saved },
    };
    if (try zui.widgets.contextMenu(f, gutter_src, area, &items, .{ .label = "Line numbers" })) |pick| {
        v.menu_action = if (pick.item == 0) .toggle_breakpoint else .edit_breakpoint_here;
        f.redrawIn(0); // it runs in the next frame
    }
}
