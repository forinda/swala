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
const zui = @import("zui");
const View = @import("../../view.zig").View;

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
        r.p.deinit(); // before the view it stops the search of
        r.h.deinit();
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

    /// Frames and the fake answering what came, a few rounds: each
    /// request by `bodies` (command, body), else `{}`; `initialize` with
    /// no capabilities; after `launch`, `initialized` sent. Returns the
    /// commands asked, in order.
    fn serve(r: *Rig, bodies: []const [2][]const u8) ![]const []const u8 {
        const a = r.arena.allocator();
        var asked: std.ArrayList([]const u8) = .empty;
        for (0..8) |_| {
            try r.h.frame();
            r.fake.flush();
            for (try r.fake.received()) |m| {
                const o = m.object;
                if (!std.mem.eql(u8, o.get("type").?.string, "request")) continue;
                const cmd = o.get("command").?.string;
                try asked.append(a, try a.dupe(u8, cmd));
                var body: []const u8 = "{}";
                for (bodies) |b| if (std.mem.eql(u8, b[0], cmd)) {
                    body = b[1];
                };
                try r.fake.send(try std.fmt.allocPrint(a, "{{\"seq\":1,\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"{s}\",\"body\":{s}}}", .{ o.get("seq").?.integer, cmd, body }));
                if (std.mem.eql(u8, cmd, "launch")) try r.fake.send("{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}");
            }
        }
        return asked.items;
    }

    /// "Debug the file" started and running.
    fn started(r: *Rig) !void {
        return r.startedWith(&.{});
    }

    /// Started, `bodies` answering (`initialize`'s capabilities).
    fn startedWith(r: *Rig, bodies: []const [2][]const u8) !void {
        _ = try r.run(Buffer.local, "start_debugging", "{\"name\":\"Debug the file\"}");
        _ = try r.serve(bodies);
        try std.testing.expectEqual(.running, (try debugging.of(&r.h.view)).session.state);
    }

    /// Stopped at line `line` (from 1) of main.zig, column `column`.
    fn stopAt(r: *Rig, line: u32, column: u32) ![]const []const u8 {
        const a = r.arena.allocator();
        try r.fake.send("{\"seq\":3,\"type\":\"event\",\"event\":\"stopped\",\"body\":{\"reason\":\"breakpoint\",\"threadId\":1}}");
        const frames = try std.fmt.allocPrint(a, "{{\"stackFrames\":[{{\"id\":7,\"name\":\"main\",\"source\":{{\"path\":\"{s}/main.zig\"}},\"line\":{d},\"column\":{d}}}]}}", .{ r.h.view.project.root, line, column });
        return r.serve(&.{
            .{ "threads", "{\"threads\":[{\"id\":1,\"name\":\"main\"}]}" },
            .{ "stackTrace", frames },
            .{ "scopes", "{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":5}]}" },
            .{ "variables", "{\"variables\":[{\"name\":\"x\",\"value\":\"1\",\"type\":\"i32\"},{\"name\":\"s\",\"value\":\"{...}\",\"variablesReference\":9}]}" },
            .{ "evaluate", "{\"result\":\"2\",\"type\":\"i32\",\"variablesReference\":0}" },
        });
    }

    fn trust(r: *Rig) !void {
        try r.h.view.trust.set(std.testing.allocator, r.h.view.project.root, true);
    }
};

