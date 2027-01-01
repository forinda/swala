// SPDX-License-Identifier: MIT

//! Running a formatter (#101) or a linter (#102): a plugin's program
//! given a file's text on stdin (or its path in its arguments), its
//! output read, on a thread of its own so the window keeps drawing. Bounded: `timeout_ms` for the whole run (then
//! it's killed), output at most `max_growth` times the input and at most
//! `max_output`; a non-zero exit or output that isn't UTF-8 changes
//! nothing and the first line of its stderr says why. The result goes
//! in as the smallest edit (`smallestEdit`: the common start and end
//! kept), so carets, selections and decorations elsewhere stay.

const std = @import("std");
const builtin = @import("builtin");
const env_probe = @import("env_probe.zig");

/// The whole run, at most.
pub const timeout_ms = 5000;
/// Output at most this many times the input's size,
pub const max_growth = 8;
/// and at most this.
pub const max_output = 16 << 20;
/// stderr kept, at most.
const max_stderr = 64 << 10;

pub const Outcome = union(enum) {
    /// The formatted text (owned by the job).
    text: []const u8,
    /// Why not: a line for the window.
    failed: []const u8,
};

/// One run, started by `start` and polled with `done`; `deinit` once
/// done (it waits for the thread otherwise).
pub const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: ?[]const u8,
    input: []const u8,
    thread: std.Thread = undefined,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .{ .failed = "" },
    /// What it wrote on stderr (`Options.any_exit`).
    errors: []const u8 = "",
    /// Its exit code, once it exited (`Options.any_exit` takes any).
    code: ?u8 = null,
    /// Windows: its whole exit status (std keeps its low byte as `code`),
    /// an exception's NTSTATUS for a crash (#672).
    status: ?u32 = null,
    /// It ran past `Options.timeout_ms` and was killed.
    timed_out: bool = false,
    /// Owns the outcome's bytes.
    arena: std.heap.ArenaAllocator,
    wake: ?Wake,
    opts: Options = .{},
    /// `Options.env`'s copy.
    env: ?std.process.Environ.Map = null,
    /// What `cancel` kills, 0 when none runs: the running program's
    /// process group (its pid), on Windows its job object (`job`).
    group: std.atomic.Value(usize) = .init(0),
    /// Windows: the job object the program is put in, so what it starts
    /// is ended with it (#669); the thread's own, closed when it's done.
    job: ?*anyopaque = null,
    /// `cancel` asked: the thread doesn't start the program, or kills it
    /// once its group is known (a cancel before then isn't lost).
    cancelled: std.atomic.Value(bool) = .init(false),

    /// Tests only: called on the job's thread just before the program is
    /// started, to put a cancel in that gap.
    pub var before_spawn: ?*const fn (*Job) void = null;

    pub const Options = struct {
        /// Any exit taken (a linter exits non-zero when it finds
        /// something); its output at most `max_output`, not by growth.
        any_exit: bool = false,
        /// The environment it starts with (copied): the one its program
        /// was found by (`envFor`). Null: swala's own.
        env: ?*const std.process.Environ.Map = null,
        /// The whole run, at most: reading its output and its exit.
        timeout_ms: u32 = timeout_ms,
    };

    pub const Wake = struct { ctx: *anyopaque, call: *const fn (*anyopaque) void };

    /// Runs `argv` with `input` on stdin, in `cwd` (null: swala's own);
    /// `wake` is called from the thread when it's done. `argv` and
    /// `input` are copied.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: ?[]const u8, input: []const u8, wake: ?Wake, opts: Options) !*Job {
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .gpa = gpa, .io = io, .argv = &.{}, .cwd = null, .input = &.{}, .arena = .init(gpa), .wake = wake, .opts = opts };
        errdefer j.arena.deinit();
        const a = j.arena.allocator();
        const copy = try a.alloc([]const u8, argv.len);
        for (argv, copy) |x, *y| y.* = try a.dupe(u8, x);
        j.argv = copy;
        j.cwd = if (cwd) |c| try a.dupe(u8, c) else null;
        j.input = try a.dupe(u8, input);
        if (opts.env) |e| j.env = try e.clone(gpa);
        errdefer if (j.env) |*e| e.deinit();
        j.opts.env = null;
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    pub fn done(j: *const Job) bool {
        return j.finished.load(.acquire);
    }

    /// Kills the program and what it started (its process group, on
    /// Windows its job object): it ends as failed; one not started yet
    /// never starts. Elsewhere a program started runs to its end.
    // ponytail: the group is read, then killed: one reaped in between
    // (its pid, or the job's handle, reused) would be a stranger's; a
    // pidfd (a handle duplicated for the cancel) closes that.
    pub fn cancel(j: *Job) void {
        // The flag first: the thread reads it after storing the group,
        // so one of the two sees the other.
        j.cancelled.store(true, .seq_cst);
        const g = j.group.load(.seq_cst);
        if (g == 0) return;
        switch (builtin.os.tag) {
            .linux => _ = std.os.linux.kill(-@as(i32, @intCast(g)), .KILL),
            .windows => _ = win.TerminateJobObject(@ptrFromInt(g), 1),
            else => {},
        }
    }

    /// Waits for the thread and frees the job and its outcome.
    pub fn deinit(j: *Job) void {
        j.thread.join();
        if (j.env) |*e| e.deinit();
        j.arena.deinit();
        j.gpa.destroy(j);
    }

    fn run(j: *Job) void {
        j.outcome = j.format() catch |e| .{ .failed = switch (e) {
            error.OutOfMemory => "out of memory",
        } };
        j.finished.store(true, .release);
        if (j.wake) |w| w.call(w.ctx);
    }

    fn late(j: *Job, name: []const u8, budget: u32) error{OutOfMemory}!Outcome {
        j.timed_out = true;
        return j.fail("{s} took longer than {d} s", .{ name, budget / 1000 });
    }

    fn fail(j: *Job, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Outcome {
        return .{ .failed = try std.fmt.allocPrint(j.arena.allocator(), fmt, args) };
    }

    fn format(j: *Job) error{OutOfMemory}!Outcome {
        const name = std.fs.path.basename(j.argv[0]);
        const budget = j.opts.timeout_ms;
        const started = std.Io.Timestamp.now(j.io, .awake);
        const deadline: std.Io.Timeout = .{ .deadline = .fromNow(j.io, .{ .raw = .fromMilliseconds(budget), .clock = .awake }) };
        if (builtin.is_test) if (before_spawn) |f| f(j);
        if (j.cancelled.load(.seq_cst)) return j.fail("{s} was cancelled", .{name});
        var child = std.process.spawn(j.io, .{
            .argv = j.argv,
            .cwd = if (j.cwd) |c| .{ .path = c } else .inherit,
            .environ_map = if (j.env) |*e| e else null,
            // A group of its own: what it starts (a script's commands)
            // is killed with it, pipes and all.
            .pgid = if (builtin.os.tag == .linux) 0 else null,
            // On Windows started suspended, run only once it's in its
            // job: nothing it starts is outside it (#684 review).
            .start_suspended = builtin.os.tag == .windows,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |e| return j.fail("{s} didn't start ({t})", .{ name, e });
        switch (builtin.os.tag) {
            .linux => if (child.id) |pid| j.group.store(@intCast(pid), .seq_cst),
            // Put in a job of its own while suspended, then let run: what
            // it starts is in the job too. No job, never run.
            .windows => {
                const job = win.CreateJobObjectW(null, null) orelse {
                    child.kill(j.io);
                    return j.fail("{s} didn't start (no job object)", .{name});
                };
                if (win.AssignProcessToJobObject(job, child.id.?) == 0) {
                    std.os.windows.CloseHandle(job);
                    child.kill(j.io);
                    return j.fail("{s} didn't start (not put in a job object)", .{name});
                }
                j.job = job;
                j.group.store(@intFromPtr(job), .seq_cst);
                if (win.ResumeThread(child.thread_handle) == std.math.maxInt(u32)) {
                    j.group.store(0, .release);
                    _ = win.TerminateJobObject(job, 1);
                    std.os.windows.CloseHandle(job);
                    j.job = null;
                    child.kill(j.io);
                    return j.fail("{s} didn't start (not resumed)", .{name});
                }
            },
            else => {},
        }
        defer if (builtin.os.tag == .windows) if (j.job) |job| {
            std.os.windows.CloseHandle(job);
            j.job = null;
        };
        // A cancel between the check above and the store: killed here.
        if (j.cancelled.load(.seq_cst)) {
            j.group.store(0, .release);
            j.killGroup(&child);
            child.kill(j.io);
            return j.fail("{s} was cancelled", .{name});
        }
        // stdin written on a thread of its own: a formatter writing as it
        // reads would fill its stdout while we wrote.
        const Feed = struct {
            fn feed(io: std.Io, file: std.Io.File, bytes: []const u8) void {
                var buf: [4096]u8 = undefined;
                var w = file.writer(io, &buf);
                w.interface.writeAll(bytes) catch {};
                w.interface.flush() catch {};
                file.close(io);
            }
        };
        const stdin = child.stdin.?;
        child.stdin = null;
        const feeder = std.Thread.spawn(.{}, Feed.feed, .{ j.io, stdin, j.input }) catch |e| {
            stdin.close(j.io);
            j.group.store(0, .release);
            j.killGroup(&child);
            child.kill(j.io);
            return j.fail("{s}: {t}", .{ name, e });
        };
        defer feeder.join();
        var streams_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
        var multi: std.Io.File.MultiReader = undefined;
        multi.init(j.gpa, j.io, streams_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer multi.deinit();
        // Killed before the reader's end and the feeder's join (defers run
        // last first): a write blocked on a child that doesn't read ends
        // with it, and on Windows a read waiting for its output does too
        // (#669).
        var killed = false;
        defer if (!killed) {
            j.group.store(0, .release);
            j.killGroup(&child);
            child.kill(j.io);
        };
        const limit = if (j.opts.any_exit) max_output else @min(max_output, @max(4096, j.input.len * max_growth));
        // Read in steps: once the program itself has exited, what it left
        // running is ended, so a copy holding its output (on Windows any
        // child inherits it) doesn't keep the read waiting (#669).
        var leader_gone = false;
        while (true) {
            // The budget looked at every step, not only when a step times
            // out: a program writing a byte now and then stops at the
            // deadline too (#669 review). Each step ends by the deadline.
            const spent: u64 = @intCast(@max(0, started.untilNow(j.io, .awake).toMilliseconds()));
            if (spent >= budget) return j.late(name, budget);
            const step: std.Io.Timeout = if (leader_gone) deadline else .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(50, budget - spent))), .clock = .awake } };
            if (multi.fill(4096, step)) |_| {
                if (multi.reader(0).buffered().len > limit) return j.fail("{s} wrote more than {d} bytes", .{ name, limit });
                if (multi.reader(1).buffered().len > max_stderr) return j.fail("{s} wrote too much on stderr", .{name});
            } else |e| switch (e) {
                error.EndOfStream => break,
                error.Timeout => {
                    if (started.untilNow(j.io, .awake).toMilliseconds() >= budget) return j.late(name, budget);
                    if (exited(&child)) {
                        leader_gone = true;
                        j.killGroup(&child);
                    }
                },
                else => return j.fail("{s}'s output wasn't read ({t})", .{ name, e }),
            }
        }
        multi.checkAnyError() catch |e| return j.fail("{s}'s output wasn't read ({t})", .{ name, e });
        // Its output closed, it may still run: its exit waited for to the
        // same deadline, then it's killed.
        if (!exitedBy(&child, j.io, started, budget)) return j.late(name, budget);
        j.group.store(0, .release);
        // What it left running in its group (holding stdin unread, the
        // feeder blocked on it) goes too: joining the feeder never waits
        // past the deadline. Killed while the leader, exited, is still
        // unreaped, so its pid (the group's id) can't be another's yet.
        j.killGroup(&child);
        if (builtin.os.tag == .windows) {
            var status: u32 = 0;
            if (win.GetExitCodeProcess(child.id.?, &status) != 0) j.status = status;
        }
        const term = child.wait(j.io) catch |e| return j.fail("{s}: {t}", .{ name, e });
        killed = true;
        const err_text = multi.reader(1).buffered();
        if (j.opts.any_exit) j.errors = try j.arena.allocator().dupe(u8, err_text);
        const first = std.mem.trim(u8, err_text[0 .. std.mem.indexOfScalar(u8, err_text, '\n') orelse err_text.len], " \r\t");
        const why = if (first.len > 0 and std.unicode.utf8ValidateSlice(first)) first[0..@min(first.len, 200)] else "";
        switch (term) {
            .exited => |code| {
                j.code = code;
                if (code != 0 and !j.opts.any_exit) return if (why.len > 0) j.fail("{s}: {s}", .{ name, why }) else j.fail("{s} failed (exit {d})", .{ name, code });
            },
            else => return j.fail("{s} stopped ({t})", .{ name, term }),
        }
        const out = multi.reader(0).buffered();
        if (!std.unicode.utf8ValidateSlice(out)) return j.fail("{s} wrote text that isn't UTF-8", .{name});
        return .{ .text = try j.arena.allocator().dupe(u8, out) };
    }

    /// SIGKILL to `child`'s process group (its own, `pgid` 0), on Windows
    /// its job ended, so what it started goes too and no one holds its
    /// pipes.
    fn killGroup(j: *const Job, child: *const std.process.Child) void {
        switch (builtin.os.tag) {
            .linux => {
                const pid = child.id orelse return;
                _ = std.os.linux.kill(-pid, .KILL);
            },
            .windows => if (j.job) |job| {
                _ = win.TerminateJobObject(job, 1);
            },
            else => {},
        }
    }
};

