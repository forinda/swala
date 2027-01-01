//! The settings window (#82): the settings most people change, without
//! editing JSON. A window of its own (zui's `Frame.openWindow`), built
//! of zui's preference rows: tab width and line numbers, the theme and
//! its light and dark style, the font. Each row says where its value
//! comes from (`config.From`: built in, shipped, the machine's, yours);
//! a value of yours has a Reset row, which takes the key out of your
//! config.json so the layer below shows.
//!
//! With a folder open, User and Folder tabs (#345): the user's own
//! settings (`Context.user_config`, without the folder's layer), or
//! what's in force there, written to its `.swala/config.json`
//! (`writeFolderSetting`; a `.swala` that's a link refused), settings
//! that run programs off while it isn't trusted (`gateOf`).
//!
//! A change is written at once into the tab's config.json
//! (`writeSetting`): that key alone, set in place or added after the
//! last one (`jsonc.setKey`), so the user's other keys and comments
//! stay; written to a temporary file and renamed over it. A file that
//! can't be read as settings is never written: the window says so and
//! offers to open it. The app reads config.json again after a change
//! (main.zig), so the editor and the window agree.

/// The Default profile's first choice (#671 review): what runs there,
/// not a variable Windows lacks.
const default_shell = if (@import("builtin").os.tag == .windows) "Default shell (PowerShell, else Command Prompt)" else "Default shell ($SHELL)";
const std = @import("std");
const zui = @import("zui");
const config = @import("config.zig");
const jsonc = @import("jsonc.zig");
const plugin = @import("plugin.zig");
const plugin_icon = @import("plugin_icon.zig");
const keymap = @import("keymap.zig");
const keymap_file = @import("keymap_file.zig");
const shortcuts_page = @import("shortcuts_page.zig");
const suggest = @import("suggest.zig");
const plugin_index = @import("plugin_index.zig");
const plugin_install = @import("plugin_install.zig");
const layers = @import("layers.zig");

const Io = std.Io;

/// Sets `key` to `value` (JSON text) in the user's config.json, in the
/// folder at `user_path` (made when missing), or takes it out (`value`
/// null). The rest of the file is kept as it is. `error.Broken` when the
/// file there isn't a JSON object: nothing is written; `error.NoHome`
/// without a user folder (no `$HOME` nor `$XDG_CONFIG_HOME`).
pub fn writeSetting(gpa: std.mem.Allocator, io: Io, user_path: ?[]const u8, key: []const u8, value: ?[]const u8) !void {
    return writeIn(gpa, io, user_path, null, &.{.{ .key = key, .value = value }});
}

/// Sets `key` (null: takes it out) in the folder's own settings,
/// `<root>/.swala/config.json` (#345), `.swala/` made when missing.
/// `error.Link` when the folder's `.swala` is a symbolic link: an
/// untrusted tree's link could point at your own settings.
pub fn writeFolderSetting(gpa: std.mem.Allocator, io: Io, root: []const u8, key: []const u8, value: ?[]const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return writeIn(gpa, io, try folderDir(&buf, io, root), null, &.{.{ .key = key, .value = value }});
}

/// `writeFolderSetting` of `outer.key` (#537: `language_servers`'
/// entries): set to `value`, or taken out (null), the rest of `outer`
/// kept.
pub fn writeFolderSettingIn(gpa: std.mem.Allocator, io: Io, root: []const u8, outer: []const u8, key: []const u8, value: ?[]const u8) !void {
    return writeFolderSettingsIn(gpa, io, root, outer, &.{.{ .key = key, .value = value }});
}

/// One key's new value (JSON text), or null to take it out.
pub const Edit = struct { key: []const u8, value: ?[]const u8 };

/// `writeFolderSettingIn` of several keys of `outer` in one write: all
/// or none of them.
pub fn writeFolderSettingsIn(gpa: std.mem.Allocator, io: Io, root: []const u8, outer: []const u8, edits: []const Edit) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return writeIn(gpa, io, try folderDir(&buf, io, root), outer, edits);
}

/// The folder the shown tab writes (#345): yours, or the folder's
/// `.swala` (`folderDir`).
fn pathOf(ctx: Context, buf: []u8) !?[]const u8 {
    if (ctx.kind != .project) return ctx.user_path;
    return try folderDir(buf, ctx.io, ctx.folder orelse return null);
}

/// `<root>/.swala`, refused when it or its `config.json` is a link or
/// not what it should be (`writeFolderSetting`).
pub fn folderDir(buf: []u8, io: Io, root: []const u8) ![]const u8 {
    return folderDirFor(buf, io, root, config.file_name);
}

/// `folderDir`, checking `name` in it (#325: `launch.json`) rather than
/// `config.json`.
pub fn folderDirFor(buf: []u8, io: Io, root: []const u8, name: []const u8) ![]const u8 {
    // Its `config.json` too: read through a link, a file elsewhere would
    // be copied into the folder's tree, or opened in a tab (#345 review).
    // ponytail: checked, then opened by path: a link swapped in between
    // gets through; opening each step without following links if that
    // matters.
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = std.fmt.bufPrint(&file_buf, "{s}/.swala/{s}", .{ root, name }) catch return error.NameTooLong;
    const path = std.fmt.bufPrint(buf, "{s}/.swala", .{root}) catch return error.NameTooLong;
    for ([_][]const u8{ path, file }, [_]Io.File.Kind{ .directory, .file }) |p, want| {
        if (Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false })) |st| {
            if (st.kind != want) return error.Link;
        } else |e| switch (e) {
            error.FileNotFound => {},
            else => |other| return other,
        }
    }
    return path;
}

/// An integer setting's spin value as an integer: rounded, clamped to
/// i64 (a manifest's maximum can pass 2^63), NaN as 0.
fn intOf(n: f64) i64 {
    if (std.math.isNan(n)) return 0;
    const r = @round(n);
    // 2^63 isn't an i64; the f64 below it is.
    if (r >= 9223372036854775807.0) return std.math.maxInt(i64);
    if (r <= -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(r);
}

/// `writeSetting`, of `outer.key` when `outer` is given (null: taken out
/// of `outer`): the edit made on the same read of the file it replaces.
// ponytail: an edit saved by another program between that read and the
// rename is lost; a compare-and-retry on the file's mtime if that bites.
fn writeIn(gpa: std.mem.Allocator, io: Io, user_path: ?[]const u8, outer: ?[]const u8, edits: []const Edit) !void {
    const path = user_path orelse return error.NoHome;
    var dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    const old = dir.readFileAlloc(io, config.file_name, gpa, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => try gpa.dupe(u8, ""),
        else => |other| return other,
    };
    defer gpa.free(old);
    if (std.mem.trim(u8, old, " \t\r\n").len > 0) {
        // Every byte checked, not only the top level the edit reads.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(arena.allocator(), old, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return error.Broken,
        };
        if (root != .object) return error.Broken;
    } else if (for (edits) |e| {
        if (e.value != null) break false;
    } else true) return;
    var new = try gpa.dupe(u8, old);
    defer gpa.free(new);
    for (edits) |e| {
        const next = (if (outer) |o| setIn(gpa, new, o, e.key, e.value) else if (e.value) |v| jsonc.setKey(gpa, new, e.key, v) else jsonc.removeKey(gpa, new, e.key)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return error.Broken,
        };
        gpa.free(new);
        new = next;
    }
    var file = try dir.createFileAtomic(io, config.file_name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, new);
    try file.file.sync(io);
    try file.replace(io);
}

/// Sets `outer.key` to `value` in the user's config.json (#100: the
/// Plugins page's `plugins.disabled`), the rest of `outer` and of the
/// file kept as they are; `outer` made an object when it isn't one.
pub fn writeSettingIn(gpa: std.mem.Allocator, io: Io, user_path: ?[]const u8, outer: []const u8, key: []const u8, value: []const u8) !void {
    return writeIn(gpa, io, user_path, outer, &.{.{ .key = key, .value = value }});
}

/// `text` with `outer.key` set to `value`.
fn setIn(gpa: std.mem.Allocator, text: []const u8, outer: []const u8, key: []const u8, value: ?[]const u8) ![]u8 {
    const span = try jsonc.valueSpan(gpa, text, outer);
    const inner = if (span) |sp| (if (text[sp[0]] == '{') text[sp[0]..sp[1]] else "") else "";
    // Nothing to take out: the file as it is.
    if (value == null and inner.len == 0) return gpa.dupe(u8, text);
    const new_inner = try if (value) |v| jsonc.setKey(gpa, inner, key, v) else jsonc.removeKey(gpa, inner, key);
    defer gpa.free(new_inner);
    return jsonc.setKey(gpa, text, outer, std.mem.trimEnd(u8, new_inner, "\n"));
}

/// An installed plugin's row opened.
const Open = struct { on: bool = false };

/// A plugin's name by id: an installed one's, else the index's, else
/// the id.
pub fn nameOf(pp: PluginsPage, id: []const u8) []const u8 {
    for (pp.installed) |p| if (std.mem.eql(u8, p.id, id)) return p.name;
    if (pp.index) |ix| if (plugin_index.find(ix, id)) |e| return e.name;
    return id;
}

/// `a` is a later version than `b`; neither a version: no.
pub fn isNewer(a: []const u8, b: []const u8) bool {
    const va = std.SemanticVersion.parse(a) catch return false;
    const vb = std.SemanticVersion.parse(b) catch return false;
    return va.order(vb) == .gt;
}

/// An installed plugin's line: who made it, what it brings.
pub fn aboutOf(a: std.mem.Allocator, p: *const plugin.Plugin) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const who = if (p.publisher.len > 0) p.publisher else if (p.authors.len > 0) p.authors[0] else "";
    if (who.len > 0) try w.print("By {s}", .{who});
    var kinds: [3][]const u8 = undefined;
    var n: usize = 0;
    if (p.grammars.len > 0) {
        kinds[n] = "languages";
        n += 1;
    }
    if (p.language_servers.len > 0) {
        kinds[n] = "language servers";
        n += 1;
    }
    if (p.code != null) {
        kinds[n] = "panels";
        n += 1;
    }
    for (kinds[0..n], 0..) |k, i| try w.print("{s}{s}", .{ if (i == 0) (if (who.len > 0) ". Brings " else "Brings ") else ", ", k });
    if (p.source == .distribution) try w.writeAll(if (out.written().len > 0) ". From your system" else "From your system");
    return out.written();
}

/// An index entry's line: what it is, what it brings, where it's from.
pub fn offerOf(a: std.mem.Allocator, e: *const suggest.Entry) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    if (e.description.len > 0) try w.print("{s} ", .{e.description});
    try w.print("{s}", .{e.version});
    for (e.kinds, 0..) |k, i| try w.print("{s}{s}", .{ if (i == 0) ": " else ", ", k });
    try w.writeAll(".");
    if (!plugin_index.reviewed(e)) {
        const host = plugin_index.hostOf(e.source);
        if (host.len > 0) try w.print(" Not reviewed: from {s}.", .{host}) else try w.writeAll(" Not reviewed.");
    }
    return out.written();
}

/// What a search matches an entry by: its name, id, tags, kinds,
/// languages and description.
pub fn wordsOf(a: std.mem.Allocator, e: *const suggest.Entry) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("{s} {s}", .{ e.name, e.id });
    for (e.tags) |t| try w.print(" {s}", .{t});
    for (e.kinds) |t| try w.print(" {s}", .{t});
    for (e.languages) |t| try w.print(" {s}", .{t});
    try w.print(" {s}", .{e.description});
    return out.written();
}

/// A list of plugin ids (`plugins.disabled`, `plugins.enabled`) with `id`
/// in it (`in`) or not, as JSON.
pub fn idsWith(a: std.mem.Allocator, now: []const []const u8, id: []const u8, in: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("[");
    var n: usize = 0;
    for (now) |d| {
        if (std.mem.eql(u8, d, id)) continue;
        try w.print("{s}{f}", .{ if (n > 0) ", " else "", std.json.fmt(d, .{}) });
        n += 1;
    }
    if (in) try w.print("{s}{f}", .{ if (n > 0) ", " else "", std.json.fmt(id, .{}) });
    try w.writeAll("]");
    return out.written();
}

/// How the theme is drawn, the window's "Style" row.
pub const Style = enum { follow, light, dark };

/// config.json's `theme` as the window shows it: a theme and a style;
/// null `name` for a pair it can't show (two themes picked by hand).
pub const Choice = struct { name: ?[]const u8, style: Style };

/// What `theme` says, as a theme and a style. `default` is swala's own
/// pair; always light or dark is that variant named for both slots
/// (`"light"` and `"dark"` for the default's, `<name>-light` in the dark
/// slot for a theme's), as `themeValue` writes them.
pub fn themeChoice(t: config.Themes) Choice {
    const eql = std.mem.eql;
    if (eql(u8, t.light, t.dark)) {
        if (eql(u8, t.light, "light")) return .{ .name = "default", .style = .light };
        if (eql(u8, t.light, "dark")) return .{ .name = "default", .style = .dark };
        return .{ .name = t.light, .style = .follow };
    }
    if (t.dark.len == t.light.len + 6 and std.mem.startsWith(u8, t.dark, t.light) and std.mem.endsWith(u8, t.dark, "-light"))
        return .{ .name = t.light, .style = .light };
    if (t.light.len == t.dark.len + 5 and std.mem.startsWith(u8, t.light, t.dark) and std.mem.endsWith(u8, t.light, "-dark"))
        return .{ .name = t.dark, .style = .dark };
    return .{ .name = null, .style = .follow };
}

/// The JSON for `theme` that `themeChoice` reads back as `name` and
/// `style`, in `arena`.
pub fn themeValue(arena: std.mem.Allocator, name: []const u8, style: Style) error{OutOfMemory}![]const u8 {
    const q = std.json.fmt;
    if (std.mem.eql(u8, name, "default")) return switch (style) {
        .follow => "\"default\"",
        .light => "\"light\"",
        .dark => "\"dark\"",
    };
    return switch (style) {
        .follow => std.fmt.allocPrint(arena, "{f}", .{q(name, .{})}),
        .light => std.fmt.allocPrint(arena, "{{ \"light\": {f}, \"dark\": {f} }}", .{ q(name, .{}), q(try std.fmt.allocPrint(arena, "{s}-light", .{name}), .{}) }),
        .dark => std.fmt.allocPrint(arena, "{{ \"light\": {f}, \"dark\": {f} }}", .{ q(try std.fmt.allocPrint(arena, "{s}-dark", .{name}), .{}), q(name, .{}) }),
    };
}

/// The themes `Window.themeList` lists.
pub const ThemeList = struct { values: []const []const u8, names: []const []const u8, current: ?usize };

/// The pair config.json's `theme` names when written as `themeValue(name,
/// style)` writes it (#264: a theme previewed before it's written). In
/// `arena`.
pub fn themesOf(arena: std.mem.Allocator, name: []const u8, style: Style) error{OutOfMemory}!config.Themes {
    if (std.mem.eql(u8, name, "default")) return switch (style) {
        .follow => .{},
        .light => .{ .light = "light", .dark = "light" },
        .dark => .{ .light = "dark", .dark = "dark" },
    };
    return switch (style) {
        .follow => .{ .light = name, .dark = name },
        .light => .{ .light = name, .dark = try std.fmt.allocPrint(arena, "{s}-light", .{name}) },
        .dark => .{ .light = try std.fmt.allocPrint(arena, "{s}-dark", .{name}), .dark = name },
    };
}

/// What the window needs from the app each frame.
pub const Context = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: *const config.Config,
    /// The keys in use (#583): the Keyboard Shortcuts page; null: none.
    keymap: ?*const keymap.Keymap = null,
    /// The user's folder, there or not (`layers.Layers.user_path`).
    user_path: ?[]const u8,
    /// The user's config.json was left out as unreadable.
    user_broken: bool,
    /// The Plugins page (#100); null: none.
    plugins: ?PluginsPage = null,
    /// The installed font families (#267), sorted (`familiesOf`).
    fonts: []const Family = &.{},
    /// The terminal profiles offered, by name (#311).
    profiles: []const []const u8 = &.{},
    /// The text's faces, for the font preview; none: the window's.
    preview_faces: []const zui.text.Face = &.{},
    /// $SWALA_FONT is set: the font written isn't used in this run.
    font_env: bool = false,
    /// Plugins' icons (#372: the sidebar's and a plugin page's), the
    /// Plugins view's cache; null: the fallbacks.
    icons: ?*plugin_icon.Cache = null,
    /// The folder open (#345): its root; null: none, no tabs.
    folder: ?[]const u8 = null,
    /// It's trusted: its settings that run programs apply.
    folder_trusted: bool = false,
    /// Its `.swala/config.json` was left out as unreadable.
    folder_broken: bool = false,
    /// The settings without the folder's layer (the User tab's); null:
    /// the same as `config`.
    user_config: ?*const config.Config = null,
    /// The tab shown (`build` sets it): the layer written, and the
    /// settings in force (the rows' notes).
    kind: layers.Kind = .user,
    in_force: ?*const config.Config = null,
};

/// A text field's text and the value it was set from (#268).
/// A plugin setting's text being typed: `of` the setting it's for (its
/// plugin and key hashed), `from` the value it was filled from.
const Text = struct { buf: std.ArrayList(u8) = .empty, from: u64 = 0, of: u64 = 0 };

/// A plugin setting's row title (#268): its key past the first dot, each
/// part's words split at capitals, the first capitalized, parts joined
/// by " › ": `python.analysis.typeCheckingMode` is "Analysis › Type
/// checking mode".
fn settingTitle(a: std.mem.Allocator, key: []const u8) ![]const u8 {
    const rest = if (std.mem.indexOfScalar(u8, key, '.')) |d| key[d + 1 ..] else key;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, rest, '.');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, " › ");
        for (part, 0..) |ch, j| {
            if (j == 0) {
                try out.append(a, std.ascii.toUpper(ch));
            } else if (std.ascii.isUpper(ch)) {
                try out.append(a, ' ');
                try out.append(a, std.ascii.toLower(ch));
            } else try out.append(a, if (ch == '_' or ch == '-') ' ' else ch);
        }
    }
    return if (out.items.len > 0) out.items else key;
}

/// An installed font family (#267): monospaced when a face of it is.
pub const Family = struct { name: []const u8, mono: bool };

