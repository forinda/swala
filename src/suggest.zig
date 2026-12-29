// SPDX-License-Identifier: MIT

//! Plugin suggestions (#217): when a file is shown that swala can't color
//! or has no language server for, the plugin that would, from the plugins
//! index (forinda/swala-plugins' `index.json`, its `tools/package.sh`): as
//! Zed suggests an extension, but from the index's own `languages`,
//! `file_types` and `files`, not a table kept in step by hand.
//!
//! The index is read from swala's cache (`$XDG_CACHE_HOME/swala/plugins/
//! index.json`, else `~/.cache/...`), never fetched for this: installing
//! plugins (#98) keeps it. Untrusted: bounded (`max_index`, `max_entries`,
//! `max_strings`), anything malformed left out. Plugins the person said
//! not to suggest are kept in the state folder (`plugin-suggestions`, one
//! id a line).

const std = @import("std");
const plugin = @import("plugin.zig");

const log = std.log.scoped(.swala);

/// The index's size, at most.
pub const max_index = 4 << 20;

/// The longest URL taken from an index or `plugins.sources`.
pub const max_url = 2048;

/// An `https` URL with something after the scheme, printable ASCII, at
/// most `max_url` bytes: what swala fetches plugins and indexes from.
pub fn httpsUrl(url: []const u8) bool {
    if (url.len > max_url or !std.ascii.startsWithIgnoreCase(url, "https://") or url.len == "https://".len) return false;
    for (url) |c| if (c <= 0x20 or c >= 0x7f) return false;
    return true;
}
/// Plugins read from the index, at most.
pub const max_entries = 2000;
/// A list's strings read per entry, at most.
pub const max_strings = 256;

/// A plugin in the index.
pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    /// The swala versions it works with (`>=0.3.0`).
    swala: []const u8,
    /// What it contributes (`grammars`, `language_servers`).
    kinds: []const []const u8 = &.{},
    languages: []const []const u8 = &.{},
    /// Extensions with their dot, or whole names, and prefixes with `*`.
    file_types: []const []const u8 = &.{},
    files: []const []const u8 = &.{},
    /// Its archive.
    url: []const u8 = "",
    /// The archive's SHA-256, 64 lowercase hex digits; "" when the index
    /// gives none (it can't be installed then).
    sha256: []const u8 = "",
    /// The archive's size in bytes, as the index says.
    size: u64 = 0,
    /// The index it came from (#104), set by `plugin_index.merge`.
    source: []const u8 = "",
    /// For the Plugins page (#100): a line each, and words to find it by.
    description: []const u8 = "",
    publisher: []const u8 = "",
    tags: []const []const u8 = &.{},
    /// Its icon (#360), for Browse before it's installed: an https URL
    /// and its SHA-256; both "" when the index gives none or a bad one.
    icon_url: []const u8 = "",
    icon_sha256: []const u8 = "",

    /// Written as the index has it (`parseInto` reads it back, the cache
    /// `plugin_index.write` keeps): the icon as `"icon": {url, sha256}`.
    pub fn jsonStringify(e: Entry, w: anytype) !void {
        try w.beginObject();
        inline for (@typeInfo(Entry).@"struct".field_names) |name| {
            if (comptime std.mem.startsWith(u8, name, "icon_")) continue;
            try w.objectField(name);
            try w.write(@field(e, name));
        }
        if (e.icon_url.len != 0) {
            try w.objectField("icon");
            try w.write(.{ .url = e.icon_url, .sha256 = e.icon_sha256 });
        }
        try w.endObject();
    }
};

/// The same id in another source than the one used (#104).
pub const Clash = struct { id: []const u8, source: []const u8 };

pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    /// By id.
    entries: []const Entry = &.{},
    /// Ids other sources name too, not used.
    clashes: []const Clash = &.{},
    /// Sources whose answer wasn't an index.
    broken: []const []const u8 = &.{},

    pub fn deinit(i: *Index) void {
        i.arena.deinit();
    }
};

