// SPDX-License-Identifier: MIT

//! The plugins index (#98): what can be installed, from the indexes named
//! in `plugins.sources` (config.json; the shipped layer names the plugins
//! repo's), merged (the plugins repo's copy of an id wins, else the first
//! source's; plugins from others aren't reviewed, #104) and kept in swala's
//! cache as one `index.json` (`suggest.indexPath`), which suggestions
//! (#217) read too. Fetched at most once a day, or when asked; each
//! source over HTTPS, at most `suggest.max_index` bytes, read as untrusted
//! (`suggest.parse`).

const std = @import("std");
const Io = std.Io;
const suggest = @import("suggest.zig");

const log = std.log.scoped(.swala);

/// The plugins repo's index: the shipped layer's source.
pub const default_source = "https://github.com/forinda/swala-plugins/releases/download/index/index.json";
/// Sources read, at most.
pub const max_sources = 8;
/// A source's URL, at most.
pub const max_url = suggest.max_url;
/// The cached index is fetched again after this long.
pub const refresh_ns: i96 = 24 * std.time.ns_per_hour;

/// An index's URL swala fetches: `https`, one printable line.
pub fn validSource(url: []const u8) bool {
    return suggest.httpsUrl(url);
}

/// An index as fetched from `url`.
pub const Body = struct { url: []const u8, bytes: []const u8 };

/// Whether `e` comes from the plugins repo's index (#104): plugins from
/// other sources are not reviewed.
pub fn reviewed(e: *const suggest.Entry) bool {
    return std.mem.eql(u8, e.source, default_source);
}

/// The host of `url` (`https://host[:port]/...`), for "from <host>".
pub fn hostOf(url: []const u8) []const u8 {
    const scheme = "https://";
    const rest = if (std.ascii.startsWithIgnoreCase(url, scheme)) url[scheme.len..] else url;
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..end];
    return if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
}

/// The indexes in `bodies` as one: an id the default source names is
/// its; else the first source's, in their order. Each entry gets its
/// source (whatever the index says), another source's copy of an id is a
/// clash, and a body that isn't an index is listed as broken.
pub fn merge(gpa: std.mem.Allocator, bodies: []const Body) error{OutOfMemory}!suggest.Index {
    var out: suggest.Index = .{ .arena = .init(gpa) };
    errdefer out.deinit();
    const a = out.arena.allocator();
    var all: std.ArrayList(suggest.Entry) = .empty;
    var clashes: std.ArrayList(suggest.Clash) = .empty;
    var broken: std.ArrayList([]const u8) = .empty;
    // Each id's source.
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for ([_]bool{ true, false }) |default_pass| for (bodies) |body| {
        if (std.mem.eql(u8, body.url, default_source) != default_pass) continue;
        const url = try a.dupe(u8, body.url);
        // Parsed into the merged index's arena: its entries stay.
        const one = suggest.parseInto(a, body.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotAnIndex => {
                try broken.append(a, url);
                continue;
            },
        };
        for (one) |e| {
            if (all.items.len == suggest.max_entries) break;
            const got = try seen.getOrPut(a, e.id);
            if (got.found_existing) {
                if (!std.mem.eql(u8, got.value_ptr.*, url)) try clashes.append(a, .{ .id = e.id, .source = url });
                continue;
            }
            got.value_ptr.* = url;
            var kept = e;
            kept.source = url;
            try all.append(a, kept);
        }
    };
    out.clashes = clashes.items;
    out.broken = broken.items;
    std.mem.sortUnstable(suggest.Entry, all.items, {}, struct {
        fn lt(_: void, x: suggest.Entry, y: suggest.Entry) bool {
            return std.mem.order(u8, x.id, y.id) == .lt;
        }
    }.lt);
    out.entries = all.items;
    return out;
}

