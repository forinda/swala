// SPDX-License-Identifier: MIT

//! swala's start (#26): what is set up before the window opens, and how
//! long each part took, up to the first frame shown.
//!
//! `Startup.init` reads the settings (config.json), finds and loads the
//! fonts, picks the theme, sets up syntax highlighting, opens the file
//! and makes the view with its keys: `main` and the startup benchmark
//! both run it, so the numbers are of what users run.
//!
//! `Phases` times each part from `main`: once the first frame is shown,
//! swala logs one line (scope `startup`, level info):
//!
//! ```text
//! first frame 84.2 ms after main: config 0.3, fonts 61.0 (catalog scanned), theme 0.1, …
//! ```
//!
//! `SWALA_LOG=startup:info swala file.zig` shows it.
// ponytail: "shown" is the first frame handed to the compositor
// (`wl_surface.commit`), not pixels on screen; wp-presentation-time in
// zui would give the latter. The time from exec to `main` (the loader)
// isn't logged: `hyperfine` with `SWALA_STARTUP_EXIT=1` sees it.

const std = @import("std");
const zui = @import("zui");
const View = @import("view.zig").View;
const languages = @import("syntax/languages.zig");
const themeMod = @import("theme.zig");
const configMod = @import("config.zig");
const watchMod = @import("watch.zig");
const layersMod = @import("layers.zig");
const plugin = @import("plugin.zig");
const suggest = @import("suggest.zig");
const plugin_index = @import("plugin_index.zig");
const build_options = @import("build_options");
const release_notes = @import("release_notes.zig");
const Keymap = @import("keymap.zig").Keymap;
const Files = @import("files.zig").Files;
const Rope = @import("rope.zig").Rope;
const crash = @import("syntax/crash.zig");
const highlight = @import("syntax/highlight.zig");
const Background = @import("syntax/Background.zig");

const d = zui.fonts.discovery;

/// The parts of a start, in order. `window` (the Wayland connection),
/// `servers` (screen readers, the desktop's settings, watches, remote
/// commands) and `run` (the frame loop's own set-up, up to the first
/// build) are timed by `main` only.
/// Fonts `Startup.setFont` replaced.
const Retired = struct { loaded: d.Loaded, faces: []zui.text.Face };

pub const Phase = enum { config, fonts, theme, syntax, file, view, keymap, window, servers, run, first_frame };

/// How long each phase took, in nanoseconds.
pub const Phases = struct {
    ns: std.EnumArray(Phase, u64) = .initFill(0),
    /// Whether the font catalog came from the cache.
    catalog: enum { none, scanned, cached } = .none,
    /// The first frame shown: build, render, present (`Ui.last_frame`).
    frame: zui.Ui.FrameTime = .{},
    /// When the last phase ended.
    last: std.Io.Timestamp = .zero,

    /// Starts timing now.
    pub fn begin(io: std.Io) Phases {
        return .{ .last = .now(io, .awake) };
    }

    /// Adds the time since the last mark to `phase`.
    pub fn mark(p: *Phases, io: std.Io, phase: Phase) void {
        const t: std.Io.Timestamp = .now(io, .awake);
        const took: u64 = @intCast(@max(0, p.last.durationTo(t).toNanoseconds()));
        p.ns.set(phase, p.ns.get(phase) + took);
        p.last = t;
    }

    /// Records the first frame shown (its time is `first_frame`).
    pub fn firstFrame(p: *Phases, t: zui.Ui.FrameTime) void {
        p.frame = t;
        p.ns.set(.first_frame, t.total());
    }

    /// All phases together.
    pub fn total(p: *const Phases) u64 {
        var sum: u64 = 0;
        for (p.ns.values) |v| sum += v;
        return sum;
    }

    /// "first frame 84.2 ms after main: config 0.3, fonts 61.0 (catalog
    /// cached), …, first frame 11.4 (build 3.1, render 7.9, present
    /// 0.4)", milliseconds.
    pub fn format(p: Phases, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("first frame {d:.1} ms after main:", .{ms(p.total())});
        var name_buf: [16]u8 = undefined;
        for (std.enums.values(Phase), 0..) |phase, i| {
            try w.print("{s} {s} {d:.1}", .{ if (i == 0) "" else ",", spaced(&name_buf, @tagName(phase)), ms(p.ns.get(phase)) });
            if (phase == .fonts and p.catalog != .none) try w.print(" (catalog {t})", .{p.catalog});
        }
        try w.print(" (build {d:.1}, render {d:.1}, present {d:.1})", .{ ms(p.frame.build_ns), ms(p.frame.render_ns), ms(p.frame.present_ns) });
    }
};

const testing = std.testing;

test "Phases add up and format in order, in milliseconds" {
    var p: Phases = .{};
    p.ns.set(.config, 300_000);
    p.ns.set(.fonts, 61_000_000);
    p.ns.set(.window, 9_800_000);
    p.catalog = .cached;
    p.firstFrame(.{ .build_ns = 3_100_000, .render_ns = 7_900_000, .present_ns = 400_000 });
    try testing.expectEqual(82_500_000, p.total());
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try p.format(&w);
    try testing.expectEqualStrings("first frame 82.5 ms after main: config 0.3, fonts 61.0 (catalog cached), theme 0.0, syntax 0.0, file 0.0, view 0.0, keymap 0.0, window 9.8, servers 0.0, run 0.0, first frame 11.4 (build 3.1, render 7.9, present 0.4)", w.buffered());
}

test "a mark adds the time since the last one to its phase" {
    var p: Phases = .begin(testing.io);
    // Two clock reads can be equal (Windows' clock is coarse): each mark
    // waits until the clock has moved.
    const Wait = struct {
        fn moved(phases: *const Phases) void {
            while (phases.last.durationTo(.now(testing.io, .awake)).toNanoseconds() <= 0) {}
        }
    };
    Wait.moved(&p);
    p.mark(testing.io, .config);
    Wait.moved(&p);
    p.mark(testing.io, .config);
    Wait.moved(&p);
    p.mark(testing.io, .fonts);
    try testing.expect(p.ns.get(.config) > 0);
    try testing.expect(p.ns.get(.fonts) > 0);
    try testing.expectEqual(p.ns.get(.config) + p.ns.get(.fonts), p.total());
}

