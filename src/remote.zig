// SPDX-License-Identifier: MIT

//! `swala --remote` (#265): a running swala takes commands from other
//! programs (scripts, agents, a terminal), the way `nvim --remote` and
//! `code -r` do. JSON-RPC 2.0 (https://www.jsonrpc.org/specification)
//! over a Unix socket, one request or reply per line, at `$SWALA_SOCKET`
//! or `$XDG_RUNTIME_DIR/swala.sock`: the runtime directory is the user's
//! alone (mode 0700, the XDG Base Directory spec), so only they can
//! connect. The first swala to start serves it.
//!
//! Methods:
//!
//! - `list_commands` → `[{"name", "description", "args"}]`, `args` a
//!   JSON Schema of the command's arguments (`commands.zig`).
//! - `run_command {name, args?, author?}`: runs it as `author` (a
//!   number; the local user, 0, by default) → `null`, or an error with
//!   a message.
//! - `info` (#317) → `[{"key", "label", "value"}]`: the running swala's
//!   rows of `swala --info` (memory, files open, font, theme, servers,
//!   plugins, settings, folder); `[]` from a handler without them.
//! - `open {paths}` (#427): each absolute path shown in a tab, as a
//!   launch would → `{"serials": [...]}`, each opening's serial; or an
//!   error naming the file that wasn't opened. `swala --wait`'s.
//! - `waiting {serials}` (#427) → how many of them still have a tab.
//!
//! What clients send is untrusted: bad JSON, params and methods get
//! JSON-RPC errors; a line over `max_line` closes the connection.
// ponytail: one client at a time, on one thread: remote calls are short.
// A client that connects and sends nothing holds up the next ones (not
// swala's window); a timeout if that shows.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Buffer = @import("Buffer.zig");

const log = std.log.scoped(.swala);

/// Longest request line.
pub const max_line = 1 << 20;

/// What the server does with requests (run on its thread: the handler
/// takes care of reaching the editor safely).
pub const Handler = struct {
    ctx: *anyopaque,
    /// The `list_commands` result, as JSON.
    list: []const u8,
    /// Runs a command: its result, or what went wrong.
    run: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Reply,
    /// The `info` result, as JSON (in `arena`); null: `[]`.
    info: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 = null,
    /// `open` (#427): each of `paths` opened in a tab, its file's serial
    /// put in `serials` (as many); null, or why one couldn't be opened.
    open: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 = null,
    /// `waiting` (#427): how many of `serials` are still open.
    waiting: ?*const fn (ctx: *anyopaque, serials: []const u64) usize = null,
};

/// Most files one `open` takes, and serials one `waiting` asks after.
pub const max_wait = 64;

/// What running a command came to.
pub const Reply = union(enum) {
    /// It ran: its result as JSON (in the request's arena), null for none.
    result: ?[]const u8,
    /// It didn't: why, for people.
    failure: []const u8,
};

