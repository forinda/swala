// SPDX-License-Identifier: MIT

//! Vim mode in the window (#144): off by default; on, characters are
//! commands in normal mode and text in insert mode, Escape goes back,
//! the mode shows in the status bar, the ex line saves and the keymap
//! still has Ctrl keys.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const Document = @import("../../Document.zig");

fn typeText(h: *Harness, text: []const u8) void {
    h.w.inject(.{ .text = .init(text) });
}

test "vim (#144): off by default, keys type; on, normal mode takes characters as commands, i types, Escape goes back" {
    var h: Harness = undefined;
    try h.init("one two");
    defer h.deinit();
    h.view.status_bar_shown = true;
    try h.w.resize(800, 300, 1);
    typeText(&h, "w");
    try h.frame();
    var got = try h.contents();
    try std.testing.expectEqualStrings("wone two", got);
    std.testing.allocator.free(got);
    try std.testing.expect(nodeOf(&h.ui, .label, "NORMAL") == null);

    try harness.runJsonForTest(&h.view, "{\"set_option\": {\"name\": \"vim_mode\", \"value\": true}}");
    try harness.runJsonForTest(&h.view, "{\"select\": {\"tail\": 0, \"head\": 0}}");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "NORMAL") != null);
    typeText(&h, "d");
    typeText(&h, "w");
    try h.frame();
    got = try h.contents();
    try std.testing.expectEqualStrings("two", got);
    std.testing.allocator.free(got);
    typeText(&h, "A");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "INSERT") != null);
    typeText(&h, "!");
    h.key(.enter, .{});
    typeText(&h, "x");
    try h.frame();
    got = try h.contents();
    try std.testing.expectEqualStrings("two!\nx", got);
    std.testing.allocator.free(got);
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, "NORMAL") != null);
    try std.testing.expectEqual(5, h.caret());
    // `.` repeats the insert, Enter and all.
    typeText(&h, ".");
    try h.frame();
    got = try h.contents();
    try std.testing.expectEqualStrings("two!\nx!\nx", got);
    std.testing.allocator.free(got);
    // Ctrl keys stay the keymap's: Ctrl+A selects all.
    h.key(.a, .{ .ctrl = true });
    try h.frame();
    const s, const e = h.range(0);
    try std.testing.expectEqual(.{ 0, 9 }, .{ s, e });
}

test "vim (#144): the ex line shows in the status bar as typed; :w saves; an unknown command says so" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    var doc = try Document.open(std.testing.allocator, std.testing.io, tmp.dir, "a.txt");
    defer doc.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the document goes
    try h.view.show(&doc.editor, &doc, null);
    h.view.status_bar_shown = true;
    try h.w.resize(800, 300, 1);
    h.view.options.vim_mode = true;
    try h.frame();
    typeText(&h, "x");
    typeText(&h, ":w");
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .label, ":w") != null);
    try std.testing.expect(doc.modified());
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!doc.modified());
    try std.testing.expect(nodeOf(&h.ui, .label, "NORMAL") != null);
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "a.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("ne\n", saved);
    typeText(&h, ":nope");
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.text(), "Not an editor command"));
}