/// Everything set up before the window opens, kept as long as swala
/// runs (pointers into it are kept: it doesn't move once `init` began).
pub const Startup = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    phases: Phases,

    /// The folders settings are read from, least specific first, the
    /// user's ~/.config/swala last (layers.zig).
    layers: layersMod.Layers = .{},
    /// config.json's and keymap.json's stamps before they were read: an
    /// edit made before the watches start is seen.
    config_seen: u64 = 0,
    keys_seen: u64 = 0,
    /// The plugins folders' stamp before they were scanned (#275): an
    /// install finishing during startup is seen by the watch.
    plugins_seen: u64 = 0,
    /// The plugins found (plugin.zig); the config points into them.
    plugins: plugin.Set,
    /// Sets replaced while swala ran (`rescanPlugins`), kept until
    /// `deinit`: open files' languages may point into them.
    // ponytail: a set per install or removal kept for the run (a few
    // KiB each).
    old_plugins: std.ArrayList(plugin.Set),
    /// Where plugins are looked for.
    places: layersMod.Places,
    config: configMod.Config,

    catalog: ?d.Catalog = null,
    loaded: d.Loaded,
    /// The text's fonts, and the bundled sans for widgets before them.
    faces: []zui.text.Face,
    /// The terminal's own fonts (`terminal.font`, #310); none: the
    /// text's.
    term_loaded: ?d.Loaded = null,
    term_faces: []zui.text.Face = &.{},
    /// The interface's fonts (#366): `ui_font`'s, the bundled Inter,
    /// then fallbacks; never the text's unless `ui_font` names them.
    ui_loaded: d.Loaded,
    ui_faces: []zui.text.Face,
    /// The interface's fonts were made with the catalog (its system
    /// fallbacks in); else made again once it's read (#379 review).
    ui_with_catalog: bool = false,
    /// The text's fonts were made with the catalog, its fallbacks in
    /// (#503); else made again once it's read (`catchUpUiFonts`).
    text_with_catalog: bool = false,
    /// The terminal's fonts were looked up with the catalog at hand (or
    /// none is set): no catching up when it comes.
    term_with_catalog: bool = true,
    /// Fonts replaced while swala ran (`setFont`), kept until `deinit`.
    retired: std.ArrayList(Retired),
    /// Fonts replaced, let go of at the start of the next frame
    /// (`releaseDying`): a change made inside a frame's build leaves
    /// that frame drawing with them.
    dying: std.ArrayList(Retired) = .empty,
    /// What startup read; fonts read it again (`setFont`).
    env: *const std.process.Environ.Map,
    /// The theme's two variants (they own what they hold), and the one
    /// drawn, a copy of one of them that highlighters point at.
    themes: themeMod.Pair,
    theme: themeMod.Theme,

    /// ~/.local/state/swala: grammars' crash flags.
    state_buf: [std.fs.max_path_bytes]u8 = undefined,
    state_dir: ?std.Io.Dir = null,
    flags: crash.Flags,
    /// This process's flag names, for `crash.Names.install` (`main`:
    /// signal handlers are the process's, not a test's).
    flag_names: crash.Names = undefined,
    set: highlight.Set,

    files: Files,
    /// The file shown (untitled when none was named).
    opened: *Files.Open,
    view: View,
    /// Why `init` failed with `error.CannotOpen`.
    open_error: anyerror = error.Unexpected,
    /// What's New to show (#586): looked at before anything this run
    /// writes into the state folder (`signals` runs only).
    upgrade: release_notes.Upgrade = .none,

    /// Sets everything up for `path` (null: an untitled document) in
    /// `env`, the fonts and theme into `ui`, timing each phase from
    /// `phases`. The file not opened: `error.CannotOpen`, the reason in
    /// `open_error`. `signals`: the crash flags' Ctrl-C handler is
    /// installed before any parse starts (`main` only: handlers are the
    /// process's). After an error `ui` is only fit to be deinitialized:
    /// its glyph cache holds fonts whose bytes are gone.
    pub fn init(s: *Startup, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, ui: *zui.Ui, path: ?[]const u8, phases: Phases, signals: bool) !void {
        s.gpa = gpa;
        s.io = io;
        s.phases = phases;
        s.open_error = error.Unexpected;
        const wake: Rope.Done = .{ .ctx = ui, .call = struct {
            fn call(ctx: *anyopaque) void {
                const u: *zui.Ui = @ptrCast(@alignCast(ctx));
                u.wake();
            }
        }.call };

        // Settings: config.json in layers, shipped, the machine's, the
        // user's ~/.config/swala (layers.zig, config.zig).
        s.layers = .{};
        const places: layersMod.Places = .{
            .home = env.get("HOME"),
            .xdg_config_home = env.get("XDG_CONFIG_HOME"),
            .xdg_config_dirs = env.get("XDG_CONFIG_DIRS"),
            .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
            .xdg_data_home = env.get("XDG_DATA_HOME"),
        };
        s.layers.open(io, places);
        // The user's folder made when it isn't there, so it's a layer (and
        // watched) from the start: the settings window writes into it.
        if (!s.layers.has_user) if (s.layers.user_path) |p| {
            if (std.Io.Dir.cwd().createDirPath(io, p)) {
                s.layers.close(io);
                s.layers.open(io, places);
            } else |e| std.log.info("{s}: {t}; settings can't be saved there", .{ p, e });
        };
        errdefer s.layers.close(io);
        s.config_seen = watchMod.stamp(io, s.layers.dirs(), configMod.file_name);
        s.keys_seen = watchMod.stamp(io, s.layers.dirs(), Keymap.file_name);
        // Plugins: folders in the data folders (#96), between the
        // machine's layer and the user's.
        // An install or removal cut short (#98) left its folder behind.
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const plugins_root = plugin.userRoot(&root_buf, places);
        if (plugins_root) |r| @import("plugin_install.zig").cleanup(io, r);
        s.places = places;
        s.old_plugins = .empty;
        {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const rs = try plugin.roots(arena.allocator(), places);
            const paths = try arena.allocator().alloc([]const u8, rs.len);
            for (rs, paths) |r, *x| x.* = r.path;
            s.plugins_seen = watchMod.stampPlugins(io, paths);
        }
        s.plugins = try plugin.scan(gpa, io, places, build_options.version);
        errdefer s.plugins.deinit();
        if (s.plugins.plugins.len > 0) {
            var line: std.Io.Writer.Allocating = .init(gpa);
            defer line.deinit();
            for (s.plugins.plugins, 0..) |p, i| line.writer.print("{s}{s} {s}", .{ if (i > 0) ", " else "", p.id, p.version }) catch {};
            std.log.info("plugins: {s}", .{line.written()});
        }
        // Every plugin's languages while config.json is read, so its
        // `file_types` can name them; then only the enabled ones'.
        try s.allPluginLanguages();
        errdefer languages.plugins = &.{};
        s.config = try configMod.Config.loadWith(gpa, io, s.layers.all(), &s.plugins);
        errdefer s.config.deinit();
        try s.enabledPluginLanguages(s.config.enabled);
        s.phases.mark(io, .config);

        // Fonts: `font` in config.json, or $SWALA_FONT for one run: tried
        // left to right per character, as family names, .ttf/.ttc paths or
        // `monospace`; the bundled mono font is always in the list (last
        // unless the setting names it earlier). SWALA_FONT_DISCOVERY=off
        // skips scanning system fonts.
        s.env = env;
        s.catalog = null;
        s.retired = .empty;
        s.dying = .empty;
        errdefer if (s.catalog) |*c| c.deinit();
        // The catalog read once when any font setting names a family, so
        // the text's fonts get the system's fallbacks too (#503).
        const text_font = env.get("SWALA_FONT") orelse s.config.font;
        if (!std.mem.eql(u8, env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and (d.wantsCatalog(text_font) or
            (if (s.config.ui_font) |u| d.wantsCatalog(u) else false) or (if (s.config.terminal_font) |t| d.wantsCatalog(t) else false)))
            s.catalog = try catalogFor(gpa, io, env);
        try s.loadFonts(ui, text_font);
        errdefer {
            gpa.free(s.faces);
            s.loaded.deinit();
        }
        try s.loadUiFonts(ui, s.config.ui_font);
        errdefer {
            gpa.free(s.ui_faces);
            s.ui_loaded.deinit();
        }
        s.term_loaded = null;
        s.term_faces = &.{};
        s.loadTerminalFonts(ui, s.config.terminal_font) catch |e| std.log.warn("terminal.font: {t}; the editor's font instead", .{e});
        errdefer s.freeTerminalFonts();
        if (s.catalog) |c| s.phases.catalog = if (c.cached) .cached else .scanned;
        errdefer ui.faces = &.{};
        s.phases.mark(io, .fonts);

        // The theme: `theme` in config.json, a light and a dark variant
        // (theme.zig's `Pair`), from `themes/` in each settings layer, the
        // user's first; drawn as the desktop's color scheme says (dark
        // until it says, `App.followScheme`).
        if (env.get("SWALA_THEME") != null) std.log.warn("SWALA_THEME is no longer read: set \"theme\" in config.json", .{});
        var theme_buf: [layersMod.max_layers]std.Io.Dir = undefined;
        var own_themes: usize = 0;
        const theme_dirs = layersMod.openSubOwn(s.layers.all(), io, "themes", &theme_buf, &own_themes);
        defer for (theme_dirs) |*dir| dir.close(io);
        // The user's, then the enabled plugins' (#86), then the rest.
        s.themes = themeMod.Pair.loadWith(gpa, io, theme_dirs, own_themes, s.config.enabled, s.config.theme.light, s.config.theme.dark);
        errdefer s.themes.deinit();
        s.theme = s.themes.dark;
        ui.theme = s.theme.ui;
        s.phases.mark(io, .theme);

        // Syntax highlighting, for the languages swala has grammars for
        // (by the file's extension, else its first line): parsed on a worker
        // thread, which wakes the frame loop when a tree is in (files.zig).
        //
        // Safety limits (#259): files over $SWALA_SYNTAX_MAX_MB (16) and
        // parses over $SWALA_SYNTAX_BUDGET_MS (3000) are colored by a small
        // lexer instead; a grammar that crashed swala (its flag left in
        // ~/.local/state/swala) isn't run again until the flag is deleted.
        s.state_dir = if (crash.stateDir(&s.state_buf, env.get("XDG_STATE_HOME"), env.get("HOME"))) |p|
            std.Io.Dir.cwd().createDirPathOpen(io, p, .{ .open_options = .{ .iterate = true } }) catch |e| blk: {
                std.log.warn("{s}: {t}; grammars' crash flags not kept", .{ p, e });
                break :blk null;
            }
        else
            null;
        errdefer if (s.state_dir) |*dir| dir.close(io);
        s.flags = .init(io, s.state_dir);
        if (s.state_dir) |dir| {
            var names: [languages.max][]const u8 = undefined;
            var n: usize = 0;
            for ([_][]const *const languages.Language{ &languages.all, languages.plugins }) |list| for (list) |l| {
                names[n] = l.names[0];
                n += 1;
            };
            s.flag_names.init(dir, s.flags.pid, names[0..n]);
            // Ctrl-C mid-parse isn't a crash: the handler removes our flags.
            if (signals) s.flag_names.install();
            s.flags.path = crash.stateDir(&s.state_buf, env.get("XDG_STATE_HOME"), env.get("HOME")).?;
        }
        s.upgrade = .none;
        if (signals) if (s.state_dir) |dir| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            s.upgrade = release_notes.look(io, dir, build_options.version, try release_notes.sections(arena.allocator(), release_notes.changelog));
        };
        s.set = highlight.Set.init(gpa, &s.theme);
        s.set.flags = &s.flags;
        errdefer s.set.deinit();
        s.phases.mark(io, .syntax);

        // The files open: the one named, then those project search opens.
        s.files = .{ .gpa = gpa, .io = io, .dir = std.Io.Dir.cwd(), .wake = wake, .config = &s.config, .set = &s.set, .parsing = .{
            .max_bytes = envNumber(env, "SWALA_SYNTAX_MAX_MB", Background.default_max_bytes >> 20) << 20,
            .budget_ms = envNumber(env, "SWALA_SYNTAX_BUDGET_MS", Background.default_budget_ms),
            .flags = &s.flags,
        } };
        errdefer s.files.deinit();
        s.opened = if (path) |p| s.files.open(p) catch |e| {
            s.open_error = e;
            return error.CannotOpen;
        } else blk: {
            const u = try s.files.untitled();
            u.stand_in = true;
            break :blk u;
        };
        try s.files.parse(s.opened);
        s.phases.mark(io, .file);

        s.view = try View.init(gpa, s.faces, &s.opened.doc.editor);
        s.view.terminal_faces = s.term_faces;
        errdefer s.view.deinit();
        try s.view.show(&s.opened.doc.editor, &s.opened.doc, s.opened.syntax());
        // Project search (Ctrl+Shift+F) in the working folder, on threads.
        s.view.project.background = .{ .io = io, .wake = wake };
        s.view.project.global_ignore = .{ .home = env.get("HOME"), .xdg_config_home = env.get("XDG_CONFIG_HOME") };
        s.view.files = &s.files;
        // The recent folders and files (#122), for the Welcome tab.
        if (s.state_dir) |dir| {
            s.view.recent = .load(io, dir);
            s.view.recent_store = .{ .io = io, .dir = dir };
            // The folders trusted (#152).
            s.view.trust = try .load(gpa, io, dir);
            s.view.trust_store = .{ .io = io, .dir = dir };
            // Plugins said not to suggest (#217).
            const declined = try suggest.loadDeclined(gpa, io, dir);
            defer gpa.free(declined);
            s.view.suggestion.declined.ensureTotalCapacity(gpa, declined.len) catch |e| {
                for (declined) |id| gpa.free(id);
                return e;
            };
            s.view.suggestion.declined.appendSliceAssumeCapacity(declined);
            s.view.suggestion.store = .{ .io = io, .dir = dir };
        }
        // The plugins index swala keeps (#98), for suggestions (#217).
        s.view.suggestion.on = s.config.suggest;
        {
            const pa = s.plugins.arena.allocator();
            try s.listInstalled(&s.config);
            // Install puts plugins in the user's folder (#98).
            if (plugins_root) |r| s.view.suggestion.plugins = .{ .io = io, .root = try pa.dupe(u8, r), .version = build_options.version };
        }
        var index_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (suggest.indexPath(&index_buf, env.get("XDG_CACHE_HOME"), env.get("HOME"))) |index_path| {
            // Fetched from plugins.sources once a day (#98); copied, as a
            // reload frees the config's.
            const pa = s.plugins.arena.allocator();
            const sources = try pa.alloc([]const u8, s.config.sources.len);
            for (sources, s.config.sources) |*to, x| to.* = try pa.dupe(u8, x);
            s.view.suggestion.refresh = .{ .io = io, .path = try pa.dupe(u8, index_path), .sources = sources };
            // Only when fetched from these sources (review of #256).
            if (try plugin_index.cachedFor(gpa, io, index_path, sources)) |bytes| {
                defer gpa.free(bytes);
                s.view.suggestion.index = try suggest.parse(gpa, bytes);
            }
        }
        s.phases.mark(io, .view);

        // keymap.json over the default keys (keymap.zig).
        const keys = try Keymap.load(gpa, io, s.layers.all(), s.config.keymap_preset);
        s.view.keymap.deinit();
        s.view.keymap = keys;
        s.phases.mark(io, .keymap);
    }

    /// The fonts `setting` names (config.json's `font`) into `faces`;
    /// the catalog of system fonts scanned first when the setting names
    /// a family and none is at hand. Nothing changes on an error.
    fn loadFonts(s: *Startup, ui: *zui.Ui, setting: []const u8) !void {
        const gpa = s.gpa;
        const discover = !std.mem.eql(u8, s.env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and d.wantsCatalog(setting);
        if (discover and s.catalog == null) s.catalog = try catalogFor(gpa, s.io, s.env);
        var sources: std.ArrayList(d.Source) = .empty;
        defer sources.deinit(gpa);
        // The system's fallbacks whenever the catalog is at hand (#503).
        const cat: ?*const d.Catalog = if (s.catalog) |*c| c else null;
        try textSources(gpa, cat, setting, &sources);
        var loaded = try d.load(gpa, s.io, sources.items, s.env.get("HOME"));
        errdefer loaded.deinit();
        const faces = try gpa.alloc(zui.text.Face, loaded.fonts.items.len);
        errdefer gpa.free(faces);
        for (faces, loaded.fonts.items) |*face, *font| face.* = .{ .font = font, .id = try ui.glyphs.addFont(font.*) };
        s.loaded = loaded;
        s.faces = faces;
        s.text_with_catalog = cat != null;
    }

    /// The system's sans families the interface falls back on for what
    /// Inter lacks (scripts, symbols, emoji), when the catalog is read.
    pub const ui_fallbacks = "Noto Sans, DejaVu Sans, Liberation Sans, Cantarell, Noto Sans CJK SC, Noto Sans Arabic, Noto Sans Hebrew, Noto Sans Devanagari, emoji";

    /// The interface's fonts (#366) into `ui_faces` and `ui.faces`:
    /// `setting`'s (config.json's `ui_font`; the catalog scanned when it
    /// names a family), the bundled Inter, then `ui_fallbacks` when the
    /// catalog is at hand, else the bundled mono: never the text's font
    /// unless `setting` names it. Nothing changes on an error.
    // ponytail: the system's sans fonts only when the catalog was read
    // anyway (a `font` or `ui_font` naming a family, the font picker): a
    // cold start doesn't scan for them; a cached catalog would be cheap
    // to read on every start, measured first.
    fn loadUiFonts(s: *Startup, ui: *zui.Ui, setting: ?[]const u8) !void {
        const gpa = s.gpa;
        const want = setting orelse "sans-serif";
        const discover = !std.mem.eql(u8, s.env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and d.wantsCatalog(want);
        if (discover and s.catalog == null) s.catalog = try catalogFor(gpa, s.io, s.env);
        const cat: ?*const d.Catalog = if (s.catalog) |*c| c else null;
        var sources: std.ArrayList(d.Source) = .empty;
        defer sources.deinit(gpa);
        try d.resolve(gpa, cat, want, .bundled_sans, &sources);
        if (cat) |c| try d.resolve(gpa, c, ui_fallbacks, .bundled_mono, &sources) else try sources.append(gpa, .bundled_mono);
        var loaded = try d.load(gpa, s.io, sources.items, s.env.get("HOME"));
        errdefer loaded.deinit();
        const faces = try gpa.alloc(zui.text.Face, loaded.fonts.items.len);
        errdefer gpa.free(faces);
        for (faces, loaded.fonts.items) |*face, *font| face.* = .{ .font = font, .id = try ui.glyphs.addFont(font.*) };
        s.ui_loaded = loaded;
        s.ui_faces = faces;
        s.ui_with_catalog = cat != null;
        ui.faces = faces;
    }

    /// The interface's fonts made again when the catalog came after them
    /// (the font pickers, a `font` naming a family), so the system's
    /// fallbacks are in (#379 review). Kept as they are on an error.
    pub fn catchUpUiFonts(s: *Startup, ui: *zui.Ui) void {
        if (s.catalog == null) return;
        // The text's too (#503), with what it was loaded from.
        if (!s.text_with_catalog) s.setFont(ui, s.env.get("SWALA_FONT") orelse s.config.font) catch |e| std.log.warn("text fonts: {t}; kept as they are", .{e});
        // The terminal's own font too (#507 review).
        if (!s.term_with_catalog) s.setTerminalFont(ui, s.config.terminal_font) catch |e| std.log.warn("terminal fonts: {t}; kept as they are", .{e});
        if (s.ui_with_catalog) return;
        s.setUiFont(ui, s.config.ui_font) catch |e| std.log.warn("interface fonts: {t}; kept as they are", .{e});
    }

    /// Another interface font while swala runs (`ui_font` changed), as
    /// `setFont`.
    pub fn setUiFont(s: *Startup, ui: *zui.Ui, setting: ?[]const u8) !void {
        try s.dying.ensureUnusedCapacity(s.gpa, 1);
        const old: Retired = .{ .loaded = s.ui_loaded, .faces = s.ui_faces };
        try s.loadUiFonts(ui, setting);
        s.retire(ui, old);
        // A `ui_font` naming a family read the catalog: the text's and
        // the terminal's fonts take its fallbacks too (#507 review).
        s.catchUpUiFonts(ui);
    }

    /// Another font while swala runs (config.json's `font` changed): the
    /// view and widgets draw with it from the next frame, glyphs drawn
    /// anew. The fonts it replaces are let go of (`retire`).
    pub fn setFont(s: *Startup, ui: *zui.Ui, setting: []const u8) !void {
        try s.dying.ensureUnusedCapacity(s.gpa, 1);
        const old: Retired = .{ .loaded = s.loaded, .faces = s.faces };
        try s.loadFonts(ui, setting);
        s.view.faces = s.faces;
        s.retire(ui, old);
        s.catchUpUiFonts(ui);
    }

    /// Fonts replaced: queued for `releaseDying` (the room reserved), the
    /// glyphs drawn anew.
    fn retire(s: *Startup, ui: *zui.Ui, old: Retired) void {
        s.dying.appendAssumeCapacity(old);
        ui.glyphs.clear();
    }

    /// At the start of a frame, before anything draws (no frame holds
    /// the old faces then): fonts replaced since taken out of the glyph
    /// cache (zui#1026: a draw list still naming one draws another font,
    /// never freed memory) and freed. Bytes a live face reads too (the
    /// bundled fonts, embedded, are in every set) are left: zui drops a
    /// font by its bytes. One zui won't drop (the last font on other
    /// bytes) kept until `deinit`.
    pub fn releaseDying(s: *Startup, ui: *zui.Ui) void {
        while (s.dying.pop()) |old| {
            const dropped = for (old.faces) |face| {
                if (s.inUse(face.font.data.ptr)) continue;
                ui.glyphs.dropFont(face.id) catch break false;
            } else true;
            if (!dropped) {
                s.retired.append(s.gpa, old) catch {};
                continue;
            }
            s.gpa.free(old.faces);
            var l = old.loaded;
            l.deinit();
        }
    }

    /// The terminal's fonts (`terminal.font`, #310) into `term_faces`:
    /// none for null, or when none of the families it names is installed
    /// (warned): the text's are drawn. Nothing changes on an error.
    fn loadTerminalFonts(s: *Startup, ui: *zui.Ui, setting: ?[]const u8) !void {
        const gpa = s.gpa;
        s.term_with_catalog = true;
        const want = setting orelse return;
        const discover = !std.mem.eql(u8, s.env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and d.wantsCatalog(want);
        if (discover and s.catalog == null) s.catalog = try catalogFor(gpa, s.io, s.env);
        // The catalog whenever it's at hand, for the system's fallbacks
        // (a generic family or a path asks for none itself).
        const cat: ?*const d.Catalog = if (s.catalog) |*c| c else null;
        s.term_with_catalog = cat != null;
        var sources: std.ArrayList(d.Source) = .empty;
        defer sources.deinit(gpa);
        if (!try terminalSources(gpa, cat, want, &sources)) {
            std.log.warn("terminal.font: {s}: not installed; the editor's font instead", .{want});
            return;
        }
        var loaded = try d.load(gpa, s.io, sources.items, s.env.get("HOME"));
        errdefer loaded.deinit();
        // Named but unreadable (a path gone, a cached file removed since).
        if (!loadedAny(loaded.fonts.items.len, want)) {
            std.log.warn("terminal.font: {s}: can't be read; the editor's font instead", .{want});
            loaded.deinit();
            return;
        }
        const faces = try gpa.alloc(zui.text.Face, loaded.fonts.items.len);
        errdefer gpa.free(faces);
        for (faces, loaded.fonts.items) |*face, *font| face.* = .{ .font = font, .id = try ui.glyphs.addFont(font.*) };
        s.term_loaded = loaded;
        s.term_faces = faces;
    }

    fn freeTerminalFonts(s: *Startup) void {
        s.gpa.free(s.term_faces);
        s.term_faces = &.{};
        if (s.term_loaded) |*l| l.deinit();
        s.term_loaded = null;
    }

    /// Whether a face drawn now reads the font bytes at `ptr`.
    fn inUse(s: *const Startup, ptr: [*]const u8) bool {
        for ([_][]const zui.text.Face{ s.faces, s.ui_faces, s.term_faces }) |set| for (set) |face| {
            if (face.font.data.ptr == ptr) return true;
        };
        return false;
    }

    /// Another terminal font while swala runs (config.json's
    /// `terminal.font` changed), as `setFont`: the grid measured and drawn
    /// in it from the next frame; the old fonts kept until `deinit`.
    pub fn setTerminalFont(s: *Startup, ui: *zui.Ui, setting: ?[]const u8) !void {
        try s.dying.ensureUnusedCapacity(s.gpa, 1);
        const old_loaded = s.term_loaded;
        const old_faces = s.term_faces;
        s.term_loaded = null;
        s.term_faces = &.{};
        s.loadTerminalFonts(ui, setting) catch |e| {
            s.term_loaded = old_loaded;
            s.term_faces = old_faces;
            return e;
        };
        s.view.terminal_faces = s.term_faces;
        if (old_loaded) |l| s.retire(ui, .{ .loaded = l, .faces = old_faces }) else ui.glyphs.clear();
        s.catchUpUiFonts(ui);
    }

    pub fn deinit(s: *Startup) void {
        const io = s.io;
        s.view.deinit();
        s.files.deinit();
        s.set.deinit();
        if (s.state_dir) |*dir| dir.close(io);
        s.themes.deinit();
        s.gpa.free(s.ui_faces);
        s.ui_loaded.deinit();
        s.gpa.free(s.faces);
        s.loaded.deinit();
        s.freeTerminalFonts();
        for (s.retired.items) |*r| {
            s.gpa.free(r.faces);
            r.loaded.deinit();
        }
        s.retired.deinit(s.gpa);
        for (s.dying.items) |*r| {
            s.gpa.free(r.faces);
            r.loaded.deinit();
        }
        s.dying.deinit(s.gpa);
        if (s.catalog) |*c| c.deinit();
        s.config.deinit();
        languages.plugins = &.{};
        s.plugins.deinit();
        for (s.old_plugins.items) |*o| o.deinit();
        s.old_plugins.deinit(s.gpa);
        s.layers.close(io);
    }

    /// `languages.plugins`: every plugin's, while config.json is read (its
    /// `file_types` may name them).
    pub fn allPluginLanguages(s: *Startup) error{OutOfMemory}!void {
        const a = s.plugins.arena.allocator();
        const all = try a.alloc(*const plugin.Plugin, s.plugins.plugins.len);
        for (all, s.plugins.plugins) |*x, *p| x.* = p;
        // Cleared first, or each would find itself there already.
        languages.plugins = &.{};
        languages.plugins = try plugin.languagesOf(a, all);
    }

    /// `languages.plugins`: the enabled plugins' (#215), their grammars
    /// loaded when a file needs one.
    pub fn enabledPluginLanguages(s: *Startup, enabled: []const *const plugin.Plugin) error{OutOfMemory}!void {
        languages.plugins = &.{};
        languages.plugins = try plugin.languagesOf(s.plugins.arena.allocator(), enabled);
    }

    /// The plugins the suggestion bar and agents see as installed.
    pub fn listInstalled(s: *Startup, c: *const configMod.Config) error{OutOfMemory}!void {
        const list = try s.plugins.arena.allocator().alloc(@import("view/suggest_bar.zig").Installed, s.plugins.plugins.len);
        for (list, s.plugins.plugins) |*x, p| x.* = .{ .id = p.id, .enabled = for (c.enabled) |e| {
            if (std.mem.eql(u8, e.id, p.id)) break true;
        } else false };
        s.view.suggestion.installed = list;
        // #612: what plugins.enabled names that isn't here (Claude, once
        // swala shipped it), offered from the index; one off wins.
        var missing: std.ArrayList([]const u8) = .empty;
        const pa = s.plugins.arena.allocator();
        for (c.plugins_on) |id| {
            if (s.plugins.get(id) != null or configMod.Config.contains(c.plugins_off, id)) continue;
            try missing.append(pa, try pa.dupe(u8, id));
        }
        s.view.suggestion.missing = missing.items;
        s.view.suggestion.missing_done = false;
    }

    /// Plugins scanned again (#100), the set before kept aside.
    pub fn rescanPlugins(s: *Startup, gpa: std.mem.Allocator, io: std.Io) error{OutOfMemory}!void {
        var fresh = try plugin.scan(gpa, io, s.places, build_options.version);
        s.usePlugins(gpa, fresh) catch |e| {
            fresh.deinit();
            return e;
        };
    }

    /// `fresh` in use (#275: scanned by the app), the set before kept
    /// aside; on an error the caller still owns `fresh`.
    pub fn usePlugins(s: *Startup, gpa: std.mem.Allocator, fresh: plugin.Set) error{OutOfMemory}!void {
        try s.old_plugins.ensureUnusedCapacity(gpa, 1);
        s.old_plugins.appendAssumeCapacity(s.plugins);
        s.plugins = fresh;
    }
};

/// The system's fonts in `env` (the XDG data folders' `fonts`), through
/// zui's cache of them in `cacheDir` (`fonts.cache`): a start with no
/// font changed stats the fonts, opening none.
// ponytail: a cache that's missing or stale (a font added) scans before
// the first frame; a scan in the background would swap the font after.
pub fn catalogFor(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) error{OutOfMemory}!d.Catalog {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const dirs = try d.linuxDirs(arena.allocator(), .{
        .home = env.get("HOME"),
        .xdg_data_home = env.get("XDG_DATA_HOME"),
        .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
    });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return d.scanCached(gpa, io, dirs, cacheDir(&buf, env.get("XDG_CACHE_HOME"), env.get("HOME")));
}

/// Where swala keeps its caches: `$XDG_CACHE_HOME/swala`, else
/// `~/.cache/swala` (as config.json's and crash flags' folders are
/// found); null with neither.
pub fn cacheDir(buf: []u8, xdg_cache_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_cache_home) |x| if (std.fs.path.isAbsolute(x))
        return std.fmt.bufPrint(buf, "{s}/swala", .{x}) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.cache/swala", .{h}) catch null;
}

/// Environment variable `name` as a whole number, else `default` (with
/// a warning when it's set but not one).
pub fn envNumber(env: *const std.process.Environ.Map, name: []const u8, default: u64) u64 {
    const v = env.get(name) orelse return default;
    return std.fmt.parseInt(u64, v, 10) catch {
        std.log.warn("{s}={s}: not a whole number; using {d}", .{ name, v, default });
        return default;
    };
}

fn spaced(buf: []u8, name: []const u8) []const u8 {
    for (buf[0..name.len], name) |*o, c| o.* = if (c == '_') ' ' else c;
    return buf[0..name.len];
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// A home for a start in `tmp`: config, data, cache and state folders
/// under it (absolute, as the XDG spec wants), no system fonts.
fn testEnv(env: *std.process.Environ.Map, tmp: *const testing.TmpDir) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("HOME", root);
    inline for (.{ .{ "XDG_CONFIG_HOME", "config" }, .{ "XDG_DATA_HOME", "data" }, .{ "XDG_CACHE_HOME", "cache" }, .{ "XDG_STATE_HOME", "state" }, .{ "XDG_DATA_DIRS", "system" }, .{ "XDG_CONFIG_DIRS", "machine" } }) |v|
        try env.put(v[0], try std.fmt.bufPrint(&p, "{s}/{s}", .{ root, v[1] }));
}

/// `name` in `tmp`, from the working folder.
fn tmpFile(buf: []u8, tmp: *const testing.TmpDir, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name }) catch unreachable;
}

