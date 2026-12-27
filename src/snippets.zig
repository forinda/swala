// SPDX-License-Identifier: MIT

//! The snippets offered (#558): VS Code's snippet files, read from each
//! settings layer's `snippets/` folder (the user's
//! `~/.config/swala/snippets/`, a trusted folder's
//! `.swala/snippets/`, the machine's, a distribution's) and from enabled
//! plugins' `contributes.snippets`. `<language>.json` holds one
//! language's, `global.json` and `*.code-snippets` any language's (a
//! `scope` naming those it's for). Each entry: `prefix` (a string or a
//! list), `body` (a string or a list of lines), `description`, `scope`.
//! Read defensively: a file that isn't JSON warned with its line and
//! column, an entry that doesn't read (its body refused by
//! `snippet.parse`) left out alone, all within the limits below.
//!
//! Format: https://code.visualstudio.com/docs/editing/userdefinedsnippets
// ponytail: languages are matched by swala's names (`Language.names`),
// not VS Code's ids (`typescriptreact`); files are checked for changes
// when asked (`stale`), not watched. Upgrades: an alias table;
// `watch.zig`.

const std = @import("std");
const Io = std.Io;
const layers_ = @import("layers.zig");
const jsonc = @import("jsonc.zig");
const snippet = @import("snippet.zig");
const log = std.log.scoped(.swala);

/// Most files read in all.
pub const max_files = 64;
/// Most bytes of a file.
pub const max_file = 1 << 20;
/// Most snippets in all.
pub const max_snippets = 2000;
/// Most prefixes of a snippet, and bytes of each.
pub const max_prefixes = 8;
pub const max_prefix = 64;
/// Most bytes of a name, a description, a language.
pub const max_name = 128;
pub const max_description = 512;
pub const max_language = 64;

/// Where a snippet comes from.
pub const Source = enum { folder, user, plugin, machine, shipped };

pub const Snippet = struct {
    name: []const u8,
    prefixes: []const []const u8,
    body: []const u8,
    description: []const u8 = "",
    /// The language its file is for (`zig.json`); null: any in `scope`.
    language: ?[]const u8 = null,
    /// The languages a global file's entry is for; empty: all.
    scope: []const []const u8 = &.{},
    source: Source,
    /// The plugin it comes from, when `source` is `plugin`.
    plugin: []const u8 = "",

    /// Whether it's offered in a file of a language named `names`.
    pub fn offeredIn(s: *const Snippet, names: []const []const u8) bool {
        if (s.language) |l| return named(names, l);
        if (s.scope.len == 0) return true;
        for (s.scope) |sc| if (named(names, sc)) return true;
        return false;
    }
};

fn named(names: []const []const u8, l: []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n, l)) return true;
    return false;
}

/// A plugin's snippet file (`plugin.Plugin.snippets`): absolute.
/// `language` null: a global file (each entry's `scope` says).
pub const PluginFile = struct { plugin: []const u8, language: ?[]const u8 = null, path: []const u8 };

