// SPDX-License-Identifier: MIT

//! The image viewer's tests (#499): each format decoded and shown as an
//! `image` node, a damaged and an over-large file said, zoom and the
//! status bar, an SVG as its text and back, the file changed on disk,
//! `image_info`, and a golden; #655: videos in zui's player, captions, `video_info`, a golden.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const nodeWith = harness.nodeWith;
const iv = @import("../image_view.zig");
const commands = @import("../../commands.zig");

/// `name` from `src/testdata/image/` opened and shown, its decode done.
fn setUp(h: *Harness, p: *harness.ProjectFixture, buf: []u8, name: []const u8) !void {
    try p.init(h);
    errdefer p.deinit();
    try p.withFiles(h);
    var src_buf: [256]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&src_buf, "src/testdata/image/{s}", .{name}), std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(buf, "{s}/{s}", .{ h.view.project.root, name })));
    try h.w.resize(800, 600, 1);
    try shownDecoded(h);
}

fn shownDecoded(h: *Harness) !void {
    try h.frame();
    iv.wait(&h.view);
    try h.frame();
}

test "image viewer (#499): each format shown as an image node with its size; no text node, typing does nothing" {
    const Case = struct { name: []const u8, label: []const u8 };
    for ([_]Case{
        .{ .name = "rgba.png", .label = "Image: rgba.png, 40 by 30 pixels" },
        .{ .name = "photo.jpg", .label = "Image: photo.jpg, 40 by 30 pixels" },
        .{ .name = "anim.gif", .label = "Image: anim.gif, 16 by 16 pixels" },
        .{ .name = "still.webp", .label = "Image: still.webp, 40 by 30 pixels" },
        .{ .name = "pic.bmp", .label = "Image: pic.bmp, 40 by 30 pixels" },
        .{ .name = "logo.svg", .label = "Image: logo.svg, 64 by 48 pixels" },
    }) |k| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        var p: harness.ProjectFixture = undefined;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try setUp(&h, &p, &buf, k.name);
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        const node = harness.nodeOf(&h.ui, .image, k.label) orelse {
            std.debug.print("no image node for {s}\n", .{k.name});
            return error.TestNoImage;
        };
        _ = node;
        try std.testing.expect(nodeWith(&h.ui, .document, k.name) == null);
        try std.testing.expect(nodeWith(&h.ui, .region, "binary file") == null);
        const before = h.view.document.?.editor.buffer.changes;
        h.w.inject(.{ .text = .init("x") });
        try h.frame();
        try std.testing.expectEqual(before, h.view.document.?.editor.buffer.changes);
    }
}

test "image viewer (#499 review): a damaged file and one too large said, then shown as without the viewer: the binary page" {
    for ([_][]const u8{ "cut.png", "huge.png" }) |name| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        var p: harness.ProjectFixture = undefined;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try setUp(&h, &p, &buf, name);
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        // Said once the decode on its thread has failed: a slow runner
        // (Windows CI) takes a few more frames.
        var n: usize = 0;
        while (h.view.notice.text().len == 0) : (n += 1) {
            if (n > 100) return error.TestNotSaid;
            iv.wait(&h.view);
            try h.frame();
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        const want = if (std.mem.eql(u8, name, "cut.png")) "It's damaged" else "It's too large";
        try std.testing.expectStringStartsWith(h.view.notice.text(), name);
        try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), want) != null);
        try std.testing.expect(harness.nodeOf(&h.ui, .image, "") == null);
        try std.testing.expect(nodeWith(&h.ui, .region, "binary file") != null);
    }
}

test "image viewer (zui v0.19, #659): a WAV isn't taken for an image: it plays as audio, no image node" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    // 8-bit mono PCM, four samples: RIFF, fmt, data.
    const wav = "RIFF" ++ "\x28\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++ "\x01\x00\x01\x00" ++
        "\x40\x1f\x00\x00" ++ "\x40\x1f\x00\x00" ++ "\x01\x00\x08\x00" ++ "data" ++ "\x04\x00\x00\x00" ++ "\x80\x00\xff\x80";
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "beep.wav", .data = wav });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/beep.wav", .{h.view.project.root})));
    try h.w.resize(800, 600, 1);
    try shownDecoded(&h);
    try std.testing.expect(iv.isAudio(iv.kindOf(h.view.document.?)));
    try std.testing.expect(harness.nodeOf(&h.ui, .image, "") == null);
    try std.testing.expect(nodeWith(&h.ui, .group, "Audio: beep.wav") != null);
}

