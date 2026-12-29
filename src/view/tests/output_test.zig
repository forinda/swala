// SPDX-License-Identifier: MIT

//! The Output panel (#361): `toggle_output` shows the bottom panel on
//! Output, a channel's text as a read-only document, a picker of the
//! channels, Copy All and Clear; `showOutput` by a channel's name.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;
const Output = @import("../../output.zig").Output;

fn documentWith(h: *Harness, prefix: []const u8) ?zui.semantics.Node {
    for (h.ui.semantics) |n| if (n.role == .document and std.mem.startsWith(u8, n.label, prefix)) return n;
    return null;
}

test "output (#361): toggle_output shows a channel's text as a document; Copy All, Clear; toggled again it closes" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    try h.w.resize(800, 500, 1);
    // Nothing yet: said.
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    _ = harness.nodeWith(&h.ui, .label, "Output: nothing said yet") orelse return error.TestNotSaid;
    out.append("swala", "   0.001 info(swala): started\n");
    out.append("zls (zig)", "info: ready\nwarning: slow\n");
    try h.frame();
    const doc = documentWith(&h, "Output: swala, 1 line") orelse return error.TestNoDocument;
    try std.testing.expectEqualStrings("   0.001 info(swala): started\n", doc.value);
    // The other channel, picked by name.
    h.view.problems.showOutput("zls (zig)");
    try h.frame();
    const zls = documentWith(&h, "Output: zls (zig), 2 lines") orelse return error.TestNoDocument;
    try std.testing.expectEqualStrings("info: ready\nwarning: slow\n", zls.value);
    h.clickNode(.button, "Copy All");
    try h.frame();
    try std.testing.expectEqualStrings("info: ready\nwarning: slow\n", h.w.clipboard() orelse return error.TestNothingCopied);
    // Clear built the frame Copy All was pressed in too (#606 review).
    _ = harness.nodeWith(&h.ui, .button, "Clear") orelse return error.TestClearGone;
    // Each said (no feedback before).
    try std.testing.expectEqualStrings("Copied 2 lines of zls (zig)", h.view.toasts.entries[h.view.toasts.len - 1].text());
    h.clickNode(.button, "Clear");
    try h.frame();
    try h.frame();
    _ = documentWith(&h, "Output: zls (zig), 0 lines") orelse return error.TestNotCleared;
    try std.testing.expectEqualStrings("Cleared zls (zig)", h.view.toasts.entries[h.view.toasts.len - 1].text());
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try std.testing.expect(documentWith(&h, "Output:") == null);
    try std.testing.expect(!h.view.problems.open);
}

test "output (#361): Problems' tabs offer Output; toggle_problems from Output goes back to the problems" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    // Tabs, not buttons: a tab list along the title row's start.
    const strip = harness.nodeOf(&h.ui, .tab_list, "Panels") orelse return error.TestNoTabs;
    try std.testing.expect(harness.nodeOf(&h.ui, .tab, "Output").?.bounds.x < strip.bounds.x + strip.bounds.w);
    try std.testing.expect(strip.bounds.x < h.view.dock.rect.x + 200);
    h.clickNode(.tab, "Output");
    try h.frame();
    try h.frame();
    _ = documentWith(&h, "Output: swala") orelse return error.TestNotShown;
    try harness.runJsonForTest(&h.view, "{\"toggle_problems\": {}}");
    try h.frame();
    try std.testing.expect(h.view.problems.open and h.view.problems.tab == .problems);
}

test "output (#379 review): leaving Output for Problems keeps the focus for the problems' list; focus_problems shows Problems" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    out.append("swala", "hello\n");
    try h.w.resize(800, 500, 1);
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    try h.frame();
    h.clickNode(.tab, "Problems");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.problemsList(&h.ui).?.state.focused);
    // From Output again, focus_problems (F6's region, the palette).
    h.clickNode(.tab, "Output");
    try h.frame();
    try harness.runJsonForTest(&h.view, "{\"focus_problems\": {}}");
    try h.frame();
    try std.testing.expect(h.view.problems.tab == .problems);
}

