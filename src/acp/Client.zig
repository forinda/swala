// SPDX-License-Identifier: MIT

//! One agent session (#512, #508): swala is the client of an Agent Client
//! Protocol agent (Claude's adapter, Gemini CLI, Codex, goose), started
//! as a program speaking JSON-RPC 2.0 on its stdin and stdout, one
//! message a line (no embedded newline); its stderr is logging.
//! https://agentclientprotocol.com/protocol/v1/overview (schema-v1.39.1)
//!
//! The session: `start` sends `initialize` (protocol version 1; files read
//! and written through swala, terminals); its answer is `Heard.ready`
//! (capabilities, sign-in methods). Then `newSession` or `loadSession`
//! (`Heard.session`), `prompt` (`Heard.turn_ended` once the agent's done,
//! `Heard.update`s meanwhile), `cancel` (a notification: every permission
//! the agent waits on in that session answered `cancelled`, as ACP
//! requires), `authenticate`, `setMode`. The agent's own requests (files,
//! permissions, terminals) come up as `Heard.asked` with a token,
//! answered by `answer` or `refuse`; any other is refused (-32601).
//!
//! Never blocks: the fds are nonblocking; the caller reads when the
//! agent's output is readable (`readable`), writes while output waits
//! (`wantsWrite`, `writable`), and calls `tick` each frame: a request past
//! its time given up (`Heard.timed_out`), `initialize` not answered in
//! `initialize_ms` ends it (`Heard.gone`). Everything the agent sends is
//! untrusted: a line past `max_line`, what isn't JSON-RPC 2.0, nesting
//! past `max_depth`, an id swala can't give back, output it stops
//! reading (`max_out`) end the session: never the editor.
// ponytail: Linux only, as the debugger's and language servers' clients;
// one protocol version (1); images and audio never sent.

const Client = @This();
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const lsp = @import("../lsp/Client.zig");

const log = std.log.scoped(.acp);

/// Starting an agent: as language servers are started.
pub const Launch = lsp.Launch;
pub const Pipes = lsp.Pipes;
pub const LaunchError = lsp.LaunchError;
pub const Tool = lsp.Tool;
/// Starts an agent's program with its stdin and stdout piped.
pub const spawn = lsp.spawn;

/// The protocol version swala speaks.
pub const protocol_version = 1;

pub const State = enum {
    /// Not started, or over: `start` again.
    dead,
    /// `initialize` sent, its answer awaited.
    initializing,
    /// `initialize` answered: sessions go.
    ready,
};

/// What the agent says it does (`initialize`'s answer), as far as swala
/// asks.
pub const Caps = struct {
    /// `session/load` reopens a session it kept.
    load_session: bool = false,
    /// A prompt may carry files' text (`resource` blocks).
    embedded_context: bool = false,
    image: bool = false,
    audio: bool = false,
};

/// A way to sign in the agent offers (`authMethods`).
pub const AuthMethod = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8 = "",
    /// Run in a terminal (the agent's own command again, with `args`):
    /// never through `authenticate`.
    terminal: bool = false,
};

/// Swala's requests to the agent.
pub const Call = enum {
    initialize,
    authenticate,
    new_session,
    load_session,
    prompt,
    set_mode,

    pub fn method(c: Call) []const u8 {
        return switch (c) {
            .initialize => "initialize",
            .authenticate => "authenticate",
            .new_session => "session/new",
            .load_session => "session/load",
            .prompt => "session/prompt",
            .set_mode => "session/set_mode",
        };
    }
};

/// The agent's requests swala hears; any other is refused.
pub const Method = enum {
    read_text_file,
    write_text_file,
    request_permission,
    terminal_create,
    terminal_output,
    terminal_wait_for_exit,
    terminal_kill,
    terminal_release,

    pub const names = [_][]const u8{
        "fs/read_text_file",
        "fs/write_text_file",
        "session/request_permission",
        "terminal/create",
        "terminal/output",
        "terminal/wait_for_exit",
        "terminal/kill",
        "terminal/release",
    };

    pub fn of(name: []const u8) ?Method {
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @fromBackingInt(@intCast(i));
        return null;
    }
};

/// Why a turn ended (`session/prompt`'s answer).
pub const StopReason = enum { end_turn, max_tokens, max_turn_requests, refusal, cancelled, other };

/// JSON-RPC's error codes, and ACP's.
pub const code = struct {
    pub const invalid_params = -32602;
    pub const method_not_found = -32601;
    pub const internal = -32603;
    pub const auth_required = -32000;
    pub const not_found = -32002;
};

/// Longest line the agent may send, in bytes (its biggest message).
pub const max_line = 16 << 20;
/// Most bytes waiting to be written: an agent that stops reading past it
/// is given up.
pub const max_out = 64 << 20;
/// Most bytes read in one `readable`: an agent that never stops writing
/// still lets frames be drawn.
pub const max_read = 4 << 20;
/// Most of swala's requests waiting for an answer.
pub const max_pending = 1024;
/// Most of the agent's requests waiting for swala's answer: past it,
/// refused.
pub const max_asked = 64;
/// Longest request id or session id, in bytes.
pub const max_id = 128;
/// Deepest nesting of arrays and objects a message may have.
pub const max_depth = 64;
/// Most sign-in methods kept, and the longest of their texts.
pub const max_auth = 16;
pub const max_text = 256;
/// Why a session ended badly, in words (`Heard.gone`).
pub const max_why = 160;
/// How long `initialize` (Node and npx start slowly) and any other
/// request but a prompt may take, in milliseconds. A prompt has none.
pub const initialize_ms = 30_000;
pub const request_ms = 60_000;

/// What came in, in the caller's arena.
pub const Heard = union(enum) {
    /// `initialize` answered: sessions go.
    ready: struct { caps: Caps, auth: []const AuthMethod, agent: []const u8 = "" },
    /// `session/new` answered (`id` the new session's) or `session/load`
    /// (`id` empty: the one asked for). `result` as sent (modes, options).
    session: struct { request: u64, id: []const u8, result: std.json.Value },
    /// A prompt's turn is over.
    turn_ended: struct { request: u64, stop: StopReason },
    /// `authenticate` or `set_mode` done.
    answered: struct { request: u64, call: Call },
    /// A request refused: `code` -32000 asks for sign-in first.
    failed: struct { request: u64, call: Call, code: i64, message: []const u8 },
    /// A request not answered in its time: given up, its answer dropped
    /// if it comes later.
    timed_out: struct { request: u64, call: Call },
    /// `session/update`: `update` as sent (`acp/Thread.zig` reads it).
    update: struct { session: []const u8, update: std.json.Value },
    /// The agent asks: answer `token` with `answer` or `refuse`.
    asked: struct { token: u64, method: Method, session: []const u8, params: std.json.Value },
    /// Closed: the agent went away, broke the protocol or didn't answer
    /// `initialize`; why, in words.
    gone: []const u8,
};

