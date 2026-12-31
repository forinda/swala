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
    /// An archive without one folder at its top taken as it is, its
    /// entries at the root (#633: JDT LS's tarball); false: refused.
    /// One folder at the top is taken off either way.
    flat: bool = false,
};

/// A language server's package (an npm tarball, #359): a download as
/// large as a manifest may pin, pyright's 5,400 files with room over.
/// #633: 2 GiB unpacked: a tar.gz is unpacked as it's read
/// (`unpackTarGz`), so its size isn't held in memory; kotlin-server's is
/// 1.15 GiB.
pub const server_limits: Limits = .{ .archive = 512 << 20, .unpacked = 2 << 30, .entries = 1 << 16, .flat = true };

/// A zip's files unpacked, at most: a zip is read whole in memory.
pub const max_zip_unpacked = 1 << 30;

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

/// A PAX extended header's data at most (#633: JDT LS's and
/// kotlin-server's tars carry them).
pub const max_pax = 64 << 10;

/// What a PAX extended header (`x`) says of the entry after it: its
/// `path` and `size`; other keys (times, owners) passed over.
const Pax = struct { path: ?[]const u8 = null, size: ?u64 = null };

/// `data`'s records, `<length> <key>=<value>\n`, the length counting the
/// whole record: one that doesn't read is malformed. `path` points into
/// `data`.
fn paxRead(data: []const u8) Error!Pax {
    var out: Pax = .{};
    var at: usize = 0;
    while (at < data.len) {
        const sp = std.mem.indexOfScalarPos(u8, data, at, ' ') orelse return error.Malformed;
        if (sp == at or sp - at > 6) return error.Malformed;
        const len = std.fmt.parseUnsigned(usize, data[at..sp], 10) catch return error.Malformed;
        if (len < sp - at + 3 or len > data.len - at) return error.Malformed;
        const rec = data[sp + 1 .. at + len];
        at += len;
        if (rec[rec.len - 1] != '\n') return error.Malformed;
        const eq = std.mem.indexOfScalar(u8, rec, '=') orelse return error.Malformed;
        const key = rec[0..eq];
        const value = rec[eq + 1 .. rec.len - 1];
        if (std.mem.eql(u8, key, "path")) {
            if (value.len == 0 or value.len > max_path or std.mem.indexOfScalar(u8, value, 0) != null) return error.Malformed;
            out.path = value;
        } else if (std.mem.eql(u8, key, "size")) {
            for (value) |c| if (!std.ascii.isDigit(c)) return error.Malformed;
            out.size = std.fmt.parseUnsigned(u64, value, 10) catch return error.Malformed;
        }
    }
    return out;
}

/// The tar's entries, checked; `top` the folder they're all under.
fn parse(gpa: std.mem.Allocator, tar: []const u8, top: *?[]const u8, limits: Limits, names: *std.ArrayList([]u8)) Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(gpa);
    var long: ?[]const u8 = null;
    var pax_size: ?u64 = null;
    var at: usize = 0;
    var total: u64 = 0;
    while (true) {
        if (at + 512 > tar.len) return error.Truncated;
        const h = tar[at..][0..512];
        at += 512;
        // Two zero blocks end it; one is enough to stop.
        if (std.mem.allEqual(u8, h, 0)) break;
        if (!checksumOk(h)) return error.Malformed;
        const extended = switch (h[156]) {
            'x', 'g', 'L' => true,
            else => false,
        };
        const size = if (!extended and pax_size != null) pax_size.? else try octal(h[124..136]);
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
        if (kind == 'g') { // PAX global: nothing an entry needs
            if (size > max_pax) return error.Malformed;
            continue;
        }
        if (kind == 'x') { // PAX extended: the next entry's path and size
            if (long != null or pax_size != null or size > max_pax) return error.Malformed;
            const pax = try paxRead(data);
            long = pax.path;
            pax_size = pax.size;
            continue;
        }
        pax_size = null;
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
        const mode = try octal(h[100..108]);
        try out.append(gpa, .{ .path = try checked(name), .kind = entry_kind, .data = data, .executable = mode & 0o111 != 0 });
    }
    if (long != null or pax_size != null) return error.Malformed;
    try settleTop(&out, top, limits.flat);
    return out.toOwnedSlice(gpa);
}

/// `name` checked part by part, `./` and a trailing `/` taken off.
fn checked(name: []const u8) Error![]const u8 {
    var n = name;
    while (std.mem.startsWith(u8, n, "./")) n = n[2..];
    const trimmed = std.mem.trimEnd(u8, n, "/");
    if (trimmed.len == 0) return error.Outside;
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    while (parts.next()) |p| if (!safePart(p)) return error.Outside;
    return trimmed;
}

