// SPDX-License-Identifier: MIT

//! A git repository, read from scratch (https://git-scm.com/docs/gitrepository-layout):
//! found from a folder, its refs resolved, its objects read from packs
//! and loose files.
//!
//! Finding it (`discover`): `.git` in the folder or one above it, a
//! folder, or a file saying `gitdir: <path>` (a linked worktree, a
//! submodule); a git folder with a `commondir` file shares the objects,
//! packed refs and branches of the one it names, keeping its own `HEAD`.
//!
//! Refs (https://git-scm.com/docs/git-check-ref-format): a loose file
//! holding an id or `ref: <name>` (followed at most 5 deep, as git), else
//! a line of `packed-refs`. Names are checked before any file is opened,
//! so a hostile `HEAD` can't name a path outside the repository.
//!
//! Objects: packs first (every `objects/pack/*.idx` with its `.pack`,
//! mapped, so nothing is read until used), then the loose file. A delta
//! chain is walked to its base (an offset delta in the same pack, a
//! reference delta wherever its base is), then applied back up; the
//! bases met on the way are kept in a small cache (`DeltaCache`), as git
//! keeps them, since neighbouring objects share them.
// ponytail: no alternates (`objects/info/alternates`), no multi-pack
// index or bitmaps, no reftable, no `GIT_DIR`/`GIT_CEILING_DIRECTORIES`;
// SHA-1 only. A Repo isn't shared between threads: each thread opens its
// own (packs map again: mapped.zig's slots are global).

const Repo = @This();

const std = @import("std");
const builtin = @import("builtin");
const mapped = @import("../mapped.zig");
const git_config = @import("../project/git_config.zig");
const object = @import("object.zig");
const pack = @import("pack.zig");
const delta = @import("delta.zig");
const index = @import("index.zig");
pub const Oid = object.Oid;
pub const Object = object.Object;
pub const Index = index.Index;

gpa: std.mem.Allocator,
io: std.Io,
/// This checkout's git folder: its HEAD and index.
git_dir: []u8,
/// The git folder holding objects and shared refs: `git_dir`, or the
/// one its `commondir` names.
common_dir: []u8,
/// The folder `.git` was found in; null when opened as a git folder.
work_tree: ?[]u8,
packs: []Pack,
cache: DeltaCache = .{},
options: Options,

pub const Options = struct {
    /// The largest object read, in bytes.
    max_object: usize = 1 << 30,
    /// What the delta-base cache may hold, in bytes.
    cache_budget: usize = 32 << 20,
};

pub const Error = error{
    /// Something in the repository doesn't read: an object, a ref, a pack.
    Malformed,
    /// A format this reader doesn't know (SHA-256, an old pack index…).
    Unsupported,
    /// An object bigger than `Options.max_object`.
    TooLarge,
    /// A file there that couldn't be read.
    Unreadable,
} || std.mem.Allocator.Error;

/// The longest delta chain followed; git writes at most 4095.
pub const max_chain = 5000;

/// Symbolic refs followed at most this deep, as git (SYMREF_MAXDEPTH).
pub const max_symref_depth = 5;

const Pack = struct {
    idx: pack.Idx,
    idx_bytes: Bytes,
    pack_bytes: Bytes,
};

/// A file's bytes: mapped, or read whole where mapping isn't there.
const Bytes = struct {
    bytes: []const u8,
    mapping: ?mapped.Mapping = null,

    fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8) Error!Bytes {
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.Unreadable;
        defer file.close(io);
        const len = file.length(io) catch return error.Unreadable;
        const size = std.math.cast(usize, len) orelse return error.TooLarge;
        if (size == 0) return .{ .bytes = &.{} };
        if (builtin.os.tag != .windows) {
            if (mapped.map(file.handle, size)) |m| return .{ .bytes = m.bytes, .mapping = m } else |e| switch (e) {
                error.TooManyMappings => {},
                else => return error.Unreadable,
            }
        }
        // ponytail: past mapped.zig's slots (and on Windows) a pack is
        // read whole.
        const buf = try gpa.alloc(u8, size);
        errdefer gpa.free(buf);
        if ((file.readPositionalAll(io, buf, 0) catch return error.Unreadable) != size) return error.Unreadable;
        return .{ .bytes = buf };
    }

    fn deinit(b: Bytes, gpa: std.mem.Allocator) void {
        if (builtin.os.tag != .windows) if (b.mapping) |m| return m.unmap();
        gpa.free(b.bytes);
    }
};

