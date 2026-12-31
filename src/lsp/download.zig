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
    /// Not pinned but asked of a catalog when it's offered (#263, #611):
    /// `url`, `sha256`, `size` and `version` come from its answer
    /// (`lsp/catalog.zig`), described by the plugin.
    catalog: ?@import("catalog.zig").Catalog = null,
    /// `"unpack": "all"` (#359): the package unpacked whole into
    /// `bin/<name>.pkg/` (an npm tarball's top folder, `package/`, left
    /// out), `bin/<name>` a link to `program` in it: a Node server
    /// whose script imports the files beside it. `tar.gz` only.
    whole: bool = false,
    /// Packages the server needs beside its own (`with`, #359), each
    /// unpacked whole into `bin/<name>.with/<package>/` before the
    /// program is put in place, so a program there means they are too.
    with: []const Package = &.{},
    /// The version the manifest pins (#603), leading its install
    /// folder's name (`installs.versionName`); "" for none.
    version: []const u8 = "",
    /// This system's values for `${download.<name>}` in the server's
    /// command and settings (#633: JDT LS's `config_linux_arm`).
    vars: []const Var = &.{},
};

/// A download's `vars` entry.
pub const Var = struct { name: []const u8, value: []const u8 };

/// `vars` at most.
pub const max_vars = 8;

/// A package a server's download brings with it (#359): TypeScript for
/// typescript-language-server. Its folder is `${download:<name>}` in the
/// server's settings. A gzipped tar, unpacked whole.
pub const Package = struct {
    /// `a-z`, `0-9`, `-`, `_`, `.`: a folder's name.
    name: []const u8,
    url: []const u8,
    sha256: [32]u8,
    size: u64,
};

/// At most this many packages with a server.
pub const max_with = 4;

/// `d` with its own copies of its strings, for `free`.
pub fn copy(gpa: std.mem.Allocator, d: Download) error{OutOfMemory}!Download {
    var out = d;
    out.url = try gpa.dupe(u8, d.url);
    errdefer gpa.free(out.url);
    out.program = try gpa.dupe(u8, d.program);
    errdefer gpa.free(out.program);
    out.version = try gpa.dupe(u8, d.version);
    errdefer gpa.free(out.version);
    if (d.catalog) |c| out.catalog = try @import("catalog.zig").copy(gpa, c);
    errdefer if (out.catalog) |c| @import("catalog.zig").free(gpa, c);
    const with = try gpa.alloc(Package, d.with.len);
    var n: usize = 0;
    errdefer {
        for (with[0..n]) |p| {
            gpa.free(p.name);
            gpa.free(p.url);
        }
        gpa.free(with);
    }
    for (d.with, with) |p, *w| {
        const name = try gpa.dupe(u8, p.name);
        errdefer gpa.free(name);
        w.* = .{ .name = name, .url = try gpa.dupe(u8, p.url), .sha256 = p.sha256, .size = p.size };
        n += 1;
    }
    out.with = with;
    const vars = try gpa.alloc(Var, d.vars.len);
    var m: usize = 0;
    errdefer {
        for (vars[0..m]) |x| {
            gpa.free(x.name);
            gpa.free(x.value);
        }
        gpa.free(vars);
    }
    for (d.vars, vars) |x, *w| {
        const vname = try gpa.dupe(u8, x.name);
        errdefer gpa.free(vname);
        w.* = .{ .name = vname, .value = try gpa.dupe(u8, x.value) };
        m += 1;
    }
    out.vars = vars;
    return out;
}

/// Frees what `copy` made.
pub fn free(gpa: std.mem.Allocator, d: Download) void {
    for (d.vars) |x| {
        gpa.free(x.name);
        gpa.free(x.value);
    }
    gpa.free(d.vars);
    if (d.catalog) |c| @import("catalog.zig").free(gpa, c);
    gpa.free(d.version);
    for (d.with) |p| {
        gpa.free(p.name);
        gpa.free(p.url);
    }
    gpa.free(d.with);
    gpa.free(d.program);
    gpa.free(d.url);
}