test "video player (#655): a WebM and an MP4 shown in zui's player, paused, as an image node naming the video" {
    for ([_][2][]const u8{
        .{ "clip.webm", "Video: clip.webm, 64 by 48 pixels" },
        .{ "clip.mp4", "Video: clip.mp4, 64 by 48 pixels" },
    }) |k| {
        var h: Harness = undefined;
        try h.init("");
        defer h.deinit();
        var p: harness.ProjectFixture = undefined;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try setUp(&h, &p, &buf, k[0]);
        defer p.deinit();
        defer h.view.show(&h.editor, null, null) catch {};
        try std.testing.expect(iv.kindOf(h.view.document.?) != null);
        const node = harness.nodeOf(&h.ui, .image, k[1]) orelse {
            std.debug.print("no node {s}\n", .{k[1]});
            return error.TestUnexpectedResult;
        };
        try std.testing.expect(std.mem.startsWith(u8, node.value, "Paused"));
        // Review of #655: its keys in its description, captions only when there are some.
        try std.testing.expect(std.mem.indexOf(u8, node.description, "Space") != null);
        try std.testing.expect(std.mem.indexOf(u8, node.description, "captions") == null);
        try std.testing.expect(nodeWith(&h.ui, .region, "binary file") == null);
        try std.testing.expect(!iv.pageOf(&h.view).?.player.?.playing());
    }
}

test "video player (#655): the keys the hidden text had reach the player: Space plays, Space pauses; nothing typed" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "clip.webm");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    try h.frame();
    h.w.inject(.{ .text = .init(" ") });
    h.key(.space, .{});
    try h.frame();
    try std.testing.expect(iv.pageOf(&h.view).?.player.?.playing());
    h.key(.space, .{});
    try h.frame();
    try std.testing.expect(!iv.pageOf(&h.view).?.player.?.playing());
    try std.testing.expect(!h.view.document.?.modified());
}

test "video player (#655): a damaged video is said and shows the binary page" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/testdata/image/clip.webm", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cut.webm", .data = bytes[0..300] });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/cut.webm", .{h.view.project.root})));
    try h.w.resize(800, 600, 1);
    try shownDecoded(&h);
    try h.frame();
    try std.testing.expect(iv.kindOf(h.view.document.?) != null);
    try std.testing.expect(iv.pageOf(&h.view).?.why.len > 0);
    try std.testing.expect(harness.nodeOf(&h.ui, .image, "") == null);
    try std.testing.expect(nodeWith(&h.ui, .region, "binary file") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "can't be played") != null);
}

test "video player (#655): a subtitle file beside it offered as captions; video_info says it; image_info and video_info refuse the other" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.status_bar_shown = true;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip.en.vtt", .data = "WEBVTT\n\n00:00.000 --> 00:01.000\nHello\n" });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip.srt", .data = "1\n00:00:00,000 --> 00:00:01,000\nHi\n" });
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other.vtt", .data = "WEBVTT\n" });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/testdata/image/clip.webm", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip.webm", .data = bytes });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/clip.webm", .{h.view.project.root})));
    try h.w.resize(800, 600, 1);
    try shownDecoded(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    try h.frame();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const local = @import("../../Buffer.zig").local;
    const json = (try commands.run(&h.view, arena.allocator(), local, "video_info", null)).?;
    // Review of #655: labelled by language, "Captions" when none.
    try std.testing.expect(std.mem.indexOf(u8, json, "\"captions\":[\"Captions\",\"Captions (en)\"]") != null);
    const node = harness.nodeOf(&h.ui, .image, "Video: clip.webm, 64 by 48 pixels").?;
    try std.testing.expect(std.mem.indexOf(u8, node.description, "C captions") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"codec\":\"VP8\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"playing\":false") != null);
    try std.testing.expectError(error.NotAnImage, commands.run(&h.view, arena.allocator(), local, "image_info", null));
    // The status bar: size, bytes, length, codec.
    try std.testing.expect(nodeWith(&h.ui, .label, "64 × 48") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "Length 0:01") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "VP8") != null);
}

