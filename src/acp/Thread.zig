// SPDX-License-Identifier: MIT

//! One agent session's transcript (#512, #508), headless: what the person
//! sent, the agent's messages and thoughts, its tool calls, its plan, its
//! slash commands and mode, kept from the `session/update` notifications
//! `acp/Client.zig` hears.
//! https://agentclientprotocol.com/protocol/v1/prompt-turn
//!
//! `apply` takes one update: a chunk joins the entry before it when that's
//! the same kind of message (and the same `messageId`), a tool call's
//! update merges into the call by its id (an unknown id starts one, as
//! ACP allows), a plan replaces the plan. All or nothing: room is made
//! before anything changes, so running out of memory changes nothing.
//! The agent's text is untrusted: control characters and terminal
//! escapes left out (line breaks and tabs kept), what isn't UTF-8 made
//! U+FFFD, titles one line, everything bounded (`Limits`); past
//! `max_entries` or `max_bytes` the oldest entries go (`dropped`).
//! Unknown update kinds are passed over.
// ponytail: the oldest entries dropped past the limits; a transcript kept
// on disk would keep them. A terminal escape split across two chunks
// leaves its tail as text.

const Thread = @This();
const std = @import("std");
const builtin = @import("builtin");
const utf8 = @import("zui").text.utf8;
const clean = @import("../decorations.zig").clean;

pub const Limits = struct {
    /// Longest message, tool output or plan step, in bytes: past it, "…".
    max_text: usize = 1 << 20,
    /// Most entries kept, and their bytes together.
    max_entries: usize = 10_000,
    max_bytes: usize = 32 << 20,
    /// Longest side of a diff a tool call shows, in bytes.
    max_diff: usize = 4 << 20,
    /// Most content items and locations a tool call keeps.
    max_tool_content: usize = 64,
    max_locations: usize = 64,
    /// Most plan steps, slash commands.
    max_plan: usize = 256,
    max_commands: usize = 128,
};

/// Longest title, name or path kept, in bytes.
pub const max_title = 256;
pub const max_path = 4096;
/// Longest tool call id or mode id, in bytes.
pub const max_id = 128;

pub const Kind = enum { user, agent, thought, tool };

pub const ToolKind = enum { read, edit, delete, move, search, execute, think, fetch, switch_mode, other };
pub const Status = enum { pending, in_progress, completed, failed };

/// A diff's text as the file has it, not cleaned (bidi controls in source
/// are what a review must see): a view draws its controls visibly.
pub const Diff = struct {
    path: []const u8,
    /// Null: a new file.
    old: ?[]const u8,
    new: []const u8,
};

pub const Content = union(enum) {
    text: []const u8,
    diff: Diff,
    /// A terminal of the agent's (`terminal/create`), by its id.
    terminal: []const u8,
};

pub const Location = struct { path: []const u8, line: ?u32 = null };

/// A tool call, everything in its own arena: an update builds a new one
/// and the old goes.
pub const Tool = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    title: []const u8,
    kind: ToolKind,
    status: Status,
    content: []const Content,
    locations: []const Location,
    /// Bytes it holds, for `max_bytes`.
    size: usize,
    /// Its revision: each update a new one, never reused in a thread.
    rev: u64 = 0,
};

pub const Entry = struct {
    kind: Kind,
    /// A message's text (not a tool's).
    text: std.ArrayList(u8) = .empty,
    /// Its `messageId`'s hash; null when it had none.
    message: ?u64 = null,
    /// Past `max_text`: "…" said, the rest dropped.
    full: bool = false,
    tool: ?*Tool = null,

    fn size(e: *const Entry) usize {
        return e.text.items.len + if (e.tool) |t| t.size else 0;
    }
};

pub const Step = struct {
    text: []const u8,
    priority: enum { high, medium, low },
    status: enum { pending, in_progress, completed },
};

pub const Command = struct { name: []const u8, description: []const u8, hint: []const u8 = "" };

gpa: std.mem.Allocator,
limits: Limits = .{},
entries: std.ArrayList(Entry) = .empty,
/// Bytes the entries hold together.
bytes: usize = 0,
/// Entries dropped from the front past the limits.
dropped: usize = 0,
/// The agent's plan, its slash commands, in their own arenas.
plan: []const Step = &.{},
plan_arena: std.heap.ArenaAllocator,
commands: []const Command = &.{},
commands_arena: std.heap.ArenaAllocator,
mode_buf: [max_id]u8 = undefined,
mode_len: usize = 0,
/// Moved by every change.
generation: u64 = 0,
/// The last tool revision given (`Tool.rev`).
tool_revs: u64 = 0,