/// The socket's path: `$SWALA_SOCKET`, else swala.sock in
/// `$XDG_RUNTIME_DIR`; null without either.
pub fn socketPath(buf: []u8, swala_socket: ?[]const u8, runtime_dir: ?[]const u8) ?[]const u8 {
    if (swala_socket) |p| if (p.len > 0) return p;
    const dir = runtime_dir orelse return null;
    if (dir.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/swala.sock", .{dir}) catch null;
}

/// The reply to one request `line` (null for a notification), in `arena`.
pub fn handle(arena: std.mem.Allocator, h: Handler, line: []const u8) error{OutOfMemory}!?[]const u8 {
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try failure(arena, .null, -32700, "not JSON"),
    };
    if (req != .object) return try failure(arena, .null, -32600, "not a request object");
    const id: ?std.json.Value = req.object.get("id");
    // Echoed back as is: only what JSON-RPC allows (a nested array would
    // be written back recursively, deeper than std.json's writer takes).
    if (id) |i| switch (i) {
        .null, .integer, .float, .number_string, .string => {},
        else => return try failure(arena, .null, -32600, "id: a string, a number or null"),
    };
    const method = req.object.get("method") orelse return try failure(arena, id orelse .null, -32600, "no method");
    if (method != .string) return try failure(arena, id orelse .null, -32600, "no method");
    const params: ?std.json.Value = req.object.get("params");
    if (std.mem.eql(u8, method.string, "list_commands")) {
        const i = id orelse return null;
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), h.list });
    }
    if (std.mem.eql(u8, method.string, "info")) {
        const i = id orelse return null;
        const rows = if (h.info) |f| try f(h.ctx, arena) else "[]";
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), rows });
    }
    if (std.mem.eql(u8, method.string, "run_command")) {
        const p = params orelse return try failure(arena, id orelse return null, -32602, "params: {name, args?, author?}");
        if (p != .object) return try failure(arena, id orelse return null, -32602, "params: {name, args?, author?}");
        const name = p.object.get("name") orelse .null;
        if (name != .string) return try failure(arena, id orelse return null, -32602, "params.name: a command's name");
        var author: Buffer.Author = Buffer.local;
        if (p.object.get("author")) |a| {
            if (a != .integer or a.integer < 0 or a.integer > std.math.maxInt(Buffer.Author))
                return try failure(arena, id orelse return null, -32602, "params.author: a whole number from 0");
            author = @intCast(a.integer);
        }
        const result = switch (h.run(h.ctx, arena, author, name.string, p.object.get("args"))) {
            .failure => |message| return try failure(arena, id orelse return null, -32000, message),
            .result => |r| r orelse "null",
        };
        const i = id orelse return null;
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), result });
    }
    if (std.mem.eql(u8, method.string, "open") or std.mem.eql(u8, method.string, "waiting")) {
        // A notification is still run (JSON-RPC 2.0 § 4.1), its reply dropped.
        const reply = try waitRequest(arena, h, id orelse .null, method.string, params);
        return if (id == null) null else reply;
    }
    return try failure(arena, id orelse return null, -32601, "no such method (list_commands, run_command, info, open, waiting)");
}

/// `open {paths}` → `{"serials": [...]}`, `waiting {serials}` → how
/// many are still open (#427).
fn waitRequest(arena: std.mem.Allocator, h: Handler, id: std.json.Value, method: []const u8, params: ?std.json.Value) error{OutOfMemory}![]const u8 {
    const opening = std.mem.eql(u8, method, "open");
    const key = if (opening) "paths" else "serials";
    const usage = if (opening) "params: {paths: [absolute paths]}" else "params: {serials: [numbers open returned]}";
    if ((opening and h.open == null) or (!opening and h.waiting == null)) return failure(arena, id, -32601, "this swala doesn't open files for others");
    const p = params orelse return failure(arena, id, -32602, usage);
    if (p != .object) return failure(arena, id, -32602, usage);
    const list = p.object.get(key) orelse return failure(arena, id, -32602, usage);
    if (list != .array or list.array.items.len == 0 or list.array.items.len > max_wait) return failure(arena, id, -32602, usage);
    var serials: [max_wait]u64 = undefined;
    const n = list.array.items.len;
    if (opening) {
        var paths: [max_wait][]const u8 = undefined;
        for (list.array.items, paths[0..n]) |v, *path| {
            if (v != .string or !std.fs.path.isAbsolute(v.string)) return failure(arena, id, -32602, usage);
            path.* = v.string;
        }
        if (h.open.?(h.ctx, arena, paths[0..n], serials[0..n])) |why| return failure(arena, id, -32000, why);
        return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{\"serials\":{f}}}}}", .{ std.json.fmt(id, .{}), std.json.fmt(serials[0..n], .{}) });
    }
    for (list.array.items, serials[0..n]) |v, *serial| {
        if (v != .integer or v.integer < 0) return failure(arena, id, -32602, usage);
        serial.* = @intCast(v.integer);
    }
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{d}}}", .{ std.json.fmt(id, .{}), h.waiting.?(h.ctx, serials[0..n]) });
}

fn failure(arena: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{
        std.json.fmt(id, .{}), code, std.json.fmt(message, .{}),
    });
}

