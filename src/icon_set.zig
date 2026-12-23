// SPDX-License-Identifier: MIT

//! File icons from a plugin's icon set (#103): `"icon_set": "<plugin>:<set>"`
//! in config.json names one (its name alone while only one plugin has it).
//! The set is an Iconify JSON file (https://iconify.design/docs/types/iconify-json.html),
//! untrusted: read once with a size limit, each icon loaded the first time a
//! file needs it through zui's `icons.fromIconify` (with its budgets) and
//! kept, a failure too, so it isn't tried again. A file's icon is (#383)
//! the first glob rule's that matches its path from the project's root
//! (gitignore-style, project/glob.zig: without a `/` the name at any
//! depth, a leading `/` anchored, a trailing one folders only), then its
//! whole name's, its type's (the longest suffix from a dot), its
//! language's (config.json's `file_types` first, `Set.useFileTypes`, #386;
//! then by name, languages.detect), then the set's default; a
//! folder's a rule's, its name's (open: its open one first), then the
//! default (open: `folder_open` first). Under a light theme an icon with
//! a light variant is drawn as that. The maps are hash maps built once;
//! a path's answer is kept (`Set.answers`). Where the set has none,
//! swala's own (icons.zig) are drawn.
// ponytail: each icon parses the whole set again the first time it's
// needed (zui's fromIconify takes the JSON); a parsed set kept whole if
// big sets make first draws slow.

const std = @import("std");
const zui = @import("zui");
const plugin = @import("plugin.zig");
const glob = @import("project/glob.zig");
const languages = @import("syntax/languages.zig");
const config = @import("config.zig");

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
    index: Index,
    /// Answers by query (`Query.key`), so rules run once per path; dropped
    /// whole past `max_answers`. Owned keys.
    answers: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Icons by name, loaded once; null: it didn't load.
    icons: std.StringHashMapUnmanaged(?zui.icons.Loaded) = .empty,
    /// How many icons were loaded (tried), for tests.
    loads: usize = 0,
    /// config.json's associations (#386), borrowed from the config in
    /// force: given again by each reload.
    file_types: []const config.FileType = &.{},

    /// The associations a file's language is found by first (#386); the
    /// answers kept are dropped, so none is from the old ones.
    pub fn useFileTypes(s: *Set, types: []const config.FileType) void {
        s.file_types = types;
        s.dropAnswers();
    }

    /// Reads `def`'s set file.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, p: *const plugin.Plugin, def: *const plugin.IconSet) !Set {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, def.set, gpa, .limited(max_bytes));
        errdefer gpa.free(bytes);
        return .{ .gpa = gpa, .plugin = p, .def = def, .bytes = bytes, .index = try .init(gpa, def.files) };
    }

    pub fn deinit(s: *Set) void {
        s.dropAnswers();
        s.answers.deinit(s.gpa);
        s.index.deinit();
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
        return s.iconAt(.{ .name = name, .folder = folder });
    }

    /// The icon `q` asks for, or null (#383).
    pub fn iconAt(s: *Set, q: Query) ?Icon {
        const icon = s.answer(q);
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

    /// The most answers kept before they're dropped whole.
    pub const max_answers = 8192;

    fn answer(s: *Set, q: Query) []const u8 {
        // config.json's file types first: a key that can't be made only
        // goes uncached, never without them.
        var with = q;
        if (with.language == null and !q.folder) with.language = config.languageIn(s.file_types, q.name);
        var small: [512]u8 = undefined;
        const key = q.key(&small, s.gpa) orelse return s.index.lookup(with);
        defer if (key.ptr != &small) s.gpa.free(key);
        if (s.answers.get(key)) |icon| return icon;
        const icon = s.index.lookup(with);
        if (s.answers.count() >= max_answers) s.dropAnswers();
        const owned = s.gpa.dupe(u8, key) catch return icon;
        s.answers.put(s.gpa, owned, icon) catch s.gpa.free(owned);
        return icon;
    }

    fn dropAnswers(s: *Set) void {
        var it = s.answers.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        s.answers.clearRetainingCapacity();
    }
};

