// SPDX-License-Identifier: MIT

//! A plugin's archive (#98): a `.tar.gz` as the plugins repo's
//! `tools/package.sh` makes it (`tar -czf`, GNU format, one folder named
//! for the plugin at its top), read and unpacked defensively.
//!
//! gzip is RFC 1952: its header, a DEFLATE stream through zui's inflate
//! (within a limit: no decompression bomb), its CRC-32 and size checked.
//! tar is POSIX ustar with GNU's long names (`L` entries); the headers are
//! checked (their checksums, octal fields) and only regular files and
//! folders are taken: links, devices, FIFOs and anything else refuse the
//! archive, so nothing unpacked can lead out of its folder. Paths are
//! relative, without `..`, `.` or empty parts, and under the one folder at
//! the top. Entries and bytes are bounded.

const std = @import("std");
const zui = @import("zui");

/// The archive as downloaded, at most.
pub const max_archive = 64 * 1024 * 1024;
/// Its contents unpacked, at most.
pub const max_unpacked = 128 * 1024 * 1024;
/// Entries, at most.
pub const max_entries = 4096;
/// A path, at most.
pub const max_path = 1024;

pub const Error = error{
    /// Not a gzip or tar stream, or a header that doesn't add up.
    Malformed,
    /// Cut short.
    Truncated,
    /// Past a limit above.
    TooLarge,
    /// A link, device or other entry swala doesn't unpack.
    Unsupported,
    /// A path that is absolute, has `..`, or isn't under the top folder.
    Outside,
    OutOfMemory,
};

pub const Entry = struct {
    /// Relative to the top folder (`queries/highlights.scm`); folders too.
    path: []const u8,
    kind: enum { file, dir },
    /// A file's bytes, in the unpacked tar.
    data: []const u8 = "",
    /// Any execute bit set in the archive.
    executable: bool = false,
};

pub const Archive = struct {
    /// The tar, unpacked; entries point into it.
    tar: []u8,
    /// The folder at the top (the plugin's id, as packed).
    top: []const u8,
    entries: []const Entry,
    /// Names joined from a POSIX `prefix` and `name`; entries point into
    /// them.
    names: []const []u8 = &.{},

    /// Whether it brings a `bin/` of its own.
    pub fn hasBin(a: *const Archive) bool {
        for (a.entries) |e| if (std.mem.eql(u8, e.path, "bin") or std.mem.startsWith(u8, e.path, "bin/")) return true;
        return false;
    }

    pub fn deinit(a: *Archive, gpa: std.mem.Allocator) void {
        for (a.names) |n| gpa.free(n);
        gpa.free(a.names);
        gpa.free(a.entries);
        gpa.free(a.tar);
    }
};

/// How much an archive may hold: a plugin's (`read`), or a language
/// server's package (`server_limits`, #359).
pub const Limits = struct {
    /// The archive's bytes.
    archive: usize = max_archive,
    /// Its files' bytes, unpacked.
    unpacked: u64 = max_unpacked,
    /// Its files and folders.
    entries: usize = max_entries,
    /// Links (symbolic and hard) passed over, never written (#604: a
    /// JRE's `legal/` license copies); false: refused.
    skip_links: bool = false,
};

/// A language server's package (an npm tarball, #359): a download as
/// large as a manifest may pin, pyright's 5,400 files with room over.
pub const server_limits: Limits = .{ .archive = 512 << 20, .unpacked = 1 << 30, .entries = 1 << 16 };

/// The archive in `gz`, read and checked; nothing is written.
pub fn read(gpa: std.mem.Allocator, gz: []const u8) Error!Archive {
    return readWith(gpa, gz, .{});
}

