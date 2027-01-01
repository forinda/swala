// SPDX-License-Identifier: MIT

//! A stopped debuggee as its adapter tells it (#326, E44 #260): the
//! threads, the stopped thread's frames (`stackTrace`), the selected
//! frame's scopes and their variables (`scopes`, `variables`), and the
//! watch expressions' values (`evaluate`), each answer read defensively
//! into the pause's own arena
//! (https://microsoft.github.io/debug-adapter-protocol/specification#Requests_StackTrace).
//! Variables are a flat list of `Node`s: a node's children appended
//! together when they come (`Range`), so a tree is drawn by walking it.
//! Everything an adapter says is bounded (`max_*`) and cleaned to one
//! line before it's kept; a body that isn't what DAP says is `failed`.
// ponytail: only a thread's first `max_frames` frames and a variable's
// first `max_children` children (`more` counts the rest); paging
// (`startFrame`, `start`/`count`) when asked for.
// ponytail: a frame's `source` with only a `sourceReference` has no file
// to show; the `source` request once swala has read-only documents.

const std = @import("std");
const clean_ = @import("../decorations.zig").clean;

const Pause = @This();

/// Bytes the pause's arena may hold before another frame is refused
/// (each frame shown keeps its nodes' text until the next stop).
pub const max_bytes = 64 << 20;
pub const max_threads = 256;
pub const max_frames = 64;
pub const max_children = 500;
pub const max_nodes = 20_000;
pub const max_name = 256;
pub const max_value = 1024;
pub const max_type = 128;
/// How deep a variable tree is followed.
pub const max_depth = 16;

/// What was asked and how it came back.
pub fn Load(comptime T: type) type {
    return union(enum) { not_asked, loading, loaded: T, failed: []const u8 };
}

pub const Thread = struct { id: i64, name: []const u8 };

pub const Frame = struct {
    id: i64,
    name: []const u8,
    /// Absolute, else "" (`has_source` false).
    path: []const u8,
    line: u32,
    /// 1-based, in the adapter's units (UTF-16 as VS Code's).
    column: u32,

    pub fn hasSource(f: Frame) bool {
        return f.path.len > 0;
    }
};

/// Nodes `first` to `first + count` in `nodes`.
pub const Range = struct { first: u32, count: u32 };

pub const Node = struct {
    name: []const u8,
    value: []const u8 = "",
    type: []const u8 = "",
    /// Its children's `variablesReference`; 0: none.
    ref: i64 = 0,
    depth: u8 = 0,
    parent: ?u32 = null,
    /// A scope the adapter calls expensive: asked only when opened.
    expensive: bool = false,
    expanded: bool = false,
    children: Load(Range) = .not_asked,
    /// Children past `max_children` left out.
    more: u32 = 0,

    pub fn expandable(n: Node) bool {
        return n.ref > 0;
    }
};

arena: std.heap.ArenaAllocator,
/// Moves at each stop: answers to an older one are dropped.
serial: u64,
thread_id: i64,
/// Why it stopped, one line ("breakpoint", the adapter's description).
reason: []const u8,
threads: Load([]const Thread) = .not_asked,
frames: Load([]const Frame) = .not_asked,
/// The frame shown, an index in `frames`.
frame: ?usize = null,
/// The selected frame's scopes, as nodes with no parent.
scopes: Load(Range) = .not_asked,
nodes: std.ArrayList(Node) = .empty,
/// A result per watch expression, in the session's order.
watches: []Load(u32) = &.{},
/// Moves when the frame shown changes (its nodes made afresh): an
/// answer for an older frame's nodes is dropped.
epoch: u64 = 0,

pub fn init(gpa: std.mem.Allocator, serial: u64, thread_id: i64, reason: []const u8) error{OutOfMemory}!Pause {
    var p: Pause = .{ .arena = .init(gpa), .serial = serial, .thread_id = thread_id, .reason = "" };
    errdefer p.arena.deinit();
    p.reason = try clean_(p.arena.allocator(), reason, max_value);
    return p;
}

pub fn deinit(p: *Pause) void {
    p.arena.deinit();
    p.* = undefined;
}

