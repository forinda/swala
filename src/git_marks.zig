// SPDX-License-Identifier: MIT

//! The file shown, against HEAD (#23): which of its lines were added,
//! changed, or have lines deleted above them, for the gutter's change
//! bars, as VS Code's and Zed's. HEAD's text of the file is read once
//! (`Repo`: the repository found from the file's folder; HEAD's commit,
//! its tree walked down the file's path, the blob), and again when the
//! window gets the focus back (`stale`: a commit made elsewhere). The
//! diff (`git/diff.zig`, histogram) runs on a thread of its own over a
//! snapshot of the text, after each edit: a frame never waits for it, and
//! shows the last hunks found until the next come.
// ponytail: against HEAD only, not the index (VS Code's quick diff);
// a thread per diff, the whole text diffed again after each edit (a
// 100,000-line file: `diff_lines` in the benches); no clean or smudge
// filters, so a file git converts reads as changed throughout.

const std = @import("std");
const Rope = @import("rope.zig").Rope;
const Repo = @import("git/Repo.zig");
const object = @import("git/object.zig");
const diff = @import("git/diff.zig");

const log = std.log.scoped(.swala);

pub const Done = Rope.Done;

pub const Marks = struct {
    /// What everything here is allocated with: the first `poll`'s.
    gpa: ?std.mem.Allocator = null,
    /// The file the marks are for; empty before the first.
    path: std.ArrayList(u8) = .empty,
    /// The opening of the file they're for (`Files.Open.serial`; 0 none):
    /// a file closed and opened again starts its count of changes over,
    /// so its path and count alone don't tell them apart (#469).
    owner: u64 = 0,
    /// HEAD's text of `path` (CRLF read as LF when the file is); null
    /// when not in HEAD or not in a repository: no marks.
    base: ?[]u8 = null,
    /// `base` read for `path` since the last `stale`.
    base_read: bool = false,
    /// Counts each new `base`: what a copy of it is kept by (an address
    /// may be used again by the next).
    generation: u32 = 0,
    /// What changed, for the text when its buffer had made `changes`
    /// changes.
    hunks: []diff.Hunk = &.{},
    changes: ?usize = null,
    job: ?*Job = null,

    const Job = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        path: []u8,
        crlf: bool,
        /// HEAD's text to diff against, or null to read it first.
        base: ?[]u8,
        read_base: bool,
        text: Rope,
        changes: usize,
        wake: Done,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        hunks: error{OutOfMemory}![]diff.Hunk = &.{},

        fn run(j: *Job) void {
            if (j.read_base) j.base = readBase(j.gpa, j.io, j.path, j.crlf);
            j.hunks = if (j.base) |b| hunksOf(j.gpa, b, &j.text) else &.{};
            j.done.store(true, .release);
            j.wake.call(j.wake.ctx);
        }

        fn hunksOf(gpa: std.mem.Allocator, base: []const u8, text: *const Rope) error{OutOfMemory}![]diff.Hunk {
            const now = try text.dupe(gpa, 0, text.len());
            defer gpa.free(now);
            return diff.lines(gpa, base, now, .{});
        }

        fn free(j: *Job) void {
            j.thread.join();
            j.text.deinit();
            j.gpa.free(j.path);
        }
    };

    pub fn deinit(m: *Marks) void {
        const gpa = m.gpa orelse return;
        if (m.job) |j| {
            j.free();
            if (j.read_base) if (j.base) |b| gpa.free(b);
            if (j.hunks) |h| gpa.free(h) else |_| {}
            gpa.destroy(j);
        }
        m.path.deinit(gpa);
        if (m.base) |b| gpa.free(b);
        gpa.free(m.hunks);
        m.* = undefined;
    }

    /// HEAD may have moved: read it again at the next `poll`.
    pub fn stale(m: *Marks) void {
        m.base_read = false;
    }

    /// For the opening `serial` from now on: another's marks dropped
    /// (the next `poll` reads them afresh).
    pub fn own(m: *Marks, serial: u64) void {
        if (m.owner == serial) return;
        m.owner = serial;
        m.path.clearRetainingCapacity();
        m.base_read = false;
    }

    /// Takes a finished diff, and starts one when the file shown, its
    /// text or HEAD's changed since the last (one at a time). Never waits.
    /// `path` absolute; `any_gpa` thread-safe, kept from the first call.
    pub fn poll(m: *Marks, any_gpa: std.mem.Allocator, io: std.Io, path: []const u8, crlf: bool, text: *const Rope, changes: usize, wake: Done) void {
        if (m.gpa == null) m.gpa = any_gpa;
        const gpa = m.gpa.?;
        if (m.job) |j| {
            if (!j.done.load(.acquire)) return;
            m.job = null;
            const same = std.mem.eql(u8, j.path, path) and std.mem.eql(u8, m.path.items, path);
            j.free();
            if (j.read_base) {
                if (same and !m.base_read) {
                    if (m.base) |b| gpa.free(b);
                    m.base = j.base;
                    m.base_read = true;
                    m.generation +%= 1;
                } else if (j.base) |b| gpa.free(b);
            }
            if (j.hunks) |h| {
                if (same) {
                    gpa.free(m.hunks);
                    m.hunks = h;
                    m.changes = j.changes;
                } else gpa.free(h);
            } else |_| log.warn("changes against HEAD: out of memory", .{});
            gpa.destroy(j);
        }
        if (!std.mem.eql(u8, m.path.items, path)) {
            m.path.clearRetainingCapacity();
            m.path.appendSlice(gpa, path) catch return;
            if (m.base) |b| gpa.free(b);
            m.base = null;
            m.base_read = false;
            m.generation +%= 1;
            gpa.free(m.hunks);
            m.hunks = &.{};
            m.changes = null;
        }
        if (m.base_read and m.changes == changes) return;
        if (m.base_read and m.base == null) return; // nothing to diff against
        const j = gpa.create(Job) catch return;
        const read_base = !m.base_read;
        j.* = .{ .gpa = gpa, .io = io, .path = gpa.dupe(u8, path) catch {
            gpa.destroy(j);
            return;
        }, .crlf = crlf, .base = if (read_base) null else m.base, .read_base = read_base, .text = text.clone(), .changes = changes, .wake = wake };
        j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch |e| {
            log.warn("changes against HEAD: no thread: {t}", .{e});
            j.text.deinit();
            gpa.free(j.path);
            gpa.destroy(j);
            return;
        };
        m.job = j;
    }

    /// A diff under way.
    pub fn busy(m: *const Marks) bool {
        return m.job != null;
    }

    /// Whether the marks are for the text as it is (`changes`).
    pub fn current(m: *const Marks, changes: usize) bool {
        return m.base_read and m.changes == changes and m.job == null;
    }

    /// HEAD's lines `from` to `from + n` of the file (each with its
    /// newline), as one slice of `base`.
    pub fn baseLines(m: *const Marks, from: u32, n: u32) []const u8 {
        const b = m.base orelse return "";
        var at: usize = 0;
        var line: u32 = 0;
        while (line < from and at < b.len) : (line += 1) at = if (std.mem.indexOfScalarPos(u8, b, at, '\n')) |e| e + 1 else b.len;
        var end = at;
        var k: u32 = 0;
        while (k < n and end < b.len) : (k += 1) end = if (std.mem.indexOfScalarPos(u8, b, end, '\n')) |e| e + 1 else b.len;
        return b[at..end];
    }
};