/// `read` within `limits`.
pub fn readWith(gpa: std.mem.Allocator, gz: []const u8, limits: Limits) Error!Archive {
    if (gz.len > limits.archive) return error.TooLarge;
    const tar = try gunzipAtMost(gpa, gz, @intCast(@min(limits.unpacked + (limits.entries + 2) * 1024, std.math.maxInt(usize))));
    errdefer gpa.free(tar);
    var top: ?[]const u8 = null;
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    const entries = try parse(gpa, tar, &top, limits, &names);
    errdefer gpa.free(entries);
    return .{ .tar = tar, .top = top orelse "", .entries = entries, .names = try names.toOwnedSlice(gpa) };
}

/// Writes the archive's entries into `dir`, which should be new and empty:
/// files in `bin/` keep their execute bit, every other file and folder
/// gets the defaults. The paths were checked by `read`; nothing in an
/// archive is a link, so nothing written lands outside `dir`.
pub fn unpack(a: *const Archive, io: std.Io, dir: std.Io.Dir) !void {
    return unpackWith(a, io, dir, .{});
}

pub const UnpackOptions = struct {
    /// Which files keep an execute bit the archive gives them: a
    /// plugin's in `bin/` only; a server's package (#359) anywhere, as
    /// its own programs may be deep in it.
    executables: enum { bin, anywhere } = .bin,
    /// A file made executable whatever the archive says: a server's
    /// program, a script `bin/<name>` links to.
    program: []const u8 = "",
};

/// `unpack`, with `o`.
pub fn unpackWith(a: *const Archive, io: std.Io, dir: std.Io.Dir, o: UnpackOptions) !void {
    for (a.entries) |e| switch (e.kind) {
        .dir => try dir.createDirPath(io, e.path),
        .file => {
            if (std.fs.path.dirname(e.path)) |parent| try dir.createDirPath(io, parent);
            const exec = (e.executable and (o.executables == .anywhere or std.mem.startsWith(u8, e.path, "bin/"))) or
                (o.program.len > 0 and std.mem.eql(u8, e.path, o.program));
            try dir.writeFile(io, .{
                .sub_path = e.path,
                .data = e.data,
                .flags = .{ .exclusive = true, .permissions = if (exec) .executable_file else .default_file },
            });
        },
    };
}

/// `gunzip` with its own limit on the bytes unpacked (#99's downloads).
pub fn gunzipAtMost(gpa: std.mem.Allocator, gz: []const u8, limit: usize) Error![]u8 {
    if (gz.len < 18) return error.Truncated;
    if (gz[0] != 0x1f or gz[1] != 0x8b or gz[2] != 8) return error.Malformed;
    const flg = gz[3];
    if (flg & 0xe0 != 0) return error.Malformed;
    var i: usize = 10;
    if (flg & 4 != 0) { // FEXTRA
        if (gz.len < i + 2) return error.Truncated;
        i += 2 + std.mem.readInt(u16, gz[i..][0..2], .little);
    }
    inline for (.{ 8, 16 }) |bit| if (flg & bit != 0) { // FNAME, FCOMMENT
        const end = std.mem.indexOfScalarPos(u8, gz, @min(i, gz.len), 0) orelse return error.Truncated;
        i = end + 1;
    };
    if (flg & 2 != 0) i += 2; // FHCRC
    if (i + 8 > gz.len) return error.Truncated;
    const out = zui.media.inflate.inflate(gpa, gz[i .. gz.len - 8], limit) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.Truncated => error.Truncated,
        else => error.Malformed,
    };
    errdefer gpa.free(out);
    const crc = std.mem.readInt(u32, gz[gz.len - 8 ..][0..4], .little);
    const size = std.mem.readInt(u32, gz[gz.len - 4 ..][0..4], .little);
    if (std.hash.Crc32.hash(out) != crc or @as(u32, @truncate(out.len)) != size) return error.Malformed;
    return out;
}

