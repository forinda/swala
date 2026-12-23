// SPDX-License-Identifier: MIT

//! Writing a pack to send (#452, #462, https://git-scm.com/docs/pack-format,
//! as `git pack-objects --revs --thin` does with `<tips> ^<haves>`): the
//! commits reachable from the tips and not from the haves; their trees
//! and blobs, less those of the boundary commits' trees (the
//! uninteresting parents' trees, which the other side has: what
//! `rev-list --objects` leaves out too); then the pack's SHA-1.
//!
//! The walk goes newest first by committer time from both sides at once,
//! as `refs.apart`'s and git's `limit_list`: it stops once everything
//! left to walk is the other side's (and a few after, git's slop, for a
//! commit dated before its parent), not at the root.
//!
//! Objects are delta-compressed as `pack-objects` does: sorted by type,
//! then by git's hash of their path (`nameHash`: the same file's
//! versions, and files named alike, side by side), then newest first;
//! each tried against the `window` objects before it of its type, the
//! smallest delta taken, chains at most `max_depth` long. A delta's base
//! in the pack is written before it, as an offset delta. The boundary
//! trees' objects at a path one sent has are bases too, never sent: a
//! delta on one is a reference delta (a thin pack, which `receive-pack`
//! always takes: it runs `index-pack --fix-thin`).
// ponytail: deltas are made afresh, not reused from the repository's
// own packs (git's reuse-delta), and the pack is held whole in memory;
// an object over `max_delta_object` is sent whole; thin bases are
// matched by their path's hash, not the path; annotated tags pushed are
// followed to commits only (`push.pushTags` leaves out the others).

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const delta = @import("delta.zig");
const index_pack = @import("index_pack.zig");

const Oid = object.Oid;

pub const Error = Repo.Error || error{
    /// An object the walk needs isn't in the repository.
    Missing,
};

/// At most this many objects in a pack.
pub const max_objects = 1 << 24;
/// Objects each is tried against (git's `pack.window`).
pub const window = 10;
/// The longest delta chain written (git's `pack.depth`).
pub const max_depth = 50;
/// Objects bigger than this are neither deltas nor bases.
pub const max_delta_object = 32 << 20;
/// Commits the walk looks at past the point where all that's left is
/// the other side's (git's `SLOP`).
const slop = 5;

/// An object to send or to delta against.
pub const Entry = struct {
    oid: Oid,
    kind: object.Kind,
    /// Its path's `nameHash`; 0 for a commit, a tag or a root tree.
    name: u32 = 0,
};

/// What `objects` found.
pub const Plan = struct {
    /// What's sent, in the order written: tags, commits newest first,
    /// then each one's tree and what's under it.
    list: []Entry,
    /// What the other side has at the boundary, at a path one sent has:
    /// bases for deltas, never sent.
    bases: []Entry,
    /// Commits the walk read.
    walked: usize,

    pub fn deinit(p: *Plan, gpa: std.mem.Allocator) void {
        gpa.free(p.list);
        gpa.free(p.bases);
    }
};

/// Git's `pack_name_hash` folded on over `name`: a path's last 16 or so
/// bytes, so the same file's versions, and files named alike, sort
/// together. Whitespace left out, as git does.
pub fn nameHash(start: u32, name: []const u8) u32 {
    var h = start;
    for (name) |c| {
        if (std.ascii.isWhitespace(c)) continue;
        h = (h >> 2) +% (@as(u32, c) << 24);
    }
    return h;
}

const ours: u2 = 1;
const theirs: u2 = 2;

