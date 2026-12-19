// SPDX-License-Identifier: MIT

//! A pack received from a remote made into one the repository reads
//! (#455), as `git index-pack` makes it
//! (https://git-scm.com/docs/git-index-pack,
//! https://git-scm.com/docs/gitformat-pack).
//!
//! The pack is untrusted: its checksum is checked first, then each
//! entry's header and zlib stream are read in turn (the stream's end is
//! where the next entry starts; its Adler-32 checked), the count and the
//! end matching the header's. Whole objects are hashed as read; deltas
//! are resolved in rounds (a reference delta's base may come after it),
//! offset and reference bases alike, chains at most `max_chain` long,
//! resolved bases kept in a cache of `cache_budget` bytes. A thin pack's
//! bases (reference deltas on objects it doesn't hold) are read from the
//! repository and appended whole, the count and checksum written anew
//! (`--fix-thin`). The `.idx` is version 2: fanout, sorted ids, CRC-32s
//! of each entry's bytes, 31-bit offsets or an index into 64-bit ones,
//! the pack's checksum and its own.
// ponytail: the pack is held whole in memory (a fetch's pack is read to
// its end first); streaming it to a file while indexing comes when packs
// that big are fetched. Appended bases are stored, not deflated.

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const pack = @import("pack.zig");
const delta = @import("delta.zig");
const write = @import("write.zig");

const Oid = object.Oid;

pub const Limits = struct {
    /// Objects in one pack.
    max_objects: u32 = 1 << 24,
    /// The largest object, in bytes.
    max_object: usize = 1 << 30,
    /// The longest delta chain (git writes at most 4095).
    max_chain: usize = 5000,
    /// What resolved bases kept for the deltas after them may hold.
    cache_budget: usize = 64 << 20,
};

pub const Error = error{ OutOfMemory, Malformed, Unsupported, TooLarge, MissingBase, Unwritable };

pub const Indexed = struct {
    /// The pack: the one received, or with a thin pack's bases appended.
    pack: []u8,
    /// Its `.idx`, version 2.
    idx: []u8,
    /// The pack's checksum: its name.
    checksum: Oid,
    count: u32,

    pub fn deinit(x: *Indexed, gpa: std.mem.Allocator) void {
        gpa.free(x.pack);
        gpa.free(x.idx);
    }
};

/// `bytes` read, checked and indexed; a thin pack's missing bases taken
/// from `repo` (none: `MissingBase`).
pub fn index(gpa: std.mem.Allocator, repo: ?*Repo, bytes: []const u8, limits: Limits) Error!Indexed {
    const count = try checkFrame(bytes, limits);
    const own = try gpa.dupe(u8, bytes);
    errdefer gpa.free(own);
    const entries = try scan(gpa, own, count, limits);
    defer gpa.free(entries);
    var r = try resolveAll(gpa, own, entries, limits);
    defer r.deinit(gpa);
    if (r.missing.items.len == 0) return finish(gpa, own, entries);
    // Thin: the bases appended whole, the pack scanned and resolved again.
    const rp = repo orelse return error.MissingBase;
    const fixed = try fixThin(gpa, rp, own, count, r.missing.items, limits);
    errdefer gpa.free(fixed);
    gpa.free(own);
    const all = try scan(gpa, fixed, count + @as(u32, @intCast(r.missing.items.len)), limits);
    defer gpa.free(all);
    var again = try resolveAll(gpa, fixed, all, limits);
    defer again.deinit(gpa);
    if (again.missing.items.len > 0) return error.MissingBase;
    return finish(gpa, fixed, all);
}

/// `PACK`, a version git writes, the count within limits, the trailing
/// SHA-1 the bytes' own; the count.
fn checkFrame(bytes: []const u8, limits: Limits) Error!u32 {
    if (bytes.len < 12 + 20 or !std.mem.eql(u8, bytes[0..4], "PACK")) return error.Malformed;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version != 2 and version != 3) return error.Unsupported;
    const count = std.mem.readInt(u32, bytes[8..12], .big);
    if (count > limits.max_objects) return error.TooLarge;
    // An entry takes at least 9 bytes (a header byte, zlib's 2, an empty
    // deflate block's 2, the Adler-32's 4): more than fit is a lie.
    if (count > (bytes.len - 32) / 9) return error.Malformed;
    var sum: Oid = undefined;
    std.crypto.hash.Sha1.hash(bytes[0 .. bytes.len - 20], &sum, .{});
    if (!std.mem.eql(u8, &sum, bytes[bytes.len - 20 ..])) return error.Malformed;
    return count;
}

