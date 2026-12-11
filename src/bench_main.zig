// SPDX-License-Identifier: MIT

//! `zig build bench`: swala's benchmarks (`bench/suite.zig`), always
//! built for release, results as JSON lines on stdout and a table on
//! stderr.
//!
//! ```sh
//! zig build bench                          # everything (about a minute)
//! zig build bench -- --filter find_        # names containing find_
//! zig build bench -- --samples 50 > out.jsonl
//! zig build bench -- --check src/bench/budgets.zon --summary bench.md   # what CI runs
//! zig build bench -- --propose                    # budgets for this machine, on stderr
//! zig build bench -- --filter git_ --git ~/src/linux   # read another repository's HEAD
//! ```
//!
//! `--check` holds the results to the budgets (`bench/budget.zig` says
//! how) and exits with 1 past any, naming them; `--summary` writes the
//! results beside their budgets as a Markdown table; `--propose` prints
//! budgets.zon's lines for the numbers just measured.
//!
//! Generated files (up to 1 GB) are kept in `.zig-cache/bench` and made
//! once; `--dir` puts them elsewhere.

const std = @import("std");
const Bench = @import("bench/suite.zig").Bench;
const stats = @import("bench/stats.zig");
const budget = @import("bench/budget.zig");

const usage =
    \\usage: bench [--filter <text>] [--samples <n>] [--warmup <n>] [--dir <path>] [--tiny]
    \\             [--check <budgets.zon>] [--summary <file.md>] [--propose] [--git <folder>]
    \\
;

/// The samples and warm-up runs budgets.zon was measured with.
const default_samples = 20;
const default_warmup = 3;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    var filter: ?[]const u8 = null;
    var samples: usize = default_samples;
    var warmup: usize = default_warmup;
    var dir_path: []const u8 = ".zig-cache/bench";
    var tiny = false;
    var propose = false;
    var check_path: ?[]const u8 = null;
    var summary_path: ?[]const u8 = null;
    var git_repo: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--tiny")) {
            tiny = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--propose")) {
            propose = true;
            continue;
        }
        if (i + 1 >= args.len) return fail(usage);
        const v = std.mem.span(args[i + 1]);
        i += 1;
        if (std.mem.eql(u8, a, "--filter")) {
            filter = v;
        } else if (std.mem.eql(u8, a, "--samples")) {
            samples = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
            if (samples == 0) return fail(usage);
        } else if (std.mem.eql(u8, a, "--warmup")) {
            warmup = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
        } else if (std.mem.eql(u8, a, "--dir")) {
            dir_path = v;
        } else if (std.mem.eql(u8, a, "--check")) {
            check_path = v;
        } else if (std.mem.eql(u8, a, "--summary")) {
            summary_path = v;
        } else if (std.mem.eql(u8, a, "--git")) {
            git_repo = v;
        } else return fail(usage);
    }
    // Allocations per operation spread one-time costs over warm-up and
    // samples: budgets hold for the default counts only.
    if ((check_path != null or propose) and (samples != default_samples or warmup != default_warmup or tiny))
        return fail("--check and --propose take the default --samples and --warmup, and no --tiny\n");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cwd = std.Io.Dir.cwd();
    // Read before running: a wrong path shouldn't cost minutes.
    const budgets: []const budget.Budget = if (check_path) |p| try budget.readBudgets(arena.allocator(), try cwd.readFileAllocOptions(io, p, arena.allocator(), .limited(1 << 20), .of(u8), 0)) else &.{};

    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);

    // JSON lines to stdout; a table, as results come, to stderr.
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    // Everything the benchmarks allocate is counted.
    var counting: stats.Counting = .{ .child = gpa };
    var b: Bench = .{ .gpa = counting.allocator(), .counter = &counting, .io = io, .dir = dir, .dir_path = dir_path, .scale = if (tiny) .tiny else .full, .samples = samples, .warmup = warmup, .filter = filter, .out = &stdout.interface, .on_result = row, .git_repo = git_repo };
    defer b.deinit();
    std.debug.print("{s:<36} {s:>12} {s:<6} {s:>7}  {s:>9} {s:>9}  {s}\n", .{ "benchmark", "median", "unit", "spread", "allocs/op", "peak KiB", "min .. max" });
    try b.all();
    try stdout.interface.flush();
    if (b.count == 0) return fail("no benchmark matches\n");

    var err_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &err_buf);
    const w = &stderr.interface;
    if (propose) {
        try w.writeAll("\n");
        try budget.propose(w, b.results.items);
    }
    if (summary_path) |p| {
        var file = try cwd.createFile(io, p, .{});
        defer file.close(io);
        var file_buf: [4096]u8 = undefined;
        var fw = file.writer(io, &file_buf);
        try budget.summary(&fw.interface, b.results.items, budgets);
        try fw.interface.flush();
    }
    if (check_path) |p| {
        const failures = try budget.check(gpa, b.results.items, budgets, filter == null);
        defer gpa.free(failures);
        try w.print("\n{d} results checked against {s}: ", .{ b.count, p });
        if (failures.len == 0) {
            try w.writeAll("all within budget\n");
        } else {
            try w.print("{d} past it\n", .{failures.len});
            try budget.writeFailures(w, failures);
        }
        try w.flush();
        if (failures.len != 0) std.process.exit(1);
    }
    try w.flush();
}

fn row(r: stats.Result) void {
    std.debug.print("{s:<36} {d:>12.3} {s:<6} {d:>6.1}%  {d:>9} {d:>9}  {d:.3} .. {d:.3}\n", .{ r.name, r.value, r.unit, r.spread * 100, r.allocs, r.peak_kb, r.min, r.max });
}

fn fail(message: []const u8) void {
    std.debug.print("{s}", .{message});
    std.process.exit(2);
}