test "Startup.init reads the settings, opens the file and shows it in a headless frame" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme\": \"light\", \"tab_width\": 3 }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/keymap.json", .data = "{ \"ctrl+y\": null }" }); // unbinds redo
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const hello = 1;\n" });
    var path_buf: [256]u8 = undefined;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, tmpFile(&path_buf, &tmp, "a.zig"), .begin(io), false);
    defer s.deinit();
    try testing.expectEqual(3, s.config.options.tab_width);
    try testing.expectEqual(zui.Theme.light.colors.surface, ui.theme.colors.surface); // "light": always light
    var defaults = try Keymap.load(gpa, io, &.{}, .vscode);
    defer defaults.deinit();
    try testing.expectEqual(defaults.bindings.items.len - 1, s.view.keymap.bindings.items.len);
    try testing.expect(s.opened.language != null); // Zig, by its extension
    for ([_]Phase{ .config, .fonts, .theme, .syntax, .file, .view, .keymap }) |p| try testing.expect(s.phases.ns.get(p) > 0);
    try testing.expectEqual(.none, s.phases.catalog); // discovery off

    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(io, &w, &s.view, View.build);
    try testing.expectEqual(1, ui.frames_shown);
    for (ui.semantics) |n| {
        if (n.role == .document) break;
    } else return error.TestExpectedEqual;
}