/// Where `url` is in `sources`; past them all when it isn't.
pub fn position(sources: []const []const u8, url: []const u8) usize {
    for (sources, 0..) |x, k| if (std.mem.eql(u8, x, url)) return k;
    return sources.len;
}

/// Plugin `id` in `index`, if there.
pub fn find(index: *const suggest.Index, id: []const u8) ?*const suggest.Entry {
    const i = std.sort.binarySearch(suggest.Entry, index.entries, id, struct {
        fn order(key: []const u8, e: suggest.Entry) std.math.Order {
            return std.mem.order(u8, key, e.id);
        }
    }.order) orelse return null;
    return &index.entries[i];
}

/// Writes `index` to `path` as an index (schema 1), through a temporary
/// file renamed over it; its folder made if missing.
pub fn write(gpa: std.mem.Allocator, io: Io, path: []const u8, index: *const suggest.Index, sources: []const []const u8) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, .{ .schema = 1, .sources = sources, .plugins = index.entries }, .{});
    defer gpa.free(json);
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(io, d);
    // A temporary file of its own (random name), so two swalas writing at
    // once never share one; renamed over the cache.
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, json);
    try file.replace(io);
}

/// The cache at `path` when it was fetched from `sources`, in that order
/// (`write` keeps them in it), else null: `plugins.sources` changed since.
pub fn cachedFor(gpa: std.mem.Allocator, io: Io, path: []const u8, sources: []const []const u8) error{OutOfMemory}!?[]u8 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(suggest.max_index)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    errdefer gpa.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else none(gpa, bytes);
    const list = if (root == .object) root.object.get("sources") orelse return none(gpa, bytes) else return none(gpa, bytes);
    if (list != .array or list.array.items.len != sources.len) return none(gpa, bytes);
    for (list.array.items, sources) |x, want| if (x != .string or !std.mem.eql(u8, x.string, want)) return none(gpa, bytes);
    return bytes;
}

fn none(gpa: std.mem.Allocator, bytes: []u8) ?[]u8 {
    gpa.free(bytes);
    return null;
}

/// The cache at `path` was written less than a day before `now`.
pub fn fresh(io: Io, path: []const u8, now: Io.Timestamp) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    const age = now.nanoseconds - st.mtime.nanoseconds;
    return age >= 0 and age < refresh_ns;
}

// Tests.

const testing = std.testing;

fn entryJson(comptime id: []const u8, comptime version: []const u8) []const u8 {
    return "{ \"id\": \"" ++ id ++ "\", \"name\": \"N\", \"version\": \"" ++ version ++ "\", \"swala\": \">=0.3.0\", \"url\": \"https://x/" ++ id ++ ".tar.gz\", \"sha256\": \"ab\" }";
}

test "plugin index (#98): sources merged, the first naming an id wins; bad ones add nothing" {
    const one = comptime "{ \"schema\": 1, \"plugins\": [" ++ entryJson("pets", "1.0.0") ++ "," ++ entryJson("bash", "1.0.0") ++ "] }";
    const two = comptime "{ \"schema\": 1, \"plugins\": [" ++ entryJson("pets", "9.0.0") ++ "," ++ entryJson("css", "2.0.0") ++ "] }";
    var index = try merge(testing.allocator, &.{ .{ .url = "https://a/i.json", .bytes = one }, .{ .url = "https://b/i.json", .bytes = "not json" }, .{ .url = "https://c/i.json", .bytes = two }, .{ .url = "https://d/i.json", .bytes = "{ \"schema\": 2, \"plugins\": [] }" } });
    defer index.deinit();
    try testing.expectEqual(3, index.entries.len);
    try testing.expectEqualStrings("1.0.0", find(&index, "pets").?.version);
    try testing.expectEqualStrings("2.0.0", find(&index, "css").?.version);
    try testing.expectEqual(null, find(&index, "rust"));
}

