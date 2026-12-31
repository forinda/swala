// SPDX-License-Identifier: MIT

//! The audio page's tests (#659): a WAV shown as a player node, Space
//! plays and pauses, the position moving as the mix is pulled, the end,
//! seeking, leaving pauses, no sound server, a damaged file, the status
//! bar, `audio_info`, and a golden. The harness plays through zui's
//! manual backend: nothing reaches a sound server.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeWith = harness.nodeWith;
const iv = @import("../image_view.zig");
const av = @import("../audio_view.zig");
const commands = @import("../../commands.zig");
const local = @import("../../Buffer.zig").local;

/// A mono 8-bit WAV of `seconds` at 8 kHz, a ramp.
fn wav(comptime seconds: u32) [44 + 8000 * seconds]u8 {
    const n = 8000 * seconds;
    var out: [44 + n]u8 = undefined;
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + n, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, out[22..24], 1, .little); // mono
    std.mem.writeInt(u32, out[24..28], 8000, .little);
    std.mem.writeInt(u32, out[28..32], 8000, .little);
    std.mem.writeInt(u16, out[32..34], 1, .little);
    std.mem.writeInt(u16, out[34..36], 8, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], n, .little);
    for (out[44..], 0..) |*b, i| b.* = @truncate(i);
    return out;
}

fn open(h: *Harness, p: *harness.ProjectFixture, buf: []u8, name: []const u8, bytes: []const u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(buf, "{s}/{s}", .{ h.view.project.root, name })));
    try h.w.resize(800, 600, 1);
    try h.frame();
    iv.wait(&h.view);
    try h.frame();
    try h.frame();
}

fn play(h: *Harness) *av.Play {
    return iv.pageOf(&h.view).?.play.?;
}

/// The mix pulled for `ms` of sound, as the sound server would.
fn pull(h: *Harness, ms: usize) void {
    var out: [480 * 2]f32 = undefined;
    for (0..ms / 10) |_| play(h).audio.render(&out);
}

const bytes2 = blk: {
    @setEvalBranchQuota(100_000);
    break :blk wav(2);
};

test "audio (#659): a WAV shown as a player node, paused, its keys in its description; the status bar says length, rate, channels" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.status_bar_shown = true;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try open(&h, &p, &buf, "beep.wav", &bytes2);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try std.testing.expect(iv.kindOf(h.view.document.?) == .wav);
    const node = harness.nodeOf(&h.ui, .group, "Audio: beep.wav, 0:02") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Paused, 0:00 of 0:02", node.value);
    try std.testing.expect(std.mem.indexOf(u8, node.description, "Space") != null);
    try std.testing.expect(nodeWith(&h.ui, .region, "binary file") == null);
    try std.testing.expect(nodeWith(&h.ui, .label, "Length 0:02") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "8000 Hz") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "Mono") != null);
}

test "audio (#659): Space plays and the position follows the mix pulled; Space pauses; nothing typed" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try open(&h, &p, &buf, "beep.wav", &bytes2);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    h.w.inject(.{ .text = .init(" ") });
    h.key(.space, .{});
    try h.frame();
    try std.testing.expect(play(&h).playing());
    pull(&h, 500);
    try std.testing.expectApproxEqAbs(@as(f64, 4000), play(&h).position(), 2);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const json = (try commands.run(&h.view, arena.allocator(), local, "audio_info", null)).?;
    try std.testing.expect(std.mem.indexOf(u8, json, "\"position_ms\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"playing\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"duration_ms\":2000") != null);
    h.key(.space, .{});
    try h.frame();
    try std.testing.expect(!play(&h).playing());
    pull(&h, 500); // paused: the position stays
    try std.testing.expectApproxEqAbs(@as(f64, 4000), play(&h).position(), 2);
    try std.testing.expect(!h.view.document.?.modified());
}