/// The one folder every entry is under taken off (its own entry
/// dropped) and named in `top`; without one, `flat` keeps the entries
/// as they are (`top` ""), else it's refused. Nothing at all is
/// malformed.
fn settleTop(entries: *std.ArrayList(Entry), top: *?[]const u8, flat: bool) Error!void {
    const items = entries.items;
    if (items.len == 0) return error.Malformed;
    const p0 = items[0].path;
    const first = p0[0 .. std.mem.indexOfScalar(u8, p0, '/') orelse p0.len];
    const common = for (items) |e| {
        if (std.mem.eql(u8, e.path, first)) {
            if (e.kind != .dir) break false;
        } else if (!(e.path.len > first.len and std.mem.startsWith(u8, e.path, first) and e.path[first.len] == '/')) break false;
    } else true;
    if (!common) {
        if (!flat) return error.Outside;
        top.* = "";
        return;
    }
    top.* = first;
    var kept: usize = 0;
    for (items) |e| {
        if (e.path.len == first.len) continue; // the top folder itself
        items[kept] = e;
        items[kept].path = e.path[first.len + 1 ..];
        kept += 1;
    }
    entries.shrinkRetainingCapacity(kept);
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
/// `headerName` into `buf`, kept by no one past the entry (the stream).
fn joinedName(h: *const [512]u8, buf: *[155 + 1 + 100]u8) []const u8 {
    const name = std.mem.sliceTo(h[0..100], 0);
    if (!std.mem.eql(u8, h[257..263], "ustar\x00")) return name;
    const prefix = std.mem.sliceTo(h[345..500], 0);
    if (prefix.len == 0) return name;
    @memcpy(buf[0..prefix.len], prefix);
    buf[prefix.len] = '/';
    @memcpy(buf[prefix.len + 1 ..][0..name.len], name);
    return buf[0 .. prefix.len + 1 + name.len];
}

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

test "no top folder (#633): a server's package unpacked at the archive's root, as JDT LS packs it; a plugin's still needs its folder" {
    const gpa = testing.allocator;
    const entries = [_]TestEntry{
        .{ .name = "plugins/", .kind = '5', .mode = 0o755 },
        .{ .name = "plugins/org.eclipse.equinox.launcher_1.6.900.jar", .data = "jar" },
        .{ .name = "./features/f.xml", .data = "x" },
        .{ .name = "config_linux/config.ini", .data = "c" },
        .{ .name = "bin/jdtls", .data = "#!", .mode = 0o755 },
    };
    const gz = try testArchive(gpa, &entries);
    defer gpa.free(gz);
    try testing.expectError(error.Outside, read(gpa, gz));
    var a = try readWith(gpa, gz, server_limits);
    defer a.deinit(gpa);
    try testing.expectEqualStrings("", a.top);
    try testing.expectEqual(5, a.entries.len);
    try testing.expectEqualStrings("plugins/org.eclipse.equinox.launcher_1.6.900.jar", a.entries[1].path);
    try testing.expectEqualStrings("features/f.xml", a.entries[2].path);
    // One folder at the top is still taken off.
    const one = try testArchive(gpa, &.{ .{ .name = "jdk/bin/java", .data = "elf" }, .{ .name = "jdk/lib/x", .data = "y" } });
    defer gpa.free(one);
    var b = try readWith(gpa, one, server_limits);
    defer b.deinit(gpa);
    try testing.expectEqualStrings("jdk", b.top);
    try testing.expectEqualStrings("bin/java", b.entries[0].path);
    // Its paths checked as ever.
    const bad = try testArchive(gpa, &.{ .{ .name = "a/x", .data = "1" }, .{ .name = "../b", .data = "2" } });
    defer gpa.free(bad);
    try testing.expectError(error.Outside, readWith(gpa, bad, server_limits));
}

/// A zip of `files` (name, data, unix mode or null), stored or
/// deflated (`zip -0`/`zip`): what `readZip` reads.
fn testZipOf(gpa: std.mem.Allocator, files: []const struct { []const u8, []const u8, ?u32 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var central: std.ArrayList(u8) = .empty;
    defer central.deinit(gpa);
    const w = struct {
        fn ints(g: std.mem.Allocator, o: *std.ArrayList(u8), xs: []const struct { u8, u64 }) !void {
            for (xs) |x| {
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, @intCast(x[1]), .little);
                try o.appendSlice(g, b[0..x[0]]);
            }
        }
    };
    for (files) |file| {
        const name, const data, const mode = file;
        const at = out.items.len;
        const crc = std.hash.Crc32.hash(data);
        try w.ints(gpa, &out, &.{ .{ 4, 0x04034b50 }, .{ 2, 20 }, .{ 2, 0 }, .{ 2, 0 }, .{ 4, 0 }, .{ 4, crc }, .{ 4, data.len }, .{ 4, data.len }, .{ 2, name.len }, .{ 2, 0 } });
        try out.appendSlice(gpa, name);
        try out.appendSlice(gpa, data);
        const made_by: u64 = if (mode != null) 3 << 8 | 20 else 20;
        const ext: u64 = if (mode) |m| @as(u64, m) << 16 else 0;
        try w.ints(gpa, &central, &.{ .{ 4, 0x02014b50 }, .{ 2, made_by }, .{ 2, 20 }, .{ 2, 0 }, .{ 2, 0 }, .{ 4, 0 }, .{ 4, crc }, .{ 4, data.len }, .{ 4, data.len }, .{ 2, name.len }, .{ 2, 0 }, .{ 2, 0 }, .{ 2, 0 }, .{ 2, 0 }, .{ 4, ext }, .{ 4, at } });
        try central.appendSlice(gpa, name);
    }
    const cd_at = out.items.len;
    try out.appendSlice(gpa, central.items);
    try w.ints(gpa, &out, &.{ .{ 4, 0x06054b50 }, .{ 2, 0 }, .{ 2, 0 }, .{ 2, files.len }, .{ 2, files.len }, .{ 4, central.items.len }, .{ 4, cd_at }, .{ 2, 0 } });
    return out.toOwnedSlice(gpa);
}

test "zip (#633): a server's zip read whole, as kotlin-lsp ships: folders, execute bits, its top folder taken off; links, bad names and too much refused" {
    const gpa = testing.allocator;
    const zip = try testZipOf(gpa, &.{
        .{ "kotlin-lsp/", "", 0o40755 },
        .{ "kotlin-lsp/kotlin-lsp.sh", "#!/bin/sh", 0o100755 },
        .{ "kotlin-lsp/lib/a.jar", "jar", 0o100644 },
        .{ "kotlin-lsp/lib/b.jar", "jar2", null },
    });
    defer gpa.free(zip);
    var a = try readZip(gpa, zip, server_limits);
    defer a.deinit(gpa);
    try testing.expectEqualStrings("kotlin-lsp", a.top);
    try testing.expectEqual(3, a.entries.len);
    try testing.expectEqualStrings("kotlin-lsp.sh", a.entries[0].path);
    try testing.expect(a.entries[0].executable);
    try testing.expectEqualStrings("jar", a.entries[1].data);
    try testing.expect(!a.entries[1].executable);
    // Unpacked as a tar's would be.
    if (@import("builtin").os.tag != .windows) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try unpackWith(&a, testing.io, tmp.dir, .{ .executables = .anywhere });
        try testing.expect((try tmp.dir.statFile(testing.io, "kotlin-lsp.sh", .{})).permissions.toMode() & 0o111 != 0);
        var buf: [8]u8 = undefined;
        try testing.expectEqualStrings("jar2", try tmp.dir.readFile(testing.io, "lib/b.jar", &buf));
    }
    // A link: passed over when the limits say, refused otherwise.
    const link = try testZipOf(gpa, &.{ .{ "p/a", "1", 0o100644 }, .{ "p/l", "/etc/passwd", 0o120777 } });
    defer gpa.free(link);
    try testing.expectError(error.Unsupported, readZip(gpa, link, server_limits));
    var lim = server_limits;
    lim.skip_links = true;
    var b = try readZip(gpa, link, lim);
    defer b.deinit(gpa);
    try testing.expectEqual(1, b.entries.len);
    // Names as a tar's are checked.
    for ([_][]const u8{ "../x", "/abs", "p/../../x", "p\\x", "p/con" }) |n| {
        const z = try testZipOf(gpa, &.{.{ n, "1", null }});
        defer gpa.free(z);
        try testing.expectError(error.Outside, readZip(gpa, z, server_limits));
    }
    // Limits: entries and bytes.
    var few = server_limits;
    few.entries = 2;
    try testing.expectError(error.TooLarge, readZip(gpa, zip, few));
    var small = server_limits;
    small.unpacked = 10;
    try testing.expectError(error.TooLarge, readZip(gpa, zip, small));
    // Every prefix and byte flip: an error, never a crash or a leak.
    for (0..zip.len) |n| {
        if (readZip(gpa, zip[0..n], server_limits)) |x| {
            var y = x;
            y.deinit(gpa);
        } else |_| {}
    }
    const copy = try gpa.dupe(u8, zip);
    defer gpa.free(copy);
    for (0..copy.len) |i| {
        copy[i] ^= 0xff;
        defer copy[i] ^= 0xff;
        if (readZip(gpa, copy, server_limits)) |x| {
            var y = x;
            y.deinit(gpa);
        } else |_| {}
    }
}

