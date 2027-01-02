// SPDX-License-Identifier: MIT

//! One Jupyter kernel (#321, E46 #316): launched from its kernelspec
//! with a connection file (loopback ports, a random key, 0600), spoken
//! to over ZMTP on its five channels (shell, iopub, stdin, control,
//! heartbeat), messages signed with HMAC-SHA256. Code goes in as an
//! `execute_request` (`execute`, a `Run`); what the kernel says about
//! it on iopub (`stream`, `execute_result`, `display_data`, `error`,
//! `clear_output`) comes back as `Event.output`s of that run, matched
//! by the parent header's `msg_id`, and `Event.done` once both its
//! `execute_reply` and its `status: idle` are in.
//! https://jupyter-client.readthedocs.io/en/stable/messaging.html
//! https://jupyter-client.readthedocs.io/en/stable/kernels.html#connection-files
//!
//! Never blocks: `poll` each frame (with the time) connects, reads at
//! most `Socket.max_read` a channel, writes what waits and keeps the
//! timers: a kernel that doesn't answer within `start_ms` of starting,
//! misses `hb_misses` heartbeats, exits, closes a channel or breaks
//! ZMTP is gone (`Event.gone`, `why`), its runs `aborted`; `shutdown`
//! and `restart` kill it after `shutdown_ms`. A message with a wrong
//! signature is dropped and counted (`bad_signatures`), never read.
//!
//! Running a kernel runs code: `Options.trusted` has no default, and
//! false refuses (`error.Untrusted`), as language servers are gated.
//!
//! On Windows (#681) the sockets are Winsock's (`Socket.zig`), the
//! kernel a child of zui's `Sources` (its job ended with it, its stderr
//! read through zui), and the connection file's folder private to the
//! user as `--remote`'s socket folder is (#673). Its exit is heard
//! only in `Frame.exits`, so the caller hands them to `exited` each
//! frame (#698 review).
// ponytail: Linux and Windows. No comm messages (widgets), `complete`, `inspect`
// or `history` yet; the notebook view (#320) asks for them when it
// needs them.

const Kernel = @This();
const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const linux = std.os.linux;
const Socket = @import("Socket.zig");
const winsock = @import("../lsp/winsock.zig");
const pipes = @import("../lsp/pipes.zig");

const windows = builtin.os.tag == .windows;

const win = struct {
    const HANDLE = *anyopaque;
    const handle_flag_inherit = 1;
    extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetEvent(h: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(h: HANDLE, mask: u32, flags: u32) callconv(.winapi) c_int;
};
const wire = @import("wire.zig");
const kernelspec = @import("kernelspec.zig");

const log = std.log.scoped(.jupyter);
/// `{}` in JSON (an empty tuple is `[]`).
const empty = struct {}{};

pub const State = enum {
    /// Not started, or over.
    dead,
    /// Launched; waiting for its first answer.
    starting,
    idle,
    busy,
    /// Shutting down or restarting.
    stopping,
};

/// The connection file's five channels, in its order.
pub const Channel = enum { shell, iopub, stdin, control, hb };

/// A kernel's process: its pid (null for a test's fake) and its stderr
/// (-1 for none), nonblocking; on Windows a child of zui's `Sources`
/// (its stderr read through them), null for a test's fake.
pub const Process = struct { pid: ?Pid = null, errors: i32 = -1, child: ?pipes.Pipes.Proc = null };

/// A process id: Windows' own, or Linux's.
pub const Pid = if (windows) u32 else linux.pid_t;

pub const LaunchError = error{ OutOfMemory, NotFound, Failed };

/// Starts a kernel's program: `Spawner`'s, or a test's fake.
pub const Launch = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, argv: []const []const u8, env: *const std.process.Environ.Map, cwd: ?[]const u8) LaunchError!Process,
};

pub const Options = struct {
    /// Whether the folder the notebook is in is trusted: false refuses.
    trusted: bool,
    /// Where the connection file goes (`runtimeDir`).
    runtime_dir: []const u8,
    /// The kernel's environment, the kernelspec's `env` laid over it.
    /// Kept by the caller while the kernel runs (restarts use it).
    env: *const std.process.Environ.Map,
    /// The folder it runs in (the notebook's); null: swala's.
    cwd: ?[]const u8 = null,
    launch: Launch,
};

pub const Run = u64;
pub const Status = enum { ok, @"error", aborted };
pub const Stream = enum { stdout, stderr };

/// What a run put out, in the caller's arena; MIME bundles as sent.
pub const Output = union(enum) {
    stream: struct { name: Stream, text: []const u8 },
    result: struct { execution_count: ?i64, data: std.json.Value, metadata: std.json.Value },
    /// `display_data`, or `update_display_data` (`update`) of an
    /// earlier display by its id.
    display: struct { data: std.json.Value, metadata: std.json.Value, display_id: ?[]const u8, update: bool },
    @"error": struct { ename: []const u8, evalue: []const u8, traceback: []const []const u8 },
    clear: struct { wait: bool },
};

pub const Event = union(enum) {
    /// The kernel's state changed.
    state: State,
    output: struct { run: Run, output: Output },
    /// The run asks for input (`allow_stdin`): answered by `answerInput`.
    input: struct { run: Run, prompt: []const u8, password: bool },
    done: struct { run: Run, status: Status, execution_count: ?i64 },
    /// Gone otherwise than asked; why, in words.
    gone: []const u8,
};

/// How long the kernel may take to answer after it's launched.
pub const start_ms = 60_000;
/// How long `shutdown`/`restart` wait before killing it.
pub const shutdown_ms = 3_000;
/// A heartbeat every `hb_ms`; `hb_misses` unanswered in a row is gone.
pub const hb_ms = 3_000;
pub const hb_misses = 5;
/// How often `kernel_info_request` is sent again while iopub is quiet.
pub const nudge_ms = 500;
/// Most runs waiting.
pub const max_runs = 1024;
/// The last bytes of the kernel's stderr kept, for why it died.
pub const max_errors = 4096;
pub const max_why = 240;

pub const StartError = error{ OutOfMemory, Untrusted, NoPorts, Unwritable, NotFound, Failed };
pub const RunError = error{ OutOfMemory, NotReady, TooMany };

const Pending = struct {
    run: Run,
    msg_id: [32]u8,
    /// Asked while starting: the code (owned) and how, sent once the
    /// kernel's ready (its iopub listened to: no output lost).
    held: ?[]u8 = null,
    opts: ExecuteOptions = .{},
    replied: bool = false,
    idle: bool = false,
    status: Status = .ok,
    execution_count: ?i64 = null,
};

/// What `restart` starts again: the spec and options, owned.
const Saved = struct {
    arena: std.heap.ArenaAllocator,
    spec: kernelspec.Spec,
    opts: Options,
};

gpa: std.mem.Allocator,
io: std.Io,
state: State = .dead,
/// Messages dropped for a wrong signature.
bad_signatures: u64 = 0,
/// The kernel's count of runs, as its last reply said.
execution_count: ?i64 = null,
sockets: [5]Socket = .{ .init(.dealer, ""), .init(.sub, ""), .init(.dealer, ""), .init(.dealer, ""), .init(.dealer, "") },
key: [64]u8 = undefined,
session: [32]u8 = undefined,
interrupt_mode: kernelspec.Interrupt = .signal,
pid: ?Pid = null,
errors: i32 = -1,
/// Windows: the kernel's process in zui's `Sources`; `err_done` once
/// its stderr is at its end.
child: ?pipes.Pipes.Proc = null,
err_done: bool = false,
/// Windows: how the kernel's process ended, once `exited` heard it.
exit_status: ?zui.Sources.Status = null,
/// Windows: a signal-mode kernel's interrupt event (`JPY_INTERRUPT_EVENT`).
interrupt_event: ?*anyopaque = null,
err_buf: [max_errors]u8 = undefined,
err_len: usize = 0,
file_buf: [std.fs.max_path_bytes]u8 = undefined,
file_len: usize = 0,
runs: std.ArrayList(Pending) = .empty,
next_run: Run = 1,
saved: ?Saved = null,
/// While starting: when it began, whether `kernel_info_reply` and an
/// iopub message came, when to ask again.
started_at: ?i64 = null,
info_ok: bool = false,
iopub_seen: bool = false,
nudge_at: ?i64 = null,
/// The time the last `poll` was given.
now_ms: i64 = 0,
/// While stopping: when to kill it, and whether to start again.
stop_at: ?i64 = null,
restarting: bool = false,
/// The heartbeat: when the last ping went, whether it's answered, how
/// many weren't in a row.
hb_at: ?i64 = null,
hb_waiting: bool = false,
hb_missed: u8 = 0,
/// The header of the input request waiting for its answer.
input_parent: ?[]u8 = null,
/// The state last told.
told: State = .dead,
why_buf: [max_why]u8 = undefined,
why_len: usize = 0,

