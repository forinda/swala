// SPDX-License-Identifier: MIT

//! File icons from a plugin's icon set (#103): `"icon_set": "<plugin>:<set>"`
//! in config.json names one (its name alone while only one plugin has it).
//! The set is an Iconify JSON file (https://iconify.design/docs/types/iconify-json.html),
//! untrusted: read once with a size limit, each icon loaded the first time a
//! file needs it through zui's `icons.fromIconify` (with its budgets) and
//! kept, a failure too, so it isn't tried again. A file's icon is its whole
//! name's, then its type's (the longest suffix from a dot), then the set's
//! default; a folder's its name's, then the default. Where the set has
//! none, swala's own (icons.zig) are drawn.
// ponytail: each icon parses the whole set again the first time it's
// needed (zui's fromIconify takes the JSON); a parsed set kept whole if
// big sets make first draws slow.

const std = @import("std");
const zui = @import("zui");
const plugin = @import("plugin.zig");

const log = std.log.scoped(.plugins);
const Icon = zui.icons.Icon;

/// The biggest set read, in bytes.
pub const max_bytes = 8 << 20;

pub const Set = struct {
    gpa: std.mem.Allocator,
    /// Which plugin and set, borrowed from the plugin set (kept while
    /// swala runs, `Startup.old_plugins`).
    plugin: *const plugin.Plugin,
    def: *const plugin.IconSet,
    bytes: []u8,
    /// Icons by name, loaded once; null: it didn't load.
    icons: std.StringHashMapUnmanaged(?zui.icons.Loaded) = .empty,
    /// How many icons were loaded (tried), for tests.
    loads: usize = 0,

    /// Reads `def`'s set file.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, p: *const plugin.Plugin, def: *const plugin.IconSet) !Set {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, def.set, gpa, .limited(max_bytes));
        return .{ .gpa = gpa, .plugin = p, .def = def, .bytes = bytes };
    }

    pub fn deinit(s: *Set) void {
        var it = s.icons.iterator();
        while (it.next()) |e| {
            s.gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |*l| l.deinit();
        }
        s.icons.deinit(s.gpa);
        s.gpa.free(s.bytes);
        s.* = undefined;
    }

    /// The icon for a file or folder called `name` (its last path
    /// part), or null: the set has none for it, or it didn't load.
    pub fn iconFor(s: *Set, name: []const u8, folder: bool) ?Icon {
        const icon = lookup(s.def.files, name, folder);
        if (icon.len == 0) return null;
        if (s.icons.get(icon)) |kept| return if (kept) |l| l.icon else null;
        const key = s.gpa.dupe(u8, icon) catch return null;
        s.icons.ensureUnusedCapacity(s.gpa, 1) catch {
            s.gpa.free(key);
            return null;
        };
        s.loads += 1;
        var why: []const u8 = "";
        const loaded: ?zui.icons.Loaded = zui.icons.fromIconify(s.gpa, s.bytes, icon, .{ .why = &why }) catch |e| blk: {
            log.warn("{s}: icon set {s}: {s}: {t} {s}", .{ s.plugin.id, s.def.name, icon, e, why });
            break :blk null;
        };
        s.icons.putAssumeCapacity(key, loaded);
        return if (loaded) |l| l.icon else null;
    }
};

/// The icon name `files` gives a file or folder called `name`; "" for
/// none.
pub fn lookup(files: plugin.FileIcons, name: []const u8, folder: bool) []const u8 {
    if (folder) {
        for (files.folders) |e| if (std.ascii.eqlIgnoreCase(e.key, name)) return e.icon;
        return files.folder;
    }
    for (files.names) |e| if (std.ascii.eqlIgnoreCase(e.key, name)) return e.icon;
    // The longest type first: from the first dot past the name's start.
    var i: usize = 1;
    while (i < name.len) : (i += 1) if (name[i] == '.') {
        for (files.types) |e| if (std.ascii.eqlIgnoreCase(e.key, name[i..])) return e.icon;
    };
    return files.file;
}

/// The enabled plugin's set `name` names (`<plugin>:<set>`, or `<set>`
/// while only one plugin has it); null, warned, when there's none.
pub fn find(enabled: []const *const plugin.Plugin, name: []const u8) ?struct { *const plugin.Plugin, *const plugin.IconSet } {
    const id, const set = if (std.mem.indexOfScalar(u8, name, ':')) |c| .{ name[0..c], name[c + 1 ..] } else .{ "", name };
    var found: ?struct { *const plugin.Plugin, *const plugin.IconSet } = null;
    for (enabled) |p| {
        if (id.len > 0 and !std.mem.eql(u8, p.id, id)) continue;
        for (p.icon_sets) |*s| if (std.mem.eql(u8, s.name, set)) {
            if (found) |f| {
                log.warn("icon set {s}: in plugins {s} and {s}; name the one meant (\"{s}:{s}\"); swala's own icons are drawn", .{ name, f[0].id, p.id, p.id, set });
                return null;
            }
            found = .{ p, s };
        };
    }
    if (found == null) log.warn("icon set {s}: no plugin turned on has it; swala's own icons are drawn", .{name});
    return found;
}

const testing = std.testing;