/// The few Windows calls for a job object (#669), which std has none of.
const win = if (builtin.os.tag == .windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(job: HANDLE, code: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn GetExitCodeProcess(process: HANDLE, code: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn ResumeThread(thread: HANDLE) callconv(.winapi) u32;
} else struct {};

/// Whether `child` has exited (not reaped: `wait` takes it at once) by
/// `budget` ms from `started`.
// ponytail: Linux and Windows; elsewhere the wait isn't bounded.
fn exitedBy(child: *const std.process.Child, io: std.Io, started: std.Io.Timestamp, budget: u32) bool {
    if (builtin.os.tag == .windows) {
        const left = budget -| @as(u32, @intCast(@min(budget, started.untilNow(io, .awake).toMilliseconds())));
        return waitWindows(child, left);
    }
    if (builtin.os.tag != .linux) return true;
    while (true) {
        if (exited(child)) return true;
        if (started.untilNow(io, .awake).toMilliseconds() >= budget) return false;
        io.sleep(.fromMilliseconds(5), .awake) catch return false;
    }
}

/// Whether `child` has exited, not waiting (not reaped). False where
/// that can't be asked.
fn exited(child: *const std.process.Child) bool {
    switch (builtin.os.tag) {
        .windows => return waitWindows(child, 0),
        .linux => {
            const linux = std.os.linux;
            const pid = child.id orelse return true;
            var info = std.mem.zeroes(linux.siginfo_t);
            const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
            // Exited (or not ours to wait for: `wait` says so).
            if (linux.errno(rc) != .SUCCESS) return true;
            return std.mem.readInt(i32, std.mem.asBytes(&info)[0..4], .little) != 0;
        },
        else => return false,
    }
}

/// Windows: whether `child` exits within `ms`.
fn waitWindows(child: *const std.process.Child, ms: u32) bool {
    const w = std.os.windows;
    const handle = child.id orelse return true;
    // Relative, in 100 ns units.
    const timeout: w.LARGE_INTEGER = -@as(i64, ms) * 10_000;
    return w.ntdll.NtWaitForSingleObject(handle, .FALSE, &timeout) != .TIMEOUT;
}

/// What `argv` prints on stdout (owned), run as a `Job` with nothing
/// on stdin, waited for at most `ms` (its exit too); null when it can't
/// be run, fails or takes longer. For quick questions (`node --version`).
pub fn probe(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, ms: u32) ?[]u8 {
    const j = Job.start(gpa, io, argv, null, "", null, .{ .timeout_ms = ms }) catch return null;
    defer j.deinit();
    while (!j.done()) io.sleep(.fromMilliseconds(2), .awake) catch {};
    return switch (j.outcome) {
        .text => |t| gpa.dupe(u8, t) catch null,
        .failed => null,
    };
}

/// The environment a tool found by `program` starts with: `env` with
/// the folder's and config's variables (null: swala's own, as without
/// `env`). The caller frees it.
pub fn envFor(gpa: std.mem.Allocator, env: ?*const env_probe.Env, root: ?[]const u8, vars: []const env_probe.Var) error{OutOfMemory}!?std.process.Environ.Map {
    const e = env orelse return null;
    return try e.merged(gpa, root, vars);
}

/// The program to run for a formatter's or linter's `name`: a path as
/// it is (a plugin's `bin/`, made absolute when read), else found on the
/// PATH of the environment programs start with (`env`, the folder's
/// `root` and config's `vars` merged in), relative PATH entries skipped,
/// so a folder never supplies the program. Null: not found.
pub fn program(buf: []u8, gpa: std.mem.Allocator, io: std.Io, env: ?*const env_probe.Env, root: ?[]const u8, vars: []const env_probe.Var, name: []const u8) ?[]const u8 {
    const has_sep = std.mem.indexOfScalar(u8, name, '/') != null or (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, name, '\\') != null);
    if (has_sep) return if (std.fs.path.isAbsolute(name)) name else null;
    const e = env orelse return null;
    var map = e.merged(gpa, root, vars) catch return null;
    defer map.deinit();
    const found = env_probe.which(buf, io, &map, name);
    return if (found.ptr == name.ptr) null else found;
}

/// The one edit turning `old` into `new`: what lies between their common
/// start and common end (both kept whole UTF-8 characters).
pub const Edit = struct { from: usize, to: usize, text: []const u8 };

pub fn smallestEdit(old: []const u8, new: []const u8) ?Edit {
    if (std.mem.eql(u8, old, new)) return null;
    var start: usize = 0;
    const most = @min(old.len, new.len);
    while (start < most and old[start] == new[start]) start += 1;
    // Back to a character's start.
    while (start > 0 and start < old.len and old[start] & 0xc0 == 0x80) start -= 1;
    var end: usize = 0;
    while (end < most - start and old[old.len - 1 - end] == new[new.len - 1 - end]) end += 1;
    // Forward to a character's start (the end kept begins with one).
    while (end > 0 and old[old.len - end] & 0xc0 == 0x80) end -= 1;
    return .{ .from = start, .to = old.len - end, .text = new[start .. new.len - end] };
}

const testing = std.testing;

test "the smallest edit (#101): the common start and end kept, whole characters" {
    try testing.expect(smallestEdit("same", "same") == null);
    const e = smallestEdit("let  x=1;\n", "let x = 1;\n").?;
    try testing.expectEqual(4, e.from);
    try testing.expectEqual(7, e.to);
    try testing.expectEqualStrings("x = ", e.text);
    // Overlapping start and end ("aaa" to "aa"): not counted twice.
    const d = smallestEdit("aaa", "aa").?;
    try testing.expectEqual(d.to - d.from, 1);
    try testing.expectEqualStrings("", d.text);
    // é (c3 a9) to è (c3 a8): the whole character replaced.
    const u = smallestEdit("aé", "aè").?;
    try testing.expectEqual(1, u.from);
    try testing.expectEqual(3, u.to);
    try testing.expectEqualStrings("è", u.text);
    // Random pairs: applied, it gives the new text.
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..500) |_| {
        var a: [12]u8 = undefined;
        var b: [12]u8 = undefined;
        const alphabet = "ab\xc3\xa9";
        for (&a) |*c| c.* = alphabet[r.uintLessThan(usize, 2)];
        for (&b) |*c| c.* = alphabet[r.uintLessThan(usize, 2)];
        const al = r.uintAtMost(usize, 12);
        const bl = r.uintAtMost(usize, 12);
        const x = smallestEdit(a[0..al], b[0..bl]) orelse continue;
        var out: [24]u8 = undefined;
        const got = std.fmt.bufPrint(&out, "{s}{s}{s}", .{ a[0..x.from], x.text, a[x.to..al] }) catch unreachable;
        try testing.expectEqualStrings(b[0..bl], got);
    }
}

