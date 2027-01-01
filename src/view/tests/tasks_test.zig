// SPDX-License-Identifier: MIT

//! Tasks (#574): a folder's .swala/tasks.json and its detected tasks
//! offered, run in real terminals by frames; a task's problems read from
//! its output into an open file's decorations; Run Build Task, Rerun
//! Last Task, Terminate Task; lenses on a Makefile and a package.json;
//! an untrusted folder and agents refused.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const tasks_view = @import("../tasks.zig");
const runnables = @import("../runnables.zig");

const agent: Buffer.Author = 9;

/// #686: Linux's `/bin/sh` and Windows' cmd.exe.
const here = builtin.os.tag == .linux or builtin.os.tag == .windows;
const win = builtin.os.tag == .windows;

const tasks_json = if (win)
    \\{ "version": "2.0.0", "tasks": [
    \\  { "label": "check", "type": "shell", "command": "echo main.zig:2: bad thing& exit /b 1",
    \\    "problemMatcher": "^(?<file>[^:]+):(?<line>\\d+): (?<message>.*)$" },
    \\  { "label": "build", "type": "shell", "command": "echo built", "group": { "kind": "build", "isDefault": true } },
    \\  { "label": "wait", "type": "process", "command": "ping", "args": ["-n", "31", "127.0.0.1"] }
    \\] }
else
    \\{ "version": "2.0.0", "tasks": [
    \\  { "label": "check", "type": "shell", "command": "printf 'main.zig:2: bad thing\\n'; exit 1",
    \\    "problemMatcher": "^(?<file>[^:]+):(?<line>\\d+): (?<message>.*)$" },
    \\  { "label": "build", "type": "shell", "command": "echo built", "group": { "kind": "build", "isDefault": true } },
    \\  { "label": "wait", "type": "process", "command": "sleep", "args": ["30"] }
    \\] }
;

const Rig = struct {
    h: Harness,
    p: ProjectFixture,
    arena: std.heap.ArenaAllocator,
    root: [std.fs.max_path_bytes]u8,

    fn init(r: *Rig, trusted: bool) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null;
        r.h.view.project.root = r.root[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, r.h.view.project.root, &r.root)];
        r.arena = .init(std.testing.allocator);
        const d = r.p.tmp.dir;
        try d.createDirPath(std.testing.io, ".swala");
        try d.writeFile(std.testing.io, .{ .sub_path = ".swala/tasks.json", .data = tasks_json });
        try d.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = "const a = 1;\nconst b = 2;\n" });
        try d.writeFile(std.testing.io, .{ .sub_path = "Makefile", .data = "all: x\n\techo all\nclean:\n\trm -f x\n" });
        try d.writeFile(std.testing.io, .{ .sub_path = "package.json", .data = "{ \"scripts\": { \"lint\": \"eslint .\" } }\n" });
        r.h.view.terminals.gpa = std.testing.allocator;
        r.h.view.terminals.io = std.testing.io;
        try r.h.w.resize(900, 700, 1);
        if (trusted) try r.h.view.trust.set(std.testing.allocator, r.h.view.project.root, true);
    }

    fn deinit(r: *Rig) void {
        r.h.view.show(&r.h.editor, null, null) catch {};
        r.arena.deinit();
        r.p.deinit();
        r.h.deinit();
    }

    fn path(r: *Rig, name: []const u8) ![]const u8 {
        return std.fs.path.join(r.arena.allocator(), &.{ r.h.view.project.root, name });
    }

    fn open(r: *Rig, name: []const u8) !void {
        try std.testing.expect(try r.h.view.openFile(try r.path(name)));
        try r.h.frame();
        try r.h.frame();
    }

    fn run(r: *Rig, author: Buffer.Author, name: []const u8, args: []const u8) !?[]const u8 {
        const a = r.arena.allocator();
        return commands.run(&r.h.view, a, author, name, try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}));
    }

    fn last(r: *Rig) ?*tasks_view.Last {
        const s = r.h.view.runs orelse return null;
        return if (s.task) |*l| l else null;
    }

    /// Frames until the task run has its tab (and, with a pattern, has
    /// ended and been read).
    fn settle(r: *Rig, ended: bool) !void {
        for (0..600) |_| {
            try r.h.frame();
            if (r.last()) |l| if (if (ended) l.done else l.term != null) return;
            std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        }
        return error.TestTimedOut;
    }

    fn problems(r: *Rig) []const @import("../../decorations.zig").Item {
        for (r.h.view.editor.decorations.sets.items) |s| if (std.mem.eql(u8, s.source, tasks_view.problems_source)) return s.items;
        return &.{};
    }
};

