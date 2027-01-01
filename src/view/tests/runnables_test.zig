// SPDX-License-Identifier: MIT

//! Run and Debug on entry points (#571): Zig's `main` (swala's own
//! runnables query) with a fixture plugin's `zig-main` runner, as lenses
//! above it; runs into the terminal's slot (not started: the slot read
//! back), trust, reruns with arguments, agents refused.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const plugin = @import("../../plugin.zig");
const runnables = @import("../runnables.zig");

const agent: Buffer.Author = 9;

/// #686: Linux and Windows; the runner's program `sh`, on Windows
/// `cmd`, one word more before the file's (`k`).
const here = builtin.os.tag == .linux or builtin.os.tag == .windows;
const win = builtin.os.tag == .windows;
const k: usize = if (win) 1 else 0;
const cwd_dir = if (win) "C:\\tmp" else "/tmp";

const main_zig = "const std = @import(\"std\");\n\npub fn main() void {}\n";

const Rig = struct {
    h: Harness,
    p: ProjectFixture,
    arena: std.heap.ArenaAllocator,
    runner: plugin.Runner,
    plug: plugin.Plugin,
    enabled: [1]*const plugin.Plugin,
    root: [std.fs.max_path_bytes]u8,

    fn init(r: *Rig, debug: bool) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null;
        r.h.view.project.root = r.root[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, r.h.view.project.root, &r.root)];
        r.arena = .init(std.testing.allocator);
        const a = r.arena.allocator();
        try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.zig", .data = main_zig });
        const template = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"fake-dap\",\"program\":\"${file}\"}", .{});
        r.runner = .{ .tag = "zig-main", .title = "Zig", .languages = &.{"zig"}, .command = if (win) &.{ "cmd", "/d", "/c", "echo ${symbol}", "${fileBasename}", "${args}" } else &.{ "sh", "-c", "echo ${symbol} \"$@\"", "${fileBasename}", "${args}" }, .debug = if (debug) template else null };
        r.plug = .{ .id = "zig", .name = "Zig", .version = "1", .path = "/p/zig", .source = .user, .runners = (&r.runner)[0..1] };
        r.enabled = .{&r.plug};
        r.p.config.enabled = &r.enabled;
        r.p.files.?.parsing = .{}; // trees, on their threads
        // Runs wait in the terminal's slot: the tests read it, no frame
        // starts them.
        r.h.view.terminals.gpa = std.testing.allocator;
        r.h.view.terminals.io = std.testing.io;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expect(try r.h.view.openFile(try std.fmt.bufPrint(&buf, "{s}" ++ std.fs.path.sep_str ++ "main.zig", .{r.h.view.project.root})));
        // The tree parsed on its thread: frames until the lenses come.
        for (0..200) |_| {
            try r.h.frame();
            if (r.h.view.editor.lenses.of(runnables.source).len > 0) break;
            std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        }
        // Lenses set in a frame are laid out (`geometry.lens_lines`) in
        // the next: one more, so the tests don't depend on how many the
        // parse took (#662: it failed under load).
        try r.h.frame();
    }

    fn deinit(r: *Rig) void {
        r.h.view.show(&r.h.editor, null, null) catch {};
        r.arena.deinit();
        r.p.deinit();
        r.h.deinit();
    }

    fn run(r: *Rig, author: Buffer.Author, name: []const u8, args: []const u8) !?[]const u8 {
        const a = r.arena.allocator();
        return commands.run(&r.h.view, a, author, name, try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}));
    }

    fn trust(r: *Rig) !void {
        try r.h.view.trust.set(std.testing.allocator, r.h.view.project.root, true);
    }

    /// The caret on main's line.
    fn onMain(r: *Rig) !void {
        const at = std.mem.indexOf(u8, main_zig, "pub fn").?;
        try r.h.view.runLocal(.{ .select = .{ .tail = at, .head = at } });
    }

    fn said(r: *Rig, words: []const u8) bool {
        return std.mem.indexOf(u8, r.h.view.notice.text(), words) != null;
    }
};

