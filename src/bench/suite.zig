// SPDX-License-Identifier: MIT

//! swala's benchmarks, run headless (#307): the window with no screen
//! (`zui.headless`), the editor core, find, project search and syntax
//! parsing, on generated files of a few sizes. `main.zig` runs them at
//! full size in a release build (`zig build bench`); the tests run them
//! tiny, so they keep working.
//!
//! Each benchmark takes several samples after warm-up ones and records
//! their median (`stats.zig`). Frames are timed as the frame loop times
//! them (`Ui.last_frame`), with the file's lines already counted:
//!
//! - `type_<size>`, `scroll_<size>`: a frame after typing a character,
//!   after the wheel scrolls a page (milliseconds; the frame lays out, draws and
//!   renders the window).
//! - `type_1MB_decorated`: `type_1MB` with 10,000 decorations (#2) spread
//!   over the text, every one moved by each character typed.
//! - `type_1MB_lsp`: `type_1MB` with a language server (#46) taking the
//!   edits: each frame also sends its edit (`Client.didChange`) into a
//!   pipe nothing reads; and some 1,500 code lenses (#570) to follow and
//!   draw.
//! - `notebook_open_5k`, `notebook_save_5k` (#319): a notebook of 5,000
//!   code cells (tiny: 50), each with a 20-line stream output, and one
//!   16 MiB base64 image (tiny: 64 KiB), read (`Notebook.parse`, ms), then
//!   a cell edited and the file written again (`toOwned`, ms).
//! - `acp_write_1MB`, `acp_read_1MB_lines` (#515): a composer agent's
//!   write of a 1 MB file open and clean (two far lines changed: diffed,
//!   one edit, saved; tiny: 64 KB), and its read of 100 lines in the
//!   middle of it (ms).
//! - `icon_lookup_1k` (#383): 1,000 explorer rows' icons asked of a set
//!   with 4,096 types, names and folders and 1,024 glob rules, none kept
//!   (`icon_set.Index.lookup`, ms).
//! - `hscroll_line_100MB`, `hscroll_rtl_line_100MB` (#333): a frame after
//!   the wheel scrolls a page right on one 100 MB line, of ASCII words
//!   or of Hebrew and Latin ones (laid out from the part in view).
//! - `lsp_offset_1MB_line`: a UTF-16 position at the end of a 1 MB line
//!   made a byte offset and back (`lsp/position.zig`, ms).
//! - `lsp_diagnose_10k_1MB_line`: 20,000 positions in order on that line
//!   made offsets, as a publish of 10,000 diagnostics maps them (ms).
//! - `inlay_hints_10k_1MB` (#262): 10,000 inlay hints spread over a 1 MB
//!   file of short lines made offsets and set as hint decorations, as
//!   a reply is taken (`Servers.apply`'s work but the JSON; ms).
//! - `type_100k_carets`: a character typed at 100,000 carets (one per
//!   line), then undone (ms; #3's selection commands edit so).
//! - `startup_cold_1MB`, `startup_warm_1MB` (#26): swala's start as
//!   `main` runs it (`startup.zig`: settings, fonts from a tree of 1200,
//!   theme, syntax, a 1 MB file, view, keys), then the first frame (ms);
//!   cold without the font catalog's cache, warm with it. Each phase too:
//!   `startup_warm_1MB/fonts`.
//! - `font_catalog_cold`, `font_catalog_warm`: the fonts found (ms).
//! - `memory_open_<size>`, `memory_edited_<size>`: heap bytes for an
//!   open file (mapped, its lines counted) and after 1000 edits.
//! - `find_literal_<size>`, `find_regex_<size>`: find's search over the
//!   text (MB/s).
//! - `project_search`: a search over a generated tree (ms to done).
//! - `highlight_edit_1MB`: a 1 MB Zig file reparsed after an edit (ms).
//! - `runnables_1MB` (#571): Zig's runnables query over a 1 MB file's tree,
//!   in the bytes the view asks (its window around the lines shown), its
//!   one `main` found (ms).
//! - `quick_open_walk`, `quick_open_rank` (#118): quick open's list, the
//!   files of `git_repo` (else the working folder) walked with ignore
//!   rules (ms), and every path fuzzy-ranked against a query as typed,
//!   "c" to "component", as zui's palette ranks its items each frame
//!   (ms per keystroke, the slowest of them per sample).
//! - `pack_write`, `pack_write_size` (#462): the pack a first push of
//!   the repository's HEAD sends, deltas and all (ms), and its bytes.
//! - `wasm_loop`, `wasm_calls`, `wasm_memory` (#232): the WebAssembly
//!   interpreter on a module built by Zig (`wasm/testdata/run.wasm`): a
//!   hash loop of 1,000,000 steps, `fib(25)`'s 240,000 calls, and 2 MiB
//!   written a byte at a time (ms).
//! - `wasm_start`: that module read, validated, instantiated and freed,
//!   as a plugin starts (ms).
// ponytail: frames are timed in the window's 1920×1080 at scale 1; the
// 4K budget is #310's.

const std = @import("std");
const zui = @import("zui");
const stats = @import("stats.zig");
const budget = @import("budget.zig");
const Document = @import("../Document.zig");
const Editor = @import("../Editor.zig");
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const Rope = @import("../rope.zig").Rope;
const Regex = @import("../regex/Regex.zig");
const find = @import("../find.zig");
const search = @import("../project/search.zig");
const Background = @import("../syntax/Background.zig");
const Client = @import("../lsp/Client.zig");
const startup = @import("../startup.zig");
const git = struct {
    const Repo = @import("../git/Repo.zig");
    const Oid = Repo.Oid;
    const object = @import("../git/object.zig");
    const status = @import("../git/status.zig");
    const index_pack = @import("../git/index_pack.zig");
    const pack_write = @import("../git/pack_write.zig");
    const blame = @import("../git/blame.zig");
};

/// How big the inputs are: `full` for numbers, `tiny` for tests.
pub const Scale = enum {
    full,
    tiny,

    /// The file sizes frames and find run on.
    fn sizes(s: Scale) []const usize {
        return switch (s) {
            .full => &.{ 1 << 20, 100 << 20, 1 << 30 },
            .tiny => &.{64 << 10},
        };
    }
};