/// The listening socket and the thread serving it.
pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    listener: net.Server,
    handler: Handler,
    thread: std.Thread = undefined,
    quit: std.atomic.Value(bool) = .init(false),
    /// The socket file made, so `stop` removes it only if it's still ours.
    inode: ?Io.File.INode = null,
    /// The connection being served, for `stop` to end.
    client_lock: Io.Mutex = .init,
    client: ?net.Stream = null,

    pub const StartError = error{ OutOfMemory, InUse, Unavailable } || std.Thread.SpawnError;

    /// Listens at `path`, unless a running swala already does (`InUse`).
    /// A socket left by one that's gone is replaced.
    // ponytail: Linux only (#615): elsewhere nothing checks who connects
    // (`fromUs`) and Windows' socket isn't made the user's alone; a
    // peer check there (GetNamedPipeClientProcessId, getpeereid) is the
    // upgrade.
    pub fn start(gpa: std.mem.Allocator, io: Io, path: []const u8, handler: Handler) StartError!*Server {
        if (builtin.os.tag != .linux) return error.Unavailable;
        const address = net.UnixAddress.init(path) catch return error.Unavailable;
        // Anything at the path that isn't a socket is someone's file: left
        // alone, and never connected to (macOS fails that with ENOTSOCK,
        // which std takes for a bug and panics on in debug builds).
        if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
            if (st.kind != .unix_domain_socket) {
                log.warn("remote: {s} is not a socket; not serving", .{path});
                return error.Unavailable;
            }
        } else |_| {}
        if (address.connect(io)) |stream| {
            stream.close(io);
            return error.InUse;
        } else |e| switch (e) {
            error.FileNotFound => {},
            // A socket no one listens at: left by a swala that's gone.
            error.ConnectionRefused => {
                const st = Io.Dir.cwd().statFile(io, path, .{}) catch return error.Unavailable;
                if (st.kind != .unix_domain_socket) return error.Unavailable; // replaced meanwhile
                Io.Dir.cwd().deleteFile(io, path) catch return error.Unavailable;
            },
            else => return error.Unavailable,
        }
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        s.* = .{ .gpa = gpa, .io = io, .path = owned, .handler = handler, .listener = address.listen(io, .{}) catch |e| {
            log.warn("remote: can't listen at {s}: {t}", .{ path, e });
            return error.Unavailable;
        } };
        errdefer s.listener.deinit(io);
        // The user's only, whatever the umask; and `serve` turns away
        // peers that aren't the user (`SWALA_SOCKET` may be in /tmp).
        if (builtin.os.tag == .linux) {
            var z: [std.fs.max_path_bytes:0]u8 = undefined;
            @memcpy(z[0..path.len], path);
            z[path.len] = 0;
            if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &z, 0o600)) != .SUCCESS) {
                log.warn("remote: can't make {s} private; not serving", .{path});
                Io.Dir.cwd().deleteFile(io, path) catch {};
                return error.Unavailable;
            }
        }
        if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
            s.inode = st.inode;
        } else |_| {}
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
        return s;
    }

    /// Stops serving (ending the connection being served), removes the
    /// socket and frees `s`.
    pub fn stop(s: *Server) void {
        s.quit.store(true, .release);
        s.client_lock.lockUncancelable(s.io);
        if (s.client) |c| c.shutdown(s.io, .both) catch {};
        s.client_lock.unlock(s.io);
        // Wakes accept (SocketNotListening), whatever became of the file.
        const listening: net.Stream = .{ .socket = s.listener.socket };
        listening.shutdown(s.io, .both) catch {};
        s.thread.join();
        s.listener.deinit(s.io);
        // Removed or replaced since (another swala's socket): left alone.
        if (Io.Dir.cwd().statFile(s.io, s.path, .{})) |st| {
            if (s.inode != null and st.inode == s.inode.?) Io.Dir.cwd().deleteFile(s.io, s.path) catch {};
        } else |_| {}
        s.gpa.free(s.path);
        s.gpa.destroy(s);
    }

    fn serve(s: *Server) void {
        const buf = s.gpa.alloc(u8, max_line) catch {
            log.err("remote: out of memory; not serving", .{});
            return;
        };
        defer s.gpa.free(buf);
        while (!s.quit.load(.acquire)) {
            const stream = s.listener.accept(s.io) catch |e| switch (e) {
                error.SocketNotListening => return, // `stop`
                else => {
                    // Out of fds or memory: the connection waits in the
                    // backlog; try again in a while, not in a busy loop.
                    log.warn("remote: accept: {t}", .{e});
                    s.io.sleep(.fromMilliseconds(500), .awake) catch return;
                    continue;
                },
            };
            if (!fromUs(stream)) {
                log.warn("remote: a connection from another user; closed", .{});
                stream.close(s.io);
                continue;
            }
            s.client_lock.lockUncancelable(s.io);
            s.client = stream;
            s.client_lock.unlock(s.io);
            if (!s.quit.load(.acquire)) s.serveClient(stream, buf);
            s.client_lock.lockUncancelable(s.io);
            s.client = null;
            stream.close(s.io);
            s.client_lock.unlock(s.io);
        }
    }

    fn serveClient(s: *Server, stream: net.Stream, buf: []u8) void {
        var reader = net.Stream.Reader.init(stream, s.io, buf);
        var out: [4096]u8 = undefined;
        var writer = net.Stream.Writer.init(stream, s.io, &out);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |e| {
                if (e == error.StreamTooLong) log.info("remote: a line over {d} bytes; closing that connection", .{max_line});
                return;
            } orelse return;
            _ = arena.reset(.retain_capacity);
            const reply = handle(arena.allocator(), s.handler, line) catch return orelse continue;
            writer.interface.writeAll(reply) catch return;
            writer.interface.writeByte('\n') catch return;
            writer.interface.flush() catch return;
        }
    }
};

