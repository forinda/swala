// SPDX-License-Identifier: MIT

//! A composer agent's file reads and writes, through swala's buffers
//! (#515, E15 #508): ACP's `fs/read_text_file` and `fs/write_text_file`.
//! https://agentclientprotocol.com/protocol/v1/file-system
//!
//! A read gives an open file's text as it is (unsaved edits too), else
//! the disk's; `line` (from 1) and `limit` cut it to lines; at most
//! `max_read` bytes come back. A write is one edit of the spans that
//! changed (a line diff, `git/diff.zig`), by the session's own author:
//! one undo step a write, the person's carets and breakpoints moved as
//! for any edit; the file saved when it had no unsaved edits and is in
//! the folder. A new file is created exclusively with the text, then
//! opened.
//!
//! Each path the agent read or wrote is remembered (`Tracker`): an open
//! file's serial and op count then, a closed file's stamp on disk. A
//! write to a file the agent hasn't read, or that someone else changed
//! since (another author's op, the disk), is refused with words telling
//! the agent to read it again: the person's typing is never overwritten.
//! Refused too, in words: a path not absolute; outside the folder once
//! links are resolved; inside a `.git` or `.swala` folder; not a regular
//! file; binary (a NUL in its first `Document.binary_probe` bytes, or by
//! its attributes); past `max_file`.
// ponytail: a write's text arrives in one JSON-RPC line, so past the
// client's `max_line` (16 MiB) it never comes; `max_file` holds for
// files read.
// ponytail: the place is checked on the real path, then the file opened
// by it: a folder swapped for a link between the two escapes the check.
// Opening each component with O_NOFOLLOW (openat2 RESOLVE_BENEATH) closes it.

const std = @import("std");
const builtin = @import("builtin");
const Files = @import("../files.zig").Files;
const Document = @import("../Document.zig");
const Buffer = @import("../Buffer.zig");
const diff = @import("../git/diff.zig");
const Thread = @import("Thread.zig");

/// The most a read gives back, in bytes: past it, ask for fewer lines.
pub const max_read = 16 << 20;
/// The largest file read or written.
pub const max_file = 64 << 20;
/// Paths remembered at most; past it all are forgotten (the agent reads
/// again before writing).
pub const max_tracked = 4096;

/// What the agent saw of a file last.
pub const Seen = struct {
    /// The opening it read (`Files.Open.serial`); 0: read from disk.
    serial: u64,
    /// The buffer's ops then.
    ops: usize,
    /// The file on disk then, when read from disk.
    disk: ?Document.Disk,
};

/// The files a session has read or written, by real path.
pub const Tracker = struct {
    gpa: std.mem.Allocator,
    /// The session's author: its writes are its own undo steps.
    author: Buffer.Author,
    seen: std.StringHashMapUnmanaged(Seen) = .empty,

    pub fn init(gpa: std.mem.Allocator, author: Buffer.Author) Tracker {
        return .{ .gpa = gpa, .author = author };
    }

    pub fn deinit(t: *Tracker) void {
        t.clear();
        t.seen.deinit(t.gpa);
    }

    /// Forgets every path (a new session).
    pub fn clear(t: *Tracker) void {
        var it = t.seen.keyIterator();
        while (it.next()) |k| t.gpa.free(k.*);
        t.seen.clearRetainingCapacity();
    }

    fn note(t: *Tracker, real: []const u8, s: Seen) error{OutOfMemory}!void {
        if (t.seen.getPtr(real)) |p| {
            p.* = s;
            return;
        }
        if (t.seen.count() >= max_tracked) t.clear();
        const key = try t.gpa.dupe(u8, real);
        errdefer t.gpa.free(key);
        try t.seen.put(t.gpa, key, s);
    }
};

/// A read's or write's answer: done, or refused in words (`missing`: no
/// such file, ACP's "resource not found").
pub const Answer = union(enum) {
    ok: []const u8,
    refused: []const u8,
    missing: []const u8,
};

/// A write's: the file written, whether it was made, whether saved.
pub const Wrote = union(enum) {
    /// `before`: the text replaced (in the arena; "" for a new file),
    /// for a review of what swala applied, not what the agent says.
    ok: struct { open: *Files.Open, created: bool, saved: bool, before: []const u8 },
    refused: []const u8,
};

/// Where a path is: its real path, and whether there's a file.
const Place = union(enum) {
    ok: struct { real: []const u8, exists: bool },
    refused: []const u8,
};