pub const Set = struct {
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Snippet) = .empty,
    /// The files read, hashed with their times and sizes (`stampOf`).
    stamp: u64 = 0,
    files: usize = 0,

    pub const empty_set: Set = .{ .arena = .init(std.heap.page_allocator) };

    pub fn deinit(s: *Set) void {
        s.arena.deinit();
        s.* = undefined;
    }

    /// Every snippet from `layers` (a project layer only when trusted)
    /// and `plugin_files`, the most specific first: the folder's, the
    /// user's, plugins', the machine's, a distribution's. Never fails
    /// whole: what can't be read is warned of and left out.
    pub fn load(gpa: std.mem.Allocator, io: Io, layers: []const layers_.Layer, plugin_files: []const PluginFile) error{OutOfMemory}!Set {
        var s: Set = .{ .arena = .init(gpa) };
        errdefer s.arena.deinit();
        // Stamped before reading: a file changed while it's read leaves
        // the set stale, not its old text taken as current (#568 review).
        s.stamp = stampOf(gpa, io, layers, plugin_files);
        // The folder's and the user's, then plugins', then the rest.
        for ([_]bool{ true, false }) |own| {
            if (!own) for (plugin_files) |pf| {
                const dir = Io.Dir.cwd();
                try s.readFile(io, dir, pf.path, .{ .source = .plugin, .plugin = pf.plugin, .language = pf.language });
            };
            var i = layers.len;
            while (i > 0) {
                i -= 1;
                const l = layers[i];
                const mine = l.kind == .project or l.kind == .user;
                if (mine != own) continue;
                if (l.kind == .project and !l.trusted) continue;
                try s.readLayer(io, l);
            }
        }
        return s;
    }

    pub const Origin = struct { source: Source, plugin: []const u8 = "", language: ?[]const u8 = null };

    fn readLayer(s: *Set, io: Io, l: layers_.Layer) error{OutOfMemory}!void {
        var dir = l.dir.openDir(io, "snippets", .{ .iterate = true }) catch return;
        defer dir.close(io);
        const names = try fileNames(s.arena.allocator(), io, dir);
        const source: Source = switch (l.kind) {
            .project => .folder,
            .user => .user,
            .machine => .machine,
            .shipped => .shipped,
        };
        for (names) |n| {
            const language: ?[]const u8 = if (std.mem.eql(u8, n, "global.json") or std.mem.endsWith(u8, n, ".code-snippets")) null else n[0 .. n.len - ".json".len];
            if (language) |lang| if (!validLanguage(lang)) {
                log.warn("{s}/snippets/{s}: not a language's name; left out", .{ l.path, n });
                continue;
            };
            try s.readFile(io, dir, n, .{ .source = source, .language = language });
        }
    }

    fn readFile(s: *Set, io: Io, dir: Io.Dir, path: []const u8, origin: Origin) error{OutOfMemory}!void {
        if (s.files >= max_files) {
            log.warn("{s}: past {d} snippet files; left out", .{ path, max_files });
            return;
        }
        // A regular file only: a pipe or a device could block (a plugin's
        // path is only checked for being inside its folder).
        const st = dir.statFile(io, path, .{}) catch return;
        if (st.kind != .file) {
            log.warn("{s}: not a regular file; left out", .{path});
            return;
        }
        s.files += 1;
        const a = s.arena.allocator();
        const text = dir.readFileAlloc(io, path, a, .limited(max_file)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => {
                log.warn("{s}: over {d} bytes; left out", .{ path, max_file });
                return;
            },
            else => return,
        };
        try s.readText(path, text, origin);
    }

    /// The snippets of one file's `text`, appended (`path` names it in
    /// warnings).
    pub fn readText(s: *Set, path: []const u8, text: []const u8, origin: Origin) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(a, text, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                log.warn("{s}:{d}:{d}: not JSON; its snippets left out", .{ path, place.line, place.column });
                return;
            },
        };
        if (root != .object) {
            log.warn("{s}: not an object of snippets; left out", .{path});
            return;
        }
        var it = root.object.iterator();
        while (it.next()) |e| {
            if (s.list.items.len >= max_snippets) {
                log.warn("{s}: past {d} snippets; the rest left out", .{ path, max_snippets });
                return;
            }
            const name = e.key_ptr.*;
            // All kept, most specific first: a name taken twice is
            // settled per language where it's offered (#568 review: a
            // global one scoped elsewhere doesn't hide another).
            if (try entry(a, path, name, e.value_ptr.*, origin)) |sn| try s.list.append(a, sn);
        }
    }

    /// The snippets offered in a file of the language named `names`
    /// (none: plain text, the global ones only).
    /// A name offered twice there: the first (most specific) only.
    pub fn forLanguage(s: *const Set, gpa: std.mem.Allocator, names: []const []const u8, out: *std.ArrayList(*const Snippet)) error{OutOfMemory}!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (s.list.items) |*sn| if (sn.offeredIn(names)) {
            const got = try seen.getOrPut(gpa, sn.name);
            if (!got.found_existing) try out.append(gpa, sn);
        };
    }

    /// The snippet named `name` offered there.
    pub fn byName(s: *const Set, names: []const []const u8, name: []const u8) ?*const Snippet {
        for (s.list.items) |*sn| if (std.mem.eql(u8, sn.name, name) and sn.offeredIn(names)) return sn;
        return null;
    }

    /// Whether the files `load` read changed (one came or went, a time
    /// or size moved, a folder's trust): each only `stat`ed.
    pub fn stale(s: *const Set, io: Io, layers: []const layers_.Layer, plugin_files: []const PluginFile) bool {
        return stampOf(s.arena.child_allocator, io, layers, plugin_files) != s.stamp;
    }
};

