// SPDX-License-Identifier: MIT

//! A folder's composer sessions (#517, E15 #508), kept in the state
//! folder as `sessions/<hash>.composer.json` (never in the project):
//!
//!     {"version": 1, "backend": "<plugin>\u0000<name>",
//!      "sessions": [{"id": "…", "backend": "…", "title": "…",
//!                    "time": 1767000000, "reopenable": true}, …]}
//!
//! Newest first, at most `max_sessions`. Read defensively: a file that
//! isn't this is no sessions; an entry that doesn't read is left out
//! alone; texts are bounded and cleaned to one line. JSON:
//! https://www.rfc-editor.org/rfc/rfc8259

const std = @import("std");
const Thread = @import("Thread.zig");

/// Sessions kept, at most (the oldest go).
pub const max_sessions = 200;
/// The file's size, at most.
pub const max_file = 1 << 20;
/// A session id's or backend's bytes, at most.
pub const max_id = 256;
/// A title's bytes, at most (cut at a character).
pub const max_title = 120;

/// One session, its texts in the `History`'s arena.
pub const Entry = struct {
    id: []const u8,
    /// The composer it ran in (`plugin` NUL `name`).
    backend: []const u8,
    /// From its first prompt ("" until one).
    title: []const u8 = "",
    /// When it began, in seconds since 1970.
    time: i64,
    /// Its agent offered `session/load`.
    reopenable: bool,
};

pub const History = struct {
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    entries: std.ArrayList(Entry) = .empty,
    /// The backend used last ("" none).
    backend: []const u8 = "",
    /// Moves with each change: written when it differs from what was.
    generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) History {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(h: *History) void {
        h.arena.deinit();
    }

    /// The sessions in `bytes`; none when it isn't a history file.
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!History {
        var h: History = .init(gpa);
        errdefer h.deinit();
        if (bytes.len > max_file) return h;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const v = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), bytes, .{ .max_value_len = max_file }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return h,
        };
        if (v != .object) return h;
        const version = v.object.get("version") orelse return h;
        if (version != .integer or version.integer != 1) return h;
        const a = h.arena.allocator();
        if (text(v, "backend", max_id)) |b| h.backend = try a.dupe(u8, b);
        const list = v.object.get("sessions") orelse return h;
        if (list != .array) return h;
        for (list.array.items) |x| {
            if (h.entries.items.len == max_sessions) break;
            const id = text(x, "id", max_id) orelse continue;
            if (id.len == 0) continue;
            const backend = text(x, "backend", max_id) orelse continue;
            const time = (if (x == .object) x.object.get("time") else null) orelse continue;
            if (time != .integer) continue;
            const re = (if (x == .object) x.object.get("reopenable") else null) orelse continue;
            if (re != .bool) continue;
            if (h.find(id) != null) continue;
            try h.entries.append(a, .{
                .id = try a.dupe(u8, id),
                .backend = try a.dupe(u8, backend),
                .title = try titled(a, text(x, "title", 4 * max_title) orelse ""),
                .time = time.integer,
                .reopenable = re.bool,
            });
        }
        return h;
    }

    /// The file's bytes for these sessions.
    pub fn write(h: *const History, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(.{ .version = 1, .backend = h.backend, .sessions = h.entries.items }, .{ .whitespace = .indent_1 }, w);
        try w.writeByte('\n');
    }

    pub fn find(h: *const History, id: []const u8) ?usize {
        for (h.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) return i;
        return null;
    }

    /// Session `id` begun (or reopened: moved to the top), its texts
    /// copied; the oldest past `max_sessions` dropped.
    pub fn note(h: *History, e: Entry) error{OutOfMemory}!void {
        if (e.id.len == 0 or e.id.len > max_id or e.backend.len > max_id) return;
        const a = h.arena.allocator();
        var kept: Entry = .{ .id = try a.dupe(u8, e.id), .backend = try a.dupe(u8, e.backend), .title = try titled(a, e.title), .time = e.time, .reopenable = e.reopenable };
        if (h.find(e.id)) |i| {
            const old = h.entries.orderedRemove(i);
            if (kept.title.len == 0) kept.title = old.title;
        }
        try h.entries.insert(a, 0, kept);
        if (h.entries.items.len > max_sessions) h.entries.shrinkRetainingCapacity(max_sessions);
        h.generation +%= 1;
    }

    /// Session `id`'s title, when it has none yet (its first prompt).
    pub fn title(h: *History, id: []const u8, prompt: []const u8) error{OutOfMemory}!void {
        const i = h.find(id) orelse return;
        if (h.entries.items[i].title.len > 0) return;
        h.entries.items[i].title = try titled(h.arena.allocator(), prompt);
        h.generation +%= 1;
    }

    /// The backend used last.
    pub fn setBackend(h: *History, backend: []const u8) error{OutOfMemory}!void {
        if (backend.len > max_id or std.mem.eql(u8, h.backend, backend)) return;
        h.backend = try h.arena.allocator().dupe(u8, backend);
        h.generation +%= 1;
    }
};

