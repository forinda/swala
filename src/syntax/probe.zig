// SPDX-License-Identifier: MIT

//! A plugin's grammar tried in a child process first (#362): its
//! library is native code, and a fault in it would end swala with the
//! unsaved work in it. So before swala loads one, it runs itself as a
//! child, `swala --plugin probe <library> <symbol>`, the grammar's
//! highlights and injections on its stdin (`<highlights>\x00<injections>`):
//! the child loads the library, calls its language function, checks its
//! ABI, compiles the queries and parses a sample. Exit 0: it works; 2:
//! refused, why on stderr; killed by a signal: crashed; still running
//! after `timeout_ms`: killed, timed out. Only a library that works is
//! loaded into swala.
//!
//! The answer is kept per library in the cache folder (`grammars.txt`,
//! by path, size, modification time, and a hash of the symbol and
//! queries), so later starts don't probe again; a library changed is
//! probed again. A timeout isn't kept (a busy machine), nor a probe
//! swala couldn't run, nor an answer for a path with a tab or newline.
//!
//! dlopen: https://pubs.opengroup.org/onlinepubs/9799919799/functions/dlopen.html
// ponytail: the probe runs on the window's thread and is waited for (at
// most `timeout_ms`, once per library version); parsing stays in
// process (crash flags around it), so a grammar that faults only on
// some text is still caught at the next start. A grammar host process
// per language, trees sent back, is the upgrade if that proves needed.

const std = @import("std");
const builtin = @import("builtin");
const ts = @import("tree_sitter.zig");
const input = @import("../regex/input.zig");

/// How long a probe may run.
pub const timeout_ms = 2000;
/// At most this many libraries' answers kept.
pub const max_cached = 256;
/// The child's reason is cut here.
pub const max_why = 200;

/// What a probe found.
pub const Verdict = union(enum) {
    works,
    /// It loaded, but isn't a grammar swala takes: why, in the caller's
    /// buffer.
    refused: []const u8,
    /// The child was killed by this signal.
    crashed: u32,
    timed_out,
};

/// How to run a probe: the program and its first arguments (swala's
/// own: `/proc/self/exe --plugin probe`), where answers are kept.
pub const Prober = struct {
    /// What `languages.Library` probes with (it has no `Io` of its own).
    io: std.Io,
    argv: []const []const u8,
    /// `grammars.txt` in the cache folder; null: nothing kept.
    cache: ?[]const u8 = null,
    timeout_ms: u32 = timeout_ms,
};

/// The child's side: probes `lib`'s `symbol` with the queries on stdin;
/// its exit code (0 works, 2 refused with why on stderr).
pub fn childMain(gpa: std.mem.Allocator, io: std.Io, lib: []const u8, symbol: []const u8) u8 {
    var err_buf: [max_why + 64]u8 = undefined;
    var err = std.Io.File.stderr().writer(io, &err_buf);
    defer err.interface.flush() catch {};
    var in_buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(io, &in_buf);
    const queries = in.interface.allocRemaining(gpa, .limited(16 << 20)) catch |e| return refuse(&err.interface, "its queries couldn't be read ({t})", .{e});
    defer gpa.free(queries);
    const cut = std.mem.indexOfScalar(u8, queries, 0) orelse queries.len;
    const highlights = queries[0..cut];
    const injections = if (cut < queries.len) queries[cut + 1 ..] else "";
    // As `languages.Library.get`: a build whose loader can't run a
    // library's relocations (static musl) never loads one, here too.
    if (comptime !@import("languages.zig").Library.loads_grammars) return refuse(&err.interface, "there are no grammar plugins in this build", .{});
    var dl = @import("dynlib.zig").Lib.open(lib) catch |e| return refuse(&err.interface, "it can't be loaded ({t})", .{e});
    defer dl.close();
    var name_buf: [256]u8 = undefined;
    if (symbol.len >= name_buf.len) return refuse(&err.interface, "its symbol is too long", .{});
    @memcpy(name_buf[0..symbol.len], symbol);
    name_buf[symbol.len] = 0;
    const name = name_buf[0..symbol.len :0];
    const f = dl.lookup(*const fn () callconv(.c) @FieldType(ts.Language, "raw"), name) orelse return refuse(&err.interface, "it has no {s}", .{symbol});
    const l: ts.Language = .{ .raw = f() };
    if (!l.compatible()) return refuse(&err.interface, "its grammar is ABI {d}; swala takes {d} to {d}", .{ l.abi(), ts.min_abi, ts.max_abi });
    for ([_]struct { []const u8, []const u8 }{ .{ "highlights", highlights }, .{ "injections", injections } }) |q| {
        if (q[1].len == 0) continue;
        var diag: ts.Query.Diagnostic = .{};
        var query = ts.Query.init(l, q[1], &diag) catch |e| return refuse(&err.interface, "its {s} don't compile ({t} at byte {d})", .{ q[0], e, diag.offset });
        query.deinit();
    }
    var parser = ts.Parser.init(l) catch return refuse(&err.interface, "its grammar can't be parsed with", .{});
    defer parser.deinit();
    var tree = parser.parse(&input.Bytes{ .bytes = if (highlights.len > 0) highlights else "x = 1\n" }, null) catch |e| return refuse(&err.interface, "a sample didn't parse ({t})", .{e});
    tree.deinit();
    return 0;
}

