// SPDX-License-Identifier: MIT

//! Run File, Run Selection and Stop Running (#572): a Zig file run by
//! config's `runners` command through the shell into the terminal's slot
//! (read back, or started by frames where the test needs the terminal),
//! trust, saving first, one tab a file, the REPL started once, agents
//! refused, an untitled file through a copy.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const config = @import("../../config.zig");

const agent: Buffer.Author = 9;

/// #686: Linux's `/bin/sh` and Windows' cmd.exe.
const here = builtin.os.tag == .linux or builtin.os.tag == .windows;
const win = builtin.os.tag == .windows;

const Rig = struct {
    h: Harness,
    p: ProjectFixture,
    arena: std.heap.ArenaAllocator,
    runners: [1]config.LanguageRunner,
    root: [std.fs.max_path_bytes]u8,

    fn init(r: *Rig, run_cmd: []const u8, repl: []const u8) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null;
        r.h.view.project.root = r.root[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, r.h.view.project.root, &r.root)];
        r.arena = .init(std.testing.allocator);
        r.runners = .{.{ .language = "zig", .run = run_cmd, .repl = repl }};
        r.p.config.runners = &r.runners;
        r.h.view.terminals.gpa = std.testing.allocator;
        r.h.view.terminals.io = std.testing.io;
        // Room for the dock: terminals open in it.
        try r.h.w.resize(900, 700, 1);
        try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "const a = 1;\nconst b = 2;\n" });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expect(try r.h.view.openFile(try std.fmt.bufPrint(&buf, "{s}" ++ std.fs.path.sep_str ++ "main.zig", .{r.h.view.project.root})));
        try r.h.frame();
    }

    fn deinit(r: *Rig) void {
        r.h.view.show(&r.h.editor, null, null) catch {};
        r.arena.deinit();
        r.p.deinit();
        r.h.deinit();
    }

    fn run(r: *Rig, author: Buffer.Author, name: []const u8) !?[]const u8 {
        const a = r.arena.allocator();
        return commands.run(&r.h.view, a, author, name, try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{}));
    }

    fn trust(r: *Rig) !void {
        try r.h.view.trust.set(std.testing.allocator, r.h.view.project.root, true);
    }

    fn said(r: *Rig, words: []const u8) bool {
        return std.mem.indexOf(u8, r.h.view.notice.text(), words) != null;
    }

    /// Frames until `n` terminals are open and the last run is known.
    fn settle(r: *Rig, n: usize) !void {
        for (0..400) |_| {
            try r.h.frame();
            const s = r.h.view.runs orelse continue;
            if (r.h.view.terminals.list.items.len == n and s.pending == null) return;
            std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        }
        return error.TestTimedOut;
    }
};

test "run file (#572): untrusted, said and nothing run; trusted, the language's command filled (quoted) through /bin/sh in the folder, saved first; run.save_first off leaves it unsaved" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(if (win) "echo ran ${fileBasename} ${file}" else "sh -c 'echo ran' ${fileBasename} ${file}", "");
    defer r.deinit();
    _ = try r.run(Buffer.local, "run_file");
    try std.testing.expect(r.said("Trust this folder"));
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    try r.trust();
    try r.h.view.runLocal(.{ .insert = .{ .text = "x" } });
    try std.testing.expect(r.h.view.document.?.modified());
    _ = try r.run(Buffer.local, "run_file");
    try std.testing.expect(!r.h.view.document.?.modified());
    const w = r.h.view.terminals.want_run.?;
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    // The values through the environment (#574 review), never the text.
    if (win) {
        // System32's cmd.exe, no AutoRun, no delayed expansion (#686).
        try std.testing.expect(std.ascii.endsWithIgnoreCase(w.profile.path, "\\System32\\cmd.exe"));
        try std.testing.expectEqual(5, w.profile.args.len);
        for ([_][]const u8{ "/d", "/v:off", "/s", "/c" }, w.profile.args[0..4]) |x, y| try std.testing.expectEqualStrings(x, y);
        try std.testing.expectEqualStrings("echo ran \"%SWALA_VAR_0%\" \"%SWALA_VAR_1%\"", w.profile.args[4]);
    } else {
        try std.testing.expectEqualStrings("/bin/sh", w.profile.path);
        try std.testing.expectEqualStrings("-c", w.profile.args[0]);
        try std.testing.expectEqualStrings("sh -c 'echo ran' \"${SWALA_VAR_0}\" \"${SWALA_VAR_1}\"", w.profile.args[1]);
    }
    try std.testing.expectEqualStrings("main.zig", w.profile.env[0].value.?);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s}" ++ std.fs.path.sep_str ++ "main.zig", .{r.h.view.project.root}), w.profile.env[1].value.?);
    try std.testing.expectEqualStrings(r.h.view.project.root, w.profile.cwd.?);
    try std.testing.expectEqualStrings("Run: main.zig", w.profile.name);
    r.h.view.terminals.keepRun(.runner, null);
    r.h.view.options.run_save_first = false;
    try r.h.view.runLocal(.{ .insert = .{ .text = "y" } });
    _ = try r.run(Buffer.local, "run_file");
    try std.testing.expect(r.h.view.document.?.modified());
    try std.testing.expect(r.h.view.terminals.want_run != null);
}

