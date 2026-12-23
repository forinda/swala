// SPDX-License-Identifier: MIT

//! Test-only: a fake Jupyter kernel in the test's own thread (#321).
//! `launch` reads the connection file swala wrote, listens on its five
//! ports and plays the kernel's side of ZMTP (ROUTERs, a PUB for iopub)
//! and of Jupyter's messages, signed with the file's key; `pump` moves
//! bytes both ways until nothing moves. Code it's asked to run is a
//! script, a line a step:
//!
//! - `print X`, `warn X`: X and a newline on stdout, stderr
//! - `result X`, `display X`, `update X`: X as text/plain
//! - `clear`: clear_output
//! - `raise X`: an error named X, the run's status `error`
//! - `input X`: asks for input with prompt X, then prints `got <it>`
//! - `hang`: no answer until interrupted
//! - `late X`: the reply first, then X printed, then idle
//!
//! Knobs play broken kernels: `deaf` (accepts nothing, answers
//! nothing), `no_hb`, `sign_wrong`, `raw` bytes on a channel, `closeAll`.
//! https://jupyter-client.readthedocs.io/en/stable/messaging.html

const std = @import("std");
const linux = std.os.linux;
const zmtp = @import("zmtp.zig");
const wire = @import("wire.zig");
const Kernel = @import("Kernel.zig");

const testing = std.testing;
/// `{}`: an empty tuple would be `[]`.
const empty = struct {}{};

pub const Channel = Kernel.Channel;
const n_channels = std.enums.values(Channel).len;

const Peer = struct {
    listener: i32 = -1,
    fd: i32 = -1,
    reader: zmtp.Reader = .{},
    out: std.ArrayList(u8) = .empty,
};

const Waiting = struct { parent: []u8, count: i64 };