fn place(files: *Files, arena: std.mem.Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!Place {
    // Before anything touches it: on Windows only a drive's path (`C:\\…`),
    // never a share (`\\\\host\\share`, `//host/share`, `\\\\?\\UNC\\…`: reaching
    // one sends the user's credentials to its host), a device, a stream,
    // `C:x` or `\\x` (#680 review).
    if (!localAbsolute(builtin.os.tag, path)) return .{ .refused = try std.fmt.allocPrint(arena, "{s} isn't an absolute path on this machine: give the whole path, from " ++ (if (builtin.os.tag == .windows) "its drive (C:\\)" else "/"), .{path}) };
    // Nor a link on the way to a share (#698 review).
    if (!@import("../dap/Client.zig").localAllTheWay(files.io, path)) return .{ .refused = try std.fmt.allocPrint(arena, "{s} leads through a link to a share or a path not on this machine: swala doesn't follow it", .{path}) };
    var exists = true;
    const real = files.dir.realPathFileAlloc(files.io, path, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => blk: {
            exists = false;
            const folder = std.fs.path.dirname(path) orelse "/";
            const real_folder = files.dir.realPathFileAlloc(files.io, folder, arena) catch |e2| switch (e2) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .refused = try std.fmt.allocPrint(arena, "The folder {s} isn't there: swala makes files, not folders", .{folder}) },
            };
            break :blk try std.fs.path.join(arena, &.{ real_folder, std.fs.path.basename(path) });
        },
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be reached: {t}", .{ path, e }) },
    };
    const rel = inside(root, real) orelse
        return .{ .refused = try std.fmt.allocPrint(arena, "{s} is outside the folder {s} (links followed): swala reads and writes only inside it", .{ path, root }) };
    // The names asked for, before links, and the names reached.
    for ([_][]const u8{ path, rel }) |names| {
        var it = std.mem.splitAny(u8, names, seps);
        while (it.next()) |p| if (guarded(p)) |name| return .{ .refused = try inGuarded(arena, path, name) };
    }
    // Each folder on the way (and the file, when there) by inode against
    // the `.git` and `.swala` of the root and of every folder before it,
    // links followed: another name for one (a case-folding file system,
    // a link to it) refused too.
    var seen: std.ArrayList(Guard) = .empty;
    var at: usize = real.len - rel.len - 1;
    // The folder open itself a git folder (a bare repository): nothing in it.
    switch (try gitShaped(files, arena, upTo(real, at))) {
        .no => {},
        .yes => return .{ .refused = try inGuarded(arena, path, ".git") },
        .unsure => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be checked: swala couldn't look inside {s}", .{ path, upTo(real, at) }) },
    }
    while (true) {
        const here = upTo(real, at);
        switch (try guardsIn(files, arena, here, &seen)) {
            .ok => {},
            .refused => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be checked: swala couldn't look inside {s}", .{ path, here }) },
        }
        if (at == real.len) break;
        const next = std.mem.indexOfAnyPos(u8, real, at + 1, seps) orelse real.len;
        if (next == real.len and !exists) break;
        const st = files.dir.statFile(files.io, real[0..next], .{}) catch |e| switch (e) {
            error.FileNotFound => break,
            else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be checked: {t}", .{ path, e }) },
        };
        for (seen.items) |g| if (g.inode == st.inode) return .{ .refused = try inGuarded(arena, path, g.name) };
        // A git folder by its shape, whatever it's called or however it's
        // reached (a gitfile's target, a linked store, a bare repository).
        if (st.kind == .directory) switch (try gitShaped(files, arena, real[0..next])) {
            .no => {},
            .yes => return .{ .refused = try inGuarded(arena, path, ".git") },
            .unsure => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be checked: swala couldn't look inside {s}", .{ path, real[0..next] }) },
        };
        at = next;
    }
    return .{ .ok = .{ .real = real, .exists = exists } };
}

/// `.git` or `.swala` when `part` could name one on some file system:
/// any case (U+017F `ſ` folding to `s`), Unicode's default-ignorable code
/// points left out (HFS+ ignores some), an NTFS short name (`git~1`,
/// `swala~1`) or stream (`:`), trailing dots and spaces (git's
/// `is_ntfs_dotgit` and `is_hfs_dotgit`, for both names). `place` also
/// compares each folder by inode with its parent's own two.
pub fn guarded(part: []const u8) ?[]const u8 {
    var buf: [8]u8 = undefined;
    var n: usize = 0;
    // Dots and spaces not stored yet: dropped at the name's end.
    var pend: [8]u8 = undefined;
    var trailing: usize = 0;
    var i: usize = 0;
    while (i < part.len) {
        // A stream: the rest is the stream's name, whatever it holds.
        if (part[i] == ':') break;
        const len = std.unicode.utf8ByteSequenceLength(part[i]) catch 1;
        const cp: ?u21 = if (i + len <= part.len) std.unicode.utf8Decode(part[i..][0..len]) catch null else null;
        i += if (cp != null) len else 1;
        if (cp) |c| if (Thread.hidden(c)) continue;
        // Not UTF-8, or not a letter any of the names folds from: no
        // match, so the name is nothing guarded.
        const ch: u8 = if (cp) |c| (if (c == 0x17f) 's' else if (c < 0x80) std.ascii.toLower(@intCast(c)) else return null) else return null;
        if (ch == '.' or ch == ' ') {
            if (trailing < pend.len) pend[trailing] = ch;
            trailing += 1;
            continue;
        }
        if (n + trailing + 1 > buf.len) return null;
        @memcpy(buf[n..][0..trailing], pend[0..trailing]);
        n += trailing;
        trailing = 0;
        buf[n] = ch;
        n += 1;
    }
    const name = buf[0..n];
    for ([_][2][]const u8{ .{ ".git", ".git" }, .{ "git~1", ".git" }, .{ ".swala", ".swala" }, .{ "swala~1", ".swala" } }) |x|
        if (std.mem.eql(u8, name, x[0])) return x[1];
    return null;
}

const Guard = struct { inode: std.Io.File.INode, name: []const u8 };

/// `folder`'s `.git` and `.swala`, links followed, onto `seen`; refused
/// when one is there but can't be looked at.
fn guardsIn(files: *Files, arena: std.mem.Allocator, folder: []const u8, seen: *std.ArrayList(Guard)) error{OutOfMemory}!enum { ok, refused } {
    for ([_][]const u8{ ".git", ".swala" }) |name| {
        const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, name });
        // A `.git` or `.swala` that's a link to a share refused before
        // it's followed (#702 review).
        if (!@import("../dap/Client.zig").localAllTheWay(files.io, p)) return .refused;
        const st = files.dir.statFile(files.io, p, .{}) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => continue,
            else => return .refused,
        };
        try seen.append(arena, .{ .inode = st.inode, .name = name });
    }
    return .ok;
}

/// `folder` holds what git's own folder does: `HEAD` and `objects` and
/// `refs`, or `HEAD` and `commondir` (a linked worktree's), as git's
/// `is_git_directory` asks.
fn gitShaped(files: *Files, arena: std.mem.Allocator, folder: []const u8) error{OutOfMemory}!enum { no, yes, unsure } {
    const has = struct {
        fn f(fs: *Files, a: std.mem.Allocator, dir: []const u8, name: []const u8) error{OutOfMemory}!?bool {
            const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
            // Any entry, a dangling link too: git reads a HEAD link.
            _ = fs.dir.statFile(fs.io, p, .{ .follow_symlinks = false }) catch |e| return switch (e) {
                error.FileNotFound, error.NotDir => false,
                else => null,
            };
            return true;
        }
    }.f;
    const head = try has(files, arena, folder, "HEAD") orelse return .unsure;
    if (!head) return .no;
    if (try has(files, arena, folder, "commondir") orelse return .unsure) return .yes;
    const objects = try has(files, arena, folder, "objects") orelse return .unsure;
    const refs = try has(files, arena, folder, "refs") orelse return .unsure;
    return if (objects and refs) .yes else .no;
}