test "audio (#659): the end stops it; Space again starts over; End and Home seek; M mutes and unmutes" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try open(&h, &p, &buf, "beep.wav", &bytes2);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    h.key(.space, .{});
    try h.frame();
    pull(&h, 2500);
    try std.testing.expect(!play(&h).playing());
    h.key(.space, .{});
    try h.frame();
    try std.testing.expect(play(&h).playing());
    try std.testing.expect(play(&h).position() < 100);
    h.key(.end, .{});
    try h.frame();
    try std.testing.expectApproxEqAbs(@as(f64, 16000), play(&h).position(), 1);
    h.key(.home, .{});
    try h.frame();
    try std.testing.expectEqual(@as(f64, 0), play(&h).position());
    h.key(.right, .{}); // 5 s past a 2 s sound: its end
    try h.frame();
    try std.testing.expectApproxEqAbs(@as(f64, 16000), play(&h).position(), 1);
    h.key(.m, .{});
    try h.frame();
    try std.testing.expectEqual(@as(f32, 0), play(&h).volume);
    try std.testing.expect(harness.nodeOf(&h.ui, .button, "Unmute") != null);
    h.key(.m, .{});
    try h.frame();
    try std.testing.expectEqual(@as(f32, 1), play(&h).volume);
}

test "audio (#659): a playing sound pauses when its tab is left" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try open(&h, &p, &buf, "beep.wav", &bytes2);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    h.key(.space, .{});
    try h.frame();
    const pl = play(&h);
    try std.testing.expect(pl.playing());
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root})));
    try h.frame();
    try std.testing.expect(!pl.playing());
}

test "audio (#659): no sound server: Play off, saying why; the length still shown" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.audio_options = .{ .env = .{ .pulse_server = "unix:/nonexistent/swala-test/native" }, .retry_ms = 60_000 };
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try open(&h, &p, &buf, "beep.wav", &bytes2);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var n: usize = 0;
    while (play(&h).audio.status() != .unavailable) : (n += 1) {
        if (n > 400) return error.TestTimeout;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeOf(&h.ui, .group, "Audio: beep.wav, 0:02") != null);
    const btn = harness.nodeOf(&h.ui, .button, "Play") orelse return error.TestUnexpectedResult;
    try std.testing.expect(btn.state.disabled);
    try std.testing.expect(nodeWith(&h.ui, .label, "No sound server") != null);
}

test "audio (#659): a damaged WAV is said and shows the binary page; audio_info and image_info refuse the other" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var cut = bytes2[0..60].*;
    std.mem.writeInt(u16, cut[32..34], 3, .little); // a block that isn't its channels' bytes
    try open(&h, &p, &buf, "cut.wav", &cut);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.frame();
    try std.testing.expect(iv.pageOf(&h.view).?.why.len > 0);
    try std.testing.expect(nodeWith(&h.ui, .region, "binary file") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "cut.wav can't be played") != null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAnImage, commands.run(&h.view, arena.allocator(), local, "image_info", null));
    h.view.show(&h.editor, null, null) catch {};
    try std.testing.expectError(error.NotAudio, commands.run(&h.view, arena.allocator(), local, "audio_info", null));
}

test "audio (#659): the stream resamples to the mix's rate, its first two channels, mono to both" {
    const gpa = std.testing.allocator;
    // Stereo at 24 kHz: two mix frames a sound frame, halfway between.
    var samples = [_]f32{ 0, 1, 0.5, -1, 1, 0 };
    const pl = try av.Play.create(gpa, .{ .rate = 24_000, .channels = 2, .samples = &samples }, .{ .backend = .manual });
    defer pl.destroy();
    try pl.toggle();
    var out: [8 * 2]f32 = @splat(9);
    pl.audio.render(&out);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), out[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), out[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out[3], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), out[4], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1), out[5], 1e-4);
    // Past the third frame: ended, the rest silent.
    try std.testing.expect(!pl.playing());
    try std.testing.expectEqual(@as(f32, 0), out[15]);
}

test "golden (#659): a WAV's player, paused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.follow_system = false;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try open(&h, &p, &buf, "beep.wav", &bytes2);
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(480, 320, 1);
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/audio_dark.png");
}
