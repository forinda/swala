// SPDX-License-Identifier: MIT

//! What changed in a repository, as `git status --porcelain -uall`
//! (https://git-scm.com/docs/git-status#_short_format) says it: each
//! path's change in the index against HEAD (staged) and in the work tree
//! against the index (unstaged), and the files git doesn't track.
//!
//! - Staged: HEAD's tree, flattened, against the index's entries, by
//!   path: added, deleted, modified (another blob or mode), type changed
//!   (a file and a link), unmerged (an entry at a stage of a merge).
//! - Unstaged: each entry's file looked at with `lstat`. When its size,
//!   times, inode and executable bit are those the index recorded, the
//!   file is taken as unchanged without being read, unless the index was
//!   written in the same instant as the file or before it ("racily
//!   clean", https://git-scm.com/docs/racy-git): then, as for any file
//!   whose stat data differs, its content is hashed and compared. The
//!   files are looked at on worker threads.
//! - Untracked: the project walk in git's view (`walk.Options.git`:
//!   `.gitignore` files, `info/exclude`, the global ignore file), less
//!   what the index has.
// ponytail: no clean or smudge filters and no line-ending conversion
// (`core.autocrlf`, `eol` in `.gitattributes`): a file git checks out
// converted reads as modified. Submodules aren't looked into, the
// index isn't refreshed (git writes back the stat data of files it
// hashed: a later status hashes them again), and every untracked file
// is listed (git's `-uall`), never a folder for all of them. Untracked
// symbolic links are listed, as git does, but on Windows links and the
// executable bit aren't compared.

const std = @import("std");
const builtin = @import("builtin");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const index = @import("index.zig");
const walk = @import("../project/walk.zig");
const git_config = @import("../project/git_config.zig");

/// A change, as the short format's letter.
pub const Code = enum(u8) {
    none = ' ',
    modified = 'M',
    added = 'A',
    deleted = 'D',
    type_changed = 'T',
    unmerged = 'U',
    untracked = '?',
};

pub const Entry = struct {
    /// Relative to the work tree, `/`-separated.
    path: []const u8,
    staged: Code,
    unstaged: Code,

    /// A path a merge left unmerged (#429): U on either side, or DD or AA.
    pub fn unmerged(e: Entry) bool {
        return e.staged == .unmerged or e.unstaged == .unmerged or (e.staged == .added and e.unstaged == .added) or (e.staged == .deleted and e.unstaged == .deleted);
    }
};

pub const Options = struct {
    /// List the files git doesn't track.
    untracked: bool = true,
    /// Worker threads for the work tree; 0: one per core.
    threads: usize = 0,
    /// How untracked files are found.
    walk: walk.Options = .{ .hidden = true, .git = true },
};

/// The repository's settings status follows (`[core]` in its config).
pub const Config = struct {
    /// `core.fileMode`: the executable bit is compared.
    file_mode: bool = true,
    /// `core.symlinks`: links are checked out as links; without, as a
    /// file holding the target, which a link's entry then compares to.
    symlinks: bool = true,

    /// Read from the repository's config; missing or unreadable: git's
    /// defaults.
    // ponytail: the repository's config only, not the global or system
    // one, nor `includeIf`.
    pub fn read(gpa: std.mem.Allocator, io: std.Io, repo: *const Repo) Config {
        var c: Config = .{};
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/config", .{repo.common_dir}) catch return c;
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return c;
        defer gpa.free(text);
        if (git_config.find(text, "core", "filemode")) |v| c.file_mode = boolOf(v) orelse true;
        if (git_config.find(text, "core", "symlinks")) |v| c.symlinks = boolOf(v) orelse true;
        return c;
    }

    /// A git boolean (`git config --type=bool`); null when it isn't one.
    fn boolOf(v: []const u8) ?bool {
        for ([_][]const u8{ "true", "yes", "on", "1" }) |t| if (std.ascii.eqlIgnoreCase(v, t)) return true;
        for ([_][]const u8{ "false", "no", "off", "0", "" }) |f| if (std.ascii.eqlIgnoreCase(v, f)) return false;
        return null;
    }
};

pub const Error = Repo.Error || error{
    /// A bare repository: there's no work tree to compare.
    NoWorkTree,
};

