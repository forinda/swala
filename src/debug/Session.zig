// SPDX-License-Identifier: MIT

//! One debug session (#325, E44 #260), headless: a resolved launch
//! configuration (`launch.zig`) started and driven through the Debug
//! Adapter Protocol's start-up order
//! (https://microsoft.github.io/debug-adapter-protocol/overview#initialization):
//! `initialize`, then `launch` or `attach`; on `initialized`, a
//! `setBreakpoints` per file holding breakpoints (`Breakpoints.arguments`,
//! the answers through `Breakpoints.answer`), then `configurationDone`.
//! While it runs, breakpoints changed are sent again (only the files whose
//! request differs); `terminated` disconnects; the adapter's output and
//! stderr go to Output's "Debug" channel. What happened comes back from
//! `poll` as `Said`s, for the window to say.
//!
//! Stopped (#326), the call stack, scopes and variables are asked and
//! routed back into a `Pause` (`Pause.zig`): each request's answer by its
//! seq (`wants`), dropped when it's an older pause's; `step`, `expand`,
//! `selectFrame`, `setWatches` (evaluated in the frame shown, `context:
//! "watch"`), `restart`. The console is #327's, on the same `evaluate`.
// ponytail: one session at a time, and no child sessions
// (`startDebugging`, js-debug's); several once an adapter needs them.
// ponytail: no `setExceptionBreakpoints` (the adapter's
// `exceptionBreakpointFilters` unused); a filter list in the view when
// asked for.
// ponytail: the `invalidated` event ignored: values read again at the
// next stop; no `setVariable`.
// ponytail: only the stopped thread's frames are asked; another
// thread's when the view can expand one.
// ponytail: each request sent keeps its path and ids in the session's
// arena until it ends; a long session toggling breakpoints grows by that.
// ponytail: watched fds are matched by number, as Servers' are: a number
// reused in the frame it's freed can lose a watch; a shared helper
// unwatching before close if it shows.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const dap = @import("../dap/Client.zig");
const launch = @import("launch.zig");
const Breakpoints = @import("../breakpoints.zig").Breakpoints;
const Sent = @import("../breakpoints.zig").Sent;
const Output = @import("../output.zig").Output;
pub const Pause = @import("Pause.zig");
const log = std.log.scoped(.debug);

const Session = @This();

pub const State = enum {
    /// No session.
    idle,
    /// The adapter started (or being connected to), `initialize` asked.
    starting,
    /// `launch` or `attach` sent; breakpoints when it says `initialized`.
    configuring,
    /// The debuggee runs.
    running,
    /// It stopped (a breakpoint, a step, an exception).
    stopped,
    /// `disconnect` sent.
    ending,
};

/// Output's channel for what the adapter and debuggee write.
pub const channel = "Debug";

/// What happened, in the frame's arena, for the window to say.
pub const Said = union(enum) {
    /// `launch` or `attach` answered: it runs.
    started,
    /// Stopped, and why ("breakpoint", the adapter's description).
    paused: []const u8,
    /// Going on after a pause.
    resumed,
    /// The frame shown and why it stopped: its file to show.
    show: struct { path: []const u8, line: u32, column: u32, reason: []const u8 },
    /// Stopped with no file to show: why, and the frame's name if any.
    no_source: struct { name: []const u8, reason: []const u8 },
    /// A step, pause or restart refused or not answered, in words.
    refused: []const u8,
    /// Over as asked or as the debuggee ended; its exit code if told.
    ended: ?i64,
    /// Over badly, in words.
    failed: []const u8,
    /// A hover's evaluation answered (#327), for the pause and frame it
    /// was asked in: the value, or why not (`ok` false).
    evaluated: struct { token: u64, ok: bool, result: []const u8, type: []const u8 = "", expandable: bool = false },
    /// The adapter asks for its program run in a terminal (#327): to be
    /// answered through `answerRun` with `token`. Its strings are the
    /// frame's: copied by whoever runs it.
    run_in_terminal: struct { token: u64, request: dap.RunRequest },
};

pub const StartError = error{ OutOfMemory, Busy, NotFound, NotThere, Failed, Refused };

gpa: std.mem.Allocator,
client: dap,
/// The session's own: its name, type, arguments, the breakpoints sent.
arena: std.heap.ArenaAllocator,
state: State = .idle,
name: []const u8 = "",
type: []const u8 = "",
request_kind: launch.Request = .launch,
arguments: std.json.Value = .null,
launch_seq: ?u64 = null,
/// `initialized` heard: breakpoints may go.
configured: bool = false,
/// `setBreakpoints` requests waiting for their answers.
sending: std.AutoArrayHashMapUnmanaged(u64, Sent) = .empty,
/// Each file's last request, hashed (one that hasn't changed isn't
/// sent), and its seq: an older one's answer coming late is dropped.
sent: std.StringHashMapUnmanaged(struct { hash: u64, seq: u64 }) = .empty,
/// `Breakpoints.generation` when they were last looked at.
seen_generation: u64 = std.math.maxInt(u64),
stopped: ?struct { reason: []const u8, description: []const u8, thread_id: ?i64 } = null,
exit_code: ?i64 = null,
why_buf: [dap.max_why]u8 = undefined,
why_len: usize = 0,
watched_from: i32 = -1,
watched_to: i32 = -1,
/// The adapter's stderr's fd watched, or -1.
watched_err: i32 = -1,
/// Windows (#679): the connection's event watched, and where (unwatched
/// at `deinit`, before the client closes it); its watch failing said once.
watched_event: ?*anyopaque = null,
event_sources: ?*zui.Sources = null,
event_said: bool = false,
/// Windows: the adapter's stdin watched writable while output waits (a
/// watch made again would put off its retry, as `Servers.watching_in`);
/// by handle, so a restarted adapter's new stdin is watched afresh.
watched_in: ?*anyopaque = null,
/// Its failure said already: its end isn't said again.
failed_said: bool = false,
/// The debuggee stopped, as the adapter tells it; null while it runs.
pause: ?Pause = null,
/// Counts the pauses.
pauses: u64 = 0,
/// Moves on every change to `pause`: the view rebuilds its rows then.
changes: u64 = 0,
/// The thread a pause request goes to.
last_thread: i64 = 1,
/// Requests whose answers fill the pause, by seq.
wants: std.AutoHashMapUnmanaged(u64, Want) = .empty,
/// A step, pause or restart waiting for its answer.
stepping: bool = false,
/// The watch expressions (gpa), at most `max_watches`.
watches: std.ArrayList([]const u8) = .empty,
/// Nodes kept open across steps, by `Pause.path` (gpa).
expanded: std.ArrayList([]const u8) = .empty,
/// Moves when the watch list changes: an older list's answers dropped.
watch_gen: u64 = 0,
/// The Debug Console's transcript (#327; the view's): the debuggee's
/// output and each evaluation, in the order they came.
console: ?*Output = null,
/// The console not written to till the next start: a session stopped
/// for a folder switch has its last words kept from the new folder's.
console_muted: bool = false,
/// Counts evaluations and runs: their tokens.
tokens: u64 = 0,
/// The last `max_results` evaluations (gpa), for agents.
evaluations: std.ArrayList(Evaluation) = .empty,
/// A `runInTerminal` waiting for the terminal (one at a time).
run_waiting: ?struct { token: u64, seq: i64, since: ?i64 = null } = null,

pub const max_watches = 64;
pub const max_watch = 1024;
pub const max_expanded = 64;
/// An expression typed in the console (#327), a hover's, a result kept.
pub const max_expression = 4096;
pub const max_hover_expression = 256;
pub const max_result = 64 << 10;
/// Evaluations kept for agents (`json`'s `evaluations`).
pub const max_results = 32;
/// The terminal's time to start a `runInTerminal`'s program.
pub const run_ms = dap.request_ms;
/// The Debug Console's channel in its `Output`.
pub const console_channel = "Debug Console";

/// Where an evaluation runs: the console's, or the pointer's.
pub const Context = enum { repl, hover };

/// One evaluation, as agents read it.
pub const Evaluation = struct {
    token: u64,
    expression: []const u8,
    /// Null while it waits.
    result: ?[]const u8 = null,
    why: ?[]const u8 = null,
    type: []const u8 = "",
    expandable: bool = false,

    fn deinit(e: *Evaluation, gpa: std.mem.Allocator) void {
        gpa.free(e.expression);
        if (e.result) |x| gpa.free(x);
        if (e.why) |x| gpa.free(x);
        gpa.free(e.type);
    }
};

pub const Step = enum {
    @"continue",
    next,
    stepIn,
    stepOut,
    pause,
};

const Want = struct {
    serial: u64,
    /// The pause's `epoch` and the `watch_gen` when asked.
    epoch: u64 = 0,
    watch_gen: u64 = 0,
    what: union(enum) { threads, stack, scopes, variables: u32, evaluate: u32, step: Step, restart, repl: u64, hover: u64 },
};

pub fn init(gpa: std.mem.Allocator) Session {
    return .{ .gpa = gpa, .client = .init(gpa), .arena = .init(gpa) };
}

/// Ends it at once and frees everything: `disconnect` (the debuggee
/// ended too) written if it can be without waiting, then the adapter
/// killed.
// ponytail: an adapter that hasn't read the disconnect before it's killed
// may leave its debuggee running; waiting `disconnect_ms` at quit, or
// its process group killed, if that happens.
pub fn deinit(s: *Session) void {
    if (s.state != .idle) {
        s.client.disconnect(true) catch {};
        s.client.writable();
    }
    if (builtin.os.tag == .windows) if (s.watched_event) |e| if (s.event_sources) |src| src.unwatchFd(e);
    s.client.deinit();
    s.dropPause();
    s.wants.deinit(s.gpa);
    for (s.watches.items) |w| s.gpa.free(w);
    s.watches.deinit(s.gpa);
    s.clearExpanded();
    s.expanded.deinit(s.gpa);
    for (s.evaluations.items) |*e| e.deinit(s.gpa);
    s.evaluations.deinit(s.gpa);
    s.sending.deinit(s.gpa);
    s.sent.deinit(s.gpa);
    s.arena.deinit();
    s.* = undefined;
}