fn refuse(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) u8 {
    w.print(fmt, args) catch {};
    return 2;
}

/// Runs `p` on `lib`'s `symbol` with `highlights` and `injections`,
/// waiting at most `p.timeout_ms`; a reason in `why`.
pub fn run(gpa: std.mem.Allocator, io: std.Io, p: Prober, lib: []const u8, symbol: []const u8, highlights: []const u8, injections: []const u8, why: *[max_why]u8) Verdict {
    var keepable = true;
    return runKept(gpa, io, p, lib, symbol, highlights, injections, why, &keepable);
}

/// `run`, `keepable` false when the answer says nothing of the grammar
/// (#379 review): swala couldn't run or wait for the probe.
fn runKept(gpa: std.mem.Allocator, io: std.Io, p: Prober, lib: []const u8, symbol: []const u8, highlights: []const u8, injections: []const u8, why: *[max_why]u8, keepable: *bool) Verdict {
    if (builtin.os.tag == .windows) return runJob(gpa, io, p, lib, symbol, highlights, injections, why, keepable);
    if (builtin.os.tag != .linux) return .works;
    keepable.* = false;
    const linux = std.os.linux;
    var argv_buf: [8][]const u8 = undefined;
    if (p.argv.len + 2 > argv_buf.len) return refused(why, "too many arguments", .{});
    @memcpy(argv_buf[0..p.argv.len], p.argv);
    argv_buf[p.argv.len] = lib;
    argv_buf[p.argv.len + 1] = symbol;
    ignoreSigpipe();
    const child = std.process.spawn(io, .{ .argv = argv_buf[0 .. p.argv.len + 2], .stdin = .pipe, .stdout = .ignore, .stderr = .pipe }) catch |e| return refused(why, "the probe couldn't run ({t})", .{e});
    const pid = child.id.?;
    const err_fd = child.stderr.?.handle;
    {
        const flags = linux.fcntl(err_fd, linux.F.GETFL, 0);
        _ = linux.fcntl(err_fd, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
    }
    defer _ = linux.close(err_fd);
    // The queries, then the end of its input. The child reads them all
    // before it loads anything.
    {
        const to = child.stdin.?;
        to.writeStreamingAll(io, highlights) catch {};
        to.writeStreamingAll(io, &.{0}) catch {};
        to.writeStreamingAll(io, injections) catch {};
        to.close(io);
    }
    var said: usize = 0;
    var status: i32 = 0;
    var waited: u32 = 0;
    const step_ms = 5;
    while (true) {
        // Its stderr read as it comes, so it never blocks on a full pipe;
        // past `why`, read and dropped (#379 review).
        said = drain(err_fd, why, said);
        var st: i32 = 0;
        const rc = linux.wait4(pid, &st, linux.W.NOHANG, null);
        if (linux.errno(rc) == .SUCCESS and rc == pid) {
            status = st;
            break;
        }
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .INTR) return refused(why, "the probe couldn't be waited for", .{});
        keepable.* = true;
        if (waited >= p.timeout_ms) {
            _ = linux.kill(pid, .KILL);
            var gone: i32 = 0;
            while (linux.errno(linux.wait4(pid, &gone, 0, null)) == .INTR) {}
            return .timed_out;
        }
        var ts_: linux.timespec = .{ .sec = 0, .nsec = step_ms * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts_, null);
        waited += step_ms;
    }
    keepable.* = true;
    said = drain(err_fd, why, said);
    const raw: u32 = @bitCast(status);
    if (linux.W.IFSIGNALED(raw)) return .{ .crashed = @backingInt(linux.W.TERMSIG(raw)) };
    const code = linux.W.EXITSTATUS(raw);
    if (code == 0) return .works;
    if (code == 2) return .{ .refused = oneLine(why[0..said]) };
    return refused(why, "the probe ended with {d}", .{code});
}

