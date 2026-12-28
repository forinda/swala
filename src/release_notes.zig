// SPDX-License-Identifier: MIT

//! What's New (#586): the release's notes from the CHANGELOG.md built
//! into swala (Keep a Changelog, https://keepachangelog.com/en/1.1.0/,
//! as `tools/changelog.zig` writes it), and whether this run follows an
//! update (`version.txt` in the state folder holds the last version run).
//! `sections` reads the changelog defensively: `## [X.Y.Z] - date`
//! headings, at most `max_sections`, each at most `max_section` bytes, a
//! heading that doesn't read left out with what follows it; `pick` the
//! sections after one version up to another, newest first; `markdown`
//! them as one page, each version's breaking changes first under their
//! own heading; `check` the upgrade (a first install none, older state
//! without `version.txt` an update from before this version, a dev
//! build none); `json` for agents.

const std = @import("std");
const log = std.log.scoped(.release_notes);

/// The changelog built in (#586).
pub const changelog = @embedFile("changelog");

/// The most sections read, and each one's largest.
pub const max_sections = 200;
pub const max_section = 64 * 1024;

/// A semantic version's numbers; pre-release and build parts left out.
pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// "0.10.0"; null for anything else.
    pub fn parse(text: []const u8) ?Version {
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \t\r\n"), '.');
        var n: [3]u32 = undefined;
        for (&n) |*x| x.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        if (it.next() != null) return null;
        return .{ .major = n[0], .minor = n[1], .patch = n[2] };
    }

    pub fn order(a: Version, b: Version) std.math.Order {
        if (a.major != b.major) return std.math.order(a.major, b.major);
        if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
        return std.math.order(a.patch, b.patch);
    }

    pub fn isZero(v: Version) bool {
        return v.major == 0 and v.minor == 0 and v.patch == 0;
    }
};

/// One release's notes.
pub const Section = struct {
    version: Version,
    /// As written ("0.10.0").
    name: []const u8,
    /// "2026-12-28"; empty when the heading has none.
    date: []const u8,
    /// The Markdown under its heading.
    body: []const u8,
};

/// The released sections of `text`, newest first as written; `[Unreleased]`
/// and headings that don't read left out. Slices of `text`, in `a`.
pub fn sections(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]Section {
    var out: std.ArrayList(Section) = .empty;
    var heads: std.ArrayList(usize) = .empty;
    defer heads.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        if (std.mem.startsWith(u8, text[i..end], "## ")) try heads.append(a, i);
        i = end + 1;
    }
    for (heads.items, 0..) |h, k| {
        if (out.items.len == max_sections) break;
        const line_end = std.mem.indexOfScalarPos(u8, text, h, '\n') orelse text.len;
        const next = if (k + 1 < heads.items.len) heads.items[k + 1] else text.len;
        const head = std.mem.trimEnd(u8, text[h + 3 .. line_end], " \r");
        // "[0.9.0] - 2026-12-25"
        if (head.len < 2 or head[0] != '[') continue;
        const close = std.mem.indexOfScalar(u8, head, ']') orelse continue;
        const name = head[1..close];
        const v = Version.parse(name) orelse continue;
        var date: []const u8 = "";
        if (std.mem.cutPrefix(u8, head[close + 1 ..], " - ")) |d| date = std.mem.trim(u8, d, " ");
        const body_start = @min(line_end + 1, next);
        // The file's link definitions ("[0.9.0]: https://…") end the
        // last section: Markdown here has no reference links.
        var body_end = next;
        var at = body_start;
        while (at < next) {
            const e = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse next;
            const l = text[at..@min(e, next)];
            if (l.len > 0 and l[0] == '[' and std.mem.indexOf(u8, l, "]: ") != null) {
                body_end = at;
                break;
            }
            at = e + 1;
        }
        const body = std.mem.trim(u8, text[body_start..body_end], " \r\n");
        if (body.len > max_section) continue;
        try out.append(a, .{ .version = v, .name = name, .date = date, .body = body });
    }
    return out.items;
}

/// The sections after `after` (none: only `upto`'s) up to and with
/// `upto`, newest first.
pub fn pick(a: std.mem.Allocator, all: []const Section, after: ?Version, upto: Version) error{OutOfMemory}![]const Section {
    var out: std.ArrayList(Section) = .empty;
    for (all) |s| {
        if (s.version.order(upto) == .gt) continue;
        if (after) |lo| {
            if (s.version.order(lo) != .gt) continue;
        } else if (s.version.order(upto) != .eq) continue;
        try out.append(a, s);
    }
    std.mem.sort(Section, out.items, {}, struct {
        fn gt(_: void, x: Section, y: Section) bool {
            return x.version.order(y.version) == .gt;
        }
    }.gt);
    return out.items;
}