pub fn init(gpa: std.mem.Allocator, io: std.Io) Kernel {
    return .{ .gpa = gpa, .io = io };
}

/// Stops the kernel at once (killed) and frees everything.
pub fn deinit(k: *Kernel) void {
    k.end();
    for (&k.sockets) |*s| s.deinit(k.gpa);
    k.dropHeld();
    k.runs.deinit(k.gpa);
    if (k.saved) |*s| s.arena.deinit();
    k.* = undefined;
}

/// Launches `spec`'s kernel (`opts.trusted` or `Untrusted`); it's
/// `starting` until it answers.
pub fn start(k: *Kernel, spec: *const kernelspec.Spec, opts: Options) StartError!void {
    if (!opts.trusted) return error.Untrusted;
    std.debug.assert(k.state == .dead);
    // The spec kept for restarts (unless it's the kept one).
    if (k.saved == null or spec != &k.saved.?.spec) try k.save(spec, opts);
    const kept = &k.saved.?;
    var key_bytes: [32]u8 = undefined;
    k.io.randomSecure(&key_bytes) catch return error.Failed;
    k.key = std.fmt.bytesToHex(key_bytes, .lower);
    var sess: [16]u8 = undefined;
    k.io.random(&sess);
    k.session = std.fmt.bytesToHex(sess, .lower);
    var ports: [5]u16 = undefined;
    try freePorts(&ports);
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.fmt.bufPrint(&k.file_buf, "{s}" ++ std.fs.path.sep_str ++ "kernel-{s}.json", .{ kept.opts.runtime_dir, k.session[0..12] }) catch return error.Unwritable;
    const text = try std.json.Stringify.valueAlloc(a, .{
        .shell_port = ports[0],
        .iopub_port = ports[1],
        .stdin_port = ports[2],
        .control_port = ports[3],
        .hb_port = ports[4],
        .ip = "127.0.0.1",
        .key = @as([]const u8, &k.key),
        .transport = "tcp",
        .signature_scheme = "hmac-sha256",
        .kernel_name = kept.spec.name,
    }, .{});
    try writeConnection(k.io, kept.opts.runtime_dir, path, text);
    k.file_len = path.len;
    errdefer k.removeFile();
    var env = try kept.opts.env.clone(a);
    for (kept.spec.env) |v| try env.put(v.name, v.value);
    const argv = try kernelspec.argv(a, &kept.spec, path);
    // Windows (#681): a signal-mode kernel is interrupted as ipykernel
    // is there, by an event it inherits, named in its environment.
    var event: ?*anyopaque = null;
    errdefer if (comptime windows) if (event) |e| std.os.windows.CloseHandle(e);
    if (comptime windows) if (kept.spec.interrupt == .signal) {
        event = win.CreateEventW(null, 0, 0, null) orelse return error.Failed;
        var num: [24]u8 = undefined;
        const num_text = std.fmt.bufPrint(&num, "{d}", .{@intFromPtr(event.?)}) catch unreachable;
        try env.put("JPY_INTERRUPT_EVENT", num_text);
        try env.put("IPY_INTERRUPT_EVENT", num_text); // ipykernel before 5
        // ponytail: inheritable only while it's launched, but any child
        // another thread starts meanwhile inherits it too (a handle to
        // an event, nothing more); a handle list for the spawn is the
        // upgrade (std's spawn has none).
        _ = win.SetHandleInformation(event.?, win.handle_flag_inherit, win.handle_flag_inherit);
    };
    const launched = kept.opts.launch.call(kept.opts.launch.ctx, argv, &env, kept.opts.cwd);
    if (comptime windows) if (event) |e| {
        _ = win.SetHandleInformation(e, win.handle_flag_inherit, 0);
    };
    const p = launched catch |e| {
        log.info("{s}: not started: {t}", .{ argv[0], e });
        return e;
    };
    k.interrupt_event = event;
    event = null;
    k.pid = p.pid;
    k.errors = p.errors;
    k.child = p.child;
    k.err_done = false;
    k.exit_status = null;
    k.err_len = 0;
    k.interrupt_mode = kept.spec.interrupt;
    // The stdin channel is the shell's peer under the same identity:
    // the kernel asks for input from whoever sent the request.
    for (&k.sockets, ports, 0..) |*s, port, i| {
        const ch: Channel = @fromBackingInt(@intCast(i));
        s.identity_len = 0;
        if (ch == .shell or ch == .stdin) {
            @memcpy(s.identity_buf[0..k.session.len], &k.session);
            s.identity_len = k.session.len;
        }
        s.open(port);
    }
    k.state = .starting;
    k.why_len = 0;
    k.started_at = null;
    k.info_ok = false;
    k.iopub_seen = false;
    k.nudge_at = null;
    k.stop_at = null;
    k.restarting = false;
    k.hb_at = null;
    k.hb_waiting = false;
    k.hb_missed = 0;
    // Nothing sent: everything launched taken back (the spec kept, to
    // start again).
    _ = k.send(.shell, "kernel_info_request", empty, "{}") catch |e| {
        k.end();
        return e;
    };
}

/// The connection file (the key is in it): a name never used before,
/// the user's alone (0600; on Windows its folder let into only by the
/// user, SYSTEM and Administrators, held so while it's written, and the
/// file's own DACL the user's alone, as `--remote`'s socket, #673).
fn writeConnection(io: std.Io, dir: []const u8, path: []const u8, text: []const u8) error{Unwritable}!void {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return error.Unwritable;
    if (comptime windows) {
        const remote = @import("../remote.zig");
        // The folder is swala's own: made private when it isn't (a new
        // one inherits its parent's entries), never through a link.
        const held = remote.win.holdPrivate(dir) orelse held: {
            if (remote.win.makePrivate(dir)) if (remote.win.holdPrivate(dir)) |h| break :held h;
            log.warn("{s}: others can reach into it; no kernel started", .{dir});
            return error.Unwritable;
        };
        defer std.os.windows.CloseHandle(held);
        cwd.writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .exclusive = true } }) catch return error.Unwritable;
        if (!remote.win.makePrivate(path)) {
            cwd.deleteFile(io, path) catch {};
            return error.Unwritable;
        }
        return;
    }
    cwd.writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } }) catch return error.Unwritable;
}

fn save(k: *Kernel, spec: *const kernelspec.Spec, opts: Options) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const env = try a.alloc(kernelspec.Var, spec.env.len);
    for (spec.env, env) |v, *e| e.* = .{ .name = try a.dupe(u8, v.name), .value = try a.dupe(u8, v.value) };
    const argv = try a.alloc([]const u8, spec.argv.len);
    for (spec.argv, argv) |x, *y| y.* = try a.dupe(u8, x);
    var o = opts;
    o.runtime_dir = try a.dupe(u8, opts.runtime_dir);
    if (opts.cwd) |c| o.cwd = try a.dupe(u8, c);
    const s: kernelspec.Spec = .{
        .name = try a.dupe(u8, spec.name),
        .dir = try a.dupe(u8, spec.dir),
        .display_name = try a.dupe(u8, spec.display_name),
        .language = try a.dupe(u8, spec.language),
        .argv = argv,
        .env = env,
        .interrupt = spec.interrupt,
    };
    if (k.saved) |*old| old.arena.deinit();
    k.saved = .{ .arena = arena, .spec = s, .opts = o };
}

