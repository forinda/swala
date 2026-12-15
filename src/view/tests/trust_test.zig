// SPDX-License-Identifier: MIT

//! The trust question (#152): asked in a bar; "Trust Folder" trusts the
//! folder and keeps it; the commands change it.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeOf = harness.nodeOf;

test "trust question: a bar names the settings left out; Trust Folder trusts the folder, kept, and the bar goes" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.tmp.dir.createDirPath(std.testing.io, "state");
    var state = try p.tmp.dir.openDir(std.testing.io, "state", .{});
    defer state.close(std.testing.io);
    h.view.trust_store = .{ .io = std.testing.io, .dir = state };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &buf)];
    try h.view.setProject(null, root);
    try h.w.resize(700, 300, 1);
    h.view.askTrust(&.{"language_servers"});
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "settings run programs (language_servers)") != null);
    try std.testing.expect(!h.view.trusts(root));
    h.clickNode(.button, "Trust Folder");
    try h.frame();
    try std.testing.expect(h.view.trusts(root));
    try std.testing.expect(h.view.trust_changed);
    try std.testing.expect(!h.view.trust_ask.revealed);
    var kept = try @import("../../trust.zig").Trust.load(std.testing.allocator, std.testing.io, state);
    defer kept.deinit(std.testing.allocator);
    try std.testing.expect(kept.trusts(root));
    // The command takes it back.
    try harness.runJsonForTest(&h.view, "{\"restrict_folder\": {}}");
    try std.testing.expect(!h.view.trusts(root));
}

test "trust question: an agent can't trust a folder (only the person at the keyboard can); it can restrict one" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &buf)];
    try h.view.setProject(null, root);
    const commands = @import("../../commands.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "trust_folder", null));
    try std.testing.expect(!h.view.trusts(root) and !h.view.trust_changed);
    // At the keyboard (the palette): trusted.
    _ = try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "trust_folder", null);
    try std.testing.expect(h.view.trusts(root));
    _ = try commands.run(&h.view, arena.allocator(), 7, "restrict_folder", null);
    try std.testing.expect(!h.view.trusts(root));
}