/// Whether `version` has its own section in `all`.
pub fn has(all: []const Section, version: Version) bool {
    for (all) |s| if (s.version.order(version) == .eq) return true;
    return false;
}

/// `picked` as one Markdown page: a heading per version and its date,
/// its breaking changes first under their own heading, then the rest;
/// a link to the release on GitHub. In `a`.
pub fn markdown(a: std.mem.Allocator, picked: []const Section) error{OutOfMemory}![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const out = &w.writer;
    for (picked) |s| {
        if (s.version.order(picked[0].version) != .eq) out.writeAll("---\n\n") catch return error.OutOfMemory;
        out.print("# swala {s}{s}{s}\n\n", .{ s.name, if (s.date.len > 0) " · " else "", s.date }) catch return error.OutOfMemory;
        // Breaking items, with their continuation lines, without their
        // "Breaking:" (their heading says it); a heading left with
        // nothing under it dropped.
        var breaking: std.ArrayList(u8) = .empty;
        var rest: std.ArrayList(u8) = .empty;
        var heading: []const u8 = "";
        var in_breaking = false;
        var lines = std.mem.splitScalar(u8, s.body, '\n');
        while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, "#")) {
                in_breaking = false;
                heading = l;
                continue;
            }
            if (std.mem.startsWith(u8, l, "- ")) in_breaking = std.mem.startsWith(u8, l, "- **Breaking:**");
            if (in_breaking) {
                try breaking.appendSlice(a, if (std.mem.cutPrefix(u8, l, "- **Breaking:**")) |t| try std.mem.concat(a, u8, &.{ "-", t }) else l);
                try breaking.append(a, '\n');
                continue;
            }
            if (heading.len > 0 and std.mem.trim(u8, l, " \r").len > 0) {
                try rest.appendSlice(a, "\n");
                try rest.appendSlice(a, heading);
                try rest.appendSlice(a, "\n\n");
                heading = "";
            }
            try rest.appendSlice(a, l);
            try rest.append(a, '\n');
        }
        if (breaking.items.len > 0) out.print("### Breaking changes\n\n{s}\n", .{breaking.items}) catch return error.OutOfMemory;
        out.print("{s}\n\n[swala {s} release notes](https://github.com/forinda/swala/releases/tag/v{s})\n\n", .{ std.mem.trim(u8, rest.items, "\n"), s.name, s.name }) catch return error.OutOfMemory;
    }
    return w.written();
}

/// The file in the state folder holding the last version run.
pub const file_name = "version.txt";

/// What the state folder says about this run of `current`: the version
/// to show notes after (`.since`; null: only `current`'s), or nothing
/// to show. Writes `current` into `version.txt` whenever it shows some
/// or it's a first run.
pub const Upgrade = union(enum) {
    none,
    since: ?Version,
};

/// The upgrade check of `current` in the state folder `dir`: a newer
/// version than `version.txt`'s, or older state (`recent.txt`,
/// `sessions/`) without one, is an update; a first install, the same
/// version, a dev build (`0.0.0`) or one without a section in `all` is
/// none. `version.txt` written for the next run but for a dev build.
pub fn check(io: std.Io, dir: std.Io.Dir, current_text: []const u8, all: []const Section) Upgrade {
    const out = look(io, dir, current_text, all);
    remember(io, dir, current_text);
    return out;
}

/// `check` without writing: before this run writes any state (#586
/// review: a first run's own `recent.txt` isn't an older version's).
pub fn look(io: std.Io, dir: std.Io.Dir, current_text: []const u8, all: []const Section) Upgrade {
    const current = Version.parse(current_text) orelse return .none;
    if (current.isZero()) return .none;
    const last = lastRun(io, dir);
    var out: Upgrade = .none;
    if (last) |l| {
        if (current.order(l) == .gt) out = .{ .since = l };
    } else if (exists(io, dir, "recent.txt") or exists(io, dir, "sessions")) out = .{ .since = null };
    if (out != .none and !has(all, current)) return .none;
    return out;
}

