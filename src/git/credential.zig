// SPDX-License-Identifier: MIT

//! Credentials for an HTTPS remote through git's credential helpers
//! (#449, https://git-scm.com/docs/gitcredentials,
//! https://git-scm.com/docs/git-credential#IOFMT): swala stores none.
//!
//! The helpers are `credential.helper`'s values, in git's order: the
//! user's files, then the repository's own config, which callers pass
//! only for a trusted folder (a `!` helper is a shell command: an
//! untrusted folder's config would run code). An empty value clears the
//! list before it, as git's does.
//!
//! Each helper runs as git runs it: `!cmd` as `cmd`, an absolute path as
//! itself, else `git credential-<value>`, with the action (`get`,
//! `store`, `erase`) after it, through `/bin/sh -c` (on Windows without
//! a shell, `argv`). It reads
//! `key=value` lines and a blank line on stdin; `get` answers lines on
//! stdout (at most `max_answer` bytes), `quit=1` stopping the search. A
//! field holding a newline or NUL is refused before anything runs (it
//! would forge another field: git's CVE-2020-5260). A helper that fails
//! is passed over, as git does. `Credential.stop` set kills one running
//! and what it started (Linux; its own process group): `Cancelled`.
//!
//! Passwords are zeroed when freed, and never logged.
// ponytail: `credential.<url>.helper` and `credential.useHttpPath` aren't
// read (only the plain `credential.helper`); no timeout on a helper:
// one that hangs holds its fetch until the caller cancels (on Windows
// the cancel is seen once it ends).

const std = @import("std");
const builtin = @import("builtin");
const git_config = @import("../project/git_config.zig");

pub const max_answer = 64 << 10;

const slog = std.log.scoped(.swala);

pub const Error = error{ OutOfMemory, Unsafe, Cancelled };

/// What a helper is asked about, and what it answers.
pub const Credential = struct {
    gpa: std.mem.Allocator,
    protocol: []const u8,
    /// With `:port` when there's one.
    host: []const u8,
    username: ?[]u8 = null,
    password: ?[]u8 = null,
    /// Set from another thread to stop: a helper running is killed
    /// (#470, Linux), and `fill` ends `Cancelled`.
    stop: ?*const std.atomic.Value(bool) = null,

    pub fn deinit(c: *Credential) void {
        if (c.username) |u| c.gpa.free(u);
        if (c.password) |p| {
            std.crypto.secureZero(u8, p);
            c.gpa.free(p);
        }
        c.username = null;
        c.password = null;
    }

    pub fn complete(c: *const Credential) bool {
        return c.username != null and c.password != null;
    }
};

/// The helpers configured, in `arena`: `credential.helper` in the user's
/// git config files, then in `repo_config` (a trusted folder's `config`
/// path, else null).
pub fn helpers(arena: std.mem.Allocator, io: std.Io, places: git_config.Places, repo_config: ?[]const u8) error{OutOfMemory}![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    if (places.home) |home| if (std.fs.path.isAbsolute(home)) {
        const xdg = if (places.xdg_config_home) |x| if (x.len > 0 and std.fs.path.isAbsolute(x)) x else null else null;
        const config_dir = xdg orelse try std.fs.path.join(arena, &.{ home, ".config" });
        try files.append(arena, try std.fs.path.join(arena, &.{ config_dir, "git", "config" }));
        try files.append(arena, try std.fs.path.join(arena, &.{ home, ".gitconfig" }));
    };
    if (repo_config) |r| try files.append(arena, r);
    var out: std.ArrayList([]const u8) = .empty;
    for (files.items) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(git_config.max_file)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        for (try git_config.all(arena, text, "credential", "helper")) |v| {
            if (v.len == 0) out.clearRetainingCapacity() else try out.append(arena, v);
        }
    }
    return out.items;
}

/// Asks each helper in turn until one answers both a username and a
/// password; true when one did.
pub fn fill(io: std.Io, list: []const []const u8, c: *Credential) Error!bool {
    try check(c);
    for (list) |h| {
        var answer: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, answer.items);
            answer.deinit(c.gpa);
        }
        runHelper(c.gpa, io, h, "get", c, &answer) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return error.Cancelled,
            else => continue, // passed over, as git does
        };
        var quit = false;
        var lines = std.mem.splitScalar(u8, answer.items, '\n');
        while (lines.next()) |line| {
            // A blank line ends the answer, as git reads it.
            if (line.len == 0 and lines.index != null) break;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..eq];
            const value = line[eq + 1 ..];
            // Each new value copied before the old one goes: a failed
            // copy leaves the field as it was.
            if (std.mem.eql(u8, key, "username")) {
                const v = try c.gpa.dupe(u8, value);
                if (c.username) |u| c.gpa.free(u);
                c.username = v;
            } else if (std.mem.eql(u8, key, "password")) {
                const v = try c.gpa.dupe(u8, value);
                if (c.password) |p| {
                    std.crypto.secureZero(u8, p);
                    c.gpa.free(p);
                }
                c.password = v;
            } else if (std.mem.eql(u8, key, "quit")) {
                quit = std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
            }
        }
        if (c.complete()) return true;
        if (quit) return false;
    }
    return false;
}

