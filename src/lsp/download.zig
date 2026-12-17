// SPDX-License-Identifier: MIT

//! A language server's pinned download (#99): what a plugin's manifest
//! says to fetch for this system, and the program taken out of what came.
//!
//! A plugin's server is found on `PATH`, then in the plugin's `bin/`;
//! failing both, with a download for this system, the window offers it.
//! zui's `Frame.download` fetches it (checked against its SHA-256, at
//! most its `size`) beside the program as `bin/.<name>.download`; `install`
//! takes the program out of it by `format` and puts it in place:
//!
//! - `gz`: one gzip member, the program (RFC 1952);
//! - `tar.gz`: the regular file at `program` in a gzipped tar (POSIX
//!   ustar, GNU long names), nothing else written;
//! - `tar.xz`: as `tar.gz`, xz-compressed (std's xz; #263: zigtools' ZLS
//!   builds);
//! - `zip`: the entry named `program`, stored or deflated (APPNOTE 6.3.10
//!   §4.3), its CRC-32 checked; encrypted entries and ZIP64 refused;
//! - `none`: the download is the program.
//!
//! Only the program is written, as `bin/.<name>.new`, executable, then
//! renamed over `bin/<name>`: no path in an archive is ever followed.
//! https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT

const std = @import("std");
const zui = @import("zui");
const builtin = @import("builtin");
const archive = @import("../plugin_archive.zig");

/// A download, as large as a manifest may say.
pub const max_size = 512 << 20;
/// A program, unpacked, at most.
pub const max_program = 1 << 30;

pub const Format = enum { gz, tar_gz, tar_xz, zip, none };

/// One system's download, as the manifest pins it.
pub const Download = struct {
    /// `https://` only.
    url: []const u8,
    sha256: [32]u8,
    /// Bytes, as the manifest says: the download's limit, and the size
    /// the window offers.
    size: u64,
    format: Format,
    /// The program's path in a `tar.gz`, `tar.xz` or `zip`.
    program: []const u8 = "",
    /// Not pinned but asked of a catalog when it's offered (#263): `url`,
    /// `sha256` and `size` come from its answer (`lsp/catalog.zig`).
    catalog: ?@import("catalog.zig").Kind = null,
};

/// This system's name in a manifest's `download`, or null where swala
/// downloads nothing.
pub const system: ?[]const u8 = if (builtin.os.tag != .linux) null else switch (builtin.cpu.arch) {
    .x86_64 => "linux-x86_64",
    .aarch64 => "linux-aarch64",
    else => null,
};

pub const Error = archive.Error || error{
    /// The program isn't in the archive.
    NotInArchive,
};

/// The program's bytes out of `bytes`, a download in `format`; owned
/// (`none`: a copy).
pub fn unpack(gpa: std.mem.Allocator, bytes: []const u8, format: Format, program: []const u8) Error![]u8 {
    return switch (format) {
        .none => gpa.dupe(u8, bytes),
        .gz => archive.gunzipAtMost(gpa, bytes, max_program),
        .tar_gz => {
            const tar = try archive.gunzipAtMost(gpa, bytes, max_program);
            defer gpa.free(tar);
            const data = try archive.tarFile(tar, program) orelse return error.NotInArchive;
            return gpa.dupe(u8, data);
        },
        .tar_xz => {
            const tar = try unxz(gpa, bytes);
            defer gpa.free(tar);
            const data = try archive.tarFile(tar, program) orelse return error.NotInArchive;
            return gpa.dupe(u8, data);
        },
        .zip => unzipOne(gpa, bytes, program),
    };
}

/// An xz stream's bytes, at most `max_program`.
fn unxz(gpa: std.mem.Allocator, bytes: []const u8) Error![]u8 {
    var in: std.Io.Reader = .fixed(bytes);
    const buffer = try gpa.alloc(u8, 1 << 16);
    var d = std.compress.xz.Decompress.init(&in, gpa, buffer) catch {
        gpa.free(buffer);
        return error.Malformed;
    };
    defer d.deinit();
    return d.reader.allocRemaining(gpa, .limited(max_program)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => if (d.err) |de| switch (de) {
            error.OutOfMemory => error.OutOfMemory,
            error.EndOfStream => error.Truncated,
            else => error.Malformed,
        } else error.Malformed,
    };
}

/// Takes the program out of `bin/.<name>.download` and puts it in place as
/// `bin/<name>`, executable; the download is deleted either way.
pub fn install(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8, dl: Download) !void {
    const bytes = try readDownload(gpa, io, bin, name);
    defer gpa.free(bytes);
    return installFrom(gpa, io, bin, name, dl, bytes);
}

