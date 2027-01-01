// SPDX-License-Identifier: MIT

//! A terminal's shell on Windows (#671), through a pseudo-console
//! (ConPTY, Windows 10 1809 and later), with the same calls as
//! `pty.zig`'s Linux pty:
//!
//! - the pipes: the shell's output a named pipe of our own, read
//!   overlapped (`FILE_FLAG_OVERLAPPED`, one 64 KiB read under way, its
//!   finish setting the event the frame watches); its input an anonymous
//!   pipe, ours `PIPE_NOWAIT`, written without waiting;
//! - the console: `CreatePseudoConsole` on the pipes' other ends, its
//!   size in cells, `ResizePseudoConsole`;
//! - the child: `CreateProcessW` with the console as its
//!   `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`, `STARTF_USESTDHANDLES` with
//!   no handles (else it takes swala's own stdout when that's a pipe),
//!   started suspended, put in a job of its own (for `kill`), resumed;
//! - the end: the process waited for without waiting, its exit given
//!   once `settle_ms` have passed with no output (conhost draws on a
//!   clock of its own and marks no end of output); `hangup` closes the
//!   console, which ends every console program on it.
//!
//! https://learn.microsoft.com/en-us/windows/console/creating-a-pseudoconsole-session,
//! https://learn.microsoft.com/en-us/windows/win32/fileio/synchronous-and-asynchronous-i-o
// ponytail: here, not in zui: zui's `Sources.spawn` puts no child on a
// pseudo-console, and its pipe reader is private (and reads 4 KiB a
// tick, forinda/z-ui#1111), so the reader is a copy of its Windows
// child stream (forinda/z-ui#1114 would share it). A zui child on a
// pseudo-terminal, a Linux pty and ConPTY (forinda/z-ui#1115), is the
// upgrade.

const std = @import("std");
const builtin = @import("builtin");
const pty = @import("pty.zig");

/// The terminal's own variables over the given environment: `COLORTERM`
/// and `TERM_PROGRAM`, and on Linux `TERM` (on Windows a `TERM` given is
/// kept as it is: native programs don't read it, Git Bash sets its own).
pub fn terminalEnv(a: std.mem.Allocator, env: ?*const std.process.Environ.Map, for_windows: bool) error{OutOfMemory}!std.process.Environ.Map {
    var out: std.process.Environ.Map = .init(a);
    errdefer out.deinit();
    if (env) |m| {
        var it = m.iterator();
        while (it.next()) |e| try out.put(e.key_ptr.*, e.value_ptr.*);
    }
    if (!for_windows) try out.put("TERM", "xterm-256color");
    try out.put("COLORTERM", "truecolor");
    try out.put("TERM_PROGRAM", "swala");
    return out;
}

/// `argv` as `CreateProcessW`'s command line, read back by
/// `CommandLineToArgvW` as it was: std's rules (its private
/// `argvToCommandLineWindows`). argv[0] holding `"` can't be written
/// safely: `InvalidArg0`. After `cmd.exe`'s `/c` or `/k`, what follows
/// holding more than two quotes (a spaced script and a spaced argument)
/// is wrapped in one more pair, which cmd takes off (#684 review). With
/// `/s` before it and one command after, that command is written as it
/// is in the pair `/s` takes off (#686): its quoting is cmd's to read,
/// so what it quotes has to be quoted for cmd already.
pub fn commandLine(a: std.mem.Allocator, argv: []const []const u8) error{ OutOfMemory, InvalidArg0 }![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    if (argv.len == 0) return buf.toOwnedSlice(a);
    const arg0 = argv[0];
    var quote0 = arg0.len == 0;
    for (arg0) |c| {
        if (c == '"') return error.InvalidArg0;
        if (c <= ' ') quote0 = true;
    }
    if (quote0) try buf.append(a, '"');
    try buf.appendSlice(a, arg0);
    if (quote0) try buf.append(a, '"');
    const cmd = std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(arg0), "cmd.exe") or
        std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(arg0), "cmd");
    var strip = false;
    for (argv[1..], 1..) |arg, i| {
        try buf.append(a, ' ');
        if (cmd and (std.ascii.eqlIgnoreCase(arg, "/c") or std.ascii.eqlIgnoreCase(arg, "/k")) and i + 1 < argv.len) {
            try buf.appendSlice(a, arg);
            try buf.append(a, ' ');
            // #686: `/s` asked: cmd takes off exactly the first and last
            // quote, so one command goes in that pair as it's written,
            // its own quotes for cmd to read.
            if (strip and i + 2 == argv.len) {
                try buf.append(a, '"');
                try buf.appendSlice(a, argv[i + 1]);
                try buf.append(a, '"');
                break;
            }
            const from = buf.items.len;
            for (argv[i + 1 ..], 0..) |rest, k| {
                if (k > 0) try buf.append(a, ' ');
                try appendArg(a, &buf, rest);
            }
            // One argument keeps its own pair for cmd to take off: one
            // more would turn its quotes inside out (a quoted `&` run).
            if (i + 2 < argv.len and std.mem.count(u8, buf.items[from..], "\"") > 2) {
                try buf.insert(a, from, '"');
                try buf.append(a, '"');
            }
            break;
        }
        if (cmd and std.ascii.eqlIgnoreCase(arg, "/s")) strip = true;
        try appendArg(a, &buf, arg);
    }
    return buf.toOwnedSlice(a);
}