test "download (#359): copied whole, its packages too; out of memory at any point leaks nothing" {
    const with = [_]Package{ .{ .name = "typescript", .url = "https://e.org/t.tgz", .sha256 = @splat(1), .size = 2 }, .{ .name = "b", .url = "https://e.org/b", .sha256 = @splat(2), .size = 3 } };
    const d: Download = .{ .url = "https://e.org/p.tgz", .sha256 = @splat(3), .size = 4, .format = .tar_gz, .program = "lib/cli.mjs", .whole = true, .with = &with, .catalog = @import("catalog.zig").zigForTest(undefined), .vars = &.{.{ .name = "config", .value = "config_linux" }} };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, x: Download) !void {
            const c = try copy(gpa, x);
            defer free(gpa, c);
            try std.testing.expect(c.whole);
            try std.testing.expectEqualStrings("typescript", c.with[0].name);
            try std.testing.expect(c.with[1].url.ptr != x.with[1].url.ptr);
            // #611: its catalog's strings its own too.
            try std.testing.expect(c.catalog.?.url.ptr != x.catalog.?.url.ptr);
            try std.testing.expectEqualStrings("config_linux", c.vars[0].value);
        }
    }.run, .{d});
}

/// This system's name in a manifest's `download`, or null where swala
/// downloads nothing.
pub const system: ?[]const u8 = if (builtin.os.tag != .linux) null else switch (builtin.cpu.arch) {
    .x86_64 => "linux-x86_64",
    .aarch64 => "linux-aarch64",
    else => null,
};

/// The C library this system's programs are built for (#580): a glibc
/// build can't start where glibc's loader isn't (Alpine without its
/// compatibility layer). Set once by main (`detectLibc`) before plugins
/// are read; glibc until then.
pub const Libc = enum { glibc, musl };
pub var libc: Libc = .glibc;

/// musl where `system` has no glibc loader under `root` ("" the real
/// one); glibc elsewhere, and where swala downloads nothing.
pub fn detectLibc(io: std.Io, root: []const u8) Libc {
    const sys = system orelse return .glibc;
    return if (@import("runtime.zig").nodeRunsUnder(io, root, sys)) .glibc else .musl;
}

/// The key a manifest's `download` has for this system now: `system`,
/// with `-musl` on a musl system (only a musl build is offered there).
pub fn key(buf: *[32]u8) ?[]const u8 {
    const sys = system orelse return null;
    return switch (libc) {
        .glibc => sys,
        .musl => std.fmt.bufPrint(buf, "{s}-musl", .{sys}) catch unreachable,
    };
}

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
    if (dl.whole and dl.format == .tar_gz) return installStreamed(gpa, io, bin, name, dl);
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
    if (dl.whole) return installWhole(gpa, io, bin, name, dl, bytes);
    const program = try unpack(gpa, bytes, dl.format, dl.program);
    defer gpa.free(program);
    var new_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const new = try std.fmt.bufPrint(&new_buf, ".{s}.new", .{name});
    bin.deleteFile(io, new) catch {};
    errdefer bin.deleteFile(io, new) catch {};
    try bin.writeFile(io, .{ .sub_path = new, .data = program, .flags = .{ .exclusive = true, .permissions = .executable_file } });
    try bin.rename(new, bin, name, io);
}

/// `"unpack": "all"`: the package in `bin/<name>.pkg/`, then `bin/<name>`
/// a link to its program there (relative, so the folder can move).
fn installWhole(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8, dl: Download, bytes: []const u8) !void {
    var pkg_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const pkg = try std.fmt.bufPrint(&pkg_buf, "{s}.pkg", .{name});
    try putTree(gpa, io, bin, pkg, bytes, dl.format, dl.program);
    return linkProgram(io, bin, name, pkg, dl.program);
}