const Pending = struct {
    call: Call,
    /// 0: none (a prompt).
    timeout_ms: u32,
    /// When `tick` first saw it: its time counts from there.
    since: ?i64 = null,
};

/// An agent's request waiting for swala's answer: its id as JSON, given
/// back as it came.
const Asked = struct {
    id_buf: [max_id + 2]u8,
    id_len: u8,
    method: Method,
    session_buf: [max_id]u8,
    session_len: u8,

    fn id(a: *const Asked) []const u8 {
        return a.id_buf[0..a.id_len];
    }
    fn session(a: *const Asked) []const u8 {
        return a.session_buf[0..a.session_len];
    }
};

gpa: std.mem.Allocator,
state: State = .dead,
pid: ?linux.pid_t = null,
to: i32 = -1,
from: i32 = -1,
/// What the agent wrote: whole lines handled, the rest waits.
in: std.ArrayList(u8) = .empty,
/// Bytes of `in` looked through for a newline already.
scanned: usize = 0,
out: std.ArrayList(u8) = .empty,
/// Bytes of `out` already written.
written: usize = 0,
next_id: u64 = 1,
pending: std.AutoArrayHashMapUnmanaged(u64, Pending) = .empty,
asked: std.AutoArrayHashMapUnmanaged(u64, Asked) = .empty,
next_token: u64 = 1,
caps: Caps = .{},
/// How the session ended, to be told by the next `readable` or `tick`.
told: bool = false,
why_buf: [max_why]u8 = undefined,
why_len: usize = 0,
/// `max_out`; less in tests.
out_limit: usize = max_out,
/// What `initialize` offers the agent: files read and written, and
/// terminals, through swala. Off until the caller answers those
/// requests (#515, #516); an agent doesn't ask for what isn't offered.
offer_fs: bool = true,
offer_terminal: bool = true,
/// The agent's stderr when piped, -1 otherwise; what it wrote, read by
/// `readErrors`, waits in `errors` to be taken.
err: i32 = -1,
errors: std.ArrayList(u8) = .empty,

pub fn init(gpa: std.mem.Allocator) Client {
    return .{ .gpa = gpa };
}

/// Frees everything; the agent is killed if it still runs.
pub fn deinit(c: *Client) void {
    c.close();
    c.in.deinit(c.gpa);
    c.out.deinit(c.gpa);
    c.pending.deinit(c.gpa);
    c.asked.deinit(c.gpa);
    c.errors.deinit(c.gpa);
    c.* = undefined;
}

/// Starts the agent `argv` through `launcher` and sends `initialize`.
pub fn start(c: *Client, launcher: Launch, argv: []const []const u8) (LaunchError || error{OutOfMemory})!void {
    std.debug.assert(c.state == .dead);
    ignoreSigpipe();
    const p = try launcher.call(launcher.ctx, argv, launcher.tool);
    c.in.clearRetainingCapacity();
    c.scanned = 0;
    c.out.clearRetainingCapacity();
    c.written = 0;
    c.pending.clearRetainingCapacity();
    c.asked.clearRetainingCapacity();
    c.caps = .{};
    c.told = false;
    c.why_len = 0;
    c.pid = p.pid;
    c.to = p.to_server;
    c.from = p.from_server;
    c.err = p.errors;
    c.state = .initializing;
    _ = c.send(.initialize, .{
        .protocolVersion = protocol_version,
        .clientCapabilities = .{ .fs = .{ .readTextFile = c.offer_fs, .writeTextFile = c.offer_fs }, .terminal = c.offer_terminal },
        .clientInfo = .{ .name = "swala", .title = "swala", .version = @import("build_options").version },
    }, initialize_ms) catch |e| switch (e) {
        error.OutOfMemory => {
            c.close();
            return error.OutOfMemory;
        },
        error.NotReady => {}, // gone already: told
        error.TooMany => unreachable, // the first request
    };
}

pub const RequestError = error{
    OutOfMemory,
    /// `max_pending` requests wait already.
    TooMany,
    /// No session, or `initialize` not answered yet.
    NotReady,
};

/// Signs in with the agent's method `method_id` (`Heard.answered`).
pub fn authenticate(c: *Client, method_id: []const u8) RequestError!u64 {
    return c.request(.authenticate, .{ .methodId = method_id }, request_ms);
}

/// A new session working in `cwd` (absolute): `Heard.session`.
pub fn newSession(c: *Client, cwd: []const u8) RequestError!u64 {
    // ponytail: no MCP servers handed over (#508: swala's own, later).
    return c.request(.new_session, .{ .cwd = cwd, .mcpServers = [0]u8{} }, request_ms);
}

/// Reopens session `id` in `cwd` (only when `caps.load_session`): its
/// history comes as `Heard.update`s, then `Heard.session`.
pub fn loadSession(c: *Client, id: []const u8, cwd: []const u8) RequestError!u64 {
    return c.request(.load_session, .{ .sessionId = id, .cwd = cwd, .mcpServers = [0]u8{} }, request_ms);
}

/// A turn: `blocks` (any JSON-able list of ACP content blocks) sent to
/// `session`; `Heard.turn_ended` when it's over, with no time limit.
pub fn prompt(c: *Client, session: []const u8, blocks: anytype) RequestError!u64 {
    return c.request(.prompt, .{ .sessionId = session, .prompt = blocks }, 0);
}

/// Switches `session` to the agent's mode `mode` (`Heard.answered`).
pub fn setMode(c: *Client, session: []const u8, mode: []const u8) RequestError!u64 {
    return c.request(.set_mode, .{ .sessionId = session, .modeId = mode }, request_ms);
}

/// Asks the agent to stop `session`'s turn (it answers the prompt with
/// `cancelled`); every permission it waits on in that session answered
/// `cancelled` now, as ACP requires. How many were.
pub fn cancel(c: *Client, session: []const u8) error{OutOfMemory}!usize {
    if (c.state != .ready) return 0;
    try c.notify("session/cancel", .{ .sessionId = session });
    var n: usize = 0;
    var i: usize = 0;
    while (i < c.asked.count()) {
        const a = &c.asked.values()[i];
        if (a.method == .request_permission and std.mem.eql(u8, a.session(), session)) {
            const token = c.asked.keys()[i];
            try c.answer(token, .{ .outcome = .{ .outcome = "cancelled" } });
            n += 1;
            continue; // answered: removed at `i`
        }
        i += 1;
    }
    return n;
}

/// Whether the agent's request `token` still waits for an answer.
pub fn waiting(c: *const Client, token: u64) bool {
    return c.asked.contains(token);
}

/// Answers the agent's request `token` with `result` (any JSON-able
/// value). Nothing when it's answered already or the session is over.
pub fn answer(c: *Client, token: u64, result: anytype) error{OutOfMemory}!void {
    const kv = c.asked.get(token) orelse return;
    var body: std.Io.Writer.Allocating = .init(c.gpa);
    defer body.deinit();
    const w = &body.writer;
    w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":", .{kv.id()}) catch return error.OutOfMemory;
    std.json.Stringify.value(result, .{ .emit_null_optional_fields = false }, w) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    try c.queue(body.written());
    _ = c.asked.orderedRemove(token);
}