/// Delta bases met while reading, by where they are in their pack: a
/// slot per hash of the place, the newest kept (git's delta base cache).
const DeltaCache = struct {
    slots: [256]?Slot = @splat(null),
    bytes: usize = 0,

    const Slot = struct { pack: u32, offset: u64, kind: object.Kind, data: []u8 };

    fn slotOf(p: u32, offset: u64) usize {
        return @intCast((offset ^ (offset >> 8) ^ p) % 256);
    }

    fn get(c: *const DeltaCache, p: u32, offset: u64) ?Slot {
        const s = c.slots[slotOf(p, offset)] orelse return null;
        return if (s.pack == p and s.offset == offset) s else null;
    }

    fn put(c: *DeltaCache, gpa: std.mem.Allocator, budget: usize, p: u32, offset: u64, kind: object.Kind, data: []const u8) void {
        const at = &c.slots[slotOf(p, offset)];
        if (at.*) |old| {
            c.bytes -= old.data.len;
            gpa.free(old.data);
            at.* = null;
        }
        // ponytail: past the budget a base isn't kept, nothing is evicted
        // for it.
        if (c.bytes + data.len > budget) return;
        const copy = gpa.dupe(u8, data) catch return;
        at.* = .{ .pack = p, .offset = offset, .kind = kind, .data = copy };
        c.bytes += data.len;
    }

    fn deinit(c: *DeltaCache, gpa: std.mem.Allocator) void {
        for (&c.slots) |*s| if (s.*) |old| gpa.free(old.data);
        c.* = .{};
    }
};

/// The repository `start` (a folder) is in: the nearest `.git` at or
/// above it. Null when there's none up to the root.
pub fn discover(gpa: std.mem.Allocator, io: std.Io, start: []const u8, options: Options) Error!?Repo {
    // Made absolute, so the walk up passes through the working folder too.
    var start_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir: []const u8 = if (std.fs.path.isAbsolute(start)) start else start_buf[0 .. std.Io.Dir.cwd().realPathFile(io, start, &start_buf) catch return error.Unreadable];
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (true) {
        const dot_git = std.fmt.bufPrint(&buf, "{s}/.git", .{trimSlash(dir)}) catch return error.Unreadable;
        if (std.Io.Dir.cwd().statFile(io, dot_git, .{})) |st| switch (st.kind) {
            .directory => if (looksLikeGitDir(io, dot_git)) return try open(gpa, io, dot_git, dir, options),
            .file => {
                var text_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
                const text = std.Io.Dir.cwd().readFile(io, dot_git, &text_buf) catch return error.Unreadable;
                const target = std.mem.trimEnd(u8, text, "\r\n");
                if (!std.mem.startsWith(u8, target, "gitdir: ")) return error.Malformed;
                const rel = target["gitdir: ".len..];
                var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
                const git_dir = if (std.fs.path.isAbsolute(rel)) rel else std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ trimSlash(dir), rel }) catch return error.Unreadable;
                return try open(gpa, io, git_dir, dir, options);
            },
            else => {},
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

fn trimSlash(path: []const u8) []const u8 {
    return if (path.len > 1) std.mem.trimEnd(u8, path, "/") else path;
}

/// A `.git` folder git would take: a HEAD and an objects folder, or a
/// commondir.
fn looksLikeGitDir(io: std.Io, path: []const u8) bool {
    const exists = struct {
        fn f(io2: std.Io, dir: []const u8, name: []const u8) bool {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return false;
            std.Io.Dir.cwd().access(io2, p, .{}) catch return false;
            return true;
        }
    }.f;
    return exists(io, path, "HEAD") and (exists(io, path, "objects") or exists(io, path, "commondir"));
}

/// The repository whose git folder is `git_dir`, checked out in
/// `work_tree` (null for a bare one).
pub fn open(gpa: std.mem.Allocator, io: std.Io, git_dir: []const u8, work_tree: ?[]const u8, options: Options) Error!Repo {
    var r: Repo = .{ .gpa = gpa, .io = io, .git_dir = &.{}, .common_dir = &.{}, .work_tree = null, .packs = &.{}, .options = options };
    errdefer r.deinit();
    r.git_dir = try gpa.dupe(u8, trimSlash(git_dir));
    if (work_tree) |w| r.work_tree = try gpa.dupe(u8, trimSlash(w));
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var text_buf: [std.fs.max_path_bytes + 2]u8 = undefined;
    const commondir = std.fmt.bufPrint(&buf, "{s}/commondir", .{r.git_dir}) catch return error.Unreadable;
    if (std.Io.Dir.cwd().readFile(io, commondir, &text_buf)) |text| {
        const rel = std.mem.trimEnd(u8, text, "\r\n");
        if (rel.len == 0) return error.Malformed;
        r.common_dir = if (std.fs.path.isAbsolute(rel)) try gpa.dupe(u8, rel) else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ r.git_dir, rel });
    } else |e| switch (e) {
        error.FileNotFound => r.common_dir = try gpa.dupe(u8, r.git_dir),
        else => return error.Unreadable,
    }
    try r.checkFormat();
    try r.openPacks();
    return r;
}

