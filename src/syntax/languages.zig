// SPDX-License-Identifier: MIT

//! The languages swala has grammars for (#258), and which one a file is
//! in: by its name's extension, else by its first line (a `#!` line,
//! an Emacs `-*- mode: x -*-` or a Vim `vim: ft=x` modeline).
//!
//! Modelines: https://www.gnu.org/software/emacs/manual/html_node/emacs/Specifying-File-Variables.html
//! and https://vimhelp.org/options.txt.html#modeline

const std = @import("std");
const ts = @import("tree_sitter.zig");
const lexer = @import("lexer.zig");

/// A grammar and its queries.
pub const Language = struct {
    /// What injections and modelines call it, first; then other names.
    names: []const []const u8,
    /// File name extensions, with the dot.
    extensions: []const []const u8,
    /// Whole file names (`.bashrc`, `PKGBUILD`), as written.
    files: []const []const u8 = &.{},
    grammar: *const fn () ts.Language,
    highlights: []const u8,
    /// Empty when nothing is embedded in it.
    injections: []const u8,
    /// Its queries come from nvim-treesitter, where of several patterns
    /// capturing one node the last written wins (tree-sitter's own: the
    /// first).
    later_wins: bool = false,
    /// What colors it without a parser (`lexer.zig`).
    lexer: lexer.Rules = .{},
};

pub const json: Language = .{ .names = &.{ "json", "jsonc" }, .extensions = &.{ ".json", ".jsonc" }, .grammar = ts.Language.json, .highlights = ts.highlights_json, .injections = "", .lexer = .{
    .quotes = &.{.{ .char = '"' }},
    .numbers = true,
} };
pub const zig: Language = .{ .names = &.{"zig"}, .extensions = &.{ ".zig", ".zon" }, .grammar = ts.Language.zig, .highlights = ts.highlights_zig, .injections = ts.injections_zig, .later_wins = true, .lexer = .{
    .line_comments = &.{"//"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'', .name = "character" } },
    .line_strings = &.{"\\\\"},
    .numbers = true,
} };
pub const markdown: Language = .{ .names = &.{ "markdown", "md" }, .extensions = &.{ ".md", ".markdown" }, .grammar = ts.Language.markdown, .highlights = ts.highlights_markdown, .injections = ts.injections_markdown, .later_wins = true, .lexer = markdown_lexer };
/// Only ever embedded: Markdown's `inline` nodes.
pub const markdown_inline: Language = .{ .names = &.{"markdown_inline"}, .extensions = &.{}, .grammar = ts.Language.markdownInline, .highlights = ts.highlights_markdown_inline, .injections = ts.injections_markdown_inline, .later_wins = true, .lexer = markdown_lexer };
const markdown_lexer: lexer.Rules = .{ .quotes = &.{.{ .char = '`', .name = "markup.raw" }}, .heading = '#' };

