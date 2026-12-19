// SPDX-License-Identifier: MIT

//! Git objects (https://git-scm.com/book/en/v2/Git-Internals-Git-Objects,
//! https://git-scm.com/docs/gitformat-loose): their ids, the four kinds,
//! loose objects (`objects/xx/yyyy…`: a zlib stream of `<kind> <size>\0`
//! and the content), and what's inside commits, tags and trees.
//!
//! Everything here reads untrusted bytes: a malformed object is
//! `error.Malformed`, never a read out of bounds.
// ponytail: SHA-1 repositories only; a SHA-256 one
// (`extensions.objectFormat`) is refused by Repo.zig.

const std = @import("std");
const zui = @import("zui");
const inflate = zui.media.inflate;

/// An object's name: the SHA-1 of its header and content.
pub const Oid = [20]u8;

/// The id as 40 lowercase hex digits.
pub fn hex(oid: Oid) [40]u8 {
    return std.fmt.bytesToHex(oid, .lower);
}

/// 40 hex digits (either case) as an id; null if they aren't.
pub fn parseHex(text: []const u8) ?Oid {
    if (text.len != 40) return null;
    var oid: Oid = undefined;
    _ = std.fmt.hexToBytes(&oid, text) catch return null;
    return oid;
}

/// What an object is. The numbers are a pack's type numbers.
pub const Kind = enum(u3) {
    commit = 1,
    tree = 2,
    blob = 3,
    tag = 4,

    /// The name in a loose object's header and a tag's `type` line.
    pub fn name(k: Kind) []const u8 {
        return @tagName(k);
    }

    pub fn fromName(text: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, text);
    }
};

/// An object read: its kind and content, owned by the caller.
pub const Object = struct {
    kind: Kind,
    data: []u8,

    pub fn deinit(o: Object, gpa: std.mem.Allocator) void {
        gpa.free(o.data);
    }
};

pub const Error = error{
    /// Not an object: a bad header, a size that doesn't match, a field
    /// that doesn't read.
    Malformed,
    /// Bigger than the caller's limit.
    TooLarge,
} || std.mem.Allocator.Error;

/// The id an object of `kind` holding `data` has.
pub fn hash(kind: Kind, data: []const u8) Oid {
    var h = std.crypto.hash.Sha1.init(.{});
    var head: [32]u8 = undefined;
    h.update(std.fmt.bufPrint(&head, "{s} {d}\x00", .{ kind.name(), data.len }) catch unreachable);
    h.update(data);
    return h.finalResult();
}

/// A loose object's file, inflated: at most `limit` bytes of content.
pub fn parseLoose(gpa: std.mem.Allocator, compressed: []const u8, limit: usize) Error!Object {
    // The header is at most "commit " and 20 digits and a NUL.
    const all = inflate.zlib(gpa, compressed, limit +| 32) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
    defer gpa.free(all);
    const nul = std.mem.indexOfScalar(u8, all[0..@min(all.len, 32)], 0) orelse return error.Malformed;
    const space = std.mem.indexOfScalar(u8, all[0..nul], ' ') orelse return error.Malformed;
    const kind = Kind.fromName(all[0..space]) orelse return error.Malformed;
    const size = parseDecimal(all[space + 1 .. nul]) orelse return error.Malformed;
    if (size != all.len - nul - 1) return error.Malformed;
    if (size > limit) return error.TooLarge;
    return .{ .kind = kind, .data = try gpa.dupe(u8, all[nul + 1 ..]) };
}

/// Digits only, no leading zero but "0", within a usize.
fn parseDecimal(text: []const u8) ?usize {
    if (text.len == 0 or (text.len > 1 and text[0] == '0')) return null;
    for (text) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(usize, text, 10) catch null;
}

