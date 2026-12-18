// SPDX-License-Identifier: MIT

//! A plugin's own icon (#360): `plugin.json`'s `icon`, a path in its
//! folder to an SVG (its colors kept, `currentColor` the theme's text)
//! or a PNG (at most `max_side` square), at most `max_bytes`. Untrusted:
//! read with a limit, decoded by zui's bounded SVG and PNG readers, a
//! path that leaves the folder refused. The index's plugins carry an
//! icon's URL and SHA-256 (`suggest.Entry.icon_url`), so Browse shows
//! them before installing: fetched once into the cache folder
//! (`plugin-icons/<sha256>`), its bytes checked against the sum.
//! Without one, or when it doesn't load, a fallback by what the plugin
//! contributes: never blank.
//!
//! SVG: https://www.w3.org/TR/SVG2/ PNG: https://www.w3.org/TR/png-3/

const std = @import("std");
const zui = @import("zui");
const plugin = @import("plugin.zig");
const icons = @import("icons.zig");

const Icon = zui.icons.Icon;
const lucide = zui.icons.lucide;

/// The biggest icon file read.
pub const max_bytes = 64 << 10;
/// A PNG icon's widest and tallest.
pub const max_side = 256;
/// At most this many icons kept (each plugin's, each index entry's).
pub const max_cached = 512;

/// Why an icon wasn't taken.
pub const Error = error{
    /// Over `max_bytes`, or a PNG over `max_side`.
    TooLarge,
    /// Neither SVG nor PNG, or a broken one, or one using what icons
    /// can't draw.
    NotAnImage,
} || std.mem.Allocator.Error;

/// An icon loaded, owning its memory.
pub const Loaded = union(enum) {
    vector: zui.icons.Loaded,
    image: zui.media.png.Image,

    pub fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
        switch (l.*) {
            .vector => |*v| v.deinit(),
            .image => |im| im.deinit(gpa),
        }
        l.* = undefined;
    }
};

/// Decodes `bytes` (untrusted): a PNG by its signature, else SVG.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Loaded {
    if (bytes.len > max_bytes) return error.TooLarge;
    if (std.mem.startsWith(u8, bytes, zui.media.png.signature)) {
        const im = zui.media.png.decode(gpa, bytes, .{ .max_pixels = max_side * max_side * 64 }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NotAnImage,
        };
        if (im.width > max_side or im.height > max_side or im.width == 0 or im.height == 0) {
            im.deinit(gpa);
            return error.TooLarge;
        }
        return .{ .image = im };
    }
    const v = zui.icons.fromSvg(gpa, bytes, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.NotAnImage,
    };
    return .{ .vector = v };
}

/// Reads and decodes the file at `path` in plugin folder `folder`: a
/// regular file reached without links (`plugin.regularInside`), so a
/// link can't lead out of the folder and a FIFO can't stall the window.
pub fn load(gpa: std.mem.Allocator, io: std.Io, folder: []const u8, path: []const u8) (Error || error{Unreadable})!Loaded {
    if (!std.mem.startsWith(u8, path, folder) or path.len <= folder.len + 1 or path[folder.len] != '/') return error.Unreadable;
    var why: []const u8 = "";
    plugin.regularInside(io, path, folder.len + 1, &why) catch return error.Unreadable;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes + 1)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.Unreadable,
    };
    defer gpa.free(bytes);
    return decode(gpa, bytes);
}

/// `rel` (the manifest's `icon`) in `folder`, in `buf`: null when it
/// isn't a relative path below the folder ending `.svg` or `.png`.
pub fn pathIn(buf: []u8, folder: []const u8, rel: []const u8) ?[]const u8 {
    if (rel.len == 0 or rel.len > 256 or rel[0] == '/') return null;
    if (!std.mem.endsWith(u8, rel, ".svg") and !std.mem.endsWith(u8, rel, ".png")) return null;
    for (rel) |c| if (c < 0x20 or c == '\\' or c == 0x7f) return null;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ folder, rel }) catch null;
}