/// `runKept` on Windows (#672): the child through `format.Job`, which
/// reads its stderr, ends it past the deadline (a job object, with
/// whatever it started) and keeps its whole exit status. An exception's
/// status (0xC0000000 and up: an access violation is 0xC0000005) is a
/// crash, as is 3, what Zig's own handler aborts with after printing a
/// fault.
fn runJob(gpa: std.mem.Allocator, io: std.Io, p: Prober, lib: []const u8, symbol: []const u8, highlights: []const u8, injections: []const u8, why: *[max_why]u8, keepable: *bool) Verdict {
    keepable.* = false;
    var argv_buf: [8][]const u8 = undefined;
    if (p.argv.len + 2 > argv_buf.len) return refused(why, "too many arguments", .{});
    @memcpy(argv_buf[0..p.argv.len], p.argv);
    argv_buf[p.argv.len] = lib;
    argv_buf[p.argv.len + 1] = symbol;
    const queries = std.mem.concat(gpa, u8, &.{ highlights, &.{0}, injections }) catch return refused(why, "out of memory", .{});
    defer gpa.free(queries);
    const format = @import("../format.zig");
    const job = format.Job.start(gpa, io, argv_buf[0 .. p.argv.len + 2], null, queries, null, .{ .any_exit = true, .timeout_ms = p.timeout_ms }) catch |e| return refused(why, "the probe couldn't run ({t})", .{e});
    defer job.deinit();
    while (!job.done()) io.sleep(.fromMilliseconds(5), .awake) catch {};
    if (job.timed_out) {
        keepable.* = true;
        return .timed_out;
    }
    const status = job.status orelse return refused(why, "{s}", .{oneLine(job.outcome.failed)});
    keepable.* = true;
    if (status >= 0xC0000000 or status == 3) return .{ .crashed = status };
    if (status == 0) return .works;
    if (status == 2) {
        const n = @min(job.errors.len, why.len);
        @memcpy(why[0..n], job.errors[0..n]);
        return .{ .refused = oneLine(why[0..n]) };
    }
    return refused(why, "the probe ended with {d}", .{status});
}

/// What `fd` has now: into `why` past `said` while it has room, the rest
/// read and dropped. The new `said`.
fn drain(fd: std.os.linux.fd_t, why: *[max_why]u8, said: usize) usize {
    const linux = std.os.linux;
    var n = said;
    var spill: [4096]u8 = undefined;
    while (true) {
        const room = n < why.len;
        const rc = if (room) linux.read(fd, why[n..].ptr, why.len - n) else linux.read(fd, &spill, spill.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return n;
        if (room) n += rc;
    }
}

fn refused(why: *[max_why]u8, comptime fmt: []const u8, args: anytype) Verdict {
    return .{ .refused = std.fmt.bufPrint(why, fmt, args) catch why[0..] };
}

/// `text`'s first line, valid UTF-8.
fn oneLine(text: []const u8) []const u8 {
    var t = text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
    while (t.len > 0 and !std.unicode.utf8ValidateSlice(t)) t = t[0 .. t.len - 1];
    return t;
}

/// A write to a pipe whose reader is gone raises SIGPIPE: made EPIPE,
/// unless the program already handles it.
fn ignoreSigpipe() void {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    var old: linux.Sigaction = undefined;
    _ = linux.sigaction(.PIPE, null, &old);
    if (old.handler.handler != linux.SIG.DFL) return;
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ign, null);
}