pub fn deinit(r: *Repo) void {
    for (r.packs) |p| {
        p.idx_bytes.deinit(r.gpa);
        p.pack_bytes.deinit(r.gpa);
    }
    r.gpa.free(r.packs);
    r.cache.deinit(r.gpa);
    r.gpa.free(r.git_dir);
    if (r.common_dir.ptr != r.git_dir.ptr) r.gpa.free(r.common_dir);
    if (r.work_tree) |w| r.gpa.free(w);
    r.* = undefined;
}

/// SHA-256 repositories (`extensions.objectFormat = sha256`) are refused.
fn checkFormat(r: *Repo) Error!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/config", .{r.common_dir}) catch return error.Unreadable;
    const text = std.Io.Dir.cwd().readFileAlloc(r.io, path, r.gpa, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    };
    defer r.gpa.free(text);
    const set = git_config.rawValue(text, "extensions", "objectformat") orelse return;
    // The last setting must be one we can read: one we can't isn't SHA-1.
    const format = git_config.find(text, "extensions", "objectformat") orelse return error.Unsupported;
    if (format.ptr != set.ptr) return error.Unsupported;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, format, "\""), "sha1")) return error.Unsupported;
}

fn openPacks(r: *Repo) Error!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&buf, "{s}/objects/pack", .{r.common_dir}) catch return error.Unreadable;
    var dir = std.Io.Dir.cwd().openDir(r.io, dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return error.Unreadable,
    };
    defer dir.close(r.io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| r.gpa.free(n);
        names.deinit(r.gpa);
    }
    var it = dir.iterate();
    while (it.next(r.io) catch return error.Unreadable) |e| {
        // Any name, as git reads them: `pack-*` from fetches and gc,
        // `loose-*` from `git maintenance`'s loose-objects task.
        if (e.kind != .file or e.name.len <= 4 or !std.mem.endsWith(u8, e.name, ".idx")) continue;
        try names.append(r.gpa, try r.gpa.dupe(u8, e.name[0 .. e.name.len - 4]));
    }
    // Newest first would be git's order; by name is stable.
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var packs: std.ArrayList(Pack) = try .initCapacity(r.gpa, names.items.len);
    errdefer {
        for (packs.items) |p| {
            p.idx_bytes.deinit(r.gpa);
            p.pack_bytes.deinit(r.gpa);
        }
        packs.deinit(r.gpa);
    }
    for (names.items) |name| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const idx_path = std.fmt.bufPrint(&path_buf, "{s}/{s}.idx", .{ dir_path, name }) catch return error.Unreadable;
        const idx_bytes = try Bytes.open(r.gpa, r.io, idx_path);
        const pack_path = std.fmt.bufPrint(&path_buf, "{s}/{s}.pack", .{ dir_path, name }) catch unreachable;
        const pack_bytes = Bytes.open(r.gpa, r.io, pack_path) catch |e| {
            idx_bytes.deinit(r.gpa);
            // An index without its pack (a fetch under way) is passed over.
            if (e == error.Unreadable) continue;
            return e;
        };
        const idx = pack.Idx.parse(idx_bytes.bytes) catch |e| {
            idx_bytes.deinit(r.gpa);
            pack_bytes.deinit(r.gpa);
            return e;
        };
        pack.check(pack_bytes.bytes, idx) catch |e| {
            idx_bytes.deinit(r.gpa);
            pack_bytes.deinit(r.gpa);
            return e;
        };
        packs.appendAssumeCapacity(.{ .idx = idx, .idx_bytes = idx_bytes, .pack_bytes = pack_bytes });
    }
    r.packs = try packs.toOwnedSlice(r.gpa);
}

// Refs.

/// What HEAD says: the branch it's on (null when detached) and the
/// commit (null on a branch with no commit yet).
pub const Head = struct {
    branch: ?[]const u8,
    oid: ?Oid,
};

/// HEAD, its branch's name written into `buf` (512 bytes hold any a
/// loose ref can name).
pub fn head(r: *Repo, buf: []u8) Error!Head {
    var text_buf: [512]u8 = undefined;
    const text = (try r.readLooseRef("HEAD", &text_buf)) orelse return error.Malformed;
    if (std.mem.startsWith(u8, text, "ref: ")) {
        const target = text[5..];
        if (!validRefName(target)) return error.Malformed;
        const short = if (std.mem.startsWith(u8, target, "refs/heads/")) target["refs/heads/".len..] else target;
        if (short.len > buf.len) return error.Malformed;
        @memcpy(buf[0..short.len], short);
        return .{ .branch = buf[0..short.len], .oid = try r.resolve(target) };
    }
    return .{ .branch = null, .oid = object.parseHex(text) orelse return error.Malformed };
}