test "debugging (#615): off Linux, F5 says debugging isn't here yet, not that a configuration is missing" {
    if (@import("builtin").os.tag == .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    try h.frame();
    h.key(.f5, .{});
    try h.frame();
    try std.testing.expect(std.mem.startsWith(u8, h.view.notice.text(), "Debugging isn't on Windows yet"));
}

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

const Session = @import("../../debug/Session.zig");
const run_debug = @import("../run_debug.zig");

fn has(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

test "debugging (#326): a stop shows its file with the caret at its line and UTF-16 column, the line highlighted and said; F10 steps, the highlight gone; F5 continues; Shift+F5 stops" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "const x = 1;\nconst é😀 = 2;\n" });
    try r.h.view.document.?.reload();
    try r.h.frame();
    try r.started();
    try std.testing.expect(r.h.view.debug_shown); // shown at the first start
    // Line 2, column 10 in UTF-16 (from 1): after "const é😀", 9 units
    // (the emoji two), 12 bytes.
    _ = try r.stopAt(2, 10);
    try std.testing.expectEqualStrings("Paused on line 2 of main.zig: breakpoint", r.h.view.notice.text());
    const line2 = "const x = 1;\n".len;
    try std.testing.expectEqual(line2 + "const é😀".len, r.h.caret());
    var it = r.h.view.editor.decorations.in(line2, line2 + 1);
    const item = it.next().?;
    try std.testing.expectEqual(.highlight, item.tone);
    try std.testing.expectEqualStrings("Paused here: breakpoint", item.message);
    // F10: next sent; once answered the highlight goes.
    r.h.key(.f10, .{});
    const asked = try r.serve(&.{});
    try std.testing.expect(has(asked, "next"));
    var it2 = r.h.view.editor.decorations.in(line2, line2 + 1);
    try std.testing.expect(it2.next() == null);
    try std.testing.expectEqual(.running, (try debugging.of(&r.h.view)).session.state);
    // F5 while running: nothing to continue, said; stopped, it continues.
    _ = try r.stopAt(1, 1);
    // The menus still open by Alt+letter while debugging; only F10 is
    // the debugger's (forinda/z-ui#934).
    r.h.key(.f, .{ .alt = true });
    try r.h.frame();
    try std.testing.expect(harness.nodeOf(&r.h.ui, .menuitem, "Save") != null);
    // F10 with the menu open still steps (#485 review).
    r.h.key(.f10, .{});
    try std.testing.expect(has(try r.serve(&.{}), "next"));
    _ = try r.stopAt(1, 1);
    // Escape closes the menu, a second leaves the bar.
    r.h.key(.escape, .{});
    try r.h.frame();
    r.h.key(.escape, .{});
    try r.h.frame();
    r.h.key(.f5, .{});
    try std.testing.expect(has(try r.serve(&.{}), "continue"));
    r.h.key(.f5, .{ .shift = true });
    try std.testing.expect(has(try r.serve(&.{}), "disconnect"));
}

test "debugging (#326): F5 with nothing being debugged starts the only configuration; agents' steps answered in JSON; nothing running answered" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // Untrusted: the plugin's default is the only one that can run, but
    // two are offered: the list opens.
    r.h.key(.f5, .{});
    try r.h.frame();
    try std.testing.expect(r.h.view.palette_open and r.h.view.palette_mode == .launch);
    r.h.view.palette_open = false;
    try std.testing.expectEqualStrings("{\"done\":false,\"why\":\"Nothing is being debugged\"}", (try r.run(agent, "step_over", "{}")).?);
    try r.started();
    try std.testing.expectEqualStrings("{\"done\":false,\"why\":\"It isn't paused\"}", (try r.run(agent, "step_over", "{}")).?);
    // A remote client names the local author: answered the same (#484 review).
    try std.testing.expectEqualStrings("{\"done\":false,\"why\":\"It isn't paused\"}", (try r.run(Buffer.local, "step_over", "{}")).?);
    _ = try r.stopAt(1, 1);
    const j = (try r.run(agent, "debug_session", "{}")).?;
    try std.testing.expect(std.mem.indexOf(u8, j, "\"serial\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"name\":\"s\",\"value\":\"{...}\"") != null);
    // A variable opened by an agent; another pause's refused.
    const d = try debugging.of(&r.h.view);
    const s_node = d.session.paused().?.nodes.items[0].children.loaded.first + 1;
    try std.testing.expectError(error.BadArguments, r.run(agent, "expand_variable", try std.fmt.allocPrint(r.arena.allocator(), "{{\"pause\":2,\"node\":{d}}}", .{s_node})));
    _ = try r.run(agent, "expand_variable", try std.fmt.allocPrint(r.arena.allocator(), "{{\"pause\":1,\"node\":{d}}}", .{s_node}));
    try std.testing.expect(has(try r.serve(&.{}), "variables"));
    // An agent's carets don't move with select_frame.
    try r.h.view.runLocal(.{ .select = .{ .tail = 3, .head = 3 } });
    _ = try r.run(agent, "select_frame", "{\"pause\":1,\"index\":0}");
    try std.testing.expectEqual(3, r.h.caret());
    try std.testing.expectEqualStrings("{\"done\":true}", (try r.run(agent, "step_into", "{}")).?);
    try std.testing.expect(has(try r.serve(&.{}), "stepIn"));
}

