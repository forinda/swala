// SPDX-License-Identifier: MIT

//! The languages swala has grammars for (#258), and which one a file is
//! in: by its name's extension, else by its first line (a `#!` line,
//! an Emacs `-*- mode: x -*-` or a Vim `vim: ft=x` modeline).
//!
//! Modelines: https://www.gnu.org/software/emacs/manual/html_node/emacs/Specifying-File-Variables.html
//! and https://vimhelp.org/options.txt.html#modeline
//!
//! Besides the built-in ones, plugins bring languages (#215): their
//! grammar a shared library loaded (`dlopen`) the first time it's asked
//! for, looked up after the built-ins.

const std = @import("std");
const builtin = @import("builtin");
const ts = @import("tree_sitter.zig");
const lexer = @import("lexer.zig");

/// A grammar and its queries.
pub const Language = struct {
    /// What injections and modelines call it, first; then other names.
    names: []const []const u8,
    /// File name extensions, with the dot.
    extensions: []const []const u8,
    /// Whole file names (`.bashrc`, `PKGBUILD`), as written, or a prefix
    /// and a `*` (`.env.*`).
    files: []const []const u8 = &.{},
    /// A built-in grammar.
    grammar: ?*const fn () ts.Language = null,
    /// A plugin's grammar, loaded when first asked for.
    library: ?*Library = null,
    highlights: []const u8,
    /// Empty when nothing is embedded in it.
    injections: []const u8,
    /// Its runnables query (#571): entry points captured `@run` (and
    /// `@symbol`), each pattern `(#set! tag <runner's tag>)`; empty none.
    runnables: []const u8 = "",
    /// Its queries come from nvim-treesitter, where of several patterns
    /// capturing one node the last written wins (tree-sitter's own: the
    /// first).
    later_wins: bool = false,
    /// What colors it without a parser (`lexer.zig`).
    lexer: lexer.Rules = .{},

    /// Its grammar, for a parser and queries; null when a plugin's
    /// library can't be loaded (logged once): the lexer colors it.
    pub fn tsLanguage(l: *const Language) ?ts.Language {
        if (l.grammar) |g| return g();
        return (l.library orelse return null).get(l);
    }
};

/// A plugin's grammar library (#215): `symbol` in the shared library at
/// `path`. Loaded once, on the UI thread; never unloaded (its trees and
/// queries point into it).
pub const Library = struct {
    path: []const u8,
    symbol: [:0]const u8,
    state: union(enum) { unloaded, loaded: ts.Language, failed } = .unloaded,
    /// What its probe found (#362); null: not probed.
    probed: ?probe.Verdict = null,
    why_buf: [probe.max_why]u8 = undefined,

    /// Why its probe didn't take it, in words; empty when it did.
    pub fn reason(lib: *const Library) []const u8 {
        return switch (lib.probed orelse return "") {
            .works => "",
            .refused => |why| why,
            .crashed => "it crashed its probe",
            .timed_out => "its probe didn't finish in time",
        };
    }

    const Fn = *const fn () callconv(.c) @FieldType(ts.Language, "raw");

    /// Whether this build loads grammar libraries at all: through libc's
    /// `dlopen`, or Windows' loader (#672, `dynlib.zig`). Without libc,
    /// and in a static musl build (the released binaries), std's `DynLib`
    /// is its own ELF loader, which doesn't run a library's relocations:
    /// a grammar loaded by it has null pointers, and compiling its queries
    /// crashes.
    pub const loads_grammars = switch (builtin.os.tag) {
        .windows => true,
        .linux => builtin.link_libc and !(builtin.abi.isMusl() and builtin.link_mode == .static),
        else => true,
    };

    fn get(lib: *Library, lang: *const Language) ?ts.Language {
        const name = lang.names[0];
        switch (lib.state) {
            .loaded => |l| return l,
            .failed => return null,
            .unloaded => {},
        }
        lib.state = .failed;
        // ponytail: without libc, or statically linked to musl,
        // std's loader can't run a library's relocations: a loader of
        // swala's own that runs them, or a dynamically linked release.
        if (comptime !loads_grammars) {
            log.info("{s}: no grammar plugins in this build; colored by the lexer", .{name});
            return null;
        }
        // #362: tried in a child first; only one that works comes in.
        if (prober) |p| {
            const v = probe.check(std.heap.page_allocator, p.io, p, lib.path, lib.symbol, lang.highlights, lang.injections, &lib.why_buf);
            lib.probed = v;
            if (v != .works) {
                log.warn("{s}: {s}: {s}; colored by the lexer", .{ name, lib.path, lib.reason() });
                return null;
            }
        }
        var dl = @import("dynlib.zig").Lib.open(lib.path) catch |e| {
            log.warn("{s}: {s}: {t}; colored by the lexer", .{ name, lib.path, e });
            return null;
        };
        const f = dl.lookup(Fn, lib.symbol) orelse {
            log.warn("{s}: {s}: no {s}; colored by the lexer", .{ name, lib.path, lib.symbol });
            return null;
        };
        const l: ts.Language = .{ .raw = f() };
        if (!l.compatible()) {
            log.warn("{s}: {s}: grammar ABI {d}, swala takes {d} to {d}; colored by the lexer", .{ name, lib.path, l.abi(), ts.min_abi, ts.max_abi });
            return null;
        }
        lib.state = .{ .loaded = l };
        return l;
    }
};