/// The catalog's families, each once, sorted.
/// The catalog's families, each once, sorted by name; monospaced when a
/// face is. Color and bitmap-only fonts are left out: the text can't use
/// them. The names are borrowed from `entries`.
pub fn familiesOf(gpa: std.mem.Allocator, entries: []const zui.fonts.discovery.Entry) ![]Family {
    var list: std.ArrayList(Family) = .empty;
    errdefer list.deinit(gpa);
    for (entries) |e| {
        if (!e.outlines or e.color or e.family.len == 0) continue;
        try list.append(gpa, .{ .name = e.family, .mono = e.fixed_pitch });
    }
    std.mem.sort(Family, list.items, {}, struct {
        fn lt(_: void, a: Family, b: Family) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    var n: usize = 0;
    for (list.items) |fam| {
        if (n > 0 and std.mem.eql(u8, list.items[n - 1].name, fam.name)) {
            list.items[n - 1].mono = list.items[n - 1].mono or fam.mono;
        } else {
            list.items[n] = fam;
            n += 1;
        }
    }
    list.shrinkRetainingCapacity(n);
    return list.toOwnedSlice(gpa);
}

/// The font setting's families (#267): the first, the second (the
/// fallback; "" for none) and the rest as written.
pub fn fontParts(font: []const u8) [3][]const u8 {
    var it = std.mem.splitScalar(u8, font, ',');
    const first = std.mem.trim(u8, it.next() orelse "", " ");
    const second = std.mem.trim(u8, it.next() orelse "", " ");
    return .{ first, second, std.mem.trim(u8, it.rest(), " ") };
}

/// The font setting from its parts, empty ones left out.
pub fn fontJoined(a: std.mem.Allocator, parts: [3][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        const t = std.mem.trim(u8, p, " ");
        if (t.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, t);
    }
    return out.items;
}

/// Code shown in the font picked (#267): letters easily confused, digits,
/// punctuation, and Greek and CJK for the fallback.
const font_preview = [_][]const u8{
    "fn main() void { // 0O 1lI |",
    "const x = [_]u8{ 0x2a, 7 } => {};",
    "λ → π ≠ 3.14; 你好，世界",
};

/// What the Plugins page shows (#100).
pub const PluginsPage = struct {
    installed: []const plugin.Plugin,
    /// The plugins index (`plugins.sources`), if one was read.
    index: ?*const suggest.Index = null,
    /// The user's plugins folder; null: nothing is installed or removed.
    root: ?[]const u8 = null,
    version: []const u8,
    /// Reads the installed plugins' sources (`plugin_install.sourceOf`).
    io: ?Io = null,
    /// The plugin being downloaded, by id.
    installing: ?[]const u8 = null,
    /// What the last install, update or removal did.
    status: []const u8 = "",
};

/// What a frame of the window asks of the app.
pub const Outcome = struct {
    /// A setting was written: config.json is to be read again.
    wrote: bool = false,
    /// The user's keymap.json was written (#583): read again.
    keymap_wrote: bool = false,
    /// "Open config.json" was pressed: the user's file is to be opened.
    open_file: bool = false,
    /// Open the folder's `.swala/config.json` (#345).
    open_folder_file: bool = false,
    /// "Move into New Window" (in the tab) or "Move into Main Window"
    /// (in the window) was pressed (#123).
    move: bool = false,
    /// Install or Update was pressed on the Plugins page: this plugin of
    /// the index is to be installed (#100).
    install: ?[]const u8 = null,
    /// Remove was pressed: this plugin of the user's folder goes.
    remove: ?[]const u8 = null,
    /// The Plugins view asked for (#348): the sidebar's Plugins row.
    show_plugins: bool = false,
    /// A plugin's details are to be shown (#372): its id.
    details: ?[]const u8 = null,
};

/// Where the settings are shown: a tab (the default) or a window.
pub const Place = enum { tab, window };

/// Where a value comes from, as a row's subtitle says it.
pub fn sourceText(from: ?layers.Kind) []const u8 {
    return switch (from orelse return "Built in") {
        .shipped => "Shipped with swala",
        .machine => "Set for this machine",
        .user => "Set by you",
        .project => "Set by this folder",
    };
}

/// A row's subtitle (#372): where its value comes from, and its key
/// in config.json ("Set by you · tab_width").
/// The Folder tab (#345): "Set by this folder", else what's inherited;
/// the User tab notes a key the folder sets its own; on an untrusted
/// folder's tab a key that runs programs says why it's off (`gateOf`).
fn keyed(a: std.mem.Allocator, ctx: Context, key: []const u8) ![]const u8 {
    const from = fromOf(ctx.config.from, key);
    if (gateOf(ctx, key)) |why| return std.fmt.allocPrint(a, "{s} · {s}", .{ why, key });
    if (ctx.kind == .project) {
        if (from == .project) return std.fmt.allocPrint(a, "Set by this folder · {s}", .{key});
        const said = sourceText(from);
        return std.fmt.allocPrint(a, "Inherited: {c}{s} · {s}", .{ std.ascii.toLower(said[0]), said[1..], key });
    }
    const overridden = if (ctx.in_force) |c| c != ctx.config and fromOf(c.from, key) == .project else false;
    // First, so a narrow row's cut leaves it (#345 review).
    return std.fmt.allocPrint(a, "{s}{s} · {s}", .{ if (overridden) "This folder sets its own · " else "", sourceText(from), key });
}

/// A row's subtitle: on the User tab with `unset`, `plain` (what the
/// default is), but for the folder setting its own; else `keyed`'s.
fn defaultOr(a: std.mem.Allocator, ctx: Context, key: []const u8, unset: bool, plain: []const u8) ![]const u8 {
    const overridden = if (ctx.in_force) |c| c != ctx.config and fromOf(c.from, key) == .project else false;
    if (unset and ctx.kind == .user) return if (overridden) std.fmt.allocPrint(a, "This folder sets its own · {s}", .{plain}) else plain;
    return keyed(a, ctx, key);
}

/// Why `key` can't be set on this tab (#345): one that runs programs
/// (`config.isGated`) on an untrusted folder's; null: it can.
fn gateOf(ctx: Context, key: []const u8) ?[]const u8 {
    if (ctx.kind != .project or ctx.folder_trusted or !config.isGated(key)) return null;
    const set = if (ctx.in_force) |c| config.Config.contains(c.gated, key) else false;
    return if (set) "Set by this folder; off until you trust it" else "Runs programs: trust this folder to set it here";
}

/// A plugin setting's subtitle (#345): its description (else its key),
/// after why it's off, or on the Folder tab where its value comes from,
/// or on the User tab that the folder sets its own.
fn pluginSub(a: std.mem.Allocator, ctx: Context, st: *const plugin.Setting, gate: ?[]const u8) ![]const u8 {
    const what = if (st.description.len > 0) st.description else st.key;
    if (gate) |why| return std.fmt.allocPrint(a, "{s} · {s}", .{ why, what });
    if (ctx.kind == .project) {
        if (ctx.config.settingFrom(st) == .project) return std.fmt.allocPrint(a, "Set by this folder · {s}", .{what});
        const said = sourceText(ctx.config.settingFrom(st));
        return std.fmt.allocPrint(a, "Inherited: {c}{s} · {s}", .{ std.ascii.toLower(said[0]), said[1..], what });
    }
    const overridden = if (ctx.in_force) |c| c != ctx.config and c.settingFrom(st) == .project else false;
    return if (overridden) std.fmt.allocPrint(a, "This folder sets its own · {s}", .{what}) else st.description;
}

/// Where `key`'s value comes from, by its field in `config.From`.
fn fromOf(from: config.From, key: []const u8) ?layers.Kind {
    if (config.Options.chromeIndex(key)) |i| return from.chrome[i];
    inline for (@typeInfo(config.From).@"struct".field_names) |n| {
        if (comptime std.mem.eql(u8, n, "chrome")) continue;
        if (n.len == key.len) {
            var same = true;
            for (n, key) |x, y| if (x != (if (y == '.') '_' else y)) {
                same = false;
            };
            if (same) return @field(from, n);
        }
    }
    return null;
}

const styles = [_][]const u8{ "Follow the desktop", "Always light", "Always dark" };

/// The settings window: open or not, and what its rows keep between
/// frames.
/// A setting's row on the General page, for search (#344): its title
/// and its key in config.json.
const RowName = struct { title: []const u8, key: []const u8 };

/// The General page's sections (#344), in order, with their rows.
const Section = struct { title: []const u8, rows: []const RowName };

/// The window's pieces (#533), each a switch under Appearance.
const chrome_rows = blk: {
    const keys = config.Options.chrome_keys;
    var out: [keys.len]RowName = undefined;
    const titles = [_][]const u8{ "Activity bar", "Status bar", "Menu bar", "Tabs", "Layout buttons", "Customize layout button", "Editor title actions", "Explorer header tools", "Source control counts" };
    for (keys, titles, 0..) |k, t, i| out[i] = .{ .title = t, .key = k[1] };
    break :blk out;
};

/// A line height as written: to a tenth, within its bounds (#502).
fn tenths(x: f64) f64 {
    return std.math.clamp(@round(x * 10) / 10, 1, config.Options.max_line_height);
}
const sections = [_]Section{
    .{ .title = "Editor", .rows = &.{ .{ .title = "Font size", .key = "font_size" }, .{ .title = "Tab width", .key = "tab_width" }, .{ .title = "Line numbers", .key = "line_numbers" }, .{ .title = "Keymap", .key = "keymap_preset" }, .{ .title = "Show What's New after an update", .key = "release_notes.show_on_update" }, .{ .title = "Auto save", .key = "save.auto" } } },
    .{ .title = "Appearance", .rows = &([_]RowName{ .{ .title = "Theme", .key = "theme" }, .{ .title = "Style", .key = "theme" }, .{ .title = "High contrast theme", .key = "theme_high_contrast" }, .{ .title = "File icons", .key = "icon_set" }, .{ .title = "Interface font", .key = "ui_font" }, .{ .title = "Interface font size", .key = "ui_font_size" } } ++ chrome_rows) },
    .{ .title = "Font", .rows = &.{ .{ .title = "Editor font", .key = "font" }, .{ .title = "Show only monospaced fonts", .key = "font" }, .{ .title = "Fallback font", .key = "font" }, .{ .title = "Line height", .key = "line_height" } } },
    .{ .title = "Terminal", .rows = &.{ .{ .title = "Terminal font", .key = "terminal.font" }, .{ .title = "Terminal font size", .key = "terminal.font_size" }, .{ .title = "Terminal line height", .key = "terminal.line_height" }, .{ .title = "Default profile", .key = "terminal.default_profile" } } },
};

/// Whether a row titled `title`, for `key`, shows while searching `q`:
/// either holds it, any case; everything shows with no search.
fn hit(q: []const u8, title: []const u8, key: []const u8) bool {
    return q.len == 0 or std.ascii.findIgnoreCase(title, q) != null or std.ascii.findIgnoreCase(key, q) != null;
}

/// How many of section `k`'s rows match `q`.
fn found(q: []const u8, k: usize) usize {
    var n: usize = 0;
    for (sections[k].rows) |r| n += @intFromBool(hit(q, r.title, r.key));
    return n;
}

/// How many of plugin `p`'s settings match `q`; none for a plugin
/// turned off or without settings.
fn pluginFound(c: *const config.Config, p: *const plugin.Plugin, q: []const u8) usize {
    if (p.settings.properties.len == 0 or c.pluginOff(p)) return 0;
    var n: usize = 0;
    var buf: [256]u8 = undefined;
    for (p.settings.properties) |*st| {
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const title = settingTitle(fba.allocator(), st.key) catch st.key;
        n += @intFromBool(hit(q, title, st.key));
    }
    return n;
}

/// Where a sidebar row goes (#344): a section of the General page, the
/// Plugins page, a plugin's settings.
const Go = union(enum) { section: usize, shortcuts, plugins, plugin: *const plugin.Plugin };

/// A row of the sidebar.
const Entry = struct {
    label: []const u8,
    depth: usize = 0,
    node: zui.widgets.ListRow.Node = .leaf,
    go: Go,
    /// Its settings matching the search.
    found: usize = 0,
};

pub const Window = struct {
    /// The window, once asked for (`open`).
    id: ?zui.Ui.WindowId = null,
    /// The themes with both variants, by name, sorted; owned.
    themes: std.ArrayList([]const u8) = .empty,
    /// Each one's label (its title and author, #86), as `themes`; owned.
    labels: std.ArrayList([]const u8) = .empty,
    /// The Font and Fallback font fields' text (#267), and the font
    /// setting they were last set from.
    font: std.ArrayList(u8) = .empty,
    fallback: std.ArrayList(u8) = .empty,
    font_from: u64 = 0,
    /// The Terminal font field's text (#310), and the setting it was last
    /// set from.
    term_font: std.ArrayList(u8) = .empty,
    term_font_from: u64 = 1,
    /// The Interface font field's text (#366), and the setting it was
    /// last set from.
    ui_font: std.ArrayList(u8) = .empty,
    ui_font_from: u64 = 1,
    /// Show only monospaced fonts (#267).
    mono_only: bool = true,
    /// The tab shown with a folder open (#345): 0 User, 1 Folder.
    tab: usize = 0,
    /// The tab the fields' text was typed on: another tab's drafts are
    /// never written to this one's file.
    drafts_tab: usize = 0,
    /// The tab strip's id, when drawn last frame.
    strip: ?zui.Id = null,
    /// Why the last change wasn't saved; empty when it was.
    failed_buf: [160]u8 = undefined,
    failed: []const u8 = "",
    /// The page shown: 0 General, 1 Plugins (#100), 2 a plugin's
    /// settings (#268: `settings_of`), 3 Keyboard Shortcuts (#583).
    page: usize = 0,
    /// The Keyboard Shortcuts page's search, selection and recording.
    shortcuts: shortcuts_page.State = .{},
    /// The plugin whose settings page shows (#268), by id.
    settings_of_buf: [plugin.max_id]u8 = undefined,
    settings_of_len: usize = 0,
    /// The text rows' fields on that page, and the value each was set
    /// from.
    texts: std.ArrayList(Text) = .empty,
    /// The Plugins page's search, and how tall it was last frame.
    query: std.ArrayList(u8) = .empty,
    plugins_h: f32 = 0,
    /// A plugin's settings page's height last frame: what it scrolls.
    settings_h: f32 = 0,
    /// The General page's height last frame: what it scrolls.
    general_h: f32 = 0,
    /// The search over every setting (#344), above the sidebar and rows.
    search: std.ArrayList(u8) = .empty,
    /// Where each section's group started on the General page last
    /// frame, from the page's top; null: not drawn.
    section_y: [sections.len]?f32 = @splat(null),
    /// The section at the General page's top: the sidebar's selection.
    section_at: usize = 0,
    /// A section picked in the sidebar, scrolled to when the page draws.
    go_section: ?usize = null,
    /// The section picked, kept selected until the page is scrolled
    /// (one near the end can't scroll to the top), and where it scrolled.
    pin: ?usize = null,
    pin_y: f64 = 0,
    /// The General page's scroll, kept here as well as in the frame's
    /// state, which is per window: moved between a tab and a window of
    /// its own, the page opens where it was (#407).
    scroll_y: f64 = 0,
    /// Where the page was built last (`build`'s place), and this frame.
    scroll_place: ?Place = null,
    place_now: Place = .tab,
    /// The sidebar's Plugins row open, its plugins under it.
    plugins_open: bool = true,
    /// The sidebar's selected row.
    side_sel: usize = 0,
    /// Plugins picked in the sidebar: the Plugins view asked for (#348).
    want_plugins: bool = false,
    /// A plugin to install once confirmed: not reviewed, or from another
    /// source than the one installed.
    confirm_buf: [64]u8 = undefined,
    confirm_len: usize = 0,

    pub fn deinit(w: *Window, gpa: std.mem.Allocator) void {
        for (w.themes.items) |n| gpa.free(n);
        w.themes.deinit(gpa);
        w.fallback.deinit(gpa);
        w.term_font.deinit(gpa);
        w.ui_font.deinit(gpa);
        for (w.texts.items) |*t| t.buf.deinit(gpa);
        w.texts.deinit(gpa);
        for (w.labels.items) |n| gpa.free(n);
        w.labels.deinit(gpa);
        w.font.deinit(gpa);
        w.query.deinit(gpa);
        w.search.deinit(gpa);
        w.shortcuts.deinit(gpa);
        w.* = undefined;
    }

    /// Opens the window, unless it's open; the themes listed anew from
    /// `dirs` (each layer's `themes/`).
    // ponytail: an open window isn't raised (zui can't raise its own
    // windows yet: xdg-activation from the last input's serial).
    pub fn open(w: *Window, f: *zui.Ui.Frame, gpa: std.mem.Allocator, io: Io, dirs: []const Io.Dir) !void {
        if (w.id) |id| if (f.windowOpen(id)) return;
        try w.listThemes(gpa, io, dirs);
        w.failed = "";
        w.font_from = 0;
        w.id = try f.openWindow(.{ .title = "Settings", .width = 820, .height = 760, .limits = .{ .min_width = 400, .min_height = 300 } });
    }

    /// The names that have `<name>-light.json` and `<name>-dark.json` in
    /// any of `dirs`.
    pub fn listThemes(w: *Window, gpa: std.mem.Allocator, io: Io, dirs: []const Io.Dir) !void {
        for (w.themes.items) |n| gpa.free(n);
        w.themes.clearRetainingCapacity();
        for (dirs) |d| {
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                const name = std.mem.cutSuffix(u8, e.name, "-light.json") orelse continue;
                if (name.len == 0 or w.has(name)) continue;
                var buf: [std.fs.max_name_bytes]u8 = undefined;
                const dark = std.fmt.bufPrint(&buf, "{s}-dark.json", .{name}) catch continue;
                const both = for (dirs) |d2| {
                    if (d2.statFile(io, dark, .{})) |_| break true else |_| {}
                } else false;
                if (!both) continue;
                const owned = try gpa.dupe(u8, name);
                w.themes.append(gpa, owned) catch |err| {
                    gpa.free(owned);
                    return err;
                };
            }
        }
        std.mem.sort([]const u8, w.themes.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (w.labels.items) |n| gpa.free(n);
        w.labels.clearRetainingCapacity();
        try w.labels.ensureTotalCapacity(gpa, w.themes.items.len);
        for (w.themes.items) |name| w.labels.appendAssumeCapacity(try labelOf(gpa, io, dirs, name));
    }

    /// The themes to pick from, as config.json's `theme` names them and as
    /// shown: Default, the layers' by title and author (`listThemes`),
    /// the enabled plugins' (#86) with their plugin; `current` the one
    /// `c.theme` names, if listed. In `a`.
    pub fn themeList(w: *const Window, a: std.mem.Allocator, c: *const config.Config) !ThemeList {
        var values: std.ArrayList([]const u8) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        try values.append(a, "default");
        try names.append(a, "Default");
        try values.appendSlice(a, w.themes.items);
        try names.appendSlice(a, if (w.labels.items.len == w.themes.items.len) w.labels.items else w.themes.items);
        for (c.enabled) |p| for (p.themes) |t| {
            try values.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ p.id, t.name }));
            try names.append(a, if (p.authors.len > 0)
                try std.fmt.allocPrint(a, "{s} ({s}, by {s})", .{ t.title, p.name, p.authors[0] })
            else
                try std.fmt.allocPrint(a, "{s} ({s})", .{ t.title, p.name }));
        };
        var current: ?usize = null;
        if (themeChoice(c.theme).name) |n| for (values.items, 0..) |v, i| {
            if (std.mem.eql(u8, v, n)) current = i;
        };
        return .{ .values = values.items, .names = names.items, .current = current };
    }

    /// A theme's label: the `title` and `author` its light file gives
    /// (lines of text that draw as they read), else its name.
    fn labelOf(gpa: std.mem.Allocator, io: Io, dirs: []const Io.Dir, name: []const u8) ![]const u8 {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = try std.fmt.allocPrint(a, "{s}-light.json", .{name});
        const text = for (dirs) |d| {
            break d.readFileAlloc(io, file, a, .limited(1 << 20)) catch continue;
        } else return gpa.dupe(u8, name);
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return gpa.dupe(u8, name);
        if (root != .object) return gpa.dupe(u8, name);
        const line = struct {
            fn of(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
                const v = o.get(k) orelse return null;
                return if (v == .string and v.string.len > 0 and v.string.len <= 128 and plugin.shown(v.string)) v.string else null;
            }
        };
        const title = line.of(root.object, "title") orelse name;
        return if (line.of(root.object, "author")) |by| std.fmt.allocPrint(gpa, "{s} (by {s})", .{ title, by }) else gpa.dupe(u8, title);
    }

    /// The sidebar's rows (#344): the sections, then Plugins and each
    /// plugin with settings under it (while open); while searching, those
    /// with a match, each with its count. In `a`.
    /// `all`: the plugins listed though Plugins is folded (the narrow
    /// dropdown has no fold, #353 review).
    fn sideEntries(w: *const Window, a: std.mem.Allocator, ctx: Context, q: []const u8, all: bool) ![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        for (sections, 0..) |sec, k| {
            const n = found(q, k);
            if (q.len > 0 and n == 0) continue;
            try out.append(a, .{ .label = if (q.len > 0) try std.fmt.allocPrint(a, "{s} ({d})", .{ sec.title, n }) else sec.title, .go = .{ .section = k }, .found = if (q.len > 0) n else 0 });
        }
        // Its own page and search (#583), found by its name.
        if (ctx.keymap != null and (q.len == 0 or hit(q, "Keyboard Shortcuts", "keymap keybindings"))) try out.append(a, .{ .label = "Keyboard Shortcuts", .go = .shortcuts });
        const pp = ctx.plugins orelse return out.items;
        var kids: std.ArrayList(Entry) = .empty;
        var total: usize = 0;
        for (pp.installed) |*p| {
            if (p.settings.properties.len == 0 or ctx.config.pluginOff(p)) continue;
            const n = pluginFound(ctx.config, p, q);
            if (q.len > 0 and n == 0) continue;
            total += n;
            try kids.append(a, .{ .label = if (q.len > 0) try std.fmt.allocPrint(a, "{s} ({d})", .{ p.settings.title, n }) else p.settings.title, .depth = 1, .go = .{ .plugin = p }, .found = if (q.len > 0) n else 0 });
        }
        if (q.len > 0 and total == 0) return out.items;
        const unfolded = w.plugins_open or q.len > 0 or all;
        try out.append(a, .{
            .label = if (q.len > 0) try std.fmt.allocPrint(a, "Plugins ({d})", .{total}) else "Plugins",
            .node = if (kids.items.len == 0) .leaf else if (unfolded) .open else .closed,
            .go = .plugins,
        });
        if (unfolded) try out.appendSlice(a, kids.items);
        return out.items;
    }

    /// The sidebar row for what shows: the section at the General page's
    /// top, Plugins, or the plugin whose settings show.
    fn shownEntry(w: *const Window, ctx: Context, list: []const Entry, q: []const u8) ?usize {
        _ = ctx;
        const general = q.len > 0 or w.page == 0;
        for (list, 0..) |e, i| switch (e.go) {
            .section => |k| if (general and k == w.section_at) return i,
            .shortcuts => if (q.len == 0 and w.page == 3) return i,
            .plugins => {},
            .plugin => |p| if (!general and w.page == 2 and std.mem.eql(u8, p.id, w.settings_of_buf[0..w.settings_of_len])) return i,
        };
        return if (list.len > 0) 0 else null;
    }

    /// The sidebar, a tree list "Settings sections"; where a row picked
    /// goes.
    fn sidebar(w: *Window, f: *zui.Ui.Frame, ctx: Context, rect: zui.DrawList.Rect, list: []const Entry, now: ?usize) !?Go {
        w.side_sel = now orelse 0;
        var l = try zui.widgets.beginList(f, @src(), rect, list.len, &w.side_sel, .{ .label = "Settings sections", .tree = true, .none_selected = now == null });
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            const e = list[row.index];
            f.semantics.nodes.items[row.node].label = e.label;
            const content = try row.disclosure(e.depth, e.node);
            var inset = @round(4 * f.scale);
            // #372: a plugin's icon before its name, its fallback when none.
            if (e.go == .plugin) {
                const p = e.go.plugin;
                const side = @round(16 * f.scale);
                const loaded = if (ctx.icons) |c| c.installed(ctx.gpa, ctx.io, p) else null;
                try plugin_icon.draw(f, .{ .x = content.x + inset, .y = content.y + @round((content.h - side) / 2), .w = side, .h = side }, loaded, plugin_icon.fallbackOf(p));
                inset += side + @round(6 * f.scale);
            }
            try zui.widgets.label(f, .{ .x = content.x + inset, .y = content.y, .w = @max(0, content.w - inset), .h = content.h }, e.label, .{});
        }
        const r = try l.end();
        // Plugins opened and closed: its arrow, Right, Left.
        if (r.toggle) |i| if (i < list.len and list[i].go == .plugins) {
            w.plugins_open = !w.plugins_open;
            return null;
        };
        if (r.expand) |i| if (i < list.len and list[i].go == .plugins) {
            w.plugins_open = true;
        };
        if (r.collapse) |i| if (i < list.len and list[i].go == .plugins) {
            w.plugins_open = false;
        };
        if ((r.changed or r.pressed != null or r.activated != null) and w.side_sel < list.len) return list[w.side_sel].go;
        return null;
    }

    /// Shows plugin `id`'s settings page (#348: from its details tab).
    pub fn openPluginSettings(w: *Window, id: []const u8) void {
        const n = @min(id.len, w.settings_of_buf.len);
        @memcpy(w.settings_of_buf[0..n], id[0..n]);
        w.settings_of_len = n;
        w.page = 2;
        for (w.texts.items) |*t| t.from = 0; // read again
        w.search.clearRetainingCapacity();
    }

    /// Shows what a sidebar row names; a plugin's page or the Plugins
    /// page ends the search.
    fn go(w: *Window, g: Go) void {
        switch (g) {
            .section => |k| {
                w.page = 0;
                w.go_section = k;
            },
            .shortcuts => {
                w.page = 3;
                w.search.clearRetainingCapacity(); // its own search
            },
            .plugins => w.want_plugins = true,
            .plugin => |p| {
                const n = @min(p.id.len, w.settings_of_buf.len);
                @memcpy(w.settings_of_buf[0..n], p.id[0..n]);
                w.settings_of_len = n;
                w.page = 2;
                for (w.texts.items) |*t| t.from = 0; // read again
                w.search.clearRetainingCapacity();
            },
        }
    }

    fn has(w: *const Window, name: []const u8) bool {
        for (w.themes.items) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    /// A frame of the window.
    /// A frame of the settings window: a title bar with its close button
    /// where swala draws the window's frame (#123), the rows under it.
    pub fn buildWindow(w: *Window, f: *zui.Ui.Frame, ctx: Context) !Outcome {
        // A close (its button, the desktop's) closes it at once, though
        // swala asks for the main window (unsaved changes): there's
        // nothing to save here. After the rows, so a value confirmed in
        // the same frame (Enter in the font field) is written first.
        defer if (f.close_requested) f.closeWindow();
        f.title = "Settings";
        var area = f.client;
        if (f.window.decorations == .client and !f.window.state.fullscreen) {
            const h = @min(area.h, zui.widgets.titleBarHeight(f));
            try zui.widgets.titleBar(f, @src(), .{ .x = area.x, .y = area.y, .w = area.w, .h = h }, "Settings", .{});
            area.y += h;
            area.h -= h;
        }
        const out = try w.build(f, area, ctx, .window);
        if (out.move) f.closeWindow();
        return out;
    }

    /// The rows in `area`, as a tab or in the window; a button at the
    /// top moves them to the other place.
    pub fn build(w: *Window, f: *zui.Ui.Frame, area: zui.DrawList.Rect, given: Context, place: Place) !Outcome {
        const ws = zui.widgets;
        const a = f.arena;
        var out: Outcome = .{};
        w.place_now = place;
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        const gap = @round(f.theme.spacing.lg * s);
        var y = area.y + pad;
        // The tab this frame started on (#345): what it shows and writes,
        // though a tab picked in it shows from the next.
        if (given.folder == null) w.tab = 0;
        if (w.tab != w.drafts_tab) {
            w.drafts_tab = w.tab;
            w.font_from = 0;
            w.term_font_from = 1;
            w.ui_font_from = 1;
            for (w.texts.items) |*x| x.of = 0;
        }
        var ctx = given;
        ctx.in_force = given.config;
        if (w.tab == 1) {
            ctx.kind = .project;
            ctx.user_broken = given.folder_broken;
        } else if (given.user_config) |u| ctx.config = u;
        const locked = ctx.user_broken or (ctx.kind == .user and ctx.user_path == null);
        var tab = w.tab;
        defer w.tab = tab;
        try f.draw(.{ .rect = .{ .bounds = area, .color = f.theme.colors.background } });
        try f.draw(.{ .push_clip = area });
        defer f.draw(.pop_clip) catch {};
        const full = @max(0, area.w - 2 * pad);
        // The search over every setting (#344), and the move button.
        // ponytail: rows scrolled up under them still take their clicks
        // (zui registers a widget's whole rect, not the part its scroll
        // shows: forinda/z-ui#831); fixed with that zui release.
        {
            const move = if (place == .tab) "Move into New Window" else "Move into Main Window";
            const bw = @min(full, @ceil(zui.text.width(f.faces, move, f.theme.text_sizes.body * s)) + 2 * @round(f.theme.spacing.lg * s));
            const bh = ws.controlHeight(f);
            if (try ws.button(f, @src(), .{ .x = area.x + pad + full - bw, .y = y, .w = bw, .h = bh }, move, .{})) out.move = true;
            // #372: the user's config.json, made when there's none (the
            // app does); not while it can't be read (said below, with
            // its own button) or there's no home for it. With a folder
            // open, in the tab row (#345 review): it opens the tab's file.
            const open_label = "Open config.json";
            const ow = if (locked or given.folder != null) 0 else @ceil(zui.text.width(f.faces, open_label, f.theme.text_sizes.body * s)) + 2 * gap;
            const shows = ow > 0 and full - bw - ow - 2 * gap > @round(160 * s);
            if (shows and try ws.button(f, @src(), .{ .x = area.x + pad + full - bw - gap - ow, .y = y, .w = ow, .h = bh }, open_label, .{ .variant = .flat })) out.open_file = true;
            const sw = full - bw - gap - (if (shows) ow + gap else 0);
            if (sw > 0) {
                const r = try ws.searchField(f, @src(), .{ .x = area.x + pad, .y = y, .w = sw, .h = bh }, ctx.gpa, &w.search, .{ .label = "Search settings", .placeholder = "Search settings" });
                // The tabs gone from under the focus (the folder
                // closed): the search takes it (#345 review).
                if (given.folder == null) if (w.strip) |id| if (f.input) |inp| if (inp.focused == id) f.focus(r.id);
            }
            y += bh + gap;
        }
        // User | Folder (#345): which settings the page shows and
        // changes, with a folder open; the tab's file to open at the
        // row's end.
        const panel = f.id(@src(), 0);
        const tabbed = given.folder != null;
        w.strip = null;
        if (tabbed) {
            const strip_src = @src();
            w.strip = f.id(strip_src, 0);
            const th = ws.controlHeight(f);
            const open_label = if (ctx.kind == .project) "Open .swala/config.json" else "Open config.json";
            const ow = if (locked) 0 else @ceil(zui.text.width(f.faces, open_label, f.theme.text_sizes.body * s)) + 2 * gap;
            const tw = @max(0, full - ow - gap);
            if (try ws.tabs(f, strip_src, .{ .x = area.x + pad, .y = y, .w = tw, .h = th }, &.{ "User", "Folder" }, &tab, .{ .label = "Settings for", .panel = panel })) w.failed = "";
            try f.beginNode(.{ .id = panel, .role = .tab_panel, .label = if (ctx.kind == .project) "Folder settings" else "User settings", .bounds = .{ .x = area.x, .y = y + th, .w = area.w, .h = @max(0, area.y + area.h - y - th) } });
            if (ow > 0 and try ws.button(f, @src(), .{ .x = area.x + pad + full - ow, .y = y, .w = ow, .h = th }, open_label, .{ .variant = .flat })) {
                if (ctx.kind == .project) out.open_folder_file = true else out.open_file = true;
            }
            y += th + gap;
        }
        defer if (tabbed) f.endNode();
        var q = std.mem.trim(u8, w.search.items, " ");
        // A write that failed, said on every page.
        if (w.failed.len > 0) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = area.x + pad, .y = y, .w = full, .h = 0 }, "Not saved", w.failed, .{ .style = .flat });
            y += try g.end() + gap;
        }
        // The sections (#344): a tree beside the rows, or a dropdown
        // above them in a narrow window.
        const narrow = area.w < @round(600 * s);
        const side = try w.sideEntries(a, ctx, q, narrow);
        const current = w.shownEntry(ctx, side, q);
        var body: zui.DrawList.Rect = .{ .x = area.x, .y = y, .w = area.w, .h = @max(0, area.y + area.h - y) };
        if (!narrow) {
            const side_w = @round(180 * s);
            const side_r: zui.DrawList.Rect = .{ .x = area.x + pad, .y = y, .w = side_w, .h = @max(0, body.h - pad) };
            if (try w.sidebar(f, ctx, side_r, side, current)) |g| w.go(g);
            body.x = side_r.x + side_w + gap;
            body.w = @max(0, area.x + area.w - body.x);
        }
        const width = @max(0, @min(body.w - 2 * pad, @round(600 * s)));
        const x = if (narrow) body.x + @round((body.w - width) / 2) else body.x + pad;
        if (narrow and side.len > 0) {
            const names = try a.alloc([]const u8, side.len);
            for (side, names) |e, *n| n.* = e.label;
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "", "", .{});
            var k = current orelse 0;
            if (try g.comboRow(@src(), "Section", names, &k, .{}) and k < side.len) w.go(side[k].go);
            y += try g.end() + gap;
        }
        // A plugin's page picked ended the search: its page shows now
        // (#353 review).
        q = std.mem.trim(u8, w.search.items, " ");
        // While searching: how many settings match.
        if (q.len > 0) {
            var n: usize = 0;
            for (side) |e| n += e.found;
            const lh = ws.controlHeight(f);
            const said = if (n == 0) "No settings found" else if (n == 1) "1 setting found" else try std.fmt.allocPrint(a, "{d} settings found", .{n});
            const r: zui.DrawList.Rect = .{ .x = x, .y = y, .w = width, .h = lh };
            try f.describe(.{ .role = .status, .label = said, .bounds = r });
            try ws.label(f, r, said, .{ .color = f.theme.colors.text_muted });
            y += lh;
        }
        const view: zui.DrawList.Rect = .{ .x = body.x, .y = y, .w = body.w, .h = @max(0, area.y + area.h - y) };
        if (w.want_plugins) {
            w.want_plugins = false;
            out.show_plugins = true;
        }
        if (q.len == 0 and w.page == 3) if (ctx.keymap) |km| {
            try w.shortcutsPage(f, ctx, km, view, x, width, locked, &out);
            return out;
        };
        // Off the page: a recording there ends, the keymap's keys back
        // (#593 review).
        w.shortcuts.cancel();
        if (q.len == 0 and w.page == 2) if (ctx.plugins) |pp| {
            for (pp.installed) |*p| if (std.mem.eql(u8, p.id, w.settings_of_buf[0..w.settings_of_len])) {
                try w.pluginSettingsPage(f, ctx, p, view, x, width, locked, &out);
                return out;
            };
        };
        w.page = 0; // none, or gone (removed, rescanned)
        try w.generalPage(f, ctx, view, x, width, locked, q, &out);
        return out;
    }

    /// Opens the Keyboard Shortcuts page (#583: `open_keyboard_shortcuts`).
    pub fn showShortcuts(w: *Window) void {
        w.page = 3;
        w.search.clearRetainingCapacity();
        w.shortcuts.focus_search = true;
    }

    /// The Keyboard Shortcuts page (#583), its changes written to the
    /// user's keymap.json.
    fn shortcutsPage(w: *Window, f: *zui.Ui.Frame, ctx: Context, km: *const keymap.Keymap, view: zui.DrawList.Rect, x: f32, width: f32, locked: bool, out: *Outcome) !void {
        const pad = @round(f.theme.spacing.xl * f.scale);
        const rect: zui.DrawList.Rect = .{ .x = x, .y = view.y, .w = width, .h = @max(0, view.h - pad) };
        _ = locked; // config.json's state: keymap.json has its own
        const locked_why: ?[]const u8 = if (ctx.kind == .project)
            "keys are set for you, on the User tab"
        else if (ctx.user_path == null)
            "there's no folder for your settings"
        else if (km.user_broken)
            "your keymap.json can't be read; fix it by hand first"
        else
            null;
        const asked = try shortcuts_page.build(&w.shortcuts, f, .{ .gpa = ctx.gpa, .keymap = km, .locked = locked_why }, rect);
        if (asked.n == 0) return;
        // A change's edits together: one write, all or nothing.
        keymap_file.write(ctx.gpa, ctx.io, ctx.user_path, asked.writes[0..asked.n]) catch |e| {
            w.shortcuts.sayFailed("Not saved: keymap.json couldn't be written ({t}).", .{e});
            return;
        };
        out.keymap_wrote = true;
    }

    /// The General page: every section's rows, those matching `q` while
    /// searching, plugins' settings after them; scrolled.
    fn generalPage(w: *Window, f: *zui.Ui.Frame, ctx: Context, view: zui.DrawList.Rect, x: f32, width: f32, locked: bool, q: []const u8, out_: *Outcome) !void {
        const ws = zui.widgets;
        const c = ctx.config;
        const a = f.arena;
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        const gap = @round(f.theme.spacing.lg * s);
        var out = out_.*;
        defer out_.* = out;
        // Scrolled as the Plugins page is: rows past the window's height
        // reachable.
        const sid = f.id(@src(), 0);
        const sc = try f.state(zui.Scroll, sid);
        const bar = @round(8 * s);
        const bounds: zui.Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = w.general_h, .step = @round(48 * s), .bar = bar };
        // A section picked: scrolled to (once the page has drawn it).
        const jumped = w.go_section;
        if (w.scroll_place != w.place_now) {
            sc.y = w.scroll_y;
            w.scroll_place = w.place_now;
        }
        if (jumped) |k| if (w.section_y[k]) |sy| {
            sc.y = sy;
            w.go_section = null;
        };
        try sc.update(f, sid, bounds);
        if (jumped != null and w.go_section == null) {
            w.pin = jumped;
            w.pin_y = sc.y;
        } else if (w.pin != null and sc.y != w.pin_y) w.pin = null;
        w.scroll_y = sc.y;
        try sc.begin(f, view);
        const top = view.y - @as(f32, @floatCast(sc.y));
        var y = top;
        w.section_y = @splat(null);

        if (ctx.user_broken and ctx.kind == .project) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "This folder's .swala/config.json can't be read", "swala won't write over it: fix it, then change settings here.", .{ .style = .flat });
            if (try g.actionRow(@src(), "Open .swala/config.json", .{ .end_icon = zui.icons.lucide.chevron_right })) out.open_folder_file = true;
            y += try g.end() + gap;
        } else if (ctx.user_broken) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Your config.json can't be read", "swala won't write over it: fix it, then change settings here.", .{ .style = .flat });
            if (try g.actionRow(@src(), "Open config.json", .{ .end_icon = zui.icons.lucide.chevron_right })) out.open_file = true;
            y += try g.end() + gap;
        } else if (ctx.user_path == null and ctx.kind == .user) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "No home folder", "Settings can't be saved without $HOME or $XDG_CONFIG_HOME.", .{ .style = .flat });
            y += try g.end() + gap;
        }

        // Editor.
        if (found(q, 0) > 0) {
            w.section_y[0] = y - top;
            var ed = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Editor", "", .{ .style = .flat });
            var size: f64 = c.options.font_size;
            if (hit(q, "Font size", "font_size") and try ed.spinRow(@src(), "Font size", &size, .{ .min = config.Options.min_font_size, .max = config.Options.max_font_size }, .{ .subtitle = try keyed(a, ctx, "font_size"), .disabled = locked }))
                out.wrote = w.write(ctx, "font_size", try std.fmt.allocPrint(a, "{d}", .{std.math.clamp(@round(size), config.Options.min_font_size, config.Options.max_font_size)})) or out.wrote;
            var tab: f64 = @floatFromInt(c.options.tab_width);
            if (hit(q, "Tab width", "tab_width") and try ed.spinRow(@src(), "Tab width", &tab, .{ .min = 1, .max = 16 }, .{ .subtitle = try keyed(a, ctx, "tab_width"), .disabled = locked }))
                out.wrote = w.write(ctx, "tab_width", try std.fmt.allocPrint(a, "{d}", .{@as(u8, @intFromFloat(std.math.clamp(@round(tab), 1, 16)))})) or out.wrote;
            var lines = c.options.line_numbers;
            if (hit(q, "Line numbers", "line_numbers") and try ed.switchRow(@src(), "Line numbers", &lines, .{ .subtitle = try keyed(a, ctx, "line_numbers"), .disabled = locked }))
                out.wrote = w.write(ctx, "line_numbers", if (lines) "true" else "false") or out.wrote;
            // Keys (#143): which editor's keys swala starts from.
            const presets = [_][]const u8{ "VS Code", "JetBrains", "Sublime Text" };
            var preset: usize = @backingInt(c.keymap_preset);
            if (hit(q, "Keymap", "keymap_preset") and try ed.comboRow(@src(), "Keymap", &presets, &preset, .{ .subtitle = try keyed(a, ctx, "keymap_preset"), .disabled = locked }))
                out.wrote = w.write(ctx, "keymap_preset", try std.fmt.allocPrint(a, "\"{t}\"", .{@as(config.KeymapPreset, @fromBackingInt(@intCast(preset)))})) or out.wrote;

            if (c.from.keymap_preset == ctx.kind and !locked and hit(q, "Keymap", "keymap_preset") and try ed.buttonRow(@src(), "Reset keymap", .{}))
                out.wrote = w.write(ctx, "keymap_preset", null) or out.wrote;
            if (c.from.font_size == ctx.kind and !locked and hit(q, "Font size", "font_size") and try ed.buttonRow(@src(), "Reset font size", .{}))
                out.wrote = w.write(ctx, "font_size", null) or out.wrote;
            if (c.from.tab_width == ctx.kind and !locked and hit(q, "Tab width", "tab_width") and try ed.buttonRow(@src(), "Reset tab width", .{}))
                out.wrote = w.write(ctx, "tab_width", null) or out.wrote;
            if (c.from.line_numbers == ctx.kind and !locked and hit(q, "Line numbers", "line_numbers") and try ed.buttonRow(@src(), "Reset line numbers", .{}))
                out.wrote = w.write(ctx, "line_numbers", null) or out.wrote;
            // What's New after an update (#586).
            var notes = c.options.release_notes_show_on_update;
            if (hit(q, "Show What's New after an update", "release_notes.show_on_update") and try ed.switchRow(@src(), "Show What's New after an update", &notes, .{ .subtitle = try keyed(a, ctx, "release_notes.show_on_update"), .disabled = locked }))
                out.wrote = w.write(ctx, "release_notes.show_on_update", if (notes) "true" else "false") or out.wrote;
            // Auto save (#637), its delay shown for after_delay.
            const auto_names = [_][]const u8{ "Off", "After a delay", "When the editor loses focus", "When the window loses focus" };
            var auto: usize = @backingInt(c.options.save_auto);
            if (hit(q, "Auto save", "save.auto") and try ed.comboRow(@src(), "Auto save", &auto_names, &auto, .{ .subtitle = try keyed(a, ctx, "save.auto"), .disabled = locked }))
                out.wrote = w.write(ctx, "save.auto", try std.fmt.allocPrint(a, "\"{t}\"", .{@as(config.AutoSave, @fromBackingInt(@intCast(auto)))})) or out.wrote;
            var delay: f64 = @floatFromInt(c.options.save_auto_delay_ms);
            if (c.options.save_auto == .after_delay and hit(q, "Auto save delay", "save.auto_delay_ms") and try ed.spinRow(@src(), "Auto save delay (ms)", &delay, .{ .min = config.Options.min_auto_delay_ms, .max = config.Options.max_auto_delay_ms }, .{ .subtitle = try keyed(a, ctx, "save.auto_delay_ms"), .disabled = locked }))
                out.wrote = w.write(ctx, "save.auto_delay_ms", try std.fmt.allocPrint(a, "{d}", .{@as(u32, @intFromFloat(std.math.clamp(@round(delay), config.Options.min_auto_delay_ms, config.Options.max_auto_delay_ms)))})) or out.wrote;
            if (c.from.save_auto == ctx.kind and !locked and hit(q, "Auto save", "save.auto") and try ed.buttonRow(@src(), "Reset auto save", .{}))
                out.wrote = w.write(ctx, "save.auto", null) or out.wrote;
            y += try ed.end() + gap;
        }

        // Appearance: the theme, and which of its variants shows.
        if (found(q, 1) > 0) {
            w.section_y[1] = y - top;
            var look = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Appearance", "", .{ .style = .flat });
            const choice = themeChoice(c.theme);
            const listed_themes = try w.themeList(a, c);
            const values = listed_themes.values;
            var names: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(listed_themes.names));
            const listed = values.len;
            const picked = listed_themes.current orelse listed;
            // A theme the window doesn't list (a pair picked by hand, one
            // file for both) shows as it's written; a plugin's no plugin
            // gives, as missing.
            if (picked == listed) try names.append(a, if (choice.name) |n|
                (if (std.mem.indexOfScalar(u8, n, ':') != null) try std.fmt.allocPrint(a, "{s} (missing)", .{n}) else n)
            else
                try std.fmt.allocPrint(a, "{s} / {s}", .{ c.theme.light, c.theme.dark }));
            const theme_sub = try keyed(a, ctx, "theme");
            var now = picked;
            if (hit(q, "Theme", "theme") and try look.comboRow(@src(), "Theme", names.items, &now, .{ .subtitle = theme_sub, .disabled = locked }) and now < listed) {
                const name = values[now];
                out.wrote = w.write(ctx, "theme", try themeValue(a, name, if (choice.name != null) choice.style else .follow)) or out.wrote;
            }
            var style: usize = @backingInt(choice.style);
            if (hit(q, "Style", "theme") and try look.comboRow(@src(), "Style", &styles, &style, .{ .subtitle = "Light, dark, or as the desktop says", .disabled = locked or choice.name == null }) and choice.name != null)
                out.wrote = w.write(ctx, "theme", try themeValue(a, choice.name.?, @fromBackingInt(@intCast(style)))) or out.wrote;
            if (c.from.theme == ctx.kind and !locked and hit(q, "Theme", "theme") and try look.buttonRow(@src(), "Reset theme", .{}))
                out.wrote = w.write(ctx, "theme", null) or out.wrote;
            // The theme while the desktop asks for high contrast (#269): none,
            // the theme raised; else one of the themes, with its light and
            // dark variants following the desktop as the theme's do.
            if (hit(q, "High contrast theme", "theme_high_contrast")) {
                var hc_names: std.ArrayList([]const u8) = .empty;
                try hc_names.append(a, "Raise the current theme");
                try hc_names.appendSlice(a, names.items[0..listed]);
                var hc_now: usize = 0;
                if (c.theme_high_contrast) |t| {
                    hc_now = hc_names.items.len;
                    if (themeChoice(t).name) |n| for (values, 0..) |v, i| {
                        if (std.mem.eql(u8, v, n)) hc_now = i + 1;
                    };
                    if (hc_now == hc_names.items.len) try hc_names.append(a, try std.fmt.allocPrint(a, "{s} / {s}", .{ t.light, t.dark }));
                }
                var hc_pick = hc_now;
                if (try look.comboRow(@src(), "High contrast theme", hc_names.items, &hc_pick, .{ .subtitle = try keyed(a, ctx, "theme_high_contrast"), .disabled = locked }) and hc_pick != hc_now and hc_pick <= values.len)
                    // "Raise" written as null: a lower layer's theme doesn't
                    // come back; Reset takes the key out.
                    out.wrote = w.write(ctx, "theme_high_contrast", if (hc_pick == 0) "null" else try themeValue(a, values[hc_pick - 1], .follow)) or out.wrote;
                if (c.from.theme_high_contrast == ctx.kind and !locked and try look.buttonRow(@src(), "Reset high contrast theme", .{}))
                    out.wrote = w.write(ctx, "theme_high_contrast", null) or out.wrote;
            }
            // File icons: swala's own, or an enabled plugin's set (#103).
            var sets: std.ArrayList([]const u8) = .empty;
            var set_names: std.ArrayList([]const u8) = .empty;
            try sets.append(a, "");
            try set_names.append(a, "Swala");
            for (c.enabled) |p| for (p.icon_sets) |t| {
                try sets.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ p.id, t.name }));
                try set_names.append(a, if (p.authors.len > 0)
                    try std.fmt.allocPrint(a, "{s} ({s}, by {s})", .{ t.title, p.name, p.authors[0] })
                else
                    try std.fmt.allocPrint(a, "{s} ({s})", .{ t.title, p.name }));
            };
            const sets_listed = sets.items.len;
            var set_now: usize = sets_listed;
            for (sets.items, 0..) |v, i| if (std.mem.eql(u8, v, c.icon_set) or (i > 0 and std.mem.endsWith(u8, v, c.icon_set) and v[v.len - c.icon_set.len - 1] == ':')) {
                set_now = i;
                break;
            };
            if (set_now == sets_listed) try set_names.append(a, try std.fmt.allocPrint(a, "{s} (missing)", .{c.icon_set}));
            if (hit(q, "File icons", "icon_set") and try look.comboRow(@src(), "File icons", set_names.items, &set_now, .{ .subtitle = try keyed(a, ctx, "icon_set"), .disabled = locked }) and set_now < sets_listed)
                out.wrote = w.write(ctx, "icon_set", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(sets.items[set_now], .{})})) or out.wrote;
            if (c.from.icon_set == ctx.kind and !locked and hit(q, "File icons", "icon_set") and try look.buttonRow(@src(), "Reset file icons", .{}))
                out.wrote = w.write(ctx, "icon_set", null) or out.wrote;
            // The interface's font (#366), here where it's looked for
            // (#399): the bundled Inter unless set.
            const inter = "Inter (default)";
            const ui_hash = if (c.ui_font) |t| std.hash.Wyhash.hash(0, t) else 0;
            if (ui_hash != w.ui_font_from) {
                w.ui_font.clearRetainingCapacity();
                try w.ui_font.appendSlice(ctx.gpa, c.ui_font orelse inter);
                w.ui_font_from = ui_hash;
            }
            if (hit(q, "Interface font", "ui_font")) {
                var faces: std.ArrayList([]const u8) = .empty;
                try faces.append(a, inter);
                for (ctx.fonts) |fam| try faces.append(a, fam.name);
                const ui_sub = try defaultOr(a, ctx, "ui_font", c.ui_font == null, "The bundled Inter, for menus, panels and dialogs");
                const uf = try look.comboboxRow(@src(), "Interface font", ctx.gpa, &w.ui_font, faces.items, .{ .subtitle = ui_sub, .disabled = locked }, .{ .allow_custom = true });
                if (uf.changes.len > 0 and !locked) {
                    const v = std.mem.trim(u8, w.ui_font.items, " ");
                    if (v.len == 0 or std.mem.eql(u8, v, inter)) {
                        out.wrote = w.write(ctx, "ui_font", "null") or out.wrote;
                    } else out.wrote = w.write(ctx, "ui_font", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(v, .{})})) or out.wrote;
                    w.ui_font_from = 1;
                }
            }
            var ui_size: f64 = c.options.ui_font_size orelse 14;
            const ui_size_sub = try defaultOr(a, ctx, "ui_font_size", c.options.ui_font_size == null, "Default");
            if (hit(q, "Interface font size", "ui_font_size") and try look.spinRow(@src(), "Interface font size", &ui_size, .{ .min = config.Options.min_font_size, .max = config.Options.max_font_size }, .{ .subtitle = ui_size_sub, .disabled = locked }))
                out.wrote = w.write(ctx, "ui_font_size", try std.fmt.allocPrint(a, "{d}", .{std.math.clamp(@round(ui_size), config.Options.min_font_size, config.Options.max_font_size)})) or out.wrote;
            if (c.from.ui_font == ctx.kind and !locked and hit(q, "Interface font", "ui_font") and try look.buttonRow(@src(), "Reset interface font", .{}))
                out.wrote = w.write(ctx, "ui_font", null) or out.wrote;
            if (c.from.ui_font_size == ctx.kind and !locked and hit(q, "Interface font size", "ui_font_size") and try look.buttonRow(@src(), "Reset interface font size", .{}))
                out.wrote = w.write(ctx, "ui_font_size", null) or out.wrote;
            // The window's pieces (#533).
            for (chrome_rows, 0..) |row, i| {
                if (!hit(q, row.title, row.key)) continue;
                var on = c.options.chromeAt(i);
                if (try look.switchRow(@src(), row.title, &on, .{ .key = i, .subtitle = try keyed(a, ctx, row.key), .disabled = locked }))
                    out.wrote = w.write(ctx, row.key, if (on) "true" else "false") or out.wrote;
                if (c.from.chrome[i] == ctx.kind and !locked and try look.buttonRow(@src(), try std.fmt.allocPrint(a, "Reset {c}{s}", .{ std.ascii.toLower(row.title[0]), row.title[1..] }), .{ .key = i }))
                    out.wrote = w.write(ctx, row.key, null) or out.wrote;
            }
            y += try look.end() + gap;
        }

        // Font (#267): the family and a fallback, from those installed.
        const parts = fontParts(c.font);
        const font_hash = std.hash.Wyhash.hash(0, c.font);
        if (font_hash != w.font_from) {
            w.font.clearRetainingCapacity();
            try w.font.appendSlice(ctx.gpa, parts[0]);
            w.fallback.clearRetainingCapacity();
            try w.fallback.appendSlice(ctx.gpa, if (parts[1].len > 0) parts[1] else "None");
            w.font_from = font_hash;
        }
        var mains: std.ArrayList([]const u8) = .empty;
        try mains.append(a, "monospace");
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(a, "None");
        var installed = std.mem.eql(u8, parts[0], "monospace") or ctx.fonts.len == 0;
        for (ctx.fonts) |fam| {
            if (fam.mono or !w.mono_only) try mains.append(a, fam.name);
            try all.append(a, fam.name);
            if (std.ascii.eqlIgnoreCase(fam.name, parts[0])) installed = true;
        }
        if (found(q, 2) > 0) {
            w.section_y[2] = y - top;
            var fg = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Font", "The fallback draws the characters the font lacks", .{ .style = .flat });
            const font_sub = if (ctx.font_env) "SWALA_FONT is set for this run" else if (installed) try keyed(a, ctx, "font") else try std.fmt.allocPrint(a, "{s}; not installed", .{try keyed(a, ctx, "font")});
            if (hit(q, "Editor font", "font")) {
                const main = try fg.comboboxRow(@src(), "Editor font", ctx.gpa, &w.font, mains.items, .{ .subtitle = font_sub, .disabled = locked }, .{ .allow_custom = true });
                if (main.changes.len > 0 and !locked) {
                    const v = std.mem.trim(u8, w.font.items, " ");
                    if (v.len > 0) out.wrote = w.write(ctx, "font", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(try fontJoined(a, .{ v, parts[1], parts[2] }), .{})})) or out.wrote;
                }
            }
            if (hit(q, "Show only monospaced fonts", "font")) _ = try fg.switchRow(@src(), "Show only monospaced fonts", &w.mono_only, .{ .disabled = locked });
            if (hit(q, "Fallback font", "font")) {
                const back = try fg.comboboxRow(@src(), "Fallback font", ctx.gpa, &w.fallback, all.items, .{ .disabled = locked }, .{ .allow_custom = true });
                if (back.changes.len > 0 and !locked and parts[0].len > 0) {
                    const t = std.mem.trim(u8, w.fallback.items, " ");
                    const v = if (std.mem.eql(u8, t, "None")) "" else t;
                    out.wrote = w.write(ctx, "font", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(try fontJoined(a, .{ parts[0], v, parts[2] }), .{})})) or out.wrote;
                }
            }
            // Line height (#502): a multiple of the font's, a tenth a step.
            var lh: f64 = c.options.line_height;
            if (hit(q, "Line height", "line_height") and try fg.spinRow(@src(), "Line height", &lh, .{ .min = 1, .max = config.Options.max_line_height, .step = 0.1, .decimals = 1 }, .{ .subtitle = try keyed(a, ctx, "line_height"), .disabled = locked }))
                out.wrote = w.write(ctx, "line_height", try std.fmt.allocPrint(a, "{d}", .{tenths(lh)})) or out.wrote;
            if (c.from.line_height == ctx.kind and !locked and hit(q, "Line height", "line_height") and try fg.buttonRow(@src(), "Reset line height", .{}))
                out.wrote = w.write(ctx, "line_height", null) or out.wrote;
            if (c.from.font == ctx.kind and !locked and hit(q, "Editor font", "font") and try fg.buttonRow(@src(), "Reset font", .{})) {
                out.wrote = w.write(ctx, "font", null) or out.wrote;
                w.font_from = 0; // the font below shows in the fields
            }
            y += try fg.end() + gap;
        }

        // The terminal's font and size (#310), the editor's unless set.
        const same = "Same as the editor";
        const term_hash = if (c.terminal_font) |t| std.hash.Wyhash.hash(0, t) else 0;
        if (term_hash != w.term_font_from) {
            w.term_font.clearRetainingCapacity();
            try w.term_font.appendSlice(ctx.gpa, if (c.terminal_font) |t| t else same);
            w.term_font_from = term_hash;
        }
        var terms: std.ArrayList([]const u8) = .empty;
        try terms.append(a, same);
        try terms.appendSlice(a, mains.items);
        if (found(q, 3) > 0) {
            w.section_y[3] = y - top;
            var tg = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Terminal", "", .{ .style = .flat });
            const term_sub = try defaultOr(a, ctx, "terminal.font", c.terminal_font == null, same);
            if (hit(q, "Terminal font", "terminal.font")) {
                const tf = try tg.comboboxRow(@src(), "Terminal font", ctx.gpa, &w.term_font, terms.items, .{ .subtitle = term_sub, .disabled = locked }, .{ .allow_custom = true });
                if (tf.changes.len > 0 and !locked) {
                    const v = std.mem.trim(u8, w.term_font.items, " ");
                    // null, not taken out: a lower layer's font would come back.
                    if (v.len == 0 or std.mem.eql(u8, v, same)) {
                        out.wrote = w.write(ctx, "terminal.font", "null") or out.wrote;
                    } else out.wrote = w.write(ctx, "terminal.font", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(v, .{})})) or out.wrote;
                    w.term_font_from = 1; // shown again from what's written
                }
            }
            var term_size: f64 = c.options.terminal_font_size orelse c.options.font_size;
            const size_sub = try defaultOr(a, ctx, "terminal.font_size", c.options.terminal_font_size == null, same);
            if (hit(q, "Terminal font size", "terminal.font_size") and try tg.spinRow(@src(), "Terminal font size", &term_size, .{ .min = config.Options.min_font_size, .max = config.Options.max_font_size }, .{ .subtitle = size_sub, .disabled = locked }))
                out.wrote = w.write(ctx, "terminal.font_size", try std.fmt.allocPrint(a, "{d}", .{std.math.clamp(@round(term_size), config.Options.min_font_size, config.Options.max_font_size)})) or out.wrote;
            var term_lh: f64 = c.options.terminal_line_height orelse c.options.line_height;
            const lh_sub = try defaultOr(a, ctx, "terminal.line_height", c.options.terminal_line_height == null, same);
            if (hit(q, "Terminal line height", "terminal.line_height") and try tg.spinRow(@src(), "Terminal line height", &term_lh, .{ .min = 1, .max = config.Options.max_line_height, .step = 0.1, .decimals = 1 }, .{ .subtitle = lh_sub, .disabled = locked }))
                out.wrote = w.write(ctx, "terminal.line_height", try std.fmt.allocPrint(a, "{d}", .{tenths(term_lh)})) or out.wrote;
            if (c.from.terminal_line_height == ctx.kind and !locked and hit(q, "Terminal line height", "terminal.line_height") and try tg.buttonRow(@src(), "Reset terminal line height", .{}))
                out.wrote = w.write(ctx, "terminal.line_height", null) or out.wrote;
            if (c.from.terminal_font == ctx.kind and !locked and hit(q, "Terminal font", "terminal.font") and try tg.buttonRow(@src(), "Reset terminal font", .{}))
                out.wrote = w.write(ctx, "terminal.font", null) or out.wrote;
            if (c.from.terminal_font_size == ctx.kind and !locked and hit(q, "Terminal font size", "terminal.font_size") and try tg.buttonRow(@src(), "Reset terminal font size", .{}))
                out.wrote = w.write(ctx, "terminal.font_size", null) or out.wrote;
            // The profile a new terminal runs (#311): $SHELL, or one offered
            // (one config.json prof_names that isn't, listed too).
            var prof_names: std.ArrayList([]const u8) = .empty;
            try prof_names.append(a, default_shell);
            try prof_names.appendSlice(a, ctx.profiles);
            var pick: usize = 0;
            if (c.terminal_default_profile) |want| {
                pick = for (ctx.profiles, 1..) |n, i| {
                    if (std.mem.eql(u8, n, want)) break i;
                } else prof_names.items.len;
                if (pick == prof_names.items.len) try prof_names.append(a, want);
            }
            const prof_off = gateOf(ctx, "terminal.default_profile") != null;
            const prof_keyed = try keyed(a, ctx, "terminal.default_profile");
            // None set: what it does, unless there's more to say.
            const plain = ctx.kind == .user and !std.mem.startsWith(u8, prof_keyed, "This folder sets its own");
            const prof_sub = if (c.terminal_default_profile == null and plain) "Ctrl+` and Ctrl+Shift+` open it" else prof_keyed;
            if (hit(q, "Default profile", "terminal.default_profile") and try tg.comboRow(@src(), "Default profile", prof_names.items, &pick, .{ .subtitle = prof_sub, .disabled = locked or prof_off }))
                out.wrote = w.write(ctx, "terminal.default_profile", if (pick == 0) "null" else try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(prof_names.items[pick], .{})})) or out.wrote;
            if (c.from.terminal_default_profile == ctx.kind and !locked and hit(q, "Default profile", "terminal.default_profile") and try tg.buttonRow(@src(), "Reset default profile", .{}))
                out.wrote = w.write(ctx, "terminal.default_profile", null) or out.wrote;
            y += try tg.end() + gap;
        }
        // The preview, in the font applied (a pick is applied at once).
        if (q.len == 0) {
            const text_size = c.options.font_size * f.scale;
            const line_h = @ceil(text_size * 1.5);
            const pr: zui.DrawList.Rect = .{ .x = x, .y = y, .w = width, .h = line_h * @as(f32, @floatFromInt(font_preview.len)) + 2 * gap };
            try f.describe(.{ .role = .document, .label = "Font preview", .bounds = pr });
            try f.draw(.{ .rect = .{ .bounds = pr, .color = f.theme.colors.surface, .radius = .all(f.theme.radii.md * f.scale) } });
            const ui_faces = f.faces;
            defer f.faces = ui_faces;
            if (ctx.preview_faces.len > 0) f.faces = ctx.preview_faces;
            for (font_preview, 0..) |line, k| try ws.label(f, .{ .x = pr.x + gap, .y = pr.y + gap + line_h * @as(f32, @floatFromInt(k)), .w = pr.w - 2 * gap, .h = line_h }, line, .{ .size = text_size / f.scale });
            f.faces = ui_faces;
            y = pr.y + pr.h + gap;
        }
        // Plugins' settings that match, under their plugin's title.
        if (q.len > 0) if (ctx.plugins) |pp| {
            var text_k: usize = 0;
            for (pp.installed, 0..) |*p, i| {
                if (pluginFound(c, p, q) == 0) continue;
                var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, p.settings.title, "", .{ .key = i, .style = .flat });
                try w.pluginRows(f, ctx, &g, p, q, &text_k, locked, &out);
                y += try g.end() + gap;
            }
        };
        y += pad - gap;
        try sc.end(f);
        w.general_h = y - top + bar;
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
        // The section at the top, or the one picked until scrolled.
        if (w.pin) |k| w.section_at = k else {
            var at: ?usize = null;
            for (w.section_y, 0..) |sy, k| if (sy) |v| {
                if (at == null or v <= sc.y + 1) at = k;
            };
            w.section_at = at orelse 0;
        }
    }

    /// A plugin's settings page (#268): a row per setting by its type,
    /// each writing its key into the user's config.json; Reset for the
    /// user's values.
    fn pluginSettingsPage(w: *Window, f: *zui.Ui.Frame, ctx: Context, p: *const plugin.Plugin, view: zui.DrawList.Rect, x: f32, width: f32, locked: bool, out: *Outcome) !void {
        const ws = zui.widgets;
        const gap = @round(f.theme.spacing.lg * f.scale);
        // Scrolled as the Plugins page is: rows past the window's
        // height reachable.
        const sid = f.id(@src(), 0);
        const sc = try f.state(zui.Scroll, sid);
        const bar = @round(8 * f.scale);
        const bounds: zui.Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = w.settings_h, .step = @round(48 * f.scale), .bar = bar };
        try sc.update(f, sid, bounds);
        try sc.begin(f, view);
        const top = view.y - @as(f32, @floatCast(sc.y));
        var y = top;
        // #372: the plugin first, its icon, name, version and publisher,
        // and the way to its details tab.
        {
            const s = f.scale;
            const side = @round(40 * s);
            const loaded = if (ctx.icons) |c| c.installed(ctx.gpa, ctx.io, p) else null;
            try plugin_icon.draw(f, .{ .x = x, .y = y, .w = side, .h = side }, loaded, plugin_icon.fallbackOf(p));
            const tx = x + side + gap;
            const bw = @round(120 * s);
            const tw = @max(0, width - side - gap - bw - gap);
            const name_h = @ceil(f.theme.text_sizes.title * s * 1.3);
            try ws.label(f, .{ .x = tx, .y = y - @round(2 * s), .w = tw, .h = name_h }, p.name, .{ .size = f.theme.text_sizes.title });
            const a = f.arena;
            const facts = if (p.authors.len > 0) try std.fmt.allocPrint(a, "Version {s} · by {s}", .{ p.version, p.authors[0] }) else try std.fmt.allocPrint(a, "Version {s}", .{p.version});
            try ws.label(f, .{ .x = tx, .y = y + name_h, .w = tw, .h = @ceil(f.theme.text_sizes.caption * s * 1.5) }, facts, .{ .size = f.theme.text_sizes.caption, .color = f.theme.colors.text_muted });
            const bh = @round(32 * s);
            if (try ws.button(f, @src(), .{ .x = x + width - bw, .y = y + @round((side - bh) / 2), .w = bw, .h = bh }, "Show details", .{ .variant = .outline })) out.details = p.id;
            y += side + gap * 2;
        }
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Settings", "", .{ .style = .flat });
        var text_k: usize = 0;
        try w.pluginRows(f, ctx, &g, p, "", &text_k, locked, out);
        y += try g.end() + gap;
        try sc.end(f);
        w.settings_h = y - top + bar;
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
    }

    /// A plugin's settings as rows of `g`, those matching `q`; text
    /// fields counted from `text_k`.
    fn pluginRows(w: *Window, f: *zui.Ui.Frame, ctx: Context, g: *zui.widgets.PreferencesGroup, p: *const plugin.Plugin, q: []const u8, text_k: *usize, locked: bool, out: *Outcome) !void {
        const ws = zui.widgets;
        const a = f.arena;
        const c = ctx.config;
        for (p.settings.properties, 0..) |*st, i| {
            const title = try settingTitle(a, st.key);
            if (!hit(q, title, st.key)) continue;
            const v = c.setting(st);
            const gate = gateOf(ctx, st.key);
            const sub = try pluginSub(a, ctx, st, gate);
            const locked_here = locked or gate != null;
            switch (v) {
                .boolean => |b| {
                    var on = b;
                    if (try g.switchRow(@src(), title, &on, .{ .key = i, .subtitle = sub, .disabled = locked_here }))
                        out.wrote = w.write(ctx, st.key, if (on) "true" else "false") or out.wrote;
                },
                .integer, .number => {
                    const integer = v == .integer;
                    var n: f64 = if (integer) @floatFromInt(v.integer) else v.number;
                    const spin: ws.SpinRange = .{ .min = st.minimum orelse -1e9, .max = st.maximum orelse 1e9, .step = 1, .decimals = if (integer) 0 else 2 };
                    if (try g.spinRow(@src(), title, &n, spin, .{ .key = i, .subtitle = sub, .disabled = locked_here })) {
                        const json = if (integer) try std.fmt.allocPrint(a, "{d}", .{intOf(n)}) else try std.fmt.allocPrint(a, "{d}", .{n});
                        out.wrote = w.write(ctx, st.key, json) or out.wrote;
                    }
                },
                .string => |t| if (st.choices.len > 0) {
                    var k: usize = 0;
                    for (st.choices, 0..) |ch, j| if (std.mem.eql(u8, ch, t)) {
                        k = j;
                    };
                    if (try g.comboRow(@src(), title, st.titles, &k, .{ .key = i, .subtitle = sub, .disabled = locked_here }))
                        out.wrote = w.write(ctx, st.key, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(st.choices[k], .{})})) or out.wrote;
                } else {
                    const field = try w.textField(ctx.gpa, text_k.*, p.id, st.key, t);
                    text_k.* += 1;
                    const r = try g.entryRow(@src(), title, ctx.gpa, &field.buf, .{ .key = i, .subtitle = sub, .disabled = locked_here });
                    if (r.submitted and !locked_here) {
                        const typed = field.buf.items[0..@min(field.buf.items.len, st.max_length)];
                        if (st.fits(.{ .string = typed })) out.wrote = w.write(ctx, st.key, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(typed, .{})})) or out.wrote;
                    }
                },
                // An object of strings (#505): edited in config.json, its
                // entries counted here.
                // ponytail: a key-and-value list row when this needs
                // editing in the window.
                .map => |m| {
                    const msub = try std.fmt.allocPrint(a, "{s} · {d} entries · edited in config.json", .{ sub, m.len });
                    if (try g.actionRow(@src(), title, .{ .key = i, .subtitle = msub, .end_icon = zui.icons.lucide.chevron_right, .disabled = locked_here })) {
                        if (ctx.kind == .project) out.open_folder_file = true else out.open_file = true;
                    }
                },
                .strings => |l| {
                    // ponytail: a list edited as one line, comma-separated;
                    // a list row when settings need items with commas.
                    const joined = try std.mem.join(a, ", ", l);
                    const field = try w.textField(ctx.gpa, text_k.*, p.id, st.key, joined);
                    text_k.* += 1;
                    const r = try g.entryRow(@src(), title, ctx.gpa, &field.buf, .{ .key = i, .subtitle = sub, .disabled = locked_here });
                    if (r.submitted and !locked_here) {
                        var items: std.ArrayList([]const u8) = .empty;
                        var it = std.mem.splitScalar(u8, field.buf.items, ',');
                        while (it.next()) |item| {
                            const one = std.mem.trim(u8, item, " ");
                            if (one.len > 0) try items.append(a, one);
                        }
                        if (st.fits(.{ .strings = items.items })) out.wrote = w.write(ctx, st.key, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(items.items, .{})})) or out.wrote;
                    }
                },
            }
            if (c.settingFrom(st) == ctx.kind and !locked_here and try g.buttonRow(@src(), try std.fmt.allocPrint(a, "Reset {s}", .{title}), .{ .key = i }))
                out.wrote = w.write(ctx, st.key, null) or out.wrote;
        }
    }

    /// Text field `k` of a plugin's settings page, for plugin `id`'s
    /// setting `key`: set to `value` when that changed since it was last
    /// set, or when the field was another setting's (a search filtering
    /// the rows, #353 review).
    fn textField(w: *Window, gpa: std.mem.Allocator, k: usize, id: []const u8, key: []const u8, value: []const u8) !*Text {
        while (w.texts.items.len <= k) try w.texts.append(gpa, .{});
        const t = &w.texts.items[k];
        var hs: std.hash.Wyhash = .init(2);
        hs.update(id);
        hs.update(&.{0});
        hs.update(key);
        const of = hs.final();
        const h = std.hash.Wyhash.hash(1, value);
        if (t.from != h or t.of != of) {
            t.buf.clearRetainingCapacity();
            try t.buf.appendSlice(gpa, value);
            t.from = h;
            t.of = of;
        }
        return t;
    }

    /// `writeSettingIn`, as `write`.
    fn writeIn(w: *Window, ctx: Context, outer: []const u8, key: []const u8, value: []const u8) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        (if (pathOf(ctx, &buf)) |path| writeSettingIn(ctx.gpa, ctx.io, path, outer, key, value) else |e| e) catch |e| {
            w.failed = w.why(ctx, e);
            std.log.warn("settings: {s}.{s}: {s}", .{ outer, key, w.failed });
            return false;
        };
        w.failed = "";
        return true;
    }

    /// Why a write failed, in words naming the file.
    fn why(w: *Window, ctx: Context, e: anyerror) []const u8 {
        const folder = ctx.kind == .project;
        return switch (e) {
            error.Broken => if (folder) "This folder's .swala/config.json changed and can't be read: nothing was written." else "Your config.json changed and can't be read: nothing was written.",
            error.NoHome => "There's no home folder to save settings in.",
            error.Link => "This folder's .swala or its config.json is a link: swala won't write through it.",
            else => std.fmt.bufPrint(&w.failed_buf, "{s} couldn't be written: {t}.", .{ if (folder) ".swala/config.json" else "config.json", e }) catch "config.json couldn't be written.",
        };
    }

    /// `writeSetting`, saying why it failed in the window; true when it
    /// wrote.
    fn write(w: *Window, ctx: Context, key: []const u8, value: ?[]const u8) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        (if (pathOf(ctx, &buf)) |path| writeSetting(ctx.gpa, ctx.io, path, key, value) else |e| e) catch |e| {
            w.failed = w.why(ctx, e);
            std.log.warn("settings: {s}: {s}", .{ key, w.failed });
            return false;
        };
        w.failed = "";
        return true;
    }
};

