// SPDX-License-Identifier: MIT

//! Test runs (#573): Zig's tests (swala's own runnables query) with a
//! fixture plugin's `zig-test` runner whose commands print go-test-like
//! lines through `sh`; real terminals started by frames, their output
//! captured: per-test results by the runner's pattern, else the exit;
//! lens titles, failures as decorations until the text moves, Run All,
//! reruns, the status bar's words, agents refused.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const plugin = @import("../../plugin.zig");
const runnables = @import("../runnables.zig");
const test_runs = @import("../test_runs.zig");

const agent: Buffer.Author = 9;

const main_zig = "const std = @import(\"std\");\n\ntest \"adds\" {}\n\ntest \"subs\" {}\n";

/// Prints `--- <status>: <test>` for its arguments' pairs, and exits as
/// the last word says.
/// #686: through cmd.exe on Windows, its output from the pseudo-console.
const here = builtin.os.tag == .linux or builtin.os.tag == .windows;
const win = builtin.os.tag == .windows;
const pass_adds: []const []const u8 = if (win) &.{ "cmd", "/d", "/c", "echo --- PASS: ${test}" } else &.{ "sh", "-c", "echo \"--- PASS: $0\"", "${test}" };
const fail_one: []const []const u8 = if (win) &.{ "cmd", "/d", "/c", "echo --- FAIL: ${test}& exit /b 1" } else &.{ "sh", "-c", "echo \"--- FAIL: $0\"; exit 1", "${test}" };
const all_mixed: []const []const u8 = if (win) &.{ "cmd", "/d", "/c", "echo --- PASS: adds& echo --- FAIL: subs& exit /b 1" } else &.{ "sh", "-c", "echo '--- PASS: adds'; echo '--- FAIL: subs'; exit 1" };

const Rig = struct {
    h: Harness,
    p: ProjectFixture,
    arena: std.heap.ArenaAllocator,
    runner: plugin.Runner,
    plug: plugin.Plugin,
    enabled: [1]*const plugin.Plugin,
    root: [std.fs.max_path_bytes]u8,

    fn init(r: *Rig, command: []const []const u8, all: ?[]const []const u8, pattern: ?[]const u8) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null;
        r.h.view.project.root = r.root[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, r.h.view.project.root, &r.root)];
        r.arena = .init(std.testing.allocator);
        try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = main_zig });
        r.runner = .{ .tag = "zig-test", .title = "Zig", .languages = &.{"zig"}, .command = command, .all = all, .result_pattern = pattern };
        r.plug = .{ .id = "zig", .name = "Zig", .version = "1", .path = "/p/zig", .source = .user, .runners = (&r.runner)[0..1] };
        r.enabled = .{&r.plug};
        r.p.config.enabled = &r.enabled;
        r.p.files.?.parsing = .{};
        r.h.view.terminals.gpa = std.testing.allocator;
        r.h.view.terminals.io = std.testing.io;
        try r.h.w.resize(900, 700, 1);
        try r.h.view.trust.set(std.testing.allocator, r.h.view.project.root, true);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expect(try r.h.view.openFile(try std.fmt.bufPrint(&buf, "{s}" ++ std.fs.path.sep_str ++ "main.zig", .{r.h.view.project.root})));
        for (0..200) |_| {
            try r.h.frame();
            if (r.h.view.editor.lenses.of(runnables.source).len > 0) break;
            std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        }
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

    /// Frames until the last test run has ended and its lenses are made.
    fn finish(r: *Rig) !void {
        for (0..600) |_| {
            try r.h.frame();
            if (r.h.view.runs) |s| if (s.last_test) |l| if (l.done) {
                try r.h.frame();
                return;
            };
            std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        }
        return error.TestTimedOut;
    }

    fn titles(r: *Rig, buf: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (r.h.view.editor.lenses.of(runnables.source)) |l| try w.print("{s};", .{l.title});
        return w.buffered();
    }

    fn failures(r: *Rig) []const @import("../../decorations.zig").Item {
        for (r.h.view.editor.decorations.sets.items) |s| if (std.mem.eql(u8, s.source, test_runs.source)) return s.items;
        return &.{};
    }
};

