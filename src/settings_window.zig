//! The settings window (#82): the settings most people change, without
//! editing JSON. A window of its own (zui's `Frame.openWindow`), built
//! of zui's preference rows: tab width and line numbers, the theme and
//! its light and dark style, the font. Each row says where its value
//! comes from (`config.From`: built in, shipped, the machine's, yours);
//! a value of yours has a Reset row, which takes the key out of your
//! config.json so the layer below shows.
//!
//! A change is written at once into the user's config.json
//! (`writeSetting`): that key alone, set in place or added after the
//! last one (`jsonc.setKey`), so the user's other keys and comments
//! stay; written to a temporary file and renamed over it. A file that
//! can't be read as settings is never written: the window says so and
//! offers to open it. The app reads config.json again after a change
//! (main.zig), so the editor and the window agree.

const std = @import("std");
const zui = @import("zui");
const config = @import("config.zig");
const jsonc = @import("jsonc.zig");
const plugin = @import("plugin.zig");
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
    return writeIn(gpa, io, user_path, null, key, value);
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

/// `writeSetting`, of `outer.key` when `outer` is given (its value null
/// then never): the edit made on the same read of the file it replaces.
// ponytail: an edit saved by another program between that read and the
// rename is lost; a compare-and-retry on the file's mtime if that bites.
fn writeIn(gpa: std.mem.Allocator, io: Io, user_path: ?[]const u8, outer: ?[]const u8, key: []const u8, value: ?[]const u8) !void {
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
    } else if (value == null) return;
    const new = (if (outer) |o| setIn(gpa, old, o, key, value.?) else if (value) |v| jsonc.setKey(gpa, old, key, v) else jsonc.removeKey(gpa, old, key)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return error.Broken,
    };
    defer gpa.free(new);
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
    return writeIn(gpa, io, user_path, outer, key, value);
}

/// `text` with `outer.key` set to `value`.
fn setIn(gpa: std.mem.Allocator, text: []const u8, outer: []const u8, key: []const u8, value: []const u8) ![]u8 {
    const span = try jsonc.valueSpan(gpa, text, outer);
    const inner = if (span) |sp| (if (text[sp[0]] == '{') text[sp[0]..sp[1]] else "") else "";
    const new_inner = try jsonc.setKey(gpa, inner, key, value);
    defer gpa.free(new_inner);
    return jsonc.setKey(gpa, text, outer, std.mem.trimEnd(u8, new_inner, "\n"));
}

/// An installed plugin's row opened.
const Open = struct { on: bool = false };

/// A plugin's name by id: an installed one's, else the index's, else
/// the id.
fn nameOf(pp: PluginsPage, id: []const u8) []const u8 {
    for (pp.installed) |p| if (std.mem.eql(u8, p.id, id)) return p.name;
    if (pp.index) |ix| if (plugin_index.find(ix, id)) |e| return e.name;
    return id;
}

/// `a` is a later version than `b`; neither a version: no.
fn isNewer(a: []const u8, b: []const u8) bool {
    const va = std.SemanticVersion.parse(a) catch return false;
    const vb = std.SemanticVersion.parse(b) catch return false;
    return va.order(vb) == .gt;
}

