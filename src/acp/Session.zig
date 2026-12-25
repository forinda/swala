// SPDX-License-Identifier: MIT
//! One composer session (#514, E15 #508), headless: an agent started
//! through `Client.zig`, a session opened at the folder's root, its
//! updates kept in a `Thread.zig`, its permission questions waiting for
//! the person, its sign-in methods offered when it asks for one, how it
//! ended said. The view (`view/composing.zig`) draws it and asks.
//!
//! Lifecycle: `start` sends `initialize`; once answered, `session/new`
//! at `cwd`; an "authentication required" answer (-32000) to that waits
//! in `signing_in` for `authenticate`, then asks again. `send` a prompt,
//! `cancel` a turn (its waiting permissions answered `cancelled`).
//! Files and terminals aren't offered yet (#515, #516): requests for
//! them are refused. https://agentclientprotocol.com/protocol/v1/overview

const std = @import("std");
const Client = @import("Client.zig");
const Thread = @import("Thread.zig");
const clean = @import("../decorations.zig").clean;
const log = std.log.scoped(.acp);

const Session = @This();

pub const State = enum {
    /// Not started, or ended (`why` says how).
    idle,
    /// `initialize` sent.
    starting,
    /// The agent wants sign-in first: `auth` lists how.
    signing_in,
    /// `session/new` sent.
    opening,
    /// A session open, no turn running.
    ready,
    /// A prompt's turn running.
    prompting,
};

/// What happened that the view says, taken by `takeSaid`.
pub const Said = union(enum) {
    /// The session opened.
    opened,
    /// A turn ended (how).
    turn_ended: Client.StopReason,
    /// A request refused or not answered, in words.
    failed: []const u8,
    /// The agent went away (why); `start` again to go on.
    ended: []const u8,
};

/// One of a permission question's options, as the agent gives it.
pub const Option = struct {
    id: []const u8,
    name: []const u8,
    /// allow_once, allow_always, reject_once, reject_always (or other).
    kind: []const u8,
};

/// A permission question waiting for the person.
pub const Permission = struct {
    token: u64,
    /// The tool call it's about (`toolCallId`; its card in `thread`).
    tool_id: []const u8 = "",
    /// The tool call it's about, one line.
    title: []const u8,
    options: []const Option,
    arena: std.heap.ArenaAllocator,
};

/// A mode the agent offers (`session/new`'s `modes`).
pub const Mode = struct { id: []const u8, name: []const u8 };

/// Permission questions waiting at once, at most; past it refused.
pub const max_permissions = 16;
/// Options one question shows, at most.
pub const max_options = 8;
/// Modes kept, at most.
pub const max_modes = 16;
/// Notices waiting for the view, at most (the oldest dropped).
pub const max_said = 32;
/// A prompt's text, at most.
pub const max_prompt = 1 << 20;

gpa: std.mem.Allocator,
client: Client,
thread: Thread,
state: State = .idle,
/// The folder the session works in, absolute.
cwd: std.ArrayList(u8) = .empty,
/// The agent's name in words (the composer's title, else what
/// `initialize` said).
title: std.ArrayList(u8) = .empty,
session_id: std.ArrayList(u8) = .empty,
/// Sign-in methods from `initialize`, in `auth_arena`.
auth: []const Client.AuthMethod = &.{},
auth_arena: std.heap.ArenaAllocator,
/// Modes, in `modes_arena`; the current one is the thread's
/// (`currentMode`).
modes: []const Mode = &.{},
modes_arena: std.heap.ArenaAllocator,
/// A mode switch asked for, made the current one only once the agent
/// answers it (`set_mode`'s request).
mode_req: ?u64 = null,
mode_want: [Thread.max_id]u8 = undefined,
mode_want_len: usize = 0,
permissions: std.ArrayList(Permission) = .empty,
said: std.ArrayList(Said) = .empty,
said_arena: std.heap.ArenaAllocator,
/// The running prompt's request.
prompt_req: ?u64 = null,
/// Offer the agent swala's files (#515): its reads and writes come up
/// as `FileAsk`s (`takeFileAsk`) for the caller to answer. Set before
/// `start`.
fs: bool = false,
/// The agent's file reads and writes waiting, oldest first.
file_asks: std.ArrayList(FileAsk) = .empty,
/// Offer the agent terminals (#516): its `terminal/*` requests come up
/// as `TermAsk`s (`takeTermAsk`). Set before `start`.
terminals: bool = false,
term_asks: std.ArrayList(TermAsk) = .empty,
/// The session to reopen at the next start (#517, `reopen`), and
/// whether its `session/load` is waiting.
load_want: std.ArrayList(u8) = .empty,
loading: bool = false,
/// How the last session ended ("" while one runs).
why_buf: [Client.max_why]u8 = undefined,
why_len: usize = 0,

pub fn init(gpa: std.mem.Allocator) Session {
    var c = Client.init(gpa);
    // Files and terminals only when the caller answers them (`fs`,
    // `terminals`).
    c.offer_fs = false;
    c.offer_terminal = false;
    return .{
        .gpa = gpa,
        .client = c,
        .thread = .init(gpa),
        .auth_arena = .init(gpa),
        .modes_arena = .init(gpa),
        .said_arena = .init(gpa),
    };
}

pub fn deinit(s: *Session) void {
    s.forgetFiles();
    s.file_asks.deinit(s.gpa);
    s.term_asks.deinit(s.gpa);
    s.client.deinit();
    s.thread.deinit();
    s.cwd.deinit(s.gpa);
    s.load_want.deinit(s.gpa);
    s.title.deinit(s.gpa);
    s.session_id.deinit(s.gpa);
    s.auth_arena.deinit();
    s.modes_arena.deinit();
    for (s.permissions.items) |*p| p.arena.deinit();
    s.permissions.deinit(s.gpa);
    s.said.deinit(s.gpa);
    s.said_arena.deinit();
    s.* = undefined;
}