const testing = std.testing;

fn userFile(tmp: *testing.TmpDir) ![]u8 {
    return tmp.dir.readFileAlloc(testing.io, "user/config.json", testing.allocator, .limited(1 << 20));
}

fn userPath(buf: []u8, tmp: *testing.TmpDir) ![]const u8 {
    var root: [std.fs.max_path_bytes]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/user", .{root[0..try tmp.dir.realPath(testing.io, &root)]});
}

test "writeSetting: the folder and file made; a key set and taken out, the rest kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try userPath(&buf, &tmp);
    const gpa = testing.allocator;
    try writeSetting(gpa, testing.io, path, "tab_width", null); // nothing there, nothing to take out
    try testing.expectError(error.FileNotFound, userFile(&tmp));
    try writeSetting(gpa, testing.io, path, "tab_width", "2");
    const made = try userFile(&tmp);
    defer gpa.free(made);
    try testing.expectEqualStrings("{\n  \"tab_width\": 2\n}\n", made);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = "{\n  // mine\n  \"font\": \"Mono\", // yes\n  \"tab_width\": 2\n}\n" });
    try writeSetting(gpa, testing.io, path, "tab_width", "8");
    const set = try userFile(&tmp);
    defer gpa.free(set);
    try testing.expectEqualStrings("{\n  // mine\n  \"font\": \"Mono\", // yes\n  \"tab_width\": 8\n}\n", set);
    try writeSetting(gpa, testing.io, path, "tab_width", null);
    const gone = try userFile(&tmp);
    defer gpa.free(gone);
    try testing.expectEqualStrings("{\n  // mine\n  \"font\": \"Mono\" // yes\n}\n", gone);
    try testing.expectError(error.NoHome, writeSetting(gpa, testing.io, null, "tab_width", "2"));
}

