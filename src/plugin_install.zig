// SPDX-License-Identifier: MIT

//! Installing, updating and removing a plugin (#98) in the user's plugins
//! folder (`$XDG_DATA_HOME/swala/plugins`), from its archive as the index
//! names it (`plugin_archive.zig`).
//!
//! Nothing half done is ever a plugin: the archive's SHA-256 is checked
//! first, it is unpacked into `.<id>.new/` (a dot folder, which `plugin.scan`
//! skips), its manifest read as swala would (its id the folder's), and only
//! then renamed into place; a copy already there is renamed aside to
//! `.<id>.old/` first and deleted after. `cleanup` removes what an
//! interrupted install left. On update, the old `bin/` (language servers
//! downloaded for it, #99) is kept when the new manifest pins the same
//! downloads.
// ponytail: two swala processes installing the same plugin at once race on
// `.<id>.new`; a lock file in the plugins folder if that ever matters.

const std = @import("std");
const Io = std.Io;
const archive = @import("plugin_archive.zig");
const plugin = @import("plugin.zig");
const suggest = @import("suggest.zig");
const jsonc = @import("jsonc.zig");

const log = std.log.scoped(.swala);

pub const Error = archive.Error || error{
    /// The archive isn't the one the index names (its SHA-256).
    Checksum,
    /// The archive's folder or manifest isn't plugin `id`'s, or swala
    /// refuses its manifest (the log says why).
    NotThePlugin,
    /// No such plugin in the user's folder.
    NotInstalled,
    /// The plugins folder couldn't be written.
    Files,
    /// The archive's manifest is another version than the index names.
    WrongVersion,
    /// Another swala is installing or removing a plugin.
    Busy,
};

/// The plugins folder's lock (`.lock` in it), held while a plugin
/// changes, so two swala processes never change plugins, or clean up after
/// one, at once.
pub const Held = struct {
    file: Io.File,

    pub fn release(h: *Held, io: Io) void {
        h.file.unlock(io);
        h.file.close(io);
    }
};

/// Takes `root`'s lock (the folder made if missing); `Busy` while another
/// holds it.
pub fn lock(io: Io, root: []const u8) Error!Held {
    Io.Dir.cwd().createDirPath(io, root) catch return error.Files;
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch return error.Files;
    defer dir.close(io);
    const file = dir.createFile(io, ".lock", .{ .truncate = false }) catch return error.Files;
    errdefer file.close(io);
    if (!(file.tryLock(io, .exclusive) catch return error.Files)) return error.Busy;
    return .{ .file = file };
}

pub const Done = enum { installed, updated };

/// In a plugin's folder: the index it was installed from (#104).
const source_file = ".source";

/// In an update's staging: its `bin/` is the old copy's, moved over, so
/// `cleanup` gives it back if the update is cut short.
const kept_bin_file = ".kept-bin";

