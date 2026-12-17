// SPDX-License-Identifier: MIT

//! A language server's download offered in the window (#99): the bar,
//! "Not Now", a download's answer installing the program and starting
//! the server, a failure said.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const bar = @import("../download_bar.zig");
const archive = @import("../../plugin_archive.zig");
const LanguageServer = @import("../../config.zig").LanguageServer;
const testing = std.testing;

/// A rig with a plugin's Rust server (in `<tmp>/rust/bin/ra`, not there)
/// that downloads, `b.rs` shown.
fn rig(r: *LspRig, servers: *[1]LanguageServer) !void {
    try r.init("x\n");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/rust/bin/ra", .{root});
    servers.* = .{.{ .language = "rust", .command = cmd, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://127.0.0.1:1/ra.gz", .sha256 = @splat(0), .size = 18_000_000, .format = .gz } }};
    r.config.language_servers = servers;
    r.fake.fail = error.NotFound;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.rs", .data = "fn main() {}\n" });
    _ = try r.view.openFile("b.rs");
    try r.frame();
    try r.frame();
}

test "#99: a plugin's server not installed is offered for download in a bar; Not Now holds for the run" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try rig(&r, &servers);
    defer r.deinit();
    try testing.expect(harness.nodeWith(&r.ui, .status, "ra isn't installed, so rust files have no language server. Download it (18.0 MB)?") != null or
        harness.nodeWith(&r.ui, .alert, "ra isn't installed") != null);
    _ = harness.nodeOf(&r.ui, .button, "Download") orelse return error.TestNoButton;
    r.view.server_download.revealed = false; // closed: Not Now
    try r.frame();
    try testing.expect(r.servers.offer() == null);
    try testing.expect(harness.nodeOf(&r.ui, .button, "Download") == null);
}

test "#99: a download's answer: the program put in place, executable, and the server started; a bad file said" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try rig(&r, &servers);
    defer r.deinit();
    const sv = r.servers.offer().?;
    try r.tmp.dir.createDirPath(testing.io, "rust/bin");
    // Not gzip: said, and offered again.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "rust/bin/.ra.download", .data = "not a gzip stream at all" });
    r.view.server_download.server = sv;
    r.view.server_download.id = 7;
    const ok: zui.Ui.Downloaded = .{ .id = 7, .result = .{ .status = 200, .size = 1, .sha256 = @splat(0), .resumed = 0, .url = "" } };
    try bar.take(&r.view, &.{ok});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "ra couldn't be downloaded: it couldn't be unpacked") orelse return error.TestNotSaid;
    _ = harness.nodeOf(&r.ui, .button, "Try Again") orelse return error.TestNoButton;
    // A good one: installed and started.
    const gz = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(gz);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "rust/bin/.ra.download", .data = gz });
    r.view.server_download.id = 8;
    r.fake.fail = null;
    const launches = r.fake.launches;
    try bar.take(&r.view, &.{.{ .id = 8, .result = ok.result }});
    const st = try r.tmp.dir.statFile(testing.io, "rust/bin/ra", .{});
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    try testing.expect(!sv.wants_download);
    try testing.expectEqual(launches + 1, r.fake.launches);
    try r.frame();
    try testing.expect(harness.nodeOf(&r.ui, .button, "Try Again") == null);
}

test "#99: a download refused for its checksum says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try rig(&r, &servers);
    defer r.deinit();
    r.view.server_download.server = r.servers.offer().?;
    r.view.server_download.id = 3;
    try bar.take(&r.view, &.{.{ .id = 3, .result = error.Checksum }});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "isn't the file its plugin pins") orelse return error.TestNotSaid;
}

test "#99: a server freed while its download runs (the folder switched) drops the bar; its answer is ignored" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try rig(&r, &servers);
    defer r.deinit();
    r.view.server_download.server = r.servers.offer().?;
    r.view.server_download.id = 5;
    try r.servers.setRoot(null, r.servers.root);
    try bar.take(&r.view, &.{.{ .id = 5, .result = error.Checksum }});
    try testing.expect(r.view.server_download.server == null);
    try testing.expect(r.view.server_download.id == null);
}