/// The objects to send for `tips` when the other side has `haves`.
pub fn objects(gpa: std.mem.Allocator, repo: *Repo, tips: []const Oid, haves: []const Oid) Error!Plan {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var w: Walk = .{ .a = a, .repo = repo };
    var tags: std.ArrayList(Oid) = .empty;
    var have_set: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (haves) |h| try have_set.put(a, h, {});
    for (tips) |t| {
        if (have_set.contains(t)) continue;
        // A tag pushed: the tag, then what it points at.
        const c = (try peeledCommit(a, repo, t, &tags)) orelse return error.Missing;
        try w.add(c, ours);
    }
    // A have we lack (the remote's newer work, or past a shallow clone's
    // edge) is theirs all the same: a parent of ours it is isn't sent.
    // Each once: the remote's advertisement may repeat an id any number
    // of times, and each read inflates it.
    var hs = have_set.keyIterator();
    while (hs.next()) |hp| {
        const h = hp.*;
        if (try peeledCommit(a, repo, h, null)) |c| try w.add(c, theirs) else if (!try repo.has(h)) try w.add(h, theirs);
    }
    try w.run();

    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(gpa);
    var sent: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (tags.items) |t| if (!(try sent.getOrPut(a, t)).found_existing) try out.append(gpa, .{ .oid = t, .kind = .tag });
    // Ours: the commits only the tips reach, and where they meet theirs.
    var trees: std.ArrayList(Oid) = .empty;
    var boundary: std.ArrayList(Oid) = .empty;
    var at_boundary: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (w.order.items) |oid| {
        const m = w.marks.get(oid).?;
        if (m.flags != ours) continue;
        try out.append(gpa, .{ .oid = oid, .kind = .commit });
        try trees.append(a, m.tree);
        for (m.parents) |p| {
            const pm = w.marks.get(p) orelse continue;
            // Ours but not here (a shallow clone's edge): can't be sent.
            if (pm.missing and pm.flags & theirs == 0) return error.Missing;
            if (pm.flags & theirs != 0 and !pm.missing and !(try at_boundary.getOrPut(a, p)).found_existing) try boundary.append(a, p);
        }
        if (out.items.len > max_objects) return error.TooLarge;
    }
    // What the boundary's trees hold is theirs: not sent, and bases.
    var shown: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    var edge: std.ArrayList(Entry) = .empty;
    for (boundary.items) |b| try walkTree(a, repo, w.marks.get(b).?.tree, &shown, a, &edge);
    const commits_end = out.items.len;
    for (trees.items) |t| try walkTree(a, repo, t, &shown, gpa, &out);
    // The bases: boundary objects at a path one sent has, at most a
    // window's worth a path.
    var names: std.AutoHashMapUnmanaged(u32, u8) = .empty;
    for (out.items[commits_end..]) |e| try names.put(a, e.name, 0);
    var bases: std.ArrayList(Entry) = .empty;
    errdefer bases.deinit(gpa);
    for (edge.items) |e| if (names.getPtr(e.name)) |n| if (n.* < window) {
        n.* += 1;
        try bases.append(gpa, e);
    };
    if (out.items.len > max_objects) return error.TooLarge;
    const list = try out.toOwnedSlice(gpa);
    errdefer gpa.free(list);
    return .{ .list = list, .bases = try bases.toOwnedSlice(gpa), .walked = w.walked };
}