/// Five loopback ports free now, as jupyter_client picks them: bound
/// to port 0, read, let go. (Another program may take one between.)
fn freePorts(ports: *[5]u16) error{NoPorts}!void {
    if (comptime windows) {
        var ls: [5]?winsock.Listener = @splat(null);
        defer for (ls) |l| if (l) |x| x.close();
        for (&ls, ports) |*l, *port| {
            const x = winsock.Listener.open() catch return error.NoPorts;
            l.* = x;
            port.* = x.port;
        }
        return;
    }
    var socks: [5]i32 = @splat(-1);
    defer for (socks) |fd| if (fd >= 0) {
        _ = linux.close(fd);
    };
    for (&socks, ports) |*fd, *port| {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.NoPorts;
        fd.* = @intCast(rc);
        var sa: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (linux.errno(linux.bind(fd.*, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.NoPorts;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd.*, @ptrCast(&sa), &len)) != .SUCCESS) return error.NoPorts;
        port.* = std.mem.bigToNative(u16, sa.port);
    }
}

pub const ExecuteOptions = struct {
    silent: bool = false,
    store_history: bool = true,
    /// Whether the kernel may ask for input (`Event.input`).
    allow_stdin: bool = false,
    stop_on_error: bool = true,
};

/// Sends `code` to run; its outputs and its end come as events of the
/// returned run. While starting it waits to be sent.
pub fn execute(k: *Kernel, code: []const u8, opts: ExecuteOptions) RunError!Run {
    switch (k.state) {
        .starting, .idle, .busy => {},
        .dead, .stopping => return error.NotReady,
    }
    if (k.runs.items.len >= max_runs) return error.TooMany;
    try k.runs.ensureUnusedCapacity(k.gpa, 1);
    const run = k.next_run;
    if (k.state == .starting) {
        k.runs.appendAssumeCapacity(.{ .run = run, .msg_id = @splat(0), .held = try k.gpa.dupe(u8, code), .opts = opts });
        k.next_run += 1;
        return run;
    }
    const id = try k.sendExecute(code, opts);
    k.next_run += 1;
    k.runs.appendAssumeCapacity(.{ .run = run, .msg_id = id });
    return run;
}

fn sendExecute(k: *Kernel, code: []const u8, opts: ExecuteOptions) error{OutOfMemory}![32]u8 {
    return k.send(.shell, "execute_request", .{
        .code = code,
        .silent = opts.silent,
        .store_history = opts.store_history,
        .user_expressions = empty,
        .allow_stdin = opts.allow_stdin,
        .stop_on_error = opts.stop_on_error,
    }, "{}");
}

/// The runs asked while starting, sent in order now it's ready.
fn sendHeld(k: *Kernel) error{OutOfMemory}!void {
    for (k.runs.items) |*p| if (p.held) |code| {
        p.msg_id = try k.sendExecute(code, p.opts);
        k.gpa.free(code);
        p.held = null;
    };
}

fn dropHeld(k: *Kernel) void {
    for (k.runs.items) |*p| if (p.held) |code| {
        k.gpa.free(code);
        p.held = null;
    };
}

/// Answers the input the kernel asked for last.
pub fn answerInput(k: *Kernel, text: []const u8) error{OutOfMemory}!void {
    const parent = k.input_parent orelse return;
    defer {
        k.gpa.free(parent);
        k.input_parent = null;
    }
    _ = try k.send(.stdin, "input_reply", .{ .value = text }, parent);
}

/// Interrupts what runs: SIGINT to its process group, or an
/// `interrupt_request` as its kernelspec says.
pub fn interrupt(k: *Kernel) error{OutOfMemory}!void {
    switch (k.state) {
        .starting, .idle, .busy => {},
        .dead, .stopping => return,
    }
    if (comptime windows) if (k.interrupt_mode == .signal) if (k.interrupt_event) |e| {
        _ = win.SetEvent(e);
        return;
    };
    if (!windows and k.interrupt_mode == .signal) if (k.pid) |pid| {
        // Its own group (pgid 0 at spawn): what it started too.
        _ = linux.kill(-pid, .INT);
        return;
    };
    _ = try k.send(.control, "interrupt_request", empty, "{}");
}

/// Asks the kernel to end (killed after `shutdown_ms`), then starts it
/// again from its spec, afresh.
pub fn restart(k: *Kernel) error{OutOfMemory}!void {
    try k.stop(true);
}

/// Asks the kernel to end; killed after `shutdown_ms`.
pub fn shutdown(k: *Kernel) error{OutOfMemory}!void {
    try k.stop(false);
}

fn stop(k: *Kernel, again: bool) error{OutOfMemory}!void {
    switch (k.state) {
        .starting, .idle, .busy => {},
        .dead => return,
        .stopping => {
            k.restarting = again;
            return;
        },
    }
    _ = try k.send(.control, "shutdown_request", .{ .restart = again }, "{}");
    k.state = .stopping;
    k.restarting = again;
    k.stop_at = k.now_ms + shutdown_ms;
}

/// Each frame, with the time in milliseconds: reads, writes, timers;
/// what happened added to `out`, in `arena`.
pub fn poll(k: *Kernel, now_ms: i64, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
    defer k.tellState(arena, out) catch {};
    if (k.state == .dead) return;
    k.now_ms = now_ms;
    k.readErrors();
    if (try k.reap(arena, out)) return k.next(now_ms, arena, out);
    for (&k.sockets) |*s| try s.pump(k.gpa, now_ms);
    for (&k.sockets, 0..) |*s, i| {
        const ch: Channel = @fromBackingInt(@intCast(i));
        while (try s.receive(k.gpa)) |frames| {
            try k.take(ch, frames, arena, out);
            try k.tellState(arena, out);
            if (k.state == .dead) return;
        }
    }
    // A channel closed or broken.
    for (&k.sockets, 0..) |*s, i| if (s.state == .dead) {
        if (k.state == .stopping) {
            // Gone as asked; a process of its own is waited for.
            if (k.pid == null and k.child == null) {
                try k.finish(arena, out, null);
                return k.next(now_ms, arena, out);
            }
            break;
        }
        var buf: [max_why]u8 = undefined;
        const ch: Channel = @fromBackingInt(@intCast(i));
        return k.finish(arena, out, std.fmt.bufPrint(&buf, "{t}: {s}", .{ ch, s.why() }) catch s.why());
    };
    try k.timers(now_ms, arena, out);
    if (k.state == .dead) return k.next(now_ms, arena, out);
    for (&k.sockets) |*s| try s.pump(k.gpa, now_ms);
}

/// After it ended: started again when restarting.
fn next(k: *Kernel, now_ms: i64, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
    if (!k.restarting) return;
    k.restarting = false;
    const kept = &(k.saved orelse return);
    k.start(&kept.spec, kept.opts) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var buf: [max_why]u8 = undefined;
            return k.say(arena, out, std.fmt.bufPrint(&buf, "the kernel didn't start again ({t})", .{e}) catch "the kernel didn't start again");
        },
    };
    try k.tellState(arena, out);
    _ = now_ms;
}

fn timers(k: *Kernel, now_ms: i64, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
    switch (k.state) {
        .starting => {
            const since = k.started_at orelse now_ms;
            k.started_at = since;
            if (k.info_ok and k.iopub_seen) {
                k.state = .idle;
                return k.sendHeld();
            }
            if (now_ms - since > start_ms) return k.finish(arena, out, std.fmt.comptimePrint("the kernel didn't answer within {d} s", .{start_ms / 1000}));
            // Answered on shell, nothing on iopub yet: the subscription
            // may have come after what it published; asked again.
            if (k.info_ok and k.sockets[@backingInt(Channel.iopub)].state == .ready) {
                if (k.nudge_at) |at| if (now_ms < at) return;
                if (k.nudge_at != null) _ = try k.send(.shell, "kernel_info_request", empty, "{}");
                k.nudge_at = now_ms + nudge_ms;
            }
        },
        .idle, .busy => {
            // A heartbeat not connected yet: within `start_ms` of its
            // first look, else the kernel's given up on.
            if (k.sockets[@backingInt(Channel.hb)].state != .ready) {
                const since = k.hb_at orelse now_ms;
                k.hb_at = since;
                if (now_ms - since > start_ms) return k.finish(arena, out, "the kernel's heartbeat never connected");
                return;
            }
            if (k.hb_at) |at| if (now_ms - at < hb_ms) return;
            if (k.hb_waiting) {
                k.hb_missed += 1;
                if (k.hb_missed >= hb_misses) return k.finish(arena, out, "the kernel stopped answering its heartbeat");
            }
            // An empty delimiter first, as a REQ sends: a REP heartbeat
            // reads it, a ROUTER echo sends it back as it came.
            try k.sockets[@backingInt(Channel.hb)].send(k.gpa, &.{ "", "ping" });
            k.hb_at = now_ms;
            k.hb_waiting = true;
        },
        .stopping => {
            if (now_ms >= k.stop_at orelse now_ms) try k.finish(arena, out, null);
        },
        .dead => {},
    }
}