/// `key`'s string, at most `max` bytes.
fn text(v: std.json.Value, key: []const u8, max: usize) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    if (x != .string or x.string.len > max) return null;
    return x.string;
}

/// `s` cleaned (`Thread.title`: one line, controls and bidi out) and cut
/// to `max_title` bytes at a character.
fn titled(a: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const t = try Thread.title(a, s[0..@min(s.len, 4 * max_title)]);
    if (t.len <= max_title) return t;
    var end: usize = max_title;
    while (end > 0 and t[end] & 0xc0 == 0x80) end -= 1;
    return t[0..end];
}

const testing = std.testing;

test "history (#517): written and read back, newest first; a session noted again moves up and keeps its title" {
    var h: History = .init(testing.allocator);
    defer h.deinit();
    try h.note(.{ .id = "a", .backend = "claude\x00claude", .time = 10, .reopenable = true });
    try h.title("a", "fix the\nbug in parser");
    try h.title("a", "ignored: it has one");
    try h.note(.{ .id = "b", .backend = "claude\x00claude", .time = 20, .reopenable = false });
    try h.setBackend("claude\x00claude");
    try h.note(.{ .id = "a", .backend = "claude\x00claude", .time = 30, .reopenable = true });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try h.write(&out.writer);
    var back = try History.parse(testing.allocator, out.written());
    defer back.deinit();
    try testing.expectEqual(2, back.entries.items.len);
    try testing.expectEqualStrings("a", back.entries.items[0].id);
    try testing.expectEqualStrings("fix the bug in parser", back.entries.items[0].title);
    try testing.expectEqual(30, back.entries.items[0].time);
    try testing.expect(!back.entries.items[1].reopenable);
    try testing.expectEqualStrings("claude\x00claude", back.backend);
}

test "history (#517): hostile files: not JSON, another version, wrong types, huge texts, duplicates, past the limit; never a crash" {
    for ([_][]const u8{ "", "nope", "[]", "{\"version\":2,\"sessions\":[]}", "{\"version\":1,\"sessions\":{}}" }) |bad| {
        var h = try History.parse(testing.allocator, bad);
        defer h.deinit();
        try testing.expectEqual(0, h.entries.items.len);
    }
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    try long.appendSlice(testing.allocator, "{\"version\":1,\"sessions\":[{\"id\":1},{\"id\":\"x\",\"backend\":\"b\",\"time\":\"no\",\"reopenable\":true},{\"id\":\"");
    try long.appendNTimes(testing.allocator, 'z', max_id + 1);
    try long.appendSlice(testing.allocator, "\",\"backend\":\"b\",\"time\":1,\"reopenable\":true},{\"id\":\"ok\",\"backend\":\"b\",\"time\":1,\"reopenable\":true,\"title\":\"\\u202ehi\"},{\"id\":\"ok\",\"backend\":\"b\",\"time\":2,\"reopenable\":true}");
    for (0..300) |i| try long.print(testing.allocator, ",{{\"id\":\"n{d}\",\"backend\":\"b\",\"time\":1,\"reopenable\":false}}", .{i});
    try long.appendSlice(testing.allocator, "]}");
    var h = try History.parse(testing.allocator, long.items);
    defer h.deinit();
    try testing.expectEqual(max_sessions, h.entries.items.len);
    try testing.expectEqualStrings("ok", h.entries.items[0].id);
    try testing.expectEqualStrings("hi", h.entries.items[0].title);
    // Every prefix and byte flip of a good file reads or doesn't, safely.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try h.write(&out.writer);
    const good = out.written()[0..@min(out.written().len, 600)];
    for (0..good.len) |n| {
        var p = try History.parse(testing.allocator, good[0..n]);
        p.deinit();
    }
    const flip = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(flip);
    for (0..flip.len) |i| {
        flip[i] ^= 0xff;
        var p = try History.parse(testing.allocator, flip);
        p.deinit();
        flip[i] ^= 0xff;
    }
}
