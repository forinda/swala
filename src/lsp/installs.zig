// SPDX-License-Identifier: MIT

//! Downloaded language servers installed by version (#603): each
//! server program in a home of its own,
//! `<data>/swala/servers/<plugin>/<program>/`, holding a folder per
//! version and a `current` file naming the one in use:
//!
//! ```
//! <home>/current                 "6.1.0-3f0c2a91b7de\n"
//! <home>/6.1.0-3f0c2a91b7de/     a version: <program>, <program>.pkg/, <program>.with/<package>/
//! <home>/<version>/.in-use-<pid> a swala running it
//! <home>/.partial-<pid>-<version>/  a download under way
//! ```
//!
//! A download goes into a partial folder, renamed to its version whole
//! (`commit`): a version folder is complete or absent, and the one in use
//! keeps running while an update comes. A server runs from its version's
//! own path, never through `current`, so `current` moving under it
//! changes nothing for it. Versions no one uses are deleted (`prune`),
//! at most two kept but for one another running swala marks in use.
//! Everything read here (`current`, the folder's entries) is untrusted:
//! names are checked (`validName`), links never followed.

const std = @import("std");
const Io = std.Io;
const download = @import("download.zig");
const log = std.log.scoped(.servers);

/// A version folder's name, at most.
pub const max_name = 64;
/// Entries looked at in one home, at most.
pub const max_entries = 64;
/// What decides whether process `pid` is running (tests fake it).
pub const Alive = *const fn (io: Io, pid: u32) bool;

/// Whether `s` can name a version folder: printable ASCII, at most
/// `max_name` bytes, no `/` or `\`, not starting with `.` (partials,
/// marks and `..` start with one).
pub fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > max_name or s[0] == '.') return false;
    for (s) |c| if (c <= ' ' or c >= 0x7f or c == '/' or c == '\\') return false;
    return true;
}

/// Whether a manifest's `version` can lead a folder's name: 1 to 40 of
/// `A-Z a-z 0-9 . _ + -`, not starting with `.`.
pub fn validVersion(s: []const u8) bool {
    if (s.len == 0 or s.len > 40 or s[0] == '.') return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '+' and c != '-') return false;
    return true;
}

/// The folder `dl` installs into: `<version>-<sha12>` with a pinned
/// version, else `<sha12>`: the first 12 hex digits of its SHA-256, or,
/// with packages, of the SHA-256 of all of theirs (the program's first),
/// so a package bumped alone is another version.
pub fn versionName(buf: *[max_name]u8, dl: download.Download) []const u8 {
    var sum = dl.sha256;
    if (dl.with.len > 0) {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(&dl.sha256);
        for (dl.with) |p| h.update(&p.sha256);
        h.final(&sum);
    }
    const hex = std.fmt.bytesToHex(sum[0..6], .lower);
    if (dl.version.len > 0 and validVersion(dl.version))
        return std.fmt.bufPrint(buf, "{s}-{s}", .{ dl.version, &hex }) catch unreachable;
    @memcpy(buf[0..hex.len], &hex);
    return buf[0..hex.len];
}

/// The version `current` names, when it's a regular file (not a link)
/// of one valid name and its folder is a folder (not a link).
pub fn readCurrent(io: Io, home: Io.Dir, buf: *[128]u8) ?[]const u8 {
    const st = home.statFile(io, "current", .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file or st.size > buf.len) return null;
    const got = home.readFile(io, "current", buf) catch return null;
    const name = std.mem.trimEnd(u8, got, "\n");
    if (!validName(name)) return null;
    const dir = home.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    if (dir.kind != .directory) return null;
    return name;
}

/// The program to run from `home` (a path): `current`'s version, else
/// `want`'s (where a download of it will go), else under `.none`, a
/// folder never made (a catalog's server, nothing installed).
pub fn program(buf: []u8, io: Io, home: []const u8, name: []const u8, want: ?[]const u8) error{NoSpaceLeft}![]const u8 {
    var cur_buf: [128]u8 = undefined;
    const cur: ?[]const u8 = blk: {
        var dir = Io.Dir.cwd().openDir(io, home, .{}) catch break :blk null;
        defer dir.close(io);
        break :blk readCurrent(io, dir, &cur_buf);
    };
    const version = cur orelse want orelse ".none";
    return std.fmt.bufPrint(buf, "{s}/{s}/{s}", .{ home, version, name });
}