/// A layer's `snippets/` files `load` reads, sorted by name; `stampOf`
/// stamps the same ones (#568 review).
fn fileNames(a: std.mem.Allocator, io: Io, dir: Io.Dir) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    var seen: usize = 0;
    while (it.next(io) catch null) |e| {
        // A folder of many other files looked at only so far.
        seen += 1;
        if (seen > 16 * max_files) break;
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".json") and !std.mem.endsWith(u8, e.name, ".code-snippets")) continue;
        try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return names.items;
}

/// The files `load` reads, by path, time and size, hashed: in its
/// order and within its `max_files`. Out of memory: a stamp no set has.
pub fn stampOf(gpa: std.mem.Allocator, io: Io, layers: []const layers_.Layer, plugin_files: []const PluginFile) u64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var h: std.hash.Wyhash = .init(0);
    var files: usize = 0;
    for ([_]bool{ true, false }) |own| {
        if (!own) for (plugin_files) |pf| stampFile(io, Io.Dir.cwd(), pf.path, &h, &files);
        var i = layers.len;
        while (i > 0) {
            i -= 1;
            const l = layers[i];
            if ((l.kind == .project or l.kind == .user) != own) continue;
            if (l.kind == .project and !l.trusted) continue;
            h.update(l.path);
            var dir = l.dir.openDir(io, "snippets", .{ .iterate = true }) catch continue;
            defer dir.close(io);
            const names = fileNames(arena.allocator(), io, dir) catch return 0;
            for (names) |n| stampFile(io, dir, n, &h, &files);
        }
    }
    return h.final();
}

fn stampFile(io: Io, dir: Io.Dir, path: []const u8, h: *std.hash.Wyhash, files: *usize) void {
    const st = dir.statFile(io, path, .{}) catch return h.update("none");
    if (files.* >= max_files) return;
    files.* += 1;
    h.update(path);
    h.update(std.mem.asBytes(&st.mtime.nanoseconds));
    h.update(std.mem.asBytes(&st.size));
}

fn printable(t: []const u8) bool {
    for (t) |c| if (c < 0x20 or c == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(t);
}

/// A language's name in a file name or `scope`: one printable word.
pub fn validLanguage(l: []const u8) bool {
    if (l.len == 0 or l.len > max_language) return false;
    for (l) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '+' or c == '#')) return false;
    return true;
}

/// One entry; null (warned) when it doesn't read.
fn entry(a: std.mem.Allocator, path: []const u8, name: []const u8, v: std.json.Value, origin: Set.Origin) error{OutOfMemory}!?Snippet {
    if (name.len == 0 or name.len > max_name or !printable(name)) {
        log.warn("{s}: a snippet's name empty, past {d} bytes or not printable; left out", .{ path, max_name });
        return null;
    }
    if (v != .object) {
        log.warn("{s}: {s}: not an object; left out", .{ path, name });
        return null;
    }
    const o = v.object;
    var prefixes: std.ArrayList([]const u8) = .empty;
    if (o.get("prefix")) |p| switch (p) {
        .string => |t| try prefixes.append(a, t),
        .array => |arr| for (arr.items) |x| {
            if (x != .string) return bad(path, name, "prefix", "not a string or a list of strings");
            try prefixes.append(a, x.string);
        },
        else => return bad(path, name, "prefix", "not a string or a list of strings"),
    };
    if (prefixes.items.len > max_prefixes) return bad(path, name, "prefix", std.fmt.comptimePrint("more than {d}", .{max_prefixes}));
    for (prefixes.items) |p| if (p.len == 0 or p.len > max_prefix or !printable(p) or std.mem.indexOfAny(u8, p, " \t") != null)
        return bad(path, name, "prefix", std.fmt.comptimePrint("empty, past {d} bytes, or holding spaces", .{max_prefix}));
    const body: []const u8 = switch (o.get("body") orelse return bad(path, name, "body", "missing")) {
        .string => |t| t,
        .array => |arr| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items, 0..) |x, i| {
                if (x != .string) return bad(path, name, "body", "not a string or a list of strings");
                if (i > 0) try out.append(a, '\n');
                try out.appendSlice(a, x.string);
            }
            break :blk out.items;
        },
        else => return bad(path, name, "body", "not a string or a list of strings"),
    };
    var diag: snippet.Diagnostic = .{};
    _ = snippet.parse(a, body, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSnippet => {
            log.warn("{s}: {s}: body: {s} (column {d}); left out", .{ path, name, diag.why, diag.column });
            return null;
        },
    };
    const description: []const u8 = if (o.get("description")) |d| switch (d) {
        .string => |t| if (t.len <= max_description and printable(t)) t else return bad(path, name, "description", "past its limit or not printable"),
        else => return bad(path, name, "description", "not a string"),
    } else "";
    var scope: std.ArrayList([]const u8) = .empty;
    if (o.get("scope")) |sc| {
        if (sc != .string) return bad(path, name, "scope", "not a string");
        var words = std.mem.tokenizeAny(u8, sc.string, ", ");
        while (words.next()) |w| {
            if (!validLanguage(w) or scope.items.len >= 16) return bad(path, name, "scope", "not a list of languages' names");
            try scope.append(a, w);
        }
    }
    return .{ .name = name, .prefixes = prefixes.items, .body = body, .description = description, .language = origin.language, .scope = scope.items, .source = origin.source, .plugin = origin.plugin };
}