/// The tar's entries, checked; `top` the folder they're all under.
fn parse(gpa: std.mem.Allocator, tar: []const u8, top: *?[]const u8, limits: Limits, names: *std.ArrayList([]u8)) Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(gpa);
    var long: ?[]const u8 = null;
    var at: usize = 0;
    var total: u64 = 0;
    while (true) {
        if (at + 512 > tar.len) return error.Truncated;
        const h = tar[at..][0..512];
        at += 512;
        // Two zero blocks end it; one is enough to stop.
        if (std.mem.allEqual(u8, h, 0)) break;
        if (!checksumOk(h)) return error.Malformed;
        const size = try octal(h[124..136]);
        if (size > limits.unpacked) return error.TooLarge;
        const padded = std.mem.alignForward(u64, size, 512);
        if (padded > tar.len - at) return error.Truncated;
        const data = tar[at..][0..@intCast(size)];
        at += @intCast(padded);
        const kind = h[156];
        if (kind == 'L') { // GNU long name: the next entry's
            if (long != null or size > max_path + 1) return error.Malformed; // and its NUL
            long = std.mem.sliceTo(data, 0);
            continue;
        }
        const name = long orelse try headerName(gpa, h, names);
        long = null;
        const entry_kind: @FieldType(Entry, "kind") = switch (kind) {
            '0', 0 => .file,
            '5' => .dir,
            '1', '2' => if (limits.skip_links) continue else return error.Unsupported,
            else => return error.Unsupported,
        };
        if (out.items.len == limits.entries) return error.TooLarge;
        total += size;
        if (total > limits.unpacked) return error.TooLarge;
        const rel = try within(name, top);
        if (rel.len == 0) {
            if (entry_kind != .dir) return error.Outside;
            continue; // the top folder itself
        }
        const mode = try octal(h[100..108]);
        try out.append(gpa, .{ .path = rel, .kind = entry_kind, .data = data, .executable = mode & 0o111 != 0 });
    }
    if (long != null) return error.Malformed;
    if (top.* == null) return error.Malformed; // nothing in it
    return out.toOwnedSlice(gpa);
}

/// The bytes of the regular file at `want` in `tar` (a path as tar wrote
/// it, `./` aside), or null when there's none. Other entries (links,
/// folders, devices) are passed over, never written: nothing in the tar
/// leads anywhere. Headers are checked as `read` checks them.
pub fn tarFile(tar: []const u8, want: []const u8) Error!?[]const u8 {
    var long: ?[]const u8 = null;
    var at: usize = 0;
    var seen: usize = 0;
    while (true) {
        if (at + 512 > tar.len) return error.Truncated;
        const h = tar[at..][0..512];
        at += 512;
        if (std.mem.allEqual(u8, h, 0)) return null;
        if (!checksumOk(h)) return error.Malformed;
        seen += 1;
        if (seen > max_entries * 16) return error.TooLarge;
        const size = try octal(h[124..136]);
        const padded = std.mem.alignForward(u64, size, 512);
        if (padded > tar.len - at) return error.Truncated;
        const data = tar[at..][0..@intCast(size)];
        at += @intCast(padded);
        const kind = h[156];
        if (kind == 'L') {
            if (long != null or size > max_path + 1) return error.Malformed;
            long = std.mem.sliceTo(data, 0);
            continue;
        }
        // A POSIX `prefix/name` matched in place (`read` refuses it,
        // the plugin package's stricter rule; a download's tar is only
        // searched for one file).
        const prefix: []const u8 = if (long == null and std.mem.eql(u8, h[257..263], "ustar\x00")) std.mem.sliceTo(h[345..500], 0) else "";
        const name = long orelse std.mem.sliceTo(h[0..100], 0);
        long = null;
        if (kind != '0' and kind != 0) continue;
        if (prefix.len == 0) {
            const bare = if (std.mem.startsWith(u8, name, "./")) name[2..] else name;
            if (std.mem.eql(u8, bare, want)) return data;
        } else {
            const p = if (std.mem.startsWith(u8, prefix, "./")) prefix[2..] else prefix;
            if (want.len == p.len + 1 + name.len and std.mem.startsWith(u8, want, p) and want[p.len] == '/' and std.mem.endsWith(u8, want, name)) return data;
        }
    }
}