/// Both sides' commits, walked newest first.
const Walk = struct {
    a: std.mem.Allocator,
    repo: *Repo,
    marks: std.AutoHashMapUnmanaged(Oid, Mark) = .empty,
    /// Newest first, ties in the order queued; each commit not done is
    /// in it once.
    queue: std.PriorityQueue(Queued, *Walk, newer) = .empty,
    /// Queued commits not yet known to be theirs: none left, the walk
    /// winds down.
    live: usize = 0,
    /// Commits queued so far: the order ties keep.
    seq: u64 = 0,
    /// Each commit walked, once, in the order walked.
    order: std.ArrayList(Oid) = .empty,
    walked: usize = 0,
    /// Queue entries compared picking the newest (a test's measure).
    looked: u64 = 0,

    const Queued = struct { time: i64, seq: u64, oid: Oid };

    fn newer(w: *Walk, x: Queued, y: Queued) std.math.Order {
        w.looked += 1;
        if (x.time != y.time) return std.math.order(y.time, x.time);
        return std.math.order(x.seq, y.seq);
    }

    fn enqueue(w: *Walk, oid: Oid) Error!void {
        const m = w.marks.get(oid).?;
        if (m.flags & theirs == 0) w.live += 1;
        w.queue.context = w;
        try w.queue.push(w.a, .{ .time = m.time, .seq = w.seq, .oid = oid });
        w.seq += 1;
    }

    const Mark = struct {
        flags: u2,
        done: bool,
        listed: bool = false,
        /// Not in the repository (a shallow clone's edge).
        missing: bool = false,
        time: i64,
        tree: Oid,
        parents: []const Oid,
    };

    /// `oid` marked reachable from `flag`'s side; queued when that's new
    /// to it (again when walked already, so its parents learn it too).
    fn add(w: *Walk, oid: Oid, flag: u2) Error!void {
        if (w.marks.getPtr(oid)) |m| {
            if (m.flags | flag == m.flags) return;
            // Queued and now known to be theirs: no longer live.
            if (!m.done and m.flags & theirs == 0 and flag & theirs != 0) w.live -= 1;
            m.flags |= flag;
            if (m.done and !m.missing) {
                m.done = false;
                try w.enqueue(oid);
            }
            return;
        }
        const c = (try w.repo.read(w.a, oid)) orelse {
            try w.marks.put(w.a, oid, .{ .flags = flag, .done = true, .missing = true, .time = 0, .tree = undefined, .parents = &.{} });
            return;
        };
        if (c.kind != .commit) return error.Malformed;
        const parsed = try object.Commit.parse(c.data);
        var parents: std.ArrayList(Oid) = .empty;
        var it = parsed.parents;
        while (it.next()) |p| try parents.append(w.a, p);
        try w.marks.put(w.a, oid, .{ .flags = flag, .done = false, .time = object.Commit.time(c.data) orelse 0, .tree = parsed.tree, .parents = parents.items });
        try w.enqueue(oid);
    }

    /// Newest first until all that's left is theirs, then `slop` more;
    /// then theirs carried down to every ancestor walked, which a commit
    /// dated before its parent can leave short.
    fn run(w: *Walk) Error!void {
        var left: u32 = slop;
        while (w.queue.count() > 0) {
            if (w.live == 0) {
                if (left == 0) break;
                left -= 1;
            }
            w.queue.context = w;
            const oid = w.queue.pop().?.oid;
            const m = w.marks.getPtr(oid).?;
            if (m.done) continue;
            m.done = true;
            if (m.flags & theirs == 0) w.live -= 1;
            if (!m.listed) {
                m.listed = true;
                w.walked += 1;
                if (w.walked > max_objects) return error.TooLarge;
                try w.order.append(w.a, oid);
            }
            const flags = m.flags;
            for (m.parents) |p| try w.add(p, flags);
        }
        var stack: std.ArrayList(Oid) = .empty;
        var all = w.marks.iterator();
        while (all.next()) |kv| if (kv.value_ptr.flags & theirs != 0) try stack.append(w.a, kv.key_ptr.*);
        while (stack.pop()) |oid| {
            const m = w.marks.get(oid).?;
            for (m.parents) |p| if (w.marks.getPtr(p)) |pm| if (pm.flags & theirs == 0) {
                pm.flags |= theirs;
                try stack.append(w.a, p);
            };
        }
    }
};

/// `oid` read as a commit, through any tags (each added to `tags`); null
/// when it's not a commit or isn't there. Each object let go once its
/// kind (and a tag's target) is known: a have may be a big blob.
// ponytail: a blob is inflated whole to learn it isn't a commit; a
// header-only read (`Repo` has none yet) would skip that.
pub fn peeledCommit(a: std.mem.Allocator, repo: *Repo, start: Oid, tags: ?*std.ArrayList(Oid)) Error!?Oid {
    var oid = start;
    for (0..8) |_| {
        const o = (try repo.read(repo.gpa, oid)) orelse return null;
        defer o.deinit(repo.gpa);
        switch (o.kind) {
            .commit => return oid,
            .tag => {
                if (tags) |t| try t.append(a, oid);
                oid = (try object.Tag.parse(o.data)).object;
            },
            else => return null,
        }
    }
    return null;
}