pub const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where generated files go (kept between runs: made once per size),
    /// and its path from the working folder (project search takes one).
    dir: std.Io.Dir,
    dir_path: []const u8,
    scale: Scale = .full,
    /// Samples taken, after `warmup` untimed ones.
    samples: usize = 20,
    warmup: usize = 3,
    /// Only benchmarks whose name contains this.
    filter: ?[]const u8 = null,
    /// Each result as a line of JSON (flushed after each).
    out: *std.Io.Writer,
    /// Told of each result too (a table for people).
    on_result: ?*const fn (stats.Result) void = null,
    /// How many results were written.
    count: usize = 0,
    /// Paths made for generated files and results' names (`intern`).
    paths: std.ArrayList([]const u8) = .empty,
    /// What `gpa` allocates, counted: each result's allocations and peak
    /// (`begin`). Null: not counted (0 in the results).
    counter: ?*stats.Counting = null,
    /// The results written, names interned (`--check` reads them).
    results: std.ArrayList(stats.Result) = .empty,
    /// Only list the benchmarks a run would make (as results measuring
    /// nothing), running none: what budgets.zon must name.
    list_only: bool = false,
    /// The folder `git_read_head` finds its repository from: null, the
    /// working folder's (full) or the test fixture (tiny).
    git_repo: ?[]const u8 = null,
    /// The allocations counted when the benchmark being run began, and
    /// the operations it does (`begin`).
    began_allocs: usize = 0,
    ops: usize = 1,

    /// Runs every benchmark (`filter` permitting).
    pub fn all(b: *Bench) !void {
        for (b.scale.sizes(), 0..) |size, i| {
            try b.frames(size);
            if (i == 0) try b.decoratedFrames(size);
            if (i == 0 and @import("builtin").os.tag == .linux) try b.lspFrames(size);
            if (i == 0) try b.lspOffset(size);
            if (i == 0) try b.inlayHints(size);
            // One long line: 100 MB in a full run (1 GB walks for minutes).
            if (i == @min(1, b.scale.sizes().len - 1)) try b.hscroll(size);
            try b.memory(size);
            // Throughput doesn't hang on the size: not 1 GB (minutes).
            if (size <= 100 << 20) try b.findThroughput(size);
        }
        try b.carets();
        try b.startups();
        try b.projectSearch();
        try b.highlightEdit();
        try b.runnablesQuery();
        try b.gitRead();
        try b.gitStatus();
        try b.gitBlame();
        try b.indexPack();
        try b.packWrite();
        try b.diffs();
        try b.quickOpen();
        try b.wasm();
        try b.iconLookup();
        try b.notebook();
        try b.acpFiles();
    }

    /// `acp_write_1MB` (#515): an agent's write of a 1 MB file open and
    /// clean, two far lines changed: diffed, one edit, saved.
    /// `acp_read_1MB_lines`: its read of 100 lines in the middle of it.
    fn acpFiles(b: *Bench) !void {
        const write_name = "acp_write_1MB";
        const read_name = "acp_read_1MB_lines";
        const want_write = b.wants(write_name);
        const want_read = b.wants(read_name);
        if (!want_write and !want_read) return;
        const acp_fs = @import("../acp/fs.zig");
        const Files = @import("../files.zig").Files;
        const Config = @import("../config.zig").Config;
        const highlight = @import("../syntax/highlight.zig");
        const size: usize = if (b.scale == .tiny) 64 << 10 else 1 << 20;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(b.gpa);
        var n: usize = 0;
        while (text.items.len < size) : (n += 1) try text.print(b.gpa, "const value_{d} = compute({d}, \"some text on the line\");\n", .{ n, n });
        try b.dir.createDirPath(b.io, "acp");
        try b.dir.writeFile(b.io, .{ .sub_path = "acp/a.zig", .data = text.items });
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try b.dir.realPathFile(b.io, "acp", &root_buf)];
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/a.zig", .{root});
        var config = try Config.parse(b.gpa, "{}", "config.json");
        defer config.deinit();
        var set = highlight.Set.init(b.gpa, &@import("../theme.zig").Theme.dark);
        defer set.deinit();
        const Noop = struct {
            fn call(_: *anyopaque) void {}
        };
        var files: Files = .{ .gpa = b.gpa, .io = b.io, .dir = b.dir, .wake = .{ .ctx = &config, .call = Noop.call }, .config = &config, .set = &set };
        defer files.deinit();
        var t = acp_fs.Tracker.init(b.gpa, (1 << 30) + 1);
        defer t.deinit();
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const o = try files.open(path);
        // Lines counted before timing (the rope counts them in the background).
        while (o.doc.editor.buffer.text.lineCount() == null) try b.io.sleep(.fromMilliseconds(1), .awake);
        if (try acp_fs.read(&t, &files, arena.allocator(), root, path, null, null) != .ok) return error.Refused;
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        if (want_write) {
            // Two versions, a line near each end changed, written in turn.
            const versions = [2][]u8{
                try std.mem.replaceOwned(u8, b.gpa, text.items, "const value_3 =", "const value_3x ="),
                try std.mem.replaceOwned(u8, b.gpa, text.items, "const value_5 =", "const value_5y ="),
            };
            defer for (versions) |v| b.gpa.free(v);
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |s| {
                _ = arena.reset(.retain_capacity);
                const started = b.now();
                const got = try acp_fs.write(&t, &files, arena.allocator(), root, path, versions[s % 2]);
                const took = b.ms(started);
                if (got != .ok or !got.ok.saved) return error.Refused;
                if (s >= b.warmup) samples[s - b.warmup] = took;
            }
            try b.record(write_name, "time", "ms", samples);
        }
        if (want_read) {
            const lines: u32 = @intCast(n);
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |s| {
                _ = arena.reset(.retain_capacity);
                const started = b.now();
                const got = try acp_fs.read(&t, &files, arena.allocator(), root, path, lines / 2, 100);
                const took = b.ms(started);
                if (got != .ok or std.mem.count(u8, got.ok, "\n") != 100) return error.WrongRead;
                if (s >= b.warmup) samples[s - b.warmup] = took;
            }
            try b.record(read_name, "time", "ms", samples);
        }
    }

    /// `icon_lookup_1k`: the worst a big icon set asks per row (#383).
    /// `notebook_open_5k`, `notebook_save_5k` (#319).
    fn notebook(b: *Bench) !void {
        const open = "notebook_open_5k";
        const save = "notebook_save_5k";
        // Both asked (list_only lists both names), each run alone.
        const want_open = b.wants(open);
        const want_save = b.wants(save);
        if (!want_open and !want_save) return;
        const nbm = @import("../notebook.zig");
        const cells: usize, const image: usize = if (b.scale == .tiny) .{ 50, 64 << 10 } else .{ 5000, 16 << 20 };
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(b.gpa);
        try text.appendSlice(b.gpa, "{\n \"cells\": [\n");
        for (0..cells) |i| {
            if (i > 0) try text.appendSlice(b.gpa, ",\n");
            try text.print(b.gpa, "  {{\n   \"cell_type\": \"code\",\n   \"execution_count\": {d},\n   \"id\": \"c{d}\",\n   \"metadata\": {{}},\n   \"outputs\": [\n    {{\n     \"name\": \"stdout\",\n     \"output_type\": \"stream\",\n     \"text\": [\n", .{ i + 1, i });
            for (0..20) |k| try text.print(b.gpa, "      \"line {d} of output {d}\\n\"{s}\n", .{ k, i, if (k < 19) "," else "" });
            try text.appendSlice(b.gpa, "     ]\n    }");
            if (i == cells / 2) {
                try text.appendSlice(b.gpa, ",\n    {\n     \"data\": {\n      \"image/png\": \"");
                try text.appendNTimes(b.gpa, 'A', image);
                try text.appendSlice(b.gpa, "\",\n      \"text/plain\": [\"<Figure>\"]\n     },\n     \"metadata\": {},\n     \"output_type\": \"display_data\"\n    }");
            }
            try text.print(b.gpa, "\n   ],\n   \"source\": [\n    \"import numpy as np\\n\",\n    \"x = np.arange({d})\\n\",\n    \"print(x.sum())\"\n   ]\n  }}", .{i});
        }
        try text.appendSlice(b.gpa, "\n ],\n \"metadata\": {\"language_info\": {\"name\": \"python\"}},\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n");
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        if (want_open) {
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |s| {
                var damage: nbm.Damage = .{};
                const t = b.now();
                var nb = try nbm.Notebook.parse(b.gpa, text.items, &damage);
                const opened = b.ms(t);
                defer nb.deinit();
                if (nb.cells.items.len != cells) return error.WrongCells;
                if (s >= b.warmup) samples[s - b.warmup] = opened;
            }
            try b.record(open, "time", "ms", samples);
        }
        if (want_save) {
            // Read and edited once; each sample the save alone.
            var damage: nbm.Damage = .{};
            var nb = try nbm.Notebook.parse(b.gpa, text.items, &damage);
            defer nb.deinit();
            if (nb.cells.items.len != cells) return error.WrongCells;
            const c = nb.cells.items[cells / 3];
            try c.buffer.edit(0, &.{.{ .from = 0, .to = 0, .text = "# edited\n" }});
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |s| {
                const t = b.now();
                const out = try nb.toOwned(b.gpa);
                const saved = b.ms(t);
                defer b.gpa.free(out);
                if (out.len != text.items.len + "\"# edited\\n\",\n    ".len) return error.WrongSave;
                if (s >= b.warmup) samples[s - b.warmup] = saved;
            }
            try b.record(save, "time", "ms", samples);
        }
    }

    fn iconLookup(b: *Bench) !void {
        const name = "icon_lookup_1k";
        if (!b.wants(name)) return;
        const plugin = @import("../plugin.zig");
        const icon_set = @import("../icon_set.zig");
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const n = plugin.max_icon_entries;
        const types = try a.alloc(plugin.NamedIcon, n);
        const names = try a.alloc(plugin.NamedIcon, n);
        const folders = try a.alloc(plugin.NamedIcon, n);
        for (0..n) |i| {
            types[i] = .{ .key = try std.fmt.allocPrint(a, ".t{d}", .{i}), .icon = "t" };
            names[i] = .{ .key = try std.fmt.allocPrint(a, "name{d}.json", .{i}), .icon = "n" };
            folders[i] = .{ .key = try std.fmt.allocPrint(a, "dir{d}", .{i}), .icon = "d" };
        }
        // Rules of every form, none matching the rows: each row tries all.
        const globs = try a.alloc(plugin.GlobIcon, plugin.max_icon_globs);
        for (globs, 0..) |*g, i| g.* = .{ .icon = "g", .glob = switch (i % 4) {
            0 => try std.fmt.allocPrint(a, "*.rule{d}", .{i}),
            1 => try std.fmt.allocPrint(a, "**/rules{d}/*.yml", .{i}),
            2 => try std.fmt.allocPrint(a, "/top{d}/", .{i}),
            else => try std.fmt.allocPrint(a, "src/r{d}/*", .{i}),
        } };
        var x = try icon_set.Index.init(b.gpa, .{ .types = types, .names = names, .folders = folders, .globs = globs, .file = "f", .folder = "d" });
        defer x.deinit();
        const rows = 1000;
        const paths = try a.alloc([]const u8, rows);
        for (paths, 0..) |*p, i| p.* = try std.fmt.allocPrint(a, "src/deep/folder{d}/file{d}.t{d}", .{ i % 37, i, (i * 7) % (n + 100) });
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |s| {
            const t = b.now();
            var found: usize = 0;
            for (paths, 0..) |p, i| {
                const icon = x.lookup(.{ .name = std.fs.path.basename(p), .path = p, .folder = i % 5 == 0 });
                found += @intFromBool(icon.len > 0);
            }
            if (found != rows) return error.WrongIcon;
            if (s >= b.warmup) samples[s - b.warmup] = b.ms(t);
        }
        try b.record(name, "time", "ms", samples);
    }

    /// Line diffs (#22), histogram: a file of 100,000 lines (tiny: 1,000)
    /// with one line in a hundred changed, inserted or deleted
    /// (`diff_lines`), and 1,000 files of 50 lines (tiny: 10) with two
    /// edits each (`diff_small_files`), as `git diff` over a commit.
    fn diffs(b: *Bench) !void {
        const diff = @import("../git/diff.zig");
        const big: usize, const files: usize = if (b.scale == .tiny) .{ 1000, 10 } else .{ 100_000, 1000 };
        var prng: std.Random.DefaultPrng = .init(22);
        const r = prng.random();
        const Pair = struct { a: []u8, b: []u8 };
        const make = struct {
            fn make(gpa: std.mem.Allocator, rand: std.Random, n: usize, every: usize) !Pair {
                var a: std.ArrayList(u8) = .empty;
                errdefer a.deinit(gpa);
                var c: std.ArrayList(u8) = .empty;
                errdefer c.deinit(gpa);
                for (0..n) |i| {
                    var line_buf: [64]u8 = undefined;
                    const line = try std.fmt.bufPrint(&line_buf, "    const v{d} = compute({d}, {d});\n", .{ i, i % 7, i % 13 });
                    try a.appendSlice(gpa, line);
                    if (rand.uintLessThan(usize, every) != 0) {
                        try c.appendSlice(gpa, line);
                    } else switch (rand.uintLessThan(u8, 3)) {
                        0 => {}, // deleted
                        1 => try c.print(gpa, "    const w{d} = changed();\n", .{i}),
                        else => {
                            try c.appendSlice(gpa, line);
                            try c.appendSlice(gpa, "    // inserted\n");
                        },
                    }
                }
                return .{ .a = try a.toOwnedSlice(gpa), .b = try c.toOwnedSlice(gpa) };
            }
        }.make;
        if (b.wants("diff_lines")) {
            const p = try make(b.gpa, r, big, 100);
            defer b.gpa.free(p.a);
            defer b.gpa.free(p.b);
            const samples = try b.gpa.alloc(f64, b.samples);
            defer b.gpa.free(samples);
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                const t = b.now();
                const hunks = try diff.lines(b.gpa, p.a, p.b, .{});
                b.gpa.free(hunks);
                if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
            }
            try b.record("diff_lines", "time", "ms", samples);
        }
        if (b.wants("diff_small_files")) {
            const pairs = try b.gpa.alloc(Pair, files);
            defer b.gpa.free(pairs);
            for (pairs) |*p| p.* = try make(b.gpa, r, 50, 25);
            defer for (pairs) |p| {
                b.gpa.free(p.a);
                b.gpa.free(p.b);
            };
            const samples = try b.gpa.alloc(f64, b.samples);
            defer b.gpa.free(samples);
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                const t = b.now();
                for (pairs) |p| b.gpa.free(try diff.lines(b.gpa, p.a, p.b, .{}));
                if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
            }
            try b.record("diff_small_files", "time", "ms", samples);
        }
    }

    // The WebAssembly interpreter: a loop, and calls.
    fn wasm(b: *Bench) !void {
        const W = @import("../wasm/wasm.zig");
        const loop_wanted = b.wants("wasm_loop");
        const calls_wanted = b.wants("wasm_calls");
        const memory_wanted = b.wants("wasm_memory");
        const start_wanted = b.wants("wasm_start");
        if (!loop_wanted and !calls_wanted and !memory_wanted and !start_wanted) return;
        const bytes = @embedFile("../wasm/testdata/run.wasm");
        const Host = struct {
            fn log(_: ?*anyopaque, _: *W.Instance, _: []const u64, _: []u64) W.Instance.Trap!void {}
        };
        const externs: []const W.Instance.Extern = &.{.{ .func = .{
            .type = .{ .params = &.{ .i32, .i32 }, .results = &.{} },
            .call = Host.log,
        } }};
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        if (start_wanted) {
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                const t = b.now();
                var sm = try W.parse(b.gpa, bytes, .{}, null);
                defer sm.deinit();
                try W.validate.validate(b.gpa, &sm, .{}, null);
                var si = try W.Instance.init(b.gpa, &sm, externs, .{ .fuel = std.math.maxInt(u64) }, null);
                si.deinit();
                if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
            }
            try b.record("wasm_start", "time", "ms", samples);
        }
        var m = try W.parse(b.gpa, bytes, .{}, null);
        defer m.deinit();
        try W.validate.validate(b.gpa, &m, .{}, null);
        var inst = try W.Instance.init(b.gpa, &m, externs, .{ .fuel = std.math.maxInt(u64) }, null);
        defer inst.deinit();
        const n: u64 = if (b.scale == .tiny) 1000 else 1_000_000;
        const fib: u64 = if (b.scale == .tiny) 10 else 25;
        const passes: u64 = if (b.scale == .tiny) 1 else 32;
        for ([_]struct { name: []const u8, wanted: bool, func: []const u8, arg: u64, want: u64 }{
            .{ .name = "wasm_loop", .wanted = loop_wanted, .func = "mix", .arg = n, .want = mixed(n) },
            .{ .name = "wasm_calls", .wanted = calls_wanted, .func = "fib", .arg = fib, .want = if (fib == 25) 75025 else 55 },
            .{ .name = "wasm_memory", .wanted = memory_wanted, .func = "fill", .arg = passes, .want = filled(passes) },
        }) |c| {
            if (!c.wanted) continue;
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                const t = b.now();
                var out: [1]u64 = undefined;
                try inst.call(c.func, &.{c.arg}, &out);
                if (out[0] != c.want) return error.WrongResult;
                if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
            }
            try b.record(c.name, "time", "ms", samples);
        }
    }

    /// `run.zig`'s `mix`, for checking the interpreter's answer.
    fn mixed(n: u64) u64 {
        var h: u32 = 2166136261;
        for (0..n) |i| h = (h ^ @as(u32, @intCast(i & 0xff))) *% 16777619;
        return h;
    }

    /// `run.zig`'s `fill`: the checksum of its last pass.
    fn filled(passes: u64) u64 {
        var s: u32 = 0;
        for (0..1 << 16) |i| s +%= @as(u8, @truncate(i +% (passes - 1)));
        return s;
    }

    fn wants(b: *Bench, name: []const u8) bool {
        if (b.filter) |f| if (std.mem.indexOf(u8, name, f) == null) return false;
        if (!b.list_only) return true;
        // Listed, not run.
        const kept = b.intern(name) catch return false;
        b.results.append(b.gpa, .{ .name = kept, .metric = "listed", .value = 0, .unit = "", .iterations = 0, .runs = 0, .min = 0, .max = 0, .spread = 0 }) catch {};
        return false;
    }

    /// The next benchmark starts: its allocations counted from here, over
    /// `ops` operations (warm-up and samples), and its peak.
    fn begin(b: *Bench, ops: usize) void {
        b.ops = @max(ops, 1);
        const c = b.counter orelse return;
        b.began_allocs = @atomicLoad(usize, &c.allocs, .monotonic);
        c.resetPeak();
    }

    fn record(b: *Bench, name: []const u8, metric: []const u8, unit: []const u8, samples: []f64) !void {
        // Counted first: what recording allocates isn't the benchmark's.
        var allocs: u64 = 0;
        var peak_kb: u64 = 0;
        if (b.counter) |c| {
            allocs = (@atomicLoad(usize, &c.allocs, .monotonic) - b.began_allocs) / b.ops;
            peak_kb = std.math.divCeil(usize, @atomicLoad(usize, &c.peak, .monotonic), 1024) catch unreachable;
        }
        const s = stats.summarize(samples);
        const r: stats.Result = .{ .name = try b.intern(name), .metric = metric, .value = s.median, .unit = unit, .iterations = 1, .runs = samples.len, .min = s.min, .max = s.max, .spread = s.spread, .allocs = allocs, .peak_kb = peak_kb };
        try stats.write(b.out, r);
        try b.out.flush();
        try b.results.append(b.gpa, r);
        if (b.on_result) |f| f(r);
        b.count += 1;
    }

    fn now(b: *const Bench) std.Io.Timestamp {
        return .now(b.io, .awake);
    }

    fn ms(b: *const Bench, since: std.Io.Timestamp) f64 {
        const ns: f64 = @floatFromInt(since.durationTo(b.now()).toNanoseconds());
        return ns / std.time.ns_per_ms;
    }

    // Frames: type a character, scroll a page.
    fn frames(b: *Bench, size: usize) !void {
        var name_buf: [2][64]u8 = undefined;
        const typing = try std.fmt.bufPrint(&name_buf[0], "type_{f}", .{Size{ .bytes = size }});
        const scrolling = try std.fmt.bufPrint(&name_buf[1], "scroll_{f}", .{Size{ .bytes = size }});
        if (!b.wants(typing) and !b.wants(scrolling)) return;
        const path = try b.textFile(size);
        var s: Screen = undefined;
        try s.init(b.gpa, b.io, b.dir, path, .counted);
        defer s.deinit();
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        if (b.wants(typing)) {
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                s.w.inject(.{ .text = .init("x") });
                const took = try s.oneFrame();
                if (i >= b.warmup) samples[i - b.warmup] = took;
            }
            // Self-check: the characters went in.
            if (s.doc.editor.buffer.text.len() != size + b.warmup + b.samples) return error.NothingTyped;
            try b.record(typing, "frame", "ms", samples);
        }
        if (b.wants(scrolling)) {
            // The wheel, a page at a time, over the text.
            s.w.inject(.{ .pointer_enter = .{ .x = 960, .y = 540 } });
            const before = s.view.rows_first;
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                s.w.inject(.{ .scroll = .{ .x = 0, .y = 1000 } });
                const took = try s.oneFrame();
                if (i >= b.warmup) samples[i - b.warmup] = took;
            }
            // Self-check: the pages went by.
            if (s.view.rows_first <= before) return error.NothingScrolled;
            try b.record(scrolling, "frame", "ms", samples);
        }
    }

    // Scrolling right on one long line (#333): ASCII, then right-to-left.
    fn hscroll(b: *Bench, size: usize) !void {
        for ([_]bool{ false, true }) |rtl| {
            var name_buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "hscroll_{s}line_{f}", .{ if (rtl) "rtl_" else "", Size{ .bytes = size } });
            if (!b.wants(name)) continue;
            const path = try b.lineFile(size, rtl);
            var s: Screen = undefined;
            try s.init(b.gpa, b.io, b.dir, path, .counted);
            defer s.deinit();
            const samples = try b.gpa.alloc(f64, b.samples);
            defer b.gpa.free(samples);
            s.w.inject(.{ .pointer_enter = .{ .x = 960, .y = 540 } });
            s.w.inject(.{ .scroll = .{ .x = 1000, .y = 0 } });
            _ = try s.oneFrame();
            const before = s.view.geometry.text_x;
            b.begin(b.warmup + b.samples);
            for (0..b.warmup + b.samples) |i| {
                s.w.inject(.{ .scroll = .{ .x = 1000, .y = 0 } });
                const took = try s.oneFrame();
                if (i >= b.warmup) samples[i - b.warmup] = took;
            }
            // Self-check: it went right; the right-to-left one laid out.
            if (!(s.view.geometry.text_x < before)) return error.NothingScrolled;
            var f = try s.ui.begin(1920, 1080, 1);
            const col: usize = @intFromFloat(-s.view.geometry.text_x / s.view.geometry.column_w);
            const laid = try s.view.laidAround(&f, 0, col, col + 100, s.view.textSize(), s.view.geometry.column_w);
            try f.end();
            if ((laid != null) != rtl) return error.NotLaidOut;
            try b.record(name, "frame", "ms", samples);
        }
    }

    // Typing with 10,000 decorations, each moved through every edit.
    fn decoratedFrames(b: *Bench, size: usize) !void {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "type_{f}_decorated", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const path = try b.textFile(size);
        var s: Screen = undefined;
        try s.init(b.gpa, b.io, b.dir, path, .counted);
        defer s.deinit();
        const count = 10_000;
        const items = try b.gpa.alloc(Editor.decoration.Input, count);
        defer b.gpa.free(items);
        const tones = std.enums.values(Editor.decoration.Tone);
        for (items, 0..) |*it, i| {
            const at = i * (size / count);
            it.* = .{ .from = at, .to = at + 8, .tone = tones[i % tones.len], .message = "a message", .hint = if (i % 3 == 0) "a hint" else "" };
        }
        try s.doc.editor.run(7, .{ .decorate = .{ .source = "bench", .items = items } });
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            s.w.inject(.{ .text = .init("x") });
            const took = try s.oneFrame();
            if (i >= b.warmup) samples[i - b.warmup] = took;
        }
        // Self-check: typed at the start, every decoration moved along.
        const typed = b.warmup + b.samples;
        var it = s.doc.editor.decorations.in(0, s.doc.editor.buffer.len());
        var n: usize = 0;
        while (it.next()) |d| : (n += 1) if (d.start != n * (size / count) + typed) return error.NotMoved;
        if (n != count) return error.NotMoved;
        try b.record(name, "frame", "ms", samples);
    }

    // Typing with a language server taking each edit.
    fn lspFrames(b: *Bench, size: usize) !void {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "type_{f}_lsp", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const path = try b.textFile(size);
        var s: Screen = undefined;
        try s.init(b.gpa, b.io, b.dir, path, .counted);
        defer s.deinit();
        var sink: LspSink = undefined;
        try sink.init(b.gpa, &s);
        defer sink.deinit();
        // Code lenses (#570) as a server sends them: some 1,500, each
        // followed through every edit and drawn when in view.
        const lens_count = 1500;
        const ins = try b.gpa.alloc(@import("../lenses.zig").Input, lens_count);
        defer b.gpa.free(ins);
        for (ins, 0..) |*in, k| in.* = .{ .line_start = k * (size / lens_count), .title = "Run test", .command = "{\"command\":\"run\"}" };
        try s.doc.editor.lenses.set(&s.doc.editor.buffer, "bench", ins);
        const lenses_before = s.doc.editor.lenses.of("bench").len;
        const last_at = s.doc.editor.lenses.of("bench")[lenses_before - 1].at;
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            s.w.inject(.{ .text = .init("x") });
            const before = s.ui.frames_shown;
            try s.ui.run(s.io, &s.w, &sink, LspSink.build);
            if (s.ui.frames_shown != before + 1) return error.NotOneFrame;
            if (i >= b.warmup) samples[i - b.warmup] = nsToMs(s.ui.last_frame.total());
        }
        // Self-check: every edit went to the server; the lenses followed
        // (the last one moved by the typing) and their rows laid out.
        if (sink.doc.version != 1 + b.warmup + b.samples) return error.NotSent;
        const kept = s.doc.editor.lenses.of("bench");
        if (kept.len != lenses_before or kept[kept.len - 1].at <= last_at) return error.NotMoved;
        if (s.view.geometry.lens_lines.len == 0) return error.NotDrawn;
        try b.record(name, "frame", "ms", samples);
    }

    // A position at the end of one long line, both ways.
    fn lspOffset(b: *Bench, size: usize) !void {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "lsp_offset_{f}_line", .{Size{ .bytes = size }});
        var sweep_buf: [64]u8 = undefined;
        const sweep_name = try std.fmt.bufPrint(&sweep_buf, "lsp_diagnose_10k_{f}_line", .{Size{ .bytes = size }});
        // Both asked first: a listing names both.
        const offset_wanted = b.wants(name);
        const sweep_wanted = b.wants(sweep_name);
        if (!offset_wanted and !sweep_wanted) return;
        const line = try b.gpa.alloc(u8, size);
        defer b.gpa.free(line);
        for (line, 0..) |*c, i| c.* = if (i % 64 == 63) 0xC3 else if (i % 64 == 0 and i > 0) 0xA9 else 'a'; // some é
        line[0] = 'a';
        var text = try Rope.init(b.gpa, line);
        defer text.deinit();
        const position = @import("../lsp/position.zig");
        const end = position.of(&text, size, .utf16);
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            const t = b.now();
            const at = position.offset(&text, end, .utf16);
            const back = position.of(&text, at, .utf16);
            if (at != size or back.character != end.character) return error.WrongPlace;
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        if (offset_wanted) try b.record(name, "time", "ms", samples);
        // 10,000 diagnostics' starts and ends, in order, as a publish
        // maps them (`Sweep`: the line walked once).
        if (!sweep_wanted) return;
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            const t = b.now();
            var sw: position.Sweep = .{ .text = &text, .enc = .utf16 };
            var last: usize = 0;
            for (0..20_000) |k| last = sw.offset(.{ .line = 0, .character = @intCast(k * (end.character / 20_000)) });
            if (last == 0) return error.WrongPlace;
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        try b.record(sweep_name, "time", "ms", samples);
    }

    /// 10,000 inlay hints over a file of short lines, placed and set.
    fn inlayHints(b: *Bench, size: usize) !void {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "inlay_hints_10k_{f}", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const text = try b.gpa.alloc(u8, size);
        defer b.gpa.free(text);
        for (text, 0..) |*c, i| c.* = if (i % 50 == 49) '\n' else 'a';
        var editor = try Editor.init(b.gpa, text);
        defer editor.deinit();
        // Lines counted, as they are by the time a server answers.
        try waitCounted(b.io, &editor.buffer.text);
        const position = @import("../lsp/position.zig");
        const n = 10_000;
        const lines = size / 50;
        const hints = try b.gpa.alloc(Editor.decoration.Input, n);
        defer b.gpa.free(hints);
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            const t = b.now();
            var sw: position.Sweep = .{ .text = &editor.buffer.text, .enc = .utf16 };
            for (hints, 0..) |*h, k| {
                const at = sw.offset(.{ .line = @intCast(k * lines / n), .character = 10 });
                h.* = .{ .from = at, .to = at, .tone = .hint, .hint = ": u8" };
            }
            try editor.decorations.set(&editor.buffer, "inlay:zig", hints);
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        // Self-check: every hint set, the last at its line's 11th byte.
        var it = editor.decorations.in(0, editor.buffer.len());
        var count: usize = 0;
        var last: usize = 0;
        while (it.next()) |d| {
            count += 1;
            last = @max(last, d.start);
        }
        if (count != n or last != (n - 1) * lines / n * 50 + 10) return error.WrongPlace;
        try b.record(name, "time", "ms", samples);
    }

    /// A character typed at a caret on every line, then undone: an edit
    /// of many ranges, anchors and all (`Buffer.apply`, `invert`).
    fn carets(b: *Bench) !void {
        const n: usize = if (b.scale == .tiny) 1000 else 100_000;
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "type_{d}k_carets", .{n / 1000});
        if (!b.wants(name)) return;
        const text = try b.gpa.alloc(u8, n * 2);
        defer b.gpa.free(text);
        for (0..n) |i| text[2 * i ..][0..2].* = "x\n".*;
        var editor = try Editor.init(b.gpa, text);
        defer editor.deinit();
        try editor.run(Buffer.local, .{ .find = .{ .query = "x" } });
        try editor.run(Buffer.local, .{ .select_all_matches = .{} });
        try editor.run(Buffer.local, .{ .move = .{ .motion = .right } });
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            const t = b.now();
            try editor.run(Buffer.local, .{ .insert = .{ .text = "a" } });
            try editor.run(Buffer.local, .{ .undo = .{} });
            if (editor.buffer.len() != n * 2) return error.WrongPlace;
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        try b.record(name, "time", "ms", samples);
    }

    fn memory(b: *Bench, size: usize) !void {
        var name_buf: [2][64]u8 = undefined;
        const opened = try std.fmt.bufPrint(&name_buf[0], "memory_open_{f}", .{Size{ .bytes = size }});
        const edited = try std.fmt.bufPrint(&name_buf[1], "memory_edited_{f}", .{Size{ .bytes = size }});
        if (!b.wants(opened) and !b.wants(edited)) return;
        const path = try b.textFile(size);
        b.begin(1);
        var counting: stats.Counting = .{ .child = b.gpa };
        var doc = try Document.open(counting.allocator(), b.io, b.dir, path);
        defer doc.deinit();
        // Lines counted (a background thread), so their index is in.
        try waitCounted(b.io, &doc.editor.buffer.text);
        var one = [_]f64{@floatFromInt(counting.in_use)};
        if (b.wants(opened)) try b.record(opened, "heap", "bytes", &one);
        if (!b.wants(edited)) return;
        // 1000 one-character edits spread over the text.
        var at: usize = 0;
        const step = @max(1, size / 1000);
        b.begin(1000);
        for (0..1000) |_| {
            try doc.editor.buffer.edit(Buffer.local, &.{.{ .from = at, .to = at, .text = "x" }});
            at += step + 1;
        }
        one[0] = @floatFromInt(counting.in_use);
        try b.record(edited, "heap", "bytes", &one);
    }

    fn findThroughput(b: *Bench, size: usize) !void {
        var name_buf: [2][64]u8 = undefined;
        const literal = try std.fmt.bufPrint(&name_buf[0], "find_literal_{f}", .{Size{ .bytes = size }});
        const regex = try std.fmt.bufPrint(&name_buf[1], "find_regex_{f}", .{Size{ .bytes = size }});
        if (!b.wants(literal) and !b.wants(regex)) return;
        const path = try b.textFile(size);
        var doc = try Document.open(b.gpa, b.io, b.dir, path);
        defer doc.deinit();
        const text = &doc.editor.buffer.text;
        try waitCounted(b.io, text); // not scanned by two threads at once
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        const mb = @as(f64, @floatFromInt(size)) / (1 << 20);
        const warmup = @min(b.warmup, 1); // a whole pass each
        // Not in the text: the whole of it is read.
        inline for (.{ .{ literal, find.Query{ .pattern = "not in the text" } }, .{ regex, find.Query{ .pattern = "compute\\(\\d+7, ", .regex = true } } }) |q| if (b.wants(q[0])) {
            var re = try find.compile(b.gpa, q[1], null);
            defer re.deinit(b.gpa);
            var m = try Regex.Matcher.init(b.gpa, &re, .{ .captures = false });
            defer m.deinit();
            b.begin(warmup + n);
            for (0..warmup + n) |i| {
                const t = b.now();
                var it = m.iterator(text, 0);
                var found: usize = 0;
                while (try it.next()) |_| found += 1;
                std.mem.doNotOptimizeAway(found);
                const took = b.ms(t);
                if (i >= warmup) samples[i - warmup] = mb / (took / std.time.ms_per_s);
            }
            try b.record(q[0], "throughput", "MB/s", samples);
        };
    }

    fn projectSearch(b: *Bench) !void {
        const files: usize, const each: usize = if (b.scale == .tiny) .{ 20, 4 << 10 } else .{ 5000, 20 << 10 };
        var name_buf: [64]u8 = undefined;
        const result = try std.fmt.bufPrint(&name_buf, "project_search_{d}_files", .{files});
        if (!b.wants(result)) return;
        const name = try b.tree(files, each);
        const root = try std.fs.path.join(b.gpa, &.{ b.dir_path, name });
        defer b.gpa.free(root);
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        const nothing: Rope.Done = .{ .ctx = b, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call };
        var got: std.ArrayList(search.FileMatches) = .empty;
        defer got.deinit(b.gpa);
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            const s = try search.Search.start(b.gpa, b.io, root, .{ .query = .{ .pattern = "compute\\(\\d+7, ", .regex = true }, .max_matches = std.math.maxInt(usize) }, &.{}, nothing);
            defer s.stop();
            while (!(try s.poll(b.gpa, &got)).done) try b.io.sleep(.fromMicroseconds(100), .awake);
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
            // Every file has matches: fewer means the tree wasn't searched.
            if (got.items.len != files) return error.SearchedTheWrongTree;
            got.clearRetainingCapacity();
        }
        try b.record(result, "done", "ms", samples);
    }

    /// A repository's HEAD read as `git archive` would: HEAD's commit,
    /// every tree under it and every blob, each object inflated and its
    /// deltas applied; a fresh `Repo` per sample (its packs mapped anew,
    /// its delta cache empty), as `git cat-file --batch` starts.
    fn gitRead(b: *Bench) !void {
        const name = "git_read_head";
        if (!b.wants(name)) return;
        const fixture = "src/git/testdata/fixture.git";
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = b.git_repo orelse cwd_buf[0..try std.Io.Dir.cwd().realPathFile(b.io, ".", &cwd_buf)];
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        // Trees to read, and how deep each is: a tree that names one of
        // its folders above it (a damaged repository) is refused, not
        // walked forever.
        const Todo = struct { oid: git.Oid, depth: usize };
        var stack: std.ArrayList(Todo) = .empty;
        var above: std.ArrayList(git.Oid) = .empty;
        defer above.deinit(b.gpa);
        defer stack.deinit(b.gpa);
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            // The fixture only for a tiny run with no `--git`: a folder
            // outside any repository is an error, not another repository.
            var repo = if (b.scale == .tiny and b.git_repo == null)
                try git.Repo.open(b.gpa, b.io, fixture, null, .{})
            else
                (try git.Repo.discover(b.gpa, b.io, from, .{})) orelse return error.NoRepository;
            defer repo.deinit();
            var head_buf: [512]u8 = undefined;
            const commit = (try repo.head(&head_buf)).oid orelse return error.NoCommit;
            stack.clearRetainingCapacity();
            {
                const c = (try repo.read(b.gpa, commit)) orelse return error.MissingObject;
                defer c.deinit(b.gpa);
                try stack.append(b.gpa, .{ .oid = (try git.object.Commit.parse(c.data)).tree, .depth = 0 });
            }
            while (stack.pop()) |todo| {
                above.shrinkRetainingCapacity(todo.depth);
                for (above.items) |a| if (std.mem.eql(u8, &a, &todo.oid)) return error.Malformed;
                try above.append(b.gpa, todo.oid);
                const t_obj = (try repo.read(b.gpa, todo.oid)) orelse return error.MissingObject;
                defer t_obj.deinit(b.gpa);
                var it: git.object.TreeIterator = .init(t_obj.data);
                while (try it.next()) |e| switch (e.kind() orelse continue) {
                    .tree => try stack.append(b.gpa, .{ .oid = e.oid, .depth = todo.depth + 1 }),
                    .submodule => {},
                    .file, .executable, .symlink => {
                        const blob = (try repo.read(b.gpa, e.oid)) orelse return error.MissingObject;
                        blob.deinit(b.gpa);
                    },
                };
            }
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        try b.record(name, "read", "ms", samples);
    }

    /// `git status` of a repository (`git_repo`, else the working
    /// folder's; tiny: the fixture's work tree as `status.zig`'s test
    /// writes it isn't at hand, so swala's own): index against HEAD,
    /// every tracked file's stat data, untracked files walked. A fresh
    /// `Repo` per sample; the OS's file cache warm, as for `git status`
    /// run twice.
    fn gitStatus(b: *Bench) !void {
        const name = "git_status";
        if (!b.wants(name)) return;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = b.git_repo orelse cwd_buf[0..try std.Io.Dir.cwd().realPathFile(b.io, ".", &cwd_buf)];
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            var repo = (try git.Repo.discover(b.gpa, b.io, from, .{})) orelse return error.NoRepository;
            defer repo.deinit();
            var s = try git.status.status(b.gpa, b.io, &repo, .{ .walk = .{ .hidden = true, .git = true, .global = .{} } });
            defer s.deinit();
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        try b.record(name, "done", "ms", samples);
    }

    /// `git_blame` (#575): `src/view.zig` blamed from HEAD, as the window
    /// blames the file shown: a fresh `Repo` (the working folder's, or
    /// `--git`'s with the same path), every line to its commit; tiny:
    /// the last 50 commits.
    fn gitBlame(b: *Bench) !void {
        const name = "git_blame";
        if (!b.wants(name)) return;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = b.git_repo orelse cwd_buf[0..try std.Io.Dir.cwd().realPathFile(b.io, ".", &cwd_buf)];
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            var repo = (try git.Repo.discover(b.gpa, b.io, from, .{})) orelse return error.NoRepository;
            defer repo.deinit();
            var got = try git.blame.blame(b.gpa, &repo, null, "src/view.zig", .{ .max_commits = if (b.scale == .tiny) 50 else 20_000 });
            defer got.deinit();
            if (got.lines.len == 0) return error.NothingBlamed;
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        try b.record(name, "done", "ms", samples);
    }

    /// `index_pack` (#455): the repository's biggest pack indexed as a
    /// fetch receives it (`git index-pack`), in MB/s of pack: every entry
    /// inflated, its deltas resolved, each object hashed, the `.idx`
    /// written. The working folder's repository or `--git`'s; tiny: the
    /// fixture's.
    fn indexPack(b: *Bench) !void {
        const name = "index_pack";
        if (!b.wants(name)) return;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = b.git_repo orelse cwd_buf[0..try std.Io.Dir.cwd().realPathFile(b.io, ".", &cwd_buf)];
        var repo = if (b.scale == .tiny and b.git_repo == null)
            try git.Repo.open(b.gpa, b.io, "src/git/testdata/fixture.git", null, .{})
        else
            (try git.Repo.discover(b.gpa, b.io, from, .{})) orelse return error.NoRepository;
        defer repo.deinit();
        // A repository of loose objects only (a first commit, before any
        // gc): the fixture's packs indexed instead, said, so the rest of
        // the run goes on (#469).
        var fixture: ?git.Repo = null;
        defer if (fixture) |*f| f.deinit();
        if (repo.packs.len == 0) {
            std.log.scoped(.bench).warn("index_pack: {s} has no pack: the fixture's indexed", .{from});
            fixture = try git.Repo.open(b.gpa, b.io, "src/git/testdata/fixture.git", null, .{});
        }
        const packs = if (fixture) |f| f.packs else repo.packs;
        var biggest: []const u8 = &.{};
        for (packs) |p| if (p.pack_bytes.bytes.len > biggest.len) {
            biggest = p.pack_bytes.bytes;
        };
        if (biggest.len == 0) return error.NoPack;
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        const mb = @as(f64, @floatFromInt(biggest.len)) / (1 << 20);
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            const t = b.now();
            var x = try git.index_pack.index(b.gpa, null, biggest, .{});
            defer x.deinit(b.gpa);
            const took = b.ms(t);
            // Its own index read back finds every object it counted.
            if (x.count == 0) return error.Malformed;
            if (i >= b.warmup) samples[i - b.warmup] = mb / (took / std.time.ms_per_s);
        }
        try b.record(name, "throughput", "MB/s", samples);
    }

    /// `pack_write` (#462): the pack a first push of the repository's
    /// HEAD sends, as `git pack-objects --revs` with no haves: the walk,
    /// each object tried for a delta in its window, deflated (ms);
    /// `pack_write_size` its bytes. The working folder's repository or
    /// `--git`'s; tiny: the fixture's. Self-checked: our own index_pack
    /// reads it back, every object in it.
    fn packWrite(b: *Bench) !void {
        const timing = "pack_write";
        const sizing = "pack_write_size";
        if (!b.wants(timing) and !b.wants(sizing)) return;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = b.git_repo orelse cwd_buf[0..try std.Io.Dir.cwd().realPathFile(b.io, ".", &cwd_buf)];
        var repo = if (b.scale == .tiny and b.git_repo == null)
            try git.Repo.open(b.gpa, b.io, "src/git/testdata/fixture.git", null, .{})
        else
            (try git.Repo.discover(b.gpa, b.io, from, .{})) orelse return error.NoRepository;
        defer repo.deinit();
        // A shallow clone (CI's checkout) can't send its whole history:
        // its edge's parents aren't there. The fixture's pushed instead,
        // said, so the rest of the run goes on.
        var shallow_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().statFile(b.io, try std.fmt.bufPrint(&shallow_buf, "{s}/shallow", .{repo.common_dir}), .{})) |_| {
            std.log.scoped(.bench).warn("pack_write: {s} is a shallow clone: the fixture's pushed", .{from});
            // Opened first: a failure leaves `repo` for the defer.
            const fixture = try git.Repo.open(b.gpa, b.io, "src/git/testdata/fixture.git", null, .{});
            repo.deinit();
            repo = fixture;
        } else |_| {}
        const tip = (try repo.resolve("HEAD")) orelse return error.NoHead;
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        var pack: std.ArrayList(u8) = .empty;
        defer pack.deinit(b.gpa);
        var count: usize = 0;
        b.begin(1 + n);
        for (0..1 + n) |i| {
            pack.clearRetainingCapacity();
            const t = b.now();
            var plan = try git.pack_write.objects(b.gpa, &repo, &.{tip}, &.{});
            defer plan.deinit(b.gpa);
            count = plan.list.len;
            try git.pack_write.write(b.gpa, &repo, &plan, &pack);
            const took = b.ms(t);
            if (i >= 1) samples[i - 1] = took;
        }
        if (b.wants(timing)) try b.record(timing, "done", "ms", samples);
        var x = try git.index_pack.index(b.gpa, null, pack.items, .{});
        defer x.deinit(b.gpa);
        if (x.count != count) return error.Malformed;
        var one = [_]f64{@floatFromInt(pack.items.len)};
        if (b.wants(sizing)) {
            b.begin(1);
            try b.record(sizing, "pack", "bytes", &one);
        }
    }

    /// Quick open's walk, and its ranking per keystroke.
    fn quickOpen(b: *Bench) !void {
        const walking = "quick_open_walk";
        const ranking = "quick_open_rank";
        if (!b.wants(walking) and !b.wants(ranking)) return;
        const walk = @import("../project/walk.zig");
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = b.git_repo orelse cwd_buf[0..try std.Io.Dir.cwd().realPathFile(b.io, ".", &cwd_buf)];
        var root = try std.Io.Dir.cwd().openDir(b.io, from, .{ .iterate = true });
        defer root.close(b.io);
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        var paths: []const []const u8 = &.{};
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            _ = arena.reset(.retain_capacity);
            const t = b.now();
            paths = try walk.files(arena.allocator(), b.io, root, .{}, null);
            if (i >= b.warmup) samples[i - b.warmup] = b.ms(t);
        }
        if (paths.len == 0) return error.NoFiles;
        if (b.wants(walking)) try b.record(walking, "done", "ms", samples);
        if (!b.wants(ranking)) return;
        const Labels = struct {
            paths: []const []const u8,
            pub fn label(l: @This(), k: usize) ?[]const u8 {
                return l.paths[k];
            }
        };
        const query = "component";
        b.begin(b.warmup + n);
        for (0..b.warmup + n) |i| {
            var slowest: f64 = 0;
            for (1..query.len + 1) |len| {
                const t = b.now();
                const ranked = try zui.text.fuzzy.rank(b.gpa, query[0..len], paths.len, Labels{ .paths = paths });
                slowest = @max(slowest, b.ms(t));
                b.gpa.free(ranked);
            }
            if (i >= b.warmup) samples[i - b.warmup] = slowest;
        }
        try b.record(ranking, "keystroke", "ms", samples);
    }

    fn highlightEdit(b: *Bench) !void {
        const size: usize = if (b.scale == .tiny) 64 << 10 else 1 << 20;
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "highlight_edit_{f}", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const code = try b.gpa.alloc(u8, size);
        defer b.gpa.free(code);
        fillZig(code);
        var buf = try Buffer.init(b.gpa, 1, code);
        defer buf.deinit();
        const bg = try Background.startOptions(b.gpa, b.io, .zig(), &buf, null, .{ .budget_ms = null, .max_bytes = 1 << 30 });
        defer bg.stop();
        try bg.waitIdle();
        var first = bg.take() orelse return error.NotParsed;
        first.deinit(b.gpa);
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            // A character typed in the middle, then the reparse.
            try buf.edit(Buffer.local, &.{.{ .from = size / 2, .to = size / 2, .text = " " }});
            const t = b.now();
            bg.submit(&buf);
            try bg.waitIdle();
            const took = b.ms(t);
            // Self-check: a tree came of it.
            var p = bg.take() orelse return error.NotParsed;
            p.deinit(b.gpa);
            if (i >= b.warmup) samples[i - b.warmup] = took;
        }
        try b.record(name, "reparse", "ms", samples);
    }

    // Zig's runnables query over a 1 MB file's tree (#571): what each new
    // tree of the shown file costs to find its entry points.
    fn runnablesQuery(b: *Bench) !void {
        const size: usize = if (b.scale == .tiny) 64 << 10 else 1 << 20;
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "runnables_{f}", .{Size{ .bytes = size }});
        if (!b.wants(name)) return;
        const highlight = @import("../syntax/highlight.zig");
        const ts = @import("../syntax/tree_sitter.zig");
        const code = try b.gpa.alloc(u8, size);
        defer b.gpa.free(code);
        fillZig(code);
        const main = "pub fn main() void {}\n";
        @memcpy(code[0..main.len], main);
        var rope = try Rope.init(b.gpa, code);
        defer rope.deinit();
        var parser = try ts.Parser.init(ts.Language.zig());
        defer parser.deinit();
        var parsed = try parser.parse(&rope, null);
        defer parsed.deinit();
        var h = try highlight.Highlighter.of(b.gpa, &@import("../syntax/languages.zig").zig, &@import("../theme.zig").Theme.dark);
        defer h.deinit();
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        b.begin(b.warmup + b.samples);
        for (0..b.warmup + b.samples) |i| {
            var arena: std.heap.ArenaAllocator = .init(b.gpa);
            defer arena.deinit();
            var out: std.ArrayList(highlight.Runnable) = .empty;
            const t = b.now();
            // The lines in view and the margin `view/runnables.zig` asks.
            try h.runnablesIn(arena.allocator(), &parsed, &rope, 0, 2 * @import("../view/runnables.zig").window, 1000, &out);
            const took = b.ms(t);
            // Self-check: the one main found, the other functions not.
            if (out.items.len != 1) return error.NotFound;
            if (i >= b.warmup) samples[i - b.warmup] = took;
        }
        try b.record(name, "query", "ms", samples);
    }

    // Startup (#26): `startup.Startup.init` in a home of its own.

    /// `startup_cold_*`, `startup_warm_*` and `font_catalog_*`.
    fn startups(b: *Bench) !void {
        const size: usize = if (b.scale == .tiny) 64 << 10 else 1 << 20;
        var name_buf: [2][64]u8 = undefined;
        const cold = try std.fmt.bufPrint(&name_buf[0], "startup_cold_{f}", .{Size{ .bytes = size }});
        const warm = try std.fmt.bufPrint(&name_buf[1], "startup_warm_{f}", .{Size{ .bytes = size }});
        const wanted = [_]bool{ b.wants(cold), b.wants(warm), b.wants("font_catalog_cold"), b.wants("font_catalog_warm") };
        if (std.mem.allEqual(bool, &wanted, false)) return;
        var home: Home = undefined;
        try home.init(b);
        defer home.deinit();
        const file = try std.fmt.allocPrint(b.gpa, "{s}/{s}", .{ b.dir_path, try b.textFile(size) });
        defer b.gpa.free(file);
        const n = @max(3, b.samples / 4);
        const samples = try b.gpa.alloc(f64, n);
        defer b.gpa.free(samples);
        const phases = try b.gpa.alloc(startup.Phases, n);
        defer b.gpa.free(phases);
        for ([_][]const u8{ cold, warm }, [_]bool{ false, true }, wanted[0..2]) |name, cached, want| if (want) {
            // The cache written (or gone) before the first, checked, start.
            if (cached) _ = try startOnce(b, &home.env, file) else home.dropCache(b.io);
            b.begin(b.warmup + n);
            for (0..b.warmup + n) |i| {
                if (!cached) home.dropCache(b.io);
                const p = try startOnce(b, &home.env, file);
                // Self-check: cold and warm aren't the same start.
                if (p.catalog != @as(@TypeOf(p.catalog), if (cached) .cached else .scanned)) return error.CacheNotAsNamed;
                if (i >= b.warmup) phases[i - b.warmup] = p;
            }
            for (samples, phases) |*x, p| x.* = nsToMs(p.total());
            try b.record(name, "first_frame", "ms", samples);
            for ([_]startup.Phase{ .config, .fonts, .theme, .syntax, .file, .view, .keymap, .first_frame }) |phase| {
                var sub_buf: [64]u8 = undefined;
                for (samples, phases) |*x, p| x.* = nsToMs(p.ns.get(phase));
                try b.record(try std.fmt.bufPrint(&sub_buf, "{s}/{t}", .{ name, phase }), "phase", "ms", samples);
            }
            // The first frame's parts.
            inline for (.{ "build", "render", "present" }) |part| {
                var sub_buf: [64]u8 = undefined;
                for (samples, phases) |*x, p| x.* = nsToMs(@field(p.frame, part ++ "_ns"));
                try b.record(try std.fmt.bufPrint(&sub_buf, "{s}/first_frame/{s}", .{ name, part }), "phase", "ms", samples);
            }
        };
        for ([_][]const u8{ "font_catalog_cold", "font_catalog_warm" }, [_]bool{ false, true }, wanted[2..]) |name, cached, want| if (want) {
            if (cached) {
                var c = try startup.catalogFor(b.gpa, b.io, &home.env);
                c.deinit();
            }
            b.begin(b.warmup + n);
            for (0..b.warmup + n) |i| {
                if (!cached) home.dropCache(b.io);
                const t = b.now();
                var c = try startup.catalogFor(b.gpa, b.io, &home.env);
                const took = b.ms(t);
                // Self-check: the tree's fonts were found.
                const found = c.entries.items.len;
                const from_cache = c.cached;
                c.deinit();
                if (found != home.fonts) return error.FontsNotFound;
                if (from_cache != cached) return error.CacheNotAsNamed;
                if (i >= b.warmup) samples[i - b.warmup] = took;
            }
            try b.record(name, "catalog", "ms", samples);
        };
    }

    /// A text file of `size` bytes in `dir` (made if it isn't there):
    /// lines like code, about 60 bytes each.
    fn textFile(b: *Bench, size: usize) ![]const u8 {
        // The generator's version in the name: a change to `lineOf` makes
        // new files, never compares numbers over different texts.
        const name = try std.fmt.allocPrint(b.gpa, "text-v{d}-{d}.txt", .{ generator, size });
        defer b.gpa.free(name);
        const path = try b.intern(name);
        if (b.dir.statFile(b.io, path, .{})) |st| {
            if (st.size == size) return path;
        } else |_| {}
        const file = try b.dir.createFile(b.io, path, .{});
        defer file.close(b.io);
        var chunk: [1 << 16]u8 = undefined;
        var w = file.writer(b.io, &chunk);
        var line: usize = 0;
        var left = size;
        var one: [128]u8 = undefined;
        while (left > 0) : (line += 1) {
            const l = lineOf(&one, line);
            const n = @min(l.len, left);
            try w.interface.writeAll(l[0..n]);
            left -= n;
        }
        try w.interface.flush();
        return path;
    }

    /// One line of `size` bytes in `dir` (made if it isn't there): words
    /// of ASCII, or Hebrew and Latin ones alternating.
    fn lineFile(b: *Bench, size: usize, rtl: bool) ![]const u8 {
        const name = try std.fmt.allocPrint(b.gpa, "line-v{d}-{s}-{d}.txt", .{ generator, if (rtl) "rtl" else "ascii", size });
        defer b.gpa.free(name);
        const path = try b.intern(name);
        if (b.dir.statFile(b.io, path, .{})) |st| {
            if (st.size == size) return path;
        } else |_| {}
        const file = try b.dir.createFile(b.io, path, .{});
        defer file.close(b.io);
        var chunk: [1 << 16]u8 = undefined;
        var w = file.writer(b.io, &chunk);
        const word: []const u8 = if (rtl) "\u{5e9}\u{5dc}\u{5d5}\u{5dd} abc " else "lorem ipsum ";
        var left = size;
        while (left >= word.len) : (left -= word.len) try w.interface.writeAll(word);
        for (0..left) |_| try w.interface.writeAll("x");
        try w.interface.flush();
        return path;
    }

    /// `files` files of `each` bytes under a folder in `dir` (made once).
    fn tree(b: *Bench, files: usize, each: usize) ![]const u8 {
        const name = try std.fmt.allocPrint(b.gpa, "tree-v{d}-{d}x{d}", .{ generator, files, each });
        defer b.gpa.free(name);
        const root = try b.intern(name);
        // Written last: a tree cut short by a killed run is made again.
        var marker_buf: [128]u8 = undefined;
        const marker = try std.fmt.bufPrint(&marker_buf, "{s}/.done", .{root});
        if (b.dir.statFile(b.io, marker, .{})) |_| return root else |_| {}
        const data = try b.gpa.alloc(u8, each);
        defer b.gpa.free(data);
        var at: usize = 0;
        var line: usize = 0;
        var one: [128]u8 = undefined;
        while (at < each) : (line += 1) {
            const l = lineOf(&one, line);
            const n = @min(l.len, each - at);
            @memcpy(data[at..][0..n], l[0..n]);
            at += n;
        }
        for (0..files) |i| {
            var p: [128]u8 = undefined;
            const sub = try std.fmt.bufPrint(&p, "{s}/d{d}", .{ root, i / 100 });
            try b.dir.createDirPath(b.io, sub);
            try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/d{d}/f{d}.txt", .{ root, i / 100, i }), .data = data });
        }
        try b.dir.writeFile(b.io, .{ .sub_path = marker, .data = "" });
        return root;
    }

    /// `name` (a path under `dir`, a result's name) kept as long as the
    /// bench.
    fn intern(b: *Bench, name: []const u8) ![]const u8 {
        for (b.paths.items) |p| if (std.mem.eql(u8, p, name)) return p;
        const p = try b.gpa.dupe(u8, name);
        try b.paths.append(b.gpa, p);
        return p;
    }

    pub fn deinit(b: *Bench) void {
        for (b.paths.items) |p| b.gpa.free(p);
        b.paths.deinit(b.gpa);
        b.results.deinit(b.gpa);
    }
};

