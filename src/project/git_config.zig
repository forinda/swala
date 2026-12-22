// SPDX-License-Identifier: MIT

//! The little of git's configuration files project search needs
//! (https://git-scm.com/docs/git-config#_configuration_file): which file
//! holds the user's global ignore rules (`core.excludesFile`,
//! https://git-scm.com/docs/gitignore).
//!
//! Files are read in git's order, a later value replacing an earlier one:
//! `$XDG_CONFIG_HOME/git/config` (else `~/.config/git/config`),
//! `~/.gitconfig`, then the repository's `config` (in `.git`, or for a
//! linked worktree in the repository it belongs to: `commonDir`). Without
//! `core.excludesFile`, the file is `$XDG_CONFIG_HOME/git/ignore` (else
//! `~/.config/git/ignore`).
//!
//! The syntax read: `[section]` headers (a `[section "sub"]` is another
//! section), `key = value` lines, `#` and `;` comments, quoted values with
//! `\"`, `\\`, `\n` and `\t` escapes (a value with a quote left open or a
//! `\\` at its end is skipped). Names are matched case aside. A
//! value starting with `~/` is under the home folder; a relative one is
//! under the searched folder (git takes it from where it runs). Lines that
//! don't read are skipped.
// ponytail: no system config (/etc/gitconfig), no `include`/`includeIf`,
// no `~user/`, no continued lines; the git reader of E21 (#20) replaces
// this.

const std = @import("std");

/// Where to look: the home folder and `$XDG_CONFIG_HOME`, absolute; null
/// is unset (no home: no global file).
pub const Places = struct {
    home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
};

/// Limit on each file read.
pub const max_file = 1 << 20;

/// The path of the user's global ignore file, in `arena`, or null when
/// there's none to read. `root`: the searched folder, holding `.git`.
pub fn excludesFile(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, places: Places) error{OutOfMemory}!?[]const u8 {
    const home = places.home orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    const xdg = if (places.xdg_config_home) |x| if (x.len > 0 and std.fs.path.isAbsolute(x)) x else null else null;
    const config_dir = xdg orelse try std.fs.path.join(arena, &.{ home, ".config" });
    var value: ?[]const u8 = null;
    const files = [_][]const u8{
        try std.fs.path.join(arena, &.{ config_dir, "git", "config" }),
        try std.fs.path.join(arena, &.{ home, ".gitconfig" }),
    };
    for (files) |path| {
        const text = read(arena, io, std.Io.Dir.cwd(), path) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (find(text, "core", "excludesfile")) |v| value = try unquote(arena, v);
    }
    if (try commonDir(arena, io, root)) |git| {
        const config = try std.fs.path.join(arena, &.{ git, "config" });
        if (read(arena, io, if (std.fs.path.isAbsolute(config)) std.Io.Dir.cwd() else root, config)) |text| {
            if (find(text, "core", "excludesfile")) |v| value = try unquote(arena, v);
        } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    }

    const v = value orelse return try std.fs.path.join(arena, &.{ config_dir, "git", "ignore" });
    if (v.len == 0) return null;
    if (std.mem.startsWith(u8, v, "~/")) return try std.fs.path.join(arena, &.{ home, v[2..] });
    return v; // absolute, or relative to the root (read from it)
}

/// The repository's own git folder (its config, `info/exclude`,
/// `info/attributes`) for the work tree `root`: `.git` when that's a
/// folder; for a linked worktree, whose `.git` is a file saying
/// `gitdir: <folder>`, that folder's `commondir` (relative to it), else
/// the folder itself (https://git-scm.com/docs/gitrepository-layout).
/// Relative to `root` unless absolute; null when there's no `.git` or it
/// doesn't read.
pub fn commonDir(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir) error{OutOfMemory}!?[]const u8 {
    const stat = root.statFile(io, ".git", .{}) catch return null;
    if (stat.kind == .directory) return ".git";
    const file = read(arena, io, root, ".git") catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const line = std.mem.trim(u8, file, " \t\r\n");
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const gitdir = std.mem.trim(u8, line[prefix.len..], " \t");
    if (gitdir.len == 0) return null;
    const dir = if (std.fs.path.isAbsolute(gitdir)) std.Io.Dir.cwd() else root;
    const commondir = try std.fs.path.join(arena, &.{ gitdir, "commondir" });
    const common = read(arena, io, dir, commondir) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else gitdir;
    const c = std.mem.trim(u8, common, " \t\r\n");
    if (c.len == 0) return gitdir;
    return if (std.fs.path.isAbsolute(c)) c else try std.fs.path.join(arena, &.{ gitdir, c });
}