/// What an icon is asked for (#383).
pub const Query = struct {
    /// Its last path part.
    name: []const u8,
    /// From the project's root, `/`-separated; "" when not known (rules
    /// with a `/` then don't apply).
    path: []const u8 = "",
    folder: bool = false,
    /// A folder shown open.
    open: bool = false,
    /// The theme's variant is light.
    light: bool = false,
    /// Its language when config.json names it (#386), before the name's.
    language: ?*const languages.Language = null,

    /// Flags and the path (else the name) as one key, in `buf` when it
    /// fits, else allocated (`buf` then holds none of it); null when out of
    /// memory (then it isn't kept).
    fn key(q: Query, small: []u8, gpa: std.mem.Allocator) ?[]u8 {
        const text = if (q.path.len > 0) q.path else q.name;
        const buf = if (text.len + 2 <= small.len) small[0 .. text.len + 2] else gpa.alloc(u8, text.len + 2) catch return null;
        buf[0] = @as(u8, '0') + @as(u8, @intFromBool(q.folder)) + 2 * @as(u8, @intFromBool(q.open)) + 4 * @as(u8, @intFromBool(q.light));
        buf[1] = if (q.path.len > 0) '/' else ':';
        @memcpy(buf[2..][0..text.len], text);
        return buf[0 .. text.len + 2];
    }
};