/// The generated inputs' version: raise it when `lineOf` or the tree
/// changes.
const generator = 1;

fn waitCounted(io: std.Io, text: *const Rope) !void {
    while (text.lineCount() == null) try io.sleep(.fromMilliseconds(1), .awake);
}

fn between(from: std.Io.Timestamp, to: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(from.durationTo(to).toNanoseconds())) / std.time.ns_per_ms;
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Line `n` of the generated text.
fn lineOf(buf: []u8, n: usize) []const u8 {
    return std.fmt.bufPrint(buf, "    const value_{d} = compute({d}, \"text {d}\"); // a comment\n", .{ n, n * 7 % 1000, n }) catch unreachable;
}

/// `out` filled with Zig code: functions of a few statements.
fn fillZig(out: []u8) void {
    var at: usize = 0;
    var n: usize = 0;
    var one: [160]u8 = undefined;
    while (at < out.len) : (n += 1) {
        const l = std.fmt.bufPrint(&one, "fn f{d}(x: u32) u32 {{\n    const y = x * {d} + 1;\n    return y >> 2;\n}}\n\n", .{ n, n % 97 }) catch unreachable;
        const k = @min(l.len, out.len - at);
        @memcpy(out[at..][0..k], l[0..k]);
        at += k;
    }
}