/// The id a ref holds (`HEAD`, `refs/heads/main`…), symbolic refs
/// followed; null when there's no such ref.
pub fn resolve(r: *Repo, name: []const u8) Error!?Oid {
    var current_buf: [512]u8 = undefined;
    var current: []const u8 = name;
    for (0..max_symref_depth + 1) |_| {
        if (!validRefName(current)) return error.Malformed;
        var text_buf: [512]u8 = undefined;
        if (try r.readLooseRef(current, &text_buf)) |text| {
            if (std.mem.startsWith(u8, text, "ref: ")) {
                const target = text[5..];
                if (target.len > current_buf.len) return error.Malformed;
                @memcpy(current_buf[0..target.len], target);
                current = current_buf[0..target.len];
                continue;
            }
            return object.parseHex(text) orelse error.Malformed;
        }
        return r.packedRef(current);
    }
    return error.Malformed;
}

/// A loose ref's text, its line end trimmed; null if there's no file.
fn readLooseRef(r: *Repo, name: []const u8, buf: []u8) Error!?[]const u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ if (perWorktree(name)) r.git_dir else r.common_dir, name }) catch return error.Malformed;
    const text = std.Io.Dir.cwd().readFile(r.io, path, buf) catch |e| return switch (e) {
        error.FileNotFound, error.NotDir, error.IsDir => null,
        else => error.Unreadable,
    };
    if (text.len == buf.len) return error.Malformed;
    return std.mem.trimEnd(u8, text, " \t\r\n");
}

/// Refs each worktree keeps for itself (gitrepository-layout).
fn perWorktree(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "refs/")) return true; // HEAD and other pseudo refs
    for ([_][]const u8{ "refs/worktree/", "refs/bisect/", "refs/rewritten/" }) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

/// The ref's line in `packed-refs`, if it has one.
// ponytail: the file read and scanned per call; a cache keyed by its
// stat if refs are looked up in bulk.
fn packedRef(r: *Repo, name: []const u8) Error!?Oid {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/packed-refs", .{r.common_dir}) catch return error.Unreadable;
    const text = std.Io.Dir.cwd().readFileAlloc(r.io, path, r.gpa, .limited(256 << 20)) catch |e| return switch (e) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.Unreadable,
    };
    defer r.gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        if (line.len < 42 or line[40] != ' ') return error.Malformed;
        if (std.mem.eql(u8, line[41..], name)) return object.parseHex(line[0..40]) orelse error.Malformed;
    }
    return null;
}

/// A name git-check-ref-format would take, or an all-caps pseudo ref
/// (`HEAD`, `FETCH_HEAD`): never a path out of the git folder.
pub fn validRefName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.mem.startsWith(u8, name, "refs/")) {
        for (name) |c| if (!(std.ascii.isUpper(c) or c == '_')) return false;
        return true;
    }
    if (std.mem.endsWith(u8, name, "/") or std.mem.endsWith(u8, name, ".") or std.mem.indexOf(u8, name, "..") != null or std.mem.indexOf(u8, name, "@{") != null) return false;
    for (name) |c| switch (c) {
        0...0x20, 0x7f, '~', '^', ':', '?', '*', '[', '\\' => return false,
        else => {},
    };
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |p| if (p.len == 0 or p[0] == '.' or std.mem.endsWith(u8, p, ".lock")) return false;
    return true;
}

// Objects.

/// The object named `oid`, the caller's; null when the repository
/// doesn't have it.
pub fn read(r: *Repo, gpa: std.mem.Allocator, oid: Oid) Error!?Object {
    for (r.packs, 0..) |p, i| if (try p.idx.find(oid)) |offset| return try r.readPacked(gpa, @intCast(i), offset);
    return r.readLoose(gpa, oid);
}

/// Whether the repository has the object.
pub fn has(r: *Repo, oid: Oid) Error!bool {
    for (r.packs) |p| if (try p.idx.find(oid) != null) return true;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    std.Io.Dir.cwd().access(r.io, try r.loosePath(&path_buf, oid), .{}) catch return false;
    return true;
}

fn loosePath(r: *Repo, buf: []u8, oid: Oid) Error![]const u8 {
    const h = object.hex(oid);
    return std.fmt.bufPrint(buf, "{s}/objects/{s}/{s}", .{ r.common_dir, h[0..2], h[2..] }) catch error.Unreadable;
}