test "debugging (#326): the Run and Debug view: Ctrl+Shift+D toggles it; its tree reads the stack, variables, watches and breakpoints" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    r.h.key(.d, .{ .ctrl = true, .shift = true });
    try r.h.frame();
    try std.testing.expect(r.h.view.debug_shown and !r.h.view.explorer.shown);
    _ = try r.run(Buffer.local, "toggle_breakpoint", "{\"line\":1}");
    try r.started();
    try r.trust();
    _ = try r.run(agent, "add_watch", "{\"expression\":\"x + 1\"}");
    _ = try r.stopAt(1, 1);
    const a = r.arena.allocator();
    const d = try debugging.of(&r.h.view);
    const rows = try run_debug.rows(&r.h.view, a, &d.view);
    var said: std.ArrayList([]const u8) = .empty;
    for (rows) |row| try said.append(a, try run_debug.text(&r.h.view, a, row));
    const want = [_][]const u8{ "Call Stack", "main, main.zig line 1", "Variables", "Locals", "x = 1, i32", "s = {...}", "Watch", "x + 1 = 2, i32", "Breakpoints" };
    try std.testing.expectEqual(want.len + 1, said.items.len);
    for (want, said.items[0..want.len]) |x, y| try std.testing.expectEqualStrings(x, y);
    try std.testing.expect(std.mem.startsWith(u8, said.items[want.len], "main.zig, Breakpoint on line 1"));
    // The tree read: rows as tree items, the frame shown "current".
    var f = try r.h.ui.begin(900, 700, 1);
    try r.h.view.build(&f);
    try f.end();
    var tree = false;
    var current = false;
    for (f.semantics.nodes.items) |n| {
        if (n.role == .tree and std.mem.eql(u8, n.label, "Run and Debug")) tree = true;
        if (n.role == .treeitem and std.mem.eql(u8, n.label, "main, main.zig line 1, current")) current = true;
    }
    try std.testing.expect(tree and current);
    // The toolbar's buttons named without their keys (those in the tooltip).
    var step_over = false;
    for (f.semantics.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Step Over")) {
        step_over = true;
    };
    try std.testing.expect(step_over);
}

test "debugging (#326): watches kept per folder in the state folder; an agent's refused untrusted; removed by index" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.h.view.recent_store = .{ .io = std.testing.io, .dir = r.p.tmp.dir };
    try std.testing.expectError(error.NotAllowed, r.run(agent, "add_watch", "{\"expression\":\"x\"}"));
    _ = try r.run(Buffer.local, "add_watch", "{\"expression\":\"a.len\"}");
    _ = try r.run(Buffer.local, "add_watch", "{\"expression\":\"b\"}");
    try std.testing.expectEqualStrings("{\"watches\":[\"b\"]}", (try r.run(agent, "remove_watch", "{\"index\":0}")).?);
    const d = try debugging.of(&r.h.view);
    try d.session.setWatches(&.{});
    try run_debug.loadWatches(&r.h.view);
    try std.testing.expectEqual(1, d.session.watches.items.len);
    try std.testing.expectEqualStrings("b", d.session.watches.items[0]);
    // With none, the person's field takes the keys.
    _ = try r.run(Buffer.local, "add_watch", "{}");
    try std.testing.expect(d.view.focus_field and r.h.view.debug_shown);
}

