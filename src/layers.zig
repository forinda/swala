// SPDX-License-Identifier: MIT

//! Where settings come from (#80): folders read in layers, least
//! specific first, each key taken from the last layer that sets it:
//!
//! 1. built in (no folder: what the code starts with);
//! 2. shipped: `swala/` in each of `$XDG_DATA_DIRS`
//!    (`/usr/local/share:/usr/share` without it), the base installed
//!    with swala and replaced by each update;
//! 3. the machine's: `swala/` in each of `$XDG_CONFIG_DIRS` (`/etc/xdg`
//!    without it), for distros and admins;
//! 4. the user's: `$XDG_CONFIG_HOME/swala` (`~/.config/swala` without it).
//!
//! The spec lists the most important folder of a list first, so each
//! list is read from its end. Relative paths are ignored, as the spec
//! says; a folder that isn't there is no layer. Spec:
//! https://specifications.freedesktop.org/basedir-spec/latest/

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// One folder settings are read from: `path` names it in messages.
pub const Layer = struct {
    dir: Io.Dir,
    path: []const u8,
    kind: Kind = .user,
    /// A project's layer: its folder is trusted (`trust.zig`), so its
    /// settings that run programs (`config.gated_keys`) apply.
    trusted: bool = true,
};

/// Whose a layer is, as the settings window says where a value comes
/// from.
pub const Kind = enum {
    /// What swala's package installs (`$XDG_DATA_DIRS`).
    shipped,
    /// The machine's administrator's (`$XDG_CONFIG_DIRS`).
    machine,
    /// The user's own (`$XDG_CONFIG_HOME`).
    user,
    /// The project's: `.swala/` in the folder open (#152), read last.
    project,
};

/// At most this many layers; the rest of a long list are left out.
pub const max_layers = 16;

/// The environment layers are found from.
pub const Places = struct {
    home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    xdg_config_dirs: ?[]const u8 = null,
    xdg_data_dirs: ?[]const u8 = null,
    /// Where the user's plugins are (`plugin.zig`).
    xdg_data_home: ?[]const u8 = null,
};

/// The layers' folders, least specific first, the user's last: their
/// paths only, written into `buf`. Past `max_layers` (or `buf`), the
/// least specific are the ones left out: the user's always counts.
pub fn paths(buf: []u8, places: Places, out: *[max_layers][]const u8) []const []const u8 {
    var kinds: [max_layers]Kind = undefined;
    return pathsAndKinds(buf, places, out, &kinds);
}

/// `paths`, with each one's `Kind` in `kinds`.
fn pathsAndKinds(buf: []u8, places: Places, out: *[max_layers][]const u8, kinds: *[max_layers]Kind) []const []const u8 {
    // Most specific first, then reversed.
    var n: usize = 0;
    var used: usize = 0;
    const add = struct {
        fn add(b: []u8, u: *usize, o: *[max_layers][]const u8, count: *usize, comptime fmt: []const u8, args: anytype) void {
            if (count.* == max_layers) return;
            const s = std.fmt.bufPrint(b[u.*..], fmt, args) catch return;
            u.* += s.len;
            o[count.*] = s;
            count.* += 1;
        }
    }.add;
    if (places.xdg_config_home != null and std.fs.path.isAbsolute(places.xdg_config_home.?)) {
        add(buf, &used, out, &n, "{s}/swala", .{std.mem.trimEnd(u8, places.xdg_config_home.?, "/")});
    } else if (places.home) |h| if (std.fs.path.isAbsolute(h)) add(buf, &used, out, &n, "{s}/.config/swala", .{std.mem.trimEnd(u8, h, "/")});
    if (n == 1) kinds[0] = .user;
    for ([_]struct { []const u8, Kind }{
        .{ nonEmpty(places.xdg_config_dirs) orelse "/etc/xdg", .machine },
        .{ nonEmpty(places.xdg_data_dirs) orelse "/usr/local/share" ++ [_]u8{std.fs.path.delimiter} ++ "/usr/share", .shipped },
    }) |list| {
        // The first listed is the most important.
        // `;` on Windows (#615), where `C:\` holds a colon.
        var it = std.mem.splitScalar(u8, list[0], std.fs.path.delimiter);
        while (it.next()) |dir| {
            if (!std.fs.path.isAbsolute(dir)) continue;
            const before = n;
            add(buf, &used, out, &n, "{s}/swala", .{std.mem.trimEnd(u8, dir, "/")});
            if (n > before) kinds[before] = list[1];
        }
    }
    std.mem.reverse([]const u8, out[0..n]);
    std.mem.reverse(Kind, kinds[0..n]);
    return out[0..n];
}

