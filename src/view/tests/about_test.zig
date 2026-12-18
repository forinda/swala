// SPDX-License-Identifier: MIT

//! The About swala tab (#317): `show_about` opens it; the rows a list
//! screen readers read row by row; Copy puts `--info`'s plain text on
//! the clipboard; Ctrl+W closes it.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const info = @import("../../info.zig");

const rows = [_]info.Row{
    .{ .key = "build", .label = "Build", .value = "0.5.0 (a1b2c3d), ReleaseSafe" },
    .{ .key = "built", .label = "Built", .value = "2026-12-17 with Zig 0.17.0" },
    .{ .key = "keymap", .label = "Keymap", .value = "vscode" },
};

fn about(h: *Harness, p: *ProjectFixture) !void {
    try p.init(h);
    try p.withFiles(h);
    try harness.runJsonForTest(&h.view, "{\"show_about\": {}}");
    // The app's rows (main.zig's fillAbout), given here.
    h.view.about_rows = &rows;
    h.view.about_stale = false;
    try h.w.resize(900, 600, 1);
    try h.frame();
}

fn done(h: *Harness, p: *ProjectFixture) void {
    h.view.about_rows = &.{};
    h.view.show(&h.editor, null, null) catch {};
    p.deinit();
}

test "about (#317): show_about opens a tab of its own; the art an image, each row a list item read as \"Label: value\"" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try about(&h, &p);
    defer done(&h, &p);
    const tab = nodeOf(&h.ui, .tab, "About swala") orelse return error.TestNoAboutTab;
    try std.testing.expect(tab.state.selected);
    try std.testing.expect(nodeOf(&h.ui, .image, "swala's impala") != null);
    try std.testing.expect(nodeOf(&h.ui, .list, "About swala") != null);
    for ([_][]const u8{ "Build: 0.5.0 (a1b2c3d), ReleaseSafe", "Built: 2026-12-17 with Zig 0.17.0", "Keymap: vscode" }) |l|
        try std.testing.expect(nodeOf(&h.ui, .list_item, l) != null);
    try std.testing.expect(nodeOf(&h.ui, .button, "Copy") != null);
    try std.testing.expect(h.view.pageShown());
}

test "about (#317): Copy puts the plain --info text on the clipboard, art and rows, no color" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try about(&h, &p);
    defer done(&h, &p);
    h.clickNode(.button, "Copy");
    try h.frame();
    try h.frame();
    const got = h.w.clipboard() orelse return error.TestNothingCopied;
    try std.testing.expect(std.mem.indexOf(u8, got, "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, got, "Build: 0.5.0 (a1b2c3d), ReleaseSafe") != null);
    try std.testing.expect(std.mem.startsWith(u8, got, std.mem.trimEnd(u8, info.art[0], " ")));
}

test "about (#317 review): in a short window the rows and Copy scroll into view" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try about(&h, &p);
    defer done(&h, &p);
    try h.w.resize(420, 300, 1);
    try h.frame();
    try h.frame();
    const below = nodeOf(&h.ui, .button, "Copy").?.bounds;
    try std.testing.expect(below.y + below.h > 300);
    h.w.inject(.{ .pointer_motion = .{ .x = 200, .y = 150 } });
    for (0..30) |_| {
        h.w.inject(.{ .scroll = .{ .x = 200, .y = 150, .steps_y = 3 } });
        try h.frame();
    }
    const now = nodeOf(&h.ui, .button, "Copy").?.bounds;
    try std.testing.expect(now.y + now.h <= 300);
}

test "about (#317 review): shown in a group that isn't the active one, it's still shown (its rows kept fresh)" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try about(&h, &p);
    defer done(&h, &p);
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    // A file shown, to split.
    var b: [512]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&b, "{s}/a.txt", .{h.view.project.root})));
    try h.frame();
    try std.testing.expect(!h.view.aboutShownAnywhere());
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"show_about\": {}}");
    try h.frame();
    try std.testing.expect(h.view.about_shown);
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.about_shown);
    try std.testing.expect(h.view.aboutShownAnywhere());
}

test "about (#317): Ctrl+W closes the tab, not the file behind it; opening a file hides it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try about(&h, &p);
    defer done(&h, &p);
    const files = h.view.files.?.list.items.len;
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.about);
    try std.testing.expect(nodeOf(&h.ui, .tab, "About swala") == null);
    try std.testing.expectEqual(files, h.view.files.?.list.items.len);
    try harness.runJsonForTest(&h.view, "{\"show_about\": {}}");
    try h.frame();
    try std.testing.expect(h.view.about_shown);
    var buf: [256]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root})));
    try h.frame();
    try std.testing.expect(!h.view.about_shown);
    try std.testing.expect(nodeOf(&h.ui, .tab, "About swala") != null);
}

test "golden (#317): the About tab, dark and light: the art in the logo's colors, the rows, the terminal's swatches" {
    const Theme = @import("../../theme.zig").Theme;
    for ([_]struct { *const Theme, []const u8 }{
        .{ &Theme.vscode_dark, "src/testdata/golden/about_dark.png" },
        .{ &Theme.vscode_light, "src/testdata/golden/about_light.png" },
    }) |c| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        h.ui.theme = c[0].ui;
        h.ui.follow_system = false;
        try harness.runJsonForTest(&h.view, "{\"show_about\": {}}");
        h.view.about_rows = &rows;
        h.view.about_stale = false;
        // A version of its own: the release's doesn't change the golden.
        h.view.about_title = "swala 0.5.0";
        h.view.terminals.colors = c[0].terminalColors();
        defer h.view.terminals.colors = null;
        try h.w.resize(960, 560, 1);
        try h.frame();
        try h.frame();
        try zui.testing.golden.expectMatchesFile(h.w.bitmap(), c[1]);
    }
}