const test_files: plugin.FileIcons = .{
    .types = &.{ .{ .key = ".zig", .icon = "zig" }, .{ .key = ".d.ts", .icon = "dts" }, .{ .key = ".ts", .icon = "ts" } },
    .names = &.{.{ .key = "build.zig", .icon = "build" }},
    .folders = &.{.{ .key = "src", .icon = "folder-src" }},
    .file = "file",
    .folder = "folder",
};

test "an icon set's map: the whole name, then the longest type, then the default; case aside" {
    try testing.expectEqualStrings("build", lookup(test_files, "build.zig", false));
    try testing.expectEqualStrings("build", lookup(test_files, "BUILD.ZIG", false));
    try testing.expectEqualStrings("zig", lookup(test_files, "main.zig", false));
    try testing.expectEqualStrings("dts", lookup(test_files, "a.d.ts", false));
    try testing.expectEqualStrings("ts", lookup(test_files, "a.TS", false));
    try testing.expectEqualStrings("file", lookup(test_files, "Makefile", false));
    try testing.expectEqualStrings("file", lookup(test_files, ".zig", false)); // a dot first is a name, not a type
    try testing.expectEqualStrings("folder-src", lookup(test_files, "SRC", true));
    try testing.expectEqualStrings("folder", lookup(test_files, "main.zig", true)); // a folder's type means nothing
    try testing.expectEqualStrings("", lookup(.{}, "a.zig", false)); // no default: none
}

const set_json =
    \\{ "prefix": "t", "width": 16, "height": 16, "icons": {
    \\  "zig": { "body": "<path d=\"M0 0h16v16H0z\" fill=\"currentColor\"/>" },
    \\  "file": { "body": "<path d=\"M2 2h12v12H2z\" fill=\"#ff0000\"/>" },
    \\  "bad": { "body": "<text>no</text>" } } }
;

fn testSet(tmp: *testing.TmpDir, json: []const u8, def: *plugin.IconSet, p: *plugin.Plugin, buf: []u8) !Set {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "set.json", .data = json });
    const root = buf[0..try tmp.dir.realPath(testing.io, buf)];
    def.* = .{ .name = "t", .title = "T", .set = try std.fmt.allocPrint(testing.allocator, "{s}/set.json", .{root}), .files = .{
        .types = &.{ .{ .key = ".zig", .icon = "zig" }, .{ .key = ".bad", .icon = "bad" }, .{ .key = ".gone", .icon = "gone" } },
        .file = "file",
    } };
    p.* = .{ .id = "p", .name = "P", .version = "1.0.0", .path = root, .source = .user };
    return Set.open(testing.allocator, testing.io, p, def);
}

test "an icon set's icons: loaded the first time, kept; one that won't load (hostile, missing) tried once, then none" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var def: plugin.IconSet = undefined;
    var p: plugin.Plugin = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var s = try testSet(&tmp, set_json, &def, &p, &buf);
    defer testing.allocator.free(def.set);
    defer s.deinit();
    const a = s.iconFor("main.zig", false).?;
    _ = s.iconFor("other.zig", false).?;
    try testing.expectEqual(1, s.loads); // the same icon, once
    try testing.expectEqual(a.shapes.ptr, s.iconFor("x.zig", false).?.shapes.ptr);
    try testing.expect(s.iconFor("README", false) != null); // the default, its own colors
    try testing.expect(s.iconFor("a.bad", false) == null); // text: not drawn
    try testing.expect(s.iconFor("a.bad", false) == null);
    try testing.expect(s.iconFor("a.gone", false) == null); // not in the set
    try testing.expectEqual(4, s.loads);
    try testing.expect(s.iconFor("src", true) == null); // no folder icons: swala's own
}

test "an icon set that isn't one: no icons, never a panic; too big: not read" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var def: plugin.IconSet = undefined;
    var p: plugin.Plugin = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", "not json", "[]", "{ \"icons\": 5 }", "{ \"prefix\": \"t\", \"icons\": { \"zig\": { \"body\": 7 } } }" }) |json| {
        var s = try testSet(&tmp, json, &def, &p, &buf);
        defer testing.allocator.free(def.set);
        defer s.deinit();
        try testing.expect(s.iconFor("main.zig", false) == null);
    }
    const big = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectError(error.StreamTooLong, testSet(&tmp, big, &def, &p, &buf));
    testing.allocator.free(def.set);
}

test "a set named in config.json: in full, or alone while one plugin has it; else none" {
    const set: plugin.IconSet = .{ .name = "seti", .title = "Seti", .set = "/x.json", .files = .{} };
    const a: plugin.Plugin = .{ .id = "a", .name = "A", .version = "1.0.0", .path = "/a", .source = .user, .icon_sets = &.{set} };
    const b: plugin.Plugin = .{ .id = "b", .name = "B", .version = "1.0.0", .path = "/b", .source = .user, .icon_sets = &.{set} };
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    try testing.expectEqual(&a, find(&.{&a}, "seti").?[0]);
    try testing.expectEqual(&b, find(&.{ &a, &b }, "b:seti").?[0]);
    try testing.expect(find(&.{ &a, &b }, "seti") == null); // two have it
    try testing.expect(find(&.{&a}, "c:seti") == null); // gone or off
    try testing.expect(find(&.{&a}, "a:nope") == null);
}
