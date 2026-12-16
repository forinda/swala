// SPDX-License-Identifier: MIT

//! Concealed values (#220): a language whose lexer rules conceal (the
//! .env plugin's) draws each key's value as bullets, but on the caret's
//! lines; Show Values in the status bar (or the palette) shows them for
//! the file; the `conceal` setting off shows them everywhere.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const highlight = @import("../../syntax/highlight.zig");
const languages = @import("../../syntax/languages.zig");

const env: languages.Language = .{ .names = &.{"dotenv"}, .extensions = &.{".env"}, .highlights = "", .injections = "", .lexer = .{
    .line_comments = &.{"#"},
    .quotes = &.{.{ .char = '"' }},
    .keywords = &.{"export"},
    .key_value = '=',
    .conceal = true,
} };

/// Whether `cp` is drawn on the text's two lines: below the menu bar,
/// above what's said further down.
fn drawn(h: *Harness, cp: u21) !bool {
    const f = try h.built();
    const g = h.font.glyphIndex(cp);
    const bar = @import("../../menu_bar.zig").height(&f);
    for (f.list.commands.items) |c| if (c == .glyph and c.glyph.glyph == g and c.glyph.y > bar and c.glyph.y < 90) return true;
    return false;
}

test "conceal (#220): values as bullets but on the caret's line; Show Values shows them; the setting off too" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("A=ab # c\nTOKEN=xyz\n");
    defer h.deinit();
    var set = highlight.Set.init(gpa, &@import("../../theme.zig").Theme.dark);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &env);
    defer highlights.deinit();
    highlights.useLexer();
    h.view.syntax = .{ .highlights = &highlights, .background = null };
    h.view.status_bar_shown = true;
    try h.w.resize(800, 300, 1);
    try h.frame();
    // The caret's line shows its value; the other's is bullets.
    try std.testing.expect(try drawn(&h, 'b'));
    try std.testing.expect(!try drawn(&h, 'z'));
    try std.testing.expect(try drawn(&h, 0x2022));
    // The caret on the second line: its value shows, the first's hides.
    h.key(.down, .{});
    try h.frame();
    try std.testing.expect(try drawn(&h, 'z'));
    try std.testing.expect(!try drawn(&h, 'b'));
    try std.testing.expect(try drawn(&h, 'c')); // a comment stays
    // Show Values: a toggle button, pressed while they show.
    try h.frame(); // `built` frames leave no tree
    const btn = nodeOf(&h.ui, .toggle_button, "Show Values").?;
    try std.testing.expect(!btn.state.pressed);
    h.clickNode(.toggle_button, "Show Values");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Show Values").?.state.pressed);
    try std.testing.expect(try drawn(&h, 'b'));
    // Hidden again by the palette's command.
    try harness.runJsonForTest(&h.view, "{\"toggle_conceal\": {}}");
    try h.frame();
    try std.testing.expect(!try drawn(&h, 'b'));
    // The setting off: all shown, no button.
    h.view.options.conceal = false;
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .toggle_button, "Show Values") == null);
    try std.testing.expect(try drawn(&h, 'b'));
}

test "conceal (#220): a .env file with its values hidden, the caret's line shown, the eye in the status bar (golden)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Theme = @import("../../theme.zig").Theme;
    var h: Harness = undefined;
    try h.init("# Local secrets\nexport API_KEY=sk-123456 # rotate monthly\nDB_URL=\"postgres://u:p@db/app\"\nDEBUG=true\n");
    defer h.deinit();
    h.ui.theme = Theme.vscode_dark.ui;
    h.ui.follow_system = false;
    var set = highlight.Set.init(gpa, &Theme.vscode_dark);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &env);
    defer highlights.deinit();
    highlights.useLexer();
    h.view.syntax = .{ .highlights = &highlights, .background = null };
    h.view.status_bar_shown = true;
    try h.w.resize(480, 160, 1);
    h.key(.down, .{});
    h.key(.down, .{});
    h.key(.down, .{});
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/conceal_dark.png");
}
