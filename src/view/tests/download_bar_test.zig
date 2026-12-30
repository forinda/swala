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

fn sha256Of(bytes: []const u8) [32]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return sum;
}

/// A rig with a plugin's Rust server (in `<tmp>/servers/rust/ra/bin/ra`, not there)
/// that downloads, `b.rs` shown.
/// `sv`'s download `file` in its partial folder (#603), written.
fn putDownload(r: *LspRig, sv: *const @import("../../lsp/Servers.zig").Server, file: []const u8, data: []const u8) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    const partial = (bar.pathsFor(&r.view, sv, &pb, &gb) orelse return error.TestNoTarget)[0];
    try std.Io.Dir.cwd().createDirPath(testing.io, partial);
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&fb, "{s}/{s}", .{ partial, file }), .data = data });
}

/// Where `sv`'s `file` is once installed (#603), relative to its program.
fn installed(r: *LspRig, sv: *const @import("../../lsp/Servers.zig").Server, buf: []u8, file: []const u8) ![]const u8 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    const prog = (bar.pathsFor(&r.view, sv, &pb, &gb) orelse return error.TestNoTarget)[1];
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.fs.path.dirname(prog).?, file });
}

fn rig(r: *LspRig, servers: *[1]LanguageServer) !void {
    try r.init("x\n");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/servers/rust/ra/bin/ra", .{root});
    servers.* = .{.{ .language = "rust", .command = cmd, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://127.0.0.1:1/ra.gz", .sha256 = @splat(0), .size = 18_000_000, .format = .gz } }};
    r.config.language_servers = servers;
    r.config.download_servers = false; // #599: these test the bar asking first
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
    // Not gzip: said, and offered again.
    sv.download.?.sha256 = sha256Of("not a gzip stream at all");
    try putDownload(&r, sv, ".ra.download", "not a gzip stream at all");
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
    sv.download.?.sha256 = sha256Of(gz);
    try putDownload(&r, sv, ".ra.download", gz);
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    const at = try installed(&r, sv, &ib, "ra");
    r.view.server_download.id = 8;
    r.fake.fail = null;
    const launches = r.fake.launches;
    try bar.take(&r.view, &.{.{ .id = 8, .result = ok.result }});
    const st = try std.Io.Dir.cwd().statFile(testing.io, at, .{});
    try testing.expectEqualStrings(at, sv.argv[0]); // pointed at it
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    try testing.expect(!sv.wants_download);
    try testing.expectEqual(launches + 1, r.fake.launches);
    try r.frame();
    try testing.expect(harness.nodeOf(&r.ui, .button, "Try Again") == null);
    _ = harness.nodeWith(&r.ui, .status, "ra is installed and running.") orelse return error.TestNotSaid;
}

test "#99 (#298 review): installed but its launch fails: said apart from the install" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try rig(&r, &servers);
    defer r.deinit();
    const sv = r.servers.offer().?;
    const gz = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(gz);
    sv.download.?.sha256 = sha256Of(gz);
    try putDownload(&r, sv, ".ra.download", gz);
    r.view.server_download.server = sv;
    r.view.server_download.id = 8;
    r.fake.fail = error.Failed; // e.g. a filesystem mounted noexec
    try bar.take(&r.view, &.{.{ .id = 8, .result = .{ .status = 200, .size = gz.len, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "ra is installed, but it didn't start") orelse return error.TestNotSaid;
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

/// Stands in for the frame's `fetch` and `download` (#263).
const Net = struct {
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    sha: ?[32]u8 = null,
    next: u32 = 40,

    fn url(n: *const Net) []const u8 {
        return n.url_buf[0..n.url_len];
    }
    fn keep(n: *Net, u: []const u8) u32 {
        @memcpy(n.url_buf[0..u.len], u);
        n.url_len = u.len;
        n.next += 1;
        return n.next;
    }
    pub fn fetch(n: *Net, req: zui.Ui.FetchRequest) !u32 {
        return n.keep(req.url);
    }
    pub fn download(n: *Net, u: []const u8, path: []const u8, opts: zui.Ui.DownloadOptions) !u32 {
        _ = path;
        n.sha = opts.sha256;
        return n.keep(u);
    }
};

/// The key the rig's catalog signs with (#611: the plugin's, not a
/// global).
fn testPair() !std.crypto.sign.Ed25519.KeyPair {
    return std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(3));
}
const test_id: [8]u8 = @splat(5);

/// A rig with the Zig plugin's zls (`<tmp>/servers/zig/zls/bin/zls`, not there),
/// asked of the zig plugin's catalog under the test key; `b.zig` shown,
/// its folder trusted (`ask` runs a program).
fn zigRig(r: *LspRig, servers: *[1]LanguageServer) !void {
    try r.init("x\n");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/servers/zig/zls/bin/zls", .{root});
    servers.* = .{.{ .language = "zig", .command = cmd, .file_types = &.{".zig"}, .plugin = "zig", .download = .{ .url = "", .sha256 = @splat(0), .size = 0, .format = .tar_xz, .program = "zls", .catalog = catalog.zigForTest(try minisign.testKey(try testPair(), test_id)) } }};
    r.config.language_servers = servers;
    r.config.download_servers = false; // the bar asking first
    r.fake.fail = error.NotFound;
    // The rig's own text started its zls: gone with the folder.
    try r.servers.setRoot(null, r.servers.root);
    try trustRoot(r);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "const x = 1;\n" });
    _ = try r.view.openFile("b.zig");
    try r.frame();
    try r.frame();
}

const minisign = @import("../../lsp/minisign.zig");
const catalog = @import("../../lsp/catalog.zig");
const tarball = @embedFile("../../testdata/download/zls.tar.xz");

fn catalogBody(a: std.mem.Allocator, size: usize) ![]const u8 {
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tarball, &sha, .{});
    return std.fmt.allocPrint(a,
        \\{{"version":"0.15.1","x86_64-linux":{{"tarball":"https://b.example/zls-x86_64-linux-0.15.1.tar.xz","shasum":"{x}","size":"{d}"}},
        \\"aarch64-linux":{{"tarball":"https://b.example/zls-aarch64-linux-0.15.1.tar.xz","shasum":"{x}","size":"{d}"}}}}
    , .{ sha, size, sha, size });
}

fn answer(body: []const u8) zui.Ui.Fetched {
    return .{ .id = 0, .result = .{ .status = 200, .headers = &.{}, .body = body, .url = "" } };
}

test "#263: a catalog's server offered without a size; its answer, the signature, the build, checked and installed; a bad signature refused" {
    if (@import("../../lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try zigRig(&r, &servers);
    defer r.deinit();
    _ = harness.nodeWith(&r.ui, .status, "zls isn't installed, so zig files have no language server. Download the build that fits your zig?") orelse return error.TestNoOffer;
    const kp = try testPair();
    const id = test_id;
    const a = r.arena.allocator();
    const s = &r.view.server_download;
    const sv = r.servers.offer().?;
    var net: Net = .{};
    const file = try std.fmt.allocPrint(a, "zls-{s}-0.15.1.tar.xz", .{switch (@import("builtin").cpu.arch) {
        .aarch64 => "aarch64-linux",
        else => "x86_64-linux",
    }});
    for ([_]bool{ false, true }) |good| {
        s.server = sv;
        s.id = 1;
        s.step = .catalog;
        var got = answer(try catalogBody(a, tarball.len));
        got.id = 1;
        try bar.answered(&r.view, &net, &.{got});
        try testing.expectEqual(.signature, s.step);
        try testing.expect(std.mem.endsWith(u8, net.url(), ".tar.xz.minisig"));
        // The signature: by the key, for this file (or another file).
        var sig_buf: [512]u8 = undefined;
        const sig = try minisign.sign(&sig_buf, kp, id, tarball, if (good) try std.fmt.allocPrint(a, "timestamp:1\tfile:{s}", .{file}) else "timestamp:1\tfile:zls-old.tar.xz", true);
        var got_sig = answer(sig);
        got_sig.id = s.id.?;
        try bar.answered(&r.view, &net, &.{got_sig});
        try testing.expectEqual(.file, s.step);
        try testing.expect(std.mem.endsWith(u8, net.url(), ".tar.xz"));
        try testing.expectEqual(sha256Of(tarball), net.sha.?);
        // The build in.
        try putDownload(&r, sv, ".zls.download", tarball);
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const zls_at = try installed(&r, sv, &ib, "zls");
        // #611: its version folder from the answer's version.
        try testing.expect(std.mem.indexOf(u8, zls_at, "/0.15.1-") != null);
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        var gb: [std.fs.max_path_bytes]u8 = undefined;
        var pdb: [std.fs.max_path_bytes]u8 = undefined;
        const part_dl = try std.fmt.bufPrint(&pdb, "{s}/.zls.download", .{bar.pathsFor(&r.view, sv, &pb, &gb).?[0]});
        const done: zui.Ui.Downloaded = .{ .id = s.id.?, .result = .{ .status = 200, .size = tarball.len, .sha256 = net.sha.?, .resumed = 0, .url = "" } };
        r.fake.fail = if (good) null else error.NotFound;
        try bar.take(&r.view, &.{done});
        if (good) {
            const zls = try std.Io.Dir.cwd().readFileAlloc(testing.io, zls_at, testing.allocator, .limited(1024));
            defer testing.allocator.free(zls);
            try testing.expectEqualStrings("#!/bin/sh\necho zls\n", zls);
            try testing.expect(!sv.wants_download);
        } else {
            try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, zls_at, .{}));
            try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, part_dl, .{}));
            try testing.expectEqualStrings("its signature doesn't hold under the catalog's key", s.why_buf[0..s.why_len]);
            // Try Again: the catalog asked again (here: no Zig to ask
            // for, said), not the same build with the same signature.
            try bar.begin(&r.view, &net, sv);
            try testing.expect(s.id == null);
            try testing.expectEqualStrings("zig isn't installed, and zls needs it; install zig first", s.why_buf[0..s.why_len]);
            s.reset();
        }
    }
}