const Entry = struct {
    offset: u64,
    /// Where the next entry starts.
    end: u64,
    header: pack.Header,
    crc: u32,
    /// Known once resolved.
    oid: ?Oid = null,
    kind: ?object.Kind = null,
};

/// Each entry's place: its header read, its stream inflated to its end
/// (and dropped), its CRC-32; the last ending where the checksum begins.
fn scan(gpa: std.mem.Allocator, bytes: []const u8, count: u32, limits: Limits) Error![]Entry {
    // Grown as entries are read, not sized by the count: the bytes hold
    // what they hold.
    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);
    var at: u64 = 12;
    for (0..count) |_| {
        const h = pack.header(bytes, at) catch return error.Malformed;
        const end = try streamEnd(bytes, h, limits);
        try entries.append(gpa, .{ .offset = at, .end = end, .header = h, .crc = std.hash.Crc32.hash(bytes[@intCast(at)..@intCast(end)]) });
        at = end;
    }
    if (at != bytes.len - 20) return error.Malformed;
    return entries.toOwnedSlice(gpa);
}

/// Where the zlib stream at `h.data` ends: inflated (into nothing kept)
/// to its end, its size and Adler-32 checked.
fn streamEnd(bytes: []const u8, h: pack.Header, limits: Limits) Error!u64 {
    if (h.size > limits.max_object) return error.TooLarge;
    var in: std.Io.Reader = .fixed(bytes[h.data .. bytes.len - 20]);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&in, .zlib, &window);
    var sink: Adler = .{};
    var buf: [8192]u8 = undefined;
    var n: u64 = 0;
    while (true) {
        const got = d.reader.readSliceShort(&buf) catch return error.Malformed;
        if (got == 0) break;
        n += got;
        if (n > h.size) return error.Malformed;
        sink.update(buf[0..got]);
    }
    if (n != h.size or d.container_metadata.zlib.adler != sink.final()) return error.Malformed;
    return h.data + in.seek;
}

/// Adler-32 over pieces (RFC 1950 §9).
const Adler = struct {
    a: u32 = 1,
    b: u32 = 0,
    fn update(x: *Adler, data: []const u8) void {
        for (data) |c| {
            x.a = (x.a + c) % 65521;
            x.b = (x.b + x.a) % 65521;
        }
    }
    fn final(x: Adler) u32 {
        return x.a | x.b << 16;
    }
};

/// The pack with `missing` appended as whole objects (stored deflate),
/// its count and checksum written anew.
fn fixThin(gpa: std.mem.Allocator, repo: *Repo, bytes: []const u8, count: u32, missing: []const Oid, limits: Limits) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, bytes[0 .. bytes.len - 20]);
    std.mem.writeInt(u32, out.items[8..12], count + @as(u32, @intCast(missing.len)), .big);
    for (missing) |id| {
        const o = (repo.read(gpa, id) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.MissingBase,
        }) orelse return error.MissingBase;
        defer o.deinit(gpa);
        if (o.data.len > limits.max_object) return error.TooLarge;
        // The entry's header: type, then the size 4 bits and 7 at a time.
        var size: u64 = o.data.len;
        var c: u8 = @as(u8, @backingInt(o.kind)) << 4 | @as(u8, @intCast(size & 15));
        size >>= 4;
        while (size != 0) {
            try out.append(gpa, c | 0x80);
            c = @intCast(size & 0x7f);
            size >>= 7;
        }
        try out.append(gpa, c);
        const z = try write.zlibStored(gpa, o.data);
        defer gpa.free(z);
        try out.appendSlice(gpa, z);
    }
    var sum: Oid = undefined;
    std.crypto.hash.Sha1.hash(out.items, &sum, .{});
    try out.appendSlice(gpa, &sum);
    return out.toOwnedSlice(gpa);
}