/// Why the last session ended badly ("" otherwise).
pub fn why(s: *const Session) []const u8 {
    return s.why_buf[0..s.why_len];
}

/// Starts `r` as `name`: its adapter `argv` through `launcher`, or a
/// connection to the one listening on its loopback port. `Busy` while a
/// session is on.
pub fn start(s: *Session, launcher: dap.Launch, argv: []const []const u8, r: launch.Resolved, name: []const u8, type_: []const u8) StartError!void {
    if (s.state != .idle) return error.Busy;
    s.reset();
    const a = s.arena.allocator();
    s.name = try a.dupe(u8, name);
    s.type = try a.dupe(u8, type_);
    s.request_kind = r.request;
    // The caller's arena may go before `launch` is sent: a copy.
    const text = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(r.arguments, .{})});
    s.arguments = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.OutOfMemory;
    if (r.port) |port| {
        s.client.connect(.{ .ip4 = .loopback(port) }, s.type) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Refused => error.Refused,
            error.Failed => error.Failed,
        };
    } else {
        s.client.start(launcher, argv, s.type) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotFound => error.NotFound,
            error.NotThere => error.NotThere,
            error.Failed => error.Failed,
        };
    }
    s.state = .starting;
}

/// The evaluations kept dropped (a folder switch: they're its).
pub fn forgetEvaluations(s: *Session) void {
    for (s.evaluations.items) |*e| e.deinit(s.gpa);
    s.evaluations.clearRetainingCapacity();
}

fn reset(s: *Session) void {
    // A session's evaluations its own: none of the last one's kept.
    s.forgetEvaluations();
    s.sending.clearRetainingCapacity();
    s.sent.clearRetainingCapacity();
    _ = s.arena.reset(.retain_capacity);
    s.launch_seq = null;
    s.configured = false;
    s.seen_generation = std.math.maxInt(u64);
    s.stopped = null;
    s.console_muted = false;
    s.exit_code = null;
    s.why_len = 0;
    s.failed_said = false;
    s.dropPause();
    s.wants.clearRetainingCapacity();
    s.stepping = false;
    s.run_waiting = null;
}

fn dropPause(s: *Session) void {
    if (s.pause) |*p| p.deinit();
    s.pause = null;
    s.changes +%= 1;
}

fn clearExpanded(s: *Session) void {
    for (s.expanded.items) |e| s.gpa.free(e);
    s.expanded.clearRetainingCapacity();
}

/// The pause, while stopped.
pub fn paused(s: *Session) ?*Pause {
    return if (s.pause) |*p| p else null;
}

fn ask(s: *Session, command: []const u8, args: anytype, what: @FieldType(Want, "what")) error{ OutOfMemory, TooMany }!void {
    const serial = if (s.pause) |p| p.serial else 0;
    const epoch = if (s.pause) |p| p.epoch else 0;
    try s.wants.ensureUnusedCapacity(s.gpa, 1);
    const seq = s.client.request(command, args, dap.request_ms) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooMany, error.NotReady => error.TooMany,
    };
    s.wants.putAssumeCapacity(seq, .{ .serial = serial, .epoch = epoch, .watch_gen = s.watch_gen, .what = what });
}

/// Like `ask`, a refusal marking what waits for it failed.
fn tryAsk(s: *Session, command: []const u8, args: anytype, what: @FieldType(Want, "what"), load: anytype) error{OutOfMemory}!void {
    s.ask(command, args, what) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany => {
            load.* = .{ .failed = "too many requests waiting" };
            return;
        },
    };
    load.* = .loading;
}

pub const StepError = error{ OutOfMemory, NotStopped, NotRunning, Busy, TooMany };

/// Continue, step (over, into, out) the stopped thread, or pause the
/// running one. One at a time (`Busy`); the pause is dropped once the
/// adapter says yes.
pub fn step(s: *Session, kind: Step) StepError!void {
    if (s.stepping) return error.Busy;
    const thread = switch (kind) {
        .pause => if (s.state == .running) s.last_thread else return error.NotRunning,
        else => if (s.state == .stopped) (if (s.pause) |p| p.thread_id else s.last_thread) else return error.NotStopped,
    };
    try s.ask(@tagName(kind), .{ .threadId = thread }, .{ .step = kind });
    s.stepping = true;
}

/// `restart`, the adapter's own; `Unsupported` without it.
pub fn restart(s: *Session) error{ OutOfMemory, Unsupported, NotRunning, Busy, TooMany }!void {
    if (!s.client.caps.restart) return error.Unsupported;
    if (s.state != .running and s.state != .stopped) return error.NotRunning;
    if (s.stepping) return error.Busy;
    try s.ask("restart", .{ .arguments = s.arguments }, .restart);
    s.stepping = true;
}

/// Shows frame `index` of the stopped thread: its scopes and the
/// watches asked again there.
pub fn selectFrame(s: *Session, index: usize) error{ OutOfMemory, NotStopped, OutOfRange, TooMuch }!void {
    const p = s.paused() orelse return error.NotStopped;
    // ponytail: the pause's one arena keeps every frame's text; refused
    // past max_bytes, an arena per frame if that's ever hit in earnest.
    if (p.arena.queryCapacity() > Pause.max_bytes) return error.TooMuch;
    const fs = switch (p.frames) {
        .loaded => |l| l,
        else => return error.OutOfRange,
    };
    if (index >= fs.len) return error.OutOfRange;
    p.frame = index;
    try s.askFrame();
}

/// Scopes and watches for the frame shown, its nodes made afresh.
fn askFrame(s: *Session) error{OutOfMemory}!void {
    const p = s.paused() orelse return;
    p.nodes.clearRetainingCapacity();
    p.epoch +%= 1;
    p.scopes = .not_asked;
    s.changes +%= 1;
    const f = p.shown() orelse return;
    try s.tryAsk("scopes", .{ .frameId = f.id }, .scopes, &p.scopes);
    try s.evaluateWatches();
}

fn evaluateWatches(s: *Session) error{OutOfMemory}!void {
    const p = s.paused() orelse return;
    p.watches = try p.allocator().alloc(Pause.Load(u32), s.watches.items.len);
    @memset(p.watches, .not_asked);
    const f = p.shown() orelse return;
    for (s.watches.items, 0..) |e, i|
        try s.tryAsk("evaluate", .{ .expression = e, .frameId = f.id, .context = "watch" }, .{ .evaluate = @intCast(i) }, &p.watches[i]);
}

/// Opens (or closes) node `node`: its children asked the first time.
/// Kept open across steps by its path.
pub fn expand(s: *Session, node: u32, open: bool) error{ OutOfMemory, NotStopped, OutOfRange }!void {
    const p = s.paused() orelse return error.NotStopped;
    if (node >= p.nodes.items.len) return error.OutOfRange;
    const n = &p.nodes.items[node];
    if (!n.expandable()) return error.OutOfRange;
    n.expanded = open;
    s.changes +%= 1;
    var scratch: std.heap.ArenaAllocator = .init(s.gpa);
    defer scratch.deinit();
    const at = try p.path(scratch.allocator(), node);
    const known = for (s.expanded.items, 0..) |e, i| {
        if (std.mem.eql(u8, e, at)) break i;
    } else null;
    if (open) {
        if (known == null) {
            // Full: the oldest forgotten.
            if (s.expanded.items.len >= max_expanded) s.gpa.free(s.expanded.orderedRemove(0));
            const owned = try s.gpa.dupe(u8, at);
            s.expanded.append(s.gpa, owned) catch |e| {
                s.gpa.free(owned);
                return e;
            };
        }
        if (n.children == .not_asked or n.children == .failed) try s.tryAsk("variables", .{ .variablesReference = n.ref }, .{ .variables = node }, &p.nodes.items[node].children);
    } else if (known) |i| s.gpa.free(s.expanded.orderedRemove(i));
}

/// The watch expressions, copied, each cut to `max_watch`; evaluated
/// now when stopped, else at the next stop.
pub fn setWatches(s: *Session, expressions: []const []const u8) error{OutOfMemory}!void {
    const wanted = expressions[0..@min(expressions.len, max_watches)];
    var next: std.ArrayList([]const u8) = .empty;
    {
        // Until it's `s.watches`: then the list is the session's, kept
        // whole whatever evaluating it does.
        errdefer {
            for (next.items) |w| s.gpa.free(w);
            next.deinit(s.gpa);
        }
        try next.ensureTotalCapacityPrecise(s.gpa, wanted.len);
        for (wanted) |e| {
            // Cut on a character's start.
            var cut = @min(e.len, max_watch);
            while (cut < e.len and cut > 0 and e[cut] & 0xC0 == 0x80) cut -= 1;
            next.appendAssumeCapacity(try s.gpa.dupe(u8, e[0..cut]));
        }
    }
    for (s.watches.items) |w| s.gpa.free(w);
    s.watches.deinit(s.gpa);
    s.watches = next;
    s.watch_gen +%= 1;
    s.changes +%= 1;
    // The nodes of old watches stay unreached until the next frame.
    if (s.pause != null) try s.evaluateWatches();
}