/// Every tree and blob under `root` not in `seen`, each added to it and
/// to `out` (allocated by `oa`), in the order met, with its path's hash.
fn walkTree(a: std.mem.Allocator, repo: *Repo, root: Oid, seen: *std.AutoHashMapUnmanaged(Oid, void), oa: std.mem.Allocator, out: *std.ArrayList(Entry)) Error!void {
    if ((try seen.getOrPut(a, root)).found_existing) return;
    try out.append(oa, .{ .oid = root, .kind = .tree });
    // Each tree with the hash of its path and a `/`, its entries' start.
    const Todo = struct { oid: Oid, prefix: u32 };
    var stack: std.ArrayList(Todo) = .empty;
    try stack.append(a, .{ .oid = root, .prefix = 0 });
    while (stack.pop()) |t| {
        // Each tree let go once its entries are seen: the ids are kept,
        // not every listing read (#469).
        const gpa = repo.gpa;
        const tree = (try repo.read(gpa, t.oid)) orelse return error.Missing;
        defer tree.deinit(gpa);
        if (tree.kind != .tree) return error.Malformed;
        var it: object.TreeIterator = .init(tree.data);
        while (try it.next()) |e| {
            const kind = e.kind() orelse return error.Malformed;
            if (kind == .submodule) continue; // another repository's commit
            if ((try seen.getOrPut(a, e.oid)).found_existing) continue;
            const name = nameHash(t.prefix, e.name);
            try out.append(oa, .{ .oid = e.oid, .kind = if (kind == .tree) .tree else .blob, .name = name });
            if (kind == .tree) try stack.append(a, .{ .oid = e.oid, .prefix = nameHash(name, "/") });
        }
        if (out.items.len > max_objects) return error.TooLarge;
    }
}

/// An object read into the window: its data, and the index of its
/// blocks once it's been a base.
const Slot = struct {
    item: u32,
    kind: object.Kind,
    data: []const u8,
    index: ?delta.Index = null,
    depth: u32,
};

