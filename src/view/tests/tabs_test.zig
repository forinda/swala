// SPDX-License-Identifier: MIT

//! Tabs for the open files (#117): one per file in `Files`, switched by a
//! click or the keys, closed (asking when unsaved), reordered.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const Files = @import("../../files.zig").Files;

/// a.txt, b.txt and c.txt open in tabs, a.txt shown, in a window with
/// room for the strip.
const Tabs = struct {
    p: ProjectFixture,
    open: [3]*Files.Open,
    path_buf: [3][192]u8,

    fn init(t: *Tabs, h: *Harness) !void {
        try t.p.init(h);
        errdefer t.p.deinit();
        try t.p.withFiles(h);
        h.view.open_file = null; // tabs show files themselves
        for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }, 0..) |name, i| {
            try t.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = name });
            const path = try std.fmt.bufPrint(&t.path_buf[i], "{s}/{s}", .{ h.view.project.root, name });
            t.open[i] = try t.p.files.?.open(path);
        }
        try h.view.showOpen(t.open[0]);
        try h.w.resize(600, 300, 1);
        try h.frame();
    }

    fn deinit(t: *Tabs, h: *Harness) void {
        h.view.show(&h.editor, null, null) catch {};
        t.p.deinit();
    }

    fn files(t: *Tabs) *Files {
        return &t.p.files.?;
    }
};

fn shown(h: *Harness) []const u8 {
    return std.fs.path.basename(h.view.document.?.path);
}

fn selectedTab(h: *Harness) ?[]const u8 {
    for (h.ui.semantics) |n| if (n.role == .tab and n.state.selected) return n.label;
    return null;
}

test "tabs: one per open file, the shown one selected; a click on another shows it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |name| _ = nodeOf(&h.ui, .tab, name) orelse return error.TestExpectedTab;
    try std.testing.expectEqualStrings("a.txt", selectedTab(&h).?);
    h.clickNode(.tab, "b.txt");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    try std.testing.expectEqualStrings("b.txt", selectedTab(&h).?);
    // The text shown is b's.
    try std.testing.expectEqual(&t.open[1].doc.editor, h.view.editor);
}

test "tabs: each file's tab has its file's icon before its name" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    const f = try h.built();
    // In each file's tab, left of its middle, an icon drawn (paths): not
    // the close button, which sits at a tab's right end.
    var tabs: usize = 0;
    for (f.semantics.nodes.items) |n| if (n.role == .tab) {
        tabs += 1;
        var icon = false;
        for (f.list.commands.items) |c| if (c == .path) if (zui.path.bounds(c.path)) |b| {
            if (b.x >= n.bounds.x and b.x + b.w <= n.bounds.x + n.bounds.w / 2 and b.y >= n.bounds.y and b.y + b.h <= n.bounds.y + n.bounds.h) icon = true;
        };
        try std.testing.expect(icon);
    };
    try std.testing.expectEqual(3, tabs);
}

test "tabs: Ctrl+PageDown shows the next, Ctrl+PageUp the previous, wrapping" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    h.key(.page_up, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    h.key(.page_up, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    // Typed after a switch goes to the file switched to.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expect(t.open[1].doc.modified());
    try std.testing.expect(!t.open[0].doc.modified());
}

test "tabs: a modified file's tab says so" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try h.frame();
    // zui's dot in the close button's place, described for screen readers.
    try std.testing.expectEqualStrings("Modified", (nodeOf(&h.ui, .tab, "a.txt") orelse return error.TestExpectedModifiedTab).description);
    try std.testing.expectEqualStrings("", (nodeOf(&h.ui, .tab, "b.txt") orelse return error.TestExpectedTab).description);
}

test "tabs: Ctrl+W closes the shown file, the next one shown; the last closed leaves the group empty (#411)" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(@as(usize, 2), t.files().list.items.len);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "a.txt"));
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    // The last tab: the one before it shown.
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(@as(usize, 1), t.files().list.items.len);
    // #411: no tab, no Welcome, the empty page; nothing typed lands.
    try std.testing.expect(!h.view.welcome_shown);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "Untitled"));
    _ = nodeOf(&h.ui, .region, "No file open") orelse return error.TestNoEmptyPage;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try @import("../title_row.zig").title(&h.view, arena.allocator()), "Untitled") == null);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try std.testing.expect(!h.view.document.?.modified());
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "Untitled"));
    // Ctrl+W there: still empty, nothing new made.
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(@as(usize, 1), t.files().list.items.len);
    // Welcome opened and closed again: still no Untitled tab.
    try h.view.showWelcome();
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "Untitled"));
    _ = nodeOf(&h.ui, .region, "No file open") orelse return error.TestNoEmptyPage;
    // Ctrl+N: an untitled file asked for, its only tab; the stand-in gone.
    h.key(.n, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .tab, "Untitled") orelse return error.TestNoUntitled;
    try std.testing.expectEqual(@as(usize, 1), t.files().list.items.len);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .region, "No file open"));
}

