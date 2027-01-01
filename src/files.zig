// SPDX-License-Identifier: MIT

//! The files swala has open: each a `Document` with its syntax
//! highlighting (a parse on a worker thread, or the lexer), opened once
//! and kept until its tab closes (`close`), so edits in a file you moved
//! away from stay. The window shows one at a time (`View.show`), a tab
//! for each (`view/tabs.zig`, in `list`'s order); a project search
//! result opens another (`open`).

const std = @import("std");
const Document = @import("Document.zig");
const Rope = @import("rope.zig").Rope;
const View = @import("view.zig").View;
const Config = @import("config.zig").Config;
const languages = @import("syntax/languages.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");
const search = @import("project/search.zig");

pub const Files = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where paths are relative to.
    dir: std.Io.Dir,
    /// Wakes the frame loop (lines counted, a tree parsed, matches in).
    wake: Rope.Done,
    config: *const Config,
    set: *highlight.Set,
    /// How documents are parsed (limits, crash flags); `name` is set
    /// per language. Null: no parsing on threads (the lexer colors).
    parsing: ?Background.Options = null,
    list: std.ArrayList(*Open) = .empty,
    /// The environment programs start with (#150): formatters' and
    /// linters' programs found on its PATH (`format.program`).
    env: ?*const @import("env_probe.zig").Env = null,
    /// The next `Open.serial`.
    next_serial: u64 = 1,

    /// One open file.
    pub const Open = struct {
        /// Its `target` (absolute, links resolved; empty while
        /// untitled) tells two ways of writing a path to one file apart
        /// from two files.
        doc: Document,
        language: ?*const languages.Language,
        highlights: ?highlight.Highlights,
        background: ?*Background,
        /// Which opening of a file this is, never reused: work started
        /// for a file (a formatter, a linter) finds it by this (`bySerial`),
        /// as a closed file's address may be a new one's.
        serial: u64 = 0,
        /// Pinned (#532): first in its strip, a pin for its icon and no
        /// close button, left by Close Others, to the Right, Saved, All.
        pinned: bool = false,
        /// The stamp a change on disk under unsaved edits was said for
        /// (#567): said once per change.
        disk_said: ?@import("Document.zig").Disk = null,
        /// The disk's stamp a reload of a clean file failed on: not
        /// tried each poll (`disk_said` is the notice's alone).
        disk_tried: ?@import("Document.zig").Disk = null,
        /// Auto save (#637): the buffer's op count last seen, when it
        /// moved (`Frame.time_ms`), and the count an auto save was last
        /// tried at (a refusal isn't tried again until it moves).
        auto_ops: usize = 0,
        auto_since_ms: i64 = 0,
        auto_tried: ?usize = null,
        /// Not auto saved until you save it yourself (#637 review): a
        /// language server's edit to a file outside the folder, left
        /// unsaved for you to look at.
        auto_hold: bool = false,
        /// Made because the view needs a document, not asked for (#411):
        /// no file shown (at startup, the last tab closed). Never a tab;
        /// the view shows an empty page over it, and it goes once a
        /// file is shown.
        stand_in: bool = false,
        /// An untitled file's copy Run File made (#689): deleted with the
        /// tab (`Files.close`, `deinit`).
        run_copy: ?[]u8 = null,
        /// Opened for a Ctrl+hover's card alone (#484 review): never a
        /// tab till shown, closed once the card goes.
        preview_only: bool = false,
        /// Its merge conflicts counted (#429, its tab's label) when its
        /// text had made `changes` changes.
        conflicts_seen: struct { changes: usize = std.math.maxInt(usize), n: usize = 0 } = .{},
        /// Its notebook view's page (#320), for an `.ipynb` shown.
        notebook: ?*@import("view/notebook_view.zig").Page = null,
        /// Its image viewer's page (#499), for an image shown.
        image: ?*@import("view/image_view.zig").Page = null,

        /// What the view colors this file with.
        pub fn syntax(o: *Open) ?View.Syntax {
            const h = if (o.highlights) |*h| h else return null;
            return .{ .highlights = h, .background = o.background };
        }

        /// The language's name, for per-language options.
        pub fn languageName(o: *const Open) ?[]const u8 {
            return if (o.language) |l| l.names[0] else null;
        }

        fn deinit(o: *Open) void {
            // The parse reads the buffer: stopped first.
            if (o.background) |bg| bg.stop();
            if (o.highlights) |*h| h.deinit();
            if (o.notebook) |p| {
                const gpa = p.gpa;
                p.deinit();
                gpa.destroy(p);
            }
            if (o.image) |p| {
                const gpa = p.gpa;
                p.deinit();
                gpa.destroy(p);
            }
            o.doc.deinit();
        }
    };

    pub fn deinit(fs: *Files) void {
        for (fs.list.items) |o| {
            fs.dropRunCopy(o);
            o.deinit();
            fs.gpa.destroy(o);
        }
        fs.list.deinit(fs.gpa);
    }

    /// Opens each of `paths` (a command line's), in order; those it
    /// couldn't open (logged) returned, the slice the caller's.
    pub fn openAll(fs: *Files, gpa: std.mem.Allocator, paths: []const [*:0]const u8) ![]const [*:0]const u8 {
        var failed: std.ArrayList([*:0]const u8) = .empty;
        errdefer failed.deinit(gpa);
        for (paths) |p| {
            const path = std.mem.span(p);
            _ = fs.open(path) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    std.log.scoped(.swala).warn("{f}: not opened: {t}", .{ std.unicode.fmtUtf8(path), e });
                    try failed.append(gpa, p);
                },
            };
        }
        return failed.toOwnedSlice(gpa);
    }

    /// Closes `o`: its parse stopped, its document freed. Its changes
    /// are lost: the caller asked first.
    pub fn close(fs: *Files, o: *Open) void {
        const i = std.mem.indexOfScalar(*Open, fs.list.items, o) orelse return;
        _ = fs.list.orderedRemove(i);
        fs.dropRunCopy(o);
        o.deinit();
        fs.gpa.destroy(o);
    }

    fn dropRunCopy(fs: *Files, o: *Open) void {
        const p = o.run_copy orelse return;
        std.Io.Dir.cwd().deleteFile(fs.io, p) catch {};
        fs.gpa.free(p);
        o.run_copy = null;
    }

    /// The open file `serial` names, if it's still open.
    pub fn bySerial(fs: *const Files, serial: u64) ?*Open {
        for (fs.list.items) |o| if (o.serial == serial) return o;
        return null;
    }

    /// `path`, if it's open (by its real path: `./a`, `b/../a` and
    /// `/home/you/a` are one file).
    pub fn find(fs: *const Files, path: []const u8) ?*Open {
        // A file gone from disk (deleted under its tab): by its folder's
        // real path and its name.
        const real = fs.dir.realPathFileAlloc(fs.io, path, fs.gpa) catch blk: {
            const folder = fs.dir.realPathFileAlloc(fs.io, std.fs.path.dirname(path) orelse ".", fs.gpa) catch return null;
            defer fs.gpa.free(folder);
            break :blk std.fs.path.joinZ(fs.gpa, &.{ folder, std.fs.path.basename(path) }) catch return null;
        };
        defer fs.gpa.free(real);
        for (fs.list.items) |o| if (std.mem.eql(u8, o.doc.target, real)) return o;
        return null;
    }

    /// The open files under `root` (a folder relative to `dir`) as a
    /// project search takes them: each buffer's text now and its ops,
    /// paths relative to `root`. The caller frees the slice; the
    /// search owns the texts.
    pub fn buffers(fs: *const Files, gpa: std.mem.Allocator, root: []const u8) ![]search.Open {
        var out: std.ArrayList(search.Open) = .empty;
        errdefer {
            for (out.items) |*o| o.text.deinit();
            out.deinit(gpa);
        }
        const base = fs.dir.realPathFileAlloc(fs.io, root, fs.gpa) catch return out.toOwnedSlice(gpa);
        defer fs.gpa.free(base);
        for (fs.list.items) |o| {
            const rel = under(base, o.doc.target) orelse continue;
            try out.ensureUnusedCapacity(gpa, 1);
            out.appendAssumeCapacity(.{ .path = rel, .text = o.doc.editor.buffer.snapshot(), .ops = o.doc.editor.buffer.log.items.len });
        }
        return out.toOwnedSlice(gpa);
    }

    /// A new untitled document (`Document.untitled`), open.
    pub fn untitled(fs: *Files) !*Open {
        try fs.list.ensureUnusedCapacity(fs.gpa, 1);
        const o = try fs.gpa.create(Open);
        errdefer fs.gpa.destroy(o);
        o.doc = try Document.untitled(fs.gpa, fs.io, fs.dir);
        errdefer o.doc.deinit();
        o.doc.editor.finder.background = .{ .io = fs.io, .wake = fs.wake };
        o.language = null;
        o.highlights = null;
        o.background = null;
        o.serial = fs.next_serial;
        o.stand_in = false; // `create` leaves fields undefined
        o.pinned = false;
        o.disk_said = null;
        o.disk_tried = null;
        o.auto_ops = 0;
        o.auto_since_ms = 0;
        o.auto_tried = null;
        o.auto_hold = false;
        o.preview_only = false;
        o.notebook = null;
        o.image = null;
        o.run_copy = null;
        o.conflicts_seen = .{};
        fs.next_serial += 1;
        fs.list.appendAssumeCapacity(o);
        return o;
    }

    /// `path` open: the one already open, else opened now.
    pub fn open(fs: *Files, path: []const u8) !*Open {
        if (fs.find(path)) |o| return o;
        try fs.list.ensureUnusedCapacity(fs.gpa, 1);
        const o = try fs.gpa.create(Open);
        errdefer fs.gpa.destroy(o);
        o.doc = try Document.openCounted(fs.gpa, fs.io, fs.dir, path, fs.wake);
        errdefer o.doc.deinit();
        // Find (Ctrl+F) searches on a worker thread, waking the frame loop
        // as matches come in.
        o.doc.editor.finder.background = .{ .io = fs.io, .wake = fs.wake };

        // The language: config.json's file types, else the extension or
        // the first line.
        const text = &o.doc.editor.buffer.text;
        const first = try text.dupe(fs.gpa, 0, @min(text.len(), 256));
        o.language = fs.config.languageFor(path) orelse languages.detect(path, first);
        fs.gpa.free(first);
        // #557: its comment markers, for the toggle commands.
        o.doc.editor.comments = commentsOf(o.language);
        o.highlights = if (o.language) |l| .init(fs.gpa, fs.set, l) else null;
        errdefer if (o.highlights) |*h| h.deinit();
        o.background = null;
        if (o.language) |l| if (fs.parsing == null or fs.set.isCrashed(l)) o.highlights.?.useLexer();
        o.serial = fs.next_serial;
        o.stand_in = false; // `create` leaves fields undefined
        o.pinned = false;
        o.disk_said = null;
        o.disk_tried = null;
        o.auto_ops = 0;
        o.auto_since_ms = 0;
        o.auto_tried = null;
        o.auto_hold = false;
        o.preview_only = false;
        o.notebook = null;
        o.image = null;
        o.run_copy = null;
        o.conflicts_seen = .{};
        fs.next_serial += 1;
        fs.list.appendAssumeCapacity(o);
        return o;
    }

    /// Reload Plugins: grammars turned off by a crash flag tried again;
    /// open files of those languages colored afresh and parsed (they
    /// were on the lexer). Returns the languages turned back on.
    /// After the plugins' languages were made again (a rescan): each
    /// open file's language one of the new list's by its name, or none
    /// once its plugin is gone; its highlighting made afresh (#606
    /// review: an old pointer isn't in `languages`' lists).
    pub fn relinkLanguages(fs: *Files) !void {
        fs.set.dropPlugins();
        for (fs.list.items) |o| {
            if (o.highlights) |*h| h.dropInjected();
            const l = o.language orelse continue;
            if (languages.listed(l)) continue;
            const now = languages.byName(l.names[0]);
            if (o.background) |bg| {
                bg.stop();
                o.background = null;
            }
            if (o.highlights) |*h| h.deinit();
            o.highlights = null;
            o.language = now;
            o.doc.editor.comments = commentsOf(now);
            const nl = now orelse continue;
            o.highlights = .init(fs.gpa, fs.set, nl);
            if (fs.parsing == null or fs.set.isCrashed(nl)) o.highlights.?.useLexer() else try fs.parse(o);
        }
    }

    pub fn retryGrammars(fs: *Files, out: []*const languages.Language) !usize {
        const n = fs.set.retryCrashed(out);
        for (fs.list.items) |o| {
            const l = o.language orelse continue;
            if (std.mem.indexOfScalar(*const languages.Language, out[0..n], l) == null) continue;
            if (o.background != null) continue;
            if (o.highlights) |*h| h.deinit();
            o.highlights = .init(fs.gpa, fs.set, l);
            if (fs.parsing == null or fs.set.isCrashed(l)) o.highlights.?.useLexer() else try fs.parse(o);
        }
        return n;
    }

    /// Starts `o`'s parse on a worker thread, if it has a language and
    /// none runs: done when a file is shown, not when it's opened (a
    /// replace across files opens many). Without threads, the lexer.
    pub fn parse(fs: *Files, o: *Open) !void {
        if (o.background != null) return;
        const l = o.language orelse return;
        const h = &(o.highlights orelse return);
        if (fs.parsing == null or fs.set.isCrashed(l)) return;
        const grammar = fs.set.grammar(l) orelse return h.useLexer();
        var opts = fs.parsing.?;
        opts.name = l.names[0];
        o.background = Background.startOptions(fs.gpa, fs.io, grammar, &o.doc.editor.buffer, .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, opts) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.scoped(.swala).warn("{s}: not parsed ({t}): colored by the lexer", .{ o.doc.path, e });
                h.useLexer();
                return;
            },
        };
    }
};

