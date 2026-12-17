// SPDX-License-Identifier: MIT

//! The terminal dock (#93): a real shell (`/bin/sh`) on a pty, drawn on
//! headless frames, keys sent to it, the dock toggled and given the keys.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;

fn open(h: *Harness) !void {
    try h.init("hello\n");
    try h.w.resize(640, 360, 1);
    h.view.terminals.gpa = std.testing.allocator;
    h.view.terminals.io = std.testing.io;
    try h.frame();
}

/// The terminal's node: its label and what the screen shows.
fn termNode(h: *Harness) ?zui.semantics.Node {
    for (h.ui.semantics) |n| if (n.role == .document and std.mem.startsWith(u8, n.label, "Terminal ")) return n;
    return null;
}

/// Frames until the terminal shows `want` (at most 5 s of real time).
fn waitFor(h: *Harness, want: []const u8) !void {
    var waited: usize = 0;
    while (waited < 5000) : (waited += 5) {
        try h.frame();
        if (termNode(h)) |n| if (std.mem.indexOf(u8, n.value, want) != null) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    std.debug.print("terminal shows:\n{s}\n", .{if (termNode(h)) |n| n.value else "(no terminal)"});
    return error.TestNotShown;
}

test "terminal (#93): Ctrl+` opens a shell in the dock with the keys; typed text and Enter reach it, its output is drawn; Ctrl+` again hides it, the text has the keys" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.terminals.shown);
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    // Typed, as text and keys; `$((…))` proves the shell ran it.
    h.w.inject(.{ .text = .init("echo got$((40+2))") });
    h.key(.enter, .{});
    try waitFor(&h, "got42");
    const n = termNode(&h).?;
    try std.testing.expect(std.mem.startsWith(u8, n.label, "Terminal 1: "));
    // The editor's keys don't reach the text meanwhile.
    try harness.expectContents(&h, "hello\n");
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.terminals.shown);
    try std.testing.expect(termNode(&h) == null);
    try std.testing.expect(harness.docNode(&h.ui).state.focused);
    // Shown again: the same shell, its output kept.
    h.key(.grave, .{ .ctrl = true });
    try waitFor(&h, "got42");
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
}

test "terminal (#93): Ctrl+C is the shell's, not copy; the size follows the dock; a shell that exits says so; Ctrl+Shift+` opens another" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    const t = h.view.terminals.current().?;
    // `stty size` says the rows and columns the grid has.
    h.w.inject(.{ .text = .init("stty size") });
    h.key(.enter, .{});
    var want: [32]u8 = undefined;
    try waitFor(&h, try std.fmt.bufPrint(&want, "{d} {d}", .{ t.rows, t.cols }));
    // A bigger window: a bigger grid, the shell told.
    const before = t.cols;
    try h.w.resize(900, 420, 1);
    try h.frame();
    try std.testing.expect(t.cols > before);
    h.w.inject(.{ .text = .init("clear; stty size") });
    h.key(.enter, .{});
    try waitFor(&h, try std.fmt.bufPrint(&want, "{d} {d}", .{ t.rows, t.cols }));
    // A long sleep interrupted by Ctrl+C: the prompt again, then exit.
    h.w.inject(.{ .text = .init("sleep 30; echo slept") });
    h.key(.enter, .{});
    try h.frame();
    h.key(.c, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("echo after$((1+1))") });
    h.key(.enter, .{});
    try waitFor(&h, "after2");
    try std.testing.expect(std.mem.indexOf(u8, termNode(&h).?.value, "\nslept") == null);
    h.w.inject(.{ .text = .init("exit 7") });
    h.key(.enter, .{});
    try waitFor(&h, "[Process exited with code 7]");
    h.key(.grave, .{ .ctrl = true, .shift = true });
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, h.view.terminals.list.items.len);
    try std.testing.expectEqual(1, h.view.terminals.active);
    try std.testing.expect(std.mem.startsWith(u8, termNode(&h).?.label, "Terminal 2: "));
    // Closing the first leaves the second.
    h.view.terminals.close(0, null);
    try h.frame();
    try std.testing.expectEqual(1, h.view.terminals.list.items.len);
    try std.testing.expectEqual(0, h.view.terminals.active);
}

test "terminal (#93): Escape is the shell's (vi needs it), the keys stay on the terminal; F6 moves on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(termNode(&h).?.state.focused);
    h.key(.f6, .{});
    try h.frame();
    try std.testing.expect(!termNode(&h).?.state.focused);
}

test "terminal (#93): an agent or remote client can't open or toggle a terminal" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const commands = @import("../../commands.zig");
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "toggle_terminal", null));
    try std.testing.expectError(error.NotAllowed, commands.run(&h.view, arena.allocator(), 7, "new_terminal", null));
    try std.testing.expect(!h.view.terminals.shown and !h.view.terminals.want_new);
}
