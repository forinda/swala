// SPDX-License-Identifier: MIT

//! The few git attributes an editor acts on, read from `.gitattributes`
//! files (https://git-scm.com/docs/gitattributes):
//!
//! - `binary`, `-text`: not text. Project search skips such files, and
//!   opening one says so.
//! - `text`, `text=auto`: text.
//! - `eol=lf`, `eol=crlf`: the line ending new lines get.
//! - `linguist-generated`, `linguist-vendored` (GitHub's linguist,
//!   https://github.com/github-linguist/linguist/blob/main/docs/overrides.md):
//!   left out of project search unless asked for.
//!
//! A line is a pattern and then attributes, separated by spaces: `name`
//! sets one, `-name` unsets it, `!name` makes it unspecified again,
//! `name=value` gives a value. Other attributes are passed over. Patterns
//! match as `.gitignore` patterns do (`ignore.zig`), except that `!` in
//! front is refused and a trailing `/` matches nothing (attributes are
//! for files). For each attribute the last line that says anything about
//! it decides; files are read from the root down, so a folder's own file
//! comes after its parents', and `.git/info/attributes` comes last of
//! all. Lines that can't be read are skipped and logged.
// ponytail: no quoted patterns, no macros but `binary`, no
// core.attributesFile; add them when someone's repository needs them.

const std = @import("std");
const glob = @import("glob.zig");
const ignore = @import("ignore.zig");
const git_config = @import("git_config.zig");

const log = std.log.scoped(.swala);

/// Line endings.
pub const Eol = enum {
    lf,
    crlf,

    /// The bytes of a line break.
    pub fn text(e: Eol) []const u8 {
        return switch (e) {
            .lf => "\n",
            .crlf => "\r\n",
        };
    }
};

/// What a file's attributes say; null is unspecified.
pub const Attrs = struct {
    /// True for `text`, false for `-text` and `binary`; `text=auto` is
    /// text too.
    text: ?bool = null,
    eol: ?Eol = null,
    generated: ?bool = null,
    vendored: ?bool = null,

    /// Marked not to be text.
    pub fn binary(a: Attrs) bool {
        return a.text == false;
    }

    /// Generated or vendored: not the project's own code.
    pub fn notOwn(a: Attrs) bool {
        return a.generated == true or a.vendored == true;
    }
};

/// What one line does to one attribute: not mentioned (null), made
/// unspecified (`!name`: the inner null), or given a value.
fn Change(comptime T: type) type {
    return ??T;
}

/// One line.
pub const Rule = struct {
    base: []const u8,
    pattern: []const u8,
    anchored: bool,
    text: Change(bool) = null,
    eol: Change(Eol) = null,
    generated: Change(bool) = null,
    vendored: Change(bool) = null,
};

/// Lines, owned by an arena.
pub const Rules = struct {
    arena: std.heap.ArenaAllocator,
    rules: std.ArrayList(Rule) = .empty,

    /// No rules yet. Everything `add` keeps (the rules, their patterns
    /// and bases) goes in an arena on `gpa`, freed all at once by
    /// `deinit`.
    pub fn init(gpa: std.mem.Allocator) Rules {
        return .{ .arena = .init(gpa) };
    }

    /// Frees every rule and the text they point into; the caller's last
    /// use of the rules, and of `Rule`s taken from them.
    pub fn deinit(r: *Rules) void {
        r.arena.deinit();
    }

    /// Adds the lines of `text`, a `.gitattributes` file in the folder
    /// `base` (relative to the root, "" for it); `name` says which file
    /// in the log. Text is copied.
    pub fn add(r: *Rules, base: []const u8, name: []const u8, text: []const u8) error{OutOfMemory}!void {
        const a = r.arena.allocator();
        const b = try a.dupe(u8, base);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        while (lines.next()) |raw| {
            number += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            var pattern = words.next().?;
            const why: ?[]const u8 = if (pattern[0] == '!')
                "a negative pattern"
            else if (pattern[0] == '"')
                "a quoted pattern"
            else if (std.mem.startsWith(u8, pattern, "[attr]"))
                "a macro"
            else
                null;
            if (why) |w| {
                log.warn("{s}:{d}: {s}; skipped", .{ name, number, w });
                continue;
            }
            if (pattern[pattern.len - 1] == '/') continue; // folders have no attributes
            var rule: Rule = .{ .base = b, .pattern = undefined, .anchored = false };
            if (pattern[0] == '/') {
                rule.anchored = true;
                pattern = pattern[1..];
            }
            if (pattern.len == 0) continue;
            if (std.mem.indexOfScalar(u8, pattern, '/') != null) rule.anchored = true;
            var any = false;
            while (words.next()) |word| any = read(&rule, word, name, number) or any;
            if (!any) continue;
            rule.pattern = try a.dupe(u8, pattern);
            try r.rules.append(a, rule);
        }
    }

    /// Applies the rules matching `path` (a file, relative to the root)
    /// over `attrs`, in order.
    pub fn apply(r: *const Rules, path: []const u8, attrs: *Attrs) void {
        for (r.rules.items) |rule| {
            const rel = ignore.Rules.below(rule.base, path) orelse continue;
            const name = if (rule.anchored) rel else rel[if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| i + 1 else 0..];
            if (!glob.match(rule.pattern, name)) continue;
            if (rule.text) |c| attrs.text = c;
            if (rule.eol) |c| attrs.eol = c;
            if (rule.generated) |c| attrs.generated = c;
            if (rule.vendored) |c| attrs.vendored = c;
        }
    }
};