fn readLoose(r: *Repo, gpa: std.mem.Allocator, oid: Oid) Error!?Object {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try r.loosePath(&path_buf, oid);
    // Compressed, an object is at most a little bigger than itself.
    const compressed = std.Io.Dir.cwd().readFileAlloc(r.io, path, gpa, .limited(r.options.max_object +| (1 << 16))) catch |e| return switch (e) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.Unreadable,
    };
    defer gpa.free(compressed);
    return try object.parseLoose(gpa, compressed, r.options.max_object);
}

/// A step of a delta chain: a delta at `offset` in pack `pack`.
const Link = struct { pack: u32, offset: u64, header: pack.Header };

fn readPacked(r: *Repo, gpa: std.mem.Allocator, pack_index: u32, offset: u64) Error!Object {
    var chain: std.ArrayList(Link) = .empty;
    defer chain.deinit(gpa);
    var p = pack_index;
    var at = offset;
    var base: Object = while (true) {
        if (chain.items.len > max_chain) return error.Malformed;
        if (chain.items.len > 0) if (r.cache.get(p, at)) |hit| break .{ .kind = hit.kind, .data = try gpa.dupe(u8, hit.data) };
        const bytes = r.packs[p].pack_bytes.bytes;
        const h = try pack.header(bytes, at);
        switch (h.what) {
            .whole => |kind| {
                const data = try inflateEntry(gpa, bytes, h, r.options.max_object);
                if (chain.items.len > 0) r.cache.put(r.gpa, r.options.cache_budget, p, at, kind, data);
                break .{ .kind = kind, .data = data };
            },
            .ofs => |base_at| {
                try chain.append(gpa, .{ .pack = p, .offset = at, .header = h });
                at = base_at;
            },
            .ref => |id| {
                try chain.append(gpa, .{ .pack = p, .offset = at, .header = h });
                const found = for (r.packs, 0..) |q, i| {
                    if (try q.idx.find(id)) |o| break .{ @as(u32, @intCast(i)), o };
                } else null;
                if (found) |f| {
                    p, at = f;
                } else break (try r.readLoose(gpa, id)) orelse return error.Malformed;
            },
        }
    };
    errdefer gpa.free(base.data);
    var i = chain.items.len;
    while (i > 0) {
        i -= 1;
        const link = chain.items[i];
        const d = try inflateEntry(gpa, r.packs[link.pack].pack_bytes.bytes, link.header, r.options.max_object);
        defer gpa.free(d);
        const out = delta.apply(gpa, base.data, d, r.options.max_object) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.Malformed => error.Malformed,
        };
        gpa.free(base.data);
        base.data = out;
        if (i > 0) r.cache.put(r.gpa, r.options.cache_budget, link.pack, link.offset, base.kind, out);
    }
    return base;
}

fn inflateEntry(gpa: std.mem.Allocator, bytes: []const u8, h: pack.Header, limit: usize) Error![]u8 {
    return pack.inflate(gpa, bytes, h, limit) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Malformed => error.Malformed,
        error.Unsupported => error.Unsupported,
    };
}

/// The repository's worktrees (#444): the main one, then the linked
/// ones by path (`worktree.zig`).
pub fn worktrees(r: *Repo, gpa: std.mem.Allocator) error{OutOfMemory}!@import("worktree.zig").List {
    return @import("worktree.zig").list(gpa, r);
}

/// The index of this checkout; null when there's none (a bare
/// repository, or nothing staged yet). A split index is read with its
/// shared index, a sparse one expanded from its trees (#329).
pub fn readIndex(r: *Repo, gpa: std.mem.Allocator) Error!?Index {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/index", .{r.git_dir}) catch return error.Unreadable;
    const bytes = std.Io.Dir.cwd().readFileAlloc(r.io, path, gpa, .limited(1 << 30)) catch |e| return switch (e) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.Unreadable,
    };
    defer gpa.free(bytes);
    return Index.parseFrom(gpa, bytes, .{ .ctx = r, .shared = readShared, .tree = readTree }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed => error.Malformed,
        error.Unsupported => error.Unsupported,
        error.Unreadable => error.Unreadable,
    };
}

/// A split index's `sharedindex.<id>`, beside the index (#329).
fn readShared(ctx: *anyopaque, gpa: std.mem.Allocator, oid: Oid) index.SourceError!?[]u8 {
    const r: *Repo = @ptrCast(@alignCast(ctx));
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/sharedindex.{s}", .{ r.git_dir, &object.hex(oid) }) catch return error.Unreadable;
    return std.Io.Dir.cwd().readFileAlloc(r.io, path, gpa, .limited(1 << 30)) catch |e| switch (e) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
}