fn getStr(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn refOf(v: std.json.Value) i64 {
    if (v != .object) return 0;
    const x = v.object.get("variablesReference") orelse return 0;
    return if (x == .integer and x.integer > 0 and x.integer < (1 << 31)) x.integer else 0;
}

fn cleanTo(arena: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}![]const u8 {
    return @import("../decorations.zig").clean(arena, text, max);
}

pub const EvaluateError = error{ OutOfMemory, NotRunning, TooLong, TooMany, Unsupported };

/// Evaluates `expression` in the frame shown (none while running):
/// `.repl` echoed into the console and answered there (and kept for
/// agents); `.hover` answered as `Said.evaluated`, for that pause and
/// frame only, and only when the adapter does hovers. The token.
pub fn evaluate(s: *Session, expression: []const u8, context: Context) EvaluateError!u64 {
    if (s.state != .running and s.state != .stopped) return error.NotRunning;
    const max: usize = if (context == .hover) max_hover_expression else max_expression;
    if (expression.len == 0 or expression.len > max) return error.TooLong;
    if (context == .hover and !s.client.caps.evaluate_for_hovers) return error.Unsupported;
    const token = s.tokens + 1;
    const frame_id: ?i64 = if (s.paused()) |p| (if (p.shown()) |f| f.id else null) else null;
    const what: @FieldType(Want, "what") = if (context == .hover) .{ .hover = token } else .{ .repl = token };
    if (context == .repl) {
        // Room first: nothing asked if it can't be kept.
        try s.evaluations.ensureUnusedCapacity(s.gpa, 1);
        const owned = try s.gpa.dupe(u8, expression);
        errdefer s.gpa.free(owned);
        const t = try s.gpa.dupe(u8, "");
        errdefer s.gpa.free(t);
        s.ask("evaluate", .{ .expression = expression, .frameId = frame_id, .context = @tagName(context) }, what) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooMany => error.TooMany,
        };
        if (s.evaluations.items.len >= max_results) {
            var old = s.evaluations.orderedRemove(0);
            old.deinit(s.gpa);
        }
        s.evaluations.appendAssumeCapacity(.{ .token = token, .expression = owned, .type = t });
        if (s.console) |c| {
            const shown = if (std.mem.indexOfScalar(u8, expression, '\n') == null) expression else "(several lines)";
            c.append(console_channel, "> ");
            c.append(console_channel, shown);
            c.append(console_channel, "\n");
        }
    } else s.ask("evaluate", .{ .expression = expression, .frameId = frame_id, .context = @tagName(context) }, what) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooMany => error.TooMany,
    };
    s.tokens = token;
    return token;
}

fn answeredRepl(s: *Session, arena: std.mem.Allocator, token: u64, ok: bool, message: []const u8, body: ?std.json.Value) error{OutOfMemory}!void {
    const result = if (body) |b| getStr(b, "result") else null;
    const shown = if (ok and result != null)
        try cleanTo(arena, result.?, max_result)
    else
        try std.fmt.allocPrint(arena, "Error: {s}", .{if (message.len > 0) try cleanTo(arena, message, max_result) else "no value"});
    if (s.console) |c| {
        c.append(console_channel, shown);
        c.append(console_channel, "\n");
    }
    for (s.evaluations.items) |*e| if (e.token == token) {
        if (ok and result != null) {
            e.result = try s.gpa.dupe(u8, shown);
            const t = try s.gpa.dupe(u8, try cleanTo(arena, getStr(body.?, "type") orelse "", Pause.max_type));
            s.gpa.free(e.type);
            e.type = t;
            e.expandable = refOf(body.?) != 0;
        } else e.why = try s.gpa.dupe(u8, shown["Error: ".len..]);
        break;
    };
}

/// The terminal's answer to `Said.run_in_terminal`'s `token`: the
/// process started, or why not. A token not waited for is dropped.
pub fn answerRun(s: *Session, token: u64, result: union(enum) { pid: i64, failed: []const u8 }) error{OutOfMemory}!void {
    const w = s.run_waiting orelse return;
    if (w.token != token) return;
    s.run_waiting = null;
    switch (result) {
        .pid => |pid| try s.client.answer(w.seq, "runInTerminal", true, "", .{ .processId = pid }),
        .failed => |why_| try s.client.answer(w.seq, "runInTerminal", false, why_, null),
    }
    s.client.writable();
}

/// What came back for `w`.
fn answered(s: *Session, arena: std.mem.Allocator, w: Want, ok: bool, message: []const u8, body: ?std.json.Value, said: *std.ArrayList(Said)) error{OutOfMemory}!void {
    switch (w.what) {
        .repl => |token| return s.answeredRepl(arena, token, ok, message, body),
        .hover => |token| {
            // For the pause and frame it was asked in only.
            const p = s.paused() orelse return;
            if (p.serial != w.serial or p.epoch != w.epoch) return;
            const why_ = if (message.len > 0) try clean(arena, message) else "no value";
            const result = if (body) |b| getStr(b, "result") else null;
            if (!ok or result == null) return said.append(arena, .{ .evaluated = .{ .token = token, .ok = false, .result = why_ } });
            return said.append(arena, .{ .evaluated = .{
                .token = token,
                .ok = true,
                .result = try cleanTo(arena, result.?, Pause.max_value),
                .type = try cleanTo(arena, getStr(body.?, "type") orelse "", Pause.max_type),
                .expandable = refOf(body.?) != 0,
            } });
        },
        .step => |k| {
            s.stepping = false;
            if (!ok) return said.append(arena, .{ .refused = try std.fmt.allocPrint(arena, "Couldn't {s}: {s}", .{ verb(k), if (message.len > 0) try clean(arena, message) else "the debugger refused it" }) });
            // A stop come before this answer is a new pause: kept.
            if (k != .pause and s.state == .stopped and (s.pause == null or s.pause.?.serial == w.serial)) {
                s.state = .running;
                s.stopped = null;
                s.dropPause();
                try said.append(arena, .resumed);
            }
            return;
        },
        .restart => {
            s.stepping = false;
            if (!ok) return said.append(arena, .{ .refused = try std.fmt.allocPrint(arena, "Couldn't restart: {s}", .{if (message.len > 0) try clean(arena, message) else "the debugger refused it"}) });
            // A stop come before this answer is the restarted debuggee's:
            // kept.
            if (s.pause != null and s.pause.?.serial != w.serial) return;
            if (s.state == .stopped) s.state = .running;
            s.stopped = null;
            s.dropPause();
            return said.append(arena, .resumed);
        },
        else => {},
    }
    const p = s.paused() orelse return;
    if (p.serial != w.serial) return;
    // Nodes of a frame shown before, or watches of a list since changed.
    switch (w.what) {
        .scopes, .variables => if (w.epoch != p.epoch) return,
        .evaluate => if (w.epoch != p.epoch or w.watch_gen != s.watch_gen) return,
        else => {},
    }
    s.changes +%= 1;
    const why_ = if (ok) "" else if (message.len > 0) try clean(p.allocator(), message) else "the debugger refused it";
    switch (w.what) {
        .threads => if (ok) try p.takeThreads(body) else {
            p.threads = .{ .failed = why_ };
        },
        .stack => {
            if (ok) try p.takeFrames(body) else p.frames = .{ .failed = why_ };
            if (p.shown()) |f| {
                if (f.hasSource())
                    try said.append(arena, .{ .show = .{ .path = try arena.dupe(u8, f.path), .line = f.line, .column = f.column, .reason = try arena.dupe(u8, p.reason) } })
                else
                    try said.append(arena, .{ .no_source = .{ .name = try arena.dupe(u8, f.name), .reason = try arena.dupe(u8, p.reason) } });
                try s.askFrame();
            } else try said.append(arena, .{ .no_source = .{ .name = "", .reason = try arena.dupe(u8, p.reason) } });
        },
        .scopes => {
            if (!ok) {
                p.scopes = .{ .failed = why_ };
                return;
            }
            try p.takeScopes(body);
            const r = switch (p.scopes) {
                .loaded => |x| x,
                else => return,
            };
            // The first that isn't expensive opened, and any kept open.
            var opened = false;
            for (r.first..r.first + r.count) |i| {
                const n = p.nodes.items[i];
                if (!n.expandable()) continue;
                const first = !opened and !n.expensive;
                if (first) opened = true;
                if (first or try s.keptOpen(@intCast(i))) s.expand(@intCast(i), true) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        },
        .variables => |node| {
            if (node >= p.nodes.items.len) return;
            if (!ok) {
                p.nodes.items[node].children = .{ .failed = why_ };
                return;
            }
            try p.takeVariables(node, body);
            const r = switch (p.nodes.items[node].children) {
                .loaded => |x| x,
                else => return,
            };
            for (r.first..r.first + r.count) |i| {
                if (!p.nodes.items[i].expandable() or !try s.keptOpen(@intCast(i))) continue;
                s.expand(@intCast(i), true) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        },
        .evaluate => |i| if (i < s.watches.items.len) try p.takeEvaluate(i, s.watches.items[i], ok, message, body),
        .step, .restart, .repl, .hover => unreachable,
    }
}

fn keptOpen(s: *Session, node: u32) error{OutOfMemory}!bool {
    if (s.expanded.items.len == 0) return false;
    const p = s.paused() orelse return false;
    var scratch: std.heap.ArenaAllocator = .init(s.gpa);
    defer scratch.deinit();
    const at = try p.path(scratch.allocator(), node);
    for (s.expanded.items) |e| if (std.mem.eql(u8, e, at)) return true;
    return false;
}

fn verb(k: Step) []const u8 {
    return switch (k) {
        .@"continue" => "continue",
        .next => "step over",
        .stepIn => "step into",
        .stepOut => "step out",
        .pause => "pause",
    };
}

/// Ends the session: `disconnect`, the debuggee ended too when
/// `terminate` (and the adapter can).
pub fn stop(s: *Session, terminate: bool) error{OutOfMemory}!void {
    if (s.state == .idle) return;
    try s.client.disconnect(terminate);
    if (s.state != .idle) s.state = .ending;
}

/// Each frame, with the time: what the adapter said handled, breakpoints
/// changed sent, what happened returned (in `arena`).
pub fn poll(s: *Session, arena: std.mem.Allocator, now_ms: i64, bs: *Breakpoints, out: ?*Output, modified: ?Modified) error{OutOfMemory}![]const Said {
    if (s.state == .idle) return &.{};
    var said: std.ArrayList(Said) = .empty;
    var heard: std.ArrayList(dap.Heard) = .empty;
    try s.client.readable(arena, &heard);
    s.client.writable();
    try s.client.tick(now_ms, &heard, arena);
    // A program the terminal didn't start in time: refused.
    if (s.run_waiting) |*w| {
        const since = w.since orelse now_ms;
        w.since = since;
        if (now_ms - since >= run_ms) {
            const seq = w.seq;
            s.run_waiting = null;
            try s.client.answer(seq, "runInTerminal", false, "the terminal didn't start it in time", null);
        }
    }
    s.client.readErrors();
    if (s.client.errors.items.len > 0) {
        if (out) |o| o.append(channel, s.client.errors.items);
        s.client.errors.clearRetainingCapacity();
    }
    // Each handled even when one before ran out of memory: an end that
    // follows must still end the session.
    var failed: ?error{OutOfMemory} = null;
    for (heard.items) |h| s.handle(arena, h, bs, out, &said, modified) catch |e| {
        failed = e;
        switch (h) {
            .ended, .gone => s.finish(bs),
            else => {},
        }
    };
    if (failed) |e| return e;
    if (s.configured and (s.state == .running or s.state == .stopped or s.state == .configuring) and bs.generation != s.seen_generation)
        try s.sync(bs, false, modified);
    s.client.writable();
    return said.items;
}

fn handle(s: *Session, arena: std.mem.Allocator, h: dap.Heard, bs: *Breakpoints, out: ?*Output, said: *std.ArrayList(Said), modified: ?Modified) error{OutOfMemory}!void {
    // Stopped by the person: what comes late doesn't bring it back (a
    // stop, a frame to show) nor starts a program; only the end, output
    // and the adapter's answers to its own requests.
    if (s.state == .ending) switch (h) {
        .stopped, .event => return,
        .run_in_terminal => |req| return s.client.answer(req.seq, "runInTerminal", false, "the session is ending", null),
        .response => |r| if (s.wants.fetchRemove(r.seq)) |_| return,
        else => {},
    };
    switch (h) {
        .capabilities => {
            const seq = switch (s.request_kind) {
                .launch => s.client.launch(s.arguments),
                .attach => s.client.attach(s.arguments),
            } catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooMany, error.NotReady => return s.fail(said, arena, "the adapter took no launch request"),
            };
            s.launch_seq = seq;
            s.state = .configuring;
        },
        .initialized => {
            s.configured = true;
            try s.sync(bs, true, modified);
            _ = s.client.configurationDone() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooMany, error.NotReady => {},
            };
        },
        .response => |r| {
            if (s.launch_seq == r.seq) {
                s.launch_seq = null;
                if (!r.success) {
                    const msg = if (r.message.len > 0) try clean(arena, r.message) else "the adapter refused it";
                    try s.fail(said, arena, try std.fmt.allocPrint(arena, "Couldn't {t}: {s}", .{ s.request_kind, msg }));
                    return;
                }
                if (s.state == .configuring) s.state = .running;
                try said.append(arena, .started);
            } else if (s.wants.fetchRemove(r.seq)) |kv| {
                try s.answered(arena, kv.value, r.success, r.message, r.body, said);
            } else if (s.sending.fetchSwapRemove(r.seq)) |kv| {
                // A newer request for the file went since: its answer counts.
                if (s.sent.get(kv.value.path)) |last| if (last.seq != r.seq) return;
                if (!r.success) {
                    _ = s.sent.remove(kv.value.path);
                    s.seen_generation = std.math.maxInt(u64);
                }
                try bs.answer(kv.value, r.success, r.body);
            }
        },
        .timed_out => |t| {
            if (s.launch_seq == t.seq) return s.fail(said, arena, try std.fmt.allocPrint(arena, "The adapter didn't answer {t} in time", .{s.request_kind}));
            if (s.wants.fetchRemove(t.seq)) |kv| return s.answered(arena, kv.value, false, "it didn't answer in time", null, said);
            // Not known to have arrived: sent again at the next look.
            if (s.sending.fetchSwapRemove(t.seq)) |kv| _ = s.sent.remove(kv.value.path);
            s.seen_generation = std.math.maxInt(u64);
        },
        .stopped => |st| {
            s.state = .stopped;
            s.stepping = false;
            const a = s.arena.allocator();
            s.stopped = .{ .reason = try a.dupe(u8, st.reason), .description = try a.dupe(u8, st.description), .thread_id = st.thread_id };
            // The adapter's words, one plain line, to be said.
            const reason = try clean(arena, if (st.description.len > 0) st.description else st.reason);
            try said.append(arena, .{ .paused = reason });
            s.dropPause();
            if (st.thread_id) |t| s.last_thread = t;
            s.pauses += 1;
            s.pause = try Pause.init(s.gpa, s.pauses, s.last_thread, reason);
            const p = &s.pause.?;
            try s.tryAsk("threads", .{}, .threads, &p.threads);
            try s.tryAsk("stackTrace", .{ .threadId = s.last_thread, .levels = Pause.max_frames }, .stack, &p.frames);
        },
        .event => |e| if (std.mem.eql(u8, e.name, "continued") and s.state == .stopped) {
            s.state = .running;
            s.stopped = null;
            s.dropPause();
            try said.append(arena, .resumed);
        },
        .output => |o| if (!std.mem.eql(u8, o.category, "telemetry")) {
            if (out) |x| x.append(channel, o.text);
            if (!s.console_muted) if (s.console) |c| c.append(console_channel, o.text);
        },
        .run_in_terminal => |req| {
            if (s.run_waiting != null) return s.client.answer(req.seq, "runInTerminal", false, "a program is already being started", null);
            const token = s.tokens + 1;
            s.tokens = token;
            s.run_waiting = .{ .token = token, .seq = req.seq };
            try said.append(arena, .{ .run_in_terminal = .{ .token = token, .request = req } });
        },
        .exited => |e| s.exit_code = e.code,
        .terminated => {
            // Its program asked for isn't wanted any more (#327 review).
            s.run_waiting = null;
            try s.client.disconnect(false);
        },
        .ended => {
            s.finish(bs);
            if (!s.failed_said) try said.append(arena, .{ .ended = s.exit_code });
        },
        .gone => |w| {
            s.finish(bs);
            if (s.failed_said) return;
            s.setWhy(w);
            try said.append(arena, .{ .failed = try arena.dupe(u8, w) });
        },
    }
}

