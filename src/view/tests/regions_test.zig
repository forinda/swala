// SPDX-License-Identifier: MIT

//! Regions (#140): F6 and Shift+F6 move the focus between the window's
//! parts (side bar, editor, panel, status bar), as VS Code's
//! focusNextPart; Escape in the side bar gives it back to the text.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const docNode = harness.docNode;

fn focused(h: *Harness, role: zui.semantics.Role, label: []const u8) bool {
    return (nodeOf(&h.ui, role, label) orelse return false).state.focused;
}

test "regions: F6 goes editor, panel, status bar, side bar and round; Shift+F6 back" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    h.view.status_bar_shown = true;
    try h.w.resize(800, 400, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    h.click(h.at(0, 0));
    try h.frame();
    try std.testing.expect(docNode(&h.ui).state.focused);
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(focused(&h, .tab_list, "Panels")); // its tabs (#369)
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(focused(&h, .button, "No problems"));
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(focused(&h, .tree, "Explorer"));
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(docNode(&h.ui).state.focused);
    h.key(.f6, .{ .shift = true });
    try h.frame();
    try std.testing.expect(focused(&h, .tree, "Explorer"));
    // Escape in the side bar: back to the text, the bar left open.
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(docNode(&h.ui).state.focused);
    try std.testing.expect(h.view.explorer.shown);
}

test "regions: F6 with only the editor keeps it" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    h.click(h.at(0, 0));
    try h.frame();
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(docNode(&h.ui).state.focused);
    try harness.expectContents(&h, "x");
}

test "panel and views (#145): Ctrl+J shows and hides the bottom panel; Ctrl+Shift+E and Ctrl+Shift+M show and focus the explorer and problems" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try h.w.resize(800, 400, 1);
    try h.frame();
    h.click(h.at(0, 0));
    try h.frame();
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.problems.open);
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.problems.open);
    try std.testing.expect(docNode(&h.ui).state.focused);
    h.key(.e, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.explorer.shown);
    try std.testing.expect(focused(&h, .tree, "Explorer"));
    // Shown already: focused again from the text, not hidden.
    h.key(.escape, .{});
    try h.frame();
    h.key(.e, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.explorer.shown);
    try std.testing.expect(focused(&h, .tree, "Explorer"));
    h.key(.m, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.problems.open);
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
    // Again: still open, still focused.
    h.key(.m, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.problems.open);
}

test "panel and views (#145): an agent's focus_explorer and focus_problems show them but leave the keys where they are" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try h.w.resize(800, 400, 1);
    try h.frame();
    h.click(h.at(0, 0));
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const agent: @import("../../Editor.zig").Buffer.Author = 7;
    for ([_][]const u8{ "focus_explorer", "focus_problems" }) |name| {
        _ = try @import("../../commands.zig").run(&h.view, arena.allocator(), agent, name, .{ .object = .empty });
        try h.frame();
        try h.frame();
        try std.testing.expect(docNode(&h.ui).state.focused);
    }
    try std.testing.expect(h.view.explorer.shown and h.view.problems.open);
}

test "accessibility (#148): Ctrl+M makes Tab move the focus, shown in the status bar; again, Tab types a tab" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    h.view.status_bar_shown = true;
    try h.w.resize(800, 400, 1);
    try h.frame();
    h.click(h.at(0, 0));
    try h.frame();
    h.key(.m, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .button, "Tab Moves Focus") orelse return error.TestExpectedItem;
    h.key(.tab, .{});
    try h.frame();
    try std.testing.expect(!docNode(&h.ui).state.focused);
    {
        const t = try h.contents();
        defer std.testing.allocator.free(t);
        try std.testing.expectEqualStrings("x", t);
    }
    h.key(.tab, .{ .shift = true });
    try h.frame();
    try std.testing.expect(docNode(&h.ui).state.focused);
    h.key(.m, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .button, "Tab Moves Focus"));
    h.key(.tab, .{});
    try h.frame();
    const t = try h.contents();
    defer std.testing.allocator.free(t);
    try std.testing.expect(std.mem.indexOfScalar(u8, t, '\t') != null);
}

test "accessibility (#148): Shift+Alt+F1 says the keys for regions, the palette and Tab's mode" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    try h.frame();
    h.key(.f1, .{ .shift = true, .alt = true });
    try h.frame();
    const said = h.view.notice.text();
    for ([_][]const u8{ "F6", "Ctrl+Shift+P", "Ctrl+M" }) |k| try std.testing.expect(std.mem.indexOf(u8, said, k) != null);
}