fn script(tmp: *testing.TmpDir, name: []const u8, body: []const u8) ![]const u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = body, .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return testing.allocator.dupe(u8, buf[0..try tmp.dir.realPathFile(testing.io, name, &buf)]);
}

fn runScript(body: []const u8, input: []const u8) !struct { Outcome, *Job } {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try script(&tmp, "fmt", body);
    defer testing.allocator.free(path);
    const j = try Job.start(testing.allocator, testing.io, &.{path}, null, input, null, .{});
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(5), .awake);
    return .{ j.outcome, j };
}

test "formatters (#101): stdin to stdout; a big input fed while its output is read" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const got, const j = try runScript("#!/bin/sh\ntr a-z A-Z\n", "let x = 1;\n");
    defer j.deinit();
    try testing.expectEqualStrings("LET X = 1;\n", got.text);
    // More than a pipe holds each way.
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const got2, const j2 = try runScript("#!/bin/sh\ntr a-z A-Z\n", big);
    defer j2.deinit();
    try testing.expectEqual(big.len, got2.text.len);
    try testing.expectEqual('A', got2.text[big.len - 1]);
}

test "formatters (#101): a failure says the first line of stderr; no stderr, the exit code" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const got, const j = try runScript("#!/bin/sh\ncat >/dev/null\necho 'error: expected ; at 1:5' >&2\necho more >&2\nexit 2\n", "x");
    defer j.deinit();
    try testing.expect(std.mem.endsWith(u8, got.failed, "fmt: error: expected ; at 1:5"));
    const got2, const j2 = try runScript("#!/bin/sh\ncat >/dev/null\nexit 3\n", "x");
    defer j2.deinit();
    try testing.expectEqualStrings("fmt failed (exit 3)", got2.failed);
}

