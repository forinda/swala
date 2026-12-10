// SPDX-License-Identifier: MIT

//! The budgets CI holds swala's benchmarks to (#27), as zui's
//! `tools/bench/budget.zig` does for zui's: `budgets.zon` beside this
//! file, `zig build bench -- --check src/bench/budgets.zon` exits with 1
//! past any, naming it.
//!
//! CI's shared runners run other jobs beside ours and differ from run to
//! run, so each number is held as tightly as it is steady:
//!
//! - allocations per operation and the peak heap in use are counted, not
//!   timed (`stats.Counting`): the same code allocates about the same on
//!   any machine, so their budgets are close (a quarter over what was
//!   measured). A change that needs more memory changes its budget in the
//!   same pull request, on purpose.
//! - time is held to the best sample (the fastest frame, the highest
//!   MB/s): noise only ever makes a run slower, so the best of several is
//!   the steadiest number a loaded machine gives. Its budget is wide (10
//!   times what a desktop measures): it catches a step change (an O(n²),
//!   a cache that stopped hitting), not a few percent. The job summary
//!   shows every number beside its budget.
//! - a result in bytes (`memory_*`) is one exact count, held like memory.
//!
//! A benchmark with no budget fails the check, as does a budget whose
//! benchmark is gone, so the file stays in step with the suite. A
//! startup's phases (metric `phase`) are parts of a budgeted whole and
//! need none.
// ponytail: no instruction counts (perf_event_open is often refused on
// shared runners); add them where `perf_event_paranoid` allows, if
// counted allocations and wide times miss a regression.

const std = @import("std");
const stats = @import("stats.zig");
const log = std.log.scoped(.bench);

const Result = stats.Result;

/// A benchmark's limits: its best sample (at most `best` in ms or
/// bytes, at least `best` in MB/s), at most `allocs` allocations per
/// operation and `kb` KiB of heap at its peak.
pub const Budget = struct { name: []const u8, best: f64, allocs: u64, kb: u64 };

/// Whether `r` needs a budget: a startup's phases don't.
pub fn gated(r: Result) bool {
    return !std.mem.eql(u8, r.metric, "phase");
}

/// Whether more of `r`'s unit is better (throughput).
fn higherIsBetter(unit: []const u8) bool {
    return std.mem.endsWith(u8, unit, "/s");
}

/// `r`'s best sample: its highest throughput, else its least.
pub fn best(r: Result) f64 {
    return if (higherIsBetter(r.unit)) r.max else r.min;
}

/// Reads a budgets file: a ZON list of `Budget`s. Allocates in `arena`.
/// Malformed: `error.Malformed`, with what's wrong logged.
pub fn readBudgets(arena: std.mem.Allocator, text: [:0]const u8) error{ OutOfMemory, Malformed }![]const Budget {
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const Budget, .{ .gpa = arena, .arena = arena, .source = text, .diagnostics = &diag }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            log.warn("{f}", .{diag.fmt("budgets")});
            return error.Malformed;
        },
    };
}

/// Why a check failed.
pub const Failure = struct {
    name: []const u8,
    kind: Kind,
    /// What was measured and what the budget allows (in the result's
    /// unit, allocations, or KiB; 0 for `unbudgeted` and `unmeasured`).
    measured: f64 = 0,
    limit: f64 = 0,

    pub const Kind = enum {
        /// Its best sample is past the budget (slower, or more bytes).
        slow,
        /// More allocations per operation than the budget.
        allocs,
        /// Its peak heap went past the budget.
        memory,
        /// It has no budget.
        unbudgeted,
        /// Its budget names a benchmark that didn't run, in a full run.
        unmeasured,
    };
};