fn read(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, path, arena, .limited(max_file));
}

/// The raw value of the last `key` in `[section]` of `text`, its comment
/// cut and its ends trimmed; null when it isn't there.
pub fn find(text: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    return last(text, section, key, true);
}

/// The last `key` in `[section]` of `text` as `find` gives it, but even
/// a value `find` can't read (a line continued with `\\`, an open
/// quote): when it isn't `find`'s, the setting is there but unread.
pub fn rawValue(text: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    return last(text, section, key, false);
}

/// The last readable `key` in `[section]` of `text`, unquoted, in
/// `arena`; null when it isn't there.
pub fn get(arena: std.mem.Allocator, text: []const u8, section: []const u8, key: []const u8) error{OutOfMemory}!?[]const u8 {
    const v = find(text, section, key) orelse return null;
    return try unquote(arena, v);
}

/// Every readable `key` in `[section]` of `text`, in order, unquoted
/// (multi-valued keys: `credential.helper`).
pub fn all(arena: std.mem.Allocator, text: []const u8, section: []const u8, key: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it: Values = .{ .lines = std.mem.splitScalar(u8, text, '\n'), .section = section, .key = key };
    while (it.next()) |v| if (wellFormed(v)) try out.append(arena, try unquote(arena, v));
    return out.items;
}

/// Each raw value of `key` in `[section]`, in order.
const Values = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    section: []const u8,
    key: []const u8,
    in_section: bool = false,

    fn next(it: *Values) ?[]const u8 {
        while (it.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') {
                const end = headerEnd(line) orelse {
                    it.in_section = false;
                    continue;
                };
                it.in_section = sectionIs(line[1..end], it.section);
                // `[core] key = value` on one line.
                const rest = std.mem.trim(u8, line[end + 1 ..], " \t");
                if (it.in_section and rest.len > 0) if (valueOf(rest, it.key)) |v| return v;
                continue;
            }
            if (it.in_section) if (valueOf(line, it.key)) |v| return v;
        }
        return null;
    }
};

/// Where a `[...]` header's `]` is: past a quoted subsection, its `\"`
/// and `\\` escapes read (a `]` inside the quotes is the name's).
pub fn headerEnd(line: []const u8) ?usize {
    var quoted = false;
    var i: usize = 1;
    while (i < line.len) : (i += 1) switch (line[i]) {
        '\\' => if (quoted) {
            i += 1;
        },
        '"' => quoted = !quoted,
        ']' => if (!quoted) return i,
        else => {},
    };
    return null;
}

/// Whether the header `inner` (between its brackets) is `want`, written
/// `name` or `name "sub"`: the name case aside, the subsection exactly
/// as git compares them (`want`'s subsection taken as it is, between its
/// first and last quote; the header's with its escapes read).
fn sectionIs(inner: []const u8, want: []const u8) bool {
    const w_q = std.mem.indexOfScalar(u8, want, '"');
    const w_name = std.mem.trim(u8, want[0 .. w_q orelse want.len], " \t");
    const wq = w_q orelse return headerIs(inner, w_name, null);
    const w_end = std.mem.lastIndexOfScalar(u8, want, '"').?;
    if (w_end == wq) return false;
    return headerIs(inner, w_name, want[wq + 1 .. w_end]);
}

/// Whether the header `inner` (between its brackets) names section
/// `name` (case aside) and subsection `sub` (exactly; null: none).
pub fn headerIs(inner: []const u8, name: []const u8, sub: ?[]const u8) bool {
    const h = std.mem.trim(u8, inner, " \t");
    const h_q = std.mem.indexOfScalar(u8, h, '"');
    const h_name = std.mem.trim(u8, h[0 .. h_q orelse h.len], " \t");
    if (!std.ascii.eqlIgnoreCase(h_name, name)) return false;
    if ((h_q == null) != (sub == null)) return false;
    const hq = h_q orelse return true;
    const w_sub = sub.?;
    // The header's subsection read escape by escape against `w_sub`.
    var i = hq + 1;
    var k: usize = 0;
    while (i < h.len) : (i += 1) {
        var c = h[i];
        if (c == '"') return k == w_sub.len and std.mem.trim(u8, h[i + 1 ..], " \t").len == 0;
        if (c == '\\') {
            i += 1;
            if (i == h.len) return false;
            c = h[i];
        }
        if (k == w_sub.len or w_sub[k] != c) return false;
        k += 1;
    }
    return false;
}