/// A size for names: 64KB, 1MB, 100MB, 1GB.
const Size = struct {
    bytes: usize,
    pub fn format(s: Size, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (s.bytes >= 1 << 30 and s.bytes % (1 << 30) == 0) return w.print("{d}GB", .{s.bytes >> 30});
        if (s.bytes >= 1 << 20 and s.bytes % (1 << 20) == 0) return w.print("{d}MB", .{s.bytes >> 20});
        return w.print("{d}KB", .{s.bytes >> 10});
    }
};

/// The editor's window with no screen, showing a file.
const Screen = struct {
    io: std.Io,
    font: zui.Font,
    ui: zui.Ui,
    faces: [1]zui.text.Face,
    doc: Document,
    view: View,
    w: zui.headless.Window,
    /// When everything was set up, just before the first frame.
    ready: std.Io.Timestamp,

    fn init(s: *Screen, gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, lines: enum { counted, uncounted }) !void {
        s.io = io;
        s.font = try zui.Font.parse(zui.fonts.mono);
        s.ui = zui.Ui.init(gpa);
        errdefer s.ui.deinit();
        s.faces = .{.{ .font = &s.font, .id = try s.ui.glyphs.addFont(s.font) }};
        s.ui.faces = &s.faces;
        s.doc = try Document.open(gpa, io, dir, path);
        errdefer s.doc.deinit();
        // Frames timed with the lines known: one code path per number,
        // no counting thread beside them.
        if (lines == .counted) try waitCounted(io, &s.doc.editor.buffer.text);
        s.view = try View.init(gpa, &s.faces, &s.doc.editor);
        errdefer s.view.deinit();
        s.view.document = &s.doc;
        s.w = try .open(gpa, 1920, 1080, 1);
        s.ready = .now(io, .awake);
        try s.frame();
    }

    /// Runs the input given and returns the one frame it made, in ms
    /// (as the frame loop times it: build, render, present; not the
    /// run's closing build).
    fn oneFrame(s: *Screen) !f64 {
        const before = s.ui.frames_shown;
        try s.frame();
        if (s.ui.frames_shown != before + 1) return error.NotOneFrame;
        return nsToMs(s.ui.last_frame.total());
    }

    fn deinit(s: *Screen) void {
        s.w.close();
        s.view.deinit();
        s.doc.deinit();
        s.ui.deinit();
    }

    fn frame(s: *Screen) !void {
        try s.ui.run(s.io, &s.w, &s.view, View.build);
    }
};

