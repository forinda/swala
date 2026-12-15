// SPDX-License-Identifier: MIT

//! Icons (#153): the interface's by id, and files' by name.
//!
//! Interface icons are named by what they mean (`explorer`, `settings`),
//! not by their picture, so a theme can remap them later (VS Code's
//! product icon themes). File icons follow Zed's icon theme lookup: a
//! file's whole name first, then its suffix, then the default; folders
//! open or closed. All are Lucide's (ISC), tinted with the theme's
//! colors: no brand logos, nothing under CC BY-SA.
// ponytail: no icon theme files yet (Zed's JSON, SVGs loaded at run
// time): they come with plugins (#103); no per-language lookup until
// files carry a language id here.

const std = @import("std");
const zui = @import("zui");
const lucide = zui.icons.lucide;
const Icon = zui.icons.Icon;

/// What an interface icon means.
pub const Id = enum { explorer, search, problems, settings, source_control, close, more };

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

/// The icon for a file or folder called `name` (its last path part).
pub fn file(name: []const u8, folder: bool, open: bool) Icon {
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

test "folder icons: open or closed; .git its own" {
    try std.testing.expect(same(file("src", true, false), lucide.folder));
    try std.testing.expect(same(file("src", true, true), lucide.folder_open));
    try std.testing.expect(same(file(".git", true, true), lucide.folder_git));
    try std.testing.expect(same(file("main.zig", true, false), lucide.folder)); // a folder's suffix means nothing
}