/// One message from channel `ch`.
fn take(k: *Kernel, ch: Channel, frames: []const []const u8, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
    if (ch == .hb) {
        k.hb_waiting = false;
        k.hb_missed = 0;
        return;
    }
    const m = wire.decode(arena, &k.key, frames) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadSignature => {
            k.bad_signatures += 1;
            if (k.bad_signatures == 1) log.warn("a message on {t} signed wrong; dropped (and any more, counted)", .{ch}) else log.debug("a message on {t} signed wrong; dropped", .{ch});
            return;
        },
        error.Malformed => return log.info("a message on {t} that isn't Jupyter's; dropped", .{ch}),
    };
    const c = m.content;
    const t = m.msg_type;
    const pending = if (m.parent_id) |id| k.find(id) else null;
    switch (ch) {
        .iopub => {
            k.iopub_seen = true;
            if (eql(t, "status")) {
                const s = wire.str(c, "execution_state") orelse "";
                if (k.state == .idle or k.state == .busy) {
                    if (eql(s, "busy")) k.state = .busy;
                    if (eql(s, "idle")) k.state = .idle;
                }
                if (pending) |p| if (eql(s, "idle")) {
                    p.idle = true;
                    try k.complete(p, arena, out);
                };
                return;
            }
            const p = pending orelse return;
            const o: Output = if (eql(t, "stream"))
                .{ .stream = .{ .name = if (eql(wire.str(c, "name") orelse "", "stderr")) .stderr else .stdout, .text = wire.str(c, "text") orelse "" } }
            else if (eql(t, "execute_result"))
                .{ .result = .{ .execution_count = int(c, "execution_count"), .data = obj(c, "data"), .metadata = obj(c, "metadata") } }
            else if (eql(t, "display_data") or eql(t, "update_display_data"))
                .{ .display = .{ .data = obj(c, "data"), .metadata = obj(c, "metadata"), .display_id = wire.str(obj(c, "transient"), "display_id"), .update = eql(t, "update_display_data") } }
            else if (eql(t, "error"))
                .{ .@"error" = .{ .ename = wire.str(c, "ename") orelse "", .evalue = wire.str(c, "evalue") orelse "", .traceback = try strings(arena, c, "traceback") } }
            else if (eql(t, "clear_output"))
                .{ .clear = .{ .wait = flag(c, "wait") } }
            else
                return;
            try out.append(arena, .{ .output = .{ .run = p.run, .output = o } });
        },
        .shell => {
            if (eql(t, "kernel_info_reply")) {
                k.info_ok = true;
                return;
            }
            if (!eql(t, "execute_reply")) return;
            const p = pending orelse return;
            const s = wire.str(c, "status") orelse "ok";
            p.status = if (eql(s, "ok")) .ok else if (eql(s, "aborted")) .aborted else .@"error";
            p.execution_count = int(c, "execution_count");
            if (p.execution_count) |n| k.execution_count = n;
            p.replied = true;
            try k.complete(p, arena, out);
        },
        .stdin => {
            if (!eql(t, "input_request")) return;
            const p = pending orelse return;
            const header = try k.gpa.dupe(u8, m.header);
            if (k.input_parent) |old| k.gpa.free(old);
            k.input_parent = header;
            try out.append(arena, .{ .input = .{ .run = p.run, .prompt = wire.str(c, "prompt") orelse "", .password = flag(c, "password") } });
        },
        .control, .hb => {},
    }
}

fn find(k: *Kernel, msg_id: []const u8) ?*Pending {
    for (k.runs.items) |*p| if (eql(&p.msg_id, msg_id)) return p;
    return null;
}

