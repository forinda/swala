// SPDX-License-Identifier: MIT

//! Where a JSON schema's content comes from (#505), for a server that
//! asks swala for it (`vscode/content`, the JSON server's request when
//! told `handledSchemaProtocols: []`): swala's own (`swala://schemas/`),
//! a `file:` inside the folder open or swala's installed folders, or the
//! web (`http(s)://`) only in a trusted folder: a file's `$schema` would
//! otherwise make swala reach any URL by being opened.
//!
//! What the web gave is kept in the cache folder (`swala/schemas/<sha256
//! of the URL>.json`), its time the file's: fresh for `fresh_s`, an older
//! one still answered when fetching it again fails. At most `max_schema`
//! bytes a schema, `max_cached` files (the oldest deleted).
//!
//! Spec: https://code.visualstudio.com/api/language-extensions/language-server-extension-guide
//! (VS Code's JSON server: extensions/json-language-features/server/src/jsonServer.ts),
//! https://json-schema.org/, RFC 8089 (the file URI scheme).
// ponytail: no ETag or If-Modified-Since: a stale schema is fetched
// whole; conditional requests when refetching costs.

const std = @import("std");
const builtin = @import("builtin");
const recent = @import("../recent.zig");

/// A schema's most bytes, from a file or the web.
pub const max_schema = 8 << 20;
/// The most schemas cached; past it the oldest go.
pub const max_cached = 256;
/// How long a cached schema is used without asking again.
pub const fresh_s = 24 * 60 * 60;

/// swala's own schemas, by URI.
pub const Own = enum {
    config,
    keymap,
    plugin,
    launch,
    theme,

    pub const prefix = "swala://schemas/";

    /// `swala://schemas/<name>.json`.
    pub fn uri(o: Own) []const u8 {
        return switch (o) {
            inline else => |t| prefix ++ @tagName(t) ++ ".json",
        };
    }
};

/// What `decide` is told.
pub const Ctx = struct {
    /// The folder open, absolute and real; null: none.
    root: ?[]const u8 = null,
    /// Whether that folder is trusted (#152).
    trusted: bool = false,
    /// swala's installed folders (`share/swala`'s, plugins'): absolute.
    share: []const []const u8 = &.{},
};

/// Where a schema comes from, or why not.
pub const Where = union(enum) {
    own: Own,
    /// An absolute path (in the buffer `decide` was given), inside the
    /// folder or a `share` folder by name; `readFile` checks it again
    /// once links are resolved.
    file: []const u8,
    /// Fetch it (or the cache's copy).
    web,
    /// Why not, in words.
    refused: []const u8,
};

/// Where `uri` comes from, under `ctx`. `buf` holds a file's path.
pub fn decide(buf: *[std.fs.max_path_bytes]u8, uri: []const u8, ctx: Ctx) Where {
    if (std.mem.startsWith(u8, uri, Own.prefix)) {
        inline for (comptime std.enums.values(Own)) |o| if (std.mem.eql(u8, uri, o.uri())) return .{ .own = o };
        return .{ .refused = "swala has no such schema" };
    }
    if (startsIgnoreCase(uri, "https://") or startsIgnoreCase(uri, "http://")) {
        if (!ctx.trusted) return .{ .refused = "Remote schemas are fetched only in a trusted folder: trust this folder to have swala fetch it" };
        return .web;
    }
    if (startsIgnoreCase(uri, "file:")) {
        const path = filePath(buf, uri) orelse return .{ .refused = "Not a file URI swala reads (an absolute path, no . or .. parts)" };
        if (!within(path, ctx)) return .{ .refused = "Schema files are read only inside the folder open or swala's own folders" };
        return .{ .file = path };
    }
    return .{ .refused = "swala fetches schemas over https, http and file: only" };
}

fn startsIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Whether `path` is inside the folder or a `share` folder.
fn within(path: []const u8, ctx: Ctx) bool {
    if (ctx.root) |r| if (recent.inside(r, path)) return true;
    for (ctx.share) |s| if (recent.inside(s, path)) return true;
    return false;
}