/// An installed plugin's line: who made it, what it brings.
fn aboutOf(a: std.mem.Allocator, p: *const plugin.Plugin) ![]const u8 {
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
fn offerOf(a: std.mem.Allocator, e: *const suggest.Entry) ![]const u8 {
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
fn wordsOf(a: std.mem.Allocator, e: *const suggest.Entry) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("{s} {s}", .{ e.name, e.id });
    for (e.tags) |t| try w.print(" {s}", .{t});
    for (e.kinds) |t| try w.print(" {s}", .{t});
    for (e.languages) |t| try w.print(" {s}", .{t});
    try w.print(" {s}", .{e.description});
    return out.written();
}

/// `plugins.disabled` with `id` in it (`off`) or not, as JSON.
fn disabledWith(a: std.mem.Allocator, now: []const []const u8, id: []const u8, off: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("[");
    var n: usize = 0;
    for (now) |d| {
        if (std.mem.eql(u8, d, id)) continue;
        try w.print("{s}{f}", .{ if (n > 0) ", " else "", std.json.fmt(d, .{}) });
        n += 1;
    }
    if (off) try w.print("{s}{f}", .{ if (n > 0) ", " else "", std.json.fmt(id, .{}) });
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
};

/// A text field's text and the value it was set from (#268).
const Text = struct { buf: std.ArrayList(u8) = .empty, from: u64 = 0 };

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
fn fontParts(font: []const u8) [3][]const u8 {
    var it = std.mem.splitScalar(u8, font, ',');
    const first = std.mem.trim(u8, it.next() orelse "", " ");
    const second = std.mem.trim(u8, it.next() orelse "", " ");
    return .{ first, second, std.mem.trim(u8, it.rest(), " ") };
}

/// The font setting from its parts, empty ones left out.
fn fontJoined(a: std.mem.Allocator, parts: [3][]const u8) ![]const u8 {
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
    /// "Open config.json" was pressed: the user's file is to be opened.
    open_file: bool = false,
    /// "Move into New Window" (in the tab) or "Move into Main Window"
    /// (in the window) was pressed (#123).
    move: bool = false,
    /// Install or Update was pressed on the Plugins page: this plugin of
    /// the index is to be installed (#100).
    install: ?[]const u8 = null,
    /// Remove was pressed: this plugin of the user's folder goes.
    remove: ?[]const u8 = null,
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

const styles = [_][]const u8{ "Follow the desktop", "Always light", "Always dark" };

/// The settings window: open or not, and what its rows keep between
/// frames.
/// A setting's row on the General page, for search (#344): its title
/// and its key in config.json.
const RowName = struct { title: []const u8, key: []const u8 };

/// The General page's sections (#344), in order, with their rows.
const Section = struct { title: []const u8, rows: []const RowName };
const sections = [_]Section{
    .{ .title = "Editor", .rows = &.{ .{ .title = "Font size", .key = "font_size" }, .{ .title = "Tab width", .key = "tab_width" }, .{ .title = "Line numbers", .key = "line_numbers" }, .{ .title = "Keymap", .key = "keymap_preset" } } },
    .{ .title = "Appearance", .rows = &.{ .{ .title = "Theme", .key = "theme" }, .{ .title = "Style", .key = "theme" }, .{ .title = "High contrast theme", .key = "theme_high_contrast" }, .{ .title = "File icons", .key = "icon_set" } } },
    .{ .title = "Font", .rows = &.{ .{ .title = "Font", .key = "font" }, .{ .title = "Show only monospaced fonts", .key = "font" }, .{ .title = "Fallback font", .key = "font" } } },
    .{ .title = "Terminal", .rows = &.{ .{ .title = "Terminal font", .key = "terminal.font" }, .{ .title = "Terminal font size", .key = "terminal.font_size" }, .{ .title = "Default profile", .key = "terminal.default_profile" } } },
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
    if (p.settings.properties.len == 0 or config.Config.contains(c.disabled, p.id)) return 0;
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
const Go = union(enum) { section: usize, plugins, plugin: *const plugin.Plugin };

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
    /// Show only monospaced fonts (#267).
    mono_only: bool = true,
    /// Why the last change wasn't saved; empty when it was.
    failed_buf: [160]u8 = undefined,
    failed: []const u8 = "",
    /// The page shown: 0 General, 1 Plugins (#100), 2 a plugin's
    /// settings (#268: `settings_of`).
    page: usize = 0,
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
    /// The sidebar's Plugins row open, its plugins under it.
    plugins_open: bool = true,
    /// The sidebar's selected row.
    side_sel: usize = 0,
    /// A plugin to install once confirmed: not reviewed, or from another
    /// source than the one installed.
    confirm_buf: [64]u8 = undefined,
    confirm_len: usize = 0,

    pub fn deinit(w: *Window, gpa: std.mem.Allocator) void {
        for (w.themes.items) |n| gpa.free(n);
        w.themes.deinit(gpa);
        w.fallback.deinit(gpa);
        w.term_font.deinit(gpa);
        for (w.texts.items) |*t| t.buf.deinit(gpa);
        w.texts.deinit(gpa);
        for (w.labels.items) |n| gpa.free(n);
        w.labels.deinit(gpa);
        w.font.deinit(gpa);
        w.query.deinit(gpa);
        w.search.deinit(gpa);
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
    fn sideEntries(w: *const Window, a: std.mem.Allocator, ctx: Context, q: []const u8) ![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        for (sections, 0..) |sec, k| {
            const n = found(q, k);
            if (q.len > 0 and n == 0) continue;
            try out.append(a, .{ .label = if (q.len > 0) try std.fmt.allocPrint(a, "{s} ({d})", .{ sec.title, n }) else sec.title, .go = .{ .section = k }, .found = if (q.len > 0) n else 0 });
        }
        const pp = ctx.plugins orelse return out.items;
        var kids: std.ArrayList(Entry) = .empty;
        var total: usize = 0;
        for (pp.installed) |*p| {
            if (p.settings.properties.len == 0 or config.Config.contains(ctx.config.disabled, p.id)) continue;
            const n = pluginFound(ctx.config, p, q);
            if (q.len > 0 and n == 0) continue;
            total += n;
            try kids.append(a, .{ .label = if (q.len > 0) try std.fmt.allocPrint(a, "{s} ({d})", .{ p.settings.title, n }) else p.settings.title, .depth = 1, .go = .{ .plugin = p }, .found = if (q.len > 0) n else 0 });
        }
        if (q.len > 0 and total == 0) return out.items;
        const unfolded = w.plugins_open or q.len > 0;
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
            .plugins => if (!general and w.page == 1) return i,
            .plugin => |p| if (!general and w.page == 2 and std.mem.eql(u8, p.id, w.settings_of_buf[0..w.settings_of_len])) return i,
        };
        return if (list.len > 0) 0 else null;
    }

    /// The sidebar, a tree list "Settings sections"; where a row picked
    /// goes.
    fn sidebar(w: *Window, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, list: []const Entry, now: ?usize) !?Go {
        w.side_sel = now orelse 0;
        var l = try zui.widgets.beginList(f, @src(), rect, list.len, &w.side_sel, .{ .label = "Settings sections", .tree = true, .none_selected = now == null });
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| {
            const e = list[row.index];
            f.semantics.nodes.items[row.node].label = e.label;
            const content = try row.disclosure(e.depth, e.node);
            const inset = @round(4 * f.scale);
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

    /// Shows what a sidebar row names; a plugin's page or the Plugins
    /// page ends the search.
    fn go(w: *Window, g: Go) void {
        switch (g) {
            .section => |k| {
                w.page = 0;
                w.go_section = k;
            },
            .plugins => {
                w.page = 1;
                w.search.clearRetainingCapacity();
            },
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
        var area = f.content;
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
    pub fn build(w: *Window, f: *zui.Ui.Frame, area: zui.DrawList.Rect, ctx: Context, place: Place) !Outcome {
        const ws = zui.widgets;
        const a = f.arena;
        var out: Outcome = .{};
        const s = f.scale;
        const pad = @round(f.theme.spacing.xl * s);
        const gap = @round(f.theme.spacing.lg * s);
        var y = area.y + pad;
        const locked = ctx.user_broken or ctx.user_path == null;
        try f.add(.{ .rect = .{ .rect = area, .color = f.theme.colors.background } });
        try f.add(.{ .push_clip = area });
        defer f.add(.pop_clip) catch {};
        const full = @max(0, area.w - 2 * pad);
        // The search over every setting (#344), and the move button.
        {
            const move = if (place == .tab) "Move into New Window" else "Move into Main Window";
            const bw = @min(full, @ceil(zui.text.width(f.faces, move, f.theme.text.body * s)) + 2 * @round(f.theme.spacing.lg * s));
            const bh = ws.controlHeight(f);
            if (try ws.button(f, @src(), .{ .x = area.x + pad + full - bw, .y = y, .w = bw, .h = bh }, move, .{})) out.move = true;
            const sw = full - bw - gap;
            if (sw > 0) _ = try ws.searchField(f, @src(), .{ .x = area.x + pad, .y = y, .w = sw, .h = bh }, ctx.gpa, &w.search, .{ .label = "Search settings", .placeholder = "Search settings" });
            y += bh + gap;
        }
        const q = std.mem.trim(u8, w.search.items, " ");
        // A write that failed, said on every page.
        if (w.failed.len > 0) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = area.x + pad, .y = y, .w = full, .h = 0 }, "Not saved", w.failed, .{});
            y += try g.end() + gap;
        }
        // The sections (#344): a tree beside the rows, or a dropdown
        // above them in a narrow window.
        const side = try w.sideEntries(a, ctx, q);
        const current = w.shownEntry(ctx, side, q);
        const narrow = area.w < @round(600 * s);
        var body: zui.DrawList.Rect = .{ .x = area.x, .y = y, .w = area.w, .h = @max(0, area.y + area.h - y) };
        if (!narrow) {
            const side_w = @round(180 * s);
            const side_r: zui.DrawList.Rect = .{ .x = area.x + pad, .y = y, .w = side_w, .h = @max(0, body.h - pad) };
            if (try w.sidebar(f, side_r, side, current)) |g| w.go(g);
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
        if (q.len == 0 and w.page == 2) if (ctx.plugins) |pp| {
            for (pp.installed) |*p| if (std.mem.eql(u8, p.id, w.settings_of_buf[0..w.settings_of_len])) {
                try w.pluginSettingsPage(f, ctx, p, view, x, width, locked, &out);
                return out;
            };
            w.page = 1; // gone (removed, rescanned): back to the list
        };
        if (q.len == 0 and (w.page == 1 or w.page == 2)) if (ctx.plugins) |pp| {
            try w.pluginsPage(f, ctx, pp, view, x, width, locked, &out);
            return out;
        };
        if (ctx.plugins == null) w.page = 0;
        try w.generalPage(f, ctx, view, x, width, locked, q, &out);
        return out;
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
        if (jumped) |k| if (w.section_y[k]) |sy| {
            sc.y = sy;
            w.go_section = null;
        };
        try sc.update(f, sid, bounds);
        if (jumped != null and w.go_section == null) {
            w.pin = jumped;
            w.pin_y = sc.y;
        } else if (w.pin != null and sc.y != w.pin_y) w.pin = null;
        try sc.begin(f, view);
        const top = view.y - @as(f32, @floatCast(sc.y));
        var y = top;
        w.section_y = @splat(null);

        if (ctx.user_broken) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Your config.json can't be read", "swala won't write over it: fix it, then change settings here.", .{});
            if (try g.actionRow(@src(), "Open config.json", .{ .end_icon = zui.icons.lucide.chevron_right })) out.open_file = true;
            y += try g.end() + gap;
        } else if (ctx.user_path == null) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "No home folder", "Settings can't be saved without $HOME or $XDG_CONFIG_HOME.", .{});
            y += try g.end() + gap;
        }

        // Editor.
        if (found(q, 0) > 0) {
            w.section_y[0] = y - top;
            var ed = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Editor", "", .{});
            var size: f64 = c.options.font_size;
            if (hit(q, "Font size", "font_size") and try ed.spinRow(@src(), "Font size", &size, .{ .min = config.Options.min_font_size, .max = config.Options.max_font_size }, .{ .subtitle = sourceText(c.from.font_size), .disabled = locked }))
                out.wrote = w.write(ctx, "font_size", try std.fmt.allocPrint(a, "{d}", .{std.math.clamp(@round(size), config.Options.min_font_size, config.Options.max_font_size)})) or out.wrote;
            var tab: f64 = @floatFromInt(c.options.tab_width);
            if (hit(q, "Tab width", "tab_width") and try ed.spinRow(@src(), "Tab width", &tab, .{ .min = 1, .max = 16 }, .{ .subtitle = sourceText(c.from.tab_width), .disabled = locked }))
                out.wrote = w.write(ctx, "tab_width", try std.fmt.allocPrint(a, "{d}", .{@as(u8, @intFromFloat(std.math.clamp(@round(tab), 1, 16)))})) or out.wrote;
            var lines = c.options.line_numbers;
            if (hit(q, "Line numbers", "line_numbers") and try ed.switchRow(@src(), "Line numbers", &lines, .{ .subtitle = sourceText(c.from.line_numbers), .disabled = locked }))
                out.wrote = w.write(ctx, "line_numbers", if (lines) "true" else "false") or out.wrote;
            // Keys (#143): which editor's keys swala starts from.
            const presets = [_][]const u8{ "VS Code", "JetBrains", "Sublime Text" };
            var preset: usize = @backingInt(c.keymap_preset);
            if (hit(q, "Keymap", "keymap_preset") and try ed.comboRow(@src(), "Keymap", &presets, &preset, .{ .subtitle = sourceText(c.from.keymap_preset), .disabled = locked }))
                out.wrote = w.write(ctx, "keymap_preset", try std.fmt.allocPrint(a, "\"{t}\"", .{@as(config.KeymapPreset, @fromBackingInt(@intCast(preset)))})) or out.wrote;
            if (c.from.keymap_preset == .user and !locked and hit(q, "Keymap", "keymap_preset") and try ed.buttonRow(@src(), "Reset keymap", .{}))
                out.wrote = w.write(ctx, "keymap_preset", null) or out.wrote;
            if (c.from.font_size == .user and !locked and hit(q, "Font size", "font_size") and try ed.buttonRow(@src(), "Reset font size", .{}))
                out.wrote = w.write(ctx, "font_size", null) or out.wrote;
            if (c.from.tab_width == .user and !locked and hit(q, "Tab width", "tab_width") and try ed.buttonRow(@src(), "Reset tab width", .{}))
                out.wrote = w.write(ctx, "tab_width", null) or out.wrote;
            if (c.from.line_numbers == .user and !locked and hit(q, "Line numbers", "line_numbers") and try ed.buttonRow(@src(), "Reset line numbers", .{}))
                out.wrote = w.write(ctx, "line_numbers", null) or out.wrote;
            y += try ed.end() + gap;
        }

        // Appearance: the theme, and which of its variants shows.
        if (found(q, 1) > 0) {
            w.section_y[1] = y - top;
            var look = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Appearance", "", .{});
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
            const theme_sub = sourceText(c.from.theme);
            var now = picked;
            if (hit(q, "Theme", "theme") and try look.comboRow(@src(), "Theme", names.items, &now, .{ .subtitle = theme_sub, .disabled = locked }) and now < listed) {
                const name = values[now];
                out.wrote = w.write(ctx, "theme", try themeValue(a, name, if (choice.name != null) choice.style else .follow)) or out.wrote;
            }
            var style: usize = @backingInt(choice.style);
            if (hit(q, "Style", "theme") and try look.comboRow(@src(), "Style", &styles, &style, .{ .subtitle = "Light, dark, or as the desktop says", .disabled = locked or choice.name == null }) and choice.name != null)
                out.wrote = w.write(ctx, "theme", try themeValue(a, choice.name.?, @fromBackingInt(@intCast(style)))) or out.wrote;
            if (c.from.theme == .user and !locked and hit(q, "Theme", "theme") and try look.buttonRow(@src(), "Reset theme", .{}))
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
                if (try look.comboRow(@src(), "High contrast theme", hc_names.items, &hc_pick, .{ .subtitle = sourceText(c.from.theme_high_contrast), .disabled = locked }) and hc_pick != hc_now and hc_pick <= values.len)
                    // "Raise" written as null: a lower layer's theme doesn't
                    // come back; Reset takes the key out.
                    out.wrote = w.write(ctx, "theme_high_contrast", if (hc_pick == 0) "null" else try themeValue(a, values[hc_pick - 1], .follow)) or out.wrote;
                if (c.from.theme_high_contrast == .user and !locked and try look.buttonRow(@src(), "Reset high contrast theme", .{}))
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
            if (hit(q, "File icons", "icon_set") and try look.comboRow(@src(), "File icons", set_names.items, &set_now, .{ .subtitle = sourceText(c.from.icon_set), .disabled = locked }) and set_now < sets_listed)
                out.wrote = w.write(ctx, "icon_set", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(sets.items[set_now], .{})})) or out.wrote;
            if (c.from.icon_set == .user and !locked and hit(q, "File icons", "icon_set") and try look.buttonRow(@src(), "Reset file icons", .{}))
                out.wrote = w.write(ctx, "icon_set", null) or out.wrote;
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
            var fg = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Font", "The fallback draws the characters the font lacks", .{});
            const font_sub = if (ctx.font_env) "SWALA_FONT is set for this run" else if (installed) sourceText(c.from.font) else try std.fmt.allocPrint(a, "{s}; not installed", .{sourceText(c.from.font)});
            if (hit(q, "Font", "font")) {
                const main = try fg.comboboxRow(@src(), "Font", ctx.gpa, &w.font, mains.items, .{ .subtitle = font_sub, .disabled = locked }, .{ .allow_custom = true });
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
            if (c.from.font == .user and !locked and hit(q, "Font", "font") and try fg.buttonRow(@src(), "Reset font", .{})) {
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
            var tg = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Terminal", "", .{});
            const term_sub = if (c.terminal_font == null) same else sourceText(c.from.terminal_font);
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
            const size_sub = if (c.options.terminal_font_size == null) same else sourceText(c.from.terminal_font_size);
            if (hit(q, "Terminal font size", "terminal.font_size") and try tg.spinRow(@src(), "Terminal font size", &term_size, .{ .min = config.Options.min_font_size, .max = config.Options.max_font_size }, .{ .subtitle = size_sub, .disabled = locked }))
                out.wrote = w.write(ctx, "terminal.font_size", try std.fmt.allocPrint(a, "{d}", .{std.math.clamp(@round(term_size), config.Options.min_font_size, config.Options.max_font_size)})) or out.wrote;
            if (c.from.terminal_font == .user and !locked and hit(q, "Terminal font", "terminal.font") and try tg.buttonRow(@src(), "Reset terminal font", .{}))
                out.wrote = w.write(ctx, "terminal.font", null) or out.wrote;
            if (c.from.terminal_font_size == .user and !locked and hit(q, "Terminal font size", "terminal.font_size") and try tg.buttonRow(@src(), "Reset terminal font size", .{}))
                out.wrote = w.write(ctx, "terminal.font_size", null) or out.wrote;
            // The profile a new terminal runs (#311): $SHELL, or one offered
            // (one config.json prof_names that isn't, listed too).
            var prof_names: std.ArrayList([]const u8) = .empty;
            try prof_names.append(a, "Default shell ($SHELL)");
            try prof_names.appendSlice(a, ctx.profiles);
            var pick: usize = 0;
            if (c.terminal_default_profile) |want| {
                pick = for (ctx.profiles, 1..) |n, i| {
                    if (std.mem.eql(u8, n, want)) break i;
                } else prof_names.items.len;
                if (pick == prof_names.items.len) try prof_names.append(a, want);
            }
            const prof_sub = if (c.terminal_default_profile == null) "Ctrl+` and Ctrl+Shift+` open it" else sourceText(c.from.terminal_default_profile);
            if (hit(q, "Default profile", "terminal.default_profile") and try tg.comboRow(@src(), "Default profile", prof_names.items, &pick, .{ .subtitle = prof_sub, .disabled = locked }))
                out.wrote = w.write(ctx, "terminal.default_profile", if (pick == 0) "null" else try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(prof_names.items[pick], .{})})) or out.wrote;
            if (c.from.terminal_default_profile == .user and !locked and hit(q, "Default profile", "terminal.default_profile") and try tg.buttonRow(@src(), "Reset default profile", .{}))
                out.wrote = w.write(ctx, "terminal.default_profile", null) or out.wrote;
            y += try tg.end() + gap;
        }
        // The preview, in the font applied (a pick is applied at once).
        if (q.len == 0) {
            const text_size = c.options.font_size * f.scale;
            const line_h = @ceil(text_size * 1.5);
            const pr: zui.DrawList.Rect = .{ .x = x, .y = y, .w = width, .h = line_h * @as(f32, @floatFromInt(font_preview.len)) + 2 * gap };
            try f.describe(.{ .role = .document, .label = "Font preview", .bounds = pr });
            try f.add(.{ .rect = .{ .rect = pr, .color = f.theme.colors.surface, .radius = .all(f.theme.radii.md * f.scale) } });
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
                var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, p.settings.title, "", .{ .key = i });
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
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, p.settings.title, "", .{});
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
            const sub = st.description;
            switch (v) {
                .boolean => |b| {
                    var on = b;
                    if (try g.switchRow(@src(), title, &on, .{ .key = i, .subtitle = sub, .disabled = locked }))
                        out.wrote = w.write(ctx, st.key, if (on) "true" else "false") or out.wrote;
                },
                .integer, .number => {
                    const integer = v == .integer;
                    var n: f64 = if (integer) @floatFromInt(v.integer) else v.number;
                    const spin: ws.SpinRange = .{ .min = st.minimum orelse -1e9, .max = st.maximum orelse 1e9, .step = 1, .decimals = if (integer) 0 else 2 };
                    if (try g.spinRow(@src(), title, &n, spin, .{ .key = i, .subtitle = sub, .disabled = locked })) {
                        const json = if (integer) try std.fmt.allocPrint(a, "{d}", .{intOf(n)}) else try std.fmt.allocPrint(a, "{d}", .{n});
                        out.wrote = w.write(ctx, st.key, json) or out.wrote;
                    }
                },
                .string => |t| if (st.choices.len > 0) {
                    var k: usize = 0;
                    for (st.choices, 0..) |ch, j| if (std.mem.eql(u8, ch, t)) {
                        k = j;
                    };
                    if (try g.comboRow(@src(), title, st.titles, &k, .{ .key = i, .subtitle = sub, .disabled = locked }))
                        out.wrote = w.write(ctx, st.key, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(st.choices[k], .{})})) or out.wrote;
                } else {
                    const field = try w.textField(ctx.gpa, text_k.*, t);
                    text_k.* += 1;
                    const r = try g.entryRow(@src(), title, ctx.gpa, &field.buf, .{ .key = i, .subtitle = sub, .disabled = locked });
                    if (r.submitted and !locked) {
                        const typed = field.buf.items[0..@min(field.buf.items.len, st.max_length)];
                        if (st.fits(.{ .string = typed })) out.wrote = w.write(ctx, st.key, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(typed, .{})})) or out.wrote;
                    }
                },
                .strings => |l| {
                    // ponytail: a list edited as one line, comma-separated;
                    // a list row when settings need items with commas.
                    const joined = try std.mem.join(a, ", ", l);
                    const field = try w.textField(ctx.gpa, text_k.*, joined);
                    text_k.* += 1;
                    const r = try g.entryRow(@src(), title, ctx.gpa, &field.buf, .{ .key = i, .subtitle = sub, .disabled = locked });
                    if (r.submitted and !locked) {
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
            if (c.settingFrom(st) == .user and !locked and try g.buttonRow(@src(), try std.fmt.allocPrint(a, "Reset {s}", .{title}), .{ .key = i }))
                out.wrote = w.write(ctx, st.key, null) or out.wrote;
        }
    }

    /// Text field `k` of a plugin's settings page, set to `value` when
    /// that changed since it was last set.
    fn textField(w: *Window, gpa: std.mem.Allocator, k: usize, value: []const u8) !*Text {
        while (w.texts.items.len <= k) try w.texts.append(gpa, .{});
        const t = &w.texts.items[k];
        const h = std.hash.Wyhash.hash(1, value);
        if (t.from != h) {
            t.buf.clearRetainingCapacity();
            try t.buf.appendSlice(gpa, value);
            t.from = h;
        }
        return t;
    }

    /// The Plugins page (#100): what's installed, each turned on or off,
    /// updated or removed, over what the index offers, searched.
    fn pluginsPage(w: *Window, f: *zui.Ui.Frame, ctx: Context, pp: PluginsPage, view: zui.DrawList.Rect, x: f32, width: f32, locked: bool, out: *Outcome) !void {
        const ws = zui.widgets;
        const a = f.arena;
        const s = f.scale;
        const gap = @round(f.theme.spacing.lg * s);
        const sid = f.id(@src(), 0);
        const sc = try f.state(zui.Scroll, sid);
        const bar = @round(8 * s);
        const bounds: zui.Scroll.Bounds = .{ .hit = view, .view = view, .content_w = view.w, .content_h = w.plugins_h, .step = @round(48 * s), .bar = bar };
        try sc.update(f, sid, bounds);
        try sc.begin(f, view);
        const top = view.y - @as(f32, @floatCast(sc.y));
        var y = top;
        const busy = pp.installing != null;

        // What the last install did, or the one under way.
        const status: []const u8 = if (pp.installing) |id| try std.fmt.allocPrint(a, "Installing {s}…", .{nameOf(pp, id)}) else pp.status;
        if (status.len > 0) {
            const lh = ws.controlHeight(f);
            try ws.label(f, .{ .x = x, .y = y, .w = width, .h = lh }, status, .{});
            y += lh + gap;
        }

        // Asked first: what's not reviewed, or from another source.
        if (w.confirm_len > 0) if (pp.index) |ix| if (plugin_index.find(ix, w.confirm_buf[0..w.confirm_len])) |e| {
            const host = plugin_index.hostOf(e.source);
            const why = if (!plugin_index.reviewed(e))
                try std.fmt.allocPrint(a, "{s} isn't reviewed: it comes from {s}, not swala's plugins. A plugin runs with your permissions.", .{ e.name, if (host.len > 0) host else "elsewhere" })
            else
                try std.fmt.allocPrint(a, "This {s} comes from swala's plugins, not where the one installed came from. A plugin runs with your permissions.", .{e.name});
            var asking = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, try std.fmt.allocPrint(a, "Install {s}?", .{e.name}), "", .{});
            _ = try asking.actionRow(@src(), why, .{ .activatable = false });
            if (try asking.buttonRow(@src(), try std.fmt.allocPrint(a, "Install {s} anyway", .{e.name}), .{ .disabled = busy, .suggested = true })) {
                out.install = e.id;
                w.confirm_len = 0;
            }
            if (try asking.buttonRow(@src(), "Cancel", .{})) w.confirm_len = 0;
            y += try asking.end() + gap;
        };

        // Installed.
        var inst = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Installed", if (pp.installed.len == 0) "No plugins yet: find some below." else "", .{});
        for (pp.installed, 0..) |*p, i| {
            const newer = if (pp.index) |ix| (if (plugin_index.find(ix, p.id)) |e| (if (isNewer(e.version, p.version)) e else null) else null) else null;
            const mine = p.source == .user and pp.root != null;
            const has_settings = p.settings.properties.len > 0 and !config.Config.contains(ctx.config.disabled, p.id);
            const rows: usize = 1 + @as(usize, @intFromBool(newer != null)) + 1 + @as(usize, @intFromBool(has_settings));
            const shown = try f.state(Open, f.id(@src(), i));
            const title = try std.fmt.allocPrint(a, "{s} {s}", .{ p.name, p.version });
            if (try inst.beginExpanderRow(@src(), title, &shown.on, rows, .{ .key = i, .subtitle = try aboutOf(a, p) })) {
                var on = for (ctx.config.disabled) |d| {
                    if (std.mem.eql(u8, d, p.id)) break false;
                } else true;
                if (try inst.switchRow(@src(), try std.fmt.allocPrint(a, "Use {s}", .{p.name}), &on, .{ .key = i, .disabled = locked }))
                    out.wrote = w.writeIn(ctx, "plugins", "disabled", try disabledWith(a, ctx.config.disabled, p.id, !on)) or out.wrote;
                if (has_settings and try inst.actionRow(@src(), try std.fmt.allocPrint(a, "{s} settings", .{p.settings.title}), .{ .key = i, .end_icon = zui.icons.lucide.chevron_right })) {
                    const n = @min(p.id.len, w.settings_of_buf.len);
                    @memcpy(w.settings_of_buf[0..n], p.id[0..n]);
                    w.settings_of_len = n;
                    w.page = 2;
                    for (w.texts.items) |*t| t.from = 0; // read again
                }
                if (newer) |e| if (try inst.buttonRow(@src(), try std.fmt.allocPrint(a, "Update {s} to {s}", .{ p.name, e.version }), .{ .key = i, .disabled = busy or !mine })) {
                    var buf: [suggest.max_url]u8 = undefined;
                    const was = if (pp.io) |io| plugin_install.sourceOf(io, pp.root.?, p.id, &buf) else null;
                    const same = if (was) |src| std.mem.eql(u8, src, e.source) else false;
                    w.ask(e, same, out);
                };
                if (mine) {
                    if (try inst.buttonRow(@src(), try std.fmt.allocPrint(a, "Remove {s}", .{p.name}), .{ .key = i, .disabled = busy })) out.remove = p.id;
                } else _ = try inst.actionRow(@src(), try std.fmt.allocPrint(a, "{s} comes with your system: it can only be turned off", .{p.name}), .{ .key = i, .activatable = false });
            }
            try inst.endExpanderRow();
        }
        y += try inst.end() + gap;

        // Browse: what the index offers that isn't installed.
        if (pp.index) |ix| {
            const fh = ws.controlHeight(f);
            _ = try ws.searchField(f, @src(), .{ .x = x, .y = y, .w = width, .h = fh }, ctx.gpa, &w.query, .{ .label = "Search plugins", .placeholder = "Search plugins" });
            y += fh + gap;
            var offered: std.ArrayList(*const suggest.Entry) = .empty;
            for (ix.entries) |*e| {
                if (for (pp.installed) |p| {
                    if (std.mem.eql(u8, p.id, e.id)) break true;
                } else false) continue;
                try offered.append(a, e);
            }
            const Words = struct {
                list: []const *const suggest.Entry,
                a: std.mem.Allocator,
                pub fn label(c: @This(), k: usize) ?[]const u8 {
                    return wordsOf(c.a, c.list[k]) catch null;
                }
            };
            const q = std.mem.trim(u8, w.query.items, " ");
            const order = try f.rank(sid, q, offered.items.len, Words{ .list = offered.items, .a = a });
            var browse = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Browse", if (order.len == 0) "Nothing found." else "", .{});
            for (order) |k| {
                const e = offered.items[k];
                if (try browse.actionRow(@src(), e.name, .{ .key = k, .subtitle = try offerOf(a, e), .disabled = busy or pp.root == null or e.sha256.len != 64, .value = "Install" }))
                    w.ask(e, true, out);
            }
            y += try browse.end() + gap;
        }
        try sc.end(f);
        w.plugins_h = y - top + bar;
        try sc.bars(f, sid, bounds, f.theme.scrollbar());
    }

    /// Installs `e` at once when it's reviewed and from the source
    /// already used (`same`); else asks first.
    fn ask(w: *Window, e: *const suggest.Entry, same: bool, out: *Outcome) void {
        if (plugin_index.reviewed(e) and same) {
            out.install = e.id;
            return;
        }
        const n = @min(e.id.len, w.confirm_buf.len);
        @memcpy(w.confirm_buf[0..n], e.id[0..n]);
        w.confirm_len = n;
    }

    /// `writeSettingIn`, as `write`.
    fn writeIn(w: *Window, ctx: Context, outer: []const u8, key: []const u8, value: []const u8) bool {
        writeSettingIn(ctx.gpa, ctx.io, ctx.user_path, outer, key, value) catch |e| {
            w.failed = switch (e) {
                error.Broken => "Your config.json changed and can't be read: nothing was written.",
                error.NoHome => "There's no home folder to save settings in.",
                else => std.fmt.bufPrint(&w.failed_buf, "config.json couldn't be written: {t}.", .{e}) catch "config.json couldn't be written.",
            };
            std.log.warn("settings: {s}.{s}: {s}", .{ outer, key, w.failed });
            return false;
        };
        w.failed = "";
        return true;
    }

    /// `writeSetting`, saying why it failed in the window; true when it
    /// wrote.
    fn write(w: *Window, ctx: Context, key: []const u8, value: ?[]const u8) bool {
        writeSetting(ctx.gpa, ctx.io, ctx.user_path, key, value) catch |e| {
            w.failed = switch (e) {
                error.Broken => "Your config.json changed and can't be read: nothing was written.",
                error.NoHome => "There's no home folder to save settings in.",
                else => std.fmt.bufPrint(&w.failed_buf, "config.json couldn't be written: {t}.", .{e}) catch "config.json couldn't be written.",
            };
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

    fn init(h: *Harness, shipped: []const u8, user: ?[]const u8) !void {
        const io = testing.io;
        h.set = null;
        h.tmp = testing.tmpDir(.{});
        for ([_][]const u8{ "shipped/themes", "machine", "user" }) |d| try h.tmp.dir.createDirPath(io, d);
        try h.tmp.dir.writeFile(io, .{ .sub_path = "shipped/config.json", .data = shipped });
        if (user) |u| try h.tmp.dir.writeFile(io, .{ .sub_path = "user/config.json", .data = u });
        for (&h.dirs, [_][]const u8{ "shipped", "machine", "user" }) |*d, n| d.* = try h.tmp.dir.openDir(io, n, .{ .iterate = true });
        h.user_path = try userPath(&h.user_buf, &h.tmp);
        h.config = try h.load();
        h.font = try zui.Font.parse(zui.fonts.mono);
        h.ui = zui.Ui.init(testing.allocator);
        h.faces = .{.{ .font = &h.font, .id = try h.ui.glyphs.addFont(h.font) }};
        h.ui.faces = &h.faces;
        h.ui.reduced_motion = true;
        h.w = try .open(testing.allocator, 820, 760, 1);
        h.win = .{};
        h.closed = false;
        h.page = null;
        h.fonts = &.{};
        h.profiles = &.{};
        h.out = .{};
        try h.frame();
    }

    fn deinit(h: *Harness) void {
        h.w.close();
        h.ui.deinit();
        h.win.deinit(testing.allocator);
        h.config.deinit();
        for (&h.dirs) |*d| d.close(testing.io);
        h.tmp.cleanup();
    }

    fn load(h: *Harness) !config.Config {
        return config.Config.loadWith(testing.allocator, testing.io, &.{
            .{ .dir = h.dirs[0], .path = "shipped", .kind = .shipped },
            .{ .dir = h.dirs[1], .path = "machine", .kind = .machine },
            .{ .dir = h.dirs[2], .path = "user", .kind = .user },
        }, h.set);
    }

    fn build(h: *Harness, f: *zui.Ui.Frame) !void {
        const out = try h.win.buildWindow(f, .{ .gpa = testing.allocator, .io = testing.io, .config = &h.config, .user_path = h.user_path, .user_broken = h.config.broken & 4 != 0, .plugins = h.page, .fonts = h.fonts, .profiles = h.profiles });
        if (out.open_file) h.out.open_file = true;
        if (out.install) |x| h.out.install = x;
        if (out.remove) |x| h.out.remove = x;
        if (out.move) h.out.move = true;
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
};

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
    try testing.expectEqualStrings("Set by you", h.node(.spinbutton, "Tab width").?.description);
    try testing.expectEqualStrings("Shipped with swala", h.node(.@"switch", "Line numbers").?.description);
    try testing.expect(h.node(.button, "Reset tab width") != null);
    try testing.expect(h.node(.button, "Reset line numbers") == null);
    try h.click(.@"switch", "Line numbers");
    try testing.expect(!h.config.options.line_numbers);
    const after = try h.userText();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("{\n  // mine\n  \"tab_width\": 2,\n  \"line_numbers\": false\n}\n", after);
    try h.frame();
    try testing.expectEqualStrings("Set by you", h.node(.@"switch", "Line numbers").?.description);
    try h.click(.button, "Reset tab width");
    try testing.expectEqual(4, h.config.options.tab_width);
    try h.frame();
    try testing.expectEqualStrings("Shipped with swala", h.node(.spinbutton, "Tab width").?.description);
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
    try testing.expectEqualStrings("Set by you", h.node(.combobox, "Theme").?.description); // applies at once: no restart said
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
    h.w.inject(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = true } });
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
    try h.click(.combobox, "Font");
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
    try h.click(.combobox, "Font");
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
    try h.click(.combobox, "Font");
    press(&h, .a, .{ .ctrl = true });
    press(&h, .backspace, .{});
    press(&h, .down, .{ .alt = true });
    try h.frame();
    try h.frame();
    try testing.expectEqual(4, listItems(&h, &buf).len);
    press(&h, .escape, .{});
    try h.frame();
    try h.click(.combobox, "Font");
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
    try testing.expectEqualStrings("Set by you", h.node(.combobox, "Terminal font").?.description);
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

