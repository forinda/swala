// SPDX-License-Identifier: MIT

//! Icons (#153): the interface's by id, and files' by name.
//!
//! Interface icons are named by what they mean (`explorer`, `settings`),
//! not by their picture, so a theme can remap them later (VS Code's
//! product icon themes). File icons follow Zed's icon theme lookup: a
//! file's whole name first, then its suffix, then the default; folders
//! open or closed. All are Lucide's (ISC), tinted with the theme's
//! colors: no brand logos, nothing under CC BY-SA.
// A plugin's icon set (#103, `set`) is asked first: where it has none,
// these are drawn.
// ponytail: no per-language lookup until files carry a language id here.

const std = @import("std");
const zui = @import("zui");
const lucide = zui.icons.lucide;
const Icon = zui.icons.Icon;
const icon_set = @import("icon_set.zig");

/// The icon set config.json's `icon_set` names, while one does.
pub var set: ?*icon_set.Set = null;

/// What an interface icon means.
pub const Id = enum { explorer, search, problems, settings, source_control, close, more };

/// What a file or folder is, for its icon's color (#356): as VS Code's
/// Seti and Material icon themes tell them apart.
pub const Kind = enum {
    javascript,
    typescript,
    json,
    markdown,
    zig,
    python,
    rust,
    go,
    c,
    html,
    css,
    shell,
    git,
    node,
    prettier,
    eslint,
    docker,
    env,
    image,
    archive,
    folder_src,
    folder_test,
    folder_github,
    folder_node_modules,
    folder_docs,
};

/// The theme's own colors (`"ui": {"icons": {"<kind>": ...}}`), set by
/// the app as a theme loads; null: the default.
pub var colors: std.EnumArray(Kind, ?zui.Color) = .initFill(null);

/// Each kind's color before a theme's: the language's or the tool's
/// own (GitHub linguist's, the tools' logos), raised to read.
const defaults: std.EnumArray(Kind, zui.Color) = .init(.{
    .javascript = .hex(0xf1e05a),
    .typescript = .hex(0x3178c6),
    .json = .hex(0xcbcb41),
    .markdown = .hex(0x519aba),
    .zig = .hex(0xf7a41d),
    .python = .hex(0x3572a5),
    .rust = .hex(0xdea584),
    .go = .hex(0x00add8),
    .c = .hex(0x6e9fd5),
    .html = .hex(0xe34c26),
    .css = .hex(0x8e6bd8),
    .shell = .hex(0x89e051),
    .git = .hex(0xf14e32),
    .node = .hex(0x8bc34a),
    .prettier = .hex(0x56b3b4),
    .eslint = .hex(0x8080f2),
    .docker = .hex(0x2496ed),
    .env = .hex(0xecd53f),
    .image = .hex(0xa074c4),
    .archive = .hex(0xc08b50),
    .folder_src = .hex(0x42a5f5),
    .folder_test = .hex(0x26a69a),
    .folder_github = .hex(0x8b949e),
    .folder_node_modules = .hex(0x8bc34a),
    .folder_docs = .hex(0x0288d1),
});

/// Whole names (case aside) and what they are.
const kind_names = [_]struct { []const u8, Kind }{
    .{ "package.json", .node },        .{ "package-lock.json", .node },    .{ "pnpm-lock.yaml", .node },
    .{ "yarn.lock", .node },           .{ ".npmrc", .node },               .{ ".nvmrc", .node },
    .{ ".gitignore", .git },           .{ ".gitattributes", .git },        .{ ".gitmodules", .git },
    .{ ".prettierrc", .prettier },     .{ ".prettierignore", .prettier },  .{ "prettier.config.js", .prettier },
    .{ ".eslintrc", .eslint },         .{ ".eslintignore", .eslint },      .{ "eslint.config.js", .eslint },
    .{ "eslint.config.mjs", .eslint }, .{ "dockerfile", .docker },         .{ ".dockerignore", .docker },
    .{ "compose.yaml", .docker },      .{ "docker-compose.yml", .docker }, .{ "build.zig", .zig },
    .{ "build.zig.zon", .zig },        .{ "cargo.toml", .rust },           .{ "go.mod", .go },
};

/// Name starts (case aside): `.prettierrc.json`, `.env.local`.
const kind_prefixes = [_]struct { []const u8, Kind }{
    .{ ".prettierrc", .prettier }, .{ ".eslintrc", .eslint }, .{ ".env", .env }, .{ "dockerfile", .docker },
};