/// `path` relative to the folder `base` (both real paths, with the
/// platform's separators: `\` on Windows too); null when it isn't
/// under it.
fn under(base: []const u8, path: []const u8) ?[]const u8 {
    var b = base;
    while (b.len > 0 and std.fs.path.isSep(b[b.len - 1])) b.len -= 1;
    if (path.len > b.len and std.mem.startsWith(u8, path, b) and std.fs.path.isSep(path[b.len])) return path[b.len + 1 ..];
    return null;
}

/// A language's comment markers (#557); none for plain text.
fn commentsOf(language: ?*const languages.Language) @import("Editor.zig").Comments {
    const l = language orelse return .{};
    return .{ .line = if (l.lexer.line_comments.len > 0) l.lexer.line_comments[0] else "", .block = l.lexer.block_comments };
}

/// `doc`'s comment markers worked out again from its path, after Save
/// As or a rename (#568 review: an untitled file saved as `a.zig` has
/// Zig's, a renamed one the new name's).
// ponytail: only the markers; its highlighting keeps the language it
// was opened with until it's opened again.
pub fn refreshComments(fs: *Files, doc: *Document) void {
    const text = &doc.editor.buffer.text;
    var head: [256]u8 = undefined;
    const first = text.copy(0, head[0..@min(head.len, text.len())]);
    doc.editor.comments = commentsOf(fs.config.languageFor(doc.path) orelse languages.detect(doc.path, first));
}