/// Installs `gz`, plugin `id`'s archive, into `root` (the user's plugins
/// folder, made if missing), or updates the copy there. `sha256` is the
/// index's, in hex; `swala_version` the running swala's.
/// `source` is the index it came from (#104), kept in its folder's
/// `.source` (`sourceOf`); "" for none.
pub fn install(gpa: std.mem.Allocator, io: Io, root: []const u8, id: []const u8, gz: []const u8, sha256: []const u8, version: []const u8, swala_version: []const u8, source: []const u8) Error!Done {
    if (!plugin.validId(id)) return error.NotThePlugin;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &digest, .{});
    var want: [32]u8 = undefined;
    const parsed = std.fmt.hexToBytes(&want, sha256) catch return error.Checksum;
    if (parsed.len != 32 or !std.mem.eql(u8, &digest, &want)) return error.Checksum;

    var a = try archive.read(gpa, gz);
    defer a.deinit(gpa);
    if (!std.mem.eql(u8, a.top, id)) return error.NotThePlugin;

    var held = try lock(io, root);
    defer held.release(io);
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch return error.Files;
    defer dir.close(io);
    var new_buf: [plugin.max_id + 8]u8 = undefined;
    var old_buf: [plugin.max_id + 8]u8 = undefined;
    const new = std.fmt.bufPrint(&new_buf, ".{s}.new", .{id}) catch unreachable;
    const old = std.fmt.bufPrint(&old_buf, ".{s}.old", .{id}) catch unreachable;
    dir.deleteTree(io, new) catch return error.Files;
    errdefer dir.deleteTree(io, new) catch {};
    dir.createDir(io, new, .default_dir) catch return error.Files;
    {
        var into = dir.openDir(io, new, .{}) catch return error.Files;
        defer into.close(io);
        archive.unpack(&a, io, into) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Files;
        // Ours, never the archive's.
        into.deleteFile(io, source_file) catch |e| if (e != error.FileNotFound) return error.Files;
        into.deleteFile(io, kept_bin_file) catch |e| if (e != error.FileNotFound) return error.Files;
        if (source.len > 0) into.writeFile(io, .{ .sub_path = source_file, .data = source }) catch return error.Files;
    }

    // Read as swala will: refused here, nothing changes.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const new_manifest = try manifestOf(ar, io, dir, new);
    const path = try std.fmt.allocPrint(ar, "{s}/{s}", .{ root, id });
    const p = try plugin.parse(ar, new_manifest orelse return error.NotThePlugin, id, path, .user, swala_version) orelse return error.NotThePlugin;
    // The version the index offered, so what's said installed is.
    if (!std.mem.eql(u8, p.version, version)) return error.WrongVersion;

    const had = if (dir.statFile(io, id, .{ .follow_symlinks = false })) |st| st.kind == .directory else |_| false;
    // Downloads pinned alike: the old bin/ stays (unless the archive
    // brings its own), moved over only once the old copy is aside.
    const keep_bin = had and !a.hasBin() and if (try manifestOf(ar, io, dir, id)) |om| try samePins(ar, om, new_manifest.?) else false;
    const old_bin = try std.fmt.allocPrint(ar, "{s}/bin", .{old});
    const new_bin = try std.fmt.allocPrint(ar, "{s}/bin", .{new});
    var bin_moved = false;
    if (had) {
        dir.deleteTree(io, old) catch return error.Files;
        Io.Dir.rename(dir, id, dir, old, io) catch return error.Files;
        if (keep_bin) {
            // Said before it moves, so a put-back knows whose bin/ it is.
            const mark = try std.fmt.allocPrint(ar, "{s}/{s}", .{ new, kept_bin_file });
            dir.writeFile(io, .{ .sub_path = mark, .data = "" }) catch {
                Io.Dir.rename(dir, old, dir, id, io) catch {};
                return error.Files;
            };
            if (Io.Dir.rename(dir, old_bin, dir, new_bin, io)) {
                bin_moved = true;
            } else |e| if (e != error.FileNotFound) {
                Io.Dir.rename(dir, old, dir, id, io) catch {};
                return error.Files;
            }
        }
    }
    // Cut short from here on, `cleanup` puts the old one back.
    Io.Dir.rename(dir, new, dir, id, io) catch {
        if (bin_moved) Io.Dir.rename(dir, new_bin, dir, old_bin, io) catch {};
        if (had) Io.Dir.rename(dir, old, dir, id, io) catch {};
        return error.Files;
    };
    if (bin_moved) {
        const mark = try std.fmt.allocPrint(ar, "{s}/{s}", .{ id, kept_bin_file });
        dir.deleteFile(io, mark) catch {};
    }
    if (had) dir.deleteTree(io, old) catch |e| log.info("{s}/{s}: {t}; removed at the next start", .{ root, old, e });
    return if (had) .updated else .installed;
}

/// The index plugin `id` in `root` was installed from (#104), into `buf`;
/// null when not known.
pub fn sourceOf(io: Io, root: []const u8, id: []const u8, buf: []u8) ?[]const u8 {
    if (!plugin.validId(id)) return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}", .{ root, id, source_file }) catch return null;
    // A regular file, not a link or a FIFO that would block the read.
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file) return null;
    const text = Io.Dir.cwd().readFile(io, path, buf) catch return null;
    return if (text.len < buf.len and suggest.httpsUrl(text)) text else null;
}