/// Refuses the agent's request `token`, `message` its words.
pub fn refuse(c: *Client, token: u64, err_code: i64, message: []const u8) error{OutOfMemory}!void {
    const kv = c.asked.get(token) orelse return;
    try c.refuseId(kv.id(), err_code, message);
    _ = c.asked.orderedRemove(token);
}

fn refuseId(c: *Client, id: []const u8, err_code: i64, message: []const u8) error{OutOfMemory}!void {
    var body: std.Io.Writer.Allocating = .init(c.gpa);
    defer body.deinit();
    const w = &body.writer;
    w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":", .{id}) catch return error.OutOfMemory;
    std.json.Stringify.value(.{ .code = err_code, .message = message }, .{}, w) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    try c.queue(body.written());
}

/// Whether output waits to be written: watch the agent's input.
pub fn wantsWrite(c: *const Client) bool {
    return c.state != .dead and c.written < c.out.items.len;
}

/// Each frame, with the time in milliseconds: requests past their time
/// given up, and how the session ended told.
pub fn tick(c: *Client, now_ms: i64, out: *std.ArrayList(Heard), arena: std.mem.Allocator) error{OutOfMemory}!void {
    defer c.tell(arena, out) catch {};
    // A line left by running out of memory (`take`), handled again.
    if (c.state != .dead and c.scanned < c.in.items.len) try c.take(arena, "", out);
    var i: usize = 0;
    while (i < c.pending.count()) {
        const id = c.pending.keys()[i];
        const p = &c.pending.values()[i];
        const since = p.since orelse now_ms;
        p.since = since;
        if (p.timeout_ms == 0 or now_ms - since <= p.timeout_ms) {
            i += 1;
            continue;
        }
        const call = p.call;
        const timeout_ms = p.timeout_ms;
        if (call == .initialize) return c.finish("the agent didn't answer initialize in time");
        // Room first: out of memory keeps it waiting, given up next frame.
        try out.ensureUnusedCapacity(arena, 1);
        c.pending.orderedRemoveAt(i);
        log.info("{s} ({d}) not answered in {d} ms; given up", .{ call.method(), id, timeout_ms });
        out.appendAssumeCapacity(.{ .timed_out = .{ .request = id, .call = call } });
    }
}

/// Reads what the agent wrote, to where it would block (at most
/// `max_read`), and adds what it means to `out` (in `arena`).
pub fn readable(c: *Client, arena: std.mem.Allocator, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    defer c.tell(arena, out) catch {};
    if (c.state == .dead) return;
    var buf: [64 << 10]u8 = undefined;
    var total: usize = 0;
    while (total < max_read) {
        // Room first: bytes out of the pipe must never be lost to memory.
        try c.in.ensureUnusedCapacity(c.gpa, buf.len);
        const rc = linux.read(c.from, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN => break,
            .INTR => continue,
            else => |e| return c.finishFmt("reading the agent: {t}", .{e}),
        }
        if (rc == 0) return c.finish("the agent closed its output");
        total += rc;
        try c.take(arena, buf[0..rc], out);
        if (c.state == .dead) return;
    }
}

/// `bytes` as read from the agent: split into lines, each handled.
pub fn take(c: *Client, arena: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    try c.in.appendSlice(c.gpa, bytes);
    var from: usize = 0;
    defer {
        // What was handled dropped from the front.
        const left = c.in.items.len - from;
        std.mem.copyForwards(u8, c.in.items[0..left], c.in.items[from..]);
        c.in.shrinkRetainingCapacity(left);
        c.scanned -|= from;
    }
    while (c.state != .dead) {
        const nl = std.mem.indexOfScalarPos(u8, c.in.items, @max(from, c.scanned), '\n') orelse {
            c.scanned = c.in.items.len;
            if (c.in.items.len - from > max_line) c.finish("the agent sent a line too long");
            return;
        };
        const line = std.mem.trimEnd(u8, c.in.items[from..nl], "\r");
        if (line.len > max_line) return c.finish("the agent sent a line too long");
        // Out of memory leaves the line where it was: `tick` takes it again.
        if (std.mem.trim(u8, line, " \t").len > 0) try c.handle(arena, line, out);
        from = nl + 1;
        c.scanned = from;
    }
}

/// Writes what waits, to where it would block. An agent gone, or one
/// taking none of it while past `out_limit` waits, ends the session.
pub fn writable(c: *Client) void {
    const from = c.written;
    while (c.state != .dead and c.written < c.out.items.len) {
        const left = c.out.items[c.written..];
        const rc = linux.write(c.to, left.ptr, left.len);
        switch (linux.errno(rc)) {
            .SUCCESS => c.written += rc,
            .AGAIN => break,
            .INTR => continue,
            else => |e| return c.finishFmt("writing to the agent: {t}", .{e}),
        }
    }
    if (c.written == c.out.items.len) {
        c.out.clearRetainingCapacity();
        c.written = 0;
    } else if (c.written == from and c.out.items.len - c.written > c.out_limit) {
        c.finishFmt("the agent stopped reading ({d} bytes waiting)", .{c.out.items.len - c.written});
    }
}

/// Closes the session without a word: the agent killed. Nothing is told.
pub fn close(c: *Client) void {
    // What it wrote last is kept for `errors`: why it went away.
    c.readErrors();
    if (c.err >= 0) _ = linux.close(c.err);
    c.err = -1;
    if (c.to >= 0) _ = linux.close(c.to);
    if (c.from >= 0) _ = linux.close(c.from);
    c.to = -1;
    c.from = -1;
    if (c.pid) |pid| {
        // ponytail: the agent alone, not what it started (`npx` wrappers'
        // children see stdin close); its own process group when #514 spawns.
        _ = linux.kill(pid, .KILL);
        var status: i32 = 0;
        while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    }
    c.pid = null;
    c.state = .dead;
    c.pending.clearRetainingCapacity();
    c.asked.clearRetainingCapacity();
    c.out.clearRetainingCapacity();
    c.written = 0;
}

/// Reads what the agent wrote to its stderr into `errors` (at most
/// `lsp.max_errors` waiting), without blocking.
pub fn readErrors(c: *Client) void {
    lsp.readErrorsFrom(c.gpa, &c.err, &c.errors);
}

/// Why the session ended badly ("" while it runs).
pub fn why(c: *const Client) []const u8 {
    return c.why_buf[0..c.why_len];
}

fn finish(c: *Client, text: []const u8) void {
    const kept = cut(text, max_why);
    @memcpy(c.why_buf[0..kept.len], kept);
    c.why_len = kept.len;
    log.warn("agent: {s}; stopped", .{text});
    c.close();
    c.told = true;
}