test "#263: the catalog's \"no build\" said; no Zig on PATH said before asking" {
    if (@import("../../lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try zigRig(&r, &servers);
    defer r.deinit();
    const s = &r.view.server_download;
    var net: Net = .{};
    s.server = r.servers.offer().?;
    s.id = 1;
    s.step = .catalog;
    var got = answer("{\"code\":1,\"message\":\"ZLS has no builds for Zig 0.99\"}");
    got.id = 1;
    try bar.answered(&r.view, &net, &.{got});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "zls couldn't be downloaded: ZLS has no builds for Zig 0.99.") orelse return error.TestNotSaid;
    // Try Again with no Zig found (the rig has no environment): said.
    const b = (harness.nodeOf(&r.ui, .button, "Try Again") orelse return error.TestNoButton).bounds;
    const p: zui.Event.Point = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
    r.w.inject(.{ .pointer_motion = p });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
    r.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "zig isn't installed, and zls needs it; install zig first") orelse return error.TestNotSaid;
}

test "#259: a server whose own copy has no Node to run it offers Node.js; the download put in swala's runtimes, the server started" {
    const runtime = @import("../../lsp/runtime.zig");
    if (runtime.node == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/usr/bin/env node\n", .flags = .{ .permissions = .executable_file } });
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    var servers: [1]LanguageServer = .{.{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .runtime = .node }};
    r.config.language_servers = &servers;
    r.config.download_servers = false; // the bar asking first
    r.servers.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.ts", .data = "let x = 1;\n" });
    _ = try r.view.openFile("b.ts");
    try r.frame();
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "tsls needs Node.js 22.22.2 or later, which isn't installed. Download Node.js 26.15.0") orelse return error.TestNoOffer;
    // The download in: Node put in the runtimes folder, the server started by it.
    const sv = r.servers.offer().?;
    const bin = try std.fmt.allocPrint(a, "runtimes/node-v{s}/bin", .{runtime.node_version});
    try r.tmp.dir.createDirPath(testing.io, bin);
    const node_xz = @embedFile("../../testdata/download/node.tar.xz");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/.node.download", .{bin}), .data = node_xz });
    r.servers.node_download.?.sha256 = sha256Of(node_xz);
    r.view.server_download.server = sv;
    r.view.server_download.id = 9;
    const launches = r.fake.launches;
    try bar.take(&r.view, &.{.{ .id = 9, .result = .{ .status = 200, .size = 1, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    const st = try r.tmp.dir.statFile(testing.io, try std.fmt.allocPrint(a, "{s}/node", .{bin}), .{});
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    try testing.expect(!sv.wants_runtime);
    try testing.expectEqual(launches + 1, r.fake.launches);
    try testing.expect(std.mem.endsWith(u8, sv.tool.node.?, "/bin/node"));
}

test "#604: a Java server with no Java 21 offers swala's Temurin JRE; unpacked whole (its links passed over) into the runtimes, the server run by it" {
    const runtime = @import("../../lsp/runtime.zig");
    if (runtime.java() == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "jv/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "jv/bin/jdtls", .data = "jar", .flags = .{ .permissions = .executable_file } });
    const cmd = try a.alloc([]const u8, 3);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/jv/bin/jdtls", .{root});
    cmd[1] = "-jar";
    cmd[2] = "${package}/launcher.jar";
    var servers: [1]LanguageServer = .{.{ .language = "java", .command = cmd, .file_types = &.{".java"}, .plugin = "java", .runtime = .java }};
    r.config.language_servers = &servers;
    r.config.download_servers = false; // the bar asking first
    r.servers.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    const top = "jdk-" ++ runtime.java_version ++ "-jre/";
    const gz = try archive.testArchive(a, &.{
        .{ .name = top, .kind = '5', .mode = 0o755 },
        .{ .name = top ++ "bin/java", .data = "#!/bin/sh\n", .mode = 0o755 },
        .{ .name = top ++ "legal/java.xml/LICENSE", .kind = '2' },
    });
    r.servers.java_download.?.sha256 = sha256Of(gz);
    r.servers.java_download.?.size = gz.len;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "B.java", .data = "class B {}\n" });
    _ = try r.view.openFile("B.java");
    try r.frame();
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "jdtls needs Java 21 or later, which isn't installed. Download Java " ++ runtime.java_version) orelse return error.TestNoOffer;
    const sv = r.servers.offer().?;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try runtime.javaDir(&dir_buf, "runtimes");
    try r.tmp.dir.createDirPath(testing.io, dir);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/.java.download", .{dir}), .data = gz });
    r.view.server_download.server = sv;
    r.view.server_download.id = 9;
    const launches = r.fake.launches;
    try bar.take(&r.view, &.{.{ .id = 9, .result = .{ .status = 200, .size = 1, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    const st = try r.tmp.dir.statFile(testing.io, try std.fmt.allocPrint(a, "{s}/java", .{dir}), .{});
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    try testing.expectError(error.FileNotFound, r.tmp.dir.statFile(testing.io, try std.fmt.allocPrint(a, "{s}/java.pkg/{s}legal/java.xml/LICENSE", .{ dir, top }), .{}));
    try testing.expect(!sv.wants_runtime);
    try testing.expectEqual(launches + 1, r.fake.launches);
    try testing.expect(std.mem.endsWith(u8, sv.tool.java.?, "/java-" ++ runtime.java_version ++ "/java"));
}

test "#263 (#298 review): `zig version` asked off the frame: a Zig that hangs doesn't stop it; its answer asks the catalog" {
    if (@import("../../lsp/download.zig").system == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try zigRig(&r, &servers);
    defer r.deinit();
    const a = r.arena.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)]);
    try r.tmp.dir.createDirPath(testing.io, "zigbin");
    var env: @import("../../env_probe.zig").Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/zigbin", .{root}));
    r.files.env = &env;
    defer r.files.env = null;
    const s = &r.view.server_download;
    const sv = r.servers.offer().?;
    s.server = sv;
    var net: Net = .{};
    // One that hangs: asked, and the window goes on.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\nexec /bin/sleep 2\n", .flags = .{ .permissions = .executable_file } });
    const t = std.Io.Timestamp.now(testing.io, .awake);
    try bar.begin(&r.view, &net, sv);
    try testing.expect(t.untilNow(testing.io, .awake).toMilliseconds() < 1000);
    try testing.expectEqual(.version, s.step);
    s.cancelProbe();
    // The cancelled one drained, so the next asks afresh (a probe still
    // running would be its answer).
    for (0..800) |_| {
        try bar.probed(&r.view, &net);
        if (s.probe == null) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(s.probe == null);
    try testing.expectEqual(.file, s.step);
    // One that answers: the catalog asked for its version.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\necho 0.15.1\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    for (0..400) |_| {
        try bar.probed(&r.view, &net);
        if (s.step != .version) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(.catalog, s.step);
    try testing.expect(std.mem.indexOf(u8, net.url(), "zig_version=0.15.1") != null);
}

test "#263 (#332 review): a probe running when the offer is reset (a folder switched) isn't the next one's answer" {
    if (@import("../../lsp/download.zig").system == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try zigRig(&r, &servers);
    defer r.deinit();
    const a = r.arena.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)]);
    try r.tmp.dir.createDirPath(testing.io, "zigbin");
    var env: @import("../../env_probe.zig").Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/zigbin", .{root}));
    r.files.env = &env;
    defer r.files.env = null;
    const s = &r.view.server_download;
    const sv = r.servers.offer().?;
    s.server = sv;
    var net: Net = .{};
    // The old folder's Zig: slow, and it says another version.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\n/bin/sleep 1\necho 0.13.0\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    s.reset();
    s.server = sv;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\necho 0.15.1\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    for (0..800) |_| {
        try bar.probed(&r.view, &net);
        if (s.step != .version) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(.catalog, s.step);
    try testing.expect(std.mem.indexOf(u8, net.url(), "zig_version=0.15.1") != null);
}

fn probeRig(r: *LspRig, servers: *[1]LanguageServer, env: *@import("../../env_probe.zig").Env) !*@import("../../lsp/Servers.zig").Server {
    try zigRig(r, servers);
    const a = r.arena.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)]);
    try r.tmp.dir.createDirPath(testing.io, "zigbin");
    env.* = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/zigbin", .{root}));
    r.files.env = env;
    return r.servers.offer().?;
}

test "#263 (#332 review): Try Again before a cancelled probe ends asks the Zig there now, not the cancelled one's" {
    if (@import("../../lsp/download.zig").system == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    var env: @import("../../env_probe.zig").Env = undefined;
    const sv = try probeRig(&r, &servers, &env);
    defer r.deinit();
    defer env.deinit();
    defer r.files.env = null;
    const s = &r.view.server_download;
    s.server = sv;
    var net: Net = .{};
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\n/bin/sleep 1\necho 0.13.0\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    s.cancelProbe();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\necho 0.15.1\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    for (0..800) |_| {
        try bar.probed(&r.view, &net);
        if (s.step != .version) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(.catalog, s.step);
    try testing.expect(std.mem.indexOf(u8, net.url(), "zig_version=0.15.1") != null);
}

test "#263 (#332 review): Zig gone when a stale probe is asked again: the bar says so, not \"Asking\" for good" {
    if (@import("../../lsp/download.zig").system == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    var env: @import("../../env_probe.zig").Env = undefined;
    const sv = try probeRig(&r, &servers, &env);
    defer r.deinit();
    defer env.deinit();
    defer r.files.env = null;
    const s = &r.view.server_download;
    s.server = sv;
    var net: Net = .{};
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\n/bin/sleep 1\necho 0.13.0\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    s.reset();
    s.server = sv;
    try bar.begin(&r.view, &net, sv);
    try r.tmp.dir.deleteFile(testing.io, "zigbin/zig");
    for (0..800) |_| {
        try bar.probed(&r.view, &net);
        if (s.step != .version) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(.file, s.step);
    try testing.expect(s.why_len > 0);
}

test "#359: a server's packages downloaded first, each said, then its program unpacked whole; started" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    const gpa = testing.allocator;
    const ts = try archive.testArchive(gpa, &.{.{ .name = "package/lib/tsserver.js", .data = "ts" }});
    defer gpa.free(ts);
    const ls = try archive.testArchive(gpa, &.{
        .{ .name = "package/lib/cli.mjs", .data = "#!/bin/sh\n" },
        .{ .name = "package/lib/server.js", .data = "s" },
    });
    defer gpa.free(ls);
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try rig(&r, &servers);
    defer r.deinit();
    const sv = r.servers.offer().?;
    const with = [_]@import("../../lsp/download.zig").Package{.{ .name = "typescript", .url = "https://registry.example/typescript.tgz", .sha256 = sha256Of(ts), .size = 4_000_000 }};
    const d = &sv.download.?;
    const kept = d.*;
    defer d.* = kept; // the server frees its own copy
    d.format = .tar_gz;
    d.whole = true;
    d.program = "lib/cli.mjs";
    d.sha256 = sha256Of(ls);
    d.with = &with;
    try r.frame();
    // The offer counts both.
    _ = harness.nodeWith(&r.ui, .status, "Download it (22.0 MB)?") orelse return error.TestNotSaid;
    // Where the scan points a pinned server (#603): its version's folder.
    {
        var pb0: [std.fs.max_path_bytes]u8 = undefined;
        var gb0: [std.fs.max_path_bytes]u8 = undefined;
        const prog = bar.pathsFor(&r.view, sv, &pb0, &gb0).?[1];
        const new = try testing.allocator.dupe(u8, prog);
        r.servers.gpa.free(sv.argv[0]);
        sv.argv[0] = new;
    }
    var net: Net = .{};
    try bar.begin(&r.view, &net, sv);
    try testing.expectEqualStrings("https://registry.example/typescript.tgz", net.url());
    try putDownload(&r, sv, ".ra.with-typescript.download", ts);
    const ok: zui.Ui.Downloaded = .{ .id = net.next, .result = .{ .status = 200, .size = 1, .sha256 = @splat(0), .resumed = 0, .url = "" } };
    try bar.take(&r.view, &.{ok});
    var buf: [8]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var gb: [std.fs.max_path_bytes]u8 = undefined;
    const partial = bar.pathsFor(&r.view, sv, &pb, &gb).?[0];
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("ts", try std.Io.Dir.cwd().readFile(testing.io, try std.fmt.bufPrint(&tb, "{s}/ra.with/typescript/lib/tsserver.js", .{partial}), &buf));
    // Then the program, from the next frame.
    try bar.proceed(&r.view, &net);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra.gz", net.url());
    try putDownload(&r, sv, ".ra.download", ls);
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    const server_js = try installed(&r, sv, &ib, "ra.pkg/lib/server.js");
    r.fake.fail = null;
    const launches = r.fake.launches;
    try bar.take(&r.view, &.{.{ .id = net.next, .result = ok.result }});
    try testing.expectEqualStrings("s", try std.Io.Dir.cwd().readFile(testing.io, server_js, &buf));
    try testing.expect(!sv.wants_download);
    try testing.expectEqual(launches + 1, r.fake.launches);
}

test "#603 (#606 review): a server with packages runs the version its scan named, marked in use though another swala moved current past it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    for ([_][]const u8{ "v1-000000000000", "v2-000000000000" }) |ver| {
        var pb: [96]u8 = undefined;
        try r.tmp.dir.createDirPath(testing.io, try std.fmt.bufPrint(&pb, "servers/rust/ra/{s}/ra.with/ts", .{ver}));
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&pb, "servers/rust/ra/{s}/ra", .{ver}), .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    }
    // Another swala's update moved current to v2 after this one's scan.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "servers/rust/ra/current", .data = "v2-000000000000\n" });
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/servers/rust/ra/v1-000000000000/ra", .{root});
    const with = try a.alloc(@import("../../lsp/download.zig").Package, 1);
    with[0] = .{ .name = "ts", .url = "https://127.0.0.1:1/ts.tgz", .sha256 = @splat(0), .size = 1 };
    var servers: [1]LanguageServer = .{.{ .language = "rust", .command = cmd, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://127.0.0.1:1/ra.gz", .sha256 = @splat(0), .size = 1_000_000, .format = .gz, .version = "v1", .with = with } }};
    r.config.language_servers = &servers;
    r.config.download_servers = false;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.rs", .data = "fn main() {}\n" });
    _ = try r.view.openFile("b.rs");
    try r.frame();
    try r.frame();
    var mb: [64]u8 = undefined;
    _ = try r.tmp.dir.statFile(testing.io, try std.fmt.bufPrint(&mb, "servers/rust/ra/v1-000000000000/.in-use-{d}", .{@import("../../lsp/installs.zig").ownPid()}), .{});
}

test "#603: a server running an older version than its plugin pins is marked in use and offered the update, installed beside it for the next start" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    // v1 installed and current; the plugin now pins v2.
    try r.tmp.dir.createDirPath(testing.io, "servers/rust/ra/v1-000000000000");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "servers/rust/ra/v1-000000000000/ra", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "servers/rust/ra/current", .data = "v1-000000000000\n" });
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/servers/rust/ra/v1-000000000000/ra", .{root});
    var servers: [1]LanguageServer = .{.{ .language = "rust", .command = cmd, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://127.0.0.1:1/ra.gz", .sha256 = @splat(0x11), .size = 1_000_000, .format = .gz, .version = "v2" } }};
    r.config.language_servers = &servers;
    r.config.download_servers = false; // the bar asking first
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.rs", .data = "fn main() {}\n" });
    _ = try r.view.openFile("b.rs");
    try r.frame();
    try r.frame();
    const sv = r.servers.offer() orelse return error.TestNotOffered;
    try testing.expect(sv.wants_update and !sv.wants_download);
    var mb: [64]u8 = undefined;
    _ = try r.tmp.dir.statFile(testing.io, try std.fmt.bufPrint(&mb, "servers/rust/ra/v1-000000000000/.in-use-{d}", .{@import("../../lsp/installs.zig").ownPid()}), .{});
    _ = harness.nodeWith(&r.ui, .status, "ra v2 is out (1.0 MB). Download it?") orelse return error.TestNotSaid;
    // Downloaded: beside v1, v1 kept while it runs, used from the next start.
    const gz = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(gz);
    sv.download.?.sha256 = sha256Of(gz);
    try putDownload(&r, sv, ".ra.download", gz);
    r.view.server_download.server = sv;
    r.view.server_download.id = 9;
    try bar.take(&r.view, &.{.{ .id = 9, .result = .{ .status = 200, .size = gz.len, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    var vb: [64]u8 = undefined;
    const v2 = @import("../../lsp/installs.zig").versionName(&vb, sv.download.?);
    // Two buffers: one shared would make the two sides one (#606 review).
    var want_b: [80]u8 = undefined;
    var cb: [80]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_b, "{s}\n", .{v2}), try r.tmp.dir.readFile(testing.io, "servers/rust/ra/current", &cb));
    _ = try r.tmp.dir.statFile(testing.io, "servers/rust/ra/v1-000000000000/ra", .{});
    try testing.expect(std.mem.endsWith(u8, sv.argv[0], "/v1-000000000000/ra"));
    try testing.expect(r.servers.offer() == null);
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "ra v2 is installed; it's used the next time the server starts.") orelse return error.TestNotSaid;
}

/// #599: `rig`'s server, downloaded by itself: no bar, the status bar's
/// button; tests drive `pump` with their `Net` (`manual`).
/// The rig's folder made its real path and trusted, as a folder the
/// person trusted is.
fn trustRoot(r: *LspRig) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    r.view.project.root = try r.arena.allocator().dupe(u8, buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)]);
    try r.view.trust.set(r.view.editor.gpa, r.view.project.root, true);
}