/// A whole `tar.gz` installed from `bin/.<name>.download` as it's read
/// (#633): nothing of it held in memory, its SHA-256 worked out on the
/// same read and checked before the package is put in place (the file
/// may have changed since the download was checked). The download is
/// deleted either way.
fn installStreamed(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8, dl: Download) !void {
    var dl_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const got = try std.fmt.bufPrint(&dl_buf, ".{s}.download", .{name});
    defer bin.deleteFile(io, got) catch {};
    var f = try bin.openFile(io, got, .{});
    defer f.close(io);
    // Its size a limit, as the download was held to.
    if ((try f.stat(io)).size > @min(dl.size, max_size)) return error.TooLarge;
    var read_buf: [64 << 10]u8 = undefined;
    var fr = f.reader(io, &read_buf);
    var hash_buf: [64 << 10]u8 = undefined;
    var hashed = fr.interface.hashed(std.crypto.hash.sha2.Sha256.init(.{}), &hash_buf);
    var pkg_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const pkg = try std.fmt.bufPrint(&pkg_buf, "{s}.pkg", .{name});
    try putTreeFrom(gpa, io, bin, pkg, &hashed.reader, dl.program, .{ .hashed = &hashed, .want = dl.sha256 });
    return linkProgram(io, bin, name, pkg, dl.program);
}

/// `bin/<name>` a link to `program` in `bin/<pkg>` (relative, so the
/// folder can move).
fn linkProgram(io: std.Io, bin: std.Io.Dir, name: []const u8, pkg: []const u8, program: []const u8) !void {
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "{s}/{s}", .{ pkg, program });
    var new_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const new = try std.fmt.bufPrint(&new_buf, ".{s}.new", .{name});
    bin.deleteFile(io, new) catch {};
    try bin.symLink(io, target, new, .{});
    errdefer bin.deleteFile(io, new) catch {};
    try bin.rename(new, bin, name, io);
}

/// A streamed install's check: the SHA-256 of what `hashed` read.
const Verify = struct {
    hashed: *std.Io.Reader.Hashed(std.crypto.hash.sha2.Sha256),
    want: [32]u8,

    /// The rest read and the sum compared.
    fn holds(v: Verify) bool {
        _ = v.hashed.reader.discardRemaining() catch return false;
        var sum: [32]u8 = undefined;
        v.hashed.hasher.final(&sum);
        return std.mem.eql(u8, &sum, &v.want);
    }
};

/// A `tar.gz` read from `in`, unpacked as it comes into `.<sub>.raw`,
/// then its package (the folder at its top, else all of it) renamed to
/// `.<sub>.new` and swapped in as `putTree` does. With `verify`, nothing
/// is put in place unless the bytes read are the ones pinned: a failure
/// on bytes that aren't is `Checksum`.
fn putTreeFrom(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, sub: []const u8, in: *std.Io.Reader, program: []const u8, verify: ?Verify) !void {
    // #633: a package's links passed over, never written (a JRE's
    // `legal/` copies of its licenses, kotlin-server's).
    var limits = archive.server_limits;
    limits.skip_links = true;
    var raw_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const raw = try std.fmt.bufPrint(&raw_buf, ".{s}.raw", .{sub});
    var tmp_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, ".{s}.new", .{sub});
    var old_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const old = try std.fmt.bufPrint(&old_buf, ".{s}.old", .{sub});
    dir.deleteTree(io, raw) catch {};
    dir.deleteTree(io, tmp) catch {};
    try dir.createDir(io, raw, .default_dir);
    defer dir.deleteTree(io, raw) catch {};
    var top_buf: [std.fs.max_name_bytes]u8 = undefined;
    const top = top: {
        var d = try dir.openDir(io, raw, .{});
        defer d.close(io);
        break :top archive.unpackTarGz(gpa, io, in, d, limits, .{ .executables = .anywhere }, &top_buf) catch |e| {
            if (verify) |v| if (!v.holds()) return error.Checksum;
            return e;
        };
    };
    if (verify) |v| if (!v.holds()) return error.Checksum;
    if (top) |t| {
        var d = try dir.openDir(io, raw, .{});
        defer d.close(io);
        try d.rename(t, dir, tmp, io);
    } else try dir.rename(raw, dir, tmp, io);
    errdefer dir.deleteTree(io, tmp) catch {};
    {
        var d = try dir.openDir(io, tmp, .{});
        defer d.close(io);
        if (program.len > 0) {
            var f = d.openFile(io, program, .{}) catch return error.NotInArchive;
            defer f.close(io);
            const st = try f.stat(io);
            if (st.kind != .file) return error.NotInArchive;
            // Executable as unpacked (umask applied) when it wasn't: its
            // read bits copied to execute, write bits left alone. A chmod
            // takes no umask, so `.executable_file` would make it 0777.
            if (builtin.os.tag != .windows) {
                const mode = st.permissions.toMode();
                if (mode & 0o111 == 0) try f.setPermissions(io, .fromMode(mode | (mode & 0o444) >> 2));
            }
        }
    }
    dir.deleteTree(io, old) catch {};
    dir.rename(sub, dir, old, io) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    try dir.rename(tmp, dir, sub, io);
    dir.deleteTree(io, old) catch {};
}