pub const Status = struct {
    /// Changed tracked paths by path, then untracked files by path.
    entries: []Entry,
    /// HEAD's files, flattened and sorted by path (#470: lookups by
    /// binary search, `staging.headEntryOf`); empty when unborn.
    head: []const TreeFile = &.{},
    arena: std.heap.ArenaAllocator,

    pub fn deinit(s: *Status) void {
        s.arena.deinit();
    }

    /// `git status --porcelain=v1 -uall`'s lines, paths as they are: git
    /// quotes one with control characters or non-ASCII bytes, so a path
    /// holding a newline takes two lines here.
    pub fn writePorcelain(s: Status, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (s.entries) |e| {
            if (e.staged == .untracked) {
                try w.print("?? {s}\n", .{e.path});
            } else try w.print("{c}{c} {s}\n", .{ @backingInt(e.staged), @backingInt(e.unstaged), e.path });
        }
    }
};

/// The repository's status. `gpa` must be thread-safe (the workers
/// allocate nothing, but the walk and the results do on this thread).
pub fn status(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, opts: Options) Error!Status {
    const work_tree = repo.work_tree orelse return error.NoWorkTree;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const index_mtime = indexMtime(io, repo);
    var idx: index.Index = (try repo.readIndex(gpa)) orelse .{ .version = 2, .entries = &.{}, .arena = .init(gpa) };
    defer idx.deinit();

    var root = std.Io.Dir.cwd().openDir(io, work_tree, .{ .iterate = true }) catch return error.Unreadable;
    defer root.close(io);

    // Untracked files are walked on a thread of their own meanwhile: the
    // walk takes about as long as everything else together.
    var walker: Walker = .{ .arena = .init(gpa), .io = io, .root = root, .opts = opts.walk };
    walker.opts.git = true;
    walker.opts.known = .{ .ctx = &idx, .has = struct {
        fn has(ctx: *const anyopaque, path: []const u8) bool {
            const x: *const index.Index = @ptrCast(@alignCast(ctx));
            return findEntry(x.entries, path);
        }
    }.has };
    defer walker.arena.deinit();
    const walk_thread: ?std.Thread = if (!opts.untracked) null else std.Thread.spawn(.{}, Walker.run, .{&walker}) catch blk: {
        walker.run();
        break :blk null;
    };
    var joined = !opts.untracked;
    defer if (!joined) if (walk_thread) |t| t.join();
    const head_files = try headFiles(a, repo);

    // Unstaged, on workers.
    const unstaged = try a.alloc(Code, idx.entries.len);
    try checkWorkTree(io, root, idx.entries, index_mtime, Config.read(gpa, io, repo), unstaged, opts.threads);

    var out: std.ArrayList(Entry) = .empty;
    // Staged: HEAD against the index, both sorted by path.
    var h: usize = 0;
    var i: usize = 0;
    while (h < head_files.len or i < idx.entries.len) {
        const order: std.math.Order = if (h == head_files.len) .gt else if (i == idx.entries.len) .lt else std.mem.order(u8, head_files[h].path, idx.entries[i].path);
        switch (order) {
            .lt => {
                try out.append(a, .{ .path = head_files[h].path, .staged = .deleted, .unstaged = .none });
                h += 1;
            },
            .gt, .eq => {
                const e = idx.entries[i];
                const in_head: ?HeadFile = if (order == .eq) head_files[h] else null;
                if (order == .eq) h += 1;
                // A merge in progress: the path's stages come together.
                if (e.stage != 0) {
                    var stages: u3 = 0;
                    while (i < idx.entries.len and std.mem.eql(u8, idx.entries[i].path, e.path)) : (i += 1) {
                        const st = idx.entries[i].stage;
                        if (st != 0) stages |= @as(u3, 1) << @intCast(st - 1);
                    }
                    const us, const them = unmergedCodes(stages);
                    try out.append(a, .{ .path = try a.dupe(u8, e.path), .staged = us, .unstaged = them });
                    continue;
                }
                const staged: Code = if (e.intent_to_add) .none else if (in_head) |hf|
                    (if (isLink(hf.mode) != isLink(e.mode)) .type_changed else if (!std.mem.eql(u8, &hf.oid, &e.oid) or hf.mode != e.mode) .modified else .none)
                else
                    .added;
                const u = unstaged[i];
                if (staged != .none or u != .none) try out.append(a, .{ .path = try a.dupe(u8, e.path), .staged = staged, .unstaged = u });
                i += 1;
            },
        }
    }

    if (opts.untracked) {
        if (walk_thread) |t| t.join();
        joined = true;
        const files = walker.files catch return error.OutOfMemory;
        for (files) |path| {
            try out.append(a, .{ .path = try a.dupe(u8, path), .staged = .untracked, .unstaged = .untracked });
        }
    }
    return .{ .entries = out.items, .head = head_files, .arena = arena };
}