pub fn init(gpa: std.mem.Allocator) Thread {
    return .{ .gpa = gpa, .plan_arena = .init(gpa), .commands_arena = .init(gpa) };
}

pub fn deinit(t: *Thread) void {
    for (t.entries.items) |*e| free(t.gpa, e);
    t.entries.deinit(t.gpa);
    t.plan_arena.deinit();
    t.commands_arena.deinit();
    t.* = undefined;
}

fn free(gpa: std.mem.Allocator, e: *Entry) void {
    e.text.deinit(gpa);
    if (e.tool) |tool| {
        tool.arena.deinit();
        gpa.destroy(tool);
    }
}

/// The agent's current mode's id ("" before it says).
pub fn mode(t: *const Thread) []const u8 {
    return t.mode_buf[0..t.mode_len];
}

/// The agent's mode is now `id` (past `max_id` left as it was).
pub fn setMode(t: *Thread, id: []const u8) void {
    if (id.len > max_id) return;
    @memcpy(t.mode_buf[0..id.len], id);
    t.mode_len = id.len;
    t.generation +%= 1;
}

/// The tool call `id`, the latest of that id; null when none.
pub fn toolById(t: *const Thread, id: []const u8) ?*const Tool {
    return t.entries.items[findTool(t, id) orelse return null].tool;
}

/// What the person sent, as an entry of its own.
pub fn addUser(t: *Thread, text: []const u8) error{OutOfMemory}!void {
    try t.chunk(.user, null, text, false);
}

/// One `session/update`'s `update` object.
pub fn apply(t: *Thread, update: std.json.Value) error{OutOfMemory}!void {
    const tag = str(update, "sessionUpdate") orelse return;
    if (std.mem.eql(u8, tag, "user_message_chunk")) return t.message(.user, update);
    if (std.mem.eql(u8, tag, "agent_message_chunk")) return t.message(.agent, update);
    if (std.mem.eql(u8, tag, "agent_thought_chunk")) return t.message(.thought, update);
    if (std.mem.eql(u8, tag, "tool_call")) return t.toolCall(update, true);
    if (std.mem.eql(u8, tag, "tool_call_update")) return t.toolCall(update, false);
    if (std.mem.eql(u8, tag, "plan")) return t.setPlan(update);
    if (std.mem.eql(u8, tag, "available_commands_update")) return t.setCommands(update);
    if (std.mem.eql(u8, tag, "current_mode_update")) t.setMode(str(update, "currentModeId") orelse return);
    // Anything else (usage, notices, config options): passed over.
}

fn message(t: *Thread, kind: Kind, update: std.json.Value) error{OutOfMemory}!void {
    const block = get(update, "content") orelse return;
    var buf: [max_title + 16]u8 = undefined;
    const text = blockText(block, &buf);
    const mid: ?u64 = if (str(update, "messageId")) |m| std.hash.Wyhash.hash(0, m) else null;
    try t.chunk(kind, mid, text, true);
}

/// A content block's text: a text block's own, else what stands for it.
fn blockText(block: std.json.Value, buf: []u8) []const u8 {
    const ty = str(block, "type") orelse return "";
    if (std.mem.eql(u8, ty, "text")) return str(block, "text") orelse "";
    if (std.mem.eql(u8, ty, "image")) return "[image]";
    if (std.mem.eql(u8, ty, "audio")) return "[audio]";
    const name = if (std.mem.eql(u8, ty, "resource_link"))
        str(block, "name") orelse str(block, "uri") orelse ""
    else if (std.mem.eql(u8, ty, "resource"))
        str(get(block, "resource") orelse .null, "uri") orelse ""
    else
        return "";
    return std.fmt.bufPrint(buf, "[{s}]", .{cut(name, max_title)}) catch "";
}