/// Removes plugin `id` from `root`. Its servers must be stopped first.
pub fn remove(io: Io, root: []const u8, id: []const u8) Error!void {
    if (!plugin.validId(id)) return error.NotInstalled;
    var held = try lock(io, root);
    defer held.release(io);
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch return error.NotInstalled;
    defer dir.close(io);
    const st = dir.statFile(io, id, .{ .follow_symlinks = false }) catch return error.NotInstalled;
    if (st.kind != .directory) return error.NotInstalled;
    // Aside first, so a removal cut short leaves no half plugin; not
    // `.old`, an update's backup, which `cleanup` would put back.
    var old_buf: [plugin.max_id + 8]u8 = undefined;
    const old = std.fmt.bufPrint(&old_buf, ".{s}.gone", .{id}) catch unreachable;
    dir.deleteTree(io, old) catch return error.Files;
    Io.Dir.rename(dir, id, dir, old, io) catch return error.Files;
    dir.deleteTree(io, old) catch |e| log.info("{s}/{s}: {t}; removed at the next start", .{ root, old, e });
}

/// Puts right what interrupted changes left in `root`: an update's backup
/// (`.<id>.old`) is put back when the plugin isn't there (cut short before
/// its swap, the kept `bin/` with it), else removed; `.<id>.new` and a
/// removal's `.<id>.gone` are removed. Nothing while another swala holds
/// the lock: its change is under way.
pub fn cleanup(io: Io, root: []const u8) void {
    cleanupUpTo(io, root, 64);
}

/// `cleanup`, at most `max` leftovers a run (the rest the next start's).
fn cleanupUpTo(io: Io, root: []const u8, comptime max: usize) void {
    var held = lock(io, root) catch return;
    defer held.release(io);
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const Name = struct { buf: [plugin.max_id + 8]u8, len: usize };
    var names: [max]Name = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (n == names.len) break;
        if (e.kind != .directory or e.name.len > names[0].buf.len or e.name.len < 6 or e.name[0] != '.') continue;
        if (!std.mem.endsWith(u8, e.name, ".new") and !std.mem.endsWith(u8, e.name, ".old") and !std.mem.endsWith(u8, e.name, ".gone")) continue;
        // An update's staging waits for its backup to be dealt with first
        // (its bin/ may go back into it), in this run or a later one.
        if (std.mem.endsWith(u8, e.name, ".new")) {
            var old_buf: [plugin.max_id + 8]u8 = undefined;
            @memcpy(old_buf[0..e.name.len], e.name);
            @memcpy(old_buf[e.name.len - 4 .. e.name.len], ".old");
            if (dir.statFile(io, old_buf[0..e.name.len], .{ .follow_symlinks = false })) |_| continue else |_| {}
        }
        @memcpy(names[n].buf[0..e.name.len], e.name);
        names[n].len = e.name.len;
        n += 1;
    }
    // Backups first, while their staging (and its bin/) is still there.
    for (names[0..n]) |*x| {
        const name = x.buf[0..x.len];
        if (!std.mem.endsWith(u8, name, ".old")) continue;
        const id = name[1 .. name.len - 4];
        if (!plugin.validId(id) or dir.statFile(io, id, .{ .follow_symlinks = false }) != error.FileNotFound) continue;
        var bin_buf: [2 * plugin.max_id + 16]u8 = undefined;
        var to_buf: [2 * plugin.max_id + 16]u8 = undefined;
        const from = std.fmt.bufPrint(&bin_buf, ".{s}.new/bin", .{id}) catch continue;
        const to = std.fmt.bufPrint(&to_buf, "{s}/bin", .{name}) catch continue;
        var mark_buf: [2 * plugin.max_id + 16]u8 = undefined;
        const mark = std.fmt.bufPrint(&mark_buf, ".{s}.new/{s}", .{ id, kept_bin_file }) catch continue;
        // Only the old copy's bin/ goes back, never one the archive brought.
        const ours = if (dir.statFile(io, mark, .{ .follow_symlinks = false })) |_| true else |_| false;
        // Either step failing: the backup and the staging both stay, for
        // the next start to try again.
        const put_back = blk: {
            if (ours and dir.statFile(io, to, .{ .follow_symlinks = false }) == error.FileNotFound) Io.Dir.rename(dir, from, dir, to, io) catch |e| if (e != error.FileNotFound) break :blk e;
            Io.Dir.rename(dir, name, dir, id, io) catch |e| break :blk e;
            break :blk {};
        };
        if (put_back) |_| {
            log.info("{s}/{s}: an update cut short; the old one put back", .{ root, id });
            // Its staging, left out of the batch for it.
            dir.deleteTree(io, from[0 .. from.len - "/bin".len]) catch |e| log.info("{s}/.{s}.new: {t}", .{ root, id, e });
        } else |e| log.info("{s}/{s}: {t}; kept to try again", .{ root, name, e });
        x.len = 0;
    }
    for (names[0..n]) |x| {
        if (x.len == 0) continue;
        const name = x.buf[0..x.len];
        log.info("{s}/{s}: left by a change cut short; removed", .{ root, name });
        dir.deleteTree(io, name) catch |e| log.info("{s}/{s}: {t}", .{ root, name, e });
    }
}