/// One entry of a zip's central directory (APPNOTE.TXT 4.3.12), its
/// data still packed.
pub const ZipEntry = struct {
    name: []const u8,
    /// 0 stored, 8 deflated; others refused when read.
    method: u16,
    crc: u32,
    size: u32,
    packed_data: []const u8,
    /// The Unix mode when a Unix zip wrote it.
    mode: ?u32,
};

const eocd_sig = 0x06054b50;
const central_sig = 0x02014b50;
const local_sig = 0x04034b50;

fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}

fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

/// A zip's entries, from its central directory, each one's local header
/// checked to lie inside it: encryption and ZIP64 refused. Owned (the
/// names and data point into `zip`).
pub fn zipEntries(gpa: std.mem.Allocator, zip: []const u8, max: usize) Error![]ZipEntry {
    if (zip.len < 22) return error.Truncated;
    // The end of central directory record: within the last 64 KiB + 22
    // (its comment at most 65535 bytes).
    const lowest = zip.len -| (22 + 0xffff);
    var e = zip.len - 22;
    const eocd = while (true) : (e -= 1) {
        if (le32(zip[e..]) == eocd_sig and e + 22 + le16(zip[e + 20 ..]) == zip.len) break e;
        if (e == lowest) return error.Malformed;
    };
    const count = le16(zip[eocd + 10 ..]);
    const cd_size = le32(zip[eocd + 12 ..]);
    const cd_at = le32(zip[eocd + 16 ..]);
    if (count == 0xffff or cd_size == 0xffffffff or cd_at == 0xffffffff) return error.Unsupported; // ZIP64
    if (count > max) return error.TooLarge;
    if (@as(u64, cd_at) + cd_size > eocd) return error.Malformed;
    const out = try gpa.alloc(ZipEntry, count);
    errdefer gpa.free(out);
    var at: usize = cd_at;
    for (out) |*z| {
        if (at + 46 > eocd) return error.Truncated;
        const c = zip[at..];
        if (le32(c) != central_sig) return error.Malformed;
        const made_by = le16(c[4..]);
        const flags = le16(c[8..]);
        const packed_size = le32(c[20..]);
        const size = le32(c[24..]);
        const name_len = le16(c[28..]);
        const next = at + 46 + name_len + le16(c[30..]) + le16(c[32..]);
        if (next > eocd) return error.Truncated;
        const local_at = le32(c[42..]);
        if (flags & 1 != 0) return error.Unsupported; // encrypted
        if (packed_size == 0xffffffff or size == 0xffffffff or local_at == 0xffffffff) return error.Unsupported;
        if (@as(u64, local_at) + 30 > cd_at) return error.Malformed;
        const l = zip[local_at..];
        if (le32(l) != local_sig) return error.Malformed;
        const data_at = @as(u64, local_at) + 30 + le16(l[26..]) + le16(l[28..]);
        if (data_at + packed_size > cd_at) return error.Truncated;
        z.* = .{
            .name = c[46..][0..name_len],
            .method = le16(c[10..]),
            .crc = le32(c[16..]),
            .size = size,
            .packed_data = zip[@intCast(data_at)..][0..packed_size],
            .mode = if (made_by >> 8 == 3) le32(c[38..]) >> 16 else null,
        };
        at = next;
    }
    return out;
}

