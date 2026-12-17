// SPDX-License-Identifier: MIT

//! Plugins' linters in the window (#102): run when a file opens or is
//! saved, their problems the decorations of `<plugin>:<linter>`, a new
//! run's replacing the last's; a result for a text changed since is
//! dropped.

const std = @import("std");
const harness = @import("../test_harness.zig");
const LspRig = harness.LspRig;
const plugin = @import("../../plugin.zig");
const Files = @import("../../files.zig").Files;
const testing = std.testing;
const local = @import("../../Editor.zig").Buffer.local;

const pattern = "^[^:]*:(?<line>\\d+):(?<column>\\d+): (?<severity>\\w+): (?<message>.*)$";

const Lint = struct {
    linter: [1]plugin.Linter = undefined,
    plugin: plugin.Plugin = undefined,
    enabled: [1]*const plugin.Plugin = undefined,
    argv: [2][]const u8 = undefined,

    /// A linter `body` (a shell script) for Zig files; `file`: given the
    /// path, else the text on stdin.
    fn use(x: *Lint, r: *LspRig, body: []const u8, when: enum { open, save }, file: bool) !void {
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "lint", .data = body, .flags = .{ .permissions = .executable_file } });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        x.argv = .{ try r.arena.allocator().dupe(u8, buf[0..try r.tmp.dir.realPathFile(testing.io, "lint", &buf)]), "{file}" };
        x.linter = .{.{ .name = "check", .languages = &.{"zig"}, .command = if (file) &x.argv else x.argv[0..1], .on_open = when == .open, .on_save = when == .save, .pattern = pattern }};
        x.plugin = .{ .id = "zl", .name = "Zig lint", .version = "1.0.0", .path = "/p/zl", .source = .user, .linters = &x.linter };
        x.enabled = .{&x.plugin};
        r.config.enabled = &x.enabled;
        // The rig's folder trusted: linters run only in one (#152).
        var tbuf: [std.fs.max_path_bytes]u8 = undefined;
        try r.view.trust.set(testing.allocator, tbuf[0..try r.tmp.dir.realPathFile(testing.io, ".", &tbuf)], true);
    }
};

fn settle(r: *LspRig) !void {
    for (0..400) |_| {
        try r.frame();
        if (r.view.linting.runs.items.len == 0) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimedOut;
}

fn problems(o: *Files.Open) []const @import("../../decorations.zig").Item {
    for (o.doc.editor.decorations.sets.items) |set| if (std.mem.eql(u8, set.source, "zl:check")) return set.items;
    return &.{};
}

test "#102: a file opened is linted (its text on stdin); each problem a decoration by severity" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    try x.use(&r, "#!/bin/sh\ngrep -n bad | sed 's/^\\([0-9]*\\):.*/-:\\1:1: error: bad here/'\necho '-:1:3: warning: on stderr' >&2\nexit 1\n", .open, false);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "ok\nbad x\n" });
    const o = try r.files.open("b.zig");
    try settle(&r);
    const got = problems(o);
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(2, got[0].start);
    try testing.expectEqual(.warning, got[0].tone);
    try testing.expectEqual(3, got[1].start);
    try testing.expectEqual(6, got[1].end);
    try testing.expectEqual(.@"error", got[1].tone);
    try testing.expectEqualStrings("bad here", got[1].message);
}

test "#102: a save lints the file by its path; the next run's problems replace the last's" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    try x.use(&r, "#!/bin/sh\ngrep -n bad \"$1\" | sed 's/^\\([0-9]*\\):.*/-:\\1:1: error: bad/'\n", .save, true);
    // Opened: a save-only linter doesn't run.
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "bad\n" });
    const ob = try r.files.open("b.zig");
    try settle(&r);
    try testing.expectEqual(0, problems(ob).len);
    const o = r.files.list.items[0];
    try r.view.document.?.editor.run(local, .{ .insert = .{ .text = "bad\nbad\n" } });
    r.key(.s, .{ .ctrl = true });
    try settle(&r);
    try testing.expectEqual(2, problems(o).len);
    try r.view.document.?.editor.run(local, .{ .select = .{ .tail = 0, .head = 8 } });
    try r.view.document.?.editor.run(local, .{ .insert = .{ .text = "" } });
    r.key(.s, .{ .ctrl = true });
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
}

test "#102: a result for a text changed since its run began is dropped" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    try x.use(&r, "#!/bin/sh\ncat >/dev/null\nsleep 0.2\necho '-:1:1: error: old'\n", .open, false);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "ok\n" });
    const o = try r.files.open("b.zig");
    try r.frame();
    try o.doc.editor.run(local, .{ .insert = .{ .text = "y" } });
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
}

test "#102: a file in a folder not trusted isn't linted, folder open or not; trusted, it is" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    try x.use(&r, "#!/bin/sh\ncat >/dev/null\necho '-:1:1: error: ran'\n", .open, false);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    try r.view.trust.set(testing.allocator, root, false);
    try r.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/b.zig", .data = "ok\n" });
    const o = try r.files.open("sub/b.zig");
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
    // Its folder's parent trusted: it is linted.
    try r.view.trust.set(testing.allocator, root, true);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/c.zig", .data = "ok\n" });
    const oc = try r.files.open("sub/c.zig");
    try settle(&r);
    try testing.expectEqual(1, problems(oc).len);
}