/// `folder/plugin.json` under `dir`, a regular file within the limit, or
/// null.
fn manifestOf(a: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8) error{OutOfMemory}!?[]const u8 {
    const name = try std.fmt.allocPrint(a, "{s}/plugin.json", .{folder});
    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file) return null;
    return dir.readFileAlloc(io, name, a, .limited(plugin.max_manifest)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Both manifests pin the same downloads: the `sha256` of every target of
/// every language server's `download`, compared as sets, and at least one.
fn samePins(a: std.mem.Allocator, old: []const u8, new: []const u8) error{OutOfMemory}!bool {
    const x = try pins(a, old);
    const y = try pins(a, new);
    if (x.len == 0 or x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn pins(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var place: jsonc.Place = undefined;
    const root = jsonc.parse(a, text, &place) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else &.{};
    var out: std.ArrayList([]const u8) = .empty;
    const contributes = if (root == .object) root.object.get("contributes") else null;
    const servers = if (contributes) |c| (if (c == .object) c.object.get("language_servers") else null) else null;
    if (servers) |s| if (s == .array) for (s.array.items) |server| {
        if (server != .object) continue;
        const dl = server.object.get("download") orelse continue;
        if (dl != .object) continue;
        for (dl.object.values()) |target| {
            if (target != .object) continue;
            const sum = target.object.get("sha256") orelse continue;
            if (sum == .string) try out.append(a, sum.string);
        }
    };
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, p: []const u8, q: []const u8) bool {
            return std.mem.lessThan(u8, p, q);
        }
    }.lt);
    return out.items;
}

// Tests.

const testing = std.testing;

fn manifest(comptime version: []const u8, comptime sha: []const u8) []const u8 {
    return "{ \"schema\": 1, \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"" ++ version ++ "\", \"swala\": \">=0.1.0\"" ++
        (if (sha.len == 0) "" else ", \"contributes\": { \"language_servers\": [ { \"name\": \"s\", \"language\": \"python\", \"command\": [\"bin/s\"], \"download\": { \"linux-x86_64\": { \"url\": \"https://x\", \"sha256\": \"" ++ sha ++ "\", \"size\": 1, \"format\": \"gz\", \"program\": \"s\" } } } ] }") ++ " }";
}

/// The archive and its SHA-256 in hex.
fn packed_(entries: []const archive.TestEntry) !struct { []u8, [64]u8 } {
    const gz = try archive.testArchive(testing.allocator, entries);
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &d, .{});
    return .{ gz, std.fmt.bytesToHex(d, .lower) };
}

fn rootOf(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    const r = try std.fmt.bufPrint(buf[n..], "{s}/plugins", .{buf[0..n]});
    return r;
}

