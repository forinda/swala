// SPDX-License-Identifier: MIT

//! The Markdown preview (#211): shown in the text's place and beside it,
//! following edits and the text's scroll, its blocks read by screen
//! readers, links opening files, local images decoded and remote ones
//! never fetched.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

const doc =
    \\# Title
    \\
    \\Some *text* with [a link](other.md) and [the web](https://example.org/).
    \\
    \\- [x] done
    \\- plain
    \\
    \\![a cat](cat.png)
    \\
    \\![far away](https://example.org/far.png)
    \\
    \\Last words.
    \\
;

/// doc.md, other.md and a 2×2 cat.png in the fixture, doc.md shown.
fn setUp(h: *Harness, p: *harness.ProjectFixture, path_buf: []u8, text: []const u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "doc.md", .data = text });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other.md", .data = "# Other\n" });
    var px: [32 * 20]u32 = @splat(0xff3a8a3a);
    const png = try zui.png.encode(std.testing.allocator, .{ .pixels = &px, .width = 32, .height = 20, .stride = 32 });
    defer std.testing.allocator.free(png);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cat.png", .data = png });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(path_buf, "{s}/doc.md", .{h.view.project.root})));
    try h.w.resize(700, 500, 1);
    try h.frame();
}

test "markdown preview (#211): Ctrl+Shift+V shows it in the text's place, read by screen readers; an edit shows at once; Ctrl+Shift+V again shows the text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf, doc);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.v, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.md_preview_shown);
    _ = nodeOf(&h.ui, .document, "Preview") orelse return error.TestNoPreview;
    _ = nodeOf(&h.ui, .tab, "Preview doc.md") orelse return error.TestNoTabName;
    // A heading named by its text, with its level (zui#1046).
    const title = nodeOf(&h.ui, .heading, "Title") orelse return error.TestNoHeading;
    try std.testing.expectEqual(1, title.level);
    _ = nodeOf(&h.ui, .link, "a link") orelse return error.TestNoLink;
    const done = nodeOf(&h.ui, .checkbox, "done") orelse return error.TestNoTask;
    try std.testing.expect(done.state.checked);
    _ = nodeOf(&h.ui, .list_item, "plain") orelse return error.TestNoItem;
    _ = nodeOf(&h.ui, .image, "a cat") orelse return error.TestNoImage;
    _ = nodeOf(&h.ui, .image, "far away") orelse return error.TestNoAlt;
    // The local image decoded; the remote one never looked up, so never fetched.
    try std.testing.expectEqual(1, h.view.md_preview.images.count());
    var it = h.view.md_preview.images.valueIterator();
    try std.testing.expectEqual(32, it.next().?.*.?.width);
    // Typed in the text (from code, as the preview hides it): shown next frame.
    try h.view.run(.{ .select = .{ .tail = 0, .head = 0 } });
    try h.view.run(.{ .insert = .{ .text = "## Fresh\n\n" } });
    try h.frame();
    try std.testing.expectEqual(2, (nodeOf(&h.ui, .heading, "Fresh") orelse return error.TestEditNotShown).level);
    h.key(.v, .{ .ctrl = true, .shift = true });
    try h.frame();
    try std.testing.expect(!h.view.md_preview_shown);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .document, "Preview"));
}

test "markdown preview (#211): a click on a block puts the caret on its line; a relative link opens the file beside it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf, doc);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try harness.runJsonForTest(&h.view, "{\"markdown_preview_toggle\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.label, "Last words.");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(h.view.lines.start(11), h.caret());
    h.clickNode(.link, "a link");
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "other.md"));
}

test "markdown preview (#211): Ctrl+K V opens it beside the text, the keys staying with the text; it follows the text's scroll" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(std.testing.allocator);
    for (0..200) |i| try long.print(std.testing.allocator, "Paragraph {d}.\n\n", .{i});
    try setUp(&h, &p, &path_buf, long.items);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.key(.k, .{ .ctrl = true });
    h.key(.v, .{});
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.groups.items.len);
    try std.testing.expectEqual(0, h.view.group); // the text keeps the keys
    try std.testing.expect(!h.view.md_preview_shown);
    try std.testing.expect(h.view.groups.items[1].saved.?.md_preview_shown);
    _ = nodeOf(&h.ui, .document, "Preview") orelse return error.TestNoPreview;
    try std.testing.expectEqual(0, h.view.md_preview.synced.?);
    // The text to its end: the preview follows to the same block.
    h.key(.end, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try h.frame();
    const top = h.view.top_line;
    try std.testing.expect(top > 300);
    try std.testing.expectEqual(top, h.view.md_preview.synced.?);
    // The preview shows that paragraph.
    var buf: [32]u8 = undefined;
    _ = nodeOf(&h.ui, .label, try std.fmt.bufPrint(&buf, "Paragraph {d}.", .{top / 2})) orelse return error.TestNotFollowed;
    _ = nodeOf(&h.ui, .label, "Paragraph 0.") == null or return error.TestStillAtTop;
}

const golden_doc =
    \\# Heading one
    \\
    \\A paragraph with *emphasis*, **strong**, ~~struck~~, `code` and [a link](https://example.org/).
    \\
    \\## Lists
    \\
    \\- [x] done
    \\- [ ] to do
    \\  - nested
    \\1. first
    \\
    \\> A quote.
    \\
    \\```zig
    \\const x = 1;
    \\```
    \\
    \\| Name | Size |
    \\|------|------|
    \\| a    | 1    |
    \\
    \\---
    \\
    \\![a cat](cat.png)
    \\
;

fn golden(theme: *const @import("../../theme.zig").Theme, path: []const u8) !void {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.theme = theme.ui;
    h.ui.follow_system = false;
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf, golden_doc);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(480, 520, 1);
    try harness.runJsonForTest(&h.view, "{\"markdown_preview_toggle\": {}}");
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), path);
}