test "font changes (zui#1026): the fonts replaced are let go of, not kept until exit; the next frame draws" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const hello = 1;\n" });
    var path_buf: [256]u8 = undefined;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, tmpFile(&path_buf, &tmp, "a.zig"), .begin(io), false);
    defer s.deinit();
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(io, &w, &s.view, View.build);
    // A font file's, then another: the file's taken out of the glyph
    // cache (its slot reads other bytes now) and freed.
    // Written plainly: `addFont` dates its files, which Zig doesn't do
    // on Windows yet; a path needs no catalog.
    try tmp.dir.createDirPath(testing.io, "data/fonts");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data/fonts/mine.ttf", .data = zui.fonts.mono });
    var fb: [512]u8 = undefined;
    try s.setFont(&ui, try std.fmt.bufPrint(&fb, "{s}/data/fonts/mine.ttf", .{env.get("HOME").?}));
    const id = s.faces[0].id;
    const bytes = s.faces[0].font.data.ptr;
    try testing.expect(bytes != zui.fonts.mono.ptr);
    try s.setFont(&ui, "monospace");
    // Changed inside a frame's build: that frame may still draw with it,
    // so it's let go of only at the next frame's start.
    try testing.expect(ui.glyphs.fonts.items[id].data.ptr == bytes);
    s.releaseDying(&ui);
    try testing.expect(ui.glyphs.fonts.items[id].data.ptr != bytes);
    try s.setUiFont(&ui, null);
    try s.setTerminalFont(&ui, null);
    s.releaseDying(&ui);
    try testing.expectEqual(0, s.retired.items.len);
    try testing.expectEqual(0, s.dying.items.len);
    try ui.run(io, &w, &s.view, View.build);
    try testing.expectEqual(2, ui.frames_shown);
}