fn autoRig(r: *LspRig, servers: *[1]LanguageServer) !void {
    try r.init("x\n");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/servers/rust/ra/v1-000000000000/ra", .{root});
    servers.* = .{.{ .language = "rust", .command = cmd, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://127.0.0.1:1/ra.gz", .sha256 = @splat(0), .size = 18_000_000, .format = .gz, .version = "v1" } }};
    r.config.language_servers = servers;
    r.view.server_download.manual = true;
    // Downloads go by themselves only in a folder trusted (#599 review).
    try trustRoot(r);
    r.view.status_bar_shown = true;
    r.fake.fail = error.NotFound;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.rs", .data = "fn main() {}\n" });
    _ = try r.view.openFile("b.rs");
    try r.frame();
    try r.frame();
}

test "#599: a plugin server not installed downloads by itself when its file opens: no bar, its progress a status bar button" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    try testing.expect(harness.nodeOf(&r.ui, .button, "Download") == null);
    try testing.expect(harness.nodeWith(&r.ui, .status, "isn't installed") == null);
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra.gz", net.url());
    try testing.expectEqual(@as([32]u8, @splat(0)), net.sha.?);
    // Once started, nothing else is.
    var again: Net = .{};
    try bar.pump(&r.view, &again);
    try testing.expectEqual(0, again.url_len);
    try r.frame();
    try testing.expect(harness.nodeOf(&r.ui, .button, "Download") == null);
    const b = harness.nodeWith(&r.ui, .button, "Downloading ra") orelse return error.TestNoButton;
    try testing.expect(std.mem.indexOf(u8, b.description, "cancel") != null);
    // In: installed and started, said.
    const gz = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(gz);
    const sv = r.view.server_download.server.?;
    sv.download.?.sha256 = sha256Of(gz);
    try putDownload(&r, sv, ".ra.download", gz);
    r.fake.fail = null;
    const launches = r.fake.launches;
    try bar.take(&r.view, &.{.{ .id = net.next, .result = .{ .status = 200, .size = gz.len, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    try testing.expectEqual(launches + 1, r.fake.launches);
    try r.frame();
    try testing.expect(harness.nodeWith(&r.ui, .button, "Downloading ra") == null);
}

test "#599: Cancel from the status bar: said once with Try Again, not started again until it's pressed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try r.frame();
    try r.clickNode(.button, (harness.nodeWith(&r.ui, .button, "Downloading ra") orelse return error.TestNoButton).label);
    try r.frame();
    try r.frame();
    try testing.expect(r.view.server_download.id == null);
    // Asked for, so not a warning: what it leaves said, Try Again kept.
    _ = harness.nodeWith(&r.ui, .status, "Stopped downloading ra; rust files have no language server until you try again.") orelse return error.TestNotSaid;
    _ = harness.nodeOf(&r.ui, .button, "Try Again") orelse return error.TestNoButton;
    var none: Net = .{};
    try bar.pump(&r.view, &none);
    try r.frame();
    try bar.pump(&r.view, &none);
    try testing.expectEqual(0, none.url_len);
    // Try Again: started again.
    try r.clickNode(.button, "Try Again");
    try r.frame();
    var more: Net = .{};
    try bar.pump(&r.view, &more);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra.gz", more.url());
}

test "#599: a failure said once and not tried again, past another file and a folder switch; Reload Plugins tries again" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try bar.take(&r.view, &.{.{ .id = net.next, .result = error.Checksum }});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "ra couldn't be downloaded: it isn't the file its plugin pins") orelse return error.TestNotSaid;
    // Another server's news after it doesn't hide it (a11y review).
    r.view.say(.info, "zls is installed and running.", .{});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "ra couldn't be downloaded: it isn't the file its plugin pins") orelse return error.TestNotKept;
    const said = r.view.notice.serial;
    var none: Net = .{};
    for (0..3) |_| {
        try r.frame();
        try bar.pump(&r.view, &none);
    }
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "c.rs", .data = "fn c() {}\n" });
    _ = try r.view.openFile("c.rs");
    try r.frame();
    try bar.pump(&r.view, &none);
    try r.servers.setRoot(null, r.view.project.root);
    try r.frame();
    try r.frame();
    try bar.pump(&r.view, &none);
    try testing.expectEqual(0, none.url_len);
    try testing.expectEqual(said, r.view.notice.serial);
    bar.retryFailed(&r.view);
    try r.frame();
    var more: Net = .{};
    try bar.pump(&r.view, &more);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra.gz", more.url());
}

