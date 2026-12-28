// SPDX-License-Identifier: MIT

//! Keyboard Shortcuts (#583) from the window: `open_keyboard_shortcuts`
//! (Ctrl+K Ctrl+S) asks the app for the settings at that page; keys
//! recorded there in the Settings tab aren't the keymap's; agents read
//! the bindings through `list_keybindings`.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");

test "keyboard shortcuts (#583): Ctrl+K Ctrl+S asks for the settings at Keyboard Shortcuts" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    h.key(.k, .{ .ctrl = true });
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.shortcuts_wanted);
    try std.testing.expect(h.view.settings_shown);
}

test "keyboard shortcuts (#583): while keys are recorded in the Settings tab, the keymap gives them up" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    h.view.showSettings();
    h.view.recording_keys = true;
    try h.frame();
    const was = h.view.explorer.shown;
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(was, h.view.explorer.shown);
    // Not recording: Ctrl+B is the keymap's again.
    h.view.recording_keys = false;
    h.key(.b, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(!was, h.view.explorer.shown);
}

test "keyboard shortcuts (#583): list_keybindings gives each binding's title, keys, source and conflicts" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = (try commands.run(&h.view, a, Buffer.local, "list_keybindings", .{ .object = .empty })).?;
    const list = try std.json.parseFromSliceLeaky(std.json.Value, a, out, .{});
    const save = for (list.array.items) |e| {
        if (std.mem.eql(u8, e.object.get("action").?.string, "save") and std.mem.eql(u8, e.object.get("keys").?.string, "Ctrl+S")) break e;
    } else return error.TestNoSave;
    try std.testing.expectEqualStrings("Save", save.object.get("title").?.string);
    try std.testing.expectEqualStrings("built_in", save.object.get("source").?.string);
    try std.testing.expectEqual(0, save.object.get("conflicts").?.array.items.len);
    try std.testing.expect(!save.object.get("removed").?.bool);
    // Unbound by keymap.json: listed, and said to be removed (#593 review).
    h.view.keymap.from = .user; // as load reads the user's file
    _ = try h.view.keymap.apply("{ \"ctrl+s\": null }", "keymap.json");
    h.view.keymap.from = null;
    const again = try std.json.parseFromSliceLeaky(std.json.Value, a, (try commands.run(&h.view, a, Buffer.local, "list_keybindings", .{ .object = .empty })).?, .{});
    const gone = for (again.array.items) |e| {
        if (std.mem.eql(u8, e.object.get("action").?.string, "save") and std.mem.eql(u8, e.object.get("keys").?.string, "Ctrl+S")) break e;
    } else return error.TestNoSave;
    try std.testing.expect(gone.object.get("removed").?.bool);
}

test "keyboard shortcuts (#583 review): while keys are recorded in the Settings tab, Alt+F and F10 are recorded, not the menu bar's" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    try h.w.resize(700, 500, 1);
    h.view.showSettings();
    h.view.recording_keys = true;
    try h.frame();
    h.key(.f, .{ .alt = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .menu, "File"));
    h.key(.f10, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .menu, "File"));
    // Not recording: the bar's again.
    h.view.recording_keys = false;
    h.key(.f, .{ .alt = true });
    try h.frame();
    try h.frame();
    _ = harness.nodeOf(&h.ui, .menu, "File") orelse return error.TestExpectedMenu;
}