/// The download `bin/.<name>.download` read whole (at most `max_size`),
/// for checks made on the same bytes `installFrom` unpacks. Owned. One
/// that can't be read (too big above all) is deleted.
pub fn readDownload(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8) ![]u8 {
    return readLimited(gpa, io, bin, name, max_size);
}

fn readLimited(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8, limit: usize) ![]u8 {
    var dl_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const got = try std.fmt.bufPrint(&dl_buf, ".{s}.download", .{name});
    errdefer bin.deleteFile(io, got) catch {};
    return bin.readFileAlloc(io, got, gpa, .limited(limit));
}

/// `install` from `bytes`, the download as read once: unpacked only
/// when its SHA-256 is `dl`'s (the file may have changed since the
/// download was checked), the download deleted either way.
pub fn installFrom(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8, dl: Download, bytes: []const u8) !void {
    var dl_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const got = try std.fmt.bufPrint(&dl_buf, ".{s}.download", .{name});
    defer bin.deleteFile(io, got) catch {};
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    if (!std.mem.eql(u8, &sum, &dl.sha256)) return error.Checksum;
    const program = try unpack(gpa, bytes, dl.format, dl.program);
    defer gpa.free(program);
    var new_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const new = try std.fmt.bufPrint(&new_buf, ".{s}.new", .{name});
    bin.deleteFile(io, new) catch {};
    errdefer bin.deleteFile(io, new) catch {};
    try bin.writeFile(io, .{ .sub_path = new, .data = program, .flags = .{ .exclusive = true, .permissions = .executable_file } });
    try bin.rename(new, bin, name, io);
}

/// The path the download goes to before `install`: `<bin>/.<name>.download`.
pub fn partPath(buf: []u8, bin: []const u8, name: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.{s}.download", .{ bin, name });
}

// --- zip

const eocd_sig = 0x06054b50;
const central_sig = 0x02014b50;
const local_sig = 0x04034b50;

/// The entry named `want` in a zip, read from its central directory.
fn unzipOne(gpa: std.mem.Allocator, zip: []const u8, want: []const u8) Error![]u8 {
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
    if (count > archive.max_entries * 16) return error.TooLarge;
    if (@as(u64, cd_at) + cd_size > eocd) return error.Malformed;
    var at: usize = cd_at;
    for (0..count) |_| {
        if (at + 46 > eocd) return error.Truncated;
        const c = zip[at..];
        if (le32(c) != central_sig) return error.Malformed;
        const flags = le16(c[8..]);
        const method = le16(c[10..]);
        const crc = le32(c[16..]);
        const packed_size = le32(c[20..]);
        const size = le32(c[24..]);
        const name_len = le16(c[28..]);
        const extra_len = le16(c[30..]);
        const comment_len = le16(c[32..]);
        const local_at = le32(c[42..]);
        const next = at + 46 + name_len + extra_len + comment_len;
        if (next > eocd) return error.Truncated;
        const name = c[46..][0..name_len];
        at = next;
        if (!std.mem.eql(u8, name, want)) continue;
        if (flags & 1 != 0) return error.Unsupported; // encrypted
        if (packed_size == 0xffffffff or size == 0xffffffff or local_at == 0xffffffff) return error.Unsupported;
        if (size > max_program) return error.TooLarge;
        // The local header: its own name and extra lengths.
        if (@as(u64, local_at) + 30 > cd_at) return error.Malformed;
        const l = zip[local_at..];
        if (le32(l) != local_sig) return error.Malformed;
        const data_at = @as(u64, local_at) + 30 + le16(l[26..]) + le16(l[28..]);
        if (data_at + packed_size > cd_at) return error.Truncated;
        const data = zip[@intCast(data_at)..][0..packed_size];
        const out = switch (method) {
            0 => if (packed_size != size) return error.Malformed else try gpa.dupe(u8, data),
            8 => zui.media.inflate.inflate(gpa, data, size) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.Malformed, // past the size it says
                error.Truncated => error.Truncated,
                else => error.Malformed,
            },
            else => return error.Unsupported,
        };
        errdefer gpa.free(out);
        if (out.len != size or std.hash.Crc32.hash(out) != crc) return error.Malformed;
        return out;
    }
    return error.NotInArchive;
}

fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}

fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

// --- tests

const testing = std.testing;