test "video player (#655 review): a codec swala doesn't decode (H.264) said as the codec, not the format" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "h264.mp4");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "h264.mp4 can't be played. Its video codec isn't one swala decodes yet") != null);
    try std.testing.expect(nodeWith(&h.ui, .region, "binary file") != null);
}

test "video player (#655 review): a damaged video's decode taken in by video_info between frames is still said" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/testdata/image/clip.webm", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cut.webm", .data = bytes[0..300] });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/cut.webm", .{h.view.project.root})));
    try h.w.resize(800, 600, 1);
    try h.frame(); // the decode started
    iv.wait(&h.view);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "video_info", null);
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "can't be played") != null);
}

test "video player (#655 review): a video that stops decoding while playing is said once" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "clip.webm");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    iv.pageOf(&h.view).?.player.?.player.state = .failed;
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "clip.webm stopped playing") != null);
}

test "video player (#655 review): fullscreen asked by F is left by Escape, and by switching away from the video" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "clip.webm");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    try h.frame();
    h.key(.f, .{});
    try h.frame();
    try std.testing.expect(h.view.video_fullscreen);
    h.key(.escape, .{});
    try h.frame();
    try std.testing.expect(!h.view.video_fullscreen);
    h.key(.f, .{});
    try h.frame();
    try std.testing.expect(h.view.video_fullscreen);
    // Another file shown: the video page isn't built; fullscreen left.
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root})));
    try h.frame();
    try std.testing.expect(!h.view.video_fullscreen);
}

test "video player (#655 follow-up): fullscreen lays the player over the whole window, its picture centred in its aspect; Escape puts it back in its tab" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "clip.webm");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    const label = "Video: clip.webm, 64 by 48 pixels";
    h.view.focus_text_now = true;
    try h.frame();
    try h.frame();
    const in_tab = harness.nodeOf(&h.ui, .image, label).?.bounds;
    try std.testing.expect(in_tab.y > 0);
    h.key(.f, .{});
    try h.frame();
    try h.frame();
    const full = harness.nodeOf(&h.ui, .image, label).?.bounds;
    try std.testing.expectEqual(@as(f32, 0), full.x);
    try std.testing.expectEqual(@as(f32, 0), full.y);
    try std.testing.expectEqual(@as(f32, 800), full.w);
    try std.testing.expectEqual(@as(f32, 600), full.h);
    // Nothing of the window's chrome drawn under it: no tab strip.
    try std.testing.expect(nodeWith(&h.ui, .tab, "clip.webm") == null);
    // Still the player's keys: Space plays.
    h.key(.space, .{});
    try h.frame();
    try std.testing.expect(iv.pageOf(&h.view).?.player.?.playing());
    h.key(.escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.video_fullscreen);
    try std.testing.expect(harness.nodeOf(&h.ui, .image, label).?.bounds.y > 0);
}

test "video player (#655 follow-up): a playing video pauses once its page isn't shown" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "clip.webm");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    try h.frame();
    h.key(.space, .{});
    try h.frame();
    const page = iv.pageOf(&h.view).?;
    try std.testing.expect(page.player.?.playing());
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root})));
    try h.frame();
    try std.testing.expect(!page.player.?.playing());
}

test "video player (#655): video_info refused on an image" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "rgba.png");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAVideo, commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "video_info", null));
}

test "video player (#655): side captions read with every allocation failing in turn" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip.vtt", .data = "WEBVTT\n\n00:00.000 --> 00:01.000\nHello\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip.webm", .data = "x" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(std.testing.io, "clip.webm", &buf);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: std.mem.Allocator, path: []const u8) !void {
            const got = try iv.readCaptions(a, std.testing.io, path);
            defer iv.freeCaptions(a, got);
            if (got.len != 1) return error.TestUnexpectedResult;
        }
    }.run, .{buf[0..n]});
}

test "golden (#655): a video paused on its poster" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.follow_system = false;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "clip.webm");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(480, 320, 1);
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/video_dark.png");
}

