// SPDX-License-Identifier: MIT

//! Formatting through a plugin's formatter (#101): Ctrl+Shift+I runs it,
//! its output goes in as one undo step; a failure says why and changes
//! nothing; a text changed while it ran is left alone; `format_on_save`
//! formats before Ctrl+S saves.

const std = @import("std");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const plugin = @import("../../plugin.zig");
const testing = std.testing;
const local = @import("../../Editor.zig").Buffer.local;

/// The rig with a plugin whose formatter for Zig is `body` (a shell
/// script written into the test's folder).
const Fmt = struct {
    formatter: [1]plugin.Formatter = undefined,
    plugin: plugin.Plugin = undefined,
    enabled: [1]*const plugin.Plugin = undefined,
    argv: [1][]const u8 = undefined,

    fn use(x: *Fmt, r: *LspRig, body: []const u8) !void {
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "fmt", .data = body, .flags = .{ .permissions = .executable_file } });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        x.argv[0] = try r.arena.allocator().dupe(u8, buf[0..try r.tmp.dir.realPathFile(testing.io, "fmt", &buf)]);
        x.formatter = .{.{ .name = "upper", .languages = &.{"zig"}, .command = &x.argv }};
        x.plugin = .{ .id = "zigfmt", .name = "Zig fmt", .version = "1.0.0", .path = "/p/zigfmt", .source = .user, .formatters = &x.formatter };
        x.enabled = .{&x.plugin};
        r.config.enabled = &x.enabled;
    }
};

fn text(r: *LspRig) ![]const u8 {
    const b = &r.view.document.?.editor.buffer;
    return b.text.dupe(r.arena.allocator(), 0, b.len());
}

/// Frames until the formatter is done.
fn settle(r: *LspRig) !void {
    for (0..400) |_| {
        if (r.view.formatting == null) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
        try r.frame();
    }
    return error.TestTimedOut;
}

test "#101: Ctrl+Shift+I runs the language's formatter; its output in one undo step, carets elsewhere kept" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const  x=1;\nconst y = 2;\n");
    defer r.deinit();
    var x: Fmt = .{};
    try x.use(&r, "#!/bin/sh\nsed 's/const  x=1/const x = 1/'\n");
    // The caret on the second line, past the change.
    try r.view.editor.run(local, .{ .select = .{ .tail = 20, .head = 20 } });
    r.key(.i, .{ .ctrl = true, .shift = true });
    try r.frame();
    try settle(&r);
    try testing.expectEqualStrings("const x = 1;\nconst y = 2;\n", try text(&r));
    try testing.expectEqual(21, r.range()[0]); // the first line one byte longer
    try testing.expect(r.view.document.?.modified());
    r.key(.z, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqualStrings("const  x=1;\nconst y = 2;\n", try text(&r));
}

test "#101: a formatter that fails changes nothing and says the first line of its stderr" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("const  x=1;\n");
    defer r.deinit();
    var x: Fmt = .{};
    try x.use(&r, "#!/bin/sh\ncat >/dev/null\necho 'error: expected expression' >&2\nexit 1\n");
    r.key(.i, .{ .ctrl = true, .shift = true });
    try r.frame();
    try settle(&r);
    try testing.expectEqualStrings("const  x=1;\n", try text(&r));
    try testing.expectEqualStrings("Not formatted: fmt: error: expected expression.", r.view.notice.text());
}

test "#101: a text changed while its formatter ran is left as it is" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("a\n");
    defer r.deinit();
    var x: Fmt = .{};
    try x.use(&r, "#!/bin/sh\nsleep 0.2\ntr a-z A-Z\n");
    r.key(.i, .{ .ctrl = true, .shift = true });
    try r.frame();
    try r.view.document.?.editor.run(local, .{ .insert = .{ .text = "b" } });
    try r.frame();
    try settle(&r);
    try testing.expectEqualStrings("ba\n", try text(&r));
    try testing.expectEqualStrings("The text changed while it was being formatted; format again.", r.view.notice.text());
}

test "#101: format_on_save formats, then saves what was formatted" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("a\n");
    defer r.deinit();
    var x: Fmt = .{};
    try x.use(&r, "#!/bin/sh\ntr a-z A-Z\n");
    const langs = [_]@import("../../config.zig").Language{.{ .name = "zig", .format_on_save = true }};
    r.config.languages = &langs;
    try r.view.document.?.editor.run(local, .{ .insert = .{ .text = "b" } });
    try r.frame();
    r.key(.s, .{ .ctrl = true });
    try r.frame();
    try settle(&r);
    const disk = try r.tmp.dir.readFileAlloc(testing.io, "a.zig", r.arena.allocator(), .limited(64));
    try testing.expectEqualStrings("BA\n", disk);
    try testing.expect(!r.view.document.?.modified());
}