/// HEAD's text of the file at absolute `path`, CRLF made LF when
/// `crlf`; null when it isn't in HEAD, isn't in a repository, or the
/// repository can't be read (logged).
pub fn readBase(gpa: std.mem.Allocator, io: std.Io, path: []const u8, crlf: bool) ?[]u8 {
    return readBaseOrError(gpa, io, path, crlf) catch |e| {
        log.info("changes against HEAD: {s}: {t}", .{ path, e });
        return null;
    };
}

fn readBaseOrError(gpa: std.mem.Allocator, io: std.Io, path: []const u8, crlf: bool) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try std.Io.Dir.cwd().realPathFile(io, std.fs.path.dirname(path) orelse ".", &dir_buf)];
    var repo = (try Repo.discover(gpa, io, dir, .{})) orelse return null;
    defer repo.deinit();
    const tree_root = repo.work_tree orelse return null;
    // The file's path in the tree: its real folder's under the work tree.
    if (!std.mem.startsWith(u8, dir, tree_root)) return null;
    const below = std.mem.trimStart(u8, dir[tree_root.len..], "/");
    if (dir.len > tree_root.len and dir[tree_root.len] != '/') return null;
    var head_buf: [512]u8 = undefined;
    const commit_id = (try repo.head(&head_buf)).oid orelse return null;
    const commit = (try repo.read(a, commit_id)) orelse return error.Malformed;
    var oid = (try object.Commit.parse(commit.data)).tree;
    var parts = std.mem.tokenizeScalar(u8, below, '/');
    const name = std.fs.path.basename(path);
    var last = false;
    while (true) {
        const part = parts.next() orelse blk: {
            last = true;
            break :blk name;
        };
        const tree = (try repo.read(a, oid)) orelse return error.Malformed;
        if (tree.kind != .tree) return error.Malformed;
        var it: object.TreeIterator = .init(tree.data);
        const entry = while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, part)) break e;
        } else return null;
        if (last) {
            const k = entry.kind() orelse return null;
            if (k != .file and k != .executable) return null;
            const blob = (try repo.read(a, entry.oid)) orelse return error.Malformed;
            if (!crlf) return try gpa.dupe(u8, blob.data);
            const out = try gpa.alloc(u8, blob.data.len);
            var n: usize = 0;
            for (blob.data, 0..) |c, i| {
                if (c == '\r' and i + 1 < blob.data.len and blob.data[i + 1] == '\n') continue;
                out[n] = c;
                n += 1;
            }
            return try gpa.realloc(out, n);
        }
        if (entry.kind() != .tree) return null;
        oid = entry.oid;
    }
}

test "readBase (#23): HEAD's text of a file in the work tree, a folder down too; none for an untracked one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the fixture's links
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try @import("git/status.zig").writeWorkTree(tmp.dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    var p: [std.fs.max_path_bytes]u8 = undefined;
    const same = readBase(gpa, io, try std.fmt.bufPrint(&p, "{s}/same.txt", .{root}), false).?;
    defer gpa.free(same);
    try std.testing.expectEqualStrings("same\n", same);
    const deep = readBase(gpa, io, try std.fmt.bufPrint(&p, "{s}/dir/sub/deep.txt", .{root}), false).?;
    defer gpa.free(deep);
    try std.testing.expectEqualStrings("deep\n", deep);
    try std.testing.expectEqual(null, readBase(gpa, io, try std.fmt.bufPrint(&p, "{s}/untracked.txt", .{root}), false));
}

test "baseLines (#23): HEAD's lines of a change, each with its newline; none past the end" {
    var m: Marks = .{ .base = @constCast("one\ntwo\nthree") };
    try std.testing.expectEqualStrings("two\nthree", m.baseLines(1, 2));
    try std.testing.expectEqualStrings("one\n", m.baseLines(0, 1));
    try std.testing.expectEqualStrings("", m.baseLines(3, 1));
    m.base = null;
    try std.testing.expectEqualStrings("", m.baseLines(0, 1));
}