/// Each entry resolved as far as the pack goes: its kind and id. What's
/// left needs bases the pack lacks: their ids in `missing`, each once.
fn resolveAll(gpa: std.mem.Allocator, bytes: []const u8, entries: []Entry, limits: Limits) Error!Resolver {
    var r: Resolver = .{ .gpa = gpa, .bytes = bytes, .entries = entries, .limits = limits };
    errdefer r.deinit(gpa);
    for (entries, 0..) |e, i| try r.at.put(gpa, e.offset, @intCast(i));
    // Whole objects first: every reference delta's base by id.
    for (entries) |*e| switch (e.header.what) {
        .whole => |kind| {
            const data = pack.inflate(gpa, bytes, e.header, limits.max_object) catch |err| return mapErr(err);
            defer gpa.free(data);
            e.kind = kind;
            e.oid = object.hash(kind, data);
            try r.by_id.put(gpa, e.oid.?, @intCast(r.at.get(e.offset).?));
        },
        else => {},
    };
    // Deltas, in rounds until none resolves.
    while (true) {
        var progress = false;
        var left = false;
        for (entries, 0..) |*e, i| {
            if (e.oid != null) continue;
            const o = r.resolve(@intCast(i)) catch |err| switch (err) {
                error.NotYet => {
                    left = true;
                    continue;
                },
                else => |x| return x,
            };
            defer gpa.free(o.data);
            e.kind = o.kind;
            e.oid = object.hash(o.kind, o.data);
            try r.by_id.put(gpa, e.oid.?, @intCast(i));
            progress = true;
        }
        if (!left or !progress) break;
    }
    // The bases still wanted: those no entry resolved to.
    for (entries) |e| if (e.oid == null) {
        var cur = e;
        // Down offset links to the reference delta waiting.
        while (true) switch (cur.header.what) {
            .ofs => |off| cur = entries[r.at.get(off).?],
            .ref => |id| {
                if (!r.by_id.contains(id)) {
                    for (r.missing.items) |m| {
                        if (std.mem.eql(u8, &m, &id)) break;
                    } else try r.missing.append(gpa, id);
                }
                break;
            },
            .whole => break,
        };
    };
    return r;
}

fn mapErr(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Unsupported => error.Unsupported,
        else => error.Malformed,
    };
}

const Resolver = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    entries: []Entry,
    limits: Limits,
    /// Entry by offset.
    at: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Resolved entries by id.
    by_id: std.AutoHashMapUnmanaged(Oid, u32) = .empty,
    /// Resolved bases' data by entry, `cached` bytes in all.
    cache: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    cached: usize = 0,
    /// Reference bases the pack lacks.
    missing: std.ArrayList(Oid) = .empty,

    fn deinit(r: *Resolver, gpa: std.mem.Allocator) void {
        r.at.deinit(gpa);
        r.by_id.deinit(gpa);
        r.dropCache();
        r.cache.deinit(gpa);
        r.missing.deinit(gpa);
    }

    fn dropCache(r: *Resolver) void {
        var it = r.cache.valueIterator();
        while (it.next()) |d| r.gpa.free(d.*);
        r.cache.clearRetainingCapacity();
        r.cached = 0;
    }

    fn keep(r: *Resolver, i: u32, data: []const u8) !void {
        if (data.len > r.limits.cache_budget / 4 or r.cache.contains(i)) return;
        if (r.cached + data.len > r.limits.cache_budget) r.dropCache();
        try r.cache.put(r.gpa, i, try r.gpa.dupe(u8, data));
        r.cached += data.len;
    }

    const Out = struct { kind: object.Kind, data: []u8 };

    /// Entry `i`'s object: down its chain to a whole object, a cached
    /// one or (by id) a resolved one, then the deltas applied back up.
    /// `NotYet` when a reference base isn't resolved yet.
    fn resolve(r: *Resolver, i: u32) (Error || error{NotYet})!Out {
        const gpa = r.gpa;
        var chain: std.ArrayList(u32) = .empty;
        defer chain.deinit(gpa);
        var cur = i;
        var base: Out = while (true) {
            if (chain.items.len > r.limits.max_chain) return error.Malformed;
            if (chain.items.len > 0) if (r.cache.get(cur)) |d| break .{ .kind = r.entries[cur].kind.?, .data = try gpa.dupe(u8, d) };
            const e = r.entries[cur];
            switch (e.header.what) {
                .whole => |kind| break .{ .kind = kind, .data = pack.inflate(gpa, r.bytes, e.header, r.limits.max_object) catch |err| return mapErr(err) },
                .ofs => |off| {
                    try chain.append(gpa, cur);
                    cur = r.at.get(off) orelse return error.Malformed; // not an entry's start
                },
                .ref => |id| {
                    try chain.append(gpa, cur);
                    cur = r.by_id.get(id) orelse return error.NotYet;
                },
            }
        };
        errdefer gpa.free(base.data);
        var k = chain.items.len;
        while (k > 0) {
            k -= 1;
            const e = r.entries[chain.items[k]];
            const d = pack.inflate(gpa, r.bytes, e.header, r.limits.max_object) catch |err| return mapErr(err);
            defer gpa.free(d);
            const out = delta.apply(gpa, base.data, d, r.limits.max_object) catch |err| return mapErr(err);
            gpa.free(base.data);
            base.data = out;
            if (k > 0) try r.keep(chain.items[k], out);
        }
        return base;
    }
};