const kind_suffixes = [_]struct { []const u8, Kind }{
    .{ "js", .javascript }, .{ "mjs", .javascript }, .{ "cjs", .javascript }, .{ "jsx", .javascript },
    .{ "ts", .typescript }, .{ "mts", .typescript }, .{ "cts", .typescript }, .{ "tsx", .typescript },
    .{ "json", .json },     .{ "jsonc", .json },     .{ "md", .markdown },    .{ "markdown", .markdown },
    .{ "zig", .zig },       .{ "zon", .zig },        .{ "py", .python },      .{ "rs", .rust },
    .{ "go", .go },         .{ "c", .c },            .{ "h", .c },            .{ "cc", .c },
    .{ "cpp", .c },         .{ "hpp", .c },          .{ "html", .html },      .{ "htm", .html },
    .{ "css", .css },       .{ "scss", .css },       .{ "less", .css },       .{ "sh", .shell },
    .{ "bash", .shell },    .{ "zsh", .shell },      .{ "fish", .shell },     .{ "png", .image },
    .{ "jpg", .image },     .{ "jpeg", .image },     .{ "gif", .image },      .{ "svg", .image },
    .{ "webp", .image },    .{ "ico", .image },      .{ "zip", .archive },    .{ "gz", .archive },
    .{ "tar", .archive },   .{ "xz", .archive },     .{ "tgz", .archive },
};

const kind_folders = [_]struct { []const u8, Kind }{
    .{ "src", .folder_src },        .{ "test", .folder_test },      .{ "tests", .folder_test },
    .{ "__tests__", .folder_test }, .{ ".github", .folder_github }, .{ "node_modules", .folder_node_modules },
    .{ "docs", .folder_docs },      .{ "doc", .folder_docs },
};

/// What `name` is, for its icon's color; null: nothing known (muted).
pub fn kindOf(name: []const u8, folder: bool) ?Kind {
    if (folder) {
        for (kind_folders) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
        return null;
    }
    for (kind_names) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    for (kind_prefixes) |e| if (std.ascii.startsWithIgnoreCase(name, e[0])) return e[1];
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (dot > 0) {
        const suffix = name[dot + 1 ..];
        for (kind_suffixes) |e| if (std.ascii.eqlIgnoreCase(suffix, e[0])) return e[1];
    };
    return null;
}

/// The color of an icon of `kind` in `t`: the theme's own, else the
/// default, raised (its hue kept) to 3:1 on the side bar, 4.5:1 under
/// high contrast (WCAG 1.4.11); none known: muted.
pub fn colorOf(t: *const zui.Theme, kind: ?Kind) zui.Color {
    const k = kind orelse return t.colors.text_muted;
    const base = colors.get(k) orelse defaults.get(k);
    const min: f32 = if (t.level == .aaa) 4.5 else 3;
    return @import("theme.zig").raised(base, t.colors.surface, min);
}

/// The icon for `id`.
pub fn ui(id: Id) Icon {
    return switch (id) {
        .explorer => lucide.files,
        .search => lucide.search,
        .problems => lucide.circle_alert,
        .settings => lucide.settings,
        .source_control => lucide.git_branch,
        .close => lucide.x,
        .more => lucide.ellipsis,
    };
}

/// Whole file names, matched first (case aside).
const names = [_]struct { []const u8, Icon }{
    .{ "build.zig", lucide.file_cog },
    .{ "build.zig.zon", lucide.package },
    .{ "makefile", lucide.file_cog },
    .{ "dockerfile", lucide.file_box },
    .{ "package.json", lucide.package },
    .{ "cargo.toml", lucide.package },
    .{ "go.mod", lucide.package },
    .{ "license", lucide.scale },
    .{ "license.md", lucide.scale },
    .{ "copying", lucide.scale },
    .{ "readme.md", lucide.book_open },
    .{ "readme", lucide.book_open },
    .{ "changelog.md", lucide.scroll_text },
    .{ ".gitignore", lucide.file_minus },
    .{ ".gitattributes", lucide.file_cog },
    .{ ".editorconfig", lucide.file_cog },
};