test "debugging (#326): Edit Breakpoint on the caret's line: filled, nothing added before Save; Save sets the fields, a running session told; Remove takes it out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    const path = try std.fmt.allocPrint(r.arena.allocator(), "{s}/main.zig", .{r.h.view.project.root});
    _ = try r.run(Buffer.local, "edit_breakpoint_here", "{}");
    try r.h.frame();
    const d = try debugging.of(&r.h.view);
    try std.testing.expect(d.edit.open and !d.edit.exists);
    try std.testing.expect(r.h.view.breakpoints.at(path, 0) == null);
    // Escape: nothing.
    r.h.key(.escape, .{});
    try r.h.frame();
    try std.testing.expect(!d.edit.open and r.h.view.breakpoints.at(path, 0) == null);
    try r.started();
    _ = try r.run(Buffer.local, "edit_breakpoint_here", "{}");
    try r.h.frame();
    try d.edit.condition.appendSlice(std.testing.allocator, "x > 1");
    // Enter in the field: Save.
    r.h.key(.enter, .{});
    try r.h.frame();
    const bp = r.h.view.breakpoints.at(path, 0).?;
    try std.testing.expectEqualStrings("x > 1", bp.condition);
    try std.testing.expect(has(try r.serve(&.{}), "setBreakpoints"));
    _ = try r.run(Buffer.local, "edit_breakpoint_here", "{}");
    try r.h.frame();
    try std.testing.expect(d.edit.exists);
    try std.testing.expectEqualStrings("x > 1", d.edit.condition.items);
    try r.h.frame();
    try r.h.frame();
    r.h.clickNode(.button, "Remove");
    try r.h.frame();
    try std.testing.expect(r.h.view.breakpoints.at(path, 0) == null);
}

test "debugging (#326 review): continue_debugging run as a command starts nothing (a remote client names the local author too); only the key does" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    _ = try r.run(Buffer.local, "continue_debugging", "{}");
    try r.h.frame();
    try std.testing.expectEqual(0, r.fake.launches);
    try std.testing.expect(!r.h.view.palette_open);
    try std.testing.expect(r.h.view.debugging == null or (try debugging.of(&r.h.view)).session.state == .idle);
}

test "debugging (#326 review): Ctrl+Shift+D gives the tree the keys and F6 reaches it; View › Outline after it shows the Outline alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    r.h.key(.d, .{ .ctrl = true, .shift = true });
    try r.h.frame();
    try r.h.frame();
    const d = try debugging.of(&r.h.view);
    try std.testing.expect(d.view.list_id != .none);
    try std.testing.expect(focusedNode(&r, .tree, "Run and Debug"));
    // Add Watch Expression… with none: the field has the keys.
    _ = try r.run(Buffer.local, "add_watch", "{}");
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(focusedNode(&r, .text_input, "Watch expression"));
    try @import("../lsp_info.zig").toggleOutline(&r.h.view);
    try std.testing.expect(r.h.view.outline_shown and !r.h.view.debug_shown);
}

fn focusedNode(r: *Rig, role: anytype, label: []const u8) bool {
    var f = r.h.ui.begin(900, 700, 1) catch return false;
    r.h.view.build(&f) catch return false;
    f.end() catch return false;
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n.state.focused;
    return false;
}

test "debugging (#326 review): Restart without the adapter's starts the same configuration again once it ends; a Stop or a folder switch in between starts nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    const before = r.fake.launches;
    _ = try r.run(Buffer.local, "restart_debugging", "{}");
    _ = try r.serve(&.{});
    try std.testing.expect(r.fake.launches > before);
    // Restart, then Stop before it ends: not started again.
    _ = try r.serve(&.{});
    const d = try debugging.of(&r.h.view);
    if (d.session.state == .idle) return error.TestUnexpectedResult;
    const twice = r.fake.launches;
    _ = try r.run(Buffer.local, "restart_debugging", "{}");
    _ = try r.run(Buffer.local, "stop_debugging", "{}");
    _ = try r.serve(&.{});
    try std.testing.expectEqual(twice, r.fake.launches);
    try std.testing.expectEqual(.idle, d.session.state);
}