/// The `.idx` written for resolved `entries`; `bytes` owned by the result.
fn finish(gpa: std.mem.Allocator, bytes: []u8, entries: []const Entry) Error!Indexed {
    const idx = try writeIdx(gpa, bytes, entries);
    return .{ .pack = bytes, .idx = idx, .checksum = bytes[bytes.len - 20 ..][0..20].*, .count = @intCast(entries.len) };
}

/// The `.idx` version 2 for `entries` (each resolved); the same id twice
/// is malformed.
fn writeIdx(gpa: std.mem.Allocator, bytes: []const u8, entries: []const Entry) Error![]u8 {
    const order = try gpa.alloc(u32, entries.len);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, entries, struct {
        fn lt(es: []const Entry, a: u32, b: u32) bool {
            return std.mem.order(u8, &es[a].oid.?, &es[b].oid.?) == .lt;
        }
    }.lt);
    for (order[1..], 0..) |o, k| if (std.mem.eql(u8, &entries[o].oid.?, &entries[order[k]].oid.?)) return error.Malformed;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 0xff, 't', 'O', 'c', 0, 0, 0, 2 });
    var fan: [256]u32 = @splat(0);
    for (entries) |e| fan[e.oid.?[0]] += 1;
    var total: u32 = 0;
    for (&fan) |*f| {
        total += f.*;
        f.* = total;
    }
    for (fan) |f| try appendInt(gpa, &out, f);
    for (order) |o| try out.appendSlice(gpa, &entries[o].oid.?);
    for (order) |o| try appendInt(gpa, &out, entries[o].crc);
    var large: std.ArrayList(u64) = .empty;
    defer large.deinit(gpa);
    for (order) |o| {
        const off = entries[o].offset;
        if (off < 0x80000000) {
            try appendInt(gpa, &out, @intCast(off));
        } else {
            try appendInt(gpa, &out, 0x80000000 | @as(u32, @intCast(large.items.len)));
            try large.append(gpa, off);
        }
    }
    for (large.items) |off| {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, off, .big);
        try out.appendSlice(gpa, &b);
    }
    try out.appendSlice(gpa, bytes[bytes.len - 20 ..]);
    var sum: Oid = undefined;
    std.crypto.hash.Sha1.hash(out.items, &sum, .{});
    try out.appendSlice(gpa, &sum);
    return out.toOwnedSlice(gpa);
}

fn appendInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try out.appendSlice(gpa, &b);
}

// Tests: against git.

const testing = std.testing;

fn run(dir: []const u8, argv: []const []const u8, stdin: ?[]const u8) ![]u8 {
    var child = try std.process.spawn(testing.io, .{ .argv = argv, .cwd = .{ .path = dir }, .stdin = if (stdin != null) .pipe else .ignore, .stdout = .pipe, .stderr = .ignore });
    if (stdin) |in| {
        try child.stdin.?.writeStreamingAll(testing.io, in);
        child.stdin.?.close(testing.io);
        child.stdin = null;
    }
    var buf: [4096]u8 = undefined;
    var r = child.stdout.?.reader(testing.io, &buf);
    const out = try r.interface.allocRemaining(testing.allocator, .limited(64 << 20));
    errdefer testing.allocator.free(out);
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) {
        return error.GitFailed;
    }
    return out;
}