/// `current` written into `version.txt` (through a file of its own,
/// renamed: another swala starting may read it meanwhile), unless it's
/// a dev build or older than what's there. A failure logged.
pub fn remember(io: std.Io, dir: std.Io.Dir, current_text: []const u8) void {
    const current = Version.parse(current_text) orelse return;
    if (current.isZero()) return;
    if (current.order(lastRun(io, dir) orelse current) == .lt) return;
    var file = dir.createFileAtomic(io, file_name, .{ .replace = true }) catch |e| return log.warn("{s}: {t}; What's New may show again", .{ file_name, e });
    defer file.deinit(io);
    file.file.writeStreamingAll(io, current_text) catch |e| return log.warn("{s}: {t}; What's New may show again", .{ file_name, e });
    file.replace(io) catch |e| return log.warn("{s}: {t}; What's New may show again", .{ file_name, e });
}

fn lastRun(io: std.Io, dir: std.Io.Dir) ?Version {
    var buf: [64]u8 = undefined;
    return if (dir.readFile(io, file_name, &buf)) |t| Version.parse(t) else |_| null;
}

fn exists(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{}) catch return false;
    return true;
}

/// `picked` for agents: each version, date and its items (each bullet,
/// its lines joined).
pub fn json(a: std.mem.Allocator, picked: []const Section) error{OutOfMemory}![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &w.writer };
    js.beginArray() catch return error.OutOfMemory;
    for (picked) |s| {
        var items: std.ArrayList([]const u8) = .empty;
        var cur: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, s.body, '\n');
        while (lines.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \r");
            if (std.mem.cutPrefix(u8, l, "- ")) |item| {
                if (cur.items.len > 0) try items.append(a, cur.items);
                cur = .empty;
                try cur.appendSlice(a, item);
            } else if (l.len > 0 and l[0] != '#' and cur.items.len > 0) {
                try cur.append(a, ' ');
                try cur.appendSlice(a, l);
            } else if (l.len == 0 or l[0] == '#') {
                if (cur.items.len > 0) try items.append(a, cur.items);
                cur = .empty;
            }
        }
        if (cur.items.len > 0) try items.append(a, cur.items);
        js.write(.{ .version = s.name, .date = s.date, .items = items.items }) catch return error.OutOfMemory;
    }
    js.endArray() catch return error.OutOfMemory;
    return w.written();
}

const testing = std.testing;

const sample =
    \\# Changelog
    \\
    \\Intro.
    \\
    \\## [Unreleased]
    \\
    \\## [0.10.0] - 2026-12-28
    \\
    \\### Added
    \\
    \\- **settings:** Keyboard Shortcuts ([#589](https://github.com/forinda/swala/pull/589))
    \\- **Breaking:** a key moved; bind it
    \\  in keymap.json
    \\
    \\### Fixed
    \\
    \\- a fix
    \\
    \\## [not a version] - x
    \\
    \\- lost
    \\
    \\## [0.9.0] - 2026-12-25
    \\
    \\- nine
    \\
    \\## [0.8.0]
    \\
    \\- eight
    \\
;

test "release notes (#586): versions compare by number, not as text" {
    try testing.expectEqual(std.math.Order.gt, Version.parse("0.10.0").?.order(Version.parse("0.9.0").?));
    try testing.expectEqual(std.math.Order.lt, Version.parse("0.9.9").?.order(Version.parse("1.0.0").?));
    try testing.expectEqual(null, Version.parse("0.10"));
    try testing.expectEqual(null, Version.parse("0.10.0.1"));
    try testing.expectEqual(null, Version.parse("x.1.2"));
}

test "release notes (#586): the changelog's sections read defensively; picked after a version, newest first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try sections(a, sample);
    try testing.expectEqual(3, all.len);
    try testing.expectEqualStrings("0.10.0", all[0].name);
    try testing.expectEqualStrings("2026-12-28", all[0].date);
    try testing.expectEqualStrings("", all[2].date);
    try testing.expect(std.mem.indexOf(u8, all[1].body, "lost") == null);
    // 0.8 to 0.10: both after 0.8.
    const two = try pick(a, all, Version.parse("0.8.0"), Version.parse("0.10.0").?);
    try testing.expectEqual(2, two.len);
    try testing.expectEqualStrings("0.10.0", two[0].name);
    try testing.expectEqualStrings("0.9.0", two[1].name);
    // None after: only the current one.
    try testing.expectEqual(1, (try pick(a, all, null, Version.parse("0.9.0").?)).len);
    // Every prefix and byte flip reads without a fault.
    for (0..sample.len) |n| _ = try sections(a, sample[0..n]);
    var flipped: [sample.len]u8 = sample.*;
    for (0..flipped.len) |k| {
        flipped[k] ^= 0x5a;
        _ = try sections(a, &flipped);
        flipped[k] ^= 0x5a;
    }
    // The real one reads.
    try testing.expect((try sections(a, changelog)).len > 5);
}

test "release notes (#586): breaking changes first under their own heading, a link to the release" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try sections(a, sample);
    const page = try markdown(a, all[0..1]);
    const brk = std.mem.indexOf(u8, page, "### Breaking changes").?;
    const added = std.mem.indexOf(u8, page, "### Added").?;
    try testing.expect(brk < added);
    try testing.expect(std.mem.indexOf(u8, page[brk..added], "in keymap.json") != null);
    try testing.expect(std.mem.indexOf(u8, page, "releases/tag/v0.10.0") != null);
    const j = try json(a, all[0..1]);
    try testing.expect(std.mem.indexOf(u8, j, "\"a key moved; bind it in keymap.json\"") != null or std.mem.indexOf(u8, j, "a key moved; bind it in keymap.json") != null);
}

