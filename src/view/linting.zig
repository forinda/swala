// SPDX-License-Identifier: MIT

//! Running plugins' linters (#102): each open file's linters (as
//! `Config.lintersFor` allows) run when it opens (`when` open or both)
//! and when it's saved (save or both), through `format.Job` (any exit;
//! the file's path for `{file}`, else its text on stdin). Their output,
//! read by `lint.problems`, replaces the source `<plugin>:<linter>`'s
//! decorations, so the problems panel, gutter and underlines show them
//! as any other. A run still going when the next is due has its result
//! dropped and runs again once it ends; a result for a text changed
//! since it was asked is dropped too (the next save lints again). A file
//! in a folder not trusted (#152) isn't linted, folder open or not.

const std = @import("std");
const View = @import("../view.zig").View;
const Files = @import("../files.zig").Files;
const format = @import("../format.zig");
const lint = @import("../lint.zig");
const Regex = @import("../regex/Regex.zig");
const config = @import("../config.zig");
const log = std.log.scoped(.lint);

/// Linters on one file, at most.
const max_per_file = 8;
/// Runs at once, at most.
pub const max_runs = 64;

const Run = struct {
    open: *Files.Open,
    found: config.LinterFound,
    job: *format.Job,
    /// The text's op count when started.
    ops: usize,
    /// Due again while it ran: its result dropped, run again.
    again: bool = false,
};

pub const State = struct {
    runs: std.ArrayList(Run) = .empty,
    /// Files whose open-time linters have run.
    seen: std.ArrayList(*Files.Open) = .empty,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        for (s.runs.items) |r| r.job.deinit();
        s.runs.deinit(gpa);
        s.seen.deinit(gpa);
    }
};

/// Each frame: newly opened files linted, finished runs read.
pub fn poll(v: *View) !void {
    const fs = v.files orelse return;
    const s = &v.linting;
    const gpa = v.editor.gpa;
    // Closed files forgotten.
    var i: usize = 0;
    while (i < s.seen.items.len) {
        if (alive(fs, s.seen.items[i])) i += 1 else _ = s.seen.swapRemove(i);
    }
    for (fs.list.items) |o| {
        if (std.mem.indexOfScalar(*Files.Open, s.seen.items, o) != null) continue;
        try s.seen.append(gpa, o);
        try due(v, o, .open);
    }
    i = 0;
    while (i < s.runs.items.len) {
        const r = &s.runs.items[i];
        if (!r.job.done()) {
            i += 1;
            continue;
        }
        const run = r.*;
        _ = s.runs.swapRemove(i);
        defer run.job.deinit();
        if (!alive(fs, run.open)) continue;
        if (run.again) {
            try start(v, run.open, run.found);
            continue;
        }
        try take(v, run);
    }
}

/// A file saved: its linters that run on save.
pub fn saved(v: *View, o: *Files.Open) !void {
    try due(v, o, .save);
}

fn alive(fs: *const Files, o: *const Files.Open) bool {
    return std.mem.indexOfScalar(*Files.Open, fs.list.items, @constCast(o)) != null;
}

fn due(v: *View, o: *Files.Open, when: enum { open, save }) !void {
    const fs = v.files orelse return;
    if (o.doc.isUntitled()) return;
    const lang = o.language orelse return;
    var found: [max_per_file]config.LinterFound = undefined;
    const n = fs.config.lintersFor(lang.names[0], &found);
    for (found[0..n]) |f| {
        if (!(if (when == .open) f.linter.on_open else f.linter.on_save)) continue;
        // One running: its result dropped, run again after.
        const running = for (v.linting.runs.items) |*r| {
            if (r.open == o and r.found.linter == f.linter) break r;
        } else null;
        if (running) |r| r.again = true else try start(v, o, f);
    }
}

/// Whether the file's folder is trusted (#152). Linters run by
/// themselves, and many read the config beside the file as code
/// (eslint's), so a file in a folder not trusted, folder open or not,
/// isn't linted. Checked at each start, a run coalesced (`again`) too.
fn trusted(v: *View, o: *const Files.Open) bool {
    const fs = v.files orelse return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = fs.dir.realPathFile(fs.io, o.doc.path, &buf) catch return false;
    const dir = std.fs.path.dirname(buf[0..n]) orelse return false;
    return v.trust.trusts(dir);
}

fn start(v: *View, o: *Files.Open, f: config.LinterFound) !void {
    const fs = v.files.?;
    const gpa = v.editor.gpa;
    if (v.linting.runs.items.len >= max_runs) return;
    if (!trusted(v, o)) return;
    const l = f.linter;
    const root: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const prog = format.program(&buf, gpa, fs.io, fs.env, root, fs.config.env, l.command[0]) orelse {
        log.warn("{s}:{s}: {s} wasn't found on PATH; not run", .{ f.plugin, l.name, l.command[0] });
        return;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try a.alloc([]const u8, l.command.len);
    argv[0] = prog;
    for (l.command[1..], argv[1..]) |arg, *out| out.* = try std.mem.replaceOwned(u8, a, arg, "{file}", o.doc.target);
    const b = &o.doc.editor.buffer;
    const text = if (l.takesPath()) "" else try b.text.dupe(a, 0, b.len());
    const job = format.Job.start(gpa, fs.io, argv, root, text, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, .{ .any_exit = true }) catch |e| {
        log.warn("{s}:{s}: didn't start: {t}", .{ f.plugin, l.name, e });
        return;
    };
    errdefer job.deinit();
    try v.linting.runs.append(gpa, .{ .open = o, .found = f, .job = job, .ops = b.log.items.len });
}

/// A finished run's problems as its source's decorations.
fn take(v: *View, run: Run) !void {
    const b = &run.open.doc.editor.buffer;
    if (b.log.items.len != run.ops) return;
    const out = switch (run.job.outcome) {
        .text => |t| t,
        .failed => |why| {
            log.warn("{s}:{s}: {s}", .{ run.found.plugin, run.found.linter.name, why });
            return;
        },
    };
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var re = Regex.compile(a, run.found.linter.pattern, null) catch return;
    const both = try std.mem.concat(a, u8, &.{ out, "\n", run.job.errors });
    const items = try lint.problems(a, &re, &b.text, both);
    const source = try std.fmt.allocPrint(a, "{s}:{s}", .{ run.found.plugin, run.found.linter.name });
    run.open.doc.editor.decorations.set(b, source, items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManySources => log.warn("{s}: {s}'s problems not shown: too many decoration sources", .{ run.open.doc.path, source }),
    };
}