test "formatters (#101): output past 8× the input, or not UTF-8, changes nothing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const got, const j = try runScript("#!/bin/sh\ncat >/dev/null\nhead -c 100000 /dev/zero\n", "x");
    defer j.deinit();
    try testing.expect(std.mem.indexOf(u8, got.failed, "wrote more than") != null);
    const got2, const j2 = try runScript("#!/bin/sh\ncat >/dev/null\nprintf '\\377'\n", "x");
    defer j2.deinit();
    try testing.expectEqualStrings("fmt wrote text that isn't UTF-8", got2.failed);
}

test "formatters (#101): one that hangs is given up on at the timeout" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const got, const j = try runScript("#!/bin/sh\nsleep 30\n", "x");
    defer j.deinit();
    try testing.expectEqualStrings("fmt took longer than 5 s", got.failed);
}

test "formatters (#101): a program that isn't there says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const j = try Job.start(testing.allocator, testing.io, &.{"/no/such/formatter"}, null, "x", null, .{});
    defer j.deinit();
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expect(std.mem.startsWith(u8, j.outcome.failed, "formatter didn't start"));
}

test "formatters (#101): the program is found on PATH's absolute folders only, never the folder open" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/fmt", .data = "", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "planted", .data = "", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testing.allocator.dupe(u8, buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)]);
    defer testing.allocator.free(root);
    var process: std.process.Environ.Map = .init(testing.allocator);
    const path = try std.fmt.allocPrint(testing.allocator, ".::{s}/bin", .{root});
    defer testing.allocator.free(path);
    try process.put("PATH", path);
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = process };
    defer env.deinit();
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const found = program(&out, testing.allocator, testing.io, &env, root, &.{}, "fmt").?;
    try testing.expect(std.mem.endsWith(u8, found, "/bin/fmt") and std.fs.path.isAbsolute(found));
    // "." and "" on PATH, the program in the folder: not found.
    try testing.expect(program(&out, testing.allocator, testing.io, &env, root, &.{}, "planted") == null);
    try testing.expect(program(&out, testing.allocator, testing.io, &env, root, &.{}, "bin/fmt") == null);
    try testing.expect(program(&out, testing.allocator, testing.io, null, root, &.{}, "fmt") == null);
    try testing.expectEqualStrings("/abs/x", program(&out, testing.allocator, testing.io, null, root, &.{}, "/abs/x").?);
}