test "#599: a server needing Node, with none new enough, gets swala's own by itself" {
    const runtime = @import("../../lsp/runtime.zig");
    if (runtime.node == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/usr/bin/env node\n", .flags = .{ .permissions = .executable_file } });
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    var servers: [1]LanguageServer = .{.{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .runtime = .node }};
    r.config.language_servers = &servers;
    r.view.server_download.manual = true;
    // Downloads go by themselves only in a folder trusted (#599 review).
    try trustRoot(&r);
    r.servers.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.ts", .data = "let x = 1;\n" });
    _ = try r.view.openFile("b.ts");
    try r.frame();
    try r.frame();
    try testing.expect(harness.nodeWith(&r.ui, .status, "needs Node.js") == null);
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try testing.expectEqualStrings(r.servers.node_download.?.url, net.url());
}

test "#599: an update its plugin pins downloads by itself beside the one running, used from the next start" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "servers/rust/ra/v1-000000000000");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "servers/rust/ra/v1-000000000000/ra", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "servers/rust/ra/current", .data = "v1-000000000000\n" });
    const cmd = try a.alloc([]const u8, 1);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/servers/rust/ra/v1-000000000000/ra", .{root});
    var servers: [1]LanguageServer = .{.{ .language = "rust", .command = cmd, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://127.0.0.1:1/ra2.gz", .sha256 = @splat(0x11), .size = 1_000_000, .format = .gz, .version = "v2" } }};
    r.config.language_servers = &servers;
    r.view.server_download.manual = true;
    // Downloads go by themselves only in a folder trusted (#599 review).
    try trustRoot(&r);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.rs", .data = "fn main() {}\n" });
    _ = try r.view.openFile("b.rs");
    try r.frame();
    try r.frame();
    try testing.expect(harness.nodeWith(&r.ui, .status, "is out") == null);
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra2.gz", net.url());
    const sv = r.view.server_download.server.?;
    const gz = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(gz);
    sv.download.?.sha256 = sha256Of(gz);
    try putDownload(&r, sv, ".ra.download", gz);
    try bar.take(&r.view, &.{.{ .id = net.next, .result = .{ .status = 200, .size = gz.len, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    try testing.expect(std.mem.endsWith(u8, sv.argv[0], "/v1-000000000000/ra"));
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "ra v2 is installed; it's used the next time the server starts.") orelse return error.TestNotSaid;
    // Not downloaded again before then (#599 review).
    var again: Net = .{};
    try bar.pump(&r.view, &again);
    try testing.expectEqual(0, again.url_len);
    // The server's next start runs it (#603, #606 review): a restart,
    // as a crash's, not only swala's next start.
    try r.view.servers.?.restart(null);
    try r.frame();
    const now = r.view.servers.?.servers.items[0];
    try testing.expect(std.mem.indexOf(u8, now.argv[0], "/v1-000000000000/") == null);
    try testing.expect(std.mem.endsWith(u8, now.argv[0], "/ra") and std.mem.indexOf(u8, now.argv[0], "/servers/rust/ra/v2") != null);
}

test "#599 (#606 review): the bar's offer made while downloads asked first starts once they go by themselves" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    r.config.download_servers = false;
    r.view.server_download.manual = false;
    try r.frame();
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "ra isn't installed") orelse return error.TestNoBar;
    try testing.expect(r.view.server_download.server != null);
    r.config.download_servers = true;
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra.gz", net.url());
}

test "#599 review: in a folder not trusted nothing downloads by itself; the bar asks" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    try r.view.trust.set(r.view.editor.gpa, r.view.project.root, false);
    r.view.server_download.manual = false;
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try testing.expectEqual(0, net.url_len);
    try r.frame();
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "ra isn't installed") orelse return error.TestNoBar;
    try testing.expect(harness.nodeWith(&r.ui, .button, "Downloading ra") == null);
}