test "a path under a folder, at the platform's separators" {
    const s = std.fs.path.sep_str;
    try testing.expectEqualStrings("x" ++ s ++ "y.txt", under(s ++ "a" ++ s ++ "b", s ++ "a" ++ s ++ "b" ++ s ++ "x" ++ s ++ "y.txt").?);
    try testing.expectEqualStrings("y.txt", under(s ++ "a" ++ s ++ "b" ++ s, s ++ "a" ++ s ++ "b" ++ s ++ "y.txt").?);
    try testing.expectEqual(null, under(s ++ "a" ++ s ++ "b", s ++ "a" ++ s ++ "bc" ++ s ++ "y.txt"));
    try testing.expectEqual(null, under(s ++ "a" ++ s ++ "b", s ++ "a" ++ s ++ "b"));
}

const testing = std.testing;

test "a file opens once; each keeps its own text and language" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "plain" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.json", .data = "{}" });
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .dir = tmp.dir,
        .wake = .{ .ctx = &config, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call },
        .config = &config,
        .set = &set,
        .parsing = .{},
    };
    defer fs.deinit();
    const a = try fs.open("a.txt");
    const b = try fs.open("b.json");
    try testing.expect(a != b);
    try testing.expectEqual(a, try fs.open("./a.txt"));
    try testing.expectEqual(null, a.syntax());
    // #557: its language's comment markers, none for plain text.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.zig", .data = "" });
    try testing.expectEqualStrings("//", (try fs.open("c.zig")).doc.editor.comments.line);
    try testing.expectEqual(0, a.doc.editor.comments.line.len);
    try testing.expectEqualStrings("json", b.languageName().?);
    // Parsed once shown, not when opened (a replace opens many).
    try testing.expectEqual(null, b.syntax().?.background);
    try fs.parse(b);
    const bg = b.syntax().?.background.?;
    try fs.parse(b);
    try testing.expectEqual(bg, b.syntax().?.background.?);
    try a.doc.editor.run(@import("Buffer.zig").local, .{ .insert = .{ .text = "x" } });
    const again = try fs.open("a.txt");
    const t = try again.doc.editor.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("xplain", t); // the edit stays
    try testing.expectError(error.FileNotFound, fs.open("missing.txt"));
    try testing.expectEqual(3, fs.list.items.len);
}