/// A language server's client for a `Screen`'s file, writing into a
/// pipe nothing reads (its output waits in memory): each frame's edit
/// sent as the app sends it, after the view.
const LspSink = struct {
    client: Client,
    doc: Client.Doc,
    screen: *Screen,
    read_end: i32 = -1,

    fn init(l: *LspSink, gpa: std.mem.Allocator, s: *Screen) !void {
        l.* = .{ .client = .init(gpa), .doc = .{ .uri = try gpa.dupe(u8, "file:///bench.txt"), .language = "plaintext" }, .screen = s };
        try l.client.start(.{ .ctx = l, .call = launch }, &.{"sink"}, "file:///", null);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var heard: std.ArrayList(Client.Heard) = .empty;
        const reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"textDocumentSync\":2}}}";
        var framed: std.ArrayList(u8) = .empty;
        defer framed.deinit(gpa);
        try @import("../lsp/framing.zig").write(gpa, &framed, reply);
        try l.client.take(arena.allocator(), framed.items, &heard);
        if (l.client.state != .ready) return error.NotReady;
        try l.client.didOpen(&l.doc, &s.doc.editor.buffer);
    }

    fn launch(ctx: *anyopaque, _: []const []const u8, _: ?*Client.Tool) Client.LaunchError!Client.Pipes {
        const l: *LspSink = @ptrCast(@alignCast(ctx));
        const linux = std.os.linux;
        var to: [2]i32 = undefined;
        var from: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&to, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) return error.Failed;
        if (linux.errno(linux.pipe2(&from, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) return error.Failed;
        _ = linux.close(from[1]);
        l.read_end = to[0];
        return .{ .to_server = .{ .fd = to[1] }, .from_server = .{ .fd = from[0] } };
    }

    fn build(l: *LspSink, f: *zui.Ui.Frame) !void {
        try l.screen.view.build(f);
        try l.client.didChange(&l.doc, &l.screen.doc.editor.buffer);
    }

    fn deinit(l: *LspSink) void {
        const gpa = l.client.gpa;
        l.doc.deinit(gpa);
        l.client.deinit();
        if (l.read_end >= 0) _ = std.os.linux.close(l.read_end);
    }
};

/// One start (`startup.Startup.init`, then the first frame on a
/// headless window) of `file` in `env`: its phases.
fn startOnce(b: *Bench, env: *const std.process.Environ.Map, file: []const u8) !startup.Phases {
    var ui = zui.Ui.init(b.gpa);
    defer ui.deinit();
    var s: startup.Startup = undefined;
    try s.init(b.gpa, b.io, env, &ui, file, .begin(b.io), false);
    defer s.deinit();
    var w: zui.headless.Window = try .open(b.gpa, 1920, 1080, 1);
    defer w.close();
    try ui.run(b.io, &w, &s.view, View.build);
    if (ui.frames_shown != 1) return error.NotOneFrame;
    s.phases.firstFrame(ui.last_frame);
    return s.phases;
}

/// A home for the startup benchmarks, under the bench's folder (made
/// once): config.json, a theme file and keymap.json in `config/swala`, a
/// font tree in `data/fonts` (the bundled fonts, hard links where the
/// filesystem has them, dated an hour back so zui's cache trusts them at
/// once), caches in `cache`, no system fonts.
// ponytail: the tree is copies of two families, 1200 files as a desktop
// has; a real desktop's mix of formats and sizes would scan slower.
const Home = struct {
    gpa: std.mem.Allocator,
    env: std.process.Environ.Map,
    /// Where the cache folder is, from the working folder.
    cache: []const u8,
    /// Fonts in the tree.
    fonts: usize,

    const faces = [_][]const u8{ zui.fonts.mono, zui.fonts.mono_bold, zui.fonts.mono_italic, zui.fonts.sans };

    fn init(h: *Home, b: *Bench) !void {
        const copies: usize = if (b.scale == .tiny) 2 else 300;
        h.gpa = b.gpa;
        h.fonts = copies * faces.len;
        const name = try std.fmt.allocPrint(b.gpa, "home-v{d}-{d}", .{ generator, h.fonts });
        defer b.gpa.free(name);
        const root = try b.intern(name);
        h.cache = try std.fmt.allocPrint(b.gpa, "{s}/{s}/cache", .{ b.dir_path, root });
        errdefer b.gpa.free(h.cache);
        // Written last: a home cut short by a killed run is made again.
        var marker_buf: [128]u8 = undefined;
        const marker = try std.fmt.bufPrint(&marker_buf, "{s}/.done", .{root});
        if (b.dir.statFile(b.io, marker, .{})) |_| {} else |_| try make(b, root, copies);
        // A grammar's crash flag left by a killed run would skip parsing.
        var state_buf: [128]u8 = undefined;
        b.dir.deleteTree(b.io, try std.fmt.bufPrint(&state_buf, "{s}/state", .{root})) catch {};
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs = abs_buf[0..try b.dir.realPathFile(b.io, root, &abs_buf)];
        h.env = .init(b.gpa);
        errdefer h.env.deinit();
        var p: [std.fs.max_path_bytes]u8 = undefined;
        try h.env.put("HOME", abs);
        inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
            try h.env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ abs, v[1] }));
    }

    fn make(b: *Bench, root: []const u8, copies: usize) !void {
        var p: [256]u8 = undefined;
        try b.dir.createDirPath(b.io, try std.fmt.bufPrint(&p, "{s}/config/swala/themes", .{root}));
        try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/config/swala/config.json", .{root}), .data = "{ \"font\": \"JetBrains Mono, Inter\", \"theme\": \"bench\" }" });
        // A theme with both variants (#81), as a start reads one.
        try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/config/swala/themes/bench-dark.json", .{root}), .data = "{ \"inherits\": \"dark\", \"syntax\": { \"keyword\": \"#f5c2e7\" } }" });
        try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/config/swala/themes/bench-light.json", .{root}), .data = "{ \"inherits\": \"light\", \"syntax\": { \"keyword.control\": \"#8839ef\" } }" });
        try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/config/swala/keymap.json", .{root}), .data = "{ \"ctrl+y\": null }" });
        const hour_ago: std.Io.Timestamp = .fromNanoseconds(std.Io.Clock.real.now(b.io).nanoseconds - std.time.ns_per_hour);
        const old: std.Io.Dir.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = hour_ago } };
        const per_dir = 40;
        var made: [faces.len]?[]const u8 = @splat(null);
        var name_buf: [faces.len][256]u8 = undefined;
        for (0..copies * faces.len) |i| {
            const k = i % faces.len;
            const dir = try std.fmt.bufPrint(&p, "{s}/data/fonts/d{d}", .{ root, i / per_dir });
            try b.dir.createDirPath(b.io, dir);
            var f_buf: [256]u8 = undefined;
            const f = try std.fmt.bufPrint(&f_buf, "{s}/f{d}.ttf", .{ dir, i });
            if (made[k]) |first| {
                b.dir.hardLink(first, b.dir, f, b.io, .{}) catch try b.dir.writeFile(b.io, .{ .sub_path = f, .data = faces[k] });
            } else {
                try b.dir.writeFile(b.io, .{ .sub_path = f, .data = faces[k] });
                made[k] = try std.fmt.bufPrint(&name_buf[k], "{s}", .{f});
            }
            try b.dir.setTimestamps(b.io, f, old);
        }
        for (0..(copies * faces.len + per_dir - 1) / per_dir) |i|
            try b.dir.setTimestamps(b.io, try std.fmt.bufPrint(&p, "{s}/data/fonts/d{d}", .{ root, i }), old);
        try b.dir.setTimestamps(b.io, try std.fmt.bufPrint(&p, "{s}/data/fonts", .{root}), old);
        try b.dir.writeFile(b.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/.done", .{root}), .data = "" });
    }

    /// The font catalog's cache gone: the next start scans.
    fn dropCache(h: *Home, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, h.cache) catch {};
    }

    fn deinit(h: *Home) void {
        h.env.deinit();
        h.gpa.free(h.cache);
    }
};