test "tasks (#574): Run Task offers tasks.json's tasks, then package.json's scripts and the Makefile's targets" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    const list = try tasks_view.offered(&r.h.view, r.arena.allocator());
    var labels: std.ArrayList(u8) = .empty;
    for (list) |t| try labels.print(r.arena.allocator(), "{s};", .{t.label});
    try std.testing.expectEqualStrings("check;build;wait;npm: lint;make: all;make: clean;", labels.items);
    _ = try r.run(Buffer.local, "run_task", "{}");
    try std.testing.expect(r.h.view.palette_open);
    try std.testing.expectEqual(.tasks, r.h.view.palette_mode);
}

test "tasks (#574): a task's problems from its output land on the open file's line as decorations, said; Rerun Last Task runs it again" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.open("main.zig");
    const list = try tasks_view.offered(&r.h.view, r.arena.allocator());
    try tasks_view.runTask(&r.h.view, list[0], null);
    try std.testing.expect(r.h.view.terminals.want_run.?.capture != null);
    try r.settle(true);
    const got = r.problems();
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqual(std.mem.indexOf(u8, "const a = 1;\nconst b = 2;\n", "const b").?, got[0].start);
    try std.testing.expectEqualStrings("bad thing", got[0].message);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "1 problem") != null);
    const token = r.last().?.token;
    _ = try r.run(Buffer.local, "rerun_last_task", "{}");
    try std.testing.expect(r.last().?.token != token);
    try std.testing.expectEqualStrings("check", r.last().?.task.label);
    try r.settle(true);
}

test "tasks (#574): Run Build Task runs the default build task; Terminate Task kills a running one" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    _ = try r.run(Buffer.local, "run_build_task", "{}");
    try std.testing.expectEqualStrings("build", r.last().?.task.label);
    try r.settle(false);
    const list = try tasks_view.offered(&r.h.view, r.arena.allocator());
    try tasks_view.runTask(&r.h.view, list[2], null);
    try r.settle(false);
    const n = r.last().?.term.?;
    _ = try r.run(Buffer.local, "terminate_task", "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "terminated") != null);
    for (0..600) |_| {
        try r.h.frame();
        if (r.h.view.terminals.byNumber(n).?.ended) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(r.h.view.terminals.byNumber(n).?.ended);
}

test "tasks (#574): a Makefile shown has Run above each target, a package.json Run script; pressed, it runs in the file's folder; agents can't press them" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.open("Makefile");
    const ls = r.h.view.editor.lenses.of(tasks_view.source);
    try std.testing.expectEqual(2, ls.len);
    try std.testing.expectEqualStrings("Run", ls[0].title);
    try std.testing.expectEqual(std.mem.indexOf(u8, "all: x\n\techo all\nclean:\n\trm -f x\n", "clean").?, ls[1].at);
    try std.testing.expect(std.mem.indexOf(u8, (try r.run(agent, "run_code_lens", "{\"line\": 1, \"index\": 0}")).?, "only you can run them") != null);
    try std.testing.expectEqual(null, r.last());
    try std.testing.expectEqual(null, try tasks_view.press(&r.h.view, ls[1]));
    // make isn't on Windows' PATH here: said, nothing run.
    if (win and r.last() == null) {
        try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "make isn't installed") != null);
    } else {
        try std.testing.expectEqualStrings("make: clean", r.last().?.task.label);
        try std.testing.expectEqualStrings(r.h.view.project.root, r.last().?.cwd);
    }
    try r.open("package.json");
    const pl = r.h.view.editor.lenses.of(tasks_view.source);
    try std.testing.expectEqual(1, pl.len);
    try std.testing.expectEqualStrings("Run script", pl[0].title);
}

test "tasks (#574): an untrusted folder runs no task, said; agents can't run tasks" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    _ = try r.run(Buffer.local, "run_build_task", "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Trust") != null);
    try std.testing.expectEqual(null, r.last());
    for ([_][]const u8{ "run_task", "run_build_task", "rerun_last_task", "terminate_task" }) |name|
        try std.testing.expectError(error.NotAllowed, r.run(agent, name, "{}"));
}