/// The next `start` reopens session `id` (`session/load`) rather than
/// making a new one; "" a new one.
pub fn reopen(s: *Session, id: []const u8) error{OutOfMemory}!void {
    s.load_want.clearRetainingCapacity();
    try s.load_want.appendSlice(s.gpa, id);
}

/// Starts the agent `argv` through `launcher` for a session in `cwd`
/// (absolute), `title` its name in words. The transcript starts over.
pub fn start(s: *Session, launcher: Client.Launch, argv: []const []const u8, cwd: []const u8, title: []const u8) (Client.LaunchError || error{ OutOfMemory, Busy })!void {
    if (s.state != .idle) return error.Busy;
    s.client.offer_fs = s.fs;
    s.client.offer_terminal = s.terminals;
    s.forgetFiles();
    s.cwd.clearRetainingCapacity();
    try s.cwd.appendSlice(s.gpa, cwd);
    s.title.clearRetainingCapacity();
    try s.title.appendSlice(s.gpa, title);
    s.session_id.clearRetainingCapacity();
    s.loading = false;
    s.forgetPermissions();
    _ = s.auth_arena.reset(.retain_capacity);
    s.auth = &.{};
    _ = s.modes_arena.reset(.retain_capacity);
    s.modes = &.{};
    s.mode_req = null;
    s.prompt_req = null;
    s.why_len = 0;
    s.thread.deinit();
    s.thread = .init(s.gpa);
    try s.client.start(launcher, argv);
    s.state = if (s.client.state == .dead) .idle else .starting;
}

/// Each frame, with the time in milliseconds: what the agent wrote taken
/// in, what waits written, requests past their time given up.
pub fn poll(s: *Session, now_ms: i64, arena: std.mem.Allocator) error{OutOfMemory}!void {
    var heard: std.ArrayList(Client.Heard) = .empty;
    try s.client.readable(arena, &heard);
    s.client.writable();
    try s.client.tick(now_ms, &heard, arena);
    for (heard.items) |h| try s.handle(h);
    // Questions the client answered itself (a cancel) leave the list.
    var i: usize = 0;
    while (i < s.permissions.items.len) {
        if (s.client.waiting(s.permissions.items[i].token)) {
            i += 1;
            continue;
        }
        var gone = s.permissions.orderedRemove(i);
        gone.arena.deinit();
    }
}

/// Sends `text` as the person's prompt; refused unless a session is open
/// and no turn runs.
pub fn send(s: *Session, text: []const u8) error{ OutOfMemory, NotReady, TooLarge }!void {
    return s.sendWith(text, &.{});
}

/// One ACP content block after a message's text (#518): text, a link to
/// a resource, or a resource embedded with its text.
/// https://agentclientprotocol.com/protocol/content
pub const Block = struct {
    type: []const u8 = "text",
    text: ?[]const u8 = null,
    uri: ?[]const u8 = null,
    name: ?[]const u8 = null,
    resource: ?struct { uri: []const u8, text: []const u8 } = null,

    pub fn link(uri: []const u8, name: []const u8) Block {
        return .{ .type = "resource_link", .uri = uri, .name = name };
    }
    pub fn embedded(uri: []const u8, text: []const u8) Block {
        return .{ .type = "resource", .resource = .{ .uri = uri, .text = text } };
    }
};

/// `send` with `extra` blocks after the text (mentions); the transcript
/// shows the text as typed.
pub fn sendWith(s: *Session, text: []const u8, extra: []const Block) error{ OutOfMemory, NotReady, TooLarge }!void {
    if (s.state != .ready) return error.NotReady;
    if (text.len > max_prompt) return error.TooLarge;
    const blocks = try s.gpa.alloc(Block, extra.len + 1);
    defer s.gpa.free(blocks);
    blocks[0] = .{ .text = text };
    @memcpy(blocks[1..], extra);
    const id = s.client.prompt(s.session_id.items, blocks) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooMany, error.NotReady => error.NotReady,
    };
    s.prompt_req = id;
    s.state = .prompting;
    try s.thread.addUser(text);
}

/// Asks the agent to stop the turn running; its waiting permission
/// questions answered `cancelled` and dropped. Nothing when none runs.
pub fn cancel(s: *Session) error{OutOfMemory}!void {
    if (s.state != .prompting) return;
    _ = try s.client.cancel(s.session_id.items);
    s.forgetPermissions();
}

/// Answers permission question `index` with its option `option_id`.
pub fn answerPermission(s: *Session, index: usize, option_id: []const u8) error{ OutOfMemory, NotFound }!void {
    if (index >= s.permissions.items.len) return error.NotFound;
    const p = &s.permissions.items[index];
    for (p.options) |o| if (std.mem.eql(u8, o.id, option_id)) {
        try s.client.answer(p.token, .{ .outcome = .{ .outcome = "selected", .optionId = o.id } });
        var gone = s.permissions.orderedRemove(index);
        gone.arena.deinit();
        return;
    };
    return error.NotFound;
}

/// Signs in with method `id` (one of `auth`), then opens the session.
pub fn authenticate(s: *Session, id: []const u8) error{ OutOfMemory, NotReady, NotFound }!void {
    if (s.state != .signing_in) return error.NotReady;
    for (s.auth) |m| if (std.mem.eql(u8, m.id, id)) {
        _ = s.client.authenticate(id) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooMany, error.NotReady => error.NotReady,
        };
        s.state = .starting;
        return;
    };
    return error.NotFound;
}

/// Switches to the agent's mode `id` (one of `modes`).
pub fn setMode(s: *Session, id: []const u8) error{ OutOfMemory, NotReady, NotFound }!void {
    if (s.state != .ready and s.state != .prompting) return error.NotReady;
    // One at a time: the answers wouldn't say which switch they're for.
    if (s.mode_req != null) return error.NotReady;
    for (s.modes) |m| if (std.mem.eql(u8, m.id, id)) {
        s.mode_req = s.client.setMode(s.session_id.items, id) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooMany, error.NotReady => error.NotReady,
        };
        @memcpy(s.mode_want[0..m.id.len], m.id);
        s.mode_want_len = m.id.len;
        return;
    };
    return error.NotFound;
}