/// `run`, unless `p.cache` holds an answer for `lib` as it is now; a new
/// answer kept there (but a timeout).
pub fn check(gpa: std.mem.Allocator, io: std.Io, p: Prober, lib: []const u8, symbol: []const u8, highlights: []const u8, injections: []const u8, why: *[max_why]u8) Verdict {
    const st = std.Io.Dir.cwd().statFile(io, lib, .{}) catch |e| return refused(why, "it can't be read ({t})", .{e});
    const size = st.size;
    const mtime: i128 = st.mtime.toNanoseconds();
    const cache = p.cache orelse return run(gpa, io, p, lib, symbol, highlights, injections, why);
    const keepable = std.mem.indexOfAny(u8, lib, "\t\n\r") == null;
    const key = keyOf(symbol, highlights, injections);
    const text = std.Io.Dir.cwd().readFileAlloc(io, cache, gpa, .limited(max_cached * 512)) catch "";
    defer if (text.len > 0) gpa.free(text);
    if (keepable) if (find(text, lib, size, mtime, key)) |line| {
        if (std.mem.eql(u8, line.verdict, "works")) return .works;
        if (std.mem.eql(u8, line.verdict, "crashed")) return .{ .crashed = std.fmt.parseInt(u32, line.detail, 10) catch 0 };
        if (std.mem.eql(u8, line.verdict, "refused")) {
            const n = @min(line.detail.len, why.len);
            @memcpy(why[0..n], line.detail[0..n]);
            return .{ .refused = why[0..n] };
        }
    };
    var ran = true;
    const v = runKept(gpa, io, p, lib, symbol, highlights, injections, why, &ran);
    if (keepable and ran and v != .timed_out) keep(gpa, io, cache, text, lib, size, mtime, key, v) catch |e| log.info("{s}: its probe's answer not kept: {t}", .{ lib, e });
    return v;
}

const log = std.log.scoped(.swala);

const Line = struct { size: u64, mtime: i128, key: u64, verdict: []const u8, detail: []const u8, path: []const u8 };

/// What else an answer depends on (#379 review): the symbol and both
/// queries, hashed.
fn keyOf(symbol: []const u8, highlights: []const u8, injections: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    for ([_][]const u8{ symbol, highlights, injections }) |part| {
        h.update(std.mem.asBytes(&part.len));
        h.update(part);
    }
    return h.final();
}

/// A cache line: `v2 \t size \t mtime \t key \t verdict \t detail \t
/// path` (`key` in hex; v1's lines, keyless, read as none).
fn parseLine(text: []const u8) ?Line {
    var it = std.mem.splitScalar(u8, text, '\t');
    if (!std.mem.eql(u8, it.next() orelse return null, "v2")) return null;
    const size = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const mtime = std.fmt.parseInt(i128, it.next() orelse return null, 10) catch return null;
    const key = std.fmt.parseInt(u64, it.next() orelse return null, 16) catch return null;
    const verdict = it.next() orelse return null;
    const detail = it.next() orelse return null;
    const path = it.rest();
    if (path.len == 0) return null;
    return .{ .size = size, .mtime = mtime, .key = key, .verdict = verdict, .detail = detail, .path = path };
}

fn find(text: []const u8, lib: []const u8, size: u64, mtime: i128, key: u64) ?Line {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = parseLine(raw) orelse continue;
        if (std.mem.eql(u8, l.path, lib) and l.size == size and l.mtime == mtime and l.key == key) return l;
    }
    return null;
}