test "#102 (#298 review): a file opened in a folder not trusted is linted once the folder is trusted" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    try x.use(&r, "#!/bin/sh\ncat >/dev/null\necho '-:1:1: error: ran'\n", .open, false);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    try r.view.trust.set(testing.allocator, root, false);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "ok\n" });
    const o = try r.files.open("b.zig");
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
    try r.view.trust.set(testing.allocator, root, true);
    try r.frame();
    try settle(&r);
    try testing.expectEqual(1, problems(o).len);
}

test "#102 (#298 review): a linter turned off while it runs: its result dropped, a run due again not started" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    // It ends only once the test lets it (`go`), not by a time.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const body = try std.fmt.allocPrint(r.arena.allocator(), "#!/bin/sh\ncat >/dev/null\nwhile [ ! -e '{s}/go' ]; do sleep 0.01; done\necho '-:1:1: error: ran'\n", .{root});
    try x.use(&r, body, .save, false);
    const o = r.files.list.items[0];
    r.key(.s, .{ .ctrl = true });
    try r.frame();
    r.key(.s, .{ .ctrl = true }); // due again while it runs
    try r.frame();
    try testing.expect(r.view.linting.runs.items[0].again);
    r.config.enabled = &.{};
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
    // Once, without a second save due: its result dropped too.
    try r.tmp.dir.deleteFile(testing.io, "go");
    r.config.enabled = &x.enabled;
    r.key(.s, .{ .ctrl = true });
    try r.frame();
    r.config.enabled = &.{};
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
}

test "#102 (#332 review): a linter whose pattern changed while it ran (a reload): its output not read by the new pattern; run again" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    // Each run a line in `ran` once let go (`go`).
    const body = try std.fmt.allocPrint(r.arena.allocator(), "#!/bin/sh\ncat >/dev/null\nwhile [ ! -e '{s}/go' ]; do sleep 0.01; done\necho run >> '{s}/ran'\necho '-:1:1: error: ran'\n", .{ root, root });
    try x.use(&r, body, .save, false);
    const o = r.files.list.items[0];
    r.key(.s, .{ .ctrl = true });
    try r.frame();
    try testing.expectEqual(1, r.view.linting.runs.items.len);
    // Reloaded: the same plugin and linter, another pattern (every
    // line a problem at line 1 col 1, message the whole line).
    var y: Lint = .{};
    y.linter = x.linter;
    y.linter[0].pattern = "^(?<message>-)(?<line>\\d*)";
    y.plugin = x.plugin;
    y.plugin.linters = &y.linter;
    y.enabled = .{&y.plugin};
    r.config.enabled = &y.enabled;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    // The first run's output dropped, a run started in its place: two
    // runs in all, however soon the second ends.
    try settle(&r);
    for (0..400) |_| {
        var rbuf: [64]u8 = undefined;
        const ran = r.tmp.dir.readFile(testing.io, "ran", &rbuf) catch "";
        if (std.mem.count(u8, ran, "run\n") == 2) break;
        try r.frame();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimedOut;
    try settle(&r);
    _ = o;
}

test "#102 (#332 review): an open-time try again (another linter refused for room) doesn't run one started already a second time" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const body = try std.fmt.allocPrint(r.arena.allocator(), "#!/bin/sh\ncat >/dev/null\nwhile [ ! -e '{s}/go' ]; do sleep 0.01; done\n", .{root});
    try x.use(&r, body, .open, false);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "ok\n" });
    const o = try r.files.open("b.zig");
    try r.frame();
    try testing.expectEqual(1, r.view.linting.runs.items.len);
    // As a file left unseen when a second linter found no room.
    const s = &r.view.linting;
    _ = s.seen.swapRemove(std.mem.indexOfScalar(u64, s.seen.items, o.serial).?);
    try r.frame();
    try testing.expect(!s.runs.items[0].again);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    try settle(&r);
}

test "#102 (#332 review): a run replaced after a reload while the folder isn't trusted runs once it's trusted again" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: LspRig = undefined;
    try r.init("x\n");
    defer r.deinit();
    var x: Lint = .{};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const body = try std.fmt.allocPrint(r.arena.allocator(), "#!/bin/sh\ncat >/dev/null\nwhile [ ! -e '{s}/go' ]; do sleep 0.01; done\necho '-:1:1: error: ran'\n", .{root});
    try x.use(&r, body, .open, false);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "ok\n" });
    const o = try r.files.open("b.zig");
    try r.frame();
    try testing.expectEqual(1, r.view.linting.runs.items.len);
    // Trust taken back, and a reload changes the pattern (the same
    // matches, written otherwise).
    try r.view.trust.set(testing.allocator, root, false);
    var y: Lint = .{};
    y.linter = x.linter;
    y.linter[0].pattern = pattern[0 .. pattern.len - 1];
    y.plugin = x.plugin;
    y.plugin.linters = &y.linter;
    y.enabled = .{&y.plugin};
    r.config.enabled = &y.enabled;
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    try settle(&r);
    try testing.expectEqual(0, problems(o).len);
    // Trusted again: its run.
    try r.view.trust.set(testing.allocator, root, true);
    try r.frame();
    try settle(&r);
    try testing.expectEqual(1, problems(o).len);
}
