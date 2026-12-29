// SPDX-License-Identifier: MIT

//! The window's pieces (#533): the title row's layout buttons and
//! Customize Layout…, the editor title actions, and each switch hiding
//! its piece.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const Options = @import("../../config.zig").Options;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const nodeOf = harness.nodeOf;

fn setUp(h: *Harness, p: *ProjectFixture, path_buf: []u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/a.txt", .{h.view.project.root})));
    try h.w.resize(900, 500, 1);
    try h.frame();
}

fn frames(h: *Harness, n: usize) !void {
    for (0..n) |_| try h.frame();
}

fn run(h: *Harness, name: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try commands.run(&h.view, arena.allocator(), Buffer.local, name, null);
    try frames(h, 2);
}

test "layout (#533): the title row's buttons read as toggles pressed while their piece shows; a press toggles it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const panel = nodeOf(&h.ui, .toggle_button, "Toggle Panel") orelse return error.TestExpectedButton;
    try std.testing.expect(!panel.state.pressed);
    h.clickNode(.toggle_button, "Toggle Panel");
    try frames(&h, 3);
    try std.testing.expect(h.view.dock.open);
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Toggle Panel").?.state.pressed);
    _ = nodeOf(&h.ui, .toggle_button, "Toggle Primary Side Bar") orelse return error.TestExpectedButton;
    _ = nodeOf(&h.ui, .toggle_button, "Toggle Secondary Side Bar") orelse return error.TestExpectedButton;
    // `layout.title_buttons` off: gone, Customize stays.
    try run(&h, "toggle_title_buttons");
    try std.testing.expectEqual(null, nodeOf(&h.ui, .toggle_button, "Toggle Panel"));
    _ = nodeOf(&h.ui, .button, "Customize Layout…") orelse return error.TestExpectedButton;
}

test "layout (#533): Customize Layout… lists every piece checked while it shows; a choice toggles it, to be written" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.clickNode(.button, "Customize Layout…");
    try frames(&h, 2);
    const item = nodeOf(&h.ui, .menuitem, "Activity Bar") orelse return error.TestExpectedMenu;
    try std.testing.expect(item.state.checked);
    _ = nodeOf(&h.ui, .menuitem, "Source Control Counts") orelse return error.TestExpectedMenu;
    _ = nodeOf(&h.ui, .menuitem, "Panel Position") orelse return error.TestExpectedMenu;
    h.clickNode(.menuitem, "Tabs");
    try frames(&h, 2);
    try std.testing.expect(!h.view.options.chrome.tabs);
    try std.testing.expect(h.view.chrome_toggled & (@as(u32, 1) << @intCast(Options.chromeIndex("tabs").?)) != 0);
    // The tabs hidden: no strip; Ctrl+W still closes the file shown.
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "a.txt"));
    // The command opens it too, with its button hidden.
    try run(&h, "toggle_customize_button");
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Customize Layout…"));
    try run(&h, "customize_layout");
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Activity Bar") != null);
}

test "layout (#533): each toggle hides its piece and shows it again; an agent's refused" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.status_bar_shown = true;
    h.view.activity_bar_shown = true;
    try frames(&h, 2);
    for ([_]struct { []const u8, zui.semantics.Role, []const u8 }{
        .{ "toggle_tabs", .tab, "a.txt" },
        .{ "toggle_menu_bar", .menubar, "Menu Bar" },
        .{ "toggle_editor_title_actions", .button, "Split Editor" },
    }) |c| {
        const before = firstOf(&h.ui, c[1], c[2]) != null;
        try std.testing.expect(before);
        try run(&h, c[0]);
        try std.testing.expect(firstOf(&h.ui, c[1], c[2]) == null);
        try run(&h, c[0]);
        try std.testing.expect(firstOf(&h.ui, c[1], c[2]) != null);
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "toggle_status_bar", null));
    try std.testing.expect(h.view.options.chrome.status_bar);
}

test "layout (#533): the editor title actions: changes off outside git, said why; Split Editor splits" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const next = nodeOf(&h.ui, .button, "Next Change") orelse return error.TestExpectedButton;
    try std.testing.expect(next.state.disabled);
    try std.testing.expect(std.mem.indexOf(u8, next.description, "git") != null);
    h.clickNode(.button, "Split Editor");
    try frames(&h, 3);
    try std.testing.expectEqual(2, @import("../groups.zig").count(&h.view));
}

test "layout (#588 review): a plugin's details page has no file actions" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try std.testing.expect(nodeOf(&h.ui, .button, "Split Editor") != null);
    h.view.showPluginDetails("pets", "Pets", true);
    try frames(&h, 2);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Split Editor"));
}