/// `text` onto the last entry when it's `kind`'s and `mid`'s (`join`),
/// else a new entry.
fn chunk(t: *Thread, kind: Kind, mid: ?u64, text: []const u8, join: bool) error{OutOfMemory}!void {
    var cleaned: std.ArrayList(u8) = .empty;
    defer cleaned.deinit(t.gpa);
    const last: ?*Entry = if (t.entries.items.len > 0) &t.entries.items[t.entries.items.len - 1] else null;
    const onto = if (last) |e| (join and e.kind == kind and e.message == mid) else false;
    const have = if (onto) last.?.text.items.len else 0;
    if (onto and last.?.full) return;
    const full = try cleanInto(t.gpa, &cleaned, text, t.limits.max_text -| have);
    if (onto) {
        const e = last.?;
        try e.text.appendSlice(t.gpa, cleaned.items);
        e.full = full;
        t.bytes += cleaned.items.len;
    } else {
        try t.entries.ensureUnusedCapacity(t.gpa, 1);
        var e: Entry = .{ .kind = kind, .message = mid, .full = full };
        e.text = cleaned;
        cleaned = .empty;
        t.entries.appendAssumeCapacity(e);
        t.bytes += e.size();
    }
    t.changed();
}

fn toolCall(t: *Thread, update: std.json.Value, fresh: bool) error{OutOfMemory}!void {
    const id = str(update, "toolCallId") orelse return;
    if (id.len == 0 or id.len > max_id) return;
    const at = t.findTool(id);
    const old: ?*const Tool = if (at) |i| t.entries.items[i].tool.? else null;
    // A `tool_call` starts afresh; an update keeps what it doesn't send.
    const base: ?*const Tool = if (fresh) null else old;

    const tool = try t.gpa.create(Tool);
    tool.* = .{ .arena = .init(t.gpa), .id = undefined, .title = "", .kind = .other, .status = .pending, .content = &.{}, .locations = &.{}, .size = 0 };
    errdefer {
        tool.arena.deinit();
        t.gpa.destroy(tool);
    }
    const a = tool.arena.allocator();
    tool.id = try a.dupe(u8, id);
    tool.title = if (str(update, "title")) |s| try title(a, s) else if (base) |b| try a.dupe(u8, b.title) else "";
    tool.kind = if (str(update, "kind")) |s| std.meta.stringToEnum(ToolKind, s) orelse .other else if (base) |b| b.kind else .other;
    tool.status = if (str(update, "status")) |s| std.meta.stringToEnum(Status, s) orelse .pending else if (base) |b| b.status else .pending;
    tool.content = if (given(update, "content")) |v| try t.toolContent(a, v) else if (base) |b| try copyContent(a, b.content) else &.{};
    tool.locations = if (given(update, "locations")) |v| try t.toolLocations(a, v) else if (base) |b| try copyLocations(a, b.locations) else &.{};
    tool.size = tool.arena.queryCapacity();
    t.tool_revs +%= 1;
    tool.rev = t.tool_revs;

    if (at) |i| {
        const e = &t.entries.items[i];
        t.bytes = t.bytes - e.size() + tool.size;
        const was = e.tool.?;
        e.tool = tool;
        was.arena.deinit();
        t.gpa.destroy(was);
    } else {
        try t.entries.ensureUnusedCapacity(t.gpa, 1);
        t.entries.appendAssumeCapacity(.{ .kind = .tool, .tool = tool });
        t.bytes += tool.size;
    }
    t.changed();
}

/// `key`'s value unless absent or null: ACP's "unchanged".
fn given(v: std.json.Value, key: []const u8) ?std.json.Value {
    const x = get(v, key) orelse return null;
    return if (x == .null) null else x;
}

/// A title's or command's text: controls out (`cleanInto`), then one
/// line of at most `max_title` bytes, ending in "…" when cut (room kept
/// for it: the cut is never itself cut off). An escape's ESC shows as
/// U+FFFD with what follows it kept: a title says what's asked (a
/// permission's), and a sequence never ended would hide the rest.
pub fn title(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const shown = try std.mem.replaceOwned(u8, a, text, "\x1b", "\u{fffd}");
    var kept: std.ArrayList(u8) = .empty;
    _ = try cleanInto(a, &kept, shown, max_title - "…".len);
    return clean(a, kept.items, max_title);
}

/// `text`'s first `n` bytes at most, never ending inside a character.
fn cut(text: []const u8, n: usize) []const u8 {
    if (text.len <= n) return text;
    var end = n;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn findTool(t: *const Thread, id: []const u8) ?usize {
    var i = t.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = &t.entries.items[i];
        if (e.tool) |tool| if (std.mem.eql(u8, tool.id, id)) return i;
    }
    return null;
}