fn appendArg(a: std.mem.Allocator, buf: *std.ArrayList(u8), arg: []const u8) error{OutOfMemory}!void {
    const quote = arg.len == 0 or for (arg) |c| {
        if (c <= ' ' or c == '"') break true;
    } else false;
    if (!quote) return buf.appendSlice(a, arg);
    try buf.append(a, '"');
    var slashes: usize = 0;
    for (arg) |c| switch (c) {
        '\\' => slashes += 1,
        '"' => {
            try buf.appendNTimes(a, '\\', slashes * 2 + 1);
            try buf.append(a, '"');
            slashes = 0;
        },
        else => {
            try buf.appendNTimes(a, '\\', slashes);
            try buf.append(a, c);
            slashes = 0;
        },
    };
    try buf.appendNTimes(a, '\\', slashes * 2);
    try buf.append(a, '"');
}

/// Most bytes one read takes.
pub const read_size = 64 * 1024;
/// How long after the shell's exit with no output its end is told.
pub const settle_ms = 50;
/// Its end told at most this long after the shell ended, though what it
/// left running writes on (the panel reads on after the end anyway).
pub const max_settle_ms = 1000;

const windows = std.os.windows;
const HANDLE = windows.HANDLE;

/// The Windows calls a pseudo-console needs, which std has few of.
const win = if (builtin.os.tag == .windows) struct {
    const BOOL = i32;
    const COORD = extern struct { x: i16, y: i16 };
    const OVERLAPPED = extern struct { internal: usize = 0, internal_high: usize = 0, offset: u32 = 0, offset_high: u32 = 0, event: ?HANDLE = null };
    const STARTUPINFOEXW = extern struct { info: windows.STARTUPINFOW, attributes: ?*anyopaque };
    const PROCESS_INFORMATION = extern struct { process: HANDLE, thread: HANDLE, pid: u32, tid: u32 };
    const CreatePc = *const fn (size: COORD, input: HANDLE, output: HANDLE, flags: u32, pc: *?*anyopaque) callconv(.winapi) i32;
    const ResizePc = *const fn (pc: *anyopaque, size: COORD) callconv(.winapi) i32;
    const ClosePc = *const fn (pc: *anyopaque) callconv(.winapi) void;

    const error_io_pending = 997;
    const error_io_incomplete = 996;
    const error_broken_pipe = 109;
    const error_pipe_busy = 231;
    const error_access_denied = 5;
    const status_pending = 0x103;
    const generic_write = 0x40000000;
    const open_existing = 3;
    const pipe_access_inbound = 0x1;
    const file_flag_overlapped = 0x40000000;
    const file_flag_first_pipe_instance = 0x80000;
    const pipe_reject_remote_clients = 0x8;
    const pipe_nowait = 0x1;
    const startf_usestdhandles = 0x100;
    const extended_startupinfo_present = 0x80000;
    const create_unicode_environment = 0x400;
    const create_suspended = 0x4;
    const attribute_pseudoconsole = 0x20016;

    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open: u32, mode: u32, instances: u32, out: u32, in: u32, timeout: u32, sa: ?*anyopaque) callconv(.winapi) HANDLE;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn CreatePipe(read: *HANDLE, write: *HANDLE, sa: ?*anyopaque, size: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn SetNamedPipeHandleState(pipe: HANDLE, mode: ?*const u32, count: ?*const u32, timeout: ?*const u32) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: u32, read: ?*u32, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, len: u32, written: ?*u32, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn GetOverlappedResult(h: HANDLE, ov: *OVERLAPPED, n: *u32, wait: BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: u32, flags: u32, size: *usize) callconv(.winapi) BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: u32, attribute: usize, value: ?*anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: ?[*:0]u16, psa: ?*anyopaque, tsa: ?*anyopaque, inherit: BOOL, flags: u32, env: ?*const anyopaque, cwd: ?[*:0]const u16, si: *windows.STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
    extern "kernel32" fn ResumeThread(thread: HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(process: HANDLE, code: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateJobObjectW(sa: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateJobObject(job: HANDLE, code: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn QueryInformationJobObject(job: HANDLE, class: c_int, info: *anyopaque, len: u32, ret: ?*u32) callconv(.winapi) BOOL;
    const Accounting = extern struct { times: [4]i64 = @splat(0), page_faults: u32 = 0, total_processes: u32 = 0, active_processes: u32 = 0, terminated_processes: u32 = 0 };
    const kill_on_job_close: u32 = 0x2000;
    const extended_limit_information = 9;
    const BasicLimit = extern struct {
        per_process_user_time: i64 = 0,
        per_job_user_time: i64 = 0,
        limit_flags: u32 = 0,
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        active_process_limit: u32 = 0,
        affinity: usize = 0,
        priority_class: u32 = 0,
        scheduling_class: u32 = 0,
    };
    const ExtendedLimit = extern struct {
        basic: BasicLimit = .{},
        io: [6]u64 = @splat(0),
        process_memory_limit: usize = 0,
        job_memory_limit: usize = 0,
        peak_process_memory: usize = 0,
        peak_job_memory: usize = 0,
    };
    extern "kernel32" fn TerminateProcess(process: HANDLE, code: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetModuleHandleW(name: [*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetProcAddress(module: HANDLE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn ResetEvent(h: HANDLE) callconv(.winapi) BOOL;

    /// The pseudo-console's calls, looked up as swala runs: before 1809
    /// there are none, and swala still starts.
    const Calls = struct { create: CreatePc, resize: ResizePc, close: ClosePc };
    var calls: ?Calls = null;
    var looked = false;

    fn console() ?Calls {
        if (looked) return calls;
        looked = true;
        const k = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return null;
        const c = GetProcAddress(k, "CreatePseudoConsole") orelse return null;
        const r = GetProcAddress(k, "ResizePseudoConsole") orelse return null;
        const x = GetProcAddress(k, "ClosePseudoConsole") orelse return null;
        calls = .{ .create = @ptrCast(c), .resize = @ptrCast(r), .close = @ptrCast(x) };
        return calls;
    }

    fn coord(size: pty.Size) COORD {
        return .{ .x = @intCast(@min(@max(size.cols, 1), std.math.maxInt(i16))), .y = @intCast(@min(@max(size.rows, 1), std.math.maxInt(i16))) };
    }
} else struct {};

/// Pipes made, for unique names.
var made: u32 = 0;

/// The event a read's finish sets, made for a terminal panel to share
/// (manual reset); null where there's none to make.
pub fn makeEvent() ?*anyopaque {
    if (builtin.os.tag != .windows) return null;
    return win.CreateEventW(null, 1, 0, null);
}

/// Clears `event` before the reads it tells of are looked at.
pub fn resetEvent(event: *anyopaque) void {
    if (builtin.os.tag == .windows) _ = win.ResetEvent(event);
}

/// Closes `event`.
pub fn closeEvent(event: *anyopaque) void {
    if (builtin.os.tag == .windows) _ = win.CloseHandle(event);
}

/// A script would be run by cmd.exe with its arguments parsed again
/// (BatBadBut): a profile runs `cmd.exe /c x.cmd` instead. Windows drops
/// a name's trailing dots and spaces, so `x.cmd.` is one too.
pub fn isScript(path: []const u8) bool {
    const ext = std.fs.path.extension(std.mem.trimEnd(u8, path, ". "));
    return std.ascii.eqlIgnoreCase(ext, ".bat") or std.ascii.eqlIgnoreCase(ext, ".cmd");
}

test "#671 review: a .bat or .cmd refused however it's spelled" {
    for ([_][]const u8{ "C:\\a\\x.cmd", "C:\\a\\X.BAT", "C:\\a\\x.cmd.", "C:\\a\\x.bat  ", "C:\\a\\x.cmd . " }) |p| try testing.expect(isScript(p));
    for ([_][]const u8{ "C:\\a\\cmd.exe", "C:\\a\\x.cmdx", "C:\\a\\cmd" }) |p| try testing.expect(!isScript(p));
}

/// A read under way and what it brought, on the heap: the system
/// writes into it while the `Pty` holding it may move.
const Reader = struct {
    ov: if (builtin.os.tag == .windows) win.OVERLAPPED else void,
    buf: [read_size]u8 = undefined,
    pending: bool = false,
    /// Bytes `buf` holds from `off` on, not taken yet.
    have: usize = 0,
    off: usize = 0,
    broken: bool = false,
};

/// A shell on a pseudo-console.
pub const Pty = struct {
    gpa: std.mem.Allocator,
    pid: pty.Pid,
    exit: ?pty.Exit = null,
    process: HANDLE,
    job: HANDLE,
    console: ?*anyopaque,
    /// Ours: what the shell writes comes out here; read overlapped.
    output: ?HANDLE,
    /// Ours: what's typed goes in here.
    input: ?HANDLE,
    reader: *Reader,
    exited_at: ?u64 = null,
    output_at: u64 = 0,
    /// A read the system never gave back: its buffer isn't freed.
    leak: bool = false,

    /// The shell started on a new pseudo-console.
    pub fn spawn(gpa: std.mem.Allocator, opts: pty.Options) pty.Error!Pty {
        if (builtin.os.tag != .windows) return error.Unsupported;
        const calls = win.console() orelse return error.Unsupported;
        if (opts.argv.len == 0 or !std.fs.path.isAbsolute(opts.argv[0])) return error.SpawnFailed;
        if (isScript(opts.argv[0])) return error.Script;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const app = std.unicode.wtf8ToWtf16LeAllocZ(a, opts.argv[0]) catch return error.SpawnFailed;
        const line = commandLine(a, opts.argv) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidArg0 => return error.SpawnFailed,
        };
        const cmd = std.unicode.wtf8ToWtf16LeAllocZ(a, line) catch return error.SpawnFailed;
        const cwd: ?[:0]const u16 = if (opts.cwd) |c| std.unicode.wtf8ToWtf16LeAllocZ(a, c) catch return error.SpawnFailed else null;
        var env_map: ?std.process.Environ.Map = null;
        if (opts.env != null) env_map = try terminalEnv(a, opts.env, true);
        const block = if (env_map) |*m| m.createWindowsBlock(a, .{}) catch return error.SpawnFailed else null;

        // The output pipe, a name of our own taken first.
        var output: HANDLE = undefined;
        var name: [:0]const u16 = undefined;
        var tries: usize = 0;
        while (true) : (tries += 1) {
            made +%= 1;
            const text = try std.fmt.allocPrint(a, "\\\\.\\pipe\\swala-conpty-{d}-{d}-{d}", .{ win.GetCurrentProcessId(), made, win.GetTickCount64() });
            name = std.unicode.wtf8ToWtf16LeAllocZ(a, text) catch return error.NoPty;
            output = win.CreateNamedPipeW(name.ptr, win.pipe_access_inbound | win.file_flag_overlapped | win.file_flag_first_pipe_instance, win.pipe_reject_remote_clients, 1, 0, read_size, 0, null);
            if (output != windows.INVALID_HANDLE_VALUE) break;
            if (tries == 8) return error.NoPty;
        }
        var output_open = true;
        errdefer if (output_open) {
            _ = win.CloseHandle(output);
        };
        const out_client = win.CreateFileW(name.ptr, win.generic_write, 0, null, win.open_existing, 0, null);
        if (out_client == windows.INVALID_HANDLE_VALUE) return error.NoPty;
        defer _ = win.CloseHandle(out_client);
        var in_read: HANDLE = undefined;
        var input: HANDLE = undefined;
        if (win.CreatePipe(&in_read, &input, null, read_size) == 0) return error.NoPty;
        defer _ = win.CloseHandle(in_read);
        errdefer _ = win.CloseHandle(input);
        // Else a write waits on the frame thread for a shell not reading.
        const nowait: u32 = win.pipe_nowait;
        if (win.SetNamedPipeHandleState(input, &nowait, null, null) == 0) return error.NoPty;

        var console: ?*anyopaque = null;
        if (calls.create(win.coord(opts.size), in_read, out_client, 0, &console) < 0 or console == null) return error.NoPty;
        errdefer calls.close(console.?);

        var size: usize = 0;
        _ = win.InitializeProcThreadAttributeList(null, 1, 0, &size);
        const list = try a.alignedAlloc(u8, .of(usize), size);
        if (win.InitializeProcThreadAttributeList(list.ptr, 1, 0, &size) == 0) return error.SpawnFailed;
        defer win.DeleteProcThreadAttributeList(list.ptr);
        if (win.UpdateProcThreadAttribute(list.ptr, 0, win.attribute_pseudoconsole, console, @sizeOf(*anyopaque), null, null) == 0) return error.SpawnFailed;
        var si: win.STARTUPINFOEXW = .{ .info = std.mem.zeroes(windows.STARTUPINFOW), .attributes = list.ptr };
        si.info.cb = @sizeOf(win.STARTUPINFOEXW);
        // No handles of swala's: the console's own.
        si.info.dwFlags = win.startf_usestdhandles;
        var pi: win.PROCESS_INFORMATION = undefined;
        const flags = win.extended_startupinfo_present | win.create_unicode_environment | win.create_suspended;
        if (win.CreateProcessW(app.ptr, cmd.ptr, null, null, 0, flags, if (block) |b| @ptrCast(b.slice.ptr) else null, if (cwd) |c| c.ptr else null, &si.info, &pi) == 0) return error.SpawnFailed;
        defer _ = win.CloseHandle(pi.thread);
        errdefer {
            _ = win.TerminateProcess(pi.process, 1);
            _ = win.CloseHandle(pi.process);
        }
        const job = win.CreateJobObjectW(null, null) orelse return error.SpawnFailed;
        errdefer _ = win.CloseHandle(job);
        // A run's program (an agent's, a debugger's, a runner's): what it
        // started ends with its job's handle, swala's end or crash too.
        if (opts.end_with_job) {
            const limit: win.ExtendedLimit = .{ .basic = .{ .limit_flags = win.kill_on_job_close } };
            if (win.SetInformationJobObject(job, win.extended_limit_information, &limit, @sizeOf(win.ExtendedLimit)) == 0) return error.SpawnFailed;
        }
        if (win.AssignProcessToJobObject(job, pi.process) == 0) return error.SpawnFailed;
        const reader = try gpa.create(Reader);
        reader.* = .{ .ov = .{ .event = opts.event } };
        _ = win.ResumeThread(pi.thread);
        output_open = false;
        return .{
            .gpa = gpa,
            .pid = @bitCast(pi.pid),
            .process = pi.process,
            .job = job,
            .console = console,
            .output = output,
            .input = input,
            .reader = reader,
            .output_at = win.GetTickCount64(),
        };
    }

    /// The bytes the shell wrote, up to `buf.len`; 0: none now.
    /// `error.Closed`: its output is gone.
    pub fn read(p: *Pty, buf: []u8) error{Closed}!usize {
        if (builtin.os.tag != .windows) return error.Closed;
        const r = p.reader;
        while (true) {
            if (r.have > r.off) {
                const n = @min(buf.len, r.have - r.off);
                @memcpy(buf[0..n], r.buf[r.off..][0..n]);
                r.off += n;
                return n;
            }
            if (r.broken) return error.Closed;
            const out = p.output orelse return error.Closed;
            var n: u32 = 0;
            if (r.pending) {
                if (win.GetOverlappedResult(out, &r.ov, &n, 0) == 0) {
                    if (win.GetLastError() == win.error_io_incomplete) return 0;
                    r.pending = false;
                    r.broken = true;
                    return error.Closed;
                }
                r.pending = false;
            } else {
                r.ov = .{ .event = r.ov.event };
                if (win.ReadFile(out, &r.buf, r.buf.len, null, &r.ov) == 0) {
                    if (win.GetLastError() != win.error_io_pending) {
                        r.broken = true;
                        return error.Closed;
                    }
                    r.pending = true;
                    continue;
                }
                // Done at once: its count is the overlapped result's.
                if (win.GetOverlappedResult(out, &r.ov, &n, 0) == 0) {
                    r.broken = true;
                    return error.Closed;
                }
            }
            r.have = n;
            r.off = 0;
            if (n > 0) p.output_at = win.GetTickCount64();
        }
    }

    /// Whether output waits to be read (a read finished since): for the
    /// frame to look again, as starting a read clears the shared event.
    pub fn hasOutput(p: *const Pty) bool {
        if (builtin.os.tag != .windows) return false;
        const r = p.reader;
        // A broken pipe has nothing left: not output, or its end waits on
        // it for ever. The system writes `internal` from outside.
        return r.have > r.off or (r.pending and @atomicLoad(usize, &r.ov.internal, .acquire) != win.status_pending);
    }

    /// Writes what it can of `bytes` without waiting; how much.
    pub fn write(p: *Pty, bytes: []const u8) usize {
        if (builtin.os.tag != .windows) return 0;
        const in = p.input orelse return 0;
        var n: u32 = 0;
        const len: u32 = @intCast(@min(bytes.len, std.math.maxInt(u32)));
        if (win.WriteFile(in, bytes.ptr, len, &n, null) == 0) return 0;
        return n;
    }

    /// The console's size in cells (pixels have no use there).
    pub fn resize(p: *Pty, size: pty.Size) void {
        if (builtin.os.tag != .windows) return;
        const c = p.console orelse return;
        _ = win.calls.?.resize(c, win.coord(size));
    }

    /// The shell's end if it has ended and its output has settled (kept
    /// in `exit`); never waits.
    pub fn reap(p: *Pty) ?pty.Exit {
        if (builtin.os.tag != .windows) return null;
        if (p.exit) |e| return e;
        const now = win.GetTickCount64();
        if (p.exited_at == null) {
            if (win.WaitForSingleObject(p.process, 0) != 0) return null;
            p.exited_at = now;
        }
        const quiet = now - p.output_at >= settle_ms and !p.hasOutput();
        if (now - p.exited_at.? < settle_ms or (!quiet and now - p.exited_at.? < max_settle_ms)) return null;
        var code: u32 = 0;
        _ = win.GetExitCodeProcess(p.process, &code);
        p.exit = .{ .code = code };
        return p.exit;
    }

    /// Whether its end waits on output settling: look again soon.
    pub fn settling(p: *const Pty) bool {
        return p.exited_at != null and p.exit == null;
    }

    /// Always: nothing is left to reap on Windows.
    pub fn reapPid(pid: pty.Pid) bool {
        _ = pid;
        return true;
    }

    /// What the frame watches: the process (its exit).
    pub fn waitable(p: *const Pty) HANDLE {
        return p.process;
    }

    /// The console closed, as a terminal closing: every console program
    /// on it ends. A GUI program started from it lives on.
    pub fn hangup(p: *Pty) void {
        if (builtin.os.tag != .windows) return;
        if (p.output) |out| {
            // The read stopped before its buffer can go, then the pipe
            // broken so the console can't wait on output nobody reads.
            if (p.reader.pending) {
                _ = win.CancelIoEx(out, &p.reader.ov);
                // Not a wait on the event: it's every terminal's, set by
                // another's read. This read itself finished, then freed.
                // At most a second: past it the buffer is left to the
                // system, not freed under it.
                var n: u32 = 0;
                var waited: usize = 0;
                while (win.GetOverlappedResult(out, &p.reader.ov, &n, 0) == 0 and win.GetLastError() == win.error_io_incomplete) : (waited += 1) {
                    if (waited == 1000) {
                        p.leak = true;
                        break;
                    }
                    win.Sleep(1);
                }
                p.reader.pending = false;
            }
            _ = win.CloseHandle(out);
            p.output = null;
            p.reader.broken = true;
        }
        if (p.console) |c| {
            win.calls.?.close(c);
            p.console = null;
        }
        if (p.input) |in| {
            _ = win.CloseHandle(in);
            p.input = null;
        }
    }

    /// Everything in its job ended (#516: an agent's `kill`), code 1;
    /// what it started too once the shell itself has ended (the job is
    /// ours: no id to be reused).
    pub fn kill(p: *Pty) void {
        if (builtin.os.tag != .windows) return;
        _ = win.TerminateJobObject(p.job, 1);
    }

    pub fn deinit(p: *Pty) void {
        if (builtin.os.tag == .windows) {
            p.hangup();
            _ = win.CloseHandle(p.process);
            _ = win.CloseHandle(p.job);
        }
        if (!p.leak) p.gpa.destroy(p.reader);
        p.* = undefined;
    }
};

// --- tests

const testing = std.testing;

test "#671: argv as a Windows command line, read back as it was (std's rules); a quote in argv[0] refused" {
    const cases = [_]struct { argv: []const []const u8, line: []const u8 }{
        .{ .argv = &.{"C:\\Windows\\System32\\cmd.exe"}, .line = "C:\\Windows\\System32\\cmd.exe" },
        .{ .argv = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "--login", "-i" }, .line = "\"C:\\Program Files\\Git\\bin\\bash.exe\" --login -i" },
        .{ .argv = &.{ "a.exe", "two words", "" }, .line = "a.exe \"two words\" \"\"" },
        .{ .argv = &.{ "a.exe", "say \"hi\"" }, .line = "a.exe \"say \\\"hi\\\"\"" },
        .{ .argv = &.{ "a.exe", "C:\\a b\\" }, .line = "a.exe \"C:\\a b\\\\\"" },
        .{ .argv = &.{ "a.exe", "x\\\\\"y" }, .line = "a.exe \"x\\\\\\\\\\\"y\"" },
        .{ .argv = &.{ "a.exe", "no\\slash" }, .line = "a.exe no\\slash" },
    };
    for (cases) |c| {
        const got = try commandLine(testing.allocator, c.argv);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.line, got);
    }
    try testing.expectError(error.InvalidArg0, commandLine(testing.allocator, &.{ "a\"b.exe", "x" }));
    // cmd.exe's /c: more than two quotes after it wrapped in one more
    // pair, which cmd takes off; one quoted command as it was (#684 review).
    const cmd_cases = [_]struct { argv: []const []const u8, line: []const u8 }{
        .{ .argv = &.{ "C:\\Windows\\System32\\cmd.exe", "/c", "C:\\a b\\run.cmd", "an arg" }, .line = "C:\\Windows\\System32\\cmd.exe /c \"\"C:\\a b\\run.cmd\" \"an arg\"\"" },
        .{ .argv = &.{ "cmd.exe", "/d", "/C", "echo a& exit" }, .line = "cmd.exe /d /C \"echo a& exit\"" },
        .{ .argv = &.{ "cmd.exe", "/c", "C:\\run.cmd", "x" }, .line = "cmd.exe /c C:\\run.cmd x" },
        .{ .argv = &.{ "other.exe", "/c", "a b", "c d" }, .line = "other.exe /c \"a b\" \"c d\"" },
        .{ .argv = &.{ "cmd.exe", "/c", "echo \"a&b\"" }, .line = "cmd.exe /c \"echo \\\"a&b\\\"\"" },
        // #686: with /s the one command is written as it is, in the one
        // pair /s takes off: its own quotes reach cmd untouched.
        .{ .argv = &.{ "cmd.exe", "/d", "/s", "/c", "python -u \"C:\\a b\\x.py\"" }, .line = "cmd.exe /d /s /c \"python -u \"C:\\a b\\x.py\"\"" },
        .{ .argv = &.{ "cmd.exe", "/D", "/S", "/C", "echo hi" }, .line = "cmd.exe /D /S /C \"echo hi\"" },
        // /s after /c is the command's, not cmd's.
        .{ .argv = &.{ "cmd.exe", "/c", "/s" }, .line = "cmd.exe /c /s" },
    };
    for (cmd_cases) |c| {
        const got = try commandLine(testing.allocator, c.argv);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.line, got);
    }
}

test "#671: the terminal's variables over the environment once each; TERM set on Linux only, a given one kept on Windows" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "C:\\bin");
    try env.put("TERM_PROGRAM", "vscode");
    try env.put("TERM", "dumb");
    var w = try terminalEnv(testing.allocator, &env, true);
    defer w.deinit();
    try testing.expectEqualStrings("swala", w.get("TERM_PROGRAM").?);
    try testing.expectEqualStrings("truecolor", w.get("COLORTERM").?);
    try testing.expectEqualStrings("dumb", w.get("TERM").?);
    try testing.expectEqualStrings("C:\\bin", w.get("PATH").?);
    try testing.expectEqual(4, w.count());
    var l = try terminalEnv(testing.allocator, &env, false);
    defer l.deinit();
    try testing.expectEqualStrings("xterm-256color", l.get("TERM").?);
    try testing.expectEqual(4, l.count());
}

/// Windows tests: `cmd.exe` from `SystemRoot`, the environment the
/// test runs in, the shell's output read until `want` comes (5 s).
const Rig = struct {
    env: std.process.Environ.Map,
    cmd: []u8,

    fn init() !Rig {
        if (builtin.os.tag != .windows) return error.SkipZigTest;
        var env = try testing.environ.createMap(testing.allocator);
        errdefer env.deinit();
        const root = env.get("SystemRoot") orelse return error.SkipZigTest;
        const cmd = try std.fs.path.join(testing.allocator, &.{ root, "System32", "cmd.exe" });
        return .{ .env = env, .cmd = cmd };
    }

    fn deinit(r: *Rig) void {
        testing.allocator.free(r.cmd);
        r.env.deinit();
    }

    fn spawn(r: *Rig, args: []const []const u8, size: pty.Size) !Pty {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.append(testing.allocator, r.cmd);
        try argv.appendSlice(testing.allocator, args);
        return Pty.spawn(testing.allocator, .{ .argv = argv.items, .env = &r.env, .size = size });
    }
};

/// Reads until `want` is in what came (5 s); what came is kept in `got`.
fn expectOutput(p: *Pty, got: *std.ArrayList(u8), want: []const u8) !void {
    var buf: [4096]u8 = undefined;
    for (0..1000) |_| {
        const n = p.read(&buf) catch 0;
        try got.appendSlice(testing.allocator, buf[0..n]);
        if (std.mem.indexOf(u8, got.items, want) != null) return;
        if (n == 0) try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    std.debug.print("wanted {s}, got:\n{s}\n", .{ want, got.items });
    return error.TestUnexpectedResult;
}

/// Reads on until it has ended and settled (5 s).
fn waitExit(p: *Pty) !pty.Exit {
    var buf: [4096]u8 = undefined;
    for (0..1000) |_| {
        _ = p.read(&buf) catch {};
        if (p.reap()) |e| return e;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestUnexpectedResult;
}

test "#671: a shell on a pseudo-console: its output read, what's typed reaches it, TERM_PROGRAM set, its exit code kept" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/v:on", "/c", "echo tp=%TERM_PROGRAM%& set /p line=& echo got:!line!& exit /b 3" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "tp=swala");
    var sent: usize = 0;
    while (sent < "hello\r".len) sent += p.write("hello\r"[sent..]);
    try expectOutput(&p, &got, "got:hello");
    try testing.expectEqual(pty.Exit{ .code = 3 }, try waitExit(&p));
}

test "#671: the size the console starts at, and a resize, seen by the shell" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "mode con & pause >nul & mode con" }, .{ .rows = 30, .cols = 100 });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "Columns:");
    try testing.expect(std.mem.indexOf(u8, got.items, "100") != null);
    got.clearRetainingCapacity();
    p.resize(.{ .rows = 12, .cols = 40 });
    _ = p.write("x");
    try expectOutput(&p, &got, "40");
}

