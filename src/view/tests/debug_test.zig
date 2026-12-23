// SPDX-License-Identifier: MIT

//! Starting a debugger in the window (#325): launch configurations
//! offered and gated by trust, a plugin's default for the shown file,
//! the commands agents run, launch.json opened.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const plugin = @import("../../plugin.zig");
const debugging = @import("../debugging.zig");
const Fake = @import("../../lsp/test_server.zig").Fake;

const agent: Buffer.Author = 9;

const launch_json =
    \\{ "version": "0.2.0", "configurations": [
    \\  { "name": "Run tests", "type": "fake-dap", "request": "launch", "program": "${workspaceFolder}/t" } ] }
;

/// A folder with `.swala/launch.json` and `main.zig` shown, a plugin
/// bringing the `fake-dap` debugger (with a default for Zig files), and
/// adapters started on `fake`.
const Rig = struct {
    h: Harness,
    p: ProjectFixture,
    fake: Fake,
    arena: std.heap.ArenaAllocator,
    debugger: plugin.Debugger,
    plug: plugin.Plugin,
    enabled: [1]*const plugin.Plugin,
    root: [std.fs.max_path_bytes]u8,

    fn init(r: *Rig) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null;
        // Trust takes real paths.
        r.h.view.project.root = r.root[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, r.h.view.project.root, &r.root)];
        r.fake = .init(std.testing.allocator);
        r.arena = .init(std.testing.allocator);
        const a = r.arena.allocator();
        try r.p.tmp.dir.createDirPath(std.testing.io, ".swala");
        try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".swala/launch.json", .data = launch_json });
        try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "const x = 1;\n" });
        const default = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"Debug the file\",\"request\":\"launch\",\"program\":\"${file}\"}", .{});
        r.debugger = .{ .type = "fake-dap", .languages = &.{"zig"}, .command = &.{"fake-dap"}, .configurations = try a.dupe(std.json.Value, &.{default}) };
        r.plug = .{ .id = "fake", .name = "Fake", .version = "1", .path = "/p/fake", .source = .user, .debuggers = (&r.debugger)[0..1] };
        r.enabled = .{&r.plug};
        r.p.config.enabled = &r.enabled;
        (try debugging.of(&r.h.view)).launcher = r.fake.launch();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expect(try r.h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/main.zig", .{r.h.view.project.root})));
        try r.h.frame();
    }

    fn deinit(r: *Rig) void {
        r.h.view.show(&r.h.editor, null, null) catch {};
        debugging.deinit(&r.h.view);
        r.fake.deinit();
        r.arena.deinit();
        r.h.deinit();
        r.p.deinit();
    }

    fn run(r: *Rig, author: Buffer.Author, name: []const u8, args: []const u8) !?[]const u8 {
        const a = r.arena.allocator();
        return commands.run(&r.h.view, a, author, name, try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}));
    }

    /// Answers request `m`, as an adapter that does nothing would.
    fn answer(r: *Rig, m: std.json.Value) !void {
        const o = m.object;
        if (!std.mem.eql(u8, o.get("type").?.string, "request")) return;
        try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"seq\":1,\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"{s}\",\"body\":{{}}}}", .{ o.get("seq").?.integer, o.get("command").?.string }));
    }

    fn trust(r: *Rig) !void {
        try r.h.view.trust.set(std.testing.allocator, r.h.view.project.root, true);
    }
};

test "debugging (#325): an untrusted folder's launch.json listed as gated; agents refused, the person told why and nothing started" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const list = (try r.run(agent, "list_launch_configurations", "{}")).?;
    try std.testing.expect(std.mem.indexOf(u8, list, "\"name\":\"Run tests\",\"type\":\"fake-dap\",\"request\":\"launch\",\"source\":\"folder\",\"plugin\":\"\",\"gated\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"name\":\"Debug the file\"") != null);
    try std.testing.expectError(error.NotAllowed, r.run(agent, "start_debugging", "{\"name\":\"Run tests\"}"));
    _ = try r.run(Buffer.local, "start_debugging", "{\"name\":\"Run tests\"}");
    try std.testing.expectEqualStrings("Couldn't start Run tests: it needs a trusted folder (Trust Folder, or the trust_folder command): .swala/launch.json names programs to run", r.h.view.notice.text());
    try std.testing.expectEqual(0, r.fake.launches);
}