test "plugin index (#98): written to the cache and read back as an index" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/cache/swala/plugins/index.json", .{buf[0..n]});
    const sum = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const body = "{ \"schema\": 1, \"plugins\": [ { \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"1.0.0\", \"swala\": \">=0.3.0\", \"url\": \"https://x/p.tar.gz\", \"sha256\": \"" ++ sum ++ "\", \"size\": 12 } ] }";
    var index = try merge(testing.allocator, &.{.{ .url = "https://other.example/i.json", .bytes = body }});
    defer index.deinit();
    try write(testing.allocator, testing.io, path, &index, &.{"https://other.example/i.json"});
    const now = Io.Clock.real.now(testing.io);
    try testing.expect(fresh(testing.io, path, now));
    try testing.expect(!fresh(testing.io, path, .{ .nanoseconds = now.nanoseconds + refresh_ns + 1 }));
    try testing.expect(!fresh(testing.io, "/nonexistent/index.json", now));
    const back = try Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(suggest.max_index));
    defer testing.allocator.free(back);
    var again = try suggest.parse(testing.allocator, back);
    defer again.deinit();
    const e = find(&again, "pets").?;
    try testing.expectEqualStrings(sum, e.sha256);
    try testing.expectEqual(12, e.size);
    try testing.expectEqualStrings("https://x/p.tar.gz", e.url);
    // Where it came from is kept (#104).
    try testing.expectEqualStrings("https://other.example/i.json", e.source);
}

test "plugin index (#104): the default source wins a clash; each entry knows its source; broken sources listed" {
    // An entry naming its own source doesn't get it.
    const other = comptime "{ \"schema\": 1, \"plugins\": [" ++ entryJson("pets", "9.0.0") ++ "," ++
        "{ \"id\": \"cats\", \"name\": \"C\", \"version\": \"1.0.0\", \"swala\": \">=0.3.0\", \"source\": \"" ++ default_source ++ "\" }] }";
    const ours = comptime "{ \"schema\": 1, \"plugins\": [" ++ entryJson("pets", "1.0.0") ++ "] }";
    var index = try merge(testing.allocator, &.{
        .{ .url = "https://other.example/i.json", .bytes = other },
        .{ .url = "https://broken.example/i.json", .bytes = "<html>" },
        .{ .url = default_source, .bytes = ours },
    });
    defer index.deinit();
    const pets = find(&index, "pets").?;
    try testing.expectEqualStrings("1.0.0", pets.version);
    try testing.expect(reviewed(pets));
    const cats = find(&index, "cats").?;
    try testing.expectEqualStrings("https://other.example/i.json", cats.source);
    try testing.expect(!reviewed(cats));
    try testing.expectEqualStrings("other.example", hostOf(cats.source));
    try testing.expectEqual(1, index.clashes.len);
    try testing.expectEqualStrings("pets", index.clashes[0].id);
    try testing.expectEqualStrings("https://other.example/i.json", index.clashes[0].source);
    try testing.expectEqual(1, index.broken.len);
    try testing.expectEqualStrings("https://broken.example/i.json", index.broken[0]);
    // Two other sources: the first wins, and the second clashes.
    var two = try merge(testing.allocator, &.{ .{ .url = "https://a.example/i", .bytes = ours }, .{ .url = "https://b.example/i", .bytes = other } });
    defer two.deinit();
    try testing.expectEqualStrings("1.0.0", find(&two, "pets").?.version);
    try testing.expectEqualStrings("https://b.example/i", two.clashes[0].source);
    // A source naming an id twice: no clash with itself.
    var self = try merge(testing.allocator, &.{.{ .url = "https://a.example/i", .bytes = comptime "{ \"schema\": 1, \"plugins\": [" ++ entryJson("pets", "1.0.0") ++ "," ++ entryJson("pets", "2.0.0") ++ "] }" }});
    defer self.deinit();
    try testing.expectEqual(0, self.clashes.len);
    // A cache's source is read back only when it's https.
    var cached = try suggest.parse(testing.allocator, "{ \"schema\": 1, \"plugins\": [ { \"id\": \"pets\", \"name\": \"P\", \"version\": \"1.0.0\", \"swala\": \">=0.3.0\", \"source\": \"http://a.example/i\" } ] }");
    defer cached.deinit();
    try testing.expectEqualStrings("", cached.entries[0].source);
    try testing.expectEqualStrings("a.example", hostOf("https://a.example"));
    try testing.expectEqualStrings("a.example:8443", hostOf("https://user@a.example:8443/x?y#z"));
}