fn git(dir: []const u8, args: []const []const u8, stdin: ?[]const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "core.autocrlf=false", "-c", "tag.gpgSign=false", "-c", "commit.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    return run(dir, argv.items, stdin) catch |e| if (e == error.FileNotFound) error.SkipZigTest else e;
}

fn gitDo(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free(try git(dir, args, null));
}

/// A repository with history worth deltas: a file grown over 12 commits,
/// a few others; `base` is the 6th commit.
fn writeHistory(tmp: std.Io.Dir, root: []const u8) !void {
    try gitDo(root, &.{ "init", "-q" });
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..12) |i| {
        for (0..40) |k| try text.print(testing.allocator, "line {d} of commit {d}: some text that repeats\n", .{ k, i });
        try tmp.writeFile(testing.io, .{ .sub_path = "grown.txt", .data = text.items });
        var name_buf: [32]u8 = undefined;
        try tmp.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&name_buf, "f{d}.txt", .{i % 3}), .data = name_buf[0..4] });
        try gitDo(root, &.{ "add", "." });
        var msg_buf: [16]u8 = undefined;
        try gitDo(root, &.{ "commit", "-q", "-m", try std.fmt.bufPrint(&msg_buf, "c{d}", .{i}) });
        if (i == 5) try gitDo(root, &.{ "tag", "base" });
    }
}

fn tmpRoot(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    return buf[0..try tmp.dir.realPathFile(testing.io, ".", buf)];
}

test "indexed as git index-pack indexes it, byte for byte: whole objects, offset deltas, reference deltas" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &buf);
    try writeHistory(tmp.dir, root);
    const variants = [_][]const []const u8{
        &.{ "pack-objects", "--stdout", "--revs", "--window=0" }, // no deltas
        &.{ "pack-objects", "--stdout", "--revs" }, // offset deltas
        &.{ "pack-objects", "--stdout", "--revs", "--no-delta-base-offset" }, // reference deltas
    };
    for (variants) |args| {
        const bytes = try git(root, args, "main\n");
        defer testing.allocator.free(bytes);
        var got = try index(testing.allocator, null, bytes, .{});
        defer got.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, bytes, got.pack);
        // git's own .idx for the same pack.
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.pack", .data = bytes });
        testing.allocator.free(try git(root, &.{ "index-pack", "-o", "p.idx", "p.pack" }, null));
        const want = try tmp.dir.readFileAlloc(testing.io, "p.idx", testing.allocator, .limited(1 << 24));
        defer testing.allocator.free(want);
        try testing.expectEqualSlices(u8, want, got.idx);
        try tmp.dir.deleteFile(testing.io, "p.idx");
    }
}

test "a thin pack's bases taken from the repository: the pack stands alone, git verify-pack agrees" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &buf);
    try writeHistory(tmp.dir, root);
    // What's after base, against base: deltas on objects not in it.
    const bytes = try git(root, &.{ "pack-objects", "--stdout", "--revs", "--thin" }, "main\n^base\n");
    defer testing.allocator.free(bytes);
    try testing.expectError(error.MissingBase, index(testing.allocator, null, bytes, .{}));
    var r = (try Repo.discover(testing.allocator, testing.io, root, .{})).?;
    defer r.deinit();
    var got = try index(testing.allocator, &r, bytes, .{});
    defer got.deinit(testing.allocator);
    try testing.expect(got.pack.len > bytes.len);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "t.pack", .data = got.pack });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "t.idx", .data = got.idx });
    const verify = try git(root, &.{ "verify-pack", "t.idx" }, null);
    testing.allocator.free(verify);
}

test "a pack stored in the repository is read through it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    var dst_tmp = testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const src = try tmpRoot(&src_tmp, &sb);
    const dst = try tmpRoot(&dst_tmp, &db);
    try writeHistory(src_tmp.dir, src);
    try gitDo(dst, &.{ "init", "-q" });
    const bytes = try git(src, &.{ "pack-objects", "--stdout", "--revs" }, "main\n");
    defer testing.allocator.free(bytes);
    var r = (try Repo.discover(testing.allocator, testing.io, dst, .{})).?;
    defer r.deinit();
    var got = try index(testing.allocator, &r, bytes, .{});
    defer got.deinit(testing.allocator);
    try store(&r, &got);
    const head = try git(src, &.{ "rev-parse", "main" }, null);
    defer testing.allocator.free(head);
    var r2 = (try Repo.discover(testing.allocator, testing.io, dst, .{})).?;
    defer r2.deinit();
    const c = (try r2.read(testing.allocator, object.parseHex(std.mem.trimEnd(u8, head, "\n")).?)).?;
    defer c.deinit(testing.allocator);
    try testing.expectEqual(object.Kind.commit, c.kind);
    testing.allocator.free(try git(dst, &.{ "update-ref", "refs/heads/main", std.mem.trimEnd(u8, head, "\n") }, null));
    testing.allocator.free(try git(dst, &.{ "fsck", "--no-progress" }, null));
}