/// A set's maps as hash maps (keys lowercased), for one probe per
/// candidate rather than a scan.
pub const Index = struct {
    gpa: std.mem.Allocator,
    files: plugin.FileIcons,
    keys: std.heap.ArenaAllocator,
    types: Map = .empty,
    names: Map = .empty,
    folders: Map = .empty,
    folders_open: Map = .empty,
    light: Map = .empty,
    languages: Map = .empty,
    /// `files.globs` read once.
    rules: []const Rule = &.{},
    /// Rule indexes, ascending, by what a path must have for them to
    /// match: their tail's last byte, else their literal segment; the
    /// rest always tried.
    by_end: [256][]const u32 = @splat(&.{}),
    by_segment: std.StringHashMapUnmanaged([]const u32) = .empty,
    always: []const u32 = &.{},

    const Map = std.StringHashMapUnmanaged([]const u8);

    pub fn init(gpa: std.mem.Allocator, files: plugin.FileIcons) error{OutOfMemory}!Index {
        var x: Index = .{ .gpa = gpa, .files = files, .keys = .init(gpa) };
        errdefer x.deinit();
        try fill(&x, &x.types, files.types, true);
        try fill(&x, &x.names, files.names, true);
        try fill(&x, &x.folders, files.folders, true);
        try fill(&x, &x.folders_open, files.folders_open, true);
        try fill(&x, &x.light, files.light, false);
        try fill(&x, &x.languages, files.languages, true);
        const rules = try x.keys.allocator().alloc(Rule, files.globs.len);
        for (rules, files.globs) |*r, g| r.* = .of(g);
        x.rules = rules;
        try x.bucket();
        return x;
    }

    fn bucket(x: *Index) error{OutOfMemory}!void {
        const a = x.keys.allocator();
        var ends: [256]std.ArrayList(u32) = @splat(.empty);
        var segs: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
        var always: std.ArrayList(u32) = .empty;
        for (x.rules, 0..) |r, i| {
            const k: u32 = @intCast(i);
            if (r.tail.len > 0) {
                try ends[r.tail[r.tail.len - 1]].append(a, k);
            } else if (r.segment.len > 0 and !r.name_only) {
                const gop = try segs.getOrPut(a, r.segment);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(a, k);
            } else try always.append(a, k);
        }
        for (&x.by_end, &ends) |*dst, *src| dst.* = src.items;
        try x.by_segment.ensureTotalCapacity(x.gpa, segs.count());
        var it = segs.iterator();
        while (it.next()) |e| x.by_segment.putAssumeCapacity(e.key_ptr.*, e.value_ptr.items);
        x.always = always.items;
    }

    /// The earliest rule matching `q`, trying only those it could match.
    fn rule(x: *const Index, q: Query) ?*const Rule {
        var best: u32 = std.math.maxInt(u32);
        const Try = struct {
            fn list(ix: *const Index, l: []const u32, qq: Query, b: *u32) void {
                for (l) |k| {
                    if (k >= b.*) return;
                    if (ix.rules[k].matches(qq)) {
                        b.* = k;
                        return;
                    }
                }
            }
        };
        if (q.name.len > 0) Try.list(x, x.by_end[q.name[q.name.len - 1]], q, &best);
        if (x.by_segment.count() > 0) {
            var it = std.mem.splitScalar(u8, q.path, '/');
            while (it.next()) |seg| if (x.by_segment.get(seg)) |l| Try.list(x, l, q, &best);
        }
        Try.list(x, x.always, q, &best);
        return if (best == std.math.maxInt(u32)) null else &x.rules[best];
    }

    /// The first entry of a key wins, as the list's order says.
    fn fill(x: *Index, m: *Map, entries: []const plugin.NamedIcon, lower: bool) error{OutOfMemory}!void {
        try m.ensureTotalCapacity(x.gpa, @intCast(entries.len));
        for (entries) |e| {
            const k = if (lower) try std.ascii.allocLowerString(x.keys.allocator(), e.key) else e.key;
            const gop = m.getOrPutAssumeCapacity(k);
            if (!gop.found_existing) gop.value_ptr.* = e.icon;
        }
    }

    pub fn deinit(x: *Index) void {
        inline for (.{ "types", "names", "folders", "folders_open", "light", "languages" }) |f| @field(x, f).deinit(x.gpa);
        x.by_segment.deinit(x.gpa);
        x.keys.deinit();
    }

    /// The icon name for `q`; "" for none.
    pub fn lookup(x: *const Index, q: Query) []const u8 {
        const icon = x.unlit(q);
        if (q.light and icon.len > 0) if (x.light.get(icon)) |l| return l;
        return icon;
    }

    fn unlit(x: *const Index, q: Query) []const u8 {
        if (x.rule(q)) |r| return r.icon;
        var lower: [256]u8 = undefined;
        if (q.name.len > lower.len) return if (q.folder) x.folderDefault(q.open) else x.files.file;
        const name = std.ascii.lowerString(&lower, q.name);
        if (q.folder) {
            if (q.open) if (x.folders_open.get(name)) |i| return i;
            if (x.folders.get(name)) |i| return i;
            return x.folderDefault(q.open);
        }
        if (x.names.get(name)) |i| return i;
        // The longest type first: from the first dot past the name's start.
        var i: usize = 1;
        while (i < name.len) : (i += 1) if (name[i] == '.') {
            if (x.types.get(name[i..])) |icon| return icon;
        };
        if (x.languages.count() > 0) if (q.language orelse languages.detect(q.name, "")) |l| {
            for (l.names) |n| {
                if (n.len > lower.len) continue;
                if (x.languages.get(std.ascii.lowerString(&lower, n))) |icon| return icon;
            }
        };
        return x.files.file;
    }

    fn folderDefault(x: *const Index, open: bool) []const u8 {
        return if (open and x.files.folder_open.len > 0) x.files.folder_open else x.files.folder;
    }
};