/// Reads one attribute word into `rule`; false when it's one we pass
/// over.
fn read(rule: *Rule, word: []const u8, name: []const u8, number: usize) bool {
    const State = enum { set, unset, unspecified, value };
    const state: State, const key: []const u8, const value: []const u8 = switch (word[0]) {
        '-' => .{ .unset, word[1..], "" },
        '!' => .{ .unspecified, word[1..], "" },
        else => if (std.mem.indexOfScalar(u8, word, '=')) |eq| .{ .value, word[0..eq], word[eq + 1 ..] } else .{ .set, word, "" },
    };
    const Bool = Change(bool);
    const flag: Bool = switch (state) {
        .set => true,
        .unset => false,
        .unspecified => @as(?bool, null),
        // linguist's `=true` and `=false`; `text=auto` is text.
        .value => if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "auto"))
            true
        else if (std.mem.eql(u8, value, "false"))
            false
        else
            null,
    };
    if (std.mem.eql(u8, key, "binary")) {
        if (state != .set) return false;
        rule.text = false;
    } else if (std.mem.eql(u8, key, "text")) {
        rule.text = flag orelse return bad(word, name, number);
    } else if (std.mem.eql(u8, key, "linguist-generated")) {
        rule.generated = flag orelse return bad(word, name, number);
    } else if (std.mem.eql(u8, key, "linguist-vendored")) {
        rule.vendored = flag orelse return bad(word, name, number);
    } else if (std.mem.eql(u8, key, "eol")) {
        rule.eol = switch (state) {
            .unspecified => @as(?Eol, null),
            .value => std.meta.stringToEnum(Eol, value) orelse return bad(word, name, number),
            else => return bad(word, name, number),
        };
    } else return false;
    return true;
}

fn bad(word: []const u8, name: []const u8, number: usize) bool {
    log.warn("{s}:{d}: \"{s}\": not a value swala knows; skipped", .{ name, number, word });
    return false;
}

const testing = std.testing;

fn attrsOf(r: *const Rules, path: []const u8) Attrs {
    var a: Attrs = .{};
    r.apply(path, &a);
    return a;
}