/// Whether `bytes`' SHA-256 is `sha256` (64 lowercase hex digits).
pub fn verified(bytes: []const u8, sha256: []const u8) bool {
    if (sha256.len != 64) return false;
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    const hex = std.fmt.bytesToHex(sum, .lower);
    return std.mem.eql(u8, &hex, sha256);
}

/// What a plugin is drawn with when it has no icon of its own: by what
/// it contributes (kinds as the index names them): a theme a palette, a
/// language its first file type's icon, an icon set a tree of them,
/// else a puzzle piece.
// ponytail: a theme's fallback is a palette icon, not a swatch of its
// own colors (that needs its theme file read for the list).
pub fn fallback(kinds: []const []const u8, file_types: []const []const u8) Icon {
    const has = struct {
        fn f(ks: []const []const u8, k: []const u8) bool {
            for (ks) |x| if (std.mem.eql(u8, x, k)) return true;
            return false;
        }
    }.f;
    if (has(kinds, "themes")) return lucide.palette;
    if (file_types.len > 0 and (has(kinds, "grammars") or has(kinds, "file_types") or has(kinds, "language_servers"))) {
        var buf: [128]u8 = undefined;
        const t = std.mem.trimStart(u8, file_types[0], "*");
        const name = if (t.len > 0 and t[0] == '.') std.fmt.bufPrint(&buf, "x{s}", .{t}) catch t else t;
        return icons.file(name, false, false);
    }
    if (has(kinds, "icon_sets")) return lucide.folder_tree;
    return lucide.puzzle;
}

/// The kinds an installed plugin contributes, as the index names them.
pub fn kindsOf(buf: *[8][]const u8, p: *const plugin.Plugin) []const []const u8 {
    var n: usize = 0;
    for ([_]struct { bool, []const u8 }{
        .{ p.themes.len > 0, "themes" },
        .{ p.grammars.len > 0, "grammars" },
        .{ p.file_types.len > 0, "file_types" },
        .{ p.language_servers.len > 0, "language_servers" },
        .{ p.icon_sets.len > 0, "icon_sets" },
        .{ p.formatters.len > 0, "formatters" },
        .{ p.linters.len > 0, "linters" },
    }) |k| if (k[0]) {
        buf[n] = k[1];
        n += 1;
    };
    return buf[0..n];
}

/// An installed plugin's fallback.
pub fn fallbackOf(p: *const plugin.Plugin) Icon {
    var kb: [8][]const u8 = undefined;
    var tb: [1][]const u8 = undefined;
    const types: []const []const u8 = if (p.file_types.len > 0) blk: {
        tb[0] = p.file_types[0].pattern;
        break :blk &tb;
    } else if (p.grammars.len > 0 and p.grammars[0].language.extensions.len > 0) blk: {
        tb[0] = p.grammars[0].language.extensions[0];
        break :blk &tb;
    } else &.{};
    return fallback(kindsOf(&kb, p), types);
}