fn bad(path: []const u8, name: []const u8, key: []const u8, why: []const u8) ?Snippet {
    log.warn("{s}: {s}: {s}: {s}; left out", .{ path, name, key, why });
    return null;
}

const testing = std.testing;

fn quiet() std.log.Level {
    const was = testing.log_level;
    testing.log_level = .err;
    return was;
}

test "snippets (#558): a language's file, global.json with scope, *.code-snippets; prefix and body as strings or lists" {
    const was = quiet();
    defer testing.log_level = was;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "user/snippets");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/zig.json", .data =
        \\{ // comments allowed
        \\  "Test": { "prefix": "test", "body": ["test \"$1\" {", "\t$0", "}"], "description": "A test" },
        \\  "Bad": { "prefix": "bad", "body": "${1:x" },
        \\}
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/global.json", .data =
        \\{ "Todo": { "prefix": ["todo", "fixme"], "body": "TODO: $0" },
        \\  "Py": { "prefix": "main", "body": "if __name__ == '__main__':", "scope": "python" } }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/web.code-snippets", .data =
        \\{ "Log": { "prefix": "log", "body": "console.log($1);", "scope": "javascript,typescript" } }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/broken.json", .data = "{ \"x\": " });
    var user = try tmp.dir.openDir(testing.io, "user", .{});
    defer user.close(testing.io);
    var s = try Set.load(testing.allocator, testing.io, &.{.{ .dir = user, .path = "user", .kind = .user }}, &.{});
    defer s.deinit();
    var got: std.ArrayList(*const Snippet) = .empty;
    defer got.deinit(testing.allocator);
    try s.forLanguage(testing.allocator, &.{"zig"}, &got);
    try testing.expectEqual(2, got.items.len); // Todo, Test; not Bad, not Py, not Log
    const t = s.byName(&.{"zig"}, "Test").?;
    try testing.expectEqualStrings("test \"$1\" {\n\t$0\n}", t.body);
    try testing.expectEqualStrings("A test", t.description);
    try testing.expectEqualStrings("fixme", s.byName(&.{"zig"}, "Todo").?.prefixes[1]);
    try testing.expectEqual(null, s.byName(&.{"zig"}, "Bad"));
    try testing.expect(s.byName(&.{"typescript"}, "Log") != null);
    try testing.expect(s.byName(&.{"python"}, "Py") != null);
    try testing.expectEqual(null, s.byName(&.{"zig"}, "Py"));
    // Stale once a file changes.
    try testing.expect(!s.stale(testing.io, &.{.{ .dir = user, .path = "user", .kind = .user }}, &.{}));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/rust.json", .data = "{}" });
    try testing.expect(s.stale(testing.io, &.{.{ .dir = user, .path = "user", .kind = .user }}, &.{}));
}

