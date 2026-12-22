// SPDX-License-Identifier: MIT

//! Staging and unstaging (#202), as VS Code's "Stage Selected Ranges"
//! and Zed's project diff: a change (a hunk) or a whole file moved into
//! the index or back out, through `git/write.zig`. Headless: a file's
//! absolute path and line numbers in, the index written.
//!
//! - `stageChange`: the index→work tree change at a line of the work
//!   tree's text applied to the index's text.
//! - `unstageChange`: the HEAD→index change at a line of the index's
//!   text undone in it (HEAD's lines put back).
//! - `stageFile`: the work tree's text as the index's; a deleted file's
//!   entry taken out. `unstageFile`: HEAD's blob back, or the entry out.
//!
//! Bytes as they are: lines end at `\n` (a `\r` before it is the line's),
//! so line numbers match a diff of CRLF-to-LF text.
// ponytail: the work tree's text is the file on disk, as git sees it:
// unsaved edits aren't staged (the view says to save first). A symbolic
// link or a submodule isn't staged here.

const std = @import("std");
const Repo = @import("git/Repo.zig");
const object = @import("git/object.zig");
const write = @import("git/write.zig");
const diff = @import("git/diff.zig");
/// A repository's index, read.
pub const Index = @import("git/index.zig").Index;

/// The file's bytes `disk` and a document's text the same: as they are,
/// or with the file's CRLF line ends read as LF.
fn sameText(disk: []const u8, text: []const u8) bool {
    if (std.mem.eql(u8, disk, text)) return true;
    var i: usize = 0;
    var j: usize = 0;
    while (i < disk.len) : (i += 1) {
        if (disk[i] == '\r' and i + 1 < disk.len and disk[i + 1] == '\n') continue;
        if (j >= text.len or text[j] != disk[i]) return false;
        j += 1;
    }
    return j == text.len;
}

/// Two repository-relative paths the same: on Windows a backslash and
/// `/` alike (its paths come both ways), elsewhere byte for byte.
pub fn samePath(x: []const u8, y: []const u8) bool {
    // Elsewhere a backslash is a byte of a name (#469).
    if (comptime @import("builtin").os.tag != .windows) return std.mem.eql(u8, x, y);
    if (x.len != y.len) return false;
    for (x, y) |a, b| {
        const na: u8 = if (a == '\\') '/' else a;
        const nb: u8 = if (b == '\\') '/' else b;
        if (na != nb) return false;
    }
    return true;
}

pub const Error = error{
    /// Not in a repository's work tree, or not a file git would take.
    NotTracked,
    /// The repository couldn't be read.
    Unreadable,
    /// No change at that line.
    NoChange,
    /// The file is in conflict (a merge's stages, none settled).
    Conflicted,
    /// Lines picked from part of a replacement already staged: which of
    /// its new lines they stand for can't be told.
    Ambiguous,
    /// The file on disk isn't the text the lines were picked in.
    Stale,
} || write.Error;

/// A file in its repository.
pub const Ctx = struct {
    repo: Repo,
    /// The path in the work tree, `/`-separated.
    rel: []const u8,
    abs: []const u8,
    arena: std.heap.ArenaAllocator,

    /// The repository `abs` (an absolute path) is in; null outside any.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, abs: []const u8) Error!?Ctx {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = dir_buf[0 .. std.Io.Dir.cwd().realPathFile(io, std.fs.path.dirname(abs) orelse ".", &dir_buf) catch return null];
        var repo = (Repo.discover(gpa, io, dir, .{}) catch return error.Unreadable) orelse return null;
        errdefer repo.deinit();
        const tree = repo.work_tree orelse return null;
        const rel = try relPath(a, tree, dir, std.fs.path.basename(abs), @import("builtin").os.tag == .windows) orelse return null;
        return .{ .repo = repo, .rel = rel, .abs = try a.dupe(u8, abs), .arena = arena };
    }

    pub fn deinit(c: *Ctx) void {
        c.repo.deinit();
        c.arena.deinit();
    }

    /// HEAD's entry for the file: its blob and mode; null when HEAD has
    /// none (or no commit yet).
    pub fn headEntry(c: *Ctx) Error!?Entry {
        return headEntryIn(&c.repo, c.arena.allocator(), c.rel);
    }

    /// The index's stage-0 entry for the file; null when it has none.
    /// A file in conflict (a merge's stages, none settled) is
    /// `Conflicted`: its text isn't the index's empty one.
    pub fn indexEntry(c: *Ctx) Error!?Entry {
        var x = (c.repo.readIndex(c.repo.gpa) catch return error.Unreadable) orelse return null;
        defer x.deinit();
        return c.entryIn(&x);
    }

    /// `indexEntry` from an index read already (`x`, this file's
    /// repository's): many files against one read.
    pub fn entryIn(c: *const Ctx, x: *const Index) Error!?Entry {
        return entryOf(x, c.rel);
    }

    /// A blob's bytes (in the arena).
    pub fn blob(c: *Ctx, oid: object.Oid) Error![]const u8 {
        return blobIn(&c.repo, c.arena.allocator(), oid);
    }

    /// The index's text for the file: its entry's blob, else HEAD's
    /// (nothing staged), else none (empty).
    pub fn indexText(c: *Ctx) Error![]const u8 {
        if (try c.indexEntry()) |e| return c.blob(e.oid);
        return "";
    }

    /// `indexText` from an index read already (`x`).
    pub fn indexTextIn(c: *Ctx, x: *const Index) Error![]const u8 {
        if (try c.entryIn(x)) |e| return c.blob(e.oid);
        return "";
    }

    pub fn headText(c: *Ctx) Error![]const u8 {
        if (try c.headEntry()) |e| return c.blob(e.oid);
        return "";
    }

    /// The executable bit a whole file is staged with: the file's own
    /// where `core.fileMode` says it counts, else `executable`'s.
    pub fn diskExecutable(c: *Ctx) Error!bool {
        if (comptime !std.Io.File.Permissions.has_executable_bit) return c.wholeExecutable();
        if (!@import("git/status.zig").Config.read(c.repo.gpa, c.repo.io, &c.repo).file_mode) return c.wholeExecutable();
        const st = std.Io.Dir.cwd().statFile(c.repo.io, c.abs, .{}) catch return c.wholeExecutable();
        return st.permissions.toMode() & 0o100 != 0;
    }

    /// `executable` for a whole file: a conflict's stages are what it
    /// replaces, so HEAD's mode (else a regular file's), not a refusal.
    fn wholeExecutable(c: *Ctx) Error!bool {
        return c.executable() catch |e| switch (e) {
            error.Conflicted => if (try c.headEntry()) |h| h.mode == 0o100755 else false,
            else => e,
        };
    }

    /// The executable bit part of a file is staged with: the index's,
    /// else HEAD's, else the file's own.
    fn executable(c: *Ctx) Error!bool {
        if (try c.indexEntry()) |e| return e.mode == 0o100755;
        if (try c.headEntry()) |e| return e.mode == 0o100755;
        const st = std.Io.Dir.cwd().statFile(c.repo.io, c.abs, .{}) catch return false;
        if (comptime !std.Io.File.Permissions.has_executable_bit) return false;
        return st.permissions.toMode() & 0o100 != 0;
    }
};