fn inGuarded(arena: std.mem.Allocator, path: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is inside a {s} folder: swala doesn't let agents read or write there", .{ path, name });
}

/// `path` relative to `root` when inside it.
pub fn inside(root: []const u8, path: []const u8) ?[]const u8 {
    const r = std.mem.trimEnd(u8, root, seps);
    if (!std.mem.startsWith(u8, path, r) or path.len <= r.len + 1 or std.mem.indexOfScalar(u8, seps, path[r.len]) == null) return null;
    return path[r.len + 1 ..];
}

const localAbsolute = @import("../dap/Client.zig").localAbsolute;

/// `real`'s folder ending at `at`: a root keeps its separator (`/`, `C:\\`:
/// `C:` alone is the drive's working folder, #680).
fn upTo(real: []const u8, at: usize) []const u8 {
    if (at == 0) return real[0..@min(real.len, 1)];
    if (real[at - 1] == ':' and at < real.len) return real[0 .. at + 1];
    return real[0..at];
}

/// A path's separators: `\\` too on Windows (#680).
const seps = if (builtin.os.tag == .windows) "/\\" else "/";

/// The systems agents run on.
const runs_here = builtin.os.tag == .linux or builtin.os.tag == .windows;

fn looksBinary(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, Document.binary_probe)], 0) != null;
}

/// The agent's read of `path` (absolute), from line `line` (1-based;
/// null the first) for `limit` lines (null: all), inside `root` (the
/// folder's real path).
pub fn read(t: *Tracker, files: *Files, arena: std.mem.Allocator, root: []const u8, path: []const u8, line: ?u32, limit: ?u32) error{OutOfMemory}!Answer {
    const where = switch (try place(files, arena, root, path)) {
        .refused => |why| return .{ .refused = why },
        .ok => |p| p,
    };
    if (!where.exists) return .{ .missing = try std.fmt.allocPrint(arena, "No file at {s}", .{path}) };
    var seen: Seen = undefined;
    const text = if (files.find(where.real)) |o| blk: {
        const b = &o.doc.editor.buffer;
        if (b.len() > max_file) return .{ .refused = try tooBig(arena, path) };
        if (o.doc.binary()) return .{ .refused = try binaryWhy(arena, path) };
        seen = .{ .serial = o.serial, .ops = b.log.items.len, .disk = null };
        // Only the lines asked for copied, once the lines are counted.
        if (line != null or limit != null) if (b.text.lineStart((line orelse 1) - 1)) |from| {
            const to = if (limit) |k| b.text.lineStart(@as(usize, (line orelse 1) - 1) + k) orelse b.len() else b.len();
            if (to - from > max_read) return .{ .refused = try std.fmt.allocPrint(arena, "{s} is too long to send whole: ask for fewer lines (line and limit)", .{path}) };
            try t.note(where.real, seen);
            return .{ .ok = try b.text.dupe(arena, from, to) };
        };
        break :blk try b.text.dupe(arena, 0, b.len());
    } else blk: {
        const st = files.dir.statFile(files.io, where.real, .{}) catch |e| return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be read: {t}", .{ path, e }) };
        if (st.kind != .file) return .{ .refused = try notFile(arena, path) };
        if (st.size > max_file) return .{ .refused = try tooBig(arena, path) };
        const bytes = files.dir.readFileAlloc(files.io, where.real, arena, .limited(max_file + 1)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .{ .refused = try tooBig(arena, path) },
            else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be read: {t}", .{ path, e }) },
        };
        if (looksBinary(bytes)) return .{ .refused = try binaryWhy(arena, path) };
        seen = .{ .serial = 0, .ops = 0, .disk = .of(st) };
        break :blk bytes;
    };
    const out = linesOf(text, line orelse 1, limit);
    if (out.len > max_read) return .{ .refused = try std.fmt.allocPrint(arena, "{s} is too long to send whole: ask for fewer lines (line and limit)", .{path}) };
    try t.note(where.real, seen);
    return .{ .ok = out };
}

/// `text` from line `from` (1-based) for `limit` lines, each with its
/// line break.
fn linesOf(text: []const u8, from: u32, limit: ?u32) []const u8 {
    var start: usize = 0;
    var n: u32 = 1;
    while (n < from) : (n += 1) {
        start = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return "") + 1;
    }
    const count = limit orelse return text[start..];
    var end = start;
    var k: u32 = 0;
    while (k < count and end < text.len) : (k += 1) {
        end = if (std.mem.indexOfScalarPos(u8, text, end, '\n')) |e| e + 1 else text.len;
    }
    return text[start..end];
}