/// Tells every helper the credential worked (`store`).
pub fn approve(io: std.Io, list: []const []const u8, c: *const Credential) Error!void {
    try tell(io, list, "store", c);
}

/// Tells every helper the credential failed (`erase`).
pub fn reject(io: std.Io, list: []const []const u8, c: *const Credential) Error!void {
    try tell(io, list, "erase", c);
}

fn tell(io: std.Io, list: []const []const u8, action: []const u8, c: *const Credential) Error!void {
    try check(c);
    for (list) |h| {
        var sink: std.ArrayList(u8) = .empty;
        defer sink.deinit(c.gpa);
        runHelper(c.gpa, io, h, action, c, &sink) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return error.Cancelled,
            else => {},
        };
    }
}

/// No field may hold a newline or NUL: it would forge another.
fn check(c: *const Credential) Error!void {
    for ([_]?[]const u8{ c.protocol, c.host, c.username, c.password }) |f| if (f) |v| {
        if (std.mem.indexOfAny(u8, v, "\n\x00") != null) return error.Unsafe;
    };
}

fn readAll(gpa: std.mem.Allocator, io: std.Io, f: std.Io.File, stop: ?*const std.atomic.Value(bool), out: *std.ArrayList(u8)) !void {
    var buf: [4096]u8 = undefined;
    var rbuf: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &rbuf);
    while (true) {
        // A stop looked at every 50 ms while nothing comes (Linux).
        if (builtin.os.tag == .linux) if (stop) |s| while (r.interface.bufferedLen() == 0) {
            if (s.load(.acquire)) return error.Cancelled;
            var pfd = [_]std.os.linux.pollfd{.{ .fd = f.handle, .events = std.os.linux.POLL.IN, .revents = 0 }};
            if (std.os.linux.poll(&pfd, 1, 50) != 0) break;
        };
        const n = r.interface.readSliceShort(&buf) catch return error.ReadFailed;
        if (n == 0) return;
        if (out.items.len + n > max_answer) return error.TooLarge;
        try out.appendSlice(gpa, buf[0..n]);
    }
}

/// How helper `h` runs with `action`, in `a`; null when it can't here.
/// Through `/bin/sh -c` as git runs it; on Windows (#470) without a
/// shell: a name as `git credential-<name>`, an absolute path as that
/// program, their words split at spaces.
// ponytail: on Windows a `!` command, or words in quotes, would need Git
// for Windows' `sh`: passed over (logged); found and used, they'd run.
pub fn argv(a: std.mem.Allocator, h: []const u8, action: []const u8, windows: bool) error{OutOfMemory}!?[]const []const u8 {
    if (!windows) {
        const cmd = if (h[0] == '!')
            try std.mem.concat(a, u8, &.{ h[1..], " ", action })
        else if (std.fs.path.isAbsolute(h))
            try std.mem.concat(a, u8, &.{ h, " ", action })
        else
            try std.mem.concat(a, u8, &.{ "git credential-", h, " ", action });
        return try a.dupe([]const u8, &.{ "/bin/sh", "-c", cmd });
    }
    if (h[0] == '!' or std.mem.indexOfAny(u8, h, "\"'") != null) return null;
    var out: std.ArrayList([]const u8) = .empty;
    if (std.fs.path.isAbsoluteWindows(h) or std.fs.path.isAbsolutePosix(h)) {
        // A path may hold spaces ("C:/Program Files/…"): taken whole.
        try out.append(a, h);
    } else {
        var words = std.mem.tokenizeAny(u8, h, " \t");
        try out.append(a, "git");
        try out.append(a, try std.mem.concat(a, u8, &.{ "credential-", words.next() orelse return null }));
        while (words.next()) |w| try out.append(a, w);
    }
    try out.append(a, action);
    return out.items;
}