/// The agent's mode now: the one it said last, or the one it
/// confirmed switching to.
pub fn currentMode(s: *const Session) []const u8 {
    return s.thread.mode();
}

/// What a permission question with nothing describing it says.
pub const undescribed = "An action the agent doesn't describe";

/// Ends the session: the agent killed, nothing said.
pub fn stop(s: *Session) void {
    s.client.close();
    s.forgetPermissions();
    s.forgetFiles();
    // A reopen asked for applies to one start only.
    s.load_want.clearRetainingCapacity();
    s.loading = false;
    s.state = .idle;
}

/// How the last session ended ("" while one runs, or none ended).
pub fn why(s: *const Session) []const u8 {
    return s.why_buf[0..s.why_len];
}

/// The notices since last taken, in `said_arena` until the next take.
pub fn takeSaid(s: *Session, into: *std.ArrayList(Said), arena: std.mem.Allocator) error{OutOfMemory}!void {
    for (s.said.items) |x| try into.append(arena, switch (x) {
        .failed => |t| .{ .failed = try arena.dupe(u8, t) },
        .ended => |t| .{ .ended = try arena.dupe(u8, t) },
        else => x,
    });
    s.said.clearRetainingCapacity();
    _ = s.said_arena.reset(.retain_capacity);
}

// --- what came in

fn handle(s: *Session, h: Client.Heard) error{OutOfMemory}!void {
    switch (h) {
        .ready => |r| {
            const a = s.auth_arena.allocator();
            const list = try a.alloc(Client.AuthMethod, r.auth.len);
            for (r.auth, list) |m, *o| o.* = .{ .id = try a.dupe(u8, m.id), .name = try a.dupe(u8, m.name), .description = try a.dupe(u8, m.description), .terminal = m.terminal };
            s.auth = list;
            if (s.title.items.len == 0 and r.agent.len > 0) try s.title.appendSlice(s.gpa, r.agent);
            try s.open();
        },
        .session => |r| {
            // A load's answer names no id: the one asked for.
            if (!s.loading) {
                s.session_id.clearRetainingCapacity();
                try s.session_id.appendSlice(s.gpa, r.id);
            }
            s.loading = false;
            s.load_want.clearRetainingCapacity();
            try s.readModes(r.result);
            s.state = .ready;
            try s.say(.opened);
        },
        .answered => |r| switch (r.call) {
            .authenticate => try s.open(),
            .set_mode => if (s.mode_req == r.request) {
                s.mode_req = null;
                s.thread.setMode(s.mode_want[0..s.mode_want_len]);
            },
            else => {},
        },
        .failed => |r| {
            if (s.mode_req == r.request) s.mode_req = null;
            if (r.call == .load_session) {
                // Not reopened: a new one instead.
                s.loading = false;
                s.load_want.clearRetainingCapacity();
                s.session_id.clearRetainingCapacity();
                try s.sayText(.failed, "The session couldn't be reopened ({s}): a new one was started", .{r.message});
                return s.open();
            }
            if (r.call == .new_session and r.code == Client.code.auth_required and s.auth.len > 0) {
                s.state = .signing_in;
                return;
            }
            if (r.call == .prompt) {
                s.prompt_req = null;
                s.state = .ready;
            } else if (r.call == .new_session or r.call == .authenticate) s.state = .signing_in;
            try s.sayText(.failed, "{s}: {s}", .{ r.call.method(), r.message });
        },
        .timed_out => |r| {
            // Not answered in time: it may have switched or not.
            if (s.mode_req == r.request) {
                s.mode_req = null;
                s.thread.setMode("");
            }
            try s.sayText(.failed, "{s}: the agent didn't answer in time", .{r.call.method()});
        },
        .update => |u| if (std.mem.eql(u8, u.session, s.session_id.items)) try s.thread.apply(u.update),
        .turn_ended => |r| if (s.prompt_req == r.request) {
            s.prompt_req = null;
            s.state = .ready;
            try s.say(.{ .turn_ended = r.stop });
        },
        .asked => |q| switch (q.method) {
            .request_permission => try s.ask(q.token, q.params),
            .read_text_file, .write_text_file => try s.fileAsk(q.token, q.method == .write_text_file, q.session, q.params),
            .terminal_create, .terminal_output, .terminal_wait_for_exit, .terminal_kill, .terminal_release => try s.termAsk(q.token, q.method, q.session, q.params),
        },
        .gone => |w| {
            const n = @min(w.len, s.why_buf.len);
            @memcpy(s.why_buf[0..n], w[0..n]);
            s.why_len = n;
            s.forgetPermissions();
            s.forgetFiles();
            s.load_want.clearRetainingCapacity();
            s.loading = false;
            s.prompt_req = null;
            s.state = .idle;
            try s.sayText(.ended, "{s}", .{w});
        },
    }
}

/// `session/new` at `cwd`.
fn open(s: *Session) error{OutOfMemory}!void {
    // A session to reopen (#517): `session/load` when the agent offers
    // it, its replay filling the transcript; else a new one, said.
    if (s.load_want.items.len > 0) {
        if (s.client.caps.load_session) {
            s.session_id.clearRetainingCapacity();
            try s.session_id.appendSlice(s.gpa, s.load_want.items);
            _ = s.client.loadSession(s.load_want.items, s.cwd.items) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooMany, error.NotReady => return,
            };
            s.loading = true;
            s.state = .opening;
            return;
        }
        try s.sayText(.failed, "{s} can't reopen a session: a new one was started", .{s.title.items});
        s.load_want.clearRetainingCapacity();
    }
    _ = s.client.newSession(s.cwd.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooMany, error.NotReady => return,
    };
    s.state = .opening;
}