/// Holds `results` to `budgets`. `full`: every benchmark ran (no
/// `--filter`), so a budget without a result is stale. The failures are
/// allocated with `gpa`; none, the check passed.
pub fn check(gpa: std.mem.Allocator, results: []const Result, budgets: []const Budget, full: bool) error{OutOfMemory}![]Failure {
    var out: std.ArrayList(Failure) = .empty;
    errdefer out.deinit(gpa);
    for (results) |r| {
        if (!gated(r)) continue;
        const b = findBudget(budgets, r.name) orelse {
            try out.append(gpa, .{ .name = r.name, .kind = .unbudgeted });
            continue;
        };
        const got = best(r);
        if (if (higherIsBetter(r.unit)) got < b.best else got > b.best)
            try out.append(gpa, .{ .name = r.name, .kind = .slow, .measured = got, .limit = b.best });
        if (r.allocs > b.allocs) try out.append(gpa, .{ .name = r.name, .kind = .allocs, .measured = @floatFromInt(r.allocs), .limit = @floatFromInt(b.allocs) });
        if (r.peak_kb > b.kb) try out.append(gpa, .{ .name = r.name, .kind = .memory, .measured = @floatFromInt(r.peak_kb), .limit = @floatFromInt(b.kb) });
    }
    if (full) for (budgets) |b| {
        if (findResult(results, b.name) == null) try out.append(gpa, .{ .name = b.name, .kind = .unmeasured });
    };
    return out.toOwnedSlice(gpa);
}

fn findResult(results: []const Result, name: []const u8) ?Result {
    for (results) |r| if (std.mem.eql(u8, r.name, name)) return r;
    return null;
}

fn findBudget(budgets: []const Budget, name: []const u8) ?Budget {
    for (budgets) |b| if (std.mem.eql(u8, b.name, name)) return b;
    return null;
}

/// Writes one line per failure, for people.
pub fn writeFailures(w: *std.Io.Writer, failures: []const Failure) std.Io.Writer.Error!void {
    for (failures) |f| switch (f.kind) {
        .slow => try w.print("{s}: best sample {d:.3}, past its budget of {d:.3}\n", .{ f.name, f.measured, f.limit }),
        .allocs => try w.print("{s}: {d:.0} allocations per operation, over its budget of {d:.0}\n", .{ f.name, f.measured, f.limit }),
        .memory => try w.print("{s}: peak {d:.0} KiB, over its budget of {d:.0} KiB\n", .{ f.name, f.measured, f.limit }),
        .unbudgeted => try w.print("{s}: no budget in budgets.zon\n", .{f.name}),
        .unmeasured => try w.print("{s}: in budgets.zon, but no such benchmark\n", .{f.name}),
    };
}

/// Writes `results` beside their budgets as a Markdown table (CI's job
/// summary): the best sample, the median, allocations per operation and
/// the peak, each with its budget, and whether it's within them all;
/// then budgets naming no result (in a filtered run too: the table is
/// for the full run CI makes).
pub fn summary(w: *std.Io.Writer, results: []const Result, budgets: []const Budget) std.Io.Writer.Error!void {
    try w.writeAll("| benchmark | unit | best | budget | median | allocs/op | budget | peak KiB | budget | |\n");
    try w.writeAll("|---|---|--:|--:|--:|--:|--:|--:|--:|---|\n");
    for (results) |r| {
        if (!gated(r)) continue;
        try w.print("| {s} | {s} | {d:.3} | ", .{ r.name, r.unit, best(r) });
        const b = findBudget(budgets, r.name) orelse {
            try w.print("– | {d:.3} | {d} | – | {d} | – | no budget |\n", .{ r.value, r.allocs, r.peak_kb });
            continue;
        };
        const slow = if (higherIsBetter(r.unit)) best(r) < b.best else best(r) > b.best;
        const within = !slow and r.allocs <= b.allocs and r.peak_kb <= b.kb;
        try w.print("{d:.3} | {d:.3} | {d} | {d} | {d} | {d} | {s} |\n", .{ b.best, r.value, r.allocs, b.allocs, r.peak_kb, b.kb, if (within) "ok" else "**over**" });
    }
    // Stale budgets fail the check too: shown, so the table says why.
    for (budgets) |b| if (findResult(results, b.name) == null)
        try w.print("| {s} | | – | {d:.3} | – | – | {d} | – | {d} | **no such benchmark** |\n", .{ b.name, b.best, b.allocs, b.kb });
}