/// Runs helper `h` with `action`, `c` on its stdin, its stdout (at most
/// `max_answer`) into `out`.
fn runHelper(gpa: std.mem.Allocator, io: std.Io, h: []const u8, action: []const u8, c: *const Credential, out: *std.ArrayList(u8)) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const args = try argv(arena.allocator(), h, action, builtin.os.tag == .windows) orelse {
        slog.info("credential: {s} passed over: it needs a shell", .{h});
        return error.HelperFailed;
    };
    var input: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, input.items);
        input.deinit(gpa);
    }
    try input.print(gpa, "protocol={s}\nhost={s}\n", .{ c.protocol, c.host });
    if (c.username) |u| try input.print(gpa, "username={s}\n", .{u});
    if (c.password) |p| try input.print(gpa, "password={s}\n", .{p});
    try input.append(gpa, '\n');
    // A group of its own (Linux): a stop kills what it started too, so
    // nothing holds its stdout open.
    var child = try std.process.spawn(io, .{ .argv = args, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore, .pgid = if (builtin.os.tag == .linux) 0 else null });
    // A helper that doesn't read its input: written as far as it goes.
    child.stdin.?.writeStreamingAll(io, input.items) catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    readAll(gpa, io, child.stdout.?, c.stop, out) catch |e| {
        if (builtin.os.tag == .linux) if (child.id) |pid| {
            _ = std.os.linux.kill(-pid, .KILL);
        };
        child.kill(io); // reaps it too: no wait after
        return e;
    };
    const term = child.wait(io) catch return error.HelperFailed;
    if (term != .exited or term.exited != 0) return error.HelperFailed;
}

const testing = std.testing;

/// A helper script in `dir`: answers `get` with u/p (or quits), logs
/// each action and what it was told.
fn writeHelper(dir: std.Io.Dir, name: []const u8, answer: []const u8) !void {
    var buf: [512]u8 = undefined;
    const script = try std.fmt.bufPrint(&buf,
        \\#!/bin/sh
        \\log="$(dirname "$0")/log"
        \\echo "{s} $1" >> "$log"
        \\cat >> "$log"
        \\if [ "$1" = get ]; then printf '{s}'; fi
        \\
    , .{ name, answer });
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
}

test "helpers: the user's files then a trusted repository's, an empty value clearing those before" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try tmp.dir.createDirPath(testing.io, "xdg/git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "xdg/git/config", .data = "[credential]\n\thelper = first\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitconfig", .data = "[credential]\n\thelper = store\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo-config", .data = "[credential]\n\thelper =\n\thelper = \"!echo hi\"\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var xdg_buf: [std.fs.max_path_bytes]u8 = undefined;
    const places: git_config.Places = .{ .home = root, .xdg_config_home = try std.fmt.bufPrint(&xdg_buf, "{s}/xdg", .{root}) };
    const user = try helpers(arena.allocator(), testing.io, places, null);
    try testing.expectEqual(@as(usize, 2), user.len);
    try testing.expectEqualStrings("first", user[0]);
    try testing.expectEqualStrings("store", user[1]);
    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
    const trusted = try helpers(arena.allocator(), testing.io, places, try std.fmt.bufPrint(&cfg_buf, "{s}/repo-config", .{root}));
    try testing.expectEqual(@as(usize, 1), trusted.len);
    try testing.expectEqualStrings("!echo hi", trusted[0]);
}

test "fill asks helpers in turn until one answers; store and erase told to each; a newline in a field runs nothing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeHelper(tmp.dir, "empty", "");
    try writeHelper(tmp.dir, "full", "username=u\\npassword=p w\\n");
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const list = [_][]const u8{
        try std.fmt.bufPrint(&a_buf, "{s}/empty", .{root}),
        try std.fmt.bufPrint(&b_buf, "!'{s}/full'", .{root}),
    };
    var c: Credential = .{ .gpa = testing.allocator, .protocol = "https", .host = "example.org:8443" };
    defer c.deinit();
    try testing.expect(try fill(testing.io, &list, &c));
    try testing.expectEqualStrings("u", c.username.?);
    try testing.expectEqualStrings("p w", c.password.?);
    try approve(testing.io, &list, &c);
    try reject(testing.io, &list, &c);
    const log = try tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(log);
    try testing.expectEqualStrings(
        \\empty get
        \\protocol=https
        \\host=example.org:8443
        \\
        \\full get
        \\protocol=https
        \\host=example.org:8443
        \\
        \\empty store
        \\protocol=https
        \\host=example.org:8443
        \\username=u
        \\password=p w
        \\
        \\full store
        \\protocol=https
        \\host=example.org:8443
        \\username=u
        \\password=p w
        \\
        \\empty erase
        \\protocol=https
        \\host=example.org:8443
        \\username=u
        \\password=p w
        \\
        \\full erase
        \\protocol=https
        \\host=example.org:8443
        \\username=u
        \\password=p w
        \\
        \\
    , log);
    var bad: Credential = .{ .gpa = testing.allocator, .protocol = "https", .host = "evil.org\nhost=github.com" };
    defer bad.deinit();
    try testing.expectError(error.Unsafe, fill(testing.io, &list, &bad));
    const after = try tmp.dir.readFileAlloc(testing.io, "log", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(after);
    try testing.expectEqual(log.len, after.len);
}