fn toolContent(t: *Thread, a: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}![]const Content {
    if (v != .array) return &.{};
    var out: std.ArrayList(Content) = .empty;
    for (v.array.items) |item| {
        if (out.items.len == t.limits.max_tool_content) break;
        const ty = str(item, "type") orelse continue;
        if (std.mem.eql(u8, ty, "content")) {
            var buf: [max_title + 16]u8 = undefined;
            var text: std.ArrayList(u8) = .empty;
            _ = try cleanInto(a, &text, blockText(get(item, "content") orelse .null, &buf), t.limits.max_text);
            try out.append(a, .{ .text = text.items });
        } else if (std.mem.eql(u8, ty, "diff")) {
            const path = str(item, "path") orelse continue;
            const new = str(item, "newText") orelse continue;
            const old: ?[]const u8 = if (get(item, "oldText")) |o| (if (o == .string) o.string else null) else null;
            if (!goodPath(path)) continue;
            if (new.len > t.limits.max_diff or (old != null and old.?.len > t.limits.max_diff)) {
                try out.append(a, .{ .text = "(a change too large to show)" });
                continue;
            }
            try out.append(a, .{ .diff = .{ .path = try a.dupe(u8, path), .old = if (old) |o| try a.dupe(u8, o) else null, .new = try a.dupe(u8, new) } });
        } else if (std.mem.eql(u8, ty, "terminal")) {
            const id = str(item, "terminalId") orelse continue;
            if (id.len == 0 or id.len > max_id) continue;
            try out.append(a, .{ .terminal = try a.dupe(u8, id) });
        }
    }
    return out.items;
}

fn toolLocations(t: *Thread, a: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}![]const Location {
    if (v != .array) return &.{};
    var out: std.ArrayList(Location) = .empty;
    for (v.array.items) |item| {
        if (out.items.len == t.limits.max_locations) break;
        const path = str(item, "path") orelse continue;
        if (!goodPath(path)) continue;
        const line: ?u32 = if (get(item, "line")) |l| (if (l == .integer and l.integer >= 1 and l.integer <= std.math.maxInt(u32)) @intCast(l.integer) else null) else null;
        try out.append(a, .{ .path = try a.dupe(u8, path), .line = line });
    }
    return out.items;
}

/// An absolute path of at most `max_path` bytes of UTF-8, nothing in it
/// but printable characters: no controls, no bidi ones to spoof its name.
fn goodPath(path: []const u8) bool {
    // `/…` or a Windows drive's `C:\\…` (#680). Shown only: swala opens
    // a path an agent names only through `fs.zig`'s checks.
    // On Windows never a share's or a device's (`//host`, `/\\host`).
    const drive = path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
    const rooted = path.len >= 1 and path[0] == '/' and !(builtin.os.tag == .windows and path.len >= 2 and (path[1] == '/' or path[1] == '\\'));
    if (path.len == 0 or path.len > max_path or !(rooted or drive)) return false;
    const view = std.unicode.Utf8View.init(path) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0) or bidi(cp)) return false;
    return true;
}

/// Unicode's default-ignorable code points (format characters, zero
/// widths, variation selectors, tags, Hangul fillers), line and
/// paragraph separators.
pub fn hidden(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0x0000, 0x0008 }, .{ 0x000a, 0x001f },   .{ 0x007f, 0x009f },   .{ 0x00ad, 0x00ad },
        .{ 0x034f, 0x034f }, .{ 0x061c, 0x061c },   .{ 0x115f, 0x1160 },   .{ 0x17b4, 0x17b5 },
        .{ 0x180b, 0x180f }, .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e },   .{ 0x2060, 0x206f },
        .{ 0x3164, 0x3164 }, .{ 0xfe00, 0xfe0f },   .{ 0xfeff, 0xfeff },   .{ 0xffa0, 0xffa0 },
        .{ 0xfff0, 0xfffb }, .{ 0x1bca0, 0x1bca3 }, .{ 0x1d173, 0x1d17a }, .{ 0xe0000, 0xe0fff },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

pub fn bidi(cp: u21) bool {
    return (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069) or cp == 0x061c or cp == 0x200e or cp == 0x200f;
}