fn readModes(s: *Session, result: std.json.Value) error{OutOfMemory}!void {
    _ = s.modes_arena.reset(.retain_capacity);
    s.modes = &.{};
    const a = s.modes_arena.allocator();
    const modes = get(result, "modes") orelse return;
    var out: std.ArrayList(Mode) = .empty;
    if (get(modes, "availableModes")) |list| if (list == .array) for (list.array.items) |m| {
        if (out.items.len == max_modes) break;
        const id = str(m, "id") orelse continue;
        if (id.len == 0 or id.len > Thread.max_id) continue;
        try out.append(a, .{ .id = try a.dupe(u8, id), .name = try Thread.title(a, str(m, "name") orelse id) });
    };
    s.modes = out.items;
    if (str(modes, "currentModeId")) |current| s.thread.setMode(current);
}

/// A permission question kept for the person; past `max_permissions`,
/// or one with no option, refused.
fn ask(s: *Session, token: u64, params: std.json.Value) error{OutOfMemory}!void {
    const list = get(params, "options") orelse .null;
    if (s.permissions.items.len == max_permissions or list != .array or list.array.items.len == 0)
        return s.client.refuse(token, Client.code.invalid_params, "no options swala can show");
    try s.permissions.ensureUnusedCapacity(s.gpa, 1);
    var p: Permission = .{ .token = token, .title = "", .options = &.{}, .arena = .init(s.gpa) };
    errdefer p.arena.deinit();
    const a = p.arena.allocator();
    // The tool call it's about, its content taken into the transcript so
    // its card shows what it would do (a diff, a command).
    const tool = get(params, "toolCall") orelse .null;
    const call_id = str(tool, "toolCallId") orelse "";
    if (call_id.len > 0 and call_id.len <= Thread.max_id and tool == .object) {
        p.tool_id = try a.dupe(u8, call_id);
        var update = try tool.object.clone(a);
        try update.put(a, "sessionUpdate", .{ .string = "tool_call_update" });
        try s.thread.apply(.{ .object = update });
    }
    const known = if (p.tool_id.len > 0) if (s.thread.toolById(p.tool_id)) |t| t.title else "" else "";
    const title = str(tool, "title") orelse known;
    const shown = try Thread.title(a, title);
    p.title = if (std.mem.trim(u8, shown, " ").len == 0) undescribed else shown;
    var opts: std.ArrayList(Option) = .empty;
    for (list.array.items) |o| {
        if (opts.items.len == max_options) break;
        const id = str(o, "optionId") orelse continue;
        if (id.len == 0 or id.len > Thread.max_id) continue;
        try opts.append(a, .{ .id = try a.dupe(u8, id), .name = try Thread.title(a, str(o, "name") orelse id), .kind = try a.dupe(u8, kindOf(str(o, "kind") orelse "")) });
    }
    if (opts.items.len == 0) {
        p.arena.deinit();
        return s.client.refuse(token, Client.code.invalid_params, "no options swala can show");
    }
    p.options = opts.items;
    s.permissions.appendAssumeCapacity(p);
}

fn kindOf(k: []const u8) []const u8 {
    for ([_][]const u8{ "allow_once", "allow_always", "reject_once", "reject_always" }) |known| if (std.mem.eql(u8, k, known)) return known;
    return "other";
}

/// An agent's read or write of a file, in its own arena.
pub const FileAsk = struct {
    token: u64,
    write: bool,
    /// As the agent gave it (checked by the answerer: `acp/fs.zig`).
    path: []const u8,
    /// A read's first line (from 1) and line count.
    line: ?u32 = null,
    limit: ?u32 = null,
    /// A write's text.
    content: []const u8 = "",
    arena: std.heap.ArenaAllocator,

    pub fn deinit(a: *FileAsk) void {
        a.arena.deinit();
    }
};

/// Longest path an agent may give.
pub const max_path = std.fs.max_path_bytes;

fn fileAsk(s: *Session, token: u64, write: bool, session: []const u8, params: std.json.Value) error{OutOfMemory}!void {
    if (!s.client.offer_fs) return s.client.refuse(token, Client.code.method_not_found, "swala doesn't offer files here");
    if (!std.mem.eql(u8, session, s.session_id.items)) return s.client.refuse(token, Client.code.invalid_params, "no such session");
    const path = str(params, "path") orelse return s.client.refuse(token, Client.code.invalid_params, "no path");
    if (path.len == 0 or path.len > max_path or std.mem.indexOfScalar(u8, path, 0) != null) return s.client.refuse(token, Client.code.invalid_params, "a path swala can't use");
    var a: FileAsk = .{ .token = token, .write = write, .path = "", .arena = .init(s.gpa) };
    errdefer a.arena.deinit();
    const ar = a.arena.allocator();
    a.path = try ar.dupe(u8, path);
    if (write) {
        const content = str(params, "content") orelse {
            a.arena.deinit();
            return s.client.refuse(token, Client.code.invalid_params, "no content");
        };
        a.content = try ar.dupe(u8, content);
    } else {
        a.line = count(params, "line", 1) catch {
            a.arena.deinit();
            return s.client.refuse(token, Client.code.invalid_params, "line is a number from 1");
        };
        a.limit = count(params, "limit", 0) catch {
            a.arena.deinit();
            return s.client.refuse(token, Client.code.invalid_params, "limit is a number from 0");
        };
    }
    try s.file_asks.append(s.gpa, a);
}

/// `key`'s whole number of at least `min`; null when absent.
fn count(v: std.json.Value, key: []const u8, min: i64) error{Bad}!?u32 {
    const x = get(v, key) orelse return null;
    if (x == .null) return null;
    if (x != .integer or x.integer < min or x.integer > std.math.maxInt(u32)) return error.Bad;
    return @intCast(x.integer);
}

/// The oldest file ask waiting; the caller answers it (`answerRead`,
/// `answerWrite`, `refuseFile`) and frees it.
pub fn takeFileAsk(s: *Session) ?FileAsk {
    if (s.file_asks.items.len == 0) return null;
    return s.file_asks.orderedRemove(0);
}

/// A read answered with `content`.
pub fn answerRead(s: *Session, token: u64, content: []const u8) error{OutOfMemory}!void {
    try s.client.answer(token, .{ .content = content });
}