test "tabs: a tab's close button closes that file, the one shown stays" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    // Drawn on the tab under the pointer: hover first.
    const r = nodeOf(&h.ui, .tab, "c.txt").?.bounds;
    h.w.inject(.{ .pointer_motion = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
    try h.frame();
    h.clickNode(.button, "Close c.txt");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(@as(usize, 2), t.files().list.items.len);
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "c.txt"));
}

test "tabs: closing a file with changes asks; Cancel keeps it, Discard closes it without saving" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.close_dialog);
    // About this file alone, and the window stays whatever is chosen.
    _ = harness.nodeWith(&h.ui, .label, "a.txt has unsaved changes") orelse return error.TestExpectedSentence;
    h.clickNode(.button, "Cancel");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.close_dialog);
    try std.testing.expectEqual(@as(usize, 3), t.files().list.items.len);
    try std.testing.expect(!h.view.closing);
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Discard");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(@as(usize, 2), t.files().list.items.len);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    const on_disk = try t.p.read("a.txt");
    defer std.testing.allocator.free(on_disk);
    try std.testing.expectEqualStrings("a.txt", on_disk);
}

test "tabs: Save in the dialog saves the file, then closes its tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(@as(usize, 2), t.files().list.items.len);
    const on_disk = try t.p.read("a.txt");
    defer std.testing.allocator.free(on_disk);
    try std.testing.expectEqualStrings("xa.txt", on_disk);
}

test "tabs: closing a modified tab that isn't shown shows it, then asks" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try t.open[2].doc.editor.run(@import("../../Editor.zig").Buffer.local, .{ .insert = .{ .text = "x" } });
    const r = nodeOf(&h.ui, .tab, "c.txt").?.bounds;
    h.w.inject(.{ .pointer_motion = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
    try h.frame();
    h.clickNode(.button, "Close c.txt"); // hovered: the close button in the dot's place
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.close_dialog);
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    try std.testing.expectEqual(@as(usize, 3), t.files().list.items.len);
}

test "tabs: moved in the strip, the files' order follows" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    // The strip's own keys, with the keys on it.
    h.clickNode(.tab, "a.txt");
    try h.frame();
    h.key(.page_down, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(t.open[1], h.view.tabs.items[0]);
    try std.testing.expectEqual(t.open[0], h.view.tabs.items[1]);
    try std.testing.expectEqualStrings("a.txt", selectedTab(&h).?);
    try std.testing.expectEqualStrings("a.txt", shown(&h));
}

test "tabs: Untitled with changes no longer stops another file opening" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    const u = try t.files().untitled();
    try h.view.showOpen(u);
    try h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try std.testing.expect(try h.view.openPath(t.path_buf[1][0 .. h.view.project.root.len + "/b.txt".len]));
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    try h.frame();
    try std.testing.expectEqualStrings("Modified", (nodeOf(&h.ui, .tab, "Untitled") orelse return error.TestExpectedUntitled).description);
}

test "tabs: the strip's row is filled, not see-through between tabs" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    const strip = nodeOf(&h.ui, .tab_list, "Open Files").?.bounds;
    var f = try h.ui.begin(600, 300, 1);
    try h.view.build(&f);
    try f.end();
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.surface) and std.meta.eql(c.rect.bounds, strip)) return;
    return error.TestExpectedStripFill;
}

test "tabs: closing one of two changed files asks about it alone; Save saves only it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try t.open[1].doc.editor.run(@import("../../Editor.zig").Buffer.local, .{ .insert = .{ .text = "y" } });
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    _ = harness.nodeWith(&h.ui, .label, "a.txt has unsaved changes") orelse return error.TestExpectedSentence;
    h.clickNode(.button, "Save");
    try h.frame();
    try h.frame();
    try std.testing.expect(t.open[1].doc.modified()); // b.txt left as it was
    const b = try t.p.read("b.txt");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("b.txt", b);
    try std.testing.expectEqual(@as(usize, 2), t.files().list.items.len);
}