fn says(r: *Rig, role: anytype, label_part: []const u8) ?zui.semantics.Node {
    for (r.h.ui.semantics) |n| if (n.role == role and std.mem.indexOf(u8, n.label, label_part) != null) return n;
    return null;
}

test "debugging (#327): the Debug Console: Ctrl+Shift+Y opens it with the field's keys; Enter evaluates, the answer in its document; Up and Down walk what was typed; Escape the text's; Clear empties it; the tab listed once a session started" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    try r.h.frame();
    // No session yet: no tab.
    try std.testing.expect(says(&r, .tab, "Debug Console") == null);
    try r.started();
    _ = try r.stopAt(1, 1);
    r.h.key(.y, .{ .ctrl = true, .shift = true });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.problems.open and r.h.view.problems.tab == .debug_console);
    try std.testing.expect(says(&r, .tab, "Debug Console") != null);
    try std.testing.expect(says(&r, .text_input, "Debug console expression").?.state.focused);
    r.h.w.inject(.{ .text = .init("x + 1") });
    r.h.key(.enter, .{});
    try r.h.frame();
    const asked = try r.serve(&.{.{ "evaluate", "{\"result\":\"2\",\"type\":\"i32\"}" }});
    try std.testing.expect(has(asked, "evaluate"));
    try r.h.frame();
    const doc = says(&r, .document, "Debug Console").?;
    try std.testing.expect(std.mem.indexOf(u8, doc.value, "> x + 1\n2\n") != null);
    // Heard: the answer as a status.
    try std.testing.expect(says(&r, .status, "x + 1: 2") != null);
    // The filter (#491): only the lines that match; Escape empties it.
    r.h.clickNode(.text_input, "Filter lines");
    try r.h.frame();
    r.h.w.inject(.{ .text = .init("x +") });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expectEqualStrings("> x + 1\n", says(&r, .document, "Debug Console, 1 of").?.value);
    r.h.key(.escape, .{});
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(r.h.view.problems.open);
    try std.testing.expect(says(&r, .document, "Debug Console, 1 of") == null);
    // Its left end: the paused notice's card sits over the right.
    const eb = says(&r, .text_input, "Debug console expression").?.bounds;
    r.h.click(.{ .x = eb.x + 20, .y = eb.y + eb.h / 2 });
    try r.h.frame();
    try std.testing.expect(says(&r, .text_input, "Debug console expression").?.state.focused);
    // History.
    r.h.w.inject(.{ .text = .init("y") });
    r.h.key(.enter, .{});
    try r.h.frame();
    _ = try r.serve(&.{.{ "evaluate", "{\"result\":\"0\"}" }});
    const d = try debugging.of(&r.h.view);
    r.h.key(.up, .{});
    try r.h.frame();
    try std.testing.expectEqualStrings("y", d.field.items);
    r.h.key(.up, .{});
    try r.h.frame();
    try std.testing.expectEqualStrings("x + 1", d.field.items);
    r.h.key(.down, .{});
    try r.h.frame();
    try std.testing.expectEqualStrings("y", d.field.items);
    r.h.key(.down, .{});
    try r.h.frame();
    try std.testing.expectEqualStrings("", d.field.items);
    // Escape: closed, as the panel's other tabs, the text's keys.
    r.h.key(.escape, .{});
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(!r.h.view.problems.open);
    try std.testing.expect(harness.docNode(&r.h.ui).state.focused);
    // Escape on the transcript closes it too, as Output's.
    _ = try r.run(Buffer.local, "toggle_debug_console", "{}");
    try r.h.frame();
    const tb = says(&r, .document, "Debug Console").?.bounds;
    r.h.click(.{ .x = tb.x + tb.w / 2, .y = tb.y + tb.h / 2 });
    try r.h.frame();
    try std.testing.expect(says(&r, .document, "Debug Console").?.state.focused);
    r.h.key(.escape, .{});
    try r.h.frame();
    try std.testing.expect(!r.h.view.problems.open);
    _ = try r.run(Buffer.local, "clear_debug_console", "{}");
    _ = try r.run(Buffer.local, "toggle_debug_console", "{}");
    try r.h.frame();
    try std.testing.expectEqualStrings("", says(&r, .document, "Debug Console").?.value);
}

