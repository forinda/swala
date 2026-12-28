// SPDX-License-Identifier: MIT

//! Screenshot tests (#89): the main window drawn headless and compared
//! with a golden PNG under `src/testdata/golden/`, through zui's
//! `testing.golden`. A missing golden is written and the test fails once;
//! a different one writes `<name>.actual.png` and `<name>.diff.png`
//! beside it. `ZUI_UPDATE_GOLDENS=1 zig build test` writes them anew.
//! The settings window's are in `settings_window.zig`.
//!
//! Only the bundled fonts (no system font scan), so they match on any
//! machine.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const highlight = @import("../../syntax/highlight.zig");
const Background = @import("../../syntax/Background.zig");

const source =
    \\const std = @import("std");
    \\
    \\pub fn main() void {
    \\    const answer: u32 = 42;
    \\    std.debug.print("{d}\n", .{answer});
    \\}
    \\
;

test "golden (#89): the main window over a small Zig file, colored, its gutter, an error, the find bar" {
    // The default theme (#213), both variants.
    const Theme = @import("../../theme.zig").Theme;
    try mainWindow(&Theme.vscode_dark, "src/testdata/golden/main_window_dark.png", 1);
    try mainWindow(&Theme.vscode_light, "src/testdata/golden/main_window_light.png", 1);
}

test "golden (#502): the main window at line height 1.5: the text, its numbers, the error, the selection and the caret centred in each line" {
    try mainWindow(&@import("../../theme.zig").Theme.vscode_dark, "src/testdata/golden/line_height_dark.png", 1.5);
}

fn mainWindow(theme: *const @import("../../theme.zig").Theme, golden: []const u8, line_height: f32) !void {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init(source);
    defer h.deinit();
    h.ui.theme = theme.ui;
    h.ui.follow_system = false;
    var set = highlight.Set.init(gpa, theme);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &@import("../../syntax/languages.zig").zig);
    defer highlights.deinit();
    const bg = try Background.start(gpa, std.testing.io, .zig(), &h.editor.buffer, null);
    defer bg.stop();
    h.view.syntax = .{ .highlights = &highlights, .background = bg };
    try bg.waitIdle();
    h.view.status_bar_shown = true;
    h.view.options.line_height = line_height;
    try h.w.resize(480, 240, 1);
    // An error under `answer` on line 4.
    const at = std.mem.indexOf(u8, source, "answer").?;
    try harness.decorate(&h, &.{.{ .from = at, .to = at + 6, .tone = .@"error", .message = "unused" }});
    h.key(.f, .{ .ctrl = true });
    try h.frame();
    h.w.inject(.{ .text = .init("answer") });
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), golden);
}

test "golden (#357): a theme coloring the title bar, activity bar, side bar, panel and status bar apart" {
    var h: Harness = undefined;
    try h.init(source);
    defer h.deinit();
    h.ui.theme = zui.Theme.dark;
    h.ui.follow_system = false;
    h.view.status_bar_shown = true;
    h.view.activity_bar_shown = true;
    h.view.outline_shown = true;
    h.view.problems.open = true;
    h.view.regions.set(.title_bar, .{ .background = .hex(0x3b2a5c), .foreground = .hex(0xf0e8ff) });
    h.view.regions.set(.activity_bar, .{ .background = .hex(0x10141c), .active = .hex(0xffb000) });
    h.view.regions.set(.side_bar, .{ .background = .hex(0x15212b), .border = .hex(0x2f6f8f) });
    h.view.regions.set(.panel, .{ .background = .hex(0x1f1a12) });
    h.view.regions.set(.status_bar, .{ .background = .hex(0x007acc), .foreground = .hex(0xffffff) });
    try h.w.resize(640, 360, 1);
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/regions_dark.png");
}

test "golden (#533): every piece of the window hidden: the text alone, the title row empty" {
    var h: Harness = undefined;
    try h.init(source);
    defer h.deinit();
    h.ui.theme = zui.Theme.dark;
    h.ui.follow_system = false;
    h.view.status_bar_shown = true;
    h.view.activity_bar_shown = true;
    for (0..@import("../../config.zig").Options.chrome_keys.len) |i| h.view.options.setChrome(i, false);
    try h.w.resize(640, 360, 1);
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/layout_minimal_dark.png");
}

test "golden (#495): the panel on the right of the editor, its whole height, Problems shown" {
    var h: Harness = undefined;
    try h.init(source);
    defer h.deinit();
    h.ui.theme = zui.Theme.dark;
    h.ui.follow_system = false;
    h.view.status_bar_shown = true;
    h.view.activity_bar_shown = true;
    h.view.dock.position = .right;
    h.view.problems.open = true;
    try h.w.resize(800, 360, 1);
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/dock_right_dark.png");
}

test "golden (#488): Search in the side bar, its results a tree, narrow" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.ui.theme = zui.Theme.dark;
    h.ui.follow_system = false;
    h.view.activity_bar_shown = true;
    try h.w.resize(640, 360, 1);
    h.key(.f, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("cat") });
    try h.frame();
    try harness.ProjectFixture.settle(&h);
    // Drawn done, or the golden is a race (Windows' CI).
    try std.testing.expect(h.view.project.progress.done);
    // The whole side bar painted: left clear, a frame drawing only its
    // damage shows an older frame's text through (#492: "searching…"
    // under "in 2 files" on Windows' CI).
    const b = h.w.bitmap();
    for (200..@intCast(b.height)) |y| for (50..170) |x| try std.testing.expect(b.pixels[y * b.stride + x] >> 24 != 0);
    try zui.testing.golden.expectMatchesFile(b, "src/testdata/golden/search_side_dark.png");
}