/// `gz`'s package unpacked whole as `dir/<sub>`: written beside it as
/// `.<sub>.new`, then renamed over the one there (moved aside first, and
/// deleted). `program`, when given, must be a file in it, and is made
/// executable. Paths and sizes as `plugin_archive.server_limits` allow.
fn putTree(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, sub: []const u8, bytes: []const u8, format: Format, program: []const u8) !void {
    // #633: a tar.gz unpacked as it's read, from memory too: what it
    // unpacks to is never held whole.
    if (format != .zip) {
        var r: std.Io.Reader = .fixed(bytes);
        return putTreeFrom(gpa, io, dir, sub, &r, program, null);
    }
    var limits = archive.server_limits;
    limits.skip_links = true;
    // A zip is read whole (its directory is at its end), so it keeps the
    // in-memory bound.
    limits.unpacked = @min(limits.unpacked, archive.max_zip_unpacked);
    var a = try archive.readZip(gpa, bytes, limits);
    defer a.deinit(gpa);
    if (program.len > 0) for (a.entries) |e| {
        if (e.kind == .file and std.mem.eql(u8, e.path, program)) break;
    } else return error.NotInArchive;
    var tmp_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, ".{s}.new", .{sub});
    var old_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const old = try std.fmt.bufPrint(&old_buf, ".{s}.old", .{sub});
    dir.deleteTree(io, tmp) catch {};
    try dir.createDir(io, tmp, .default_dir);
    errdefer dir.deleteTree(io, tmp) catch {};
    {
        var d = try dir.openDir(io, tmp, .{});
        defer d.close(io);
        try archive.unpackWith(&a, io, d, .{ .executables = .anywhere, .program = program });
    }
    dir.deleteTree(io, old) catch {};
    dir.rename(sub, dir, old, io) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    try dir.rename(tmp, dir, sub, io);
    dir.deleteTree(io, old) catch {};
}

/// Takes `pkg` out of `bin/.<server>.with-<name>.download` into
/// `bin/<server>.with/<name>/` when its SHA-256 is the one pinned; the
/// download deleted either way.
pub fn installPackage(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, server: []const u8, pkg: Package) !void {
    var dl_buf: [2 * std.fs.max_name_bytes + 32]u8 = undefined;
    const got = try std.fmt.bufPrint(&dl_buf, ".{s}.with-{s}.download", .{ server, pkg.name });
    defer bin.deleteFile(io, got) catch {};
    const bytes = try bin.readFileAlloc(io, got, gpa, .limited(max_size));
    defer gpa.free(bytes);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    if (!std.mem.eql(u8, &sum, &pkg.sha256)) return error.Checksum;
    var with_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    const with = try std.fmt.bufPrint(&with_buf, "{s}.with", .{server});
    try bin.createDirPath(io, with);
    var d = try bin.openDir(io, with, .{});
    defer d.close(io);
    try putTree(gpa, io, d, pkg.name, bytes, .tar_gz, "");
}