test "debugging (#325): trusted, the folder's configuration starts its debugger with its variables filled in; a second start refused while it runs; agents never start one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trust();
    // It runs programs: the person's alone, trusted or not.
    try std.testing.expectError(error.NotAllowed, r.run(agent, "start_debugging", "{\"name\":\"Run tests\"}"));
    _ = try r.run(Buffer.local, "start_debugging", "{\"name\":\"Run tests\"}");
    const out = (try r.run(agent, "debug_session", "{}")).?;
    try std.testing.expect(std.mem.indexOf(u8, out, "\"state\":\"starting\"") != null);
    try std.testing.expectEqual(1, r.fake.launches);
    _ = try r.run(Buffer.local, "start_debugging", "{\"name\":\"Debug the file\"}");
    try std.testing.expectEqualStrings("Couldn't start Debug the file: Run tests is being debugged: stop it first (Stop Debugging)", r.h.view.notice.text());
    try std.testing.expectEqual(1, r.fake.launches);
    // initialize answered: launch sent with the folder filled in.
    r.fake.flush();
    try r.h.frame();
    const init_ = (try r.fake.received())[0];
    try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"seq\":1,\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"initialize\",\"body\":{{}}}}", .{init_.object.get("seq").?.integer}));
    try r.h.frame();
    try r.h.frame();
    const sent = try r.fake.received();
    const l = sent[sent.len - 1];
    try std.testing.expectEqualStrings("launch", l.object.get("command").?.string);
    try std.testing.expect(std.mem.endsWith(u8, l.object.get("arguments").?.object.get("program").?.string, "/t"));
    try std.testing.expect(!std.mem.startsWith(u8, l.object.get("arguments").?.object.get("program").?.string, "${"));
    _ = try r.run(agent, "stop_debugging", "{}");
    const s = (try r.run(agent, "debug_session", "{}")).?;
    try std.testing.expect(std.mem.indexOf(u8, s, "\"state\":\"ending\"") != null or std.mem.indexOf(u8, s, "\"state\":\"idle\"") != null);
}

test "debugging (#325): a plugin's default for the shown Zig file runs for the person in an untrusted folder; Open launch.json makes one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    _ = try r.run(Buffer.local, "start_debugging", "{\"name\":\"Debug the file\"}");
    try std.testing.expectEqualStrings("Starting Debug the file", r.h.view.notice.text());
    try std.testing.expectEqual(1, r.fake.launches);
    // A start with no name and two offered: the list, the one started
    // last first.
    _ = try r.run(Buffer.local, "stop_debugging", "{}");
    // initialize answered (with no way to end the debuggee), then the
    // disconnect: over.
    try r.h.frame();
    r.fake.flush();
    for (try r.fake.received()) |m| try r.answer(m);
    try r.h.frame();
    try r.h.frame();
    for (try r.fake.received()) |m| try r.answer(m);
    try r.h.frame();
    try std.testing.expectEqual(.idle, (try debugging.of(&r.h.view)).session.state);
    _ = try r.run(Buffer.local, "stop_debugging", "{}");
    try std.testing.expectEqualStrings("Nothing is being debugged", r.h.view.notice.text());
    _ = try r.run(Buffer.local, "start_debugging", "{}");
    try std.testing.expect(r.h.view.palette_open and r.h.view.palette_mode == .launch);
    try std.testing.expectEqual(1, r.fake.launches);
    r.h.view.palette_open = false;
    try r.h.frame();

    try r.p.tmp.dir.deleteFile(std.testing.io, ".swala/launch.json");
    _ = try r.run(Buffer.local, "open_launch_json", "{}");
    const made = try r.p.read(".swala/launch.json");
    defer std.testing.allocator.free(made);
    try std.testing.expectEqualStrings(debugging.template, made);
    try std.testing.expect(std.mem.endsWith(u8, r.h.view.document.?.target, ".swala/launch.json"));
}

test "debugging (#325 review): a broken launch.json said, plugins' defaults still offered; a folder switched ends the session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".swala/launch.json", .data = "{" });
    _ = try r.run(Buffer.local, "start_debugging", "{}");
    try std.testing.expect(std.mem.startsWith(u8, r.h.view.notice.text(), "launch.json, line"));
    try std.testing.expect(r.h.view.palette_open and r.h.view.palette_mode == .launch);
    const d = try debugging.of(&r.h.view);
    try std.testing.expectEqual(1, d.rows.len);
    try std.testing.expectEqualStrings("Debug the file", d.rows[0].name);
    r.h.view.palette_open = false;
    _ = try r.run(Buffer.local, "start_debugging", "{\"name\":\"Debug the file\"}");
    try std.testing.expectEqual(.starting, d.session.state);
    try r.p.tmp.dir.createDirPath(std.testing.io, "other");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.setProject(null, try std.fmt.bufPrint(&buf, "{s}/other", .{r.h.view.project.root}));
    try std.testing.expect(d.session.state == .idle or d.session.state == .ending);
}