test "runnables (#571): Zig's main shows Run and Debug above it as lenses of source run, the line moved down; no Debug without the runner's template; none with no runner" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    const ls = r.h.view.editor.lenses.of(runnables.source);
    try std.testing.expectEqual(2, ls.len);
    try std.testing.expectEqualStrings("Run", ls[0].title);
    try std.testing.expectEqualStrings("Debug", ls[1].title);
    try std.testing.expectEqual(std.mem.indexOf(u8, main_zig, "pub fn").?, ls[0].at);
    try std.testing.expectEqualSlices(u32, &.{2}, r.h.view.geometry.lens_lines);
    _ = harness.nodeOf(&r.h.ui, .group, "Code lenses, line 3") orelse return error.TestExpectedGroup;
    // The runner gone: the lenses with it.
    r.p.config.enabled = &.{};
    try r.h.frame();
    try std.testing.expectEqual(0, r.h.view.editor.lenses.of(runnables.source).len);
}

test "runnables (#571): untrusted, Run says why and starts nothing; trusted, the runner's command filled into the terminal's slot, the folder its working one" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try std.testing.expectEqual(1, r.h.view.editor.lenses.of(runnables.source).len);
    try r.onMain();
    _ = try r.run(Buffer.local, "run_without_debugging", "{}");
    try std.testing.expect(r.said("Trust this folder"));
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    try r.trust();
    _ = try r.run(Buffer.local, "run_without_debugging", "{}");
    const w = r.h.view.terminals.want_run.?;
    try std.testing.expectEqual(.runner, w.owner);
    try std.testing.expect(std.fs.path.isAbsolute(w.profile.path));
    try std.testing.expect(std.ascii.eqlIgnoreCase(if (win) "cmd.exe" else "sh", std.fs.path.basename(w.profile.path)));
    try std.testing.expectEqual(3 + k, w.profile.args.len);
    try std.testing.expectEqualStrings(if (win) "echo main" else "echo main \"$@\"", w.profile.args[1 + k]);
    try std.testing.expectEqualStrings("main.zig", w.profile.args[2 + k]);
    try std.testing.expectEqualStrings(r.h.view.project.root, w.profile.cwd.?);
    try std.testing.expectEqualStrings("Run main (main.zig)", w.profile.name);
    try std.testing.expectEqual(1, r.h.view.runs.?.recent.list.items.len);
}

test "runnables (#571): the configuration's arguments, environment and folder kept; a second Run and Run Last pass them; bad words said, nothing kept" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.trust();
    _ = try r.run(Buffer.local, "run_last", "{}");
    try std.testing.expect(r.said("Nothing run yet"));
    try r.onMain();
    _ = try r.run(Buffer.local, "edit_run_configuration", "{}");
    try std.testing.expect(r.h.view.runs.?.open);
    try runnables.applyForTest(&r.h.view, "a 'b", "", cwd_dir);
    try std.testing.expect(r.h.view.runs.?.open); // still open, said
    try std.testing.expect(std.mem.indexOf(u8, r.h.view.runs.?.why, "quote") != null);
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    try runnables.applyForTest(&r.h.view, "a 'b c'", "X=1", cwd_dir);
    try std.testing.expect(!r.h.view.runs.?.open);
    for ([_][]const u8{ "run_without_debugging", "run_last" }) |name| {
        r.h.view.terminals.keepRun(.runner, null);
        _ = try r.run(Buffer.local, name, "{}");
        const w = r.h.view.terminals.want_run.?;
        try std.testing.expectEqual(5 + k, w.profile.args.len);
        try std.testing.expectEqualStrings("a", w.profile.args[3 + k]);
        try std.testing.expectEqualStrings("b c", w.profile.args[4 + k]);
        try std.testing.expectEqualStrings("X", w.profile.env[0].name);
        try std.testing.expectEqualStrings(cwd_dir, w.profile.cwd.?);
    }
    try std.testing.expectEqual(1, r.h.view.runs.?.recent.list.items.len);
}