test "plugins scanned again (#606 review): an open file's plugin language is the new list's, or none once it's gone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.rb", .data = "# x" });
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .dir = tmp.dir,
        .wake = .{ .ctx = &config, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call },
        .config = &config,
        .set = &set,
        .parsing = null,
    };
    defer fs.deinit();
    const rb: languages.Language = .{ .names = &.{"ruby"}, .extensions = &.{".rb"}, .highlights = "", .injections = "" };
    const one = [_]*const languages.Language{&rb};
    languages.plugins = &one;
    defer languages.plugins = &.{};
    const a = try fs.open("a.rb");
    try testing.expectEqual(&rb, a.language.?);
    // Scanned again: the same language, a new copy, after another.
    const lua: languages.Language = .{ .names = &.{"lua"}, .extensions = &.{".lua"}, .highlights = "", .injections = "" };
    const rb2: languages.Language = .{ .names = &.{"ruby"}, .extensions = &.{".rb"}, .highlights = "", .injections = "" };
    const two = [_]*const languages.Language{ &lua, &rb2 };
    languages.plugins = &two;
    try fs.relinkLanguages();
    try testing.expectEqual(&rb2, a.language.?);
    try testing.expectEqual(&rb2, a.highlights.?.language);
    _ = languages.indexOf(a.language.?);
    // Its plugin gone: plain text.
    languages.plugins = &.{};
    try fs.relinkLanguages();
    try testing.expectEqual(null, a.language);
    try testing.expectEqual(null, a.highlights);
}