test "Startup.init: a file that can't be read is CannotOpen, with the reason" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT_DISCOVERY", "off");
    var path_buf: [256]u8 = undefined;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try testing.expectError(error.CannotOpen, s.init(gpa, testing.io, &env, &ui, tmpFile(&path_buf, &tmp, "missing.txt"), .begin(testing.io), false));
    try testing.expectEqual(error.FileNotFound, s.open_error);
}
test "envNumber: a whole number, else the default" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("A", "42");
    try env.put("B", "lots");
    try std.testing.expectEqual(42, envNumber(&env, "A", 7));
    try std.testing.expectEqual(7, envNumber(&env, "B", 7));
    try std.testing.expectEqual(7, envNumber(&env, "C", 7));
}

test "cacheDir: XDG_CACHE_HOME's swala, else ~/.cache/swala; a relative XDG_CACHE_HOME is ignored" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/x/swala", cacheDir(&buf, "/x", "/h").?);
    try testing.expectEqualStrings("/h/.cache/swala", cacheDir(&buf, null, "/h").?);
    try testing.expectEqualStrings("/h/.cache/swala", cacheDir(&buf, "rel", "/h").?);
    try testing.expectEqual(null, cacheDir(&buf, null, null));
    var tiny: [4]u8 = undefined;
    try testing.expectEqual(null, cacheDir(&tiny, "/long/path", null));
}