/// A run replied to and idle: done.
fn complete(k: *Kernel, p: *Pending, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
    if (!p.replied or !p.idle) return;
    try out.append(arena, .{ .done = .{ .run = p.run, .status = p.status, .execution_count = p.execution_count } });
    _ = k.runs.orderedRemove(p - k.runs.items.ptr);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn int(v: std.json.Value, key: []const u8) ?i64 {
    const x = v.object.get(key) orelse return null;
    return if (x == .integer) x.integer else null;
}

fn flag(v: std.json.Value, key: []const u8) bool {
    const x = v.object.get(key) orelse return false;
    return x == .bool and x.bool;
}

/// `v`'s object field `key`, else an empty object.
fn obj(v: std.json.Value, key: []const u8) std.json.Value {
    if (v == .object) if (v.object.get(key)) |x| if (x == .object) return x;
    return .{ .object = .empty };
}

/// `v`'s field `key` as a list of strings (others left out).
fn strings(arena: std.mem.Allocator, v: std.json.Value, key: []const u8) error{OutOfMemory}![]const []const u8 {
    const x = v.object.get(key) orelse return &.{};
    if (x != .array) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    for (x.array.items) |item| if (item == .string) try list.append(arena, item.string);
    return list.items;
}

/// Sends a message of `msg_type` on `ch` answering `parent` (a header,
/// `{}` for none); its msg_id.
fn send(k: *Kernel, ch: Channel, msg_type: []const u8, content: anytype, parent: []const u8) error{OutOfMemory}![32]u8 {
    var arena: std.heap.ArenaAllocator = .init(k.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: [16]u8 = undefined;
    k.io.random(&raw);
    const id = std.fmt.bytesToHex(raw, .lower);
    var date_buf: [24]u8 = undefined;
    const ms = @divFloor(std.Io.Clock.real.now(k.io).nanoseconds, std.time.ns_per_ms);
    const head = try wire.header(a, &id, &k.session, msg_type, wire.date(&date_buf, @intCast(ms)));
    const body = try std.json.Stringify.valueAlloc(a, content, .{});
    const frames = try wire.encode(a, &k.key, head, parent, body);
    try k.sockets[@backingInt(ch)].send(k.gpa, &frames);
    return id;
}

/// Reads what the kernel wrote on stderr, keeping the last `max_errors`.
fn readErrors(k: *Kernel) void {
    var buf: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < 64 << 10) {
        const rc: usize = if (comptime windows) blk: {
            const c = k.child orelse return;
            if (k.err_done) return;
            break :blk c.sources.read(c.process, .stderr, &buf) catch |e| switch (e) {
                error.WouldBlock => return,
                else => 0,
            };
        } else blk: {
            if (k.errors < 0) return;
            const rc = linux.read(k.errors, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS) return;
            break :blk rc;
        };
        if (rc == 0) {
            k.err_done = true;
            return;
        }
        total += rc;
        const got = buf[0..rc];
        const keep = @min(k.err_len, max_errors - got.len);
        std.mem.copyForwards(u8, k.err_buf[0..keep], k.err_buf[k.err_len - keep .. k.err_len]);
        @memcpy(k.err_buf[keep..][0..got.len], got);
        k.err_len = keep + got.len;
    }
}

/// The last line the kernel wrote on stderr, if it's printable.
fn lastWords(k: *const Kernel) []const u8 {
    const text = std.mem.trimEnd(u8, k.err_buf[0..k.err_len], " \r\n\t");
    const start_at = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0;
    const line = std.mem.trim(u8, text[start_at..], " \r\t");
    for (line) |c| if (c < 0x20 or c == 0x7f) return "";
    if (!std.unicode.utf8ValidateSlice(line)) return "";
    return line[0..@min(line.len, 160)];
}

/// Windows: the frame's `exits` (`Frame.exits`), each heard once: the
/// kernel's among them is how it ended. Elsewhere nothing.
pub fn exited(k: *Kernel, exits: []const zui.Sources.Exit) void {
    if (comptime !windows) return;
    const c = k.child orelse return;
    for (exits) |x| if (x.process == c.process) {
        k.exit_status = x.status;
    };
}

/// Whether the kernel's process ended (it's then over); said unless
/// it was asked to.
fn reap(k: *Kernel, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!bool {
    if (comptime windows) {
        // Its exit as `exited` heard it; its stderr at its end alone isn't
        // (#698 review).
        if (k.child == null) return false;
        const status = k.exit_status orelse return false;
        k.readErrors();
        if (k.state == .stopping) {
            try k.finish(arena, out, null);
            return true;
        }
        var wbuf: [max_why]u8 = undefined;
        const w = k.lastWords();
        const text = switch (status) {
            .exited => |code| if (w.len > 0)
                std.fmt.bufPrint(&wbuf, "the kernel exited (code {d}): {s}", .{ code, w })
            else
                std.fmt.bufPrint(&wbuf, "the kernel exited (code {d})", .{code}),
            .signal => |code| if (w.len > 0)
                std.fmt.bufPrint(&wbuf, "the kernel ended with status 0x{X:0>8}: {s}", .{ code, w })
            else
                std.fmt.bufPrint(&wbuf, "the kernel ended with status 0x{X:0>8}", .{code}),
        };
        try k.finish(arena, out, text catch "the kernel exited");
        return true;
    }
    const pid = k.pid orelse return false;
    var raw: i32 = 0;
    const rc = linux.wait4(pid, &raw, linux.W.NOHANG, null);
    const status: u32 = @bitCast(raw);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
    k.pid = null;
    k.readErrors();
    if (k.state == .stopping) {
        try k.finish(arena, out, null);
        return true;
    }
    var buf: [max_why]u8 = undefined;
    const words = k.lastWords();
    const text = if (linux.W.IFEXITED(status))
        (if (words.len > 0)
            std.fmt.bufPrint(&buf, "the kernel exited (code {d}): {s}", .{ linux.W.EXITSTATUS(status), words })
        else
            std.fmt.bufPrint(&buf, "the kernel exited (code {d})", .{linux.W.EXITSTATUS(status)}))
    else
        std.fmt.bufPrint(&buf, "the kernel was stopped by signal {t}", .{linux.W.TERMSIG(status)});
    try k.finish(arena, out, text catch "the kernel exited");
    return true;
}

/// Over: everything closed, the process killed and reaped, the
/// connection file removed, the runs aborted; `why` said when it ended
/// otherwise than asked.
fn finish(k: *Kernel, arena: std.mem.Allocator, out: *std.ArrayList(Event), why_text: ?[]const u8) error{OutOfMemory}!void {
    for (k.runs.items) |p| try out.append(arena, .{ .done = .{ .run = p.run, .status = .aborted, .execution_count = null } });
    k.dropHeld();
    k.runs.clearRetainingCapacity();
    k.end();
    if (why_text) |w| {
        k.restarting = false;
        try k.say(arena, out, w);
    }
}

fn say(k: *Kernel, arena: std.mem.Allocator, out: *std.ArrayList(Event), text: []const u8) error{OutOfMemory}!void {
    const n = @min(text.len, max_why);
    @memcpy(k.why_buf[0..n], text[0..n]);
    k.why_len = n;
    log.warn("kernel: {s}; stopped", .{text});
    try out.append(arena, .{ .gone = try arena.dupe(u8, k.why()) });
}

/// Closes everything without a word.
fn end(k: *Kernel) void {
    for (&k.sockets) |*s| s.close();
    // Windows: its job ended, everything it started too; reaped by zui.
    if (k.child) |c| c.sources.kill(c.process);
    k.child = null;
    if (comptime windows) if (k.interrupt_event) |e| std.os.windows.CloseHandle(e);
    k.interrupt_event = null;
    if (!windows) if (k.pid) |pid| {
        _ = linux.kill(-pid, .KILL);
        _ = linux.kill(pid, .KILL);
        var status: i32 = 0;
        while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    };
    k.pid = null;
    if (!windows and k.errors >= 0) _ = linux.close(k.errors);
    k.errors = -1;
    k.removeFile();
    if (k.input_parent) |p| k.gpa.free(p);
    k.input_parent = null;
    k.state = .dead;
}

fn removeFile(k: *Kernel) void {
    if (k.file_len == 0) return;
    std.Io.Dir.cwd().deleteFile(k.io, k.file_buf[0..k.file_len]) catch {};
    k.file_len = 0;
}

fn tellState(k: *Kernel, arena: std.mem.Allocator, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
    if (k.state == k.told) return;
    try out.append(arena, .{ .state = k.state });
    k.told = k.state;
}

/// What to watch: readable, and writable when `write` (on Windows a
/// socket's event, which both set; a child's stderr zui watches itself).
pub const Watch = struct { handle: Socket.Handle, write: bool };

/// What to watch for the next `poll`.
pub fn fds(k: *const Kernel, buf: *[6]Watch) []const Watch {
    if (k.state == .dead) return buf[0..0];
    var n: usize = 0;
    for (&k.sockets) |*s| if (s.handle()) |h| {
        buf[n] = .{ .handle = h, .write = s.wantsWrite() };
        n += 1;
    };
    if (!windows and k.errors >= 0) {
        buf[n] = .{ .handle = k.errors, .write = false };
        n += 1;
    }
    return buf[0..n];
}

/// Why the kernel is gone ("" while it runs or when it ended as asked).
pub fn why(k: *const Kernel) []const u8 {
    return k.why_buf[0..k.why_len];
}

/// Where connection files go: `$XDG_RUNTIME_DIR/swala/kernels` (the
/// user's alone), on Windows `%LOCALAPPDATA%\swala\kernels` (made
/// private when a kernel starts); null without it or when relative.
pub fn runtimeDir(buf: []u8, env: *const std.process.Environ.Map) ?[]const u8 {
    return runtimeDirOn(buf, env, builtin.os.tag == .windows);
}

fn runtimeDirOn(buf: []u8, env: *const std.process.Environ.Map, on_windows: bool) ?[]const u8 {
    if (on_windows) {
        const dir = env.get("LOCALAPPDATA") orelse return null;
        if (!std.fs.path.isAbsoluteWindows(dir) or dir.len < 3 or dir[1] != ':') return null;
        return std.fmt.bufPrint(buf, "{s}\\swala\\kernels", .{std.mem.trimEnd(u8, dir, "\\")}) catch null;
    }
    const dir = env.get("XDG_RUNTIME_DIR") orelse return null;
    if (!std.fs.path.isAbsolutePosix(dir)) return null;
    return std.fmt.bufPrint(buf, "{s}/swala/kernels", .{dir}) catch null;
}

/// Starts kernels as processes: in their own process group, stdin and
/// stdout to /dev/null, stderr piped (nonblocking) for why they died.
pub const Spawner = struct {
    io: std.Io,
    /// Windows: the window's `Sources`, the kernel a child of them.
    sources: if (windows) *@import("zui").Sources else void = if (windows) undefined else {},

    pub fn launch(sp: *Spawner) Launch {
        return .{ .ctx = sp, .call = call };
    }

    fn call(ctx: *anyopaque, argv: []const []const u8, env: *const std.process.Environ.Map, cwd: ?[]const u8) LaunchError!Process {
        const sp: *Spawner = @ptrCast(@alignCast(ctx));
        if (comptime windows) {
            // Found on the environment's PATH first: Windows' own search
            // looks in the folder it runs in (the notebook's) before PATH,
            // where a cloned repository could put a `python.exe`. A drive's
            // path only, never a share's, nor a link on the way to one
            // (#698 review); there, or `NotFound`.
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const program = @import("../env_probe.zig").which(&buf, sp.io, env, argv[0]);
            if (!@import("../dap/Client.zig").localAllTheWay(sp.io, program)) return error.NotFound;
            std.Io.Dir.cwd().access(sp.io, program, .{}) catch return error.NotFound;
            if (argv.len > kernelspec.max_argv + 1) return error.Failed;
            var args: [kernelspec.max_argv + 1][]const u8 = undefined;
            @memcpy(args[0..argv.len], argv);
            args[0] = program;
            const process = sp.sources.spawn(sp.io, args[0..argv.len], .{
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
                .environ = env,
                .cwd = if (cwd) |c| .{ .path = c } else .inherit,
            }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Failed,
            };
            return .{ .child = .{ .sources = sp.sources, .process = process } };
        }
        const child = std.process.spawn(sp.io, .{
            .argv = argv,
            .environ_map = env,
            .cwd = if (cwd) |c| .{ .path = c } else .inherit,
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        }) catch |e| return switch (e) {
            error.FileNotFound => error.NotFound,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Failed,
        };
        const fd = child.stderr.?.handle;
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        _ = linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
        return .{ .pid = child.id.?, .errors = fd };
    }
};

// --- tests

const testing = std.testing;
const Fake = @import("fake_kernel.zig").Fake;

/// A kernel and the fake it talks to, in a temporary runtime folder.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    f: Fake,
    k: Kernel,
    env: std.process.Environ.Map,
    tmp: testing.TmpDir,
    dir: []const u8 = "",
    heard: std.ArrayList(Event) = .empty,
    now: i64 = 1000,
    spec: kernelspec.Spec = .{ .name = "fake", .dir = "/k/fake", .display_name = "Fake", .language = "fake", .argv = &.{ "fake-kernel", "-f", "{connection_file}" }, .env = &.{.{ .name = "FAKE", .value = "1" }} },

    fn init(r: *Rig) !void {
        r.* = .{ .arena = .init(testing.allocator), .f = .init(testing.allocator), .k = .init(testing.allocator, testing.io), .env = .init(testing.allocator), .tmp = testing.tmpDir(.{}) };
        r.dir = try std.fmt.allocPrint(r.a(), ".zig-cache/tmp/{s}/runtime", .{r.tmp.sub_path});
    }

    fn deinit(r: *Rig) void {
        r.k.deinit();
        r.f.deinit();
        r.env.deinit();
        r.tmp.cleanup();
        r.arena.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    fn opts(r: *Rig) Options {
        return .{ .trusted = true, .runtime_dir = r.dir, .env = &r.env, .launch = r.f.launch() };
    }

    /// Started, and pumped until it answers.
    fn started(r: *Rig) !void {
        try r.k.start(&r.spec, r.opts());
        try r.untilIdle();
    }

    /// Pumped until it answers: its first iopub messages may go before
    /// the subscription is in, kernel_info asked again after nudge_ms.
    fn untilIdle(r: *Rig) !void {
        try r.pump();
        for (0..4) |_| if (r.k.state != .idle) try r.wait(nudge_ms);
        if (r.k.state != .idle) return error.NotIdle;
    }

    /// Bytes moved both ways and polls until nothing moves.
    fn pump(r: *Rig) !void {
        var quiet: usize = 0;
        var rounds: usize = 0;
        while (quiet < 5 and rounds < 3000) : (rounds += 1) {
            const before = r.heard.items.len;
            const moved = try r.f.pump();
            try r.k.poll(r.now, r.a(), &r.heard);
            if (moved == 0 and r.heard.items.len == before) {
                quiet += 1;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            } else quiet = 0;
        }
    }

    fn wait(r: *Rig, ms: i64) !void {
        r.now += ms;
        try r.pump();
    }

    fn outputs(r: *Rig, run: Run) ![]Output {
        var out: std.ArrayList(Output) = .empty;
        for (r.heard.items) |e| if (e == .output and e.output.run == run) try out.append(r.a(), e.output.output);
        return out.items;
    }

    fn done(r: *Rig, run: Run) ?@FieldType(Event, "done") {
        for (r.heard.items) |e| if (e == .done and e.done.run == run) return e.done;
        return null;
    }

    fn gone(r: *Rig) ?[]const u8 {
        for (r.heard.items) |e| if (e == .gone) return e.gone;
        return null;
    }

    fn states(r: *Rig) ![]State {
        var out: std.ArrayList(State) = .empty;
        for (r.heard.items) |e| if (e == .state) try out.append(r.a(), e.state);
        return out.items;
    }
};

fn quietLogs() std.log.Level {
    const l = testing.log_level;
    testing.log_level = .err;
    return l;
}

test "Kernel (#321): started with a connection file of its own (0600, loopback, a key), argv filled, idle once it answers" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    try testing.expectEqual(1, r.f.launches);
    const file = r.f.connection_file;
    try testing.expectEqualStrings(file, r.f.argv.items[2]);
    try testing.expect(std.mem.startsWith(u8, file, r.dir));
    if (windows) {
        // #681: its DACL the user's alone, as `--remote`'s socket.
        try testing.expect(try @import("../remote.zig").win.onlyUser(file));
    } else {
        const st = try std.Io.Dir.cwd().statFile(testing.io, file, .{});
        try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, r.a(), .limited(4096));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, r.a(), text, .{});
    try testing.expectEqualStrings("127.0.0.1", v.object.get("ip").?.string);
    try testing.expectEqualStrings("tcp", v.object.get("transport").?.string);
    try testing.expectEqualStrings("hmac-sha256", v.object.get("signature_scheme").?.string);
    try testing.expectEqualStrings("fake", v.object.get("kernel_name").?.string);
    try testing.expectEqual(64, v.object.get("key").?.string.len);
    var ports: [5]i64 = undefined;
    for ([_][]const u8{ "shell_port", "iopub_port", "stdin_port", "control_port", "hb_port" }, &ports) |name, *p| p.* = v.object.get(name).?.integer;
    for (ports, 0..) |p, i| for (ports[i + 1 ..]) |q| try testing.expect(p != q);
    try testing.expect(r.f.sent("kernel_info_request") >= 1);
    try testing.expectEqualSlices(State, &.{ .starting, .idle }, try r.states());
    // Another start's key isn't this one's.
    var s: Rig = undefined;
    try s.init();
    defer s.deinit();
    try s.started();
    try testing.expect(!std.mem.eql(u8, r.f.key, s.f.key));
}