/// Sends one request to the swala at `path` and returns its reply line
/// (in `gpa`).
pub fn call(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value) ![]u8 {
    return request(gpa, io, path, method, params, null);
}

fn request(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value, timeout_ms: ?u32) ![]u8 {
    const address = try net.UnixAddress.init(path);
    // Never connect to what isn't a socket (see `Server.start`).
    if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
        if (st.kind != .unix_domain_socket) return error.NotASocket;
    } else |_| {}
    const stream = try address.connect(io);
    defer stream.close(io);
    var out: [4096]u8 = undefined;
    var writer = net.Stream.Writer.init(stream, io, &out);
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":{f}", .{std.json.fmt(method, .{})});
    if (params) |p| try writer.interface.print(",\"params\":{f}", .{std.json.fmt(p, .{})});
    try writer.interface.writeAll("}\n");
    try writer.interface.flush();
    if (timeout_ms) |ms| if (builtin.os.tag == .linux) return lineWithin(gpa, io, stream, ms);
    const buf = try gpa.alloc(u8, 16 << 20);
    defer gpa.free(buf);
    var reader = net.Stream.Reader.init(stream, io, buf);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.NoReply;
    return gpa.dupe(u8, line);
}

/// `call`, given up on (`error.Timeout`) when the reply hasn't come
/// within `timeout_ms` of sending: a swala stopped or busy doesn't hold
/// the caller. Elsewhere than Linux, `call`.
pub fn callWithin(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value, timeout_ms: u32) anyerror![]u8 { // anyerror: Timeout only where it can time out (Linux)
    return request(gpa, io, path, method, params, timeout_ms);
}

/// The reply line read from `stream` by `poll` and `read`, at most
/// `timeout_ms` after now (a timed-out blocking read would be EAGAIN,
/// which std's reader takes for a bug).
fn lineWithin(gpa: std.mem.Allocator, io: Io, stream: net.Stream, timeout_ms: u32) ![]u8 {
    const posix = std.posix;
    const deadline = Io.Clock.awake.now(io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const left = deadline - Io.Clock.awake.now(io).nanoseconds;
        if (left <= 0) return error.Timeout;
        var fds = [_]posix.pollfd{.{ .fd = stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, @intCast(@divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms))) == 0) return error.Timeout;
        const n = try posix.read(stream.socket.handle, &buf);
        if (n == 0) return error.NoReply;
        if (try appendLine(gpa, &line, buf[0..n], max_reply)) |_| return line.toOwnedSlice(gpa);
    }
}