test "a helper's quit=1 stops the search; one that fails is passed over" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeHelper(tmp.dir, "quits", "quit=1\\n");
    try writeHelper(tmp.dir, "full", "username=u\\npassword=p\\n");
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    var c: Credential = .{ .gpa = testing.allocator, .protocol = "https", .host = "x.org" };
    defer c.deinit();
    const quitting = [_][]const u8{ try std.fmt.bufPrint(&a_buf, "{s}/quits", .{root}), try std.fmt.bufPrint(&b_buf, "{s}/full", .{root}) };
    try testing.expect(!try fill(testing.io, &quitting, &c));
    const failing = [_][]const u8{ "!exit 3", "/nonexistent/helper", quitting[1] };
    try testing.expect(try fill(testing.io, &failing, &c));
    try testing.expectEqualStrings("u", c.username.?);
}

test "an answer ends at its blank line; a failed copy leaves no freed field behind (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try writeHelper(tmp.dir, "ends", "username=u\\npassword=p\\n\\npassword=evil\\n");
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    const list = [_][]const u8{try std.fmt.bufPrint(&a_buf, "{s}/ends", .{root})};
    {
        var c: Credential = .{ .gpa = testing.allocator, .protocol = "https", .host = "x.org" };
        defer c.deinit();
        try testing.expect(try fill(testing.io, &list, &c));
        try testing.expectEqualStrings("p", c.password.?);
    }
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        var fail: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        var c: Credential = .{ .gpa = fail.allocator(), .protocol = "https", .host = "x.org" };
        defer c.deinit();
        c.username = fail.allocator().dupe(u8, "hint") catch continue;
        _ = fill(testing.io, &list, &c) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
    }
}

test "argv (#470): on Windows a helper runs without a shell: git's own by name, a program by path, a `!` command refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { h: []const u8, want: ?[]const []const u8 };
    for ([_]Case{
        .{ .h = "manager", .want = &.{ "git", "credential-manager", "get" } },
        .{ .h = "store --file C:/x/creds", .want = &.{ "git", "credential-store", "--file", "C:/x/creds", "get" } },
        .{ .h = "C:/Program Files/Git/mingw64/bin/git-credential-manager.exe", .want = &.{ "C:/Program Files/Git/mingw64/bin/git-credential-manager.exe", "get" } },
        .{ .h = "!f() { echo x; }; f", .want = null },
        .{ .h = "store --file \"C:/a b\"", .want = null },
    }) |c| {
        const got = try argv(a, c.h, "get", true);
        if (c.want) |w| {
            try testing.expectEqual(w.len, got.?.len);
            for (w, got.?) |x, y| try testing.expectEqualStrings(x, y);
        } else try testing.expectEqual(null, got);
    }
    // Elsewhere, through the shell as git does.
    const sh = (try argv(a, "store --file x", "erase", false)).?;
    try testing.expectEqualStrings("/bin/sh", sh[0]);
    try testing.expectEqualStrings("git credential-store --file x erase", sh[2]);
}

test "a helper that hangs is stopped by its stop flag, what it started too (#470)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var stop: std.atomic.Value(bool) = .init(false);
    var c: Credential = .{ .gpa = testing.allocator, .protocol = "https", .host = "x.org", .stop = &stop };
    defer c.deinit();
    const Stopper = struct {
        fn run(s: *std.atomic.Value(bool)) void {
            testing.io.sleep(.fromMilliseconds(150), .awake) catch {};
            s.store(true, .release);
        }
    };
    const t = try std.Thread.spawn(.{}, Stopper.run, .{&stop});
    defer t.join();
    const started = std.Io.Clock.awake.now(testing.io);
    // A child of the shell holds its stdout: killed with it.
    const list = [_][]const u8{ "!sleep 30; true", "!echo username=u; echo password=p" };
    try testing.expectError(error.Cancelled, fill(testing.io, &list, &c));
    const ms = @divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds - started.nanoseconds, std.time.ns_per_ms);
    try testing.expect(ms < 5000);
    try testing.expect(c.password == null);
}