/// A sparse index's folder's tree (#329).
fn readTree(ctx: *anyopaque, gpa: std.mem.Allocator, oid: Oid) index.SourceError!?[]u8 {
    const r: *Repo = @ptrCast(@alignCast(ctx));
    const o = (r.read(gpa, oid) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed => error.Malformed,
        error.Unsupported => error.Unsupported,
        error.TooLarge, error.Unreadable => error.Unreadable,
    }) orelse return null;
    if (o.kind != .tree) {
        gpa.free(o.data);
        return error.Malformed;
    }
    return o.data;
}

const testing = std.testing;
const fixture = "src/git/testdata/fixture.git";

fn openFixture() !Repo {
    return open(testing.allocator, testing.io, fixture, null, .{});
}

test "every object of the fixture reads, hashing to its id" {
    var r = try openFixture();
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.packs.len);
    const listing = try std.Io.Dir.cwd().readFileAlloc(testing.io, "src/git/testdata/objects.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(listing);
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        // `git cat-file --batch-check`: "<id> <kind> <size>".
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const oid = object.parseHex(f.next().?).?;
        const kind = object.Kind.fromName(f.next().?).?;
        const size = try std.fmt.parseInt(usize, f.next().?, 10);
        try testing.expect(try r.has(oid));
        const o = (try r.read(testing.allocator, oid)).?;
        defer o.deinit(testing.allocator);
        try testing.expectEqual(kind, o.kind);
        try testing.expectEqual(size, o.data.len);
        try testing.expectEqual(oid, object.hash(o.kind, o.data));
        n += 1;
    }
    try testing.expect(n > 30);
    // Read again: the delta bases now come from the cache.
    try testing.expect(r.cache.bytes > 0);
    var missing: Oid = @splat(0x42);
    try testing.expect(try r.read(testing.allocator, missing) == null);
    missing[0] = 0;
    try testing.expect(!try r.has(missing));
}

test "refs: loose over packed, symbolic followed, a branch with no commit" {
    var r = try openFixture();
    defer r.deinit();
    var buf: [512]u8 = undefined;
    const h = try r.head(&buf);
    try testing.expectEqualStrings("main", h.branch.?);
    try testing.expectEqualStrings("f0ebbe526819b7e9226a1b39ee139f0f6a1dc47d", &object.hex(h.oid.?));
    // main is packed at an older commit and loose at the newest.
    try testing.expectEqualStrings("f0ebbe526819b7e9226a1b39ee139f0f6a1dc47d", &object.hex((try r.resolve("refs/heads/main")).?));
    try testing.expectEqualStrings("b7c84b4892d18cac3bb5b8395a0083bc42355975", &object.hex((try r.resolve("refs/heads/topic")).?));
    try testing.expectEqualStrings("acbac1c2ef1069249800eb6c79238ceedaa84d59", &object.hex((try r.resolve("refs/tags/v1")).?));
    try testing.expectEqualStrings("f65c4a848ff1c71d63381e95277fc1406b868e47", &object.hex((try r.resolve("refs/heads/loose")).?));
    try testing.expect(try r.resolve("refs/heads/none") == null);

    // The tag names the commit git peels it to.
    const tag = (try r.read(testing.allocator, (try r.resolve("refs/tags/v1")).?)).?;
    defer tag.deinit(testing.allocator);
    const t = try object.Tag.parse(tag.data);
    try testing.expectEqualStrings("c9e6a7984f350f76d541368153b95e1760fded03", &object.hex(t.object));

    // HEAD's tree holds what was committed last.
    const commit = (try r.read(testing.allocator, h.oid.?)).?;
    defer commit.deinit(testing.allocator);
    const tree = (try r.read(testing.allocator, (try object.Commit.parse(commit.data)).tree)).?;
    defer tree.deinit(testing.allocator);
    var it: object.TreeIterator = .init(tree.data);
    var names: [8][]const u8 = undefined;
    var k: usize = 0;
    while (try it.next()) |e| : (k += 1) names[k] = e.name;
    try testing.expectEqual(@as(usize, 5), k);
    try testing.expectEqualStrings("a.txt", names[0]);
    try testing.expectEqualStrings("src", names[4]);
}