test "tasks (#574 review, #686): a shell task's ${file} reaches the shell quoted: a file named $(…), or a&b on Windows, runs nothing" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    const name = if (win) "a b&mkdir pwned&(x) %PATH% ^ !.txt" else "a;$(touch pwned).txt";
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "x\n" });
    try r.open(name);
    try tasks_view.runTask(&r.h.view, .{ .label = "echo", .command = "echo ${file}" }, null);
    try r.settle(false);
    const n = r.last().?.term.?;
    for (0..600) |_| {
        try r.h.frame();
        if (r.h.view.terminals.byNumber(n).?.ended) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(r.h.view.terminals.byNumber(n).?.ended);
    try std.testing.expectError(error.FileNotFound, r.p.tmp.dir.statFile(std.testing.io, "pwned", .{}));
}

test "tasks (#574 review): a task naming the shown file needs that file's folder trusted too" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(std.testing.io, .{ .sub_path = "x.sh", .data = "echo hi\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try other.dir.realPathFile(std.testing.io, ".", &buf)];
    try std.testing.expect(try r.h.view.openFile(try std.fs.path.join(r.arena.allocator(), &.{ dir, "x.sh" })));
    try r.h.frame();
    // Every file variable, wherever it is: command, args, cwd, env.
    const variants = [_]@import("../../tasks.zig").Task{
        .{ .label = "a", .kind = .process, .command = if (win) "cmd" else "sh", .args = &.{"${file}"} },
        .{ .label = "b", .command = (if (win) "type" else "cat") ++ " ${relativeFile}" },
        .{ .label = "c", .command = if (win) "dir" else "ls", .cwd = "${fileDirname}" },
        .{ .label = "d", .command = if (win) "set" else "env", .env = &.{.{ .name = "F", .value = "${fileBasename}" }} },
    };
    for (variants) |t| {
        r.h.view.notice.len = 0;
        try tasks_view.runTask(&r.h.view, t, null);
        try std.testing.expectEqual(null, r.last());
        try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Trust the file's folder") != null);
    }
}

test "tasks (#574 review): a task given a folder (a lens's, Rerun Last Task's) runs only while that folder is trusted" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try other.dir.realPathFile(std.testing.io, ".", &buf)];
    const list = try tasks_view.offered(&r.h.view, r.arena.allocator());
    try tasks_view.runTask(&r.h.view, list[0], dir);
    try std.testing.expect(r.h.view.terminals.want_run == null);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "Trust the task's folder") != null);
    try r.h.view.trust.set(std.testing.allocator, dir, true);
    try tasks_view.runTask(&r.h.view, list[0], dir);
    try std.testing.expect(r.h.view.terminals.want_run != null);
    try r.settle(true);
}

test "tasks (#686): on Windows a shell task runs through System32's cmd.exe, its args quoted references; a process task's batch file refused; npm scripts shell tasks" {
    if (!win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try tasks_view.runTask(&r.h.view, .{ .label = "e", .command = "echo", .args = &.{ "a&b", "c d" } }, null);
    const w = r.h.view.terminals.want_run.?;
    try std.testing.expect(std.ascii.endsWithIgnoreCase(w.profile.path, "\\System32\\cmd.exe"));
    try std.testing.expectEqualStrings("/s", w.profile.args[2]);
    try std.testing.expectEqualStrings("echo \"%SWALA_VAR_0%\" \"%SWALA_VAR_1%\"", w.profile.args[4]);
    r.h.view.terminals.keepRun(.runner, null);
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.bat", .data = "@echo x\r\n" });
    const bat = try r.path("b.bat");
    try tasks_view.runTask(&r.h.view, .{ .label = "b", .kind = .process, .command = bat }, null);
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "is a batch file") != null);
    const list = try tasks_view.offered(&r.h.view, r.arena.allocator());
    for (list) |t| if (std.mem.eql(u8, t.label, "npm: lint")) {
        try std.testing.expectEqual(.shell, t.kind);
        try std.testing.expectEqualStrings("npm run", t.command);
    };
}

test "tasks (#684 review): running out of memory while a shell task's command is put together frees its arena once" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    const t: @import("../../tasks.zig").Task = .{ .label = "echo", .kind = .shell, .command = "echo", .args = &.{ "a", "b", "c" } };
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = i });
        const was = r.h.view.editor.gpa;
        r.h.view.editor.gpa = failing.allocator();
        const got = tasks_view.runTask(&r.h.view, t, null);
        // Let go of while `failing` (its arena's allocator) lives.
        if (r.h.view.runs) |s| tasks_view.drop(&r.h.view, s);
        r.h.view.editor.gpa = was;
        got catch |e| try std.testing.expectEqual(error.OutOfMemory, e);
        if (!failing.has_induced_failure) break;
    }
}