test "#599 review: cancel_server_download and retry_server_downloads as commands, for the keys, agents and a hidden status bar" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    const commands = @import("../../commands.zig");
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    _ = try commands.run(&r.view, arena.allocator(), @import("../../Buffer.zig").local, "cancel_server_download", null);
    try r.frame();
    try r.frame();
    try testing.expect(r.view.server_download.id == null);
    _ = harness.nodeWith(&r.ui, .status, "Stopped downloading ra") orelse return error.TestNotSaid;
    _ = try commands.run(&r.view, arena.allocator(), @import("../../Buffer.zig").local, "retry_server_downloads", null);
    var more: Net = .{};
    try bar.pump(&r.view, &more);
    try testing.expectEqualStrings("https://127.0.0.1:1/ra.gz", more.url());
}

test "#599 security review: installed but its launch fails: said, not downloaded again by itself" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    const gz = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(gz);
    const sv = r.view.server_download.server.?;
    sv.download.?.sha256 = sha256Of(gz);
    try putDownload(&r, sv, ".ra.download", gz);
    // Still failing to launch (a folder mounted noexec, say).
    try bar.take(&r.view, &.{.{ .id = net.next, .result = .{ .status = 200, .size = gz.len, .sha256 = @splat(0), .resumed = 0, .url = "" } }});
    try r.frame();
    _ = harness.nodeWith(&r.ui, .alert, "ra is installed, but it didn't start") orelse return error.TestNotSaid;
    for (0..3) |_| {
        var again: Net = .{};
        try bar.pump(&r.view, &again);
        try testing.expectEqual(0, again.url_len);
        try r.frame();
    }
}