test "run file (#572): a quote in a path is kept inside the shell's word; a program not on PATH said; no runner, or one turned off, said with the key to set; agents refused" {
    if (!here) return error.SkipZigTest;
    const run_file = @import("../run_file.zig");
    const a = std.testing.allocator;
    const q = try run_file.quote(a, "it's");
    defer a.free(q);
    try std.testing.expectEqualStrings("'it'\\''s'", q);
    var r: Rig = undefined;
    try r.init("no-such-program-572 ${file}", "");
    defer r.deinit();
    try r.trust();
    _ = try r.run(Buffer.local, "run_file");
    try std.testing.expect(r.said("no-such-program-572 isn't installed"));
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    r.runners[0].run = "";
    _ = try r.run(Buffer.local, "run_file");
    try std.testing.expect(r.said("set runners.zig.run in config.json"));
    _ = try r.run(Buffer.local, "run_selection");
    try std.testing.expect(r.said("set runners.zig.repl"));
    r.p.config.runners = &.{};
    _ = try r.run(Buffer.local, "run_file");
    try std.testing.expect(r.said("Nothing runs zig files"));
    for ([_][]const u8{ "run_file", "run_selection", "stop_running" }) |name|
        try std.testing.expectError(error.NotAllowed, r.run(agent, name));
}

test "run file (#572): a second run closes the first's tab (one a file); Stop Running kills it, the tab kept" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(if (win) "ping -n 6 127.0.0.1" else "sleep 5", "");
    defer r.deinit();
    try r.trust();
    _ = try r.run(Buffer.local, "run_file");
    try r.settle(1);
    const first = r.h.view.terminals.list.items[0].number;
    try std.testing.expectEqual(first, r.h.view.runs.?.file_runs.items[0].term);
    _ = try r.run(Buffer.local, "run_file");
    try r.settle(1);
    const second = r.h.view.terminals.list.items[0].number;
    try std.testing.expect(second != first);
    try std.testing.expectEqual(second, r.h.view.runs.?.file_runs.items[0].term);
    _ = try r.run(Buffer.local, "stop_running");
    try std.testing.expect(r.said("Stopped"));
    for (0..400) |_| {
        try r.h.frame();
        if (r.h.view.terminals.list.items[0].ended) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(r.h.view.terminals.list.items[0].ended);
    try std.testing.expectEqual(1, r.h.view.terminals.list.items.len);
}

test "run selection (#572): the caret's line, then a selection, sent to one REPL started once for the language" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    // cmd.exe reads a line from the console twice (#686: each sent with
    // a CR, a console's Enter), else cat. By its path: the test's
    // terminal has no PATH.
    try r.init("", if (win) "C:\\Windows\\System32\\cmd.exe /d /v:on /q /c \"for /l %i in (1,1,2) do @(set /p l=& echo got:!l!)\"" else "cat");
    defer r.deinit();
    try r.trust();
    _ = try r.run(Buffer.local, "run_selection");
    try std.testing.expectEqualStrings(if (win) "const a = 1;\r" else "const a = 1;\n", r.h.view.runs.?.pending.?.text.items);
    try r.settle(1);
    try std.testing.expectEqual(1, r.h.view.runs.?.repls.items.len);
    const n = r.h.view.terminals.list.items[0].number;
    // The second line selected: the same terminal.
    try r.h.view.runLocal(.{ .select = .{ .tail = 13, .head = 25 } });
    _ = try r.run(Buffer.local, "run_selection");
    try std.testing.expectEqual(null, r.h.view.runs.?.pending);
    try std.testing.expectEqual(1, r.h.view.terminals.list.items.len);
    try std.testing.expectEqual(n, r.h.view.terminals.list.items[0].number);
    // cat echoes both back; cmd's loop says it got each.
    const t = r.h.view.terminals.list.items[0];
    var seen = false;
    for (0..1000) |i| {
        try r.h.frame();
        const text = try t.screen.plain(std.testing.allocator);
        defer std.testing.allocator.free(text);
        if (i == 999) std.debug.print("screen:\n{s}\n", .{text});
        const a_seen = if (win) "got:const a = 1;" else "const a = 1;";
        const b_seen = if (win) "got:const b = 2;" else "const b = 2;";
        if (std.mem.indexOf(u8, text, a_seen) != null and std.mem.indexOf(u8, text, b_seen) != null) {
            seen = true;
            break;
        }
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(seen);
}