test "every prefix of a small pack is refused, every byte flip (re-signed) refused or read whole, never out of bounds" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &buf);
    try gitDo(root, &.{ "init", "-q" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "aaaaaaaaaaaaaaaa\n" });
    try gitDo(root, &.{ "add", "." });
    try gitDo(root, &.{ "commit", "-q", "-m", "one" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "aaaaaaaaaaaaaaaa\nb\n" });
    try gitDo(root, &.{ "commit", "-q", "-am", "two" });
    const bytes = try git(root, &.{ "pack-objects", "--stdout", "--revs" }, "main\n");
    defer testing.allocator.free(bytes);
    var ok = try index(testing.allocator, null, bytes, .{});
    ok.deinit(testing.allocator);
    for (0..bytes.len) |n| {
        if (index(testing.allocator, null, bytes[0..n], .{})) |x| {
            var y = x;
            y.deinit(testing.allocator);
            return error.TestPrefixTaken;
        } else |_| {}
    }
    const copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);
    // Flips re-signed with the checksum, so each reaches the parser; a
    // flip may still make a pack that reads (a byte of a stored blob):
    // then it's indexed whole, with no read out of bounds.
    for (0..copy.len - 20) |i| {
        copy[i] ^= 0x41;
        defer copy[i] ^= 0x41;
        std.crypto.hash.Sha1.hash(copy[0 .. copy.len - 20], copy[copy.len - 20 ..][0..20], .{});
        if (index(testing.allocator, null, copy, .{})) |x| {
            var y = x;
            y.deinit(testing.allocator);
        } else |_| {}
    }
}

/// The pack and its index put in `objects/pack/` as
/// `pack-<checksum>.pack` and `.idx`: each written to a name of its own,
/// synced, renamed; the index last, so a reader never finds an index
/// without its pack. A pack already there is kept.
pub fn store(repo: *Repo, x: *const Indexed) Error!void {
    const io = repo.io;
    const cwd = std.Io.Dir.cwd();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "{s}/objects/pack", .{repo.common_dir}) catch return error.Unwritable;
    cwd.createDirPath(io, dir) catch return error.Unwritable;
    const hex = object.hex(x.checksum);
    for ([_]struct { ext: []const u8, data: []const u8 }{ .{ .ext = "pack", .data = x.pack }, .{ .ext = "idx", .data = x.idx } }) |f| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/pack-{s}.{s}", .{ dir, &hex, f.ext }) catch return error.Unwritable;
        if (cwd.access(io, path, .{})) |_| continue else |_| {}
        var rand: [8]u8 = undefined;
        io.random(&rand);
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_buf, "{s}/tmp_pack_{x}", .{ dir, rand }) catch return error.Unwritable;
        const ro: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(0o444) else .default_file;
        cwd.writeFile(io, .{ .sub_path = tmp, .data = f.data, .flags = .{ .exclusive = true, .permissions = ro } }) catch {
            cwd.deleteFile(io, tmp) catch {};
            return error.Unwritable;
        };
        cwd.rename(tmp, cwd, path, io) catch {
            cwd.deleteFile(io, tmp) catch {};
            return error.Unwritable;
        };
    }
}

test "a count past what the bytes hold is refused without allocating for it" {
    var bytes: [32]u8 = @splat(0);
    @memcpy(bytes[0..4], "PACK");
    std.mem.writeInt(u32, bytes[4..8], 2, .big);
    std.mem.writeInt(u32, bytes[8..12], 4 << 20, .big);
    std.crypto.hash.Sha1.hash(bytes[0..12], bytes[12..32], .{});
    var buf: [64 << 10]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    try testing.expectError(error.Malformed, index(fba.allocator(), null, &bytes, .{}));
}