const Walker = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    root: std.Io.Dir,
    opts: walk.Options,
    files: error{OutOfMemory}![]const []const u8 = &.{},

    fn run(w: *Walker) void {
        w.files = walk.files(w.arena.allocator(), w.io, w.root, w.opts, null);
    }
};

/// An unmerged path's two codes from the stages it has (bit 0: stage
/// 1, the base; bit 1: stage 2, ours; bit 2: stage 3, theirs).
fn unmergedCodes(stages: u3) struct { Code, Code } {
    return switch (stages) {
        0b001 => .{ .deleted, .deleted },
        0b010 => .{ .added, .unmerged },
        0b011 => .{ .unmerged, .deleted },
        0b100 => .{ .unmerged, .added },
        0b101 => .{ .deleted, .unmerged },
        0b110 => .{ .added, .added },
        else => .{ .unmerged, .unmerged },
    };
}

/// A file in a tree: its path from the root, mode and blob (or a
/// submodule's commit).
pub const TreeFile = struct { path: []const u8, mode: u32, oid: object.Oid };
const HeadFile = TreeFile;

fn isLink(mode: u32) bool {
    return mode & 0o170000 == 0o120000;
}

/// An object HEAD needs isn't in the repository: said by its id, as
/// the "Malformed" that follows doesn't.
fn missing(oid: object.Oid) Error {
    std.log.scoped(.swala).info("source control: object {s} not found", .{object.hex(oid)});
    return error.Malformed;
}

/// HEAD's tree flattened into its files, sorted by path as the index is.
fn headFiles(a: std.mem.Allocator, repo: *Repo) Error![]HeadFile {
    var buf: [512]u8 = undefined;
    const commit_id = (try repo.head(&buf)).oid orelse return &.{};
    return commitFiles(a, repo, commit_id);
}

/// A commit's tree flattened into its files, sorted by path as the index
/// is; everything in `a`. Within `index.Limits`' defaults: a tree naming
/// the same subtree over and over (no cycle, only a crafted repository)
/// can't expand without end (#504 review).
pub fn commitFiles(a: std.mem.Allocator, repo: *Repo, commit_id: object.Oid) Error![]TreeFile {
    return commitFilesWithin(a, repo, commit_id, .{});
}

/// `commitFiles` within `limits`: tree entries visited (folders too),
/// depth and path bytes; past any, `TooLarge`.
pub fn commitFilesWithin(a: std.mem.Allocator, repo: *Repo, commit_id: object.Oid, limits: index.Limits) Error![]TreeFile {
    const commit = (try repo.read(a, commit_id)) orelse return missing(commit_id);
    if (commit.kind != .commit) return error.Malformed;
    const tree_id = (try object.Commit.parse(commit.data)).tree;
    var files: std.ArrayList(HeadFile) = .empty;
    // Each tree's depth: one naming a folder above it (only a damaged
    // repository can) is refused, not walked forever.
    const Todo = struct { prefix: []const u8, oid: object.Oid, depth: usize };
    var todo: std.ArrayList(Todo) = .empty;
    var above: std.ArrayList(object.Oid) = .empty;
    try todo.append(a, .{ .prefix = "", .oid = tree_id, .depth = 0 });
    var visited: usize = 0;
    var path_bytes: usize = 0;
    while (todo.pop()) |t| {
        if (t.depth > limits.max_depth) return error.TooLarge;
        above.shrinkRetainingCapacity(t.depth);
        for (above.items) |o| if (std.mem.eql(u8, &o, &t.oid)) return error.Malformed;
        try above.append(a, t.oid);
        const tree = (try repo.read(a, t.oid)) orelse return missing(t.oid);
        if (tree.kind != .tree) return error.Malformed;
        var it: object.TreeIterator = .init(tree.data);
        while (try it.next()) |e| {
            visited += 1;
            path_bytes += t.prefix.len + @intFromBool(t.prefix.len != 0) + e.name.len;
            if (visited > limits.max_entries or path_bytes > limits.max_path_bytes) return error.TooLarge;
            const path = if (t.prefix.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ t.prefix, e.name });
            if (e.kind() == .tree) {
                try todo.append(a, .{ .prefix = path, .oid = e.oid, .depth = t.depth + 1 });
            } else try files.append(a, .{ .path = path, .mode = e.mode, .oid = e.oid });
        }
    }
    std.mem.sort(HeadFile, files.items, {}, struct {
        fn lt(_: void, x: HeadFile, y: HeadFile) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);
    return files.items;
}