fn copyContent(a: std.mem.Allocator, from: []const Content) error{OutOfMemory}![]const Content {
    const out = try a.alloc(Content, from.len);
    for (from, out) |c, *o| o.* = switch (c) {
        .text => |s| .{ .text = try a.dupe(u8, s) },
        .terminal => |s| .{ .terminal = try a.dupe(u8, s) },
        .diff => |d| .{ .diff = .{ .path = try a.dupe(u8, d.path), .old = if (d.old) |s| try a.dupe(u8, s) else null, .new = try a.dupe(u8, d.new) } },
    };
    return out;
}

fn copyLocations(a: std.mem.Allocator, from: []const Location) error{OutOfMemory}![]const Location {
    const out = try a.alloc(Location, from.len);
    for (from, out) |l, *o| o.* = .{ .path = try a.dupe(u8, l.path), .line = l.line };
    return out;
}

fn setPlan(t: *Thread, update: std.json.Value) error{OutOfMemory}!void {
    const list = get(update, "entries") orelse return;
    if (list != .array) return;
    var next: std.heap.ArenaAllocator = .init(t.gpa);
    errdefer next.deinit();
    const a = next.allocator();
    var steps: std.ArrayList(Step) = .empty;
    for (list.array.items) |item| {
        if (steps.items.len == t.limits.max_plan) break;
        const text = str(item, "content") orelse continue;
        var s: std.ArrayList(u8) = .empty;
        _ = try cleanInto(a, &s, text, @min(t.limits.max_text, 4096));
        try steps.append(a, .{
            .text = s.items,
            .priority = std.meta.stringToEnum(@FieldType(Step, "priority"), str(item, "priority") orelse "") orelse .medium,
            .status = std.meta.stringToEnum(@FieldType(Step, "status"), str(item, "status") orelse "") orelse .pending,
        });
    }
    t.plan_arena.deinit();
    t.plan_arena = next;
    t.plan = steps.items;
    t.generation +%= 1;
}

fn setCommands(t: *Thread, update: std.json.Value) error{OutOfMemory}!void {
    const list = get(update, "availableCommands") orelse return;
    if (list != .array) return;
    var next: std.heap.ArenaAllocator = .init(t.gpa);
    errdefer next.deinit();
    const a = next.allocator();
    var out: std.ArrayList(Command) = .empty;
    for (list.array.items) |item| {
        if (out.items.len == t.limits.max_commands) break;
        const name = str(item, "name") orelse continue;
        if (name.len == 0 or name.len > max_title) continue;
        try out.append(a, .{
            .name = try title(a, name),
            .description = try title(a, str(item, "description") orelse ""),
            .hint = try title(a, str(get(item, "input") orelse .null, "hint") orelse ""),
        });
    }
    t.commands_arena.deinit();
    t.commands_arena = next;
    t.commands = out.items;
    t.generation +%= 1;
}

/// The oldest entries dropped while past the limits, then the change
/// counted.
fn changed(t: *Thread) void {
    var n: usize = 0;
    var bytes = t.bytes;
    while (n + 1 < t.entries.items.len and (t.entries.items.len - n > t.limits.max_entries or bytes > t.limits.max_bytes)) : (n += 1)
        bytes -= t.entries.items[n].size();
    if (n > 0) {
        for (t.entries.items[0..n]) |*e| free(t.gpa, e);
        t.entries.replaceRangeAssumeCapacity(0, n, &.{});
        t.bytes = bytes;
        t.dropped += n;
    }
    t.generation +%= 1;
}

/// `text` onto `out` cleaned: line breaks and tabs kept; other control
/// characters, bidi controls and terminal escapes (CSI, OSC) left out;
/// what isn't UTF-8 as U+FFFD; at most `room` bytes, then "…" (true).
fn cleanInto(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, room: usize) error{OutOfMemory}!bool {
    try out.ensureUnusedCapacity(gpa, @min(text.len, room) + 3);
    const start = out.items.len;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == 0x1b) {
            i = escapeEnd(text, i + 1);
            continue;
        }
        const dc = utf8.decode(text[i..]);
        i += dc.len;
        const cp = dc.cp;
        if ((cp < 0x20 and cp != '\n' and cp != '\t') or cp == 0x7f or (cp >= 0x80 and cp < 0xa0) or bidi(cp)) continue;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch continue;
        if (out.items.len - start + n > room) {
            try out.appendSlice(gpa, "…");
            return true;
        }
        try out.appendSlice(gpa, buf[0..n]);
    }
    return false;
}