/// Over badly before it ran: said, the adapter told to go.
fn fail(s: *Session, said: *std.ArrayList(Said), arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
    s.setWhy(text);
    try said.append(arena, .{ .failed = text });
    try s.client.disconnect(true);
    // Said once: its end isn't said again.
    s.state = .ending;
    s.launch_seq = null;
    s.configured = false;
    s.failed_said = true;
}

fn clean(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return @import("../decorations.zig").clean(arena, text, dap.max_why);
}

fn setWhy(s: *Session, text: []const u8) void {
    var n = @min(text.len, s.why_buf.len);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(s.why_buf[0..n], text[0..n]);
    s.why_len = n;
}

fn finish(s: *Session, bs: *Breakpoints) void {
    bs.forgetSession();
    // Unanswered, said so: agents don't wait on them.
    for (s.evaluations.items) |*e| if (e.result == null and e.why == null) {
        e.why = s.gpa.dupe(u8, "the session ended") catch null;
    };
    s.run_waiting = null;
    s.stopped = null;
    s.dropPause();
    s.wants.clearRetainingCapacity();
    s.stepping = false;
    s.state = .idle;
    s.configured = false;
}

/// Each file's breakpoints sent whose request differs from the last
/// (`all`: every file holding any); a file emptied since is sent empty.
/// `modified` says whether a file has unsaved edits (`sourceModified`).
fn sync(s: *Session, bs: *Breakpoints, all: bool, modified: ?Modified) error{OutOfMemory}!void {
    const a = s.arena.allocator();
    // Made here, kept in the session's arena only when it goes.
    var scratch: std.heap.ArenaAllocator = .init(s.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const caps = s.client.caps;
    var list: std.ArrayList([]const u8) = .empty;
    const holding = try sa.alloc([]const u8, bs.files.items.len);
    try list.appendSlice(sa, bs.paths(holding));
    var it = s.sent.keyIterator();
    while (it.next()) |k| {
        for (list.items) |p| {
            if (std.mem.eql(u8, p, k.*)) break;
        } else try list.append(sa, k.*);
    }
    for (list.items) |path| {
        const changed = if (modified) |m| m.call(m.ctx, path) else false;
        const made = try bs.arguments(sa, path, caps, changed);
        const text = try std.fmt.allocPrint(sa, "{f}", .{std.json.fmt(made.args, .{ .emit_null_optional_fields = false })});
        const hash = std.hash.Wyhash.hash(0, text);
        if (!all) if (s.sent.get(path)) |h| if (h.hash == hash) continue;
        const seq = s.client.request("setBreakpoints", made.args, dap.request_ms) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not sent: tried again at the next look.
            error.TooMany, error.NotReady => {
                s.seen_generation = std.math.maxInt(u64);
                return;
            },
        };
        const sent: Sent = .{ .path = try a.dupe(u8, made.sent.path), .ids = try a.dupe(u32, made.sent.ids), .generation = made.sent.generation };
        const got = try s.sent.getOrPut(s.gpa, sent.path);
        if (!got.found_existing) got.key_ptr.* = sent.path;
        got.value_ptr.* = .{ .hash = hash, .seq = seq };
        try s.sending.put(s.gpa, seq, sent);
    }
    s.seen_generation = bs.generation;
}

/// Whether the file at a path has unsaved edits.
pub const Modified = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, path: []const u8) bool,
};

/// The adapter's ends watched, so what it says wakes the window.
pub fn watchIn(s: *Session, sources: *zui.Sources) void {
    // Windows (#679): zui reads a child adapter's stdout and stderr and
    // wakes the window itself (z-ui#1064); its stdin is watched while
    // output waits, and a connection's event once.
    if (comptime builtin.os.tag == .windows) return s.watchWindows(sources);
    const live = s.state != .idle and s.client.state != .dead;
    const from = if (live) s.client.from.fdOf() else -1;
    const to = if (live and s.client.wantsWrite()) s.client.to.fdOf() else -1;
    if (s.watched_from != from) {
        if (s.watched_from >= 0) sources.unwatchFd(s.watched_from);
        s.watched_from = -1;
        if (from >= 0) if (sources.watchFd(from, .{ .readable = true })) |_| {
            s.watched_from = from;
        } else |e| log.warn("the adapter's output isn't watched: {t}", .{e});
    }
    // Its stderr wakes the window too, for Output's Debug channel.
    const err = if (live) s.client.err.fdOf() else -1;
    if (s.watched_err != err) {
        if (s.watched_err >= 0) sources.unwatchFd(s.watched_err);
        s.watched_err = -1;
        if (err >= 0) if (sources.watchFd(err, .{ .readable = true })) |_| {
            s.watched_err = err;
        } else |e| log.warn("the adapter's errors aren't watched: {t}", .{e});
    }
    if (s.watched_to != to) {
        if (s.watched_to >= 0 and s.watched_to != s.watched_from) sources.unwatchFd(s.watched_to);
        s.watched_to = -1;
        if (to >= 0 and to != from) if (sources.watchFd(to, .{ .writable = true })) |_| {
            s.watched_to = to;
        } else |e| log.warn("the adapter's input isn't watched: {t}", .{e});
    }
}