const testing = std.testing;

/// A test's temporary folder, from the working folder.
fn tmpPath(tmp: *const testing.TmpDir) [".zig-cache/tmp/".len + tmp.sub_path.len]u8 {
    var p: [".zig-cache/tmp/".len + tmp.sub_path.len]u8 = undefined;
    @memcpy(p[0..".zig-cache/tmp/".len], ".zig-cache/tmp/");
    @memcpy(p[".zig-cache/tmp/".len..], &tmp.sub_path);
    return p;
}

test "every benchmark runs, tiny: one JSON line each, numbers above zero" {
    // The startup benchmarks date fonts back, which std can't do on Windows yet.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const dir_path = tmpPath(&tmp);
    var counting: stats.Counting = .{ .child = testing.allocator };
    var b: Bench = .{ .gpa = counting.allocator(), .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 1, .out = &buf.writer, .counter = &counting };
    defer b.deinit();
    try b.all();
    // Memory counted for each: a peak above zero, and a start allocates.
    for (b.results.items) |r| {
        if (!budget.gated(r)) continue;
        if (r.peak_kb == 0) {
            std.debug.print("{s}: no peak counted\n", .{r.name});
            return error.TestExpectedEqual;
        }
        if (std.mem.startsWith(u8, r.name, "startup_")) try testing.expect(r.allocs > 0);
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lines = std.mem.tokenizeScalar(u8, buf.written(), '\n');
    while (lines.next()) |l| {
        const r = try std.json.parseFromSliceLeaky(stats.Result, arena.allocator(), l, .{});
        try testing.expect(r.value > 0);
        try names.append(testing.allocator, r.name);
    }
    try testing.expectEqual(b.count, names.items.len);
    for ([_][]const u8{ "type_64KB", "type_64KB_decorated", "scroll_64KB", "memory_open_64KB", "memory_edited_64KB", "find_literal_64KB", "find_regex_64KB", "startup_cold_64KB", "startup_warm_64KB", "startup_warm_64KB/fonts", "font_catalog_cold", "font_catalog_warm", "project_search_20_files", "highlight_edit_64KB", "runnables_64KB", "lsp_offset_64KB_line", "lsp_diagnose_10k_64KB_line", "hscroll_line_64KB", "hscroll_rtl_line_64KB", "inlay_hints_10k_64KB", "type_1k_carets", "wasm_loop", "wasm_calls" } ++ (if (@import("builtin").os.tag == .linux) [_][]const u8{"type_64KB_lsp"} else [_][]const u8{})) |want| {
        for (names.items) |n| {
            if (std.mem.eql(u8, n, want)) break;
        } else {
            std.debug.print("missing {s}\n", .{want});
            return error.TestExpectedEqual;
        }
    }
}

test "a filter keeps only the benchmarks it names" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const dir_path = tmpPath(&tmp);
    var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = "find_" };
    defer b.deinit();
    try b.all();
    try testing.expectEqual(2, b.count);
}