/// A glob rule read once: its kind, anchoring, and the literal its name
/// must end with (a cheap test before the glob's).
const Rule = struct {
    pattern: []const u8,
    icon: []const u8,
    file_ok: bool,
    folder_ok: bool,
    anchored: bool,
    /// No `/` inside: matched against the name at any depth.
    name_only: bool,
    /// The last segment's literal end (after its last wildcard).
    tail: []const u8,
    /// Its longest segment without wildcards, a whole segment of any
    /// path it matches ("" none: `**`, or all wild).
    segment: []const u8,

    /// A trailing `/` folders only, a leading one anchored to the root;
    /// without a `/` between, the name at any depth (gitignore's reading).
    fn of(g: plugin.GlobIcon) Rule {
        var p = g.glob;
        var folder_only = false;
        if (std.mem.endsWith(u8, p, "/")) {
            folder_only = true;
            p = p[0 .. p.len - 1];
        }
        const anchored = std.mem.startsWith(u8, p, "/");
        if (anchored) p = p[1..];
        const last = p[if (std.mem.lastIndexOfScalar(u8, p, '/')) |s| s + 1 else 0..];
        var t = last.len;
        while (t > 0 and std.mem.indexOfScalar(u8, "*?]\\", last[t - 1]) == null) t -= 1;
        // An escape or a set anywhere in what's left: no tail to trust.
        const tail = if (std.mem.indexOfAny(u8, last[t..], "[\\") == null) last[t..] else "";
        return .{
            .pattern = p,
            .icon = g.icon,
            .file_ok = g.kind != .folder and !folder_only,
            .folder_ok = g.kind != .file,
            .anchored = anchored,
            .name_only = !anchored and std.mem.indexOfScalar(u8, p, '/') == null,
            .tail = tail,
            .segment = longestLiteral(p),
        };
    }

    fn longestLiteral(p: []const u8) []const u8 {
        var best: []const u8 = "";
        var it = std.mem.splitScalar(u8, p, '/');
        while (it.next()) |seg| {
            if (std.mem.indexOfAny(u8, seg, "*?[\\") != null) continue;
            if (seg.len >= best.len) best = seg; // the later on a tie: more specific
        }
        return best;
    }

    /// Whether `seg` is a whole segment of `path`.
    fn hasSegment(path: []const u8, seg: []const u8) bool {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, path, from, seg)) |i| : (from = i + 1) {
            const starts = i == 0 or path[i - 1] == '/';
            const ends = i + seg.len == path.len or path[i + seg.len] == '/';
            if (starts and ends) return true;
        }
        return false;
    }

    fn matches(r: *const Rule, q: Query) bool {
        if (if (q.folder) !r.folder_ok else !r.file_ok) return false;
        if (r.pattern.len == 0 or !std.mem.endsWith(u8, q.name, r.tail)) return false;
        if (r.name_only) return glob.match(r.pattern, q.name);
        if (q.path.len == 0) return false;
        if (r.segment.len > 0 and !hasSegment(q.path, r.segment)) return false;
        if (r.anchored or std.mem.startsWith(u8, r.pattern, "**/")) return glob.match(r.pattern, q.path);
        // `a/b` unanchored: gitignore anchors a pattern with a `/` inside;
        // a set's rules match it at any depth, as `**/a/b`.
        if (glob.match(r.pattern, q.path)) return true;
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, q.path, at, '/')) |slash| : (at = slash + 1) {
            if (glob.match(r.pattern, q.path[slash + 1 ..])) return true;
        }
        return false;
    }
};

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
    var x = try Index.init(testing.allocator, test_files);
    defer x.deinit();
    try testing.expectEqualStrings("build", x.lookup(.{ .name = "build.zig" }));
    try testing.expectEqualStrings("build", x.lookup(.{ .name = "BUILD.ZIG" }));
    try testing.expectEqualStrings("zig", x.lookup(.{ .name = "main.zig" }));
    try testing.expectEqualStrings("dts", x.lookup(.{ .name = "a.d.ts" }));
    try testing.expectEqualStrings("ts", x.lookup(.{ .name = "a.TS" }));
    try testing.expectEqualStrings("file", x.lookup(.{ .name = "Makefile" }));
    try testing.expectEqualStrings("file", x.lookup(.{ .name = ".zig" })); // a dot first is a name, not a type
    try testing.expectEqualStrings("folder-src", x.lookup(.{ .name = "SRC", .folder = true }));
    try testing.expectEqualStrings("folder", x.lookup(.{ .name = "main.zig", .folder = true })); // a folder's type means nothing
    var none = try Index.init(testing.allocator, .{});
    defer none.deinit();
    try testing.expectEqualStrings("", none.lookup(.{ .name = "a.zig" })); // no default: none
}