/// Whether `path` (absolute) is a file the agent may be shown: inside
/// `root` once links are resolved, not in a `.git` or `.swala`, there.
pub fn allowed(files: *Files, arena: std.mem.Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!bool {
    return switch (try place(files, arena, root, path)) {
        .ok => |p| p.exists,
        .refused => false,
    };
}

/// A file mentioned in a message (#518): its text to embed, or a link
/// to it (too big, binary, or `embed` false), or why it can't be sent
/// (outside the folder, a `.git` or `.swala`, not a file, missing).
pub const Mention = union(enum) {
    embed: struct { real: []const u8, text: []const u8 },
    link: struct { real: []const u8 },
    refused: []const u8,
};

/// `path` (absolute) as a mention: embedded when `embed`, it's text and
/// at most `max_embed` bytes (an open file's text as it is, noted read);
/// else a link. Checked as `read` checks a path.
pub fn mention(t: *Tracker, files: *Files, arena: std.mem.Allocator, root: []const u8, path: []const u8, embed: bool, max_embed: usize) error{OutOfMemory}!Mention {
    const where = switch (try place(files, arena, root, path)) {
        .refused => |why| return .{ .refused = why },
        .ok => |p| p,
    };
    if (!where.exists) return .{ .refused = try std.fmt.allocPrint(arena, "No file at {s}", .{path}) };
    const link: Mention = .{ .link = .{ .real = where.real } };
    if (files.find(where.real)) |o| {
        const b = &o.doc.editor.buffer;
        if (!embed or b.len() > max_embed or o.doc.binary()) return link;
        try t.note(where.real, .{ .serial = o.serial, .ops = b.log.items.len, .disk = null });
        return .{ .embed = .{ .real = where.real, .text = try b.text.dupe(arena, 0, b.len()) } };
    }
    const st = files.dir.statFile(files.io, where.real, .{}) catch |e| return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be read: {t}", .{ path, e }) };
    if (st.kind != .file) return .{ .refused = try notFile(arena, path) };
    if (!embed or st.size > max_embed) return link;
    const bytes = files.dir.readFileAlloc(files.io, where.real, arena, .limited(max_embed + 1)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return link,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be read: {t}", .{ path, e }) },
    };
    if (looksBinary(bytes) or !std.unicode.utf8ValidateSlice(bytes)) return link;
    try t.note(where.real, .{ .serial = 0, .ops = 0, .disk = .of(st) });
    return .{ .embed = .{ .real = where.real, .text = bytes } };
}

/// The agent's write of `content` to `path` (absolute), inside `root`.
pub fn write(t: *Tracker, files: *Files, arena: std.mem.Allocator, root: []const u8, path: []const u8, content: []const u8) error{OutOfMemory}!Wrote {
    const where = switch (try place(files, arena, root, path)) {
        .refused => |why| return .{ .refused = why },
        .ok => |p| p,
    };
    if (content.len > max_file) return .{ .refused = try tooBig(arena, path) };
    if (looksBinary(content)) return .{ .refused = try std.fmt.allocPrint(arena, "The text for {s} holds a NUL: swala writes only text", .{path}) };
    if (!where.exists) return create(t, files, arena, where.real, path, content);

    const st = files.dir.statFile(files.io, where.real, .{}) catch |e| return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be written: {t}", .{ path, e }) };
    if (st.kind != .file) return .{ .refused = try notFile(arena, path) };
    const seen = t.seen.get(where.real) orelse
        return .{ .refused = try std.fmt.allocPrint(arena, "Read {s} first (fs/read_text_file): swala writes only a file the agent has read", .{path}) };
    const was = files.find(where.real);
    const same = if (was) |o| blk: {
        // Changed on disk under its tab (another program, cut short): its
        // text isn't what's there.
        if (!std.meta.eql(o.doc.disk, Document.Disk.of(st))) break :blk false;
        const log = o.doc.editor.buffer.log.items;
        const from = if (seen.serial == o.serial) seen.ops else if (seen.serial == 0 and seen.disk != null and std.meta.eql(seen.disk.?, o.doc.disk)) 0 else break :blk false;
        if (from > log.len) break :blk false;
        for (log[from..]) |op| if (op.author != t.author) break :blk false;
        break :blk true;
    } else seen.serial == 0 and seen.disk != null and std.meta.eql(seen.disk.?, Document.Disk.of(st));
    if (!same) return .{ .refused = try std.fmt.allocPrint(arena, "{s} changed since the agent read it (someone else edited it, or the file on disk changed): read it again, then write", .{path}) };
    if (st.size > max_file) return .{ .refused = try tooBig(arena, path) };

    const o = was orelse files.open(where.real) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be opened: {t}", .{ path, e }) },
    };
    if (o.doc.binary()) return .{ .refused = try binaryWhy(arena, path) };
    const doc = &o.doc;
    const b = &doc.editor.buffer;
    const old = try b.text.dupe(arena, 0, b.len());
    const edits = try editsFor(arena, old, content);
    const clean = !doc.modified();
    b.edit(t.author, edits) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} couldn't be changed: {t}", .{ path, e }) },
    };
    _ = try doc.editor.finder.sync(b);
    const saved = clean and !doc.isUntitled() and inside(root, doc.target) != null and blk: {
        doc.save() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :blk false,
        };
        break :blk true;
    };
    try t.note(where.real, .{ .serial = o.serial, .ops = b.log.items.len, .disk = null });
    return .{ .ok = .{ .open = o, .created = false, .saved = saved, .before = old } };
}

/// A new file: created exclusively with `content`, then opened.
fn create(t: *Tracker, files: *Files, arena: std.mem.Allocator, real: []const u8, path: []const u8, content: []const u8) error{OutOfMemory}!Wrote {
    const file = files.dir.createFile(files.io, real, .{ .exclusive = true }) catch |e| switch (e) {
        error.PathAlreadyExists => return .{ .refused = try std.fmt.allocPrint(arena, "{s} appeared meanwhile: read it, then write", .{path}) },
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} can't be made: {t}", .{ path, e }) },
    };
    file.writeStreamingAll(files.io, content) catch |e| {
        file.close(files.io);
        files.dir.deleteFile(files.io, real) catch {};
        return .{ .refused = try std.fmt.allocPrint(arena, "{s} couldn't be written: {t}", .{ path, e }) };
    };
    file.close(files.io);
    const o = files.open(real) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s} was made but can't be opened: {t}", .{ path, e }) },
    };
    try t.note(real, .{ .serial = o.serial, .ops = o.doc.editor.buffer.log.items.len, .disk = null });
    return .{ .ok = .{ .open = o, .created = true, .saved = true, .before = "" } };
}

/// The edits turning `old` into `new`: one a changed run of lines.
pub fn editsFor(arena: std.mem.Allocator, old: []const u8, new: []const u8) error{OutOfMemory}![]Buffer.Edit {
    const hunks = try diff.lines(arena, old, new, .{});
    const a = try lineStarts(arena, old);
    const n = try lineStarts(arena, new);
    const out = try arena.alloc(Buffer.Edit, hunks.len);
    for (hunks, out) |h, *e| e.* = .{
        .from = a[h.a],
        .to = a[h.a + h.a_len],
        .text = new[n[h.b]..n[h.b + h.b_len]],
    };
    return out;
}