/// A `file:` URI's path, percent-decoded into `buf` (`file:///a`,
/// `file://localhost/a`, `file:/a`); null when it isn't absolute, names
/// another host, holds a NUL or a `.` or `..` part.
pub fn filePath(buf: *[std.fs.max_path_bytes]u8, uri: []const u8) ?[]const u8 {
    var rest = uri["file:".len..];
    if (std.mem.startsWith(u8, rest, "//")) {
        rest = rest[2..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        const host = rest[0..slash];
        if (host.len > 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;
        rest = rest[slash..];
    }
    if (rest.len == 0 or rest[0] != '/') return null;
    if (std.mem.indexOfAny(u8, rest, "?#")) |q| rest = rest[0..q];
    var n: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (n += 1) {
        if (n == buf.len) return null;
        if (rest[i] == '%') {
            if (i + 2 >= rest.len) return null;
            buf[n] = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch return null;
            i += 3;
        } else {
            buf[n] = rest[i];
            i += 1;
        }
        if (buf[n] == 0) return null;
    }
    const path = buf[0..n];
    // A backslash is a separator there: `%5C..%5C` is a `..` (#670).
    if (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, path, '\\') != null) return null;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |p| if (std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return null;
    return localPath(builtin.os.tag, path);
}

/// A `file:` URI's decoded path (`/a/b`, or `/C:/a/b`) as a path on
/// `os` (#670): as it is but on Windows, where `/C:/a/b` is `C:\a\b`
/// and a path without a drive letter (a UNC host's was refused before
/// this) is null. Rewritten in place.
pub fn localPath(os: std.Target.Os.Tag, path: []u8) ?[]u8 {
    if (os != .windows) return path;
    if (path.len < 3 or path[0] != '/' or !std.ascii.isAlphabetic(path[1]) or path[2] != ':') return null;
    if (path.len > 3 and path[3] != '/') return null;
    std.mem.copyForwards(u8, path[0 .. path.len - 1], path[1..]);
    const out = path[0 .. path.len - 1];
    if (out.len == 2) {
        // `C:` alone is the drive's working folder: its root meant.
        path[2] = '\\';
        return path[0..3];
    }
    std.mem.replaceScalar(u8, out, '/', '\\');
    return out;
}

/// A schema file's text, read as `decide` placed it: its real path
/// inside the folder or a `share` folder again (a link out refused), a
/// regular file of at most `max_schema` bytes. Owned by `gpa`; an error
/// in words otherwise.
pub fn readFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8, ctx: Ctx) error{OutOfMemory}!union(enum) { text: []u8, refused: []const u8 } {
    const cwd = std.Io.Dir.cwd();
    const real = cwd.realPathFileAlloc(io, path, gpa) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = "The schema file can't be found" },
    };
    defer gpa.free(real);
    if (!within(real, ctx)) return .{ .refused = "Schema files are read only inside the folder open or swala's own folders" };
    const st = cwd.statFile(io, real, .{}) catch return .{ .refused = "The schema file can't be read" };
    if (st.kind != .file) return .{ .refused = "The schema isn't a file" };
    if (st.size > max_schema) return .{ .refused = "The schema is larger than 8 MiB" };
    const text = cwd.readFileAlloc(io, real, gpa, .limited(max_schema)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .refused = "The schema is larger than 8 MiB" },
        else => return .{ .refused = "The schema file can't be read" },
    };
    return .{ .text = text };
}