/// The most bytes of a reply line.
const max_reply = 16 << 20;

/// `chunk` added to the reply `line`, up to its newline: the line when
/// that ends it, null when more is to come; past `max` bytes refused.
fn appendLine(gpa: std.mem.Allocator, line: *std.ArrayList(u8), chunk: []const u8, max: usize) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, chunk, '\n')) |i| {
        if (line.items.len + i > max) return error.StreamTooLong;
        try line.appendSlice(gpa, chunk[0..i]);
        return line.items;
    }
    if (line.items.len + chunk.len > max) return error.StreamTooLong;
    try line.appendSlice(gpa, chunk);
    return null;
}

/// Whether the peer of `stream` runs as this process's user (Linux:
/// SO_PEERCRED). Elsewhere the socket's mode is all there is.
// ponytail: other systems (getpeereid) when swala runs there.
fn fromUs(stream: net.Stream) bool {
    if (builtin.os.tag != .linux) return true;
    const linux = std.os.linux;
    // struct ucred (socket(7)); std doesn't name it.
    const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Cred = undefined;
    var len: linux.socklen_t = @sizeOf(Cred);
    if (linux.errno(linux.getsockopt(stream.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len)) != .SUCCESS) return false;
    return cred.uid == linux.getuid();
}

const testing = std.testing;

const TestHandler = struct {
    ran: std.ArrayList(u8) = .empty,
    fn run(ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Reply {
        const t: *TestHandler = @ptrCast(@alignCast(ctx));
        _ = arena;
        if (std.mem.eql(u8, name, "fail")) return .{ .failure = "it failed" };
        if (std.mem.eql(u8, name, "count")) return .{ .result = "{\"n\":3}" };
        t.ran.print(testing.allocator, "{s} by {d} with {s}", .{ name, author, if (args) |a| @tagName(a) else "nothing" }) catch {};
        return .{ .result = null };
    }
    fn handler(t: *TestHandler) Handler {
        return .{ .ctx = t, .list = "[{\"name\":\"x\"}]", .run = run };
    }
    fn info(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        _ = ctx;
        return arena.dupe(u8, "[{\"key\":\"keymap\",\"label\":\"Keymap\",\"value\":\"vscode\"}]");
    }
};

test "requests (#427): open, each file's serial or why one wasn't; waiting, how many are still open" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fake = struct {
        fn open(ctx: *anyopaque, _: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 {
            _ = ctx;
            for (paths, serials, 0..) |p, *s, k| {
                if (std.mem.endsWith(u8, p, "gone")) return "/r/gone: not opened";
                s.* = 7 + k;
            }
            return null;
        }
        fn waiting(ctx: *anyopaque, serials: []const u64) usize {
            _ = ctx;
            var n: usize = 0;
            for (serials) |s| n += @intFromBool(s == 7);
            return n;
        }
    };
    var t: TestHandler = .{};
    var h = t.handler();
    // A handler that doesn't open files: said.
    try testing.expect(std.mem.indexOf(u8, (try handle(a, h, "{\"id\":1,\"method\":\"open\",\"params\":{\"paths\":[\"/r/a\"]}}")).?, "-32601") != null);
    h.open = Fake.open;
    h.waiting = Fake.waiting;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serials\":[7,8]}}", (try handle(a, h, "{\"id\":1,\"method\":\"open\",\"params\":{\"paths\":[\"/r/a\",\"/r/b\"]}}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"/r/gone: not opened\"}}", (try handle(a, h, "{\"id\":2,\"method\":\"open\",\"params\":{\"paths\":[\"/r/gone\"]}}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":1}", (try handle(a, h, "{\"id\":3,\"method\":\"waiting\",\"params\":{\"serials\":[7,8]}}")).?);
    // Relative paths (whose folder?), none, too many, not numbers: refused.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"id\":4,\"method\":\"open\",\"params\":{\"paths\":[");
    for (0..max_wait + 1) |k| try many.appendSlice(a, if (k == 0) "\"/a\"" else ",\"/a\"");
    try many.appendSlice(a, "]}}");
    for ([_][]const u8{
        "{\"id\":4,\"method\":\"open\",\"params\":{\"paths\":[\"a\"]}}",
        "{\"id\":4,\"method\":\"open\",\"params\":{\"paths\":[]}}",
        many.items,
        "{\"id\":4,\"method\":\"open\"}",
        "{\"id\":4,\"method\":\"waiting\",\"params\":{\"serials\":[\"7\"]}}",
        "{\"id\":4,\"method\":\"waiting\",\"params\":{\"serials\":[-1]}}",
    }) |line| try testing.expect(std.mem.indexOf(u8, (try handle(a, h, line)).?, "-32602") != null);
}

test "requests (#317): info, the running swala's rows; [] from a handler without them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TestHandler = .{};
    var h = t.handler();
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}", (try handle(a, h, "{\"id\":1,\"method\":\"info\"}")).?);
    h.info = TestHandler.info;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"key\":\"keymap\",\"label\":\"Keymap\",\"value\":\"vscode\"}]}", (try handle(a, h, "{\"id\":2,\"method\":\"info\"}")).?);
}