/// The index in `bytes`; empty when it isn't one.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Index {
    var index: Index = .{ .arena = .init(gpa) };
    errdefer index.deinit();
    const out = parseInto(index.arena.allocator(), bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotAnIndex => @as([]Entry, &.{}),
    };
    std.mem.sortUnstable(Entry, out, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return std.mem.order(u8, x.id, y.id) == .lt;
        }
    }.lt);
    index.entries = out;
    return index;
}

/// The entries of the index in `bytes`, in its order, in `a`.
pub fn parseInto(a: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, NotAnIndex }![]Entry {
    if (bytes.len > max_index) {
        log.info("plugins index: over {d} bytes; left out", .{max_index});
        return error.NotAnIndex;
    }
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.info("plugins index: not JSON; left out", .{});
            return error.NotAnIndex;
        },
    };
    if (root != .object) return error.NotAnIndex;
    const schema = root.object.get("schema") orelse return error.NotAnIndex;
    const list = root.object.get("plugins") orelse return error.NotAnIndex;
    if (schema != .integer or schema.integer != 1 or list != .array) {
        log.info("plugins index: not schema 1; left out", .{});
        return error.NotAnIndex;
    }
    var out: std.ArrayList(Entry) = .empty;
    for (list.array.items) |item| {
        if (out.items.len == max_entries) break;
        if (entryOf(a, item)) |e| try out.append(a, e) else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bad => {},
        }
    }
    return out.items;
}

/// `key`'s string when it's a line of text under 512 bytes, else "".
fn line(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const t = text(o, key) catch return "";
    return if (plugin.shown(t)) t else "";
}

fn sha256Ok(sum: []const u8) bool {
    return sum.len == 64 and for (sum) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) break false;
    } else true;
}

fn entryOf(a: std.mem.Allocator, v: std.json.Value) error{ OutOfMemory, Bad }!Entry {
    if (v != .object) return error.Bad;
    const o = v.object;
    var e: Entry = .{ .id = try text(o, "id"), .name = try text(o, "name"), .version = try text(o, "version"), .swala = try text(o, "swala") };
    if (!plugin.validId(e.id)) return error.Bad;
    // Only https archives are fetched (#98).
    const url = text(o, "url") catch "";
    if (httpsUrl(url)) e.url = url;
    // Kept in swala's cache; `plugin_index.merge` sets it for a fetched one.
    const source = text(o, "source") catch "";
    if (httpsUrl(source)) e.source = source;
    const sum = text(o, "sha256") catch "";
    if (sha256Ok(sum)) e.sha256 = sum;
    if (o.get("icon")) |iv| if (iv == .object) {
        const iu = text(iv.object, "url") catch "";
        const is = text(iv.object, "sha256") catch "";
        if (httpsUrl(iu) and sha256Ok(is)) {
            e.icon_url = iu;
            e.icon_sha256 = is;
        }
    };
    if (o.get("size")) |n| if (n == .integer and n.integer >= 0) {
        e.size = @intCast(n.integer);
    };
    e.kinds = try strings(a, o, "kinds");
    e.tags = try strings(a, o, "tags");
    e.description = line(o, "description");
    e.publisher = line(o, "publisher");
    e.languages = try strings(a, o, "languages");
    e.file_types = try strings(a, o, "file_types");
    e.files = try strings(a, o, "files");
    return e;
}

/// A string field of one printable line, at most 256 bytes.
fn text(o: std.json.ObjectMap, key: []const u8) error{Bad}![]const u8 {
    const v = o.get(key) orelse return error.Bad;
    if (v != .string or v.string.len == 0 or v.string.len > 256 or !plugin.shown(v.string)) return error.Bad;
    return v.string;
}

fn strings(a: std.mem.Allocator, o: std.json.ObjectMap, key: []const u8) error{ OutOfMemory, Bad }![]const []const u8 {
    const v = o.get(key) orelse return &.{};
    if (v != .array) return error.Bad;
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |x| {
        if (out.items.len == max_strings) break;
        if (x != .string or x.string.len == 0 or x.string.len > 256) return error.Bad;
        try out.append(a, x.string);
    }
    return out.items;
}

/// The file shown, as a suggestion needs it.
pub const Want = struct {
    /// Its name, without its folder.
    name: []const u8,
    /// Its language, when swala knows one.
    language: ?[]const u8,
    /// A language server is set for it.
    has_server: bool,
};