test "debugging (#327): an agent's debug_evaluate refused untrusted; trusted, a token and its result in debug_session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    try std.testing.expectError(error.NotAllowed, r.run(agent, "debug_evaluate", "{\"expression\":\"x\"}"));
    try r.trust();
    try std.testing.expectEqualStrings("{\"token\":1}", (try r.run(agent, "debug_evaluate", "{\"expression\":\"x\"}")).?);
    _ = try r.serve(&.{.{ "evaluate", "{\"result\":\"7\"}" }});
    const j = (try r.run(agent, "debug_session", "{}")).?;
    try std.testing.expect(std.mem.indexOf(u8, j, "\"evaluations\":[{\"token\":1,\"expression\":\"x\",\"result\":\"7\"") != null);
}

test "debugging (#327): paused, the pointer resting on a name asks its value (hover) and shows it over the name; off it, gone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    try r.startedWith(&.{.{ "initialize", "{\"supportsConfigurationDoneRequest\":true,\"supportsEvaluateForHovers\":true}" }});
    _ = try r.stopAt(1, 1);
    // "const x = 1;": rest on x.
    r.h.w.inject(.{ .pointer_motion = r.h.atX(0, 6.5) });
    try r.h.frame();
    r.h.w.advance(View.hover_rest_ms + 10);
    try r.h.frame();
    try r.h.frame();
    r.fake.flush();
    var hover_seen = false;
    for (try r.fake.received()) |m| if (m.object.get("command")) |c| if (std.mem.eql(u8, c.string, "evaluate")) {
        const args = m.object.get("arguments").?.object;
        try std.testing.expectEqualStrings("hover", args.get("context").?.string);
        try std.testing.expectEqualStrings("x", args.get("expression").?.string);
        hover_seen = true;
        try r.fake.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"seq\":9,\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"evaluate\",\"body\":{{\"result\":\"3\",\"type\":\"i32\"}}}}", .{m.object.get("seq").?.integer}));
    };
    try std.testing.expect(hover_seen);
    r.fake.flush();
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(says(&r, .tooltip, "x: i32 = 3") != null);
    // A key hides it until the pointer moves (WCAG 1.4.13).
    r.h.key(.shift_left, .{ .shift = true });
    try r.h.frame();
    try std.testing.expect(says(&r, .tooltip, "x: i32 = 3") == null);
    r.h.w.inject(.{ .pointer_motion = r.h.atX(0, 6.4) });
    try r.h.frame();
    try std.testing.expect(says(&r, .tooltip, "x: i32 = 3") != null);
    // Off it: gone.
    r.h.w.inject(.{ .pointer_motion = r.h.atX(0, 1.5) });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(says(&r, .tooltip, "x: i32 = 3") == null);
    // An edit drops it: its offsets no longer name that text.
    r.h.w.inject(.{ .pointer_motion = r.h.atX(0, 6.5) });
    try r.h.frame();
    try std.testing.expect(says(&r, .tooltip, "x: i32 = 3") != null);
    try r.h.view.editor.run(Buffer.local, .{ .insert = .{ .text = "\n" } });
    try r.h.frame();
    try std.testing.expect(says(&r, .tooltip, "x: i32 = 3") == null);
}