test "output (#361): a grammar that crashed swala last time: said once in a warning, its report in Output's Grammars channel, Show Output opens it" {
    const crash = @import("../../syntax/crash.zig");
    if (!crash.Flags.supported) return error.SkipZigTest;
    const level = std.testing.log_level;
    defer std.testing.log_level = level;
    std.testing.log_level = .err;
    const highlight = @import("../../syntax/highlight.zig");
    const languages = @import("../../syntax/languages.zig");
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "crashed-python-99999999", .data = "" });
    const py: languages.Language = .{ .names = &.{"python"}, .extensions = &.{".py"}, .highlights = "", .injections = "" };
    const list = [_]*const languages.Language{&py};
    languages.plugins = &list;
    defer languages.plugins = &.{};
    var flags: crash.Flags = .init(std.testing.io, tmp.dir);
    flags.path = "/state/swala";
    var set = highlight.Set.init(std.testing.allocator, &@import("../../theme.zig").Theme.dark);
    set.flags = &flags;
    defer set.deinit();
    h.view.reportCrashes(&set);
    try h.w.resize(800, 500, 1);
    try h.frame();
    try h.frame();
    _ = harness.nodeWith(&h.ui, .alert, "python's grammar crashed swala last time") orelse return error.TestNotSaid;
    const got = (try out.read(std.testing.allocator, "Grammars")) orelse return error.TestNoChannel;
    defer std.testing.allocator.free(got.text);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "python: its grammar crashed swala last time") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "/state/swala/crashed-python-*") != null);
    h.clickNode(.button, "Show Output");
    try h.frame();
    try h.frame();
    _ = documentWith(&h, "Output: Grammars") orelse return error.TestNotShown;
    // Reported once.
    h.view.reportCrashes(&set);
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .alert, "python's grammar") == null);
}

test "output (#362): a plugin's grammar its probe refused or that crashed its probe: said once, why in Output's Grammars channel" {
    const level = std.testing.log_level;
    defer std.testing.log_level = level;
    std.testing.log_level = .err;
    const highlight = @import("../../syntax/highlight.zig");
    const languages = @import("../../syntax/languages.zig");
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    var lib: languages.Library = .{ .path = "/p/ruby/ruby.so", .symbol = "tree_sitter_ruby" };
    lib.probed = .{ .crashed = 11 };
    const rb: languages.Language = .{ .names = &.{"ruby"}, .extensions = &.{".rb"}, .library = &lib, .highlights = "", .injections = "" };
    const list = [_]*const languages.Language{&rb};
    languages.plugins = &list;
    defer languages.plugins = &.{};
    var set = highlight.Set.init(std.testing.allocator, &@import("../../theme.zig").Theme.dark);
    defer set.deinit();
    h.view.reportCrashes(&set);
    try h.w.resize(800, 500, 1);
    try h.frame();
    try h.frame();
    _ = harness.nodeWith(&h.ui, .alert, "ruby's grammar crashed its check") orelse return error.TestNotSaid;
    const got = (try out.read(std.testing.allocator, "Grammars")) orelse return error.TestNoChannel;
    defer std.testing.allocator.free(got.text);
    try std.testing.expectEqualStrings("ruby: /p/ruby/ruby.so: it crashed its probe (signal 11); colored by a lexer, never loaded into swala.\n", got.text);
    h.view.reportCrashes(&set);
    const again = (try out.read(std.testing.allocator, "Grammars")).?;
    defer std.testing.allocator.free(again.text);
    try std.testing.expectEqual(got.text.len, again.text.len);
}