/// Schemas fetched from the web, kept in a folder (`swala/schemas` in
/// the cache folder) by the SHA-256 of their URL.
pub const Cache = struct {
    /// The folder; null: nothing kept.
    dir: ?[]const u8,

    /// A cached copy of `url`: its text (owned by `gpa`) and whether it
    /// is younger than `fresh_s` at `now_s`; null when there is none (or
    /// it's past `max_schema`).
    pub fn read(c: Cache, gpa: std.mem.Allocator, io: std.Io, url: []const u8, now_s: i64) error{OutOfMemory}!?struct { text: []u8, fresh: bool } {
        const dir = c.dir orelse return null;
        var name: [name_len]u8 = undefined;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, nameOf(&name, url) }) catch return null;
        const cwd = std.Io.Dir.cwd();
        const st = cwd.statFile(io, path, .{}) catch return null;
        if (st.kind != .file or st.size > max_schema) return null;
        const text = cwd.readFileAlloc(io, path, gpa, .limited(max_schema)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const age = now_s - @as(i64, @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s)));
        return .{ .text = text, .fresh = age >= 0 and age < fresh_s };
    }

    /// Keeps `text` for `url` (written to a name of its own, renamed);
    /// past `max_cached` files, the oldest go. Failures are logged.
    pub fn write(c: Cache, io: std.Io, url: []const u8, text: []const u8) void {
        const dir_path = c.dir orelse return;
        if (text.len > max_schema) return;
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, dir_path) catch |e| return std.log.scoped(.schemas).warn("schema cache: {t}", .{e});
        var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch |e| return std.log.scoped(.schemas).warn("schema cache: {t}", .{e});
        defer dir.close(io);
        var name: [name_len]u8 = undefined;
        const final = nameOf(&name, url);
        var tmp: [name_len + 4]u8 = undefined;
        const part = std.fmt.bufPrint(&tmp, "{s}.new", .{final}) catch unreachable;
        dir.writeFile(io, .{ .sub_path = part, .data = text }) catch |e| return std.log.scoped(.schemas).warn("schema cache: {t}", .{e});
        dir.rename(part, dir, final, io) catch |e| return std.log.scoped(.schemas).warn("schema cache: {t}", .{e});
        prune(io, dir);
    }

    const name_len = 64 + ".json".len;

    fn nameOf(buf: *[name_len]u8, url: []const u8) []const u8 {
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(url, &sum, .{});
        return std.fmt.bufPrint(buf, "{x}.json", .{sum}) catch unreachable;
    }

    /// The oldest of `dir`'s files deleted while more than `max_cached`.
    fn prune(io: std.Io, dir: std.Io.Dir) void {
        const Old = struct { name: [name_len]u8, len: usize, ns: i96 };
        var oldest: Old = undefined;
        while (true) {
            var count: usize = 0;
            var it = dir.iterate();
            while (it.next(io) catch return) |e| {
                if (e.kind != .file or e.name.len != name_len or !std.mem.endsWith(u8, e.name, ".json")) continue;
                const st = dir.statFile(io, e.name, .{}) catch continue;
                if (count == 0 or st.mtime.nanoseconds < oldest.ns) {
                    oldest = .{ .name = undefined, .len = e.name.len, .ns = st.mtime.nanoseconds };
                    @memcpy(oldest.name[0..e.name.len], e.name);
                }
                count += 1;
            }
            if (count <= max_cached) return;
            dir.deleteFile(io, oldest.name[0..oldest.len]) catch return;
        }
    }
};

const testing = std.testing;

test "decide (#505): own schemas, the web only when trusted, files inside the folder or swala's own, other schemes refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // POSIX paths; Windows's below
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const trusted: Ctx = .{ .root = "/code/app", .trusted = true, .share = &.{"/usr/share/swala"} };
    const untrusted: Ctx = .{ .root = "/code/app", .share = &.{"/usr/share/swala"} };
    try testing.expectEqual(Own.config, decide(&buf, "swala://schemas/config.json", untrusted).own);
    try testing.expectEqual(Own.theme, decide(&buf, "swala://schemas/theme.json", untrusted).own);
    try testing.expect(decide(&buf, "swala://schemas/nope.json", trusted) == .refused);
    try testing.expect(decide(&buf, "https://json.schemastore.org/package.json", trusted) == .web);
    try testing.expect(decide(&buf, "HTTP://example.com/s.json", trusted) == .web);
    try testing.expect(std.mem.indexOf(u8, decide(&buf, "https://example.com/s.json", untrusted).refused, "trusted folder") != null);
    try testing.expectEqualStrings("/code/app/s chema.json", decide(&buf, "file:///code/app/s%20chema.json", untrusted).file);
    try testing.expectEqualStrings("/code/app/a.json", decide(&buf, "file://localhost/code/app/a.json?x#y", untrusted).file);
    try testing.expectEqualStrings("/usr/share/swala/plugins/x/s.json", decide(&buf, "file:/usr/share/swala/plugins/x/s.json", untrusted).file);
    for ([_][]const u8{
        "file:///etc/passwd", // outside
        "file:///code/app2/a.json", // a sibling by prefix only
        "file:///code/app/../../etc/passwd",
        "file:///code/app/./a.json",
        "file:///code/app/a%00.json",
        "file:///code/app/a%2",
        "file://evil.example/code/app/a.json",
        "file:code/app/a.json",
        "ftp://example.com/s.json",
        "data:application/json,{}",
        "javascript:alert(1)",
    }) |u| try testing.expect(decide(&buf, u, trusted) == .refused);
    // No folder: only swala's own folders.
    try testing.expect(decide(&buf, "file:///code/app/a.json", .{ .share = &.{"/usr/share/swala"} }) == .refused);
}

