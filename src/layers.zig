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
const Io = std.Io;

/// One folder settings are read from: `path` names it in messages.
pub const Layer = struct { dir: Io.Dir, path: []const u8 };

/// At most this many layers; the rest of a long list are left out.
pub const max_layers = 16;

/// The environment layers are found from.
pub const Places = struct {
    home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    xdg_config_dirs: ?[]const u8 = null,
    xdg_data_dirs: ?[]const u8 = null,
};

/// The layers' folders, least specific first, the user's last: their
/// paths only, written into `buf`.
pub fn paths(buf: []u8, places: Places, out: *[max_layers][]const u8) []const []const u8 {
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
    for ([_]struct { []const u8, []const u8 }{
        .{ nonEmpty(places.xdg_data_dirs) orelse "/usr/local/share:/usr/share", "" },
        .{ nonEmpty(places.xdg_config_dirs) orelse "/etc/xdg", "" },
    }) |list| {
        // From the end: the first listed is the most important.
        var it = std.mem.splitBackwardsScalar(u8, list[0], ':');
        while (it.next()) |dir| {
            if (!std.fs.path.isAbsolute(dir)) continue;
            add(buf, &used, out, &n, "{s}/swala", .{std.mem.trimEnd(u8, dir, "/")});
        }
    }
    if (places.xdg_config_home) |x| if (std.fs.path.isAbsolute(x)) {
        add(buf, &used, out, &n, "{s}/swala", .{std.mem.trimEnd(u8, x, "/")});
        return out[0..n];
    };
    if (places.home) |h| if (std.fs.path.isAbsolute(h)) add(buf, &used, out, &n, "{s}/.config/swala", .{std.mem.trimEnd(u8, h, "/")});
    return out[0..n];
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

    /// Opens what's there; `l` must not move while its layers are used.
    pub fn open(l: *Layers, io: Io, places: Places) void {
        l.len = 0;
        l.has_user = false;
        const found = paths(&l.buf, places, &l.path_list);
        for (found, 0..) |p, i| {
            const dir = Io.Dir.cwd().openDir(io, p, .{}) catch continue;
            l.list[l.len] = .{ .dir = dir, .path = p };
            l.dir_list[l.len] = dir;
            l.len += 1;
            if (i == found.len - 1 and hasUser(places)) l.has_user = true;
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

    fn hasUser(places: Places) bool {
        if (places.xdg_config_home) |x| if (std.fs.path.isAbsolute(x)) return true;
        if (places.home) |h| return std.fs.path.isAbsolute(h);
        return false;
    }
};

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
        .xdg_data_dirs = "/a:/b",
        .xdg_config_dirs = "/m1:/m2",
    });
}

test "paths: relative entries ignored, empty lists the defaults, no home no user layer" {
    try expectPaths(&.{ "/a/swala", "/etc/xdg/swala", "/home/u/.config/swala" }, .{
        .home = "/home/u",
        .xdg_config_home = "rel",
        .xdg_data_dirs = "rel:/a:",
        .xdg_config_dirs = "",
    });
    try expectPaths(&.{ "/usr/share/swala", "/usr/local/share/swala", "/etc/xdg/swala" }, .{});
}

test "paths: a long list stops at max_layers" {
    var list: [40 * 3]u8 = undefined;
    var w: std.Io.Writer = .fixed(&list);
    for (0..40) |_| try w.writeAll("/a:");
    var buf: [max_layers * 256]u8 = undefined;
    var out: [max_layers][]const u8 = undefined;
    try testing.expectEqual(max_layers, paths(&buf, .{ .xdg_data_dirs = w.buffered(), .home = "/h" }, &out).len);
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
}