test "release notes (#586): the upgrade check: newer, first install, older state, dev build, no section" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const all = try sections(arena.allocator(), sample);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    const io = testing.io;
    // First install: nothing, and remembered.
    try testing.expectEqual(Upgrade.none, check(io, d, "0.9.0", all));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0.9.0", try d.readFile(io, file_name, &buf));
    // The same again: nothing.
    try testing.expectEqual(Upgrade.none, check(io, d, "0.9.0", all));
    // Newer: since the last.
    const up = check(io, d, "0.10.0", all);
    try testing.expectEqual(Version.parse("0.9.0"), up.since);
    try testing.expectEqual(Upgrade.none, check(io, d, "0.10.0", all));
    // A dev build: nothing, version.txt kept.
    try testing.expectEqual(Upgrade.none, check(io, d, "0.0.0", all));
    try testing.expectEqualStrings("0.10.0", try d.readFile(io, file_name, &buf));
    // Older state without version.txt: an update, only this version's.
    try d.deleteFile(io, file_name);
    try d.writeFile(io, .{ .sub_path = "recent.txt", .data = "/x\n" });
    try testing.expectEqual(Upgrade{ .since = null }, check(io, d, "0.10.0", all));
    // A version past the changelog's: nothing shown.
    try testing.expectEqual(Upgrade.none, check(io, d, "0.11.0", all));
}

test "release notes (#586 review): link definitions left out, Breaking: said once, an emptied heading dropped, links named" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\## [0.2.0] - 2026-02-01
        \\
        \\### Changed
        \\
        \\- **Breaking:** `a` is `b` now
        \\
        \\### Fixed
        \\
        \\- a fix
        \\
        \\## [0.1.0] - 2026-01-01
        \\
        \\- first
        \\
        \\[Unreleased]: https://github.com/forinda/swala/compare/v0.2.0...HEAD
        \\[0.2.0]: https://github.com/forinda/swala/releases/tag/v0.2.0
        \\
    ;
    const all = try sections(a, text);
    try testing.expectEqualStrings("- first", all[1].body);
    const page = try markdown(a, all);
    try testing.expect(std.mem.indexOf(u8, page, "Breaking:") == null);
    try testing.expect(std.mem.indexOf(u8, page, "- `a` is `b` now") != null);
    try testing.expect(std.mem.indexOf(u8, page, "### Changed") == null);
    try testing.expect(std.mem.indexOf(u8, page, "### Fixed\n\n- a fix") != null);
    try testing.expect(std.mem.indexOf(u8, page, "[swala 0.1.0 release notes]") != null);
    try testing.expect(std.mem.indexOf(u8, page, "]: http") == null);
    // The changelog built in has no definition in any body either.
    for (try sections(a, changelog)) |s| try testing.expect(std.mem.indexOf(u8, s.body, "]: https://") == null);
}

test "release notes (#586 review): look writes nothing, so a first run's own recent.txt isn't older state" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const all = try sections(arena.allocator(), sample);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expectEqual(Upgrade.none, look(io, tmp.dir, "0.10.0", all));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, file_name, .{}));
    // The run then writes recent.txt and remembers its version.
    try tmp.dir.writeFile(io, .{ .sub_path = "recent.txt", .data = "/x\n" });
    remember(io, tmp.dir, "0.10.0");
    try testing.expectEqual(Upgrade.none, look(io, tmp.dir, "0.10.0", all));
    // An older one doesn't write over a newer.
    remember(io, tmp.dir, "0.9.0");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0.10.0", try tmp.dir.readFile(io, file_name, &buf));
}