/// HEAD's entry for path `rel` (`/`-separated) in `repo`, read into
/// `a`: `Ctx.headEntry` with a repository opened already (#420).
pub fn headEntryIn(repo: *Repo, a: std.mem.Allocator, rel: []const u8) Error!?Entry {
    var head_buf: [512]u8 = undefined;
    const commit_id = ((repo.head(&head_buf) catch return error.Unreadable).oid) orelse return null;
    const commit = (repo.read(a, commit_id) catch return error.Unreadable) orelse return error.Unreadable;
    var oid = (object.Commit.parse(commit.data) catch return error.Unreadable).tree;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        const tree = (repo.read(a, oid) catch return error.Unreadable) orelse return error.Unreadable;
        if (tree.kind != .tree) return error.Unreadable;
        var it: object.TreeIterator = .init(tree.data);
        const entry = while (it.next() catch return error.Unreadable) |e| {
            if (std.mem.eql(u8, e.name, part)) break e;
        } else return null;
        if (parts.peek() == null) {
            const k = entry.kind() orelse return null;
            if (k != .file and k != .executable) return error.NotTracked;
            return .{ .oid = entry.oid, .mode = if (k == .executable) 0o100755 else 0o100644 };
        }
        if (entry.kind() != .tree) return null;
        oid = entry.oid;
    }
    return null;
}

/// The stage-0 entry for path `rel` in index `x` (`Ctx.entryIn`).
pub fn entryOf(x: *const Index, rel: []const u8) Error!?Entry {
    var conflicted = false;
    for (x.entries) |e| if (std.mem.eql(u8, e.path, rel)) {
        if (e.stage != 0) {
            conflicted = true;
            continue;
        }
        if (e.mode != 0o100644 and e.mode != 0o100755) return error.NotTracked;
        return .{ .oid = e.oid, .mode = e.mode };
    };
    if (conflicted) return error.Conflicted;
    return null;
}

/// `entryOf` by binary search: the index is sorted by path, then stage
/// (`Index.parse` refuses one that isn't), for many lookups in one (#470).
pub fn sortedEntryOf(x: *const Index, rel: []const u8) Error!?Entry {
    const IE = @import("git/index.zig").Entry;
    var i = std.sort.lowerBound(IE, x.entries, rel, struct {
        fn order(key: []const u8, e: IE) std.math.Order {
            return std.mem.order(u8, key, e.path);
        }
    }.order);
    var conflicted = false;
    while (i < x.entries.len and std.mem.eql(u8, x.entries[i].path, rel)) : (i += 1) {
        const e = x.entries[i];
        if (e.stage != 0) {
            conflicted = true;
            continue;
        }
        if (e.mode != 0o100644 and e.mode != 0o100755) return error.NotTracked;
        return .{ .oid = e.oid, .mode = e.mode };
    }
    if (conflicted) return error.Conflicted;
    return null;
}

/// `headEntryIn` by binary search in HEAD's files flattened and sorted
/// (`status.Status.head`), no tree walked per file (#470).
pub fn headEntryOf(files: []const TreeFile, rel: []const u8) Error!?Entry {
    const i = std.sort.lowerBound(TreeFile, files, rel, struct {
        fn order(key: []const u8, f: TreeFile) std.math.Order {
            return std.mem.order(u8, key, f.path);
        }
    }.order);
    if (i < files.len and std.mem.eql(u8, files[i].path, rel)) return switch (files[i].mode) {
        0o100644, 0o100664 => .{ .oid = files[i].oid, .mode = 0o100644 },
        0o100755 => .{ .oid = files[i].oid, .mode = 0o100755 },
        0o120000, 0o160000 => error.NotTracked,
        else => null,
    };
    // A folder of HEAD's: not a file, as `headEntryIn` says. Its files
    // sort from `rel ++ "/"`, past names such as `rel.x` before them.
    const j = std.sort.lowerBound(TreeFile, files, rel, struct {
        fn order(key: []const u8, f: TreeFile) std.math.Order {
            return underOrder(f.path, key).invert();
        }
    }.order);
    if (j < files.len and files[j].path.len > rel.len and std.mem.startsWith(u8, files[j].path, rel) and files[j].path[rel.len] == '/') return error.NotTracked;
    return null;
}

