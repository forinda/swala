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
    /// The file's `Files.Open.serial`: found again by it, gone or not.
    serial: u64,
    found: config.LinterFound,
    job: *format.Job,
    /// The text's op count when started.
    ops: usize,
    /// Due again while it ran: its result dropped, run again.
    again: bool = false,
};

pub const State = struct {
    runs: std.ArrayList(Run) = .empty,
    /// Files whose open-time linters have run or been started (by
    /// serial); one refused for want of room is tried again next frame.
    seen: std.ArrayList(u64) = .empty,
    /// Of those, the ones refused as their folder isn't trusted: tried
    /// again when the trusted folders change (`trust_seen`).
    untrusted: std.ArrayList(u64) = .empty,
    trust_seen: u64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        for (s.runs.items) |r| r.job.deinit();
        s.runs.deinit(gpa);
        s.seen.deinit(gpa);
        s.untrusted.deinit(gpa);
    }
};

/// Each frame: newly opened files linted, finished runs read.
pub fn poll(v: *View) !void {
    const fs = v.files orelse return;
    const s = &v.linting;
    const gpa = v.editor.gpa;
    // Trust changed: files refused for it, linted again.
    if (v.trust.changes != s.trust_seen) {
        s.trust_seen = v.trust.changes;
        for (s.untrusted.items) |k| if (std.mem.indexOfScalar(u64, s.seen.items, k)) |at| {
            _ = s.seen.swapRemove(at);
        };
        s.untrusted.clearRetainingCapacity();
    }
    // Closed files forgotten.
    var i: usize = 0;
    while (i < s.seen.items.len) {
        if (fs.bySerial(s.seen.items[i]) != null) i += 1 else _ = s.seen.swapRemove(i);
    }
    for (fs.list.items) |o| {
        if (std.mem.indexOfScalar(u64, s.seen.items, o.serial) != null) continue;
        switch (try due(v, o, .open)) {
            .done => try s.seen.append(gpa, o.serial),
            .untrusted => {
                try s.seen.append(gpa, o.serial);
                try s.untrusted.append(gpa, o.serial);
            },
            .busy => {}, // tried again next frame
        }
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
        const o = fs.bySerial(run.serial) orelse continue;
        // The linter as config says now: turned off or gone, nothing.
        const now = current(v, o, run.found) orelse continue;
        // Its pattern changed since it started (a reload): the output
        // was for the old one; run again (its declaration kept readable,
        // `Startup.retired`).
        if (run.again or !std.mem.eql(u8, now.linter.pattern, run.found.linter.pattern)) {
            switch (try start(v, o, now)) {
                .done => {},
                // Its folder no longer trusted: run when it is again.
                .untrusted => if (std.mem.indexOfScalar(u64, s.untrusted.items, o.serial) == null) try s.untrusted.append(gpa, o.serial),
                // No room: the file's open-time linters tried again next
                // frame (those running left alone).
                .busy => if (std.mem.indexOfScalar(u64, s.seen.items, o.serial)) |at| {
                    _ = s.seen.swapRemove(at);
                },
            }
            continue;
        }
        var now_run = run;
        now_run.found = now;
        try take(v, o, now_run);
    }
}

/// A file saved: its linters that run on save.
pub fn saved(v: *View, o: *Files.Open) !void {
    _ = try due(v, o, .save);
}

/// `found`'s linter among those config gives `o` now (by plugin and
/// name: a reload makes new ones); null when it's no longer one.
fn current(v: *View, o: *const Files.Open, found: config.LinterFound) ?config.LinterFound {
    const fs = v.files orelse return null;
    const lang = o.language orelse return null;
    var list: [max_per_file]config.LinterFound = undefined;
    const n = fs.config.lintersFor(lang.names[0], &list);
    for (list[0..n]) |f| if (std.mem.eql(u8, f.plugin, found.plugin) and std.mem.eql(u8, f.linter.name, found.linter.name)) return f;
    return null;
}

const Started = enum { done, busy, untrusted };

fn due(v: *View, o: *Files.Open, when: enum { open, save }) !Started {
    const fs = v.files orelse return .done;
    if (o.doc.isUntitled()) return .done;
    const lang = o.language orelse return .done;
    var found: [max_per_file]config.LinterFound = undefined;
    const n = fs.config.lintersFor(lang.names[0], &found);
    var out: Started = .done;
    for (found[0..n]) |f| {
        if (!(if (when == .open) f.linter.on_open else f.linter.on_save)) continue;
        // One running: on a save, its result dropped and run again
        // after; on open (a try again for a linter refused room), it's
        // this file's open-time run already.
        const running = for (v.linting.runs.items) |*r| {
            if (r.serial == o.serial and std.mem.eql(u8, r.found.plugin, f.plugin) and std.mem.eql(u8, r.found.linter.name, f.linter.name)) break r;
        } else null;
        if (running) |r| {
            if (when == .save) r.again = true;
            continue;
        }
        switch (try start(v, o, f)) {
            .done => {},
            .busy => out = .busy,
            .untrusted => if (out == .done) {
                out = .untrusted;
            },
        }
    }
    return out;
}

/// Whether the file's folder is trusted (#152). Linters run by
/// themselves, and many read the config beside the file as code
/// (eslint's), so a file in a folder not trusted, folder open or not,
/// isn't linted. Checked at each start, a run coalesced (`again`) too.
pub fn trusted(v: *View, o: *const Files.Open) bool {
    const fs = v.files orelse return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = fs.dir.realPathFile(fs.io, o.doc.path, &buf) catch return false;
    const dir = std.fs.path.dirname(buf[0..n]) orelse return false;
    return v.trust.trusts(dir);
}

fn start(v: *View, o: *Files.Open, f: config.LinterFound) !Started {
    const fs = v.files.?;
    const gpa = v.editor.gpa;
    if (v.linting.runs.items.len >= max_runs) return .busy;
    if (!trusted(v, o)) return .untrusted;
    const l = f.linter;
    const root: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const prog = format.program(&buf, gpa, fs.io, fs.env, root, fs.config.env, l.command[0]) orelse {
        log.warn("{s}:{s}: {s} wasn't found on PATH; not run", .{ f.plugin, l.name, l.command[0] });
        return .done;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try a.alloc([]const u8, l.command.len);
    argv[0] = prog;
    for (l.command[1..], argv[1..]) |arg, *out| out.* = try std.mem.replaceOwned(u8, a, arg, "{file}", o.doc.target);
    const b = &o.doc.editor.buffer;
    const text = if (l.takesPath()) "" else try b.text.dupe(a, 0, b.len());
    // Run in the environment it was found in (#150).
    var env = try format.envFor(gpa, fs.env, root, fs.config.env);
    defer if (env) |*e| e.deinit();
    const job = format.Job.start(gpa, fs.io, argv, root, text, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, .{ .any_exit = true, .env = if (env) |*e| e else null }) catch |e| {
        log.warn("{s}:{s}: didn't start: {t}", .{ f.plugin, l.name, e });
        return .done;
    };
    errdefer job.deinit();
    try v.linting.runs.append(gpa, .{ .serial = o.serial, .found = f, .job = job, .ops = b.log.items.len });
    return .done;
}

/// A finished run's problems as its source's decorations.
fn take(v: *View, o: *Files.Open, run: Run) !void {
    const b = &o.doc.editor.buffer;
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
    o.doc.editor.decorations.set(b, source, items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManySources => log.warn("{s}: {s}'s problems not shown: too many decoration sources", .{ o.doc.path, source }),
    };
}