test "tabs: Save on a closing Untitled tab saves it through the save dialog, then closes that tab alone, even with another file changed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    var portal: harness.FakePortal = try .init(&h.ui);
    defer portal.deinit();
    // b.txt changed, not shown: the window has other unsaved work.
    try t.open[1].doc.editor.run(@import("../../Editor.zig").Buffer.local, .{ .insert = .{ .text = "y" } });
    h.key(.n, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("new") });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.document.?.isUntitled());
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.clickNode(.button, "Save");
    try h.frame();
    try h.frame();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = abs_buf[0..try t.p.tmp.dir.realPathFile(std.testing.io, ".", &abs_buf)];
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/new.txt", .{dir});
    var app: harness.SaveApp = .{ .view = &h.view, .portal = &portal, .response = 0, .uri = uri };
    try h.ui.run(std.testing.io, &h.w, &app, harness.SaveApp.build);
    try std.testing.expect(app.answered);
    try h.frame();
    try h.frame();
    const saved = try t.p.read("new.txt");
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("new", saved);
    // Its tab closed; the window and the other files stay.
    try std.testing.expect(!h.view.closing);
    try std.testing.expectEqual(@as(usize, 3), t.files().list.items.len);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "new.txt"));
}

/// Ctrl let go, after Tabs pressed with it held.
fn ctrlUp(h: *Harness) void {
    h.w.inject(.{ .key = .{ .sym = .control_left, .code = 0, .mods = .{}, .pressed = false } });
}

test "tabs (#142): Ctrl+Tab goes to the file used last; held, each Tab one further back; let go, that file is the latest" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    // Used in the order a, b, c: the latest first is c, b, a.
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    h.key(.tab, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    h.key(.tab, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    ctrlUp(&h);
    try h.frame();
    // a is the latest now: c, then b, behind it.
    h.key(.tab, .{ .ctrl = true });
    ctrlUp(&h);
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
    // Ctrl+Shift+Tab walks from the other end: the one used longest ago.
    h.key(.tab, .{ .ctrl = true, .shift = true });
    ctrlUp(&h);
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", shown(&h));
}

test "tabs (#142): closing the file shown shows the one used last, not its neighbour" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    // Used: a, c, then a again; b, a's neighbour, not since the start.
    h.key(.page_up, .{ .ctrl = true });
    try h.frame();
    h.key(.page_down, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("c.txt", shown(&h));
}

test "tabs (#142): a file opened gets its tab right of the one shown" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try t.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "d.txt", .data = "d" });
    var buf: [256]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/d.txt", .{h.view.project.root})));
    const l = h.view.tabs.items;
    for ([_][]const u8{ "a.txt", "d.txt", "b.txt", "c.txt" }, l) |want, o| try std.testing.expectEqualStrings(want, std.fs.path.basename(o.doc.path));
    // One open already keeps its place.
    try std.testing.expect(try h.view.openFile(t.open[2].doc.path));
    try std.testing.expectEqual(t.open[2], h.view.tabs.items[3]);
}