test "#671: kill ends the shell and what it started (its job), code 1" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "ping -n 60 127.0.0.1 >nul" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    p.kill();
    try testing.expectEqual(pty.Exit{ .code = 1 }, try waitExit(&p));
}

test "#671: a hangup ends what runs on the console (no program outlives it, unlike Linux's SIGHUP)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "ping -n 60 127.0.0.1 >nul" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    p.hangup();
    for (0..1000) |_| {
        if (win.WaitForSingleObject(p.process, 0) == 0) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestUnexpectedResult;
}

test "#671: closing a console whose output nobody reads doesn't wait on it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "for /l %i in () do @echo 0123456789abcdef0123456789abcdef" }, .{ .rows = 24, .cols = 80 });
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    const t0 = win.GetTickCount64();
    p.hangup();
    p.deinit();
    try testing.expect(win.GetTickCount64() - t0 < 2000);
}

test "#671: its end told only after its last output was read" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "echo last& exit /b 5" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    var buf: [4096]u8 = undefined;
    for (0..1000) |_| {
        const n = p.read(&buf) catch 0;
        try got.appendSlice(testing.allocator, buf[0..n]);
        if (p.reap()) |e| {
            try testing.expect(std.mem.indexOf(u8, got.items, "last") != null);
            try testing.expectEqual(pty.Exit{ .code = 5 }, e);
            return;
        }
        if (n == 0) try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestUnexpectedResult;
}