/// #615: on Windows, XDG's variables swala reads its folders by, filled
/// in `env` where unset from Windows' own: config and data in
/// `%APPDATA%`, state and cache in `%LOCALAPPDATA%`, the machine's in
/// `%PROGRAMDATA%`, the shipped layer in `<exe_dir>\share`, `HOME` from
/// `%USERPROFILE%`. Every reader of them then works unchanged.
// ponytail: XDG's names standing for Windows' folders; native lookups
// (SHGetKnownFolderPath) when macOS's come too.
pub fn windowsPlaces(env: *std.process.Environ.Map, exe_dir: []const u8) error{OutOfMemory}!void {
    for ([_][2][]const u8{
        .{ "XDG_CONFIG_HOME", "APPDATA" },
        .{ "XDG_DATA_HOME", "APPDATA" },
        .{ "XDG_STATE_HOME", "LOCALAPPDATA" },
        .{ "XDG_CACHE_HOME", "LOCALAPPDATA" },
        .{ "XDG_CONFIG_DIRS", "PROGRAMDATA" },
        .{ "HOME", "USERPROFILE" },
    }) |p| if (env.get(p[0]) == null) if (env.get(p[1])) |v| if (v.len > 0) {
        // `v` points into the map: copied before a put can move it.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (v.len > buf.len) continue;
        @memcpy(buf[0..v.len], v);
        try env.put(p[0], buf[0..v.len]);
    };
    if (env.get("XDG_DATA_DIRS") == null and exe_dir.len > 0) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const share = std.fmt.bufPrint(&buf, "{s}\\share", .{std.mem.trimEnd(u8, exe_dir, "\\/")}) catch return;
        try env.put("XDG_DATA_DIRS", share);
    }
}

/// A test's path list written with `:`, in this system's delimiter.
inline fn delimited(comptime s: []const u8) []const u8 {
    comptime {
        var out: [s.len]u8 = s[0..s.len].*;
        for (&out) |*c| if (c.* == ':') {
            c.* = std.fs.path.delimiter;
        };
        const final = out;
        return &final;
    }
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len == 0) null else s;
}

/// The layers found in `places` whose folders are there, opened.
pub const Layers = struct {
    buf: [max_layers * 256]u8 = undefined,
    path_list: [max_layers][]const u8 = undefined,
    list: [max_layers]Layer = undefined,
    dir_list: [max_layers]Io.Dir = undefined,
    len: usize = 0,
    /// Whether the last layer is the user's (their folder is there).
    has_user: bool = false,
    /// Where the user's folder is, there or not (the settings window
    /// makes it); null without a home.
    user_path: ?[]const u8 = null,

    /// Opens what's there; `l` must not move while its layers are used.
    pub fn open(l: *Layers, io: Io, places: Places) void {
        l.len = 0;
        l.has_user = false;
        var kinds: [max_layers]Kind = undefined;
        const found = pathsAndKinds(&l.buf, places, &l.path_list, &kinds);
        l.user_path = if (found.len > 0 and kinds[found.len - 1] == .user) found[found.len - 1] else null;
        for (found, kinds[0..found.len]) |p, kind| {
            const dir = Io.Dir.cwd().openDir(io, p, .{}) catch continue;
            l.list[l.len] = .{ .dir = dir, .path = p, .kind = kind };
            l.dir_list[l.len] = dir;
            l.len += 1;
            if (kind == .user) l.has_user = true;
        }
    }

    pub fn close(l: *Layers, io: Io) void {
        for (l.list[0..l.len]) |*layer| layer.dir.close(io);
        l.len = 0;
        l.has_user = false;
    }

    /// Every layer, least specific first.
    pub fn all(l: *const Layers) []const Layer {
        return l.list[0..l.len];
    }

    /// Every layer's folder, least specific first (for `watch.zig`).
    pub fn dirs(l: *const Layers) []const Io.Dir {
        return l.dir_list[0..l.len];
    }

    /// The user's folder, when it's there.
    pub fn user(l: *const Layers) ?Io.Dir {
        return if (l.has_user) l.list[l.len - 1].dir else null;
    }
};