test "default profile (#311): $SHELL by default; a profile picked is written; Reset takes it out" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    h.profiles = &.{ "bash", "fish" };
    try h.frame();
    try testing.expectEqualStrings("Default shell ($SHELL)", h.node(.combobox, "Default profile").?.value);
    try h.click(.combobox, "Default profile");
    try h.click(.menuitem, "fish");
    try h.frame();
    try testing.expectEqualStrings("fish", h.config.terminal_default_profile.?);
    try testing.expectEqualStrings("Set by you", h.node(.combobox, "Default profile").?.description);
    // The default shell picked writes null: none, over a lower layer's.
    try h.click(.combobox, "Default profile");
    try h.click(.menuitem, "Default shell ($SHELL)");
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
    try testing.expectEqualStrings("Fira Code", h.node(.combobox, "Font").?.value);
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
    try testing.expectEqualStrings("Set by you; not installed", h.node(.combobox, "Font").?.description);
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
    try h.click(.combobox, "Font");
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
    try testing.expect(h.node(.spinbutton, "Terminal font size").?.bounds.y >= 0);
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
    try openPlugins(&h);
    try h.click(.button, "Pets 1.0.0");
    try h.frame();
    try h.click(.button, "Pet panel settings");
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
    try openPlugins(&h);
    try h.click(.button, "Pets 1.0.0");
    try h.frame();
    try h.click(.button, "Pet panel settings");
    try h.frame();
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
    try testing.expect(h.node(.button, "Pets 1.0.0") != null);
}

