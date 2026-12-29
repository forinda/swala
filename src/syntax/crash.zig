// SPDX-License-Identifier: MIT

//! Crash flags per language (#259): a grammar is C code run over files
//! from anywhere, and a bug in it takes swala down with it. So before
//! a parse swala leaves a file, `crashed-<language>`, in its state
//! directory, and removes it after. If swala dies mid-parse the file
//! stays, and the next start sees it: that language is parsed no more
//! (the small lexer colors it instead) until Reload Plugins (`forget`) or
//! the file is deleted.
//!
//! Parses of one language can overlap (the worker's, and an embedded
//! block's on the UI thread), so the file comes with the first and goes
//! with the last.
//!
//! The file is `crashed-<language>-<pid>`: a flag counts only once its
//! process is gone, so a second swala parsing the same language doesn't
//! turn it off. Ctrl-C and SIGTERM/SIGHUP aren't crashes: their handler
//! (`Names.install`) removes this process's flags before it ends.
// ponytail: Linux only (pids from `getpid`, liveness from /proc); on
// other systems no flags are kept. Other deaths mid-parse (SIGKILL, the OOM killer, a panic on
// the UI thread) leave a flag too, and turn a good grammar off until
// the file is deleted; the warning names it. Telling those apart needs
// a supervisor process.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

const log = std.log.scoped(.syntax);

pub const Flags = struct {
    io: Io,
    /// The state directory; null: no flags, nothing is remembered.
    dir: ?Io.Dir,
    /// `dir`'s path, for messages.
    path: []const u8 = "",
    /// This process, in flag names.
    pid: u32 = 0,
    /// Whether process `pid` is running (tests replace it).
    alive: *const fn (Io, u32) bool = procAlive,
    mutex: Io.Mutex = .init,
    /// Parses running, per language.
    running: [max_languages]Entry = @splat(.{}),

    const max_languages = @import("languages.zig").max;
    const Entry = struct { name: []const u8 = "", count: u32 = 0 };

    /// Whether flags are kept on this system.
    pub const supported = builtin.os.tag == .linux;

    /// Flags in `dir`; none where not `supported`.
    pub fn init(io: Io, dir: ?Io.Dir) Flags {
        if (!supported) return .{ .io = io, .dir = null };
        return .{ .io = io, .dir = dir, .pid = @intCast(linux.getpid()) };
    }

    /// Whether a swala that's gone was parsing `language` when it
    /// stopped: a flag of `language` whose process isn't running.
    pub fn crashed(f: *Flags, language: []const u8) bool {
        const dir = f.dir orelse return false;
        var it = dir.iterate();
        while (it.next(f.io) catch return false) |e| {
            const pid = pidOf(e.name, language) orelse continue;
            if (pid != f.pid and !f.alive(f.io, pid)) return true;
        }
        return false;
    }

    /// Before a parse of `language`.
    pub fn enter(f: *Flags, language: []const u8) void {
        const dir = f.dir orelse return;
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        const e = f.entry(language) orelse return;
        e.count += 1;
        if (e.count > 1) return;
        var buf: [max_name]u8 = undefined;
        const name = fileName(&buf, language, f.pid) orelse return;
        dir.writeFile(f.io, .{ .sub_path = name, .data = "" }) catch |err|
            log.warn("crash flag {s}: {t}", .{ name, err });
    }

    /// After a parse of `language`, however it ended.
    pub fn leave(f: *Flags, language: []const u8) void {
        const dir = f.dir orelse return;
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        const e = f.entry(language) orelse return;
        if (e.count == 0) return;
        e.count -= 1;
        if (e.count > 0) return;
        var buf: [max_name]u8 = undefined;
        const name = fileName(&buf, language, f.pid) orelse return;
        dir.deleteFile(f.io, name) catch |err|
            log.warn("crash flag {s}: {t}", .{ name, err });
    }

    /// Flags of swalas that are gone deleted (Reload Plugins: each
    /// grammar they turned off is tried again); a running swala's and
    /// ours kept. Returns how many.
    pub fn forget(f: *Flags) usize {
        const dir = f.dir orelse return 0;
        var n: usize = 0;
        // One at a time, the folder read again after each delete (an
        // iterator isn't kept across them); bounded by what's there.
        again: while (n < 1024) {
            var it = dir.iterate();
            while (it.next(f.io) catch return n) |e| {
                if (!std.mem.startsWith(u8, e.name, "crashed-")) continue;
                const dash = std.mem.lastIndexOfScalar(u8, e.name, '-') orelse continue;
                const pid = std.fmt.parseInt(u32, e.name[dash + 1 ..], 10) catch continue;
                if (pid == f.pid or f.alive(f.io, pid)) continue;
                var buf: [max_name]u8 = undefined;
                if (e.name.len > buf.len) continue;
                @memcpy(buf[0..e.name.len], e.name);
                dir.deleteFile(f.io, buf[0..e.name.len]) catch |err| {
                    log.warn("crash flag {s}: {t}", .{ buf[0..e.name.len], err });
                    return n;
                };
                n += 1;
                continue :again;
            }
            return n;
        }
        return n;
    }

    /// `language`'s count, made on first use; null past `max_languages`.
    fn entry(f: *Flags, language: []const u8) ?*Entry {
        for (&f.running) |*e| if (std.mem.eql(u8, e.name, language)) return e;
        for (&f.running) |*e| if (e.name.len == 0) {
            e.name = language;
            return e;
        };
        return null;
    }
};