/// The folder `name` in each of `layers` that has one, most specific
/// first (the user's first: what's looked up there wins), in `out`; the
/// caller closes them.
pub fn openSub(layers: []const Layer, io: Io, name: []const u8, out: *[max_layers]Io.Dir) []Io.Dir {
    var own: usize = 0;
    return openSubOwn(layers, io, name, out, &own);
}

/// `openSub`; `own`: how many come from the user's and the project's
/// layers (first), before the machine's and the shipped ones.
pub fn openSubOwn(layers: []const Layer, io: Io, name: []const u8, out: *[max_layers]Io.Dir, own: *usize) []Io.Dir {
    var n: usize = 0;
    own.* = 0;
    var i = layers.len;
    while (i > 0) {
        i -= 1;
        out[n] = layers[i].dir.openDir(io, name, .{ .iterate = true }) catch continue;
        n += 1;
        if (layers[i].kind != .shipped and layers[i].kind != .machine) own.* = n;
    }
    return out[0..n];
}

const testing = std.testing;

fn expectPaths(want: []const []const u8, places: Places) !void {
    var buf: [max_layers * 256]u8 = undefined;
    var out: [max_layers][]const u8 = undefined;
    const got = paths(&buf, places, &out);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "paths: shipped, then the machine's, then the user's; each list from its end" {
    try expectPaths(&.{ "/usr/share/swala", "/usr/local/share/swala", "/etc/xdg/swala", "/home/u/.config/swala" }, .{ .home = "/home/u" });
    try expectPaths(&.{ "/b/swala", "/a/swala", "/m2/swala", "/m1/swala", "/c/swala" }, .{
        .home = "/home/u",
        .xdg_config_home = "/c/",
        .xdg_data_dirs = delimited("/a:/b"),
        .xdg_config_dirs = delimited("/m1:/m2"),
    });
}

test "paths (#615): lists split on the system's delimiter, drive letters kept whole" {
    const d = std.fs.path.delimiter;
    if (builtin.os.tag == .windows) {
        try expectPaths(&.{ "C:\\b/swala", "C:\\a/swala", "C:\\m/swala", "C:\\c/swala" }, .{
            .xdg_config_home = "C:\\c",
            .xdg_data_dirs = "C:\\a" ++ [_]u8{d} ++ "C:\\b",
            .xdg_config_dirs = "C:\\m",
        });
    } else try expectPaths(&.{ "/b/swala", "/a/swala", "/m/swala", "/c/swala" }, .{
        .xdg_config_home = "/c",
        .xdg_data_dirs = "/a" ++ [_]u8{d} ++ "/b",
        .xdg_config_dirs = "/m",
    });
}

test "windowsPlaces (#615): XDG's unset variables from Windows' folders, swala's shipped beside the exe; set ones kept" {
    var m: std.process.Environ.Map = .init(testing.allocator);
    defer m.deinit();
    try m.put("APPDATA", "C:\\Users\\u\\AppData\\Roaming");
    try m.put("LOCALAPPDATA", "C:\\Users\\u\\AppData\\Local");
    try m.put("PROGRAMDATA", "C:\\ProgramData");
    try m.put("USERPROFILE", "C:\\Users\\u");
    try m.put("XDG_CACHE_HOME", "D:\\cache");
    try windowsPlaces(&m, "C:\\swala");
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Roaming", m.get("XDG_CONFIG_HOME").?);
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Roaming", m.get("XDG_DATA_HOME").?);
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Local", m.get("XDG_STATE_HOME").?);
    try testing.expectEqualStrings("D:\\cache", m.get("XDG_CACHE_HOME").?);
    try testing.expectEqualStrings("C:\\ProgramData", m.get("XDG_CONFIG_DIRS").?);
    try testing.expectEqualStrings("C:\\swala\\share", m.get("XDG_DATA_DIRS").?);
    try testing.expectEqualStrings("C:\\Users\\u", m.get("HOME").?);
    // None of Windows' folders set: nothing made up.
    var e: std.process.Environ.Map = .init(testing.allocator);
    defer e.deinit();
    try windowsPlaces(&e, "C:\\swala");
    try testing.expectEqual(null, e.get("XDG_CONFIG_HOME"));
    try testing.expectEqual(null, e.get("HOME"));
}

test "paths: relative entries ignored, empty lists the defaults, no home no user layer" {
    try expectPaths(&.{ "/a/swala", "/etc/xdg/swala", "/home/u/.config/swala" }, .{
        .home = "/home/u",
        .xdg_config_home = "rel",
        .xdg_data_dirs = delimited("rel:/a:"),
        .xdg_config_dirs = "",
    });
    try expectPaths(&.{ "/usr/share/swala", "/usr/local/share/swala", "/etc/xdg/swala" }, .{});
}

test "paths: past max_layers the least specific are left out; the user's and the machine's stay" {
    var list: [40 * 3]u8 = undefined;
    var w: std.Io.Writer = .fixed(&list);
    for (0..40) |_| try w.writeAll(delimited("/a:"));
    var buf: [max_layers * 256]u8 = undefined;
    var out: [max_layers][]const u8 = undefined;
    const got = paths(&buf, .{ .xdg_data_dirs = w.buffered(), .xdg_config_dirs = "/m", .home = "/h" }, &out);
    try testing.expectEqual(max_layers, got.len);
    try testing.expectEqualStrings("/h/.config/swala", got[got.len - 1]);
    try testing.expectEqualStrings("/m/swala", got[got.len - 2]);
}

test "Layers: only folders that are there; the user's is last when there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "data/swala");
    try tmp.dir.createDirPath(testing.io, "home/swala");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var a: [3][std.fs.max_path_bytes]u8 = undefined;
    const places: Places = .{
        .xdg_data_dirs = try std.fs.path.join(testing.allocator, &.{ root, "data" }),
        .xdg_config_dirs = try std.fmt.bufPrint(&a[1], "{s}{c}gone", .{ root, std.fs.path.sep }),
        .xdg_config_home = try std.fmt.bufPrint(&a[2], "{s}{c}home", .{ root, std.fs.path.sep }),
    };
    defer testing.allocator.free(places.xdg_data_dirs.?);
    var l: Layers = .{};
    l.open(testing.io, places);
    defer l.close(testing.io);
    try testing.expectEqual(2, l.all().len);
    try testing.expect(l.user() != null);
    try testing.expect(std.mem.endsWith(u8, l.all()[1].path, "home/swala"));
    try testing.expectEqual(Kind.shipped, l.all()[0].kind);
    try testing.expectEqual(Kind.user, l.all()[1].kind);
    try testing.expect(std.mem.endsWith(u8, l.user_path.?, "home/swala"));
}