test "found from a folder below the work tree, through a .git folder or a gitdir file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fixture_abs = abs_buf[0..try std.Io.Dir.cwd().realPathFile(testing.io, fixture, &abs_buf)];
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(testing.io, ".", &root_buf)];

    // A worktree: `.git` a file naming a git folder whose commondir is the fixture.
    try tmp.dir.createDirPath(testing.io, "wt/a/b");
    try tmp.dir.createDirPath(testing.io, "gd");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wt/.git", .data = "gitdir: ../gd\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "gd/HEAD", .data = "ref: refs/heads/topic\n" });
    var text: [std.fs.max_path_bytes + 1]u8 = undefined;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "gd/commondir", .data = try std.fmt.bufPrint(&text, "{s}\n", .{fixture_abs}) });
    var start_buf: [std.fs.max_path_bytes]u8 = undefined;
    var r = (try discover(testing.allocator, testing.io, try std.fmt.bufPrint(&start_buf, "{s}/wt/a/b", .{root}), .{})).?;
    defer r.deinit();
    try testing.expect(std.mem.endsWith(u8, r.work_tree.?, "/wt"));
    var buf: [512]u8 = undefined;
    const h = try r.head(&buf);
    try testing.expectEqualStrings("topic", h.branch.?);
    try testing.expectEqualStrings("b7c84b4892d18cac3bb5b8395a0083bc42355975", &object.hex(h.oid.?));
    const c = (try r.read(testing.allocator, h.oid.?)).?;
    c.deinit(testing.allocator);
    var x = (try r.readIndex(testing.allocator));
    try testing.expect(x == null); // the worktree's own, not the fixture's
    if (x) |*y| y.deinit();

    // A plain `.git` folder, unborn: HEAD names a branch with no commit.
    try tmp.dir.createDirPath(testing.io, "plain/.git/objects");
    try tmp.dir.createDirPath(testing.io, "plain/src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain/.git/HEAD", .data = "ref: refs/heads/main\n" });
    var p = (try discover(testing.allocator, testing.io, try std.fmt.bufPrint(&start_buf, "{s}/plain/src", .{root}), .{})).?;
    defer p.deinit();
    const ph = try p.head(&buf);
    try testing.expectEqualStrings("main", ph.branch.?);
    try testing.expect(ph.oid == null);

    // A `.git` with a HEAD but no objects isn't one: the search goes on up.
    try tmp.dir.createDirPath(testing.io, "plain/src/half/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain/src/half/.git/HEAD", .data = "ref: refs/heads/x\n" });
    var q = (try discover(testing.allocator, testing.io, try std.fmt.bufPrint(&start_buf, "{s}/plain/src/half", .{root}), .{})).?;
    defer q.deinit();
    try testing.expect(std.mem.endsWith(u8, q.git_dir, "/plain/.git"));
}

test "found from a relative folder, the working folder included" {
    // The tests run in swala's checkout: `src` is below its `.git`.
    var r = (try discover(testing.allocator, testing.io, "src", .{})) orelse return error.TestUnexpectedResult;
    defer r.deinit();
    var buf: [512]u8 = undefined;
    _ = try r.head(&buf);
}

test "a config names the object format only in [extensions], comments aside" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "g/objects");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/main\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const g = path_buf[0..try tmp.dir.realPathFile(testing.io, "g", &path_buf)];
    for ([_][]const u8{ "[custom]\n\tobjectFormat = sha256\n", "[extensions]\n\tobjectFormat = sha1 ; note\n", "[extensions]\n\tobjectFormat = sha1 # note\n[core]\n\tbare = true\n" }) |ok| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/config", .data = ok });
        var r = try open(testing.allocator, testing.io, g, null, .{});
        r.deinit();
    }
    // A value continued on the next line (git reads `sha256`), or any
    // the parser can't read, isn't taken as no format at all.
    for ([_][]const u8{ "[Extensions]\nobjectformat=sha256 ; x\n", "[extensions]\n\tobjectformat = sha\\\n256\n", "[extensions]\n\tobjectformat = \"sha256\n", "[extensions]\n\tobjectformat = sha1\n\tobjectformat = sha\\\n256\n" }) |bad| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/config", .data = bad });
        try testing.expectError(error.Unsupported, open(testing.allocator, testing.io, g, null, .{}));
    }
}

test "a branch name longer than 255 bytes, as git takes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const part = "abcdefghijklmnopqrst";
    const branch = comptime blk: {
        var b: []const u8 = part;
        for (0..12) |_| b = b ++ "/" ++ part;
        break :blk b; // 272 bytes
    };
    try tmp.dir.createDirPath(testing.io, "g/objects");
    try tmp.dir.createDirPath(testing.io, "g/refs/heads/" ++ branch[0 .. branch.len - part.len - 1]);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/" ++ branch ++ "\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/refs/heads/" ++ branch, .data = "f0ebbe526819b7e9226a1b39ee139f0f6a1dc47d\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const g = path_buf[0..try tmp.dir.realPathFile(testing.io, "g", &path_buf)];
    var r = try open(testing.allocator, testing.io, g, null, .{});
    defer r.deinit();
    var buf: [512]u8 = undefined;
    const h = try r.head(&buf);
    try testing.expectEqualStrings(branch, h.branch.?);
    try testing.expect(h.oid != null);
    try testing.expect(validRefName("refs/heads/" ++ branch));
}