/// Suffixes after the last dot (case aside).
const suffixes = [_]struct { []const u8, Icon }{
    .{ "zig", lucide.file_code },         .{ "c", lucide.file_code },          .{ "h", lucide.file_code },
    .{ "cc", lucide.file_code },          .{ "cpp", lucide.file_code },        .{ "hpp", lucide.file_code },
    .{ "rs", lucide.file_code },          .{ "go", lucide.file_code },         .{ "py", lucide.file_code },
    .{ "js", lucide.file_code },          .{ "mjs", lucide.file_code },        .{ "ts", lucide.file_code },
    .{ "tsx", lucide.file_code },         .{ "jsx", lucide.file_code },        .{ "java", lucide.file_code },
    .{ "kt", lucide.file_code },          .{ "swift", lucide.file_code },      .{ "rb", lucide.file_code },
    .{ "lua", lucide.file_code },         .{ "html", lucide.file_code },       .{ "css", lucide.file_code },
    .{ "scm", lucide.file_code },         .{ "json", lucide.file_braces },     .{ "jsonc", lucide.file_braces },
    .{ "zon", lucide.file_braces },       .{ "toml", lucide.file_cog },        .{ "yaml", lucide.file_cog },
    .{ "yml", lucide.file_cog },          .{ "ini", lucide.file_cog },         .{ "conf", lucide.file_cog },
    .{ "md", lucide.file_text },          .{ "txt", lucide.file_text },        .{ "rst", lucide.file_text },
    .{ "png", lucide.file_image },        .{ "jpg", lucide.file_image },       .{ "jpeg", lucide.file_image },
    .{ "gif", lucide.file_image },        .{ "svg", lucide.file_image },       .{ "webp", lucide.file_image },
    .{ "sh", lucide.file_terminal },      .{ "bash", lucide.file_terminal },   .{ "zsh", lucide.file_terminal },
    .{ "fish", lucide.file_terminal },    .{ "lock", lucide.file_lock },       .{ "zip", lucide.file_archive },
    .{ "gz", lucide.file_archive },       .{ "tar", lucide.file_archive },     .{ "xz", lucide.file_archive },
    .{ "pdf", lucide.file_text },         .{ "csv", lucide.file_spreadsheet }, .{ "diff", lucide.file_diff },
    .{ "patch", lucide.file_diff },       .{ "mp3", lucide.file_audio },       .{ "wav", lucide.file_audio },
    .{ "mp4", lucide.file_video_camera },
};

/// Folder names with icons of their own.
const folder_names = [_]struct { []const u8, Icon }{
    .{ ".git", lucide.folder_git },
    .{ ".github", lucide.folder_git },
};

/// The theme shown is light: a set's light variants are drawn (#383). Set
/// by the app each frame.
pub var light: bool = false;

/// The icon for a file or folder called `name` (its last path part).
pub fn file(name: []const u8, folder: bool, open: bool) Icon {
    return fileAt(name, "", folder, open);
}

/// `file`, with its path from the project's root ("" unknown), so a set's
/// rules over paths apply (#383).
pub fn fileAt(name: []const u8, path: []const u8, folder: bool, open: bool) Icon {
    if (set) |s| if (s.iconAt(.{ .name = name, .path = path, .folder = folder, .open = open, .light = light })) |i| return i;
    if (folder) {
        for (folder_names) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
        return if (open) lucide.folder_open else lucide.folder;
    }
    for (names) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (dot > 0) {
        const suffix = name[dot + 1 ..];
        for (suffixes) |e| if (std.ascii.eqlIgnoreCase(suffix, e[0])) return e[1];
    };
    return lucide.file;
}

fn same(a: Icon, b: Icon) bool {
    return a.shapes.ptr == b.shapes.ptr;
}

test "file icons: the whole name first, then the suffix, then the default; case aside" {
    try std.testing.expect(same(file("build.zig", false, false), lucide.file_cog)); // not .zig's
    try std.testing.expect(same(file("main.zig", false, false), lucide.file_code));
    try std.testing.expect(same(file("README.md", false, false), lucide.book_open));
    try std.testing.expect(same(file("notes.MD", false, false), lucide.file_text));
    try std.testing.expect(same(file("Makefile", false, false), lucide.file_cog));
    try std.testing.expect(same(file("noext", false, false), lucide.file));
    try std.testing.expect(same(file(".hidden", false, false), lucide.file)); // a dot first isn't a suffix
    try std.testing.expect(same(file("a.unknown", false, false), lucide.file));
}

test "a plugin's icon set first, swala's where it has none (#103)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "set.json", .data =
        \\{ "prefix": "t", "icons": { "zig": { "body": "<path d=\"M0 0h16v16H0z\" fill=\"currentColor\"/>" } } }
    });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/set.json", .{root});
    defer std.testing.allocator.free(path);
    const def: @import("plugin.zig").IconSet = .{ .name = "t", .title = "T", .set = path, .files = .{ .types = &.{.{ .key = ".zig", .icon = "zig" }} } };
    const p: @import("plugin.zig").Plugin = .{ .id = "p", .name = "P", .version = "1.0.0", .path = root, .source = .user };
    var s = try icon_set.Set.open(std.testing.allocator, std.testing.io, &p, &def);
    defer s.deinit();
    set = &s;
    defer set = null;
    try std.testing.expect(!same(file("main.zig", false, false), lucide.file_code));
    try std.testing.expect(same(file("main.zig", false, false), s.iconFor("main.zig", false).?));
    try std.testing.expect(same(file("README.md", false, false), lucide.book_open)); // none in the set
    try std.testing.expect(same(file("src", true, false), lucide.folder));
}