/// Where flags are kept: `$XDG_STATE_HOME/swala`, else
/// `$HOME/.local/state/swala`; null without either. Spec:
/// https://specifications.freedesktop.org/basedir-spec/latest/
pub fn stateDir(buf: []u8, xdg_state_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_state_home) |x| if (std.fs.path.isAbsolute(x))
        return std.fmt.bufPrint(buf, "{s}/swala", .{x}) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/swala", .{h}) catch null;
}

const max_name = 80;

/// `crashed-<language>-<pid>`; null for a name too long.
fn fileName(buf: []u8, language: []const u8, pid: u32) ?[]const u8 {
    return std.fmt.bufPrint(buf, "crashed-{s}-{d}", .{ language, pid }) catch null;
}

/// The pid in `name` if it's a flag of `language`.
fn pidOf(name: []const u8, language: []const u8) ?u32 {
    const prefix = "crashed-";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const rest = name[prefix.len..];
    if (rest.len <= language.len + 1 or !std.mem.startsWith(u8, rest, language) or rest[language.len] != '-') return null;
    return std.fmt.parseInt(u32, rest[language.len + 1 ..], 10) catch null;
}

/// Whether process `pid` is running: it has a `/proc` entry (Linux).
pub fn procAlive(io: Io, pid: u32) bool {
    switch (@import("builtin").os.tag) {
        .linux => {
            var buf: [32]u8 = undefined;
            const p = std.fmt.bufPrint(&buf, "/proc/{d}", .{pid}) catch return false;
            Io.Dir.cwd().access(io, p, .{}) catch return false;
            return true;
        },
        .windows => {
            // Another user's process can't be opened, but is there.
            const h = win.OpenProcess(win.query_limited, 0, pid) orelse return win.GetLastError() == win.access_denied;
            defer _ = win.CloseHandle(h);
            var code: u32 = 0;
            if (win.GetExitCodeProcess(h, &code) == 0) return true;
            return code == win.still_active;
        },
        else => {
            // Signal 0: checked, not sent; EPERM is someone else's.
            if (pid == 0 or pid > std.math.maxInt(i32)) return false;
            const rc = std.c.kill(@intCast(pid), @fromBackingInt(@intCast(0)));
            return rc == 0 or std.c.errno(rc) == .PERM;
        },
    }
}

/// The kernel32 calls `procAlive` needs on Windows.
const win = struct {
    const HANDLE = *anyopaque;
    const query_limited: u32 = 0x1000; // PROCESS_QUERY_LIMITED_INFORMATION
    const still_active: u32 = 259;
    const access_denied: u32 = 5;
    extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *u32) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
};

/// This process's id, on every system.
pub fn ownPid() u32 {
    return switch (@import("builtin").os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .windows => win.GetCurrentProcessId(),
        else => @intCast(std.c.getpid()),
    };
}

/// This process's flag names for every language, made ahead so a
/// signal handler can remove them with nothing but `unlinkat`.
pub const Names = struct {
    fd: posix.fd_t,
    names: [max_languages][max_name:0]u8,
    len: usize,

    const max_languages = @import("languages.zig").max;

    pub fn init(n: *Names, dir: Io.Dir, pid: u32, languages: []const []const u8) void {
        n.fd = dir.handle;
        n.len = 0;
        for (languages) |l| {
            if (n.len == max_languages) break;
            const name = fileName(n.names[n.len][0..max_name], l, pid) orelse continue;
            n.names[n.len][name.len] = 0;
            n.len += 1;
        }
    }

    /// Removes them, missing or not. Async-signal-safe: raw syscalls.
    pub fn remove(n: *const Names) void {
        if (!Flags.supported) return;
        for (n.names[0..n.len]) |*name| _ = linux.unlinkat(n.fd, name, 0);
    }

    var installed: ?*const Names = null;

    /// On SIGINT, SIGTERM and SIGHUP: removes `n`'s flags, then ends the
    /// process as the signal would have. `n` lives until the process ends.
    pub fn install(n: *const Names) void {
        if (!Flags.supported) return;
        installed = n;
        const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = posix.SA.RESETHAND };
        for ([_]posix.SIG{ .INT, .TERM, .HUP }) |sig| posix.sigaction(sig, &act, null);
    }

    fn onSignal(sig: posix.SIG) callconv(.c) void {
        if (installed) |n| n.remove();
        // SA_RESETHAND put the default back: raised again, it ends us.
        posix.raise(sig) catch {};
    }
};