test "Kernel (#321): a run's outputs as they come, matched to it; done once replied and idle; the state busy then idle" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    const first = try r.k.execute("print hi\nwarn careful\nresult 2\ndisplay img\nupdate img2\nclear", .{});
    const second = try r.k.execute("result 3", .{});
    try r.pump();
    const o = try r.outputs(first);
    try testing.expectEqual(6, o.len);
    try testing.expectEqual(.stdout, o[0].stream.name);
    try testing.expectEqualStrings("hi\n", o[0].stream.text);
    try testing.expectEqual(.stderr, o[1].stream.name);
    try testing.expectEqualStrings("2", o[2].result.data.object.get("text/plain").?.string);
    try testing.expectEqual(1, o[2].result.execution_count.?);
    try testing.expectEqualStrings("d1", o[3].display.display_id.?);
    try testing.expect(!o[3].display.update);
    try testing.expect(o[4].display.update);
    try testing.expect(!o[5].clear.wait);
    try testing.expectEqual(Status.ok, r.done(first).?.status);
    try testing.expectEqual(1, r.done(first).?.execution_count.?);
    const o2 = try r.outputs(second);
    try testing.expectEqual(1, o2.len);
    try testing.expectEqualStrings("3", o2[0].result.data.object.get("text/plain").?.string);
    try testing.expectEqual(2, r.done(second).?.execution_count.?);
    try testing.expectEqual(.idle, r.k.state);
    const s = try r.states();
    try testing.expectEqual(.busy, s[2]);
    try testing.expectEqual(.idle, s[s.len - 1]);
}

test "Kernel (#479 review): a run asked while starting is sent once it's ready, its output kept" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.k.start(&r.spec, r.opts());
    try testing.expectEqual(.starting, r.k.state);
    const run = try r.k.execute("print early", .{});
    try testing.expectEqual(0, r.f.sent("execute_request"));
    try r.untilIdle();
    try r.pump();
    const o = try r.outputs(run);
    try testing.expectEqual(1, o.len);
    try testing.expectEqualStrings("early\n", o[0].stream.text);
    try testing.expectEqual(Status.ok, r.done(run).?.status);
}