/// Where the escape sequence after an ESC at `i - 1` ends.
fn escapeEnd(text: []const u8, i: usize) usize {
    if (i >= text.len) return i;
    switch (text[i]) {
        '[' => {
            var j = i + 1;
            while (j < text.len) : (j += 1) if (text[j] >= 0x40 and text[j] <= 0x7e) return j + 1;
            return j;
        },
        ']' => {
            var j = i + 1;
            while (j < text.len) : (j += 1) {
                if (text[j] == 0x07) return j + 1;
                if (text[j] == 0x1b and j + 1 < text.len and text[j + 1] == '\\') return j + 2;
            }
            return j;
        },
        else => return i + 1,
    }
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

fn parse(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

/// Each line of `lines` applied as an update.
fn applyAll(t: *Thread, lines: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| if (line.len > 0) try t.apply(try parse(arena.allocator(), line));
}

fn textOf(t: *const Thread, i: usize) []const u8 {
    return t.entries.items[i].text.items;
}

test "thread (#512): chunks join their message; another kind or messageId starts one; the person's own entries" {
    var t: Thread = .init(testing.allocator);
    defer t.deinit();
    try t.addUser("fix it");
    try applyAll(&t,
        \\{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hmm"}}
        \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"On "}}
        \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"it."}}
        \\{"sessionUpdate":"agent_message_chunk","messageId":"m2","content":{"type":"resource_link","uri":"file:///p/a.zig","name":"a.zig"}}
        \\{"sessionUpdate":"agent_message_chunk","messageId":"m2","content":{"type":"image","data":"","mimeType":"image/png"}}
    );
    try t.addUser("thanks");
    try t.addUser("again");
    try testing.expectEqual(6, t.entries.items.len);
    try testing.expectEqual(.user, t.entries.items[0].kind);
    try testing.expectEqualStrings("fix it", textOf(&t, 0));
    try testing.expectEqual(.thought, t.entries.items[1].kind);
    try testing.expectEqualStrings("On it.", textOf(&t, 2));
    try testing.expectEqualStrings("[a.zig][image]", textOf(&t, 3));
    // The person's entries never join.
    try testing.expectEqualStrings("thanks", textOf(&t, 4));
    try testing.expectEqualStrings("again", textOf(&t, 5));
}

test "thread (#512): review: null keeps a tool's content; titles and commands with escapes shown; a resource name cut at a character" {
    var t: Thread = .init(testing.allocator);
    defer t.deinit();
    const as: [max_title - 1]u8 = @splat('a');
    try applyAll(&t,
        \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"\u001b[31mBuild\u001b[0m","content":[{"type":"content","content":{"type":"text","text":"ok"}}],"locations":[{"path":"/p/a.zig"}]}
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":null,"locations":null}
        \\{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"web","description":"\u001b]0;x\u0007Search\u001b[1m the web"}]}
    ++ "\n{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"resource_link\",\"name\":\"" ++ &as ++ "\u{e9}\",\"uri\":\"file:///x\"}}");
    const tool = t.entries.items[0].tool.?;
    // An escape shown, not run nor hidden (#514 security review).
    try testing.expectEqualStrings("\u{fffd}[31mBuild\u{fffd}[0m", tool.title);
    try testing.expectEqual(1, tool.content.len);
    try testing.expectEqual(1, tool.locations.len);
    try testing.expectEqualStrings("\u{fffd}]0;xSearch\u{fffd}[1m the web", t.commands[0].description);
    const said = textOf(&t, 1);
    try testing.expect(std.unicode.utf8ValidateSlice(said));
    try testing.expect(std.mem.indexOf(u8, said, "\u{fffd}") == null);
}