test "snippets (#558): an untrusted folder's left out; the folder's first, then the user's, plugins', the machine's" {
    const was = quiet();
    defer testing.log_level = was;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    inline for (.{ "machine", "user", "folder" }) |n| {
        try tmp.dir.createDirPath(testing.io, n ++ "/snippets");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = n ++ "/snippets/zig.json", .data = "{ \"S\": { \"prefix\": \"s\", \"body\": \"" ++ n ++ "\" } }" });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.json", .data = "{ \"S\": { \"prefix\": \"s\", \"body\": \"plugin\" }, \"P\": { \"prefix\": \"p\", \"body\": \"p\" } }" });
    var dirs: [3]Io.Dir = undefined;
    inline for (.{ "machine", "user", "folder" }, 0..) |n, i| dirs[i] = try tmp.dir.openDir(testing.io, n, .{});
    defer for (dirs) |d| d.close(testing.io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const p_path = try std.fmt.allocPrint(testing.allocator, "{s}/p.json", .{root});
    defer testing.allocator.free(p_path);
    const plugins = [_]PluginFile{.{ .plugin = "pl", .language = "zig", .path = p_path }};
    for ([_]bool{ false, true }) |trusted| {
        const ls = [_]layers_.Layer{
            .{ .dir = dirs[0], .path = "machine", .kind = .machine },
            .{ .dir = dirs[1], .path = "user", .kind = .user },
            .{ .dir = dirs[2], .path = "folder", .kind = .project, .trusted = trusted },
        };
        var s = try Set.load(testing.allocator, testing.io, &ls, &plugins);
        defer s.deinit();
        try testing.expectEqualStrings(if (trusted) "folder" else "user", s.byName(&.{"zig"}, "S").?.body);
        try testing.expectEqualStrings("pl", s.byName(&.{"zig"}, "P").?.plugin);
    }
    // Without the user's and the folder's: the plugin's over the machine's.
    const only = [_]layers_.Layer{.{ .dir = dirs[0], .path = "machine", .kind = .machine }};
    var s = try Set.load(testing.allocator, testing.io, &only, &plugins);
    defer s.deinit();
    try testing.expectEqualStrings("plugin", s.byName(&.{"zig"}, "S").?.body);
}

test "snippets (#558): entries that don't read left out alone; limits" {
    const was = quiet();
    defer testing.log_level = was;
    var s: Set = .{ .arena = .init(testing.allocator) };
    defer s.deinit();
    try s.readText("t.json",
        \\{ "": { "prefix": "a", "body": "a" },
        \\  "NoBody": { "prefix": "a" },
        \\  "Spaced": { "prefix": "a b", "body": "x" },
        \\  "Num": { "prefix": 1, "body": "x" },
        \\  "Scope": { "prefix": "s", "body": "x", "scope": "a/b" },
        \\  "Ok": { "body": ["a", "b"] },
        \\  "Many": { "prefix": ["1","2","3","4","5","6","7","8","9"], "body": "x" } }
    , .{ .source = .user, .language = "zig" });
    try testing.expectEqual(1, s.list.items.len);
    try testing.expectEqualStrings("a\nb", s.list.items[0].body);
    try testing.expectEqual(0, s.list.items[0].prefixes.len);
    try testing.expect(!validLanguage("../x"));
    try testing.expect(validLanguage("c++"));
}

test "snippets (#568 review): one name in two globals scoped apart both offered; past max_files the stamp follows what's read" {
    const was = quiet();
    defer testing.log_level = was;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "user/snippets");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/a.code-snippets", .data =
        \\{ "Main": { "prefix": "main", "body": "py", "scope": "python" } }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/b.code-snippets", .data =
        \\{ "Main": { "prefix": "main", "body": "zig", "scope": "zig" } }
    });
    var user = try tmp.dir.openDir(testing.io, "user", .{});
    defer user.close(testing.io);
    const layers: []const layers_.Layer = &.{.{ .dir = user, .path = "user", .kind = .user }};
    {
        var s = try Set.load(testing.allocator, testing.io, layers, &.{});
        defer s.deinit();
        try testing.expectEqualStrings("zig", s.byName(&.{"zig"}, "Main").?.body);
        try testing.expectEqualStrings("py", s.byName(&.{"python"}, "Main").?.body);
    }
    // More files than are read: the stamp is of the first ones by name.
    for (0..max_files + 4) |i| {
        var name: [32]u8 = undefined;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "user/snippets/l{d:0>3}.json", .{i}), .data = "{}" });
    }
    var s = try Set.load(testing.allocator, testing.io, layers, &.{});
    defer s.deinit();
    try testing.expect(!s.stale(testing.io, layers, &.{}));
    // `a.code-snippets` sorts first: read, so stamped.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/snippets/a.code-snippets", .data = "{ }" });
    try testing.expect(s.stale(testing.io, layers, &.{}));
}
