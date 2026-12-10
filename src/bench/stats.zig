// SPDX-License-Identifier: MIT

//! A benchmark's numbers: several runs (after warm-up runs) of one
//! measurement, summed up as their median and spread, and written as
//! one JSON object per result for other programs (CI budgets, #308).
//!
//! The median is what's reported: one slow run (the OS scheduling
//! something else) moves it little. The spread is the median absolute
//! deviation, as a share of the median: how much the runs agree.

const std = @import("std");

/// One result, as written: `value` in `unit` for `metric`, the median
/// of `runs` runs of `iterations` operations each.
pub const Result = struct {
    name: []const u8,
    metric: []const u8,
    value: f64,
    unit: []const u8,
    iterations: usize,
    runs: usize,
    min: f64,
    max: f64,
    /// Median absolute deviation over the median, 0 to 1 and beyond.
    spread: f64,
    /// Heap allocations per operation (the mean over warm-up and
    /// samples), counted by `Counting`; 0 when not counted.
    allocs: u64 = 0,
    /// The most heap in use at once while it ran, KiB.
    peak_kb: u64 = 0,
};

/// What `summarize` makes of runs: their median, extremes and spread.
pub const Summary = struct { median: f64, min: f64, max: f64, spread: f64 };

/// Sums up `samples`, using them as scratch (they're left as their
/// deviations from the median). None: all zeros.
pub fn summarize(samples: []f64) Summary {
    if (samples.len == 0) return .{ .median = 0, .min = 0, .max = 0, .spread = 0 };
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const m = median(samples);
    const lo = samples[0];
    const hi = samples[samples.len - 1];
    for (samples) |*s| s.* = @abs(s.* - m);
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const mad = median(samples);
    return .{ .median = m, .min = lo, .max = hi, .spread = if (m == 0) 0 else mad / m };
}

fn median(sorted: []const f64) f64 {
    const n = sorted.len;
    return if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
}

/// `r` as one line of JSON.
pub fn write(w: *std.Io.Writer, r: Result) std.Io.Writer.Error!void {
    try w.print("{f}\n", .{std.json.fmt(r, .{})});
}

/// An allocator counting what its child holds for it: the bytes in use,
/// their peak, and the allocations made. Atomic: threads share it.
pub const Counting = struct {
    child: std.mem.Allocator,
    in_use: usize = 0,
    peak: usize = 0,
    allocs: usize = 0,

    pub fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The peak starts again from what's in use now.
    pub fn resetPeak(c: *Counting) void {
        @atomicStore(usize, &c.peak, @atomicLoad(usize, &c.in_use, .monotonic), .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.child.rawAlloc(len, a, ra) orelse return null;
        _ = @atomicRmw(usize, &c.allocs, .Add, 1, .monotonic);
        c.grew(len);
        return p;
    }

    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(m, a, n, ra)) return false;
        c.moved(m.len, n);
        return true;
    }

    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.child.rawRemap(m, a, n, ra) orelse return null;
        c.moved(m.len, n);
        return p;
    }

    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.child.rawFree(m, a, ra);
        _ = @atomicRmw(usize, &c.in_use, .Sub, m.len, .monotonic);
    }

    fn grew(c: *Counting, by: usize) void {
        const now = @atomicRmw(usize, &c.in_use, .Add, by, .monotonic) + by;
        _ = @atomicRmw(usize, &c.peak, .Max, now, .monotonic);
    }

    fn moved(c: *Counting, from: usize, to: usize) void {
        if (to > from) c.grew(to - from) else _ = @atomicRmw(usize, &c.in_use, .Sub, from - to, .monotonic);
    }
};

const testing = std.testing;

test "the median and spread of runs: one slow run moves them little" {
    var runs = [_]f64{ 10, 11, 9, 10, 100 };
    const s = summarize(&runs);
    try testing.expectEqual(10, s.median);
    try testing.expectEqual(9, s.min);
    try testing.expectEqual(100, s.max);
    try testing.expectEqual(0.1, s.spread); // deviations 0 0 1 1 90: median 1
    var even = [_]f64{ 4, 2 };
    try testing.expectEqual(3, summarize(&even).median);
    try testing.expectEqual(Summary{ .median = 0, .min = 0, .max = 0, .spread = 0 }, summarize(&.{}));
}

test "a result is one line of JSON" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, .{ .name = "find_literal_100MB", .metric = "throughput", .value = 1500.5, .unit = "MB/s", .iterations = 1, .runs = 5, .min = 1400, .max = 1600, .spread = 0.02 });
    try testing.expectEqualStrings(
        \\{"name":"find_literal_100MB","metric":"throughput","value":1500.5,"unit":"MB/s","iterations":1,"runs":5,"min":1400,"max":1600,"spread":0.02,"allocs":0,"peak_kb":0}
        \\
    , w.buffered());
}

test "counting: bytes in use, their peak since a reset, and allocations" {
    var c: Counting = .{ .child = testing.allocator };
    const a = c.allocator();
    const x = try a.alloc(u8, 100);
    const y = try a.alloc(u8, 50);
    a.free(x);
    try testing.expectEqual(50, c.in_use);
    try testing.expectEqual(150, c.peak);
    try testing.expectEqual(2, c.allocs);
    c.resetPeak();
    try testing.expectEqual(50, c.peak);
    a.free(y);
    try testing.expectEqual(0, c.in_use);
}

test "the spread counts every sample, however many" {
    // 0 to 99: median 49.5; deviations 0.5 to 49.5, twice each: their
    // median is 25 (the 64 fastest alone would say less).
    var runs: [100]f64 = undefined;
    for (&runs, 0..) |*r, i| r.* = @floatFromInt(99 - i);
    const s = summarize(&runs);
    try testing.expectEqual(49.5, s.median);
    try testing.expectEqual(25.0 / 49.5, s.spread);
}