/// Icons loaded, kept while swala runs: an installed plugin's by its
/// icon's path, an index entry's by its SHA-256; one that didn't load
/// kept as null, so it isn't tried each frame.
pub const Cache = struct {
    map: std.StringHashMapUnmanaged(?Loaded) = .empty,
    /// The index icon being fetched (one at a time): its download and sum.
    fetching: ?struct { id: u32, sha256: [64]u8 } = null,

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        var it = c.map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |*l| l.deinit(gpa);
        }
        c.map.deinit(gpa);
        c.* = undefined;
    }

    fn keep(c: *Cache, gpa: std.mem.Allocator, key: []const u8, l: ?Loaded) ?*const Loaded {
        var v = l;
        if (c.map.count() >= max_cached) {
            if (v) |*x| x.deinit(gpa);
            return null;
        }
        const k = gpa.dupe(u8, key) catch {
            if (v) |*x| x.deinit(gpa);
            return null;
        };
        c.map.put(gpa, k, v) catch {
            gpa.free(k);
            if (v) |*x| x.deinit(gpa);
            return null;
        };
        return if (c.map.getPtr(k).?.*) |*x| x else null;
    }

    /// Installed plugin `p`'s icon; null: it has none or it didn't load.
    pub fn installed(c: *Cache, gpa: std.mem.Allocator, io: std.Io, p: *const plugin.Plugin) ?*const Loaded {
        if (p.icon.len == 0) return null;
        if (c.map.getPtr(p.icon)) |got| return if (got.*) |*x| x else null;
        const l = load(gpa, io, p.path, p.icon) catch |e| blk: {
            log.warn("{s}: its icon {s}: {t}; drawn with the fallback", .{ p.id, p.icon, e });
            break :blk null;
        };
        return c.keep(gpa, p.icon, l);
    }

    /// An index entry's icon (`url`, `sha256`) from `dir`
    /// (`<cache>/plugin-icons`), when fetched already and its bytes
    /// match; a file that doesn't is deleted.
    pub fn offered(c: *Cache, gpa: std.mem.Allocator, io: std.Io, dir: []const u8, sha256: []const u8) ?*const Loaded {
        if (sha256.len != 64) return null;
        if (c.map.getPtr(sha256)) |got| return if (got.*) |*x| x else null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, sha256 }) catch return null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes + 1)) catch return null;
        defer gpa.free(bytes);
        if (!verified(bytes, sha256)) {
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
            return null;
        }
        const l = decode(gpa, bytes) catch null;
        return c.keep(gpa, sha256, l);
    }

    /// Whether an entry's icon should be fetched: not tried, nothing
    /// fetched meanwhile.
    pub fn wants(c: *const Cache, sha256: []const u8) bool {
        return sha256.len == 64 and c.fetching == null and !c.map.contains(sha256);
    }

    /// Starts fetching an entry's icon into `dir`, its sum checked by
    /// the download.
    pub fn fetch(c: *Cache, f: *zui.Ui.Frame, io: std.Io, dir: []const u8, url: []const u8, sha256: []const u8) void {
        if (!c.wants(sha256)) return;
        std.Io.Dir.cwd().createDirPath(io, dir) catch return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, sha256 }) catch return;
        var sum: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&sum, sha256) catch return;
        const id = f.download(url, path, .{
            .headers = &.{.{ .name = "User-Agent", .value = "swala" }},
            .sha256 = sum,
            .limits = .{ .body_bytes = max_bytes },
        }) catch return;
        c.fetching = .{ .id = id, .sha256 = sha256[0..64].* };
    }

    /// A fetch's answer: one that failed kept as no icon (for this run).
    pub fn took(c: *Cache, gpa: std.mem.Allocator, downloaded: []const zui.Ui.Downloaded) void {
        const at = c.fetching orelse return;
        for (downloaded) |d| if (d.id == at.id) {
            c.fetching = null;
            const saved = d.result catch |e| {
                log.info("a plugin's icon wasn't fetched ({t}); drawn with the fallback", .{e});
                _ = c.keep(gpa, &at.sha256, null);
                return;
            };
            // Answered but not with the file (a 404): the same, not asked
            // again every frame (#379 review).
            if (!saved.ok()) {
                log.info("a plugin's icon wasn't fetched (HTTP {d}); drawn with the fallback", .{saved.status});
                _ = c.keep(gpa, &at.sha256, null);
            }
            return;
        };
    }
};

const log = std.log.scoped(.plugins);

/// Draws `loaded` in `rect`, else `fb` muted; decorative (its row or
/// page says the plugin's name).
pub fn draw(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, loaded: ?*const Loaded, fb: Icon) !void {
    const l = loaded orelse return zui.widgets.icon(f, rect, fb, .{ .color = f.theme.colors.text_muted });
    switch (l.*) {
        .vector => |v| try zui.widgets.icon(f, rect, v.icon, .{}),
        .image => |im| try zui.widgets.image(f, rect, .{ .pixels = im.pixels, .width = im.width, .height = im.height }, .{}),
    }
}

/// The icon a tab can show: a vector one, else `fb`.
pub fn tabIcon(loaded: ?*const Loaded, fb: Icon) Icon {
    if (loaded) |l| if (l.* == .vector) return l.vector.icon;
    return fb;
}

