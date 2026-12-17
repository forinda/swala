// SPDX-License-Identifier: MIT

//! Notices (`View.say`, #274): a card in the bottom right corner above
//! the status bar, over the text, not a bar pushing it down; a warning
//! an alert that stays until closed, info a status that goes after
//! `View.notice_ms`.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

fn textNode(h: *Harness) zui.semantics.Node {
    return nodeOf(&h.ui, .document, "text").?;
}

test "notices (#274): in the bottom right corner above the status bar; the text doesn't move" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    h.view.status_bar_shown = true;
    try h.w.resize(800, 500, 1);
    try h.frame();
    try h.frame();
    const before = textNode(&h).bounds;
    h.view.say(.warning, "The file changed on disk.", .{});
    for (0..20) |_| {
        h.w.advance(50);
        try h.frame();
    }
    const card = nodeOf(&h.ui, .alert, "The file changed on disk.").?.bounds;
    try std.testing.expectEqual(before, textNode(&h).bounds);
    const status = nodeOf(&h.ui, .group, "Status Bar");
    const bottom = if (status) |s| s.bounds.y else 500;
    try std.testing.expect(card.y + card.h <= bottom);
    try std.testing.expect(card.y + card.h >= bottom - 40);
    try std.testing.expect(card.x + card.w >= 800 - 40);
    try std.testing.expect(card.x > 800 / 3);
}

test "notices (#274): info goes after its time; a warning stays until closed" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    try h.frame();
    h.view.say(.info, "Saved.", .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .status, "Saved.") != null);
    h.w.advance(@intCast(@import("../../view.zig").View.notice_ms + 500));
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.notice.revealed);

    h.view.say(.warning, "Not saved.", .{});
    try h.frame();
    h.w.advance(60_000);
    try h.frame();
    try std.testing.expect(h.view.notice.revealed);
    h.clickNode(.button, "Close");
    try h.frame();
    try std.testing.expect(!h.view.notice.revealed);
}

test "golden (#274): a warning's card in the corner, over the text" {
    var h: Harness = undefined;
    try h.init("const answer = 42;\nfn main() void {}\n");
    defer h.deinit();
    h.ui.theme = zui.Theme.dark;
    h.ui.follow_system = false;
    h.view.status_bar_shown = true;
    try h.w.resize(560, 260, 1);
    try h.frame();
    h.view.say(.warning, "main.zig changed on disk; saving would overwrite it.", .{});
    for (0..20) |_| {
        h.w.advance(50);
        try h.frame();
    }
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/notice_card_dark.png");
}