pub const Fake = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    peers: [n_channels]Peer = @splat(.{}),
    key: []u8 = &.{},
    ports: [n_channels]u16 = @splat(0),
    /// The connection file's path and argv, as the last launch got them.
    connection_file: []u8 = &.{},
    argv: std.ArrayList([]u8) = .empty,
    launches: usize = 0,
    /// The next launches fail so.
    fail: ?Kernel.LaunchError = null,
    /// A real process to hand back as the kernel's (signals, exits).
    child: ?[]const []const u8 = null,
    subscribed: bool = false,
    deaf: bool = false,
    no_hb: bool = false,
    sign_wrong: bool = false,
    count: i64 = 0,
    hung: ?Waiting = null,
    asking: ?Waiting = null,
    /// Messages swala sent, by type, and those whose signature was wrong.
    seen: std.ArrayList([]u8) = .empty,
    bad: usize = 0,
    shutdowns: usize = 0,
    restart_asked: bool = false,
    interrupts: usize = 0,
    count_ids: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Fake {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(f: *Fake) void {
        f.closeAll();
        for (&f.peers) |*p| {
            p.reader.deinit(f.gpa);
            p.out.deinit(f.gpa);
        }
        f.arena.deinit();
    }

    pub fn launch(f: *Fake) Kernel.Launch {
        return .{ .ctx = f, .call = call };
    }

    fn call(ctx: *anyopaque, argv: []const []const u8, env: *const std.process.Environ.Map, cwd: ?[]const u8) Kernel.LaunchError!Kernel.Process {
        _ = env;
        _ = cwd;
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.fail) |e| return e;
        f.closeAll();
        const a = f.arena.allocator();
        f.argv = .empty;
        for (argv) |x| f.argv.append(a, a.dupe(u8, x) catch return error.OutOfMemory) catch return error.OutOfMemory;
        const file = for (argv) |x| {
            if (std.mem.endsWith(u8, x, ".json")) break x;
        } else return error.Failed;
        f.connection_file = a.dupe(u8, file) catch return error.OutOfMemory;
        const text = std.Io.Dir.cwd().readFileAlloc(testing.io, file, a, .limited(4096)) catch return error.Failed;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.Failed;
        f.key = a.dupe(u8, v.object.get("key").?.string) catch return error.OutOfMemory;
        inline for (comptime std.enums.values(Channel), 0..) |ch, i| {
            f.ports[i] = @intCast(v.object.get(@tagName(ch) ++ "_port").?.integer);
        }
        f.subscribed = false;
        f.hung = null;
        f.asking = null;
        f.launches += 1;
        if (!f.deaf) for (&f.peers, f.ports) |*p, port| {
            p.listener = listen(port) catch return error.Failed;
        };
        var proc: Kernel.Process = .{};
        if (f.child) |child_argv| {
            const child = std.process.spawn(testing.io, .{ .argv = child_argv, .pgid = 0, .stdin = .ignore, .stdout = .ignore, .stderr = .pipe }) catch return error.Failed;
            proc.pid = child.id.?;
            proc.errors = child.stderr.?.handle;
            const flags = linux.fcntl(proc.errors, linux.F.GETFL, 0);
            _ = linux.fcntl(proc.errors, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
        }
        return proc;
    }

    fn listen(port: u16) !i32 {
        const l: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0));
        const one: i32 = 1;
        _ = linux.setsockopt(l, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&one), 4);
        var sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (linux.errno(linux.bind(l, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.Failed;
        if (linux.errno(linux.listen(l, 4)) != .SUCCESS) return error.Failed;
        return l;
    }

    /// Every connection and listener closed: as the kernel exiting.
    pub fn closeAll(f: *Fake) void {
        for (&f.peers) |*p| {
            if (p.fd >= 0) _ = linux.close(p.fd);
            if (p.listener >= 0) _ = linux.close(p.listener);
            p.* = .{ .reader = p.reader, .out = p.out };
            p.reader.buf.clearRetainingCapacity();
            p.reader.taken = 0;
            p.reader.greeted = false;
            p.out.clearRetainingCapacity();
        }
    }

    /// Bytes as they are, on `ch`.
    pub fn raw(f: *Fake, ch: Channel, bytes: []const u8) !void {
        try f.peers[@backingInt(ch)].out.appendSlice(f.gpa, bytes);
    }

    /// Whether swala sent a message of `msg_type`, `n` times at least.
    pub fn sent(f: *const Fake, msg_type: []const u8) usize {
        var n: usize = 0;
        for (f.seen.items) |t| if (std.mem.eql(u8, t, msg_type)) {
            n += 1;
        };
        return n;
    }

    /// Accepts, reads and answers, writes; the bytes moved.
    pub fn pump(f: *Fake) !usize {
        var moved: usize = 0;
        for (&f.peers, 0..) |*p, i| {
            const ch: Channel = @fromBackingInt(@intCast(i));
            if (p.listener >= 0) {
                const rc = linux.accept4(p.listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
                if (linux.errno(rc) == .SUCCESS) {
                    if (p.fd >= 0) _ = linux.close(p.fd);
                    p.fd = @intCast(rc);
                    // As libzmq does: small messages go at once, not held
                    // back for an acknowledgement (Nagle's 40 ms).
                    const one: i32 = 1;
                    _ = linux.setsockopt(p.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&one), @sizeOf(i32));
                    p.reader.buf.clearRetainingCapacity();
                    p.reader.taken = 0;
                    p.reader.greeted = false;
                    try p.out.appendSlice(f.gpa, &zmtp.greeting());
                    try zmtp.writeReady(f.gpa, &p.out, if (ch == .iopub) "PUB" else "ROUTER", null);
                    moved += 1;
                }
            }
            if (p.fd < 0) continue;
            var buf: [64 << 10]u8 = undefined;
            while (true) {
                const rc = linux.read(p.fd, &buf, buf.len);
                if (linux.errno(rc) != .SUCCESS or rc == 0) break;
                moved += rc;
                try p.reader.feed(f.gpa, buf[0..rc]);
                while (try p.reader.next()) |item| if (item == .message) try f.handle(ch, item.message);
                if (p.fd < 0) break; // closed while answering
            }
        }
        for (&f.peers) |*p| moved += flushOut(p);
        return moved;
    }

    fn flushOut(p: *Peer) usize {
        var moved: usize = 0;
        while (p.fd >= 0 and p.out.items.len > 0) {
            const rc = linux.sendto(p.fd, p.out.items.ptr, p.out.items.len, linux.MSG.NOSIGNAL, null, 0);
            if (linux.errno(rc) != .SUCCESS) break;
            moved += rc;
            const left = p.out.items.len - rc;
            std.mem.copyForwards(u8, p.out.items[0..left], p.out.items[rc..]);
            p.out.shrinkRetainingCapacity(left);
        }
        return moved;
    }

    fn handle(f: *Fake, ch: Channel, frames: []const []const u8) !void {
        if (f.deaf) return;
        switch (ch) {
            .hb => if (!f.no_hb) try zmtp.writeMessage(f.gpa, &f.peers[@backingInt(ch)].out, frames),
            .iopub => if (frames.len == 1 and frames[0].len > 0 and frames[0][0] == 1) {
                f.subscribed = true;
            },
            else => {
                const a = f.arena.allocator();
                const d = wire.decode(a, f.key, frames) catch |e| {
                    if (e == error.BadSignature) f.bad += 1;
                    return;
                };
                try f.seen.append(a, try a.dupe(u8, d.msg_type));
                const head = try a.dupe(u8, d.header);
                const t = d.msg_type;
                if (std.mem.eql(u8, t, "kernel_info_request")) {
                    try f.status(head, "busy");
                    try f.send(.shell, head, "kernel_info_reply", .{ .status = "ok", .protocol_version = wire.version, .implementation = "fake", .language_info = .{ .name = "fake" } });
                    try f.status(head, "idle");
                } else if (std.mem.eql(u8, t, "execute_request")) {
                    try f.run(head, wire.str(d.content, "code") orelse "");
                } else if (std.mem.eql(u8, t, "interrupt_request")) {
                    f.interrupts += 1;
                    try f.send(.control, head, "interrupt_reply", .{ .status = "ok" });
                    if (f.hung) |h| {
                        f.hung = null;
                        try f.fail_(h, "KeyboardInterrupt");
                    }
                } else if (std.mem.eql(u8, t, "shutdown_request")) {
                    f.shutdowns += 1;
                    const r = d.content.object.get("restart");
                    f.restart_asked = r != null and r.? == .bool and r.?.bool;
                    try f.send(.control, head, "shutdown_reply", .{ .status = "ok", .restart = f.restart_asked });
                    _ = flushOut(&f.peers[@backingInt(Channel.control)]); // the reply out, then gone
                    f.closeAll();
                } else if (std.mem.eql(u8, t, "input_reply")) {
                    const w = f.asking orelse return;
                    f.asking = null;
                    try f.stream(w.parent, "stdout", try std.fmt.allocPrint(a, "got {s}\n", .{wire.str(d.content, "value") orelse ""}));
                    try f.send(.shell, w.parent, "execute_reply", .{ .status = "ok", .execution_count = w.count });
                    try f.status(w.parent, "idle");
                }
            },
        }
    }

    fn run(f: *Fake, parent: []u8, code: []const u8) !void {
        const a = f.arena.allocator();
        f.count += 1;
        const count = f.count;
        try f.status(parent, "busy");
        try f.send(.iopub, parent, "execute_input", .{ .code = code, .execution_count = count });
        var lines = std.mem.splitScalar(u8, code, '\n');
        while (lines.next()) |line| {
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
            const cmd = line[0..sp];
            const arg = if (sp < line.len) line[sp + 1 ..] else "";
            const text = try std.fmt.allocPrint(a, "{s}\n", .{arg});
            const bundle = .{ .@"text/plain" = arg };
            if (std.mem.eql(u8, cmd, "print")) {
                try f.stream(parent, "stdout", text);
            } else if (std.mem.eql(u8, cmd, "warn")) {
                try f.stream(parent, "stderr", text);
            } else if (std.mem.eql(u8, cmd, "result")) {
                try f.send(.iopub, parent, "execute_result", .{ .data = bundle, .metadata = empty, .execution_count = count });
            } else if (std.mem.eql(u8, cmd, "display")) {
                try f.send(.iopub, parent, "display_data", .{ .data = bundle, .metadata = empty, .transient = .{ .display_id = "d1" } });
            } else if (std.mem.eql(u8, cmd, "update")) {
                try f.send(.iopub, parent, "update_display_data", .{ .data = bundle, .metadata = empty, .transient = .{ .display_id = "d1" } });
            } else if (std.mem.eql(u8, cmd, "clear")) {
                try f.send(.iopub, parent, "clear_output", .{ .wait = false });
            } else if (std.mem.eql(u8, cmd, "raise")) {
                return f.fail_(.{ .parent = parent, .count = count }, arg);
            } else if (std.mem.eql(u8, cmd, "input")) {
                f.asking = .{ .parent = parent, .count = count };
                return f.send(.stdin, parent, "input_request", .{ .prompt = arg, .password = false });
            } else if (std.mem.eql(u8, cmd, "hang")) {
                f.hung = .{ .parent = parent, .count = count };
                return;
            } else if (std.mem.eql(u8, cmd, "late")) {
                try f.send(.shell, parent, "execute_reply", .{ .status = "ok", .execution_count = count });
                try f.stream(parent, "stdout", text);
                return f.status(parent, "idle");
            }
        }
        try f.send(.shell, parent, "execute_reply", .{ .status = "ok", .execution_count = count });
        try f.status(parent, "idle");
    }

    fn fail_(f: *Fake, w: Waiting, name: []const u8) !void {
        const a = f.arena.allocator();
        const tb = [_][]const u8{ "Traceback (most recent call last):", try std.fmt.allocPrint(a, "{s}: boom", .{name}) };
        try f.send(.iopub, w.parent, "error", .{ .ename = name, .evalue = "boom", .traceback = &tb });
        try f.send(.shell, w.parent, "execute_reply", .{ .status = "error", .execution_count = w.count, .ename = name, .evalue = "boom" });
        try f.status(w.parent, "idle");
    }

    fn stream(f: *Fake, parent: []const u8, name: []const u8, text: []const u8) !void {
        try f.send(.iopub, parent, "stream", .{ .name = name, .text = text });
    }

    fn status(f: *Fake, parent: []const u8, state: []const u8) !void {
        try f.send(.iopub, parent, "status", .{ .execution_state = state });
    }

    /// A message of `msg_type` answering `parent` (a header), signed
    /// with the key (or not, `sign_wrong`); iopub's only once subscribed.
    pub fn send(f: *Fake, ch: Channel, parent: []const u8, msg_type: []const u8, content: anytype) !void {
        if (ch == .iopub and !f.subscribed) return;
        const a = f.arena.allocator();
        f.count_ids += 1;
        const id = try std.fmt.allocPrint(a, "fake-{d}", .{f.count_ids});
        const head = try wire.header(a, id, "fake-session", msg_type, "2026-12-23T00:00:00.000Z");
        const body = try std.json.Stringify.valueAlloc(a, content, .{});
        const frames = try wire.encode(a, if (f.sign_wrong) "not the key" else f.key, head, parent, body);
        const out = &f.peers[@backingInt(ch)].out;
        if (ch == .iopub) try zmtp.writeFrame(f.gpa, out, zmtp.flag_more, try std.fmt.allocPrint(a, "kernel.fake.{s}", .{msg_type}));
        try zmtp.writeMessage(f.gpa, out, &frames);
    }
};