/// A ustar header's name: `prefix/name`, the prefix only with the magic
/// (POSIX's, as npm writes paths past 100 bytes, #359); a joined one is
/// made in `names`.
fn headerName(gpa: std.mem.Allocator, h: *const [512]u8, names: *std.ArrayList([]u8)) Error![]const u8 {
    const name = std.mem.sliceTo(h[0..100], 0);
    if (!std.mem.eql(u8, h[257..263], "ustar\x00")) return name;
    const prefix = std.mem.sliceTo(h[345..500], 0);
    if (prefix.len == 0) return name;
    const joined = try std.mem.concat(gpa, u8, &.{ prefix, "/", name });
    names.append(gpa, joined) catch |e| {
        gpa.free(joined);
        return e;
    };
    return joined;
}

/// `name` under the one top folder: the path after it ("" for the top
/// itself), checked part by part.
fn within(name: []const u8, top: *?[]const u8) Error![]const u8 {
    const trimmed = std.mem.trimEnd(u8, name, "/");
    if (trimmed.len == 0) return error.Outside;
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    while (parts.next()) |p| if (!safePart(p)) return error.Outside;
    const first = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '/') orelse trimmed.len];
    if (top.*) |t| {
        if (!std.mem.eql(u8, t, first)) return error.Outside;
    } else top.* = first;
    return if (first.len == trimmed.len) "" else trimmed[first.len + 1 ..];
}

/// A path part that means the same file everywhere: letters, digits,
/// `.`, `_`, `-`, `+` and `@` (npm's scoped packages, #379 review) only
/// (no drive, stream, separator or control),
/// not `.` or `..`, not ending in a dot (Windows drops it), not a Windows
/// device name (`CON`, `nul.txt`).
fn safePart(p: []const u8) bool {
    if (p.len == 0 or p[p.len - 1] == '.') return false;
    for (p) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-' and c != '+' and c != '@') return false;
    const stem = p[0 .. std.mem.indexOfScalar(u8, p, '.') orelse p.len];
    const devices = [_][]const u8{ "con", "prn", "aux", "nul", "conin$", "conout$" };
    for (devices) |d| if (std.ascii.eqlIgnoreCase(stem, d)) return false;
    if (stem.len == 4 and (std.ascii.startsWithIgnoreCase(stem, "com") or std.ascii.startsWithIgnoreCase(stem, "lpt")) and std.ascii.isDigit(stem[3])) return false;
    return true;
}

fn checksumOk(h: *const [512]u8) bool {
    var sum: u64 = 0;
    for (h, 0..) |b, i| sum += if (i >= 148 and i < 156) ' ' else b;
    const want = octal(h[148..156]) catch return false;
    return sum == want;
}

/// An octal field: digits, then spaces or NULs. GNU's base-256 (sizes past
/// 8 GiB) is refused.
fn octal(field: []const u8) Error!u64 {
    const s = std.mem.trim(u8, field, " \x00");
    if (s.len == 0) return 0;
    var v: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '7') return error.Malformed;
        v = std.math.mul(u64, v, 8) catch return error.Malformed;
        v += c - '0';
    }
    return v;
}

// Tests.

const testing = std.testing;

/// What a test archive holds: name, type flag, mode, bytes.
pub const TestEntry = struct {
    name: []const u8,
    kind: u8 = '0',
    mode: u32 = 0o644,
    data: []const u8 = "",
    /// A name past 100 bytes as a POSIX writer stores it (npm's tarballs):
    /// its folders in `prefix`, the rest in `name`, the magic "ustar\0";
    /// else a GNU `L` entry before it.
    posix: bool = false,
};

/// A tar of `entries` as GNU tar writes it (long names as `L` entries).
pub fn testTar(gpa: std.mem.Allocator, entries: []const TestEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (entries) |e| {
        if (e.name.len > 100 and !e.posix) try header(gpa, &out, .{ .name = "././@LongLink", .kind = 'L', .data = e.name }, e.name.len + 1, e.name);
        try header(gpa, &out, e, e.data.len, e.data);
    }
    try out.appendNTimes(gpa, 0, 1024);
    return out.toOwnedSlice(gpa);
}