/// `${download:<name>}` in `v`'s strings (a server's settings) made the
/// folder of the package `name` it brings with it (#359), under `bin`
/// for the program `server`; in `a`. Keys, other variables and names it
/// doesn't bring are left as written.
pub fn fillPackages(a: std.mem.Allocator, v: *std.json.Value, bin: []const u8, server: []const u8, with: []const Package) error{OutOfMemory}!void {
    switch (v.*) {
        .string => |text| {
            if (std.mem.indexOf(u8, text, "${download:") == null) return;
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < text.len) {
                const open = "${download:";
                const end = if (std.mem.startsWith(u8, text[i..], open)) std.mem.indexOfScalarPos(u8, text, i, '}') else null;
                if (end) |e| {
                    const name = text[i + open.len .. e];
                    const known = for (with) |p| {
                        if (std.mem.eql(u8, p.name, name)) break true;
                    } else false;
                    if (known) try out.print(a, "{s}/{s}.with/{s}", .{ bin, server, name }) else try out.appendSlice(a, text[i .. e + 1]);
                    i = e + 1;
                } else {
                    try out.append(a, text[i]);
                    i += 1;
                }
            }
            v.* = .{ .string = out.items };
        },
        .array => |*arr| for (arr.items) |*x| try fillPackages(a, x, bin, server, with),
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |e| try fillPackages(a, e.value_ptr, bin, server, with);
        },
        else => {},
    }
}

/// Where `pkg`'s download goes: `<bin>/.<server>.with-<name>.download`.
pub fn packagePartPath(buf: []u8, bin: []const u8, server: []const u8, name: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.{s}.with-{s}.download", .{ bin, server, name });
}

/// A package's folder once installed: `<bin>/<server>.with/<name>`.
pub fn packageDir(buf: []u8, bin: []const u8, server: []const u8, name: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}.with/{s}", .{ bin, server, name });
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
    const zs = try archive.zipEntries(gpa, zip, archive.max_entries * 16);
    defer gpa.free(zs);
    for (zs) |z| if (std.mem.eql(u8, z.name, want)) return archive.zipData(gpa, z, max_program);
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
        const flipped = try gpa.dupe(u8, c[1]);
        defer gpa.free(flipped);
        for (0..flipped.len) |i| {
            flipped[i] ^= 0xff;
            tryUnpack(flipped, c[0], c[2]);
            flipped[i] ^= 0xff;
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

fn testDownload(gz: []const u8, program: []const u8) Download {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &sum, .{});
    return .{ .url = "https://example.org/p.tgz", .sha256 = sum, .size = gz.len, .format = .tar_gz, .program = program, .whole = true };
}

test "download (#359): a package unpacked whole, bin/<name> its program; installed again, the old one gone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const v1 = try archive.testArchive(gpa, &.{
        .{ .name = "package/lib/cli.mjs", .data = "import('./server.js')" },
        .{ .name = "package/lib/server.js", .data = "one" },
        .{ .name = "package/lib/old.js", .data = "old" },
    });
    defer gpa.free(v1);
    try tmp.dir.writeFile(io, .{ .sub_path = ".ls.download", .data = v1 });
    try install(gpa, io, tmp.dir, "ls", testDownload(v1, "lib/cli.mjs"));
    // The program through bin/ls; what it imports beside it.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("import('./server.js')", try tmp.dir.readFile(io, "ls", &buf));
    try std.testing.expectEqualStrings("one", try tmp.dir.readFile(io, "ls.pkg/lib/server.js", &buf));
    // Runnable as a program is (the launch checks the execute bit).
    try std.testing.expect((try tmp.dir.statFile(io, "ls", .{})).permissions.toMode() & 0o111 != 0);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".ls.download", .{}));
    // A newer one replaces it whole.
    const v2 = try archive.testArchive(gpa, &.{
        .{ .name = "package/lib/cli.mjs", .data = "two" },
        .{ .name = "package/lib/server.js", .data = "two" },
    });
    defer gpa.free(v2);
    try tmp.dir.writeFile(io, .{ .sub_path = ".ls.download", .data = v2 });
    try install(gpa, io, tmp.dir, "ls", testDownload(v2, "lib/cli.mjs"));
    try std.testing.expectEqualStrings("two", try tmp.dir.readFile(io, "ls", &buf));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ls.pkg/lib/old.js", .{}));
    // One without its program: refused, the install there kept.
    const v3 = try archive.testArchive(gpa, &.{.{ .name = "package/lib/other.js", .data = "3" }});
    defer gpa.free(v3);
    try tmp.dir.writeFile(io, .{ .sub_path = ".ls.download", .data = v3 });
    try std.testing.expectError(error.NotInArchive, install(gpa, io, tmp.dir, "ls", testDownload(v3, "lib/cli.mjs")));
    try std.testing.expectEqualStrings("two", try tmp.dir.readFile(io, "ls", &buf));
}