test "debugging (#327): debug_evaluate at the window with none fills the console's field with the expression at the caret" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    _ = try r.stopAt(1, 1);
    // "const x = 1;": the caret after x.
    try r.h.view.editor.run(Buffer.local, .{ .select = .{ .tail = 7, .head = 7 } });
    _ = try r.run(Buffer.local, "debug_evaluate", "{}");
    try std.testing.expectEqualStrings("x", (try debugging.of(&r.h.view)).field.items);
}

test "debugging (#327): a debugger's runInTerminal runs its program in a terminal tab, the text keeping the keys; the adapter told its process" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    r.h.view.terminals.gpa = std.testing.allocator;
    r.h.view.terminals.io = std.testing.io;
    try r.started();
    try r.fake.send("{\"seq\":30,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{\"title\":\"Debuggee\",\"cwd\":\"/tmp\",\"args\":[\"/bin/sh\",\"-c\",\"echo hi; sleep 5\"]}}");
    var pid: ?i64 = null;
    var rounds: usize = 0;
    while (pid == null and rounds < 200) : (rounds += 1) {
        r.fake.flush();
        try r.h.frame();
        for (try r.fake.received()) |m| if (m.object.get("command")) |c| if (std.mem.eql(u8, c.string, "runInTerminal")) {
            try std.testing.expect(m.object.get("success").?.bool);
            pid = m.object.get("body").?.object.get("processId").?.integer;
        };
    }
    try std.testing.expectEqual(@as(i64, r.h.view.terminals.list.items[0].pty.pid), pid.?);
    try std.testing.expect(r.h.view.terminals.shown);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "runs sh in a terminal") != null);
}

test "debugging (#327 review): a program asked for whose request is gone (the session ended, Stop, a folder switch) runs nothing when the dock next opens" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    r.h.view.terminals.gpa = std.testing.allocator;
    r.h.view.terminals.io = std.testing.io;
    try r.started();
    // Left from a request the session no longer waits on.
    try r.h.view.terminals.openRun(99, .{ .name = "old", .path = "/bin/sh", .args = &.{ "-c", "sleep 5" }, .cwd = "/tmp" });
    var i: usize = 0;
    while (i < 5) : (i += 1) try r.h.frame();
    try std.testing.expectEqual(@as(usize, 0), r.h.view.terminals.list.items.len);
}

test "debugging (#484 review): Step Over chosen in the palette with nothing debugged says why in the window" {
    var h: harness.Harness = undefined;
    try h.init("x\n");
    defer h.deinit();
    h.key(.p, .{ .ctrl = true, .shift = true });
    try h.frame();
    h.w.inject(.{ .text = .init("Step Over") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqualStrings("Nothing is being debugged", h.view.notice.text());
}

test "debugging (#484 review): paused on a breakpoint's line with an error there: the marker says all three" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "const x = 1;\nconst y = 2;\n" });
    try r.h.view.document.?.reload();
    try r.h.frame();
    _ = try r.h.view.breakpoints.toggle(r.h.view.document.?.target, 1, null);
    try r.started();
    _ = try r.stopAt(2, 1);
    try r.h.view.editor.run(7, .{ .decorate = .{ .source = "test", .items = &.{.{ .from = 13, .to = 14, .tone = .@"error", .message = "bad" }} } });
    try r.h.frame();
    try r.h.frame();
    var found = false;
    for (r.h.ui.semantics) |n| if (n.role == .button and std.mem.startsWith(u8, n.label, "Paused on line 2: breakpoint; ")) {
        found = std.mem.indexOf(u8, n.label, "Error: bad") != null;
    };
    try std.testing.expect(found);
}