/// `<home>/.partial-<pid>-<version>`: where `pid` downloads `version`.
pub fn partialName(buf: []u8, pid: u32, version: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, ".partial-{d}-{s}", .{ pid, version });
}

/// The partial `partial` (complete) made version `version` of `home`
/// (one there already, another swala's: the partial deleted), `current`
/// pointed at it, then the others pruned but `keep_also` (the version
/// this swala's server runs from).
pub fn commit(io: Io, home: Io.Dir, partial: []const u8, version: []const u8, keep_also: ?[]const u8, alive: Alive) !void {
    if (!validName(version)) return error.BadName;
    // Ours from the moment it's there (#606 review): another swala's
    // prune keeps it until our server marks it, or we're gone.
    var mb: [32]u8 = undefined;
    var pd = try home.openDir(io, partial, .{});
    pd.writeFile(io, .{ .sub_path = std.fmt.bufPrint(&mb, ".in-use-{d}", .{ownPid()}) catch unreachable, .data = "" }) catch {};
    pd.close(io);
    home.rename(partial, home, version, io) catch |e| switch (e) {
        error.DirNotEmpty => home.deleteTree(io, partial) catch {},
        else => return e,
    };
    var line: [max_name + 1]u8 = undefined;
    @memcpy(line[0..version.len], version);
    line[version.len] = '\n';
    // A name of its own: two swalas committing don't share it.
    var tb: [32]u8 = undefined;
    const tmp_name = std.fmt.bufPrint(&tb, ".current-{d}.new", .{ownPid()}) catch unreachable;
    try home.writeFile(io, .{ .sub_path = tmp_name, .data = line[0 .. version.len + 1] });
    try home.rename(tmp_name, home, "current", io);
    prune(io, home, &.{ version, keep_also }, alive);
}

/// Every version folder of `home` deleted but those `keep` names and
/// those a running swala marks in use (`.in-use-<pid>`; a gone one's
/// mark ignored). Partials and `current` are left alone; a link where a
/// version would be is deleted as a link.
pub fn prune(io: Io, home: Io.Dir, keep: []const ?[]const u8, alive: Alive) void {
    var n: usize = 0;
    again: while (n < max_entries) {
        var it = home.iterate();
        while (it.next(io) catch return) |e| {
            if (e.name[0] == '.' or std.mem.eql(u8, e.name, "current") or std.mem.eql(u8, e.name, ".current.new")) continue;
            const kept = for (keep) |k| {
                if (k) |name| if (std.mem.eql(u8, name, e.name)) break true;
            } else false;
            if (kept) continue;
            n += 1;
            var name_buf: [256]u8 = undefined;
            if (e.name.len > name_buf.len) continue;
            const name = name_buf[0..e.name.len];
            @memcpy(name, e.name);
            switch (e.kind) {
                .directory => {
                    if (inUse(io, home, name, alive)) continue;
                    home.deleteTree(io, name) catch |err| {
                        log.warn("server version {s} not deleted: {t}", .{ name, err });
                        continue;
                    };
                },
                else => home.deleteFile(io, name) catch continue,
            }
            continue :again; // the folder changed under the iterator
        }
        return;
    }
}