fn header(gpa: std.mem.Allocator, out: *std.ArrayList(u8), e: TestEntry, size: usize, data: []const u8) !void {
    var h: [512]u8 = @splat(0);
    if (e.posix and e.name.len > 100) {
        // The last `/` that leaves at most 100 bytes of name.
        const cut = std.mem.lastIndexOfScalar(u8, e.name[0 .. e.name.len - @min(e.name.len, 100) + 100], '/') orelse unreachable;
        @memcpy(h[345..][0..cut], e.name[0..cut]);
        @memcpy(h[0 .. e.name.len - cut - 1], e.name[cut + 1 ..]);
    } else {
        const n = @min(e.name.len, 100);
        @memcpy(h[0..n], e.name[0..n]);
    }
    _ = std.fmt.bufPrint(h[100..108], "{o:0>7}", .{e.mode}) catch unreachable;
    _ = std.fmt.bufPrint(h[108..116], "0000000", .{}) catch unreachable;
    _ = std.fmt.bufPrint(h[116..124], "0000000", .{}) catch unreachable;
    _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{size}) catch unreachable;
    _ = std.fmt.bufPrint(h[136..148], "{o:0>11}", .{0}) catch unreachable;
    h[156] = e.kind;
    @memcpy(h[257..265], if (e.posix) "ustar\x0000" else "ustar  \x00");
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |b| sum += b;
    _ = std.fmt.bufPrint(h[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
    try out.appendSlice(gpa, &h);
    try out.appendSlice(gpa, data);
    if (e.kind == 'L') try out.append(gpa, 0);
    try out.appendNTimes(gpa, 0, std.mem.alignForward(usize, size, 512) - size);
}

/// `bytes` as a gzip of stored DEFLATE blocks.
pub fn testGzip(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3 });
    var rest = bytes;
    while (true) {
        const n = @min(rest.len, 65535);
        try out.append(gpa, if (n == rest.len) 1 else 0);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(n))));
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~@as(u16, @intCast(n)))));
        try out.appendSlice(gpa, rest[0..n]);
        rest = rest[n..];
        if (rest.len == 0) break;
    }
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, std.hash.Crc32.hash(bytes))));
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @truncate(bytes.len))));
    return out.toOwnedSlice(gpa);
}

/// A gzipped tar of `entries`.
pub fn testArchive(gpa: std.mem.Allocator, entries: []const TestEntry) ![]u8 {
    const tar = try testTar(gpa, entries);
    defer gpa.free(tar);
    return testGzip(gpa, tar);
}

fn expectRead(want: anyerror, entries: []const TestEntry) !void {
    const gz = try testArchive(testing.allocator, entries);
    defer testing.allocator.free(gz);
    try testing.expectError(want, read(testing.allocator, gz));
}

fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var out: [s.len * n]u8 = undefined;
    inline for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    const final = out;
    return &final;
}

const long_name = "pets/" ++ repeat("d", 120) ++ "/f.txt";