test "hostile refs and repositories are refused, never followed out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "g/refs/heads");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/HEAD", .data = "ref: refs/../../../etc/passwd\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/refs/heads/a", .data = "ref: refs/heads/b\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/refs/heads/b", .data = "ref: refs/heads/a\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/refs/heads/c", .data = "not an id\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/packed-refs", .data = "nonsense\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const g = path_buf[0..try tmp.dir.realPathFile(testing.io, "g", &path_buf)];
    var r = try open(testing.allocator, testing.io, g, null, .{});
    defer r.deinit();
    var buf: [512]u8 = undefined;
    try testing.expectError(error.Malformed, r.head(&buf));
    try testing.expectError(error.Malformed, r.resolve("refs/heads/a"));
    try testing.expectError(error.Malformed, r.resolve("refs/heads/c"));
    try testing.expectError(error.Malformed, r.resolve("refs/heads/none")); // packed-refs is garbage
    try testing.expectError(error.Malformed, r.resolve("../config"));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/config", .data = "[extensions]\n\tobjectFormat = sha256\n" });
    try testing.expectError(error.Unsupported, open(testing.allocator, testing.io, g, null, .{}));

    for ([_][]const u8{ "HEAD", "FETCH_HEAD", "refs/heads/main", "refs/heads/feature/x" }) |ok| try testing.expect(validRefName(ok));
    for ([_][]const u8{ "", "head", "refs/heads/../x", "refs/heads/a..b", "refs/heads/.x", "refs/heads/x.lock", "refs/heads/x/", "refs//x", "refs/heads/a b", "refs/heads/a:b", "refs/heads/a@{1}" }) |bad| try testing.expect(!validRefName(bad));
}

test "packs by any name are read, as git reads them: git maintenance's loose-*.pack" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "g/objects/pack");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/main\n" });
    const src = fixture ++ "/objects/pack/pack-aca5e0125c32d9d8eef99f48d9d0619ec8c2add4";
    const idx_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, src ++ ".idx", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(idx_bytes);
    const pack_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, src ++ ".pack", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(pack_bytes);
    // As `git maintenance run --task=loose-objects` names them.
    const name = "g/objects/pack/loose-aca5e0125c32d9d8eef99f48d9d0619ec8c2add4";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name ++ ".idx", .data = idx_bytes });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name ++ ".pack", .data = pack_bytes });
    // Not packs: the multi-pack index, an index whose pack isn't there.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/objects/pack/multi-pack-index", .data = "MIDX" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/objects/pack/stray.idx", .data = idx_bytes });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const g = path_buf[0..try tmp.dir.realPathFile(testing.io, "g", &path_buf)];
    var r = try open(testing.allocator, testing.io, g, null, .{});
    defer r.deinit();
    try testing.expectEqual(1, r.packs.len);
    const x = try pack.Idx.parse(idx_bytes);
    for (0..x.count) |k| {
        const oid = x.oidAt(@intCast(k));
        const o = (try r.read(testing.allocator, oid)).?;
        defer o.deinit(testing.allocator);
        try testing.expectEqual(oid, object.hash(o.kind, o.data));
    }
}

test "a damaged pack's objects are errors, not crashes or wrong bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "g/objects/pack");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/main\n" });
    const name = "pack-aca5e0125c32d9d8eef99f48d9d0619ec8c2add4";
    const src = fixture ++ "/objects/pack/" ++ name;
    const idx_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, src ++ ".idx", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(idx_bytes);
    const pack_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, src ++ ".pack", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(pack_bytes);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/objects/pack/" ++ name ++ ".idx", .data = idx_bytes });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const g = path_buf[0..try tmp.dir.realPathFile(testing.io, "g", &path_buf)];
    const x = try pack.Idx.parse(idx_bytes);
    const copy = try testing.allocator.dupe(u8, pack_bytes);
    defer testing.allocator.free(copy);
    // Flips through the first objects' headers and deltas.
    var i: usize = 12;
    while (i < @min(pack_bytes.len, 600)) : (i += 7) {
        @memcpy(copy, pack_bytes);
        copy[i] ^= 0x55;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "g/objects/pack/" ++ name ++ ".pack", .data = copy });
        var r = try open(testing.allocator, testing.io, g, null, .{});
        defer r.deinit();
        for (0..x.count) |k| {
            const oid = x.oidAt(@intCast(k));
            if (r.read(testing.allocator, oid)) |o| {
                const got = o orelse continue;
                defer got.deinit(testing.allocator);
                // What reads is the object, or an error: never other bytes.
                try testing.expectEqual(oid, object.hash(got.kind, got.data));
            } else |_| {}
        }
    }
}