/// `text`'s first `n` bytes at most, never ending inside a character.
fn cut(text: []const u8, n: usize) []const u8 {
    if (text.len <= n) return text;
    var end = n;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn finishFmt(c: *Client, comptime fmt: []const u8, args: anytype) void {
    var buf: [max_why]u8 = undefined;
    c.finish(std.fmt.bufPrint(&buf, fmt, args) catch buf[0..]);
}

/// Tells how the session ended, once.
fn tell(c: *Client, arena: std.mem.Allocator, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    if (!c.told) return;
    try out.append(arena, .{ .gone = try arena.dupe(u8, c.why()) });
    c.told = false;
}

// --- what goes out

fn request(c: *Client, call: Call, params: anytype, timeout_ms: u32) RequestError!u64 {
    if (c.state != .ready) return error.NotReady;
    return c.send(call, params, timeout_ms);
}

fn send(c: *Client, call: Call, params: anytype, timeout_ms: u32) RequestError!u64 {
    if (c.state == .dead) return error.NotReady;
    if (c.pending.count() >= max_pending) return error.TooMany;
    try c.pending.ensureUnusedCapacity(c.gpa, 1);
    const id = c.next_id;
    var body: std.Io.Writer.Allocating = .init(c.gpa);
    defer body.deinit();
    std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .method = call.method(), .params = params }, .{ .emit_null_optional_fields = false }, &body.writer) catch return error.OutOfMemory;
    try c.queue(body.written());
    // Writing it found the agent gone: told by `tell`, nothing waits.
    if (c.state == .dead) return error.NotReady;
    c.next_id += 1;
    c.pending.putAssumeCapacity(id, .{ .call = call, .timeout_ms = timeout_ms });
    return id;
}

fn notify(c: *Client, method: []const u8, params: anytype) error{OutOfMemory}!void {
    var body: std.Io.Writer.Allocating = .init(c.gpa);
    defer body.deinit();
    std.json.Stringify.value(.{ .jsonrpc = "2.0", .method = method, .params = params }, .{ .emit_null_optional_fields = false }, &body.writer) catch return error.OutOfMemory;
    try c.queue(body.written());
}

/// `body` (one JSON message: Stringify escapes every newline) and its
/// line's end onto what goes out, then written as far as it goes.
fn queue(c: *Client, body: []const u8) error{OutOfMemory}!void {
    if (c.to < 0) return;
    std.debug.assert(std.mem.indexOfScalar(u8, body, '\n') == null);
    if (c.written > 0) {
        const left = c.out.items.len - c.written;
        std.mem.copyForwards(u8, c.out.items[0..left], c.out.items[c.written..]);
        c.out.shrinkRetainingCapacity(left);
        c.written = 0;
    }
    // One message past the limit goes, written as the agent takes it; more
    // behind what's past it is an agent not keeping up, however it trickles.
    if (c.out.items.len > c.out_limit)
        return c.finishFmt("the agent stopped reading ({d} bytes waiting)", .{c.out.items.len});
    try c.out.ensureUnusedCapacity(c.gpa, body.len + 1);
    c.out.appendSliceAssumeCapacity(body);
    c.out.appendAssumeCapacity('\n');
    c.writable();
}

// --- what comes in

fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string) x.string else null;
}

fn flag(v: std.json.Value, key: []const u8) bool {
    const x = get(v, key) orelse return false;
    return x == .bool and x.bool;
}

/// Whether `line`'s arrays and objects nest past `max`: std.json's parser
/// doesn't recurse, but what walks the value later may.
fn tooDeep(line: []const u8, max: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (line) |b| {
        if (in_string) {
            if (escaped) escaped = false else if (b == '\\') escaped = true else if (b == '"') in_string = false;
            continue;
        }
        switch (b) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > max) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// `text` cleaned to one printable line of at most `max_text` bytes.
fn oneLine(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return @import("../decorations.zig").clean(arena, text, max_text);
}

fn handle(c: *Client, arena: std.mem.Allocator, line: []const u8, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    if (tooDeep(line, max_depth)) return c.finish("the agent sent a message nested too deep");
    const msg = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return c.finish("the agent sent what isn't JSON"),
    };
    const version = str(msg, "jsonrpc") orelse "";
    if (msg != .object or !std.mem.eql(u8, version, "2.0")) return c.finish("the agent sent what isn't JSON-RPC 2.0");
    const id = get(msg, "id");
    if (str(msg, "method")) |method| {
        const params = get(msg, "params") orelse .null;
        if (id) |i| return c.agentRequest(arena, i, method, params, out);
        if (std.mem.eql(u8, method, "session/update")) {
            const session = str(params, "sessionId") orelse return log.debug("an update without a session; dropped", .{});
            const update = get(params, "update") orelse return log.debug("an update without one; dropped", .{});
            return out.append(arena, .{ .update = .{ .session = session, .update = update } });
        }
        // Another notification (an extension's, `$/cancel_request`): left alone.
        return log.debug("the agent's {s}; left alone", .{std.mem.sliceTo(method[0..@min(method.len, 48)], 0)});
    }
    const i = id orelse return c.finish("the agent sent a message that's neither a request nor an answer");
    return c.response(arena, i, msg, out);
}

fn agentRequest(c: *Client, arena: std.mem.Allocator, id: std.json.Value, method: []const u8, params: std.json.Value, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    // The id given back as it came: an integer or a short string.
    var a: Asked = .{ .id_buf = undefined, .id_len = 0, .method = undefined, .session_buf = undefined, .session_len = 0 };
    switch (id) {
        .integer => {},
        .string => |s| if (s.len > max_id) return c.finish("the agent sent a request id too long"),
        else => return c.finish("the agent sent a request whose id isn't a number or text"),
    }
    var w: std.Io.Writer = .fixed(&a.id_buf);
    std.json.Stringify.value(id, .{}, &w) catch return c.finish("the agent sent a request id swala can't give back");
    a.id_len = @intCast(w.end);
    const m = Method.of(method) orelse {
        log.info("the agent asked for {s}; refused", .{method[0..@min(method.len, 48)]});
        return c.refuseId(a.id(), code.method_not_found, "swala doesn't do this");
    };
    if (c.asked.count() >= max_asked) return c.refuseId(a.id(), code.internal, "too many requests waiting");
    const session = str(params, "sessionId") orelse return c.refuseId(a.id(), code.invalid_params, "no sessionId");
    if (session.len > max_id) return c.refuseId(a.id(), code.invalid_params, "sessionId too long");
    @memcpy(a.session_buf[0..session.len], session);
    a.session_len = @intCast(session.len);
    a.method = m;
    try out.ensureUnusedCapacity(arena, 1);
    try c.asked.ensureUnusedCapacity(c.gpa, 1);
    const token = c.next_token;
    c.next_token += 1;
    c.asked.putAssumeCapacity(token, a);
    out.appendAssumeCapacity(.{ .asked = .{ .token = token, .method = m, .session = session, .params = params } });
}