/// Writes budgets for `results` (the gated ones), as budgets.zon holds
/// them: times 10 times the best sample (a tenth for throughput; at
/// least 0.05 ms), bytes, allocations and peak a quarter over what was
/// measured, at least one more allocation (the peak rounded up to 64
/// KiB). For a budget changed on purpose: run the bench, then copy the
/// lines that changed.
pub fn propose(w: *std.Io.Writer, results: []const Result) std.Io.Writer.Error!void {
    try w.writeAll(".{\n");
    for (results) |r| {
        if (!gated(r)) continue;
        const got = best(r);
        const limit = if (higherIsBetter(r.unit))
            got / 10
        else if (std.mem.eql(u8, r.unit, "ms"))
            @max(got * 10, 0.05)
        else
            got * 1.25;
        // At least one over: a count of 1 to 3 gets room too.
        const allocs = if (r.allocs == 0) 0 else r.allocs + @max(r.allocs / 4, 1);
        const kb = std.mem.alignForward(u64, r.peak_kb + r.peak_kb / 4, 64);
        try w.print("    .{{ .name = \"{s}\", .best = {f}, .allocs = {d}, .kb = {d} }},\n", .{ r.name, Rounded{ .x = limit, .up = !higherIsBetter(r.unit) }, allocs, kb });
    }
    try w.writeAll("}\n");
}

/// `x` to two significant digits, away from what was measured (up, or
/// down for a lower bound): a budget, not a measurement.
const Rounded = struct {
    x: f64,
    up: bool,

    pub fn format(r: Rounded, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.x <= 0) return w.writeAll("0");
        const e: i32 = @as(i32, @intFromFloat(@floor(std.math.log10(r.x)))) - 1;
        const scale = std.math.pow(f64, 10, @floatFromInt(e));
        const m = if (r.up) @ceil(r.x / scale - 1e-9) else @floor(r.x / scale + 1e-9);
        if (e >= 0) return w.print("{d}", .{m * scale});
        return w.print("{d:.[1]}", .{ m * scale, @as(usize, @intCast(-e)) });
    }
};

const testing = std.testing;

fn result(name: []const u8, min: f64, allocs: u64, peak_kb: u64) Result {
    return .{ .name = name, .metric = "frame", .value = min * 1.1, .unit = "ms", .iterations = 1, .runs = 5, .min = min, .max = min * 2, .spread = 0.05, .allocs = allocs, .peak_kb = peak_kb };
}

test "budgets are read from ZON; anything else is malformed" {
    testing.log_level = .err; // its warnings are expected
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try readBudgets(arena.allocator(),
        \\.{
        \\    .{ .name = "type_1MB", .best = 40, .allocs = 12, .kb = 2048 },
        \\    .{ .name = "find_literal_1MB", .best = 150, .allocs = 0, .kb = 64 },
        \\}
    );
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("find_literal_1MB", got[1].name);
    try testing.expectEqual(150, got[1].best);
    try testing.expectEqual(12, got[0].allocs);
    try testing.expectEqual(2048, got[0].kb);
    try testing.expectError(error.Malformed, readBudgets(arena.allocator(), ".{ .{ .name = \"x\" } }"));
    try testing.expectError(error.Malformed, readBudgets(arena.allocator(), "{"));
}

test "the check: within passes; slow, more allocations, more memory, unbudgeted and stale fail" {
    const budgets = [_]Budget{
        .{ .name = "a", .best = 10, .allocs = 100, .kb = 100 },
        .{ .name = "b", .best = 10, .allocs = 100, .kb = 100 },
        .{ .name = "gone", .best = 10, .allocs = 100, .kb = 100 },
    };
    // Within: a slow median and slowest sample don't matter, the best
    // sample does (a noisy runner's slow samples aren't the code's).
    var within = result("a", 9.9, 100, 100);
    within.value = 30;
    within.max = 80;
    const none = try check(testing.allocator, &.{within}, &budgets, false);
    defer testing.allocator.free(none);
    try testing.expectEqual(0, none.len);

    const got = try check(testing.allocator, &.{ result("a", 10.5, 101, 50), result("b", 1, 1, 101), result("new", 1, 1, 1) }, &budgets, true);
    defer testing.allocator.free(got);
    try testing.expectEqual(5, got.len);
    try testing.expectEqual(Failure{ .name = "a", .kind = .slow, .measured = 10.5, .limit = 10 }, got[0]);
    try testing.expectEqual(Failure{ .name = "a", .kind = .allocs, .measured = 101, .limit = 100 }, got[1]);
    try testing.expectEqual(Failure{ .name = "b", .kind = .memory, .measured = 101, .limit = 100 }, got[2]);
    try testing.expectEqual(Failure.Kind.unbudgeted, got[3].kind);
    try testing.expectEqualStrings("new", got[3].name);
    try testing.expectEqual(Failure.Kind.unmeasured, got[4].kind);
    try testing.expectEqualStrings("gone", got[4].name);
}

