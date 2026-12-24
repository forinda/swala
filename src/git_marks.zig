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
const ignore = @import("project/ignore.zig");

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
    /// HEAD's text of `path` (CRLF read as LF when the file is), empty
    /// for a file new to the repository (#486); null when there's nothing
    /// to compare with (`kind` says why): no marks.
    base: ?[]u8 = null,
    /// What `base` is: HEAD's text, or why there's none.
    kind: Kind = .none,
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

    /// What a file's `base` is (#486).
    pub const Kind = enum {
        /// HEAD's text of the file.
        head,
        /// In the index, not in HEAD: compared with nothing, all added.
        added,
        /// In neither HEAD nor the index: compared with nothing.
        untracked,
        /// Ignored by the repository's ignore files: no base.
        ignored,
        /// In no repository's work tree: no base.
        no_repo,
        /// In the work tree but not a file HEAD could hold (a link, a
        /// submodule), or the repository couldn't be read: no base.
        none,
    };

    /// Why there's nothing to compare with, for a `kind` with no base.
    pub fn why(k: Kind) []const u8 {
        return switch (k) {
            .no_repo => "Not in a git repository",
            .ignored => "Ignored by git",
            else => "Not a file HEAD can hold (a link, a submodule)",
        };
    }

    const Job = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        path: []u8,
        crlf: bool,
        /// HEAD's text to diff against, or null to read it first.
        base: ?[]u8,
        kind: Kind = .none,
        read_base: bool,
        text: Rope,
        changes: usize,
        wake: Done,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        hunks: error{OutOfMemory}![]diff.Hunk = &.{},

        fn run(j: *Job) void {
            if (j.read_base) {
                const b = readBase(j.gpa, j.io, j.path, j.crlf);
                j.base = b.text;
                j.kind = b.kind;
            }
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
                    m.kind = j.kind;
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
            m.kind = .none;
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

/// What a file is compared with: its text (`Marks.base`) and kind.
pub const Base = struct { text: ?[]u8, kind: Marks.Kind };

/// HEAD's text of the file at absolute `path`, CRLF made LF when
/// `crlf`; an empty text for one new to the repository (`added`,
/// `untracked`, #486); no text when it's ignored, in no repository, not
/// a file HEAD could hold, or the repository can't be read (logged).
pub fn readBase(gpa: std.mem.Allocator, io: std.Io, path: []const u8, crlf: bool) Base {
    return readBaseOrError(gpa, io, path, crlf) catch |e| {
        log.info("changes against HEAD: {s}: {t}", .{ path, e });
        return .{ .text = null, .kind = .none };
    };
}

fn readBaseOrError(gpa: std.mem.Allocator, io: std.Io, path: []const u8, crlf: bool) !Base {
    const none: Base = .{ .text = null, .kind = .none };
    const no_repo: Base = .{ .text = null, .kind = .no_repo };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try std.Io.Dir.cwd().realPathFile(io, std.fs.path.dirname(path) orelse ".", &dir_buf)];
    var repo = (try Repo.discover(gpa, io, dir, .{})) orelse return no_repo;
    defer repo.deinit();
    const tree_root = repo.work_tree orelse return no_repo;
    // The file's path in the tree: its real folder's under the work tree.
    if (!std.mem.startsWith(u8, dir, tree_root)) return no_repo;
    const below = std.mem.trimStart(u8, dir[tree_root.len..], "/");
    if (dir.len > tree_root.len and dir[tree_root.len] != '/') return no_repo;
    var head_buf: [512]u8 = undefined;
    const commit_id = (try repo.head(&head_buf)).oid orelse return newIn(gpa, io, &repo, a, below, std.fs.path.basename(path));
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
        } else return newIn(gpa, io, &repo, a, below, name);
        if (last) {
            const k = entry.kind() orelse return none;
            if (k != .file and k != .executable) return none;
            const blob = (try repo.read(a, entry.oid)) orelse return error.Malformed;
            if (!crlf) return .{ .text = try gpa.dupe(u8, blob.data), .kind = .head };
            const out = try gpa.alloc(u8, blob.data.len);
            var n: usize = 0;
            for (blob.data, 0..) |c, i| {
                if (c == '\r' and i + 1 < blob.data.len and blob.data[i + 1] == '\n') continue;
                out[n] = c;
                n += 1;
            }
            return .{ .text = try gpa.realloc(out, n), .kind = .head };
        }
        if (entry.kind() != .tree) return newIn(gpa, io, &repo, a, below, name);
        oid = entry.oid;
    }
}

