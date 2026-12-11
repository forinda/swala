// SPDX-License-Identifier: MIT

//! Ignore rules, as git reads them from .gitignore files
//! (https://git-scm.com/docs/gitignore), and ripgrep from .ignore files.
//!
//! Each rule comes from a file in some folder (its `base`, relative to the
//! searched root) and applies to the paths under it. A line is a glob
//! (`glob.zig`):
//!
//! - blank lines and lines starting with `#` say nothing; `\#` and `\!`
//!   start a pattern with those characters; trailing spaces are dropped
//!   unless escaped;
//! - `!` in front re-includes what an earlier rule ignored;
//! - a trailing `/` matches folders only;
//! - a `/` at the start or in the middle anchors the pattern to `base`;
//!   without one, it matches a name at any depth below `base`.
//!
//! The last rule that matches a path decides. Rules are added in the order
//! that gives git's precedence: `.git/info/exclude`, then for each folder
//! from the root down its `.gitignore`, then its `.ignore`.
// ponytail: every rule under the path's folders is checked against it (a
// file's rules skipped together when the path isn't under its folder); a
// repository with thousands of rules in one folder would want them
// indexed by their literal suffix, as git and ripgrep do.

const std = @import("std");
const glob = @import("glob.zig");

/// One rule.
pub const Rule = struct {
    /// The folder of the file it came from, relative to the root ("" for
    /// the root); no trailing `/`.
    base: []const u8,
    /// The glob, without `!`, the trailing `/` or a leading `/`.
    pattern: []const u8,
    negate: bool,
    dir_only: bool,
    /// Matched against the path below `base`, not just the name.
    anchored: bool,
    /// The pattern's shape, so the common ones skip the glob matcher.
    shape: Shape = .glob,

    /// What a pattern is, so the common ones skip the glob matcher.
    pub const Shape = enum {
        /// No wildcard or escape: matched by equality.
        literal,
        /// `*` then no wildcard or escape (`*.log`): by suffix.
        suffix,
        glob,
    };

    fn shapeOf(pattern: []const u8) Shape {
        const plain = struct {
            fn f(p: []const u8) bool {
                return std.mem.indexOfAny(u8, p, "*?[\\") == null;
            }
        }.f;
        if (plain(pattern)) return .literal;
        if (pattern.len > 1 and pattern[0] == '*' and plain(pattern[1..])) return .suffix;
        return .glob;
    }

    fn matches(rule: Rule, name: []const u8) bool {
        return switch (rule.shape) {
            .literal => std.mem.eql(u8, rule.pattern, name),
            // `*` doesn't cross a `/`.
            .suffix => std.mem.endsWith(u8, name, rule.pattern[1..]) and
                std.mem.indexOfScalar(u8, name[0 .. name.len - (rule.pattern.len - 1)], '/') == null,
            .glob => glob.match(rule.pattern, name),
        };
    }
};

/// Rules, owned by an arena.
pub const Rules = struct {
    arena: std.heap.ArenaAllocator,
    rules: std.ArrayList(Rule) = .empty,

    pub fn init(gpa: std.mem.Allocator) Rules {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(r: *Rules) void {
        r.arena.deinit();
    }

    /// Adds the rules in `text` (a .gitignore file's), from the folder
    /// `base`. Lines that aren't rules are skipped; text is copied.
    pub fn add(r: *Rules, base: []const u8, text: []const u8) error{OutOfMemory}!void {
        const a = r.arena.allocator();
        const b = try a.dupe(u8, base);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trimEnd(u8, raw, "\r");
            // Trailing spaces go, unless the last one is escaped.
            while (line.len > 0 and line[line.len - 1] == ' ' and !(line.len > 1 and line[line.len - 2] == '\\')) line = line[0 .. line.len - 1];
            if (line.len == 0 or line[0] == '#') continue;
            var rule: Rule = .{ .base = b, .pattern = line, .negate = false, .dir_only = false, .anchored = false };
            if (line[0] == '!') {
                rule.negate = true;
                line = line[1..];
            }
            if (line.len > 0 and line[line.len - 1] == '/') {
                rule.dir_only = true;
                line = line[0 .. line.len - 1];
            }
            if (line.len > 0 and line[0] == '/') {
                rule.anchored = true;
                line = line[1..];
            }
            if (line.len == 0) continue;
            if (std.mem.indexOfScalar(u8, line, '/') != null) rule.anchored = true;
            rule.pattern = try a.dupe(u8, line);
            rule.shape = Rule.shapeOf(rule.pattern);
            try r.rules.append(a, rule);
        }
    }

    /// Whether `path` (relative to the root) is ignored; `is_dir` for a
    /// folder.
    pub fn ignored(r: *const Rules, path: []const u8, is_dir: bool) bool {
        var out = false;
        // A file's rules share one base (`add` copies it once): the path
        // is put under it once per file, not once per rule.
        var base: ?[]const u8 = null;
        var under: ?[]const u8 = null;
        for (r.rules.items) |rule| {
            if (base == null or base.?.ptr != rule.base.ptr or base.?.len != rule.base.len) {
                base = rule.base;
                under = below(rule.base, path);
            }
            if (rule.dir_only and !is_dir) continue;
            const rel = under orelse continue;
            const name = if (rule.anchored) rel else rel[if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| i + 1 else 0..];
            if (rule.matches(name)) out = !rule.negate;
        }
        return out;
    }

    /// `path` relative to the folder `base`; null when not under it.
    pub fn below(base: []const u8, path: []const u8) ?[]const u8 {
        if (base.len == 0) return path;
        if (path.len <= base.len or !std.mem.startsWith(u8, path, base) or path[base.len] != '/') return null;
        return path[base.len + 1 ..];
    }
};