test "download (#359): a package a server brings with it, in <server>.with/<name>" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gz = try archive.testArchive(gpa, &.{.{ .name = "package/lib/tsserver.js", .data = "ts" }});
    defer gpa.free(gz);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &sum, .{});
    const pkg: Package = .{ .name = "typescript", .url = "https://example.org/t.tgz", .sha256 = sum, .size = gz.len };
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("/b/.tsls.with-typescript.download", try packagePartPath(&pbuf, "/b", "tsls", "typescript"));
    try std.testing.expectEqualStrings("/b/tsls.with/typescript", try packageDir(&pbuf, "/b", "tsls", "typescript"));
    try tmp.dir.writeFile(io, .{ .sub_path = ".tsls.with-typescript.download", .data = gz });
    try installPackage(gpa, io, tmp.dir, "tsls", pkg);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ts", try tmp.dir.readFile(io, "tsls.with/typescript/lib/tsserver.js", &buf));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".tsls.with-typescript.download", .{}));
    // Not the bytes pinned: refused, nothing written.
    var other = pkg;
    other.sha256[0] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = ".tsls.with-typescript.download", .data = gz });
    try std.testing.expectError(error.Checksum, installPackage(gpa, io, tmp.dir, "tsls", other));
}

test "download (#359): ${download:<name>} in a server's settings is its package's folder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var v = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{ "tsserver": { "fallbackPath": "${download:typescript}/lib", "args": ["--x", "${download:nope}", "${env:HOME}"] }, "n": 1 }
    , .{});
    const with = [_]Package{.{ .name = "typescript", .url = "https://e.org/t", .sha256 = @splat(0), .size = 1 }};
    try fillPackages(a, &v, "/data/servers/ts/bin", "tsls", &with);
    const ts = v.object.get("tsserver").?.object;
    try std.testing.expectEqualStrings("/data/servers/ts/bin/tsls.with/typescript/lib", ts.get("fallbackPath").?.string);
    // A package it doesn't bring, and other variables: as written.
    try std.testing.expectEqualStrings("${download:nope}", ts.get("args").?.array.items[1].string);
    try std.testing.expectEqualStrings("${env:HOME}", ts.get("args").?.array.items[2].string);
    try std.testing.expectEqual(1, v.object.get("n").?.integer);
}

test "the download key (#580): the system's on glibc, with -musl where glibc's loader is missing" {
    const sys = system orelse return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try testing.expectEqual(Libc.musl, detectLibc(testing.io, root));
    const loader = if (std.mem.eql(u8, sys, "linux-x86_64")) "lib64/ld-linux-x86-64.so.2" else "lib/ld-linux-aarch64.so.1";
    try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(loader).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = loader, .data = "" });
    try testing.expectEqual(Libc.glibc, detectLibc(testing.io, root));
    const was = libc;
    defer libc = was;
    var k: [32]u8 = undefined;
    libc = .glibc;
    try testing.expectEqualStrings(sys, key(&k).?);
    libc = .musl;
    try testing.expect(std.mem.endsWith(u8, key(&k).?, "-musl"));
}