pub fn allocator(p: *Pause) std.mem.Allocator {
    return p.arena.allocator();
}

/// The frame shown, if its stack came.
pub fn shown(p: *const Pause) ?Frame {
    const all = switch (p.frames) {
        .loaded => |l| l,
        else => return null,
    };
    const i = p.frame orelse return null;
    return if (i < all.len) all[i] else null;
}

/// Why an answer can't be read.
pub const unreadable = "the debugger's answer didn't read";

fn str(a: std.mem.Allocator, v: ?std.json.Value, max: usize) error{OutOfMemory}![]const u8 {
    const x = v orelse return "";
    return if (x == .string) try clean_(a, x.string, max) else "";
}

fn int(v: ?std.json.Value) ?i64 {
    const x = v orelse return null;
    return if (x == .integer) x.integer else null;
}

/// A `variablesReference`: 1 to 2³¹−1, anything else none.
fn ref(v: ?std.json.Value) i64 {
    const n = int(v) orelse return 0;
    return if (n >= 1 and n <= std.math.maxInt(i32)) n else 0;
}

fn line(v: ?std.json.Value) u32 {
    const n = int(v) orelse return 0;
    return if (n >= 1 and n <= std.math.maxInt(u32)) @intCast(n) else 0;
}

fn list(body: ?std.json.Value, key: []const u8) ?[]const std.json.Value {
    const b = body orelse return null;
    if (b != .object) return null;
    const l = b.object.get(key) orelse return null;
    return if (l == .array) l.array.items else null;
}

/// `threads`' answer.
pub fn takeThreads(p: *Pause, body: ?std.json.Value) error{OutOfMemory}!void {
    const a = p.allocator();
    const items = list(body, "threads") orelse {
        p.threads = .{ .failed = unreadable };
        return;
    };
    var out: std.ArrayList(Thread) = .empty;
    for (items) |t| {
        if (out.items.len == max_threads) break;
        if (t != .object) continue;
        const id = int(t.object.get("id")) orelse continue;
        try out.append(a, .{ .id = id, .name = try str(a, t.object.get("name"), max_name) });
    }
    p.threads = .{ .loaded = out.items };
}

/// `stackTrace`'s answer: its frames, the first with a file shown.
pub fn takeFrames(p: *Pause, body: ?std.json.Value) error{OutOfMemory}!void {
    const a = p.allocator();
    const items = list(body, "stackFrames") orelse {
        p.frames = .{ .failed = unreadable };
        return;
    };
    var out: std.ArrayList(Frame) = .empty;
    for (items) |f| {
        if (out.items.len == max_frames) break;
        if (f != .object) continue;
        const id = int(f.object.get("id")) orelse continue;
        var file: []const u8 = "";
        if (f.object.get("source")) |s| if (s == .object) {
            const raw = s.object.get("path") orelse std.json.Value.null;
            // Only a local absolute path is a file to open (on Windows a
            // drive's: a share's would reach its host).
            if (raw == .string and @import("../dap/Client.zig").localAbsolute(@import("builtin").os.tag, raw.string))
                file = try a.dupe(u8, raw.string);
        };
        try out.append(a, .{ .id = id, .name = try str(a, f.object.get("name"), max_name), .path = file, .line = line(f.object.get("line")), .column = line(f.object.get("column")) });
    }
    p.frames = .{ .loaded = out.items };
    p.frame = null;
    for (out.items, 0..) |f, i| if (f.hasSource()) {
        p.frame = i;
        break;
    };
    if (p.frame == null and out.items.len > 0) p.frame = 0;
}

/// Room for `n` more nodes, at most `max_nodes` in all.
fn room(p: *const Pause, n: usize) usize {
    return @min(n, max_nodes -| p.nodes.items.len);
}

/// `scopes`' answer: a node each.
pub fn takeScopes(p: *Pause, body: ?std.json.Value) error{OutOfMemory}!void {
    const a = p.allocator();
    const items = list(body, "scopes") orelse {
        p.scopes = .{ .failed = unreadable };
        return;
    };
    const first: u32 = @intCast(p.nodes.items.len);
    const n = room(p, items.len);
    try p.nodes.ensureUnusedCapacity(a, n);
    for (items[0..n]) |s| {
        if (s != .object) continue;
        const expensive = if (s.object.get("expensive")) |e| e == .bool and e.bool else false;
        p.nodes.appendAssumeCapacity(.{ .name = try str(a, s.object.get("name"), max_name), .ref = ref(s.object.get("variablesReference")), .expensive = expensive });
    }
    p.scopes = .{ .loaded = .{ .first = first, .count = @intCast(p.nodes.items.len - first) } };
}