/// Whether a running swala (not a gone one) marks `version` in use.
fn inUse(io: Io, home: Io.Dir, version: []const u8, alive: Alive) bool {
    var dir = home.openDir(io, version, .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (it.next(io) catch return false) |e| : (n += 1) {
        // Too many to read: kept (a live mark may be past them).
        if (n >= max_entries * 4) return true;
        const pid = markPid(e.name) orelse continue;
        if (alive(io, pid)) return true;
    }
    return false;
}

fn markPid(name: []const u8) ?u32 {
    const prefix = ".in-use-";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    return std.fmt.parseInt(u32, name[prefix.len..], 10) catch null;
}

/// `version_dir` marked in use by `pid`, gone swalas' marks dropped
/// first (`alive` asked).
pub fn markInUseWith(io: Io, version_dir: []const u8, pid: u32, alive: Alive) void {
    if (Io.Dir.cwd().openDir(io, version_dir, .{ .iterate = true, .follow_symlinks = false })) |d| {
        var dir = d;
        defer dir.close(io);
        var n: usize = 0;
        again: while (n < max_entries * 4) {
            var it = dir.iterate();
            while (it.next(io) catch break :again) |e| {
                const p = markPid(e.name) orelse continue;
                if (p == pid or alive(io, p)) continue;
                n += 1;
                var nb: [32]u8 = undefined;
                if (e.name.len > nb.len) continue;
                @memcpy(nb[0..e.name.len], e.name);
                dir.deleteFile(io, nb[0..e.name.len]) catch continue;
                continue :again;
            }
            break;
        }
    } else |_| {}
    markInUse(io, version_dir, pid);
}

/// `version_dir` (a path) marked in use by `pid`: an empty file.
pub fn markInUse(io: Io, version_dir: []const u8, pid: u32) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/.in-use-{d}", .{ version_dir, pid }) catch return;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "" }) catch |e| log.debug("{s}: {t}", .{ p, e });
}

/// At start: `home`'s partials of gone swalas deleted, then every
/// version but `current`'s pruned (marks kept).
pub fn tidyHome(io: Io, home: Io.Dir, alive: Alive) void {
    var n: usize = 0;
    again: while (n < max_entries) {
        var it = home.iterate();
        while (it.next(io) catch return) |e| {
            const rest = if (std.mem.startsWith(u8, e.name, ".partial-")) e.name[".partial-".len..] else continue;
            const dash = std.mem.indexOfScalar(u8, rest, '-') orelse continue;
            const pid = std.fmt.parseInt(u32, rest[0..dash], 10) catch continue;
            if (alive(io, pid)) continue;
            n += 1;
            var name_buf: [256]u8 = undefined;
            if (e.name.len > name_buf.len) continue;
            const name = name_buf[0..e.name.len];
            @memcpy(name, e.name);
            home.deleteTree(io, name) catch continue;
            continue :again;
        }
        break;
    }
    var cur_buf: [128]u8 = undefined;
    const cur = readCurrent(io, home, &cur_buf);
    prune(io, home, &.{cur}, alive);
}

/// Today's layout (`<legacy>/<name>`, `<name>.pkg/`, `<name>.with/`,
/// before #603) moved into `home` as version `version`, once: nothing
/// there, or `home` has a `current` already, does nothing. A step that
/// fails leaves what's left where it was (logged); `legacy` removed once
/// empty.
pub fn migrate(io: Io, legacy: []const u8, home: []const u8, name: []const u8, version: []const u8) bool {
    return migrateKeeping(io, legacy, home, name, version, false);
}