test "linters (#102): any exit taken, stderr kept" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try script(&tmp, "lint", "#!/bin/sh\ncat >/dev/null\necho 'a:1:2: bad'\necho 'b:3:4: worse' >&2\nexit 1\n");
    defer testing.allocator.free(path);
    const j = try Job.start(testing.allocator, testing.io, &.{path}, null, "x", null, .{ .any_exit = true });
    defer j.deinit();
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectEqualStrings("a:1:2: bad\n", j.outcome.text);
    try testing.expectEqualStrings("b:3:4: worse\n", j.errors);
}

test "formatters (#298 review): one that closes its output and keeps running is given up on at the timeout" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dbuf[0..try tmp.dir.realPathFile(testing.io, ".", &dbuf)];
    // A process of its own below it (#332 review): killed with it.
    const body = try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\nexec 1>&- 2>&-\nsleep 30 &\necho $! > '{s}/pid'\nwait\n", .{dir});
    defer testing.allocator.free(body);
    const path = try script(&tmp, "fmt", body);
    defer testing.allocator.free(path);
    const t = std.Io.Timestamp.now(testing.io, .awake);
    const j = try Job.start(testing.allocator, testing.io, &.{path}, null, "x", null, .{ .timeout_ms = 300 });
    defer j.deinit();
    while (!j.done()) {
        if (t.untilNow(testing.io, .awake).toMilliseconds() > 3000) return error.TestNotGivenUp;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(std.mem.indexOf(u8, j.outcome.failed, "took longer than") != null);
    var pbuf: [32]u8 = undefined;
    const pid_text = std.mem.trim(u8, try tmp.dir.readFile(testing.io, "pid", &pbuf), " \n");
    const pid = try std.fmt.parseInt(std.os.linux.pid_t, pid_text, 10);
    // Gone, or a zombie its new parent hasn't reaped yet.
    var gone = false;
    for (0..200) |_| {
        var sbuf: [64]u8 = undefined;
        const stat_path = try std.fmt.bufPrint(&sbuf, "/proc/{d}/stat", .{pid});
        var tbuf: [512]u8 = undefined;
        const stat = std.Io.Dir.cwd().readFile(testing.io, stat_path, &tbuf) catch {
            gone = true;
            break;
        };
        const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse break;
        if (stat.len > close + 2 and stat[close + 2] == 'Z') {
            gone = true;
            break;
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    if (!gone) _ = std.os.linux.kill(pid, std.os.linux.SIG.KILL);
    try testing.expect(gone);
}

test "formatters (#298 review): one that doesn't read a big input is killed at the timeout, not waited for" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try script(&tmp, "fmt", "#!/bin/sh\nsleep 30\n");
    defer testing.allocator.free(path);
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const t = std.Io.Timestamp.now(testing.io, .awake);
    const j = try Job.start(testing.allocator, testing.io, &.{path}, null, big, null, .{ .timeout_ms = 300 });
    defer j.deinit();
    while (!j.done()) {
        if (t.untilNow(testing.io, .awake).toMilliseconds() > 3000) return error.TestNotKilled;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "formatters (#484 review): one that exits leaving a child holding its stdin unread: done at once, the child killed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try script(&tmp, "fmt", "#!/bin/sh\nexec 3<&0\nsleep 30 <&3 >/dev/null 2>&1 &\nexit 0\n");
    defer testing.allocator.free(path);
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const t = std.Io.Timestamp.now(testing.io, .awake);
    const j = try Job.start(testing.allocator, testing.io, &.{path}, null, big, null, .{ .timeout_ms = 300, .any_exit = true });
    defer j.deinit();
    while (!j.done()) {
        if (t.untilNow(testing.io, .awake).toMilliseconds() > 3000) return error.TestNotKilled;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "formatters (#298 review): the program runs in the environment it was found in" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try script(&tmp, "fmt", "#!/bin/sh\ncat >/dev/null\nprintf '%s' \"$SWALA_TEST_VAR\"\n");
    defer testing.allocator.free(path);
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", "/usr/bin:/bin");
    var map = (try envFor(testing.allocator, &env, null, &.{.{ .name = "SWALA_TEST_VAR", .value = "from-config" }})).?;
    defer map.deinit();
    const j = try Job.start(testing.allocator, testing.io, &.{path}, null, "x", null, .{ .env = &map });
    defer j.deinit();
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectEqualStrings("from-config", j.outcome.text);
}

test "a cancel before the program starts isn't lost: it never runs (security review)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const hook = struct {
        fn cancel(j: *Job) void {
            j.cancel();
        }
    };
    Job.before_spawn = hook.cancel;
    defer Job.before_spawn = null;
    const j = try Job.start(testing.allocator, testing.io, &.{ "/bin/sh", "-c", "touch touched" }, root, "", null, .{ .any_exit = true });
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    defer j.deinit();
    try testing.expect(j.outcome == .failed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "touched", .{}));
}