/// `variables`' answer for node `of`: its children.
pub fn takeVariables(p: *Pause, of: u32, body: ?std.json.Value) error{OutOfMemory}!void {
    if (of >= p.nodes.items.len) return;
    const a = p.allocator();
    const items = list(body, "variables") orelse {
        p.nodes.items[of].children = .{ .failed = unreadable };
        return;
    };
    const depth = p.nodes.items[of].depth +| 1;
    const first: u32 = @intCast(p.nodes.items.len);
    const n = room(p, @min(items.len, max_children));
    try p.nodes.ensureUnusedCapacity(a, n);
    for (items[0..n]) |v| {
        if (v != .object) continue;
        p.nodes.appendAssumeCapacity(.{
            .name = try str(a, v.object.get("name"), max_name),
            .value = try str(a, v.object.get("value"), max_value),
            .type = try str(a, v.object.get("type"), max_type),
            // Not followed past `max_depth`.
            .ref = if (depth < max_depth) ref(v.object.get("variablesReference")) else 0,
            .depth = depth,
            .parent = of,
        });
    }
    const node = &p.nodes.items[of];
    node.children = .{ .loaded = .{ .first = first, .count = @intCast(p.nodes.items.len - first) } };
    node.more = @intCast(items.len - n);
}

/// `evaluate`'s answer for watch `i`, named `expression`.
pub fn takeEvaluate(p: *Pause, i: usize, expression: []const u8, success: bool, message: []const u8, body: ?std.json.Value) error{OutOfMemory}!void {
    if (i >= p.watches.len) return;
    const a = p.allocator();
    if (!success) {
        p.watches[i] = .{ .failed = if (message.len > 0) try clean_(a, message, max_value) else "not available" };
        return;
    }
    const b = body orelse std.json.Value.null;
    if (b != .object or room(p, 1) == 0) {
        p.watches[i] = .{ .failed = unreadable };
        return;
    }
    const at: u32 = @intCast(p.nodes.items.len);
    try p.nodes.append(a, .{
        .name = try clean_(a, expression, max_name),
        .value = try str(a, b.object.get("result"), max_value),
        .type = try str(a, b.object.get("type"), max_type),
        .ref = ref(b.object.get("variablesReference")),
    });
    p.watches[i] = .{ .loaded = at };
}

/// Node `i`'s path of names from its root, `\x1f` between: what keeps
/// it open across steps.
pub fn path(p: *const Pause, a: std.mem.Allocator, i: u32) error{OutOfMemory}![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var at: ?u32 = i;
    var guard: usize = 0;
    while (at) |n| : (guard += 1) {
        if (n >= p.nodes.items.len or guard > max_depth + 1) break;
        try names.append(a, p.nodes.items[n].name);
        at = p.nodes.items[n].parent;
    }
    std.mem.reverse([]const u8, names.items);
    return std.mem.join(a, "\x1f", names.items);
}

const testing = std.testing;

/// A local absolute path's start in tests: on Windows a drive's (#679).
const test_root = if (@import("builtin").os.tag == .windows) "C:/" else "/";

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

test "pause (#326): frames read, the first with a file shown; a relative path or none is no file" {
    var p = try Pause.init(testing.allocator, 1, 1, "breakpoint");
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try p.takeFrames(try parsed(arena.allocator(), "{\"stackFrames\":[{\"id\":1,\"name\":\"memcpy\",\"line\":0,\"column\":0},{\"id\":2,\"name\":\"rel\",\"source\":{\"path\":\"a.zig\"},\"line\":3},{\"id\":3,\"name\":\"main\\nx\",\"source\":{\"path\":\"" ++ test_root ++ "p/main.zig\"},\"line\":12,\"column\":5},7]}"));
    const fs = p.frames.loaded;
    try testing.expectEqual(3, fs.len);
    try testing.expect(!fs[0].hasSource() and !fs[1].hasSource());
    try testing.expectEqualStrings("main x", fs[2].name);
    try testing.expectEqual(12, p.shown().?.line);
    try p.takeFrames(.null);
    try testing.expectEqualStrings(unreadable, p.frames.failed);
}