test "run file (#572): an untitled file, its language from a modeline, runs through a copy named for its language in the runtime folder" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(if (win) "type ${file}" else "cat ${file}", "");
    defer r.deinit();
    try r.trust();
    var rt = std.testing.tmpDir(.{});
    defer rt.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rt_path = rb[0..try rt.dir.realPathFile(std.testing.io, ".", &rb)];
    const vars = [_]@import("../../env_probe.zig").Var{.{ .name = if (win) "LOCALAPPDATA" else "XDG_RUNTIME_DIR", .value = rt_path }};
    r.p.config.env = &vars;
    _ = try r.run(Buffer.local, "new_file");
    try r.h.frame();
    try r.h.view.runLocal(.{ .insert = .{ .text = "// vim: ft=zig\nconst c = 3;\n" } });
    _ = try r.run(Buffer.local, "run_file");
    const w = r.h.view.terminals.want_run orelse {
        std.debug.print("said: {s}\n", .{r.h.view.notice.text()});
        return error.TestNotRun;
    };
    try std.testing.expectEqualStrings(if (win) "type \"%SWALA_VAR_0%\"" else "cat \"${SWALA_VAR_0}\"", w.profile.args[w.profile.args.len - 1]);
    const path = w.profile.env[0].value.?;
    try std.testing.expect(std.mem.endsWith(u8, path, ".zig"));
    try std.testing.expect(std.mem.startsWith(u8, path, rt_path));
    const copy = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings("// vim: ft=zig\nconst c = 3;\n", copy);
}

test "run file (#689): an untitled file's copy is deleted when its tab closes; a copy a swala that's gone left is swept, a live one's kept" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(if (win) "type ${file}" else "cat ${file}", "");
    defer r.deinit();
    try r.trust();
    var rt = std.testing.tmpDir(.{ .iterate = true });
    defer rt.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rt_path = rb[0..try rt.dir.realPathFile(std.testing.io, ".", &rb)];
    const vars = [_]@import("../../env_probe.zig").Var{.{ .name = if (win) "LOCALAPPDATA" else "XDG_RUNTIME_DIR", .value = rt_path }};
    r.p.config.env = &vars;
    _ = try r.run(Buffer.local, "new_file");
    try r.h.frame();
    try r.h.view.runLocal(.{ .insert = .{ .text = "// vim: ft=zig\nconst c = 3;\n" } });
    _ = try r.run(Buffer.local, "run_file");
    const w = r.h.view.terminals.want_run orelse return error.TestNotRun;
    const path = try std.testing.allocator.dupe(u8, w.profile.env[0].value.?);
    defer std.testing.allocator.free(path);
    try std.Io.Dir.cwd().access(std.testing.io, path, .{});
    // Its name holds this swala's pid, so another's sweep leaves it.
    var pb: [32]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, std.fs.path.basename(path), try std.fmt.bufPrint(&pb, "untitled-{d}-", .{@import("../../syntax/crash.zig").ownPid()})) != null);
    // Closed without saving (Save Changes? answered Don't Save).
    const fs = r.h.view.files.?;
    try r.h.view.closeTabNow(fs.list.items[fs.list.items.len - 1]);
    try r.h.frame();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, path, .{}));

    // A startup's sweep: a gone pid's copy deleted; a live one's, one
    // not named as a copy, and a folder kept.
    try rt.dir.createDirPath(std.testing.io, "swala/run/untitled-9-9.d");
    const gone = "swala/run/untitled-2147483600-3.py";
    const live = try std.fmt.bufPrint(&pb, "swala/run/untitled-{d}-4.py", .{@import("../../syntax/crash.zig").ownPid()});
    try rt.dir.writeFile(std.testing.io, .{ .sub_path = gone, .data = "x" });
    try rt.dir.writeFile(std.testing.io, .{ .sub_path = live, .data = "x" });
    try rt.dir.writeFile(std.testing.io, .{ .sub_path = "swala/run/notes.txt", .data = "x" });
    // v0.11's names, with no pid (#698 review): an old one swept, one
    // written lately kept.
    try rt.dir.writeFile(std.testing.io, .{ .sub_path = "swala/run/untitled-3.py", .data = "x" });
    try rt.dir.writeFile(std.testing.io, .{ .sub_path = "swala/run/untitled-5.py", .data = "x" });
    {
        var f = try rt.dir.openFile(std.testing.io, "swala/run/untitled-3.py", .{ .mode = .read_write });
        defer f.close(std.testing.io);
        try f.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    }
    var map: std.process.Environ.Map = .init(std.testing.allocator);
    defer map.deinit();
    try map.put(vars[0].name, rt_path);
    @import("../run_file.zig").sweepCopies(std.testing.io, &map);
    try std.testing.expectError(error.FileNotFound, rt.dir.access(std.testing.io, gone, .{}));
    try rt.dir.access(std.testing.io, live, .{});
    try rt.dir.access(std.testing.io, "swala/run/notes.txt", .{});
    try rt.dir.access(std.testing.io, "swala/run/untitled-9-9.d", .{});
    try std.testing.expectError(error.FileNotFound, rt.dir.access(std.testing.io, "swala/run/untitled-3.py", .{}));
    try rt.dir.access(std.testing.io, "swala/run/untitled-5.py", .{});
}

