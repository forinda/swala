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
//! Stepping, the call stack and variables are #326's, on `request`; the
//! console is #327's.
// ponytail: one session at a time, and no child sessions
// (`startDebugging`, js-debug's); several once an adapter needs them.
// ponytail: no `setExceptionBreakpoints` (the adapter's
// `exceptionBreakpointFilters` unused); with #326's breakpoints view.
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
    /// Over as asked or as the debuggee ended; its exit code if told.
    ended: ?i64,
    /// Over badly, in words.
    failed: []const u8,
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
/// Each file's last request, hashed: one that hasn't changed isn't sent.
sent: std.StringHashMapUnmanaged(u64) = .empty,
/// `Breakpoints.generation` when they were last looked at.
seen_generation: u64 = std.math.maxInt(u64),
stopped: ?struct { reason: []const u8, description: []const u8, thread_id: ?i64 } = null,
exit_code: ?i64 = null,
why_buf: [dap.max_why]u8 = undefined,
why_len: usize = 0,
watched_from: i32 = -1,
watched_to: i32 = -1,
/// Its failure said already: its end isn't said again.
failed_said: bool = false,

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
    s.client.deinit();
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

fn reset(s: *Session) void {
    s.sending.clearRetainingCapacity();
    s.sent.clearRetainingCapacity();
    _ = s.arena.reset(.retain_capacity);
    s.launch_seq = null;
    s.configured = false;
    s.seen_generation = std.math.maxInt(u64);
    s.stopped = null;
    s.exit_code = null;
    s.why_len = 0;
    s.failed_said = false;
}

/// Ends the session: `disconnect`, the debuggee ended too when
/// `terminate` (and the adapter can).
pub fn stop(s: *Session, terminate: bool) error{OutOfMemory}!void {
    if (s.state == .idle) return;
    try s.client.disconnect(terminate);
    if (s.state != .idle) s.state = .ending;
}

/// Any other request, for #326 (`continue`, `stackTrace`…): answered by
/// the adapter, its answer not yet taken here.
pub fn request(s: *Session, command: []const u8, args: anytype) dap.RequestError!u64 {
    return s.client.request(command, args, dap.request_ms);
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
            } else if (s.sending.fetchSwapRemove(r.seq)) |kv| {
                if (!r.success) {
                    _ = s.sent.remove(kv.value.path);
                    s.seen_generation = std.math.maxInt(u64);
                }
                try bs.answer(kv.value, r.success, r.body);
            }
        },
        .timed_out => |t| {
            if (s.launch_seq == t.seq) return s.fail(said, arena, try std.fmt.allocPrint(arena, "The adapter didn't answer {t} in time", .{s.request_kind}));
            // Not known to have arrived: sent again at the next look.
            if (s.sending.fetchSwapRemove(t.seq)) |kv| _ = s.sent.remove(kv.value.path);
            s.seen_generation = std.math.maxInt(u64);
        },
        .stopped => |st| {
            s.state = .stopped;
            const a = s.arena.allocator();
            s.stopped = .{ .reason = try a.dupe(u8, st.reason), .description = try a.dupe(u8, st.description), .thread_id = st.thread_id };
            // The adapter's words, one plain line, to be said.
            try said.append(arena, .{ .paused = try clean(arena, if (st.description.len > 0) st.description else st.reason) });
        },
        .event => |e| if (std.mem.eql(u8, e.name, "continued") and s.state == .stopped) {
            s.state = .running;
            s.stopped = null;
            try said.append(arena, .resumed);
        },
        .output => |o| if (!std.mem.eql(u8, o.category, "telemetry")) {
            if (out) |x| x.append(channel, o.text);
        },
        .exited => |e| s.exit_code = e.code,
        .terminated => try s.client.disconnect(false),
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
        if (!all) if (s.sent.get(path)) |h| if (h == hash) continue;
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
        got.value_ptr.* = hash;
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
    const live = s.state != .idle and s.client.state != .dead;
    const from = if (live) s.client.from else -1;
    const to = if (live and s.client.wantsWrite()) s.client.to else -1;
    if (s.watched_from != from) {
        if (s.watched_from >= 0) sources.unwatchFd(s.watched_from);
        s.watched_from = -1;
        if (from >= 0) if (sources.watchFd(from, .{ .readable = true })) |_| {
            s.watched_from = from;
        } else |e| log.warn("the adapter's output isn't watched: {t}", .{e});
    }
    if (s.watched_to != to) {
        if (s.watched_to >= 0 and s.watched_to != s.watched_from) sources.unwatchFd(s.watched_to);
        s.watched_to = -1;
        if (to >= 0 and to != from) if (sources.watchFd(to, .{ .writable = true })) |_| {
            s.watched_to = to;
        } else |e| log.warn("the adapter's input isn't watched: {t}", .{e});
    }
}

/// The session as agents read it (`debug_session`).
pub fn json(s: *const Session, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const Stop = struct { reason: []const u8, description: []const u8, thread_id: ?i64 };
    const stop_: ?Stop = if (s.stopped) |st| .{ .reason = st.reason, .description = st.description, .thread_id = st.thread_id } else null;
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{
        .state = @tagName(s.state),
        .name = s.name,
        .type = s.type,
        .stopped = stop_,
        .exit_code = s.exit_code,
        .why = s.why(),
    }, .{})});
}

// --- tests

const testing = std.testing;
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
    if (builtin.os.tag != .linux) return error.SkipZigTest;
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
    if (builtin.os.tag != .linux) return error.SkipZigTest;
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
    if (builtin.os.tag != .linux) return error.SkipZigTest;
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
    r.f.in = @intCast(accepted);
    r.f.out = @intCast(linux.dup(r.f.in));
    try r.pump();
    try testing.expectEqual(1, (try r.asked("initialize")).len);
    try testing.expectEqual(0, r.f.launches);
}

test "debug session (#325 review): a setBreakpoints given up or refused is sent again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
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