fn watchWindows(s: *Session, sources: *zui.Sources) void {
    // The session over: its event (reset, never firing) let go of, so it
    // holds none of zui's watches; watched again at the next connect.
    if (s.client.state == .dead) if (s.watched_event) |e| {
        sources.unwatchFd(e);
        s.watched_event = null;
    };
    if (s.client.state != .dead) if (s.client.sock_event) |e| if (s.watched_event == null) {
        // Tried each frame until it holds (zui's watches full now may not
        // be later).
        if (sources.watchFd(e, .{ .readable = true })) |_| {
            s.watched_event = e;
            s.event_sources = sources;
        } else |err| {
            if (!s.event_said) log.warn("the adapter's connection isn't watched: {t}", .{err});
            s.event_said = true;
        }
    };
    // The stdin watch goes with its child (`Sources.kill`): another
    // child's stdin (a restart) isn't watched yet.
    const c = s.client.child orelse {
        s.watched_in = null;
        return;
    };
    const stdin = (sources.pipes(c.process) orelse return).stdin orelse return;
    if (s.watched_in != null and s.watched_in != stdin) s.watched_in = null;
    const wants = s.state != .idle and s.client.wantsWrite();
    if (wants and s.watched_in == null) {
        if (sources.watchFd(stdin, .{ .writable = true })) |_| {
            s.watched_in = stdin;
        } else |err| log.warn("the adapter's input isn't watched: {t}", .{err});
    } else if (!wants and s.watched_in != null) {
        sources.unwatchFd(stdin);
        s.watched_in = null;
    }
}

/// The session as agents read it (`debug_session`).
pub fn json(s: *const Session, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const Stop = struct { reason: []const u8, description: []const u8, thread_id: ?i64 };
    const stop_: ?Stop = if (s.stopped) |st| .{ .reason = st.reason, .description = st.description, .thread_id = st.thread_id } else null;
    const Var = struct { node: u32, name: []const u8, value: []const u8, type: []const u8, expandable: bool, expanded: bool, children: ?[]const u32 };
    const Watch = struct { expression: []const u8, node: ?u32 = null, why: ?[]const u8 = null };
    const Out = struct {
        serial: u64,
        thread_id: i64,
        reason: []const u8,
        threads: []const Pause.Thread,
        frames: []const Pause.Frame,
        frame: ?usize,
        scopes: []const u32,
        variables: []const Var,
        watches: []const Watch,
    };
    var pause_: ?Out = null;
    if (s.pause) |*p| {
        const vars = try arena.alloc(Var, p.nodes.items.len);
        for (p.nodes.items, vars, 0..) |n, *o, i| {
            var kids: ?[]const u32 = null;
            if (n.children == .loaded) {
                const r = n.children.loaded;
                const k = try arena.alloc(u32, r.count);
                for (k, 0..) |*x, j| x.* = r.first + @as(u32, @intCast(j));
                kids = k;
            }
            o.* = .{ .node = @intCast(i), .name = n.name, .value = n.value, .type = n.type, .expandable = n.expandable(), .expanded = n.expanded, .children = kids };
        }
        var scopes: []u32 = &.{};
        if (p.scopes == .loaded) {
            scopes = try arena.alloc(u32, p.scopes.loaded.count);
            for (scopes, 0..) |*x, j| x.* = p.scopes.loaded.first + @as(u32, @intCast(j));
        }
        const ws = try arena.alloc(Watch, s.watches.items.len);
        for (ws, s.watches.items, 0..) |*o, e, i| {
            o.* = .{ .expression = e };
            if (i < p.watches.len) switch (p.watches[i]) {
                .loaded => |n| o.node = n,
                .failed => |why_| o.why = why_,
                else => {},
            };
        }
        pause_ = .{
            .serial = p.serial,
            .thread_id = p.thread_id,
            .reason = p.reason,
            .threads = if (p.threads == .loaded) p.threads.loaded else &.{},
            .frames = if (p.frames == .loaded) p.frames.loaded else &.{},
            .frame = p.frame,
            .scopes = scopes,
            .variables = vars,
            .watches = ws,
        };
    }
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{
        .state = @tagName(s.state),
        .name = s.name,
        .type = s.type,
        .stopped = stop_,
        .exit_code = s.exit_code,
        .why = s.why(),
        .pause = pause_,
        .watches = s.watches.items,
        .evaluations = s.evaluations.items,
    }, .{ .emit_null_optional_fields = false })});
}

test "debug session (#484 review): out of memory setting watches while paused: the list set stays whole, nothing leaks or is freed twice" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try stopWith(&r, two_frames);
    var fail_at: usize = 0;
    while (fail_at < 64) : (fail_at += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_at });
        r.s.gpa = failing.allocator();
        const got = r.s.setWatches(&.{ "a", "b" });
        r.s.gpa = testing.allocator;
        got catch continue;
        break;
    }
    // Every list it took is still its own: set again, then freed.
    try r.s.setWatches(&.{"c"});
    try testing.expectEqualStrings("c", r.s.watches.items[0]);
}

test "debug session (#484 review): a step answered or a restart clears the stop's reason; a stop come before the restart's answer kept" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try stopWith(&r, two_frames);
    try r.s.step(.next);
    try r.pump();
    try r.answer((try r.asked("next"))[0], true, "null");
    try testing.expectEqual(.running, r.s.state);
    try testing.expect(r.s.stopped == null);
    // A restart asked while stopped; the adapter stops again before it
    // answers: that pause is the debuggee's now.
    try stopWith(&r, two_frames);
    r.s.client.caps.restart = true;
    try r.s.restart();
    try r.pump();
    const rs = (try r.asked("restart"))[0];
    try stopWith(&r, two_frames);
    try r.answer(rs, true, "null");
    try testing.expectEqual(.stopped, r.s.state);
    try testing.expect(r.s.paused() != null);
    try testing.expect(r.s.stopped != null);
}

test "debug session (#484 review): after Stop, a late stop doesn't bring it back, a program to start is refused" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try r.s.stop(true);
    try r.pump();
    r.said.clearRetainingCapacity();
    try r.send("{{\"seq\":3,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"breakpoint\",\"threadId\":1}}}}", .{});
    try testing.expectEqual(.ending, r.s.state);
    try testing.expect(r.s.paused() == null);
    try r.send("{{\"seq\":4,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"/bin/echo\",\"hi\"]}}}}", .{});
    for (r.said.items) |x| try testing.expect(x != .run_in_terminal and x != .paused);
    const ans = (try r.asked("runInTerminal"))[0];
    try testing.expect(!flagOf(ans, "success"));
}

test "debug session (#484 review): the adapter's stderr watched, waking the window" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.f.with_errors = true;
    r.f.real_pipes = true; // a Linux fd to watch
    try running(&r);
    try testing.expect(r.s.client.err.isOpen());
    var sources = zui.Sources.init(testing.allocator);
    defer sources.deinit();
    r.s.watchIn(&sources);
    try testing.expectEqual(r.s.client.err.fdOf(), r.s.watched_err);
}

test "debug session (#484 review): a file's older setBreakpoints answered after its newer one changes nothing" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    _ = try r.bs.toggle("/p/a.zig", 3, null);
    try r.pump();
    const first = (try r.asked("setBreakpoints"))[0];
    _ = try r.bs.edit("/p/a.zig", 3, .{ .condition = "x > 1" }, null);
    try r.pump();
    const second = (try r.asked("setBreakpoints"))[0];
    try r.answer(second, true, "{\"breakpoints\":[{\"verified\":true,\"id\":7}]}");
    try r.answer(first, true, "{\"breakpoints\":[{\"verified\":false,\"id\":1,\"message\":\"old\"}]}");
    const bp = r.bs.at("/p/a.zig", 3).?;
    try testing.expect(bp.state == .verified);
    try testing.expectEqual(7, bp.adapter_id.?);
}

// --- tests

const testing = std.testing;

/// A local absolute path's start in tests: on Windows a drive's (#679).
const test_root = if (@import("builtin").os.tag == .windows) "C:/" else "/";
const linux = std.os.linux;
const Fake = @import("../lsp/test_server.zig").Fake;

/// A session, its breakpoints and a fake adapter, moved by hand.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    f: Fake,
    s: Session,
    bs: Breakpoints,
    out: Output,
    said: std.ArrayList(Said) = .empty,
    now: i64 = 1000,

    fn init(r: *Rig) void {
        r.* = .{ .arena = .init(testing.allocator), .f = .init(testing.allocator), .s = .init(testing.allocator), .bs = .init(testing.allocator), .out = .init(testing.allocator) };
    }

    fn deinit(r: *Rig) void {
        r.s.deinit();
        r.bs.deinit();
        r.out.deinit();
        r.f.deinit();
        r.arena.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    fn pump(r: *Rig) !void {
        var rounds: usize = 0;
        while (rounds < 1000) : (rounds += 1) {
            r.f.flush();
            const before = .{ r.said.items.len, r.f.queued.items.len, r.s.state, r.s.client.out.items.len };
            try r.said.appendSlice(r.a(), try r.s.poll(r.a(), r.now, &r.bs, &r.out, null));
            r.f.flush();
            const after = .{ r.said.items.len, r.f.queued.items.len, r.s.state, r.s.client.out.items.len };
            if (std.meta.eql(before, after)) break;
        }
    }

    fn send(r: *Rig, comptime fmt: []const u8, args: anytype) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), fmt, args));
        try r.pump();
    }

    fn asked(r: *Rig, command: []const u8) ![]std.json.Value {
        var out: std.ArrayList(std.json.Value) = .empty;
        for (try r.f.received()) |m| if (m.object.get("command")) |n| if (std.mem.eql(u8, n.string, command)) try out.append(r.a(), m);
        return out.items;
    }

    fn answer(r: *Rig, msg: std.json.Value, success: bool, body: []const u8) !void {
        try r.send("{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":{},\"command\":\"{s}\",\"body\":{s}}}", .{ msg.object.get("seq").?.integer, success, msg.object.get("command").?.string, body });
    }

    /// Started, `initialize` answered with `caps`, `launch` asked.
    fn started(r: *Rig, caps: []const u8) !std.json.Value {
        const args = try std.json.parseFromSliceLeaky(std.json.Value, r.a(), "{\"program\":\"/bin/t\"}", .{});
        try r.s.start(r.f.launch(), &.{"fake-dap"}, .{ .debugger = null, .request = .launch, .arguments = args }, "Run tests", "lldb-dap");
        try r.pump();
        try r.answer((try r.asked("initialize"))[0], true, caps);
        return (try r.asked("launch"))[0];
    }
};

