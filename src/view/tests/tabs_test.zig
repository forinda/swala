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
    _ = nodeOf(&h.ui, .tab, "● a.txt") orelse return error.TestExpectedModifiedTab;
    _ = nodeOf(&h.ui, .tab, "b.txt") orelse return error.TestExpectedTab;
}

test "tabs: Ctrl+W closes the shown file, the next one shown; the last closed brings the Welcome tab" {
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
    try std.testing.expect(h.view.document.?.isUntitled());
    // #122: the Welcome tab in its place, the untitled one behind it.
    try std.testing.expect(h.view.welcome_shown);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "Untitled"));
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
    h.clickNode(.button, "Close ● c.txt");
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
    try std.testing.expectEqual(t.open[1], t.files().list.items[0]);
    try std.testing.expectEqual(t.open[0], t.files().list.items[1]);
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
    _ = nodeOf(&h.ui, .tab, "● Untitled") orelse return error.TestExpectedUntitled;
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
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.surface) and std.meta.eql(c.rect.rect, strip)) return;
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
    h.w.inject(.{ .key = .{ .key = .control_left, .code = 0, .mods = .{}, .pressed = false } });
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
    const l = t.files().list.items;
    for ([_][]const u8{ "a.txt", "d.txt", "b.txt", "c.txt" }, l) |want, o| try std.testing.expectEqualStrings(want, std.fs.path.basename(o.doc.path));
    // One open already keeps its place.
    try std.testing.expect(try h.view.openFile(t.open[2].doc.path));
    try std.testing.expectEqual(t.open[2], t.files().list.items[3]);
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