/// Opens the Plugins page.
fn openPlugins(h: *Harness) !void {
    try h.click(.treeitem, "Plugins");
    try h.frame();
}

test "the Plugins page (#100): installed plugins turned on and off, updated, removed; a distribution's only turned off" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var index = try suggest.parse(testing.allocator, page_index);
    defer index.deinit();
    h.page = .{ .installed = &page_installed, .index = &index, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try openPlugins(&h);
    try testing.expect(h.node(.button, "Pets 1.0.0") != null);
    try h.click(.button, "Pets 1.0.0");
    try h.frame();
    // Turned off: plugins.disabled.
    try h.click(.@"switch", "Use Pets");
    try testing.expect(h.out.wrote);
    try testing.expectEqualStrings("pets", h.config.disabled[0]);
    try h.frame();
    try h.click(.@"switch", "Use Pets");
    try testing.expectEqual(0, h.config.disabled.len);
    // A newer version in the index, from another source than the one
    // installed (none said): asked first, nothing started.
    try h.click(.button, "Update Pets to 2.0.0");
    try testing.expectEqual(null, h.out.install);
    try testing.expect(h.node(.button, "Install Pets anyway") != null);
    try h.click(.button, "Cancel");
    try testing.expect(h.node(.button, "Install Pets anyway") == null);
    // From the source it came from: at once.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    try h.tmp.dir.createDirPath(testing.io, "plugins/pets");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "plugins/pets/.source", .data = plugin_index.default_source });
    const root = try std.fmt.bufPrint(&root_buf, "{s}/plugins", .{h.user_path[0 .. h.user_path.len - "/user".len]});
    h.page.?.root = root;
    h.page.?.io = testing.io;
    try h.frame();
    try h.click(.button, "Update Pets to 2.0.0");
    try testing.expectEqualStrings("pets", h.out.install.?);
    try h.click(.button, "Remove Pets");
    try testing.expectEqualStrings("pets", h.out.remove.?);
    // A distribution's: no Remove.
    try h.click(.button, "Rust 1.0.0");
    try h.frame();
    try testing.expect(h.node(.button, "Remove Rust") == null);
    try testing.expect(h.node(.button, "Update Rust to 0.9.0") == null); // older
    // While a download runs: nothing else starts.
    h.out.remove = null;
    h.page.?.installing = "cats";
    try h.frame();
    try h.click(.button, "Remove Pets");
    try testing.expectEqual(null, h.out.remove);
    try testing.expect(h.node(.label, "Rust comes with your system: it can only be turned off") != null);
}