test "Layers: kinds by list; the user's path known before its folder is made" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "data/swala");
    try tmp.dir.createDirPath(testing.io, "etc/swala");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var a: [3][std.fs.max_path_bytes]u8 = undefined;
    var l: Layers = .{};
    l.open(testing.io, .{
        .xdg_data_dirs = try std.fmt.bufPrint(&a[0], "{s}/data", .{root}),
        .xdg_config_dirs = try std.fmt.bufPrint(&a[1], "{s}/etc", .{root}),
        .xdg_config_home = try std.fmt.bufPrint(&a[2], "{s}/home", .{root}),
    });
    defer l.close(testing.io);
    try testing.expectEqual(2, l.all().len);
    try testing.expectEqual(Kind.shipped, l.all()[0].kind);
    try testing.expectEqual(Kind.machine, l.all()[1].kind);
    try testing.expect(l.user() == null);
    try testing.expect(std.mem.endsWith(u8, l.user_path.?, "home/swala"));
}

test "openSubOwn: the user's and projects' folders first, counted (#86)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "shipped/themes", "machine/themes", "user/themes", "project" }) |d| try tmp.dir.createDirPath(testing.io, d);
    var dirs: [4]Io.Dir = undefined;
    for (&dirs, [_][]const u8{ "shipped", "machine", "user", "project" }) |*d, n| d.* = try tmp.dir.openDir(testing.io, n, .{});
    defer for (&dirs) |*d| d.close(testing.io);
    const all = [_]Layer{
        .{ .dir = dirs[0], .path = "s", .kind = .shipped },
        .{ .dir = dirs[1], .path = "m", .kind = .machine },
        .{ .dir = dirs[2], .path = "u", .kind = .user },
        .{ .dir = dirs[3], .path = "p", .kind = .user }, // no themes/
    };
    var buf: [max_layers]Io.Dir = undefined;
    var own: usize = 9;
    const got = openSubOwn(&all, testing.io, "themes", &buf, &own);
    defer for (got) |*d| d.close(testing.io);
    try testing.expectEqual(3, got.len);
    try testing.expectEqual(1, own);
}