fn last(text: []const u8, section: []const u8, key: []const u8, readable: bool) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it: Values = .{ .lines = std.mem.splitScalar(u8, text, '\n'), .section = section, .key = key };
    while (it.next()) |v| if (!readable or wellFormed(v)) {
        found = v;
    };
    return found;
}

fn valueOf(line: []const u8, key: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    const name = std.mem.trim(u8, line[0..eq], " \t");
    if (!std.ascii.eqlIgnoreCase(name, key)) return null;
    return cutComment(std.mem.trim(u8, line[eq + 1 ..], " \t"));
}

/// Whether a value reads: its quotes closed, no `\\` left at its end.
/// One that doesn't is skipped, keeping the value before it.
fn wellFormed(v: []const u8) bool {
    var quoted = false;
    var i: usize = 0;
    while (i < v.len) : (i += 1) switch (v[i]) {
        '\\' => {
            if (i + 1 == v.len) return false;
            i += 1;
        },
        '"' => quoted = !quoted,
        else => {},
    };
    return !quoted;
}

/// The value up to a `#` or `;` outside quotes, trimmed.
/// `v` up to a `#` or `;` outside quotes and escapes (an inline comment),
/// blanks before it trimmed.
pub fn cutComment(v: []const u8) []const u8 {
    var quoted = false;
    var i: usize = 0;
    while (i < v.len) : (i += 1) switch (v[i]) {
        '\\' => i += 1,
        '"' => quoted = !quoted,
        '#', ';' => if (!quoted) return std.mem.trimEnd(u8, v[0..i], " \t"),
        else => {},
    };
    return v;
}

/// The value with its quotes taken off and escapes read.
fn unquote(arena: std.mem.Allocator, v: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < v.len) : (i += 1) switch (v[i]) {
        '"' => {},
        '\\' => {
            i += 1;
            if (i == v.len) break;
            try out.append(arena, switch (v[i]) {
                'n' => '\n',
                't' => '\t',
                else => v[i],
            });
        },
        else => try out.append(arena, v[i]),
    };
    return out.items;
}

const testing = std.testing;

test "all: every value of a key, in order, unquoted; other sections and subsections left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\[credential]
        \\    helper = store
        \\[credential "https://x.org"]
        \\    helper = other
        \\[Credential] helper = "cache --timeout 30" ; why
        \\[core]
        \\    helper = no
        \\[credential]
        \\    helper =
        \\    helper = "!f() { echo a; }; f"
    ;
    const got = try all(arena.allocator(), text, "credential", "helper");
    try testing.expectEqual(@as(usize, 4), got.len);
    try testing.expectEqualStrings("store", got[0]);
    try testing.expectEqualStrings("cache --timeout 30", got[1]);
    try testing.expectEqualStrings("", got[2]);
    try testing.expectEqualStrings("!f() { echo a; }; f", got[3]);
}

test "subsections are matched exactly, names case aside; a ] inside quotes doesn't end the header; get unquotes (#469)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\[remote "Prod"]
        \\    url = https://prod.example/a
        \\[REMOTE "prod"]
        \\    url = https://lower.example/b
        \\[branch "part]1"]
        \\    merge = "refs/heads/release"
        \\[branch "q\"x"]
        \\    remote = up
    ;
    const prod = try all(a, text, "remote \"Prod\"", "url");
    try testing.expectEqual(@as(usize, 1), prod.len);
    try testing.expectEqualStrings("https://prod.example/a", prod[0]);
    const lower = try all(a, text, "remote \"prod\"", "url");
    try testing.expectEqual(@as(usize, 1), lower.len);
    try testing.expectEqualStrings("https://lower.example/b", lower[0]);
    try testing.expectEqualStrings("refs/heads/release", (try get(a, text, "branch \"part]1\"", "merge")).?);
    try testing.expectEqualStrings("up", (try get(a, text, "branch \"q\"x\"", "remote")).?);
    try testing.expect(try get(a, text, "branch \"part\"", "merge") == null);
}