test "requests: list_commands, run_command with an author; errors as JSON-RPC errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const h = t.handler();
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", (try handle(a, h, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"list_commands\"}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":null}", (try handle(a, h, "{\"id\":\"a\",\"method\":\"run_command\",\"params\":{\"name\":\"insert\",\"args\":{},\"author\":7}}")).?);
    try testing.expectEqualStrings("insert by 7 with object", t.ran.items);
    // A notification: run, no reply.
    try testing.expectEqual(null, try handle(a, h, "{\"method\":\"run_command\",\"params\":{\"name\":\"undo\"}}"));
    try testing.expectEqualStrings("insert by 7 with objectundo by 0 with nothing", t.ran.items);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"it failed\"}}", (try handle(a, h, "{\"id\":2,\"method\":\"run_command\",\"params\":{\"name\":\"fail\"}}")).?);
    // A command with a result: it's the reply's.
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"n\":3}}", (try handle(a, h, "{\"id\":4,\"method\":\"run_command\",\"params\":{\"name\":\"count\"}}")).?);
    for ([_]struct { []const u8, []const u8 }{
        .{ "{oops", "-32700" },
        .{ "[1]", "-32600" },
        .{ "{\"id\":3}", "-32600" },
        .{ "{\"id\":3,\"method\":\"explode\"}", "-32601" },
        .{ "{\"id\":3,\"method\":\"run_command\"}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":1}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":-1}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":99999999999}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":1.5}}", "-32602" },
    }) |c| {
        const reply = (try handle(a, h, c[0])).?;
        try testing.expect(std.mem.indexOf(u8, reply, c[1]) != null);
    }
}

test "the socket path: $SWALA_SOCKET, else the runtime directory's" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/s", socketPath(&buf, "/s", "/run/user/1").?);
    try testing.expectEqualStrings("/run/user/1/swala.sock", socketPath(&buf, null, "/run/user/1").?);
    try testing.expectEqual(null, socketPath(&buf, null, null));
    try testing.expectEqual(null, socketPath(&buf, "", ""));
}

test "a server answers over its socket; a second one finds it in use; stop is quick" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // see Server.start
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    try testing.expectError(error.InUse, Server.start(testing.allocator, testing.io, path, t.handler()));
    const reply = try call(testing.allocator, testing.io, path, "list_commands", null);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", reply);
    // A client that connects and says nothing doesn't hold up stop.
    const idle = try (try net.UnixAddress.init(path)).connect(testing.io);
    defer idle.close(testing.io);
    s.stop();
    // The socket is gone: a new server starts.
    const again = try Server.start(testing.allocator, testing.io, path, t.handler());
    again.stop();
}

test "an id that isn't a string, number or null is refused, however deep (never echoed)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const deep = @as([300]u8, @splat('[')) ++ @as([300]u8, @splat(']'));
    for ([_][]const u8{ "{\"id\":" ++ &deep ++ ",\"method\":\"list_commands\"}", "{\"id\":{\"a\":1},\"method\":\"nope\"}", "{\"id\":true,\"method\":\"list_commands\"}" }) |line| {
        try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"id: a string, a number or null\"}}", (try handle(arena.allocator(), t.handler(), line)).?);
    }
}