test "#599 security review: no folder open, the file's folder not trusted: nothing downloads by itself" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    try r.view.trust.set(r.view.editor.gpa, r.view.project.root, false);
    const where = try r.arena.allocator().dupe(u8, r.view.project.root);
    r.view.project.root = "";
    try r.servers.setRoot(null, where);
    try r.frame();
    try r.frame();
    try testing.expect(r.servers.offer() != null); // it does want one
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try testing.expectEqual(0, net.url_len);
}

test "#599 (#606 review): retrying hides the failure said; a new package pin isn't the failure; a cancel asked while nothing downloads doesn't stop a later one" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    const commands = @import("../../commands.zig");
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try autoRig(&r, &servers);
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var net: Net = .{};
    try bar.pump(&r.view, &net);
    try bar.take(&r.view, &.{.{ .id = net.next, .result = error.Checksum }});
    try r.frame();
    try testing.expect(r.view.notice.revealed and r.view.notice.retry);
    // An info refused while it shows carries no actions of its own.
    r.view.notice.use = null;
    @import("../save.zig").sayAboutSave(&r.view, .info, "Saved", .{});
    try testing.expect(!r.view.notice.about_save);
    // A new package pin: not the failed download.
    const sv = for (r.servers.servers.items) |x| {
        if (x.download != null) break x;
    } else return error.TestNoServer;
    var pins = [_]@import("../../lsp/download.zig").Package{.{ .name = "ts", .url = "https://127.0.0.1:1/ts.tgz", .sha256 = @splat(7), .size = 1 }};
    sv.download.?.with = &pins;
    var pinned: Net = .{};
    try bar.pump(&r.view, &pinned);
    try testing.expect(pinned.url_len > 0);
    sv.download.?.with = &.{};
    try bar.take(&r.view, &.{.{ .id = pinned.next, .result = error.Checksum }});
    try r.frame();
    // retry_server_downloads: the failure's notice goes.
    _ = try commands.run(&r.view, arena.allocator(), @import("../../Buffer.zig").local, "retry_server_downloads", null);
    try testing.expect(!r.view.notice.retry or !r.view.notice.revealed);
    // A cancel asked with nothing downloading: forgotten, not kept for the next.
    r.view.server_download.failed_len = 0;
    _ = try commands.run(&r.view, arena.allocator(), @import("../../Buffer.zig").local, "cancel_server_download", null);
    r.config.download_servers = false; // the bar's frames consume it too
    try r.frame();
    try testing.expect(!r.view.server_download.cancel_asked);
}