/// A write answered done.
pub fn answerWrite(s: *Session, token: u64) error{OutOfMemory}!void {
    try s.client.answer(token, .{});
}

/// A read or write refused in words; `missing`: no such file.
pub fn refuseFile(s: *Session, token: u64, missing: bool, why_: []const u8) error{OutOfMemory}!void {
    try s.client.refuse(token, if (missing) Client.code.not_found else Client.code.invalid_params, why_);
}

fn forgetFiles(s: *Session) void {
    for (s.file_asks.items) |*a| a.deinit();
    s.file_asks.clearRetainingCapacity();
    for (s.term_asks.items) |*a| a.deinit();
    s.term_asks.clearRetainingCapacity();
}

/// Arguments and environment variables a terminal takes, at most.
pub const max_term_args = 256;
/// A command's, an argument's, a variable's or a folder's bytes, at most.
pub const max_term_text = 32 << 10;

/// An agent's `terminal/*` request (#516), in its own arena.
pub const TermAsk = struct {
    token: u64,
    method: Client.Method,
    /// `create`'s: the program, its arguments, environment, folder (null:
    /// the session's), how much output it keeps (null: the most).
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const Var = &.{},
    cwd: ?[]const u8 = null,
    output_limit: ?u64 = null,
    /// The others': which terminal.
    terminal_id: []const u8 = "",
    arena: std.heap.ArenaAllocator,

    pub const Var = struct { name: []const u8, value: []const u8 };

    pub fn deinit(a: *TermAsk) void {
        a.arena.deinit();
    }
};

fn termAsk(s: *Session, token: u64, method: Client.Method, session: []const u8, params: std.json.Value) error{OutOfMemory}!void {
    if (!s.client.offer_terminal) return s.client.refuse(token, Client.code.method_not_found, "swala doesn't offer terminals here");
    if (!std.mem.eql(u8, session, s.session_id.items)) return s.client.refuse(token, Client.code.invalid_params, "no such session");
    var a: TermAsk = .{ .token = token, .method = method, .arena = .init(s.gpa) };
    var keep = false;
    defer if (!keep) a.arena.deinit();
    const ar = a.arena.allocator();
    if (method == .terminal_create) {
        a.command = try ar.dupe(u8, textOf(params, "command") orelse return s.client.refuse(token, Client.code.invalid_params, "command is a program to run, as text"));
        if (a.command.len == 0) return s.client.refuse(token, Client.code.invalid_params, "an empty command");
        if (get(params, "args")) |list| if (list != .null) {
            if (list != .array or list.array.items.len > max_term_args) return s.client.refuse(token, Client.code.invalid_params, "args is a list of at most 256 texts");
            const out = try ar.alloc([]const u8, list.array.items.len);
            for (list.array.items, out) |x, *o| o.* = try ar.dupe(u8, plainText(x) orelse return s.client.refuse(token, Client.code.invalid_params, "each argument is text without NUL"));
            a.args = out;
        };
        if (get(params, "env")) |list| if (list != .null) {
            if (list != .array or list.array.items.len > max_term_args) return s.client.refuse(token, Client.code.invalid_params, "env is a list of at most 256 variables");
            const out = try ar.alloc(TermAsk.Var, list.array.items.len);
            for (list.array.items, out) |x, *o| {
                const name = textOf(x, "name") orelse "";
                const value = textOf(x, "value") orelse return s.client.refuse(token, Client.code.invalid_params, "each variable has a name and a value, as text");
                if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null) return s.client.refuse(token, Client.code.invalid_params, "a variable's name is text without = or NUL");
                o.* = .{ .name = try ar.dupe(u8, name), .value = try ar.dupe(u8, value) };
            }
            a.env = out;
        };
        if (get(params, "cwd")) |x| if (x != .null) {
            a.cwd = try ar.dupe(u8, plainText(x) orelse return s.client.refuse(token, Client.code.invalid_params, "cwd is a folder, as text"));
        };
        if (get(params, "outputByteLimit")) |x| if (x != .null) {
            if (x != .integer or x.integer < 0) return s.client.refuse(token, Client.code.invalid_params, "outputByteLimit is a whole number from 0");
            a.output_limit = @intCast(x.integer);
        };
    } else a.terminal_id = try ar.dupe(u8, textOf(params, "terminalId") orelse return s.client.refuse(token, Client.code.invalid_params, "terminalId is text"));
    try s.term_asks.append(s.gpa, a);
    keep = true;
}

/// `key`'s text, without NUL, at most `max_term_text` bytes.
fn textOf(v: std.json.Value, key: []const u8) ?[]const u8 {
    return plainText(get(v, key) orelse return null);
}

fn plainText(v: std.json.Value) ?[]const u8 {
    if (v != .string or v.string.len > max_term_text or std.mem.indexOfScalar(u8, v.string, 0) != null) return null;
    return v.string;
}

/// The oldest terminal request waiting; the caller answers it
/// (`answerTerm`, `refuseTerm`, or keeps its token to answer later)
/// and frees it.
pub fn takeTermAsk(s: *Session) ?TermAsk {
    if (s.term_asks.items.len == 0) return null;
    return s.term_asks.orderedRemove(0);
}

/// A terminal request answered with `result`.
pub fn answerTerm(s: *Session, token: u64, result: anytype) error{OutOfMemory}!void {
    try s.client.answer(token, result);
}

/// A terminal request refused in words.
pub fn refuseTerm(s: *Session, token: u64, why_: []const u8) error{OutOfMemory}!void {
    try s.client.refuse(token, Client.code.invalid_params, why_);
}

fn forgetPermissions(s: *Session) void {
    for (s.permissions.items) |*p| p.arena.deinit();
    s.permissions.clearRetainingCapacity();
}

fn say(s: *Session, x: Said) error{OutOfMemory}!void {
    if (s.said.items.len == max_said) _ = s.said.orderedRemove(0);
    try s.said.append(s.gpa, x);
}

fn sayText(s: *Session, comptime tag: std.meta.Tag(Said), comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    const text = try std.fmt.allocPrint(s.said_arena.allocator(), fmt, args);
    try s.say(@unionInit(Said, @tagName(tag), text));
}

fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string) x.string else null;
}

// --- tests

const testing = std.testing;
const builtin = @import("builtin");
const Fake = @import("../lsp/test_server.zig").Fake;

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    f: Fake,
    s: Session,
    now: i64 = 1000,
    said: std.ArrayList(Said) = .empty,

    fn init(r: *Rig) void {
        r.* = .{ .arena = .init(testing.allocator), .f = .init(testing.allocator), .s = .init(testing.allocator) };
        r.f.lines = true;
    }

    fn deinit(r: *Rig) void {
        r.s.deinit();
        r.f.deinit();
        r.arena.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    fn pump(r: *Rig) !void {
        var n: usize = 0;
        while (n < 50) : (n += 1) {
            r.f.flush();
            try r.s.poll(r.now, r.a());
            r.f.flush();
        }
        try r.s.takeSaid(&r.said, r.a());
    }

    fn one(r: *Rig, method: []const u8) !std.json.Value {
        const all = try r.f.named(try r.f.received(), method);
        if (all.len != 1) return error.TestUnexpectedResult;
        return all[0];
    }

    fn idOf(m: std.json.Value) i64 {
        return m.object.get("id").?.integer;
    }

    fn answer(r: *Rig, m: std.json.Value, result: []const u8) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ idOf(m), result }));
        try r.pump();
    }

    fn refuse(r: *Rig, m: std.json.Value, err_code: i64, message: []const u8) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ idOf(m), err_code, message }));
        try r.pump();
    }

    fn update(r: *Rig, body: []const u8) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"s1\",\"update\":{s}}}}}", .{body}));
        try r.pump();
    }

    /// Started, initialized, a session opened with two modes.
    fn opened(r: *Rig, init_result: []const u8) !void {
        try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Fake");
        try r.pump();
        try r.answer(try r.one("initialize"), init_result);
        try r.answer(try r.one("session/new"), "{\"sessionId\":\"s1\",\"modes\":{\"currentModeId\":\"ask\",\"availableModes\":[{\"id\":\"ask\",\"name\":\"Ask\"},{\"id\":\"code\",\"name\":\"Code\"}]}}");
    }
};

test "session (#514): started, a session opened at the folder, files and terminals not offered; a prompt, its chunks, a tool card, its end" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Fake");
    try r.pump();
    try testing.expectEqual(.starting, r.s.state);
    const init_msg = try r.one("initialize");
    const caps = init_msg.object.get("params").?.object.get("clientCapabilities").?.object;
    try testing.expect(!caps.get("terminal").?.bool);
    try testing.expect(!caps.get("fs").?.object.get("readTextFile").?.bool);
    try r.answer(init_msg, "{\"protocolVersion\":1}");
    const new = try r.one("session/new");
    try testing.expectEqualStrings("/project", new.object.get("params").?.object.get("cwd").?.string);
    try r.answer(new, "{\"sessionId\":\"s1\",\"modes\":{\"currentModeId\":\"ask\",\"availableModes\":[{\"id\":\"ask\",\"name\":\"Ask\"},{\"id\":\"code\",\"name\":\"Code\"}]}}");
    try testing.expectEqual(.ready, r.s.state);
    try testing.expectEqual(.opened, std.meta.activeTag(r.said.items[0]));
    try testing.expectEqual(2, r.s.modes.len);
    try testing.expectEqualStrings("ask", r.s.currentMode());

    try r.s.send("fix the bug");
    try testing.expectEqual(.prompting, r.s.state);
    try testing.expectError(error.NotReady, r.s.send("again"));
    try r.pump();
    const p = try r.one("session/prompt");
    try testing.expectEqualStrings("fix the bug", p.object.get("params").?.object.get("prompt").?.array.items[0].object.get("text").?.string);
    try r.update("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"On it\"}}");
    try r.update("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Read a.zig\",\"kind\":\"read\",\"status\":\"in_progress\"}");
    // Another session's update isn't this one's.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s2\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"other\"}}}}");
    try r.pump();
    try testing.expectEqual(3, r.s.thread.entries.items.len);
    try testing.expectEqual(.user, r.s.thread.entries.items[0].kind);
    try testing.expectEqualStrings("On it", r.s.thread.entries.items[1].text.items);
    try testing.expectEqualStrings("Read a.zig", r.s.thread.entries.items[2].tool.?.title);
    try r.answer(p, "{\"stopReason\":\"end_turn\"}");
    try testing.expectEqual(.ready, r.s.state);
    try testing.expectEqual(Client.StopReason.end_turn, r.said.items[r.said.items.len - 1].turn_ended);

    try r.s.setMode("code");
    try r.pump();
    try r.answer(try r.one("session/set_mode"), "{}");
    try testing.expectEqualStrings("code", r.s.currentMode());
    try testing.expectError(error.NotFound, r.s.setMode("nope"));
}

