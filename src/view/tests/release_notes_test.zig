// SPDX-License-Identifier: MIT

//! What's New (#586) from the window: `show_release_notes` opens the
//! page tab, a `document` read as its title; Ctrl+W closes it; About
//! takes its place; `release_notes` answers agents.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const version = @import("build_options").version;
const zui = @import("zui");
const page = @import("../release_notes_page.zig");

test "release notes (#586): What's New opens as a page tab, its notes a document; Ctrl+W closes it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    try p.withFiles(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try h.w.resize(900, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"show_release_notes\": {}}");
    try h.frame();
    const title = "What's New in swala " ++ version;
    _ = harness.nodeOf(&h.ui, .tab, title) orelse return error.TestNoTab;
    _ = harness.nodeOf(&h.ui, .document, title) orelse return error.TestNoPage;
    // About in its place.
    try h.view.showAbout();
    try h.frame();
    _ = harness.nodeOf(&h.ui, .tab, "About swala") orelse return error.TestNoAbout;
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .tab, title));
    try h.view.showReleaseNotes();
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.about);
}

test "release notes (#586): release_notes gives each version, its date and items; since leaves the older out" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.json.ObjectMap = .empty;
    try args.put(a, "since", .{ .string = "0.8.0" });
    const out = (try commands.run(&h.view, a, Buffer.local, "release_notes", .{ .object = args })).?;
    const list = try std.json.parseFromSliceLeaky(std.json.Value, a, out, .{});
    try std.testing.expect(list.array.items.len >= 1);
    for (list.array.items) |e| try std.testing.expect(!std.mem.eql(u8, e.object.get("version").?.string, "0.8.0"));
    try std.testing.expect(list.array.items[0].object.get("items").?.array.items.len > 0);
}

test "release notes (#586): the page drawn, breaking changes first" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    try p.withFiles(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try h.w.resize(900, 600, 1);
    h.ui.theme = @import("../../theme.zig").Theme.vscode_dark.ui;
    h.ui.follow_system = false;
    const sample =
        \\## [0.10.0] - 2026-12-28
        \\
        \\### Added
        \\
        \\- **settings:** a Keyboard Shortcuts page ([#589](https://github.com/forinda/swala/pull/589))
        \\- **notes:** What's New after an update
        \\- **Breaking:** `toggle_foo` is now `toggle_bar`: rename it in keymap.json
        \\
        \\### Fixed
        \\
        \\- the menu bar keeps its keys while recording
        \\
        \\## [0.9.0] - 2026-12-25
        \\
        \\- **composer:** mentions as chips
        \\
    ;
    try h.view.showReleaseNotes();
    if (h.view.notes) |*n| n.deinit();
    h.view.notes = try page.makeFrom(std.testing.allocator, sample, "0.10.0", @import("../../release_notes.zig").Version.parse("0.8.0"), false);
    try h.frame();
    _ = harness.nodeOf(&h.ui, .document, "What's New in swala 0.10.0") orelse return error.TestNoPage;
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/release_notes_dark.png");
}

fn focusedNode(ui: *const zui.Ui) ?zui.semantics.Node {
    for (ui.semantics) |n| if (n.state.focused) return n;
    return null;
}

test "release notes (#586 review): the page has the keys when it opens; End, Tab to a link bring it into view; headings and items as nodes" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    try p.withFiles(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try h.w.resize(900, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"show_release_notes\": {}}");
    try h.frame();
    try h.frame();
    const title = "What's New in swala " ++ version;
    const doc = focusedNode(&h.ui) orelse return error.TestNoFocus;
    try std.testing.expectEqual(zui.semantics.Role.document, doc.role);
    try std.testing.expectEqualStrings(title, doc.label);
    // Each version a heading; items as list items, not a Tab stop each.
    var headings: usize = 0;
    var items: usize = 0;
    var last_link: ?zui.semantics.Node = null;
    for (h.ui.semantics) |n| {
        // Headings with a level (zui#1046), named by their text.
        if (n.role == .heading and n.level >= 1 and std.mem.startsWith(u8, n.label, "swala ")) headings += 1;
        if (n.role == .list_item) items += 1;
        if (n.role == .link) last_link = n;
    }
    try std.testing.expect(headings >= 2 and items >= 2);
    try std.testing.expect(last_link.?.bounds.y > 600);
    // End: the last link in view.
    h.key(.end, .{});
    try h.frame();
    try h.frame();
    for (h.ui.semantics) |n| if (n.role == .link) {
        last_link = n;
    };
    try std.testing.expect(last_link.?.bounds.y < 600);
    // Home, then Tab through links: the one focused stays in view.
    h.key(.home, .{});
    try h.frame();
    for (0..12) |_| {
        h.key(.tab, .{});
        try h.frame();
        try h.frame();
    }
    const on = focusedNode(&h.ui) orelse return error.TestNoFocus;
    try std.testing.expectEqual(zui.semantics.Role.link, on.role);
    try std.testing.expect(on.bounds.y >= 0 and on.bounds.y + on.bounds.h <= 600);
}

test "release notes (#586 review): opened behind a file named, its tab there but the file shown; About's facts not gathered for it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    try p.withFiles(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try h.w.resize(900, 600, 1);
    try h.view.openNotes(null, false, true);
    try h.frame();
    _ = harness.nodeOf(&h.ui, .tab, "What's New in swala " ++ version) orelse return error.TestNoTab;
    try std.testing.expect(!h.view.about_shown);
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .document, "What's New in swala " ++ version));
    try h.view.showReleaseNotes();
    try std.testing.expect(h.view.about_shown and !h.view.aboutShownAnywhere());
    try h.view.showAbout();
    try std.testing.expect(h.view.aboutShownAnywhere());
}

test "release notes (#586 review): release_notes refuses an argument it doesn't know" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.json.ObjectMap = .empty;
    try args.put(a, "sinse", .{ .string = "0.8.0" });
    try std.testing.expectError(error.BadArguments, commands.run(&h.view, a, Buffer.local, "release_notes", .{ .object = args }));
}

test "release notes (#593 review): another tab chosen, then What's New's again: still What's New" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    try p.withFiles(&h);
    defer {
        h.view.show(&h.editor, null, null) catch {};
        p.deinit();
    }
    try h.w.resize(900, 600, 1);
    try harness.runJsonForTest(&h.view, "{\"show_release_notes\": {}}");
    try h.frame();
    const title = "What's New in swala " ++ version;
    try h.view.showWelcome();
    try h.frame();
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .document, title));
    const tab = harness.nodeOf(&h.ui, .tab, title) orelse return error.TestNoTab;
    h.click(.{ .x = tab.bounds.x + tab.bounds.w / 2, .y = tab.bounds.y + tab.bounds.h / 2 });
    try h.frame();
    try h.frame();
    _ = harness.nodeOf(&h.ui, .document, title) orelse return error.TestNotNotes;
}
