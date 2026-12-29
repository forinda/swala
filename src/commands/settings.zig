// SPDX-License-Identifier: MIT
//! Settings (#482's area): options, the settings window, theme and fonts, zoom.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");

pub const commands = [_]Spec{
    .{
        .name = "open_keyboard_shortcuts",
        .title = "Preferences: Open Keyboard Shortcuts",
        .description = "Open the settings at Keyboard Shortcuts (#583): every action a key can name, with its keys and where they come from; recorded, removed or reset there, written to your keymap.json.",
        .run = simple(View.openKeyboardShortcuts),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+k ctrl+s"},
    },
    .{
        .name = "list_keybindings",
        .title = null,
        .description = "Every key binding and every action a key can name as JSON (#583): title, action, keys (empty for none), source (built_in, shipped, machine, user, folder) and conflicts (shadowed, replaces <action>, desktop <why>).",
        .run = listKeybindings,
        .action = false,
    },
    .{
        .name = "open_settings",
        .title = "Open Settings",
        .description = "Open the settings window: the settings most people change, written to your config.json.",
        .run = simple(View.openSettings),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+comma"},
    },
    .{
        .name = "select_theme",
        .title = "Preferences: Color Theme",
        .description = "Pick a color theme from a list, each previewed as it's highlighted; Enter keeps it (written to the user's config.json), Escape puts the one before back.",
        .run = simple(View.selectTheme),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+k ctrl+t"},
    },
    .{
        .name = "select_font",
        .title = "Preferences: Editor Font",
        .description = "Pick the editor's font from the installed families in the palette; Enter writes it to the user's config.json, its fallback kept.",
        .run = simple(View.selectFont),
        .in_fields = true,
    },
    .{
        .name = "select_ui_font",
        .title = "Preferences: Interface Font",
        .description = "Pick the interface's font (menus, panels, dialogs) from the installed families in the palette; Enter writes it to the user's config.json.",
        .run = simple(View.selectUiFont),
        .in_fields = true,
    },
    .{
        .name = "zoom_in",
        .title = "Zoom In",
        .description = "Make the text bigger, a step of 10%, for this run (to 300%).",
        .run = simple(zoomIn),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .keys = &.{ "ctrl+equal", "ctrl+kp_add" },
    },
    .{
        .name = "zoom_out",
        .title = "Zoom Out",
        .description = "Make the text smaller, a step of 10%, for this run (to 50%).",
        .run = simple(zoomOut),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .keys = &.{ "ctrl+minus", "ctrl+kp_subtract" },
    },
    .{
        .name = "zoom_reset",
        .title = "Reset Zoom",
        .description = "Put the text back to its size in config.json (font_size).",
        .run = simple(zoomReset),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{ "ctrl+0", "ctrl+kp_0" },
    },
    .{
        .name = "window_zoom_in",
        .title = "Zoom Window In",
        .description = "Make the whole window bigger, a step of 10%, for this run (to 300%).",
        .run = simple(windowZoomIn),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .keys = &.{"ctrl+shift+equal"},
    },
    .{
        .name = "window_zoom_out",
        .title = "Zoom Window Out",
        .description = "Make the whole window smaller, a step of 10%, for this run (to 50%).",
        .run = simple(windowZoomOut),
        .in_fields = true,
        .over_terminal = true,
        .repeats = true,
        .keys = &.{"ctrl+shift+minus"},
    },
    .{
        .name = "window_zoom_reset",
        .title = "Reset Window Zoom",
        .description = "Put the whole window back to its zoom in config.json (window_zoom).",
        .run = simple(windowZoomReset),
        .in_fields = true,
        .over_terminal = true,
        .keys = &.{"ctrl+shift+0"},
    },
    .{
        .name = "set_option",
        .title = null,
        .description = "Set an option while swala runs, as config.json would.",
        .args = std.fmt.comptimePrint(
            \\{{"type":"object","properties":{{"name":{{"enum":{s}}},"value":{{}}}},"required":["name","value"],"additionalProperties":false}}
        , .{spec.enumList(&optionNames())}),
        .run = setOption,
        .action = false,
    },
};

/// The options `set_option` names: `Options`' fields, its `chrome`
/// switches each by field (#533) in that struct's place; not `views`,
/// which `move_view` sets (#497).
fn optionNames() [std.meta.fieldNames(Options).len - 2 + Options.chrome_keys.len][]const u8 {
    var out: [std.meta.fieldNames(Options).len - 2 + Options.chrome_keys.len][]const u8 = undefined;
    var n: usize = 0;
    for (std.meta.fieldNames(Options)) |f| if (!std.mem.eql(u8, f, "chrome") and !std.mem.eql(u8, f, "views")) {
        out[n] = f;
        n += 1;
    };
    for (Options.chrome_keys) |k| {
        out[n] = k[0];
        n += 1;
    }
    return out;
}

const Options = @import("../config.zig").Options;

fn setOption(v: *View, c: Call) Error!?[]const u8 {
    const o = c.args;
    const n = o.get("name") orelse return error.BadArguments;
    const to = o.get("value") orelse return error.BadArguments;
    if (o.count() != 2 or n != .string) return error.BadArguments;
    v.setOption(n.string, to) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadArguments,
    };
    return null;
}

fn zoomIn(v: *View) error{}!void {
    v.zoomIn();
}

fn zoomOut(v: *View) error{}!void {
    v.zoomOut();
}

fn zoomReset(v: *View) error{}!void {
    v.zoomReset();
}

fn windowZoomIn(v: *View) error{}!void {
    v.windowZoomIn();
}

fn windowZoomOut(v: *View) error{}!void {
    v.windowZoomOut();
}

fn windowZoomReset(v: *View) error{}!void {
    v.windowZoomReset();
}

/// `list_keybindings` (#583): `shortcuts_page.entries` as JSON.
fn listKeybindings(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    const page = @import("../shortcuts_page.zig");
    const list = try page.entries(c.arena, &v.keymap, v.keymap.preset_of);
    var w: std.Io.Writer.Allocating = .init(c.arena);
    var js: std.json.Stringify = .{ .writer = &w.writer };
    js.beginArray() catch return error.OutOfMemory;
    for (list) |e| {
        var conflicts: std.ArrayList([]const u8) = .empty;
        for (e.conflicts) |x| try conflicts.append(c.arena, switch (x) {
            .shadowed => "shadowed",
            .replaces => |o| try std.fmt.allocPrint(c.arena, "replaces {s}", .{o}),
            .desktop => |why| try std.fmt.allocPrint(c.arena, "desktop {s}", .{why}),
        });
        const source: []const u8 = if (e.keys.len == 0) "" else if (e.source) |src| switch (src) {
            .shipped => "shipped",
            .machine => "machine",
            .user => "user",
            .project => "folder",
        } else "built_in";
        js.write(.{ .title = e.title, .action = e.action, .keys = e.keys, .source = source, .removed = e.removed, .conflicts = conflicts.items }) catch return error.OutOfMemory;
    }
    js.endArray() catch return error.OutOfMemory;
    return w.written();
}