test "writeSetting: a file that isn't a JSON object is left as it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try userPath(&buf, &tmp);
    try tmp.dir.createDirPath(testing.io, "user");
    for ([_][]const u8{ "{ \"tab_width\": ", "{ \"a\": [1,, 2] }", "[1]" }) |bad| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = bad });
        try testing.expectError(error.Broken, writeSetting(testing.allocator, testing.io, path, "tab_width", "2"));
        try testing.expectError(error.Broken, writeSetting(testing.allocator, testing.io, path, "tab_width", null));
        const kept = try userFile(&tmp);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings(bad, kept);
    }
}

test "themesOf (#264): the pair themeChoice reads as that name and style" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "default", "paper", "sea:ocean" }) |name| for ([_]Style{ .follow, .light, .dark }) |style| {
        const got = themeChoice(try themesOf(arena.allocator(), name, style));
        try testing.expectEqualStrings(name, got.name.?);
        try testing.expectEqual(style, got.style);
    };
}

test "themeChoice reads back what themeValue writes; a hand-picked pair is neither" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "default", "sea" }) |name| for ([_]Style{ .follow, .light, .dark }) |style| {
        var c = try config.Config.parse(testing.allocator, try std.fmt.allocPrint(a, "{{ \"theme\": {s} }}", .{try themeValue(a, name, style)}), "t");
        defer c.deinit();
        const got = themeChoice(c.theme);
        try testing.expectEqualStrings(name, got.name.?);
        try testing.expectEqual(style, got.style);
    };
    try testing.expectEqual(null, themeChoice(.{ .light = "paper", .dark = "night" }).name);
    try testing.expectEqualStrings("{ \"light\": \"a\\\"b\", \"dark\": \"a\\\"b-light\" }", try themeValue(a, "a\"b", .light));
}