const full_caps = "{\"supportsConfigurationDoneRequest\":true,\"supportTerminateDebuggee\":true,\"supportsConditionalBreakpoints\":true}";

test "debug session (#325): initialize, launch, then on initialized each file's breakpoints and configurationDone; answers verify them" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    _ = try r.bs.toggle("/p/a.zig", 3, null);
    _ = try r.bs.edit("/p/b.zig", 9, .{ .condition = "x > 1" }, null);
    const l = try r.started(full_caps);
    try std.testing.expectEqualStrings("/bin/t", l.object.get("arguments").?.object.get("program").?.string);
    try testing.expectEqual(.configuring, r.s.state);
    // Nothing before initialized.
    try testing.expectEqual(0, (try r.asked("setBreakpoints")).len);
    try r.send("{{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}}", .{});
    const all = try r.f.received();
    const sets = try only(r.a(), all, "setBreakpoints");
    try testing.expectEqual(2, sets.len);
    const done = try only(r.a(), all, "configurationDone");
    try testing.expectEqual(1, done.len);
    // In order: the breakpoints before configurationDone.
    for (sets) |x| try testing.expect(x.object.get("seq").?.integer < done[0].object.get("seq").?.integer);
    var b_args: ?std.json.Value = null;
    for (sets) |x| if (std.mem.eql(u8, x.object.get("arguments").?.object.get("source").?.object.get("path").?.string, "/p/b.zig")) {
        b_args = x;
    };
    const bp = b_args.?.object.get("arguments").?.object.get("breakpoints").?.array.items[0].object;
    try testing.expectEqual(10, bp.get("line").?.integer);
    try testing.expectEqualStrings("x > 1", bp.get("condition").?.string);
    try r.answer(b_args.?, true, "{\"breakpoints\":[{\"verified\":true,\"line\":10}]}");
    try testing.expectEqual(.verified, std.meta.activeTag(r.bs.of("/p/b.zig")[0].state));
    try r.answer(l, true, "null");
    try testing.expectEqual(.running, r.s.state);
    try testing.expectEqual(Said.started, r.said.items[r.said.items.len - 1]);

    try r.send("{{\"seq\":3,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"breakpoint\",\"threadId\":1}}}}", .{});
    try testing.expectEqual(.stopped, r.s.state);
    try testing.expectEqualStrings("breakpoint", r.said.items[r.said.items.len - 1].paused);
    const j = try r.s.json(r.a());
    try testing.expect(std.mem.indexOf(u8, j, "\"state\":\"stopped\"") != null and std.mem.indexOf(u8, j, "\"thread_id\":1") != null);
    try r.send("{{\"seq\":4,\"type\":\"event\",\"event\":\"continued\",\"body\":{{\"threadId\":1}}}}", .{});
    try testing.expectEqual(.running, r.s.state);

    // Output to the Debug channel.
    try r.send("{{\"seq\":5,\"type\":\"event\",\"event\":\"output\",\"body\":{{\"category\":\"stdout\",\"output\":\"hello\\n\"}}}}", .{});
    const got = (try r.out.read(r.a(), channel)).?;
    try testing.expectEqualStrings("hello\n", got.text);

    // The debuggee ends: disconnected, said with its exit code, the
    // breakpoints' states forgotten.
    try r.send("{{\"seq\":6,\"type\":\"event\",\"event\":\"exited\",\"body\":{{\"exitCode\":3}}}}", .{});
    try r.send("{{\"seq\":7,\"type\":\"event\",\"event\":\"terminated\"}}", .{});
    const d = (try r.asked("disconnect"))[0];
    try r.answer(d, true, "{}");
    try testing.expectEqual(.idle, r.s.state);
    try testing.expectEqual(3, r.said.items[r.said.items.len - 1].ended.?);
    try testing.expectEqual(.none, std.meta.activeTag(r.bs.of("/p/b.zig")[0].state));
}

test "debug session (#325): a breakpoint toggled while it runs sent again for that file alone; a file emptied sent empty; two toggles one request" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    _ = try r.bs.toggle("/p/a.zig", 3, null);
    _ = try r.bs.toggle("/p/b.zig", 1, null);
    const l = try r.started(full_caps);
    try r.send("{{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}}", .{});
    try r.answer(l, true, "null");
    _ = try r.asked("setBreakpoints");
    _ = try r.bs.toggle("/p/a.zig", 5, null);
    _ = try r.bs.toggle("/p/a.zig", 6, null);
    try r.pump();
    const again = try r.asked("setBreakpoints");
    try testing.expectEqual(1, again.len);
    const args = again[0].object.get("arguments").?.object;
    try testing.expectEqualStrings("/p/a.zig", args.get("source").?.object.get("path").?.string);
    try testing.expectEqual(3, args.get("breakpoints").?.array.items.len);
    // Nothing changed: nothing sent.
    r.bs.generation += 1;
    try r.pump();
    try testing.expectEqual(0, (try r.asked("setBreakpoints")).len);
    // b.zig's last one taken out: sent with none.
    _ = try r.bs.toggle("/p/b.zig", 1, null);
    try r.pump();
    const emptied = try r.asked("setBreakpoints");
    try testing.expectEqual(1, emptied.len);
    try testing.expectEqual(0, emptied[0].object.get("arguments").?.object.get("breakpoints").?.array.items.len);
}

test "debug session (#325): launch refused said once and ended; the adapter going away said; stop asks the debuggee to end; one at a time" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const l = try r.started(full_caps);
    try testing.expectError(error.Busy, r.s.start(r.f.launch(), &.{"x"}, .{ .debugger = null, .request = .launch, .arguments = .null }, "Other", "x"));
    try r.send("{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":false,\"command\":\"launch\",\"message\":\"program not found\"}}", .{l.object.get("seq").?.integer});
    try testing.expectEqualStrings("Couldn't launch: program not found", r.said.items[r.said.items.len - 1].failed);
    try testing.expect(flagOf((try r.asked("disconnect"))[0], "terminateDebuggee"));
    r.now += dap.disconnect_ms + 1;
    try r.pump();
    try testing.expectEqual(.idle, r.s.state);
    try testing.expectEqual(1, r.said.items.len);
    try testing.expectEqualStrings("Couldn't launch: program not found", r.s.why());

    // Gone: said.
    const l2 = try r.started(full_caps);
    _ = l2;
    r.f.closeOut();
    try r.pump();
    try testing.expectEqual(.idle, r.s.state);
    try testing.expect(std.meta.activeTag(r.said.items[r.said.items.len - 1]) == .failed);

    // stop(true): terminateDebuggee.
    const l3 = try r.started(full_caps);
    try r.answer(l3, true, "null");
    try r.s.stop(true);
    try r.pump();
    try testing.expect(flagOf((try r.asked("disconnect"))[0], "terminateDebuggee"));
    try testing.expectEqual(.ending, r.s.state);
}

fn only(a: std.mem.Allocator, all: []const std.json.Value, command: []const u8) ![]std.json.Value {
    var out: std.ArrayList(std.json.Value) = .empty;
    for (all) |m| if (m.object.get("command")) |n| if (std.mem.eql(u8, n.string, command)) try out.append(a, m);
    return out.items;
}

fn flagOf(m: std.json.Value, key: []const u8) bool {
    const args = m.object.get("arguments") orelse return false;
    const v = args.object.get(key) orelse return false;
    return v == .bool and v.bool;
}

test "debug session (#325): over a loopback port: connected, initialize sent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sock = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    const listener: i32 = @intCast(sock);
    defer _ = linux.close(listener);
    var sa: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(listener, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(listener, 1)));
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = linux.getsockname(listener, @ptrCast(&sa), &len);
    const port = std.mem.bigToNative(u16, sa.port);
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.s.start(r.f.launch(), &.{}, .{ .debugger = null, .port = port, .request = .attach, .arguments = .null }, "Attach", "debugpy");
    const accepted = linux.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
    try testing.expectEqual(.SUCCESS, linux.errno(accepted));
    r.f.in = .{ .fd = @intCast(accepted) };
    r.f.out = .{ .fd = @intCast(linux.dup(r.f.in.fd)) };
    try r.pump();
    try testing.expectEqual(1, (try r.asked("initialize")).len);
    try testing.expectEqual(0, r.f.launches);
}

test "debug session (#679): over a loopback port on Windows: connected, its event watched once, initialize sent; unwatched at the end" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const winsock = @import("../lsp/winsock.zig");
    const l = try winsock.Listener.open();
    defer l.close();
    const ev = winsock.makeEvent() orelse return error.Failed;
    defer winsock.closeEvent(ev);
    var sources = zui.Sources.init(testing.allocator);
    defer sources.deinit();
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.s.start(r.f.launch(), &.{}, .{ .debugger = null, .port = l.port, .request = .attach, .arguments = .null }, "Attach", "debugpy");
    r.s.watchIn(&sources);
    try testing.expect(r.s.watched_event != null);
    try testing.expectEqual(r.s.client.sock_event, r.s.watched_event);
    r.s.watchIn(&sources);
    const accepted = try l.accept(ev);
    r.f.in = .{ .socket = accepted };
    r.f.out = .{ .socket = accepted };
    defer r.f.out = .none;
    // `asked` gives what came since it was last asked.
    var inits: usize = 0;
    var tries: usize = 0;
    while (inits == 0 and tries < 200) : (tries += 1) {
        try r.pump();
        inits += (try r.asked("initialize")).len;
        if (inits == 0) std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(1, inits);
    try testing.expectEqual(0, r.f.launches);
}