test "debugging (#484 review): Edit Breakpoint open while an agent adds a line above: Save edits that breakpoint where it moved" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "a\nb\nc\n" });
    try r.h.view.document.?.reload();
    try r.h.frame();
    const path = r.h.view.document.?.target;
    try r.h.view.editor.run(Buffer.local, .{ .select = .{ .tail = 2, .head = 2 } });
    _ = try @import("../breakpoints.zig").toggle(&r.h.view, path, 1);
    _ = try r.run(Buffer.local, "edit_breakpoint_here", "{}");
    try r.h.frame();
    const d = try debugging.of(&r.h.view);
    try std.testing.expect(d.edit.exists);
    try r.h.view.editor.run(7, .{ .select = .{ .tail = 0, .head = 0 } });
    try r.h.view.editor.run(7, .{ .insert = .{ .text = "new\n" } });
    try d.edit.condition.appendSlice(std.testing.allocator, "x > 1");
    r.h.key(.enter, .{});
    try r.h.frame();
    try std.testing.expectEqual(1, r.h.view.breakpoints.count());
    try std.testing.expectEqualStrings("x > 1", r.h.view.breakpoints.at(path, 2).?.condition);
}

test "debugging (#484 review): two Deletes in one frame on a breakpoint's row take it out once, adding none back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    const path = r.h.view.document.?.target;
    _ = try r.h.view.breakpoints.edit(path, 0, .{ .condition = "x > 1" }, null);
    r.h.key(.d, .{ .ctrl = true, .shift = true });
    try r.h.frame();
    try r.h.frame();
    const d = try debugging.of(&r.h.view);
    const all = try @import("../run_debug.zig").rows(&r.h.view, r.arena.allocator(), &d.view);
    for (all, 0..) |row, i| if (row == .breakpoint) {
        d.view.selected = i;
    };
    try r.h.frame();
    r.h.key(.delete, .{});
    r.h.key(.delete, .{});
    try r.h.frame();
    try std.testing.expectEqual(0, r.h.view.breakpoints.count());
}

test "debugging (#484 review): what the old folder's session says while it ends stays out of the new folder's console" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    const d = try debugging.of(&r.h.view);
    try r.p.tmp.dir.createDirPath(std.testing.io, "other");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try r.h.view.setProject(null, try std.fmt.bufPrint(&buf, "{s}/other", .{r.h.view.project.root}));
    try r.fake.send("{\"seq\":9,\"type\":\"event\",\"event\":\"output\",\"body\":{\"category\":\"stdout\",\"output\":\"old words\\n\"}}");
    _ = try r.serve(&.{});
    const got = try d.console.read(std.testing.allocator, Session.console_channel);
    defer if (got) |g| std.testing.allocator.free(g.text);
    if (got) |g| try std.testing.expect(std.mem.indexOf(u8, g.text, "old words") == null);
}

test "debugging (#506): the Paused notice sits above the bottom dock: a click on the Debug Console field's right part focuses it; with the panel on the right, left of it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.h.w.resize(900, 700, 1);
    try r.h.frame();
    try r.started();
    _ = try r.stopAt(1, 1);
    r.h.key(.y, .{ .ctrl = true, .shift = true });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Paused") != null and r.h.view.notice.revealed);
    try textClick(&r); // the keys back to the text
    const eb = says(&r, .text_input, "Debug console expression").?.bounds;
    r.h.click(.{ .x = eb.x + eb.w - 20, .y = eb.y + eb.h / 2 });
    try r.h.frame();
    try std.testing.expect(says(&r, .text_input, "Debug console expression").?.state.focused);
    // The panel on the right: the card left of it, the field's right
    // end reachable again.
    _ = try r.run(Buffer.local, "move_panel", "{\"position\":\"right\"}");
    try r.h.frame();
    try r.h.frame();
    try r.h.frame();
    try textClick(&r);
    const rb = says(&r, .text_input, "Debug console expression").?.bounds;
    r.h.click(.{ .x = rb.x + rb.w - 20, .y = rb.y + rb.h / 2 });
    try r.h.frame();
    try std.testing.expect(says(&r, .text_input, "Debug console expression").?.state.focused);
}

fn textClick(r: *Rig) !void {
    const doc = r.h.view.geometry;
    r.h.click(.{ .x = @floatCast(doc.text_x + 30), .y = @floatCast(doc.line0_y + 5) });
    try r.h.frame();
    try r.h.frame();
    try std.testing.expect(!says(r, .text_input, "Debug console expression").?.state.focused);
}