test "intOf (#298 review): an integer setting's value past i64 is clamped, never a panic" {
    try testing.expectEqual(3, intOf(2.6));
    try testing.expectEqual(std.math.maxInt(i64), intOf(9223372036854775807.0));
    try testing.expectEqual(std.math.minInt(i64), intOf(-1e300));
    try testing.expectEqual(0, intOf(std.math.nan(f64)));
}

/// The window over settings in a temporary tree: shipped, machine and
/// user folders, config.json read again after each change, as the app
/// does.
const Harness = struct {
    tmp: testing.TmpDir,
    dirs: [3]Io.Dir,
    user_buf: [std.fs.max_path_bytes]u8,
    user_path: []const u8,
    config: config.Config,
    font: zui.Font,
    faces: [1]zui.text.Face,
    sans: zui.Font,
    ui_faces: [2]zui.text.Face,
    ui: zui.Ui,
    w: zui.headless.Window,
    win: Window = .{},
    out: Outcome = .{},
    /// The Plugins page's data, when the test has one.
    page: ?PluginsPage = null,
    /// The installed font families (#267).
    fonts: []const Family = &.{},
    /// The terminal profiles offered (#311).
    profiles: []const []const u8 = &.{},
    /// The plugins config.json is checked against (#268).
    set: ?*const plugin.Set = null,
    /// A frame closed the window (`Frame.closeWindow`).
    closed: bool = false,
    /// The folder open (#345): `<tmp>/project`, its `.swala/` a layer.
    folder: ?[]const u8 = null,
    folder_buf: [std.fs.max_path_bytes]u8 = undefined,
    trusted: bool = true,
    /// The settings without the folder's layer, while it has one.
    user_config: ?config.Config = null,
    /// The keys (#583), read again from the user's keymap.json after a
    /// write, as the app does.
    keys: ?keymap.Keymap = null,

    /// `init` with a folder open: `folder` its `.swala/config.json`
    /// (null: no `.swala/` yet).
    fn initFolder(h: *Harness, shipped: []const u8, user: ?[]const u8, folder: ?[]const u8, trusted: bool) !void {
        const io = testing.io;
        h.tmp = testing.tmpDir(.{});
        try h.tmp.dir.createDirPath(io, "project");
        if (folder) |text| {
            try h.tmp.dir.createDirPath(io, "project/.swala");
            try h.tmp.dir.writeFile(io, .{ .sub_path = "project/.swala/config.json", .data = text });
        }
        var root: [std.fs.max_path_bytes]u8 = undefined;
        h.folder = try std.fmt.bufPrint(&h.folder_buf, "{s}/project", .{root[0..try h.tmp.dir.realPath(io, &root)]});
        h.trusted = trusted;
        try h.initIn(shipped, user);
    }

    fn init(h: *Harness, shipped: []const u8, user: ?[]const u8) !void {
        h.folder = null;
        h.tmp = testing.tmpDir(.{});
        try h.initIn(shipped, user);
    }

    fn initIn(h: *Harness, shipped: []const u8, user: ?[]const u8) !void {
        const io = testing.io;
        h.set = null;
        h.user_config = null;
        for ([_][]const u8{ "shipped/themes", "machine", "user" }) |d| try h.tmp.dir.createDirPath(io, d);
        try h.tmp.dir.writeFile(io, .{ .sub_path = "shipped/config.json", .data = shipped });
        if (user) |u| try h.tmp.dir.writeFile(io, .{ .sub_path = "user/config.json", .data = u });
        for (&h.dirs, [_][]const u8{ "shipped", "machine", "user" }) |*d, n| d.* = try h.tmp.dir.openDir(io, n, .{ .iterate = true });
        h.user_path = try userPath(&h.user_buf, &h.tmp);
        h.config = try h.load();
        h.font = try zui.Font.parse(zui.fonts.mono);
        h.ui = zui.Ui.init(testing.allocator);
        h.faces = .{.{ .font = &h.font, .id = try h.ui.glyphs.addFont(h.font) }};
        // The interface in the bundled Inter, then the mono for what it
        // lacks, as the app draws it (#366); the text in the mono.
        h.sans = try zui.Font.parse(zui.fonts.sans);
        h.ui_faces = .{ .{ .font = &h.sans, .id = try h.ui.glyphs.addFont(h.sans) }, h.faces[0] };
        h.ui.faces = &h.ui_faces;
        h.ui.reduced_motion = true;
        h.w = try .open(testing.allocator, 820, 760, 1);
        h.win = .{};
        h.closed = false;
        h.page = null;
        h.keys = null;
        h.fonts = &.{};
        h.profiles = &.{};
        h.out = .{};
        try h.frame();
    }

    fn deinit(h: *Harness) void {
        h.w.close();
        h.ui.deinit();
        h.win.deinit(testing.allocator);
        if (h.keys) |*k| k.deinit();
        h.config.deinit();
        if (h.user_config) |*u| u.deinit();
        for (&h.dirs) |*d| d.close(testing.io);
        h.tmp.cleanup();
    }

    fn load(h: *Harness) !config.Config {
        // The folder's `.swala/` opened again each time, as the app does:
        // made by a write since.
        var folder: ?Io.Dir = if (h.folder != null) h.tmp.dir.openDir(testing.io, "project/.swala", .{}) catch null else null;
        defer if (folder) |*d| d.close(testing.io);
        const base = [_]layers.Layer{
            .{ .dir = h.dirs[0], .path = "shipped", .kind = .shipped },
            .{ .dir = h.dirs[1], .path = "machine", .kind = .machine },
            .{ .dir = h.dirs[2], .path = "user", .kind = .user },
        };
        if (h.user_config) |*u| u.deinit();
        h.user_config = null;
        const d = folder orelse return config.Config.loadWith(testing.allocator, testing.io, &base, h.set);
        h.user_config = try config.Config.loadWith(testing.allocator, testing.io, &base, h.set);
        return config.Config.loadWith(testing.allocator, testing.io, &(base ++ [_]layers.Layer{.{ .dir = d, .path = "project/.swala", .kind = .project, .trusted = h.trusted }}), h.set);
    }

    fn build(h: *Harness, f: *zui.Ui.Frame) !void {
        const out = try h.win.buildWindow(f, .{
            .gpa = testing.allocator,
            .io = testing.io,
            .config = &h.config,
            .user_path = h.user_path,
            .user_broken = h.config.broken & 4 != 0,
            .plugins = h.page,
            .fonts = h.fonts,
            .profiles = h.profiles,
            .folder = h.folder,
            .folder_trusted = h.trusted,
            .folder_broken = h.config.broken & 8 != 0,
            .user_config = if (h.user_config) |*u| u else null,
            .keymap = if (h.keys) |*k| k else null,
        });
        if (out.keymap_wrote) {
            h.out.keymap_wrote = true;
            const layer = [_]keymap.Keymap.Layer{.{ .dir = h.dirs[2], .path = "user", .kind = .user }};
            const fresh = try keymap.Keymap.load(testing.allocator, testing.io, &layer, .vscode);
            h.keys.?.deinit();
            h.keys = fresh;
        }
        if (out.open_folder_file) h.out.open_folder_file = true;
        if (out.open_file) h.out.open_file = true;
        if (out.install) |x| h.out.install = x;
        if (out.remove) |x| h.out.remove = x;
        if (out.move) h.out.move = true;
        if (out.show_plugins) h.out.show_plugins = true;
        if (out.details) |x| h.out.details = x;
        if (f.close_window) h.closed = true;
        if (out.wrote) {
            h.out.wrote = true;
            const fresh = try h.load();
            h.config.deinit();
            h.config = fresh;
        }
    }

    fn frame(h: *Harness) !void {
        h.w.advance(50);
        try h.ui.run(testing.io, &h.w, h, build);
    }

    fn node(h: *Harness, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
        for (h.ui.semantics) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
        return null;
    }

    fn click(h: *Harness, role: zui.semantics.Role, label: []const u8) !void {
        // Scrolled into view first, as a person would: zui gives a
        // control scrolled out of sight no clicks (forinda/z-ui#887).
        var tries: usize = 0;
        while (tries < 40) : (tries += 1) {
            const n = h.node(role, label) orelse break;
            const dy: f32 = if (n.bounds.y + n.bounds.h > @as(f32, @floatFromInt(h.w.height))) 60 else if (n.bounds.y < 0) -60 else break;
            h.w.inject(.{ .pointer_motion = .{ .x = 400, .y = 400 } });
            h.w.inject(.{ .scroll = .{ .x = 0, .y = dy } });
            try h.frame();
        }
        const b = h.node(role, label).?.bounds;
        const p: zui.Event.Point = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
        h.w.inject(.{ .pointer_motion = p });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
        try h.frame();
    }

    fn userText(h: *Harness) ![]u8 {
        return userFile(&h.tmp);
    }

    fn folderText(h: *Harness) ![]u8 {
        return h.tmp.dir.readFileAlloc(testing.io, "project/.swala/config.json", testing.allocator, .limited(1 << 20));
    }

    fn subtitle(h: *Harness, role: zui.semantics.Role, label: []const u8) []const u8 {
        return h.node(role, label).?.description;
    }
};