fn findEntry(entries: []const index.Entry, path: []const u8) bool {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].path, path)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return true,
        }
    }
    return false;
}

/// When the index file was written, in nanoseconds; null when unknown
/// (every file is then hashed).
fn indexMtime(io: std.Io, repo: *Repo) ?i128 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/index", .{repo.git_dir}) catch return null;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return st.mtime.nanoseconds;
}

/// Nanoseconds as the index keeps them: seconds and nanoseconds, 32
/// bits each.
fn split(ns: i128) struct { u32, u32 } {
    const s = @divFloor(ns, std.time.ns_per_s);
    return .{ @truncate(@as(u128, @bitCast(s))), @intCast(@mod(ns, std.time.ns_per_s)) };
}

/// Whether the file's stat data is the entry's, so it needn't be read:
/// git's `ie_match_stat`, with its racy check.
pub fn statMatches(e: index.Entry, st: std.Io.File.Stat, index_mtime: ?i128, config: Config) bool {
    const m_s, const m_ns = split(st.mtime.nanoseconds);
    const c_s, const c_ns = split(st.ctime.nanoseconds);
    if (e.mtime_s != m_s or e.mtime_ns != m_ns or e.ctime_s != c_s or e.ctime_ns != c_ns) return false;
    if (e.size != @as(u32, @truncate(st.size)) or e.ino != @as(u32, @truncate(@as(u64, @intCast(st.inode))))) return false;
    if (execChanged(e, st, config)) return false;
    // Racily clean: written no earlier than the index, the file may have
    // changed again within the same tick.
    const written = index_mtime orelse return false;
    return st.mtime.nanoseconds < written;
}

fn execChanged(e: index.Entry, st: std.Io.File.Stat, config: Config) bool {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return false;
    if (!config.file_mode) return false;
    if (isLink(e.mode)) return false;
    const exec = st.permissions.toMode() & 0o100 != 0;
    return exec != (e.mode == 0o100755);
}

const Shared = struct {
    io: std.Io,
    root: std.Io.Dir,
    entries: []const index.Entry,
    index_mtime: ?i128,
    config: Config,
    out: []Code,
    next: std.atomic.Value(usize) = .init(0),

    const chunk = 64;

    fn work(s: *Shared) void {
        var buf: [64 << 10]u8 = undefined;
        while (true) {
            const start = s.next.fetchAdd(chunk, .monotonic);
            if (start >= s.entries.len) return;
            for (start..@min(start + chunk, s.entries.len)) |i| s.out[i] = check(s.io, s.root, s.entries[i], s.index_mtime, s.config, &buf);
        }
    }
};

fn checkWorkTree(io: std.Io, root: std.Io.Dir, entries: []const index.Entry, index_mtime: ?i128, config: Config, out: []Code, threads: usize) Error!void {
    var shared: Shared = .{ .io = io, .root = root, .entries = entries, .index_mtime = index_mtime, .config = config, .out = out };
    const want = if (threads != 0) threads else std.Thread.getCpuCount() catch 1;
    // A thread per 256 entries at most: small repositories stay on this one.
    const n = @min(want, entries.len / 256 + 1);
    var spawned: [64]std.Thread = undefined;
    var k: usize = 0;
    while (k + 1 < @min(n, spawned.len)) : (k += 1) {
        spawned[k] = std.Thread.spawn(.{}, Shared.work, .{&shared}) catch break;
    }
    shared.work();
    for (spawned[0..k]) |t| t.join();
}