test "#671: refused before anything runs: a program not there, a relative one, a .cmd, a folder not there; a folder given is the shell's" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    const no = [_][]const []const u8{ &.{"C:\\no\\such\\shell.exe"}, &.{"cmd.exe"} };
    for (no) |argv| try testing.expectError(error.SpawnFailed, Pty.spawn(testing.allocator, .{ .argv = argv, .env = &r.env }));
    try testing.expectError(error.SpawnFailed, Pty.spawn(testing.allocator, .{ .argv = &.{ r.cmd, "/d", "/c", "exit" }, .env = &r.env, .cwd = "C:\\no\\such\\folder" }));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = db[0..try tmp.dir.realPath(testing.io, &db)];
    // A script that's there: refused for being one, not for being gone.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "run.cmd", .data = "@echo ran\r\n" });
    const script = try std.fs.path.join(testing.allocator, &.{ dir, "run.cmd" });
    defer testing.allocator.free(script);
    try testing.expectError(error.Script, Pty.spawn(testing.allocator, .{ .argv = &.{script}, .env = &r.env }));
    const dotted = try std.mem.concat(testing.allocator, u8, &.{ script, "." });
    defer testing.allocator.free(dotted);
    try testing.expectError(error.Script, Pty.spawn(testing.allocator, .{ .argv = &.{dotted}, .env = &r.env }));
    var p = try Pty.spawn(testing.allocator, .{ .argv = &.{ r.cmd, "/d", "/c", "cd" }, .env = &r.env, .cwd = dir });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, std.fs.path.basename(dir));
}