test "tabs (#142): Ctrl+Shift+T opens again the files closed, the last first" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    // Nothing closed: nothing happens.
    h.key(.t, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqual(@as(usize, 3), t.files().list.items.len);
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqual(@as(usize, 1), t.files().list.items.len);
    h.key(.t, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqual(@as(usize, 2), t.files().list.items.len);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    h.key(.t, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    try std.testing.expectEqual(@as(usize, 3), t.files().list.items.len);
}

/// The document nodes ("text"), left to right.
fn texts(h: *Harness, out: []zui.semantics.Node) []zui.semantics.Node {
    var n: usize = 0;
    for (h.ui.semantics) |node| if (node.role == .document and std.mem.eql(u8, node.label, "text") and n < out.len) {
        out[n] = node;
        n += 1;
    };
    std.mem.sort(zui.semantics.Node, out[0..n], {}, struct {
        fn less(_: void, a: zui.semantics.Node, b: zui.semantics.Node) bool {
            return a.bounds.x < b.bounds.x;
        }
    }.less);
    return out[0..n];
}

fn centre(node: zui.semantics.Node) zui.Event.Point {
    return .{ .x = node.bounds.x + node.bounds.w / 2, .y = node.bounds.y + node.bounds.h / 2 };
}

test "groups (#188): Ctrl+Backslash splits right with the file shown; each group its tabs; a tab chosen in the other makes it active" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var buf: [4]zui.semantics.Node = undefined;
    const two = texts(&h, &buf);
    try std.testing.expectEqual(2, two.len);
    try std.testing.expect(two[0].bounds.x + two[0].bounds.w <= two[1].bounds.x);
    // The new group, right, has the keys and one tab: a.txt.
    try std.testing.expectEqual(1, h.view.group);
    try std.testing.expectEqual(1, h.view.tabs.items.len);
    try std.testing.expect(two[1].state.focused);
    // b.txt's tab is the first group's: chosen, that group is active.
    h.clickNode(.tab, "b.txt");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.group);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    // Ctrl+2: the second again, still showing a.txt.
    h.key(.@"2", .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, h.view.group);
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    try std.testing.expect(texts(&h, &buf)[1].state.focused);
    // Its last tab closed: the group goes, a.txt stays open in the first.
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, texts(&h, &buf).len);
    try std.testing.expectEqual(0, h.view.group);
    try std.testing.expectEqual(3, t.files().list.items.len);
    try std.testing.expectEqual(3, h.view.tabs.items.len);
    try std.testing.expect(texts(&h, &buf)[0].state.focused);
}

test "groups (#188): a click on the other group's text gives it the keys, typing there" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    // The second group shows b.txt.
    h.clickNode(.tab, "a.txt"); // the first group's strip comes first
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.group);
    try h.view.showOpen(t.open[1]);
    try h.frame();
    var buf: [4]zui.semantics.Node = undefined;
    // A click on the right text: group 1 (a.txt) active, typing in a.
    h.click(centre(texts(&h, &buf)[1]));
    try h.frame();
    h.w.inject(.{ .text = .init("Z") });
    try h.frame();
    try std.testing.expectEqual(1, h.view.group);
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    const a = try t.open[0].doc.editor.buffer.text.dupe(std.testing.allocator, 0, t.open[0].doc.editor.buffer.len());
    defer std.testing.allocator.free(a);
    try std.testing.expect(std.mem.indexOfScalar(u8, a, 'Z') != null);
    try std.testing.expectEqual("b.txt".len, t.open[1].doc.editor.buffer.len());
}

fn rightClickNode(h: *Harness, role: zui.semantics.Role, label: []const u8) void {
    const b = nodeOf(&h.ui, role, label).?.bounds;
    const p: zui.Event.Point = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
    h.w.inject(.{ .pointer_motion = p });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = p.x, .y = p.y } });
    h.w.inject(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = p.x, .y = p.y } });
}

fn tabLabels(h: *Harness, buf: [][]const u8) [][]const u8 {
    var n: usize = 0;
    for (h.ui.semantics) |node| if (node.role == .tab and n < buf.len) {
        buf[n] = node.label;
        n += 1;
    };
    return buf[0..n];
}

test "tabs: a right click on a tab: Close to the Right, then Close Others; the last tab's Close to the Right disabled" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    rightClickNode(&h, .tab, "c.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Close to the Right").?.state.disabled);
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close to the Right");
    try h.frame();
    try h.frame();
    var buf: [8][]const u8 = undefined;
    var l = tabLabels(&h, &buf);
    try std.testing.expectEqual(2, l.len);
    try std.testing.expectEqualStrings("a.txt", l[0]);
    try std.testing.expectEqualStrings("b.txt", l[1]);
    try std.testing.expectEqual(2, t.files().list.items.len);
    // c.txt reopened, then the others closed from b.txt's menu: b shown.
    h.key(.t, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(3, tabLabels(&h, &buf).len);
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close Others");
    try h.frame();
    try h.frame();
    l = tabLabels(&h, &buf);
    try std.testing.expectEqual(1, l.len);
    try std.testing.expectEqualStrings("b.txt", l[0]);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
}

test "tabs: Ctrl+K Ctrl+W closes every tab, leaving an untitled one; a changed file asks first" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.k, .{ .ctrl = true });
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, t.files().list.items.len);
    try std.testing.expect(t.files().list.items[0].doc.isUntitled());
    // A changed file: the Save Changes? dialog, the others closed first.
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ "a.txt", "b.txt" }) |name| try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ h.view.project.root, name })));
    h.w.inject(.{ .text = .init("x") }); // b.txt changed
    try h.frame();
    h.key(.k, .{ .ctrl = true });
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.close_dialog);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
}