/// `old`'s lines for other libraries (at most `max_cached` - 1) and
/// this one's answer, written through a temporary file and renamed.
fn keep(gpa: std.mem.Allocator, io: std.Io, cache: []const u8, old: []const u8, lib: []const u8, size: u64, mtime: i128, key: u64, v: Verdict) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |raw| {
        const l = parseLine(raw) orelse continue;
        // This answer's old line, and the library's lines from before it changed.
        if ((std.mem.eql(u8, l.path, lib) and (l.key == key or l.size != size or l.mtime != mtime)) or n + 1 >= max_cached) continue;
        try out.appendSlice(gpa, raw);
        try out.append(gpa, '\n');
        n += 1;
    }
    var detail_buf: [max_why]u8 = undefined;
    const verdict: []const u8, const detail: []const u8 = switch (v) {
        .works => .{ "works", "" },
        .crashed => |sig| .{ "crashed", std.fmt.bufPrint(&detail_buf, "{d}", .{sig}) catch "" },
        .refused => |why| blk: {
            // No tabs or newlines in a field.
            const d = detail_buf[0..@min(why.len, detail_buf.len)];
            for (d, why[0..d.len]) |*o, c| o.* = if (c == '\t' or c == '\n' or c == '\r') ' ' else c;
            break :blk .{ "refused", d };
        },
        .timed_out => return,
    };
    try out.print(gpa, "v2\t{d}\t{d}\t{x}\t{s}\t{s}\t{s}\n", .{ size, mtime, key, verdict, detail, lib });
    if (std.fs.path.dirname(cache)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.new", .{cache});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = out.items });
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), cache, io);
}

const testing = std.testing;
const build_options = @import("build_options");

fn probeHost() Prober {
    return .{ .io = testing.io, .argv = &.{build_options.probe_host}, .timeout_ms = 5000 };
}

fn supported() bool {
    return (builtin.os.tag == .linux or builtin.os.tag == .windows) and @import("languages.zig").Library.loads_grammars;
}

test "probe (#362): a grammar that works; one too old, one whose queries don't compile: refused, why said" {
    if (!supported()) return error.SkipZigTest;
    var why: [max_why]u8 = undefined;
    try testing.expectEqual(.works, std.meta.activeTag(run(testing.allocator, testing.io, probeHost(), build_options.test_grammar, "tree_sitter_testgrammar", ts.highlights_json, "", &why)));
    const old = run(testing.allocator, testing.io, probeHost(), build_options.test_grammar_faults, "tree_sitter_old", "", "", &why);
    try testing.expect(old == .refused);
    try testing.expect(std.mem.indexOf(u8, old.refused, "ABI 1") != null);
    const bad = run(testing.allocator, testing.io, probeHost(), build_options.test_grammar, "tree_sitter_testgrammar", "(no_such_node) @x", "", &why);
    try testing.expect(bad == .refused);
    try testing.expect(std.mem.indexOf(u8, bad.refused, "highlights") != null);
    const none = run(testing.allocator, testing.io, probeHost(), build_options.test_grammar, "tree_sitter_nothing", "", "", &why);
    try testing.expect(none == .refused);
    try testing.expect(std.mem.indexOf(u8, none.refused, "tree_sitter_nothing") != null);
}

test "probe (#362): a grammar that faults: the child dies, swala doesn't; one that never returns: timed out" {
    if (!supported()) return error.SkipZigTest;
    var why: [max_why]u8 = undefined;
    const fault = run(testing.allocator, testing.io, probeHost(), build_options.test_grammar_faults, "tree_sitter_fault", "", "", &why);
    // Killed by a signal: SIGSEGV, or SIGABRT where Zig's own handler
    // catches the fault, writes its trace and aborts.
    // On Windows (#672) an access violation's status, or 3 from Zig's
    // handler.
    try testing.expect(fault == .crashed);
    if (builtin.os.tag == .windows)
        try testing.expect(fault.crashed == 0xC0000005 or fault.crashed == 3)
    else
        try testing.expect(fault.crashed == @backingInt(std.os.linux.SIG.SEGV) or fault.crashed == @backingInt(std.os.linux.SIG.ABRT));
    var p = probeHost();
    p.timeout_ms = 300;
    try testing.expectEqual(.timed_out, std.meta.activeTag(run(testing.allocator, testing.io, p, build_options.test_grammar_faults, "tree_sitter_hang", "", "", &why)));
}