fn readIn(tmp: *testing.TmpDir, path: []const u8) ![]u8 {
    return tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(4096));
}

test "plugin install (#98): installed, updated, removed; nothing left aside" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);

    const v1, const sum1 = try packed_(&.{ .{ .name = "pets/", .kind = '5' }, .{ .name = "pets/plugin.json", .data = manifest("1.0.0", "") }, .{ .name = "pets/a.txt", .data = "one" } });
    defer testing.allocator.free(v1);
    try testing.expectEqual(Done.installed, try install(testing.allocator, testing.io, root, "pets", v1, &sum1, "1.0.0", "0.4.0", ""));
    const a1 = try readIn(&tmp, "plugins/pets/a.txt");
    defer testing.allocator.free(a1);
    try testing.expectEqualStrings("one", a1);

    const v2, const sum2 = try packed_(&.{ .{ .name = "pets/plugin.json", .data = manifest("2.0.0", "") }, .{ .name = "pets/b.txt", .data = "two" } });
    defer testing.allocator.free(v2);
    try testing.expectEqual(Done.updated, try install(testing.allocator, testing.io, root, "pets", v2, &sum2, "2.0.0", "0.4.0", ""));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets/a.txt", .{}));
    _ = try tmp.dir.statFile(testing.io, "plugins/pets/b.txt", .{});

    try remove(testing.io, root, "pets");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets", .{}));
    try testing.expectError(error.NotInstalled, remove(testing.io, root, "pets"));
    var plugins = try tmp.dir.openDir(testing.io, "plugins", .{ .iterate = true });
    defer plugins.close(testing.io);
    var it = plugins.iterate();
    // Only the lock.
    try testing.expectEqualStrings(".lock", (try it.next(testing.io)).?.name);
    try testing.expectEqual(null, try it.next(testing.io));
}

test "plugin install (#104): the source it came from is kept, whatever the archive says" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    const gz, const sum = try packed_(&.{ .{ .name = "pets/plugin.json", .data = manifest("1.0.0", "") }, .{ .name = "pets/.source", .data = "https://github.com/forinda/swala-plugins/releases/download/index/index.json" } });
    defer testing.allocator.free(gz);
    _ = try install(testing.allocator, testing.io, root, "pets", gz, &sum, "1.0.0", "0.4.0", "https://other.example/i.json");
    var src_buf: [suggest.max_url]u8 = undefined;
    try testing.expectEqualStrings("https://other.example/i.json", sourceOf(testing.io, root, "pets", &src_buf).?);
    // None known: none kept, not the archive's.
    _ = try install(testing.allocator, testing.io, root, "pets", gz, &sum, "1.0.0", "0.4.0", "");
    try testing.expectEqual(null, sourceOf(testing.io, root, "pets", &src_buf));
    try testing.expectEqual(null, sourceOf(testing.io, root, "cats", &src_buf));
    try testing.expectEqual(null, sourceOf(testing.io, root, "../x", &src_buf));
    // Too long for the buffer, or not a file: not known.
    _ = try install(testing.allocator, testing.io, root, "pets", gz, &sum, "1.0.0", "0.4.0", "https://other.example/i.json");
    var small: [10]u8 = undefined;
    try testing.expectEqual(null, sourceOf(testing.io, root, "pets", &small));
    try tmp.dir.deleteFile(testing.io, "plugins/pets/.source");
    try tmp.dir.createDir(testing.io, "plugins/pets/.source", .default_dir);
    try testing.expectEqual(null, sourceOf(testing.io, root, "pets", &src_buf));
}