/// The pack of `plan.list` (deltas on each other and on `plan.bases`),
/// appended to `out`.
pub fn write(gpa: std.mem.Allocator, repo: *Repo, plan: *const Plan, out: *std.ArrayList(u8)) Error!void {
    const list = plan.list;
    if (list.len > max_objects) return error.TooLarge;
    const n = list.len;
    const all = n + plan.bases.len;
    // What each is written as: its zlib stream, the size in its header,
    // its base when a delta (an index into list, else into bases past n).
    const Coded = struct { z: []u8 = &.{}, size: usize = 0, base: ?u32 = null, depth: u32 = 0, at: ?u64 = null };
    const coded = try gpa.alloc(Coded, all);
    @memset(coded, .{});
    defer {
        for (coded) |c| gpa.free(c.z);
        gpa.free(coded);
    }
    // Sorted: type, path's hash, bases before what's sent, then as walked.
    const order = try gpa.alloc(u32, all);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Sort = struct {
        list: []const Entry,
        bases: []const Entry,
        fn of(s: @This(), i: u32) Entry {
            return if (i < s.list.len) s.list[i] else s.bases[i - s.list.len];
        }
        fn less(s: @This(), x: u32, y: u32) bool {
            const a = s.of(x);
            const b = s.of(y);
            if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
            if (a.name != b.name) return a.name < b.name;
            const xb = x >= s.list.len;
            const yb = y >= s.list.len;
            if (xb != yb) return xb;
            return x < y;
        }
    };
    const sort: Sort = .{ .list = list, .bases = plan.bases };
    std.mem.sort(u32, order, sort, Sort.less);

    const zwin = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(zwin);
    var slots: [window]?Slot = @splat(null);
    defer for (&slots) |*s| if (s.*) |*x| {
        if (x.index) |*ix| ix.deinit(gpa);
        gpa.free(x.data);
    };
    var next_slot: usize = 0;
    for (order) |i| {
        const e = sort.of(i);
        const o = (try repo.read(gpa, e.oid)) orelse return error.Missing;
        var data_owned = true;
        defer if (data_owned) gpa.free(o.data);
        if (o.kind != e.kind) return error.Malformed;
        const c = &coded[i];
        if (i < n) {
            // The smallest delta on what's in the window, if any is worth it.
            var best: ?[]u8 = null;
            defer if (best) |b| gpa.free(b);
            var best_slot: usize = 0;
            if (o.data.len <= max_delta_object and o.data.len / 2 > 20) {
                for (0..window) |k| {
                    const si = (next_slot + window - 1 - k) % window;
                    const s = &(slots[si] orelse continue);
                    if (s.kind != e.kind or s.depth >= max_depth) continue;
                    var max = (o.data.len / 2 - 20) * (max_depth - s.depth) / max_depth;
                    if (best) |b| max = @min(max, b.len);
                    const diff = if (s.data.len < o.data.len) o.data.len - s.data.len else 0;
                    if (diff >= max or o.data.len < s.data.len / 32) continue;
                    if (s.index == null) s.index = try delta.Index.init(gpa, s.data);
                    if (try delta.create(gpa, &s.index.?, o.data, max)) |d| {
                        if (best) |b| gpa.free(b);
                        best = d;
                        best_slot = si;
                    }
                }
            }
            if (best) |d| {
                const s = slots[best_slot].?;
                c.base = s.item;
                c.depth = s.depth + 1;
                c.size = d.len;
                c.z = try deflate(gpa, zwin, d);
            } else {
                c.size = o.data.len;
                c.z = try deflate(gpa, zwin, o.data);
            }
        }
        // Into the window, over its oldest.
        if (o.data.len > max_delta_object) continue;
        if (slots[next_slot]) |*old| {
            if (old.index) |*ix| ix.deinit(gpa);
            gpa.free(old.data);
        }
        slots[next_slot] = .{ .item = i, .kind = e.kind, .data = o.data, .depth = c.depth };
        data_owned = false;
        next_slot = (next_slot + 1) % window;
    }

    const start = out.items.len;
    try out.appendSlice(gpa, "PACK\x00\x00\x00\x02");
    var count: [4]u8 = undefined;
    std.mem.writeInt(u32, &count, @intCast(n), .big);
    try out.appendSlice(gpa, &count);
    // In the walk's order, each delta's base in the pack written before it.
    var chain: std.ArrayList(u32) = .empty;
    defer chain.deinit(gpa);
    for (0..n) |first| {
        var j: u32 = @intCast(first);
        while (j < n and coded[j].at == null) {
            try chain.append(gpa, j);
            j = coded[j].base orelse break;
        }
        while (chain.pop()) |k| {
            const c = &coded[k];
            const at: u64 = out.items.len - start;
            c.at = at;
            if (c.base) |b| {
                if (b < n) {
                    index_pack.appendHeader(gpa, out, 6, c.size) catch return error.OutOfMemory;
                    try appendDistance(gpa, out, at - coded[b].at.?);
                } else {
                    index_pack.appendHeader(gpa, out, 7, c.size) catch return error.OutOfMemory;
                    try out.appendSlice(gpa, &plan.bases[b - n].oid);
                }
            } else index_pack.appendHeader(gpa, out, @backingInt(list[k].kind), c.size) catch return error.OutOfMemory;
            try out.appendSlice(gpa, c.z);
            gpa.free(c.z);
            c.z = &.{};
        }
    }
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.items[start..], &sum, .{});
    try out.appendSlice(gpa, &sum);
}

/// An offset delta's distance back to its base: big-endian base-128,
/// one added per byte after the first, as `pack.header` reads it.
fn appendDistance(gpa: std.mem.Allocator, out: *std.ArrayList(u8), distance: u64) error{OutOfMemory}!void {
    var buf: [10]u8 = undefined;
    var pos: usize = buf.len - 1;
    var d = distance;
    buf[pos] = @intCast(d & 0x7f);
    d >>= 7;
    while (d != 0) {
        d -= 1;
        pos -= 1;
        buf[pos] = 0x80 | @as(u8, @intCast(d & 0x7f));
        d >>= 7;
    }
    try out.appendSlice(gpa, buf[pos..]);
}

/// `data` zlib-deflated.
fn deflate(gpa: std.mem.Allocator, zwin: []u8, data: []const u8) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, data.len / 2 + 64);
    errdefer aw.deinit();
    var c = std.compress.flate.Compress.init(&aw.writer, zwin, .zlib, .fastest) catch return error.OutOfMemory;
    c.writer.writeAll(data) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

const testing = std.testing;

