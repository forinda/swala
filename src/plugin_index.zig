// SPDX-License-Identifier: MIT

//! The plugins index (#98): what can be installed, from the indexes named
//! in `plugins.sources` (config.json; the shipped layer names the plugins
//! repo's), merged (the first source naming an id wins) and kept in swala's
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
pub const max_url = 2048;
/// The cached index is fetched again after this long.
pub const refresh_ns: i96 = 24 * std.time.ns_per_hour;

/// An index's URL swala fetches: `https`, one printable line.
pub fn validSource(url: []const u8) bool {
    if (url.len > max_url or !std.ascii.startsWithIgnoreCase(url, "https://") or url.len == "https://".len) return false;
    for (url) |c| if (c <= 0x20 or c >= 0x7f) return false;
    return true;
}

/// The indexes in `bodies`, in their sources' order, as one: an id the
/// first names is that one's. Bodies that aren't indexes add nothing.
pub fn merge(gpa: std.mem.Allocator, bodies: []const []const u8) error{OutOfMemory}!suggest.Index {
    var out: suggest.Index = .{ .arena = .init(gpa) };
    errdefer out.deinit();
    const a = out.arena.allocator();
    var all: std.ArrayList(suggest.Entry) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (bodies) |body| {
        // Parsed into the merged index's arena: its entries stay.
        const one = try suggest.parseInto(a, body);
        for (one) |e| {
            if (all.items.len == suggest.max_entries) break;
            const got = try seen.getOrPut(a, e.id);
            if (got.found_existing) continue;
            try all.append(a, e);
        }
    }
    std.mem.sortUnstable(suggest.Entry, all.items, {}, struct {
        fn lt(_: void, x: suggest.Entry, y: suggest.Entry) bool {
            return std.mem.order(u8, x.id, y.id) == .lt;
        }
    }.lt);
    out.entries = all.items;
    return out;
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
pub fn write(gpa: std.mem.Allocator, io: Io, path: []const u8, index: *const suggest.Index) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, .{ .schema = 1, .plugins = index.entries }, .{});
    defer gpa.free(json);
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(io, d);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.new", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = json });
    errdefer Io.Dir.cwd().deleteFile(io, tmp) catch {};
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), path, io);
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
    var index = try merge(testing.allocator, &.{ one, "not json", two, "{ \"schema\": 2, \"plugins\": [] }" });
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
    var index = try merge(testing.allocator, &.{body});
    defer index.deinit();
    try write(testing.allocator, testing.io, path, &index);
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
}

test "plugin index (#98): only https sources" {
    try testing.expect(validSource(default_source));
    for ([_][]const u8{ "http://x/index.json", "file:///etc/passwd", "https://", "https://x/a b", "https://x/\n", "" }) |u|
        try testing.expect(!validSource(u));
}