/// `path` against `dir ++ "/"`, without making it.
fn underOrder(path: []const u8, dir: []const u8) std.math.Order {
    const n = @min(path.len, dir.len);
    const o = std.mem.order(u8, path[0..n], dir[0..n]);
    if (o != .eq) return o;
    if (path.len <= dir.len) return .lt;
    return std.math.order(path[dir.len], '/');
}

pub const TreeFile = @import("git/status.zig").TreeFile;

/// A blob's bytes from `repo`, read into `a`.
pub fn blobIn(repo: *Repo, a: std.mem.Allocator, oid: object.Oid) Error![]const u8 {
    const o = (repo.read(a, oid) catch return error.Unreadable) orelse return error.Unreadable;
    if (o.kind != .blob) return error.Unreadable;
    return o.data;
}

pub const Entry = struct { oid: object.Oid, mode: u32 };

/// `name` in the folder `dir`, as a path in the work tree at `tree`
/// (`/`-separated, as the index has it); null when `dir` isn't in it.
/// On Windows either separator, made `/`; elsewhere a backslash is part
/// of a name.
pub fn relPath(a: std.mem.Allocator, tree: []const u8, dir: []const u8, name: []const u8, windows: bool) error{OutOfMemory}!?[]u8 {
    const seps: []const u8 = if (windows) "/\\" else "/";
    if (!std.mem.startsWith(u8, dir, tree)) return null;
    if (dir.len > tree.len and std.mem.indexOfScalar(u8, seps, dir[tree.len]) == null) return null;
    const below = std.mem.trimStart(u8, dir[tree.len..], seps);
    const rel = if (below.len == 0) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ below, name });
    if (windows) std.mem.replaceScalar(u8, rel, '\\', '/');
    return rel;
}