/// A zip of `files`, stored (method 0), as `zip -0` writes it.
pub fn testZip(gpa: std.mem.Allocator, files: []const struct { []const u8, []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var central: std.ArrayList(u8) = .empty;
    defer central.deinit(gpa);
    for (files) |file| {
        const name, const data = file;
        const at: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(data);
        try putInts(gpa, &out, &.{ .{ 4, local_sig }, .{ 2, 20 }, .{ 2, 0 }, .{ 2, 0 }, .{ 4, 0 }, .{ 4, crc }, .{ 4, data.len }, .{ 4, data.len }, .{ 2, name.len }, .{ 2, 0 } });
        try out.appendSlice(gpa, name);
        try out.appendSlice(gpa, data);
        try putInts(gpa, &central, &.{ .{ 4, central_sig }, .{ 2, 20 }, .{ 2, 20 }, .{ 2, 0 }, .{ 2, 0 }, .{ 4, 0 }, .{ 4, crc }, .{ 4, data.len }, .{ 4, data.len }, .{ 2, name.len }, .{ 2, 0 }, .{ 2, 0 }, .{ 2, 0 }, .{ 2, 0 }, .{ 4, 0 }, .{ 4, at } });
        try central.appendSlice(gpa, name);
    }
    const cd_at = out.items.len;
    try out.appendSlice(gpa, central.items);
    try putInts(gpa, &out, &.{ .{ 4, eocd_sig }, .{ 2, 0 }, .{ 2, 0 }, .{ 2, files.len }, .{ 2, files.len }, .{ 4, central.items.len }, .{ 4, cd_at }, .{ 2, 0 } });
    return out.toOwnedSlice(gpa);
}

fn putInts(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ints: []const struct { u8, usize }) !void {
    for (ints) |it| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, @intCast(it[1]), .little);
        try out.appendSlice(gpa, b[0..it[0]]);
    }
}

test "server downloads (#99): each format gives the program; one missing from its archive is said" {
    const gpa = testing.allocator;
    const program = "\x7fELF the server";
    const gz = try archive.testGzip(gpa, program);
    defer gpa.free(gz);
    const tgz = try archive.testArchive(gpa, &.{ .{ .name = "ra/", .kind = '5' }, .{ .name = "ra/bin/rust-analyzer", .data = program, .mode = 0o755 }, .{ .name = "ra/README", .data = "hi" } });
    defer gpa.free(tgz);
    const zip = try testZip(gpa, &.{ .{ "README", "hi" }, .{ "bin/ra", program } });
    defer gpa.free(zip);
    for ([_]struct { Format, []const u8, []const u8 }{
        .{ .none, program, "" },
        .{ .gz, gz, "" },
        .{ .tar_gz, tgz, "ra/bin/rust-analyzer" },
        .{ .zip, zip, "bin/ra" },
    }) |c| {
        const got = try unpack(gpa, c[1], c[0], c[2]);
        defer gpa.free(got);
        try testing.expectEqualStrings(program, got);
    }
    try testing.expectError(error.NotInArchive, unpack(gpa, tgz, .tar_gz, "ra/bin/other"));
    try testing.expectError(error.NotInArchive, unpack(gpa, zip, .zip, "../bin/ra"));
}

fn tryUnpack(bytes: []const u8, format: Format, program: []const u8) void {
    const got = unpack(testing.allocator, bytes, format, program) catch return;
    testing.allocator.free(got);
}

test "server downloads (#99): every prefix and byte flip of a gz, tar.gz and zip is refused or gives bytes, never a crash" {
    const gpa = testing.allocator;
    const program = "the server program, a few bytes long";
    const gz = try archive.testGzip(gpa, program);
    defer gpa.free(gz);
    const tgz = try archive.testArchive(gpa, &.{.{ .name = "ra/bin/ra", .data = program, .mode = 0o755 }});
    defer gpa.free(tgz);
    const zip = try testZip(gpa, &.{.{ "bin/ra", program }});
    defer gpa.free(zip);
    for ([_]struct { Format, []const u8, []const u8 }{ .{ .gz, gz, "" }, .{ .tar_gz, tgz, "ra/bin/ra" }, .{ .zip, zip, "bin/ra" } }) |c| {
        for (0..c[1].len) |n| tryUnpack(c[1][0..n], c[0], c[2]);
        const copy = try gpa.dupe(u8, c[1]);
        defer gpa.free(copy);
        for (0..copy.len) |i| {
            copy[i] ^= 0xff;
            tryUnpack(copy, c[0], c[2]);
            copy[i] ^= 0xff;
        }
    }
}