const testing = std.testing;

const svg_icon =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path fill="#3776ab" d="M2 2h20v20H2z"/></svg>
;

fn pngOf(a: std.mem.Allocator, w: usize, h: usize) ![]u8 {
    const px = try a.alloc(u32, w * h);
    defer a.free(px);
    @memset(px, 0xff3776ab);
    return zui.png.encode(a, .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = @intCast(w) });
}

test "plugin icon (#360): an SVG keeps its colors; a PNG within 256 square; too large, not an image refused" {
    const a = testing.allocator;
    var v = try decode(a, svg_icon);
    defer v.deinit(a);
    try testing.expect(v == .vector);
    try testing.expectEqual(1, v.vector.icon.shapes.len);
    try testing.expect(v.vector.icon.shapes[0].color != null);

    const png = try pngOf(a, 32, 32);
    defer a.free(png);
    var im = try decode(a, png);
    defer im.deinit(a);
    try testing.expect(im == .image);
    try testing.expectEqual(32, im.image.width);

    const big = try pngOf(a, 300, 10);
    defer a.free(big);
    try testing.expectError(error.TooLarge, decode(a, big));
    const huge = try a.alloc(u8, max_bytes + 1);
    defer a.free(huge);
    @memset(huge, ' ');
    try testing.expectError(error.TooLarge, decode(a, huge));
    try testing.expectError(error.NotAnImage, decode(a, "GIF89a not an icon"));
    try testing.expectError(error.NotAnImage, decode(a, "<svg><text>A</text></svg>"));
    try testing.expectError(error.NotAnImage, decode(a, png[0 .. png.len / 2]));
}

test "plugin icon (#360): its path stays in the plugin's folder and names an SVG or PNG" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/p/python/icon.svg", pathIn(&buf, "/p/python", "icon.svg").?);
    try testing.expectEqualStrings("/p/python/assets/logo.png", pathIn(&buf, "/p/python", "assets/logo.png").?);
    for ([_][]const u8{ "", "/etc/icon.svg", "../icon.svg", "a/../../icon.svg", "assets/../icon.svg", "icon.gif", "icon", "a\\b.svg", "./icon.svg", "a//b.svg", "icon.svg\x00" }) |bad|
        try testing.expectEqual(null, pathIn(&buf, "/p/python", bad));
}