/// Runs the fake tool (`src/testdata/fake_tool.zig`) in `mode` until done.
fn fakeRun(mode: []const u8, input: []const u8, opts: Job.Options) !*Job {
    const j = try Job.start(testing.allocator, testing.io, &.{ @import("build_options").fake_tool, mode }, null, input, null, opts);
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(5), .awake);
    return j;
}

test "formatters on every system (#669): stdin to stdout, a big input fed while its output is read" {
    const j = try fakeRun("upper", "let x = 1;\n", .{});
    defer j.deinit();
    try testing.expectEqualStrings("LET X = 1;\n", j.outcome.text);
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const j2 = try fakeRun("upper", big, .{});
    defer j2.deinit();
    try testing.expectEqual(big.len, j2.outcome.text.len);
    try testing.expectEqual('A', j2.outcome.text[big.len - 1]);
}

test "formatters on every system (#669): a failure says the first line of stderr" {
    const j = try fakeRun("fail", "x", .{});
    defer j.deinit();
    try testing.expect(std.mem.startsWith(u8, j.outcome.failed, "fake-tool"));
    try testing.expect(std.mem.endsWith(u8, j.outcome.failed, ": error: expected ; at 1:5"));
}

test "formatters on every system (#669): one that hangs is given up on at the timeout" {
    const started = std.Io.Timestamp.now(testing.io, .awake);
    const j = try fakeRun("hang", "x", .{ .timeout_ms = 300 });
    defer j.deinit();
    try testing.expect(std.mem.endsWith(u8, j.outcome.failed, "took longer than 0 s"));
    try testing.expect(started.untilNow(testing.io, .awake).toMilliseconds() < 10_000);
}