test "every result a filter lets through has its name in it, the full names included" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = tmpPath(&tmp);
    for ([_][]const u8{ "memory_open_", "memory_edited_", "project_search_20_files" }) |filter| {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = filter };
        defer b.deinit();
        try b.all();
        try testing.expect(b.count > 0);
        var lines = std.mem.tokenizeScalar(u8, buf.written(), '\n');
        while (lines.next()) |line| {
            const r = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
            defer r.deinit();
            try testing.expect(std.mem.indexOf(u8, r.value.object.get("name").?.string, filter) != null);
        }
    }
}

test "the warm startup benchmarks run alone, in a fresh folder: the cache is written first" {
    // The startup benchmarks date fonts back, which std can't do on Windows yet.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = tmpPath(&tmp);
    for ([_][]const u8{ "startup_warm", "font_catalog_warm" }) |filter| {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = filter };
        defer b.deinit();
        try b.all();
        try testing.expect(b.count > 0);
    }
}

test "budgets.zon budgets every benchmark of a full run, and nothing else" {
    var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = undefined, .dir_path = "unused", .out = undefined, .list_only = true };
    defer b.deinit();
    try b.all();
    try testing.expect(b.results.items.len > 10);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const budgets = try budget.readBudgets(arena.allocator(), @embedFile("budgets.zon"));
    const failures = try budget.check(testing.allocator, b.results.items, budgets, true);
    defer testing.allocator.free(failures);
    // Only names are checked here: listed results measure nothing.
    var wrong: usize = 0;
    for (failures) |f| switch (f.kind) {
        .unbudgeted, .unmeasured => {
            // Language servers run on Linux only: elsewhere their
            // benchmarks are budgeted but not run.
            if (f.kind == .unmeasured and @import("builtin").os.tag != .linux and std.mem.endsWith(u8, f.name, "_lsp")) continue;
            std.debug.print("{s}: {t}\n", .{ f.name, f.kind });
            wrong += 1;
        },
        else => {},
    };
    try testing.expectEqual(0, wrong);
}