test "folder settings (#345): written into .swala/config.json, made when missing; set, taken out, comments kept; a .swala that's a link refused" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, "{s}/project", .{root_buf[0..try tmp.dir.realPath(io, &root_buf)]});
    try writeFolderSetting(testing.allocator, io, root, "tab_width", "3");
    {
        const t = try tmp.dir.readFileAlloc(io, "project/.swala/config.json", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(t);
        try testing.expect(std.mem.indexOf(u8, t, "\"tab_width\": 3") != null);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.swala/config.json", .data = "{\n  // mine\n  \"tab_width\": 3,\n  \"font_size\": 15\n}\n" });
    try writeFolderSetting(testing.allocator, io, root, "tab_width", null);
    {
        const t = try tmp.dir.readFileAlloc(io, "project/.swala/config.json", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(t);
        try testing.expect(std.mem.indexOf(u8, t, "// mine") != null);
        try testing.expect(std.mem.indexOf(u8, t, "tab_width") == null);
    }
    // A folder's `.swala` pointing elsewhere (the user's own settings):
    // nothing written there.
    try tmp.dir.createDirPath(io, "other/elsewhere");
    try tmp.dir.createDirPath(io, "other/linked");
    try tmp.dir.symLink(io, "../elsewhere", "other/linked/.swala", .{ .is_directory = true });
    const linked = try std.fmt.bufPrint(&buf, "{s}/other/linked", .{root_buf[0..try tmp.dir.realPath(io, &root_buf)]});
    try testing.expectError(error.Link, writeFolderSetting(testing.allocator, io, linked, "tab_width", "3"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "other/elsewhere/config.json", .{}));
    // Its config.json a link to a file elsewhere (#345 review): not read,
    // not written, not opened.
    try tmp.dir.createDirPath(io, "third/.swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.json", .data = "{ \"token\": \"s3cret\" }" });
    try tmp.dir.symLink(io, "../../secret.json", "third/.swala/config.json", .{});
    const third = try std.fmt.bufPrint(&buf, "{s}/third", .{root_buf[0..try tmp.dir.realPath(io, &root_buf)]});
    try testing.expectError(error.Link, writeFolderSetting(testing.allocator, io, third, "tab_width", "3"));
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(error.Link, folderDir(&dir_buf, io, third));
    const kept = try tmp.dir.readFileAlloc(io, "secret.json", testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{ \"token\": \"s3cret\" }", kept);
}

test "folder settings (#537): one key inside an object set and taken out, its neighbours and comments kept; a .swala that's a link refused" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/.swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.swala/config.json", .data = "{\n  // mine\n  \"language_servers\": { \"rust\": null }\n}\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, "{s}/project", .{root_buf[0..try tmp.dir.realPath(io, &root_buf)]});
    try writeFolderSettingIn(testing.allocator, io, root, "language_servers", "typescript", "\"typescript:tsgo\"");
    {
        const t = try tmp.dir.readFileAlloc(io, "project/.swala/config.json", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(t);
        try testing.expect(std.mem.indexOf(u8, t, "// mine") != null);
        try testing.expect(std.mem.indexOf(u8, t, "\"rust\": null") != null);
        try testing.expect(std.mem.indexOf(u8, t, "\"typescript\": \"typescript:tsgo\"") != null);
    }
    try writeFolderSettingIn(testing.allocator, io, root, "language_servers", "typescript", null);
    {
        const t = try tmp.dir.readFileAlloc(io, "project/.swala/config.json", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(t);
        try testing.expect(std.mem.indexOf(u8, t, "typescript") == null);
        try testing.expect(std.mem.indexOf(u8, t, "\"rust\": null") != null);
    }
    // Nothing there to take out: nothing made.
    try tmp.dir.createDirPath(io, "empty");
    const empty = try std.fmt.bufPrint(&buf, "{s}/empty", .{root_buf[0..try tmp.dir.realPath(io, &root_buf)]});
    try writeFolderSettingIn(testing.allocator, io, empty, "language_servers", "typescript", null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "empty/.swala/config.json", .{}));
    try tmp.dir.createDirPath(io, "other/elsewhere");
    try tmp.dir.createDirPath(io, "other/linked");
    try tmp.dir.symLink(io, "../elsewhere", "other/linked/.swala", .{ .is_directory = true });
    const linked = try std.fmt.bufPrint(&buf, "{s}/other/linked", .{root_buf[0..try tmp.dir.realPath(io, &root_buf)]});
    try testing.expectError(error.Link, writeFolderSettingIn(testing.allocator, io, linked, "language_servers", "typescript", "1"));
}

test "folder settings (#345): no tabs without a folder; User and Folder with one, the panel named for the tab" {
    var h: Harness = undefined;
    try h.init("{}", "{}");
    defer h.deinit();
    try testing.expect(h.node(.tab, "Folder") == null);
    // No panel no tab controls (#345 review).
    for (h.ui.semantics) |n| try testing.expect(n.role != .tab_panel);
    h.deinit();
    try h.initFolder("{}", "{}", null, true);
    try testing.expect(h.node(.tab_list, "Settings for") != null);
    try testing.expect(h.node(.tab, "User") != null);
    try testing.expect(h.node(.tab_panel, "User settings") != null);
    try h.click(.tab, "Folder");
    try testing.expect(h.node(.tab_panel, "Folder settings") != null);
}

test "folder settings (#345): the Folder tab shows the folder's values and what's inherited, writes the folder's file alone" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{ \"line_numbers\": true }", "{ \"tab_width\": 6 }", true);
    defer h.deinit();
    try h.click(.tab, "Folder");
    try testing.expectEqualStrings("Set by this folder · tab_width", h.subtitle(.spinbutton, "Tab width"));
    try testing.expectEqualStrings("Inherited: set by you · line_numbers", h.subtitle(.@"switch", "Line numbers"));
    try testing.expect(h.node(.button, "Reset tab width") != null);
    try testing.expect(h.node(.button, "Reset line numbers") == null);
    const before = try h.userText();
    defer testing.allocator.free(before);
    try h.click(.@"switch", "Line numbers");
    {
        const t = try h.folderText();
        defer testing.allocator.free(t);
        try testing.expect(std.mem.indexOf(u8, t, "\"line_numbers\": false") != null);
        const u = try h.userText();
        defer testing.allocator.free(u);
        try testing.expectEqualStrings(before, u);
    }
    try h.click(.button, "Reset tab width");
    const t = try h.folderText();
    defer testing.allocator.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "tab_width") == null);
}

test "folder settings (#345): the User tab shows your own value where the folder sets its own, and writes yours" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{ \"tab_width\": 2 }", "{ \"tab_width\": 6 }", true);
    defer h.deinit();
    try testing.expectEqualStrings("This folder sets its own · Set by you · tab_width", h.subtitle(.spinbutton, "Tab width"));
    try testing.expectEqualStrings("2", h.node(.spinbutton, "Tab width").?.value);
    try h.click(.button, "Reset tab width");
    const u = try h.userText();
    defer testing.allocator.free(u);
    try testing.expect(std.mem.indexOf(u8, u, "tab_width") == null);
    const t = try h.folderText();
    defer testing.allocator.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "\"tab_width\": 6") != null);
}

test "folder settings (#484 review): the User tab at a default still says the folder sets its own font" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"ui_font\": \"Fira Code\", \"terminal.font_size\": 20 }", true);
    defer h.deinit();
    try testing.expect(std.mem.startsWith(u8, h.subtitle(.combobox, "Interface font"), "This folder sets its own"));
    try testing.expect(std.mem.startsWith(u8, h.subtitle(.spinbutton, "Terminal font size"), "This folder sets its own"));
}

test "folder settings (#345): settings that run programs are off on an untrusted folder's tab, saying why" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"terminal.default_profile\": \"zsh\" }", false);
    defer h.deinit();
    h.profiles = &.{ "bash", "zsh" };
    try h.click(.tab, "Folder");
    const row = h.node(.combobox, "Default profile").?;
    try testing.expect(row.state.disabled);
    try testing.expectEqualStrings("Set by this folder; off until you trust it · terminal.default_profile", row.description);
    try testing.expect(!h.node(.spinbutton, "Tab width").?.state.disabled);
    h.deinit();
    try h.initFolder("{}", "{}", null, false);
    h.profiles = &.{ "bash", "zsh" };
    try h.click(.tab, "Folder");
    try testing.expectEqualStrings("Runs programs: trust this folder to set it here · terminal.default_profile", h.subtitle(.combobox, "Default profile"));
    h.deinit();
    // Trusted: offered, and written there.
    try h.initFolder("{}", "{}", null, true);
    h.profiles = &.{ "bash", "zsh" };
    try h.click(.tab, "Folder");
    try testing.expect(!h.node(.combobox, "Default profile").?.state.disabled);
}

test "folder settings (#345): a folder file that can't be read locks the Folder tab, never written over; the User tab still writes" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"tab_width\": ", true);
    defer h.deinit();
    try h.click(.tab, "Folder");
    try testing.expect(h.node(.spinbutton, "Tab width").?.state.disabled);
    try h.click(.button, "Open .swala/config.json");
    try testing.expect(h.out.open_folder_file);
    try h.click(.tab, "User");
    try h.click(.@"switch", "Line numbers");
    const u = try h.userText();
    defer testing.allocator.free(u);
    try testing.expect(std.mem.indexOf(u8, u, "line_numbers") != null);
    const t = try h.folderText();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("{ \"tab_width\": ", t);
}

test "folder settings (#345 review): the tabs by keyboard: Tab reaches them, Right picks Folder, the tab controls the panel; the folder closed, the search has the focus" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"tab_width\": 6 }", true);
    defer h.deinit();
    var n: usize = 0;
    while (!h.node(.tab_list, "Settings for").?.state.focused and !h.node(.tab, "User").?.state.focused) : (n += 1) {
        try testing.expect(n < 12);
        press(&h, .tab, .{});
        try h.frame();
    }
    press(&h, .right, .{});
    try h.frame();
    try h.frame();
    const panel = h.node(.tab_panel, "Folder settings").?;
    const tab = h.node(.tab, "Folder").?;
    try testing.expect(tab.state.selected);
    try testing.expectEqual(panel.id, tab.controls);
    try testing.expectEqualStrings("Set by this folder · tab_width", h.subtitle(.spinbutton, "Tab width"));
    // The strip gone under the focus: the search takes it.
    h.folder = null;
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.search_input, "Search settings").?.state.focused);
}

test "folder settings (#345 review): Open sits in the tab row; a failed write isn't said on the other tab" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", null, true);
    defer h.deinit();
    try h.tmp.dir.createDirPath(testing.io, "elsewhere");
    try h.tmp.dir.symLink(testing.io, "../elsewhere", "project/.swala", .{ .is_directory = true });
    try h.click(.tab, "Folder");
    const open = h.node(.button, "Open .swala/config.json").?.bounds;
    const strip = h.node(.tab, "Folder").?.bounds;
    try testing.expect(open.y < strip.y + strip.h and strip.y < open.y + open.h);
    try h.click(.@"switch", "Line numbers");
    try testing.expect(h.node(.group, "Not saved") != null);
    try h.click(.tab, "User");
    try testing.expect(h.node(.group, "Not saved") == null);
}

test "folder settings (#345 review): every row on the Folder tab says where its value comes from, plugins' too" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"pets.catName\": \"Tom\" }", true);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &two_names_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &two_names_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    // The User tab: the folder's own noted.
    try h.click(.search_input, "Search settings");
    h.w.inject(.{ .text = .init("Name") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("This folder sets its own · pets.catName", h.subtitle(.text_input, "Cat name"));
    try testing.expectEqualStrings("Rex", h.node(.text_input, "Cat name").?.value);
    try h.click(.tab, "Folder");
    try h.frame();
    try testing.expectEqualStrings("Set by this folder · pets.catName", h.subtitle(.text_input, "Cat name"));
    try testing.expectEqualStrings("Inherited: built in · pets.dogName", h.subtitle(.text_input, "Dog name"));
    press(&h, .a, .{ .ctrl = true });
    try h.click(.search_input, "Search settings");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Interface") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Inherited: built in · ui_font", h.subtitle(.combobox, "Interface font"));
    try testing.expectEqualStrings("Inherited: built in · ui_font_size", h.subtitle(.spinbutton, "Interface font size"));
    try h.click(.search_input, "Search settings");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Terminal font") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Inherited: built in · terminal.font", h.subtitle(.combobox, "Terminal font"));
    try testing.expectEqualStrings("Inherited: built in · terminal.font_size", h.subtitle(.spinbutton, "Terminal font size"));
}

test "folder settings (#345 review): an untrusted folder's plugin setting says why it's off, and what it does" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", null, false);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &described_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &described_installed, .root = "/u", .version = "0.4.0" };
    try h.click(.tab, "Folder");
    try h.click(.search_input, "Search settings");
    h.w.inject(.{ .text = .init("catName") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    const row = h.node(.text_input, "Cat name").?;
    try testing.expect(row.state.disabled);
    try testing.expectEqualStrings("Runs programs: trust this folder to set it here · The cat's name", row.description);
}

const described = [_]plugin.Setting{.{ .key = "pets.catName", .default = .{ .string = "Rex" }, .description = "The cat's name" }};
const described_installed = [_]plugin.Plugin{
    .{ .id = "pets", .name = "Pets", .version = "1.0.0", .path = "/u/pets", .source = .user, .settings = .{ .title = "Pet panel", .properties = &described } },
};

test "folder settings (#345): the folder closed while its tab shows: the User tab, writes to yours" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{}", true);
    defer h.deinit();
    try h.click(.tab, "Folder");
    h.folder = null;
    try h.frame();
    try testing.expect(h.node(.tab, "Folder") == null);
    try h.click(.@"switch", "Line numbers");
    const u = try h.userText();
    defer testing.allocator.free(u);
    try testing.expect(std.mem.indexOf(u8, u, "line_numbers") != null);
}

test "a setting inside another (#100): written there, the rest kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const user = try userPath(&buf, &tmp);
    try tmp.dir.createDirPath(testing.io, "user");
    // None yet: made.
    try writeSettingIn(testing.allocator, testing.io, user, "plugins", "disabled", "[\"a\"]");
    {
        const t = try userFile(&tmp);
        defer testing.allocator.free(t);
        try testing.expect(std.mem.indexOf(u8, t, "\"disabled\": [\"a\"]") != null);
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = "{\n  \"font_size\": 15,\n  \"plugins\": { \"suggest\": false, // mine\n    \"disabled\": [] }\n}\n" });
    try writeSettingIn(testing.allocator, testing.io, user, "plugins", "disabled", "[\"b\"]");
    const t = try userFile(&tmp);
    defer testing.allocator.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "// mine") != null);
    var c = try config.Config.parse(testing.allocator, t, "config.json");
    defer c.deinit();
    try testing.expect(!c.suggest);
    try testing.expectEqual(15, c.options.font_size);
    try testing.expectEqualStrings("b", c.disabled[0]);
    // Not an object: made one.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = "{ \"plugins\": 3 }" });
    try writeSettingIn(testing.allocator, testing.io, user, "plugins", "disabled", "[\"c\"]");
    const u = try userFile(&tmp);
    defer testing.allocator.free(u);
    var d = try config.Config.parse(testing.allocator, u, "config.json");
    defer d.deinit();
    try testing.expectEqualStrings("c", d.disabled[0]);
}

test "the window: each row says where its value comes from; a change is saved to the user's file, Reset takes it out" {
    var h: Harness = undefined;
    try h.init("{ \"tab_width\": 4, \"line_numbers\": true }", "{\n  // mine\n  \"tab_width\": 2\n}\n");
    defer h.deinit();
    try testing.expectEqualStrings("Set by you · tab_width", h.node(.spinbutton, "Tab width").?.description); // #372: the key too
    try testing.expectEqualStrings("Shipped with swala · line_numbers", h.node(.@"switch", "Line numbers").?.description);
    try testing.expect(h.node(.button, "Reset tab width") != null);
    // #372: Open config.json at the top, the user's file.
    try h.click(.button, "Open config.json");
    try h.frame();
    try testing.expect(h.out.open_file);
    try testing.expect(h.node(.button, "Reset line numbers") == null);
    try h.click(.@"switch", "Line numbers");
    try testing.expect(!h.config.options.line_numbers);
    const after = try h.userText();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("{\n  // mine\n  \"tab_width\": 2,\n  \"line_numbers\": false\n}\n", after);
    try h.frame();
    try testing.expectEqualStrings("Set by you · line_numbers", h.node(.@"switch", "Line numbers").?.description);
    try h.click(.button, "Reset tab width");
    try testing.expectEqual(4, h.config.options.tab_width);
    try h.frame();
    try testing.expectEqualStrings("Shipped with swala · tab_width", h.node(.spinbutton, "Tab width").?.description);
    try testing.expect(h.node(.button, "Reset tab width") == null);
}

test "the window: a user file that can't be read isn't written; it offers to open it" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var h: Harness = undefined;
    try h.init("{}", "{ \"tab_width\": ");
    defer h.deinit();
    try testing.expect(h.node(.@"switch", "Line numbers").?.state.disabled);
    try h.click(.@"switch", "Line numbers");
    const kept = try h.userText();
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{ \"tab_width\": ", kept);
    try h.click(.button, "Open config.json");
    try testing.expect(h.out.open_file);
}

test "the window: themes with both variants listed; a theme and a style written as a pair" {
    var h: Harness = undefined;
    try h.init("{ \"theme\": \"default\" }", null);
    defer h.deinit();
    var themes = try h.dirs[0].openDir(testing.io, "themes", .{ .iterate = true });
    defer themes.close(testing.io);
    for ([_][]const u8{ "sea-light.json", "sea-dark.json", "ink-dark.json", "one.json" }) |n|
        try themes.writeFile(testing.io, .{ .sub_path = n, .data = "{}" });
    try h.win.listThemes(testing.allocator, testing.io, &.{themes});
    try testing.expectEqual(1, h.win.themes.items.len);
    try testing.expectEqualStrings("sea", h.win.themes.items[0]);
    try h.frame();
    try testing.expectEqualStrings("Default", h.node(.combobox, "Theme").?.value);
    try h.click(.combobox, "Theme");
    try h.click(.menuitem, "sea");
    try testing.expectEqualStrings("sea", h.config.theme.light);
    try testing.expectEqualStrings("sea", h.config.theme.dark);
    try h.frame();
    try h.click(.combobox, "Style");
    try h.click(.menuitem, "Always dark");
    try testing.expectEqualStrings("sea-dark", h.config.theme.light);
    try testing.expectEqualStrings("sea", h.config.theme.dark);
    try h.frame();
    try testing.expectEqualStrings("sea", h.node(.combobox, "Theme").?.value);
    try testing.expectEqualStrings("Always dark", h.node(.combobox, "Style").?.value);
    try testing.expectEqualStrings("Set by you · theme", h.node(.combobox, "Theme").?.description); // applies at once: no restart said
}

