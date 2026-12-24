// SPDX-License-Identifier: MIT

//! Piping selections through a command (#53): off by default; each
//! selection replaced by the program's output in one undo step, or kept
//! by its exit; a failure or a selection edited meanwhile left as it is;
//! agents only under "agents"; a file closed mid-run lets everything go.

const std = @import("std");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const commands = @import("../../commands.zig");
const piping = @import("../piping.zig");
const testing = std.testing;
const local = @import("../../Editor.zig").Buffer.local;

fn text(r: *LspRig) ![]const u8 {
    const b = &r.view.document.?.editor.buffer;
    return b.text.dupe(r.arena.allocator(), 0, b.len());
}

fn settle(r: *LspRig) !void {
    for (0..1000) |_| {
        const p = r.view.piping orelse return;
        if (p.result.done) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
        try r.frame();
    }
    return error.TestTimedOut;
}

fn pipe(r: *LspRig, author: u32, args: []const u8) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, r.arena.allocator(), args, .{});
    _ = try commands.run(&r.view, r.arena.allocator(), author, "pipe_selections", parsed);
}

fn result(r: *LspRig) ![]const u8 {
    return (try commands.run(&r.view, r.arena.allocator(), local, "pipe_result", null)).?;
}

/// Two selections: "abc" and "def".
fn twoSelections(r: *LspRig) !void {
    try r.view.editor.run(local, .{ .select = .{ .tail = 0, .head = 3 } });
    try r.view.editor.run(local, .{ .add_cursor_at = .{ .at = 4 } });
    const s = try r.view.editor.selectionsOf(local);
    try s.setAll(&r.view.editor.buffer, &.{ .{ 0, 3 }, .{ 4, 7 } });
}

test "pipe (#53): off by default, for the window and agents alike" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    try testing.expectError(error.NotAllowed, pipe(&r, local, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}"));
    try testing.expectError(error.NotAllowed, pipe(&r, 7, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}"));
    try testing.expectEqualStrings("null", try result(&r));
}

test "pipe (#53): each selection replaced by its output in one undo step; an agent refused under \"user\"" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .user;
    try twoSelections(&r);
    try testing.expectError(error.NotAllowed, pipe(&r, 7, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}"));
    try pipe(&r, local, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}");
    try settle(&r);
    try testing.expectEqualStrings("ABC DEF\n", try text(&r));
    try testing.expect(std.mem.indexOf(u8, try result(&r), "\"replaced\":2") != null);
    r.key(.z, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings("abc def\n", try text(&r));
    // Bad arguments.
    for ([_][]const u8{ "{\"argv\":[]}", "{\"argv\":[1]}", "{\"argv\":[\"tr\"],\"x\":1}", "{\"argv\":[\"tr\"],\"filter\":1}", "{\"argv\":[\"\"]}" }) |bad|
        try testing.expectError(error.BadArguments, pipe(&r, local, bad));
}

test "pipe (#53): filter keeps the selections it exits 0 for; agents under \"agents\"" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .agents;
    try twoSelections(&r);
    try pipe(&r, local, "{\"argv\":[\"/usr/bin/grep\",\"-q\",\"e\"],\"filter\":true}");
    try settle(&r);
    try testing.expectEqualStrings("abc def\n", try text(&r));
    try testing.expectEqual([2]usize{ 4, 7 }, r.range());
    try testing.expect(std.mem.indexOf(u8, try result(&r), "\"kept\":1,\"dropped\":1") != null);
    // An agent's own selections.
    try r.view.editor.run(7, .{ .select = .{ .tail = 0, .head = 3 } });
    try pipe(&r, 7, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}");
    try settle(&r);
    try testing.expectEqualStrings("ABC def\n", try text(&r));
}

test "pipe (#53): a non-zero exit changes nothing and says its stderr; a 1 MiB selection goes through" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .user;
    try r.view.editor.run(local, .{ .select = .{ .tail = 0, .head = 3 } });
    try pipe(&r, local, "{\"argv\":[\"/bin/sh\",\"-c\",\"echo nope >&2; exit 3\"]}");
    try settle(&r);
    try testing.expectEqualStrings("abc def\n", try text(&r));
    const got = try result(&r);
    try testing.expect(std.mem.indexOf(u8, got, "\"failed\":1") != null);
    try testing.expect(std.mem.indexOf(u8, got, "nope") != null);
    // 1 MiB through cat: stdin written while stdout is read.
    const big = try r.arena.allocator().alloc(u8, 1 << 20);
    @memset(big, 'x');
    try r.view.editor.run(local, .{ .select = .{ .tail = 0, .head = 8 } });
    try r.view.editor.run(local, .{ .insert = .{ .text = big } });
    try r.view.editor.run(local, .{ .select_all = .{} });
    try pipe(&r, local, "{\"argv\":[\"/usr/bin/tr\",\"x\",\"y\"]}");
    try settle(&r);
    const b = &r.view.document.?.editor.buffer;
    try testing.expectEqual(1 << 20, b.len());
    try testing.expectEqual('y', b.text.byteAt(12345));
}