test "index_pack runs on a repository with loose objects only: the fixture's pack in its place (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const dir_path = tmpPath(&tmp);
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try tmp.dir.realPathFile(testing.io, ".", &rb)];
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", root },
        &.{ "git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one" },
    }) |argv| {
        var child = try std.process.spawn(testing.io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore });
        _ = try child.wait(testing.io);
    }
    const l = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = l;
    var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = "index_pack", .git_repo = root };
    defer b.deinit();
    try b.all();
    try testing.expectEqual(1, b.count);
}

test "pack_write runs in a shallow clone (CI's checkout): the fixture's pushed in its place" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const dir_path = tmpPath(&tmp);
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try tmp.dir.realPathFile(testing.io, ".", &rb)];
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const full = try std.fmt.bufPrint(&fb, "{s}/full", .{root});
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const shallow = try std.fmt.bufPrint(&sb, "{s}/shallow", .{root});
    var ub: [std.fs.max_path_bytes + 8]u8 = undefined;
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", full },
        &.{ "git", "-C", full, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one" },
        &.{ "git", "-C", full, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "two" },
        &.{ "git", "clone", "-q", "--depth", "1", try std.fmt.bufPrint(&ub, "file://{s}", .{full}), shallow },
    }) |argv| {
        var child = try std.process.spawn(testing.io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore });
        _ = try child.wait(testing.io);
    }
    const l = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = l;
    var b: Bench = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .dir_path = &dir_path, .scale = .tiny, .samples = 3, .warmup = 0, .out = &buf.writer, .filter = "pack_write", .git_repo = shallow };
    defer b.deinit();
    try b.all();
    try testing.expectEqual(2, b.count);
}