/// Where each line of `text` starts, and its end.
fn starts(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u32 {
    var out: std.ArrayList(u32) = .empty;
    try out.append(a, 0);
    for (text, 0..) |ch, i| if (ch == '\n') try out.append(a, @intCast(i + 1));
    if (out.items[out.items.len - 1] != text.len) try out.append(a, @intCast(text.len));
    return out.items;
}

/// The hunk whose `b` side holds `line` (a deletion: the line it sits
/// before).
pub fn hunkAtB(hunks: []const diff.Hunk, line: u32) ?diff.Hunk {
    for (hunks) |h| if ((line >= h.b and line < h.b + h.b_len) or (h.b_len == 0 and line == h.b)) return h;
    return null;
}

/// `a` with lines `h.a ..+ h.a_len` replaced by `b`'s `h.b ..+ h.b_len`.
fn applied(a_alloc: std.mem.Allocator, a: []const u8, b: []const u8, h: diff.Hunk) error{OutOfMemory}![]u8 {
    const as = try starts(a_alloc, a);
    const bs = try starts(a_alloc, b);
    const a_last: u32 = @intCast(as.len - 1);
    const b_last: u32 = @intCast(bs.len - 1);
    const a_from = as[@min(h.a, a_last)];
    const a_to = as[@min(h.a + h.a_len, a_last)];
    const b_from = bs[@min(h.b, b_last)];
    const b_to = bs[@min(h.b + h.b_len, b_last)];
    return std.mem.concat(a_alloc, u8, &.{ a[0..a_from], b[b_from..b_to], a[a_to..] });
}

/// `a` with every one of `hunks` (in order, not overlapping, as `diff`
/// gives them) applied: their lines of `a` replaced by `b`'s, in one pass
/// (line starts found once, the result written once).
fn appliedMany(al: std.mem.Allocator, a: []const u8, b: []const u8, hunks: []const diff.Hunk) error{OutOfMemory}![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(al);
    defer scratch.deinit();
    const as = try starts(scratch.allocator(), a);
    const bs = try starts(scratch.allocator(), b);
    const a_last: u32 = @intCast(as.len - 1);
    const b_last: u32 = @intCast(bs.len - 1);
    var size: usize = a.len;
    for (hunks) |h| {
        size -= as[@min(h.a + h.a_len, a_last)] - as[@min(h.a, a_last)];
        size += bs[@min(h.b + h.b_len, b_last)] - bs[@min(h.b, b_last)];
    }
    const out = try al.alloc(u8, size);
    var at: usize = 0;
    var from: usize = 0;
    for (hunks) |h| {
        const a_from = as[@min(h.a, a_last)];
        const a_to = as[@min(h.a + h.a_len, a_last)];
        const piece = b[bs[@min(h.b, b_last)]..bs[@min(h.b + h.b_len, b_last)]];
        @memcpy(out[at..][0 .. a_from - from], a[from..a_from]);
        at += a_from - from;
        @memcpy(out[at..][0..piece.len], piece);
        at += piece.len;
        from = a_to;
    }
    @memcpy(out[at..], a[from..]);
    return out;
}

/// The file's bytes on disk; null when it's gone. Anything but a regular
/// file (a symbolic link above all: its target's bytes aren't the
/// file's) is refused, checked without following links.
fn diskText(c: *Ctx) Error!?[]const u8 {
    const st = std.Io.Dir.cwd().statFile(c.repo.io, c.abs, .{ .follow_symlinks = false }) catch |e| return switch (e) {
        error.FileNotFound => null,
        else => error.Unreadable,
    };
    if (st.kind != .file) return error.NotTracked;
    return std.Io.Dir.cwd().readFileAlloc(c.repo.io, c.abs, c.arena.allocator(), .limited(1 << 30)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => null,
        else => error.Unreadable,
    };
}

/// Stages the index→work tree changes in the work tree's lines `line`
/// ..+ `len` (at least the one at `line`): a change Review shows from
/// HEAD may be staged in part already, and only its rest is. A file
/// gone from disk: its deletion. Refused (`Changed`) when the index
/// changed since it was read.
pub fn stageChange(c: *Ctx, line: u32, len: u32) Error!void {
    const a = c.arena.allocator();
    const entry = try c.indexEntry();
    const base: write.Base = .{ .entry = if (entry) |e| .{ .oid = e.oid, .mode = e.mode } else null };
    const now = try diskText(c) orelse {
        if (entry == null) return error.NoChange;
        return write.unstageOver(&c.repo, c.rel, null, base);
    };
    const index_text = if (entry) |e| try c.blob(e.oid) else "";
    const hunks = try diff.lines(a, index_text, now, .{});
    // The changes touching the lines, applied together in one pass.
    var picked: std.ArrayList(diff.Hunk) = .empty;
    // A deletion counts at either edge of the lines (as Review's marks
    // count it unstaged); other changes when they overlap them.
    for (hunks) |h| if (if (h.b_len == 0)
        line <= h.b and h.b <= line + len
    else
        h.b < line + @max(len, 1) and line < h.b + h.b_len) try picked.append(a, h);
    if (picked.items.len == 0) return error.NoChange;
    const text = try appliedMany(a, index_text, now, picked.items);
    try write.stageOver(&c.repo, c.rel, text, try c.executable(), base);
}

/// Stages only some lines of the index→work tree changes (#417): the
/// lines removed since HEAD in `head_lines` (HEAD's numbers, mapped to
/// the index's through what's staged already; a line not in the index
/// any more is staged already) and the work tree's added lines in
/// `work_lines`. Inside a change, a removed line not picked stays and an
/// added one not picked is left out. Refused (`Changed`) when the index
/// changed since it was read; `NoChange` when the lines picked change
/// nothing.
/// `reviewed`: the text the line numbers were picked in; the file on
/// disk must still be it (another program may have replaced it, #469).
pub fn stageLines(c: *Ctx, head_lines: []const u32, work_lines: []const u32, reviewed: ?[]const u8) Error!void {
    const a = c.arena.allocator();
    const entry = try c.indexEntry();
    const base: write.Base = .{ .entry = if (entry) |e| .{ .oid = e.oid, .mode = e.mode } else null };
    const now = try diskText(c) orelse return error.NoChange;
    if (reviewed) |r| if (!sameText(now, r)) return error.Stale;
    const index_text = if (entry) |e| try c.blob(e.oid) else "";
    // HEAD's lines as the index's.
    var removed: std.AutoHashMapUnmanaged(u32, void) = .empty;
    if (head_lines.len > 0) {
        const head = try c.headEntry();
        const same = if (head) |h| if (entry) |e| std.meta.eql(h.oid, e.oid) else false else false;
        const staged: []const diff.Hunk = if (same) &.{} else try diff.lines(a, if (head) |h| try c.blob(h.oid) else "", index_text, .{});
        var picked: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (head_lines) |x| try picked.put(a, x, {});
        // Each staged replacement checked once (by its start).
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (head_lines) |x| {
            if (indexOf(staged, x)) |y| {
                try removed.put(a, y, {});
            } else if (replacedBy(staged, x)) |h| {
                // Replaced in the index already: what replaced it goes
                // in its place (only where the file differs from it),
                // when every line it replaced is picked; part of it is
                // refused before anything's written. A deletion staged
                // already has nothing in its place: nothing to tell.
                if (h.b_len == 0) continue;
                if ((try seen.getOrPut(a, h.a)).found_existing) continue;
                for (h.a..h.a + h.a_len) |k| if (!picked.contains(@intCast(k))) return error.Ambiguous;
                for (h.b..h.b + h.b_len) |y| try removed.put(a, @intCast(y), {});
            }
        }
    }
    var added: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (work_lines) |x| try added.put(a, x, {});
    const is = try starts(a, index_text);
    const ns = try starts(a, now);
    var out: std.ArrayList(u8) = .empty;
    var from: u32 = 0; // the index's next line to copy
    var changed = false;
    for (try diff.lines(a, index_text, now, .{})) |h| {
        try appendLine(a, &out, index_text[is[@min(from, is.len - 1)]..is[@min(h.a, is.len - 1)]]);
        for (h.a..h.a + h.a_len) |i| {
            if (removed.contains(@intCast(i))) {
                changed = true;
                continue;
            }
            try appendLine(a, &out, index_text[is[i]..is[i + 1]]);
        }
        for (h.b..h.b + h.b_len) |i| if (added.contains(@intCast(i))) {
            changed = true;
            try appendLine(a, &out, now[ns[i]..ns[i + 1]]);
        };
        from = h.a + h.a_len;
    }
    if (!changed) return error.NoChange;
    try appendLine(a, &out, index_text[is[@min(from, is.len - 1)]..]);
    try write.stageOver(&c.repo, c.rel, out.items, try c.executable(), base);
}

/// HEAD's line `x` in the index, through the changes `staged` (HEAD to
/// the index); null when `x` is in one of them (changed in the index).
/// Lines put after `out`: a newline first when what's there ends in a
/// line without one (the old last line, no longer last).
pub fn appendLine(a: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len == 0) return;
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
    try out.appendSlice(a, line);
}

/// The staged hunk that replaced HEAD's line `x`, when one did.
fn replacedBy(staged: []const diff.Hunk, x: u32) ?diff.Hunk {
    for (staged) |h| if (x >= h.a and x < h.a + h.a_len) return h;
    return null;
}

fn indexOf(staged: []const diff.Hunk, x: u32) ?u32 {
    var shift: i64 = 0;
    for (staged) |h| {
        if (x >= h.a and x < h.a + h.a_len) return null;
        if (h.a + h.a_len <= x) shift += @as(i64, h.b_len) - @as(i64, h.a_len) else break;
    }
    return @intCast(@as(i64, x) + shift);
}