test "pause (#326): hostile answers bounded: 10,000 frames, 100,000 variables, odd references, nodes capped" {
    var p = try Pause.init(testing.allocator, 1, 1, "x");
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.writeAll("{\"stackFrames\":[");
    for (0..10_000) |i| try w.writer.print("{s}{{\"id\":{d},\"name\":\"f\"}}", .{ if (i > 0) "," else "", i });
    try w.writer.writeAll("]}");
    try p.takeFrames(try parsed(a, w.written()));
    try testing.expectEqual(max_frames, p.frames.loaded.len);

    try p.takeScopes(try parsed(a, "{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":5},{\"name\":\"Registers\",\"variablesReference\":2.5,\"expensive\":true},{\"name\":\"Big\",\"variablesReference\":4294967296},{\"name\":\"Neg\",\"variablesReference\":-1}]}"));
    const sc = p.scopes.loaded;
    try testing.expectEqual(4, sc.count);
    try testing.expectEqual(5, p.nodes.items[0].ref);
    for (p.nodes.items[1..4]) |n| try testing.expectEqual(0, n.ref);
    try testing.expect(p.nodes.items[1].expensive);

    w.clearRetainingCapacity();
    try w.writer.writeAll("{\"variables\":[");
    for (0..100_000) |i| try w.writer.print("{s}{{\"name\":\"v{d}\",\"value\":\"{d}\\u0007\",\"variablesReference\":{d}}}", .{ if (i > 0) "," else "", i, i, i + 1 });
    try w.writer.writeAll("]}");
    const body = try parsed(a, w.written());
    try p.takeVariables(0, body);
    const ch = p.nodes.items[0].children.loaded;
    try testing.expectEqual(max_children, ch.count);
    try testing.expectEqual(100_000 - max_children, p.nodes.items[0].more);
    try testing.expectEqualStrings("0 ", p.nodes.items[ch.first].value);
    try testing.expectEqual(1, p.nodes.items[ch.first].depth);
    // Nodes stop at max_nodes, whatever is asked.
    var i: u32 = ch.first;
    while (p.nodes.items.len < max_nodes) : (i += 1) try p.takeVariables(i, body);
    try p.takeVariables(i, body);
    try testing.expectEqual(max_nodes, p.nodes.items.len);
    try testing.expectEqual(0, p.nodes.items[i].children.loaded.count);
    try testing.expectEqualStrings("Locals\x1fv0", try p.path(a, ch.first));
}

test "pause (#326): every prefix and byte flip of a stackTrace and a variables answer read without a crash or a leak" {
    const frames = "{\"stackFrames\":[{\"id\":1,\"name\":\"main\",\"source\":{\"path\":\"" ++ test_root ++ "p/a.zig\"},\"line\":3,\"column\":1}]}";
    const vars = "{\"variables\":[{\"name\":\"x\",\"value\":\"3\",\"type\":\"i32\",\"variablesReference\":0},{\"name\":\"s\",\"value\":\"{...}\",\"variablesReference\":7}]}";
    for ([_][]const u8{ frames, vars }) |text| {
        var buf: [256]u8 = undefined;
        for (0..text.len + 1) |cut| for (0..text.len + 1) |flip| {
            @memcpy(buf[0..text.len], text);
            if (flip < text.len) buf[flip] ^= 0x20;
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), buf[0..cut], .{}) catch continue;
            var p = try Pause.init(testing.allocator, 1, 1, "x");
            defer p.deinit();
            try p.takeFrames(v);
            try p.nodes.append(p.allocator(), .{ .name = "Locals", .ref = 1 });
            try p.takeVariables(0, v);
            p.watches = try p.allocator().alloc(Load(u32), 1);
            try p.takeEvaluate(0, "x", true, "", v);
        };
    }
}