const log = std.log.scoped(.swala);

pub const json: Language = .{ .names = &.{ "json", "jsonc" }, .extensions = &.{ ".json", ".jsonc" }, .grammar = ts.Language.json, .highlights = ts.highlights_json, .injections = "", .lexer = .{
    .quotes = &.{.{ .char = '"' }},
    .numbers = true,
} };
/// Zig's entry point (#571): a top-level `main`, run by the zig plugin's
/// `zig-main` runner.
const runnables_zig =
    \\((function_declaration name: (identifier) @symbol) @run
    \\  (#eq? @symbol "main") (#set! tag zig-main) (#set! parent source_file))
    \\((test_declaration [(string) (identifier)] @symbol) @run
    \\  (#set! tag zig-test))
;

pub const zig: Language = .{ .names = &.{"zig"}, .extensions = &.{ ".zig", ".zon" }, .grammar = ts.Language.zig, .highlights = ts.highlights_zig, .injections = ts.injections_zig, .runnables = runnables_zig, .later_wins = true, .lexer = .{
    .line_comments = &.{"//"},
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'', .name = "character" } },
    .line_strings = &.{"\\\\"},
    .numbers = true,
} };
pub const markdown: Language = .{ .names = &.{ "markdown", "md" }, .extensions = &.{ ".md", ".markdown" }, .grammar = ts.Language.markdown, .highlights = ts.highlights_markdown, .injections = ts.injections_markdown, .later_wins = true, .lexer = markdown_lexer };
/// Only ever embedded: Markdown's `inline` nodes.
pub const markdown_inline: Language = .{ .names = &.{"markdown_inline"}, .extensions = &.{}, .grammar = ts.Language.markdownInline, .highlights = ts.highlights_markdown_inline, .injections = ts.injections_markdown_inline, .later_wins = true, .lexer = markdown_lexer };
const markdown_lexer: lexer.Rules = .{ .quotes = &.{.{ .char = '`', .name = "markup.raw" }}, .heading = '#', .block_comments = .{ "<!--", "-->" } };

/// The message git asks its editor for (#427): a commit's, a merge's,
/// a tag's, a squash's; its comment lines muted.
// ponytail: `#` only; git's `core.commentChar` isn't read.
pub const git_commit: Language = .{ .names = &.{ "git-commit", "gitcommit" }, .extensions = &.{}, .files = &.{ "COMMIT_EDITMSG", "MERGE_MSG", "TAG_EDITMSG", "SQUASH_MSG" }, .highlights = "", .injections = "", .lexer = .{ .comment_lines = '#' } };
/// An interactive rebase's todo list (#427): its commands colored.
pub const git_rebase: Language = .{ .names = &.{ "git-rebase", "gitrebase" }, .extensions = &.{}, .files = &.{"git-rebase-todo"}, .highlights = "", .injections = "", .lexer = .{ .comment_lines = '#', .commands = &.{
    "pick", "p", "reword", "r", "edit", "e", "squash", "s", "fixup", "f", "exec", "x", "break", "b", "drop", "d", "label", "l", "reset", "t", "merge", "m", "update-ref", "u",
} } };

/// XML and SVG (#500), colored by the lexer: attribute values as
/// strings. A plugin's XML grammar takes these files over (`detect`).
// ponytail: no comments (`<!-- -->` spans lines; the lexer reads one
// line at a time) and no tag names; a tree-sitter XML grammar as a
// plugin when one is wanted.
pub const xml: Language = .{ .names = &.{ "xml", "svg" }, .extensions = &.{ ".xml", ".svg" }, .highlights = "", .injections = "", .lexer = .{
    .block_comments = .{ "<!--", "-->" },
    .quotes = &.{ .{ .char = '"' }, .{ .char = '\'' } },
    .numbers = true,
} };
pub const all = [_]*const Language{ &json, &zig, &markdown, &markdown_inline, &git_commit, &git_rebase, &xml };

/// The enabled plugins' languages (#215), after the built-ins in every
/// look-up. Set once at startup, before a file is opened.
// ponytail: a global set once; plugins turned on or off take effect at
// the next start, not at a config reload.
pub var plugins: []const *const Language = &.{};
/// How plugins' grammar libraries are tried before they're loaded
/// (#362); null: loaded untried (tests, builds that can't probe). Set
/// once at startup.
pub var prober: ?probe.Prober = null;
const probe = @import("probe.zig");
/// At most this many plugin languages.
pub const max_plugins = 64;
/// Built-in and plugin languages together, at most.
pub const max = all.len + max_plugins;

/// `l`'s place among the built-in languages then the plugins', below `max`.
/// Whether `l` is one of the lists' (not a plugin language from before
/// a rescan).
pub fn listed(l: *const Language) bool {
    for (lists()) |list| for (list) |x| if (x == l) return true;
    return false;
}

pub fn indexOf(l: *const Language) usize {
    for (all, 0..) |x, i| if (x == l) return i;
    for (plugins, all.len..) |x, i| if (x == l) return i;
    unreachable; // only languages from here
}

fn lists() [2][]const *const Language {
    return .{ &all, plugins };
}

/// The language called `name` (any case), if swala has it.
pub fn byName(name: []const u8) ?*const Language {
    if (exactly(name)) |l| return l;
    // Short names fences and servers write (#631), tried when no
    // language names them itself.
    for (aliases) |al| if (std.ascii.eqlIgnoreCase(al[0], name)) for (al[1]) |to| {
        if (exactly(to)) |l| return l;
    };
    return null;
}

fn exactly(name: []const u8) ?*const Language {
    for (lists()) |list| for (list) |l| for (l.names) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return l;
    };
    return null;
}

/// A short name and the names it may stand for, tried in order.
const aliases = [_]struct { []const u8, []const []const u8 }{
    .{ "py", &.{"python"} },           .{ "py3", &.{"python"} },             .{ "python3", &.{"python"} },
    .{ "rs", &.{"rust"} },             .{ "golang", &.{"go"} },              .{ "js", &.{"javascript"} },
    .{ "mjs", &.{"javascript"} },      .{ "cjs", &.{"javascript"} },         .{ "node", &.{"javascript"} },
    .{ "jsx", &.{"javascriptreact"} }, .{ "ts", &.{"typescript"} },          .{ "tsx", &.{"typescriptreact"} },
    .{ "sh", &.{ "bash", "shell" } },  .{ "shell", &.{"bash"} },             .{ "zsh", &.{ "bash", "shell" } },
    .{ "bash", &.{"shell"} },          .{ "yml", &.{"yaml"} },               .{ "c++", &.{"cpp"} },
    .{ "cc", &.{"cpp"} },              .{ "cxx", &.{"cpp"} },                .{ "hpp", &.{"cpp"} },
    .{ "h", &.{"c"} },                 .{ "kt", &.{"kotlin"} },              .{ "kts", &.{"kotlin"} },
    .{ "rb", &.{"ruby"} },             .{ "cs", &.{ "csharp", "c_sharp" } }, .{ "c#", &.{ "csharp", "c_sharp" } },
    .{ "zon", &.{"zig"} },             .{ "json5", &.{"json"} },             .{ "jsonl", &.{"json"} },
};

/// The language of a file named `path` whose text starts with `first`
/// (its first line, or more).
pub fn detect(path: []const u8, first: []const u8) ?*const Language {
    const base = std.fs.path.basename(path);
    for (lists()) |list| for (list) |l| for (l.files) |f| {
        // `.env.*`: the prefix and something after it.
        const matched = if (std.mem.endsWith(u8, f, "*"))
            base.len > f.len - 1 and std.mem.startsWith(u8, base, f[0 .. f.len - 1])
        else
            std.mem.eql(u8, base, f);
        if (matched) return l;
    };
    // By extension: built-ins with a grammar, then plugins, then the
    // lexer-only built-ins (XML), which a plugin's grammar takes over.
    const order = [_]struct { list: []const *const Language, lexer_only: ?bool }{
        .{ .list = &all, .lexer_only = false }, .{ .list = plugins, .lexer_only = null }, .{ .list = &all, .lexer_only = true },
    };
    for (order) |o| for (o.list) |l| {
        if (o.lexer_only) |lo| if (lo != (l.grammar == null)) continue;
        for (l.extensions) |ext| if (base.len > ext.len and std.ascii.endsWithIgnoreCase(base, ext)) return l;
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
    try testing.expectEqual(@as(?*const Language, null), byName("html"));
}

test "file name patterns (#210): `.env.*` names a prefix" {
    var l: Language = .{ .names = &.{"dotenv"}, .extensions = &.{".env"}, .files = &.{ ".env", ".env.*" }, .highlights = "", .injections = "" };
    const saved = plugins;
    defer plugins = saved;
    plugins = &.{&l};
    for ([_][]const u8{ "a/.env", "a/.env.local", ".env.production", "prod.env" }) |p| try std.testing.expectEqual(&l, detect(p, "").?);
    // The prefix alone isn't a name it matches; nor is a longer word.
    try std.testing.expect(detect("a/.env.", "") != &l);
    try std.testing.expect(detect("a/.envrc", "") != &l);
}

test "plugin languages (#215): after the built-ins, by name, extension, file name and first line" {
    var lib: Library = .{ .path = "/nonexistent/grammar.so", .symbol = "tree_sitter_x" };
    const toml: Language = .{ .names = &.{ "toml", "json" }, .extensions = &.{ ".toml", ".json" }, .files = &.{"Pipfile"}, .library = &lib, .highlights = "", .injections = "" };
    const list = [_]*const Language{&toml};
    plugins = &list;
    defer plugins = &.{};
    try testing.expectEqual(&toml, byName("TOML").?);
    try testing.expectEqual(&json, byName("json").?); // a built-in wins
    try testing.expectEqual(&toml, detect("a/Cargo.toml", "").?);
    try testing.expectEqual(&json, detect("a.json", "").?);
    try testing.expectEqual(&toml, detect("x/Pipfile", "").?);
    try testing.expectEqual(@as(?*const Language, null), detect("x/Pipfile.lock", ""));
    try testing.expectEqual(&toml, detect("x", "# vim: ft=toml").?);
    try testing.expectEqual(all.len, indexOf(&toml));
    try testing.expectEqual(2, indexOf(&markdown));
}

test "a plugin's grammar in a build that can't load one (the static release): never opened, the lexer colors" {
    if (Library.loads_grammars) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    const options = @import("build_options");
    var lib: Library = .{ .path = options.test_grammar, .symbol = "tree_sitter_testgrammar" };
    const l: Language = .{ .names = &.{"testgrammar"}, .extensions = &.{}, .library = &lib, .highlights = ts.highlights_json, .injections = "" };
    try testing.expectEqual(null, l.tsLanguage());
    try testing.expect(lib.state == .failed);
}

test "a plugin's grammar (#215): loaded from its library once; one that won't load is null, once" {
    // This build loads no grammar libraries (Linux without libc, static musl).
    if (!Library.loads_grammars) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // failures are warned of
    const options = @import("build_options");
    var good: Library = .{ .path = options.test_grammar, .symbol = "tree_sitter_testgrammar" };
    const l: Language = .{ .names = &.{"testgrammar"}, .extensions = &.{}, .library = &good, .highlights = ts.highlights_json, .injections = "" };
    const got = l.tsLanguage().?;
    try testing.expectEqual(got.raw, l.tsLanguage().?.raw);
    var p = try ts.Parser.init(got);
    p.deinit();

    var missing: Library = .{ .path = "/nonexistent/grammar.so", .symbol = "tree_sitter_testgrammar" };
    try testing.expectEqual(null, (Language{ .names = &.{"m"}, .extensions = &.{}, .library = &missing, .highlights = "", .injections = "" }).tsLanguage());
    try testing.expect(missing.state == .failed);
    var no_symbol: Library = .{ .path = options.test_grammar, .symbol = "tree_sitter_nope" };
    try testing.expectEqual(null, (Language{ .names = &.{"n"}, .extensions = &.{}, .library = &no_symbol, .highlights = "", .injections = "" }).tsLanguage());
}

test "a plugin's grammar probed first (#362): one that works loads; one that faults never loads in swala, the lexer colors, its verdict kept" {
    if (!Library.loads_grammars or (builtin.os.tag != .linux and builtin.os.tag != .windows)) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    const options = @import("build_options");
    prober = .{ .io = testing.io, .argv = &.{options.probe_host}, .timeout_ms = 5000 };
    defer prober = null;
    var good: Library = .{ .path = options.test_grammar, .symbol = "tree_sitter_testgrammar" };
    const l: Language = .{ .names = &.{"testgrammar"}, .extensions = &.{}, .library = &good, .highlights = ts.highlights_json, .injections = "" };
    try testing.expect(l.tsLanguage() != null);
    try testing.expectEqual(.works, std.meta.activeTag(good.probed.?));
    // Faulting in its language function: here it would end the tests.
    var bad: Library = .{ .path = options.test_grammar_faults, .symbol = "tree_sitter_fault" };
    const b: Language = .{ .names = &.{"faulty"}, .extensions = &.{}, .library = &bad, .highlights = "", .injections = "" };
    try testing.expectEqual(null, b.tsLanguage());
    try testing.expect(bad.state == .failed);
    try testing.expect(bad.probed.? == .crashed);
    try testing.expect(bad.reason().len > 0);
}

test "XML and SVG (#500): lexer-only built in, a plugin's grammar for them winning" {
    try testing.expectEqual(&xml, detect("icons/logo.svg", "").?);
    try testing.expectEqual(&xml, detect("pom.xml", "").?);
    try testing.expectEqual(&xml, byName("svg").?);
    var lib: Library = .{ .path = "/nonexistent/grammar.so", .symbol = "tree_sitter_xml" };
    const grammar: Language = .{ .names = &.{"xml-grammar"}, .extensions = &.{".svg"}, .library = &lib, .highlights = "", .injections = "" };
    const list = [_]*const Language{&grammar};
    plugins = &list;
    defer plugins = &.{};
    try testing.expectEqual(&grammar, detect("logo.svg", "").?);
    try testing.expectEqual(&xml, detect("pom.xml", "").?);
    // A built-in with a grammar still wins over a plugin's.
    try testing.expectEqual(&json, detect("a.json", "").?);
}

test "git's files (#427): commit, merge, tag and squash messages as git-commit, a rebase's todo as git-rebase" {
    for ([_][]const u8{ "/r/.git/COMMIT_EDITMSG", ".git/MERGE_MSG", "TAG_EDITMSG", ".git/SQUASH_MSG" }) |p|
        try testing.expectEqualStrings("git-commit", detect(p, "").?.names[0]);
    try testing.expectEqualStrings("git-rebase", detect("/r/.git/rebase-merge/git-rebase-todo", "pick 1a2b").?.names[0]);
    try testing.expectEqual(@as(?*const Language, null), detect("COMMIT_EDITMSG.bak", ""));
    // Colored by their lexer: no grammar.
    try testing.expectEqual(null, byName("git-commit").?.tsLanguage());
}

test "byName (#631): a short name a fence writes tried for the language it stands for, after every language's own names" {
    try testing.expectEqual(&zig, byName("zon").?);
    try testing.expectEqual(&json, byName("JSON5").?);
    try testing.expectEqual(null, byName("py"));
    const py: Language = .{ .names = &.{"python"}, .extensions = &.{".py"}, .highlights = "", .injections = "" };
    const saved = plugins;
    defer plugins = saved;
    plugins = &.{&py};
    try testing.expectEqual(&py, byName("py").?);
    // A language naming the short form itself wins.
    const own: Language = .{ .names = &.{ "pyish", "py" }, .extensions = &.{}, .highlights = "", .injections = "" };
    plugins = &.{ &py, &own };
    try testing.expectEqual(&own, byName("py").?);
}