/// Unstages the HEAD→index change at the index's `line`. Refused
/// (`Changed`) when the index changed since it was read.
pub fn unstageChange(c: *Ctx, line: u32) Error!void {
    return unstageAt(c, line, try c.indexEntry());
}

/// `unstageChange` against `entry`, the index's entry as read: the
/// change worked out from it, and written only over it.
fn unstageAt(c: *Ctx, line: u32, entry: ?Entry) Error!void {
    const a = c.arena.allocator();
    const base: write.Base = .{ .entry = if (entry) |e| .{ .oid = e.oid, .mode = e.mode } else null };
    const head_entry = try c.headEntry();
    const head = if (head_entry) |h| try c.blob(h.oid) else "";
    const index_text = if (entry) |e| try c.blob(e.oid) else "";
    const hunks = try diff.lines(a, head, index_text, .{});
    const h = hunkAtB(hunks, line) orelse return error.NoChange;
    // Reversed: the index's lines replaced by HEAD's.
    const back = try applied(a, index_text, head, .{ .a = h.b, .a_len = h.b_len, .b = h.a, .b_len = h.a_len });
    // Back to HEAD's whole: the entry as HEAD has it.
    if (std.mem.eql(u8, back, head)) {
        const he = head_entry orelse return write.unstageOver(&c.repo, c.rel, null, base);
        return write.unstageOver(&c.repo, c.rel, .{ .oid = he.oid, .mode = he.mode, .size = @truncate(head.len) }, base);
    }
    const exec = if (entry) |e| e.mode == 0o100755 else if (head_entry) |he| he.mode == 0o100755 else false;
    try write.stageOver(&c.repo, c.rel, back, exec, base);
}

/// The work tree's `line` as a line of the index's text: moved through
/// the index→work tree changes before it (one inside a change: its
/// start).
pub fn indexLine(c: *Ctx, line: u32) Error!u32 {
    const a = c.arena.allocator();
    const now = try diskText(c) orelse "";
    const hunks = try diff.lines(a, try c.indexText(), now, .{});
    var shift: i64 = 0;
    for (hunks) |h| {
        if (line < h.b) break;
        if (line < h.b + h.b_len) return h.a;
        shift += @as(i64, h.a_len) - @as(i64, h.b_len);
    }
    return @intCast(@max(0, @as(i64, line) + shift));
}

/// Stages the whole file as the work tree has it (deleted: its entry
/// taken out).
pub fn stageFile(c: *Ctx) Error!void {
    const now = try diskText(c) orelse return write.unstage(&c.repo, c.rel, null);
    try write.stage(&c.repo, c.rel, now, try c.diskExecutable());
}

/// Unstages the whole file: HEAD's entry back, or none.
pub fn unstageFile(c: *Ctx) Error!void {
    const h = try c.headEntry() orelse return write.unstage(&c.repo, c.rel, null);
    const size: u32 = @truncate((try c.blob(h.oid)).len);
    try write.unstage(&c.repo, c.rel, .{ .oid = h.oid, .mode = h.mode, .size = size });
}

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

/// A repository with `a.txt` committed as `committed`, then written as
/// `now`; its root (owned) and `a.txt`'s absolute path.
fn repoWith(tmp: *testing.TmpDir, committed: []const u8, now: []const u8) !?[2][]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testing.allocator.dupe(u8, buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)]);
    errdefer testing.allocator.free(root);
    const out = try git(root, &.{ "init", "-q", "-b", "main" }) orelse {
        testing.allocator.free(root);
        return null;
    };
    testing.allocator.free(out);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = committed });
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "commit", "-q", "-m", "first" } }) |args| testing.allocator.free((try git(root, args)).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = now });
    return .{ root, try std.fmt.allocPrint(testing.allocator, "{s}/a.txt", .{root}) };
}

/// git's diff from its first hunk on (the header names blobs).
fn expectHunks(root: []const u8, args: []const []const u8, want: []const u8) !void {
    const got = (try git(root, args)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got[std.mem.indexOf(u8, got, "@@") orelse 0 ..]);
}

fn expectGit(root: []const u8, args: []const []const u8, want: []const u8) !void {
    const got = (try git(root, args)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "staging (#202): one change of two staged, git agrees; unstaged, back to HEAD whole" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "1\n2\n3\n4\n5\n6\n7\n8\n", "1\nTWO\n3\n4\n5\n6\nSEVEN\n8\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try testing.expectEqualStrings("a.txt", c.rel);
    // The second change (line 7, 0-based 6) staged alone.
    try stageChange(&c, 6, 1);
    try expectHunks(root, &.{ "diff", "--cached", "--no-color", "-U0" }, "@@ -7 +7 @@\n-7\n+SEVEN\n");
    try expectHunks(root, &.{ "diff", "--no-color", "-U0" }, "@@ -2 +2 @@\n-2\n+TWO\n");
    // No change at a line between them.
    try testing.expectError(error.NoChange, stageChange(&c, 3, 1));
    // Unstaged by the index's line: back to HEAD, nothing staged.
    try unstageChange(&c, 6);
    try expectGit(root, &.{ "diff", "--cached", "--name-only" }, "");
    try expectGit(root, &.{ "status", "--porcelain" }, " M a.txt\n");
}

test "staging (#202): a work tree line maps to the index's through the changes before it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "a\nb\nc\n", "new\nnew\na\nb\nc\nd\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    var c = (try Ctx.open(testing.allocator, testing.io, paths[1])).?;
    defer c.deinit();
    // "b" is line 3 now, line 1 in the index.
    try testing.expectEqual(1, try indexLine(&c, 3));
    // Inside the added lines: the change's place.
    try testing.expectEqual(0, try indexLine(&c, 1));
    // The added end staged, then unstaged at the index's line 3.
    try stageChange(&c, 5, 1);
    try testing.expectEqualStrings("a\nb\nc\nd\n", try c.indexText());
    try unstageChange(&c, 3);
    try testing.expectEqualStrings("a\nb\nc\n", try c.indexText());
}