test "groups (#188): a changed file's tab closed while another group has it: no question, the changes kept there" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.close_dialog);
    try std.testing.expectEqual(0, h.view.group);
    try std.testing.expect(t.open[0].doc.modified());
    try std.testing.expectEqual(3, h.view.tabs.items.len);
}

test "groups (#188): only the active group draws its caret" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.@"1", .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.caretShown());
    // The right group's caret, where its geometry puts it: not drawn.
    const groups = @import("../groups.zig");
    groups.activate(&h.view, 1);
    defer groups.activate(&h.view, 0);
    try std.testing.expect(!h.caretShown());
}

test "groups (#188, #112): a toast once, above the status bar, with two groups" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.key(.backslash, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.view.status_bar_shown = true;
    h.key(.equal, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    var n: usize = 0;
    var toast: zui.semantics.Node = undefined;
    for (h.ui.semantics) |node| if (node.role == .status and std.mem.eql(u8, node.label, "Text 110%")) {
        toast = node;
        n += 1;
    };
    try std.testing.expectEqual(1, n);
    const bar = nodeOf(&h.ui, .group, "Status Bar").?.bounds;
    try std.testing.expect(toast.bounds.y + toast.bounds.h <= bar.y);
}

/// Every tab closed: the empty group, its stand-in behind it (#411).
fn emptied(h: *Harness, t: *Tabs) !void {
    for (0..3) |_| {
        h.key(.w, .{ .ctrl = true });
        try h.frame();
    }
    try h.frame();
    try std.testing.expectEqual(@as(usize, 1), t.files().list.items.len);
    _ = nodeOf(&h.ui, .region, "No file open") orelse return error.TestNoEmptyPage;
}

test "tabs (#411, review of #413): on the empty group a menu's edit does nothing, and Ctrl+S asks nowhere to save" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try emptied(&h, &t);
    // As a menu item runs it: through `act`, not the keys' path.
    h.view.menu_action = .{ .command = .{ .insert = .{ .text = "x" } } };
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.document.?.modified());
    _ = nodeOf(&h.ui, .region, "No file open") orelse return error.TestNoEmptyPage;
    h.key(.s, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.save_wanted);
}

test "tabs (#411, review of #413): a file opened beside the empty group's stand-in without being shown (Replace all) shows; no Untitled tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try emptied(&h, &t);
    // As Replace all opens a file it changes: in the list, not shown.
    var buf: [256]u8 = undefined;
    _ = try t.files().open(try std.fmt.bufPrint(&buf, "{s}/b.txt", .{h.view.project.root}));
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "Untitled"));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .region, "No file open"));
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    try std.testing.expectEqual(@as(usize, 1), t.files().list.items.len);
}

test "tabs (#588 review): with the strip hidden, a file opened without being shown (Replace all) still joins the tabs" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.view.options.chrome.tabs = false;
    try h.frame();
    try std.testing.expectEqual(3, h.view.tabs.items.len);
    try t.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "d.txt", .data = "d" });
    var buf: [256]u8 = undefined;
    _ = try t.files().open(try std.fmt.bufPrint(&buf, "{s}/d.txt", .{h.view.project.root}));
    try h.frame();
    try std.testing.expectEqual(4, h.view.tabs.items.len);
}

fn labelsNow(h: *Harness, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (h.ui.semantics) |node| if (node.role == .tab) try w.print("{s}{s} ", .{ node.label, if (std.mem.eql(u8, node.description, "Pinned")) "*" else "" });
    return w.buffered();
}