fn runOut(dir: []const u8, args: []const []const u8, stdin: ?[]const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var child = std.process.spawn(testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir }, .stdin = if (stdin != null) .pipe else .ignore, .stdout = .pipe, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    if (stdin) |data| {
        var wb: [4096]u8 = undefined;
        var w = child.stdin.?.writerStreaming(testing.io, &wb);
        try w.interface.writeAll(data);
        try w.interface.flush();
        child.stdin.?.close(testing.io);
        child.stdin = null;
    }
    var buf: [4096]u8 = undefined;
    var r = child.stdout.?.readerStreaming(testing.io, &buf);
    const out = try r.interface.allocRemaining(testing.allocator, .limited(1 << 24));
    errdefer testing.allocator.free(out);
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
    return out;
}

fn git(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free(try runOut(dir, args, null));
}

fn revParse(dir: []const u8, name: []const u8) !Oid {
    const out = try runOut(dir, &.{ "rev-parse", name }, null);
    defer testing.allocator.free(out);
    return object.parseHex(std.mem.trimEnd(u8, out, "\n")) orelse error.GitFailed;
}

test "the objects of tips ^haves are rev-list --objects's; the pack indexes in git and fscks where the haves are" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a", .{root});
    try tmp.dir.createDirPath(testing.io, "a/sub");
    try git(a, &.{ "init", "-q" });
    // History with a merge, a folder, a file kept as it was, an
    // executable and a link.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/keep", .data = "same\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/sub/x", .data = "1\n" });
    try git(a, &.{ "add", "." });
    try git(a, &.{ "commit", "-q", "-m", "one" });
    try git(a, &.{ "branch", "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/sub/x", .data = "2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/run", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(testing.io, "keep", "a/link", .{});
    // Past deflate's window, varied enough not to shrink to nothing.
    const big = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(big);
    for (big, 0..) |*c, i| c.* = @truncate((i * 7919) >> 5);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/big", .data = big });
    try git(a, &.{ "add", "." });
    try git(a, &.{ "commit", "-q", "-m", "two" });
    try git(a, &.{ "checkout", "-q", "-b", "side", "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/side", .data = "s\n" });
    try git(a, &.{ "add", "." });
    try git(a, &.{ "commit", "-q", "-m", "side" });
    try git(a, &.{ "checkout", "-q", "main" });
    try git(a, &.{ "merge", "-q", "--no-edit", "side" });
    const tip = try revParse(a, "main");
    const have = try revParse(a, "old");
    var repo = (try Repo.discover(testing.allocator, testing.io, a, .{})).?;
    defer repo.deinit();
    for ([_][]const Oid{ &.{have}, &.{} }) |haves| {
        var plan = try objects(testing.allocator, &repo, &.{tip}, haves);
        defer plan.deinit(testing.allocator);
        const want = try runOut(a, if (haves.len > 0) &.{ "rev-list", "--objects", "main", "^old" } else &.{ "rev-list", "--objects", "main" }, null);
        defer testing.allocator.free(want);
        try testing.expectEqual(std.mem.count(u8, want, "\n"), plan.list.len);
        for (plan.list) |e| try testing.expect(std.mem.indexOf(u8, want, &object.hex(e.oid)) != null);
    }
    // Into a bare repository holding only `old`: indexed by git, fsck'd.
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const b = try std.fmt.bufPrint(&bb, "{s}/b.git", .{root});
    try git(root, &.{ "clone", "-q", "--bare", "--single-branch", "--branch", "old", a, b });
    var plan = try objects(testing.allocator, &repo, &.{tip}, &.{have});
    defer plan.deinit(testing.allocator);
    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(testing.allocator);
    try write(testing.allocator, &repo, &plan, &pack);
    testing.allocator.free(try runOut(b, &.{ "index-pack", "--stdin", "--strict", "--fix-thin" }, pack.items));
    try git(b, &.{ "update-ref", "refs/heads/main", &object.hex(tip) });
    try git(b, &.{ "fsck", "--strict", "--no-progress" });
    // Nothing new: an empty pack, which git takes too.
    var none = try objects(testing.allocator, &repo, &.{have}, &.{tip});
    defer none.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), none.list.len);
}