// Web languages and Python (#209), upstream's queries. HTML's and CSS's
// never capture a node twice; JavaScript's and Python's are written
// general first, so the last written wins.
pub const html: Language = .{ .names = &.{ "html", "htm", "xhtml" }, .extensions = &.{ ".html", ".htm", ".xhtml" }, .grammar = ts.Language.html, .highlights = ts.highlights_html, .injections = ts.injections_html, .lexer = .{
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' } },
} };
pub const css: Language = .{ .names = &.{"css"}, .extensions = &.{".css"}, .grammar = ts.Language.css, .highlights = ts.highlights_css, .injections = "", .lexer = .{
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' } },
    .numbers = true,
} };
const js_lexer: lexer.Rules = .{
    .line_comments = &.{"//"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' }, .{ .char = '`' } },
    .numbers = true,
};
pub const javascript: Language = .{ .names = &.{ "javascript", "js", "jsx", "javascriptreact", "node", "mjs", "cjs" }, .extensions = &.{ ".js", ".mjs", ".cjs", ".jsx" }, .grammar = ts.Language.javascript, .highlights = ts.highlights_javascript, .injections = ts.injections_javascript, .later_wins = true, .lexer = js_lexer };
pub const typescript: Language = .{ .names = &.{ "typescript", "ts", "mts", "cts", "deno", "bun" }, .extensions = &.{ ".ts", ".mts", ".cts" }, .grammar = ts.Language.typescript, .highlights = ts.highlights_typescript, .injections = ts.injections_javascript, .later_wins = true, .lexer = js_lexer };
pub const python: Language = .{ .names = &.{ "python", "py", "python3", "python2", "pypy", "pypy3" }, .extensions = &.{ ".py", ".pyi", ".pyw" }, .grammar = ts.Language.python, .highlights = ts.highlights_python, .injections = "", .later_wins = true, .lexer = .{
    .line_comments = &.{"#"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' } },
    .numbers = true,
} };
/// sh, bash, zsh and dash scripts all read as Bash: their common part.
pub const bash: Language = .{ .names = &.{ "bash", "sh", "shell", "zsh", "dash", "ksh", "shellscript" }, .extensions = &.{ ".sh", ".bash", ".zsh", ".ksh" }, .files = &.{ ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".bash_aliases", ".profile", ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".envrc", "PKGBUILD", "APKBUILD" }, .grammar = ts.Language.bash, .highlights = ts.highlights_bash, .injections = "", .lexer = .{
    .line_comments = &.{"#"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' } },
    .numbers = true,
} };
pub const tsx: Language = .{ .names = &.{ "tsx", "typescriptreact" }, .extensions = &.{".tsx"}, .grammar = ts.Language.tsx, .highlights = ts.highlights_tsx, .injections = ts.injections_javascript, .later_wins = true, .lexer = js_lexer };

pub const all = [_]*const Language{ &json, &zig, &markdown, &markdown_inline, &html, &css, &javascript, &typescript, &tsx, &python, &bash };

/// The language called `name` (any case), if swala has it.
pub fn byName(name: []const u8) ?*const Language {
    for (all) |l| for (l.names) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return l;
    };
    return null;
}

/// The language of a file named `path` whose text starts with `first`
/// (its first line, or more).
pub fn detect(path: []const u8, first: []const u8) ?*const Language {
    const base = std.fs.path.basename(path);
    for (all) |l| for (l.files) |f| {
        if (std.mem.eql(u8, base, f)) return l;
    };
    for (all) |l| for (l.extensions) |ext| {
        if (base.len > ext.len and std.ascii.endsWithIgnoreCase(base, ext)) return l;
    };
    const line = first[0 .. std.mem.indexOfScalar(u8, first, '\n') orelse first.len];
    return fromLine(line);
}

fn fromLine(line: []const u8) ?*const Language {
    // `#!/usr/bin/env zig run` names the program: its last path part, or
    // env's first argument.
    if (std.mem.startsWith(u8, line, "#!")) {
        var words = std.mem.tokenizeAny(u8, line[2..], " \t");
        var program = std.fs.path.basename(words.next() orelse return null);
        if (std.mem.eql(u8, program, "env")) {
            while (words.next()) |w| if (w[0] != '-') {
                program = w;
                break;
            };
        }
        return byName(program);
    }
    // Emacs: -*- mode: name -*- or -*- name -*-.
    if (std.mem.indexOf(u8, line, "-*-")) |a| if (std.mem.indexOfPos(u8, line, a + 3, "-*-")) |z| {
        const inside = std.mem.trim(u8, line[a + 3 .. z], " \t");
        var fields = std.mem.splitScalar(u8, inside, ';');
        while (fields.next()) |field| {
            const f = std.mem.trim(u8, field, " \t");
            if (std.mem.indexOfScalar(u8, f, ':')) |colon| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, f[0..colon], " \t"), "mode"))
                    return byName(std.mem.trim(u8, f[colon + 1 ..], " \t"));
            } else return byName(f);
        }
    };
    // Vim: vim: set ft=name: or vim: ft=name (also filetype=).
    if (std.mem.indexOf(u8, line, "vim:")) |v| {
        var words = std.mem.tokenizeAny(u8, line[v + 4 ..], " \t:");
        while (words.next()) |w| for ([_][]const u8{ "ft=", "filetype=" }) |key| {
            if (std.mem.startsWith(u8, w, key)) return byName(w[key.len..]);
        };
    }
    return null;
}

const testing = std.testing;