test "download (#633): unpacked whole from a zip, and from a tar with no folder at its top (JDT LS's), the program made runnable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const zip = try testZip(gpa, &.{ .{ "kotlin-lsp/kotlin-lsp.sh", "#!/bin/sh" }, .{ "kotlin-lsp/lib/a.jar", "jar" } });
    defer gpa.free(zip);
    try tmp.dir.writeFile(io, .{ .sub_path = ".kt.download", .data = zip });
    var dl = testDownload(zip, "kotlin-lsp.sh");
    dl.format = .zip;
    try install(gpa, io, tmp.dir, "kt", dl);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("#!/bin/sh", try tmp.dir.readFile(io, "kt", &buf));
    try std.testing.expectEqualStrings("jar", try tmp.dir.readFile(io, "kt.pkg/lib/a.jar", &buf));
    try std.testing.expect((try tmp.dir.statFile(io, "kt", .{})).permissions.toMode() & 0o111 != 0);
    const tgz = try archive.testArchive(gpa, &.{
        .{ .name = "plugins/org.eclipse.equinox.launcher_1.6.jar", .data = "launcher" },
        .{ .name = "config_linux/config.ini", .data = "c" },
        .{ .name = "bin/jdtls", .data = "#!/usr/bin/env python3", .mode = 0o755 },
    });
    defer gpa.free(tgz);
    try tmp.dir.writeFile(io, .{ .sub_path = ".jdtls.download", .data = tgz });
    try install(gpa, io, tmp.dir, "jdtls", testDownload(tgz, "bin/jdtls"));
    try std.testing.expectEqualStrings("launcher", try tmp.dir.readFile(io, "jdtls.pkg/plugins/org.eclipse.equinox.launcher_1.6.jar", &buf));
    try std.testing.expectEqualStrings("c", try tmp.dir.readFile(io, "jdtls.pkg/config_linux/config.ini", &buf));
}

test "download (#633): a whole tar.gz installed from its file as it's read, memory small; one that isn't the file pinned puts nothing in place" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 7);
    const tgz = try archive.testArchive(gpa, &.{
        .{ .name = "kotlin-server/kotlin-lsp.sh", .data = "#!/bin/sh", .mode = 0o755 },
        .{ .name = "kotlin-server/lib/big.jar", .data = big },
    });
    defer gpa.free(tgz);
    try tmp.dir.writeFile(io, .{ .sub_path = ".kt.download", .data = tgz });
    var counting: @import("../bench/stats.zig").Counting = .{ .child = gpa };
    try install(counting.allocator(), io, tmp.dir, "kt", testDownload(tgz, "kotlin-lsp.sh"));
    try std.testing.expect(counting.peak < 1 << 20);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("#!/bin/sh", try tmp.dir.readFile(io, "kt", &buf));
    try std.testing.expectEqual(3 << 20, (try tmp.dir.statFile(io, "kt.pkg/lib/big.jar", .{})).size);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".kt.download", .{}));
    // Executable, as unpacked under the umask: never 0777 (a chmod takes no umask).
    const st = try tmp.dir.statFile(io, "kt.pkg/kotlin-lsp.sh", .{});
    try std.testing.expect(st.permissions.toMode() & 0o111 != 0 and st.permissions.toMode() & 0o002 == 0);
    // Another file under its name: refused, nothing put in place.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    var wrong = try gpa.dupe(u8, tgz);
    defer gpa.free(wrong);
    try tmp2.dir.writeFile(io, .{ .sub_path = ".kt.download", .data = tgz });
    wrong[wrong.len - 1] ^= 1;
    try std.testing.expectError(error.Checksum, install(gpa, io, tmp2.dir, "kt", testDownload(wrong, "kotlin-lsp.sh")));
    try std.testing.expectError(error.FileNotFound, tmp2.dir.statFile(io, "kt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp2.dir.statFile(io, "kt.pkg", .{}));
}

test "download (#633): a server's package unpacked whole passes over its links, never writing them (kotlin-server's jbr/legal/)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tgz = try archive.testArchive(gpa, &.{
        .{ .name = "kotlin-server/kotlin-lsp.sh", .data = "#!/bin/sh", .mode = 0o755 },
        .{ .name = "kotlin-server/jbr/legal/java.logging/LICENSE", .kind = '2' },
    });
    defer gpa.free(tgz);
    try tmp.dir.writeFile(io, .{ .sub_path = ".kt.download", .data = tgz });
    try install(gpa, io, tmp.dir, "kt", testDownload(tgz, "kotlin-lsp.sh"));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("#!/bin/sh", try tmp.dir.readFile(io, "kt", &buf));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "kt.pkg/jbr/legal/java.logging/LICENSE", .{}));
}