/// Whether `e`'s file differs from its entry, looked at whatever its
/// flags say and without trusting its stat data (a checkout about to
/// replace it, #469): a FIFO, socket or device is a change, never
/// opened; the executable bit as `core.fileMode` says.
pub fn changedOnDisk(io: std.Io, root: std.Io.Dir, e: index.Entry, config: Config) bool {
    if (e.mode & 0o170000 == 0o160000) return false; // a submodule
    const st = root.statFile(io, e.path, .{ .follow_symlinks = false }) catch return true;
    switch (st.kind) {
        .sym_link => if (!isLink(e.mode)) return true,
        .file => if (isLink(e.mode) and config.symlinks) return true,
        else => return true,
    }
    var buf: [64 << 10]u8 = undefined;
    const oid = hashFile(io, root, e.path, st, &buf) catch return true;
    return !std.mem.eql(u8, &oid, &e.oid) or execChanged(e, st, config);
}

/// One entry's file against the index: its unstaged change.
fn check(io: std.Io, root: std.Io.Dir, e: index.Entry, index_mtime: ?i128, config: Config, buf: []u8) Code {
    if (e.stage != 0 or e.skip_worktree or e.assume_valid) return .none;
    if (e.mode & 0o170000 == 0o160000) return .none; // a submodule
    const st = root.statFile(io, e.path, .{ .follow_symlinks = false }) catch return .deleted;
    if (e.intent_to_add) return .added;
    switch (st.kind) {
        .directory => return .deleted,
        .sym_link => if (!isLink(e.mode)) return .type_changed,
        // Without links, git checks one out as a file of its target.
        .file => if (isLink(e.mode) and config.symlinks) return .type_changed,
        // A FIFO, socket or device where the index has a file: never
        // opened (a FIFO's open waits for a writer, forever) (#420).
        else => return .type_changed,
    }
    if (statMatches(e, st, index_mtime, config)) return .none;
    const oid = hashFile(io, root, e.path, st, buf) catch return .modified;
    if (!std.mem.eql(u8, &oid, &e.oid) or execChanged(e, st, config)) return .modified;
    return .none;
}

/// The id the file would have as a blob: a link's target, or the
/// file's bytes read in pieces through `buf`.
fn hashFile(io: std.Io, root: std.Io.Dir, path: []const u8, st: std.Io.File.Stat, buf: []u8) !object.Oid {
    var h = std.crypto.hash.Sha1.init(.{});
    var head: [32]u8 = undefined;
    if (st.kind == .sym_link) {
        const n = try root.readLink(io, path, buf);
        h.update(std.fmt.bufPrint(&head, "blob {d}\x00", .{n}) catch unreachable);
        h.update(buf[0..n]);
        return h.finalResult();
    }
    const file = try root.openFile(io, path, .{});
    defer file.close(io);
    h.update(std.fmt.bufPrint(&head, "blob {d}\x00", .{st.size}) catch unreachable);
    var at: u64 = 0;
    while (at < st.size) {
        const n = try file.readPositional(io, &.{buf[0..@intCast(@min(buf.len, st.size - at))]}, at);
        if (n == 0) return error.Changed; // shorter than it was: changed
        h.update(buf[0..n]);
        at += n;
    }
    return h.finalResult();
}

const testing = std.testing;