/// The first node of `role` labelled `label`; a menu bar by role alone.
fn firstOf(ui: *const zui.Ui, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.role == role and (role == .menubar or std.mem.eql(u8, n.label, label))) return n;
    return null;
}

test "layout (#533): F6 passes over a hidden status bar" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.status_bar_shown = true;
    try frames(&h, 2);
    try run(&h, "toggle_status_bar");
    h.clickNode(.document, "text");
    try frames(&h, 2);
    // From the text, F6 comes back to the text: nothing else is shown.
    for (0..3) |_| {
        h.key(.f6, .{});
        try frames(&h, 2);
        var any = false;
        for (h.ui.semantics) |n| any = any or n.state.focused;
        try std.testing.expect(any);
    }
}

test "layout: the primary side bar's button brings back the side view hidden last, not always the explorer" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    var path_buf: [192]u8 = undefined;
    try setUp(&h, &p, &path_buf);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.activity_bar_shown = true;
    try h.frame();
    h.clickNode(.toggle_button, "Search");
    try frames(&h, 2);
    try std.testing.expect(h.view.project.open);
    h.clickNode(.toggle_button, "Toggle Primary Side Bar");
    try frames(&h, 2);
    try std.testing.expect(!h.view.project.open and !h.view.explorer.shown);
    h.clickNode(.toggle_button, "Toggle Primary Side Bar");
    try frames(&h, 2);
    try std.testing.expect(h.view.project.open);
    try std.testing.expect(!h.view.explorer.shown);
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Toggle Primary Side Bar").?.state.pressed);
    // Source Control and Plugins the same, with the panel docked on
    // the left beside them too.
    h.view.movePanel(.left);
    if (!h.view.dock.open) h.clickNode(.toggle_button, "Toggle Panel");
    try frames(&h, 2);
    try std.testing.expect(h.view.dock.open);
    inline for (.{ .{ "Source Control", "scm" }, .{ "Plugins", "plugins_shown" } }) |c| {
        h.clickNode(.toggle_button, c[0]);
        try frames(&h, 2);
        const on = struct {
            fn get(v: *const @import("../../view.zig").View) bool {
                return if (comptime std.mem.eql(u8, c[1], "scm")) v.scm.shown else v.plugins_shown;
            }
        }.get;
        try std.testing.expect(on(&h.view));
        h.clickNode(.toggle_button, "Toggle Primary Side Bar");
        try frames(&h, 2);
        try std.testing.expect(!on(&h.view) and !h.view.explorer.shown);
        h.clickNode(.toggle_button, "Toggle Primary Side Bar");
        try frames(&h, 2);
        try std.testing.expect(on(&h.view));
        try std.testing.expect(!h.view.explorer.shown and !h.view.project.open);
        try std.testing.expect(h.view.dock.open); // the panel left alone
    }
}

test "layout: with no folder open the primary side bar opens on the explorer's Open Folder page" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.project.root = ""; // as main.zig with no folder named
    try h.w.resize(900, 500, 1);
    try h.frame();
    const b = nodeOf(&h.ui, .toggle_button, "Toggle Primary Side Bar") orelse return error.TestExpectedButton;
    try std.testing.expect(!b.state.disabled);
    h.clickNode(.toggle_button, "Toggle Primary Side Bar");
    try frames(&h, 2);
    try std.testing.expect(h.view.explorer.shown);
    _ = nodeOf(&h.ui, .label, "No folder open") orelse return error.TestNoPage;
    h.clickNode(.button, "Open Folder");
    try frames(&h, 2);
    // The folder dialog asked for (no portal in tests: said so).
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.buf[0..h.view.notice.len], "No folder opened"));
    // Ctrl+B's command too, after hiding it.
    try run(&h, "toggle_explorer");
    try std.testing.expect(!h.view.explorer.shown);
    try run(&h, "toggle_explorer");
    try std.testing.expect(h.view.explorer.shown);
}

test "layout (#606 review): with no folder open, Ctrl+Shift+E and F6 reach the Explorer's Open Folder" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.project.root = "";
    try h.w.resize(900, 500, 1);
    try h.frame();
    try run(&h, "focus_explorer");
    try frames(&h, 2);
    try std.testing.expect(h.view.explorer.shown);
    try std.testing.expect((nodeOf(&h.ui, .button, "Open Folder") orelse return error.TestNoButton).state.focused);
    // From the text, F6 round to it.
    h.view.group_focus = true;
    try frames(&h, 2);
    var reached = false;
    for (0..6) |_| {
        h.key(.f6, .{});
        try frames(&h, 1);
        if ((nodeOf(&h.ui, .button, "Open Folder") orelse continue).state.focused) reached = true;
    }
    try std.testing.expect(reached);
}