const testing = std.testing;

fn expectIgnored(r: *const Rules, path: []const u8, is_dir: bool, want: bool) !void {
    if (r.ignored(path, is_dir) != want) {
        std.debug.print("{s}{s}: want {s}\n", .{ path, if (is_dir) "/" else "", if (want) "ignored" else "kept" });
        return error.TestUnexpectedResult;
    }
}

test "shapes: a literal, a suffix that doesn't cross a folder, globs" {
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("", "/*.o\nMakefile\n*.tmp\nsrc/*.gen\n");
    try expectIgnored(&r, "a.o", false, true);
    try expectIgnored(&r, "sub/a.o", false, false); // anchored: `*` stays in one folder
    try expectIgnored(&r, "Makefile", false, true);
    try expectIgnored(&r, "sub/Makefile", false, true);
    try expectIgnored(&r, "Makefile.am", false, false);
    try expectIgnored(&r, "x/y.tmp", false, true);
    try expectIgnored(&r, ".tmp", false, true);
    try expectIgnored(&r, "src/a.gen", false, true);
    try expectIgnored(&r, "src/x/a.gen", false, false);
}

test "names at any depth, anchored paths, folders only, comments" {
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("",
        \\# build output
        \\zig-out/
        \\*.o
        \\/todo.txt
        \\docs/*.html
        \\
        \\\#hash
        \\trailing
        \\
    );
    try expectIgnored(&r, "zig-out", true, true);
    try expectIgnored(&r, "sub/zig-out", true, true);
    try expectIgnored(&r, "zig-out", false, false); // a file of that name: folders only
    try expectIgnored(&r, "a.o", false, true);
    try expectIgnored(&r, "src/deep/b.o", false, true);
    try expectIgnored(&r, "todo.txt", false, true);
    try expectIgnored(&r, "src/todo.txt", false, false); // anchored to the root
    try expectIgnored(&r, "docs/a.html", false, true);
    try expectIgnored(&r, "src/docs/a.html", false, false); // a slash inside anchors it
    try expectIgnored(&r, "#hash", false, true);
    try expectIgnored(&r, "trailing", false, true);
    try expectIgnored(&r, "main.zig", false, false);
}

test "negation re-includes; the last rule decides; deeper files apply below them" {
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("",
        \\*.log
        \\!keep.log
        \\\!bang
        \\
    );
    try r.add("sub",
        \\keep.log
        \\/local
        \\
    );
    try expectIgnored(&r, "a.log", false, true);
    try expectIgnored(&r, "keep.log", false, false);
    try expectIgnored(&r, "x/keep.log", false, false);
    try expectIgnored(&r, "sub/keep.log", false, true); // sub's rule comes later
    try expectIgnored(&r, "!bang", false, true);
    try expectIgnored(&r, "sub/local", false, true);
    try expectIgnored(&r, "local", false, false); // sub's rules stay in sub
    try expectIgnored(&r, "subway/local", false, false);
}

test "** in rules" {
    var r: Rules = .init(testing.allocator);
    defer r.deinit();
    try r.add("",
        \\**/cache
        \\vendor/**
        \\a/**/b.txt
        \\
    );
    try expectIgnored(&r, "cache", true, true);
    try expectIgnored(&r, "x/y/cache", false, true);
    try expectIgnored(&r, "vendor/x/y.c", false, true);
    try expectIgnored(&r, "a/b.txt", false, true);
    try expectIgnored(&r, "a/x/y/b.txt", false, true);
}