test "server downloads (#99): a hostile zip: an entry past its data, a wrong CRC, encryption and ZIP64 are refused" {
    const gpa = testing.allocator;
    const zip = try testZip(gpa, &.{.{ "ra", "program" }});
    defer gpa.free(zip);
    // The central directory's size past the local data.
    var big = try gpa.dupe(u8, zip);
    defer gpa.free(big);
    const cd_at = le32(zip[zip.len - 6 ..]);
    std.mem.writeInt(u32, big[cd_at + 20 ..][0..4], 1000, .little);
    try testing.expectError(error.Truncated, unpack(gpa, big, .zip, "ra"));
    // A CRC that doesn't match.
    var bad = try gpa.dupe(u8, zip);
    defer gpa.free(bad);
    bad[cd_at + 16] ^= 1;
    try testing.expectError(error.Malformed, unpack(gpa, bad, .zip, "ra"));
    // Encrypted.
    var enc = try gpa.dupe(u8, zip);
    defer gpa.free(enc);
    enc[cd_at + 8] |= 1;
    try testing.expectError(error.Unsupported, unpack(gpa, enc, .zip, "ra"));
    // ZIP64's markers.
    var z64 = try gpa.dupe(u8, zip);
    defer gpa.free(z64);
    std.mem.writeInt(u32, z64[z64.len - 6 ..][0..4], 0xffffffff, .little);
    try testing.expectError(error.Unsupported, unpack(gpa, z64, .zip, "ra"));
}

test "server downloads (#99): a tar.gz's link or folder named as the program isn't taken" {
    const gpa = testing.allocator;
    const tgz = try archive.testArchive(gpa, &.{ .{ .name = "ra/bin/", .kind = '5' }, .{ .name = "ra/bin/ra", .kind = '2' } });
    defer gpa.free(tgz);
    try testing.expectError(error.NotInArchive, unpack(gpa, tgz, .tar_gz, "ra/bin/ra"));
    try testing.expectError(error.NotInArchive, unpack(gpa, tgz, .tar_gz, "ra/bin/"));
}

test "server downloads (#99): install puts the program in place, executable, and deletes the download" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gz = try archive.testGzip(testing.allocator, "program");
    defer testing.allocator.free(gz);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".ra.download", .data = gz });
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &sum, .{});
    try install(testing.allocator, testing.io, tmp.dir, "ra", .{ .url = "https://x", .sha256 = sum, .size = gz.len, .format = .gz });
    const st = try tmp.dir.statFile(testing.io, "ra", .{});
    if (comptime std.Io.File.Permissions.has_executable_bit) try testing.expect(st.permissions.toMode() & 0o100 != 0);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, ".ra.download", .{}));
    // A broken download: nothing put in place, the download gone.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".rb.download", .data = "not gzip at all, no" });
    std.crypto.hash.sha2.Sha256.hash("not gzip at all, no", &sum, .{});
    try testing.expectError(error.Malformed, install(testing.allocator, testing.io, tmp.dir, "rb", .{ .url = "https://x", .sha256 = sum, .size = 19, .format = .gz }));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "rb", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, ".rb.download", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, ".rb.new", .{}));
}

test "tar.xz (#263): the program taken out of an xz tar; a link, a missing program, cut or flipped bytes refused" {
    const good = @embedFile("../testdata/download/zls.tar.xz");
    const got = try unpack(testing.allocator, good, .tar_xz, "zls");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("#!/bin/sh\necho zls\n", got);
    try testing.expectError(error.NotInArchive, unpack(testing.allocator, good, .tar_xz, "zig"));
    // A link named as the program is never followed.
    try testing.expect(std.meta.isError(unpack(testing.allocator, @embedFile("../testdata/download/zls-link.tar.xz"), .tar_xz, "zls")));
    for (0..good.len) |n| if (unpack(testing.allocator, good[0..n], .tar_xz, "zls")) |b| testing.allocator.free(b) else |_| {};
    var buf: [good.len]u8 = good.*;
    for (0..good.len) |i| {
        buf[i] ^= 0x20;
        if (unpack(testing.allocator, &buf, .tar_xz, "zls")) |b| testing.allocator.free(b) else |_| {}
        buf[i] ^= 0x20;
    }
}

test "server downloads (#298 review): install unpacks only the bytes its SHA-256 names, read once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gz = try archive.testGzip(testing.allocator, "program");
    defer testing.allocator.free(gz);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &sum, .{});
    // Changed on disk after the download was checked: refused.
    const other = try archive.testGzip(testing.allocator, "swapped");
    defer testing.allocator.free(other);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".ra.download", .data = other });
    try testing.expectError(error.Checksum, install(testing.allocator, testing.io, tmp.dir, "ra", .{ .url = "https://x", .sha256 = sum, .size = gz.len, .format = .gz }));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "ra", .{}));
}

test "download (#332 review): a download that can't be read (past its limit) is deleted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".srv.download", .data = "0123456789" });
    try testing.expectError(error.StreamTooLong, readLimited(testing.allocator, testing.io, tmp.dir, "srv", 4));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, ".srv.download", .{}));
}