test "one file, however its path is written: relative, absolute, with ./ or .." {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .wake = .{ .ctx = &config, .call = struct {
        fn call(_: *anyopaque) void {}
    }.call }, .config = &config, .set = &set };
    defer fs.deinit();
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = abs_buf[0..try tmp.dir.realPathFile(testing.io, "a.txt", &abs_buf)];
    const a = try fs.open(abs);
    try testing.expectEqual(a, fs.find("a.txt").?);
    try testing.expectEqual(a, fs.find("./sub/../a.txt").?);
    try testing.expectEqual(a, try fs.open("a.txt"));
    try testing.expectEqual(null, fs.find("missing.txt"));
    try testing.expectEqual(1, fs.list.items.len);
}

test "an untitled document is open but no file; saved as one, it is that file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .wake = .{ .ctx = &config, .call = struct {
        fn call(_: *anyopaque) void {}
    }.call }, .config = &config, .set = &set };
    defer fs.deinit();
    const u = try fs.untitled();
    try testing.expect(u.doc.isUntitled());
    try testing.expectEqual(1, fs.list.items.len);
    try testing.expectEqual(null, fs.find("."));
    // Not searched as a file under the folder.
    const none = try fs.buffers(testing.allocator, ".");
    defer testing.allocator.free(none);
    try testing.expectEqual(0, none.len);

    try u.doc.editor.run(@import("Buffer.zig").local, .{ .insert = .{ .text = "hi" } });
    try u.doc.saveAs("notes.txt");
    try testing.expectEqual(u, fs.find("notes.txt").?);
    try testing.expectEqual(u, try fs.open("./notes.txt")); // not opened twice
    // Saved as a Zig file (#568 review): Zig's comment markers.
    try testing.expectEqualStrings("", u.doc.editor.comments.line);
    try u.doc.saveAs("a.zig");
    refreshComments(&fs, &u.doc);
    try testing.expectEqualStrings("//", u.doc.editor.comments.line);
}

test "openAll opens each file named, in order, and lists those it couldn't" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // its warning for missing.txt is expected
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "b" });
    var config = try Config.parse(testing.allocator, "{}", "config.json");
    defer config.deinit();
    var set = highlight.Set.init(testing.allocator, &@import("theme.zig").Theme.dark);
    defer set.deinit();
    var fs: Files = .{ .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .wake = .{ .ctx = &config, .call = struct {
        fn call(_: *anyopaque) void {}
    }.call }, .config = &config, .set = &set };
    defer fs.deinit();
    _ = try fs.open("a.txt");
    const failed = try fs.openAll(testing.allocator, &.{ "b.txt", "missing.txt", "a.txt" });
    defer testing.allocator.free(failed);
    try testing.expectEqual(2, fs.list.items.len); // a.txt not twice
    try testing.expectEqualStrings("b.txt", fs.list.items[1].doc.path);
    try testing.expectEqual(1, failed.len);
    try testing.expectEqualStrings("missing.txt", std.mem.span(failed[0]));
}