const rich_files: plugin.FileIcons = .{
    .types = &.{ .{ .key = ".ts", .icon = "ts" }, .{ .key = ".toml", .icon = "toml" } },
    .names = &.{.{ .key = "package.json", .icon = "npm" }},
    .folders = &.{.{ .key = "src", .icon = "folder-src" }},
    .folders_open = &.{.{ .key = "src", .icon = "folder-src-open" }},
    .light = &.{ .{ .key = "toml", .icon = "toml-light" }, .{ .key = "folder-src", .icon = "folder-src-light" } },
    .languages = &.{.{ .key = "zig", .icon = "zig" }},
    .globs = &.{
        .{ .glob = ".github/workflows/*.yml", .icon = "actions" },
        .{ .glob = "*.test.ts", .icon = "test-ts" },
        .{ .glob = "/tests", .icon = "folder-test", .kind = .folder },
        .{ .glob = "components/", .icon = "folder-components" },
        .{ .glob = "**/docs/*.md", .icon = "doc", .kind = .file },
        .{ .glob = "*.ts", .icon = "never" }, // after `*.test.ts`, and the map has `.ts` too: the rule wins
    },
    .file = "file",
    .folder = "folder",
    .folder_open = "folder-open",
};

test "an icon set's map (#383): globs first in order, by kind, a name alone at any depth; then names, types, languages; open and light variants" {
    var x = try Index.init(testing.allocator, rich_files);
    defer x.deinit();
    const L = struct {
        fn of(i: *const Index, q: Query) []const u8 {
            return i.lookup(q);
        }
    };
    // Globs: the path from the root; the first that matches.
    try testing.expectEqualStrings("actions", L.of(&x, .{ .name = "ci.yml", .path = ".github/workflows/ci.yml" }));
    try testing.expectEqualStrings("test-ts", L.of(&x, .{ .name = "a.test.ts", .path = "src/deep/a.test.ts" }));
    try testing.expectEqualStrings("never", L.of(&x, .{ .name = "a.ts", .path = "src/a.ts" })); // a rule before the map
    try testing.expectEqualStrings("doc", L.of(&x, .{ .name = "x.md", .path = "a/docs/x.md" }));
    try testing.expectEqualStrings("file", L.of(&x, .{ .name = "docs", .path = "a/docs", .folder = false }));
    // Anchored (a leading `/`) and folder-only (a trailing `/`, or kind).
    try testing.expectEqualStrings("folder-test", L.of(&x, .{ .name = "tests", .path = "tests", .folder = true }));
    try testing.expectEqualStrings("folder", L.of(&x, .{ .name = "tests", .path = "a/tests", .folder = true }));
    try testing.expectEqualStrings("file", L.of(&x, .{ .name = "tests", .path = "tests" })); // a file named so
    try testing.expectEqualStrings("folder-components", L.of(&x, .{ .name = "components", .path = "src/ui/components", .folder = true }));
    try testing.expectEqualStrings("file", L.of(&x, .{ .name = "components", .path = "components" }));
    // No path known: name-only rules still apply.
    try testing.expectEqualStrings("test-ts", L.of(&x, .{ .name = "b.test.ts" }));
    // Maps, case aside.
    try testing.expectEqualStrings("npm", L.of(&x, .{ .name = "PACKAGE.json" }));
    try testing.expectEqualStrings("toml", L.of(&x, .{ .name = "Cargo.toml" }));
    // A language swala knows by the name: Zig's build file has no entry.
    try testing.expectEqualStrings("zig", L.of(&x, .{ .name = "build.zig.zon" }));
    // Open folders: their own, else the open default; closed as before.
    try testing.expectEqualStrings("folder-src-open", L.of(&x, .{ .name = "src", .folder = true, .open = true }));
    try testing.expectEqualStrings("folder-src", L.of(&x, .{ .name = "src", .folder = true }));
    try testing.expectEqualStrings("folder-open", L.of(&x, .{ .name = "lib", .folder = true, .open = true }));
    // Light: the variant when there is one.
    try testing.expectEqualStrings("toml-light", L.of(&x, .{ .name = "a.toml", .light = true }));
    try testing.expectEqualStrings("folder-src-light", L.of(&x, .{ .name = "src", .folder = true, .light = true }));
    try testing.expectEqualStrings("npm", L.of(&x, .{ .name = "package.json", .light = true }));
    // Order holds across how rules are kept (by tail, by segment, always).
    var mixed = try Index.init(testing.allocator, .{ .globs = &.{
        .{ .glob = "lib/*", .icon = "by-segment" },
        .{ .glob = "*.ts", .icon = "by-tail" },
        .{ .glob = "*", .icon = "always" },
    } });
    defer mixed.deinit();
    try testing.expectEqualStrings("by-segment", mixed.lookup(.{ .name = "a.ts", .path = "x/lib/a.ts" }));
    try testing.expectEqualStrings("by-tail", mixed.lookup(.{ .name = "a.ts", .path = "x/src/a.ts" }));
    try testing.expectEqualStrings("always", mixed.lookup(.{ .name = "a.md", .path = "x/src/a.md" }));
    // An older set: open falls back to closed, light to itself.
    var old = try Index.init(testing.allocator, test_files);
    defer old.deinit();
    try testing.expectEqualStrings("folder-src", L.of(&old, .{ .name = "src", .folder = true, .open = true, .light = true }));
    try testing.expectEqualStrings("folder", L.of(&old, .{ .name = "lib", .folder = true, .open = true }));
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

test "a long path's answer is kept too (review of #385)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var def: plugin.IconSet = undefined;
    var p: plugin.Plugin = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var s = try testSet(&tmp, set_json, &def, &p, &buf);
    defer testing.allocator.free(def.set);
    defer s.deinit();
    const long = comptime blk: {
        var b: []const u8 = "";
        for (0..200) |_| b = b ++ "deep/";
        break :blk b ++ "main.zig";
    };
    _ = s.iconAt(.{ .name = "main.zig", .path = long });
    _ = s.iconAt(.{ .name = "main.zig", .path = long });
    try testing.expectEqual(1, s.answers.count());
    try testing.expect(s.answers.contains("0/" ++ long));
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

test "config.json's file_types give a file its language's icon (#386), and a reload changes it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var def: plugin.IconSet = undefined;
    var p: plugin.Plugin = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var s = try testSet(&tmp, set_json, &def, &p, &buf);
    defer {
        s.deinit();
        testing.allocator.free(def.set);
    }
    var files = def.files;
    files.languages = &.{.{ .key = "zig", .icon = "zig" }};
    s.index.deinit();
    s.index = try .init(testing.allocator, files);
    // Unknown by name: the set's default.
    try testing.expect(s.iconAt(.{ .name = "Zonfile" }) != null);
    try testing.expectEqualStrings("file", s.answer(.{ .name = "Zonfile" }));
    s.useFileTypes(&.{.{ .pattern = "Zonfile", .language = "zig" }});
    try testing.expectEqualStrings("zig", s.answer(.{ .name = "Zonfile" }));
    // A path too long for the key's buffer, with no memory for one
    // (#481 review): answered uncached, the file type still taken.
    var long_buf: [607]u8 = undefined;
    @memset(long_buf[0..600], 'd');
    @memcpy(long_buf[600..], "Zonfile");
    const long: []const u8 = &long_buf;
    const gpa = s.gpa;
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    s.gpa = failing.allocator();
    try testing.expectEqualStrings("zig", s.answer(.{ .name = "Zonfile", .path = long }));
    s.gpa = gpa;
    // Reloaded without it: the answer kept isn't.
    s.useFileTypes(&.{});
    try testing.expectEqualStrings("file", s.answer(.{ .name = "Zonfile" }));
}