test "thread (#512): a tool call's updates merge into it by id; content replaced when sent; an unknown id starts one" {
    var t: Thread = .init(testing.allocator);
    defer t.deinit();
    try applyAll(&t,
        \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Edit\na.zig","kind":"edit","status":"pending","content":[{"type":"diff","path":"/p/a.zig","oldText":"a","newText":"b"},{"type":"content","content":{"type":"text","text":"ok"}}],"locations":[{"path":"/p/a.zig","line":3},{"path":"rel/x"},{"path":"/p/\u202egpj.zig"},{"path":"/p/\u0085x"}]}
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"in_progress"}
    );
    try testing.expectEqual(1, t.entries.items.len);
    var tool = t.entries.items[0].tool.?;
    try testing.expectEqualStrings("Edit a.zig", tool.title);
    try testing.expectEqual(.edit, tool.kind);
    try testing.expectEqual(.in_progress, tool.status);
    try testing.expectEqual(2, tool.content.len);
    try testing.expectEqualStrings("b", tool.content[0].diff.new);
    try testing.expectEqualStrings("a", tool.content[0].diff.old.?);
    try testing.expectEqualStrings("ok", tool.content[1].text);
    // A relative path left out; so are ones with bidi or C1 controls.
    try testing.expectEqual(1, tool.locations.len);
    try testing.expectEqual(3, tool.locations[0].line.?);

    try applyAll(&t,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":[{"type":"terminal","terminalId":"term-1"},{"type":"diff","path":"/p/new.zig","oldText":null,"newText":"x"}]}
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t9","title":"Run tests","kind":"execute"}
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","kind":"nonsense"}
    );
    try testing.expectEqual(2, t.entries.items.len);
    tool = t.entries.items[0].tool.?;
    try testing.expectEqual(.completed, tool.status);
    try testing.expectEqual(.other, tool.kind);
    try testing.expectEqualStrings("Edit a.zig", tool.title);
    try testing.expectEqualStrings("term-1", tool.content[0].terminal);
    try testing.expect(tool.content[1].diff.old == null);
    try testing.expectEqualStrings("Run tests", t.entries.items[1].tool.?.title);
    try testing.expectEqual(.pending, t.entries.items[1].tool.?.status);

    // A tool_call of an id seen before starts it afresh.
    try applyAll(&t,
        \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Again"}
    );
    tool = t.entries.items[0].tool.?;
    try testing.expectEqualStrings("Again", tool.title);
    try testing.expectEqual(.pending, tool.status);
    try testing.expectEqual(0, tool.content.len);
}

test "thread (#512): the plan replaced whole, the agent's commands and mode; an unknown kind of update passed over" {
    var t: Thread = .init(testing.allocator);
    defer t.deinit();
    try applyAll(&t,
        \\{"sessionUpdate":"plan","entries":[{"content":"Read","priority":"high","status":"completed"},{"content":"Write","priority":"low","status":"in_progress"}]}
        \\{"sessionUpdate":"plan","entries":[{"content":"Test","priority":"odd","status":"odd"}]}
        \\{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"web","description":"Search\nthe web","input":{"hint":"query"}},{"name":""}]}
        \\{"sessionUpdate":"current_mode_update","currentModeId":"plan"}
    );
    try testing.expectEqual(1, t.plan.len);
    try testing.expectEqualStrings("Test", t.plan[0].text);
    try testing.expectEqual(.medium, t.plan[0].priority);
    try testing.expectEqual(.pending, t.plan[0].status);
    try testing.expectEqual(1, t.commands.len);
    try testing.expectEqualStrings("Search the web", t.commands[0].description);
    try testing.expectEqualStrings("query", t.commands[0].hint);
    try testing.expectEqualStrings("plan", t.mode());
    const g = t.generation;
    try applyAll(&t,
        \\{"sessionUpdate":"usage_update","used":3}
        \\{"nothing":1}
        \\{"sessionUpdate":"agent_message_chunk"}
    );
    try testing.expectEqual(g, t.generation);
    try testing.expectEqual(0, t.entries.items.len);
}

test "thread (#512): the agent's text cleaned: escapes, controls and bidi out, line breaks kept, not UTF-8 as U+FFFD" {
    var t: Thread = .init(testing.allocator);
    defer t.deinit();
    try t.addUser("a\x1b[31mred\x1b[0m\x1b]0;title\x07 b\x1b]8;;x\x1b\\c\x07\x08\r\n\td\u{202e}e\xffz\x1b");
    try testing.expectEqualStrings("ared bc\n\tde\u{FFFD}z", textOf(&t, 0));
}