test "Kernel (#321): an error's name, value and traceback; output after the reply still the run's, done only at idle" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    const bad = try r.k.execute("print before\nraise ZeroDivisionError", .{});
    const late = try r.k.execute("late after", .{});
    try r.pump();
    const o = try r.outputs(bad);
    try testing.expectEqual(2, o.len);
    try testing.expectEqualStrings("ZeroDivisionError", o[1].@"error".ename);
    try testing.expectEqualStrings("boom", o[1].@"error".evalue);
    try testing.expectEqual(2, o[1].@"error".traceback.len);
    try testing.expectEqual(Status.@"error", r.done(bad).?.status);
    const lo = try r.outputs(late);
    try testing.expectEqualStrings("after\n", lo[0].stream.text);
    // Done after the output that followed the reply.
    var saw_output = false;
    for (r.heard.items) |e| {
        if (e == .output and e.output.run == late) saw_output = true;
        if (e == .done and e.done.run == late) try testing.expect(saw_output);
    }
    try testing.expect(r.done(late) != null);
}

test "Kernel (#321): input asked for and answered; an interrupt by message ends a run that hangs" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.spec.interrupt = .message;
    try r.started();
    const ask = try r.k.execute("input Name?", .{ .allow_stdin = true });
    try r.pump();
    var asked: ?@FieldType(Event, "input") = null;
    for (r.heard.items) |e| if (e == .input) {
        asked = e.input;
    };
    try testing.expectEqual(ask, asked.?.run);
    try testing.expectEqualStrings("Name?", asked.?.prompt);
    try testing.expect(r.done(ask) == null);
    try r.k.answerInput("zig");
    try r.pump();
    try testing.expectEqualStrings("got zig\n", (try r.outputs(ask))[0].stream.text);
    try testing.expectEqual(Status.ok, r.done(ask).?.status);

    const hang = try r.k.execute("hang", .{});
    try r.wait(600_000); // an hour of nothing: a run has no time limit
    try testing.expect(r.done(hang) == null);
    try testing.expectEqual(.busy, r.k.state);
    try r.k.interrupt();
    try r.pump();
    try testing.expectEqual(1, r.f.interrupts);
    try testing.expectEqualStrings("KeyboardInterrupt", (try r.outputs(hang))[0].@"error".ename);
    try testing.expectEqual(Status.@"error", r.done(hang).?.status);
}

test "Kernel (#321): shutdown ends it as asked, the connection file gone; restart starts it afresh, runs aborted" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    const old_key = try r.a().dupe(u8, r.f.key);
    const old_file = try r.a().dupe(u8, r.f.connection_file);
    const hang = try r.k.execute("hang", .{});
    try r.pump();
    try r.k.restart();
    try r.untilIdle();
    try testing.expectEqual(1, r.f.shutdowns);
    try testing.expect(r.f.restart_asked);
    try testing.expectEqual(Status.aborted, r.done(hang).?.status);
    try testing.expectEqual(2, r.f.launches);
    try testing.expectEqual(.idle, r.k.state);
    try testing.expect(!std.mem.eql(u8, old_key, r.f.key));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, old_file, .{}));
    try testing.expect(r.gone() == null);
    const after = try r.k.execute("print again", .{});
    try r.pump();
    try testing.expectEqual(Status.ok, r.done(after).?.status);

    try r.k.shutdown();
    try r.pump();
    try testing.expectEqual(.dead, r.k.state);
    try testing.expectEqual(2, r.f.shutdowns);
    try testing.expect(!r.f.restart_asked);
    try testing.expect(r.gone() == null);
    try testing.expectEqualStrings("", r.k.why());
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, r.f.connection_file, .{}));
    try testing.expectError(error.NotReady, r.k.execute("x", .{}));
}

test "Kernel (#321): a kernel that never answers never holds a frame; gone after start_ms, a shutdown it ignores killed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const l = quietLogs();
    defer testing.log_level = l;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.f.deaf = true;
    try r.k.start(&r.spec, r.opts());
    const run = try r.k.execute("print hi", .{});
    var t = r.now;
    while (t < r.now + start_ms) : (t += 997) {
        const before = std.Io.Timestamp.now(testing.io, .awake);
        try r.k.poll(t, r.a(), &r.heard);
        try testing.expect(before.untilNow(testing.io, .awake).toMilliseconds() < 100);
    }
    try testing.expectEqual(.starting, r.k.state);
    try r.k.poll(r.now + start_ms + 1, r.a(), &r.heard);
    try testing.expectEqual(.dead, r.k.state);
    try testing.expectEqualStrings("the kernel didn't answer within 60 s", r.gone().?);
    try testing.expectEqual(Status.aborted, r.done(run).?.status);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, r.f.connection_file, .{}));

    // Answering, then deaf to shutdown: killed after shutdown_ms.
    var s: Rig = undefined;
    try s.init();
    defer s.deinit();
    s.f.child = &.{ "sleep", "30" };
    try s.started();
    s.f.deaf = true;
    try s.k.shutdown();
    try s.wait(shutdown_ms - 1);
    try testing.expectEqual(.stopping, s.k.state);
    try s.wait(2);
    try testing.expectEqual(.dead, s.k.state);
    try testing.expect(s.gone() == null);
}

test "Kernel (#321): dying mid-message, a frame too big, frames that aren't ZMTP: gone, said, runs aborted" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    const l = quietLogs();
    defer testing.log_level = l;
    var big: [9]u8 = undefined;
    big[0] = 0x02;
    std.mem.writeInt(u64, big[1..9], 1 << 40, .big);
    const cases = [_]struct { ch: Channel, bytes: []const u8, close: bool = false, why: []const u8 }{
        .{ .ch = .shell, .bytes = "\x01\x20half a fr", .close = true, .why = "shell: the kernel closed the connection" },
        .{ .ch = .iopub, .bytes = &big, .why = "iopub: the kernel sent what isn't ZMTP (TooLarge)" },
        .{ .ch = .control, .bytes = "\xf8\x00", .why = "control: the kernel sent what isn't ZMTP (Malformed)" },
    };
    for (cases) |c| {
        var r: Rig = undefined;
        try r.init();
        defer r.deinit();
        try r.started();
        const run = try r.k.execute("hang", .{});
        try r.pump();
        try r.f.raw(c.ch, c.bytes);
        _ = try r.f.pump();
        if (c.close) r.f.closeAll();
        try r.pump();
        try testing.expectEqual(.dead, r.k.state);
        try testing.expectEqualStrings(c.why, r.gone().?);
        try testing.expectEqual(Status.aborted, r.done(run).?.status);
    }
}

test "Kernel (#321): messages with a wrong signature dropped and counted, never read; the kernel kept" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    const l = quietLogs();
    defer testing.log_level = l;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    r.f.sign_wrong = true;
    const run = try r.k.execute("print forged", .{});
    try r.pump();
    try testing.expectEqual(0, (try r.outputs(run)).len);
    try testing.expect(r.done(run) == null);
    try testing.expect(r.k.bad_signatures >= 4); // busy, input, stream, reply, idle
    try testing.expectEqual(.idle, r.k.state);
    r.f.sign_wrong = false;
    const ok = try r.k.execute("print real", .{});
    try r.pump();
    try testing.expectEqualStrings("real\n", (try r.outputs(ok))[0].stream.text);
}

test "Kernel (#321): an untrusted folder refused before anything runs; a launch that fails leaves no connection file" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var o = r.opts();
    o.trusted = false;
    try testing.expectError(error.Untrusted, r.k.start(&r.spec, o));
    try testing.expectEqual(0, r.f.launches);
    try testing.expectEqual(.dead, r.k.state);
    r.f.fail = error.NotFound;
    try testing.expectError(error.NotFound, r.k.start(&r.spec, r.opts()));
    try testing.expectEqual(.dead, r.k.state);
    var dir = std.Io.Dir.cwd().openDir(testing.io, r.dir, .{ .iterate = true }) catch return;
    defer dir.close(testing.io);
    var it = dir.iterate();
    try testing.expectEqual(null, try it.next(testing.io));
}

test "Kernel (#321): a kernel that stops answering its heartbeat is gone; one that exits says how, with its last words" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const l = quietLogs();
    defer testing.log_level = l;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.started();
    try r.wait(hb_ms * 3);
    try testing.expectEqual(.idle, r.k.state); // answered
    r.f.no_hb = true;
    for (0..hb_misses - 1) |_| try r.wait(hb_ms);
    try testing.expectEqual(.idle, r.k.state);
    try r.wait(hb_ms);
    try r.wait(hb_ms);
    try testing.expectEqual(.dead, r.k.state);
    try testing.expectEqualStrings("the kernel stopped answering its heartbeat", r.gone().?);

    var s: Rig = undefined;
    try s.init();
    defer s.deinit();
    s.f.child = &.{ "sh", "-c", "echo starting >&2; echo 'No module named ipykernel' >&2; exit 3" };
    try s.k.start(&s.spec, s.opts());
    for (0..200) |_| {
        try s.pump();
        if (s.k.state == .dead) break;
    }
    try testing.expectEqualStrings("the kernel exited (code 3): No module named ipykernel", s.gone().?);
}