test "the check: throughput is held to its best sample from below; phases need no budget" {
    const budgets = [_]Budget{.{ .name = "find", .best = 100, .allocs = 0, .kb = 64 }};
    var fast: Result = .{ .name = "find", .metric = "throughput", .value = 50, .unit = "MB/s", .iterations = 1, .runs = 5, .min = 20, .max = 120, .spread = 0.5 };
    var phase = result("startup_warm_1MB/fonts", 99, 99, 99);
    phase.metric = "phase";
    const ok = try check(testing.allocator, &.{ fast, phase }, &budgets, true);
    defer testing.allocator.free(ok);
    try testing.expectEqual(0, ok.len);
    fast.max = 90;
    const slow = try check(testing.allocator, &.{fast}, &budgets, true);
    defer testing.allocator.free(slow);
    try testing.expectEqual(1, slow.len);
    try testing.expectEqual(Failure{ .name = "find", .kind = .slow, .measured = 90, .limit = 100 }, slow[0]);
}

test "the check doesn't leak when memory runs out" {
    const budgets = [_]Budget{.{ .name = "gone", .best = 1, .allocs = 1, .kb = 1 }};
    const results = [_]Result{ result("a", 1, 1, 1), result("b", 1, 1, 1) };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, r: []const Result, b: []const Budget) !void {
            gpa.free(try check(gpa, r, b, true));
        }
    }.run, .{ &results, &budgets });
}

test "the job summary: each number beside its budget, over and unbudgeted said" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var phase = result("startup_warm_1MB/fonts", 1, 1, 1);
    phase.metric = "phase";
    const budgets = [_]Budget{ .{ .name = "a", .best = 10, .allocs = 100, .kb = 100 }, .{ .name = "b", .best = 10, .allocs = 100, .kb = 100 }, .{ .name = "gone", .best = 1, .allocs = 1, .kb = 64 } };
    try summary(&w, &.{ result("a", 2.5, 7, 64), result("b", 1, 101, 64), result("new", 1, 1, 1), phase }, &budgets);
    try testing.expectEqualStrings(
        \\| benchmark | unit | best | budget | median | allocs/op | budget | peak KiB | budget | |
        \\|---|---|--:|--:|--:|--:|--:|--:|--:|---|
        \\| a | ms | 2.500 | 10.000 | 2.750 | 7 | 100 | 64 | 100 | ok |
        \\| b | ms | 1.000 | 10.000 | 1.100 | 101 | 100 | 64 | 100 | **over** |
        \\| new | ms | 1.000 | – | 1.100 | 1 | – | 1 | – | no budget |
        \\| gone | | – | 1.000 | – | – | 1 | – | 64 | **no such benchmark** |
        \\
    , w.buffered());
}

test "proposed budgets: wide for time, a quarter over for counts, rounded away from the numbers" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const find: Result = .{ .name = "find", .metric = "throughput", .value = 1400, .unit = "MB/s", .iterations = 1, .runs = 5, .min = 1000, .max = 1537, .spread = 0.1, .allocs = 0, .peak_kb = 3 };
    var heap = find;
    heap.name = "memory_open_1MB";
    heap.unit = "bytes";
    heap.min = 123456;
    heap.max = 123456;
    try propose(&w, &.{ result("type_1MB", 2.34, 40, 1000), result("tiny", 0.001, 0, 0), result("few", 1, 2, 1), find, heap });
    try testing.expectEqualStrings(
        \\.{
        \\    .{ .name = "type_1MB", .best = 24, .allocs = 50, .kb = 1280 },
        \\    .{ .name = "tiny", .best = 0.050, .allocs = 0, .kb = 0 },
        \\    .{ .name = "few", .best = 10, .allocs = 3, .kb = 64 },
        \\    .{ .name = "find", .best = 150, .allocs = 0, .kb = 64 },
        \\    .{ .name = "memory_open_1MB", .best = 160000, .allocs = 0, .kb = 64 },
        \\}
        \\
    , w.buffered());
}