fn response(c: *Client, arena: std.mem.Allocator, id: std.json.Value, msg: std.json.Value, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    if (id != .integer or id.integer < 1) return log.debug("an answer to none of swala's; dropped", .{});
    const n: u64 = @intCast(id.integer);
    // Not waited for: given up already, or never asked.
    const call = (c.pending.get(n) orelse return log.debug("an answer to {d}, not waited for; dropped", .{n})).call;
    // All that can run out of memory done before the request is taken:
    // out of memory leaves it waiting and the line to be handled again.
    try out.ensureUnusedCapacity(arena, 1);
    try c.answered(arena, n, call, msg, out);
    // Taken only once handled (a session ended by it has none left).
    _ = c.pending.orderedRemove(n);
}

fn answered(c: *Client, arena: std.mem.Allocator, n: u64, call: Call, msg: std.json.Value, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    // JSON-RPC: exactly one of them.
    if ((get(msg, "result") == null) == (get(msg, "error") == null))
        return c.finish("the agent sent an answer with neither a result nor an error");
    if (get(msg, "error")) |e| {
        const err_code = if (get(e, "code")) |x| (if (x == .integer) x.integer else code.internal) else code.internal;
        const message = try oneLine(arena, str(e, "message") orelse "");
        if (call == .initialize) return c.finishFmt("the agent refused to start: {s}", .{cut(message, 100)});
        return out.appendAssumeCapacity(.{ .failed = .{ .request = n, .call = call, .code = err_code, .message = message } });
    }
    const result = get(msg, "result") orelse .null;
    switch (call) {
        .initialize => {
            const v = get(result, "protocolVersion") orelse .null;
            if (v != .integer or v.integer != protocol_version) {
                const said: i64 = if (v == .integer) v.integer else 0;
                return c.finishFmt("the agent speaks ACP version {d}; swala speaks {d}", .{ said, protocol_version });
            }
            const caps = get(result, "agentCapabilities") orelse .null;
            const pc = get(caps, "promptCapabilities") orelse .null;
            c.caps = .{
                .load_session = flag(caps, "loadSession"),
                .embedded_context = flag(pc, "embeddedContext"),
                .image = flag(pc, "image"),
                .audio = flag(pc, "audio"),
            };
            var auth: std.ArrayList(AuthMethod) = .empty;
            if (get(result, "authMethods")) |list| if (list == .array) for (list.array.items) |m| {
                if (auth.items.len == max_auth) break;
                const mid = str(m, "id") orelse continue;
                if (mid.len == 0 or mid.len > max_id) continue;
                try auth.append(arena, .{
                    .id = mid,
                    .name = try oneLine(arena, str(m, "name") orelse mid),
                    .description = try oneLine(arena, str(m, "description") orelse ""),
                    .terminal = std.mem.eql(u8, str(m, "type") orelse "", "terminal"),
                });
            };
            const info = get(result, "agentInfo") orelse .null;
            const agent = try oneLine(arena, str(info, "title") orelse str(info, "name") orelse "");
            c.state = .ready;
            return out.appendAssumeCapacity(.{ .ready = .{ .caps = c.caps, .auth = auth.items, .agent = agent } });
        },
        .new_session => {
            const sid = str(result, "sessionId") orelse "";
            if (sid.len == 0 or sid.len > max_id)
                return out.appendAssumeCapacity(.{ .failed = .{ .request = n, .call = call, .code = code.internal, .message = "the agent's session has no id swala can use" } });
            return out.appendAssumeCapacity(.{ .session = .{ .request = n, .id = sid, .result = result } });
        },
        .load_session => return out.appendAssumeCapacity(.{ .session = .{ .request = n, .id = "", .result = result } }),
        .prompt => {
            const reason = str(result, "stopReason") orelse "";
            const stop = std.meta.stringToEnum(StopReason, reason) orelse .other;
            return out.appendAssumeCapacity(.{ .turn_ended = .{ .request = n, .stop = if (stop == .other and reason.len == 0) .end_turn else stop } });
        },
        .authenticate, .set_mode => return out.appendAssumeCapacity(.{ .answered = .{ .request = n, .call = call } }),
    }
}

var old: linux.Sigaction = undefined;

/// A write to an agent gone is EPIPE, not a signal ending swala.
fn ignoreSigpipe() void {
    _ = linux.sigaction(.PIPE, null, &old);
    if (old.handler.handler != linux.SIG.DFL) return;
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ign, null);
}

// --- tests

const testing = std.testing;
const Fake = @import("../lsp/test_server.zig").Fake;

/// What a test's client and fake agent share.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    f: Fake,
    c: Client,
    heard: std.ArrayList(Heard) = .empty,
    now: i64 = 1000,

    fn init(r: *Rig) void {
        r.* = .{ .arena = .init(testing.allocator), .f = .init(testing.allocator), .c = .init(testing.allocator) };
        r.f.lines = true;
    }

    fn deinit(r: *Rig) void {
        r.c.deinit();
        r.f.deinit();
        r.arena.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    /// Bytes moved both ways until nothing moves.
    fn pump(r: *Rig) !void {
        var rounds: usize = 0;
        while (rounds < 10_000) : (rounds += 1) {
            r.f.flush();
            const before = .{ r.heard.items.len, r.f.queued.items.len, r.c.out.items.len - r.c.written, r.c.state };
            try r.c.readable(r.a(), &r.heard);
            r.c.writable();
            try r.c.tick(r.now, &r.heard, r.a());
            r.f.flush();
            const after = .{ r.heard.items.len, r.f.queued.items.len, r.c.out.items.len - r.c.written, r.c.state };
            if (std.meta.eql(before, after)) break;
        }
    }

    fn wait(r: *Rig, ms: i64) !void {
        r.now += ms;
        try r.pump();
    }

    fn send(r: *Rig, comptime fmt: []const u8, args: anytype) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), fmt, args));
        try r.pump();
    }

    /// The messages the client sent since last asked.
    fn sent(r: *Rig) ![]std.json.Value {
        return r.f.received();
    }

    /// The one message of `method` the client sent since last asked.
    fn one(r: *Rig, method: []const u8) !std.json.Value {
        const all = try r.f.named(try r.sent(), method);
        if (all.len != 1) return error.TestUnexpectedResult;
        return all[0];
    }

    fn idOf(m: std.json.Value) i64 {
        return get(m, "id").?.integer;
    }

    /// Answers request `m` with `result` (JSON).
    fn answerWith(r: *Rig, m: std.json.Value, result_: []const u8) !void {
        // Written over lines in a test: one line on the wire.
        const result = try std.mem.replaceOwned(u8, r.a(), result_, "\n", "");
        try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ idOf(m), result });
    }

    /// Started, `initialize` answered; a session made: its id.
    fn ready(r: *Rig) !void {
        try r.c.start(r.f.launch(), &.{"fake-agent"});
        try r.pump();
        try r.answerWith(try r.one("initialize"), "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}");
        if (r.c.state != .ready) return error.NotReady;
        _ = try r.c.newSession("/project");
        try r.pump();
        try r.answerWith(try r.one("session/new"), "{\"sessionId\":\"s1\"}");
    }

    fn last(r: *Rig) Heard {
        return r.heard.items[r.heard.items.len - 1];
    }
};