test "plugin archive (#98): a plugin's folder read, long names and bin's execute bit kept" {
    const gz = try testArchive(testing.allocator, &.{
        .{ .name = "pets/", .kind = '5', .mode = 0o755 },
        .{ .name = "pets/plugin.json", .data = "{}" },
        .{ .name = "pets/bin/", .kind = '5', .mode = 0o755 },
        .{ .name = "pets/bin/server", .mode = 0o755, .data = "#!/bin/sh\n" },
        .{ .name = long_name, .data = "long" },
        .{ .name = "pets/run.sh", .mode = 0o755, .data = "#!/bin/sh\n" },
    });
    defer testing.allocator.free(gz);
    var a = try read(testing.allocator, gz);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("pets", a.top);
    try testing.expectEqual(5, a.entries.len);
    try testing.expectEqualStrings("plugin.json", a.entries[0].path);
    try testing.expectEqualStrings("{}", a.entries[0].data);
    try testing.expect(a.entries[2].executable);
    try testing.expectEqualStrings(long_name[5..], a.entries[3].path);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try unpack(&a, testing.io, tmp.dir);
    const got = try tmp.dir.readFileAlloc(testing.io, long_name[5..], testing.allocator, .limited(64));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("long", got);
    const st = try tmp.dir.statFile(testing.io, "bin/server", .{});
    if (@TypeOf(st.permissions).has_executable_bit) try testing.expect(@backingInt(st.permissions) & 0o100 != 0);
    // Execute bits outside bin/ aren't kept.
    for ([_][]const u8{ "plugin.json", "run.sh" }) |name| {
        const plain = try tmp.dir.statFile(testing.io, name, .{});
        if (@TypeOf(plain.permissions).has_executable_bit) try testing.expect(@backingInt(plain.permissions) & 0o100 == 0);
    }
}

test "plugin archive (#98): hostile archives refused" {
    // Out of the folder.
    try expectRead(error.Outside, &.{.{ .name = "../evil", .data = "x" }});
    try expectRead(error.Outside, &.{.{ .name = "/etc/evil", .data = "x" }});
    try expectRead(error.Outside, &.{.{ .name = "pets/../../evil", .data = "x" }});
    try expectRead(error.Outside, &.{.{ .name = "pets/./x", .data = "x" }});
    try expectRead(error.Outside, &.{.{ .name = "pets//x", .data = "x" }});
    try expectRead(error.Outside, &.{.{ .name = "pets\\..\\x", .data = "x" }});
    try expectRead(error.Outside, &.{ .{ .name = "pets/a", .data = "x" }, .{ .name = "other/b", .data = "x" } });
    try expectRead(error.Outside, &.{.{ .name = "pets", .data = "a file at the top" }});
    try expectRead(error.Outside, &.{.{ .name = "pets/" ++ comptime repeat("../", 40) ++ "evil", .data = "x" }});
    try expectRead(error.Malformed, &.{.{ .name = "pets/" ++ comptime repeat("a/", max_path / 2), .data = "x" }});
    // A long name of `max_path` bytes is fine.
    const at_most = "pets/" ++ comptime repeat("a", max_path - 5);
    const gz = try testArchive(testing.allocator, &.{.{ .name = at_most, .data = "x" }});
    defer testing.allocator.free(gz);
    var ok = try read(testing.allocator, gz);
    ok.deinit(testing.allocator);
    // Names Windows reads otherwise: drives, streams, devices, trailing dots.
    for ([_][]const u8{ "pets/C:x", "pets/a:stream", "pets/CON", "pets/nul.txt", "pets/Com1", "pets/a.", "pets/a ", "pets/a*b", "pets/a\"b", "pets/\x01" }) |n|
        try expectRead(error.Outside, &.{.{ .name = n, .data = "x" }});
    // Links and the rest.
    for ("1234679") |k| try expectRead(error.Unsupported, &.{.{ .name = "pets/link", .kind = k }});
    // Empty, or only a long name.
    try expectRead(error.Malformed, &.{});
    try expectRead(error.Malformed, &.{.{ .name = "././@LongLink", .kind = 'L', .data = "pets/x" }});
}

test "plugin archive (#98): too many entries, too many bytes" {
    var many: std.ArrayList(TestEntry) = .empty;
    defer many.deinit(testing.allocator);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| testing.allocator.free(n);
        names.deinit(testing.allocator);
    }
    for (0..max_entries + 1) |i| {
        const n = try std.fmt.allocPrint(testing.allocator, "pets/{d}", .{i});
        try names.append(testing.allocator, n);
        try many.append(testing.allocator, .{ .name = n, .kind = '5' });
    }
    try expectRead(error.TooLarge, many.items);
    // A size field past the limit, the bytes not there: refused before reading.
    var tar = try testTar(testing.allocator, &.{.{ .name = "pets/big", .data = "x" }});
    defer testing.allocator.free(tar);
    _ = std.fmt.bufPrint(tar[124..136], "{o:0>11}", .{@as(u64, max_unpacked) + 1}) catch unreachable;
    fixChecksum(tar[0..512]);
    const gz = try testGzip(testing.allocator, tar);
    defer testing.allocator.free(gz);
    try testing.expectError(error.TooLarge, read(testing.allocator, gz));
}