test "readFile (#505): inside once links are resolved; a folder, a large file refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "app");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app/s.json", .data = "{\"type\":\"object\"}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.json", .data = "{}" });
    try tmp.dir.symLink(testing.io, "../outside.json", "app/link.json", .{});
    const big = try testing.allocator.alloc(u8, max_schema + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app/big.json", .data = big });
    const root = try tmp.dir.realPathFileAlloc(testing.io, "app", testing.allocator);
    defer testing.allocator.free(root);
    const ctx: Ctx = .{ .root = root };
    var p: [std.fs.max_path_bytes]u8 = undefined;
    const ok = try readFile(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/s.json", .{root}), ctx);
    defer testing.allocator.free(ok.text);
    try testing.expectEqualStrings("{\"type\":\"object\"}", ok.text);
    try testing.expect((try readFile(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/link.json", .{root}), ctx)) == .refused);
    try testing.expect((try readFile(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/big.json", .{root}), ctx)) == .refused);
    try testing.expect((try readFile(testing.allocator, testing.io, root, .{ .root = std.fs.path.dirname(root).? })) == .refused);
    try testing.expect((try readFile(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/gone.json", .{root}), ctx)) == .refused);
}

test "Cache (#505): kept by URL, fresh then stale by its time; past max_cached the oldest go" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const dir = try std.fmt.allocPrint(testing.allocator, "{s}/swala/schemas", .{base});
    defer testing.allocator.free(dir);
    const c: Cache = .{ .dir = dir };
    try testing.expectEqual(null, try c.read(testing.allocator, testing.io, "https://a/s.json", 0));
    c.write(testing.io, "https://a/s.json", "{\"a\":1}");
    const now_s: i64 = @intCast(@divFloor(std.Io.Clock.real.now(testing.io).nanoseconds, std.time.ns_per_s));
    const got = (try c.read(testing.allocator, testing.io, "https://a/s.json", now_s)).?;
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings("{\"a\":1}", got.text);
    try testing.expect(got.fresh);
    const old = (try c.read(testing.allocator, testing.io, "https://a/s.json", now_s + fresh_s + 1)).?;
    defer testing.allocator.free(old.text);
    try testing.expect(!old.fresh);
    try testing.expectEqual(null, try c.read(testing.allocator, testing.io, "https://b/s.json", now_s));
    // Too large: not kept.
    const big = try testing.allocator.alloc(u8, max_schema + 1);
    defer testing.allocator.free(big);
    c.write(testing.io, "https://big/s.json", big);
    try testing.expectEqual(null, try c.read(testing.allocator, testing.io, "https://big/s.json", now_s));
    // The count held.
    var u: [64]u8 = undefined;
    for (0..max_cached + 3) |i| c.write(testing.io, try std.fmt.bufPrint(&u, "https://n/{d}.json", .{i}), "{}");
    var d = try std.Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer d.close(testing.io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(testing.io)) |_| n += 1;
    try testing.expectEqual(max_cached, n);
    // No folder: nothing kept, nothing read.
    const none: Cache = .{ .dir = null };
    none.write(testing.io, "https://a/s.json", "{}");
    try testing.expectEqual(null, try none.read(testing.allocator, testing.io, "https://a/s.json", now_s));
}

test "#670 review: on Windows a decoded backslash in a file: URI refused, so `%5C..%5C` is no way out" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(null, filePath(&buf, "file:///C:/p/a%5C..%5C..%5CWindows%5Cx.json"));
    try std.testing.expectEqualStrings("C:\\p\\s.json", filePath(&buf, "file:///C:/p/s.json").?);
}

test "#670: decide on Windows: a drive letter's file inside the folder in either case or form, outside or a share's refused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const ctx: Ctx = .{ .root = "C:\\code\\app", .trusted = true, .share = &.{"C:\\swala\\share"} };
    try testing.expectEqualStrings("C:\\code\\app\\s chema.json", decide(&buf, "file:///C:/code/app/s%20chema.json", ctx).file);
    // vscode-uri's form: the drive lower case, its colon encoded.
    try testing.expectEqualStrings("c:\\code\\app\\a.json", decide(&buf, "file:///c%3A/code/app/a.json", ctx).file);
    try testing.expectEqualStrings("C:\\swala\\share\\x.json", decide(&buf, "file:///C:/swala/share/x.json", ctx).file);
    for ([_][]const u8{
        "file:///C:/Windows/win.ini",
        "file:///C:/code/app2/a.json",
        "file:///C:/code/app/../../Windows/win.ini",
        "file:///C:/code/app/a%5C..%5C..%5Cx.json",
        "file:///code/app/a.json",
        "file://host/share/a.json",
    }) |u| try testing.expect(decide(&buf, u, ctx) == .refused);
}