test "the window: themes by title and author, plugins' named with their plugin; a missing one with Reset (#86)" {
    var h: Harness = undefined;
    try h.init("{ \"theme\": \"default\" }", null);
    defer h.deinit();
    var themes = try h.dirs[0].openDir(testing.io, "themes", .{ .iterate = true });
    defer themes.close(testing.io);
    try themes.writeFile(testing.io, .{ .sub_path = "night-light.json", .data = "{ \"title\": \"Night Sky\", \"author\": \"Bo\" }" });
    try themes.writeFile(testing.io, .{ .sub_path = "night-dark.json", .data = "{}" });
    try themes.writeFile(testing.io, .{ .sub_path = "odd-light.json", .data = "{ \"title\": \"Ev\u{202e}il\" }" });
    try themes.writeFile(testing.io, .{ .sub_path = "odd-dark.json", .data = "{}" });
    try h.win.listThemes(testing.allocator, testing.io, &.{themes});
    const sea: plugin.Plugin = .{ .id = "sea", .name = "Sea", .version = "1.0.0", .path = "/p/sea", .source = .user, .authors = &.{"Ada"}, .themes = &.{.{ .name = "ocean", .title = "Ocean", .light = "/p/sea/l.json", .dark = "/p/sea/d.json" }} };
    const enabled = [_]*const plugin.Plugin{&sea};
    h.config.enabled = &enabled;
    try h.frame();
    try h.click(.combobox, "Theme");
    try testing.expect(h.node(.menuitem, "Night Sky (by Bo)") != null);
    try testing.expect(h.node(.menuitem, "odd") != null); // a title that could pass for another: its name
    try h.click(.menuitem, "Ocean (Sea, by Ada)");
    try testing.expectEqualStrings("sea:ocean", h.config.theme.light);
    // Its plugin gone: shown missing, with Reset.
    h.config.enabled = &.{};
    try h.frame();
    try testing.expectEqualStrings("sea:ocean (missing)", h.node(.combobox, "Theme").?.value);
    try h.click(.button, "Reset theme");
    try testing.expectEqualStrings("default", h.config.theme.light);
}

test "the window (#298 review): Raise the current theme over a lower layer's high contrast theme stays chosen" {
    var h: Harness = undefined;
    try h.init("{ \"theme_high_contrast\": \"night\" }", null);
    defer h.deinit();
    var themes = try h.dirs[0].openDir(testing.io, "themes", .{ .iterate = true });
    defer themes.close(testing.io);
    try themes.writeFile(testing.io, .{ .sub_path = "night-light.json", .data = "{ \"title\": \"Night\" }" });
    try themes.writeFile(testing.io, .{ .sub_path = "night-dark.json", .data = "{}" });
    try h.win.listThemes(testing.allocator, testing.io, &.{themes});
    try h.frame();
    try testing.expect(h.config.theme_high_contrast != null);
    try h.click(.combobox, "High contrast theme");
    try h.click(.menuitem, "Raise the current theme");
    try testing.expectEqual(null, h.config.theme_high_contrast);
    try testing.expectEqual(.user, h.config.from.theme_high_contrast.?);
    // Reset: the lower layer's again.
    try h.click(.button, "Reset high contrast theme");
    try testing.expectEqualStrings("night", h.config.theme_high_contrast.?.dark);
}

test "the window: file icons from swala or an enabled plugin's set; a missing one with Reset (#103)" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    const seti: plugin.Plugin = .{ .id = "seti", .name = "Seti", .version = "1.0.0", .path = "/p/seti", .source = .user, .authors = &.{"Ada"}, .icon_sets = &.{.{ .name = "seti", .title = "Seti Icons", .set = "/p/seti/s.json", .files = .{} }} };
    const enabled = [_]*const plugin.Plugin{&seti};
    h.config.enabled = &enabled;
    try h.frame();
    try testing.expectEqualStrings("Swala", h.node(.combobox, "File icons").?.value);
    try h.click(.combobox, "File icons");
    try h.click(.menuitem, "Seti Icons (Seti, by Ada)");
    try testing.expectEqualStrings("seti:seti", h.config.icon_set);
    h.config.enabled = &enabled; // read again: the test's plugins
    try h.frame();
    try testing.expectEqualStrings("Seti Icons (Seti, by Ada)", h.node(.combobox, "File icons").?.value);
    // Named alone, as config.json may: the same set.
    h.config.icon_set = "seti";
    try h.frame();
    try testing.expectEqualStrings("Seti Icons (Seti, by Ada)", h.node(.combobox, "File icons").?.value);
    // Its plugin gone: shown missing, with Reset.
    h.config.enabled = &.{};
    try h.frame();
    try testing.expectEqualStrings("seti (missing)", h.node(.combobox, "File icons").?.value);
    try h.click(.button, "Reset file icons");
    try testing.expectEqualStrings("", h.config.icon_set);
}

fn press(h: *Harness, k: zui.Key, mods: zui.Mods) void {
    h.w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } });
}

/// What a test's catalog has (#267): two monospaced families, one
/// proportional.
const test_fonts = [_]Family{ .{ .name = "Fira Code", .mono = true }, .{ .name = "Inter", .mono = false }, .{ .name = "JetBrains Mono", .mono = true } };

fn listItems(h: *Harness, buf: [][]const u8) [][]const u8 {
    var n: usize = 0;
    for (h.ui.semantics) |x| if (x.role == .list_item and n < buf.len) {
        buf[n] = x.label;
        n += 1;
    };
    return buf[0..n];
}

test "font picker (#267): a family typed is saved on Enter, a font not installed too" {
    var h: Harness = undefined;
    try h.init("{ \"font\": \"monospace\" }", null);
    defer h.deinit();
    try h.click(.combobox, "Editor font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Noto Sans Mono") });
    try h.frame();
    try testing.expectEqualStrings("monospace", h.config.font); // not yet
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Noto Sans Mono", h.config.font);
}

test "font picker (#267): the installed families, monospaced only by default, monospace first; one picked is written" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expect(h.node(.@"switch", "Show only monospaced fonts").?.state.checked);
    try h.click(.combobox, "Editor font");
    press(&h, .a, .{ .ctrl = true });
    press(&h, .backspace, .{});
    press(&h, .down, .{ .alt = true });
    try h.frame();
    try h.frame();
    var buf: [8][]const u8 = undefined;
    const mono = listItems(&h, &buf);
    try testing.expectEqual(3, mono.len);
    try testing.expectEqualStrings("monospace", mono[0]);
    try testing.expectEqualStrings("Fira Code", mono[1]);
    try testing.expectEqualStrings("JetBrains Mono", mono[2]);
    press(&h, .escape, .{});
    try h.frame();
    try h.click(.@"switch", "Show only monospaced fonts");
    try h.frame();
    try h.click(.combobox, "Editor font");
    press(&h, .a, .{ .ctrl = true });
    press(&h, .backspace, .{});
    press(&h, .down, .{ .alt = true });
    try h.frame();
    try h.frame();
    try testing.expectEqual(4, listItems(&h, &buf).len);
    press(&h, .escape, .{});
    try h.frame();
    try h.click(.combobox, "Editor font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("JetBrains") });
    try h.frame();
    press(&h, .down, .{});
    try h.frame();
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("JetBrains Mono", h.config.font);
}

test "font picker (#399): opened on a family it doesn't list, every installed family is offered, not \"No matches\"" {
    // ponytail: zui v0.12.0's combobox opens filtered by its text; fixed
    // on zui's main (z-ui#845), passing with `--fork=../z-ui`. Taken out
    // with the move to zui v0.13.0.
    if (true) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("{ \"font\": \"Iosevka Term\" }", null);
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try h.click(.combobox, "Editor font");
    press(&h, .down, .{ .alt = true });
    try h.frame();
    try h.frame();
    var buf: [8][]const u8 = undefined;
    try testing.expectEqual(3, listItems(&h, &buf).len);
    press(&h, .escape, .{});
    try h.frame();
    // The interface's too.
    try h.click(.combobox, "Interface font");
    press(&h, .down, .{ .alt = true });
    try h.frame();
    try h.frame();
    try testing.expectEqual(4, listItems(&h, &buf).len);
}

test "line height (#502): the Font section's row writes line_height a tenth a step; Reset takes it out; the terminal's is the editor's until set" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expectEqualStrings("1.0", h.node(.spinbutton, "Line height").?.value);
    try testing.expectEqualStrings("Same as the editor", h.node(.spinbutton, "Terminal line height").?.description);
    try h.click(.spinbutton, "Line height");
    press(&h, .up, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(1.1, h.config.options.line_height);
    try h.click(.button, "Reset line height");
    try h.frame();
    try h.frame();
    try testing.expectEqual(1, h.config.options.line_height);
    try h.click(.spinbutton, "Terminal line height");
    press(&h, .up, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(1.1, h.config.options.terminal_line_height.?);
    try h.click(.button, "Reset terminal line height");
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.options.terminal_line_height);
}

test "terminal font (#310): Same as the editor by default; a family picked or a size set is written; Reset takes them out" {
    var h: Harness = undefined;
    try h.init("{ \"font_size\": 15 }", null);
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expectEqualStrings("Same as the editor", h.node(.combobox, "Terminal font").?.value);
    try testing.expectEqualStrings("Same as the editor", h.node(.spinbutton, "Terminal font size").?.description);
    try h.click(.combobox, "Terminal font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Fira") });
    try h.frame();
    press(&h, .down, .{});
    try h.frame();
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Fira Code", h.config.terminal_font.?);
    try testing.expectEqualStrings("Set by you · terminal.font", h.node(.combobox, "Terminal font").?.description);
    // The size: one step up from the editor's.
    try h.click(.spinbutton, "Terminal font size");
    press(&h, .up, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(16, h.config.options.terminal_font_size.?);
    try h.click(.button, "Reset terminal font");
    try h.frame();
    try h.click(.button, "Reset terminal font size");
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.terminal_font);
    try testing.expectEqual(null, h.config.options.terminal_font_size);
    try testing.expectEqualStrings("Same as the editor", h.node(.combobox, "Terminal font").?.value);
    // Same as the editor picked: the key taken out.
    try h.click(.combobox, "Terminal font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Inter") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Inter", h.config.terminal_font.?);
    try h.click(.combobox, "Terminal font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Same as the editor") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.terminal_font);
}

test "interface font (#366): Default (Inter) by default; a family picked or a size set is written; Default takes it back" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expectEqualStrings("Inter (default)", h.node(.combobox, "Interface font").?.value);
    try h.click(.combobox, "Interface font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Fira") });
    try h.frame();
    press(&h, .down, .{});
    try h.frame();
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Fira Code", h.config.ui_font.?);
    try testing.expectEqualStrings("Set by you · ui_font", h.node(.combobox, "Interface font").?.description);
    try h.click(.spinbutton, "Interface font size");
    press(&h, .up, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(15, h.config.options.ui_font_size.?);
    // Default (Inter) picked: null, over a lower layer's.
    try h.click(.combobox, "Interface font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Inter (default)") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.ui_font);
    // #379 review: Reset takes the key out (the layer below shows again).
    try h.click(.button, "Reset interface font");
    try h.frame();
    try h.frame();
    try testing.expect(h.config.from.ui_font != .user);
    try h.click(.button, "Reset interface font size");
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.options.ui_font_size);
}

test "default profile (#311): $SHELL by default; a profile picked is written; Reset takes it out" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.profiles = &.{ "bash", "fish" };
    try h.frame();
    try testing.expectEqualStrings(default_shell, h.node(.combobox, "Default profile").?.value);
    try h.click(.combobox, "Default profile");
    try h.click(.menuitem, "fish");
    try h.frame();
    try testing.expectEqualStrings("fish", h.config.terminal_default_profile.?);
    try testing.expectEqualStrings("Set by you · terminal.default_profile", h.node(.combobox, "Default profile").?.description);
    // The default shell picked writes null: none, over a lower layer's.
    try h.click(.combobox, "Default profile");
    try h.click(.menuitem, default_shell);
    try h.frame();
    try testing.expectEqual(null, h.config.terminal_default_profile);
    try h.click(.combobox, "Default profile");
    try h.click(.menuitem, "fish");
    try h.frame();
    try h.click(.button, "Reset default profile");
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.terminal_default_profile);
}

test "terminal font (#310): Same as the editor over a lower layer's font is written as null; Reset brings that font back" {
    var h: Harness = undefined;
    try h.init("{ \"terminal.font\": \"Inter\" }", null);
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expectEqualStrings("Inter", h.config.terminal_font.?);
    try h.click(.combobox, "Terminal font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Same as the editor") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(null, h.config.terminal_font);
    try h.click(.button, "Reset terminal font");
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Inter", h.config.terminal_font.?);
}

test "font picker (#267): the fallback written second, any family; None takes it out; a third family kept" {
    var h: Harness = undefined;
    try h.init("{}", "{ \"font\": \"Fira Code, Noto Sans, Symbola\" }");
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expectEqualStrings("Fira Code", h.node(.combobox, "Editor font").?.value);
    try testing.expectEqualStrings("Noto Sans", h.node(.combobox, "Fallback font").?.value);
    try h.click(.combobox, "Fallback font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Inter") });
    try h.frame();
    press(&h, .down, .{});
    try h.frame();
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Fira Code, Inter, Symbola", h.config.font);
    try h.click(.combobox, "Fallback font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("None") });
    try h.frame();
    press(&h, .down, .{});
    try h.frame();
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Fira Code, Symbola", h.config.font);
}

test "font picker (#267): a family not installed is said; a preview of code under the rows" {
    var h: Harness = undefined;
    try h.init("{}", "{ \"font\": \"Nope Mono\" }");
    defer h.deinit();
    h.fonts = &test_fonts;
    try h.frame();
    try testing.expectEqualStrings("Set by you · font; not installed", h.node(.combobox, "Editor font").?.description);
    try testing.expect(h.node(.document, "Font preview") != null);
}

test "font picker (#267): each family once, whatever its faces; monospaced when a face is; color and bitmap fonts left out" {
    const E = zui.fonts.discovery.Entry;
    const entries = [_]E{
        .{ .family = "Inter", .style = "Regular", .path = "a", .face = 0, .fixed_pitch = false, .outlines = true },
        .{ .family = "Fira Code", .style = "Bold", .path = "b", .face = 0, .fixed_pitch = true, .outlines = true },
        .{ .family = "Fira Code", .style = "Regular", .path = "c", .face = 0, .fixed_pitch = true, .outlines = true },
        .{ .family = "Noto Color Emoji", .style = "Regular", .path = "d", .face = 0, .fixed_pitch = false, .outlines = false, .color = true },
        .{ .family = "Fixed", .style = "Regular", .path = "e", .face = 0, .fixed_pitch = true, .outlines = false },
    };
    const got = try familiesOf(testing.allocator, &entries);
    defer testing.allocator.free(got);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("Fira Code", got[0].name);
    try testing.expect(got[0].mono);
    try testing.expectEqualStrings("Inter", got[1].name);
    try testing.expect(!got[1].mono);
}

test "the window: a font typed, Enter and a close in one frame: saved, then closed" {
    var h: Harness = undefined;
    try h.init("{ \"font\": \"monospace\" }", null);
    defer h.deinit();
    h.ui.confirm_close = true; // as swala sets it: a close is asked
    try h.click(.combobox, "Editor font");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Noto Mono") });
    press(&h, .enter, .{});
    h.w.advance(1000);
    h.w.inject(.close);
    try h.frame();
    try testing.expectEqualStrings("Noto Mono", h.config.font);
    try testing.expect(h.closed);
}

test "the window: where swala draws the frame, a title bar with a Close button; Move into Main Window closes it, asking for the tab" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.ui.title_bar = .app;
    h.w.offers_decorations = false;
    h.w.decorations = .client;
    try h.frame();
    try testing.expect(h.node(.button, "Close") != null);
    const bar = h.node(.button, "Close").?.bounds;
    try testing.expect(h.node(.button, "Move into Main Window").?.bounds.y > bar.y + bar.h); // under the bar
    try h.click(.button, "Move into Main Window");
    try testing.expect(h.out.move);
    try testing.expect(h.closed);
}

test "the window: the desktop's frame, no title bar of its own" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try testing.expect(h.node(.button, "Close") == null);
    try testing.expect(h.node(.button, "Move into Main Window") != null);
}

test "folder settings (#345): the Folder tab of an untrusted folder, drawn" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"tab_width\": 6 }", false);
    defer h.deinit();
    h.ui.theme = @import("theme.zig").Theme.vscode_dark.ui;
    h.ui.follow_system = false;
    try h.click(.tab, "Folder");
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/settings_folder_dark.png");
}

test "the window in dark, light and high contrast: drawn in each theme's colors, the same rows" {
    var h: Harness = undefined;
    try h.init("{}", "{ \"tab_width\": 2 }");
    defer h.deinit();
    var count: ?usize = null;
    // Screenshots too (#89): `ZUI_UPDATE_GOLDENS=1` writes them anew.
    const goldens = [_][]const u8{ "settings_dark", "settings_light", "settings_dark_high_contrast", "settings_light_high_contrast" };
    // The default theme (#213).
    const vs = @import("theme.zig").Theme;
    for ([_]zui.Theme{ vs.vscode_dark.ui, vs.vscode_light.ui, vs.vscode_dark.ui.highContrast(), vs.vscode_light.ui.highContrast() }, goldens) |t, name| {
        h.ui.theme = t;
        h.ui.follow_system = false;
        try h.frame();
        const bm = h.w.bitmap();
        const bg = t.colors.background; // opaque: premultiplied is itself
        try testing.expectEqual(@as(u32, 0xff) << 24 | @as(u32, bg.r) << 16 | @as(u32, bg.g) << 8 | bg.b, bm.pixels[@as(usize, @intCast(bm.width)) * 700 + 5]);
        if (count) |n| try testing.expectEqual(n, h.ui.semantics.len) else count = h.ui.semantics.len;
        var path_buf: [96]u8 = undefined;
        try zui.testing.golden.expectMatchesFile(bm, try std.fmt.bufPrint(&path_buf, "src/testdata/golden/{s}.png", .{name}));
    }
}

const page_index =
    \\{ "schema": 1, "plugins": [
    \\  { "id": "pets", "name": "Pets", "version": "2.0.0", "swala": ">=0.1.0", "url": "https://x/pets.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["panels"],
    \\    "source": "https://github.com/forinda/swala-plugins/releases/download/index/index.json" },
    \\  { "id": "cats", "name": "Cats", "version": "1.0.0", "swala": ">=0.1.0", "url": "https://x/cats.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["grammars"],
    \\    "description": "Meows.", "tags": ["felines"], "source": "https://o.example/i.json" },
    \\  { "id": "rust", "name": "Rust", "version": "0.9.0", "swala": ">=0.1.0", "url": "https://x/r.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["grammars"],
    \\    "source": "https://github.com/forinda/swala-plugins/releases/download/index/index.json" },
    \\  { "id": "zig-extra", "name": "Zig Extra", "version": "1.0.0", "swala": ">=0.1.0", "url": "https://x/z.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["language_servers"],
    \\    "source": "https://github.com/forinda/swala-plugins/releases/download/index/index.json" } ] }
;

const page_installed = [_]plugin.Plugin{
    .{ .id = "pets", .name = "Pets", .version = "1.0.0", .path = "/u/pets", .source = .user, .publisher = "Ada" },
    .{ .id = "rust", .name = "Rust", .version = "1.0.0", .path = "/s/rust", .source = .distribution },
};

const pet_settings = [_]plugin.Setting{
    .{ .key = "pets.kind", .default = .{ .string = "cat" }, .choices = &.{ "cat", "dog" }, .titles = &.{ "Cat", "Dog" }, .description = "Which pet walks in the panel." },
    .{ .key = "pets.speed", .default = .{ .integer = 3 }, .minimum = 1, .maximum = 10 },
    .{ .key = "pets.sleepy", .default = .{ .boolean = true } },
    .{ .key = "pets.petName", .default = .{ .string = "Rex" } },
};
const settings_installed = [_]plugin.Plugin{
    .{ .id = "pets", .name = "Pets", .version = "1.0.0", .path = "/u/pets", .source = .user, .settings = .{ .title = "Pet panel", .properties = &pet_settings } },
};

test "General (#310 review): rows past the window's height, the terminal's and their Reset, scroll into view" {
    var h: Harness = undefined;
    try h.init("{}", "{ \"terminal.font_size\": 16 }");
    defer h.deinit();
    try h.w.resize(560, 300, 1);
    try h.frame();
    try h.frame();
    const below = h.node(.button, "Reset terminal font size").?.bounds;
    try testing.expect(below.y + below.h > 300);
    // Over the margin: a spin field under the pointer takes the wheel.
    h.w.inject(.{ .pointer_motion = .{ .x = 6, .y = 200 } });
    for (0..20) |_| {
        h.w.inject(.{ .scroll = .{ .x = 6, .y = 200, .steps_y = 3 } });
        try h.frame();
    }
    const now = h.node(.button, "Reset terminal font size").?.bounds;
    try testing.expect(now.y + now.h <= 300);
    try testing.expect(h.node(.spinbutton, "Terminal line height").?.bounds.y >= 0);
}

test "a plugin's settings page (#298 review): rows past the window's height scroll into view" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &settings_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &settings_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try h.click(.treeitem, "Pet panel");
    try h.frame();
    try h.w.resize(560, 240, 1);
    try h.frame();
    try h.frame();
    const below = h.node(.text_input, "Pet name").?.bounds;
    try testing.expect(below.y + below.h > 240);
    for (0..10) |_| {
        h.w.inject(.{ .scroll = .{ .x = 280, .y = 200, .steps_y = 3 } });
        try h.frame();
    }
    const now = h.node(.text_input, "Pet name").?.bounds;
    try testing.expect(now.y + now.h <= 240);
}