test "Kernel (#321): an interrupt by signal is SIGINT to the kernel's process group" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const l = quietLogs();
    defer testing.log_level = l;
    // SIGINT as swala gives it to a kernel (its own handler, reset to
    // the default at exec), not ignored as a shell's background job
    // has it: an ignored one is inherited and `sleep` would live on.
    var old: linux.Sigaction = undefined;
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.INT, &dfl, &old);
    defer _ = linux.sigaction(.INT, &old, null);
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.f.child = &.{ "sleep", "30" };
    try r.started();
    try testing.expectEqual(.signal, r.spec.interrupt);
    try r.k.interrupt();
    for (0..200) |_| {
        try r.pump();
        if (r.k.state == .dead) break;
    }
    // sleep dies of it (a kernel catches it and stops what runs).
    try testing.expectEqualStrings("the kernel was stopped by signal INT", r.gone().?);
    try testing.expectEqual(0, r.f.interrupts);
}

test "Kernel (#681): a signal-mode kernel on Windows is interrupted by the event it inherited (JPY_INTERRUPT_EVENT), as ipykernel" {
    if (!windows) return error.SkipZigTest;
    var sources: @import("zui").Sources = .init(testing.allocator);
    defer sources.deinit();
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var sp: Spawner = .{ .io = testing.io, .sources = &sources };
    var o = r.opts();
    o.launch = sp.launch();
    const tool = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("build_options").fake_tool, r.a());
    r.spec.argv = try r.a().dupe([]const u8, &.{ tool, "interrupt", "{connection_file}" });
    r.spec.interrupt = .signal;
    try r.k.start(&r.spec, o);
    try testing.expect(r.k.interrupt_event != null);
    try r.k.interrupt();
    var clock: i64 = 0;
    var rounds: usize = 0;
    while (r.gone() == null and rounds < 4000) : (rounds += 1) {
        clock += 5;
        _ = sources.tick(clock);
        r.k.exited((try sources.take(r.a())).exits);
        try r.k.poll(r.now, r.a(), &r.heard);
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqualStrings("the kernel exited (code 0): interrupted", r.gone().?);
    // Closed with it; no message sent for it.
    try testing.expectEqual(null, r.k.interrupt_event);
    try testing.expectEqual(0, r.f.sent("interrupt_request"));
}

test "Kernel (#698 review): on Windows a kernel that closes its stderr and runs on isn't taken for gone" {
    if (!windows) return error.SkipZigTest;
    var sources: @import("zui").Sources = .init(testing.allocator);
    defer sources.deinit();
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var sp: Spawner = .{ .io = testing.io, .sources = &sources };
    var o = r.opts();
    o.launch = sp.launch();
    const tool = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("build_options").fake_tool, r.a());
    r.spec.argv = try r.a().dupe([]const u8, &.{ tool, "quiet", "{connection_file}" });
    try r.k.start(&r.spec, o);
    // Until its stderr is seen closed (at most 20 s), then a while more.
    var clock: i64 = 0;
    var after: usize = 0;
    var rounds: usize = 0;
    while (after < 100 and rounds < 4000) : (rounds += 1) {
        clock += 5;
        _ = sources.tick(clock);
        r.k.exited((try sources.take(r.a())).exits);
        try r.k.poll(r.now, r.a(), &r.heard);
        if (r.k.err_done) after += 1;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(r.k.err_done);
    try testing.expectEqual(null, r.gone());
    try testing.expect(r.k.child != null);
}

test "Kernel (#681 review): on Windows a kernel's program is PATH's, never one planted in the folder it runs in" {
    if (!windows) return error.SkipZigTest;
    var sources: @import("zui").Sources = .init(testing.allocator);
    defer sources.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake = try std.Io.Dir.cwd().readFileAlloc(testing.io, @import("build_options").fake_tool, a, .unlimited);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "python.exe", .data = fake });
    const here = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "C:\\nowhere");
    try env.put("SystemRoot", "C:\\Windows");
    var sp: Spawner = .{ .io = testing.io, .sources = &sources };
    const l = sp.launch();
    for ([_][]const u8{ "python", "python.exe", ".\\python.exe", "\\\\host\\share\\python.exe" }) |name| {
        try testing.expectError(error.NotFound, l.call(l.ctx, &.{ name, "hang" }, &env, here));
    }
    // An absolute program that's a link to a share (#698 review): never
    // followed. The share is this machine's own admin share, when it
    // answers and links can be made.
    const share = try std.fmt.allocPrint(a, "\\\\localhost\\{c}$\\{s}\\python.exe", .{ here[0], here[3..] });
    if (std.Io.Dir.cwd().access(testing.io, share, .{})) |_| {
        if (tmp.dir.symLink(testing.io, share, "far.exe", .{})) |_| {
            const far = try std.fmt.allocPrint(a, "{s}\\far.exe", .{here});
            try testing.expectError(error.NotFound, l.call(l.ctx, &.{ far, "hang" }, &env, here));
        } else |_| {}
    } else |_| {}
    try testing.expectEqual(0, sources.procs.items.len);
}

test "Kernel (#321): the descriptors to watch; the runtime folder" {
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var buf: [6]Watch = undefined;
    try testing.expectEqual(0, r.k.fds(&buf).len);
    try r.started();
    try testing.expectEqual(5, r.k.fds(&buf).len);
}

test "Kernel (#681): the runtime folder, on Linux and on Windows" {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, runtimeDirOn(&pbuf, &env, false));
    try testing.expectEqual(null, runtimeDirOn(&pbuf, &env, true));
    try env.put("XDG_RUNTIME_DIR", "relative");
    try env.put("LOCALAPPDATA", "relative");
    try testing.expectEqual(null, runtimeDirOn(&pbuf, &env, false));
    try testing.expectEqual(null, runtimeDirOn(&pbuf, &env, true));
    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try testing.expectEqualStrings("/run/user/1000/swala/kernels", runtimeDirOn(&pbuf, &env, false).?);
    try env.put("LOCALAPPDATA", "C:\\Users\\dev\\AppData\\Local\\");
    try testing.expectEqualStrings("C:\\Users\\dev\\AppData\\Local\\swala\\kernels", runtimeDirOn(&pbuf, &env, true).?);
    // Never a share (its server would be sent the user's credentials).
    for ([_][]const u8{ "\\\\host\\share", "//host/share", "\\\\?\\UNC\\host\\s", "\\Users" }) |bad| {
        try env.put("LOCALAPPDATA", bad);
        try testing.expectEqual(null, runtimeDirOn(&pbuf, &env, true));
    }
}

test "Kernel (#321): Spawner runs the kernel in its environment and folder, its own process group, stderr piped" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("FAKE", "from-env");
    var sp: Spawner = .{ .io = testing.io };
    const l = sp.launch();
    const p = try l.call(l.ctx, &.{ "/bin/sh", "-c", "echo $FAKE >&2; pwd >&2; ps -o pgid= -p $$ >&2" }, &env, "/");
    var status: i32 = 0;
    _ = linux.wait4(p.pid.?, &status, 0, null);
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(p.errors, buf[n..].ptr, buf.len - n);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        n += rc;
    }
    _ = linux.close(p.errors);
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    try testing.expectEqualStrings("from-env", lines.next().?);
    try testing.expectEqualStrings("/", lines.next().?);
    // Its process group is its own (when ps is there to say).
    if (lines.next()) |g| if (std.mem.trim(u8, g, " ").len > 0) try testing.expectEqual(p.pid.?, try std.fmt.parseInt(i32, std.mem.trim(u8, g, " "), 10));
    try testing.expectError(error.NotFound, l.call(l.ctx, &.{"/nonexistent/kernel"}, &env, null));
}
