// SPDX-License-Identifier: MIT

//! Test runs (#573): a runnable whose tag ends `-test` (`zig-test`,
//! `go-test`…) runs with its output captured (`Terminals.openRunFor`'s
//! capture, the tab shown as any run's); once it ends, each test's result
//! is read from the output by its runner's `result_pattern`
//! (`runs.results`), else the run's exit stands for the test run (or, for
//! Run All, the file). The last run's results are kept: the lens titles
//! ("Run Test (failed)"), failures as error decorations at their test
//! (source `tests`), the status bar's "Tests: 3 passed, 1 failed", all
//! until the file's text changes. `rerun_last_test`, `rerun_failed_tests`.
//!
//! ponytail: only the last run's results are kept, not each file's; a ✓
//! in the gutter for passes would need its own marker (failures have the
//! decorations' one).

const std = @import("std");
const View = @import("../view.zig").View;
const runs = @import("../runs.zig");
const runnables = @import("runnables.zig");
const decorations = @import("../decorations.zig");

/// A test run's output kept, at most (its last bytes).
pub const capture_limit = 256 << 10;
/// Tests' results read from one run, at most.
pub const max_results = 2000;
/// Decorations' source for failed tests.
pub const source = "tests";

/// Whether `tag` is a test runner's.
pub fn isTest(tag: []const u8) bool {
    return std.mem.endsWith(u8, tag, "-test");
}

/// The last test run and, once it ended, its results.
pub const Last = struct {
    arena: std.heap.ArenaAllocator,
    file: []const u8,
    tag: []const u8,
    /// The test; "" for the file's (Run All).
    symbol: []const u8,
    /// The file's ops when it started: the results stand until it moves.
    ops: usize,
    token: u64,
    capture: ?u32 = null,
    done: bool = false,
    /// The run's own result (its exit), and each test's.
    passed: bool = false,
    results: []const runs.TestResult = &.{},

    pub fn deinit(l: *Last) void {
        l.arena.deinit();
    }

    /// Tests passed and failed: each test's, else the run's as one.
    pub fn counts(l: *const Last) [2]usize {
        if (l.results.len == 0) return if (l.passed) .{ 1, 0 } else .{ 0, 1 };
        var n: [2]usize = .{ 0, 0 };
        for (l.results) |r| n[@intFromBool(r.status == .failed)] += 1;
        return n;
    }

    /// `symbol`'s result: its own by name (or a name ending `.symbol`,
    /// as Zig's `test.adds`), else the run's when it ran `symbol` alone.
    pub fn statusOf(l: *const Last, symbol: []const u8) ?runs.Status {
        if (!l.done) return null;
        for (l.results) |r| {
            if (std.mem.eql(u8, r.name, symbol)) return r.status;
            if (r.name.len > symbol.len and std.mem.endsWith(u8, r.name, symbol) and std.mem.indexOfScalar(u8, ".: /", r.name[r.name.len - symbol.len - 1]) != null) return r.status;
        }
        if (l.results.len == 0 and std.mem.eql(u8, l.symbol, symbol)) return if (l.passed) .passed else .failed;
        return null;
    }
};

/// A test run started: kept as the last one (the older let go of).
pub fn started(v: *View, s: *runnables.State, token: u64, cfg: *const runs.Config) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const last: Last = .{
        .arena = undefined,
        .file = try a.dupe(u8, cfg.file),
        .tag = try a.dupe(u8, cfg.tag),
        .symbol = try a.dupe(u8, cfg.symbol),
        .ops = if (@import("breakpoints.zig").openBuffer(v, cfg.file)) |o| o.b.log.items.len else 0,
        .token = token,
    };
    drop(v, s);
    s.last_test = last;
    s.last_test.?.arena = arena;
    s.results_gen +%= 1;
}

/// The last run let go of, its capture with it.
pub fn drop(v: *View, s: *runnables.State) void {
    if (s.last_test) |*l| {
        if (l.capture) |id| v.terminals.dropCapture(id);
        l.deinit();
        s.last_test = null;
    }
}

/// The slot's answer for the last test run: its capture, or why not.
pub fn ran(v: *View, s: *runnables.State, r: @import("terminal_panel.zig").Ran) void {
    const l = &(s.last_test orelse return);
    if (r.pid == null) {
        v.say(.warning, "The tests didn't start: {s}", .{r.why});
        drop(v, s);
        s.results_gen +%= 1;
        return;
    }
    l.capture = r.capture;
}