test "plugin index (#98): only https sources" {
    try testing.expect(validSource(default_source));
    for ([_][]const u8{ "http://x/index.json", "file:///etc/passwd", "https://", "https://x/a b", "https://x/\n", "" }) |u|
        try testing.expect(!validSource(u));
}

test "plugin index (review of #256): the cache is only for the sources it was fetched from, in their order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/index.json", .{buf[0..n]});
    var index = try merge(testing.allocator, &.{.{ .url = "https://a/i.json", .bytes = "{ \"schema\": 1, \"plugins\": [" ++ comptime entryJson("pets", "1.0.0") ++ "] }" }});
    defer index.deinit();
    const ab: []const []const u8 = &.{ "https://a/i.json", "https://b/i.json" };
    try write(testing.allocator, testing.io, path, &index, ab);
    const got = (try cachedFor(testing.allocator, testing.io, path, ab)).?;
    defer testing.allocator.free(got);
    var back = try suggest.parse(testing.allocator, got);
    defer back.deinit();
    try testing.expect(find(&back, "pets") != null);
    try testing.expectEqual(null, try cachedFor(testing.allocator, testing.io, path, &.{ "https://b/i.json", "https://a/i.json" }));
    try testing.expectEqual(null, try cachedFor(testing.allocator, testing.io, path, &.{"https://a/i.json"}));
    try testing.expectEqual(null, try cachedFor(testing.allocator, testing.io, path, &.{}));
    // An older cache, naming none: for no sources.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "index.json", .data = "{ \"schema\": 1, \"plugins\": [] }" });
    try testing.expectEqual(null, try cachedFor(testing.allocator, testing.io, path, ab));
    try testing.expectEqual(null, try cachedFor(testing.allocator, testing.io, "/nonexistent/index.json", ab));
}

test "plugin index (review of #256): written through a temporary file of its own, not a shared name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/index.json", .{buf[0..n]});
    // Another writer's fixed name in the way: no matter.
    try tmp.dir.createDirPath(testing.io, "index.json.new");
    var index = try merge(testing.allocator, &.{.{ .url = "https://a/i.json", .bytes = "{ \"schema\": 1, \"plugins\": [] }" }});
    defer index.deinit();
    try write(testing.allocator, testing.io, path, &index, &.{"https://a/i.json"});
    const got = (try cachedFor(testing.allocator, testing.io, path, &.{"https://a/i.json"})).?;
    testing.allocator.free(got);
}

test "plugin index (#360): the cache keeps a plugin's icon" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/index.json", .{buf[0..n]});
    const sum = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const body = "{ \"schema\": 1, \"plugins\": [ { \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"1.0.0\", \"swala\": \">=0.3.0\", \"icon\": { \"url\": \"https://x/pets.svg\", \"sha256\": \"" ++ sum ++ "\" } } ] }";
    var index = try merge(testing.allocator, &.{.{ .url = default_source, .bytes = body }});
    defer index.deinit();
    try write(testing.allocator, testing.io, path, &index, &.{default_source});
    const back = try Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(suggest.max_index));
    defer testing.allocator.free(back);
    var again = try suggest.parse(testing.allocator, back);
    defer again.deinit();
    const e = find(&again, "pets").?;
    try testing.expectEqualStrings("https://x/pets.svg", e.icon_url);
    try testing.expectEqualStrings(sum, e.icon_sha256);
}