test "image viewer (#499 review): a damaged SVG shows its text; an .svg changed since saved stays text" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.svg", .data = "<svg width=\"10\" height=\"10\"><path d=\"" });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/bad.svg", .{h.view.project.root})));
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(800, 600, 1);
    try shownDecoded(&h);
    try h.frame();
    try std.testing.expect(!iv.shown(&h.view));
    try std.testing.expect(harness.docNode(&h.ui).label.len > 0);
    // An empty .svg typed into: text throughout, never the viewer.
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "new.svg", .data = "" });
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/new.svg", .{h.view.project.root})));
    try h.frame();
    h.w.inject(.{ .text = .init("<svg xmlns=\"http://www.w3.org/2000/svg\"/>") });
    try h.frame();
    try h.frame();
    try std.testing.expect(!iv.shown(&h.view));
    const t = try h.view.document.?.editor.text(std.testing.allocator);
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("<svg xmlns=\"http://www.w3.org/2000/svg\"/>", t);
}

test "image viewer (#499 review): Vim's keys don't reach the hidden bytes" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.options.vim_mode = true;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "rgba.png");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    h.view.focus_text_now = true;
    try h.frame();
    h.w.inject(.{ .text = .init("x") });
    h.key(.x, .{});
    try h.frame();
    try std.testing.expect(!h.view.document.?.modified());
}

test "image viewer (#499): + zooms, 0 fits again; the status bar says size, bytes, zoom and format" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.status_bar_shown = true;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "rgba.png");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    // The text given the keys: the view takes them from it.
    h.view.focus_text_now = true;
    try h.frame();
    try h.frame();
    try h.frame();
    // 40 × 30 fits at 100%: never enlarged.
    try std.testing.expect(nodeWith(&h.ui, .label, "40 × 30") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "Fit 100%") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "PNG") != null);
    try std.testing.expect(nodeWith(&h.ui, .label, "247 bytes") != null);
    h.key(.equal, .{}); // + (as zui's image view reads it)
    try h.frame();
    try h.frame();
    try std.testing.expect(!iv.pageOf(&h.view).?.fitted);
    try std.testing.expect(iv.pageOf(&h.view).?.zoom > 1);
    h.key(.@"0", .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(iv.pageOf(&h.view).?.fitted);
}

test "image viewer (#499): an SVG opens as its text and back; a PNG doesn't" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "logo.svg");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "image_toggle_text", null);
    try h.frame();
    try h.frame();
    try std.testing.expect(!iv.shown(&h.view));
    try std.testing.expect(harness.nodeOf(&h.ui, .image, "Image: logo.svg, 64 by 48 pixels") == null);
    _ = try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "image_toggle_text", null);
    try h.frame();
    try std.testing.expect(iv.shown(&h.view));
    try std.testing.expect(harness.nodeOf(&h.ui, .image, "Image: logo.svg, 64 by 48 pixels") != null);
    // image_info's answer.
    const json = (try commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "image_info", null)).?;
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"SVG\",\"width\":64,\"height\":48") != null);
}

test "image viewer (#499): a PNG can't open as text, said" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "rgba.png");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NotAnImage, commands.run(&h.view, arena.allocator(), @import("../../Buffer.zig").local, "image_toggle_text", null));
}

test "image viewer (#499): the file rewritten on disk is decoded again" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "rgba.png");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try std.testing.expect(harness.nodeOf(&h.ui, .image, "Image: rgba.png, 40 by 30 pixels") != null);
    const gif = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/testdata/image/anim.gif", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(gif);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rgba.png", .data = gif });
    try h.view.document.?.reload();
    try shownDecoded(&h);
    try std.testing.expect(harness.nodeOf(&h.ui, .image, "Image: rgba.png, 16 by 16 pixels") != null);
}

test "golden (#499): a PNG with transparency, fitted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.ui.follow_system = false;
    var p: harness.ProjectFixture = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try setUp(&h, &p, &buf, "rgba.png");
    defer p.deinit();
    defer h.view.show(&h.editor, null, null) catch {};
    try h.w.resize(480, 320, 1);
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/image_dark.png");
}

test "image viewer (#556 review): a damaged file's decode taken in by image_info between frames is still said" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    defer h.view.show(&h.editor, null, null) catch {};
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/testdata/image/cut.png", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cut.png", .data = bytes });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.view.showOpen(try p.files.?.open(try std.fmt.bufPrint(&buf, "{s}/cut.png", .{h.view.project.root})));
    try h.w.resize(800, 600, 1);
    try h.frame(); // the decode started
    iv.wait(&h.view);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try iv.info(&h.view, arena.allocator());
    try h.frame();
    try h.frame();
    try std.testing.expect(std.mem.indexOf(u8, h.view.notice.text(), "It's damaged") != null);
}