test "#611: in an open folder not trusted, the catalog's ask isn't run; said with what to do" {
    if (@import("../../lsp/download.zig").system == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    var env: @import("../../env_probe.zig").Env = undefined;
    const sv = try probeRig(&r, &servers, &env);
    defer r.deinit();
    defer env.deinit();
    defer r.files.env = null;
    try r.view.trust.set(r.view.editor.gpa, r.view.project.root, false);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\necho 0.15.1\n", .flags = .{ .permissions = .executable_file } });
    const s = &r.view.server_download;
    s.server = sv;
    var net: Net = .{};
    try bar.begin(&r.view, &net, sv);
    try testing.expect(s.probe == null and s.id == null);
    try testing.expectEqualStrings("its build is picked by running zig; trust the folder first", s.why_buf[0..s.why_len]);
    try testing.expectEqualStrings("", net.url());
}

test "#611: the catalog's ask timing out said; an answer it can't ask with refused, nothing fetched" {
    if (@import("../../lsp/download.zig").system == null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    var env: @import("../../env_probe.zig").Env = undefined;
    const sv = try probeRig(&r, &servers, &env);
    defer r.deinit();
    defer env.deinit();
    defer r.files.env = null;
    const was = catalog.ask_ms;
    catalog.ask_ms = 100;
    defer catalog.ask_ms = was;
    const s = &r.view.server_download;
    s.server = sv;
    var net: Net = .{};
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\nexec /bin/sleep 2\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    for (0..400) |_| {
        try bar.probed(&r.view, &net);
        if (s.step != .version) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(.file, s.step);
    try testing.expect(std.mem.startsWith(u8, s.why_buf[0..s.why_len], "zig didn't answer ("));
    try testing.expectEqualStrings("", net.url());
    s.reset();
    s.server = sv;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigbin/zig", .data = "#!/bin/sh\necho '0.15.1 x=y'\n", .flags = .{ .permissions = .executable_file } });
    try bar.begin(&r.view, &net, sv);
    for (0..400) |_| {
        try bar.probed(&r.view, &net);
        if (s.step != .version) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqualStrings("zig's answer isn't one swala can ask with", s.why_buf[0..s.why_len]);
    try testing.expectEqualStrings("", net.url());
}

test "#611: a catalog that asks nothing asked at once; its offer says so" {
    if (@import("../../lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var r: LspRig = undefined;
    var servers: [1]LanguageServer = undefined;
    try zigRig(&r, &servers);
    defer r.deinit();
    var c = catalog.zigForTest(try minisign.testKey(try testPair(), test_id));
    c.ask = &.{};
    c.url = "https://c.example/${os}/${arch}.json";
    const sv = r.servers.offer().?;
    // The server's own copy swapped for this one's, put back before it's freed.
    const own = sv.download.?.catalog.?;
    defer sv.download.?.catalog = own;
    sv.download.?.catalog.?.ask = c.ask;
    sv.download.?.catalog.?.url = c.url;
    try r.frame();
    try r.frame();
    _ = harness.nodeWith(&r.ui, .status, "zls isn't installed, so zig files have no language server. Download it?") orelse return error.TestNoOffer;
    const s = &r.view.server_download;
    s.server = sv;
    var net: Net = .{};
    try bar.begin(&r.view, &net, sv);
    try testing.expectEqual(.catalog, s.step);
    var want_buf: [64]u8 = undefined;
    const d = @import("../../lsp/download.zig").system.?;
    const dash = std.mem.indexOfScalar(u8, d, '-').?;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "https://c.example/{s}/{s}.json", .{ d[0..dash], d[dash + 1 ..] }), net.url());
}