/// An entry's bytes, its CRC-32 checked; at most `limit`. Owned.
pub fn zipData(gpa: std.mem.Allocator, z: ZipEntry, limit: usize) Error![]u8 {
    if (z.size > limit) return error.TooLarge;
    const out = switch (z.method) {
        0 => if (z.packed_data.len != z.size) return error.Malformed else try gpa.dupe(u8, z.packed_data),
        8 => zui.media.inflate.inflate(gpa, z.packed_data, z.size) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.Malformed, // past the size it says
            error.Truncated => error.Truncated,
            else => error.Malformed,
        },
        else => return error.Unsupported,
    };
    errdefer gpa.free(out);
    if (out.len != z.size or std.hash.Crc32.hash(out) != z.crc) return error.Malformed;
    return out;
}

/// A zip read whole as `readWith` reads a tar (#633: kotlin-lsp's):
/// regular files and folders (a name ending in `/`), names checked
/// alike, links (a Unix mode's type) passed over or refused, execute
/// bits from a Unix mode, within `limits`; each file's bytes owned by
/// the archive.
pub fn readZip(gpa: std.mem.Allocator, zip: []const u8, limits: Limits) Error!Archive {
    if (zip.len > limits.archive) return error.TooLarge;
    const zs = try zipEntries(gpa, zip, limits.entries);
    defer gpa.free(zs);
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |n| gpa.free(n);
        owned.deinit(gpa);
    }
    var total: u64 = 0;
    for (zs) |z| {
        const kind: u32 = if (z.mode) |m| m & 0o170000 else 0;
        if (kind == 0o120000) {
            if (limits.skip_links) continue;
            return error.Unsupported;
        }
        const dir = std.mem.endsWith(u8, z.name, "/") or kind == 0o040000;
        if (kind != 0 and kind != 0o100000 and kind != 0o040000) return error.Unsupported;
        const path = try checked(z.name);
        total += z.size;
        if (total > limits.unpacked) return error.TooLarge;
        var data: []const u8 = "";
        if (!dir) {
            try owned.ensureUnusedCapacity(gpa, 1);
            const d = try zipData(gpa, z, @intCast(@min(limits.unpacked, std.math.maxInt(usize))));
            owned.appendAssumeCapacity(d);
            data = d;
        }
        try out.append(gpa, .{ .path = path, .kind = if (dir) .dir else .file, .data = data, .executable = if (z.mode) |m| m & 0o111 != 0 else false });
    }
    var top: ?[]const u8 = null;
    try settleTop(&out, &top, limits.flat);
    const entries = try out.toOwnedSlice(gpa);
    errdefer gpa.free(entries);
    const tar = try gpa.alloc(u8, 0);
    errdefer gpa.free(tar);
    return .{ .tar = tar, .top = top orelse "", .entries = entries, .names = try owned.toOwnedSlice(gpa) };
}