test "tabs (#532): Pin puts the tab first, no close button, left by Close Others, to the Right, Saved and All; Unpin puts it back after the pinned" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.view.showOpen(t.open[2]);
    try harness.runJsonForTest(&h.view, "{\"toggle_pin_tab\": {}}");
    try h.frame();
    try h.frame();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("c.txt* a.txt b.txt ", try labelsNow(&h, &buf));
    try std.testing.expect(nodeOf(&h.ui, .button, "Close c.txt") == null);
    _ = nodeOf(&h.ui, .button, "Close a.txt") orelse return error.TestExpectedClose;
    // Close Others on a: c stays (pinned), b goes.
    try h.view.showOpen(t.open[0]);
    try harness.runJsonForTest(&h.view, "{\"close_other_tabs\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("c.txt* a.txt ", try labelsNow(&h, &buf));
    try harness.runJsonForTest(&h.view, "{\"close_all_tabs\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("c.txt* ", try labelsNow(&h, &buf));
    // Unpinned: a plain tab again.
    try harness.runJsonForTest(&h.view, "{\"toggle_pin_tab\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("c.txt ", try labelsNow(&h, &buf));
}

test "tabs (#532): Close Saved closes the tabs without unsaved edits, the pinned and the modified kept" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.view.showOpen(t.open[1]);
    try h.view.editor.run(@import("../../Buffer.zig").local, .{ .insert = .{ .text = "x" } });
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"close_saved_tabs\": {}}");
    try h.frame();
    try h.frame();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("b.txt ", try labelsNow(&h, &buf));
    try std.testing.expect(!h.view.close_dialog); // nothing asked
}

test "tabs (#532): Keep Open makes the preview a tab for good" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    h.view.preview = t.open[0];
    try harness.runJsonForTest(&h.view, "{\"keep_open\": {}}");
    try std.testing.expectEqual(null, h.view.preview);
}

test "tabs (#532): Move to Group: into a new group right, gone from the first; then back into group 1, the new group closed with its last tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 300, 1);
    try h.view.showOpen(t.open[1]);
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 0}}");
    try h.frame();
    try h.frame();
    const groups = @import("../groups.zig");
    try std.testing.expectEqual(2, groups.count(&h.view));
    try std.testing.expectEqual(1, h.view.group);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    try std.testing.expectEqual(1, h.view.tabs.items.len);
    try std.testing.expect(std.mem.indexOfScalar(*Files.Open, h.view.groups.items[0].saved.?.tabs.items, t.open[1]) == null);
    try harness.runJsonForTest(&h.view, "{\"move_to_group\": {\"group\": 1}}");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(1, groups.count(&h.view));
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    try std.testing.expect(std.mem.indexOfScalar(*Files.Open, h.view.tabs.items, t.open[1]) != null);
}

test "tabs (#532): a tab's menu has the file's items; Copy Relative Path copies that tab's path; Cut and New File off; Shift+F10 on the strip opens the shown tab's" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(600, 1200, 1); // room for the whole menu
    try h.frame();
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menuitem, "Close Saved") orelse return error.TestExpectedMenu;
    _ = nodeOf(&h.ui, .menuitem, "Pin") orelse return error.TestExpectedPin;
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Cut").?.state.disabled);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "New File…").?.state.disabled);
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Rename…").?.state.disabled);
    h.clickNode(.menuitem, "Copy Relative Path");
    try h.frame();
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("b.txt", h.w.clipboard() orelse return error.TestNothingCopied);
    try std.testing.expectEqualStrings("a.txt", shown(&h)); // the shown tab stays
    // The keys on the strip: Shift+F10 opens the shown tab's menu.
    h.clickNode(.tab, "a.txt");
    try h.frame();
    try h.frame();
    h.key(.f10, .{ .shift = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menuitem, "Close Saved") orelse return error.TestExpectedMenuByKey;
}

test "tabs (#532): Reveal in Explorer shows the explorer with the file's row selected" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.view.showOpen(t.open[2]);
    try harness.runJsonForTest(&h.view, "{\"reveal_in_explorer\": {}}");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.explorer.shown);
    try std.testing.expectEqualStrings("c.txt", h.view.explorer.selectedPath().?);
}

test "tabs (#532 review): pinning the preview tab keeps it; Ctrl+W leaves a pinned tab; a pinned, modified tab reads both; the menu is named for its tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(600, 1200, 1);
    h.view.preview = t.open[0];
    try harness.runJsonForTest(&h.view, "{\"toggle_pin_tab\": {}}");
    try std.testing.expectEqual(null, h.view.preview);
    try h.view.closeShownTab();
    try h.frame();
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    try h.view.editor.run(@import("../../Buffer.zig").local, .{ .insert = .{ .text = "x" } });
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("Pinned, Modified", nodeOf(&h.ui, .tab, "a.txt").?.description);
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menu, "b.txt") orelse return error.TestMenuNotNamed;
}

/// The menu items shown now, by label.
fn menuHas(h: *Harness, label: []const u8) bool {
    return nodeOf(&h.ui, .menuitem, label) != null;
}