test "pipe (#53): a selection edited while its program runs is skipped; a file closed mid-run lets it all go" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .user;
    try twoSelections(&r);
    try pipe(&r, local, "{\"argv\":[\"/bin/sh\",\"-c\",\"sleep 0.3; tr a-z A-Z\"]}");
    // "def" typed over meanwhile, by another author.
    try r.view.editor.buffer.edit(9, &.{.{ .from = 5, .to = 6, .text = "E" }});
    try settle(&r);
    try testing.expectEqualStrings("ABC dEf\n", try text(&r));
    try testing.expect(std.mem.indexOf(u8, try result(&r), "\"skipped\":1") != null);
    // Closed mid-run: nothing leaks, nothing lands anywhere.
    try pipe(&r, local, "{\"argv\":[\"/bin/sh\",\"-c\",\"sleep 0.3; cat\"]}");
    const fs = r.view.files.?;
    try r.view.closeTabNow(fs.find(r.view.document.?.target).?);
    try r.frame();
    try testing.expect(r.view.piping == null);
}

test "pipe (#53): Ctrl+K P and a command typed in one frame: the command in the field, the chord's p not, the text untouched" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .user;
    try twoSelections(&r);
    r.key(.k, .{ .ctrl = true });
    // The chord's own key types its letter, which goes nowhere.
    r.w.inject(.{ .key = .{ .sym = .p, .code = 0, .mods = .{}, .pressed = true } });
    r.w.inject(.{ .text = .init("p") });
    r.w.inject(.{ .key = .{ .sym = .p, .code = 0, .mods = .{}, .pressed = false } });
    r.w.inject(.{ .text = .init("tr") });
    try r.frame();
    try r.frame();
    try testing.expect(r.view.palette_open);
    try testing.expectEqualStrings("tr", r.view.palette_query.items);
    try testing.expectEqualStrings("abc def\n", try text(&r));
}

test "pipe (#484 review): an empty argument after the program is passed as one; a filter none passes keeps all and says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .user;
    try twoSelections(&r);
    try pipe(&r, local, "{\"argv\":[\"/usr/bin/printf\",\"%s|\",\"\",\"marker\"]}");
    try settle(&r);
    try testing.expectEqualStrings("|marker| |marker|\n", try text(&r));
    try twoSelections(&r);
    try pipe(&r, local, "{\"argv\":[\"/bin/sh\",\"-c\",\"sleep 0.2; exit 1\"],\"filter\":true}");
    // One caret meanwhile, the text untouched: both selections come back.
    try r.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    try settle(&r);
    try testing.expectEqual(2, (try r.view.editor.selectionsOf(local)).list.items.len);
    const got = try result(&r);
    try testing.expect(std.mem.indexOf(u8, got, "\"kept\":2,\"dropped\":0") != null);
    try testing.expect(std.mem.indexOf(u8, got, "none exited 0") != null);
}

test "pipe (#484 review): with a page over the text, the person's pipe runs nothing; an agent's still does" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .agents;
    try twoSelections(&r);
    r.view.welcome_shown = true;
    try testing.expectError(error.NotStarted, pipe(&r, local, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}"));
    try settle(&r);
    try testing.expectEqualStrings("abc def\n", try text(&r));
    try pipe(&r, 7, "{\"argv\":[\"/usr/bin/tr\",\"a-z\",\"A-Z\"]}");
    try settle(&r);
}

test "pipe (#484 review): Backspace then Enter in one frame runs the command as the field ends up" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("abc def\n");
    defer r.deinit();
    r.config.pipe = .user;
    try twoSelections(&r);
    try pipe(&r, local, "{}");
    try r.frame();
    try r.frame();
    // "test xy = xyz" fails; with its last letter gone it passes.
    r.w.inject(.{ .text = .init("/usr/bin/test xy = xyz") });
    try r.frame();
    r.key(.backspace, .{});
    r.key(.enter, .{});
    try r.frame();
    try settle(&r);
    const got = try result(&r);
    try testing.expect(std.mem.indexOf(u8, got, "\"filter\":true") != null);
    try testing.expect(std.mem.indexOf(u8, got, "none exited 0") == null);
    try testing.expect(std.mem.indexOf(u8, got, "\"kept\":2") != null);
}