test "acp (#512): initialize as ACP 1 with files and terminals; the agent's capabilities and sign-in methods" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake-agent"});
    try r.pump();
    try testing.expectEqual(.initializing, r.c.state);
    const init_ = try r.one("initialize");
    try testing.expectEqualStrings("2.0", str(init_, "jsonrpc").?);
    const params = get(init_, "params").?;
    try testing.expectEqual(1, get(params, "protocolVersion").?.integer);
    const caps = get(params, "clientCapabilities").?;
    try testing.expect(flag(get(caps, "fs").?, "readTextFile") and flag(get(caps, "fs").?, "writeTextFile"));
    try testing.expect(flag(caps, "terminal"));
    try testing.expectEqualStrings("swala", str(get(params, "clientInfo").?, "name").?);
    // Nothing else before initialize is answered.
    try testing.expectError(error.NotReady, r.c.newSession("/project"));
    try r.answerWith(init_,
        \\{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"embeddedContext":true}},
        \\"agentInfo":{"name":"fake","title":"Fake\nAgent"},
        \\"authMethods":[{"id":"login","name":"Log\u0007 in","description":"with a browser"},{"name":"no id"},
        \\{"type":"terminal","id":"tui","name":"In a terminal","args":["--login"]}]}
    );
    try testing.expectEqual(.ready, r.c.state);
    const ready_ = r.last().ready;
    try testing.expect(ready_.caps.load_session and ready_.caps.embedded_context and !ready_.caps.image);
    try testing.expectEqualStrings("Fake Agent", ready_.agent);
    try testing.expectEqual(2, ready_.auth.len);
    try testing.expectEqualStrings("login", ready_.auth[0].id);
    try testing.expectEqualStrings("Log  in", ready_.auth[0].name);
    try testing.expect(!ready_.auth[0].terminal and ready_.auth[1].terminal);

    _ = try r.c.authenticate("login");
    try r.pump();
    const auth = try r.one("authenticate");
    try testing.expectEqualStrings("login", str(get(auth, "params").?, "methodId").?);
    try r.answerWith(auth, "{}");
    try testing.expectEqual(.authenticate, r.last().answered.call);
}

test "acp (#512): an agent of another protocol version, or refusing to start, ends it, said" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake-agent"});
    try r.pump();
    try r.answerWith(try r.one("initialize"), "{\"protocolVersion\":2}");
    try testing.expectEqual(.dead, r.c.state);
    try testing.expectEqualStrings("the agent speaks ACP version 2; swala speaks 1", r.last().gone);

    try r.c.start(r.f.launch(), &.{"fake-agent"});
    try r.pump();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"no API key\"}}}}", .{Rig.idOf(try r.one("initialize"))});
    try testing.expectEqualStrings("the agent refused to start: no API key", r.last().gone);
}

test "acp (#512): a session, a prompt's updates in order, its end; two lines in one read, one across reads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready();
    const s = r.last().session;
    try testing.expectEqualStrings("s1", s.id);
    try testing.expectEqualStrings("/project", str(get((try r.f.named(r.f.seen.items, "session/new"))[0], "params").?, "cwd").?);

    const turn = try r.c.prompt("s1", [_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = "hi" }});
    try r.pump();
    const p = try r.one("session/prompt");
    try testing.expectEqual(@as(i64, @intCast(turn)), Rig.idOf(p));
    try testing.expectEqualStrings("hi", str(get(get(p, "params").?, "prompt").?.array.items[0], "text").?);
    const before = r.heard.items.len;
    // Three updates and the answer: the first two in one write, the third
    // split across two.
    try r.f.sendRaw(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"he"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Read"}}}
        \\{"jsonrpc":"2.0","method":"session/upd
    );
    try r.pump();
    try testing.expectEqual(before + 2, r.heard.items.len);
    try r.f.sendRaw("ate\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"t1\",\"status\":\"completed\"}}}\r\n\n");
    try r.pump();
    try r.answerWith(p, "{\"stopReason\":\"end_turn\"}");
    const got = r.heard.items[before..];
    try testing.expectEqual(4, got.len);
    try testing.expectEqualStrings("agent_message_chunk", str(got[0].update.update, "sessionUpdate").?);
    try testing.expectEqualStrings("tool_call", str(got[1].update.update, "sessionUpdate").?);
    try testing.expectEqualStrings("tool_call_update", str(got[2].update.update, "sessionUpdate").?);
    try testing.expectEqualStrings("s1", got[2].update.session);
    try testing.expectEqual(turn, got[3].turn_ended.request);
    try testing.expectEqual(.end_turn, got[3].turn_ended.stop);

    // A prompt never times out.
    _ = try r.c.prompt("s1", [0]u8{});
    try r.wait(10 * request_ms);
    try testing.expect(r.last() != .timed_out);
    try testing.expectEqual(.ready, r.c.state);
}

test "acp (#512): cancel tells the agent and answers its permission questions cancelled; the turn ends cancelled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready();
    const turn = try r.c.prompt("s1", [0]u8{});
    try r.pump();
    const p = try r.one("session/prompt");
    // Two questions in one write: this session's, and another's.
    try r.f.sendRaw(
        \\{"jsonrpc":"2.0","id":"q-1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[{"optionId":"ok","name":"Allow","kind":"allow_once"}]}}
        \\{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{"sessionId":"s2","toolCall":{"toolCallId":"t2"},"options":[]}}
        \\
    );
    try r.pump();
    const q1 = r.heard.items[r.heard.items.len - 2].asked;
    const q2 = r.last().asked;
    try testing.expectEqual(.request_permission, q1.method);
    try testing.expectEqualStrings("s1", q1.session);
    try testing.expectEqualStrings("ok", str(get(q1.params, "options").?.array.items[0], "optionId").?);

    try testing.expectEqual(1, try r.c.cancel("s1"));
    try r.pump();
    const sent = try r.sent();
    try testing.expectEqual(2, sent.len);
    try testing.expectEqualStrings("session/cancel", str(sent[0], "method").?);
    try testing.expect(get(sent[0], "id") == null);
    try testing.expectEqualStrings("s1", str(get(sent[0], "params").?, "sessionId").?);
    try testing.expectEqualStrings("q-1", str(sent[1], "id").?);
    try testing.expectEqualStrings("cancelled", str(get(get(sent[1], "result").?, "outcome").?, "outcome").?);
    try testing.expect(!r.c.waiting(q1.token) and r.c.waiting(q2.token));
    // Answering it again sends nothing.
    try r.c.answer(q1.token, .{ .outcome = .{ .outcome = "selected", .optionId = "ok" } });
    try r.pump();
    try testing.expectEqual(0, (try r.sent()).len);

    try r.answerWith(p, "{\"stopReason\":\"cancelled\"}");
    try testing.expectEqual(turn, r.last().turn_ended.request);
    try testing.expectEqual(.cancelled, r.last().turn_ended.stop);
    // The other session's still waits; answered with its own id.
    try r.c.answer(q2.token, .{ .outcome = .{ .outcome = "selected", .optionId = "x" } });
    try r.pump();
    const a2 = (try r.sent())[0];
    try testing.expectEqual(9, get(a2, "id").?.integer);
    try testing.expectEqualStrings("x", str(get(get(a2, "result").?, "outcome").?, "optionId").?);
}