/// `data/fonts/<name>` in `tmp` holding `bytes`, dated an hour back:
/// zui's cache doesn't trust a font changed within seconds of a scan.
fn addFont(tmp: *const testing.TmpDir, name: []const u8, bytes: []const u8) !void {
    const io = testing.io;
    try tmp.dir.createDirPath(io, "data/fonts");
    var p: [64]u8 = undefined;
    const sub = try std.fmt.bufPrint(&p, "data/fonts/{s}", .{name});
    try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = bytes });
    const hour_ago: std.Io.Timestamp = .fromNanoseconds(std.Io.Clock.real.now(io).nanoseconds - std.time.ns_per_hour);
    for ([_][]const u8{ sub, "data/fonts" }) |path| try tmp.dir.setTimestamps(io, path, .{ .modify_timestamp = .{ .new = hour_ago } });
}

/// A start in `env` (untitled), its catalog's families checked: whether
/// it has `family`, and how the catalog came.
fn startFor(env: *const std.process.Environ.Map, family: []const u8) !struct { found: bool, catalog: @FieldType(Phases, "catalog") } {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, testing.io, env, &ui, null, .begin(testing.io), false);
    defer s.deinit();
    var found = false;
    if (s.catalog) |c| for (c.entries.items) |e| {
        if (std.mem.eql(u8, e.family, family)) found = true;
    };
    return .{ .found = found, .catalog = s.phases.catalog };
}