test "tabs (#608): a page tab's menu: Close, Close Others, to the Right, All, Split Right, Move to Group; no file items; named for its page" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 1200, 1);
    try h.view.showWelcome();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Welcome");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menu, "Welcome") orelse return error.TestMenuNotNamed;
    for ([_][]const u8{ "Close", "Close Others", "Close to the Right", "Close All", "Split Right", "Move to Group" }) |l| if (!menuHas(&h, l)) {
        std.debug.print("no {s}\n", .{l});
        return error.TestMissingItem;
    };
    for ([_][]const u8{ "Close Saved", "Keep Open", "Pin", "Reveal in Explorer", "Copy Path", "Copy Relative Path", "Copy Breadcrumbs Path", "Open Changes", "Rename…" }) |l| if (menuHas(&h, l)) {
        std.debug.print("has {s}\n", .{l});
        return error.TestFileItem;
    };
    // Close: the page goes, the file behind it shows.
    h.clickNode(.menuitem, "Close");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.welcome);
    try std.testing.expectEqualStrings("a.txt", shown(&h));
    // The keys: Shift+F10 with About shown opens About's.
    try h.view.showAbout();
    try h.frame();
    try h.frame();
    h.clickNode(.tab, "About swala");
    try h.frame();
    h.key(.f10, .{ .shift = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .menu, "About swala") orelse return error.TestNoMenuByKey;
    try std.testing.expect(!menuHas(&h, "Close Saved"));
}

test "tabs (#608): Close Others on a page closes the other pages and the files; on a file, the pages too; Close All closes pages and files" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 1200, 1);
    try h.view.showWelcome();
    try h.view.showAbout();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Welcome");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close Others");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.welcome and h.view.welcome_shown and !h.view.about);
    for (h.view.tabs.items) |o| try std.testing.expect(o.stand_in or o.doc.isUntitled());
    // Files again, and About; Close Others on b.txt closes Welcome and About.
    var pb: [256]u8 = undefined;
    for ([_][]const u8{ "a.txt", "b.txt" }) |name| try h.view.showOpen(try t.p.files.?.open(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ h.view.project.root, name })));
    try h.view.showWelcome();
    try h.view.showAbout();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close Others");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.welcome and !h.view.about);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
    // Close All on a page: pages and files.
    h.view.showSettings();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Settings");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close All");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.settings_tab);
    for (h.view.tabs.items) |o| try std.testing.expect(o.stand_in or o.doc.isUntitled());
}

test "tabs (#608): Split Right and Move to Group take a page to that group, its kind and state with it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 1200, 1);
    const groups = @import("../groups.zig");
    const tabs = @import("../tabs.zig");
    h.view.showSettings();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Settings");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Split Right");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, groups.count(&h.view));
    try std.testing.expectEqual(1, h.view.group);
    try std.testing.expect(h.view.settings_tab and h.view.settings_shown);
    try std.testing.expect(!h.view.groups.items[0].saved.?.settings_tab);
    // A plugin's details, kept, moved back into group 1 by Move to Group.
    h.view.showPluginDetails("pets", "Pets", true);
    try h.frame();
    try std.testing.expect(try tabs.movePage(&h.view, .plugin, 1));
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.group);
    try std.testing.expect(h.view.plugin_tab and h.view.plugin_tab_shown and h.view.plugin_tab_pinned);
    try std.testing.expectEqualStrings("pets", h.view.pluginTabId());
    const other = h.view.groups.items[1].saved.?;
    try std.testing.expect(!other.plugin_tab and other.settings_tab);
    // Into the group it's in: nothing.
    try std.testing.expect(!try tabs.movePage(&h.view, .plugin, 1));
}

test "tabs (#556 review): a bulk close with nothing it may close is off; Move to Group into the group it's in says so" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(600, 1200, 1);
    t.open[1].pinned = true;
    t.open[2].pinned = true;
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "a.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Close Others").?.state.disabled);
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Close All").?.state.disabled);
    try std.testing.expect(!nodeOf(&h.ui, .menuitem, "Close Saved").?.state.disabled);
    h.key(.escape, .{});
    try h.frame();
    t.open[0].pinned = true;
    try h.frame();
    rightClickNode(&h, .tab, "a.txt");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Close All").?.state.disabled);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Close Saved").?.state.disabled);
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Close to the Right").?.state.disabled);
    const why = (try @import("../tabs.zig").moveShownToGroup(&h.view, 1, .right)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.indexOf(u8, why, "already") != null);
}