test "session (#514): a permission answered, one cancelled with the turn; files and terminals refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.opened("{\"protocolVersion\":1}");
    try r.s.send("go");
    try r.pump();
    const p = try r.one("session/prompt");
    const ask_body =
        \\{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Run\nzig build"},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"},{"name":"no id"}]}}
    ;
    try r.f.send(ask_body);
    try r.pump();
    try testing.expectEqual(1, r.s.permissions.items.len);
    const q = r.s.permissions.items[0];
    try testing.expectEqualStrings("Run zig build", q.title);
    try testing.expectEqual(2, q.options.len);
    try testing.expectEqualStrings("allow_once", q.options[0].kind);
    try testing.expectError(error.NotFound, r.s.answerPermission(0, "maybe"));
    try r.s.answerPermission(0, "yes");
    try r.pump();
    try testing.expectEqual(0, r.s.permissions.items.len);
    const answered = (try r.f.received());
    var found = false;
    for (answered) |m| if (m.object.get("id")) |id| if (id == .integer and id.integer == 7) {
        try testing.expectEqualStrings("yes", m.object.get("result").?.object.get("outcome").?.object.get("optionId").?.string);
        found = true;
    };
    try testing.expect(found);

    // Another, then the turn cancelled: answered cancelled, dropped.
    try r.f.send(try std.mem.replaceOwned(u8, r.a(), ask_body, "\"id\":7", "\"id\":8"));
    try r.pump();
    try testing.expectEqual(1, r.s.permissions.items.len);
    try r.s.cancel();
    try r.pump();
    try testing.expectEqual(0, r.s.permissions.items.len);
    const after = try r.f.received();
    var cancelled = false;
    var cancel_sent = false;
    for (after) |m| {
        if (m.object.get("method")) |meth| if (std.mem.eql(u8, meth.string, "session/cancel")) {
            cancel_sent = true;
        };
        if (m.object.get("id")) |id| if (id == .integer and id.integer == 8) {
            cancelled = std.mem.eql(u8, m.object.get("result").?.object.get("outcome").?.object.get("outcome").?.string, "cancelled");
        };
    }
    try testing.expect(cancel_sent and cancelled);
    try r.answer(p, "{\"stopReason\":\"cancelled\"}");
    try testing.expectEqual(.ready, r.s.state);

    // Files aren't offered: a read refused.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"s1\",\"path\":\"/project/a\"}}");
    try r.pump();
    var refused = false;
    for (try r.f.received()) |m| if (m.object.get("id")) |id| if (id == .integer and id.integer == 9) {
        refused = m.object.get("error") != null;
    };
    try testing.expect(refused);
}

test "session (#514, security review): a mode is the agent's once it says so: refused, it stays; its own switch followed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.opened("{\"protocolVersion\":1}");
    try testing.expectEqualStrings("ask", r.s.currentMode());
    try r.s.setMode("code");
    // One switch at a time: their answers can't be told apart.
    try testing.expectError(error.NotReady, r.s.setMode("ask"));
    try r.pump();
    // Not answered yet: still the old one.
    try testing.expectEqualStrings("ask", r.s.currentMode());
    try r.refuse(try r.one("session/set_mode"), -32603, "no");
    try testing.expectEqualStrings("ask", r.s.currentMode());
    try r.s.setMode("code");
    try r.pump();
    const all = try r.f.named(try r.f.received(), "session/set_mode");
    try r.answer(all[all.len - 1], "{}");
    try testing.expectEqualStrings("code", r.s.currentMode());
    // The agent switches on its own, even to a mode it didn't list.
    try r.update("{\"sessionUpdate\":\"current_mode_update\",\"currentModeId\":\"bypass\"}");
    try testing.expectEqualStrings("bypass", r.s.currentMode());
    // Not answered in time: which mode it's in isn't known.
    try r.s.setMode("ask");
    try r.pump();
    r.now += Client.request_ms + 1;
    try r.pump();
    try testing.expectEqualStrings("", r.s.currentMode());
}

test "session (#514, security review): a permission question names its tool call, shows what it does, says when its title was cut or missing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.opened("{\"protocolVersion\":1}");
    try r.s.send("go");
    try r.pump();
    try r.update("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Edit a.zig\",\"kind\":\"edit\",\"status\":\"pending\"}");
    // No title in the question: the tool call's, and its diff taken in.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t1\",\"content\":[{\"type\":\"diff\",\"path\":\"/project/a.zig\",\"oldText\":\"a\",\"newText\":\"b\"}]},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"}]}}");
    try r.pump();
    const q = r.s.permissions.items[0];
    try testing.expectEqualStrings("t1", q.tool_id);
    try testing.expectEqualStrings("Edit a.zig", q.title);
    const tool = r.s.thread.entries.items[r.s.thread.entries.items.len - 1].tool.?;
    try testing.expectEqual(1, tool.content.len);
    try testing.expectEqual(.diff, std.meta.activeTag(tool.content[0]));
    // Nothing describes it: said so.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t9\"},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\"}]}}");
    try r.pump();
    try testing.expectEqualStrings(undescribed, r.s.permissions.items[1].title);
    // A title past max_title ends in "…".
    const long = try r.a().alloc(u8, Thread.max_title + 50);
    @memset(long, 'x');
    try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"s1\",\"toolCall\":{{\"toolCallId\":\"t8\",\"title\":\"{s}\"}},\"options\":[{{\"optionId\":\"yes\",\"name\":\"Allow\"}}]}}}}", .{long}));
    try r.pump();
    const cut_title = r.s.permissions.items[2].title;
    try testing.expect(cut_title.len <= Thread.max_title);
    try testing.expect(std.mem.endsWith(u8, cut_title, "\u{2026}"));
    // Two-byte characters, a cut between them: still said.
    var bad: std.ArrayList(u8) = .empty;
    for (0..Thread.max_title) |_| try bad.appendSlice(r.a(), "\u{e9}");
    try r.f.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"s1\",\"toolCall\":{{\"toolCallId\":\"t7\",\"title\":\"{s}\"}},\"options\":[{{\"optionId\":\"yes\",\"name\":\"Allow\"}}]}}}}", .{bad.items}));
    try r.pump();
    try testing.expect(std.mem.endsWith(u8, r.s.permissions.items[3].title, "\u{2026}"));
    // A title of only spaces, line breaks and bidi controls: undescribed.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t6\",\"title\":\"  \\n\\u202e \"},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\"}]}}");
    try r.pump();
    try testing.expectEqualStrings(undescribed, r.s.permissions.items[4].title);
    // An escape sequence never ended doesn't hide what follows it.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t5\",\"title\":\"Read a.txt\\u001b] then rm -rf ~\"},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\"}]}}");
    try r.pump();
    try testing.expectEqualStrings("Read a.txt\u{fffd}] then rm -rf ~", r.s.permissions.items[5].title);
}