/// Where each line of `text` starts (as `git/diff.zig` splits it: each
/// with its `\n`), and its end last.
fn lineStarts(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]usize {
    var out: std.ArrayList(usize) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        try out.append(arena, at);
        at = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |e| e + 1 else text.len;
    }
    try out.append(arena, text.len);
    return out.items;
}

/// Undoes the session's last write to `path`; saved when it had no
/// unsaved edits.
pub fn undo(t: *Tracker, files: *Files, arena: std.mem.Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!Answer {
    const o = files.find(path) orelse return .{ .refused = try std.fmt.allocPrint(arena, "{s} isn't open: nothing to undo", .{path}) };
    const doc = &o.doc;
    const b = &doc.editor.buffer;
    const clean = !doc.modified();
    const done = b.undo(t.author) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Conflict => return .{ .refused = try std.fmt.allocPrint(arena, "{s} was edited since: the agent's change can't be taken back alone", .{path}) },
        else => return .{ .refused = try std.fmt.allocPrint(arena, "{s}: {t}", .{ path, e }) },
    };
    if (!done) return .{ .refused = try std.fmt.allocPrint(arena, "The agent has no change in {s} to undo", .{path}) };
    _ = try doc.editor.finder.sync(b);
    if (clean and inside(root, doc.target) != null) doc.save() catch {};
    // Forgotten, not noted: others' edits since the agent's last read
    // aren't ones it has seen. It reads again before writing.
    if (t.seen.fetchRemove(doc.target)) |kv| t.gpa.free(kv.key);
    return .{ .ok = "" };
}

fn tooBig(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is past {d} MiB: too big for swala to hand an agent", .{ path, max_file >> 20 });
}

fn binaryWhy(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is binary: swala reads and writes only text", .{path});
}

fn notFile(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s} isn't a regular file", .{path});
}

// --- tests

const testing = std.testing;
const Config = @import("../config.zig").Config;
const highlight = @import("../syntax/highlight.zig");

const Rig = struct {
    tmp: testing.TmpDir,
    config: Config,
    set: highlight.Set,
    files: Files,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    arena: std.heap.ArenaAllocator,
    t: Tracker,

    fn init(r: *Rig) !void {
        r.tmp = testing.tmpDir(.{});
        r.config = try Config.parse(testing.allocator, "{}", "config.json");
        r.set = highlight.Set.init(testing.allocator, &@import("../theme.zig").Theme.dark);
        r.files = .{ .gpa = testing.allocator, .io = testing.io, .dir = r.tmp.dir, .wake = .{ .ctx = &r.config, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call }, .config = &r.config, .set = &r.set };
        r.root = r.root_buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &r.root_buf)];
        r.arena = .init(testing.allocator);
        r.t = .init(testing.allocator, (1 << 30) + 1);
    }

    fn deinit(r: *Rig) void {
        r.t.deinit();
        r.arena.deinit();
        r.files.deinit();
        r.set.deinit();
        r.config.deinit();
        r.tmp.cleanup();
    }

    fn path(r: *Rig, rel: []const u8) []const u8 {
        return std.fs.path.join(r.arena.allocator(), &.{ r.root, rel }) catch unreachable;
    }

    fn put(r: *Rig, rel: []const u8, data: []const u8) !void {
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = data });
    }

    fn disk(r: *Rig, rel: []const u8) ![]u8 {
        return r.tmp.dir.readFileAlloc(testing.io, rel, r.arena.allocator(), .unlimited);
    }

    fn readOk(r: *Rig, rel: []const u8, line: ?u32, limit: ?u32) ![]const u8 {
        return switch (try read(&r.t, &r.files, r.arena.allocator(), r.root, r.path(rel), line, limit)) {
            .ok => |s| s,
            else => |x| {
                std.debug.print("read refused: {any}\n", .{x});
                return error.TestUnexpectedResult;
            },
        };
    }

    fn writeOf(r: *Rig, rel: []const u8, content: []const u8) !Wrote {
        return write(&r.t, &r.files, r.arena.allocator(), r.root, r.path(rel), content);
    }

    fn text(o: *Files.Open) ![]u8 {
        return o.doc.editor.text(testing.allocator);
    }
};

test "acp fs (#515): a read sees an open file's unsaved text, else the disk's; line and limit cut it" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.put("a.txt", "one\ntwo\nthree\nfour");
    try testing.expectEqualStrings("one\ntwo\nthree\nfour", try r.readOk("a.txt", null, null));
    try testing.expectEqualStrings("two\nthree\n", try r.readOk("a.txt", 2, 2));
    try testing.expectEqualStrings("four", try r.readOk("a.txt", 4, 10));
    try testing.expectEqualStrings("", try r.readOk("a.txt", 9, null));
    const o = try r.files.open(r.path("a.txt"));
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "zero\n" } });
    try testing.expectEqualStrings("zero\none\n", try r.readOk("a.txt", 1, 2));
    switch (try read(&r.t, &r.files, r.arena.allocator(), r.root, r.path("none.txt"), null, null)) {
        .missing => {},
        else => return error.TestUnexpectedResult,
    }
}