/// The fixture's work tree as git left it after `testdata/status`'s
/// script: committed, staged, then changed.
pub fn writeWorkTree(dir: std.Io.Dir) !void {
    const io = testing.io;
    const files = [_][2][]const u8{
        .{ "same.txt", "same\n" },            .{ "modified.txt", "new\n" },  .{ "staged.txt", "new\n" },
        .{ "both.txt", "worktree\n" },        .{ "added.txt", "added\n" },   .{ "intent.txt", "intent\n" },
        .{ "script.sh", "#!/bin/sh\n" },      .{ "target.txt", "target\n" }, .{ "dir/sub/deep.txt", "deep\n" },
        .{ ".gitignore", "*.log\nbuild/\n" }, .{ "untracked.txt", "u\n" },   .{ "newdir/a/b.txt", "u\n" },
        .{ ".hidden", "h\n" },                .{ "debug.log", "l\n" },       .{ "build/out.o", "b\n" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |d| try dir.createDirPath(io, d);
        try dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    try dir.setFilePermissions(io, "script.sh", .executable_file, .{});
    try dir.symLink(io, "target.txt", "link", .{});
    try dir.symLink(io, "target.txt", "typechange", .{});
    // The git folder: the fixture's, under its real name.
    try dir.createDirPath(io, ".git");
    var src = try std.Io.Dir.cwd().openDir(io, "src/git/testdata/status/dot-git", .{ .iterate = true });
    defer src.close(io);
    var w = try src.walk(testing.allocator);
    defer w.deinit();
    var git = try dir.openDir(io, ".git", .{});
    defer git.close(io);
    while (try w.next(io)) |e| switch (e.kind) {
        .directory => try git.createDirPath(io, e.path),
        .file => try src.copyFile(e.path, git, e.path, io, .{}),
        else => {},
    };
}

test "status reads as git status --porcelain -uall: staged, unstaged, untracked, ignored left out" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // links and the executable bit
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeWorkTree(tmp.dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPathFile(testing.io, ".", &path_buf)];
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    const want = try std.Io.Dir.cwd().readFileAlloc(testing.io, "src/git/testdata/status/porcelain.txt", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(want);
    for ([_]usize{ 1, 4 }) |threads| {
        var s = try status(testing.allocator, testing.io, &repo, .{ .threads = threads, .walk = .{ .hidden = true, .git = true, .global = .{} } });
        defer s.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try s.writePorcelain(&out.writer);
        try testing.expectEqualStrings(want, out.written());
    }
}

test "stat data: equal and older than the index is clean; racy, or any field off, is looked at" {
    const e: index.Entry = .{ .ctime_s = 10, .ctime_ns = 5, .mtime_s = 10, .mtime_ns = 5, .dev = 0, .ino = 7, .mode = 0o100644, .uid = 0, .gid = 0, .size = 3, .oid = @splat(0), .stage = 0, .assume_valid = false, .skip_worktree = false, .intent_to_add = false, .path = "a" };
    const ns: i128 = 10 * std.time.ns_per_s + 5;
    var st: std.Io.File.Stat = .{ .inode = 7, .nlink = 1, .size = 3, .permissions = .default_file, .kind = .file, .atime = null, .mtime = .{ .nanoseconds = ns }, .ctime = .{ .nanoseconds = ns }, .block_size = 1 };
    try testing.expect(statMatches(e, st, ns + 1, .{}));
    try testing.expect(!statMatches(e, st, ns, .{})); // racily clean
    try testing.expect(!statMatches(e, st, null, .{}));
    st.size = 4;
    try testing.expect(!statMatches(e, st, ns + 1, .{}));
    st.size = 3;
    st.inode = 8;
    try testing.expect(!statMatches(e, st, ns + 1, .{}));
    st.inode = 7;
    st.mtime.nanoseconds += 1;
    try testing.expect(!statMatches(e, st, ns + 2, .{}));
    st.mtime.nanoseconds = ns;
    st.ctime.nanoseconds += std.time.ns_per_s;
    try testing.expect(!statMatches(e, st, ns + 2, .{}));
    st.ctime.nanoseconds = ns;
    if (std.Io.File.Permissions.has_executable_bit) {
        st.permissions = .executable_file;
        try testing.expect(!statMatches(e, st, ns + 1, .{}));
    }
}

test "a tree naming itself (a damaged repository) is an error, not a walk forever" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    // A tree stored under an id it doesn't hash to, holding that id as
    // its folder `sub`.
    const loop_hex = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const loop = object.parseHex(loop_hex).?;
    try tmp.dir.createDirPath(io, ".git/objects/aa");
    try tmp.dir.createDirPath(io, ".git/refs/heads");
    const tree = "tree 32\x0040000 sub\x00" ++ loop;
    const tree_z = try object.zlibOf(tree);
    defer testing.allocator.free(tree_z);
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/objects/aa/" ++ loop_hex[2..], .data = tree_z });
    const body = "tree " ++ loop_hex ++ "\nauthor Test <test@example.com> 0 +0000\ncommitter Test <test@example.com> 0 +0000\n\nx\n";
    var head_buf: [32]u8 = undefined;
    const commit = try std.fmt.bufPrint(&head_buf, "commit {d}\x00", .{body.len});
    const whole = try std.mem.concat(testing.allocator, u8, &.{ commit, body });
    defer testing.allocator.free(whole);
    const id = object.hash(.commit, body);
    const commit_z = try object.zlibOf(whole);
    defer testing.allocator.free(commit_z);
    const hex = object.hex(id);
    var name_buf: [64]u8 = undefined;
    try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&name_buf, ".git/objects/{s}", .{hex[0..2]}));
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buf, ".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] }), .data = commit_z });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/main", .data = &hex });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPathFile(io, ".", &path_buf)];
    var repo = (try Repo.discover(testing.allocator, io, root, .{})).?;
    defer repo.deinit();
    try testing.expectError(error.Malformed, status(testing.allocator, io, &repo, .{ .untracked = false }));
}