/// `migrate`, `keep` leaving the old files where they are (a plugin's
/// own `bin/`, which its other contributions may name, #606 review).
/// Copied, then committed, then (not `keep`) deleted: cut short, the
/// old install still runs. True when it was moved in (`current` names
/// it); false when nothing was, or it couldn't be (#606 review: the old
/// one is still the one to run).
pub fn migrateKeeping(io: Io, legacy: []const u8, home: []const u8, name: []const u8, version: []const u8, keep: bool) bool {
    if (!validName(version)) return false;
    const cwd = Io.Dir.cwd();
    var old = cwd.openDir(io, legacy, .{ .follow_symlinks = false }) catch return false;
    defer old.close(io);
    defer if (!keep) cwd.deleteDir(io, legacy) catch {}; // only when empty
    var nb: [256]u8 = undefined;
    _ = old.statFile(io, name, .{ .follow_symlinks = false }) catch {
        // Nothing to move: what a cut-short download left.
        inline for (.{ ".{s}.download", ".{s}.new" }) |fmt| {
            if (std.fmt.bufPrint(&nb, fmt, .{name})) |left| old.deleteFile(io, left) catch {} else |_| {}
        }
        return false;
    };
    cwd.createDirPath(io, home) catch |e| {
        log.warn("{s}: {t}; its server stays in {s}", .{ home, e, legacy });
        return false;
    };
    var dir = cwd.openDir(io, home, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    if (dir.statFile(io, "current", .{ .follow_symlinks = false })) |_| return false else |_| {}
    var pb: [max_name + 32]u8 = undefined;
    const partial = partialName(&pb, ownPid(), version) catch return false;
    dir.deleteTree(io, partial) catch {};
    dir.createDir(io, partial, .default_dir) catch |e| {
        log.warn("{s}/{s}: {t}", .{ home, partial, e });
        return false;
    };
    // As they are: `<name>` (a link into `<name>.pkg/` stays good),
    // `<name>.pkg/`, `<name>.with/`; the program last, so a version
    // holding it holds the rest.
    const entries = .{ "{s}.with", "{s}.pkg", "{s}" };
    inline for (entries) |fmt| {
        const entry = std.fmt.bufPrint(&nb, fmt, .{name}) catch return false;
        if (old.statFile(io, entry, .{ .follow_symlinks = false })) |_| {
            var tb: [max_name + 300]u8 = undefined;
            const to = std.fmt.bufPrint(&tb, "{s}/{s}", .{ partial, entry }) catch return false;
            @import("../file_ops.zig").copyTree(io, old, entry, dir, to) catch |e| {
                dir.deleteTree(io, partial) catch {};
                log.warn("{s}/{s} not copied: {t}; its server stays there", .{ legacy, entry, e });
                return false;
            };
        } else |_| {}
    }
    // Its program there and a file (a link to something left behind,
    // `bin/real-tool`, doesn't come along, #606 review): else not moved.
    var gb: [max_name + 300]u8 = undefined;
    const got = std.fmt.bufPrint(&gb, "{s}/{s}", .{ partial, name }) catch return false;
    const ok = if (dir.statFile(io, got, .{})) |st| st.kind == .file else |_| false;
    if (!ok) {
        dir.deleteTree(io, partial) catch {};
        log.warn("{s}/{s} doesn't run once copied (a link to what isn't moved?); its server stays there", .{ legacy, name });
        return false;
    }
    commit(io, dir, partial, version, null, @import("../syntax/crash.zig").procAlive) catch |e| {
        log.warn("{s}: {t}", .{ home, e });
        return false;
    };
    if (keep) return true;
    inline for (entries) |fmt| {
        const entry = std.fmt.bufPrint(&nb, fmt, .{name}) catch return false;
        old.deleteTree(io, entry) catch {};
    }
    return true;
}

/// This process's id (0 where there's none to read).
pub fn ownPid() u32 {
    return @import("../syntax/crash.zig").ownPid();
}

/// A download a server still needs (#599): its home and program, or
/// swala's Node (`home` null).
pub const Want = struct {
    /// `<data>/swala/servers/<plugin>/<program>`; null: swala's Node.
    home: ?[]const u8,
    name: []const u8,
    dl: download.Download,
    /// The plugin it's for, for messages.
    plugin: []const u8,
};

/// What a failure is remembered by: its home and version, or Node.
pub fn wantKey(w: Want) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(w.home orelse "node");
    h.update(&w.dl.sha256);
    return h.final();
}

/// `servers`' (a plugin's, `plugin.Server`s) pinned downloads whose
/// program isn't there and that `onPath.call(name)` doesn't find, once per
/// program; a catalog's left out (its build depends on the folder's Zig).
/// The install home of `program` (`<home>/<version>/<name>`): only a
/// home under `servers/<plugin>/` (`plugin.ownHomes`), since a commit
/// prunes folders in it; null for a program anywhere else (a plugin's
/// own `bin/` kept, #606 review).
pub fn homeOf(prog: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(prog)) return null;
    const home = std.fs.path.dirname(std.fs.path.dirname(prog) orelse return null) orelse return null;
    const servers_dir = std.fs.path.dirname(std.fs.path.dirname(home) orelse return null) orelse return null;
    return if (std.mem.eql(u8, std.fs.path.basename(servers_dir), "servers")) home else null;
}