test "start never deletes a file that isn't a socket; stop works when the socket file is gone" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // see Server.start
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "keep me" });
    try testing.expectError(error.Unavailable, Server.start(testing.allocator, testing.io, path, t.handler()));
    const kept = try tmp.dir.readFileAlloc(testing.io, "notes.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("keep me", kept);
    const sock = try std.fmt.bufPrint(&path_buf, "{s}/s.sock", .{dir});
    const s = try Server.start(testing.allocator, testing.io, sock, t.handler());
    try tmp.dir.deleteFile(testing.io, "s.sock");
    // Another file at the path since: stop leaves it alone.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.sock", .data = "theirs" });
    s.stop();
    const theirs = try tmp.dir.readFileAlloc(testing.io, "s.sock", testing.allocator, .limited(64));
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings("theirs", theirs);
}

test "a notification gets no reply, not even for bad params" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    for ([_][]const u8{
        "{\"method\":\"run_command\"}",
        "{\"method\":\"run_command\",\"params\":{}}",
        "{\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":-1}}",
    }) |line| try testing.expectEqual(null, try handle(arena.allocator(), t.handler(), line));
}

test "a notification is still run (JSON-RPC 2.0): open opens, with no reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Fake = struct {
        var opened: usize = 0;
        fn open(_: *anyopaque, _: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 {
            opened += paths.len;
            @memset(serials, 1);
            return null;
        }
    };
    var t: TestHandler = .{};
    var h = t.handler();
    h.open = Fake.open;
    try testing.expectEqual(null, try handle(arena.allocator(), h, "{\"jsonrpc\":\"2.0\",\"method\":\"open\",\"params\":{\"paths\":[\"/r/a\"]}}"));
    try testing.expectEqual(1, Fake.opened);
}

test "the socket is the user's only (0600), whatever the umask" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const linux = std.os.linux;
    const old = linux.syscall1(.umask, 0);
    defer _ = linux.syscall1(.umask, old);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    defer s.stop();
    const st = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
}

test "call refuses a path that isn't a socket without connecting to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "mine" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    try testing.expectError(error.NotASocket, call(testing.allocator, testing.io, path, "list_commands", null));
}

test "callWithin (#317): a swala that never answers is given up on in time" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/s", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    // Listening, never accepting: a connect and a write go through.
    const address = try net.UnixAddress.init(path);
    var server = try address.listen(testing.io, .{});
    defer server.deinit(testing.io);
    const t0 = std.Io.Clock.awake.now(testing.io).nanoseconds;
    try testing.expectError(error.Timeout, callWithin(testing.allocator, testing.io, path, "info", null, 100));
    const ms = @divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds - t0, std.time.ns_per_ms);
    try testing.expect(ms >= 100 and ms < 2000);
    // One that answers: its reply.
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const live_path = try std.fmt.bufPrint(&path_buf, "{s}/live", .{dir});
    const live = try Server.start(testing.allocator, testing.io, live_path, t.handler());
    defer live.stop();
    const reply = try callWithin(testing.allocator, testing.io, live_path, "list_commands", null, 2000);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", reply);
}

test "a reply's line (#317 review): its limit holds for the piece with the newline too" {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try testing.expectEqual(null, try appendLine(testing.allocator, &line, "abc", 4));
    try testing.expectError(error.StreamTooLong, appendLine(testing.allocator, &line, "de\n", 4));
    line.clearRetainingCapacity();
    try testing.expectEqual(null, try appendLine(testing.allocator, &line, "ab", 4));
    try testing.expectEqualStrings("abcd", (try appendLine(testing.allocator, &line, "cd\nrest", 4)).?);
}

test "remote (#615): not served off Linux, where no one checks who connects" {
    if (builtin.os.tag == .linux) return error.SkipZigTest;
    try std.testing.expectError(error.Unavailable, Server.start(std.testing.allocator, std.testing.io, "swala-test.sock", undefined));
}