test "run file (#698 review): an untitled file run again as another language leaves one copy, deleted with its tab" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(if (win) "type ${file}" else "cat ${file}", "");
    defer r.deinit();
    const two = [_]config.LanguageRunner{ r.runners[0], .{ .language = "markdown", .run = r.runners[0].run, .repl = "" } };
    r.p.config.runners = &two;
    try r.trust();
    var rt = std.testing.tmpDir(.{ .iterate = true });
    defer rt.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rt_path = rb[0..try rt.dir.realPathFile(std.testing.io, ".", &rb)];
    const vars = [_]@import("../../env_probe.zig").Var{.{ .name = if (win) "LOCALAPPDATA" else "XDG_RUNTIME_DIR", .value = rt_path }};
    r.p.config.env = &vars;
    _ = try r.run(Buffer.local, "new_file");
    try r.h.frame();
    try r.h.view.runLocal(.{ .insert = .{ .text = "// vim: ft=zig\nconst c = 3;\n" } });
    _ = try r.run(Buffer.local, "run_file");
    const first = try std.testing.allocator.dupe(u8, (r.h.view.terminals.want_run orelse return error.TestNotRun).profile.env[0].value.?);
    defer std.testing.allocator.free(first);
    try r.h.frame();
    // Its first line now names another language: another copy's name.
    try r.h.view.runLocal(.{ .select_all = .{} });
    try r.h.view.runLocal(.{ .insert = .{ .text = "<!-- vim: ft=markdown -->\n# Hi\n" } });
    _ = try r.run(Buffer.local, "run_file");
    const second = try std.testing.allocator.dupe(u8, (r.h.view.terminals.want_run orelse return error.TestNotRun).profile.env[0].value.?);
    defer std.testing.allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, first, .{}));
    try std.Io.Dir.cwd().access(std.testing.io, second, .{});
    const fs = r.h.view.files.?;
    try r.h.view.closeTabNow(fs.list.items[fs.list.items.len - 1]);
    try r.h.frame();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, second, .{}));
}

test "run file (#698 review): the startup sweep doesn't go through a `swala` that's a link" {
    if (!here) return error.SkipZigTest;
    var rt = std.testing.tmpDir(.{});
    defer rt.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rt_path = rb[0..try rt.dir.realPathFile(std.testing.io, ".", &rb)];
    try rt.dir.createDirPath(std.testing.io, "elsewhere/run");
    const gone = "elsewhere/run/untitled-2147483600-3.py";
    try rt.dir.writeFile(std.testing.io, .{ .sub_path = gone, .data = "x" });
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const target = try std.fmt.bufPrint(&tb, "{s}" ++ std.fs.path.sep_str ++ "elsewhere", .{rt_path});
    rt.dir.symLink(std.testing.io, target, "swala", .{ .is_directory = true }) catch return error.SkipZigTest;
    var map: std.process.Environ.Map = .init(std.testing.allocator);
    defer map.deinit();
    try map.put(if (win) "LOCALAPPDATA" else "XDG_RUNTIME_DIR", rt_path);
    @import("../run_file.zig").sweepCopies(std.testing.io, &map);
    try rt.dir.access(std.testing.io, gone, .{});
}