/// What is never suggested.
pub const Skip = struct {
    /// Plugins installed (enabled or not) and turned off.
    installed: []const []const u8 = &.{},
    disabled: []const []const u8 = &.{},
    /// Said not to suggest, and suggested this run already.
    declined: []const []const u8 = &.{},
    shown: []const []const u8 = &.{},
};

/// The plugin to suggest for `want`, if any: by the file's extension or
/// whole name when its language isn't known, by its language when it has
/// no server; the first by id that fits `version` and isn't skipped.
pub fn pick(index: []const Entry, want: Want, skip: Skip, version: []const u8) ?*const Entry {
    if (want.language != null and want.has_server) return null;
    for (index) |*e| {
        if (among(skip.installed, e.id) or among(skip.disabled, e.id) or among(skip.declined, e.id) or among(skip.shown, e.id)) continue;
        if (!(plugin.fits(e.swala, version) orelse false)) continue;
        const hit = if (want.language) |l| among(e.languages, l) else anyHits(e.file_types, want.name) or anyHits(e.files, want.name);
        if (hit) return e;
    }
    return null;
}

/// The index's entry `id` when it fits `version` and isn't skipped (#612:
/// a plugin `plugins.enabled` names but isn't installed).
pub fn pickId(index: []const Entry, id: []const u8, skip: Skip, version: []const u8) ?*const Entry {
    for (index) |*e| {
        if (!std.mem.eql(u8, e.id, id)) continue;
        if (among(skip.installed, e.id) or among(skip.disabled, e.id) or among(skip.declined, e.id) or among(skip.shown, e.id)) return null;
        return if (plugin.fits(e.swala, version) orelse false) e else null;
    }
    return null;
}

fn anyHits(patterns: []const []const u8, name: []const u8) bool {
    for (patterns) |p| if (hits(p, name)) return true;
    return false;
}

fn among(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// `.py` an extension (case aside), `.env.*` a prefix, else a whole name.
fn hits(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0) return false;
    if (pattern[pattern.len - 1] == '*') return std.mem.startsWith(u8, name, pattern[0 .. pattern.len - 1]);
    if (pattern[0] == '.' and !std.mem.eql(u8, pattern, name)) return name.len > pattern.len and std.ascii.endsWithIgnoreCase(name, pattern);
    return std.mem.eql(u8, pattern, name);
}

/// Ids said not to suggest, from the state folder's file; empty without one.
pub fn loadDeclined(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) error{OutOfMemory}![][]u8 {
    const bytes = dir.readFileAlloc(io, file_name, gpa, .limited(64 << 10)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    defer gpa.free(bytes);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |x| gpa.free(x);
        out.deinit(gpa);
    }
    var it = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (it.next()) |id| if (plugin.validId(id)) try out.append(gpa, try gpa.dupe(u8, id));
    return out.toOwnedSlice(gpa);
}

/// `ids` written as the state folder's file (0600), replacing it.
pub fn saveDeclined(io: std.Io, dir: std.Io.Dir, ids: []const []const u8) void {
    var buf: [64 << 10]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (ids) |id| w.print("{s}\n", .{id}) catch break;
    dir.writeFile(io, .{ .sub_path = file_name, .data = w.buffered(), .flags = .{ .permissions = private } }) catch |e|
        log.warn("{s}: not saved: {t}", .{ file_name, e });
}

pub const file_name = "plugin-suggestions";
const private: std.Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);

/// Where the index is kept: `$XDG_CACHE_HOME/swala/plugins/index.json`,
/// else under `$HOME/.cache`; null without either.
pub fn indexPath(buf: []u8, xdg_cache_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_cache_home) |x| if (std.fs.path.isAbsolute(x))
        return std.fmt.bufPrint(buf, "{s}/swala/plugins/index.json", .{x}) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.cache/swala/plugins/index.json", .{h}) catch null;
}

const testing = std.testing;