/// A server's `tar.gz` package unpacked into `dir` as it's read from
/// `in` (#633): entry by entry, each file's bytes streamed to disk, so
/// memory stays small however large the package. Paths, kinds and
/// limits as `readWith` checks them. Returns the one folder every entry
/// is under (its name in `top_buf`), whose contents are the package,
/// or null when there's none (`limits.flat`; else `Outside`). Every
/// header's bytes counted against `limits.unpacked` plus 1 KiB an entry
/// (links passed over and extended headers too); it allocates nothing.
pub fn unpackTarGz(io: std.Io, in: *std.Io.Reader, dir: std.Io.Dir, limits: Limits, o: UnpackOptions, top_buf: []u8) !?[]const u8 {
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec: std.compress.flate.Decompress = .init(in, .gzip, &window);
    const r = &dec.reader;
    var long_buf: [max_path + 1]u8 = undefined;
    // A POSIX entry's prefix and name joined, for that entry alone.
    var join_buf: [155 + 1 + 100]u8 = undefined;
    // Security review of #633: every header and what follows it counted
    // (links passed over, PAX and long names too), as `readWith` bounds
    // the tar it holds: past it `TooLarge`.
    const budget = limits.unpacked +| (@as(u64, limits.entries) + 2) * 1024;
    var tar_read: u64 = 0;
    var long: ?[]const u8 = null;
    var pax_size: ?u64 = null;
    var count: usize = 0;
    var total: u64 = 0;
    // The one folder every entry is under, worked out as they come.
    var first_len: usize = 0;
    var common = true;
    var write_buf: [64 << 10]u8 = undefined;
    while (true) {
        var h: [512]u8 = undefined;
        r.readSliceAll(&h) catch |e| return streamError(e, &dec);
        if (std.mem.allEqual(u8, &h, 0)) break;
        if (!checksumOk(&h)) return error.Malformed;
        const kind = h[156];
        const extended = switch (kind) {
            'x', 'g', 'L' => true,
            else => false,
        };
        const size = if (!extended and pax_size != null) pax_size.? else try octal(h[124..136]);
        if (size > limits.unpacked) return error.TooLarge;
        const pad = std.mem.alignForward(u64, size, 512) - size;
        tar_read +|= 512 + size + pad;
        if (tar_read > budget) return error.TooLarge;
        if (kind == 'L') { // GNU long name: the next entry's
            if (long != null or size > max_path + 1) return error.Malformed;
            r.readSliceAll(long_buf[0..@intCast(size)]) catch |e| return streamError(e, &dec);
            r.discardAll64(pad) catch |e| return streamError(e, &dec);
            long = std.mem.sliceTo(long_buf[0..@intCast(size)], 0);
            continue;
        }
        if (kind == 'g' or kind == 'x') {
            // PAX: a global header passed over; an extended one the next
            // entry's path and size (read into the write buffer, unused
            // between entries).
            if (size > max_pax or (kind == 'x' and (long != null or pax_size != null))) return error.Malformed;
            const data = write_buf[0..@intCast(size)];
            r.readSliceAll(data) catch |e| return streamError(e, &dec);
            r.discardAll64(pad) catch |e| return streamError(e, &dec);
            if (kind == 'x') {
                const pax = try paxRead(data);
                if (pax.path) |path| {
                    @memcpy(long_buf[0..path.len], path);
                    long = long_buf[0..path.len];
                }
                pax_size = pax.size;
            }
            continue;
        }
        pax_size = null;
        const name = long orelse joinedName(&h, &join_buf);
        long = null;
        const entry_kind: enum { file, dir } = switch (kind) {
            '0', 0 => .file,
            '5' => .dir,
            '1', '2' => if (limits.skip_links) {
                r.discardAll64(size + pad) catch |e| return streamError(e, &dec);
                continue;
            } else return error.Unsupported,
            else => return error.Unsupported,
        };
        if (count == limits.entries) return error.TooLarge;
        count += 1;
        total += size;
        if (total > limits.unpacked) return error.TooLarge;
        const path = try checked(name);
        // Its first part against the first entry's.
        const part = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
        if (count == 1) {
            if (part.len > top_buf.len) return error.TooLarge;
            @memcpy(top_buf[0..part.len], part);
            first_len = part.len;
        }
        if (common) {
            const first = top_buf[0..first_len];
            if (std.mem.eql(u8, path, first)) {
                if (entry_kind != .dir) common = false;
            } else if (!(std.mem.eql(u8, part, first) and path.len > first.len)) common = false;
        }
        switch (entry_kind) {
            .dir => try dir.createDirPath(io, path),
            .file => {
                if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
                const mode = try octal(h[100..108]);
                const exec = (mode & 0o111 != 0 and (o.executables == .anywhere or std.mem.startsWith(u8, path, "bin/"))) or
                    (o.program.len > 0 and std.mem.eql(u8, path, o.program));
                var f = try dir.createFile(io, path, .{ .exclusive = true, .permissions = if (exec) .executable_file else .default_file });
                defer f.close(io);
                var fw = f.writer(io, &write_buf);
                r.streamExact64(&fw.interface, size) catch |e| switch (e) {
                    error.WriteFailed => return fw.err.?,
                    error.ReadFailed, error.EndOfStream => return streamError(if (e == error.ReadFailed) error.ReadFailed else error.EndOfStream, &dec),
                };
                fw.interface.flush() catch return fw.err.?;
            },
        }
        r.discardAll64(pad) catch |e| return streamError(e, &dec);
    }
    if (long != null or pax_size != null) return error.Malformed;
    if (count == 0) return error.Malformed;
    // The gzip stream read to its end: one cut short isn't taken. What
    // tar pads after its end (a record's zeros) is passed over, within
    // reason: at most 1 MiB read, so a tail that inflates to gigabytes
    // isn't (#661 review).
    const after = r.discardShort((1 << 20) + 1) catch |e| return streamError(e, &dec);
    if (after > 1 << 20) return error.Malformed;
    if (common) return top_buf[0..first_len];
    if (!limits.flat) return error.Outside;
    return null;
}