test "#684 review: cmd.exe /c runs a script whose path has a space with an argument that has one" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a b");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a b\\run.cmd", .data = "@echo arg=[%~1]\r\n" });
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = db[0..try tmp.dir.realPath(testing.io, &db)];
    const script = try std.fs.path.join(testing.allocator, &.{ dir, "a b", "run.cmd" });
    defer testing.allocator.free(script);
    var p = try r.spawn(&.{ "/d", "/c", script, "an arg" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "arg=[an arg]");
}

test "#684 review: cmd.exe /c with one argument holding a quoted & doesn't run what follows it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "echo \"a&echo INJ\"& echo done" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    // Echoed as written, the & inside the quotes: not a second command.
    try expectOutput(&p, &got, "a&echo INJ");
}

test "#686: cmd.exe /d /s /c runs one command as written: its quotes reach cmd whole, a quoted & echoed, the rest run" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/s", "/c", "echo \"a&echo INJ\"& echo done" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try expectOutput(&p, &got, "done");
    try testing.expect(std.mem.indexOf(u8, got.items, "\"a&echo INJ\"") != null);
    try testing.expect(std.mem.indexOf(u8, got.items, "\\\"") == null);
}

/// How many processes run in `p`'s job.
fn activeIn(p: *const Pty) u32 {
    var acc: win.Accounting = .{};
    _ = win.QueryInformationJobObject(p.job, 1, &acc, @sizeOf(win.Accounting), null);
    return acc.active_processes;
}

test "#671 review: kill ends what the shell started even after the shell itself has ended" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "start /b ping -n 60 127.0.0.1 >nul & exit /b 0" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    _ = try waitExit(&p);
    try testing.expect(activeIn(&p) > 0); // the ping, left running
    p.kill();
    for (0..1000) |_| {
        if (activeIn(&p) == 0) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestUnexpectedResult;
}

test "#671 review: after a hangup its end is still told (a broken pipe has nothing left to read)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r = try Rig.init();
    defer r.deinit();
    var p = try r.spawn(&.{ "/d", "/c", "ping -n 60 127.0.0.1 >nul" }, .{ .rows = 24, .cols = 80 });
    defer p.deinit();
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    p.hangup();
    try testing.expect(!p.hasOutput());
    _ = try waitExit(&p);
}