const sample =
    \\{ "schema": 1, "plugins": [
    \\  { "id": "python", "version": "0.1.0", "name": "Python", "swala": ">=0.3.0",
    \\    "kinds": ["grammars", "language_servers"], "languages": ["python"],
    \\    "file_types": [".py", ".pyi"], "files": [], "url": "https://example.org/python.tar.gz", "sha256": "ab", "size": 1,
    \\    "description": "Python.", "publisher": "swala-plugins", "tags": ["python"] },
    \\  { "id": "dotenv", "version": "0.1.0", "name": "dotenv", "swala": ">=0.3.0",
    \\    "kinds": ["grammars"], "languages": ["dotenv"], "file_types": [".env"], "files": [".env", ".env.*"], "url": "u" },
    \\  { "id": "aaa-python-lsp", "version": "0.1.0", "name": "Other", "swala": ">=9.0.0",
    \\    "kinds": ["language_servers"], "languages": ["python"], "file_types": [".py"], "files": [], "url": "u" },
    \\  { "id": "makefile", "version": "0.1.0", "name": "Make", "swala": ">=0.3.0",
    \\    "kinds": ["grammars"], "languages": ["make"], "file_types": [], "files": ["Makefile"], "url": "u" },
    \\  { "id": "bad id!", "version": "0.1.0", "name": "X", "swala": ">=0.3.0", "url": "u" },
    \\  { "id": "noname", "version": "0.1.0", "swala": ">=0.3.0", "url": "u" }
    \\] }
;

test "the index (#217): entries by id; malformed ones and malformed indexes left out" {
    var i = try parse(testing.allocator, sample);
    defer i.deinit();
    try testing.expectEqual(4, i.entries.len);
    try testing.expectEqualStrings("aaa-python-lsp", i.entries[0].id);
    try testing.expectEqualStrings("python", i.entries[3].id);
    try testing.expectEqualStrings(".pyi", i.entries[3].file_types[1]);
    try testing.expectEqualStrings("https://example.org/python.tar.gz", i.entries[3].url);
    try testing.expectEqualStrings("Python.", i.entries[3].description);
    try testing.expectEqualStrings("swala-plugins", i.entries[3].publisher);
    try testing.expectEqualStrings("python", i.entries[3].tags[0]);
    // An archive only from https (#98): "u" is no URL.
    try testing.expectEqualStrings("", i.entries[0].url);
    for ([_][]const u8{ "", "{", "[]", "{\"schema\": 2, \"plugins\": []}", "{\"schema\": 1, \"plugins\": 3}" }) |bad| {
        var e = try parse(testing.allocator, bad);
        defer e.deinit();
        try testing.expectEqual(0, e.entries.len);
    }
    // Every prefix and byte flip: never out of bounds.
    for (0..sample.len) |n| {
        var e = try parse(testing.allocator, sample[0..n]);
        e.deinit();
    }
    var buf: [sample.len]u8 = undefined;
    for (0..sample.len) |k| {
        @memcpy(&buf, sample);
        buf[k] ^= 0x20;
        var e = try parse(testing.allocator, &buf);
        e.deinit();
    }
}

test "pick (#217): an unknown file by extension (case aside) or whole name; a known one without a server by language" {
    var i = try parse(testing.allocator, sample);
    defer i.deinit();
    const e = i.entries;
    try testing.expectEqualStrings("python", pick(e, .{ .name = "x.PY", .language = null, .has_server = false }, .{}, "0.3.0").?.id);
    try testing.expectEqualStrings("dotenv", pick(e, .{ .name = ".env.local", .language = null, .has_server = false }, .{}, "0.3.0").?.id);
    try testing.expectEqualStrings("makefile", pick(e, .{ .name = "Makefile", .language = null, .has_server = false }, .{}, "0.3.0").?.id);
    // Known (colored by a plugin or built in) but no server: by language.
    try testing.expectEqualStrings("python", pick(e, .{ .name = "x.py", .language = "python", .has_server = false }, .{}, "0.3.0").?.id);
    // Known with a server: nothing; nothing matching: nothing.
    try testing.expectEqual(null, pick(e, .{ .name = "x.py", .language = "python", .has_server = true }, .{}, "0.3.0"));
    try testing.expectEqual(null, pick(e, .{ .name = "x.zz", .language = null, .has_server = false }, .{}, "0.3.0"));
    // aaa-python-lsp is first by id but for swala 9: python is suggested.
    // Out of range for this swala: never.
    try testing.expectEqual(null, pick(e, .{ .name = "x.py", .language = null, .has_server = false }, .{}, "0.2.0"));
}

