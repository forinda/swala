// SPDX-License-Identifier: MIT

//! The files a project search reads: every file under a folder, as
//! ripgrep picks them.
//!
//! - Ignore rules (`ignore.zig`) from the user's global ignore file
//!   (`core.excludesFile`, `git_config.zig`), `.git/info/exclude`, then each
//!   folder's `.gitignore` and `.ignore`, read before the folder's entries
//!   are judged; an ignored folder isn't entered.
//! - `.gitattributes` (`attributes.zig`): files marked `binary` or
//!   `-text` are left out, and so are generated and vendored ones unless
//!   `not_own` is set.
//! - Hidden files and folders (names starting with `.`) are left out
//!   unless asked for; `.git` always is.
//! - Symbolic links are not followed (a link can make a loop).
//! - `include` globs, when given, keep only the files matching one;
//!   `exclude` globs leave out files and folders (both as ignore lines:
//!   with no `/` they match a name at any depth).
//!
//! Folders that can't be read are skipped. Paths are relative to the
//! root, `/`-separated, sorted.
// ponytail: the whole list is made before any file is searched; a search
// that starts on the first files while the walk goes on shows results
// sooner on huge trees.

const std = @import("std");
const ignore = @import("ignore.zig");
const git_config = @import("git_config.zig");
const attributes = @import("attributes.zig");

pub const Options = struct {
    /// Read hidden files and folders too.
    hidden: bool = false,
    /// Apply .gitignore, .ignore, .git/info/exclude and the global ignore file.
    ignore_files: bool = true,
    /// Only files matching one of these, when any.
    include: []const []const u8 = &.{},
    /// Never these files or folders.
    exclude: []const []const u8 = &.{},
    /// Where the user's global ignore file is looked for
    /// (`git_config.zig`); with no home, there's none.
    global: git_config.Places = .{},
    /// Keep files `.gitattributes` marks generated or vendored.
    not_own: bool = false,
    /// The files as git sees them (git status's untracked files):
    /// hidden ones too (`hidden` needn't be set), only git's ignore
    /// files (no `.ignore`, and none that is a link), nothing left out
    /// for its attributes, symbolic links listed as files.
    git: bool = false,
    /// Empty folders listed too, each as its path and a `/` (the
    /// explorer's, #355): one that holds anything shows through it.
    folders: bool = false,
    /// Files and folders to leave out without judging them by the ignore
    /// rules (git status: what the index tracks, as git's own walk skips
    /// it; a folder there is a gitlink, a submodule, not looked into).
    known: ?Known = null,

    /// A predicate on paths relative to the root: `has(ctx, path)`,
    /// called from the walk's thread while it runs, so `ctx` must stay
    /// valid and unchanged until `files` returns.
    pub const Known = struct {
        ctx: *const anyopaque,
        has: *const fn (ctx: *const anyopaque, path: []const u8) bool,
    };
};