/// A commit's tree and parents (https://git-scm.com/docs/signature-format
/// has the header lines). The rest isn't read.
pub const Commit = struct {
    tree: Oid,
    /// The `parent` lines, in order, as they are in the commit.
    parents: Parents,

    pub const Parents = struct {
        rest: []const u8,

        pub fn next(p: *Parents) ?Oid {
            if (!std.mem.startsWith(u8, p.rest, "parent ") or p.rest.len < 48 or p.rest[47] != '\n') return null;
            const oid = parseHex(p.rest[7..47]) orelse return null;
            p.rest = p.rest[48..];
            return oid;
        }
    };

    /// The committer's time, in seconds since the epoch: the number
    /// before the time zone on the `committer` line of the header; null
    /// when there's none that reads.
    pub fn time(data: []const u8) ?i64 {
        const head_end = std.mem.indexOf(u8, data, "\n\n") orelse data.len;
        var lines = std.mem.splitScalar(u8, data[0..head_end], '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "committer ")) continue;
            const close = std.mem.lastIndexOfScalar(u8, line, '>') orelse return null;
            var it = std.mem.tokenizeScalar(u8, line[close + 1 ..], ' ');
            return std.fmt.parseInt(i64, it.next() orelse return null, 10) catch null;
        }
        return null;
    }

    pub fn parse(data: []const u8) Error!Commit {
        if (data.len < 46 or !std.mem.startsWith(u8, data, "tree ") or data[45] != '\n') return error.Malformed;
        const tree = parseHex(data[5..45]) orelse return error.Malformed;
        var c: Commit = .{ .tree = tree, .parents = .{ .rest = data[46..] } };
        // Each parent line is checked now, so `next` stopping means the end.
        var p = c.parents;
        while (p.next()) |_| {}
        if (std.mem.startsWith(u8, p.rest, "parent ")) return error.Malformed;
        c.parents.rest = data[46 .. data.len - p.rest.len];
        return c;
    }
};

/// An annotated tag's target: the object it names and its kind.
pub const Tag = struct {
    object: Oid,
    kind: Kind,

    pub fn parse(data: []const u8) Error!Tag {
        if (data.len < 48 or !std.mem.startsWith(u8, data, "object ") or data[47] != '\n') return error.Malformed;
        const object = parseHex(data[7..47]) orelse return error.Malformed;
        const rest = data[48..];
        if (!std.mem.startsWith(u8, rest, "type ")) return error.Malformed;
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.Malformed;
        const kind = Kind.fromName(rest[5..end]) orelse return error.Malformed;
        return .{ .object = object, .kind = kind };
    }
};

/// One entry of a tree: `<mode in octal> <name>\0<20-byte id>`.
pub const TreeEntry = struct {
    mode: u32,
    name: []const u8,
    oid: Oid,

    pub const Type = enum { file, executable, symlink, tree, submodule };

    /// What the mode says the entry is; null for a mode git never writes.
    pub fn kind(e: TreeEntry) ?Type {
        return switch (e.mode) {
            0o100644, 0o100664 => .file,
            0o100755 => .executable,
            0o120000 => .symlink,
            0o040000 => .tree,
            0o160000 => .submodule,
            else => null,
        };
    }
};

/// The entries of a tree, in the order stored (git sorts them).
pub const TreeIterator = struct {
    rest: []const u8,

    pub fn init(data: []const u8) TreeIterator {
        return .{ .rest = data };
    }

    /// The next entry, null at the end, `Malformed` where one doesn't
    /// read (a bad mode, an empty name, one with a `/`, a cut id).
    pub fn next(it: *TreeIterator) Error!?TreeEntry {
        if (it.rest.len == 0) return null;
        const space = std.mem.indexOfScalar(u8, it.rest[0..@min(it.rest.len, 8)], ' ') orelse return error.Malformed;
        if (space == 0) return error.Malformed;
        var mode: u32 = 0;
        for (it.rest[0..space]) |c| {
            if (c < '0' or c > '7') return error.Malformed;
            mode = mode * 8 + (c - '0');
        }
        const after = it.rest[space + 1 ..];
        const nul = std.mem.indexOfScalar(u8, after, 0) orelse return error.Malformed;
        const name = after[0..nul];
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return error.Malformed;
        if (after.len < nul + 1 + 20) return error.Malformed;
        const e: TreeEntry = .{ .mode = mode, .name = name, .oid = after[nul + 1 ..][0..20].* };
        it.rest = after[nul + 21 ..];
        return e;
    }
};

const testing = std.testing;

/// `data` as zlib, for tests writing loose objects.
pub fn zlibOf(data: []const u8) ![]u8 {
    const flate = std.compress.flate;
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 64);
    defer out.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var c = try flate.Compress.init(&out.writer, &window, .zlib, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}