test "staging (#202): whole files: a new one added and taken back out, a deleted one, CRLF kept as it is" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "x\r\ny\r\n", "x\r\nY\r\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try stageChange(&c, 1, 1);
    try testing.expectEqualStrings("x\r\nY\r\n", try c.indexText());
    try unstageFile(&c);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "n\n" });
    const new_abs = try std.fmt.allocPrint(testing.allocator, "{s}/new.txt", .{root});
    defer testing.allocator.free(new_abs);
    var n = (try Ctx.open(testing.allocator, testing.io, new_abs)).?;
    defer n.deinit();
    try stageFile(&n);
    try expectGit(root, &.{ "status", "--porcelain" }, " M a.txt\nA  new.txt\n");
    try unstageFile(&n);
    try tmp.dir.deleteFile(testing.io, "a.txt");
    try stageFile(&c);
    try expectGit(root, &.{ "status", "--porcelain" }, "D  a.txt\n?? new.txt\n");
    // Outside any repository: none.
    try testing.expect(try Ctx.open(testing.allocator, testing.io, "/a.txt") == null);
}

test "staging (#202): a symbolic link is refused, never staged as what it points to" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "a\n", "a\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "private\n" });
    try tmp.dir.deleteFile(testing.io, "a.txt");
    try tmp.dir.symLink(testing.io, "secret", "a.txt", .{});
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try testing.expectError(error.NotTracked, stageFile(&c));
    try testing.expectError(error.NotTracked, stageChange(&c, 0, 1));
    try expectGit(root, &.{ "diff", "--cached", "--name-only" }, "");
}

test "staging (#298 review): a deleted file's change staged is the deletion, not an empty file" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "x\n", "x\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    try tmp.dir.deleteFile(testing.io, "a.txt");
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try stageChange(&c, 0, 1);
    try expectGit(root, &.{ "status", "--porcelain" }, "D  a.txt\n");
}

test "staging (#298 review): a selected change whose start is staged already stages its unstaged rest" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "a\nb\nc\n", "a\nB\nc\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a\nB\nC\n" });
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    // HEAD→now's change is lines 1–2; the index→now one is line 2 alone.
    try stageChange(&c, 1, 2);
    try testing.expectEqualStrings("a\nB\nC\n", try c.indexText());
}

test "staging (#298 review): a whole file staged takes the work tree's executable bit" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "x\n", "x\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    const f = try tmp.dir.openFile(testing.io, "a.txt", .{});
    try f.setPermissions(testing.io, .fromMode(0o755));
    f.close(testing.io);
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try stageFile(&c);
    try expectGit(root, &.{ "diff", "--cached", "--summary" }, " mode change 100644 => 100755 a.txt\n");
}

test "staging (#298 review): a conflicted file's index text is refused, not read as empty" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "1\n", "1\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    testing.allocator.free((try git(root, &.{ "checkout", "-q", "-b", "other" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "2\n" });
    testing.allocator.free((try git(root, &.{ "commit", "-q", "-am", "two" })).?);
    testing.allocator.free((try git(root, &.{ "checkout", "-q", "main" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "3\n" });
    testing.allocator.free((try git(root, &.{ "commit", "-q", "-am", "three" })).?);
    try testing.expectError(error.GitFailed, git(root, &.{ "merge", "-q", "other" }));
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try testing.expectError(error.Conflicted, c.indexText());
}

test "staging (#332 review): a conflict resolved and saved stages whole with core.fileMode off, its stages replaced" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "1\n", "1\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    testing.allocator.free((try git(root, &.{ "config", "core.fileMode", "false" })).?);
    testing.allocator.free((try git(root, &.{ "checkout", "-q", "-b", "other" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "2\n" });
    testing.allocator.free((try git(root, &.{ "commit", "-q", "-am", "two" })).?);
    testing.allocator.free((try git(root, &.{ "checkout", "-q", "main" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "3\n" });
    testing.allocator.free((try git(root, &.{ "commit", "-q", "-am", "three" })).?);
    try testing.expectError(error.GitFailed, git(root, &.{ "merge", "-q", "other" }));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "resolved\n" });
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    try stageFile(&c);
    const staged = (try git(root, &.{ "ls-files", "-s" })).?;
    defer testing.allocator.free(staged);
    // One stage-0 entry, not a regular file's mode made executable.
    try testing.expect(std.mem.startsWith(u8, staged, "100644 "));
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, staged, "\n"), "\t0\ta.txt") or std.mem.indexOf(u8, staged, " 0\ta.txt") != null);
    try testing.expectEqual(1, std.mem.count(u8, staged, "\n"));
}

test "staging (#298 review): a path below the work tree in index form, either separator on Windows" {
    const a = testing.allocator;
    const posix = (try relPath(a, "/r", "/r/sub", "n", false)).?;
    defer a.free(posix);
    try testing.expectEqualStrings("sub/n", posix);
    const win = (try relPath(a, "C:\\r", "C:\\r\\sub\\deep", "n", true)).?;
    defer a.free(win);
    try testing.expectEqualStrings("sub/deep/n", win);
    const top = (try relPath(a, "C:\\r", "C:\\r", "n", true)).?;
    defer a.free(top);
    try testing.expectEqualStrings("n", top);
    // A folder that only starts with the tree's name isn't in it; a
    // backslash in a POSIX name is part of the name.
    try testing.expect(try relPath(a, "/r", "/rr", "n", false) == null);
    const odd = (try relPath(a, "/r", "/r/a\\b", "n", false)).?;
    defer a.free(odd);
    try testing.expectEqualStrings("a\\b/n", odd);
}