test "the font catalog is cached in swala's cache folder and read back by the next start" {
    // zui's font cache trusts files only once they're 2 s old, and Zig's
    // std can't date a folder back on Windows yet (dirSetTimestamps).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT", "JetBrains Mono");
    try addFont(&tmp, "mono.ttf", zui.fonts.mono);
    try addFont(&tmp, "mono-bold.ttf", zui.fonts.mono_bold);
    var r = try startFor(&env, "JetBrains Mono");
    try testing.expect(r.found);
    try testing.expectEqual(.scanned, r.catalog);
    try tmp.dir.access(testing.io, "cache/swala/" ++ d.cache_name, .{});
    r = try startFor(&env, "JetBrains Mono");
    try testing.expect(r.found);
    try testing.expectEqual(.cached, r.catalog);

    // A font added since: the cache is stale, the new one found.
    try addFont(&tmp, "inter.ttf", zui.fonts.sans);
    r = try startFor(&env, "Inter");
    try testing.expect(r.found);
    try testing.expectEqual(.scanned, r.catalog);
}

test "no cache folder (no HOME, no XDG_CACHE_HOME), or one that can't be made: still starts, scanning" {
    // zui's font cache trusts files only once they're 2 s old, and Zig's
    // std can't date a folder back on Windows yet (dirSetTimestamps).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT", "JetBrains Mono");
    try addFont(&tmp, "mono.ttf", zui.fonts.mono);
    // XDG_CACHE_HOME a file: no folder can be made in it.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cache", .data = "a file" });
    for (0..2) |_| {
        const r = try startFor(&env, "JetBrains Mono");
        try testing.expect(r.found);
        try testing.expectEqual(.scanned, r.catalog);
    }
    _ = env.swapRemove("XDG_CACHE_HOME");
    _ = env.swapRemove("HOME");
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("XDG_DATA_HOME", try std.fmt.bufPrint(&buf, "{s}/data", .{root[0..try tmp.dir.realPath(testing.io, &root)]}));
    const r = try startFor(&env, "JetBrains Mono");
    try testing.expect(r.found);
    try testing.expectEqual(.scanned, r.catalog);
}