/// A file not in HEAD, at `folder`/`name` of `repo`'s work tree: `added`
/// when the index holds it, else `ignored` by the ignore files or
/// `untracked`; an empty text but for `ignored`.
// ponytail: `.git/info/exclude` and each folder's `.gitignore` down to
// the file; the global ignore file (`core.excludesFile`) not read here.
fn newIn(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, a: std.mem.Allocator, folder: []const u8, name: []const u8) !Base {
    const rel = if (folder.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, name });
    var in_index = false;
    if (try repo.readIndex(gpa)) |x_| {
        var x = x_;
        defer x.deinit();
        for (x.entries) |e| if (std.mem.eql(u8, e.path, rel)) {
            in_index = true;
            break;
        };
    }
    if (!in_index) {
        var rules: ignore.Rules = .init(gpa);
        defer rules.deinit();
        var top = try std.Io.Dir.cwd().openDir(io, repo.work_tree.?, .{});
        defer top.close(io);
        const exclude = try std.fs.path.join(a, &.{ repo.git_dir, "info", "exclude" });
        if (std.Io.Dir.cwd().readFileAlloc(io, exclude, a, .limited(1 << 20))) |t| try rules.add("", t) else |_| {}
        // Each folder down to the file: its .gitignore, and whether
        // a folder on the way is ignored whole.
        var at: usize = 0;
        while (true) {
            const base = rel[0..at];
            const ig = try std.fs.path.join(a, &.{ base, ".gitignore" });
            if (top.readFileAlloc(io, ig, a, .limited(1 << 20))) |t| try rules.add(base, t) else |_| {}
            const next = std.mem.indexOfScalarPos(u8, rel, if (at == 0) 0 else at + 1, '/') orelse break;
            if (rules.ignored(rel[0..next], true)) return .{ .text = null, .kind = .ignored };
            at = next;
        }
        if (rules.ignored(rel, false)) return .{ .text = null, .kind = .ignored };
    }
    return .{ .text = try gpa.alloc(u8, 0), .kind = if (in_index) .added else .untracked };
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
    const same = readBase(gpa, io, try std.fmt.bufPrint(&p, "{s}/same.txt", .{root}), false);
    defer gpa.free(same.text.?);
    try std.testing.expectEqualStrings("same\n", same.text.?);
    try std.testing.expectEqual(.head, same.kind);
    const deep = readBase(gpa, io, try std.fmt.bufPrint(&p, "{s}/dir/sub/deep.txt", .{root}), false);
    defer gpa.free(deep.text.?);
    try std.testing.expectEqualStrings("deep\n", deep.text.?);
}

test "readBase (#486): a file new to the repository compares with nothing, added or untracked; an ignored one and one outside have none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the fixture's links
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try @import("git/status.zig").writeWorkTree(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "build/out.txt", .data = "o\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "x.log", .data = "l\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    var p: [std.fs.max_path_bytes]u8 = undefined;
    for ([_]struct { []const u8, Marks.Kind }{
        .{ "untracked.txt", .untracked },
        .{ "newdir/a/b.txt", .untracked },
        .{ "added.txt", .added },
        .{ "x.log", .ignored },
        .{ "build/out.txt", .ignored },
    }) |c| {
        const b = readBase(gpa, io, try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, c[0] }), false);
        defer if (b.text) |t| gpa.free(t);
        try std.testing.expectEqual(c[1], b.kind);
        if (c[1] == .ignored) try std.testing.expectEqual(null, b.text) else try std.testing.expectEqualStrings("", b.text.?);
    }
    // A folder that isn't in any repository (the test's own tmp folders
    // are inside swala's, ignored): one in /tmp.
    if (@import("builtin").os.tag != .linux) return;
    var name_buf: [64]u8 = undefined;
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const lone_dir = try std.fmt.bufPrint(&name_buf, "/tmp/swala-486-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try std.Io.Dir.cwd().createDirPath(io, lone_dir);
    defer std.Io.Dir.cwd().deleteTree(io, lone_dir) catch {};
    const lone = try std.fmt.bufPrint(&p, "{s}/lone.txt", .{lone_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lone, .data = "x\n" });
    const b = readBase(gpa, io, lone, false);
    try std.testing.expectEqual(null, b.text);
    try std.testing.expectEqual(.no_repo, b.kind);
}

test "baseLines (#23): HEAD's lines of a change, each with its newline; none past the end" {
    var m: Marks = .{ .base = @constCast("one\ntwo\nthree") };
    try std.testing.expectEqualStrings("two\nthree", m.baseLines(1, 2));
    try std.testing.expectEqualStrings("one\n", m.baseLines(0, 1));
    try std.testing.expectEqualStrings("", m.baseLines(3, 1));
    m.base = null;
    try std.testing.expectEqualStrings("", m.baseLines(0, 1));
}