/// Each frame: the last test run's end read into its results, said.
pub fn poll(v: *View) void {
    const s = v.runs orelse return;
    const l = &(s.last_test orelse return);
    if (l.done) return;
    const id = l.capture orelse return;
    const c = v.terminals.captureOf(id) orelse return;
    const exit = c.exit orelse return;
    l.done = true;
    l.passed = exit == .code and exit.code == 0;
    if (pattern(v, l.tag)) |p| {
        l.results = runs.results(l.arena.allocator(), c.text.items, p, max_results) catch &.{};
    }
    v.terminals.dropCapture(id);
    l.capture = null;
    s.results_gen +%= 1;
    const n = l.counts();
    if (n[1] == 0) v.say(.info, "Tests: {d} passed.", .{n[0]}) else v.say(.warning, "Tests: {d} passed, {d} failed.", .{ n[0], n[1] });
}

fn pattern(v: *View, tag: []const u8) ?[]const u8 {
    const fs = v.files orelse return null;
    const got = runs.runnerFor(fs.config.enabled, tag) orelse return null;
    return got.runner.result_pattern;
}

/// The last run's results for the shown file while its text hasn't
/// moved since; else null.
pub fn current(v: *const View) ?*const Last {
    const s = v.runs orelse return null;
    const l = &(s.last_test orelse return null);
    if (!l.done) return null;
    const file = @import("breakpoints.zig").shownPath(v) orelse return null;
    if (!std.mem.eql(u8, file, l.file) or v.editor.buffer.log.items.len != l.ops) return null;
    return l;
}

/// The status bar's words: the last run's counts, or that it runs.
pub fn summary(v: *const View, buf: []u8) ?[]const u8 {
    const s = v.runs orelse return null;
    const l = &(s.last_test orelse return null);
    if (!l.done) return "Tests running…";
    const n = l.counts();
    return (if (n[1] == 0) std.fmt.bufPrint(buf, "Tests: {d} passed", .{n[0]}) else std.fmt.bufPrint(buf, "Tests: {d} passed, {d} failed", .{ n[0], n[1] })) catch null;
}

/// `rerun_last_test`: the last test run again.
pub fn rerunLast(v: *View) !void {
    const s = v.runs orelse return v.say(.info, "No tests run yet.", .{});
    const l = s.last_test orelse return v.say(.info, "No tests run yet.", .{});
    try runnables.runIn(v, l.file, l.tag, l.symbol, false);
}

/// `rerun_failed_tests`: the last run's failed test again; several, the
/// file's tests (Run All) when its runner can, else the first of them.
pub fn rerunFailed(v: *View) !void {
    const s = v.runs orelse return v.say(.info, "No tests run yet.", .{});
    const l = s.last_test orelse return v.say(.info, "No tests run yet.", .{});
    if (!l.done) return v.say(.info, "The tests are still running.", .{});
    var failed: usize = 0;
    var first: []const u8 = l.symbol;
    for (l.results) |r| if (r.status == .failed) {
        if (failed == 0) first = r.name;
        failed += 1;
    };
    if (l.results.len == 0 and !l.passed) failed = 1;
    if (failed == 0) return v.say(.info, "No tests failed.", .{});
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try a.dupe(u8, l.file);
    const tag = try a.dupe(u8, l.tag);
    const one = try a.dupe(u8, first);
    if (failed > 1) {
        const fs = v.files orelse return;
        const got = runs.runnerFor(fs.config.enabled, tag);
        if (got != null and got.?.runner.all != null) return runnables.runIn(v, file, tag, "", false);
        v.say(.info, "{d} tests failed: running the first, {s}.", .{ failed, one });
    }
    try runnables.runIn(v, file, tag, one, false);
}

/// The failed tests among `found` (the shown file's runnables, their line
/// starts in `at`) as error decorations; none when the results are stale.
pub fn decorate(v: *View, a: std.mem.Allocator, tests: []const Placed) error{OutOfMemory}!void {
    const b = &v.editor.buffer;
    const l = current(v) orelse return v.editor.decorations.clear(source);
    var items: std.ArrayList(decorations.Input) = .empty;
    for (tests) |t| if (l.statusOf(t.symbol) == .failed) {
        const end = b.text.lineEndAt(@min(t.at, b.text.len()));
        try items.append(a, .{ .from = t.at, .to = end, .tone = .@"error", .message = try std.fmt.allocPrint(a, "Test failed: {s}", .{t.symbol}) });
    };
    v.editor.decorations.set(b, source, items.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// A test runnable where its lens is.
pub const Placed = struct { at: usize, symbol: []const u8 };