test "the Plugins page (#100): the index searched, Install, another source said, an install under way and a failure shown" {
    var h: Harness = undefined;
    try h.init("{}", null);
    defer h.deinit();
    var index = try suggest.parse(testing.allocator, page_index);
    defer index.deinit();
    h.page = .{ .installed = &page_installed, .index = &index, .root = "/u", .version = "0.4.0" };
    try h.frame();
    try openPlugins(&h);
    // Not installed ones, with what they bring; another source's said.
    try testing.expect(h.node(.button, "Cats") != null);
    try testing.expect(h.node(.button, "Zig Extra") != null);
    try testing.expect(h.node(.button, "Pets") == null); // installed
    var said = false;
    for (h.ui.semantics) |n| if (std.mem.indexOf(u8, n.description, "Not reviewed: from o.example") != null) {
        said = true;
    };
    try testing.expect(said);
    // Search by tag.
    try h.click(.search_input, "Search plugins");
    h.w.inject(.{ .text = .init("felines") });
    try h.frame();
    try h.frame();
    try testing.expect(h.node(.button, "Cats") != null);
    try testing.expect(h.node(.button, "Zig Extra") == null);
    // Not reviewed: asked first, saying where it's from.
    try h.click(.button, "Cats");
    try testing.expectEqual(null, h.out.install);
    try testing.expect(h.node(.label, "Cats isn't reviewed: it comes from o.example, not swala's plugins. A plugin runs with your permissions.") != null);
    try h.click(.button, "Install Cats anyway");
    try testing.expectEqualStrings("cats", h.out.install.?);
    try testing.expect(h.node(.button, "Install Cats anyway") == null);
    // Under way: said, and nothing else starts.
    h.out.install = null;
    h.page.?.installing = "cats";
    try h.frame();
    try testing.expect(h.node(.label, "Installing Cats…") != null);
    try h.click(.button, "Cats");
    try testing.expectEqual(null, h.out.install);
    // A failure, said on the page.
    h.page.?.installing = null;
    h.page.?.status = "Cats couldn't be downloaded: Network.";
    try h.frame();
    try testing.expect(h.node(.label, "Cats couldn't be downloaded: Network.") != null);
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
    try testing.expect(h.node(.button, "Pets 1.0.0") != null);
    try h.click(.treeitem, "Font");
    try h.frame();
    try testing.expect(h.node(.combobox, "Font") != null);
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
    try testing.expect(h.node(.treeitem, "Appearance") == null and h.node(.treeitem, "Appearance (0)") == null);
    try testing.expect(h.node(.status, "2 settings found") != null);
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