test "themes: the user's folder first, then the shipped one; a variant the user has replaces the shipped one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "system/swala/themes");
    try tmp.dir.createDirPath(io, "config/swala/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "system/swala/themes/sea-dark.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"surface\": \"#202020\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "system/swala/themes/sea-light.json", .data = "{ \"inherits\": \"light\", \"ui\": { \"surface\": \"#f0f0f0\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/themes/sea-dark.json", .data = "{ \"inherits\": \"dark\", \"ui\": { \"surface\": \"#2a2a2a\" } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"theme\": \"sea\" }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    try testing.expectEqual(zui.Color.hex(0x2a2a2a), s.themes.dark.ui.colors.surface); // the user's
    try testing.expectEqual(zui.Color.hex(0xf0f0f0), s.themes.light.ui.colors.surface); // shipped
}

test "config.json's file_types name a plugin's language (review of #221)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try testEnv(&env, &tmp);
    try env.put("SWALA_FONT_DISCOVERY", "off");
    try tmp.dir.createDirPath(io, "data/swala/plugins/ron");
    try tmp.dir.createDirPath(io, "config/swala");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/swala/plugins/ron/plugin.json", .data =
        \\{ "schema": 1, "id": "ron", "name": "RON", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "file_types": { ".rn": "ron" },
        \\    "grammars": [ { "name": "ron", "file_types": [".ron"], "lexer": { "line_comments": ["//"] } } ] } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "config/swala/config.json", .data = "{ \"file_types\": { \".foo\": \"ron\" } }" });
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var s: Startup = undefined;
    const problems = plugin.problems;
    try s.init(gpa, io, &env, &ui, null, .begin(io), false);
    defer s.deinit();
    // config.json's, and the plugin's own (resolved once its grammar is in).
    try testing.expectEqual(languages.byName("ron"), s.config.languageFor("a.foo"));
    try testing.expectEqual(languages.byName("ron"), s.config.languageFor("a.rn"));
    try testing.expect(languages.byName("ron") != null);
    // Registered once: no "the language ron is there already".
    try testing.expectEqual(problems, plugin.problems);
    try testing.expectEqual(1, languages.plugins.len);
}

/// The system's families the text and the terminal fall back on for what
/// their fonts lack (scripts, symbols, emoji), when the catalog is read
/// (#503): monospaced ones first, so a cell keeps its width where it can.
pub const text_fallbacks = "DejaVu Sans Mono, Noto Sans Mono, Noto Sans CJK SC, Noto Sans Arabic, Noto Sans Hebrew, Noto Sans Devanagari, Noto Sans Symbols, Noto Sans Symbols 2, DejaVu Sans, emoji";

/// The text's sources into `out`: `setting`'s, the bundled mono, then
/// `text_fallbacks` installed when `catalog` is at hand (#503).
pub fn textSources(gpa: std.mem.Allocator, catalog: ?*const d.Catalog, setting: []const u8, out: *std.ArrayList(d.Source)) !void {
    try d.resolve(gpa, catalog, setting, .bundled_mono, out);
    if (catalog) |c| try d.resolve(gpa, c, text_fallbacks, .bundled_mono, out);
}

test "text fonts (#503): the setting's, the bundled mono, then the installed fallbacks in order; the terminal's too" {
    var cat: d.Catalog = .{ .arena = .init(testing.allocator) };
    defer cat.deinit();
    const a = cat.arena.allocator();
    for ([_][3][]const u8{ .{ "Nerd Mono", "nerd.ttf", "" }, .{ "Noto Sans CJK SC", "cjk.ttc", "" }, .{ "DejaVu Sans Mono", "dvm.ttf", "" }, .{ "Noto Color Emoji", "emoji.ttf", "color" } }) |e|
        try cat.entries.append(a, .{ .family = e[0], .style = "Regular", .path = e[1], .face = 0, .fixed_pitch = true, .outlines = e[2].len == 0, .color = e[2].len > 0 });
    var out: std.ArrayList(d.Source) = .empty;
    defer out.deinit(testing.allocator);
    try textSources(testing.allocator, &cat, "Nerd Mono", &out);
    const want = [_][]const u8{ "nerd.ttf", "", "dvm.ttf", "cjk.ttc", "emoji.ttf" };
    try testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |w, src| switch (src) {
        .bundled_mono => try testing.expectEqualStrings("", w),
        .file => |f| try testing.expectEqualStrings(w, f.path),
        .bundled_sans => return error.TestUnexpectedSans,
    };
    // No catalog: the setting's and the mono alone.
    out.clearRetainingCapacity();
    try textSources(testing.allocator, null, "monospace", &out);
    try testing.expectEqual(1, out.items.len);
    // The terminal's: fallbacks after a family that's there; none named
    // that's there, still nothing (the editor's drawn).
    out.clearRetainingCapacity();
    try testing.expect(try terminalSources(testing.allocator, &cat, "Nerd Mono", &out));
    try testing.expectEqual(want.len, out.items.len);
    out.clearRetainingCapacity();
    try testing.expect(!try terminalSources(testing.allocator, &cat, "No Such Font", &out));
}

/// `setting`'s sources into `out` (the bundled mono last, for what they
/// lack); false when it names nothing there is: no family installed, no
/// path, no `monospace`.
pub fn terminalSources(gpa: std.mem.Allocator, catalog: ?*const d.Catalog, setting: []const u8, out: *std.ArrayList(d.Source)) !bool {
    try d.resolve(gpa, catalog, setting, .bundled_mono, out);
    if (!loadedAny(out.items.len, setting)) return false;
    if (catalog) |c| try d.resolve(gpa, c, text_fallbacks, .bundled_mono, out);
    return true;
}

/// Whether `n` fonts from `setting` (the bundled mono last) hold one it
/// asked for: more than that mono, or the mono named (`monospace`).
pub fn loadedAny(n: usize, setting: []const u8) bool {
    if (n > 1) return true;
    var it = std.mem.splitScalar(u8, setting, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, std.mem.trim(u8, raw, " \t"), "'\"");
        if (std.ascii.eqlIgnoreCase(entry, "monospace")) return true;
    }
    return false;
}

test "terminal.font (#310): a family that isn't installed resolves to nothing, so the editor's is drawn" {
    var out: std.ArrayList(d.Source) = .empty;
    defer out.deinit(testing.allocator);
    // No catalog: no family is found.
    try testing.expect(!try terminalSources(testing.allocator, null, "No Such Font", &out));
    out.clearRetainingCapacity();
    try testing.expect(try terminalSources(testing.allocator, null, "No Such Font, monospace", &out));
    try testing.expectEqual(d.Source.bundled_mono, out.items[0]);
    out.clearRetainingCapacity();
    try testing.expect(try terminalSources(testing.allocator, null, "/opt/fonts/Mine.ttf", &out));
    try testing.expectEqual(2, out.items.len);
    // A path whose file isn't there: found by name, nothing loaded from
    // it (zui warns of it).
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var loaded = try d.load(testing.allocator, testing.io, out.items, null);
    defer loaded.deinit();
    try testing.expect(!loadedAny(loaded.fonts.items.len, "/opt/fonts/Mine.ttf"));
    try testing.expect(loadedAny(loaded.fonts.items.len, "/opt/fonts/Mine.ttf, monospace"));
}