fn fixChecksum(h: *[512]u8) void {
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |b| sum += b;
    _ = std.fmt.bufPrint(h[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
}

test "plugin archive (#98): cut short, flipped bytes: an error, never a crash" {
    const gz = try testArchive(testing.allocator, &.{
        .{ .name = "pets/", .kind = '5' },
        .{ .name = "pets/plugin.json", .data = "{\"id\":\"pets\"}" },
        .{ .name = long_name, .data = "long" },
    });
    defer testing.allocator.free(gz);
    for (0..gz.len) |n| {
        if (read(testing.allocator, gz[0..n])) |a| {
            var x = a;
            x.deinit(testing.allocator);
            return error.TestExpectedError;
        } else |_| {}
    }
    const copy = try testing.allocator.dupe(u8, gz);
    defer testing.allocator.free(copy);
    for (0..copy.len) |i| {
        copy[i] ^= 0x41;
        defer copy[i] = gz[i];
        // Anything but a crash; a flip in the gzip header's unused bytes
        // (mtime, xfl, os) still reads.
        if (read(testing.allocator, copy)) |a| {
            var x = a;
            x.deinit(testing.allocator);
        } else |_| {}
    }
    // A flip in the tar is caught by the CRC; a valid gzip around a bad
    // tar header by the header's checksum.
    var tar = try testTar(testing.allocator, &.{.{ .name = "pets/x", .data = "x" }});
    defer testing.allocator.free(tar);
    tar[0] = 'q';
    const bad = try testGzip(testing.allocator, tar);
    defer testing.allocator.free(bad);
    try testing.expectError(error.Malformed, read(testing.allocator, bad));
}

test "plugin archive (#98): out of memory fails cleanly" {
    const gz = try testArchive(testing.allocator, &.{ .{ .name = "pets/a", .data = "x" }, .{ .name = long_name, .data = "y" } });
    defer testing.allocator.free(gz);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var a = try read(gpa, bytes);
            a.deinit(gpa);
        }
    }.run, .{gz});
}