test "acp (#512): the agent's requests heard and answered; others refused; a refused request said with its code" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready();
    try r.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"fs/read_text_file","params":{{"sessionId":"s1","path":"/project/a.zig","line":2,"limit":5}}}}
    , .{});
    const q = r.last().asked;
    try testing.expectEqual(.read_text_file, q.method);
    try testing.expectEqual(2, get(q.params, "line").?.integer);
    try r.c.answer(q.token, .{ .content = "x\ny" });
    try r.pump();
    const ans = (try r.sent())[0];
    try testing.expectEqual(3, get(ans, "id").?.integer);
    try testing.expectEqualStrings("x\ny", str(get(ans, "result").?, "content").?);

    // Each kind swala hears.
    for (Method.names, 0..) |name, i| {
        try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{{\"sessionId\":\"s1\"}}}}", .{ 100 + i, name });
        try testing.expectEqual(@as(Method, @fromBackingInt(@intCast(i))), r.last().asked.method);
        try r.c.refuse(r.last().asked.token, code.not_found, "no");
    }
    _ = try r.sent();

    // An unknown method, one without a session: refused, nothing heard.
    const n = r.heard.items.len;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"_fake/thing\",\"params\":{{}}}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"fs/write_text_file\",\"params\":{{\"path\":\"/x\"}}}}", .{});
    // An unknown notification: left alone.
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"_fake/note\",\"params\":{{}}}}", .{});
    try testing.expectEqual(n, r.heard.items.len);
    const refused = try r.sent();
    try testing.expectEqual(2, refused.len);
    try testing.expectEqual(code.method_not_found, get(get(refused[0], "error").?, "code").?.integer);
    try testing.expectEqual(code.invalid_params, get(get(refused[1], "error").?, "code").?.integer);

    // Past max_asked waiting: refused.
    for (0..max_asked + 1) |i| try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"terminal/output\",\"params\":{{\"sessionId\":\"s1\"}}}}", .{200 + i}));
    try r.pump();
    try testing.expectEqual(max_asked, r.c.asked.count());
    const over = try r.sent();
    try testing.expectEqual(1, over.len);
    try testing.expectEqual(200 + max_asked, get(over[0], "id").?.integer);

    // A refused request: its code and words, one line.
    const set = try r.c.setMode("s1", "plan");
    try r.pump();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"sign in\\nfirst\"}}}}", .{Rig.idOf(try r.one("session/set_mode"))});
    const f = r.last().failed;
    try testing.expectEqual(set, f.request);
    try testing.expectEqual(.set_mode, f.call);
    try testing.expectEqual(code.auth_required, f.code);
    try testing.expectEqualStrings("sign in first", f.message);
}

test "acp (#512): an agent that never answers: requests given up and their late answers dropped; initialize ends it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready();
    const asked = try r.c.newSession("/project");
    try r.pump();
    const m = try r.one("session/new");
    try r.wait(request_ms + 1);
    try testing.expectEqual(asked, r.last().timed_out.request);
    try testing.expectEqual(.new_session, r.last().timed_out.call);
    const n = r.heard.items.len;
    try r.answerWith(m, "{\"sessionId\":\"late\"}");
    try testing.expectEqual(n, r.heard.items.len);

    r.c.close();
    try r.c.start(r.f.launch(), &.{"fake-agent"});
    try r.pump();
    try r.wait(initialize_ms + 1);
    try testing.expectEqual(.dead, r.c.state);
    try testing.expectEqualStrings("the agent didn't answer initialize in time", r.last().gone);
}

test "acp (#512): what isn't ACP ends the session, said, never swala; so does the agent going away or not reading" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const xs: [max_id + 1]u8 = @splat('x');
    const opens: [max_depth + 1]u8 = @splat('[');
    const closes: [max_depth + 1]u8 = @splat(']');
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "not json\n", "the agent sent what isn't JSON" },
        .{ "[1,2]\n", "the agent sent what isn't JSON-RPC 2.0" },
        .{ "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}\n", "the agent sent what isn't JSON-RPC 2.0" },
        .{ "{\"jsonrpc\":\"2.0\"}\n", "the agent sent a message that's neither a request nor an answer" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":{\"a\":1},\"method\":\"fs/read_text_file\"}\n", "the agent sent a request whose id isn't a number or text" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"" ++ &xs ++ "\",\"method\":\"fs/read_text_file\"}\n", "the agent sent a request id too long" },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":" ++ &opens ++ &closes ++ "}\n", "the agent sent a message nested too deep" },
    };
    for (cases) |case| {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        try r.f.sendRaw(case[0]);
        try r.pump();
        try testing.expectEqual(.dead, r.c.state);
        try testing.expectEqualStrings(case[1], r.last().gone);
    }
    // Brackets inside a string don't count as nesting.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"_x\",\"params\":\"{s}\\\"\"}}", .{&opens ++ "[[[["});
        try testing.expectEqual(.ready, r.c.state);
    }
    // A line past max_line, with no end yet.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        var out: std.ArrayList(Heard) = .empty;
        const big = try r.a().alloc(u8, max_line + 1);
        @memset(big, ' ');
        try r.c.take(r.a(), big, &out);
        try testing.expectEqual(.dead, r.c.state);
        try testing.expectEqualStrings("the agent sent a line too long", r.c.why());
    }
    // The agent gone.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        r.f.closeOut();
        try r.pump();
        try testing.expectEqualStrings("the agent closed its output", r.last().gone);
    }
    // The agent not reading.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        r.c.out_limit = 1 << 10;
        r.f.deaf = true;
        const big = try r.a().alloc(u8, 256 << 10);
        @memset(big, 'x');
        _ = r.c.prompt("s1", [_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = big }}) catch {};
        try r.pump();
        try testing.expectEqual(.dead, r.c.state);
        try testing.expect(std.mem.startsWith(u8, r.c.why(), "the agent stopped reading"));
    }
}