test "staging (#332 review): many changes applied in one pass: the result of applying each, its allocations not one per change" {
    const a = testing.allocator;
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(a);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(a);
    for (0..1000) |i| {
        try old.print(a, "line {d}\n", .{i});
        try new.print(a, "{s} {d}\n", .{ if (i % 2 == 0) "LINE" else "line", i });
    }
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const hunks = try diff.lines(arena.allocator(), old.items, new.items, .{});
    try testing.expect(hunks.len >= 400);
    // One by one, from the last back: what it must equal.
    var want: []const u8 = old.items;
    var k = hunks.len;
    while (k > 0) {
        k -= 1;
        want = try applied(arena.allocator(), want, new.items, hunks[k]);
    }
    var counting: std.testing.FailingAllocator = .init(a, .{});
    const got = try appliedMany(counting.allocator(), old.items, new.items, hunks);
    defer counting.allocator().free(got);
    try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings(new.items, got);
    try testing.expect(counting.alloc_index < 16);
}

test "staging (#332 review): an unstage worked out from one index, the index changed since: refused, the newer index kept" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "1\n2\n3\n4\n5\n6\n7\n8\n", "1\nTWO\n3\n4\n5\n6\nSEVEN\n8\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    // Both changes staged, then that index read.
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    const seen = try c.indexEntry();
    // Another program stages something newer.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "1\nTWO\n3\nFOUR\n5\n6\nSEVEN\n8\n" });
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    // Unstaging one change as of the index first read: refused.
    try testing.expectError(error.Changed, unstageAt(&c, 6, seen));
    try expectGit(root, &.{ "show", ":a.txt" }, "1\nTWO\n3\nFOUR\n5\n6\nSEVEN\n8\n");
    // One change staged, read; a newer one staged meanwhile: unstaging
    // the one (back to HEAD whole) refused too.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "1\nTWO\n3\n4\n5\n6\n7\n8\n" });
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    const one = try c.indexEntry();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "1\nTWO\n3\n4\n5\n6\n7\nEIGHT\n" });
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    try testing.expectError(error.Changed, unstageAt(&c, 1, one));
    try expectGit(root, &.{ "show", ":a.txt" }, "1\nTWO\n3\n4\n5\n6\n7\nEIGHT\n");
}

test "staging (#332 review): a change whose replaced line is staged stages the deletion just after it too" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // HEAD a b c; work tree a B (b replaced, c gone); B staged alone.
    const paths = try repoWith(&tmp, "a\nb\nc\n", "a\nB\nc\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a\nB\n" });
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    // Review's change from HEAD: the work tree's line 1, one long.
    try stageChange(&c, 1, 1);
    try expectGit(root, &.{ "show", ":a.txt" }, "a\nB\n");
}

test "staging (#332 review): only the mode changed in the index since it was read: refused, the mode kept" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "1\n2\n3\n4\n5\n6\n7\n8\n", "1\nTWO\n3\n4\n5\n6\nSEVEN\n8\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    testing.allocator.free((try git(root, &.{ "add", "a.txt" })).?);
    const seen = try c.indexEntry();
    testing.allocator.free((try git(root, &.{ "update-index", "--chmod=+x", "a.txt" })).?);
    try testing.expectError(error.Changed, unstageAt(&c, 6, seen));
    try testing.expectError(error.Changed, unstageAt(&c, 1, seen));
    const staged = (try git(root, &.{ "ls-files", "-s", "a.txt" })).?;
    defer testing.allocator.free(staged);
    try testing.expect(std.mem.startsWith(u8, staged, "100755 "));
}

test "staging (#417): only the lines picked staged: a removed one not picked kept, an added one not picked left out; git agrees" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Lines 2–3 (HEAD's 1, 2) replaced by three new ones.
    const paths = try repoWith(&tmp, "1\n2\n3\n4\n", "1\nA\nB\nC\n4\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    const root, const abs = paths;
    var c = (try Ctx.open(testing.allocator, testing.io, abs)).?;
    defer c.deinit();
    // "2" removed and "B" added picked; "3" kept, "A" and "C" left out.
    try stageLines(&c, &.{1}, &.{2}, null);
    try testing.expectEqualStrings("1\n3\nB\n4\n", try c.indexText());
    try expectHunks(root, &.{ "diff", "--cached", "--no-color", "-U0" }, "@@ -2 +1,0 @@\n-2\n@@ -3,0 +3 @@\n+B\n");
    // Nothing picked inside a change: nothing to stage.
    try testing.expectError(error.NoChange, stageLines(&c, &.{}, &.{0}, null));
    // Picked in a text the file isn't now: refused, the index as it was.
    try testing.expectError(error.Stale, stageLines(&c, &.{2}, &.{3}, "1\nA\nX\nC\n4\n"));
    try testing.expectEqualStrings("1\n3\nB\n4\n", try c.indexText());
    try testing.expect(sameText("a\r\nb\r\n", "a\nb\n"));
    try testing.expect(!sameText("a\r\nb\r\n", "a\nc\n"));
}

test "staging (#417): HEAD's lines picked map to the index's through what's staged already" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "a\nb\nc\nd\n", "new\nb\nc\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    var c = (try Ctx.open(testing.allocator, testing.io, paths[1])).?;
    defer c.deinit();
    // "a" → "new" staged first: the index is "new\nb\nc\nd\n".
    try stageChange(&c, 0, 1);
    // HEAD's line 3 ("d") is the index's line 3 still: its removal staged.
    try stageLines(&c, &.{3}, &.{}, null);
    try testing.expectEqualStrings("new\nb\nc\n", try c.indexText());
    // HEAD's line 0 ("a") is staged already (not in the index): nothing.
    try testing.expectError(error.NoChange, stageLines(&c, &.{0}, &.{}, null));
}