/// A read of a gzip stream that failed, in `Error`'s words.
fn streamError(e: anyerror, dec: *std.compress.flate.Decompress) Error {
    return switch (e) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => if (dec.err) |d| switch (d) {
            error.EndOfStream => error.Truncated,
            else => error.Malformed,
        } else error.Malformed,
        else => error.Malformed,
    };
}

test "stream (#633): a tar.gz unpacked as it's read, its one top folder named; flat kept; paths, links and limits checked; memory stays small" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    const gz = try testArchive(gpa, &.{
        .{ .name = "kotlin-server/", .kind = '5', .mode = 0o755 },
        .{ .name = "kotlin-server/kotlin-lsp.sh", .data = "#!/bin/sh", .mode = 0o755 },
        .{ .name = "kotlin-server/lib/big.jar", .data = big },
        .{ .name = "kotlin-server/jbr/legal/LICENSE", .kind = '2' },
    });
    defer gpa.free(gz);
    var top_buf: [256]u8 = undefined;
    {
        try tmp.dir.createDir(io, "a", .default_dir);
        var d = try tmp.dir.openDir(io, "a", .{});
        defer d.close(io);
        var r: std.Io.Reader = .fixed(gz);
        var limits = server_limits;
        limits.skip_links = true;
        const top = try unpackTarGz(io, &r, d, limits, .{ .executables = .anywhere }, &top_buf);
        try testing.expectEqualStrings("kotlin-server", top.?);
    }
    // The file's bytes never all held at once: it takes no allocator,
    // and its buffers are on its stack.
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("#!/bin/sh", try tmp.dir.readFile(io, "a/kotlin-server/kotlin-lsp.sh", &buf));
    try testing.expect((try tmp.dir.statFile(io, "a/kotlin-server/kotlin-lsp.sh", .{})).permissions.toMode() & 0o111 != 0);
    const got = try tmp.dir.readFileAlloc(io, "a/kotlin-server/lib/big.jar", gpa, .unlimited);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, big, got);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "a/kotlin-server/jbr/legal/LICENSE", .{}));

    // Flat: kept as it is, no top.
    const flat = try testArchive(gpa, &.{ .{ .name = "plugins/x.jar", .data = "j" }, .{ .name = "config_linux/c", .data = "c" } });
    defer gpa.free(flat);
    const cases = [_]struct { []const u8, Limits, ?anyerror }{
        .{ flat, server_limits, null },
        // A link refused unless passed over.
        .{ gz, server_limits, error.Unsupported },
        .{ try testArchive(gpa, &.{ .{ .name = "a/x", .data = "1" }, .{ .name = "../b", .data = "2" } }), server_limits, error.Outside },
        .{ try testArchive(gpa, &.{.{ .name = "/etc/x", .data = "1" }}), server_limits, error.Outside },
        .{ flat, .{ .entries = 1, .flat = true }, error.TooLarge },
        .{ flat, .{ .unpacked = 1, .flat = true }, error.TooLarge },
        // A plugin's needs its folder.
        .{ flat, .{}, error.Outside },
    };
    defer for (cases[2..4]) |c| gpa.free(c[0]);
    for (cases, 0..) |c, i| {
        var name_buf: [8]u8 = undefined;
        const sub = try std.fmt.bufPrint(&name_buf, "c{d}", .{i});
        try tmp.dir.createDir(io, sub, .default_dir);
        var d = try tmp.dir.openDir(io, sub, .{});
        defer d.close(io);
        var r: std.Io.Reader = .fixed(c[0]);
        if (c[2]) |want| {
            try testing.expectError(want, unpackTarGz(io, &r, d, c[1], .{}, &top_buf));
        } else {
            try testing.expect(try unpackTarGz(io, &r, d, c[1], .{}, &top_buf) == null);
            try testing.expectEqualStrings("c", try d.readFile(io, "config_linux/c", &buf));
        }
    }
    // Every prefix of the stream refused, never a panic.
    for (0..flat.len) |n| {
        var d = try tmp.dir.createDirPathOpen(io, "p", .{});
        defer {
            d.close(io);
            tmp.dir.deleteTree(io, "p") catch {};
        }
        var r: std.Io.Reader = .fixed(flat[0..n]);
        if (unpackTarGz(io, &r, d, server_limits, .{}, &top_buf)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

/// A PAX record: `<length> <key>=<value>\n`, its length counting itself.
fn paxRecord(comptime key: []const u8, comptime value: []const u8) []const u8 {
    const body = " " ++ key ++ "=" ++ value ++ "\n";
    comptime var n = body.len + 1;
    inline while (std.fmt.comptimePrint("{d}", .{n}).len + body.len != n) n += 1;
    return std.fmt.comptimePrint("{d}", .{n}) ++ body;
}

test "stream (#633 security review): every header counted against the budget, links passed over too; no name kept per header" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A POSIX name past 100 bytes: its folder in the header's prefix.
    const long = "top/dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd/llllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllll";
    var many: std.ArrayList(TestEntry) = .empty;
    defer many.deinit(gpa);
    for (0..40) |_| try many.append(gpa, .{ .name = long, .kind = '2', .posix = true });
    try many.append(gpa, .{ .name = "top/a", .data = "a" });
    const gz = try testArchive(gpa, many.items);
    defer gpa.free(gz);
    var limits: Limits = .{ .archive = 1 << 20, .unpacked = 4096, .entries = 4, .flat = true, .skip_links = true };
    var top_buf: [256]u8 = undefined;
    try tmp.dir.createDir(io, "a", .default_dir);
    {
        var d = try tmp.dir.openDir(io, "a", .{});
        defer d.close(io);
        var r: std.Io.Reader = .fixed(gz);
        // 40 links' headers are 20 KiB of tar: past 4 KiB + 6 × 1 KiB.
        try testing.expectError(error.TooLarge, unpackTarGz(io, &r, d, limits, .{ .executables = .anywhere }, &top_buf));
    }
    // A few, within it: unpacked (it takes no allocator: no joined name
    // kept per header).
    const few = try testArchive(gpa, &.{ .{ .name = long, .kind = '2', .posix = true }, .{ .name = long, .kind = '2', .posix = true }, .{ .name = "top/a", .data = "a" } });
    defer gpa.free(few);
    limits.entries = 8;
    try tmp.dir.createDir(io, "b", .default_dir);
    var d = try tmp.dir.openDir(io, "b", .{});
    defer d.close(io);
    var r: std.Io.Reader = .fixed(few);
    try testing.expectEqualStrings("top", (try unpackTarGz(io, &r, d, limits, .{ .executables = .anywhere }, &top_buf)).?);
}

test "stream (#661 review): what follows tar's end is read at most 1 MiB, not drained to the stream's end" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tar = try testTar(gpa, &.{.{ .name = "top/a", .data = "a" }});
    defer gpa.free(tar);
    // 4 MiB of zeros after the end (stored here; deflated, a few KiB).
    const tailed = try gpa.alloc(u8, tar.len + (4 << 20));
    defer gpa.free(tailed);
    @memcpy(tailed[0..tar.len], tar);
    @memset(tailed[tar.len..], 0);
    const gz = try testGzip(gpa, tailed);
    defer gpa.free(gz);
    var top_buf: [256]u8 = undefined;
    var d = try tmp.dir.openDir(io, ".", .{});
    defer d.close(io);
    var r: std.Io.Reader = .fixed(gz);
    try testing.expectError(error.Malformed, unpackTarGz(io, &r, d, server_limits, .{ .executables = .anywhere }, &top_buf));
    // It stopped soon after 1 MiB: most of the stream left unread.
    try testing.expect(r.end - r.seek > 2 << 20);
}

