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
    try mainWindow(&Theme.vscode_dark, "src/testdata/golden/main_window_dark.png");
    try mainWindow(&Theme.vscode_light, "src/testdata/golden/main_window_light.png");
}

fn mainWindow(theme: *const @import("../../theme.zig").Theme, golden: []const u8) !void {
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