test "find: sections and keys case aside, the last one wins, comments and quotes" {
    const text =
        \\# a comment
        \\[user]
        \\    excludesFile = not this
        \\[core "sub"]
        \\    excludesFile = nor this
        \\[CORE]
        \\    editor = vi
        \\    ExcludesFile = first
        \\[core]
        \\    excludesfile = "a ;quoted\" #name" ; comment
        \\[alias]
        \\    excludesFile = no
    ;
    try testing.expectEqualStrings("\"a ;quoted\\\" #name\"", find(text, "core", "excludesfile").?);
    try testing.expectEqual(null, find(text, "core", "pager"));
    try testing.expectEqualStrings("x", find("[core] excludesfile = x", "core", "excludesfile").?);
    try testing.expectEqual(null, find("[core\nexcludesfile = x", "core", "excludesfile"));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a ;quoted\" #name", try unquote(arena.allocator(), find(text, "core", "excludesfile").?));
    try testing.expectEqualStrings("a\tb\\", try unquote(arena.allocator(), "a\\tb\\\\"));
}

test "every prefix of a config file reads without a panic" {
    const text = "[core]\n\texcludesFile = \"~/x\\\" ; y\" # z\n[core \"s\"] a = \\";
    for (0..text.len + 1) |n| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        if (find(text[0..n], "core", "excludesfile")) |v| _ = try unquote(arena.allocator(), v);
    }
}

test "no home: no global file; an empty value: none either" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, try excludesFile(arena.allocator(), testing.io, tmp.dir, .{}));
    try tmp.dir.createDirPath(testing.io, ".git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/config", .data = "[core]\nexcludesFile =\n" });
    try testing.expectEqual(null, try excludesFile(arena.allocator(), testing.io, tmp.dir, .{ .home = "/nowhere" }));
}

test "a malformed value is skipped, not taken: the one before it stays" {
    try testing.expectEqualStrings("/good", find("[core]\nexcludesFile = /good\nexcludesFile = \"\n", "core", "excludesfile").?);
    try testing.expectEqualStrings("/good", find("[core]\nexcludesFile = /good\nexcludesFile = a\\\n", "core", "excludesfile").?);
    // An intentional empty value, and a quoted one, still count.
    try testing.expectEqualStrings("", find("[core]\nexcludesFile = /good\nexcludesFile =\n", "core", "excludesfile").?);
    try testing.expectEqualStrings("\"\"", find("[core]\nexcludesFile = /good\nexcludesFile = \"\"\n", "core", "excludesfile").?);
}

test "a linked worktree reads the repository's config, through gitdir and commondir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try tmp.dir.realPathFile(io, ".", &abs_buf)];
    try tmp.dir.createDirPath(io, "main/.git/worktrees/wt");
    try tmp.dir.createDirPath(io, "wt");
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.git/worktrees/wt/commondir", .data = "../..\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.git/config", .data = "[core]\n\texcludesFile = /from/main\n" });
    const gitdir = try std.fs.path.join(testing.allocator, &.{ abs, "main", ".git", "worktrees", "wt" });
    defer testing.allocator.free(gitdir);
    var line_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = try std.fmt.bufPrint(&line_buf, "gitdir: {s}\n", .{gitdir}) });
    var wt = try tmp.dir.openDir(io, "wt", .{});
    defer wt.close(io);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const common = (try commonDir(a, io, wt)).?;
    // `commondir` as git writes it, joined as it is.
    const want = try std.fs.path.join(a, &.{ gitdir, "../.." });
    try testing.expectEqualStrings(want, common);
    try testing.expectEqualStrings("/from/main", (try excludesFile(a, io, wt, .{ .home = abs })).?);
    // An ordinary repository: `.git`.
    var main = try tmp.dir.openDir(io, "main", .{});
    defer main.close(io);
    try testing.expectEqualStrings(".git", (try commonDir(a, io, main)).?);
    // None, or a `.git` file that doesn't say `gitdir:`: null.
    try testing.expectEqual(null, try commonDir(a, io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "nonsense\n" });
    try testing.expectEqual(null, try commonDir(a, io, wt));
}