test "plugin archive (#298 review): tarFile finds a POSIX ustar entry stored as prefix and name" {
    // As a POSIX writer stores a path past 100 bytes: the folders in
    // `prefix`, the rest in `name`, the magic "ustar\0".
    var h: [512]u8 = @splat(0);
    const folder: [110]u8 = @splat('a');
    @memcpy(h[0..6], "server");
    @memcpy(h[345..][0..110], &folder);
    _ = std.fmt.bufPrint(h[100..108], "{o:0>7}", .{0o755}) catch unreachable;
    _ = std.fmt.bufPrint(h[108..116], "0000000", .{}) catch unreachable;
    _ = std.fmt.bufPrint(h[116..124], "0000000", .{}) catch unreachable;
    _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{2}) catch unreachable;
    _ = std.fmt.bufPrint(h[136..148], "{o:0>11}", .{0}) catch unreachable;
    h[156] = '0';
    @memcpy(h[257..265], "ustar\x0000");
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |b| sum += b;
    _ = std.fmt.bufPrint(h[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
    var tar: [512 * 4]u8 = @splat(0);
    @memcpy(tar[0..512], &h);
    @memcpy(tar[512..514], "ok");
    try testing.expectEqualStrings("ok", (try tarFile(&tar, &folder ++ "/server")).?);
    try testing.expectEqual(null, try tarFile(&tar, "server"));
    try testing.expectEqual(null, try tarFile(&tar, &folder ++ "server"));
}

test "plugin archive (#359): a POSIX name past 100 bytes, prefix and name, read whole and checked" {
    const gpa = testing.allocator;
    const folder = "dist/typeshed-fallback/stubs/" ++ comptime repeat("a", 70);
    const long = "package/" ++ folder ++ "/__init__.pyi";
    const gz = try testArchive(gpa, &.{
        .{ .name = "package/package.json", .data = "{}", .posix = true },
        .{ .name = long, .data = "x", .posix = true },
    });
    defer gpa.free(gz);
    var a = try read(gpa, gz);
    defer a.deinit(gpa);
    try testing.expectEqual(2, a.entries.len);
    try testing.expectEqualStrings(folder ++ "/__init__.pyi", a.entries[1].path);
    try testing.expectEqualStrings("x", a.entries[1].data);
    // Its prefix checked as any path is.
    try expectRead(error.Outside, &.{.{ .name = "package/../" ++ comptime repeat("b", 100) ++ "/f", .posix = true }});
}

test "plugin archive (#359): a server's package has room a plugin hasn't" {
    const gpa = testing.allocator;
    var entries: std.ArrayList(TestEntry) = .empty;
    defer entries.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    for (0..max_entries + 10) |i| {
        const n = try std.fmt.allocPrint(gpa, "package/f{d}", .{i});
        try names.append(gpa, n);
        try entries.append(gpa, .{ .name = n, .data = "x" });
    }
    const gz = try testArchive(gpa, entries.items);
    defer gpa.free(gz);
    try testing.expectError(error.TooLarge, read(gpa, gz));
    var a = try readWith(gpa, gz, server_limits);
    defer a.deinit(gpa);
    try testing.expectEqual(max_entries + 10, a.entries.len);
}

test "plugin archive (#359): a server's package keeps its execute bits anywhere" {
    const gpa = testing.allocator;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gz = try testArchive(gpa, &.{
        .{ .name = "package/node_modules/x/bin/tool", .mode = 0o755, .data = "#!/bin/sh" },
        .{ .name = "package/lib/a.js", .data = "1" },
    });
    defer gpa.free(gz);
    var a = try readWith(gpa, gz, server_limits);
    defer a.deinit(gpa);
    try unpackWith(&a, testing.io, tmp.dir, .{ .executables = .anywhere });
    const st = try tmp.dir.statFile(testing.io, "node_modules/x/bin/tool", .{});
    try testing.expect(st.permissions.toMode() & 0o111 != 0);
    const lib = try tmp.dir.statFile(testing.io, "lib/a.js", .{});
    try testing.expect(lib.permissions.toMode() & 0o111 == 0);
}

test "plugin archive (#379 review): npm's names with @ (scoped packages, pyright's @tests) are read" {
    const gpa = testing.allocator;
    const gz = try testArchive(gpa, &.{
        .{ .name = "package/node_modules/@types/node/index.d.ts", .data = "x" },
        .{ .name = "package/dist/typeshed-fallback/stubs/vobject/@tests/stubtest_allowlist.txt", .data = "y" },
    });
    defer gpa.free(gz);
    var a = try readWith(gpa, gz, server_limits);
    defer a.deinit(gpa);
}

test "links (#604): passed over when the limits say, never written; refused otherwise" {
    const entries = [_]TestEntry{
        .{ .name = "jre/", .kind = '5', .mode = 0o755 },
        .{ .name = "jre/bin/java", .data = "elf", .mode = 0o755 },
        .{ .name = "jre/legal/a/LICENSE", .kind = '2' },
        .{ .name = "jre/legal/b/LICENSE", .kind = '1' },
    };
    const gz = try testArchive(testing.allocator, &entries);
    defer testing.allocator.free(gz);
    try testing.expectError(error.Unsupported, read(testing.allocator, gz));
    var a = try readWith(testing.allocator, gz, .{ .skip_links = true });
    defer a.deinit(testing.allocator);
    try testing.expectEqual(1, a.entries.len);
    try testing.expectEqualStrings("bin/java", a.entries[0].path);
}
