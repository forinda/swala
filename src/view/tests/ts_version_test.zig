// SPDX-License-Identifier: MIT

//! TypeScript: Select TypeScript Version… (#537): the choice written
//! into the folder's `.swala/config.json` for TypeScript, TSX,
//! JavaScript and JSX, refused in an untrusted folder; the status bar's
//! TypeScript version, pressed, asks for the versions.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const ts_version = @import("../ts_version.zig");

fn folderConfig(p: *ProjectFixture, buf: []u8) ![]const u8 {
    return p.tmp.dir.readFile(std.testing.io, ".swala/config.json", buf);
}

test "select TypeScript version (#537): an untrusted folder is refused, nothing written; trusted, each choice written for the four languages" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try p.withFiles(&h);
    // The folder by its real path, as the app opens one: trust is by
    // absolute paths.
    var real: [std.fs.max_path_bytes]u8 = undefined;
    h.view.project.root = real[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &real)];
    try ts_version.choose(&h.view, .typescript_7);
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.text(), "Trust this folder to choose its TypeScript version"));
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.statFile(std.testing.io, ".swala/config.json", .{}));
    try std.testing.expect(!h.view.settings_wrote);
    try h.view.trust.set(std.testing.allocator, h.view.project.root, true);
    var buf: [4096]u8 = undefined;
    try ts_version.choose(&h.view, .typescript_7);
    // The app reads the settings again after the frame (the servers
    // started anew).
    try std.testing.expect(h.view.settings_wrote);
    {
        const t = try folderConfig(&p, &buf);
        try std.testing.expect(std.mem.indexOf(u8, t, "\"typescript\": \"typescript:typescript-7\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, t, "\"javascriptreact\": \"typescript:typescript-7-jsx\"") != null);
    }
    try ts_version.choose(&h.view, .swala);
    {
        const t = try folderConfig(&p, &buf);
        try std.testing.expect(std.mem.indexOf(u8, t, "typescript-7") == null);
        try std.testing.expectEqual(4, std.mem.count(u8, t, "${download:typescript}/lib/tsserver.js"));
        try std.testing.expect(std.mem.indexOf(u8, t, "\"server\": \"typescript:typescript-language-server-tsx\"") != null);
    }
    try ts_version.choose(&h.view, .project_7);
    {
        const t = try folderConfig(&p, &buf);
        try std.testing.expectEqual(4, std.mem.count(u8, t, "${workspaceFolder}/" ++ ts_version.native_tsc));
        try std.testing.expect(std.mem.indexOf(u8, t, "[\".tsx\"]") != null);
    }
    // The project's own tsserver: the plugin's server named (#556 review:
    // not taken out, so a pick in the user's settings doesn't come through).
    try ts_version.choose(&h.view, .project);
    {
        const t = try folderConfig(&p, &buf);
        try std.testing.expect(std.mem.indexOf(u8, t, "\"typescript\": \"typescript:typescript-language-server\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, t, "\"javascriptreact\": \"typescript:typescript-language-server-jsx\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, t, "tsserver") == null);
    }
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.text(), "TypeScript: the project's version"));
}

test "status bar (#537): the TypeScript the server runs, its source said; pressed, the versions asked for" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: harness.LspRig = undefined;
    try r.init("const a = 1;\n");
    defer r.deinit();
    r.view.status_bar_shown = true;
    try r.w.resize(800, 300, 1);
    try r.frame();
    try std.testing.expect(nodeOf(&r.ui, .button, "TypeScript 5.9.3") == null);
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{\"version\":\"5.9.3\",\"source\":\"bundled\"}}");
    try r.frame();
    try r.frame();
    const b = nodeOf(&r.ui, .button, "TypeScript 5.9.3") orelse return error.TestNoVersionItem;
    try std.testing.expectEqualStrings("swala's. Press to choose the folder's TypeScript version", b.description);
    const pt: zui.Event.Point = .{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 };
    r.w.inject(.{ .pointer_motion = pt });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = pt.x, .y = pt.y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = pt.x, .y = pt.y } });
    try r.frame();
    try r.frame();
    // Asked: the rig's folder isn't trusted, said before any list.
    try std.testing.expect(std.mem.startsWith(u8, r.view.notice.text(), "Trust this folder to choose"));
}