test "acp fs (#515): a write is one undo step of the changed lines only; the person's caret kept; saved when it was clean" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var big: std.ArrayList(u8) = .empty;
    for (0..200) |k| try big.print(r.arena.allocator(), "line {d}\n", .{k});
    try r.put("a.txt", big.items);
    const o = try r.files.open(r.path("a.txt"));
    // The person's caret on line 100.
    const at = std.mem.indexOf(u8, big.items, "line 100").?;
    try o.doc.editor.run(Buffer.local, .{ .select = .{ .tail = at, .head = at } });
    _ = try r.readOk("a.txt", null, null);
    var new = try r.arena.allocator().dupe(u8, big.items);
    new = try std.mem.replaceOwned(u8, r.arena.allocator(), new, "line 3\n", "line three\n");
    new = try std.mem.replaceOwned(u8, r.arena.allocator(), new, "line 190\n", "line 190\nadded\n");
    const ops = o.doc.editor.buffer.log.items.len;
    const w = (try r.writeOf("a.txt", new)).ok;
    try testing.expect(w.saved and !w.created);
    try testing.expectEqualStrings(new, try r.disk("a.txt"));
    // Two edits (a replace, an insertion), one group, the agent's.
    const log = o.doc.editor.buffer.log.items[ops..];
    try testing.expect(log.len >= 2);
    for (log) |op| {
        try testing.expectEqual(r.t.author, op.author);
        try testing.expectEqual(log[0].group, op.group);
        try testing.expect(op.removed.len + op.inserted.len < 30);
    }
    // The caret followed: still before "line 100" (moved by the 4 bytes
    // "three" adds over "3").
    const sel = try o.doc.editor.selectionsOf(Buffer.local);
    try testing.expectEqual(at + 4, sel.caret(&o.doc.editor.buffer, 0));
    // One undo takes it back; saved again.
    switch (try undo(&r.t, &r.files, r.arena.allocator(), r.root, r.path("a.txt"))) {
        .ok => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqualStrings(big.items, try r.disk("a.txt"));
}

test "acp fs (#515): after an undo the agent reads again: the person's edits since aren't taken as seen" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.put("a.txt", "a\nb\nc\n");
    const o = try r.files.open(r.path("a.txt"));
    _ = try r.readOk("a.txt", null, null);
    _ = (try r.writeOf("a.txt", "A\nb\nc\n")).ok;
    // The person edits another line, then the agent's write is undone.
    try o.doc.editor.run(Buffer.local, .{ .select = .{ .tail = 4, .head = 4 } });
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "mine " } });
    _ = (try undo(&r.t, &r.files, r.arena.allocator(), r.root, r.path("a.txt"))).ok;
    try testing.expect(std.mem.indexOf(u8, (try r.writeOf("a.txt", "stale\n")).refused, "Read ") != null);
    const t = try Rig.text(o);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("a\nb\nmine c\n", t);
}

test "acp fs (#515): a file with unsaved edits is changed, not saved" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.put("a.txt", "a\nb\n");
    const o = try r.files.open(r.path("a.txt"));
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    _ = try r.readOk("a.txt", null, null);
    const w = (try r.writeOf("a.txt", "xa\nB\n")).ok;
    try testing.expect(!w.saved);
    try testing.expectEqualStrings("a\nb\n", try r.disk("a.txt"));
    const t = try Rig.text(o);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("xa\nB\n", t);
}

test "acp fs (#515): the race: the agent reads, the person types, the agent's write refused and the person's text kept" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.put("a.txt", "a\nb\n");
    const o = try r.files.open(r.path("a.txt"));
    _ = try r.readOk("a.txt", null, null);
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "mine " } });
    const why = (try r.writeOf("a.txt", "agent\n")).refused;
    try testing.expect(std.mem.indexOf(u8, why, "read it again") != null);
    const t = try Rig.text(o);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("mine a\nb\n", t);
    // Read again: now it writes.
    _ = try r.readOk("a.txt", null, null);
    _ = (try r.writeOf("a.txt", "agent\n")).ok;
    // A second write after its own needs no read between.
    _ = (try r.writeOf("a.txt", "agent 2\n")).ok;
}

test "acp fs (#515): a closed file: read from disk, changed on disk (or cut short) since refused, else opened and written" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.put("a.txt", "a\nb\n");
    // Not read yet.
    try testing.expect(std.mem.indexOf(u8, (try r.writeOf("a.txt", "x\n")).refused, "Read ") != null);
    _ = try r.readOk("a.txt", null, null);
    try r.put("a.txt", "a\n"); // another program cuts it short
    try testing.expect(std.mem.indexOf(u8, (try r.writeOf("a.txt", "x\n")).refused, "read it again") != null);
    try testing.expectEqualStrings("a\n", try r.disk("a.txt"));
    _ = try r.readOk("a.txt", null, null);
    const w = (try r.writeOf("a.txt", "a\nc\n")).ok;
    try testing.expect(w.saved);
    try testing.expectEqualStrings("a\nc\n", try r.disk("a.txt"));
    try testing.expectEqual(w.open, r.files.find(r.path("a.txt")).?);
}

test "acp fs (#515): an open file cut short on disk under its tab: the write refused" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.put("a.txt", "a\nb\nc\n");
    _ = try r.files.open(r.path("a.txt"));
    _ = try r.readOk("a.txt", null, null);
    try r.put("a.txt", "a\n");
    try testing.expect(std.mem.indexOf(u8, (try r.writeOf("a.txt", "x\n")).refused, "read it again") != null);
}

test "acp fs (#515): a new file made exclusively and opened; its folder must be there" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const w = (try r.writeOf("new.txt", "hello\n")).ok;
    try testing.expect(w.created);
    try testing.expectEqualStrings("hello\n", try r.disk("new.txt"));
    try testing.expectEqual(w.open, r.files.find(r.path("new.txt")).?);
    try testing.expect(std.mem.indexOf(u8, (try r.writeOf("no/such/x.txt", "x")).refused, "isn't there") != null);
}