test "debug session (#325 review): a setBreakpoints given up or refused is sent again" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    _ = try r.bs.toggle("/p/a.zig", 3, null);
    const l = try r.started(full_caps);
    try r.send("{{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}}", .{});
    try r.answer(l, true, "null");
    const first = try r.asked("setBreakpoints");
    try testing.expectEqual(1, first.len);
    // No answer in its time: asked again.
    r.now += dap.request_ms + 1;
    try r.pump();
    const again = try r.asked("setBreakpoints");
    try testing.expectEqual(1, again.len);
    // Refused: asked again at the next look.
    try r.answer(again[0], false, "{}");
    const third = try r.asked("setBreakpoints");
    try testing.expectEqual(1, third.len);
    try r.answer(third[0], true, "{\"breakpoints\":[{\"verified\":true}]}");
    try r.pump();
    try testing.expectEqual(0, (try r.asked("setBreakpoints")).len);
}

/// Stopped on thread 1 at a breakpoint, answering threads and the
/// stack (`frames` as stackTrace's body).
fn stopWith(r: *Rig, frames: []const u8) !void {
    try r.send("{{\"seq\":3,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"breakpoint\",\"threadId\":1}}}}", .{});
    const all = try r.f.received();
    try r.answer((try only(r.a(), all, "threads"))[0], true, "{\"threads\":[{\"id\":1,\"name\":\"main\"},{\"id\":2,\"name\":\"worker\"}]}");
    const st = (try only(r.a(), all, "stackTrace"))[0];
    try testing.expectEqual(1, st.object.get("arguments").?.object.get("threadId").?.integer);
    try testing.expectEqual(Pause.max_frames, st.object.get("arguments").?.object.get("levels").?.integer);
    try r.answer(st, true, frames);
}

const two_frames = "{\"stackFrames\":[{\"id\":10,\"name\":\"memcpy\",\"line\":0},{\"id\":11,\"name\":\"main\",\"source\":{\"path\":\"" ++ test_root ++ "p/a.zig\"},\"line\":12,\"column\":5},{\"id\":12,\"name\":\"start\",\"source\":{\"path\":\"" ++ test_root ++ "p/b.zig\"},\"line\":3}]}";

/// Running: initialized, launched.
fn running(r: *Rig) !void {
    const l = try r.started(full_caps);
    try r.send("{{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}}", .{});
    try r.answer(l, true, "null");
    _ = try r.f.received();
}

test "debug session (#326): a stop asks threads and the stack; the first frame with a file shown, its scopes asked, the first cheap scope's variables" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try stopWith(&r, two_frames);
    const p = r.s.paused().?;
    try testing.expectEqual(2, p.threads.loaded.len);
    try testing.expectEqual(1, p.frame.?);
    const show = r.said.items[r.said.items.len - 1].show;
    try testing.expectEqualStrings(test_root ++ "p/a.zig", show.path);
    try testing.expectEqual(12, show.line);
    try testing.expectEqual(5, show.column);
    try testing.expectEqualStrings("breakpoint", show.reason);
    const sc = try r.asked("scopes");
    try testing.expectEqual(11, sc[0].object.get("arguments").?.object.get("frameId").?.integer);
    try r.answer(sc[0], true, "{\"scopes\":[{\"name\":\"Registers\",\"variablesReference\":9,\"expensive\":true},{\"name\":\"Locals\",\"variablesReference\":5}]}");
    const vars = try r.asked("variables");
    try testing.expectEqual(1, vars.len);
    try testing.expectEqual(5, vars[0].object.get("arguments").?.object.get("variablesReference").?.integer);
    try r.answer(vars[0], true, "{\"variables\":[{\"name\":\"x\",\"value\":\"3\",\"type\":\"i32\",\"variablesReference\":0},{\"name\":\"s\",\"value\":\"{...}\",\"variablesReference\":7}]}");
    try testing.expect(p.nodes.items[1].expanded);
    const ch = p.nodes.items[1].children.loaded;
    try testing.expectEqualStrings("x", p.nodes.items[ch.first].name);
    // An expensive scope asked only when opened; a leaf refused.
    try r.s.expand(0, true);
    try testing.expectEqual(9, (try r.asked("variables"))[0].object.get("arguments").?.object.get("variablesReference").?.integer);
    try testing.expectError(error.OutOfRange, r.s.expand(ch.first, true));
    // Closed and opened again: what was loaded, not asked again.
    try r.s.expand(ch.first + 1, true);
    try r.answer((try r.asked("variables"))[0], true, "{\"variables\":[{\"name\":\"a\",\"value\":\"1\"}]}");
    try r.s.expand(ch.first + 1, false);
    try r.s.expand(ch.first + 1, true);
    try r.pump();
    try testing.expectEqual(0, (try r.asked("variables")).len);
    const j = try r.s.json(r.a());
    try testing.expect(std.mem.indexOf(u8, j, "\"serial\":1") != null and std.mem.indexOf(u8, j, "\"name\":\"s\"") != null);
}

test "debug session (#326): steps: sent with the thread, the pause dropped once answered; one at a time; refused said; pause while running" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try testing.expectError(error.NotStopped, r.s.step(.next));
    try r.s.step(.pause);
    try r.pump();
    const pz = try r.asked("pause");
    try testing.expectEqual(1, pz[0].object.get("arguments").?.object.get("threadId").?.integer);
    try r.answer(pz[0], true, "null");
    try stopWith(&r, two_frames);
    _ = try r.f.received();
    try r.s.step(.next);
    try testing.expectError(error.Busy, r.s.step(.stepIn));
    try r.pump();
    const nx = try r.asked("next");
    try testing.expect(r.s.paused() != null);
    try r.answer(nx[0], true, "null");
    try testing.expectEqual(.running, r.s.state);
    try testing.expect(r.s.paused() == null);
    try testing.expectEqual(Said.resumed, r.said.items[r.said.items.len - 1]);
    // Refused: said, still stopped.
    try stopWith(&r, two_frames);
    _ = try r.f.received();
    try r.s.step(.stepOut);
    try r.pump();
    try r.answer((try r.asked("stepOut"))[0], false, "{}");
    try testing.expectEqual(.stopped, r.s.state);
    try testing.expectEqualStrings("Couldn't step out: the debugger refused it", r.said.items[r.said.items.len - 1].refused);
    // Not answered in time: said too.
    try r.s.step(.@"continue");
    try r.pump();
    r.now += dap.request_ms + 1;
    try r.pump();
    try testing.expect(std.mem.startsWith(u8, r.said.items[r.said.items.len - 1].refused, "Couldn't continue: it didn't answer in time"));
}

test "debug session (#326): two pauses: the older one's answers dropped; continued drops the pause; a timed-out stack said" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try r.send("{{\"seq\":3,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"breakpoint\",\"threadId\":1}}}}", .{});
    const first = try only(r.a(), try r.f.received(), "stackTrace");
    try r.send("{{\"seq\":4,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"step\",\"threadId\":2}}}}", .{});
    try r.answer(first[0], true, two_frames);
    try testing.expect(r.s.paused().?.frames == .loading);
    try testing.expectEqual(2, r.s.paused().?.thread_id);
    r.now += dap.request_ms + 1;
    try r.pump();
    try testing.expectEqualStrings("it didn't answer in time", r.s.paused().?.frames.failed);
    try r.send("{{\"seq\":5,\"type\":\"event\",\"event\":\"continued\",\"body\":{{\"threadId\":2}}}}", .{});
    try testing.expect(r.s.paused() == null);
    try testing.expectEqual(.running, r.s.state);
}

test "debug session (#326): watches evaluated in the frame shown, again in another frame; set while running, at the next stop; opened ones kept across steps" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try r.s.setWatches(&.{ "x + 1", "nope" });
    try stopWith(&r, two_frames);
    var ev = try r.asked("evaluate");
    try testing.expectEqual(2, ev.len);
    const args = ev[0].object.get("arguments").?.object;
    try testing.expectEqualStrings("x + 1", args.get("expression").?.string);
    try testing.expectEqual(11, args.get("frameId").?.integer);
    try testing.expectEqualStrings("watch", args.get("context").?.string);
    try r.answer(ev[0], true, "{\"result\":\"4\",\"type\":\"i32\",\"variablesReference\":0}");
    try r.send("{{\"seq\":101,\"type\":\"response\",\"request_seq\":{d},\"success\":false,\"command\":\"evaluate\",\"message\":\"no such\\nname\"}}", .{ev[1].object.get("seq").?.integer});
    const p = r.s.paused().?;
    try testing.expectEqualStrings("4", p.nodes.items[p.watches[0].loaded].value);
    try testing.expectEqualStrings("no such name", p.watches[1].failed);
    try r.s.selectFrame(2);
    ev = try only(r.a(), try r.f.received(), "evaluate");
    try testing.expectEqual(2, ev.len);
    try testing.expectEqual(12, ev[0].object.get("arguments").?.object.get("frameId").?.integer);
    try testing.expectError(error.OutOfRange, r.s.selectFrame(3));

    // Locals › s opened, a step, a stop: s's variables asked unasked.
    try r.s.selectFrame(1);
    const sc = (try only(r.a(), try r.f.received(), "scopes"))[0];
    try r.answer(sc, true, "{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":5}]}");
    try r.answer((try r.asked("variables"))[0], true, "{\"variables\":[{\"name\":\"s\",\"value\":\"{...}\",\"variablesReference\":7}]}");
    const s_node = r.s.paused().?.nodes.items[0].children.loaded.first;
    try r.s.expand(s_node, true);
    try r.answer((try r.asked("variables"))[0], true, "{\"variables\":[]}");
    try r.s.step(.next);
    try r.pump();
    try r.answer((try r.asked("next"))[0], true, "null");
    try stopWith(&r, two_frames);
    try r.answer((try only(r.a(), try r.f.received(), "scopes"))[0], true, "{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":15}]}");
    try r.answer((try r.asked("variables"))[0], true, "{\"variables\":[{\"name\":\"s\",\"value\":\"{...}\",\"variablesReference\":17}]}");
    const again = try r.asked("variables");
    try testing.expectEqual(1, again.len);
    try testing.expectEqual(17, again[0].object.get("arguments").?.object.get("variablesReference").?.integer);
}