pub fn wantsOf(a: std.mem.Allocator, io: Io, plugin: []const u8, servers: anytype, onPath: anytype) error{OutOfMemory}![]Want {
    var out: std.ArrayList(Want) = .empty;
    each: for (servers) |s| {
        const d = s.download orelse continue;
        if (d.catalog != null or s.command.len == 0) continue;
        const prog = s.command[0];
        const name = std.fs.path.basename(prog);
        const home = homeOf(prog) orelse continue;
        for (out.items) |w| if (std.mem.eql(u8, w.home.?, home)) continue :each;
        // The pinned version's program, not only the one running: an
        // update's pin wants its own (#599 review).
        var vb: [max_name]u8 = undefined;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const pinned = std.fmt.bufPrint(&pb, "{s}/{s}/{s}", .{ home, versionName(&vb, d), name }) catch continue;
        if (Io.Dir.cwd().statFile(io, pinned, .{})) |st| if (st.kind == .file) continue else {} else |_| {}
        if (onPath.call(name)) continue;
        try out.append(a, .{ .home = try a.dupe(u8, home), .name = try a.dupe(u8, name), .dl = d, .plugin = plugin });
    }
    return out.items;
}

/// The partial folder `w` (a server's, `home` set) downloads into.
pub fn partialOf(buf: []u8, w: Want) error{NoSpaceLeft}![]const u8 {
    var vb: [max_name]u8 = undefined;
    var nb: [max_name + 32]u8 = undefined;
    const partial = try partialName(&nb, ownPid(), versionName(&vb, w.dl));
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ w.home orelse return error.NoSpaceLeft, partial });
}

/// `partial` (holding `w`'s program) made its version and `current`
/// moved, the version `running` named kept; the program's path in `buf`.
pub fn finish(io: Io, w: Want, partial: []const u8, running: ?[]const u8, buf: []u8) ![]const u8 {
    const home_path = w.home orelse return error.NoHome;
    var home = try Io.Dir.cwd().openDir(io, home_path, .{ .iterate = true });
    defer home.close(io);
    var vb: [max_name]u8 = undefined;
    const version = versionName(&vb, w.dl);
    try commit(io, home, std.fs.path.basename(partial), version, running, @import("../syntax/crash.zig").procAlive);
    return std.fmt.bufPrint(buf, "{s}/{s}/{s}", .{ home_path, version, w.name });
}

const testing = std.testing;

fn testDl(sum: u8, version: []const u8, with: []const download.Package) download.Download {
    return .{ .url = "https://x/y", .sha256 = @splat(sum), .size = 1, .format = .none, .version = version, .with = with };
}

test "installs (#603): a version's name from its pin and SHA-256; packages in its hash" {
    var buf: [max_name]u8 = undefined;
    try testing.expectEqualStrings("abababababab", versionName(&buf, testDl(0xab, "", &.{})));
    try testing.expectEqualStrings("6.1.0-abababababab", versionName(&buf, testDl(0xab, "6.1.0", &.{})));
    // A version that can't lead a folder's name: the hash alone.
    try testing.expectEqualStrings("abababababab", versionName(&buf, testDl(0xab, "../x", &.{})));
    const ts1 = [_]download.Package{.{ .name = "typescript", .url = "https://t", .sha256 = @splat(1), .size = 1 }};
    const ts2 = [_]download.Package{.{ .name = "typescript", .url = "https://t", .sha256 = @splat(2), .size = 1 }};
    var b1: [max_name]u8 = undefined;
    var b2: [max_name]u8 = undefined;
    const a = versionName(&b1, testDl(0xab, "6.1.0", &ts1));
    const b = versionName(&b2, testDl(0xab, "6.1.0", &ts2));
    try testing.expect(std.mem.startsWith(u8, a, "6.1.0-"));
    try testing.expect(!std.mem.eql(u8, a, b)); // TypeScript bumped alone: an update
    try testing.expect(validName(a) and validName(b));
}