test "plugin install (#98): a checksum mismatch, another plugin, a refused manifest: nothing installed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    const gz, const sum = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0", "") }});
    defer testing.allocator.free(gz);
    var bad = sum;
    bad[0] = if (bad[0] == '0') '1' else '0';
    try testing.expectError(error.Checksum, install(testing.allocator, testing.io, root, "pets", gz, &bad, "1.0.0", "0.4.0", ""));
    try testing.expectError(error.Checksum, install(testing.allocator, testing.io, root, "pets", gz, "zz", "1.0.0", "0.4.0", ""));
    try testing.expectError(error.NotThePlugin, install(testing.allocator, testing.io, root, "cats", gz, &sum, "1.0.0", "0.4.0", ""));
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // a refused manifest warns
    try testing.expectError(error.NotThePlugin, install(testing.allocator, testing.io, root, "pets", gz, &sum, "1.0.0", "0.0.1", ""));
    // The archive's folder another's, its manifest this plugin's.
    const moved, const moved_sum = try packed_(&.{.{ .name = "cats/plugin.json", .data = manifest("1.0.0", "") }});
    defer testing.allocator.free(moved);
    try testing.expectError(error.NotThePlugin, install(testing.allocator, testing.io, root, "pets", moved, &moved_sum, "1.0.0", "0.4.0", ""));
    const other, const other_sum = try packed_(&.{.{ .name = "pets/plugin.json", .data = "{ \"schema\": 1, \"id\": \"cats\" }" }});
    defer testing.allocator.free(other);
    try testing.expectError(error.NotThePlugin, install(testing.allocator, testing.io, root, "pets", other, &other_sum, "1.0.0", "0.4.0", ""));
    var plugins = try tmp.dir.openDir(testing.io, "plugins", .{ .iterate = true });
    defer plugins.close(testing.io);
    var it = plugins.iterate();
    // Only the lock.
    try testing.expectEqualStrings(".lock", (try it.next(testing.io)).?.name);
    try testing.expectEqual(null, try it.next(testing.io));
}

test "plugin install (#98): an update pinning the same downloads keeps bin/, others don't" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    const v1, const s1 = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0", "aa") }});
    defer testing.allocator.free(v1);
    _ = try install(testing.allocator, testing.io, root, "pets", v1, &s1, "1.0.0", "0.4.0", "");
    try tmp.dir.createDirPath(testing.io, "plugins/pets/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/pets/bin/s", .data = "server" });
    const v2, const s2 = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.1.0", "aa") }});
    defer testing.allocator.free(v2);
    _ = try install(testing.allocator, testing.io, root, "pets", v2, &s2, "1.1.0", "0.4.0", "");
    const kept = try readIn(&tmp, "plugins/pets/bin/s");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("server", kept);
    // The staging's marker gone with the update done.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets/" ++ kept_bin_file, .{}));
    const v3, const s3 = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.2.0", "bb") }});
    defer testing.allocator.free(v3);
    _ = try install(testing.allocator, testing.io, root, "pets", v3, &s3, "1.2.0", "0.4.0", "");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets/bin/s", .{}));
    // Neither pinning anything: nothing to keep it for.
    try tmp.dir.createDirPath(testing.io, "plugins/pets/bin");
    const v4, const s4 = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.3.0", "") }});
    defer testing.allocator.free(v4);
    _ = try install(testing.allocator, testing.io, root, "pets", v4, &s4, "1.3.0", "0.4.0", "");
    try tmp.dir.createDirPath(testing.io, "plugins/pets/bin");
    const v5, const s5 = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.4.0", "") }});
    defer testing.allocator.free(v5);
    _ = try install(testing.allocator, testing.io, root, "pets", v5, &s5, "1.4.0", "0.4.0", "");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets/bin", .{}));
}

test "plugin install (#98): what an interrupted install left is removed at the next start" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.new/queries");
    try tmp.dir.createDirPath(testing.io, "plugins/.cats.gone");
    try tmp.dir.createDirPath(testing.io, "plugins/dogs");
    // An update done but for its backup: the backup goes.
    try tmp.dir.createDirPath(testing.io, "plugins/.dogs.old");
    try tmp.dir.createDirPath(testing.io, "plugins/.keep-me");
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    cleanup(testing.io, root);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.pets.new", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.cats.gone", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/cats", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.dogs.old", .{}));
    _ = try tmp.dir.statFile(testing.io, "plugins/dogs", .{});
    _ = try tmp.dir.statFile(testing.io, "plugins/.keep-me", .{});
}