/// The files under `root` (opened with `.iterate = true`) to search, in
/// `arena`. `stop`, raised, ends the walk early with what it has.
pub fn files(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, opts: Options, stop: ?*const std.atomic.Value(bool)) error{OutOfMemory}![]const []const u8 {
    var rules: ignore.Rules = .init(arena);
    var include: ignore.Rules = .init(arena);
    var exclude: ignore.Rules = .init(arena);
    // `.gitattributes` from the root down, then `.git/info/attributes`.
    var attrs: attributes.Rules = .init(arena);
    var info: attributes.Rules = .init(arena);
    for (opts.include) |g| try include.add("", g);
    for (opts.exclude) |g| try exclude.add("", g);
    if (opts.ignore_files) {
        // The user's global file first: every other file overrides it.
        if (try git_config.excludesFile(arena, io, root, opts.global)) |path|
            try readRules(arena, io, if (std.fs.path.isAbsolute(path)) std.Io.Dir.cwd() else root, "", path, &rules);
        // In a linked worktree, the repository's (`git_config.commonDir`).
        if (try git_config.commonDir(arena, io, root)) |git| {
            const exclude_path = try std.fs.path.join(arena, &.{ git, "info", "exclude" });
            const in = if (std.fs.path.isAbsolute(git)) std.Io.Dir.cwd() else root;
            try readRules(arena, io, in, "", exclude_path, &rules);
            try readAttributes(arena, io, in, "", try std.fs.path.join(arena, &.{ git, "info", "attributes" }), &info);
        }
    }

    var out: std.ArrayList([]const u8) = .empty;
    // Folders to read, depth first; each sorted so the list is too.
    var todo: std.ArrayList([]const u8) = .empty;
    try todo.append(arena, "");
    while (todo.pop()) |folder| {
        if (stop) |st| if (st.load(.monotonic)) break;
        var dir = if (folder.len == 0) root else root.openDir(io, folder, .{ .iterate = true }) catch continue;
        defer if (folder.len > 0) dir.close(io);
        // The folder's ignore files are read only if its listing has them:
        // most folders have none, and a failed open per folder adds up.
        var has: struct { gitignore: bool = false, ignore: bool = false, attributes: bool = false } = .{};
        var names: std.ArrayList(struct { name: []const u8, is_dir: bool }) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            // Some file systems (some FUSE and network mounts) don't
            // say what an entry is: ask.
            const kind = if (e.kind == .unknown) (dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue).kind else e.kind;
            // Git reads no ignore file that is a link (since 2.32).
            const rules_file = !opts.git or kind == .file;
            if (rules_file and std.mem.eql(u8, e.name, ".gitignore")) has.gitignore = true;
            if (rules_file and std.mem.eql(u8, e.name, ".ignore")) has.ignore = true;
            if (rules_file and std.mem.eql(u8, e.name, ".gitattributes")) has.attributes = true;
            const is_dir = switch (kind) {
                .directory => true,
                .file => false,
                .sym_link => if (opts.git) false else continue,
                else => continue, // links (they may loop), devices, sockets
            };
            // A folder, or in a linked worktree a file naming one.
            if (std.mem.eql(u8, e.name, ".git")) continue;
            if (!opts.hidden and !opts.git and e.name.len > 0 and e.name[0] == '.') continue;
            try names.append(arena, .{ .name = try arena.dupe(u8, e.name), .is_dir = is_dir });
        }
        if (opts.ignore_files) {
            if (has.gitignore) try readRules(arena, io, dir, folder, ".gitignore", &rules);
            if (has.ignore and !opts.git) try readRules(arena, io, dir, folder, ".ignore", &rules);
            if (has.attributes and !opts.git) try readAttributes(arena, io, dir, folder, ".gitattributes", &attrs);
        }
        std.mem.sort(@TypeOf(names.items[0]), names.items, {}, struct {
            fn less(_: void, a: @TypeOf(names.items[0]), b: @TypeOf(names.items[0])) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        // An empty folder, listed when asked.
        if (opts.folders and names.items.len == 0 and folder.len > 0) try out.append(arena, try std.fmt.allocPrint(arena, "{s}/", .{folder}));
        // Files of this folder now; its folders after, in order (pushed in reverse).
        var sub: std.ArrayList([]const u8) = .empty;
        for (names.items) |n| {
            const path = if (folder.len == 0) n.name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, n.name });
            // A known folder is a gitlink (a submodule): not looked into.
            if (opts.known) |k| if (k.has(k.ctx, path)) continue;
            if (rules.ignored(path, n.is_dir) or exclude.ignored(path, n.is_dir)) continue;
            if (n.is_dir) {
                try sub.append(arena, path);
            } else if (opts.include.len == 0 or include.ignored(path, false)) {
                if (opts.ignore_files and !opts.git) {
                    var at: attributes.Attrs = .{};
                    attrs.apply(path, &at);
                    info.apply(path, &at);
                    if (at.binary() or (at.notOwn() and !opts.not_own)) continue;
                }
                try out.append(arena, path);
            }
        }
        var k = sub.items.len;
        while (k > 0) {
            k -= 1;
            try todo.append(arena, sub.items[k]);
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return out.items;
}

/// Adds the rules in `dir`/`name` (a folder `base` of the root), if
/// it's there and readable.
fn readRules(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, base: []const u8, name: []const u8, rules: *ignore.Rules) error{OutOfMemory}!void {
    const text = dir.readFileAlloc(io, name, arena, .limited(1 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    try rules.add(base, text);
}

/// Adds the attributes in `dir`/`name` (a folder `base` of the root),
/// if it's there and readable.
fn readAttributes(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, base: []const u8, name: []const u8, rules: *attributes.Rules) error{OutOfMemory}!void {
    const text = dir.readFileAlloc(io, name, arena, .limited(1 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    const shown = if (base.len == 0) name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, name });
    try rules.add(base, shown, text);
}

const testing = std.testing;

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(testing.io, d);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn expectFiles(dir: std.Io.Dir, opts: Options, want: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try files(arena.allocator(), testing.io, dir, opts, null);
    errdefer for (got) |g| std.debug.print("got {s}\n", .{g});
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "ignore files at every level, hidden files, .git" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, ".gitignore", "*.o\nbuild/\n");
    try write(d, ".git/info/exclude", "secret.txt\n");
    try write(d, ".git/HEAD", "ref\n");
    try write(d, "a.zig", "");
    try write(d, "a.o", "");
    try write(d, "secret.txt", "");
    try write(d, "build/out.zig", "");
    try write(d, ".hidden.zig", "");
    try write(d, "src/.ignore", "gen.zig\n");
    try write(d, "src/gen.zig", "");
    try write(d, "src/main.zig", "");
    try write(d, "src/sub/.gitignore", "!keep.o\n");
    try write(d, "src/sub/keep.o", "");
    try write(d, "src/sub/x.o", "");
    try expectFiles(d, .{}, &.{ "a.zig", "src/main.zig", "src/sub/keep.o" });
    try expectFiles(d, .{ .hidden = true }, &.{ ".gitignore", ".hidden.zig", "a.zig", "src/.ignore", "src/main.zig", "src/sub/.gitignore", "src/sub/keep.o" });
    try expectFiles(d, .{ .ignore_files = false }, &.{ "a.o", "a.zig", "build/out.zig", "secret.txt", "src/gen.zig", "src/main.zig", "src/sub/keep.o", "src/sub/x.o" });
}

test "git's view: no .ignore files, nothing left out for attributes, links listed, known files skipped" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // links
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, ".gitignore", "*.o\n");
    try write(d, ".ignore", "rg.txt\n");
    try write(d, ".gitattributes", "*.bin binary\ngen.zig linguist-generated\n");
    try write(d, "rg.txt", "");
    try write(d, "a.o", "");
    try write(d, "data.bin", "");
    try write(d, "gen.zig", "");
    try write(d, "tracked.o", "");
    try write(d, "tracked.zig", "");
    try d.symLink(testing.io, "gen.zig", "link", .{});
    const known: Options.Known = .{ .ctx = undefined, .has = struct {
        fn has(_: *const anyopaque, path: []const u8) bool {
            return std.mem.startsWith(u8, path, "tracked");
        }
    }.has };
    try expectFiles(d, .{ .hidden = true, .git = true, .known = known }, &.{ ".gitattributes", ".gitignore", ".ignore", "data.bin", "gen.zig", "link", "rg.txt" });
    try expectFiles(d, .{ .hidden = true }, &.{ ".gitattributes", ".gitignore", ".ignore", "tracked.zig" });
}