test "session (#514): sign-in asked by the agent, then the session; the agent's death said, started again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "");
    try r.pump();
    try r.answer(try r.one("initialize"), "{\"protocolVersion\":1,\"agentInfo\":{\"name\":\"claude\",\"title\":\"Claude\"},\"authMethods\":[{\"id\":\"login\",\"name\":\"Log in\"}]}");
    try testing.expectEqualStrings("Claude", r.s.title.items);
    try r.refuse(try r.one("session/new"), Client.code.auth_required, "Authentication required");
    try testing.expectEqual(.signing_in, r.s.state);
    try testing.expectEqual(1, r.s.auth.len);
    try testing.expectError(error.NotFound, r.s.authenticate("other"));
    try r.s.authenticate("login");
    try r.pump();
    try r.answer(try r.one("authenticate"), "{}");
    try r.answer(try r.one("session/new"), "{\"sessionId\":\"s1\"}");
    try testing.expectEqual(.ready, r.s.state);

    r.f.closeOut();
    try r.pump();
    try testing.expectEqual(.idle, r.s.state);
    try testing.expectEqualStrings("the agent closed its output", r.s.why());
    try testing.expectEqualStrings("the agent closed its output", r.said.items[r.said.items.len - 1].ended);
    // Started again: a fresh transcript.
    var g: Fake = .init(testing.allocator);
    defer g.deinit();
    g.lines = true;
    r.f.deinit();
    r.f = g;
    g = .init(testing.allocator);
    try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Claude");
    try testing.expectEqual(.starting, r.s.state);
    try testing.expectEqual(0, r.s.thread.entries.items.len);
    try testing.expectEqualStrings("", r.s.why());
}

test "session (#515): files offered when asked for: reads and writes queued with their lines, answered or refused; bad ones refused at once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.s.fs = true;
    try r.opened("{\"protocolVersion\":1}");
    // Offered in initialize.
    var offered = false;
    for (r.f.seen.items) |m| if (m.object.get("method")) |meth| if (std.mem.eql(u8, meth.string, "initialize")) {
        offered = m.object.get("params").?.object.get("clientCapabilities").?.object.get("fs").?.object.get("readTextFile").?.bool;
    };
    try testing.expect(offered);
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"s1\",\"path\":\"/project/a\",\"line\":3,\"limit\":2}}");
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"fs/write_text_file\",\"params\":{\"sessionId\":\"s1\",\"path\":\"/project/b\",\"content\":\"hi\\n\"}}");
    // Refused at once: no path, line 0, another session, a write with no text.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"s1\"}}");
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"s1\",\"path\":\"/project/a\",\"line\":0}}");
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"s9\",\"path\":\"/project/a\"}}");
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"fs/write_text_file\",\"params\":{\"sessionId\":\"s1\",\"path\":\"/project/a\"}}");
    try r.pump();
    try testing.expectEqual(2, r.s.file_asks.items.len);
    var rd = r.s.takeFileAsk().?;
    defer rd.deinit();
    try testing.expect(!rd.write);
    try testing.expectEqualStrings("/project/a", rd.path);
    try testing.expectEqual(3, rd.line.?);
    try testing.expectEqual(2, rd.limit.?);
    var wr = r.s.takeFileAsk().?;
    defer wr.deinit();
    try testing.expect(wr.write);
    try testing.expectEqualStrings("hi\n", wr.content);
    try r.s.answerRead(rd.token, "c\nd\n");
    try r.s.refuseFile(wr.token, false, "outside the folder");
    try r.pump();
    var errors: usize = 0;
    var content: []const u8 = "";
    for (try r.f.received()) |m| {
        const id = (m.object.get("id") orelse continue).integer;
        if (m.object.get("error")) |e| {
            errors += 1;
            if (id == 2) try testing.expectEqualStrings("outside the folder", e.object.get("message").?.string);
        } else if (id == 1) content = m.object.get("result").?.object.get("content").?.string;
    }
    try testing.expectEqual(5, errors);
    try testing.expectEqualStrings("c\nd\n", content);
    // A stop drops what waits.
    try r.f.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"s1\",\"path\":\"/project/a\"}}");
    try r.pump();
    try testing.expectEqual(1, r.s.file_asks.items.len);
    r.s.stop();
    try testing.expectEqual(0, r.s.file_asks.items.len);
}

test "session (#517): reopened by session/load when the agent offers it, its replay the transcript; else a new one, said; a refused load a new one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.s.reopen("old-1");
        try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Fake");
        try r.pump();
        try r.answer(try r.one("initialize"), "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}");
        const load = try r.one("session/load");
        try testing.expectEqualStrings("old-1", load.object.get("params").?.object.get("sessionId").?.string);
        // The replay, before the answer.
        try r.f.send("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"old-1\",\"update\":{\"sessionUpdate\":\"user_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"fix the bug\"}}}}");
        try r.pump();
        try r.answer(load, "{}");
        try testing.expectEqual(.ready, r.s.state);
        try testing.expectEqualStrings("old-1", r.s.session_id.items);
        try testing.expectEqual(1, r.s.thread.entries.items.len);
        try testing.expectEqual(0, r.s.load_want.items.len);
    }
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.s.reopen("old-1");
        try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Fake");
        try r.pump();
        try r.answer(try r.one("initialize"), "{\"protocolVersion\":1}");
        _ = try r.one("session/new");
        var said = false;
        for (r.said.items) |x| if (x == .failed and std.mem.indexOf(u8, x.failed, "can't reopen") != null) {
            said = true;
        };
        try testing.expect(said);
    }
    {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.s.reopen("gone");
        try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Fake");
        try r.pump();
        try r.answer(try r.one("initialize"), "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}");
        try r.refuse(try r.one("session/load"), -32002, "no such session");
        try r.answer(try r.one("session/new"), "{\"sessionId\":\"s2\"}");
        try testing.expectEqual(.ready, r.s.state);
        try testing.expectEqualStrings("s2", r.s.session_id.items);
    }
}

test "session (#517 review): a reopen asked for applies to one start: a stop or the agent's end drops it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.s.reopen("old-1");
    r.s.stop();
    try r.s.start(r.f.launch(), &.{"fake-agent"}, "/project", "Fake");
    try r.pump();
    try r.answer(try r.one("initialize"), "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}");
    _ = try r.one("session/new");
}
