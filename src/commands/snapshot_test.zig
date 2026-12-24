// SPDX-License-Identifier: MIT
//! What the commands are, written down (#482): the registry, the
//! palette, the names keymap.json takes, each preset's keys and each
//! action's flags, each in `src/testdata/commands/`, compared as text
//! (zui's `expectTextMatchesFile`: a mismatch writes `<name>.actual.txt`
//! beside it; `ZUI_UPDATE_GOLDENS=1` writes it anew). Sorted, so that
//! moving commands between files changes nothing here.

const std = @import("std");
const zui = @import("zui");
const commands = @import("../commands.zig");
const keymap = @import("../keymap.zig");
const Editor = @import("../Editor.zig");
const find_bar = @import("../find_bar.zig");
const input = @import("../view/input.zig");

const dir = "src/testdata/commands/";

fn sortLines(a: std.mem.Allocator, lines: *std.ArrayList([]const u8)) ![]const u8 {
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    for (lines.items) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.items;
}

fn check(text: []const u8, name: []const u8) !void {
    var buf: [256]u8 = undefined;
    try zui.testing.golden.expectTextMatchesFile(text, try std.fmt.bufPrint(&buf, dir ++ "{s}", .{name}));
}

/// Every command's name known to the registry.
fn names(a: std.mem.Allocator) ![]const []const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, commands.list_json, .{});
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |e| try out.append(a, e.object.get("name").?.string);
    return out.items;
}

test "commands (#482): the registry, one entry a line, sorted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, commands.list_json, .{});
    var lines: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |e| try lines.append(a, try std.json.Stringify.valueAlloc(a, e, .{}));
    try check(try sortLines(a, &lines), "list.txt");
}

test "commands (#482): the palette's commands and titles, sorted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    for (commands.palette) |t| try lines.append(a, try std.fmt.allocPrint(a, "{s}\t{s}", .{ t.name, t.title }));
    try check(try sortLines(a, &lines), "palette.txt");
}

const builtins = [_][]const u8{ "save", "copy", "cut", "paste", "open_find", "open_replace", "open_palette", "open_project_search", "command", "option", "set_option" };

test "commands (#482): the names keymap.json takes as a string, sorted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    var tried: std.ArrayList([]const u8) = .empty;
    try tried.appendSlice(a, try names(a));
    try tried.appendSlice(a, &builtins);
    inline for (@typeInfo(keymap.Action).@"union".field_names) |n| try tried.append(a, n);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (tried.items) |n| {
        if ((try seen.getOrPut(a, n)).found_existing) continue;
        if (keymap.Keymap.actionOf(a, .{ .string = n })) |_| try lines.append(a, n) else |_| {}
    }
    try check(try sortLines(a, &lines), "names.txt");
}

fn bindingLine(a: std.mem.Allocator, b: keymap.Keymap.Binding) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (b.strokes.slice(), 0..) |st, i| try keymap.writeStroke(&w.writer, st, i > 0);
    try w.writer.writeAll("\t");
    switch (b.action) {
        .command => |c| try std.json.Stringify.value(c, .{}, &w.writer),
        .option => |o| try w.writer.print("set_option {s} {f}", .{ o.name, std.json.fmt(o.value, .{}) }),
        else => try w.writer.writeAll(@tagName(b.action)),
    }
    return w.written();
}

test "commands (#482): each preset's keys, and the shortcut each name shows, sorted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try names(a);
    inline for (@typeInfo(keymap.Preset).@"enum".field_names) |p| {
        var km = try keymap.Keymap.preset(std.testing.allocator, @field(keymap.Preset, p));
        defer km.deinit();
        var lines: std.ArrayList([]const u8) = .empty;
        for (km.bindings.items) |b| try lines.append(a, try bindingLine(a, b));
        var buf: [64]u8 = undefined;
        for (all) |n| if (km.shortcut(&buf, n)) |s| try lines.append(a, try std.fmt.allocPrint(a, "shortcut {s}\t{s}", .{ n, s }));
        for (builtins) |n| if (km.shortcut(&buf, n)) |s| try lines.append(a, try std.fmt.allocPrint(a, "shortcut {s}\t{s}", .{ n, s }));
        try check(try sortLines(a, &lines), "keys-" ++ p ++ ".txt");
    }
}

test "commands (#482): each action's flags: runs in fields, over the terminal, edits text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    const U = @typeInfo(keymap.Action).@"union";
    inline for (U.field_names, U.field_types) |n, T| {
        if (T == void) {
            const act = @unionInit(keymap.Action, n, {});
            try lines.append(a, try std.fmt.allocPrint(a, "{s}\tfields={} terminal={} edits={}", .{ n, find_bar.FindBar.runsInFields(act), input.terminalPasses(act), input.editsText(act) }));
        }
    }
    const C = @typeInfo(Editor.Command).@"union";
    inline for (C.field_names, C.field_types) |n, T| {
        if (comptime defaulted(T)) {
            const act: keymap.Action = .{ .command = @unionInit(Editor.Command, n, .{}) };
            try lines.append(a, try std.fmt.allocPrint(a, "command {s}\tfields={} terminal={} edits={}", .{ n, find_bar.FindBar.runsInFields(act), input.terminalPasses(act), input.editsText(act) }));
        }
    }
    try check(try sortLines(a, &lines), "flags.txt");
}

fn defaulted(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    for (@typeInfo(T).@"struct".field_attrs) |at| if (at.default_value_ptr == null) return false;
    return true;
}