test "a plugin's settings page (#268): rows by type writing config.json, their sources, Reset; back to the plugins" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &settings_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &settings_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try h.click(.treeitem, "Pet panel");
    try h.frame();
    // #372: the plugin at the top, its version, a way to its details.
    _ = h.node(.label, "Pets") orelse return error.TestNoHeader;
    try testing.expect(h.node(.label, "Version 1.0.0") != null);
    try h.click(.button, "Show details");
    try h.frame();
    try testing.expectEqualStrings("pets", h.out.details.?);
    // Titles from the keys; a choice by its title; descriptions.
    const kind = h.node(.combobox, "Kind").?;
    try testing.expectEqualStrings("Cat", kind.value);
    try testing.expectEqualStrings("Which pet walks in the panel.", kind.description);
    try testing.expect(h.node(.@"switch", "Sleepy").?.state.checked);
    try testing.expect(h.node(.text_input, "Pet name") != null);
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/settings_plugin_page.png");
    // #298 review: a write that failed is said here too.
    h.win.failed = "config.json: AccessDenied";
    try h.frame();
    try testing.expect(h.node(.group, "Not saved") != null);
    h.win.failed = "";
    try h.frame();
    try h.click(.@"switch", "Sleepy");
    try h.frame();
    try testing.expect(!h.config.setting(&pet_settings[2]).boolean);
    try testing.expectEqual(.user, h.config.settingFrom(&pet_settings[2]).?);
    try h.click(.spinbutton, "Speed");
    press(&h, .up, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqual(4, h.config.setting(&pet_settings[1]).integer);
    try h.click(.text_input, "Pet name");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Tom") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Tom", h.config.setting(&pet_settings[3]).string);
    // Reset: back to the default.
    try h.click(.button, "Reset Sleepy");
    try h.frame();
    try testing.expect(h.config.setting(&pet_settings[2]).boolean);
    try h.click(.treeitem, "Plugins");
    try h.frame();
    try testing.expect(h.out.show_plugins);
}

fn selectedItem(h: *Harness) ?[]const u8 {
    for (h.ui.semantics) |n| if (n.role == .treeitem and n.state.selected) return n.label;
    return null;
}

/// Whether node (role, label) is within the window's height.
fn inView(h: *Harness, role: zui.semantics.Role, label: []const u8, height: f32) bool {
    const b = (h.node(role, label) orelse return false).bounds;
    return b.y >= 0 and b.y + b.h <= height;
}

test "sidebar (#344): the sections beside the rows; one picked scrolls to it, the selection follows the scroll" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try h.w.resize(800, 400, 1);
    try h.frame();
    try h.frame();
    for ([_][]const u8{ "Editor", "Appearance", "Font", "Terminal" }) |s| try testing.expect(h.node(.treeitem, s) != null);
    try testing.expect(h.node(.tree, "Settings sections") != null);
    try testing.expectEqualStrings("Editor", selectedItem(&h).?);
    try testing.expect(!inView(&h, .combobox, "Default profile", 400));
    try h.click(.treeitem, "Terminal");
    try h.frame();
    try testing.expect(inView(&h, .combobox, "Default profile", 400));
    try testing.expectEqualStrings("Terminal", selectedItem(&h).?);
    // Scrolled back to the top over the rows: Editor selected again.
    const rows = h.node(.combobox, "Default profile").?.bounds;
    h.w.inject(.{ .pointer_motion = .{ .x = 790, .y = rows.y } });
    for (0..20) |_| {
        h.w.inject(.{ .scroll = .{ .x = 790, .y = rows.y, .steps_y = -3 } });
        try h.frame();
    }
    try testing.expectEqualStrings("Editor", selectedItem(&h).?);
    // Scrolled down by hand: the next section comes to the top.
    for (0..20) |_| {
        if (!std.mem.eql(u8, selectedItem(&h).?, "Editor")) break;
        h.w.inject(.{ .scroll = .{ .x = 790, .y = rows.y, .steps_y = 1 } });
        try h.frame();
    }
    try testing.expectEqualStrings("Appearance", selectedItem(&h).?);
    // Keys: Down in the sidebar goes to the next section.
    try h.click(.treeitem, "Editor");
    press(&h, .down, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Appearance", selectedItem(&h).?);
    try testing.expect(inView(&h, .combobox, "Theme", 400));
}

test "sidebar (#344): Plugins and each plugin with settings under it open their pages" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &settings_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &settings_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try testing.expect(h.node(.radio, "Plugins") == null); // the switch is gone
    try h.click(.treeitem, "Pet panel");
    try h.frame();
    try testing.expect(h.node(.combobox, "Kind") != null);
    try testing.expectEqualStrings("Pet panel", selectedItem(&h).?);
    try h.click(.treeitem, "Plugins");
    try h.frame();
    try testing.expect(h.out.show_plugins);
    try h.click(.treeitem, "Font");
    try h.frame();
    try testing.expect(h.node(.combobox, "Editor font") != null);
}

test "search (#344): every setting by title and key, plugins' too; sections without a match left out, counts said" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &settings_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &settings_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try h.click(.search_input, "Search settings");
    h.w.inject(.{ .text = .init("size") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.spinbutton, "Font size") != null);
    try testing.expect(h.node(.spinbutton, "Terminal font size") != null);
    try testing.expect(h.node(.spinbutton, "Tab width") == null);
    try testing.expect(h.node(.treeitem, "Editor (1)") != null);
    try testing.expect(h.node(.treeitem, "Terminal (1)") != null);
    try testing.expect(h.node(.spinbutton, "Interface font size") != null); // #366
    // Under Appearance, where it's looked for (#399).
    try testing.expect(h.node(.treeitem, "Appearance (1)") != null);
    try testing.expect(h.node(.treeitem, "Font") == null and h.node(.treeitem, "Font (0)") == null);
    try testing.expect(h.node(.status, "3 settings found") != null);
    try testing.expect(h.node(.group, "Pet panel") == null);
    // By key, and a plugin's setting.
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("pets.speed") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.spinbutton, "Speed") != null);
    try testing.expect(h.node(.treeitem, "Pet panel (1)") != null);
    // Groups without a match aren't drawn, not even their headings.
    try testing.expect(h.node(.group, "Terminal") == null);
    try testing.expect(h.node(.combobox, "Kind") == null); // the plugin's other rows
    try testing.expect(h.node(.group, "Editor") == null);
    try testing.expect(h.node(.spinbutton, "Font size") == null);
    try testing.expect(h.node(.status, "1 setting found") != null);
    // Nothing: said.
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("zzzz") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.status, "No settings found") != null);
}

test "search (#353 review): a plugin picked from the search's sections opens its page" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &settings_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &settings_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try h.click(.search_input, "Search settings");
    h.w.inject(.{ .text = .init("pets.speed") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try h.click(.treeitem, "Pet panel (1)");
    try h.frame();
    try h.frame();
    // Its page, every row: not the General page.
    try testing.expect(h.node(.combobox, "Kind") != null);
    try testing.expectEqual(2, h.win.page);
}

test "narrow (#353 review): the Section dropdown lists plugins' settings though Plugins was folded in the sidebar" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &settings_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &settings_installed, .root = "/u", .version = "0.4.0" };
    h.win.plugins_open = false;
    try h.w.resize(480, 400, 1);
    try h.frame();
    try h.frame();
    try h.click(.combobox, "Section");
    try h.click(.menuitem, "Pet panel");
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.combobox, "Kind") != null);
    // The sidebar's fold kept for when it's wide again.
    try testing.expect(!h.win.plugins_open);
}

test "terminal (#353 review, #345): a default profile the folder sets: the User tab offers yours, saying the folder sets its own" {
    var h: Harness = undefined;
    try h.initFolder("{}", null, "{ \"terminal.default_profile\": \"fish\" }", true);
    defer h.deinit();
    h.profiles = &.{ "bash", "fish" };
    try h.frame();
    const row = h.node(.combobox, "Default profile").?;
    try testing.expect(!row.state.disabled);
    try testing.expectEqualStrings(default_shell, row.value);
    try testing.expect(std.mem.startsWith(u8, row.description, "This folder sets its own"));
}

const two_names = [_]plugin.Setting{
    .{ .key = "pets.catName", .default = .{ .string = "Rex" } },
    .{ .key = "pets.dogName", .default = .{ .string = "Rex" } },
};
const two_names_installed = [_]plugin.Plugin{
    .{ .id = "pets", .name = "Pets", .version = "1.0.0", .path = "/u/pets", .source = .user, .settings = .{ .title = "Pet panel", .properties = &two_names } },
};

test "search (#353 review): text typed into one plugin setting isn't carried to another the search puts in its place" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &two_names_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &two_names_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try h.click(.search_input, "Search settings");
    h.w.inject(.{ .text = .init("catName") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try h.click(.text_input, "Cat name");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Tom") });
    try h.frame();
    try testing.expectEqualStrings("Tom", h.node(.text_input, "Cat name").?.value);
    try h.click(.search_input, "Search settings");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("dogName") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Rex", h.node(.text_input, "Dog name").?.value);
}

test "folder settings (#484 review): text typed on the User tab, not saved, isn't the Folder tab's" {
    var h: Harness = undefined;
    try h.initFolder("{}", "{}", "{ \"pets.catName\": \"Rex\" }", true);
    defer h.deinit();
    var set: plugin.Set = .{ .arena = .init(testing.allocator), .plugins = &two_names_installed };
    defer set.arena.deinit();
    h.set = &set;
    h.config.deinit();
    h.config = try h.load();
    h.page = .{ .installed = &two_names_installed, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try h.click(.search_input, "Search settings");
    h.w.inject(.{ .text = .init("catName") });
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try h.click(.text_input, "Cat name");
    press(&h, .a, .{ .ctrl = true });
    h.w.inject(.{ .text = .init("Tom") });
    try h.frame();
    try testing.expectEqualStrings("Tom", h.node(.text_input, "Cat name").?.value);
    try h.click(.tab, "Folder");
    try h.frame();
    try h.frame();
    try testing.expectEqualStrings("Rex", h.node(.text_input, "Cat name").?.value);
}

test "narrow (#344): the sidebar folds into a Section dropdown above the rows" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try h.w.resize(480, 400, 1);
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.treeitem, "Editor") == null);
    try testing.expectEqualStrings("Editor", h.node(.combobox, "Section").?.value);
    try h.click(.combobox, "Section");
    try h.click(.menuitem, "Terminal");
    try h.frame();
    try testing.expect(inView(&h, .combobox, "Default profile", 400));
}

/// The Keyboard Shortcuts page shown (#583), the preset's keys in use.
fn openShortcuts(h: *Harness) !void {
    h.keys = try keymap.Keymap.preset(testing.allocator, .vscode);
    try h.frame();
    try h.click(.treeitem, "Keyboard Shortcuts");
    try h.frame();
}

fn shortcutRow(h: *Harness, prefix: []const u8) ?zui.semantics.Node {
    for (h.ui.semantics) |n| if (n.role == .list_item and std.mem.startsWith(u8, n.label, prefix)) return n;
    return null;
}

fn typeIn(h: *Harness, text: []const u8) !void {
    h.w.inject(.{ .text = .init(text) });
    try h.frame();
}

test "keyboard shortcuts (#583): the page lists each action with its keys and source; searched by name and by keys" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try openShortcuts(&h);
    _ = h.node(.list, "Keyboard shortcuts") orelse return error.TestNoList;
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "ctrl+s");
    _ = shortcutRow(&h, "Save: Ctrl+S, built in") orelse return error.TestNoSave;
    try std.testing.expectEqual(null, shortcutRow(&h, "Copy:"));
}

test "keyboard shortcuts (#583): keys recorded for a row are written to keymap.json and in force; the old ones unbound" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try openShortcuts(&h);
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "ctrl+s");
    try h.click(.list_item, shortcutRow(&h, "Save: Ctrl+S").?.label);
    try h.click(.button, "Change Keys…");
    try h.frame();
    _ = h.node(.text_input, "Keys for Save") orelse return error.TestNoRecorder;
    try std.testing.expect(h.win.shortcuts.recording());
    press(&h, .s, .{ .ctrl = true, .alt = true });
    try h.frame();
    try std.testing.expectEqualStrings("Control+Alt+S", h.node(.text_input, "Keys for Save").?.value);
    press(&h, .enter, .{});
    try h.frame();
    try std.testing.expect(!h.win.shortcuts.recording());
    var buf: [512]u8 = undefined;
    const text = try h.tmp.dir.readFile(testing.io, "user/keymap.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ctrl+alt+s\": \"save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ctrl+s\": null") != null);
    // In force: the keymap read again.
    try std.testing.expectEqualStrings("save", h.keys.?.boundTo((try keymap.parseKeys("ctrl+alt+s")).slice()).?);
    try std.testing.expectEqual(null, h.keys.?.boundTo((try keymap.parseKeys("ctrl+s")).slice()));
}

test "keyboard shortcuts (#583): Escape cancels a recording; a taken key said while recording; Reset takes the user's binding out" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "user/keymap.json", .data = "{\n  // mine\n  \"ctrl+q\": \"save\"\n}\n" });
    try openShortcuts(&h);
    const layer = [_]keymap.Keymap.Layer{.{ .dir = h.dirs[2], .path = "user", .kind = .user }};
    h.keys.?.deinit();
    h.keys = try keymap.Keymap.load(testing.allocator, testing.io, &layer, .vscode);
    try h.frame();
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "ctrl+q");
    try h.click(.list_item, shortcutRow(&h, "Save: Ctrl+Q, from your keymap.json").?.label);
    try h.click(.button, "Change Keys…");
    try h.frame();
    press(&h, .c, .{ .ctrl = true });
    try h.frame();
    try std.testing.expectEqualStrings("Control+C", h.node(.text_input, "Keys for Save").?.value);
    // The taken key its own status, read as it comes.
    try std.testing.expect(h.node(.status, "Ctrl+C is Copy's now: Enter gives it to Save.") != null);
    press(&h, .escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.win.shortcuts.recording());
    try std.testing.expect(!h.out.keymap_wrote);
    // Started from the button, the focus back on the list (#583 review).
    try std.testing.expect(h.node(.list, "Keyboard shortcuts").?.state.focused);
    try h.click(.button, "Reset");
    var buf: [512]u8 = undefined;
    const text = try h.tmp.dir.readFile(testing.io, "user/keymap.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "// mine") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ctrl+q") == null);
}

test "keyboard shortcuts (#583): the page drawn, a binding of yours the desktop takes marked" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "user/keymap.json", .data = "{ \"ctrl+alt+left\": \"save\" }" });
    h.ui.theme = @import("theme.zig").Theme.vscode_dark.ui;
    h.ui.follow_system = false;
    try openShortcuts(&h);
    const layer = [_]keymap.Keymap.Layer{.{ .dir = h.dirs[2], .path = "user", .kind = .user }};
    h.keys.?.deinit();
    h.keys = try keymap.Keymap.load(testing.allocator, testing.io, &layer, .vscode);
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "save");
    const row = shortcutRow(&h, "Save: Ctrl+Alt+Left, from your keymap.json") orelse return error.TestNoRow;
    try std.testing.expect(std.mem.indexOf(u8, row.description, "desktop") != null);
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/settings_shortcuts_dark.png");
}

test "keyboard shortcuts (#583 review): by keys alone: Enter on a row records, a held key counts once, Escape gives the row the focus back; Delete removes" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try openShortcuts(&h);
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "\"Ctrl+S\"");
    // Tab to the list, Down to Save, Enter.
    while (!(h.node(.list, "Keyboard shortcuts") orelse return error.TestNoList).state.focused) {
        press(&h, .tab, .{});
        try h.frame();
    }
    var i: usize = 0;
    while (!std.mem.startsWith(u8, (shortcutRowSelected(&h) orelse return error.TestNoRow).label, "Save: Ctrl+S")) : (i += 1) {
        if (i > 8) return error.TestNoSave;
        press(&h, .down, .{});
        try h.frame();
    }
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(h.win.shortcuts.recording());
    try std.testing.expect(h.node(.text_input, "Keys for Save").?.state.focused);
    press(&h, .k, .{ .ctrl = true });
    h.w.inject(.{ .key = .{ .sym = .k, .code = 0, .mods = .{ .ctrl = true }, .pressed = true, .repeat = true } });
    try h.frame();
    try std.testing.expectEqualStrings("Control+K", h.node(.text_input, "Keys for Save").?.value);
    press(&h, .escape, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.win.shortcuts.recording());
    try std.testing.expect(h.node(.list, "Keyboard shortcuts").?.state.focused);
    try std.testing.expect(std.mem.startsWith(u8, shortcutRowSelected(&h).?.label, "Save: Ctrl+S"));
    press(&h, .delete, .{});
    try h.frame();
    try std.testing.expect(h.out.keymap_wrote);
    var buf: [512]u8 = undefined;
    const got = try h.tmp.dir.readFile(testing.io, "user/keymap.json", &buf);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"ctrl+s\": null") != null);
}

test "keyboard shortcuts (#593 review): leaving the page while recording ends it, the keymap's keys back" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try openShortcuts(&h);
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "\"Ctrl+S\"");
    try h.click(.list_item, shortcutRow(&h, "Save: Ctrl+S").?.label);
    try h.click(.button, "Change Keys…");
    try h.frame();
    try std.testing.expect(h.win.shortcuts.recording());
    try h.click(.treeitem, "Editor");
    try h.frame();
    try std.testing.expect(!h.win.shortcuts.recording());
}

test "keyboard shortcuts (#593 review): a binding given arguments while its keys are recorded isn't changed" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try openShortcuts(&h);
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "\"Backspace\"");
    try h.click(.list_item, shortcutRow(&h, "Delete Left: Backspace").?.label);
    try h.click(.button, "Change Keys…");
    try h.frame();
    press(&h, .b, .{ .ctrl = true, .alt = true });
    try h.frame();
    // keymap.json read again meanwhile: Backspace bound with arguments.
    const layer = [_]keymap.Keymap.Layer{.{ .dir = h.dirs[2], .path = "user", .kind = .user }};
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "user/keymap.json", .data = "{ \"backspace\": {\"delete\": {\"forward\": true}} }" });
    h.keys.?.deinit();
    h.keys = try keymap.Keymap.load(testing.allocator, testing.io, &layer, .vscode);
    press(&h, .enter, .{});
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.out.keymap_wrote);
}

test "keyboard shortcuts (#593 review): Deletes come in one frame: one removal, of the row a Down before them moved to" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try openShortcuts(&h);
    try h.click(.search_input, "Search keyboard shortcuts");
    try typeIn(&h, "save");
    // Close Saved Tabs (no keys) first, Save after it.
    try h.click(.list_item, shortcutRow(&h, "Close Saved Tabs:").?.label);
    press(&h, .down, .{});
    for (0..3) |_| press(&h, .delete, .{});
    try h.frame();
    try h.frame();
    var buf: [512]u8 = undefined;
    const text = try h.tmp.dir.readFile(testing.io, "user/keymap.json", &buf);
    try std.testing.expectEqual(1, std.mem.count(u8, text, "\"ctrl+s\": null"));
}

test "keyboard shortcuts (#583 review): an unreadable keymap.json of yours makes the page read only, saying why" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "user/keymap.json", .data = "[1, 2" });
    try openShortcuts(&h);
    const layer = [_]keymap.Keymap.Layer{.{ .dir = h.dirs[2], .path = "user", .kind = .user }};
    h.keys.?.deinit();
    // The broken file is warned of on purpose.
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    h.keys = try keymap.Keymap.load(testing.allocator, testing.io, &layer, .vscode);
    try h.frame();
    var said = false;
    for (h.ui.semantics) |n| if (n.role == .status and std.mem.startsWith(u8, n.label, "Read only: your keymap.json can't be read")) {
        said = true;
    };
    try std.testing.expect(said);
    const b = h.node(.button, "Change Keys…") orelse h.node(.button, "Add Keys…");
    try std.testing.expect(b.?.state.disabled);
    try std.testing.expectEqualStrings("your keymap.json can't be read; fix it by hand first", b.?.description);
}

test "keyboard shortcuts (#583 review): searching the settings for it finds the page" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.keys = try keymap.Keymap.preset(testing.allocator, .vscode);
    try h.frame();
    try h.click(.search_input, "Search settings");
    try typeIn(&h, "shortcut");
    try h.click(.treeitem, "Keyboard Shortcuts");
    try h.frame();
    try std.testing.expect(h.node(.search_input, "Search keyboard shortcuts") != null);
}

fn shortcutRowSelected(h: *Harness) ?zui.semantics.Node {
    for (h.ui.semantics) |n| if (n.role == .list_item and n.state.selected) return n;
    return null;
}