test "git's view: a .git file left out, a linked .gitignore not read, a known folder (a gitlink) not entered" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // links
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, ".git", "gitdir: ../elsewhere\n");
    try write(d, "rules", "*.txt\n");
    try d.symLink(testing.io, "rules", ".gitignore", .{});
    try write(d, "a.txt", "");
    try write(d, "sub/file.txt", "");
    try write(d, "tracked/new.txt", "");
    const known: Options.Known = .{ .ctx = undefined, .has = struct {
        fn has(_: *const anyopaque, path: []const u8) bool {
            return std.mem.eql(u8, path, "sub");
        }
    }.has };
    try expectFiles(d, .{ .git = true, .known = known }, &.{ ".gitignore", "a.txt", "rules", "tracked/new.txt" });
}

test "include and exclude globs" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, "a.zig", "");
    try write(d, "b.md", "");
    try write(d, "src/c.zig", "");
    try write(d, "vendor/v.zig", "");
    try expectFiles(d, .{ .include = &.{"*.zig"} }, &.{ "a.zig", "src/c.zig", "vendor/v.zig" });
    try expectFiles(d, .{ .include = &.{"*.zig"}, .exclude = &.{"vendor"} }, &.{ "a.zig", "src/c.zig" });
    try expectFiles(d, .{ .include = &.{"src/*.zig"} }, &.{"src/c.zig"});
}

test "a raised stop flag ends the walk" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.zig", "");
    var stop: std.atomic.Value(bool) = .init(true);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try files(arena.allocator(), testing.io, tmp.dir, .{}, &stop)).len);
}