test "installs (#603): current read only when it's a file naming a version folder; else the wanted one" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var want_buf: [std.fs.max_path_bytes]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{s}/v2/ra", .{home});
    // None yet: the wanted one; none wanted either: under `.none`.
    try testing.expectEqualStrings(want, try program(&buf, io, home, "ra", "v2"));
    try testing.expect(std.mem.endsWith(u8, try program(&buf, io, home, "zls", null), "/.none/zls"));
    try tmp.dir.createDirPath(io, "v1");
    try tmp.dir.writeFile(io, .{ .sub_path = "current", .data = "v1\n" });
    try testing.expect(std.mem.endsWith(u8, try program(&buf, io, home, "ra", "v2"), "/v1/ra"));
    // Hostile: each the wanted one.
    const long: [200]u8 = @splat('x');
    for ([_][]const u8{ "../x\n", ".x\n", "a/b\n", "v1\x00\n", "v9\n", &long }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "current", .data = bad });
        try testing.expectEqualStrings(want, try program(&buf, io, home, "ra", "v2"));
    }
    // A link as `current`, or as the version's folder.
    try tmp.dir.deleteFile(io, "current");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere", .data = "v1\n" });
    try tmp.dir.symLink(io, "elsewhere", "current", .{});
    try testing.expectEqualStrings(want, try program(&buf, io, home, "ra", "v2"));
    try tmp.dir.deleteFile(io, "current");
    try tmp.dir.symLink(io, "v1", "v3", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "current", .data = "v3\n" });
    try testing.expectEqualStrings(want, try program(&buf, io, home, "ra", "v2"));
}

const Fake = struct {
    var live: u32 = 0;
    fn alive(_: Io, pid: u32) bool {
        return pid == live;
    }
};

test "installs (#603): commit swaps in a version whole; prune keeps it, the one running and one another swala uses" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    Fake.live = 77;
    for ([_][]const u8{ "v1", "v2", "v3" }) |v| {
        try tmp.dir.createDirPath(io, v);
        var pb: [16]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/ra", .{v}), .data = v });
    }
    // v2: another swala (77) runs it; v3: a gone one (5) did.
    try tmp.dir.writeFile(io, .{ .sub_path = "v2/.in-use-77", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "v3/.in-use-5", .data = "" });
    try tmp.dir.createDirPath(io, ".partial-9-v4");
    try tmp.dir.writeFile(io, .{ .sub_path = ".partial-9-v4/ra", .data = "v4" });
    try commit(io, tmp.dir, ".partial-9-v4", "v4", "v1", Fake.alive);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("v4", readCurrent(io, tmp.dir, &buf).?);
    var rb: [8]u8 = undefined;
    try testing.expectEqualStrings("v4", try tmp.dir.readFile(io, "v4/ra", &rb));
    _ = try tmp.dir.statFile(io, "v1", .{}); // ours, running
    _ = try tmp.dir.statFile(io, "v2", .{}); // another's, running
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "v3", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".current.new", .{}));
    // The same version committed again (another window got it first).
    try tmp.dir.createDirPath(io, ".partial-9-v4");
    try commit(io, tmp.dir, ".partial-9-v4", "v4", null, Fake.alive);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".partial-9-v4", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "v1", .{}));
    // At the next start, 77 gone: only current's left; a gone one's partial too.
    Fake.live = 0;
    try tmp.dir.createDirPath(io, ".partial-5-v5");
    try tmp.dir.createDirPath(io, ".partial-77-v6");
    Fake.live = 77;
    tidyHome(io, tmp.dir, Fake.alive);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".partial-5-v5", .{}));
    _ = try tmp.dir.statFile(io, ".partial-77-v6", .{}); // still downloading
    _ = try tmp.dir.statFile(io, "v2", .{}); // still running there
    Fake.live = 0;
    tidyHome(io, tmp.dir, Fake.alive);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "v2", .{}));
    _ = try tmp.dir.statFile(io, "v4", .{});
    try testing.expectError(error.BadName, commit(io, tmp.dir, ".partial-9-v4", "../x", null, Fake.alive));
}