test "plugin icon (#360): an index icon's bytes checked against its SHA-256" {
    // sha256("abc")
    try testing.expect(verified("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    try testing.expect(!verified("abd", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    try testing.expect(!verified("abc", "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"));
    try testing.expect(!verified("abc", ""));
}

test "plugin icon (#360): a fallback by what it contributes, never blank" {
    try testing.expectEqual(lucide.palette, fallback(&.{"themes"}, &.{}));
    try testing.expectEqual(icons.file("x.py", false, false), fallback(&.{ "grammars", "language_servers" }, &.{".py"}));
    try testing.expectEqual(icons.file("Dockerfile", false, false), fallback(&.{"grammars"}, &.{"Dockerfile"}));
    try testing.expectEqual(lucide.folder_tree, fallback(&.{"icon_sets"}, &.{}));
    try testing.expectEqual(lucide.puzzle, fallback(&.{"language_servers"}, &.{}));
    try testing.expectEqual(lucide.puzzle, fallback(&.{}, &.{}));
    // An installed plugin's kinds, as the index names them.
    var kb: [8][]const u8 = undefined;
    const th: plugin.Plugin = .{ .id = "t", .name = "T", .version = "1.0.0", .path = "/p/t", .source = .user, .themes = &.{.{ .name = "night", .title = "Night", .light = "", .dark = "/p/t/night.json" }} };
    try testing.expectEqualDeep(@as([]const []const u8, &.{"themes"}), kindsOf(&kb, &th));
}

test "plugin icon (#360): kept once per plugin, a failure too; an index icon read from the cache only when its bytes match, a bad one deleted" {
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err; // an icon that doesn't load is warned of
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var c: Cache = .{};
    defer c.deinit(a);
    const svg_path = try std.fmt.allocPrint(a, "{s}/icon.svg", .{root});
    defer a.free(svg_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "icon.svg", .data = svg_icon });
    const p: plugin.Plugin = .{ .id = "py", .name = "Py", .version = "1.0.0", .path = root, .source = .user, .icon = svg_path };
    try testing.expect(c.installed(a, testing.io, &p).?.* == .vector);
    // Kept: the file gone, still drawn.
    try tmp.dir.deleteFile(testing.io, "icon.svg");
    try testing.expect(c.installed(a, testing.io, &p) != null);
    // A link (it may lead out of the folder) or a FIFO (opening it would
    // wait for a writer): refused, never read.
    {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "real.svg", .data = svg_icon });
        try tmp.dir.symLink(testing.io, "real.svg", "linked.svg", .{});
        const linked = try std.fmt.allocPrint(a, "{s}/linked.svg", .{root});
        defer a.free(linked);
        const lp: plugin.Plugin = .{ .id = "l", .name = "L", .version = "1.0.0", .path = root, .source = .user, .icon = linked };
        try testing.expectEqual(null, c.installed(a, testing.io, &lp));
        if (@import("builtin").os.tag == .linux) {
            const fifo = try std.fmt.allocPrintSentinel(a, "{s}/fifo.svg", .{root}, 0);
            defer a.free(fifo);
            try testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o600, 0)));
            const fp: plugin.Plugin = .{ .id = "f", .name = "F", .version = "1.0.0", .path = root, .source = .user, .icon = fifo };
            try testing.expectEqual(null, c.installed(a, testing.io, &fp));
        }
    }
    const none: plugin.Plugin = .{ .id = "x", .name = "X", .version = "1.0.0", .path = root, .source = .user, .icon = "/nonexistent/icon.svg" };
    try testing.expectEqual(null, c.installed(a, testing.io, &none));
    try testing.expectEqual(null, c.installed(a, testing.io, &.{ .id = "y", .name = "Y", .version = "1.0.0", .path = root, .source = .user }));

    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(svg_icon, &sum, .{});
    const hex = std.fmt.bytesToHex(sum, .lower);
    try testing.expect(c.wants(&hex));
    // Not fetched yet: nothing, and still wanted.
    try testing.expectEqual(null, c.offered(a, testing.io, root, &hex));
    try testing.expect(c.wants(&hex));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = &hex, .data = svg_icon });
    try testing.expect(c.offered(a, testing.io, root, &hex).?.* == .vector);
    try testing.expect(!c.wants(&hex));
    // Bytes that don't match the sum: not drawn, the file deleted.
    const other = "0000000000000000000000000000000000000000000000000000000000000000";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = other, .data = svg_icon });
    try testing.expectEqual(null, c.offered(a, testing.io, root, other));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, other, .{}));
    // A fetch that failed: not asked for again this run; another's
    // answer changes nothing.
    const third = "1111111111111111111111111111111111111111111111111111111111111111";
    c.fetching = .{ .id = 7, .sha256 = third.* };
    try testing.expect(!c.wants(other));
    c.took(a, &.{.{ .id = 8, .result = error.Network }});
    try testing.expect(c.fetching != null);
    c.took(a, &.{.{ .id = 7, .result = error.Network }});
    try testing.expectEqual(null, c.fetching);
    try testing.expect(!c.wants(third));
    try testing.expect(c.wants(other));
}

test "plugin icon (#379 review): an answer that isn't 2xx (a 404) is kept as no icon, the fetch slot freed" {
    const gpa = std.testing.allocator;
    var c: Cache = .{};
    defer c.deinit(gpa);
    const sum: [64]u8 = @splat('a');
    c.fetching = .{ .id = 7, .sha256 = sum };
    const got = [_]zui.Ui.Downloaded{.{ .id = 7, .result = .{ .status = 404, .size = 0, .sha256 = @splat(0), .resumed = 0, .url = "" } }};
    c.took(gpa, &got);
    try std.testing.expect(c.fetching == null);
    try std.testing.expect(!c.wants(&sum)); // not asked again every frame
}