test "an object's id is the SHA-1 of its header and content" {
    // `printf hello | git hash-object --stdin`
    try testing.expectEqualStrings("b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0", &hex(hash(.blob, "hello")));
    try testing.expectEqualStrings("e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", &hex(hash(.blob, "")));
    try testing.expect(parseHex("B6FC4C620B67D95F953A5C1C1230AAAB5DB5A1B0") != null);
    try testing.expect(parseHex("b6fc4c620b67d95f953a5c1c1230aaab5db5a1b") == null);
    try testing.expect(parseHex("g6fc4c620b67d95f953a5c1c1230aaab5db5a1b0") == null);
}

test "a loose object: its kind, its content, and a size that must match" {
    const z = try zlibOf("blob 5\x00hello");
    defer testing.allocator.free(z);
    const o = try parseLoose(testing.allocator, z, 1 << 20);
    defer o.deinit(testing.allocator);
    try testing.expectEqual(Kind.blob, o.kind);
    try testing.expectEqualStrings("hello", o.data);
    try testing.expectError(error.TooLarge, parseLoose(testing.allocator, z, 4));

    for ([_][]const u8{ "blob 6\x00hello", "blob 05\x00hello", "blob5\x00hello", "bolb 5\x00hello", "blob 5hello", "blob -5\x00hello", "" }) |bad| {
        const zb = try zlibOf(bad);
        defer testing.allocator.free(zb);
        try testing.expectError(error.Malformed, parseLoose(testing.allocator, zb, 1 << 20));
    }
    try testing.expectError(error.Malformed, parseLoose(testing.allocator, "not zlib", 1 << 20));
}

test "a commit's time: the committer's, not the author's; none when it doesn't read" {
    const t = "tree 0123456789012345678901234567890123456789\n" ++
        "author A <a@x> 100 +0000\n" ++
        "committer C D <c@x> 1700000000 -0130\n\nmessage\ncommitter X <x> 5 +0000\n";
    try testing.expectEqual(@as(?i64, 1700000000), Commit.time(t));
    try testing.expectEqual(@as(?i64, null), Commit.time("tree 0123456789012345678901234567890123456789\n\ncommitter X <x> 5 +0000\n"));
    try testing.expectEqual(@as(?i64, null), Commit.time("committer X <x> soon +0000\n"));
}

test "a commit's tree and parents; a tag's target" {
    const c = try Commit.parse("tree 0123456789012345678901234567890123456789\n" ++
        "parent 1111111111111111111111111111111111111111\n" ++
        "parent 2222222222222222222222222222222222222222\n" ++
        "author A <a@example.com> 1 +0000\n\nmessage\nparent 3333333333333333333333333333333333333333\n");
    try testing.expectEqualStrings("0123456789012345678901234567890123456789", &hex(c.tree));
    var p = c.parents;
    try testing.expectEqualStrings("1111111111111111111111111111111111111111", &hex(p.next().?));
    try testing.expectEqualStrings("2222222222222222222222222222222222222222", &hex(p.next().?));
    try testing.expect(p.next() == null);
    try testing.expectError(error.Malformed, Commit.parse("tree 01234\n"));
    try testing.expectError(error.Malformed, Commit.parse("tree 0123456789012345678901234567890123456789\nparent 12\n"));

    const t = try Tag.parse("object 0123456789012345678901234567890123456789\ntype commit\ntag v1\n");
    try testing.expectEqual(Kind.commit, t.kind);
    try testing.expectError(error.Malformed, Tag.parse("object 0123456789012345678901234567890123456789\ntype rock\n"));
}

test "a tree's entries, and trees that don't read" {
    const id: [20]u8 = @splat(0xab);
    const data = "100644 a.txt\x00" ++ id ++ "40000 src\x00" ++ id ++ "120000 link\x00" ++ id;
    var it: TreeIterator = .init(data);
    const a = (try it.next()).?;
    try testing.expectEqualStrings("a.txt", a.name);
    try testing.expectEqual(TreeEntry.Type.file, a.kind().?);
    try testing.expectEqual(TreeEntry.Type.tree, (try it.next()).?.kind().?);
    try testing.expectEqual(TreeEntry.Type.symlink, (try it.next()).?.kind().?);
    try testing.expect(try it.next() == null);

    for ([_][]const u8{ "100644 a\x00" ++ id[0..19], "100648 a\x00" ++ id, " a\x00" ++ id, "100644 \x00" ++ id, "100644 a/b\x00" ++ id, "100644 a" }) |bad| {
        var b: TreeIterator = .init(bad);
        try testing.expectError(error.Malformed, b.next());
    }
}