/// A history made by `git fast-import` in `dir`: `n` commits on main,
/// a second apart, the `k`th writing `file` as `content(k)`.
fn fastImport(dir: []const u8, n: usize, file: []const u8, content: *const fn (std.mem.Allocator, usize) anyerror![]u8) !void {
    const gpa = testing.allocator;
    var s: std.Io.Writer.Allocating = .init(gpa);
    defer s.deinit();
    for (0..n) |k| {
        const data = try content(gpa, k);
        defer gpa.free(data);
        try s.writer.print("commit refs/heads/main\nmark :{d}\ncommitter t <t@t> {d} +0000\ndata 2\nc\n", .{ k + 1, 1_700_000_000 + k });
        if (k > 0) try s.writer.print("from :{d}\n", .{k});
        try s.writer.print("M 644 inline {s}\ndata {d}\n", .{ file, data.len });
        try s.writer.writeAll(data);
        try s.writer.writeAll("\n");
    }
    testing.allocator.free(try runOut(dir, &.{ "fast-import", "--quiet" }, s.written()));
}

/// 200 KB of noise (deflate can't shrink it), with the `k`th edit: a
/// line changed at a place of its own.
fn edited(gpa: std.mem.Allocator, k: usize) anyerror![]u8 {
    const out = try gpa.alloc(u8, 200_000);
    var rng: std.Random.DefaultPrng = .init(7);
    rng.random().bytes(out);
    for (0..k) |e| _ = try std.fmt.bufPrint(out[(e * 2711) % 199_000 ..][0..32], "edit {d:0>27}", .{e});
    return out;
}

/// `git verify-pack -v`'s longest chain in the pack at `idx`'s side.
fn longestChain(dir: []const u8, idx: []const u8) !usize {
    const v = try runOut(dir, &.{ "verify-pack", "-v", idx }, null);
    defer testing.allocator.free(v);
    var longest: usize = 0;
    var lines = std.mem.splitScalar(u8, v, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "chain length = ")) {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        longest = @max(longest, try std.fmt.parseInt(usize, l["chain length = ".len..colon], 10));
    };
    return longest;
}

test "deltas: versions of a file sent as deltas on each other, chains at most max_depth; git and index_pack take it (#462)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", a });
    try fastImport(a, max_depth + 20, "big", edited);
    var repo = try Repo.open(testing.allocator, testing.io, a, null, .{});
    defer repo.deinit();
    var plan = try objects(testing.allocator, &repo, &.{try revParse(a, "main")}, &.{});
    defer plan.deinit(testing.allocator);
    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(testing.allocator);
    try write(testing.allocator, &repo, &plan, &pack);
    // 70 versions of 200 KB: whole, 14 MB; as deltas two versions (a
    // chain is cut at max_depth) and a bit.
    try testing.expect(pack.items.len < 600_000);
    // Git's own checks, in a repository of nothing else.
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const b = try std.fmt.bufPrint(&bb, "{s}/b.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", b });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const pack_path = try std.fmt.bufPrint(&pb, "{s}/sent.pack", .{root});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sent.pack", .data = pack.items });
    try git(root, &.{ "index-pack", "--strict", pack_path });
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(try longestChain(root, try std.fmt.bufPrint(&ib, "{s}/sent.idx", .{root})) <= max_depth);
    testing.allocator.free(try runOut(b, &.{ "index-pack", "--stdin", "--strict" }, pack.items));
    try git(b, &.{ "update-ref", "refs/heads/main", &object.hex(try revParse(a, "main")) });
    try git(b, &.{ "fsck", "--strict", "--no-progress" });
    // Ours resolves every delta in it.
    var x = try index_pack.index(testing.allocator, null, pack.items, .{});
    defer x.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, @intCast(plan.list.len)), x.count);
}