test "debug session (#326): restart: the adapter's own with the launch arguments, else Unsupported" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try testing.expectError(error.Unsupported, r.s.restart());
    r.s.client.caps.restart = true;
    try r.s.restart();
    try r.pump();
    const rs = try r.asked("restart");
    try testing.expectEqualStrings("/bin/t", rs[0].object.get("arguments").?.object.get("arguments").?.object.get("program").?.string);
}

test "debug session (#326): out of memory taking a stack answer: no leak, and a later end still ends it" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try r.send("{{\"seq\":3,\"type\":\"event\",\"event\":\"stopped\",\"body\":{{\"reason\":\"breakpoint\",\"threadId\":1}}}}", .{});
    const st = (try only(r.a(), try r.f.received(), "stackTrace"))[0];
    try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"stackTrace\",\"body\":{s}}}", .{ st.object.get("seq").?.integer, two_frames }));
    try r.f.send("{\"seq\":101,\"type\":\"event\",\"event\":\"terminated\"}");
    r.f.flush();
    // The pause's arena refuses: the answer fails, the end still goes.
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const p = r.s.paused().?;
    p.arena.child_allocator = failing.allocator();
    _ = r.s.poll(r.a(), r.now, &r.bs, &r.out, null) catch {};
    p.arena.child_allocator = testing.allocator;
    try r.pump();
    try testing.expectEqual(1, (try r.asked("disconnect")).len);
}

test "debug session (#326): an answer for the frame shown before, or for a watch list changed since, dropped" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    try r.s.setWatches(&.{ "a", "b" });
    try stopWith(&r, two_frames);
    const all = try r.f.received();
    const sc = (try only(r.a(), all, "scopes"))[0];
    const ev = try only(r.a(), all, "evaluate");
    // Another frame before the first's scopes come: they're dropped.
    try r.s.selectFrame(2);
    try r.answer(sc, true, "{\"scopes\":[{\"name\":\"Old\",\"variablesReference\":5}]}");
    try testing.expect(r.s.paused().?.scopes == .loading);
    // The list changed: "a"'s old answer doesn't land on "b".
    try r.s.setWatches(&.{"b"});
    try r.answer(ev[1], true, "{\"result\":\"old b\"}");
    try r.answer(ev[0], true, "{\"result\":\"old a\"}");
    try testing.expect(r.s.paused().?.watches[0] == .loading);
}

test "debug session (#327): a console evaluation in the frame shown, echoed and answered in the console in order with the output; kept for agents; refused idle, too long, a hover without the adapter's support" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    var console: Output = .init(testing.allocator);
    defer console.deinit();
    r.s.console = &console;
    try testing.expectError(error.NotRunning, r.s.evaluate("x", .repl));
    try running(&r);
    // While running: no frame.
    const t1 = try r.s.evaluate("x + 1", .repl);
    try r.pump();
    const e1 = (try only(r.a(), try r.f.received(), "evaluate"))[0];
    const args = e1.object.get("arguments").?.object;
    try testing.expectEqualStrings("x + 1", args.get("expression").?.string);
    try testing.expectEqualStrings("repl", args.get("context").?.string);
    try testing.expect(args.get("frameId") == null);
    try r.send("{{\"seq\":5,\"type\":\"event\",\"event\":\"output\",\"body\":{{\"category\":\"stdout\",\"output\":\"hello\\n\"}}}}", .{});
    try r.answer(e1, true, "{\"result\":\"4\",\"type\":\"i32\",\"variablesReference\":0}");
    // Stopped: the frame shown's id; a failure said.
    try stopWith(&r, two_frames);
    _ = try r.f.received();
    _ = try r.s.evaluate("nope", .repl);
    try r.pump();
    const e2 = (try only(r.a(), try r.f.received(), "evaluate"))[0];
    try testing.expectEqual(11, e2.object.get("arguments").?.object.get("frameId").?.integer);
    try r.answer(e2, false, "{}");
    const got = (try console.read(testing.allocator, console_channel)).?;
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings("> x + 1\nhello\n4\n> nope\nError: no value\n", got.text);
    try testing.expectEqual(1, t1);
    try testing.expectEqualStrings("4", r.s.evaluations.items[0].result.?);
    try testing.expectEqualStrings("i32", r.s.evaluations.items[0].type);
    try testing.expectEqualStrings("no value", r.s.evaluations.items[1].why.?);
    const j = try r.s.json(r.a());
    try testing.expect(std.mem.indexOf(u8, j, "\"evaluations\":[{\"token\":1,\"expression\":\"x + 1\",\"result\":\"4\"") != null);
    try testing.expectError(error.TooLong, r.s.evaluate("", .repl));
    try testing.expectError(error.TooLong, r.s.evaluate(&@as([max_expression + 1]u8, @splat('a')), .repl));
    try testing.expectError(error.Unsupported, r.s.evaluate("x", .hover));
    // At most max_results kept.
    for (0..max_results + 3) |_| _ = try r.s.evaluate("y", .repl);
    try testing.expectEqual(max_results, r.s.evaluations.items.len);
}

test "debug session (#327): a hover's value for its pause and frame only; a console answer written after a step" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    var console: Output = .init(testing.allocator);
    defer console.deinit();
    r.s.console = &console;
    const l = try r.started("{\"supportsConfigurationDoneRequest\":true,\"supportsEvaluateForHovers\":true}");
    try r.send("{{\"seq\":2,\"type\":\"event\",\"event\":\"initialized\"}}", .{});
    try r.answer(l, true, "null");
    try stopWith(&r, two_frames);
    _ = try r.f.received();
    const tok = try r.s.evaluate("a.b", .hover);
    try r.pump();
    const h = (try only(r.a(), try r.f.received(), "evaluate"))[0];
    try testing.expectEqualStrings("hover", h.object.get("arguments").?.object.get("context").?.string);
    r.said.clearRetainingCapacity();
    try r.answer(h, true, "{\"result\":\"3\",\"type\":\"i32\",\"variablesReference\":4}");
    var seen = false;
    for (r.said.items) |x| if (x == .evaluated) {
        seen = true;
        try testing.expectEqual(tok, x.evaluated.token);
        try testing.expect(x.evaluated.ok and x.evaluated.expandable);
        try testing.expectEqualStrings("3", x.evaluated.result);
    };
    try testing.expect(seen);
    // Another frame before it comes: dropped.
    _ = try r.s.evaluate("a.b", .hover);
    try r.pump();
    const h2 = (try only(r.a(), try r.f.received(), "evaluate"))[0];
    try r.s.selectFrame(2);
    _ = try r.f.received();
    r.said.clearRetainingCapacity();
    try r.answer(h2, true, "{\"result\":\"old\"}");
    for (r.said.items) |x| try testing.expect(x != .evaluated);
    // A console answer after a step: still written.
    _ = try r.s.evaluate("z", .repl);
    try r.pump();
    const e = (try only(r.a(), try r.f.received(), "evaluate"))[0];
    try r.s.step(.next);
    try r.pump();
    try r.answer((try only(r.a(), try r.f.received(), "next"))[0], true, "{}");
    try r.answer(e, true, "{\"result\":\"9\"}");
    const got = (try console.read(testing.allocator, console_channel)).?;
    defer testing.allocator.free(got.text);
    try testing.expect(std.mem.endsWith(u8, got.text, "> z\n9\n"));
}

test "debug session (#327): runInTerminal handed to the window once; answered with the process or why not; one at a time; not answered in time refused; dropped at the end" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try running(&r);
    const run = "{{\"seq\":{d},\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{{\"cwd\":\"" ++ test_root ++ "tmp\",\"args\":[\"/bin/echo\",\"hi\"]}}}}";
    r.said.clearRetainingCapacity();
    try r.send(run, .{70});
    var token: u64 = 0;
    for (r.said.items) |x| if (x == .run_in_terminal) {
        token = x.run_in_terminal.token;
        try testing.expectEqualStrings("/bin/echo", x.run_in_terminal.request.args[0]);
    };
    try testing.expect(token != 0);
    // A second while it waits: refused at once.
    try r.send(run, .{71});
    const second = (try r.asked("runInTerminal"))[0];
    try testing.expectEqual(71, second.object.get("request_seq").?.integer);
    try testing.expect(!flagOf(second, "success"));
    try r.s.answerRun(token, .{ .pid = 99 });
    try r.pump();
    const ans = (try r.asked("runInTerminal"))[0];
    try testing.expectEqual(70, ans.object.get("request_seq").?.integer);
    try testing.expectEqual(99, ans.object.get("body").?.object.get("processId").?.integer);
    // A stale token: nothing.
    try r.s.answerRun(token, .{ .pid = 1 });
    try r.pump();
    try testing.expectEqual(0, (try r.asked("runInTerminal")).len);
    // Not started in time.
    try r.send(run, .{72});
    r.now += run_ms + 1;
    try r.pump();
    const late = (try r.asked("runInTerminal"))[0];
    try testing.expectEqual(72, late.object.get("request_seq").?.integer);
    try testing.expect(!flagOf(late, "success"));
    // A failure in words.
    r.said.clearRetainingCapacity();
    try r.send(run, .{73});
    for (r.said.items) |x| if (x == .run_in_terminal) {
        token = x.run_in_terminal.token;
    };
    try r.s.answerRun(token, .{ .failed = "no such program" });
    try r.pump();
    const f = (try r.asked("runInTerminal"))[0];
    try testing.expectEqualStrings("no such program", f.object.get("message").?.string);
}