test "probe (#362): answers kept per library; not probed again until it changes; a timeout not kept; a bad cache file read around" {
    if (!supported()) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = testing.allocator;
    const lib = try std.fmt.allocPrint(a, "{s}/grammar.so", .{root});
    defer a.free(lib);
    const cache = try std.fmt.allocPrint(a, "{s}/grammars.txt", .{root});
    defer a.free(cache);
    try std.Io.Dir.cwd().copyFile(build_options.test_grammar, std.Io.Dir.cwd(), lib, testing.io, .{});
    // Junk before it: read around.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "grammars.txt", .data = "nonsense\nv1\tx\ty\tworks\t\t/elsewhere\n" });
    var p = probeHost();
    p.cache = cache;
    var why: [max_why]u8 = undefined;
    try testing.expectEqual(.works, std.meta.activeTag(check(a, testing.io, p, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why)));
    // Kept: no program to run, still the answer.
    var gone = p;
    gone.argv = &.{"/nonexistent/swala-probe"};
    try testing.expectEqual(.works, std.meta.activeTag(check(a, testing.io, gone, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why)));
    // Changed (another size): probed again.
    {
        const f = try std.Io.Dir.cwd().openFile(testing.io, lib, .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.writePositionalAll(testing.io, "x", (try f.stat(testing.io)).size);
    }
    try testing.expect(check(a, testing.io, gone, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why) == .refused);
    // A timeout isn't kept.
    var slow = probeHost();
    slow.cache = cache;
    slow.timeout_ms = 200;
    try testing.expectEqual(.timed_out, std.meta.activeTag(check(a, testing.io, slow, build_options.test_grammar_faults, "tree_sitter_hang", "", "", &why)));
    const text = try tmp.dir.readFileAlloc(testing.io, "grammars.txt", a, .limited(1 << 20));
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "tree_sitter_hang") == null and std.mem.indexOf(u8, text, "faults") == null);
}

test "probe (#379 review): a probe that couldn't run isn't kept; another symbol or other queries probed again" {
    if (!supported()) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = testing.allocator;
    const lib = try std.fmt.allocPrint(a, "{s}/grammar.so", .{root});
    defer a.free(lib);
    const cache = try std.fmt.allocPrint(a, "{s}/grammars.txt", .{root});
    defer a.free(cache);
    try std.Io.Dir.cwd().copyFile(build_options.test_grammar, std.Io.Dir.cwd(), lib, testing.io, .{});
    var p = probeHost();
    p.cache = cache;
    var gone = p;
    gone.argv = &.{"/nonexistent/swala-probe"};
    var why: [max_why]u8 = undefined;
    // Swala's side failed, not the grammar: asked again next time.
    try testing.expect(check(a, testing.io, gone, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why) == .refused);
    try testing.expectEqual(.works, std.meta.activeTag(check(a, testing.io, p, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why)));
    // Kept for that symbol and those queries only.
    try testing.expectEqual(.works, std.meta.activeTag(check(a, testing.io, gone, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why)));
    const other = check(a, testing.io, p, lib, "tree_sitter_nothing", ts.highlights_json, "", &why);
    try testing.expect(other == .refused and std.mem.indexOf(u8, other.refused, "tree_sitter_nothing") != null);
    const bad = check(a, testing.io, p, lib, "tree_sitter_testgrammar", "(no_such_node) @x", "", &why);
    try testing.expect(bad == .refused and std.mem.indexOf(u8, bad.refused, "highlights") != null);
    // Both answers kept side by side.
    try testing.expectEqual(.works, std.meta.activeTag(check(a, testing.io, gone, lib, "tree_sitter_testgrammar", ts.highlights_json, "", &why)));
    try testing.expect(check(a, testing.io, gone, lib, "tree_sitter_testgrammar", "(no_such_node) @x", "", &why) == .refused);
}