test "a file's language: by extension, else its first line" {
    try testing.expectEqual(&zig, detect("src/main.zig", "").?);
    try testing.expectEqual(&zig, detect("build.zig.zon", "").?);
    try testing.expectEqual(&json, detect("/tmp/A.JSON", "").?);
    try testing.expectEqual(&markdown, detect("README.md", "").?);
    try testing.expectEqual(@as(?*const Language, null), detect("notes.txt", "hello"));
    try testing.expectEqual(@as(?*const Language, null), detect(".md", ""));
    // No extension: the first line.
    try testing.expectEqual(&zig, detect("run", "#!/usr/bin/env -S zig run\nconst x = 1;").?);
    try testing.expectEqual(&json, detect("data", "#!/opt/bin/json").?);
    try testing.expectEqual(&markdown, detect("NOTES", "<!-- -*- mode: markdown; fill-column: 80 -*- -->").?);
    try testing.expectEqual(&markdown, detect("NOTES", "-*- Markdown -*-").?);
    try testing.expectEqual(&zig, detect("x", "// vim: set ts=4 ft=zig:").?);
    try testing.expectEqual(&json, detect("x", "# vim: filetype=json").?);
    try testing.expectEqual(@as(?*const Language, null), detect("x", "# vim: ft=cobol"));
    // Only the first line counts.
    try testing.expectEqual(@as(?*const Language, null), detect("x", "plain\n-*- zig -*-"));
}

test "names, as injections and info strings write them" {
    try testing.expectEqual(&markdown, byName("md").?);
    try testing.expectEqual(&json, byName("JSON").?);
    try testing.expectEqual(&markdown_inline, byName("markdown_inline").?);
    try testing.expectEqual(&html, byName("html").?);
    try testing.expectEqual(&javascript, byName("js").?);
    try testing.expectEqual(&typescript, byName("TS").?);
    try testing.expectEqual(&tsx, byName("tsx").?);
    try testing.expectEqual(&css, byName("css").?);
    try testing.expectEqual(@as(?*const Language, null), byName("cobol"));
}

test "shell scripts (#209): by extension, name, #! line and modeline" {
    for ([_][]const u8{ "a.sh", "a.bash", ".bashrc", ".bash_profile", ".profile", "PKGBUILD", ".envrc" }) |p| try testing.expectEqual(&bash, detect(p, "").?);
    for ([_][]const u8{ "#!/bin/sh", "#!/bin/bash", "#!/usr/bin/env bash", "#!/usr/bin/env -S zsh -f", "#!/bin/dash" }) |l| try testing.expectEqual(&bash, detect("run", l).?);
    try testing.expectEqual(&bash, detect("x", "# vim: ft=sh").?);
    try testing.expectEqual(&bash, byName("shell").?);
}

test "Python files (#209): by extension, #! line and modeline" {
    for ([_][]const u8{ "a.py", "a.pyi", "a.pyw" }) |p| try testing.expectEqual(&python, detect(p, "").?);
    try testing.expectEqual(&python, detect("tool", "#!/usr/bin/env python3").?);
    try testing.expectEqual(&python, detect("tool", "#!/usr/bin/python").?);
    try testing.expectEqual(&python, detect("x", "# -*- mode: python -*-").?);
    try testing.expectEqual(&python, byName("py").?);
}

test "web files (#209): by extension, modeline and #! line" {
    for ([_][]const u8{ "index.html", "a.HTM" }) |p| try testing.expectEqual(&html, detect(p, "").?);
    try testing.expectEqual(&css, detect("site.css", "").?);
    for ([_][]const u8{ "a.js", "a.mjs", "a.cjs", "App.jsx" }) |p| try testing.expectEqual(&javascript, detect(p, "").?);
    for ([_][]const u8{ "a.ts", "a.mts", "a.cts", "a.d.ts" }) |p| try testing.expectEqual(&typescript, detect(p, "").?);
    try testing.expectEqual(&tsx, detect("App.tsx", "").?);
    try testing.expectEqual(&javascript, detect("serve", "#!/usr/bin/env node").?);
    try testing.expectEqual(&typescript, detect("task", "#!/usr/bin/env -S deno run").?);
    try testing.expectEqual(&typescript, detect("task", "#!/usr/bin/env bun").?);
    try testing.expectEqual(&html, detect("page", "<!-- vim: ft=html -->").?);
    try testing.expectEqual(&javascript, detect("x", "// -*- mode: javascript -*-").?);
}