test "tabs (#608 review): with two groups, a page's menu stays on that page; Close closes it, not a file" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(1200, 1200, 1);
    try harness.runJsonForTest(&h.view, "{\"split_editor\": {}}");
    try h.frame();
    const groups = @import("../groups.zig");
    groups.focus(&h.view, 0);
    try h.view.showWelcome();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Welcome");
    for (0..4) |_| try h.frame();
    _ = nodeOf(&h.ui, .menu, "Welcome") orelse return error.TestMenuLost;
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Close Saved") == null);
    h.clickNode(.menuitem, "Close");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(0, h.view.group);
    try std.testing.expect(!h.view.welcome);
    try std.testing.expectEqual(3, h.view.tabs.items.len);
}

test "tabs (#608 review): Close Others on a page in a second group keeps the group and the page" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(1200, 1200, 1);
    try harness.runJsonForTest(&h.view, "{\"split_editor\": {}}");
    try h.frame();
    const groups = @import("../groups.zig");
    try std.testing.expectEqual(1, h.view.group);
    h.view.showSettings();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Settings");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close Others");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, groups.count(&h.view));
    try std.testing.expectEqual(1, h.view.group);
    try std.testing.expect(h.view.settings_tab and h.view.settings_shown);
    try std.testing.expect(!h.view.groups.items[0].saved.?.settings_tab);
}

test "tabs (#608 review): Close Others asking Save Changes? midway leaves the file it asks about shown" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 1200, 1);
    try h.view.showOpen(t.open[1]);
    try h.view.editor.run(@import("../../Buffer.zig").local, .{ .insert = .{ .text = "x" } });
    try h.view.showWelcome();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Welcome");
    try h.frame();
    try h.frame();
    h.clickNode(.menuitem, "Close Others");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.closing_tab != null);
    try std.testing.expect(!h.view.welcome_shown and h.view.welcome);
    try std.testing.expectEqualStrings("b.txt", shown(&h));
}

test "tabs (#608 review): Split Right and New Group Right off on a page with no file behind it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 1200, 1);
    try harness.runJsonForTest(&h.view, "{\"close_all_tabs\": {}}");
    try h.frame();
    try h.view.showWelcome();
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "Welcome");
    try h.frame();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .menuitem, "Split Right").?.state.disabled);
    try std.testing.expect(!try @import("../tabs.zig").movePage(&h.view, .welcome, 0));
}

test "tabs (#608 review): close_other_tabs with a page shown keeps it and closes the rest; close_all_tabs closes pages too" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.view.showWelcome();
    h.view.showSettings();
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"close_other_tabs\": {}}");
    try h.frame();
    try std.testing.expect(h.view.settings_tab and h.view.settings_shown and !h.view.welcome);
    for (h.view.tabs.items) |o| try std.testing.expect(o.stand_in or o.doc.isUntitled());
    try harness.runJsonForTest(&h.view, "{\"close_all_tabs\": {}}");
    try h.frame();
    try std.testing.expect(!h.view.settings_tab);
}

test "tabs (#606 review): one file and a page: the file's Close Others is on (it closes the page); every file pinned and a page: Close All is on" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var t: Tabs = undefined;
    try t.init(&h);
    defer t.deinit(&h);
    try h.w.resize(900, 1200, 1);
    // One file left.
    var pb: [256]u8 = undefined;
    const b = try t.p.files.?.open(try std.fmt.bufPrint(&pb, "{s}/b.txt", .{h.view.project.root}));
    try h.view.showOpen(b);
    try h.view.closeOtherTabs();
    try h.view.showWelcome();
    try h.view.showOpen(b);
    try h.frame();
    try h.frame();
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    const others = nodeOf(&h.ui, .menuitem, "Close Others") orelse return error.TestNoItem;
    try std.testing.expect(!others.state.disabled);
    h.key(.escape, .{});
    try h.frame();
    b.pinned = true;
    try h.frame();
    rightClickNode(&h, .tab, "b.txt");
    try h.frame();
    try h.frame();
    const all = nodeOf(&h.ui, .menuitem, "Close All") orelse return error.TestNoItem;
    try std.testing.expect(!all.state.disabled);
}