test "acp (#512): a large message to an agent that reads isn't the agent not reading; a write to one gone fails the request, once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    // Past the limit, but the agent takes it as it comes.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        r.c.out_limit = 1 << 10;
        const big = try r.a().alloc(u8, 256 << 10);
        @memset(big, 'x');
        _ = try r.c.prompt("s1", [_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = big }});
        try testing.expectEqual(.ready, r.c.state);
        while (r.c.wantsWrite()) {
            _ = try r.f.drain();
            r.c.writable();
        }
        try testing.expectEqual(.ready, r.c.state);
        _ = try r.one("session/prompt");
    }
    // An agent taking a little at a time while more is queued behind what's
    // past the limit: not reading, though each write moves.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        r.c.out_limit = 1 << 10;
        const big = try r.a().alloc(u8, 256 << 10);
        @memset(big, 'x');
        const Block = struct { type: []const u8, text: []const u8 };
        _ = try r.c.prompt("s1", [_]Block{.{ .type = "text", .text = big }});
        var some: [16 << 10]u8 = undefined;
        _ = linux.read(r.f.in, &some, some.len);
        _ = r.c.prompt("s1", [_]Block{.{ .type = "text", .text = "more" }}) catch {};
        try testing.expectEqual(.dead, r.c.state);
        try testing.expect(std.mem.startsWith(u8, r.c.why(), "the agent stopped reading"));
    }
    // The agent gone before the request is written: refused, and the end told once.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready();
        r.f.closeIn();
        try testing.expectError(error.NotReady, r.c.setMode("s1", "ask"));
        try testing.expectEqual(0, r.c.pending.count());
        const before = r.heard.items.len;
        try r.wait(request_ms + 1);
        var gone: usize = 0;
        for (r.heard.items[before..]) |h| switch (h) {
            .gone => gone += 1,
            .timed_out => return error.TestUnexpectedResult,
            else => {},
        };
        try testing.expectEqual(1, gone);
    }
    // Why it ended cut at a character, never inside one.
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.c.start(r.f.launch(), &.{"fake-agent"});
        try r.pump();
        const as: [99]u8 = @splat('a');
        try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":1,\"message\":\"{s}\u{e9}\"}}}}", .{ Rig.idOf(try r.one("initialize")), &as });
        try testing.expect(std.unicode.utf8ValidateSlice(r.last().gone));
    }
}

test "acp (#512): an answer with neither a result nor an error isn't taken for success: it ends the session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready();
    _ = try r.c.setMode("s1", "ask");
    try r.pump();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d}}}", .{Rig.idOf(try r.one("session/set_mode"))});
    for (r.heard.items) |h| if (h == .answered) return error.TestUnexpectedResult;
    try testing.expectEqualStrings("the agent sent an answer with neither a result nor an error", r.last().gone);
}

test "acp (#512): out of memory taking an answer or giving up a request loses nothing: it still waits, handled again" {
    const lines = [_]struct { Call, []const u8 }{
        .{ .prompt, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"stopReason\":\"end_turn\"}}\n" },
        .{ .initialize, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"authMethods\":[{\"id\":\"a\",\"name\":\"A\"}],\"agentInfo\":{\"name\":\"x\"}}}\n" },
        .{ .new_session, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":5,\"message\":\"no\"}}\n" },
    };
    for (lines) |case| {
        var fail_at: usize = 0;
        while (true) : (fail_at += 1) {
            var c: Client = .init(testing.allocator);
            defer c.deinit();
            c.state = if (case[0] == .initialize) .initializing else .ready;
            try c.pending.put(testing.allocator, 1, .{ .call = case[0], .timeout_ms = 0 });
            // Each allocation reaches the failing allocator (an arena's
            // chunks would hide most of them).
            var backing: std.heap.ArenaAllocator = .init(testing.allocator);
            defer backing.deinit();
            var failing: std.testing.FailingAllocator = .init(backing.allocator(), .{ .fail_index = fail_at });
            var good: std.heap.ArenaAllocator = .init(testing.allocator);
            defer good.deinit();
            var out: std.ArrayList(Heard) = .empty;
            if (c.take(failing.allocator(), case[1], &out)) |_| {
                try testing.expectEqual(1, out.items.len);
                break;
            } else |_| {
                try testing.expect(c.pending.contains(1));
                try testing.expect(c.state != .ready or case[0] != .initialize);
                var again: std.ArrayList(Heard) = .empty;
                try c.tick(0, &again, good.allocator());
                try testing.expectEqual(1, again.items.len);
                try testing.expect(!c.pending.contains(1));
            }
        }
    }
    // Giving up: the request kept until it's told.
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var c: Client = .init(testing.allocator);
        defer c.deinit();
        c.state = .ready;
        try c.pending.put(testing.allocator, 1, .{ .call = .set_mode, .timeout_ms = 10, .since = 0 });
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_at });
        var bad: std.heap.ArenaAllocator = .init(failing.allocator());
        defer bad.deinit();
        var out: std.ArrayList(Heard) = .empty;
        if (c.tick(100, &out, bad.allocator())) |_| {
            try testing.expectEqual(.timed_out, std.meta.activeTag(out.items[0]));
            break;
        } else |_| try testing.expect(c.pending.contains(1));
    }
}

/// A session as an agent might send it, for the tests below.
const recorded =
    \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"authMethods":[{"id":"a","name":"A"}]}}
    \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}
    \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}
    \\{"jsonrpc":"2.0","id":"p","method":"session/request_permission","params":{"sessionId":"s1","options":[]}}
    \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
    \\
;

/// A client as if `initialize`, `session/new` and a prompt were sent
/// (nothing written: no agent), `bytes` taken.
fn takeRecorded(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var c: Client = .init(gpa);
    defer c.deinit();
    c.state = .initializing;
    try c.pending.put(gpa, 1, .{ .call = .initialize, .timeout_ms = initialize_ms });
    try c.pending.put(gpa, 2, .{ .call = .new_session, .timeout_ms = request_ms });
    try c.pending.put(gpa, 3, .{ .call = .prompt, .timeout_ms = 0 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: std.ArrayList(Heard) = .empty;
    try c.take(arena.allocator(), bytes, &out);
    _ = try c.cancel("s1");
}

test "acp (#512): a recorded session taken whole, and out of memory at every allocation: no leak" {
    try takeRecorded(testing.allocator, recorded);
    try testing.checkAllAllocationFailures(testing.allocator, takeRecorded, .{recorded});
}

test "acp (#512): every prefix and byte flip of a recorded session taken without a crash or a leak" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var buf: [recorded.len]u8 = undefined;
    for (0..recorded.len + 1) |cut_at| try takeRecorded(testing.allocator, recorded[0..cut_at]);
    for (0..recorded.len) |flip| for ([_]u8{ 0x20, 0x01, 0x80 }) |bit| {
        @memcpy(&buf, recorded);
        buf[flip] ^= bit;
        try takeRecorded(testing.allocator, &buf);
    };
}