test "a set's rules over paths, open folders and light variants reach the explorer (#383)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "set.json", .data =
        \\{ "prefix": "t", "icons": { "a": { "body": "<path d=\"M0 0h16v16H0z\" fill=\"#f00\"/>" },
        \\  "b": { "body": "<path d=\"M0 0h8v8H0z\" fill=\"#0f0\"/>" }, "c": { "body": "<path d=\"M0 0h4v4H0z\" fill=\"#00f\"/>" } } }
    });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/set.json", .{root});
    defer std.testing.allocator.free(path);
    const def: @import("plugin.zig").IconSet = .{ .name = "t", .title = "T", .set = path, .files = .{
        .globs = &.{.{ .glob = ".github/workflows/*.yml", .icon = "a" }},
        .folders = &.{.{ .key = "src", .icon = "b" }},
        .folders_open = &.{.{ .key = "src", .icon = "c" }},
        .light = &.{.{ .key = "b", .icon = "a" }},
    } };
    const p: @import("plugin.zig").Plugin = .{ .id = "p", .name = "P", .version = "1.0.0", .path = root, .source = .user };
    var s = try icon_set.Set.open(std.testing.allocator, std.testing.io, &p, &def);
    defer s.deinit();
    set = &s;
    defer set = null;
    defer light = false;
    const a = s.iconAt(.{ .name = "x.yml", .path = ".github/workflows/x.yml" }).?;
    const b = s.iconAt(.{ .name = "src", .folder = true }).?;
    const c = s.iconAt(.{ .name = "src", .folder = true, .open = true }).?;
    try std.testing.expect(same(fileAt("ci.yml", ".github/workflows/ci.yml", false, false), a));
    try std.testing.expect(!same(file("ci.yml", false, false), a)); // no path: the rule can't apply
    try std.testing.expect(same(fileAt("src", "src", true, false), b));
    try std.testing.expect(same(fileAt("src", "src", true, true), c));
    light = true;
    try std.testing.expect(same(fileAt("src", "src", true, false), a));
}

test "folder icons: open or closed; .git its own" {
    try std.testing.expect(same(file("src", true, false), lucide.folder));
    try std.testing.expect(same(file("src", true, true), lucide.folder_open));
    try std.testing.expect(same(file(".git", true, true), lucide.folder_git));
    try std.testing.expect(same(file("main.zig", true, false), lucide.folder)); // a folder's suffix means nothing
}

test "icon kinds (#356): whole names, then suffixes, folders by name; none for the rest" {
    try std.testing.expectEqual(Kind.node, kindOf("package.json", false).?);
    try std.testing.expectEqual(Kind.node, kindOf("pnpm-lock.yaml", false).?);
    try std.testing.expectEqual(Kind.json, kindOf("tsconfig.json", false).?);
    try std.testing.expectEqual(Kind.typescript, kindOf("root.TSX", false).?);
    try std.testing.expectEqual(Kind.git, kindOf(".gitignore", false).?);
    try std.testing.expectEqual(Kind.prettier, kindOf(".prettierrc", false).?);
    try std.testing.expectEqual(Kind.eslint, kindOf("eslint.config.js", false).?);
    try std.testing.expectEqual(Kind.env, kindOf(".env.local", false).?);
    try std.testing.expectEqual(Kind.docker, kindOf("Dockerfile", false).?);
    try std.testing.expectEqual(Kind.folder_node_modules, kindOf("node_modules", true).?);
    try std.testing.expectEqual(Kind.folder_github, kindOf(".github", true).?);
    try std.testing.expectEqual(null, kindOf("notes.unknown", false));
    try std.testing.expectEqual(null, kindOf("lib", true));
}

test "icon colors (#356): a theme's own, else the default; raised to 3:1 on the side bar, 4.5:1 under high contrast; none muted" {
    var t = zui.Theme.dark;
    defer colors = .initFill(null);
    const bg = t.colors.surface;
    try std.testing.expect(zui.Theme.contrast(colorOf(&t, .typescript), bg) >= 3);
    try std.testing.expectEqual(t.colors.text_muted, colorOf(&t, null));
    // A theme's own, raised too.
    colors.set(.typescript, zui.Color.hex(0x101020)); // too dark on dark
    try std.testing.expect(zui.Theme.contrast(colorOf(&t, .typescript), bg) >= 3);
    colors.set(.typescript, zui.Color.hex(0xff00ff));
    try std.testing.expectEqual(zui.Color.hex(0xff00ff), colorOf(&t, .typescript));
    // High contrast: 4.5:1 at least.
    t = zui.Theme.light;
    t.level = .aaa;
    try std.testing.expect(zui.Theme.contrast(colorOf(&t, .json), t.colors.surface) >= 4.5);
}