test "pax (#633): extended headers' path and size taken, other keys and global headers passed over, bad records refused; read whole and as a stream" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const long = "kotlin-server/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/plugins/a-name-past-a-hundred-bytes.jar";
    const good = [_]TestEntry{
        .{ .name = "pax_global_header", .kind = 'g', .data = comptime paxRecord("comment", "abc") },
        .{ .name = "PaxHeaders/x", .kind = 'x', .data = comptime (paxRecord("mtime", "1700000000.5") ++ paxRecord("uid", "0")) },
        .{ .name = "kotlin-server/bin/intellij-server", .data = "#!", .mode = 0o755 },
        .{ .name = "PaxHeaders/y", .kind = 'x', .data = comptime paxRecord("path", long) },
        .{ .name = "kotlin-server/truncated-name", .data = "jar" },
    };
    const gz = try testArchive(gpa, &good);
    defer gpa.free(gz);
    var a = try readWith(gpa, gz, server_limits);
    defer a.deinit(gpa);
    try testing.expectEqualStrings("kotlin-server", a.top);
    try testing.expectEqual(2, a.entries.len);
    try testing.expectEqualStrings(long["kotlin-server/".len..], a.entries[1].path);
    try testing.expectEqualStrings("jar", a.entries[1].data);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var top_buf: [64]u8 = undefined;
    {
        var r: std.Io.Reader = .fixed(gz);
        try testing.expectEqualStrings("kotlin-server", (try unpackTarGz(io, &r, tmp.dir, server_limits, .{}, &top_buf)).?);
        var buf: [8]u8 = undefined;
        try testing.expectEqualStrings("jar", try tmp.dir.readFile(io, long, &buf));
    }
    const bad = [_][]const u8{
        "8 path=a\n", // its length says 8, it's 9
        "10 path=a", // no newline
        "x path=a\n",
        "10 patha\n\n", // no =
        comptime paxRecord("path", "../escape"),
        comptime paxRecord("size", "nope"),
    };
    for (bad, 0..) |rec, i| {
        const tgz = try testArchive(gpa, &.{ .{ .name = "x", .kind = 'x', .data = rec }, .{ .name = "t/a", .data = "1" } });
        defer gpa.free(tgz);
        try testing.expect(if (readWith(gpa, tgz, server_limits)) |got| blk: {
            var g = got;
            g.deinit(gpa);
            break :blk false;
        } else |_| true);
        var name_buf: [8]u8 = undefined;
        var d = try tmp.dir.createDirPathOpen(io, try std.fmt.bufPrint(&name_buf, "b{d}", .{i}), .{});
        defer d.close(io);
        var r: std.Io.Reader = .fixed(tgz);
        try testing.expect(if (unpackTarGz(io, &r, d, server_limits, .{}, &top_buf)) |_| false else |_| true);
    }
    // A size the extended header gives is the entry's.
    const sized = try testArchive(gpa, &.{ .{ .name = "x", .kind = 'x', .data = comptime paxRecord("size", "3") }, .{ .name = "t/a", .data = "abc" } });
    defer gpa.free(sized);
    var s = try readWith(gpa, sized, server_limits);
    defer s.deinit(gpa);
    try testing.expectEqualStrings("abc", s.entries[0].data);
}