test "formatters on every system (#669 review): one that writes a byte now and then is given up on at the timeout too" {
    const started = std.Io.Timestamp.now(testing.io, .awake);
    const j = try fakeRun("trickle", "x", .{ .timeout_ms = 300, .any_exit = true });
    defer j.deinit();
    try testing.expect(std.mem.endsWith(u8, j.outcome.failed, "took longer than 0 s"));
    try testing.expect(started.untilNow(testing.io, .awake).toMilliseconds() < 10_000);
}

test "formatters on every system (#669): a cancel ends a run at once" {
    // Elsewhere a program started runs to its end (`cancel`).
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    const started = std.Io.Timestamp.now(testing.io, .awake);
    const j = try Job.start(testing.allocator, testing.io, &.{ @import("build_options").fake_tool, "hang" }, null, "x", null, .{ .timeout_ms = 20_000 });
    defer j.deinit();
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    j.cancel();
    while (!j.done()) try testing.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expect(j.outcome == .failed);
    try testing.expect(started.untilNow(testing.io, .awake).toMilliseconds() < 10_000);
}

test "formatters on every system (#669): what it leaves holding stdin unread ends with it" {
    // Elsewhere a program started runs to its end (`cancel`).
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    // 4 MiB fills any pipe: the feeder waits until the copy holding stdin
    // goes, which only the kill of what the run started does.
    const big = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const started = std.Io.Timestamp.now(testing.io, .awake);
    const j = try fakeRun("orphan", big, .{ .timeout_ms = 20_000 });
    defer j.deinit();
    try testing.expectEqualStrings("ok", j.outcome.text);
    try testing.expect(started.untilNow(testing.io, .awake).toMilliseconds() < 10_000);
}

test "formatters on Windows (#669): a path with backslashes is a path, a relative one refused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("C:\\tools\\fmt.exe", program(&out, testing.allocator, testing.io, null, null, &.{}, "C:\\tools\\fmt.exe").?);
    try testing.expect(program(&out, testing.allocator, testing.io, null, null, &.{}, "tools\\fmt.exe") == null);
}