test "installs (#603): today's bin/ moved into a version once, its package and packages too; nothing to move, nothing done" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const legacy = try std.fmt.bufPrint(&lb, "{s}/bin", .{root});
    const home = try std.fmt.bufPrint(&hb, "{s}/servers/ts/tsls", .{root});
    // A whole package: bin/tsls → tsls.pkg/lib/cli.mjs, TypeScript beside.
    try tmp.dir.createDirPath(io, "bin/tsls.pkg/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/tsls.pkg/lib/cli.mjs", .data = "cli" });
    try tmp.dir.symLink(io, "tsls.pkg/lib/cli.mjs", "bin/tsls", .{});
    try tmp.dir.createDirPath(io, "bin/tsls.with/typescript/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/tsls.with/typescript/lib/tsserver.js", .data = "ts" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/ra", .data = "ra" });
    _ = migrate(io, legacy, home, "tsls", "v1");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("cli", try tmp.dir.readFile(io, "servers/ts/tsls/v1/tsls", &buf));
    try testing.expectEqualStrings("ts", try tmp.dir.readFile(io, "servers/ts/tsls/v1/tsls.with/typescript/lib/tsserver.js", &buf));
    try testing.expectEqualStrings("v1\n", try tmp.dir.readFile(io, "servers/ts/tsls/current", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bin/tsls", .{ .follow_symlinks = false }));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bin/tsls.pkg", .{}));
    // Another program in the same bin/: moved alone; bin/ gone once empty.
    var hb2: [std.fs.max_path_bytes]u8 = undefined;
    const home2 = try std.fmt.bufPrint(&hb2, "{s}/servers/ts/ra", .{root});
    _ = migrate(io, legacy, home2, "ra", "v7");
    try testing.expectEqualStrings("ra", try tmp.dir.readFile(io, "servers/ts/ra/v7/ra", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bin", .{}));
    // Again: nothing there, nothing changed.
    _ = migrate(io, legacy, home, "tsls", "v2");
    try testing.expectEqualStrings("v1\n", try tmp.dir.readFile(io, "servers/ts/tsls/current", &buf));
}

test "wantsOf (#599): a pinned server whose program isn't there is wanted, once per program; there, on PATH, a catalog's or without a download, not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try tmp.dir.realPath(io, &rb)];
    const Server = @import("../plugin.zig").Server;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = struct {
        fn f(al: std.mem.Allocator, r: []const u8, rest: []const u8) ![]const []const u8 {
            const c = try al.alloc([]const u8, 1);
            c[0] = try std.fmt.allocPrint(al, "{s}/servers/p/{s}", .{ r, rest });
            return c;
        }
    }.f;
    const dl = testDl(0xaa, "v1", &.{});
    try tmp.dir.createDirPath(io, "servers/p/have/v1-aaaaaaaaaaaa");
    try tmp.dir.writeFile(io, .{ .sub_path = "servers/p/have/v1-aaaaaaaaaaaa/have", .data = "x" });
    const servers = [_]Server{
        .{ .name = "a", .language = "a", .file_types = &.{}, .command = try at(a, root, "ls/v1-aaaaaaaaaaaa/ls"), .download = dl },
        .{ .name = "b", .language = "b", .file_types = &.{}, .command = try at(a, root, "ls/v1-aaaaaaaaaaaa/ls"), .download = dl }, // the same program
        .{ .name = "c", .language = "c", .file_types = &.{}, .command = try at(a, root, "have/v1-aaaaaaaaaaaa/have"), .download = dl },
        .{ .name = "d", .language = "d", .file_types = &.{}, .command = try at(a, root, "onpath/v1-aaaaaaaaaaaa/onpath"), .download = dl },
        .{ .name = "e", .language = "e", .file_types = &.{}, .command = try at(a, root, "cat/.none/cat"), .download = blk: {
            var d = dl;
            d.catalog = @import("catalog.zig").zigForTest(undefined);
            break :blk d;
        } },
        .{ .name = "f", .language = "f", .file_types = &.{}, .command = &.{"plain"} },
    };
    const onPath = struct {
        pub fn call(_: @This(), name: []const u8) bool {
            return std.mem.eql(u8, name, "onpath");
        }
    }{};
    const wants = try wantsOf(a, io, "p", &servers, onPath);
    try testing.expectEqual(1, wants.len);
    try testing.expectEqualStrings("ls", wants[0].name);
    try testing.expectEqualStrings("p", wants[0].plugin);
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&hb, "{s}/servers/p/ls", .{root}), wants[0].home.?);
    try testing.expect(wantKey(wants[0]) != wantKey(.{ .home = "/elsewhere", .name = "ls", .dl = dl, .plugin = "p" }));
}