test "the user's global ignore file: core.excludesFile, else git/ignore under the config folder; lowest priority" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try tmp.dir.realPathFile(testing.io, ".", &abs_buf)];
    // Joined with the system's separator: Windows doesn't read `/` in a
    // `\\?\` path.
    const home = try std.fs.path.join(testing.allocator, &.{ abs, "home" });
    defer testing.allocator.free(home);
    const xdg = try std.fs.path.join(testing.allocator, &.{ abs, "home", ".config" });
    defer testing.allocator.free(xdg);
    try tmp.dir.createDirPath(testing.io, "repo");
    var repo = try tmp.dir.openDir(testing.io, "repo", .{ .iterate = true });
    defer repo.close(testing.io);
    try write(repo, "a.zig", "");
    try write(repo, "a.swp", "");
    try write(repo, "notes.local", "");
    try write(repo, "keep.swp", "");
    try write(repo, ".gitignore", "!keep.swp\n");

    // No global file: nothing more ignored.
    try expectFiles(repo, .{ .global = .{ .home = home, .xdg_config_home = xdg } }, &.{ "a.swp", "a.zig", "keep.swp", "notes.local" });
    // The default place.
    try write(tmp.dir, "home/.config/git/ignore", "*.swp\n");
    try expectFiles(repo, .{ .global = .{ .home = home, .xdg_config_home = xdg } }, &.{ "a.zig", "keep.swp", "notes.local" });
    // Without XDG_CONFIG_HOME: ~/.config.
    try expectFiles(repo, .{ .global = .{ .home = home } }, &.{ "a.zig", "keep.swp", "notes.local" });
    // core.excludesFile in ~/.gitconfig, with ~ for home, replaces the default.
    try write(tmp.dir, "home/.gitconfig", "[user]\n\tname = x\n[Core]\n\texcludesFile = ~/my-ignore # mine\n");
    try write(tmp.dir, "home/my-ignore", "*.local\n");
    try expectFiles(repo, .{ .global = .{ .home = home, .xdg_config_home = xdg } }, &.{ "a.swp", "a.zig", "keep.swp" });
    // The repository's own config is read last and wins.
    const other = try std.fs.path.join(testing.allocator, &.{ abs, "other-ignore" });
    defer testing.allocator.free(other);
    try write(tmp.dir, "other-ignore", "a.zig\n");
    // In git's config a `\` is written `\\` (Windows paths).
    var escaped: [2 * std.fs.max_path_bytes]u8 = undefined;
    const n = std.mem.replace(u8, other, "\\", "\\\\", &escaped);
    var cfg_buf: [2 * std.fs.max_path_bytes + 64]u8 = undefined;
    try write(repo, ".git/config", try std.fmt.bufPrint(&cfg_buf, "[core]\n\texcludesfile = \"{s}\"\n", .{escaped[0 .. other.len + n]}));
    try expectFiles(repo, .{ .global = .{ .home = home, .xdg_config_home = xdg } }, &.{ "a.swp", "keep.swp", "notes.local" });
    // Not with the ignore files off.
    try expectFiles(repo, .{ .ignore_files = false, .global = .{ .home = home, .xdg_config_home = xdg } }, &.{ "a.swp", "a.zig", "keep.swp", "notes.local" });
}

test ".gitattributes: binary and not-text files skipped, generated and vendored ones unless asked for; .git/info/attributes last" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try write(d, ".gitattributes", "*.bin binary\n*.dat -text\ngen/** linguist-generated\n");
    try write(d, ".git/info/attributes", "keep.dat text\n");
    try write(d, "a.zig", "");
    try write(d, "x.bin", "");
    try write(d, "x.dat", "");
    try write(d, "keep.dat", "");
    try write(d, "gen/out.zig", "");
    try write(d, "third/.gitattributes", "*.c linguist-vendored\nown.c -linguist-vendored\n");
    try write(d, "third/lib.c", "");
    try write(d, "third/own.c", "");
    try expectFiles(d, .{}, &.{ "a.zig", "keep.dat", "third/own.c" });
    try expectFiles(d, .{ .not_own = true }, &.{ "a.zig", "gen/out.zig", "keep.dat", "third/lib.c", "third/own.c" });
    try expectFiles(d, .{ .ignore_files = false }, &.{ "a.zig", "gen/out.zig", "keep.dat", "third/lib.c", "third/own.c", "x.bin", "x.dat" });
}

test "a linked worktree: the repository's info/exclude and info/attributes apply" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try tmp.dir.realPathFile(testing.io, ".", &abs_buf)];
    try write(tmp.dir, "main/.git/info/exclude", "secret.txt\n");
    try write(tmp.dir, "main/.git/info/attributes", "*.bin binary\n");
    try write(tmp.dir, "wt/x.bin", "");
    try write(tmp.dir, "main/.git/worktrees/wt/commondir", "../..\n");
    const gitdir = try std.fs.path.join(testing.allocator, &.{ abs, "main", ".git", "worktrees", "wt" });
    defer testing.allocator.free(gitdir);
    var line_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    try write(tmp.dir, "wt/.git", try std.fmt.bufPrint(&line_buf, "gitdir: {s}\n", .{gitdir}));
    try write(tmp.dir, "wt/a.zig", "");
    try write(tmp.dir, "wt/secret.txt", "");
    var wt = try tmp.dir.openDir(testing.io, "wt", .{ .iterate = true });
    defer wt.close(testing.io);
    try expectFiles(wt, .{}, &.{"a.zig"});
}