test "thread (#512): bounded: a message past max_text cut with one …; the oldest entries dropped past the limits; tool content too" {
    var t: Thread = .init(testing.allocator);
    defer t.deinit();
    t.limits = .{ .max_text = 8, .max_entries = 3, .max_bytes = 1 << 20, .max_diff = 4, .max_tool_content = 2, .max_locations = 1 };
    try applyAll(&t,
        \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"12345"}}
        \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"67890"}}
        \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"more"}}
    );
    try testing.expectEqualStrings("12345678…", textOf(&t, 0));
    try applyAll(&t,
        \\{"sessionUpdate":"tool_call","toolCallId":"t1","content":[{"type":"diff","path":"/a","newText":"12345"},{"type":"diff","path":"no","newText":"x"},{"type":"content","content":{"type":"text","text":"a"}},{"type":"content","content":{"type":"text","text":"b"}}],"locations":[{"path":"/a"},{"path":"/b"}]}
    );
    const tool = t.entries.items[1].tool.?;
    try testing.expectEqual(2, tool.content.len);
    try testing.expectEqualStrings("(a change too large to show)", tool.content[0].text);
    try testing.expectEqualStrings("a", tool.content[1].text);
    try testing.expectEqual(1, tool.locations.len);
    try t.addUser("x");
    try t.addUser("y");
    try testing.expectEqual(3, t.entries.items.len);
    try testing.expectEqual(1, t.dropped);
    try testing.expectEqual(.tool, t.entries.items[0].kind);
    // Bytes: the oldest go until it fits, the last always kept.
    t.limits.max_bytes = 3;
    try t.addUser("zzzz");
    try testing.expectEqual(1, t.entries.items.len);
    try testing.expectEqualStrings("zzzz", textOf(&t, 0));
    var sum: usize = 0;
    for (t.entries.items) |*e| sum += e.size();
    try testing.expectEqual(sum, t.bytes);
}

const recorded =
    \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}
    \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"E","content":[{"type":"diff","path":"/a","oldText":"x","newText":"y"}],"locations":[{"path":"/a","line":1}]}
    \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"}
    \\{"sessionUpdate":"plan","entries":[{"content":"s","priority":"high","status":"pending"}]}
    \\{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"c","description":"d"}]}
    \\{"sessionUpdate":"current_mode_update","currentModeId":"m"}
;

fn applyRecorded(gpa: std.mem.Allocator) !void {
    var t: Thread = .init(gpa);
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var it = std.mem.splitScalar(u8, recorded, '\n');
    while (it.next()) |line| {
        const v = try parse(arena.allocator(), line);
        // Out of memory changes nothing: the same count and bytes after.
        const n = t.entries.items.len;
        const bytes = t.bytes;
        t.apply(v) catch |e| {
            try testing.expectEqual(n, t.entries.items.len);
            try testing.expectEqual(bytes, t.bytes);
            return e;
        };
    }
    try t.addUser("bye");
}

/// The testing allocator, never growing in place (as `lsp/Servers.zig`'s):
/// else the count of allocations changes run to run.
const NoResize = struct {
    fn allocator() std.mem.Allocator {
        return .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = release } };
    }
    fn alloc(_: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(n, al, ra);
    }
    fn release(_: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, al, ra);
    }
};

test "thread (#512): out of memory at every allocation changes nothing and leaks nothing" {
    try applyRecorded(testing.allocator);
    try testing.checkAllAllocationFailures(NoResize.allocator(), applyRecorded, .{});
}

test "thread (#512): every prefix and byte flip of recorded updates applied without a crash or a leak" {
    var buf: [recorded.len]u8 = undefined;
    var it = std.mem.splitScalar(u8, recorded, '\n');
    while (it.next()) |line| {
        for (0..line.len + 1) |cut_at| for (0..line.len + 1) |flip| {
            @memcpy(buf[0..line.len], line);
            if (flip < line.len) buf[flip] ^= 0x20;
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const v = parse(arena.allocator(), buf[0..cut_at]) catch continue;
            var t: Thread = .init(testing.allocator);
            defer t.deinit();
            try t.apply(v);
            try t.apply(v);
        };
    }
}

test "thread (#680 review): a path shown is `/…` or a drive's, never a share's on Windows" {
    try testing.expect(goodPath("/p/a.zig"));
    try testing.expect(goodPath("C:\\p\\a.zig"));
    try testing.expect(goodPath("C:/p/a.zig"));
    try testing.expect(!goodPath("p/a.zig"));
    try testing.expect(!goodPath("\\\\host\\share\\a"));
    try testing.expectEqual(builtin.os.tag != .windows, goodPath("//host/share/a"));
    try testing.expectEqual(builtin.os.tag != .windows, goodPath("/\\host\\share\\a"));
}