test "output (#379 review): a grammar said once by its name, not its place in the plugins' list; a reason too long for the line cut, not left out" {
    const level = std.testing.log_level;
    defer std.testing.log_level = level;
    std.testing.log_level = .err;
    const highlight = @import("../../syntax/highlight.zig");
    const languages = @import("../../syntax/languages.zig");
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    var lib: languages.Library = .{ .path = "/p/ruby/ruby.so", .symbol = "tree_sitter_ruby" };
    lib.probed = .{ .crashed = 11 };
    const rb: languages.Language = .{ .names = &.{"ruby"}, .extensions = &.{".rb"}, .library = &lib, .highlights = "", .injections = "" };
    var lib2: languages.Library = .{ .path = "/p/lua/lua.so", .symbol = "tree_sitter_lua" };
    const long: [2000]u8 = @splat('w');
    lib2.probed = .{ .refused = &long };
    const lua: languages.Language = .{ .names = &.{"lua"}, .extensions = &.{".lua"}, .library = &lib2, .highlights = "", .injections = "" };
    var set = highlight.Set.init(std.testing.allocator, &@import("../../theme.zig").Theme.dark);
    defer set.deinit();
    const one = [_]*const languages.Language{&rb};
    languages.plugins = &one;
    defer languages.plugins = &.{};
    h.view.reportCrashes(&set);
    // Plugins reloaded: lua comes first, ruby moves. Ruby isn't said again;
    // lua is, its reason cut.
    const two = [_]*const languages.Language{ &lua, &rb };
    languages.plugins = &two;
    h.view.reportCrashes(&set);
    const got = (try out.read(std.testing.allocator, "Grammars")) orelse return error.TestNoChannel;
    defer std.testing.allocator.free(got.text);
    try std.testing.expectEqual(1, std.mem.count(u8, got.text, "ruby:"));
    try std.testing.expectEqual(1, std.mem.count(u8, got.text, "lua: /p/lua/lua.so: www"));
    try std.testing.expect(std.mem.endsWith(u8, got.text, "…\n"));
}

test "output (#491): the filter shows only the lines that match, counted; Match Case and Regex; Escape empties it first" {
    var h: Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    var out: Output = .init(std.testing.allocator);
    defer out.deinit();
    h.view.output = &out;
    try h.w.resize(800, 500, 1);
    out.append("app", "GET /a 200\nGET /b 500\nPOST /c 500\nget /d 200\n");
    try harness.runJsonForTest(&h.view, "{\"toggle_output\": {}}");
    try h.frame();
    h.clickNode(.text_input, "Filter lines");
    try h.frame();
    h.w.inject(.{ .text = .init("get") });
    try h.frame();
    try h.frame();
    const doc = documentWith(&h, "Output: app, 3 of 4 lines") orelse return error.TestNoDocument;
    try std.testing.expectEqualStrings("GET /a 200\nGET /b 500\nget /d 200\n", doc.value);
    _ = nodeOf(&h.ui, .status, "3 of 4 lines") orelse return error.TestNoCount;
    // Alt+C in the field, as the find bar's.
    h.key(.c, .{ .alt = true });
    try h.frame();
    try h.frame();
    _ = documentWith(&h, "Output: app, 1 of 4 lines") orelse return error.TestNoDocument;
    // New lines change the count shown, not what's said.
    out.append("app", "GET /e 200\n");
    try h.frame();
    try h.frame();
    _ = documentWith(&h, "Output: app, 1 of 5 lines") orelse return error.TestNoDocument;
    _ = nodeOf(&h.ui, .status, "1 of 4 lines") orelse return error.TestSaidAgain;
    // A regex.
    h.clickNode(.toggle_button, "Match Case");
    h.clickNode(.toggle_button, "Use Regular Expression");
    h.clickNode(.text_input, "Filter lines");
    try h.frame();
    h.key(.a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init(" 5\\d\\d$") });
    try h.frame();
    try h.frame();
    const errs = documentWith(&h, "Output: app, 2 of 5 lines") orelse return error.TestNoDocument;
    try std.testing.expectEqualStrings("GET /b 500\nPOST /c 500\n", errs.value);
    // A pattern that isn't one: why, every line kept.
    h.w.inject(.{ .text = .init("(") });
    try h.frame();
    try h.frame();
    _ = nodeOf(&h.ui, .status, "Invalid pattern: unclosed group") orelse return error.TestNoWhy;
    _ = documentWith(&h, "Output: app, Invalid pattern: unclosed group") orelse return error.TestNoDocument;
    // Escape empties it, the panel kept; again, it hides.
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    _ = documentWith(&h, "Output: app, 5 lines") orelse return error.TestNoDocument;
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(documentWith(&h, "Output: app") == null);
}