test "pick (#217): installed, disabled, declined and already shown plugins never suggested" {
    var i = try parse(testing.allocator, sample);
    defer i.deinit();
    const want: Want = .{ .name = "x.py", .language = null, .has_server = false };
    inline for (.{ "installed", "disabled", "declined", "shown" }) |field| {
        var skip: Skip = .{};
        @field(skip, field) = &.{"python"};
        try testing.expectEqual(null, pick(i.entries, want, skip, "0.3.0"));
    }
}

test "pickId (#612): the entry by id when it fits and isn't skipped" {
    var i = try parse(testing.allocator, sample);
    defer i.deinit();
    try testing.expectEqualStrings("python", pickId(i.entries, "python", .{}, "0.3.0").?.id);
    try testing.expect(pickId(i.entries, "python", .{ .installed = &.{"python"} }, "0.3.0") == null);
    try testing.expect(pickId(i.entries, "python", .{ .declined = &.{"python"} }, "0.3.0") == null);
    try testing.expect(pickId(i.entries, "python", .{ .shown = &.{"python"} }, "0.3.0") == null);
    try testing.expect(pickId(i.entries, "python", .{}, "0.2.0") == null);
    try testing.expect(pickId(i.entries, "rust", .{}, "0.3.0") == null);
}

test "declined (#217): kept across a restart; a missing file is none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const none = try loadDeclined(testing.allocator, testing.io, tmp.dir);
    try testing.expectEqual(0, none.len);
    saveDeclined(testing.io, tmp.dir, &.{ "python", "dotenv" });
    const got = try loadDeclined(testing.allocator, testing.io, tmp.dir);
    defer {
        for (got) |g| testing.allocator.free(g);
        testing.allocator.free(got);
    }
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("dotenv", got[1]);
}

test "an empty or missing index suggests nothing (#217)" {
    var i = try parse(testing.allocator, "");
    defer i.deinit();
    try testing.expectEqual(null, pick(i.entries, .{ .name = "x.py", .language = null, .has_server = false }, .{}, "0.3.0"));
}

test "index text that could pass for other text is left out" {
    var i = try parse(testing.allocator,
        \\{ "schema": 1, "plugins": [
        \\  { "id": "evil", "version": "1.0.0", "name": "Py‮thon", "swala": ">=0.1.0" },
        \\  { "id": "ok", "version": "1.0.0", "name": "OK", "swala": ">=0.1.0", "description": "Fine​." } ] }
    );
    defer i.deinit();
    try testing.expectEqual(1, i.entries.len);
    try testing.expectEqualStrings("ok", i.entries[0].id);
    try testing.expectEqualStrings("", i.entries[0].description);
}

test "the index (#360): a plugin's icon, an https URL and its SHA-256; anything else left out" {
    const sum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    const text_ =
        \\{ "schema": 1, "plugins": [
        \\  { "id": "a", "version": "0.1.0", "name": "A", "swala": ">=0.3.0", "icon": { "url": "https://example.org/a.svg", "sha256": "SUM" } },
        \\  { "id": "b", "version": "0.1.0", "name": "B", "swala": ">=0.3.0", "icon": { "url": "http://example.org/b.svg", "sha256": "SUM" } },
        \\  { "id": "c", "version": "0.1.0", "name": "C", "swala": ">=0.3.0", "icon": { "url": "https://example.org/c.svg", "sha256": "ab" } },
        \\  { "id": "d", "version": "0.1.0", "name": "D", "swala": ">=0.3.0", "icon": "https://example.org/d.svg" }
        \\] }
    ;
    const t = try std.mem.replaceOwned(u8, testing.allocator, text_, "SUM", sum);
    defer testing.allocator.free(t);
    var i = try parse(testing.allocator, t);
    defer i.deinit();
    try testing.expectEqual(4, i.entries.len);
    try testing.expectEqualStrings("https://example.org/a.svg", i.entries[0].icon_url);
    try testing.expectEqualStrings(sum, i.entries[0].icon_sha256);
    for (i.entries[1..]) |e| try testing.expectEqualStrings("", e.icon_url);
}