test "plugin install (review of #256): an update cut short before its swap leaves the old plugin, bin/ and all" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    // Moved aside, its kept bin/ already in the new copy, not yet swapped.
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.old");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.old/plugin.json", .data = manifest("1.0.0", "aa") });
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.new/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/bin/s", .data = "server" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/" ++ kept_bin_file, .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/plugin.json", .data = manifest("1.1.0", "aa") });
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    cleanup(testing.io, root);
    const m = try readIn(&tmp, "plugins/pets/plugin.json");
    defer testing.allocator.free(m);
    try testing.expect(std.mem.indexOf(u8, m, "1.0.0") != null);
    const kept = try readIn(&tmp, "plugins/pets/bin/s");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("server", kept);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.pets.new", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.pets.old", .{}));
}

test "plugin install (review of #256): an archive of another version than the index's isn't installed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    const gz, const sum = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0", "") }});
    defer testing.allocator.free(gz);
    try testing.expectError(error.WrongVersion, install(testing.allocator, testing.io, root, "pets", gz, &sum, "2.0.0", "0.4.0", ""));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.pets.new", .{}));
}

test "plugin install (review of #256): one change at a time across processes: cleanup waits its turn, installs are busy" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    const gz, const sum = try packed_(&.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0", "") }});
    defer testing.allocator.free(gz);
    _ = try install(testing.allocator, testing.io, root, "pets", gz, &sum, "1.0.0", "0.4.0", "");
    // Another process mid-change: its staging is left alone.
    var held = try lock(testing.io, root);
    try tmp.dir.createDirPath(testing.io, "plugins/.cats.new");
    cleanup(testing.io, root);
    _ = try tmp.dir.statFile(testing.io, "plugins/.cats.new", .{});
    try testing.expectError(error.Busy, install(testing.allocator, testing.io, root, "pets", gz, &sum, "1.0.0", "0.4.0", ""));
    try testing.expectError(error.Busy, remove(testing.io, root, "pets"));
    held.release(testing.io);
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    cleanup(testing.io, root);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/.cats.new", .{}));
    try remove(testing.io, root, "pets");
}

test "plugin install (review of #256): a put-back that fails keeps the backup and the staging for the next start" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest; // root writes anywhere
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.old");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.old/plugin.json", .data = manifest("1.0.0", "aa") });
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.new/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/bin/s", .data = "server" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/" ++ kept_bin_file, .data = "" });
    // bin/ can't go back into the backup.
    var old = try tmp.dir.openDir(testing.io, "plugins/.pets.old", .{ .iterate = true });
    defer old.close(testing.io);
    try old.setPermissions(testing.io, @fromBackingInt(@intCast(0o500)));
    defer old.setPermissions(testing.io, .default_dir) catch {};
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    cleanup(testing.io, root);
    _ = try tmp.dir.statFile(testing.io, "plugins/.pets.old/plugin.json", .{});
    _ = try tmp.dir.statFile(testing.io, "plugins/.pets.new/bin/s", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets", .{}));
}

test "plugin install (review of #256): an update's staging kept for its backup past cleanup's batch" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.old");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.old/plugin.json", .data = manifest("1.0.0", "aa") });
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.new/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/bin/s", .data = "server" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/" ++ kept_bin_file, .data = "" });
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    // One leftover a run: the staging may come before its backup.
    for (0..3) |_| cleanupUpTo(testing.io, root, 1);
    const kept = try readIn(&tmp, "plugins/pets/bin/s");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("server", kept);
}

test "plugin install (review of #256): a put-back takes no bin/ the new archive brought" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
    const root = try rootOf(&tmp, &buf);
    // The old copy had none; the archive's own bin/ in the staging.
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.old");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.old/plugin.json", .data = manifest("1.0.0", "") });
    try tmp.dir.createDirPath(testing.io, "plugins/.pets.new/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/.pets.new/bin/s", .data = "new" });
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    cleanup(testing.io, root);
    _ = try tmp.dir.statFile(testing.io, "plugins/pets/plugin.json", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "plugins/pets/bin", .{}));
}