test "runnables (#571): agents can't run entry points: the run commands refused, a Run lens through run_code_lens too" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.trust();
    for ([_][]const u8{ "run_without_debugging", "run_last", "edit_run_configuration" }) |name|
        try std.testing.expectError(error.NotAllowed, r.run(agent, name, "{}"));
    const why = (try r.run(agent, "run_code_lens", "{\"line\":3,\"index\":0}")).?;
    try std.testing.expect(std.mem.indexOf(u8, why, "only you") != null);
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    // The person's lens: run.
    _ = try r.run(Buffer.local, "run_code_lens", "{\"line\":3,\"index\":0}");
    try std.testing.expect(r.h.view.terminals.want_run != null);
}

test "runnables (#571): a file with unsaved edits saved before it runs" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.trust();
    try r.h.view.runLocal(.{ .select = .{ .tail = 0, .head = 0 } });
    try r.h.view.runLocal(.{ .insert = .{ .text = "// x\n" } });
    try r.h.frame();
    try r.onMain();
    try r.h.view.runLocal(.{ .select = .{ .tail = 5 + std.mem.indexOf(u8, main_zig, "pub fn").?, .head = 5 + std.mem.indexOf(u8, main_zig, "pub fn").? } });
    _ = try r.run(Buffer.local, "run_without_debugging", "{}");
    try std.testing.expect(r.h.view.terminals.want_run != null);
    const disk = try r.p.tmp.dir.readFileAlloc(std.testing.io, "main.zig", r.arena.allocator(), .limited(1 << 16));
    try std.testing.expect(std.mem.startsWith(u8, disk, "// x\n"));
}

test "runnables (#571 review): a file outside the folder runs only when its own folder is trusted, the folder open trusted or not; Run Last after a folder switch runs nothing of the old folder's" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.trust();
    try r.onMain();
    _ = try r.run(Buffer.local, "run_without_debugging", "{}");
    try std.testing.expect(r.h.view.terminals.want_run != null);
    r.h.view.terminals.keepRun(.runner, null);
    const first = try std.testing.allocator.dupe(u8, r.h.view.project.root);
    defer std.testing.allocator.free(first);
    // Another folder, not trusted: the old folder's run isn't kept.
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const other_root = ob[0..try other.dir.realPathFile(std.testing.io, ".", &ob)];
    try r.h.view.setProject(null, other_root);
    _ = try r.run(Buffer.local, "run_last", "{}");
    try std.testing.expect(r.said("Nothing run yet"));
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
    // That folder trusted, a file outside it (the first folder's, not
    // trusted now) shown: refused.
    try r.h.view.trust.set(std.testing.allocator, first, false);
    try r.h.view.trust.set(std.testing.allocator, other_root, true);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(try r.h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/main.zig", .{first})));
    try r.h.frame();
    try r.onMain();
    _ = try r.run(Buffer.local, "run_without_debugging", "{}");
    try std.testing.expect(r.said("Trust"));
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
}

test "runnables (#686): on Windows a runner whose program is a batch file is refused in words, nothing started" {
    if (!win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.trust();
    try r.p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "run.CMD", .data = "@echo x\r\n" });
    const prog = try std.fs.path.join(r.arena.allocator(), &.{ r.h.view.project.root, "run.CMD" });
    r.runner.command = try r.arena.allocator().dupe([]const u8, &.{ prog, "${file}" });
    try r.onMain();
    _ = try r.run(Buffer.local, "run_without_debugging", "{}");
    try std.testing.expect(r.said("run.CMD is a batch file"));
    try std.testing.expectEqual(null, r.h.view.terminals.want_run);
}