test "acp fs (#515): every path refused in words: relative, outside, through a link, .git, .swala, a folder, binary, too big" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, ".git");
    try r.tmp.dir.createDirPath(testing.io, "sub/.swala");
    try r.tmp.dir.createDirPath(testing.io, "dir");
    try r.put(".git/config", "x");
    try r.put("sub/.swala/config.json", "{}");
    try r.put("bin.dat", "ab\x00cd");
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(testing.io, .{ .sub_path = "o.txt", .data = "secret" });
    var obuf: [std.fs.max_path_bytes]u8 = undefined;
    const opath = obuf[0..try outside.dir.realPathFile(testing.io, "o.txt", &obuf)];
    try r.tmp.dir.symLink(testing.io, opath, "link.txt", .{});
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "rel/a.txt", "absolute" },
        .{ opath, "outside" },
        .{ r.path("link.txt"), "outside" },
        .{ r.path(".git/config"), ".git" },
        .{ r.path("sub/.swala/config.json"), ".swala" },
        .{ r.path("dir"), "regular file" },
        .{ r.path("bin.dat"), "binary" },
    };
    for (cases) |c| {
        const got = try read(&r.t, &r.files, a, r.root, c[0], null, null);
        try testing.expect(got == .refused);
        if (std.mem.indexOf(u8, got.refused, c[1]) == null) {
            std.debug.print("{s}: {s}\n", .{ c[0], got.refused });
            return error.TestUnexpectedResult;
        }
        const w = try write(&r.t, &r.files, a, r.root, c[0], "x");
        try testing.expect(w == .refused);
    }
    try testing.expectEqualStrings("secret", try outside.dir.readFileAlloc(testing.io, "o.txt", a, .unlimited));
    try testing.expect(std.mem.indexOf(u8, (try r.writeOf("t.txt", "a\x00b")).refused, "NUL") != null);
    // Other spellings of the two folders (a case-folding file system,
    // NTFS short names, HFS+'s ignored code points): refused, a new
    // file's name too.
    for ([_][]const u8{ ".GIT/x", "git~1/x", ".g\u{200c}it/x", ".git./x", ".Swala/x", "swala~1/x", ".swala /x", ".git:stream", ".sw\u{feff}ala/x", ".\u{17f}wala/x", ".g\u{ad}it/x", ".sw\u{2060}ala/x" }) |name| {
        try r.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(name) orelse ".");
        const got = try r.writeOf(name, "x");
        try testing.expect(got == .refused);
        // On Windows a stream is refused before its name is looked at.
        try testing.expect(std.mem.indexOf(u8, got.refused, "folder") != null or std.mem.indexOf(u8, got.refused, "this machine") != null);
    }
    try testing.expect(r.files.list.items.len == 0);
}

test "acp fs (#515 review): a folder open that is itself a bare repository: nothing in it reached" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.createDirPath(testing.io, "objects");
    try r.tmp.dir.createDirPath(testing.io, "refs");
    try r.put("HEAD", "ref: refs/heads/main\n");
    try r.put("description", "x");
    try testing.expect((try read(&r.t, &r.files, r.arena.allocator(), r.root, r.path("description"), null, null)) == .refused);
    try testing.expect((try r.writeOf("config", "x")) == .refused);
}

test "acp fs (#515): out of memory anywhere applies nothing" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var r: Rig = undefined;
            try r.init();
            defer r.deinit();
            r.t.gpa = gpa;
            try r.put("a.txt", "a\nb\nc\n");
            const o = try r.files.open(r.path("a.txt"));
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = read(&r.t, &r.files, arena.allocator(), r.root, r.path("a.txt"), null, null) catch return error.OutOfMemory;
            const before = o.doc.editor.buffer.log.items.len;
            _ = write(&r.t, &r.files, arena.allocator(), r.root, r.path("a.txt"), "a\nB\nc\n") catch |e| {
                try testing.expectEqual(before, o.doc.editor.buffer.log.items.len);
                return e;
            };
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "acp fs (#515 review): .git and .swala through a link, by another name reaching the same folder, or spelt with many dots, spaces or a stream: refused" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // `.git` a link to a folder in the project: by either name.
    try r.tmp.dir.createDirPath(testing.io, "inner/hooks");
    // A folder link on Windows is made as one (#680).
    try r.tmp.dir.symLink(testing.io, "inner", ".git", .{ .is_directory = true });
    for ([_][]const u8{ ".git/hooks/pre-commit", "inner/hooks/pre-commit" }) |name| {
        const got = try r.writeOf(name, "x");
        try testing.expect(std.mem.indexOf(u8, got.refused, ".git folder") != null);
    }
    // A git folder elsewhere in the project (`.git` a link to a store, a
    // worktree's gitfile, a bare repository): refused by its shape.
    try r.tmp.dir.createDirPath(testing.io, "store/proj.git/objects");
    try r.tmp.dir.createDirPath(testing.io, "store/proj.git/refs");
    try r.put("store/proj.git/HEAD", "ref: refs/heads/main\n");
    try r.put("store/proj.git/config", "[core]\n");
    try r.tmp.dir.createDirPath(testing.io, "proj");
    try r.tmp.dir.symLink(testing.io, ".." ++ std.fs.path.sep_str ++ "store" ++ std.fs.path.sep_str ++ "proj.git", "proj/.git", .{ .is_directory = true });
    for ([_][]const u8{ "store/proj.git/config", "proj/.git/config", "store/proj.git/hooks.txt" }) |name|
        try testing.expect(std.mem.indexOf(u8, (try r.writeOf(name, "x")).refused, ".git folder") != null);
    // A worktree's git folder (HEAD and commondir) too; a folder with a
    // HEAD file alone isn't one.
    try r.tmp.dir.createDirPath(testing.io, "wt/id");
    try r.put("wt/id/HEAD", "x");
    try r.put("wt/id/commondir", "../..");
    try testing.expect((try r.writeOf("wt/id/a", "x")) == .refused);
    try r.tmp.dir.createDirPath(testing.io, "docs");
    try r.put("docs/HEAD", "a heading");
    try testing.expect((try r.writeOf("docs/new.md", "x")) == .ok);
    // A HEAD that's a dangling link counts.
    try r.tmp.dir.createDirPath(testing.io, "dl/objects");
    try r.tmp.dir.createDirPath(testing.io, "dl/refs");
    try r.tmp.dir.symLink(testing.io, "nowhere", "dl/HEAD", .{});
    try testing.expect((try r.writeOf("dl/a", "x")) == .refused);
    // Spellings that once ran past the name's buffer, or weren't UTF-8.
    try testing.expectEqualStrings(".git", guarded(".git....................").?);
    try testing.expectEqualStrings(".swala", guarded(".swala                    ").?);
    try testing.expectEqualStrings(".git", guarded(".git:\xff").?);
    try testing.expectEqualStrings(".git", guarded(".G\u{200b}iT. .").?);
    try testing.expect(guarded(" git") == null);
    try testing.expect(guarded(".gitx") == null);
    try testing.expect(guarded(".g\xffit") == null);
    try testing.expect(guarded("src") == null);
}