test "binary and text, line endings, linguist's; the last line saying something decides, per attribute" {
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("", ".gitattributes",
        \\# comment
        \\*         text=auto eol=lf
        \\*.png     binary
        \\*.bat     eol=crlf
        \\*.dat     -text
        \\*.txt     text diff=plain
        \\gen/**    linguist-generated
        \\vendor/** linguist-vendored=true
        \\vendor/keep.c linguist-vendored=false
        \\*.lock    !eol linguist-generated
    );
    try testing.expectEqual(Attrs{ .text = true, .eol = .lf }, attrsOf(&r, "src/main.zig"));
    try testing.expect(attrsOf(&r, "img/a.png").binary());
    try testing.expectEqual(Eol.lf, attrsOf(&r, "img/a.png").eol.?); // the line before said so
    try testing.expectEqual(Eol.crlf, attrsOf(&r, "x.bat").eol.?);
    try testing.expect(attrsOf(&r, "d/x.dat").binary());
    try testing.expect(!attrsOf(&r, "a.txt").binary());
    try testing.expect(attrsOf(&r, "gen/x/y.zig").notOwn());
    try testing.expect(!attrsOf(&r, "src/gen/y.zig").notOwn()); // anchored by its slash
    try testing.expect(attrsOf(&r, "vendor/lib.c").notOwn());
    try testing.expect(!attrsOf(&r, "vendor/keep.c").notOwn());
    const lock = attrsOf(&r, "zig.lock");
    try testing.expectEqual(null, lock.eol); // made unspecified again
    try testing.expect(lock.notOwn());
}

test "a folder's file applies below it and over its parent's" {
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("", ".gitattributes", "*.c eol=lf\n");
    try r.add("win", "win/.gitattributes", "*.c eol=crlf\n/top.c binary\n");
    try testing.expectEqual(Eol.lf, attrsOf(&r, "a.c").eol.?);
    try testing.expectEqual(Eol.crlf, attrsOf(&r, "win/a.c").eol.?);
    try testing.expectEqual(Eol.crlf, attrsOf(&r, "win/deep/a.c").eol.?);
    try testing.expect(attrsOf(&r, "win/top.c").binary());
    try testing.expect(!attrsOf(&r, "win/deep/top.c").binary());
    try testing.expect(!attrsOf(&r, "top.c").binary());
}

test "lines that can't be read are skipped; the rest still count" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("", ".gitattributes",
        \\!*.c text
        \\"a b.c" binary
        \\[attr]mine -text
        \\docs/ binary
        \\*.md eol=cr linguist-generated
        \\*.md text=maybe
        \\*.zig -binary
        \\/
        \\*.rs
        \\*.h binary
    );
    try testing.expectEqual(1 + 1, r.rules.items.len); // *.md's generated, *.h
    try testing.expect(attrsOf(&r, "a.md").notOwn());
    try testing.expectEqual(null, attrsOf(&r, "a.md").eol);
    try testing.expect(attrsOf(&r, "a.h").binary());
    try testing.expect(!attrsOf(&r, "a.c").binary());
}

test "every prefix and byte flip of a file reads without a panic" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    const text = "* text=auto eol=lf\n*.png binary\n/gen/** linguist-generated=true -linguist-vendored\n!x y\n";
    var buf: [text.len]u8 = undefined;
    for (0..text.len + 1) |n| {
        var r: Rules = .init(testing.allocator);
        defer r.deinit();
        try r.add("", "t", text[0..n]);
        _ = attrsOf(&r, "gen/a.png");
    }
    for (0..text.len) |i| for ([_]u8{ 0, ' ', '\n', '!', '=', '/', '*', 0xff }) |b| {
        @memcpy(&buf, text);
        buf[i] = b;
        var r: Rules = .init(testing.allocator);
        defer r.deinit();
        try r.add("", "t", &buf);
        _ = attrsOf(&r, "gen/a.png");
    };
}

/// Most folders looked through between a file and its repository's top.
pub const max_depth = 64;

/// The attributes of the file at `path` (absolute), from the
/// `.gitattributes` files in its folders up to its repository's top (the
/// nearest folder holding `.git`), and that repository's
/// `.git/info/attributes`. Outside a repository, none.
pub fn forFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!Attrs {
    if (!std.fs.path.isAbsolute(path)) return .{};
    // Paths on the stack: only a file that's there allocates.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const sep = std.fs.path.sep;
    const cwd = std.Io.Dir.cwd();
    // The repository's top: the nearest folder up with a `.git`.
    var folders: [max_depth][]const u8 = undefined;
    var n: usize = 0;
    var folder = std.fs.path.dirname(path);
    const top: []const u8 = while (folder) |f| : (folder = std.fs.path.dirname(f)) {
        if (n == max_depth) return .{};
        folders[n] = f;
        n += 1;
        const git = std.fmt.bufPrint(&buf, "{s}{c}.git", .{ std.mem.trimEnd(u8, f, "/\\"), sep }) catch return .{};
        if (cwd.statFile(io, git, .{})) |_| break f else |_| {}
    } else return .{};

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: Rules = .init(arena);
    const below_top = top.len + @intFromBool(top.len > 0 and top[top.len - 1] != sep);
    var k = n;
    while (k > 0) {
        k -= 1;
        const f = folders[k];
        const base = try slashed(arena, f[@min(f.len, below_top)..]);
        const file = std.fmt.bufPrint(&buf, "{s}{c}.gitattributes", .{ std.mem.trimEnd(u8, f, "/\\"), sep }) catch continue;
        try addFile(arena, io, &rules, base, file);
    }
    // The repository's own, through a linked worktree's `.git` file too.
    if (cwd.openDir(io, top, .{})) |top_dir| {
        var d = top_dir;
        defer d.close(io);
        if (try git_config.commonDir(arena, io, d)) |git| {
            // An ordinary repository's on the stack: no allocation.
            const file = if (std.mem.eql(u8, git, ".git"))
                std.fmt.bufPrint(&buf, "{s}{c}.git{c}info{c}attributes", .{ std.mem.trimEnd(u8, top, "/\\"), sep, sep, sep }) catch return .{}
            else if (std.fs.path.isAbsolute(git))
                try std.fs.path.join(arena, &.{ git, "info", "attributes" })
            else
                try std.fs.path.join(arena, &.{ top, git, "info", "attributes" });
            try addFile(arena, io, &rules, "", file);
        }
    } else |_| {}
    var attrs: Attrs = .{};
    rules.apply(try slashed(arena, path[below_top..]), &attrs);
    return attrs;
}

fn addFile(arena: std.mem.Allocator, io: std.Io, rules: *Rules, base: []const u8, file: []const u8) error{OutOfMemory}!void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    try rules.add(base, try arena.dupe(u8, file), text);
}

/// `p` with `/` between its parts, as patterns have them.
fn slashed(arena: std.mem.Allocator, p: []const u8) error{OutOfMemory}![]const u8 {
    if (std.fs.path.sep == '/') return p;
    const out = try arena.dupe(u8, p);
    std.mem.replaceScalar(u8, out, std.fs.path.sep, '/');
    return out;
}