test "test runs (#573): a test's lenses are Run Test and Debug Test, Run All on the file's first when its runner has one; a passing run marks it passed, said and on the status bar" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(pass_adds, all_mixed, null);
    defer r.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Run All;Run Test;Run Test;", try r.titles(&buf));
    try runnables.run(&r.h.view, "zig-test", "adds", false);
    try std.testing.expectEqualStrings("Tests running…", test_runs.summary(&r.h.view, &buf).?);
    try r.finish();
    try std.testing.expectEqualStrings("Run All;Run Test (passed);Run Test;", try r.titles(&buf));
    try std.testing.expectEqualStrings("Tests: 1 passed", test_runs.summary(&r.h.view, &buf).?);
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "1 passed") != null);
    try std.testing.expectEqual(0, r.failures().len);
    // The capture let go of, the tab kept.
    try std.testing.expectEqual(0, r.h.view.terminals.captures.items.len);
    try std.testing.expectEqual(1, r.h.view.terminals.list.items.len);
}

test "test runs (#573): a failing test marked failed with an error decoration at its line, until the text moves; Rerun Failed Tests runs it again" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(fail_one, null, null);
    defer r.deinit();
    try runnables.run(&r.h.view, "zig-test", "subs", false);
    try r.finish();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Run Test;Run Test (failed);", try r.titles(&buf));
    const f = r.failures();
    try std.testing.expectEqual(1, f.len);
    try std.testing.expectEqual(std.mem.indexOf(u8, main_zig, "test \"subs\"").?, f[0].start);
    try std.testing.expectEqual(.@"error", f[0].tone);
    try std.testing.expectEqualStrings("Tests: 0 passed, 1 failed", test_runs.summary(&r.h.view, &buf).?);
    _ = try r.run(Buffer.local, "rerun_failed_tests");
    try std.testing.expectEqualStrings("subs", r.h.view.runs.?.last_test.?.symbol);
    try r.finish();
    // An edit: the results no longer stand for the text.
    try r.h.view.runLocal(.{ .insert = .{ .text = "// x\n" } });
    for (0..200) |_| {
        try r.h.frame();
        if (r.failures().len == 0) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(0, r.failures().len);
    try std.testing.expectEqualStrings("Run Test;Run Test;", try r.titles(&buf));
}

test "test runs (#573): Run All with a result pattern: each test's own result, the counts on Run All; Rerun Failed Tests the one failed" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(pass_adds, all_mixed, "^--- (?<status>\\w+): (?<test>\\S+)");
    defer r.deinit();
    try runnables.run(&r.h.view, "zig-test", "", false);
    try std.testing.expect(r.h.view.terminals.want_run.?.capture != null);
    try r.finish();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Run All (1 passed, 1 failed);Run Test (passed);Run Test (failed);", try r.titles(&buf));
    try std.testing.expectEqual(1, r.failures().len);
    _ = try r.run(Buffer.local, "rerun_failed_tests");
    try std.testing.expectEqualStrings("subs", r.h.view.runs.?.last_test.?.symbol);
    try r.finish();
    _ = try r.run(Buffer.local, "rerun_last_test");
    try std.testing.expectEqualStrings("subs", r.h.view.runs.?.last_test.?.symbol);
    try r.finish();
}

test "test runs (#573): agents can't rerun tests; with none run yet, said" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(pass_adds, null, null);
    defer r.deinit();
    for ([_][]const u8{ "rerun_last_test", "rerun_failed_tests" }) |name|
        try std.testing.expectError(error.NotAllowed, r.run(agent, name));
    _ = try r.run(Buffer.local, "rerun_failed_tests");
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.notice.text(), "No tests run yet") != null);
}