test "thin: a file changed at the boundary goes as a delta on the remote's copy; ours resolves it from the repository (#462)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", a });
    try fastImport(a, 3, "dir/big", edited);
    const tip = try revParse(a, "main");
    const have = try revParse(a, "main~1");
    var repo = try Repo.open(testing.allocator, testing.io, a, null, .{});
    defer repo.deinit();
    var plan = try objects(testing.allocator, &repo, &.{tip}, &.{have});
    defer plan.deinit(testing.allocator);
    // A commit, two trees, a blob: each a delta on the boundary's.
    try testing.expectEqual(@as(usize, 4), plan.list.len);
    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(testing.allocator);
    try write(testing.allocator, &repo, &plan, &pack);
    try testing.expect(pack.items.len < 2_000);
    // Into a repository holding only the have.
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const b = try std.fmt.bufPrint(&bb, "{s}/b.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", b });
    try git(a, &.{ "push", "-q", b, "main~1:refs/heads/main" });
    testing.allocator.free(try runOut(b, &.{ "index-pack", "--stdin", "--strict", "--fix-thin" }, pack.items));
    try git(b, &.{ "update-ref", "refs/heads/main", &object.hex(tip) });
    try git(b, &.{ "fsck", "--strict", "--no-progress" });
    try testing.expectError(error.MissingBase, index_pack.index(testing.allocator, null, pack.items, .{}));
    var their = try Repo.open(testing.allocator, testing.io, b, null, .{});
    defer their.deinit();
    var x = try index_pack.index(testing.allocator, &their, pack.items, .{});
    defer x.deinit(testing.allocator);
    try testing.expect(x.count > plan.list.len);
}

fn small(gpa: std.mem.Allocator, k: usize) anyerror![]u8 {
    return std.fmt.allocPrint(gpa, "{d}\n", .{k});
}

test "the walk stops once all that's left is theirs: a commit on 300 reads a few, not 300 (#462)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", a });
    try fastImport(a, 301, "f", small);
    var repo = try Repo.open(testing.allocator, testing.io, a, null, .{});
    defer repo.deinit();
    var plan = try objects(testing.allocator, &repo, &.{try revParse(a, "main")}, &.{try revParse(a, "main~1")});
    defer plan.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), plan.list.len);
    try testing.expect(plan.walked <= 2 + slop + 1);
}

test "the walk's queue: picking the newest of many theirs over an older ours isn't a scan each (#478)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: Walk = .{ .a = a, .repo = undefined };
    const n = 4000;
    // Ours the oldest: the walk stays live until it's taken, last.
    for (0..n + 1) |i| {
        var oid: Oid = @splat(0);
        std.mem.writeInt(u32, oid[0..4], @intCast(i), .big);
        try w.marks.put(a, oid, .{ .flags = if (i == 0) ours else theirs, .done = false, .time = @intCast(i), .tree = undefined, .parents = &.{} });
        try w.enqueue(oid);
    }
    try w.run();
    try testing.expectEqual(@as(usize, n + 1), w.walked);
    try testing.expect(w.looked < 64 * n);
}

test "a shallow clone's edge: ours but not here, Missing; theirs at the edge, fine (#462)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", a });
    try fastImport(a, 3, "f", small);
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const s = try std.fmt.bufPrint(&sb, "{s}/s.git", .{root});
    try git(root, &.{ "clone", "-q", "--bare", "--depth", "1", try std.fmt.bufPrint(&ub, "file://{s}", .{a}), s });
    var repo = try Repo.open(testing.allocator, testing.io, s, null, .{});
    defer repo.deinit();
    const tip = try revParse(a, "main");
    try testing.expectError(error.Missing, objects(testing.allocator, &repo, &.{tip}, &.{}));
    var plan = try objects(testing.allocator, &repo, &.{tip}, &.{try revParse(a, "main~1")});
    defer plan.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), plan.list.len);
}

fn bigNoise(gpa: std.mem.Allocator, k: usize) anyerror![]u8 {
    const out = try gpa.alloc(u8, 2 << 20);
    var rng: std.Random.DefaultPrng = .init(k);
    rng.random().bytes(out);
    return out;
}

test "haves from the remote: a big blob advertised many times is read once and let go, never held per copy (#462)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.git", .{root});
    try git(root, &.{ "init", "-q", "--bare", a });
    try fastImport(a, 1, "big", bigNoise);
    const blob = try revParse(a, "main:big");
    var counting: @import("../bench/stats.zig").Counting = .{ .child = testing.allocator };
    const gpa = counting.allocator();
    var repo = try Repo.open(gpa, testing.io, a, null, .{});
    defer repo.deinit();
    // The remote's advertisement may name one id any number of times.
    var haves: [64]Oid = @splat(blob);
    counting.resetPeak();
    var plan = try objects(gpa, &repo, &.{try revParse(a, "main")}, &haves);
    plan.deinit(gpa);
    // 64 copies of 2 MiB held would be 128 MiB.
    try testing.expect(counting.peak < 24 << 20);
}