test "markdown preview (#211): each construct drawn, dark and light (goldens)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Theme = @import("../../theme.zig").Theme;
    try golden(&Theme.vscode_dark, "src/testdata/golden/markdown_preview_dark.png");
    try golden(&Theme.vscode_light, "src/testdata/golden/markdown_preview_light.png");
}

test "markdown preview (#211): nothing outside the folder is read or opened, and a FIFO never blocks the frame" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf,
        \\![out](../../../outside.png)
        \\
        \\![pipe](pipe.png)
        \\
        \\![cat](cat.png)
        \\
        \\[out](../../../outside.md)
        \\
    );
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // A FIFO with no writer: a blocking open would hang here.
    var z_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&z_buf, "{s}/pipe.png", .{h.view.project.root}, 0);
    try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o600, 0)));
    try harness.runJsonForTest(&h.view, "{\"markdown_preview_toggle\": {}}");
    try h.frame();
    try h.frame();
    // The image outside never looked up; the FIFO looked up, not read.
    var it = h.view.md_preview.images.iterator();
    var decoded: usize = 0;
    while (it.next()) |e| {
        try std.testing.expect(std.mem.indexOf(u8, e.key_ptr.*, "outside") == null);
        if (e.value_ptr.* != null) decoded += 1;
    }
    try std.testing.expectEqual(2, h.view.md_preview.images.count());
    try std.testing.expectEqual(1, decoded);
    h.clickNode(.link, "out");
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.endsWith(u8, h.view.document.?.path, "doc.md"));
}

test "markdown preview (#394): it belongs to its file: another file in the group shows as text, the Markdown file's tab shows its preview again; only Markdown is previewed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf, doc);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "app.ts", .data = "const a = 1;\n" });
    const md = h.view.document.?;
    h.key(.v, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .document, "Preview") orelse return error.TestNoPreview;
    // Another file opened in the same group: its text, not a preview.
    var ts_buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&ts_buf, "{s}/app.ts", .{h.view.project.root})));
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.md_preview_shown);
    try std.testing.expectEqual(null, nodeOf(&h.ui, .document, "Preview"));
    try std.testing.expectEqual(null, nodeOf(&h.ui, .tab, "Preview app.ts"));
    // Asked for there: said, nothing previewed.
    h.key(.v, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.md_preview_shown);
    try std.testing.expectEqualStrings("Only Markdown files have a preview.", h.view.notice.text());
    // Back on the Markdown file's tab: its preview again.
    for (h.view.tabs.items) |o| if (&o.doc == md) try h.view.showOpen(o);
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.md_preview_shown);
    _ = nodeOf(&h.ui, .tab, "Preview doc.md") orelse return error.TestNoTabName;
}

test "markdown preview (#395): editor actions at the strip's end: Open Preview pressed while it shows, Open Preview to the Side; none for other files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf, doc);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const toggle = nodeOf(&h.ui, .toggle_button, "Markdown Preview") orelse return error.TestNoAction;
    try std.testing.expect(!toggle.state.pressed);
    h.clickNode(.toggle_button, "Markdown Preview");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.md_preview_shown);
    try std.testing.expect((nodeOf(&h.ui, .toggle_button, "Markdown Preview") orelse return error.TestNoAction).state.pressed);
    // Pressed again: the source.
    h.clickNode(.toggle_button, "Markdown Preview");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.md_preview_shown);
    // Beside it: a second group with the preview.
    h.clickNode(.button, "Open Preview to the Side");
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .document, "Preview") orelse return error.TestNoSidePreview;
    // Another file: no actions.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "app.ts", .data = "const a = 1;\n" });
    var ts_buf: [std.fs.max_path_bytes]u8 = undefined;
    @import("../groups.zig").focus(&h.view, 0);
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&ts_buf, "{s}/app.ts", .{h.view.project.root})));
    try h.frame();
    try h.frame();
    var n: usize = 0;
    for (h.ui.semantics) |node| n += @intFromBool(node.role == .toggle_button and std.mem.eql(u8, node.label, "Markdown Preview"));
    // The preview's group still shows doc.md's; the text's group, none.
    try std.testing.expect(n <= 1);
}

test "markdown preview (#481 review): a narrow strip keeps its actions within the half it gives them, the first ones kept" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &path_buf, doc);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const tabs = nodeOf(&h.ui, .tab, "doc.md") orelse return error.TestNoTab;
    // As wide as one action's cell and a half past the tabs' start: room for one.
    const strip_x = tabs.bounds.x;
    const cell = tabs.bounds.h;
    try h.w.resize(@intFromFloat(strip_x + 3 * cell), h.w.height, 1);
    try h.frame();
    try h.frame();
    const toggle = nodeOf(&h.ui, .toggle_button, "Markdown Preview") orelse return error.TestNoAction;
    const width: f32 = @floatFromInt(h.w.width);
    try std.testing.expect(toggle.bounds.x >= width - (width - strip_x) / 2);
    try std.testing.expect(nodeOf(&h.ui, .button, "Open Preview to the Side") == null);
}
