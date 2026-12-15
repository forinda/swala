// SPDX-License-Identifier: MIT

//! Plugin suggestions (#217): a bar for a file swala can't color, once a
//! run per plugin; "Don't Suggest" kept in the state folder.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const suggest = @import("../../suggest.zig");
const bar = @import("../suggest_bar.zig");

const index =
    \\{ "schema": 1, "plugins": [
    \\  { "id": "python", "version": "0.1.0", "name": "Python", "swala": ">=0.0.1",
    \\    "kinds": ["grammars", "language_servers"], "languages": ["python"],
    \\    "file_types": [".py"], "files": [], "url": "https://example.org/python.tar.gz" } ] }
;
const want: suggest.Want = .{ .name = "x.py", .language = null, .has_server = false };

test "suggestions (#217): a bar for an unknown file; once a run; Don't Suggest kept; off by setting" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = &h.view.suggestion;
    s.index = try suggest.parse(std.testing.allocator, index);
    s.store = .{ .io = std.testing.io, .dir = tmp.dir };
    try h.w.resize(900, 300, 1);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "the Python plugin (grammar, language server)") != null);
    // Agents see it (and can't install: no command does).
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const installed = [_]bar.Installed{.{ .id = "zig-extra", .enabled = false }};
        s.installed = &installed;
        defer s.installed = &.{};
        const got = (try @import("../../commands.zig").run(&h.view, arena.allocator(), 7, "list_plugins", null)).?;
        try std.testing.expectEqualStrings("{\"installed\":[{\"id\":\"zig-extra\",\"enabled\":false}],\"suggested\":[\"python\"],\"showing\":\"python\"}", got);
    }
    // Closed (not now): not suggested again this run.
    h.clickNode(.button, "Close");
    try h.frame();
    try std.testing.expect(!s.revealed);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try std.testing.expect(!s.revealed);
    // Next run: suggested again; Don't Suggest keeps it from the next.
    for (s.shown.items) |x| std.testing.allocator.free(x);
    s.shown.clearRetainingCapacity();
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    h.clickNode(.button, "Don't Suggest Python");
    try h.frame();
    try std.testing.expect(!s.revealed);
    const kept = try suggest.loadDeclined(std.testing.allocator, std.testing.io, tmp.dir);
    defer {
        for (kept) |k| std.testing.allocator.free(k);
        std.testing.allocator.free(kept);
    }
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings("python", kept[0]);
    // Off: nothing.
    for (s.declined.items) |x| std.testing.allocator.free(x);
    s.declined.clearRetainingCapacity();
    for (s.shown.items) |x| std.testing.allocator.free(x);
    s.shown.clearRetainingCapacity();
    s.on = false;
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try std.testing.expect(!s.revealed);
}