test "finish (#599): a partial holding the program made its version, current naming it, the program's path given back" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try tmp.dir.realPath(io, &rb)];
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const w: Want = .{ .home = try std.fmt.bufPrint(&hb, "{s}/servers/p/ls", .{root}), .name = "ls", .dl = testDl(0xbb, "v2", &.{}), .plugin = "p" };
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const partial = try partialOf(&pb, w);
    try std.Io.Dir.cwd().createDirPath(io, partial);
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&fb, "{s}/ls", .{partial}), .data = "x" });
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const got = try finish(io, w, partial, null, &out);
    var want_buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/v2-bbbbbbbbbbbb/ls", .{w.home.?}), got);
    var cb: [32]u8 = undefined;
    try testing.expectEqualStrings("v2-bbbbbbbbbbbb\n", try tmp.dir.readFile(io, "servers/p/ls/current", &cb));
}

test "installs (#606 review): a migration copies, leaving a plugin's own bin/ as it was until done; swala's own bin/ emptied after" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    // A user plugin's bin/tool, its formatter's program too: kept.
    try tmp.dir.createDirPath(io, "plug/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "plug/bin/tool", .data = "tool" });
    _ = migrateKeeping(io, try std.fmt.bufPrint(&lb, "{s}/plug/bin", .{root}), try std.fmt.bufPrint(&hb, "{s}/servers/p/tool", .{root}), "tool", "migrated", true);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("tool", try tmp.dir.readFile(io, "plug/bin/tool", &buf));
    try testing.expectEqualStrings("tool", try tmp.dir.readFile(io, "servers/p/tool/migrated/tool", &buf));
    try testing.expectEqualStrings("migrated\n", try tmp.dir.readFile(io, "servers/p/tool/current", &buf));
}

test "installs (#606 review): a version just committed is this swala's until it runs: another's prune keeps it; a dead mark's dropped when one runs" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, ".partial-1-v9");
    try commit(io, tmp.dir, ".partial-1-v9", "v9", null, Fake.alive);
    // Another process's prune, before this one marks it: kept.
    prune(io, tmp.dir, &.{}, @import("../syntax/crash.zig").procAlive);
    _ = try tmp.dir.statFile(io, "v9", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".current.new", .{}));
    // Past max_entries gone swalas' marks: a live one after them still keeps it.
    for (0..max_entries + 4) |i| {
        var nb: [32]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&nb, "v9/.in-use-{d}", .{1000 + i}), .data = "" });
    }
    Fake.live = 77;
    try tmp.dir.writeFile(io, .{ .sub_path = "v9/.in-use-77", .data = "" });
    prune(io, tmp.dir, &.{}, Fake.alive);
    _ = try tmp.dir.statFile(io, "v9", .{});
    // A swala running it drops the gone ones' marks.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var vb: [std.fs.max_path_bytes]u8 = undefined;
    markInUseWith(io, try std.fmt.bufPrint(&vb, "{s}/v9", .{root}), 77, Fake.alive);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "v9/.in-use-1000", .{}));
    _ = try tmp.dir.statFile(io, "v9/.in-use-77", .{});
}