const testing = std.testing;

fn exists(dir: Io.Dir, name: []const u8) bool {
    dir.access(testing.io, name, .{}) catch return false;
    return true;
}

/// Flags for process `pid`, with processes 1..99 alive and the rest
/// gone.
fn testFlags(dir: Io.Dir, pid: u32) Flags {
    var f: Flags = .init(testing.io, dir);
    f.pid = pid;
    f.alive = struct {
        fn alive(_: Io, p: u32) bool {
            return p < 100;
        }
    }.alive;
    return f;
}

test "procAlive: this process is, a pid no process has isn't, on every system" {
    try std.testing.expect(procAlive(std.testing.io, @import("../lsp/installs.zig").ownPid()));
    try std.testing.expect(!procAlive(std.testing.io, 0x7ffffff0));
}

test "a flag is there while a language is parsed, and stays if swala dies then" {
    if (!@import("crash.zig").Flags.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var f = testFlags(tmp.dir, 500);
    try testing.expect(!f.crashed("zig"));
    f.enter("zig");
    try testing.expect(exists(tmp.dir, "crashed-zig-500"));
    // Overlapping parses: the flag goes with the last.
    f.enter("zig");
    f.leave("zig");
    try testing.expect(exists(tmp.dir, "crashed-zig-500"));
    f.enter("json");
    f.leave("zig");
    try testing.expect(!exists(tmp.dir, "crashed-zig-500"));
    try testing.expect(exists(tmp.dir, "crashed-json-500"));
    // swala "dies" mid-parse of json: the next start (another process)
    // sees it.
    var next = testFlags(tmp.dir, 501);
    try testing.expect(next.crashed("json"));
    try testing.expect(!next.crashed("zig"));
    try testing.expect(!next.crashed("js")); // a prefix of json: not it
}

test "a flag of a swala still running isn't a crash" {
    if (!@import("crash.zig").Flags.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var running = testFlags(tmp.dir, 42); // alive
    running.enter("zig");
    var other = testFlags(tmp.dir, 501);
    try testing.expect(!other.crashed("zig"));
    // Its own flags neither.
    other.enter("json");
    try testing.expect(!other.crashed("json"));
    // Stray names are ignored.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crashed-zig-", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crashed-zig-x1", .data = "" });
    try testing.expect(!other.crashed("zig"));
}

test "on SIGINT or SIGTERM, swala's own flags are removed (Ctrl-C isn't a crash)" {
    if (!@import("crash.zig").Flags.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var f = testFlags(tmp.dir, 500);
    var other = testFlags(tmp.dir, 600); // a crashed swala's: kept
    other.enter("zig");
    f.enter("zig");
    f.enter("markdown_inline");
    var names: Names = undefined;
    names.init(tmp.dir, 500, &.{ "json", "zig", "markdown_inline" });
    names.remove(); // what the handler runs
    try testing.expect(!exists(tmp.dir, "crashed-zig-500"));
    try testing.expect(!exists(tmp.dir, "crashed-markdown_inline-500"));
    try testing.expect(exists(tmp.dir, "crashed-zig-600"));
}

test "without a state directory, flags do nothing" {
    var f: Flags = .init(testing.io, null);
    f.enter("zig");
    f.leave("zig");
    try testing.expect(!f.crashed("zig"));
}

test "flags live in the state directory: $XDG_STATE_HOME, else ~/.local/state" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/s/swala", stateDir(&buf, "/s", "/home/u").?);
    try testing.expectEqualStrings("/home/u/.local/state/swala", stateDir(&buf, null, "/home/u").?);
    try testing.expectEqualStrings("/home/u/.local/state/swala", stateDir(&buf, "rel", "/home/u").?);
    try testing.expectEqual(null, stateDir(&buf, null, null));
}

test "forgotten (Reload Plugins): a gone swala's flags deleted, a running one's and ours kept" {
    if (!@import("crash.zig").Flags.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crashed-markdown_inline-3277871", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crashed-zig-42", .data = "" }); // alive
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "recent.txt", .data = "x" });
    var f = testFlags(tmp.dir, 500);
    f.enter("json");
    try testing.expect(f.crashed("markdown_inline"));
    try testing.expectEqual(1, f.forget());
    try testing.expect(!f.crashed("markdown_inline"));
    try testing.expect(!exists(tmp.dir, "crashed-markdown_inline-3277871"));
    try testing.expect(exists(tmp.dir, "crashed-zig-42"));
    try testing.expect(exists(tmp.dir, "crashed-json-500"));
    try testing.expect(exists(tmp.dir, "recent.txt"));
    f.leave("json");
}