test "acp fs (#518): a mention embeds a small text file, links a big or binary one or with embedding off; refuses what a read refuses" {
    if (!runs_here) return error.SkipZigTest; // the systems the composer runs on (#680)
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.arena.allocator();
    try r.put("small.txt", "hello\n");
    try r.put("bin.dat", "a\x00b");
    // A sparse 1 GB file: linked, never read.
    {
        var f = try r.tmp.dir.createFile(testing.io, "big.log", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, 1 << 30);
    }
    try r.tmp.dir.createDirPath(testing.io, ".git");
    try r.put(".git/config", "x");
    const m = try mention(&r.t, &r.files, a, r.root, r.path("small.txt"), true, 1 << 20);
    try testing.expectEqualStrings("hello\n", m.embed.text);
    // Embedded counts as read: a later write needs no read first.
    try testing.expect(r.t.seen.count() == 1);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, r.path("small.txt"), false, 1 << 20)) == .link);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, r.path("big.log"), true, 1 << 20)) == .link);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, r.path("bin.dat"), true, 1 << 20)) == .link);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, r.path(".git/config"), true, 1 << 20)) == .refused);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, "/etc/hostname", true, 1 << 20)) == .refused);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, r.path("gone.txt"), true, 1 << 20)) == .refused);
    try testing.expect((try mention(&r.t, &r.files, a, r.root, r.root, true, 1 << 20)) == .refused);
    // An open file: its unsaved text.
    const o = try r.files.open(r.path("small.txt"));
    try o.doc.editor.buffer.edit(1, &.{.{ .from = 0, .to = 5, .text = "howdy" }});
    try testing.expectEqualStrings("howdy\n", (try mention(&r.t, &r.files, a, r.root, r.path("small.txt"), true, 1 << 20)).embed.text);
}

test "acp fs (#680): Windows paths: drive-relative refused, .git reached by `\\` and in any case refused, a missing path outside refused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, ".git");
    try r.put(".git/config", "x");
    try r.put("ok.txt", "fine");
    const drive_rel = try std.fmt.allocPrint(a, "{s}ok.txt", .{r.root[0..2]});
    const cases = [_]struct { []const u8, []const u8 }{
        .{ drive_rel, "absolute" },
        .{ "\\ok.txt", "absolute" },
        .{ try std.fmt.allocPrint(a, "{s}\\.git\\config", .{r.root}), ".git" },
        .{ try std.fmt.allocPrint(a, "{s}\\.GIT\\config", .{r.root}), ".git" },
        .{ try std.fmt.allocPrint(a, "{s}/.Git/config", .{r.root}), ".git" },
        // Outside the folder and not there, whatever this machine's
        // drives hold (#698 review).
        .{ try std.fmt.allocPrint(a, "{s}swala-nowhere-698\\x.txt", .{r.root[0..3]}), "isn't there" },
        // A share is never touched: reaching one sends the user's Windows
        // credentials to its host (#680 review).
        .{ "\\\\host\\share\\x.txt", "absolute" },
        .{ "//host/share/x.txt", "absolute" },
        .{ "\\\\?\\UNC\\host\\share\\x.txt", "absolute" },
        .{ "\\\\.\\pipe\\x", "absolute" },
        .{ try std.fmt.allocPrint(a, "{s}\\ok.txt:stream", .{r.root}), "absolute" },
    };
    for (cases) |c| {
        const got = try read(&r.t, &r.files, a, r.root, c[0], null, null);
        if (got != .refused or std.mem.indexOf(u8, got.refused, c[1]) == null) {
            std.debug.print("{s}: {any}\n", .{ c[0], got });
            return error.TestUnexpectedResult;
        }
    }
    // Inside by `\\`: read.
    const ok = try read(&r.t, &r.files, a, r.root, try std.fmt.allocPrint(a, "{s}\\ok.txt", .{r.root}), null, null);
    try testing.expect(ok != .refused);
    try testing.expectEqualStrings("a.txt", inside("C:\\", "C:\\a.txt").?);
    try testing.expectEqual(null, inside("C:\\w", "C:\\wx\\a.txt"));
}

test "acp fs (#698 review): on Windows a link in the folder to a share is refused before it's followed; one to a folder inside reads" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "real");
    try r.put("real/x.txt", "here");
    // The same folder through this machine's admin share, and directly.
    const share = try std.fmt.allocPrint(a, "\\\\localhost\\{c}$\\{s}\\real", .{ r.root[0], r.root[3..] });
    r.tmp.dir.symLink(testing.io, share, "far", .{ .is_directory = true }) catch return error.SkipZigTest;
    try r.tmp.dir.symLink(testing.io, r.path("real"), "near", .{ .is_directory = true });
    const far = try read(&r.t, &r.files, a, r.root, r.path("far\\x.txt"), null, null);
    if (far != .refused or std.mem.indexOf(u8, far.refused, "link to a share") == null) {
        std.debug.print("{any}\n", .{far});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings("here", (try read(&r.t, &r.files, a, r.root, r.path("near\\x.txt"), null, null)).ok);
    // Through a `..` after a part that isn't there (#702 review).
    const around = try std.fmt.allocPrint(a, "{s}missing702\\..\\{s}\\far\\x.txt", .{ r.root[0..3], r.root[3..] });
    try testing.expect((try read(&r.t, &r.files, a, r.root, around, null, null)) == .refused);
    // A `.git` that's a link to a share, in a folder on the way.
    try r.tmp.dir.createDirPath(testing.io, "sub");
    try r.put("sub/y.txt", "y");
    try r.tmp.dir.symLink(testing.io, share, "sub/.git", .{ .is_directory = true });
    try testing.expect((try read(&r.t, &r.files, a, r.root, r.path("sub\\y.txt"), null, null)) == .refused);
}