test "an unmerged path's codes say which sides have it, as git status does" {
    for (0..8) |w| {
        const st, const un = unmergedCodes(@intCast(w));
        if (w != 0) try std.testing.expect((Entry{ .path = "", .staged = st, .unstaged = un }).unmerged());
    }
    try std.testing.expect(!(Entry{ .path = "", .staged = .added, .unstaged = .modified }).unmerged());
    try std.testing.expect(!(Entry{ .path = "", .staged = .deleted, .unstaged = .none }).unmerged());
    // git-status(1), Short Format: stages 1 (base), 2 (ours), 3 (theirs).
    const want = [_]struct { u3, *const [2]u8 }{
        .{ 0b001, "DD" }, .{ 0b010, "AU" }, .{ 0b011, "UD" }, .{ 0b100, "UA" },
        .{ 0b101, "DU" }, .{ 0b110, "AA" }, .{ 0b111, "UU" },
    };
    for (want) |w| {
        const staged, const unstaged = unmergedCodes(w[0]);
        try testing.expectEqualStrings(w[1], &.{ @backingInt(staged), @backingInt(unstaged) });
    }
}

test "core.fileMode false: the executable bit isn't compared; core.symlinks false: a link may be a file of its target" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeWorkTree(tmp.dir);
    const io = testing.io;
    // As git checks a link out without links: a file holding its target.
    try tmp.dir.deleteFile(io, "link");
    try tmp.dir.writeFile(io, .{ .sub_path = "link", .data = "target.txt" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]\n\tfileMode = false\n\tsymlinks = false\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPathFile(io, ".", &path_buf)];
    var repo = (try Repo.discover(testing.allocator, io, root, .{})).?;
    defer repo.deinit();
    const base = try std.Io.Dir.cwd().readFileAlloc(io, "src/git/testdata/status/porcelain.txt", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(base);
    // git 2.56.1 on the same tree: script.sh's mode change gone, the
    // link a file clean, the file turned link (typechange) still T.
    const want = try std.mem.replaceOwned(u8, testing.allocator, base, " M script.sh\n", "");
    defer testing.allocator.free(want);
    var s = try status(testing.allocator, io, &repo, .{});
    defer s.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try s.writePorcelain(&out.writer);
    try testing.expectEqualStrings(want, out.written());
}

test "a bare repository has no status" {
    var repo = try Repo.open(testing.allocator, testing.io, "src/git/testdata/fixture.git", null, .{});
    defer repo.deinit();
    try testing.expectError(error.NoWorkTree, status(testing.allocator, testing.io, &repo, .{}));
}

test "status (#420): a FIFO where the index has a file is a type change, never opened (opening it would wait for a writer)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeWorkTree(tmp.dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPathFile(testing.io, ".", &path_buf)];
    try tmp.dir.deleteFile(testing.io, "modified.txt");
    var fifo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fifo_buf, "{s}/modified.txt", .{root}, 0);
    try testing.expectEqual(0, std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o644, 0));
    var repo = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer repo.deinit();
    var s = try status(testing.allocator, testing.io, &repo, .{ .threads = 1, .walk = .{ .hidden = true, .git = true, .global = .{} } });
    defer s.deinit();
    for (s.entries) |e| if (std.mem.eql(u8, e.path, "modified.txt")) return testing.expectEqual(Code.type_changed, e.unstaged);
    return error.TestNotListed;
}