test "staging (#469): a HEAD line the index replaced already goes with its replacement; a line added after an unterminated last one is a line of its own" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        // HEAD "a", the index "A", the file "B".
        const paths = try repoWith(&tmp, "a\n", "A\n") orelse return error.SkipZigTest;
        defer for (paths) |p| testing.allocator.free(p);
        testing.allocator.free((try git(paths[0], &.{ "add", "a.txt" })).?);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "B\n" });
        var c = (try Ctx.open(testing.allocator, testing.io, paths[1])).?;
        defer c.deinit();
        try stageLines(&c, &.{0}, &.{0}, null);
        try testing.expectEqualStrings("B\n", try c.indexText());
    }
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const paths = try repoWith(&tmp, "old", "a\nb\n") orelse return error.SkipZigTest;
        defer for (paths) |p| testing.allocator.free(p);
        var c = (try Ctx.open(testing.allocator, testing.io, paths[1])).?;
        defer c.deinit();
        // The added lines picked, "old" (no newline) kept.
        try stageLines(&c, &.{}, &.{ 0, 1 }, null);
        try testing.expectEqualStrings("old\na\nb\n", try c.indexText());
    }
}

/// HEAD's lines brought back, then the work tree's lines kept, each a
/// line of its own: one that ended the file without a newline gets one
/// when another follows it.
pub fn linesBack(a: std.mem.Allocator, base: []const []const u8, kept: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (base) |l| try appendLine(a, &out, l);
    for (kept) |l| try appendLine(a, &out, l);
    return out.items;
}

test "linesBack (#469): a line brought back without a newline stays apart from a kept one; the file's last form kept when none follows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("old\nmore\n", try linesBack(a, &.{"old"}, &.{"more\n"}));
    try std.testing.expectEqualStrings("old", try linesBack(a, &.{"old"}, &.{}));
    try std.testing.expectEqualStrings("a\nb", try linesBack(a, &.{"a\n"}, &.{"b"}));
}

test "staging (#469): part of a staged replacement picked is refused, nothing written; all of it takes its replacement" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // HEAD "a b", the index "A B", the file "X".
    const paths = try repoWith(&tmp, "a\nb\n", "A\nB\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    testing.allocator.free((try git(paths[0], &.{ "add", "a.txt" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "X\n" });
    var c = (try Ctx.open(testing.allocator, testing.io, paths[1])).?;
    defer c.deinit();
    try testing.expectError(error.Ambiguous, stageLines(&c, &.{0}, &.{0}, null));
    try testing.expectEqualStrings("A\nB\n", try c.indexText());
    try stageLines(&c, &.{ 0, 1 }, &.{0}, null);
    try testing.expectEqualStrings("X\n", try c.indexText());
}

test "staging (#469): a line beside a deletion staged already stages, the deletion kept" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try repoWith(&tmp, "a\nb\nc\n", "c\n") orelse return error.SkipZigTest;
    defer for (paths) |p| testing.allocator.free(p);
    testing.allocator.free((try git(paths[0], &.{ "add", "a.txt" })).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "X\nb\nc\n" });
    var c = (try Ctx.open(testing.allocator, testing.io, paths[1])).?;
    defer c.deinit();
    try stageLines(&c, &.{0}, &.{0}, null);
    try testing.expectEqualStrings("X\nc\n", try c.indexText());
}

test "samePath: a backslash is a separator on Windows only (#469)" {
    try std.testing.expect(samePath("a/b/f", "a/b/f"));
    try std.testing.expect(!samePath("a/b/f", "a/c/f"));
    try std.testing.expectEqual(@import("builtin").os.tag == .windows, samePath("a\\b/f", "a/b/f"));
}

test "staging (#470): sortedEntryOf and headEntryOf answer as entryOf and headEntryIn do, for every path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the link
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const paths_ = try repoWith(&tmp, "a\n", "a\n") orelse return error.SkipZigTest;
    defer for (paths_) |x| testing.allocator.free(x);
    const root = paths_[0];
    try tmp.dir.createDirPath(testing.io, "dir/deep");
    for ([_][]const u8{ "dir/b", "dir/deep/c", "dir.x", "z" }) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f, .data = f });
    try tmp.dir.symLink(testing.io, "z", "link", .{});
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "update-index", "--chmod=+x", "z" }, &.{ "commit", "-q", "-m", "more" }, &.{ "rm", "-q", "--cached", "dir.x" } }) |args|
        testing.allocator.free((try git(root, args)).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new", .data = "n" });
    testing.allocator.free((try git(root, &.{ "add", "new" })).?);
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idx = (try repo.readIndex(testing.allocator)).?;
    defer idx.deinit();
    var hb: [512]u8 = undefined;
    const head = try @import("git/status.zig").commitFiles(a, &repo, (try repo.head(&hb)).oid.?);
    var paths: std.ArrayList([]const u8) = .empty;
    for (idx.entries) |e| try paths.append(a, e.path);
    for (head) |f| try paths.append(a, f.path);
    try paths.appendSlice(a, &.{ "", "zzz", "a", "dir", "dir/zzz", "dir/deep", "dir.x/q" });
    var n: usize = 0;
    for (paths.items) |p| {
        const want_x = entryOf(&idx, p);
        const got_x = sortedEntryOf(&idx, p);
        try testing.expectEqualDeep(want_x, got_x);
        const want_h = headEntryIn(&repo, a, p);
        const got_h = headEntryOf(head, p);
        try testing.expectEqualDeep(want_h, got_h);
        if (want_x catch null) |_| n += 1;
    }
    try testing.expect(n > 0);
}
