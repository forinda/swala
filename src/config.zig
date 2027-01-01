// SPDX-License-Identifier: MIT

//! swala's settings (#263): `config.json` in each settings layer
//! (`layers.zig`: shipped, the machine's, the user's
//! `$XDG_CONFIG_HOME/swala/`, else `~/.config/swala/`), each key from
//! the most specific layer that sets it; lenient JSON (`jsonc.zig`: comments and
//! trailing commas). Everything is optional:
//!
//! ```json
//! {
//!   "font": "JetBrains Mono, monospace", // as $SWALA_FONT
//!   "theme": "light",                   // dark, light, or a theme file
//!   "font_size": 14,                     // logical pixels, 6 to 72 (#88)
//!   "terminal.font": "Fira Code",       // the terminal's; unset, the editor's (#310)
//!   "terminal.font_size": 13,            // likewise
//!   "ui_font": "Cantarell, sans-serif",  // the interface's (#366); unset: Inter
//!   "ui_font_size": 13,                  // likewise
//!   "terminal.profiles": { "fish": { "path": "fish", "args": ["-l"] } }, // #311
//!   "terminal.default_profile": "fish",  // unset: $SHELL
//!   "window_zoom": 100,                  // the whole window, 50 to 300% (#191)
//!   "keymap_preset": "vscode",           // vscode, jetbrains or sublime (#143)
//!   "tab_width": 4,                      // 1 to 16
//!   "line_numbers": true,
//!   "hot_exit": true,                    // quit keeps unsaved work (#141)
//!   "save.auto": "off",                  // or after_delay, on_focus_change, on_window_change (#637)
//!   "vim_mode": false,                   // modal editing (#144)
//!   "languages": { "markdown": { "tab_width": 2 } },
//!   "file_types": { ".jsonl": "json", "Zonfile": "zig" },
//!   "language_servers": {                // by LSP language id (#46)
//!     "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] },
//!     "zig": null,                       // the zig plugin's zls off
//!   },
//! }
//! ```
//!
//! Each file is untrusted input: a syntax error is reported by file,
//! line and column and that file left out (the layers below apply); a
//! wrong value is reported by its place (`languages.markdown.tab_width`)
//! and the value below it kept. `assets/config.json`, installed as the
//! shipped layer, is every setting at its default (a test checks).
//! `tab_width` and `line_numbers` are `Options`, which can also change
//! while swala runs: the file is watched and reloaded, and the view's
//! `set_option` command sets one.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const jsonc = @import("jsonc.zig");
const languages = @import("syntax/languages.zig");
const plugin = @import("plugin.zig");
const plugin_index = @import("plugin_index.zig");

const log = std.log.scoped(.swala);

/// What `set_option` changes while swala runs.
pub const Options = struct {
    /// Columns between tab stops, 1 to 16.
    tab_width: u8 = 4,
    /// Line numbers in a gutter left of the text.
    line_numbers: bool = true,
    /// Quitting keeps unsaved changes and untitled files for the next
    /// run instead of asking (#141).
    hot_exit: bool = true,
    /// Vim's modal editing over the keymap preset (#144).
    vim_mode: bool = false,
    /// Completion at the caret as you type (#226).
    completion: bool = true,
    /// The text's size in logical pixels, 6 to 72 (#88).
    font_size: f32 = 14,
    /// The whole window's zoom in percent, 50 to 300 (#191).
    window_zoom: u16 = 100,
    /// The integrated terminal's text size (`terminal.font_size`, #310);
    /// null: the text's.
    terminal_font_size: ?f32 = null,
    /// The terminal's line height (#502); null: the editor's.
    terminal_line_height: ?f32 = null,
    /// The interface's text size (`ui_font_size`, #366); null: the
    /// theme's (14).
    ui_font_size: ?f32 = null,
    /// Values a language conceals (.env's) drawn as bullets until shown
    /// (#220).
    conceal: bool = true,
    /// Language servers' inlay hints (types, parameter names) drawn
    /// muted after their line (#262).
    inlay_hints: bool = true,
    /// Code lenses (#570): language servers' labels above lines ("Run",
    /// "3 references") that run a command when pressed.
    code_lens: bool = true,
    /// The commit that last changed the caret's line at its end and in
    /// the status bar (#575).
    inline_blame: bool = true,
    /// Lenses above each symbol: its latest change and its authors, from
    /// the file's blame (#576); off unless set, per language too.
    git_code_lens: bool = false,
    /// Run File saves the file first (#572, `run.save_first`).
    run_save_first: bool = true,
    /// The diff view's layout (`diff.layout`, #418).
    diff_layout: DiffLayout = .unified,
    /// Where the panel is (`panel.position`, #495).
    panel_position: PanelPosition = .bottom,
    /// When files save by themselves (`save.auto`, #637).
    save_auto: AutoSave = .off,
    /// `after_delay`'s wait after the last edit (`save.auto_delay_ms`).
    save_auto_delay_ms: u32 = 1000,
    /// Where each view lives (`layout.views`, #497).
    views: ViewPlaces = view_places_default,
    /// Every remote fetched every 3 minutes while a repository's folder is
    /// open (`git.autofetch`, #451).
    git_autofetch: bool = false,
    /// Explorer rows colored and lettered by their git status
    /// (`explorer.git_status`, #519).
    explorer_git_status: bool = true,
    /// What's New opens after an update (`release_notes.show_on_update`,
    /// #586).
    release_notes_show_on_update: bool = true,
    /// Each line's height, a multiple of the font's (`line_height`,
    /// #502): 1 to 3.
    line_height: f32 = 1,
    /// Which pieces of the window show (#533), each its own key
    /// (`chrome_keys`).
    chrome: Chrome = .{},

    /// The window's pieces that can be hidden (#533), each shown by
    /// default; config.json's key for each in `chrome_keys`.
    pub const Chrome = struct {
        activity_bar: bool = true,
        status_bar: bool = true,
        menu_bar: bool = true,
        tabs: bool = true,
        title_buttons: bool = true,
        customize_button: bool = true,
        title_actions: bool = true,
        explorer_tools: bool = true,
        scm_counts: bool = true,
    };

    /// `Chrome`'s fields and their config.json keys, in its order.
    pub const chrome_keys = [_][2][]const u8{ .{ "activity_bar", "activity_bar" }, .{ "status_bar", "status_bar" }, .{ "menu_bar", "menu_bar" }, .{ "tabs", "tabs" }, .{ "title_buttons", "layout.title_buttons" }, .{ "customize_button", "layout.customize_button" }, .{ "title_actions", "editor.title_actions" }, .{ "explorer_tools", "explorer.header_tools" }, .{ "scm_counts", "scm.counts" } };

    /// The switch `name` (its key or field) names, by index.
    pub fn chromeIndex(name: []const u8) ?usize {
        for (chrome_keys, 0..) |k, i| if (std.mem.eql(u8, name, k[0]) or std.mem.eql(u8, name, k[1])) return i;
        return null;
    }

    /// Switch `i` (`chrome_keys`' index).
    pub fn chromeAt(o: *const Options, i: usize) bool {
        inline for (chrome_keys, 0..) |k, j| if (i == j) return @field(o.chrome, k[0]);
        unreachable;
    }

    /// Sets switch `i`.
    pub fn setChrome(o: *Options, i: usize, on: bool) void {
        inline for (chrome_keys, 0..) |k, j| if (i == j) {
            @field(o.chrome, k[0]) = on;
        };
    }

    pub const SetError = error{ UnknownOption, BadValue };
    /// `save.auto_delay_ms`'s bounds (#637).
    pub const min_auto_delay_ms = 100;
    pub const max_auto_delay_ms = 60_000;

    /// Sets option `name` to `value`.
    /// `name` is config.json's key or the field's name (`set_option`'s
    /// schema lists the fields: `git_autofetch` for `git.autofetch`).
    pub fn set(o: *Options, name_in: []const u8, value: std.json.Value) SetError!void {
        const dotted = [_][2][]const u8{ .{ "git_autofetch", "git.autofetch" }, .{ "explorer_git_status", "explorer.git_status" }, .{ "release_notes_show_on_update", "release_notes.show_on_update" }, .{ "diff_layout", "diff.layout" }, .{ "panel_position", "panel.position" }, .{ "terminal_font_size", "terminal.font_size" }, .{ "terminal_line_height", "terminal.line_height" }, .{ "save_auto", "save.auto" }, .{ "save_auto_delay_ms", "save.auto_delay_ms" }, .{ "run_save_first", "run.save_first" } };
        var name = name_in;
        for (dotted) |d| if (std.mem.eql(u8, name, d[0])) {
            name = d[1];
        };
        if (std.mem.eql(u8, name, "terminal.font_size") or std.mem.eql(u8, name, "ui_font_size")) {
            const x: ?f32 = if (value == .null) null else fontSize(value) orelse return error.BadValue;
            if (name[0] == 't') o.terminal_font_size = x else o.ui_font_size = x;
        } else if (std.mem.eql(u8, name, "tab_width")) {
            o.tab_width = tabWidth(value) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "line_height")) {
            o.line_height = lineHeight(value) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "terminal.line_height")) {
            o.terminal_line_height = if (value == .null) null else lineHeight(value) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "font_size")) {
            o.font_size = fontSize(value) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "window_zoom")) {
            if (value != .integer or value.integer < min_window_zoom or value.integer > max_window_zoom) return error.BadValue;
            o.window_zoom = @intCast(value.integer);
        } else if (std.mem.eql(u8, name, "conceal")) {
            o.conceal = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "inlay_hints")) {
            o.inlay_hints = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "git_code_lens")) {
            o.git_code_lens = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "inline_blame")) {
            o.inline_blame = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "code_lens")) {
            o.code_lens = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "run.save_first")) {
            o.run_save_first = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "git.autofetch")) {
            o.git_autofetch = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "explorer.git_status")) {
            o.explorer_git_status = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "release_notes.show_on_update")) {
            o.release_notes_show_on_update = if (value == .bool) value.bool else return error.BadValue;
        } else if (std.mem.eql(u8, name, "diff.layout")) {
            if (value != .string) return error.BadValue;
            o.diff_layout = std.meta.stringToEnum(DiffLayout, value.string) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "save.auto")) {
            if (value != .string) return error.BadValue;
            o.save_auto = std.meta.stringToEnum(AutoSave, value.string) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "save.auto_delay_ms")) {
            if (value != .integer or value.integer < min_auto_delay_ms or value.integer > max_auto_delay_ms) return error.BadValue;
            o.save_auto_delay_ms = @intCast(value.integer);
        } else if (std.mem.eql(u8, name, "panel.position")) {
            if (value != .string) return error.BadValue;
            o.panel_position = std.meta.stringToEnum(PanelPosition, value.string) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "line_numbers") or std.mem.eql(u8, name, "hot_exit") or std.mem.eql(u8, name, "vim_mode") or std.mem.eql(u8, name, "completion")) {
            if (value != .bool) return error.BadValue;
            switch (name[0]) {
                'l' => o.line_numbers = value.bool,
                'h' => o.hot_exit = value.bool,
                'c' => o.completion = value.bool,
                else => o.vim_mode = value.bool,
            }
        } else if (chromeIndex(name)) |i| {
            if (value != .bool) return error.BadValue;
            o.setChrome(i, value.bool);
        } else return error.UnknownOption;
    }

    /// `value` as a tab width, if it is one.
    fn tabWidth(value: std.json.Value) ?u8 {
        if (value != .integer or value.integer < 1 or value.integer > max_tab_width) return null;
        return @intCast(value.integer);
    }

    pub const max_tab_width = 16;

    /// `value` as a line height (a multiple of the font's), if it is one.
    pub fn lineHeight(value: std.json.Value) ?f32 {
        const x: f64 = switch (value) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            else => return null,
        };
        if (!(x >= 1 and x <= max_line_height)) return null;
        return @floatCast(x);
    }

    pub const max_line_height = 3;

    /// `value` as a font size, if it is one.
    fn fontSize(value: std.json.Value) ?f32 {
        const x: f64 = switch (value) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            else => return null,
        };
        if (!(x >= min_font_size and x <= max_font_size)) return null;
        return @floatCast(x);
    }

    /// The least `window_zoom`, in percent, included.
    pub const min_window_zoom = 50;
    /// The most `window_zoom`, in percent, included.
    pub const max_window_zoom = 300;
    pub const min_font_size = 6;
    pub const max_font_size = 72;
};

/// One language's own settings.
/// Which editor's keys swala starts from (#143); keymap.json goes over
/// them.
pub const KeymapPreset = enum { vscode, jetbrains, sublime };
/// `pipe` (#53): who may run selections through a command.
pub const Pipe = enum { off, user, agents };

/// Where the settings the settings window shows come from.
/// The diff view's layouts (#418): changes inline, the two sides beside
/// each other, or beside each other with bands joining each change.
pub const DiffLayout = enum { unified, split, guided };

/// When files save by themselves (`save.auto`, #637), as VS Code's
/// `files.autoSave`.
pub const AutoSave = enum { off, after_delay, on_focus_change, on_window_change };

/// The views that can move (#497): the side bars' and the terminal.
pub const ViewId = enum { explorer, search, source_control, outline, run_and_debug, composer, plugins, terminal };
/// Where a view lives: the side bar left of the editor, the one right
/// of it, or the panel.
pub const ViewPlace = enum { primary, secondary, panel };
pub const ViewPlaces = std.EnumArray(ViewId, ViewPlace);
/// Every side view on the left, the terminal in the panel.
pub const view_places_default: ViewPlaces = .initDefault(.primary, .{ .terminal = .panel });

/// Whether `id` may live at `p`: the panel takes the terminal and the
/// composer only.
// ponytail: the side views stay out of the panel and the panel's own
// (Problems, Output, References, Debug Console, plugin panels) in it;
// they share `ProblemsPanel`'s one open flag and tab, split per view
// to let them out.
pub fn viewAllowed(id: ViewId, p: ViewPlace) bool {
    return p != .panel or id == .terminal or id == .composer;
}

/// `layout.views`' value over the defaults: null when it isn't an
/// object; an entry naming no view, no place or one the view can't go
/// to warned and left out.
pub fn viewPlacesOf(value: std.json.Value, file: []const u8) ?ViewPlaces {
    if (value != .object) return null;
    var out = view_places_default;
    var it = value.object.iterator();
    while (it.next()) |e| {
        const id = std.meta.stringToEnum(ViewId, e.key_ptr.*);
        const p = if (e.value_ptr.* == .string) std.meta.stringToEnum(ViewPlace, e.value_ptr.string) else null;
        if (id == null or p == null or !viewAllowed(id.?, p.?)) {
            log.warn("{s}: layout.views: {s}: not a view and a place it can go (primary, secondary, panel); left out", .{ file, e.key_ptr.* });
            continue;
        }
        out.set(id.?, p.?);
    }
    return out;
}

/// Where the panel (the dock) is laid out (#495).
pub const PanelPosition = enum { bottom, left, right };

pub const From = struct {
    font: ?layersMod.Kind = null,
    theme: ?layersMod.Kind = null,
    theme_high_contrast: ?layersMod.Kind = null,
    tab_width: ?layersMod.Kind = null,
    line_numbers: ?layersMod.Kind = null,
    release_notes_show_on_update: ?layersMod.Kind = null,
    line_height: ?layersMod.Kind = null,
    font_size: ?layersMod.Kind = null,
    keymap_preset: ?layersMod.Kind = null,
    pipe: ?layersMod.Kind = null,
    icon_set: ?layersMod.Kind = null,
    terminal_font: ?layersMod.Kind = null,
    terminal_font_size: ?layersMod.Kind = null,
    terminal_line_height: ?layersMod.Kind = null,
    ui_font: ?layersMod.Kind = null,
    ui_font_size: ?layersMod.Kind = null,
    terminal_default_profile: ?layersMod.Kind = null,
    diff_layout: ?layersMod.Kind = null,
    panel_position: ?layersMod.Kind = null,
    save_auto: ?layersMod.Kind = null,
    views: ?layersMod.Kind = null,
    /// Each of `Options.chrome_keys` (#533).
    chrome: [Options.chrome_keys.len]?layersMod.Kind = @splat(null),
};

/// A terminal profile (#311): a program a new terminal can run.
/// A terminal profile's name at most (#593 review): the panel keeps
/// the one asked for across frames in a buffer this long.
pub const max_profile_name = 128;

pub const Profile = struct {
    name: []const u8,
    /// The program: absolute, or a name found on the environment's
    /// `PATH`; empty when a layer took the profile out (null).
    path: []const u8,
    args: []const []const u8 = &.{},
    /// Over the terminals' environment; a null value unsets.
    env: []const env_probe.Var = &.{},
    /// Its working folder; null: the folder open's, else home.
    cwd: ?[]const u8 = null,
};

/// A plugin setting's value in config.json (#268).
pub const PluginValue = struct {
    key: []const u8,
    value: std.json.Value,
    from: ?layersMod.Kind,
    /// Read by each enabled plugin declaring it, as its own setting's
    /// type, where it fits (two plugins may give one key two types).
    checks: []const Check = &.{},

    pub const Check = struct { setting: *const plugin.Setting, value: plugin.Value };

    /// The value as `st` reads it: checked by `st`, else by a
    /// declaration of the same schema (plugins scanned anew while these
    /// settings are kept: the old ones stay readable, `Startup.retired`).
    fn checkOf(pv: *const PluginValue, st: *const plugin.Setting) ?plugin.Value {
        for (pv.checks) |k| if (k.setting == st) return k.value;
        for (pv.checks) |k| if (sameSchema(k.setting, st)) return k.value;
        return null;
    }

    fn sameSchema(a: *const plugin.Setting, b: *const plugin.Setting) bool {
        if (!std.mem.eql(u8, a.key, b.key) or std.meta.activeTag(a.default) != std.meta.activeTag(b.default)) return false;
        if (a.minimum != b.minimum or a.maximum != b.maximum or a.int_minimum != b.int_minimum or a.int_maximum != b.int_maximum or a.max_length != b.max_length) return false;
        if (a.choices.len != b.choices.len) return false;
        for (a.choices, b.choices) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }
};

/// The theme drawn in the desktop's light and dark color schemes: a
/// name (`default`, `dark`, `light`, a theme file's) for each.
pub const Themes = struct { light: []const u8 = "default", dark: []const u8 = "default" };

pub const Language = struct {
    name: []const u8,
    tab_width: ?u8 = null,
    /// Its line height (#502), over `line_height`.
    line_height: ?f32 = null,
    /// Formatted before each save (#101); off unless set.
    format_on_save: ?bool = null,
    /// Git lenses above its symbols (#576), over `git_code_lens`.
    git_code_lens: ?bool = null,
};

/// The formatter picked for a language (#101): `formatters` in
/// config.json, `"rust": "rustfmt"` (a short name) or `"rust:rustfmt"`.
pub const FormatterPick = struct { language: []const u8, name: []const u8 };

/// How Run File runs a language's files and Run Selection its REPL
/// (#572): `runners` in config.json by language name, `{ "run":
/// "python3 -u ${file}", "repl": "python3 -q" }`, each a shell command
/// (`/bin/sh -c`) with launch.json's variables filled in, quoted; null
/// a layer below's left alone, `false` (the whole entry) none.
pub const LanguageRunner = struct {
    language: []const u8,
    run: ?[]const u8 = null,
    repl: ?[]const u8 = null,
    /// `windows.run` and `windows.repl` (#686): used on Windows over the
    /// others; a layer's own `run` or `repl` drops the one below's.
    windows_run: ?[]const u8 = null,
    windows_repl: ?[]const u8 = null,
};

/// A runner's command, at most.
pub const max_runner_command = 4096;

/// The linters wanted for a language (#102): `linters` in config.json,
/// `"json": false` none, `"rust": ["clippy"]` only those (short or
/// `<plugin>:<name>`).
pub const LinterPick = struct { language: []const u8, names: ?[]const []const u8 };

/// A plugin's linter, as `Config.lintersFor` lists them.
pub const LinterFound = struct { plugin: []const u8, linter: *const plugin.Linter };

/// A plugin's formatter for a language, as `Config.formatterFor` finds it.
pub const FormatterFound = struct { plugin: []const u8, formatter: *const plugin.Formatter };

/// Files named `pattern` (an extension with its dot, else a whole file
/// name; `.eslintrc` is both) are in `language`.
pub const FileType = struct { pattern: []const u8, language: []const u8 };

/// A language server to run (#46): `language_servers` in config.json.
pub const LanguageServer = struct {
    /// The LSP language id (`zig`, `rust`, `typescript`): the key.
    language: []const u8,
    /// The program and its arguments; null turns the language's server
    /// off (`"zig": null`: the zig plugin's zls off).
    command: ?[]const []const u8,
    /// The files it takes (as `file_types`' patterns: `.rs`, `Cargo.lock`);
    /// none: the files swala knows to be in `language`.
    file_types: []const []const u8 = &.{},
    /// Sent as `initializationOptions` (a plugin's server's `settings`).
    settings: ?std.json.Value = null,
    /// The plugin it came from (#96); null: config.json's.
    plugin: ?[]const u8 = null,
    /// Its name in that plugin (#268: its settings say it).
    server: ?[]const u8 = null,
    /// How to install its program (a plugin's, #212), said when it's missing.
    install_hint: []const u8 = "",
    /// A plugin's download of its program for this system (#99).
    download: ?plugin.Download = null,
    /// What runs a plugin's own copy of its program (#259).
    runtime: ?@import("lsp/runtime.zig").Kind = null,
    /// A plugin's server named in config.json (`"rust": "b-rust:ra"`, or
    /// its short name while unique); `load` replaces it with that server.
    pick: ?[]const u8 = null,
    /// Where its program is and how it runs (#151); set alone in a
    /// layer, it's laid over the server a lower layer sets.
    binary: ?Binary = null,
    /// A plugin's add-on (#403): runs beside its language's server.
    add_on: bool = false,
    /// An add-on's own name, `<plugin>:<server>` (server names are each
    /// plugin's own): its server, settings and decorations by it.
    add_on_name: []const u8 = "",
    /// Takes swala's JSON schemas (#505, a plugin's `json_schemas`):
    /// fetches none itself, asks swala (`lsp/schemas.zig`).
    json_schemas: bool = false,
    /// Laid over `settings` while the folder isn't trusted (#547, a
    /// plugin's `untrusted_settings`): what keeps a server from running
    /// the folder's own code, such as its TypeScript.
    untrusted_settings: ?std.json.Value = null,
};

/// A tool's program (#151, Zed's `lsp.<server>.binary`): `${env:X}`,
/// `${workspaceFolder}` and `${userHome}` in `path`, `args` and `env`'s
/// values are filled in when it starts (`tool_path.zig`).
pub const Binary = struct {
    /// The program; given, it's used as it is: a wrong one is said, not
    /// fallen back from.
    path: ?[]const u8 = null,
    /// Its arguments, in the command's place.
    args: ?[]const []const u8 = null,
    /// Variables over `env`; null unsets.
    env: []const env_probe.Var = &.{},
    /// Not looked for on `PATH`: `path`, else a plugin's own copy.
    ignore_system_path: bool = false,
    /// The layer that set it.
    from: layersMod.Kind = .user,
};

/// Limits on `language_servers` (untrusted, as all of config.json).
pub const max_language_servers = 64;
/// Add-on servers (#403) from enabled plugins, at most.
pub const max_add_ons = 16;
/// How deep a server's `settings` may nest (JSON's writer stops at 256).
pub const max_settings_depth = 64;

/// Whether `v` nests deeper than `limit` (arrays and objects); looks no
/// deeper than that, so a hostile value costs at most `limit` frames.
pub fn deeperThan(v: std.json.Value, limit: usize) bool {
    switch (v) {
        .array => |a| {
            if (limit == 0) return true;
            for (a.items) |x| if (deeperThan(x, limit - 1)) return true;
        },
        .object => |o| {
            if (limit == 0) return true;
            for (o.values()) |x| if (deeperThan(x, limit - 1)) return true;
        },
        else => {},
    }
    return false;
}
pub const max_args = 64;
pub const max_arg_len = 4096;

/// A composer and the plugin it comes from (#513).
pub const ComposerOf = struct {
    plugin: *const plugin.Plugin,
    composer: *const plugin.Composer,
};

pub const Config = struct {
    /// Holds the strings; null for the defaults.
    arena: ?std.heap.ArenaAllocator = null,
    /// Fonts, as `$SWALA_FONT` (which wins over it).
    font: []const u8 = "monospace",
    /// `terminal.profiles` (#311), by name, the higher layer's first
    /// (taken out ones too: `profile` skips them).
    terminal_profiles: []const Profile = &.{},
    /// `terminal.default_profile`: the one a new terminal runs; null:
    /// `$SHELL`.
    terminal_default_profile: ?[]const u8 = null,
    /// The integrated terminal's fonts (`terminal.font`, #310), as `font`;
    /// null: the text's.
    terminal_font: ?[]const u8 = null,
    /// The interface's fonts (`ui_font`, #366), as `font`, before the
    /// bundled Inter; null: Inter.
    ui_font: ?[]const u8 = null,
    /// The theme for each of the desktop's color schemes (#81).
    theme: Themes = .{},
    /// Values of settings plugins declare (#268): dotted keys, each from
    /// the most specific layer; checked against the enabled plugins'
    /// settings by `loadWith` (`checked`).
    plugin_values: []const PluginValue = &.{},
    /// The theme while the desktop asks for high contrast (#269); null:
    /// `theme`, its colors raised to 7:1.
    theme_high_contrast: ?Themes = null,
    /// Which editor's keys swala starts from (#143).
    keymap_preset: KeymapPreset = .vscode,
    /// Who may run `pipe_selections` (#53): nobody, the person in the
    /// window, or agents and remote clients too. Not an `Options` field:
    /// `set_option` can't turn it on.
    pipe: Pipe = .off,
    /// The plugin icon set files are drawn with (#103): `<plugin>:<set>`
    /// or `<set>`; "" for swala's own.
    icon_set: []const u8 = "",
    options: Options = .{},
    languages: []const Language = &.{},
    /// The formatter picked per language (#101).
    formatters: []const FormatterPick = &.{},
    /// Run File's and Run Selection's commands per language (#572).
    runners: []const LanguageRunner = &.{},
    /// The linters wanted per language (#102).
    linters: []const LinterPick = &.{},
    file_types: []const FileType = &.{},
    language_servers: []const LanguageServer = &.{},
    /// Enabled plugins' add-on servers (#403), each beside its
    /// language's server; `plugins.disabled` turns one off with its plugin.
    add_ons: []const LanguageServer = &.{},
    /// `env` (#150): variables for the programs swala starts, over the
    /// login shell's environment; a null value unsets.
    env: []const env_probe.Var = &.{},
    /// False when a file was there but couldn't be read as settings
    /// (not JSON, not an object, unreadable).
    usable: bool = true,
    /// The layers (bits by index in `load`'s list) whose file was left
    /// out so: a reload keeps what's in use only when a layer read before
    /// is now broken (a file half-written), so a layer already broken
    /// doesn't hold back changes to the others.
    broken: u16 = 0,
    /// The layer each setting the settings window shows came from; null:
    /// built in.
    from: From = .{},
    /// The plugins turned off (`plugins.disabled`; a higher layer's list
    /// replaces a lower one's).
    disabled: []const []const u8 = &.{},
    /// The plugins turned on that are off by default (`plugins.enabled`,
    /// #513; a higher layer's list replaces a lower one's). `disabled`
    /// wins.
    enabled_ids: []const []const u8 = &.{},
    /// The lists plugins were applied from (#513): the user's own, else
    /// the machine's; never a folder's, which can't turn a plugin on or
    /// off (its plugins load before the folder opens). What a switch
    /// writes into the user's config starts from these.
    plugins_off: []const []const u8 = &.{},
    plugins_on: []const []const u8 = &.{},
    /// The enabled plugins' composers (#513), the default first, then by
    /// plugin id.
    composers: []const ComposerOf = &.{},
    /// Plugins suggested for files swala can't color or has no server
    /// for (`plugins.suggest`, #217).
    suggest: bool = true,
    /// Plugin servers with a pinned download fetched without asking
    /// (`plugins.download_servers`, #599); false: the bar asks first.
    /// Never a folder's.
    download_servers: bool = true,
    /// The plugins indexes, `https` URLs (`plugins.sources`, #98): a
    /// higher layer's list replaces a lower one's.
    sources: []const []const u8 = &.{},
    /// The plugins whose contributions apply, by id.
    plugins_used: []const []const u8 = &.{},
    /// What each pick replaced, by language (the last per language
    /// counts): kept when the pick names no server.
    shadowed: []const LanguageServer = &.{},
    /// Those plugins (`loadWith`'s set must outlive the config).
    enabled: []const *const plugin.Plugin = &.{},
    /// The kind of layer `apply` is reading (`load` sets it).
    kind: layersMod.Kind = .user,
    /// The layer `apply` is reading is trusted (`Layer.trusted`).
    trusted: bool = true,
    /// The settings that run programs an untrusted project's layer set
    /// and were left out (`gated_keys`, in their order there): what the
    /// trust question names.
    gated: []const []const u8 = &.{},

    pub fn deinit(c: *Config) void {
        if (c.arena) |*a| a.deinit();
        c.* = .{};
    }

    /// `text`, read from `file` (for messages); problems are logged and
    /// the defaults kept for what they touch.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8, file: []const u8) error{OutOfMemory}!Config {
        var c: Config = .{};
        errdefer c.deinit();
        try c.apply(gpa, text, file);
        return c;
    }

    /// Lays one layer's `text` (read from `file`, for messages) over `c`:
    /// each key it sets replaces the one below; `languages`, `file_types`
    /// and `language_servers` replace by their keys. Not JSON, or not an
    /// object: the whole layer is left out (logged) and `usable` cleared.
    pub fn apply(c: *Config, gpa: std.mem.Allocator, text: []const u8, file: []const u8) error{OutOfMemory}!void {
        if (c.arena == null) c.arena = .init(gpa);
        const a = c.arena.?.allocator();
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(a, text, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                log.warn("{s}:{d}:{d}: not JSON; this file left out", .{ file, place.line, place.column });
                c.usable = false;
                return;
            },
        };
        if (root != .object) {
            log.warn("{s}: not a JSON object; this file left out", .{file});
            c.usable = false;
            return;
        }
        var it = root.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            const v = e.value_ptr.*;
            if (!c.trusted and isGated(key)) {
                log.info("{s}: {s}: runs programs; left out until this folder is trusted", .{ file, key });
                var list: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(c.gated));
                for (list.items) |g| {
                    if (std.mem.eql(u8, g, key)) break;
                } else try list.append(a, try a.dupe(u8, key));
                c.gated = list.items;
                continue;
            }
            if (std.mem.eql(u8, key, "theme_high_contrast")) {
                // A name, a { light, dark } pair, or null: raising (#269).
                switch (v) {
                    .null => c.theme_high_contrast = null,
                    .string => |n| c.theme_high_contrast = .{ .light = n, .dark = n },
                    .object => |o| {
                        const l = o.get("light") orelse std.json.Value.null;
                        const d = o.get("dark") orelse std.json.Value.null;
                        if (l != .string or d != .string) {
                            log.warn("{s}: theme_high_contrast: light and dark must name themes; left out", .{file});
                            continue;
                        }
                        c.theme_high_contrast = .{ .light = l.string, .dark = d.string };
                    },
                    else => {
                        log.warn("{s}: theme_high_contrast: not a theme's name; left out", .{file});
                        continue;
                    },
                }
                c.from.theme_high_contrast = c.kind;
                continue;
            }
            if (std.mem.eql(u8, key, "theme") and v == .object) {
                var tit = v.object.iterator();
                while (tit.next()) |t| {
                    const which = t.key_ptr.*;
                    const light = std.mem.eql(u8, which, "light");
                    if (!light and !std.mem.eql(u8, which, "dark")) {
                        log.warn("{s}: theme.{s}: not light or dark; left out", .{ file, which });
                    } else if (t.value_ptr.* != .string) {
                        log.warn("{s}: theme.{s}: not a theme's name; left out", .{ file, which });
                    } else {
                        if (light) c.theme.light = t.value_ptr.string else c.theme.dark = t.value_ptr.string;
                        c.from.theme = c.kind;
                    }
                }
            } else if (std.mem.eql(u8, key, "font") or std.mem.eql(u8, key, "theme")) {
                if (v != .string) {
                    log.warn("{s}: {s}: not a string; left out", .{ file, key });
                    continue;
                }
                if (key[0] == 'f') {
                    c.font = v.string;
                    c.from.font = c.kind;
                } else {
                    c.theme = .{ .light = v.string, .dark = v.string };
                    c.from.theme = c.kind;
                }
            } else if (std.mem.eql(u8, key, "icon_set")) {
                if (v == .string) {
                    c.icon_set = v.string;
                    c.from.icon_set = c.kind;
                } else log.warn("{s}: icon_set: not a string; left out", .{file});
            } else if (std.mem.eql(u8, key, "pipe")) {
                const p = if (v == .string) std.meta.stringToEnum(Pipe, v.string) else null;
                if (p) |got| {
                    c.pipe = got;
                    c.from.pipe = c.kind;
                } else log.warn("{s}: pipe: not off, user or agents; left out", .{file});
            } else if (std.mem.eql(u8, key, "keymap_preset")) {
                const p = if (v == .string) std.meta.stringToEnum(KeymapPreset, v.string) else null;
                if (p) |got| {
                    c.keymap_preset = got;
                    c.from.keymap_preset = c.kind;
                } else log.warn("{s}: keymap_preset: not vscode, jetbrains or sublime; left out", .{file});
            } else if (std.mem.eql(u8, key, "save.auto") or std.mem.eql(u8, key, "save.auto_delay_ms")) {
                if (c.options.set(key, v)) {
                    if (key.len == "save.auto".len) c.from.save_auto = c.kind;
                } else |_| log.warn("{s}: {s}: {s}; left out", .{ file, key, if (key.len == "save.auto".len) "not off, after_delay, on_focus_change or on_window_change" else "not a whole number from 100 to 60000" });
            } else if (std.mem.eql(u8, key, "run.save_first")) {
                c.options.set(key, v) catch log.warn("{s}: {s}: not true or false; left out", .{ file, key });
            } else if (std.mem.eql(u8, key, "line_height")) {
                if (c.options.set(key, v)) {
                    c.from.line_height = c.kind;
                } else |_| log.warn("{s}: line_height: not a number from 1 to {d}; left out", .{ file, Options.max_line_height });
            } else if (std.mem.eql(u8, key, "tab_width") or std.mem.eql(u8, key, "line_numbers") or std.mem.eql(u8, key, "hot_exit") or std.mem.eql(u8, key, "vim_mode") or std.mem.eql(u8, key, "completion") or std.mem.eql(u8, key, "conceal") or std.mem.eql(u8, key, "inlay_hints") or std.mem.eql(u8, key, "code_lens") or std.mem.eql(u8, key, "inline_blame") or std.mem.eql(u8, key, "git_code_lens") or std.mem.eql(u8, key, "diff.layout") or std.mem.eql(u8, key, "panel.position") or std.mem.eql(u8, key, "git.autofetch") or std.mem.eql(u8, key, "explorer.git_status") or std.mem.eql(u8, key, "release_notes.show_on_update") or std.mem.eql(u8, key, "font_size") or std.mem.eql(u8, key, "window_zoom")) {
                if (c.options.set(key, v)) {
                    if (key[0] == 't') c.from.tab_width = c.kind else if (key[0] == 'l') c.from.line_numbers = c.kind else if (key[0] == 'f') c.from.font_size = c.kind else if (key[0] == 'd') c.from.diff_layout = c.kind else if (key[0] == 'p') c.from.panel_position = c.kind else if (key[0] == 'r') c.from.release_notes_show_on_update = c.kind;
                } else |_| log.warn("{s}: {s}: {s}; left out", .{ file, key, switch (key[0]) {
                    't' => "not a whole number from 1 to 16",
                    'f' => "not a number from 6 to 72",
                    'w' => "not a whole number from 50 to 300",
                    'd' => "not unified, split or guided",
                    'p' => "not bottom, left or right",
                    else => "not true or false",
                } });
            } else if (std.mem.eql(u8, key, "layout.views")) {
                if (viewPlacesOf(v, file)) |p| {
                    c.options.views = p;
                    c.from.views = c.kind;
                } else log.warn("{s}: layout.views: not an object of views and places; left out", .{file});
            } else if (Options.chromeIndex(key) != null and std.mem.eql(u8, key, Options.chrome_keys[Options.chromeIndex(key).?][1])) {
                if (c.options.set(key, v)) {
                    c.from.chrome[Options.chromeIndex(key).?] = c.kind;
                } else |_| log.warn("{s}: {s}: not true or false; left out", .{ file, key });
            } else if (std.mem.eql(u8, key, "languages")) {
                const over = try parseLanguages(a, v, file);
                // A setting left out or refused keeps the one below.
                for (over) |*l| for (c.languages) |old| if (std.mem.eql(u8, old.name, l.name)) {
                    if (l.tab_width == null) l.tab_width = old.tab_width;
                    if (l.line_height == null) l.line_height = old.line_height;
                    if (l.format_on_save == null) l.format_on_save = old.format_on_save;
                    if (l.git_code_lens == null) l.git_code_lens = old.git_code_lens;
                };
                c.languages = try merge(Language, "name", a, c.languages, over);
            } else if (std.mem.eql(u8, key, "linters")) {
                c.linters = try merge(LinterPick, "language", a, c.linters, try parseLinters(a, v, file));
            } else if (std.mem.eql(u8, key, "formatters")) {
                c.formatters = try merge(FormatterPick, "language", a, c.formatters, try parseFormatters(a, v, file));
            } else if (std.mem.eql(u8, key, "runners")) {
                const over = try parseRunners(a, v, file);
                // A command a layer sets alone keeps the other below.
                // A layer's own run or repl stands on Windows too: the
                // windows one below isn't kept over it (#686).
                for (over) |*r| for (c.runners) |old| if (std.mem.eql(u8, old.language, r.language)) {
                    if (r.run == null) {
                        r.run = old.run;
                        if (r.windows_run == null) r.windows_run = old.windows_run;
                    }
                    if (r.repl == null) {
                        r.repl = old.repl;
                        if (r.windows_repl == null) r.windows_repl = old.windows_repl;
                    }
                };
                c.runners = try merge(LanguageRunner, "language", a, c.runners, over);
            } else if (std.mem.eql(u8, key, "env")) {
                c.env = try merge(env_probe.Var, "name", a, c.env, try parseEnv(a, v, file));
            } else if (std.mem.eql(u8, key, "file_types")) {
                c.file_types = try merge(FileType, "pattern", a, c.file_types, try parseFileTypes(a, v, file));
            } else if (std.mem.eql(u8, key, "language_servers")) {
                const over = try parseLanguageServers(a, v, file, c.kind);
                var shadowed: std.ArrayList(LanguageServer) = .fromOwnedSlice(@constCast(c.shadowed));
                for (over) |o| if (o.pick != null) for (c.language_servers) |old| if (std.mem.eql(u8, old.language, o.language)) {
                    try shadowed.append(a, old);
                    break;
                };
                c.shadowed = shadowed.items;
                const all = try mergeServers(a, c.language_servers, over, file);
                c.language_servers = all[0..@min(all.len, max_language_servers)];
            } else if (std.mem.eql(u8, key, "plugins")) {
                if (v != .object) {
                    log.warn("{s}: plugins: not an object; left out", .{file});
                    continue;
                }
                var pit = v.object.iterator();
                while (pit.next()) |pe| {
                    if (std.mem.eql(u8, pe.key_ptr.*, "download_servers")) {
                        // What swala fetches is the person's to decide, not a folder's.
                        if (c.kind == .project)
                            log.warn("{s}: plugins.download_servers: a folder can't set it; left out", .{file})
                        else if (pe.value_ptr.* == .bool)
                            c.download_servers = pe.value_ptr.bool
                        else
                            log.warn("{s}: plugins.download_servers: not true or false; left out", .{file});
                        continue;
                    }
                    if (std.mem.eql(u8, pe.key_ptr.*, "suggest")) {
                        if (pe.value_ptr.* == .bool) c.suggest = pe.value_ptr.bool else log.warn("{s}: plugins.suggest: not true or false; left out", .{file});
                        continue;
                    }
                    if (std.mem.eql(u8, pe.key_ptr.*, "sources")) {
                        const all = strings(a, pe.value_ptr.*) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Bad => {
                                log.warn("{s}: plugins.sources: not a list of URLs; left out", .{file});
                                continue;
                            },
                        };
                        var ok: std.ArrayList([]const u8) = .empty;
                        for (all) |u| {
                            if (ok.items.len == plugin_index.max_sources) break;
                            if (plugin_index.validSource(u)) try ok.append(a, u) else log.warn("{s}: plugins.sources: \"{s}\": not an https URL; left out", .{ file, u });
                        }
                        c.sources = ok.items;
                        continue;
                    }
                    const which = pe.key_ptr.*;
                    const is_enabled = std.mem.eql(u8, which, "enabled");
                    if (!is_enabled and !std.mem.eql(u8, which, "disabled")) {
                        log.warn("{s}: plugins.{s}: not a setting; left out", .{ file, which });
                        continue;
                    }
                    const ids = strings(a, pe.value_ptr.*) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Bad => {
                            log.warn("{s}: plugins.{s}: not a list of plugin ids; left out", .{ file, which });
                            continue;
                        },
                    };
                    if (is_enabled) c.enabled_ids = ids else c.disabled = ids;
                }
            } else if (std.mem.eql(u8, key, "terminal.profiles")) {
                c.terminal_profiles = try merge(Profile, "name", a, c.terminal_profiles, try parseProfiles(a, v, file));
            } else if (std.mem.eql(u8, key, "terminal.default_profile")) {
                if (v == .null or (v == .string and v.string.len > 0)) {
                    c.terminal_default_profile = if (v == .null) null else v.string;
                    c.from.terminal_default_profile = c.kind;
                } else log.warn("{s}: terminal.default_profile: not a profile's name; left out", .{file});
            } else if (std.mem.eql(u8, key, "terminal.font")) {
                // null: the text's, over a layer below that set one.
                if (v == .null) {
                    c.terminal_font = null;
                    c.from.terminal_font = c.kind;
                } else if (v == .string and std.mem.trim(u8, v.string, " \t").len > 0) {
                    c.terminal_font = v.string;
                    c.from.terminal_font = c.kind;
                } else log.warn("{s}: terminal.font: not a font's name; left out", .{file});
            } else if (std.mem.eql(u8, key, "ui_font")) {
                if (v == .null) {
                    c.ui_font = null;
                    c.from.ui_font = c.kind;
                } else if (v == .string and std.mem.trim(u8, v.string, " \t").len > 0) {
                    c.ui_font = v.string;
                    c.from.ui_font = c.kind;
                } else log.warn("{s}: ui_font: not a font's name; left out", .{file});
            } else if (std.mem.eql(u8, key, "ui_font_size")) {
                if (v == .null) {
                    c.options.ui_font_size = null;
                    c.from.ui_font_size = c.kind;
                } else if (Options.fontSize(v)) |x| {
                    c.options.ui_font_size = x;
                    c.from.ui_font_size = c.kind;
                } else log.warn("{s}: ui_font_size: not a size from {d} to {d}; left out", .{ file, Options.min_font_size, Options.max_font_size });
            } else if (std.mem.eql(u8, key, "terminal.line_height")) {
                if (v == .null) {
                    c.options.terminal_line_height = null;
                    c.from.terminal_line_height = c.kind;
                } else if (Options.lineHeight(v)) |x| {
                    c.options.terminal_line_height = x;
                    c.from.terminal_line_height = c.kind;
                } else log.warn("{s}: terminal.line_height: not a number from 1 to {d}; left out", .{ file, Options.max_line_height });
            } else if (std.mem.eql(u8, key, "terminal.font_size")) {
                if (v == .null) {
                    c.options.terminal_font_size = null;
                    c.from.terminal_font_size = c.kind;
                } else if (Options.fontSize(v)) |x| {
                    c.options.terminal_font_size = x;
                    c.from.terminal_font_size = c.kind;
                } else log.warn("{s}: terminal.font_size: not a size from {d} to {d}; left out", .{ file, Options.min_font_size, Options.max_font_size });
            } else if (std.mem.indexOfScalar(u8, key, '.') != null) {
                // A plugin's setting (#268), checked once plugins are known.
                var list: std.ArrayList(PluginValue) = .fromOwnedSlice(@constCast(c.plugin_values));
                for (list.items) |*pv| {
                    if (std.mem.eql(u8, pv.key, key)) {
                        pv.* = .{ .key = pv.key, .value = v, .from = c.kind };
                        break;
                    }
                } else try list.append(a, .{ .key = try a.dupe(u8, key), .value = v, .from = c.kind });
                c.plugin_values = list.items;
            } else log.warn("{s}: {s}: not a setting; left out", .{ file, key });
        }
    }

    /// A layer's entries, then those below it that it doesn't name (by
    /// `field`): the higher layer's come first, so they're found first.
    fn merge(comptime T: type, comptime field: []const u8, a: std.mem.Allocator, below: []const T, over: []const T) error{OutOfMemory}![]const T {
        var named: std.StringHashMapUnmanaged(void) = .empty;
        try named.ensureTotalCapacity(a, @intCast(over.len));
        for (over) |o| named.putAssumeCapacity(@field(o, field), {});
        var out: std.ArrayList(T) = try .initCapacity(a, over.len + below.len);
        out.appendSliceAssumeCapacity(over);
        for (below) |old| if (!named.contains(@field(old, field))) out.appendAssumeCapacity(old);
        return out.items;
    }

    fn parseLanguages(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]Language {
        if (v != .object) {
            log.warn("{s}: languages: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(Language) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const lang = languages.byName(name) orelse {
                log.warn("{s}: languages.{s}: not a language swala knows; left out", .{ file, name });
                continue;
            };
            if (e.value_ptr.* != .object) {
                log.warn("{s}: languages.{s}: not an object; left out", .{ file, name });
                continue;
            }
            var l: Language = .{ .name = lang.names[0] };
            var fit = e.value_ptr.object.iterator();
            while (fit.next()) |f| {
                if (std.mem.eql(u8, f.key_ptr.*, "format_on_save")) {
                    if (f.value_ptr.* == .bool) l.format_on_save = f.value_ptr.bool else log.warn("{s}: languages.{s}.format_on_save: not true or false; left out", .{ file, name });
                } else if (std.mem.eql(u8, f.key_ptr.*, "git_code_lens")) {
                    if (f.value_ptr.* == .bool) l.git_code_lens = f.value_ptr.bool else log.warn("{s}: languages.{s}.git_code_lens: not true or false; left out", .{ file, name });
                } else if (std.mem.eql(u8, f.key_ptr.*, "line_height")) {
                    l.line_height = Options.lineHeight(f.value_ptr.*) orelse blk: {
                        log.warn("{s}: languages.{s}.line_height: not a number from 1 to {d}; left out", .{ file, name, Options.max_line_height });
                        break :blk null;
                    };
                } else if (std.mem.eql(u8, f.key_ptr.*, "tab_width")) {
                    l.tab_width = Options.tabWidth(f.value_ptr.*) orelse blk: {
                        log.warn("{s}: languages.{s}.tab_width: not a whole number from 1 to 16; left out", .{ file, name });
                        break :blk null;
                    };
                } else log.warn("{s}: languages.{s}.{s}: not a setting; left out", .{ file, name, f.key_ptr.* });
            }
            try out.append(a, l);
        }
        return out.items;
    }

    fn parseLinters(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const LinterPick {
        if (v != .object) {
            log.warn("{s}: linters: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(LinterPick) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const names: ?[]const []const u8 = switch (e.value_ptr.*) {
                .bool => |b| if (b) {
                    log.warn("{s}: linters.{s}: true isn't a choice (false, or a list of names); left out", .{ file, e.key_ptr.* });
                    continue;
                } else null,
                else => strings(a, e.value_ptr.*) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Bad => {
                        log.warn("{s}: linters.{s}: not false or a list of names; left out", .{ file, e.key_ptr.* });
                        continue;
                    },
                },
            };
            try out.append(a, .{ .language = e.key_ptr.*, .names = names });
        }
        return out.items;
    }

    fn parseRunners(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]LanguageRunner {
        if (v != .object) {
            log.warn("{s}: runners: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(LanguageRunner) = .empty;
        var it = v.object.iterator();
        each: while (it.next()) |e| {
            const name = e.key_ptr.*;
            if (name.len == 0 or name.len > plugin.max_id) continue;
            var r: LanguageRunner = .{ .language = name };
            switch (e.value_ptr.*) {
                // Turned off: both commands empty, over what's below.
                .bool => |b| if (!b) {
                    r.run = "";
                    r.repl = "";
                } else {
                    log.warn("{s}: runners.{s}: true isn't a runner; left out", .{ file, name });
                    continue;
                },
                .object => |o| {
                    var fit = o.iterator();
                    while (fit.next()) |f| {
                        if (std.mem.eql(u8, f.key_ptr.*, "windows")) {
                            parseWindowsRunner(&r, f.value_ptr.*, file);
                            continue;
                        }
                        const which: *?[]const u8 = if (std.mem.eql(u8, f.key_ptr.*, "run")) &r.run else if (std.mem.eql(u8, f.key_ptr.*, "repl")) &r.repl else {
                            log.warn("{s}: runners.{s}.{s}: not run, repl or windows; left out", .{ file, name, f.key_ptr.* });
                            continue;
                        };
                        const cmd = f.value_ptr.*;
                        if (!oneLine(cmd)) {
                            log.warn("{s}: runners.{s}.{s}: not a one-line command of at most {d} bytes; left out", .{ file, name, f.key_ptr.*, max_runner_command });
                            continue :each;
                        }
                        which.* = cmd.string;
                    }
                },
                else => {
                    log.warn("{s}: runners.{s}: not an object or false; left out", .{ file, name });
                    continue;
                },
            }
            try out.append(a, r);
        }
        return out.items;
    }

    fn oneLine(cmd: std.json.Value) bool {
        return cmd == .string and cmd.string.len <= max_runner_command and std.mem.indexOfAny(u8, cmd.string, "\x00\n\r") == null;
    }

    /// A runner's `windows` (#686): `false` none on Windows, else its
    /// `run` and `repl`; what doesn't read warned and left out alone.
    fn parseWindowsRunner(r: *LanguageRunner, v: std.json.Value, file: []const u8) void {
        switch (v) {
            .bool => |b| if (!b) {
                r.windows_run = "";
                r.windows_repl = "";
            } else log.warn("{s}: runners.{s}.windows: true isn't a runner; left out", .{ file, r.language }),
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |f| {
                    const which: *?[]const u8 = if (std.mem.eql(u8, f.key_ptr.*, "run")) &r.windows_run else if (std.mem.eql(u8, f.key_ptr.*, "repl")) &r.windows_repl else {
                        log.warn("{s}: runners.{s}.windows.{s}: not run or repl; left out", .{ file, r.language, f.key_ptr.* });
                        continue;
                    };
                    if (!oneLine(f.value_ptr.*)) {
                        log.warn("{s}: runners.{s}.windows.{s}: not a one-line command of at most {d} bytes; left out", .{ file, r.language, f.key_ptr.*, max_runner_command });
                        continue;
                    }
                    which.* = f.value_ptr.string;
                }
            },
            else => log.warn("{s}: runners.{s}.windows: not an object or false; left out", .{ file, r.language }),
        }
    }

    /// The runner for a language, by any of its names; its commands
    /// empty when turned off; on Windows its `windows` commands over the
    /// others.
    pub fn runnerFor(c: *const Config, names: []const []const u8) ?LanguageRunner {
        return c.runnerOn(builtin.os.tag, names);
    }

    /// `runnerFor` as it reads on `os`.
    pub fn runnerOn(c: *const Config, os: std.Target.Os.Tag, names: []const []const u8) ?LanguageRunner {
        for (names) |n| for (c.runners) |r| if (std.mem.eql(u8, r.language, n)) {
            var out = r;
            if (os == .windows) {
                if (r.windows_run) |x| out.run = x;
                if (r.windows_repl) |x| out.repl = x;
            }
            return out;
        };
        return null;
    }

    fn parseFormatters(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const FormatterPick {
        if (v != .object) {
            log.warn("{s}: formatters: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(FormatterPick) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const name = if (e.value_ptr.* == .string and e.value_ptr.string.len > 0 and e.value_ptr.string.len <= 2 * plugin.max_id + 1) e.value_ptr.string else {
                log.warn("{s}: formatters.{s}: not a formatter's name; left out", .{ file, e.key_ptr.* });
                continue;
            };
            try out.append(a, .{ .language = e.key_ptr.*, .name = name });
        }
        return out.items;
    }

    /// `terminal.profiles`: each a `path`, `args`, `env`, `cwd`; null
    /// takes one a layer below set out.
    fn parseProfiles(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const Profile {
        if (v != .object) {
            log.warn("{s}: terminal.profiles: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(Profile) = .empty;
        var it = v.object.iterator();
        each: while (it.next()) |e| {
            const name = e.key_ptr.*;
            const pv = e.value_ptr.*;
            if (name.len == 0) continue;
            if (name.len > max_profile_name) {
                log.warn("{s}: terminal.profiles: a name past {d} bytes; left out", .{ file, max_profile_name });
                continue;
            }
            if (pv == .null) {
                try out.append(a, .{ .name = name, .path = "" });
                continue;
            }
            const path = if (pv == .object) pv.object.get("path") else null;
            if (path == null or path.? != .string or path.?.string.len == 0 or std.mem.indexOfScalar(u8, path.?.string, 0) != null) {
                log.warn("{s}: terminal.profiles.{s}: needs a \"path\" naming a program; left out", .{ file, name });
                continue;
            }
            var p: Profile = .{ .name = name, .path = path.?.string };
            if (pv.object.get("args")) |args| {
                if (args != .array) {
                    log.warn("{s}: terminal.profiles.{s}.args: not a list; profile left out", .{ file, name });
                    continue;
                }
                const list = try a.alloc([]const u8, args.array.items.len);
                for (args.array.items, list) |x, *o| {
                    if (x != .string or std.mem.indexOfScalar(u8, x.string, 0) != null) {
                        log.warn("{s}: terminal.profiles.{s}.args: not all strings; profile left out", .{ file, name });
                        continue :each;
                    }
                    o.* = x.string;
                }
                p.args = list;
            }
            if (pv.object.get("env")) |env| p.env = try parseEnv(a, env, file);
            if (pv.object.get("cwd")) |cwd| switch (cwd) {
                // A NUL would cut the path the child enters (#353 review).
                .string => |d| if (std.mem.indexOfScalar(u8, d, 0) != null) {
                    log.warn("{s}: terminal.profiles.{s}.cwd: not a folder's path; profile left out", .{ file, name });
                    continue;
                } else {
                    p.cwd = if (d.len > 0) d else null;
                },
                .null => {},
                else => log.warn("{s}: terminal.profiles.{s}.cwd: not a folder's path; left out", .{ file, name }),
            };
            try out.append(a, p);
        }
        return out.items;
    }

    /// The profile `name`, unless a layer took it out.
    pub fn profile(c: *const Config, name: []const u8) ?*const Profile {
        for (c.terminal_profiles) |*p| if (std.mem.eql(u8, p.name, name)) return if (p.path.len > 0) p else null;
        return null;
    }

    fn parseEnv(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const env_probe.Var {
        if (v != .object) {
            log.warn("{s}: env: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(env_probe.Var) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null) {
                log.warn("{s}: env.{s}: not a variable's name; left out", .{ file, name });
                continue;
            }
            const value: ?[]const u8 = switch (e.value_ptr.*) {
                .string => |s| if (std.mem.indexOfScalar(u8, s, 0) == null) s else {
                    log.warn("{s}: env.{s}: holds a NUL; left out", .{ file, name });
                    continue;
                },
                .null => null,
                else => {
                    log.warn("{s}: env.{s}: not a string or null; left out", .{ file, name });
                    continue;
                },
            };
            try out.append(a, .{ .name = name, .value = value });
        }
        return out.items;
    }

    fn parseFileTypes(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const FileType {
        if (v != .object) {
            log.warn("{s}: file_types: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(FileType) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const pattern = e.key_ptr.*;
            const lang = if (e.value_ptr.* == .string) languages.byName(e.value_ptr.string) else null;
            if (lang == null or pattern.len == 0) {
                log.warn("{s}: file_types.{s}: not the name of a language swala knows; left out", .{ file, pattern });
                continue;
            }
            try out.append(a, .{ .pattern = pattern, .language = lang.?.names[0] });
        }
        return out.items;
    }

    /// `merge` by language, a server set with only a `binary` (#151)
    /// or `settings` (#537) laid over the one below it (settings merged
    /// key by key, the layer's winning); one naming no program left out.
    fn mergeServers(a: std.mem.Allocator, below: []const LanguageServer, over: []const LanguageServer, file: []const u8) error{OutOfMemory}![]const LanguageServer {
        const laid = try a.dupe(LanguageServer, over);
        for (laid) |*o| if (o.command == null and o.pick == null and (o.binary != null or o.settings != null)) for (below) |old| {
            if (!std.mem.eql(u8, old.language, o.language)) continue;
            // Turned off below (null): settings alone don't turn it on.
            if (old.command == null and old.pick == null and old.binary == null and old.settings == null) {
                o.* = old;
            } else if (old.command != null or old.pick != null or old.binary != null) {
                const b = o.binary;
                const v = o.settings;
                o.* = old;
                if (b) |x| o.binary = x;
                if (v) |x| o.settings = try mergeJson(a, old.settings, x);
            }
            break;
        };
        const all = try merge(LanguageServer, "language", a, below, laid);
        var out: std.ArrayList(LanguageServer) = try .initCapacity(a, all.len);
        for (all) |ls| {
            if (ls.command == null and ls.pick == null) if (ls.binary) |b| if (b.path == null) {
                log.warn("{s}: language_servers.{s}.binary: no path, and no server set below to run; left out", .{ file, ls.language });
                continue;
            };
            if (ls.command == null and ls.pick == null and ls.binary == null and ls.settings != null) {
                log.warn("{s}: language_servers.{s}.settings: no server set below to give them; left out", .{ file, ls.language });
                continue;
            }
            out.appendAssumeCapacity(ls);
        }
        return out.items;
    }

    /// `over` laid on `base`: objects merged key by key, `over` winning;
    /// anything else `over`. Each within `max_settings_depth`, so is this.
    pub fn mergeJson(a: std.mem.Allocator, base: ?std.json.Value, over: std.json.Value) error{OutOfMemory}!std.json.Value {
        const b = base orelse return over;
        if (b != .object or over != .object) return over;
        var out: std.json.ObjectMap = .empty;
        var it = b.object.iterator();
        while (it.next()) |e| try out.put(a, e.key_ptr.*, e.value_ptr.*);
        var oit = over.object.iterator();
        while (oit.next()) |e| try out.put(a, e.key_ptr.*, try mergeJson(a, b.object.get(e.key_ptr.*), e.value_ptr.*));
        return .{ .object = out };
    }

    fn parseBinary(a: std.mem.Allocator, v: std.json.Value, file: []const u8, name: []const u8, from: layersMod.Kind) error{ OutOfMemory, Bad }!Binary {
        if (v != .object) {
            log.warn("{s}: language_servers.{s}.binary: not an object; left out", .{ file, name });
            return error.Bad;
        }
        var b: Binary = .{ .from = from };
        var it = v.object.iterator();
        while (it.next()) |f| {
            const k = f.key_ptr.*;
            const x = f.value_ptr.*;
            if (std.mem.eql(u8, k, "path")) {
                if (x != .string or x.string.len == 0 or x.string.len > max_arg_len or std.mem.indexOfScalar(u8, x.string, 0) != null) {
                    log.warn("{s}: language_servers.{s}.binary.path: not a path of up to {d} bytes, without NULs; left out", .{ file, name, max_arg_len });
                    return error.Bad;
                }
                b.path = x.string;
            } else if (std.mem.eql(u8, k, "args")) {
                b.args = strings(a, x) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Bad => {
                        log.warn("{s}: language_servers.{s}.binary.args: not a list of up to {d} strings of up to {d} bytes, without NULs; left out", .{ file, name, max_args, max_arg_len });
                        return error.Bad;
                    },
                };
            } else if (std.mem.eql(u8, k, "env")) {
                b.env = try parseEnv(a, x, file);
            } else if (std.mem.eql(u8, k, "ignore_system_path")) {
                if (x != .bool) {
                    log.warn("{s}: language_servers.{s}.binary.ignore_system_path: not true or false; left out", .{ file, name });
                    return error.Bad;
                }
                b.ignore_system_path = x.bool;
            } else log.warn("{s}: language_servers.{s}.binary.{s}: not a setting; left out", .{ file, name, k });
        }
        return b;
    }

    fn parseLanguageServers(a: std.mem.Allocator, v: std.json.Value, file: []const u8, from: layersMod.Kind) error{OutOfMemory}![]const LanguageServer {
        if (v != .object) {
            log.warn("{s}: language_servers: not an object; left out", .{file});
            return &.{};
        }
        var out: std.ArrayList(LanguageServer) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            if (out.items.len >= max_language_servers) {
                log.warn("{s}: language_servers: over {d}; the rest left out", .{ file, max_language_servers });
                break;
            }
            const ok = name.len > 0 and name.len <= 64 and for (name) |ch| {
                if (ch <= ' ' or ch >= 0x7f or ch == '"' or ch == '\\') break false;
            } else true;
            if (!ok) {
                log.warn("{s}: language_servers: \"{s}\": not a language id; left out", .{ file, name[0..@min(name.len, 64)] });
                continue;
            }
            const val = e.value_ptr.*;
            if (val == .null) {
                try out.append(a, .{ .language = name, .command = null });
                continue;
            }
            if (val == .string) {
                if (val.string.len == 0 or val.string.len > 2 * plugin.max_id + 1) {
                    log.warn("{s}: language_servers.{s}: not a plugin's server; left out", .{ file, name });
                    continue;
                }
                try out.append(a, .{ .language = name, .command = null, .pick = val.string });
                continue;
            }
            if (val != .object) {
                log.warn("{s}: language_servers.{s}: not an object, a plugin's server or null; left out", .{ file, name });
                continue;
            }
            var ls: LanguageServer = .{ .language = name, .command = null };
            var bad = false;
            var fit = val.object.iterator();
            while (fit.next()) |f| {
                const k = f.key_ptr.*;
                if (std.mem.eql(u8, k, "command") or std.mem.eql(u8, k, "file_types")) {
                    const list = strings(a, f.value_ptr.*) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Bad => {
                            log.warn("{s}: language_servers.{s}.{s}: not a list of up to {d} strings of up to {d} bytes, without NULs; left out", .{ file, name, k, max_args, max_arg_len });
                            bad = true;
                            continue;
                        },
                    };
                    if (k[0] == 'c') ls.command = list else ls.file_types = list;
                } else if (std.mem.eql(u8, k, "binary")) {
                    ls.binary = parseBinary(a, f.value_ptr.*, file, name, from) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Bad => {
                            bad = true;
                            continue;
                        },
                    };
                } else if (std.mem.eql(u8, k, "server")) {
                    // A plugin's server picked, with settings or a binary
                    // laid on it (#556 review): as the string form.
                    const x = f.value_ptr.*;
                    if (x != .string or x.string.len == 0 or x.string.len > 2 * plugin.max_id + 1) {
                        log.warn("{s}: language_servers.{s}.server: not a plugin's server; left out", .{ file, name });
                        bad = true;
                        continue;
                    }
                    ls.pick = x.string;
                } else if (std.mem.eql(u8, k, "settings")) {
                    if (deeperThan(f.value_ptr.*, max_settings_depth)) {
                        log.warn("{s}: language_servers.{s}.settings: nested over {d} deep; left out", .{ file, name, max_settings_depth });
                    } else ls.settings = f.value_ptr.*;
                } else log.warn("{s}: language_servers.{s}.{s}: not a setting; left out", .{ file, name, k });
            }
            if (!bad and ls.pick != null and ls.command != null) {
                log.warn("{s}: language_servers.{s}: both a command and a server; left out", .{ file, name });
                continue;
            }
            const cmd = ls.command orelse &.{};
            // A program named empty is wrong whatever else is set (#537
            // review): it'd replace the one below with nothing to run.
            if (!bad and cmd.len > 0 and cmd[0].len == 0 and ls.binary == null) {
                log.warn("{s}: language_servers.{s}.command: an empty program; left out", .{ file, name });
                continue;
            }
            if (bad or cmd.len == 0 and ls.pick == null and ls.binary == null and ls.settings == null) {
                if (!bad) log.warn("{s}: language_servers.{s}: no command; left out", .{ file, name });
                continue;
            }
            if (cmd.len == 0) ls.command = null;
            try out.append(a, ls);
        }
        return out.items;
    }

    /// `v` as a list of strings within the limits; `Bad` otherwise.
    pub fn strings(a: std.mem.Allocator, v: std.json.Value) error{ OutOfMemory, Bad }![]const []const u8 {
        if (v != .array or v.array.items.len > max_args) return error.Bad;
        const out = try a.alloc([]const u8, v.array.items.len);
        for (v.array.items, out) |item, *o| {
            if (item != .string or item.string.len > max_arg_len or std.mem.indexOfScalar(u8, item.string, 0) != null) return error.Bad;
            o.* = item.string;
        }
        return out;
    }

    /// `config.json` in each of `layers`, least specific first, over
    /// the defaults (`layers.zig`). A layer with no file is none; one
    /// that can't be read is left out (logged) and `usable` cleared.
    pub fn load(gpa: std.mem.Allocator, io: Io, layers: []const Layer) error{OutOfMemory}!Config {
        return loadWith(gpa, io, layers, null);
    }

    /// `load`, with the contributions of `plugins` (#96) laid between
    /// the machine's layer and the user's: the user's settings win, and
    /// `plugins.disabled` (the user's own list when it has one) turns
    /// plugins off. `plugins` must outlive the config.
    pub fn loadWith(gpa: std.mem.Allocator, io: Io, layers: []const Layer, plugins: ?*const plugin.Set) error{OutOfMemory}!Config {
        var c: Config = .{};
        errdefer c.deinit();
        var plugins_done = false;
        for (layers, 0..) |l, i| {
            const bit = @as(u16, 1) << @intCast(@min(i, 15));
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ l.path, file_name }) catch file_name;
            // A folder's config.json that's a link (a repository can
            // commit one) isn't read: its settings are the folder's own.
            if (l.kind == .project) {
                const linked = if (l.dir.statFile(io, file_name, .{ .follow_symlinks = false })) |st| st.kind == .sym_link else |_| false;
                if (linked) {
                    log.warn("{s}: a link; this file left out", .{name});
                    continue;
                }
            }
            const read = l.dir.readFileAlloc(io, file_name, gpa, .limited(max_size));
            // The lists plugins are applied with: the user's, else the
            // machine's, taken at the user's layer or, with none, before
            // the first folder layer: never a folder's.
            if (!plugins_done and (l.kind == .user or l.kind == .project)) {
                plugins_done = true;
                const mine = l.kind == .user;
                const own_off = if (!mine) null else if (read) |t| try idsIn(&c, gpa, t, "disabled") else |_| null;
                const own_on = if (!mine) null else if (read) |t| try idsIn(&c, gpa, t, "enabled") else |_| null;
                c.plugins_off = own_off orelse c.disabled;
                c.plugins_on = own_on orelse c.enabled_ids;
                if (plugins) |set| try c.applyPlugins(gpa, set, c.plugins_off, c.plugins_on);
            }
            const text = read catch |e| switch (e) {
                error.FileNotFound => continue,
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => {
                    log.warn("{s}: over {d} bytes; this file left out", .{ name, max_size });
                    c.broken |= bit;
                    continue;
                },
                else => {
                    log.warn("{s}: {t}; this file left out", .{ name, e });
                    c.broken |= bit;
                    continue;
                },
            };
            defer gpa.free(text);
            const before = c.usable;
            c.usable = true;
            c.kind = l.kind;
            c.trusted = l.trusted;
            try c.apply(gpa, text, name);
            c.trusted = true;
            if (!c.usable) c.broken |= bit;
            c.usable = before;
        }
        if (!plugins_done) {
            c.plugins_off = c.disabled;
            c.plugins_on = c.enabled_ids;
            if (plugins) |set| try c.applyPlugins(gpa, set, c.plugins_off, c.plugins_on);
        }
        if (plugins != null) try c.resolvePicks();
        if (plugins) |set| if (c.arena != null) try c.checkPluginSettings(set);
        c.usable = c.broken == 0;
        return c;
    }

    /// Plugin setting `st`'s value (#268): config.json's when it fits,
    /// else its default.
    pub fn setting(c: *const Config, st: *const plugin.Setting) plugin.Value {
        for (c.plugin_values) |*pv| if (std.mem.eql(u8, pv.key, st.key)) return pv.checkOf(st) orelse st.default;
        return st.default;
    }

    /// The settings plugin server `ls` is given (#268): its plugin's
    /// settings that name it, as nested objects by their keys' dots, each
    /// config.json's value or its default; null when there are none.
    pub fn serverSettings(c: *const Config, a: std.mem.Allocator, ls: LanguageServer) error{OutOfMemory}!?std.json.Value {
        const id = ls.plugin orelse return null;
        const name = ls.server orelse return null;
        const p = for (c.enabled) |p| {
            if (std.mem.eql(u8, p.id, id)) break p;
        } else return null;
        var root: ?std.json.Value = null;
        for (p.settings.properties) |*st| {
            const for_it = st.server orelse continue;
            if (!std.mem.eql(u8, for_it, name)) continue;
            if (root == null) root = .{ .object = .empty };
            var at = &root.?;
            var parts = std.mem.splitScalar(u8, st.key, '.');
            while (parts.next()) |part| {
                const last = parts.peek() == null;
                const e = try at.object.getOrPut(a, part);
                if (last) {
                    e.value_ptr.* = try jsonOf(a, c.setting(st));
                } else if (!e.found_existing or e.value_ptr.* != .object) e.value_ptr.* = .{ .object = .empty };
                at = e.value_ptr;
                if (last) break;
            }
        }
        return root;
    }

    /// `v` as a JSON value, its strings borrowed (#268).
    pub fn jsonOf(a: std.mem.Allocator, v: plugin.Value) error{OutOfMemory}!std.json.Value {
        return switch (v) {
            .boolean => |b| .{ .bool = b },
            .number => |n| .{ .float = n },
            .integer => |n| .{ .integer = n },
            .string => |t| .{ .string = t },
            .strings => |l| blk: {
                var arr: std.json.Array = .init(a);
                for (l) |t| try arr.append(.{ .string = t });
                break :blk .{ .array = arr };
            },
            .map => |m| blk: {
                var o: std.json.ObjectMap = .empty;
                for (m) |e| try o.put(a, e.key, .{ .string = e.value });
                break :blk .{ .object = o };
            },
        };
    }

    /// Which layer set `st` (#268); null: the default (unset, or not
    /// fitting that setting).
    pub fn settingFrom(c: *const Config, st: *const plugin.Setting) ?layersMod.Kind {
        for (c.plugin_values) |*pv| if (std.mem.eql(u8, pv.key, st.key)) return if (pv.checkOf(st) != null) pv.from else null;
        return null;
    }

    /// Plugin settings' values read as their types (#268): an enabled
    /// plugin's that doesn't fit is warned of and its default used; a
    /// disabled one's kept untouched; a key no plugin declares warned of
    /// and left out.
    fn checkPluginSettings(c: *Config, set: *const plugin.Set) error{OutOfMemory}!void {
        const a = c.arena.?.allocator();
        var kept: usize = 0;
        const vals: []PluginValue = @constCast(c.plugin_values);
        for (vals) |pv_| {
            var pv = pv_;
            var declared = false;
            var checks: std.ArrayList(PluginValue.Check) = .empty;
            for (set.plugins) |*p| for (p.settings.properties) |*st| {
                if (!std.mem.eql(u8, st.key, pv.key)) continue;
                declared = true;
                // The plugins that run (`enabled`), each by its own
                // schema; a disabled one's leaves the value untouched.
                const runs = for (c.enabled) |e| {
                    if (std.mem.eql(u8, e.id, p.id)) break true;
                } else false;
                if (!runs) continue;
                const v = try plugin.Value.read(a, std.meta.activeTag(st.default), pv.value);
                if (v != null and st.fits(v.?)) try checks.append(a, .{ .setting = st, .value = v.? }) else log.warn("{s}: not a value {s} takes; its default used", .{ pv.key, p.id });
            };
            if (!declared) {
                log.warn("{s}: not a setting (no plugin declares it); left out", .{pv.key});
                continue;
            }
            pv.checks = checks.items;
            vals[kept] = pv;
            kept += 1;
        }
        c.plugin_values = vals[0..kept];
    }

    /// `plugins.<key>` (disabled, enabled) in a layer's `text`, when it
    /// says.
    fn idsIn(c: *Config, gpa: std.mem.Allocator, text: []const u8, key: []const u8) error{OutOfMemory}!?[]const []const u8 {
        if (c.arena == null) c.arena = .init(gpa);
        const a = c.arena.?.allocator();
        var place: jsonc.Place = undefined;
        const root = jsonc.parse(a, text, &place) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return null,
        };
        if (root != .object) return null;
        const p = root.object.get("plugins") orelse return null;
        if (p != .object) return null;
        const d = p.object.get(key) orelse return null;
        return strings(a, d) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bad => null,
        };
    }

    /// Whether plugin `p` is off: named in `plugins.disabled`, or off by
    /// default and not named in `plugins.enabled`, as plugins were
    /// applied (`plugins_off`, `plugins_on`).
    pub fn pluginOff(c: *const Config, p: *const plugin.Plugin) bool {
        return off(p, c.plugins_off, c.plugins_on);
    }

    fn off(p: *const plugin.Plugin, disabled: []const []const u8, enabled_ids: []const []const u8) bool {
        return contains(disabled, p.id) or (p.off_by_default and !contains(enabled_ids, p.id));
    }

    /// The enabled plugins' file types and servers over what's there. Two
    /// plugins giving one language or pattern: the first by id, warned.
    fn applyPlugins(c: *Config, gpa: std.mem.Allocator, set: *const plugin.Set, disabled: []const []const u8, enabled_ids: []const []const u8) error{OutOfMemory}!void {
        if (c.arena == null) c.arena = .init(gpa);
        const a = c.arena.?.allocator();
        for (disabled) |id| if (set.get(id) == null) log.warn("plugins.disabled: {s}: no such plugin", .{id});
        for (enabled_ids) |id| if (set.get(id) == null) log.warn("plugins.enabled: {s}: no such plugin", .{id});
        var composers: std.ArrayList(ComposerOf) = .empty;
        var used: std.ArrayList([]const u8) = .empty;
        var enabled: std.ArrayList(*const plugin.Plugin) = .empty;
        var types: std.ArrayList(FileType) = .empty;
        var servers: std.ArrayList(LanguageServer) = .empty;
        var add_ons: std.ArrayList(LanguageServer) = .empty;
        var owner: std.StringHashMapUnmanaged([]const u8) = .empty;
        var type_owner: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (set.plugins) |*p| {
            if (off(p, disabled, enabled_ids)) continue;
            for (p.composers) |*one| {
                const at = if (one.default) defaults: {
                    var n: usize = 0;
                    while (n < composers.items.len and composers.items[n].composer.default) n += 1;
                    break :defaults n;
                } else composers.items.len;
                try composers.insert(a, at, .{ .plugin = p, .composer = one });
            }
            try used.append(a, p.id);
            try enabled.append(a, p);
            for (p.file_types) |t| {
                const got = try type_owner.getOrPut(a, t.pattern);
                if (got.found_existing) {
                    if (!std.mem.eql(u8, got.value_ptr.*, p.id)) log.warn("file type {s}: from both {s} and {s}; {s}'s used", .{ t.pattern, got.value_ptr.*, p.id, got.value_ptr.* });
                    continue;
                }
                got.value_ptr.* = p.id;
                try types.append(a, t);
            }
            for (p.language_servers) |s| {
                // Add-ons run beside the language's server (#403): no clash.
                if (s.add_on) {
                    var ls = fromPlugin(p.id, s, s.language);
                    ls.add_on_name = try std.fmt.allocPrint(a, "{s}:{s}", .{ p.id, s.name });
                    if (add_ons.items.len < max_add_ons) try add_ons.append(a, ls) else log.warn("{s}:{s}: past {d} add-on servers; left out", .{ p.id, s.name, max_add_ons });
                    continue;
                }
                const got = try owner.getOrPut(a, s.language);
                if (got.found_existing) {
                    if (!std.mem.eql(u8, got.value_ptr.*, p.id)) log.warn("{s}: servers from both {s} and {s}; {s}'s used. To use the other: \"language_servers\": {{ \"{s}\": \"{s}:{s}\" }}", .{ s.language, got.value_ptr.*, p.id, got.value_ptr.*, s.language, p.id, s.name });
                    continue;
                }
                got.value_ptr.* = p.id;
                try servers.append(a, fromPlugin(p.id, s, s.language));
            }
        }
        c.plugins_used = used.items;
        c.composers = composers.items;
        c.enabled = enabled.items;
        c.file_types = try merge(FileType, "pattern", a, c.file_types, types.items);
        const all = try merge(LanguageServer, "language", a, c.language_servers, servers.items);
        c.language_servers = all[0..@min(all.len, max_language_servers)];
        c.add_ons = add_ons.items;
    }

    fn fromPlugin(id: []const u8, s: plugin.Server, language: []const u8) LanguageServer {
        return .{ .language = language, .command = s.command, .file_types = s.file_types, .settings = s.settings, .plugin = id, .server = s.name, .install_hint = s.install_hint, .download = s.download, .runtime = s.runtime, .add_on = s.add_on, .json_schemas = s.json_schemas, .untrusted_settings = s.untrusted_settings };
    }

    /// Each `pick` replaced by the plugin's server it names; one naming
    /// none (or, by short name, several) falls back to the first enabled
    /// plugin's server for its language, else is dropped, warned.
    fn resolvePicks(c: *Config) error{OutOfMemory}!void {
        const a = c.arena.?.allocator();
        var out: std.ArrayList(LanguageServer) = try .initCapacity(a, c.language_servers.len);
        for (c.language_servers) |ls| {
            const pick = ls.pick orelse {
                out.appendAssumeCapacity(ls);
                continue;
            };
            if (c.findServer(pick)) |found| {
                var picked = fromPlugin(found[0], found[1], ls.language);
                // A layer's settings or binary laid over the pick (#537
                // review): kept, onto the server it names.
                if (ls.settings) |v| picked.settings = try mergeJson(a, picked.settings, v);
                if (ls.binary) |b| picked.binary = b;
                out.appendAssumeCapacity(picked);
                continue;
            }
            log.warn("language_servers.{s}: \"{s}\": no such plugin server (or more than one by that name); the one below kept", .{ ls.language, pick });
            var i = c.shadowed.len;
            while (i > 0) {
                i -= 1;
                if (!std.mem.eql(u8, c.shadowed[i].language, ls.language)) continue;
                // That one may be a pick too, already resolved or not.
                if (c.shadowed[i].pick == null) out.appendAssumeCapacity(c.shadowed[i]);
                break;
            }
        }
        c.language_servers = out.items;
        // An add-on picked as a language's own server runs as that, not
        // a second time beside it (#481 review).
        var kept: std.ArrayList(LanguageServer) = try .initCapacity(a, c.add_ons.len);
        for (c.add_ons) |x| {
            const picked = for (c.language_servers) |ls| {
                if (ls.plugin != null and ls.server != null and std.mem.eql(u8, ls.plugin.?, x.plugin.?) and std.mem.eql(u8, ls.server.?, x.server.?)) break true;
            } else false;
            if (!picked) kept.appendAssumeCapacity(x);
        }
        c.add_ons = kept.items;
    }

    fn findServer(c: *const Config, pick: []const u8) ?struct { []const u8, plugin.Server } {
        if (std.mem.indexOfScalar(u8, pick, ':')) |colon| {
            const id = pick[0..colon];
            for (c.enabled) |p| if (std.mem.eql(u8, p.id, id)) for (p.language_servers) |s| {
                if (std.mem.eql(u8, s.name, pick[colon + 1 ..])) return .{ p.id, s };
            };
            return null;
        }
        var hit: ?struct { []const u8, plugin.Server } = null;
        for (c.enabled) |p| for (p.language_servers) |s| if (std.mem.eql(u8, s.name, pick)) {
            if (hit != null) return null;
            hit = .{ p.id, s };
        };
        return hit;
    }

    pub fn contains(list: []const []const u8, s: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, s)) return true;
        return false;
    }

    const max_size = 1 << 20;

    /// The tab width for files in `language` (null: none known).
    pub fn tabWidthFor(c: *const Config, language: ?[]const u8) u8 {
        const lang = languages.byName(language orelse return c.options.tab_width) orelse return c.options.tab_width;
        for (c.languages) |l| if (std.mem.eql(u8, l.name, lang.names[0])) return l.tab_width orelse c.options.tab_width;
        return c.options.tab_width;
    }

    /// The line height for files in `language` (#502).
    pub fn lineHeightFor(c: *const Config, language: ?[]const u8) f32 {
        const lang = languages.byName(language orelse return c.options.line_height) orelse return c.options.line_height;
        for (c.languages) |l| if (std.mem.eql(u8, l.name, lang.names[0])) return l.line_height orelse c.options.line_height;
        return c.options.line_height;
    }

    /// Whether files in `language` are formatted before they're saved.
    /// Whether files in `language` get git lenses (#576): its own
    /// `languages.<name>.git_code_lens`, else `git_code_lens`.
    pub fn gitCodeLens(c: *const Config, language: ?[]const u8) bool {
        if (languages.byName(language orelse "")) |lang| for (c.languages) |l| if (std.mem.eql(u8, l.name, lang.names[0])) if (l.git_code_lens) |on| return on;
        return c.options.git_code_lens;
    }

    pub fn formatOnSave(c: *const Config, language: ?[]const u8) bool {
        const lang = languages.byName(language orelse return false) orelse return false;
        for (c.languages) |l| if (std.mem.eql(u8, l.name, lang.names[0])) return l.format_on_save orelse false;
        return false;
    }

    /// The formatter for files in `language` (#101): the one `formatters`
    /// names (`<plugin>:<name>` or a short name), else the enabled
    /// plugins' only one for it; several and none named: the first by
    /// plugin id, warned once a load. Null: none, the language server's
    /// formatting instead.
    pub fn formatterFor(c: *const Config, language: []const u8) ?FormatterFound {
        return c.findFormatter(language, true);
    }

    /// `formatterFor` with nothing logged: for what's asked each frame
    /// (the menu's Format Document).
    pub fn hasFormatter(c: *const Config, language: []const u8) bool {
        return c.findFormatter(language, false) != null;
    }

    fn findFormatter(c: *const Config, language: []const u8, say: bool) ?FormatterFound {
        const pick: ?[]const u8 = for (c.formatters) |p| {
            if (std.mem.eql(u8, p.language, language)) break p.name;
        } else null;
        var first: ?FormatterFound = null;
        var count: usize = 0;
        for (c.enabled) |p| for (p.formatters) |*f| {
            if (!contains(f.languages, language)) continue;
            if (pick) |want| {
                const short = std.mem.eql(u8, want, f.name);
                const full = want.len == p.id.len + 1 + f.name.len and std.mem.startsWith(u8, want, p.id) and want[p.id.len] == ':' and std.mem.endsWith(u8, want, f.name);
                if (short or full) return .{ .plugin = p.id, .formatter = f };
                continue;
            }
            count += 1;
            if (first == null) first = .{ .plugin = p.id, .formatter = f };
        };
        if (!say) return first;
        if (pick) |want| log.warn("formatters.{s}: {s}: no enabled plugin's formatter for it", .{ language, want });
        if (count > 1) log.warn("{s}: {d} formatters; {s}:{s} used. To pick: \"formatters\": {{ \"{s}\": \"<plugin>:<name>\" }}", .{ language, count, first.?.plugin, first.?.formatter.name, language });
        return first;
    }

    /// The enabled plugins' linters for `language` (#102), as `linters`
    /// in config.json allows, into `out`; how many.
    pub fn lintersFor(c: *const Config, language: []const u8, out: []LinterFound) usize {
        const names: ?[]const []const u8 = for (c.linters) |p| {
            if (std.mem.eql(u8, p.language, language)) break p.names orelse return 0;
        } else null;
        var n: usize = 0;
        for (c.enabled) |p| for (p.linters) |*l| {
            if (n == out.len) return n;
            if (!contains(l.languages, language)) continue;
            if (names) |want| {
                const ok = for (want) |w| {
                    const full = w.len == p.id.len + 1 + l.name.len and std.mem.startsWith(u8, w, p.id) and w[p.id.len] == ':' and std.mem.endsWith(u8, w, l.name);
                    if (full or std.mem.eql(u8, w, l.name)) break true;
                } else false;
                if (!ok) continue;
            }
            out[n] = .{ .plugin = p.id, .linter = l };
            n += 1;
        };
        return n;
    }

    /// The language `file_types` gives a file at `path`, if any.
    pub fn languageFor(c: *const Config, path: []const u8) ?*const languages.Language {
        return languageIn(c.file_types, path);
    }
};

/// The language `types` (config.json's `file_types`) give `path`, by its
/// name: a `.suffix` any case, else the whole name; null when none does.
pub fn languageIn(types: []const FileType, path: []const u8) ?*const languages.Language {
    const base = std.fs.path.basename(path);
    for (types) |t| {
        const hit = if (t.pattern[0] == '.')
            std.ascii.endsWithIgnoreCase(base, t.pattern)
        else
            std.mem.eql(u8, base, t.pattern);
        if (hit) return languages.byName(t.language);
    }
    return null;
}

/// Every setting's key, as config.json writes it.
pub const settings = [_][]const u8{ "font", "font_size", "ui_font", "ui_font_size", "terminal.font", "terminal.font_size", "terminal.line_height", "terminal.profiles", "terminal.default_profile", "window_zoom", "line_height", "theme", "theme_high_contrast", "keymap_preset", "pipe", "icon_set", "tab_width", "line_numbers", "hot_exit", "vim_mode", "completion", "conceal", "inlay_hints", "code_lens", "inline_blame", "git_code_lens", "diff.layout", "panel.position", "layout.views", "git.autofetch", "explorer.git_status", "release_notes.show_on_update", "run.save_first", "save.auto", "save.auto_delay_ms", "activity_bar", "status_bar", "menu_bar", "tabs", "layout.title_buttons", "layout.customize_button", "editor.title_actions", "explorer.header_tools", "scm.counts", "languages", "formatters", "runners", "linters", "file_types", "language_servers", "plugins", "env" };

/// A folder settings are read from (`layers.zig`).
const env_probe = @import("env_probe.zig");
const layersMod = @import("layers.zig");
pub const Layer = layersMod.Layer;

/// Settings that name programs to run: a project's own (`.swala/`)
/// apply only once its folder is trusted (#152, `trust.zig`).
// ponytail: swala's own keys; plugins' settings join when plugins
// declare settings of their own, by a `trust` mark in their schema.
pub const gated_keys = [_][]const u8{ "language_servers", "plugins", "env", "terminal.profiles", "terminal.default_profile", "pipe", "runners" };

/// swala's own dotted keys, not a plugin's.
const own_dotted = [_][]const u8{ "terminal.font", "terminal.font_size", "terminal.line_height", "save.auto", "save.auto_delay_ms", "diff.layout", "panel.position", "layout.views", "git.autofetch", "explorer.git_status", "release_notes.show_on_update", "layout.title_buttons", "layout.customize_button", "editor.title_actions", "explorer.header_tools", "scm.counts" };

pub fn isGated(key: []const u8) bool {
    for (gated_keys) |g| if (std.mem.eql(u8, g, key)) return true;
    for (own_dotted) |k| if (std.mem.eql(u8, k, key)) return false;
    // A plugin's setting (dotted, #268): a server may run what it names.
    return std.mem.indexOfScalar(u8, key, '.') != null;
}

/// The file's name in the config directory.
pub const file_name = "config.json";

const testing = std.testing;

test "theme_high_contrast (#269): unset by default; a name, a pair, null; wrong values left out" {
    var none = try Config.parse(testing.allocator, "{}", "config.json");
    defer none.deinit();
    try testing.expectEqual(null, none.theme_high_contrast);
    var one = try Config.parse(testing.allocator, "{ \"theme_high_contrast\": \"github-theme:high-contrast\" }", "config.json");
    defer one.deinit();
    try testing.expectEqualStrings("github-theme:high-contrast", one.theme_high_contrast.?.light);
    try testing.expectEqualStrings("github-theme:high-contrast", one.theme_high_contrast.?.dark);
    var pair = try Config.parse(testing.allocator, "{ \"theme_high_contrast\": { \"light\": \"hc-light\", \"dark\": \"hc-dark\" } }", "config.json");
    defer pair.deinit();
    try testing.expectEqualStrings("hc-light", pair.theme_high_contrast.?.light);
    try testing.expectEqualStrings("hc-dark", pair.theme_high_contrast.?.dark);
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var bad = try Config.parse(testing.allocator, "{ \"theme_high_contrast\": 5 }", "config.json");
    defer bad.deinit();
    try testing.expectEqual(null, bad.theme_high_contrast);
}

test "no file, or an empty one: the defaults" {
    var c = try Config.parse(testing.allocator, "{}", "config.json");
    defer c.deinit();
    try testing.expectEqualStrings("monospace", c.font);
    try testing.expectEqualStrings("default", c.theme.light);
    try testing.expectEqualStrings("default", c.theme.dark);
    try testing.expectEqual(Options{}, c.options);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var none = try Config.load(testing.allocator, testing.io, &.{.{ .dir = tmp.dir, .path = "." }});
    defer none.deinit();
    try testing.expectEqual(Options{}, none.options);
}

test "every setting, with comments and trailing commas" {
    const text =
        \\{
        \\  "font": "JetBrains Mono, monospace", // as $SWALA_FONT
        \\  "theme": "light",
        \\  "tab_width": 8,
        \\  "line_numbers": false,
        \\  "languages": { "markdown": { "tab_width": 2 }, },
        \\  /* where files go */
        \\  "file_types": { ".jsonl": "json", "Zonfile": "zig" },
        \\}
    ;
    var c = try Config.parse(testing.allocator, text, "config.json");
    defer c.deinit();
    try testing.expectEqualStrings("JetBrains Mono, monospace", c.font);
    try testing.expectEqualStrings("light", c.theme.light);
    try testing.expectEqual(Options{ .tab_width = 8, .line_numbers = false }, c.options);
    try testing.expectEqual(2, c.tabWidthFor("markdown"));
    try testing.expectEqual(2, c.tabWidthFor("md")); // its other name
    try testing.expectEqual(8, c.tabWidthFor("zig"));
    try testing.expectEqual(8, c.tabWidthFor(null));
    try testing.expectEqual(&languages.json, c.languageFor("/logs/today.jsonl").?);
    try testing.expectEqual(&languages.json, c.languageFor("TODAY.JSONL").?);
    try testing.expectEqual(&languages.zig, c.languageFor("/x/Zonfile").?);
    try testing.expectEqual(null, c.languageFor("/x/Zonfile.txt"));
}

test "wrong values keep their defaults; a syntax error keeps them all" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    const text =
        \\{
        \\  "tab_width": 0,
        \\  "line_numbers": "yes",
        \\  "theme": 3,
        \\  "languages": { "markdown": { "tab_width": 99 }, "klingon": {} },
        \\  "file_types": { ".x": "klingon", ".y": 1 },
        \\  "unknown": true
        \\}
    ;
    var c = try Config.parse(testing.allocator, text, "config.json");
    defer c.deinit();
    try testing.expectEqual(Options{}, c.options);
    try testing.expectEqualStrings("default", c.theme.dark);
    try testing.expectEqual(4, c.tabWidthFor("markdown"));
    try testing.expectEqual(null, c.languageFor("a.x"));
    try testing.expectEqual(null, c.languageFor("a.y"));
    // Not JSON at all, or not an object: the defaults.
    for ([_][]const u8{ "{ \"tab_width\": 2 \"theme\": \"light\" }", "[1, 2]", "", "\"x\"" }) |bad| {
        var d = try Config.parse(testing.allocator, bad, "config.json");
        defer d.deinit();
        try testing.expectEqual(Options{}, d.options);
        try testing.expectEqualStrings("default", d.theme.dark);
    }
}

test "set_option changes an option while swala runs; bad ones are refused" {
    var o: Options = .{};
    try o.set("tab_width", .{ .integer = 2 });
    try o.set("line_numbers", .{ .bool = false });
    try testing.expectEqual(Options{ .tab_width = 2, .line_numbers = false }, o);
    try testing.expectError(error.BadValue, o.set("tab_width", .{ .integer = 17 }));
    try testing.expectError(error.BadValue, o.set("tab_width", .{ .bool = true }));
    try testing.expectError(error.BadValue, o.set("line_numbers", .{ .integer = 1 }));
    try testing.expectError(error.UnknownOption, o.set("theme", .{ .string = "light" }));
    // Concealed values (#220): on by default, a bool.
    try testing.expect(o.conceal);
    try o.set("conceal", .{ .bool = false });
    try testing.expect(!o.conceal);
    // Inlay hints (#262): on by default, a bool.
    try o.set("inlay_hints", .{ .bool = false });
    try testing.expect(!o.inlay_hints);
    try testing.expectError(error.BadValue, o.set("inlay_hints", .{ .integer = 0 }));
    o.inlay_hints = true;
    // Code lenses (#570): on by default, a bool.
    try testing.expect(o.code_lens);
    try o.set("code_lens", .{ .bool = false });
    try testing.expect(!o.code_lens);
    try testing.expectError(error.BadValue, o.set("code_lens", .{ .integer = 0 }));
    o.code_lens = true;
    try testing.expectError(error.BadValue, o.set("conceal", .{ .string = "values" }));
    o.conceal = true;
    var c = try Config.parse(testing.allocator, "{ \"conceal\": false }", "config.json");
    defer c.deinit();
    try testing.expect(!c.options.conceal);
    try testing.expectEqual(Options{ .tab_width = 2, .line_numbers = false }, o);
}

test "load reads config.json from the config directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "{ \"tab_width\": 3 }" });
    var c = try Config.load(testing.allocator, testing.io, &.{.{ .dir = tmp.dir, .path = "." }});
    defer c.deinit();
    try testing.expectEqual(3, c.options.tab_width);
}

test "a file that can't be read as settings says so, so a reload keeps what's in use" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var bad = try Config.parse(testing.allocator, "{ \"tab_width\": 2,, }", "config.json");
    defer bad.deinit();
    try testing.expect(!bad.usable);
    var good = try Config.parse(testing.allocator, "{ \"tab_width\": 2, \"oops\": 1 }", "config.json");
    defer good.deinit();
    try testing.expect(good.usable); // a wrong key isn't the whole file
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var none = try Config.load(testing.allocator, testing.io, &.{.{ .dir = tmp.dir, .path = "." }});
    defer none.deinit();
    try testing.expect(none.usable); // no file: the defaults, on purpose
}

test "file types: a dotfile pattern also matches the file of that name; duplicate keys: the last wins" {
    var c = try Config.parse(testing.allocator, "{ \"file_types\": { \".eslintrc\": \"json\" }, \"tab_width\": 2, \"tab_width\": 6 }", "config.json");
    defer c.deinit();
    try testing.expectEqual(&languages.json, c.languageFor("/p/.eslintrc").?);
    try testing.expectEqual(&languages.json, c.languageFor("/p/x.eslintrc").?);
    try testing.expectEqual(6, c.options.tab_width);
}

test "language servers: a command and file types per language id; null turns one off; bad ones are left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    const text =
        \\{ "language_servers": {
        \\  "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] },
        \\  "zig": null,
        \\  "empty": { "command": [] },
        \\  "number": { "command": ["x", 1] },
        \\  "nul": { "command": ["x\u0000y"] },
        \\  "nothing": {},
        \\  "bad id": { "command": ["x"] },
        \\  "ts": { "command": ["typescript-language-server", "--stdio"], "oops": 1 }
        \\} }
    ;
    var c = try Config.parse(testing.allocator, text, "config.json");
    defer c.deinit();
    try testing.expectEqual(3, c.language_servers.len);
    try testing.expectEqualStrings("rust", c.language_servers[0].language);
    try testing.expectEqualStrings("rust-analyzer", c.language_servers[0].command.?[0]);
    try testing.expectEqualStrings(".rs", c.language_servers[0].file_types[0]);
    try testing.expectEqualStrings("zig", c.language_servers[1].language);
    try testing.expectEqual(null, c.language_servers[1].command);
    try testing.expectEqualStrings("--stdio", c.language_servers[2].command.?[1]);
}

test "layers: each key from the most specific layer that sets it; nested objects merge by key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "shipped");
    try tmp.dir.createDirPath(testing.io, "machine");
    try tmp.dir.createDirPath(testing.io, "user");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shipped/config.json", .data =
        \\{ "tab_width": 4, "line_numbers": true, "theme": "dark",
        \\  "languages": { "markdown": { "tab_width": 2 }, "zig": { "tab_width": 4 } },
        \\  "file_types": { ".jsonl": "json", ".json": "json" },
        \\  "language_servers": { "rust": { "command": ["rust-analyzer"] }, "go": { "command": ["gopls"] } } }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "machine/config.json", .data =
        \\{ "tab_width": 8, "language_servers": { "go": null } }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data =
        \\{ "tab_width": 3, "languages": { "zig": { "tab_width": 8 } }, "file_types": { ".jsonl": "zig", "Zonfile": "zig", ".config.json": "zig" } }
    });
    var dirs: [3]Io.Dir = undefined;
    for (&dirs, [_][]const u8{ "shipped", "machine", "user" }) |*d, n| d.* = try tmp.dir.openDir(testing.io, n, .{});
    defer for (&dirs) |*d| d.close(testing.io);
    const layers = [_]Layer{
        .{ .dir = dirs[0], .path = "shipped" },
        .{ .dir = dirs[1], .path = "machine" },
        .{ .dir = dirs[2], .path = "user" },
    };
    var c = try Config.load(testing.allocator, testing.io, &layers);
    defer c.deinit();
    try testing.expect(c.usable);
    try testing.expectEqual(3, c.options.tab_width); // the user's
    try testing.expect(c.options.line_numbers); // the shipped one's
    try testing.expectEqualStrings("dark", c.theme.dark);
    try testing.expectEqual(2, c.tabWidthFor("markdown")); // kept from below
    try testing.expectEqual(8, c.tabWidthFor("zig")); // replaced by key
    try testing.expectEqualStrings("zig", c.languageFor("a.jsonl").?.names[0]); // the user's pattern wins
    try testing.expectEqualStrings("zig", c.languageFor("Zonfile").?.names[0]);
    // Two patterns match: the user's is found before the shipped one.
    try testing.expectEqualStrings("zig", c.languageFor("a.config.json").?.names[0]);
    try testing.expectEqualStrings("json", c.languageFor("a.json").?.names[0]);
    // The machine turned go off; rust stays as shipped.
    var go_off = false;
    var rust = false;
    for (c.language_servers) |ls| {
        if (std.mem.eql(u8, ls.language, "go")) go_off = ls.command == null;
        if (std.mem.eql(u8, ls.language, "rust")) rust = ls.command != null;
    }
    try testing.expect(go_off and rust);
    var go_count: usize = 0;
    for (c.language_servers) |ls| go_count += @intFromBool(std.mem.eql(u8, ls.language, "go"));
    try testing.expectEqual(1, go_count); // one entry per key, not one per layer
}

test "layers: a broken layer is skipped whole, the ones below it still apply; a missing file is no layer" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "shipped");
    try tmp.dir.createDirPath(testing.io, "machine");
    try tmp.dir.createDirPath(testing.io, "user");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shipped/config.json", .data = "{ \"tab_width\": 4, \"line_numbers\": false }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "machine/config.json", .data = "{ \"tab_width\": 8,, }" });
    var dirs: [3]Io.Dir = undefined;
    for (&dirs, [_][]const u8{ "shipped", "machine", "user" }) |*d, n| d.* = try tmp.dir.openDir(testing.io, n, .{});
    defer for (&dirs) |*d| d.close(testing.io);
    const layers = [_]Layer{
        .{ .dir = dirs[0], .path = "shipped" },
        .{ .dir = dirs[1], .path = "machine" },
        .{ .dir = dirs[2], .path = "user" },
    };
    var c = try Config.load(testing.allocator, testing.io, &layers);
    defer c.deinit();
    try testing.expectEqual(4, c.options.tab_width); // the broken 8 is not taken
    try testing.expect(!c.options.line_numbers);
    try testing.expect(!c.usable); // a reload keeps what's in use
    // The user's file removed (here: never there): the layers below show.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "machine/config.json", .data = "{}" });
    var after = try Config.load(testing.allocator, testing.io, &layers);
    defer after.deinit();
    try testing.expect(after.usable);
    try testing.expectEqual(4, after.options.tab_width);
}

test "the shipped config.json is every setting, at its default" {
    const text = @embedFile("shipped_config");
    var c = try Config.parse(testing.allocator, text, "assets/config.json");
    defer c.deinit();
    try testing.expect(c.usable);
    const d: Config = .{};
    try testing.expectEqualStrings(d.font, c.font);
    try testing.expectEqual(d.theme.light.len, c.theme.light.len);
    try testing.expectEqualStrings(d.theme.light, c.theme.light);
    try testing.expectEqualStrings(d.theme.dark, c.theme.dark);
    try testing.expectEqualStrings(d.icon_set, c.icon_set);
    try testing.expectEqual(d.options, c.options);
    try testing.expectEqual(0, c.languages.len);
    try testing.expectEqual(0, c.file_types.len);
    try testing.expectEqual(0, c.language_servers.len);
    try testing.expectEqual(0, c.env.len);
    // Plugins come from the plugins repo's index.
    try testing.expectEqual(1, c.sources.len);
    try testing.expectEqualStrings(plugin_index.default_source, c.sources[0]);
    // Every setting is in it, and nothing else.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var place: jsonc.Place = undefined;
    const root = try jsonc.parse(arena.allocator(), text, &place);
    try testing.expectEqual(settings.len, root.object.count());
    for (settings) |k| try testing.expect(root.object.contains(k));
}

test "theme: a name for both variants, or one per variant; following the desktop by default" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var d = try Config.parse(testing.allocator, "{}", "config.json");
    defer d.deinit();
    try testing.expectEqualStrings("default", d.theme.light);
    try testing.expectEqualStrings("default", d.theme.dark);
    var one = try Config.parse(testing.allocator, "{ \"theme\": \"sea\" }", "config.json");
    defer one.deinit();
    try testing.expectEqualStrings("sea", one.theme.light);
    try testing.expectEqualStrings("sea", one.theme.dark);
    var two = try Config.parse(testing.allocator, "{ \"theme\": { \"light\": \"paper\", \"dark\": \"night\" } }", "config.json");
    defer two.deinit();
    try testing.expectEqualStrings("paper", two.theme.light);
    try testing.expectEqualStrings("night", two.theme.dark);
    // One left out keeps what's below; a wrong kind is left out.
    try two.apply(testing.allocator, "{ \"theme\": { \"dark\": \"ink\", \"light\": 3, \"x\": \"y\" } }", "user");
    try testing.expectEqualStrings("paper", two.theme.light);
    try testing.expectEqualStrings("ink", two.theme.dark);
}

test "layers: an invalid value in a higher layer keeps the lower one's, inside languages too" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var c = try Config.parse(testing.allocator, "{ \"languages\": { \"markdown\": { \"tab_width\": 2 } } }", "machine");
    defer c.deinit();
    try c.apply(testing.allocator, "{ \"languages\": { \"markdown\": { \"tab_width\": 99 } } }", "user");
    try testing.expectEqual(2, c.tabWidthFor("markdown"));
    try c.apply(testing.allocator, "{ \"languages\": { \"markdown\": { \"tab_width\": 3 } } }", "user");
    try testing.expectEqual(3, c.tabWidthFor("markdown"));
}

test "layers: many keys on both sides merge, each found" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var c: Config = .{};
    defer c.deinit();
    for ([_]u8{ 'a', 'b' }) |side| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a.allocator(), "{ \"file_types\": {");
        for (0..20_000) |i| try text.print(a.allocator(), "{s}\".{c}{d}\": \"zig\"", .{ if (i == 0) "" else ",", side, i });
        try text.appendSlice(a.allocator(), "} }");
        try c.apply(testing.allocator, text.items, "layer");
    }
    try testing.expectEqual(40_000, c.file_types.len);
    try testing.expectEqualStrings(".b0", c.file_types[0].pattern); // the higher layer's first
}

test "each setting says which layer it came from; a refused value doesn't count" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "shipped");
    try tmp.dir.createDirPath(io, "machine");
    try tmp.dir.createDirPath(io, "user");
    try tmp.dir.writeFile(io, .{ .sub_path = "shipped/config.json", .data = "{ \"tab_width\": 4, \"theme\": \"default\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "machine/config.json", .data = "{ \"tab_width\": 2, \"font\": \"Mono\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/config.json", .data = "{ \"tab_width\": 99, \"theme\": { \"dark\": \"night\" } }" });
    var dirs: [3]std.Io.Dir = undefined;
    for (&dirs, [_][]const u8{ "shipped", "machine", "user" }) |*d, n| d.* = try tmp.dir.openDir(io, n, .{});
    defer for (&dirs) |*d| d.close(io);
    var c = try Config.load(testing.allocator, io, &.{ .{ .dir = dirs[0], .path = "s", .kind = .shipped }, .{ .dir = dirs[1], .path = "m", .kind = .machine }, .{ .dir = dirs[2], .path = "u", .kind = .user } });
    defer c.deinit();
    try testing.expectEqual(From{ .tab_width = .machine, .font = .machine, .theme = .user, .line_numbers = null }, c.from);
}

fn testPlugins(list: []const [2][]const u8) !plugin.Set {
    var set: plugin.Set = .{ .arena = .init(testing.allocator) };
    errdefer set.deinit();
    const a = set.arena.allocator();
    const out = try a.alloc(plugin.Plugin, list.len);
    for (list, out) |item, *p| {
        const text = try std.fmt.allocPrint(a, "{{ \"schema\": 1, \"id\": \"{s}\", \"name\": \"{s}\", \"version\": \"1.0.0\", \"swala\": \">=0.0.1\", \"contributes\": {s} }}", .{ item[0], item[0], item[1] });
        p.* = (try plugin.parse(a, text, item[0], try std.fmt.allocPrint(a, "/p/{s}", .{item[0]}), .user, "1.0.0")).?;
    }
    set.plugins = out;
    return set;
}

/// `machine` and `user` (null: no file) as layers, with `set`.
fn loadTest(tmp: *testing.TmpDir, machine: []const u8, user: ?[]const u8, set: *const plugin.Set) !Config {
    try tmp.dir.createDirPath(testing.io, "m");
    try tmp.dir.createDirPath(testing.io, "u");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "m/config.json", .data = machine });
    if (user) |u| try tmp.dir.writeFile(testing.io, .{ .sub_path = "u/config.json", .data = u }) else tmp.dir.deleteFile(testing.io, "u/config.json") catch {};
    var m = try tmp.dir.openDir(testing.io, "m", .{});
    defer m.close(testing.io);
    var u = try tmp.dir.openDir(testing.io, "u", .{});
    defer u.close(testing.io);
    return Config.loadWith(testing.allocator, testing.io, &.{ .{ .dir = m, .path = "m", .kind = .machine }, .{ .dir = u, .path = "u", .kind = .user } }, set);
}

fn serverFor(c: *const Config, language: []const u8) ?LanguageServer {
    for (c.language_servers) |ls| if (std.mem.eql(u8, ls.language, language)) return ls;
    return null;
}

const rust_plugin = .{ "rust", "{ \"language_servers\": [ { \"name\": \"ra\", \"language\": \"rust\", \"command\": [\"rust-analyzer\"], \"settings\": { \"x\": 1 } } ] }" };

test "a plugin's server and file types apply over the machine's, under the user's" {
    var set = try testPlugins(&.{rust_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const machine = "{ \"language_servers\": { \"rust\": { \"command\": [\"machine-ra\"] } } }";
    var c = try loadTest(&tmp, machine, null, &set);
    defer c.deinit();
    const s = serverFor(&c, "rust").?;
    try testing.expectEqualStrings("rust-analyzer", s.command.?[0]);
    try testing.expectEqualStrings("rust", s.plugin.?);
    try testing.expectEqual(1, s.settings.?.object.get("x").?.integer);
    try testing.expectEqualStrings("rust", c.plugins_used[0]);
    var mine = try loadTest(&tmp, machine, "{ \"language_servers\": { \"rust\": { \"command\": [\"mine\"] } } }", &set);
    defer mine.deinit();
    try testing.expectEqualStrings("mine", serverFor(&mine, "rust").?.command.?[0]);
    try testing.expectEqual(null, serverFor(&mine, "rust").?.plugin);
}

const pets_plugin = .{ "pets", "{ \"settings\": { \"properties\": { \"pets.kind\": { \"type\": \"string\", \"enum\": [\"cat\", \"dog\"], \"default\": \"cat\" }, \"pets.speed\": { \"type\": \"integer\", \"minimum\": 1, \"maximum\": 10, \"default\": 3 }, \"pets.toys\": { \"type\": \"array\", \"items\": { \"type\": \"string\" }, \"default\": [] } } } }" };

test "plugin settings (#268): a value from the most specific layer, its source; ill-typed ones warned and the default used" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{pets_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{ \"pets.kind\": \"dog\", \"pets.speed\": 4 }", "{ \"pets.speed\": 11, \"pets.toys\": [\"ball\", \"rope\"] }", &set);
    defer c.deinit();
    const props = set.plugins[0].settings.properties;
    try testing.expectEqualStrings("dog", c.setting(&props[0]).string);
    try testing.expectEqual(.machine, c.settingFrom(&props[0]).?);
    // Out of bounds in the user's layer: warned, the default (not the machine's).
    try testing.expectEqual(3, c.setting(&props[1]).integer);
    try testing.expectEqual(null, c.settingFrom(&props[1]));
    try testing.expectEqualStrings("rope", c.setting(&props[2]).strings[1]);
    try testing.expectEqual(.user, c.settingFrom(&props[2]).?);
}

test "plugin settings (#268): a disabled plugin's values kept untouched; a dotted key no plugin declares warned" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{pets_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{}", "{ \"plugins\": { \"disabled\": [\"pets\"] }, \"pets.kind\": \"fish\", \"editor.fontSize\": 3 }", &set);
    defer c.deinit();
    try testing.expectEqual(1, c.plugin_values.len);
    try testing.expectEqualStrings("pets.kind", c.plugin_values[0].key);
}

const py_plugin = .{ "python", "{ \"settings\": { \"properties\": { \"python.analysis.typeCheckingMode\": { \"type\": \"string\", \"enum\": [\"off\", \"basic\", \"strict\"], \"default\": \"basic\", \"server\": \"pyright\" }, \"python.analysis.extra\": { \"type\": \"array\", \"items\": { \"type\": \"string\" }, \"default\": [], \"server\": \"pyright\" }, \"python.other\": { \"type\": \"boolean\", \"default\": true } } }, \"language_servers\": [ { \"name\": \"pyright\", \"language\": \"python\", \"command\": [\"pyright-langserver\"] } ] }" };

test "plugin settings (#268): a server's, nested by their keys' dots, values or defaults" {
    var set = try testPlugins(&.{py_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{}", "{ \"python.analysis.typeCheckingMode\": \"strict\" }", &set);
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = (try c.serverSettings(arena.allocator(), serverFor(&c, "python").?)).?;
    const analysis = v.object.get("python").?.object.get("analysis").?.object;
    try testing.expectEqualStrings("strict", analysis.get("typeCheckingMode").?.string);
    try testing.expectEqual(0, analysis.get("extra").?.array.items.len);
    // Not the server's: left out.
    try testing.expectEqual(null, v.object.get("python").?.object.get("other"));
    // A server with no settings declared: none.
    try testing.expectEqual(null, try c.serverSettings(arena.allocator(), .{ .language = "x", .command = null }));
}

test "the user's null turns a plugin's server off" {
    var set = try testPlugins(&.{rust_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{}", "{ \"language_servers\": { \"rust\": null } }", &set);
    defer c.deinit();
    try testing.expectEqual(null, serverFor(&c, "rust").?.command);
}

test "plugins.disabled turns a plugin off" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // an unknown id warns
    var set = try testPlugins(&.{ .{ "go", "{ \"language_servers\": [ { \"name\": \"gopls\", \"language\": \"go\", \"command\": [\"gopls\"] } ] }" }, rust_plugin });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var off = try loadTest(&tmp, "{}", "{ \"plugins\": { \"disabled\": [\"rust\"] } }", &set);
    defer off.deinit();
    try testing.expect(serverFor(&off, "rust") == null);
    try testing.expect(serverFor(&off, "go") != null);
    // The user's list replaces the machine's.
    var back = try loadTest(&tmp, "{ \"plugins\": { \"disabled\": [\"rust\"] } }", "{ \"plugins\": { \"disabled\": [] } }", &set);
    defer back.deinit();
    try testing.expect(serverFor(&back, "rust") != null);
    var machine_off = try loadTest(&tmp, "{ \"plugins\": { \"disabled\": [\"rust\"] } }", "{}", &set);
    defer machine_off.deinit();
    try testing.expect(serverFor(&machine_off, "rust") == null);
    var unknown = try loadTest(&tmp, "{}", "{ \"plugins\": { \"disabled\": [\"nope\"] } }", &set);
    defer unknown.deinit();
    try testing.expect(serverFor(&unknown, "rust") != null and serverFor(&unknown, "go") != null);
}

/// Plugins from whole manifests (`testPlugins` takes contributions only).
fn testManifests(list: []const [2][]const u8) !plugin.Set {
    var set: plugin.Set = .{ .arena = .init(testing.allocator) };
    errdefer set.deinit();
    const a = set.arena.allocator();
    const out = try a.alloc(plugin.Plugin, list.len);
    for (list, out) |item, *p| p.* = (try plugin.parse(a, item[1], item[0], try std.fmt.allocPrint(a, "/p/{s}", .{item[0]}), .distribution, "1.0.0")).?;
    set.plugins = out;
    return set;
}

test "plugins.enabled (#513): a plugin off by default stays off until enabled; disabled wins; the user's own disabled list doesn't turn it on; composers the default first" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // an unknown id warns
    var set = try testManifests(&.{
        .{ "aider", "{ \"schema\": 1, \"id\": \"aider\", \"name\": \"Aider\", \"version\": \"1.0.0\", \"swala\": \">=0.0.1\", \"contributes\": { \"composers\": [ { \"name\": \"aider\", \"command\": [\"aider-acp\"] } ] } }" },
        .{ "claude", "{ \"schema\": 1, \"id\": \"claude\", \"name\": \"Claude\", \"version\": \"1.0.0\", \"swala\": \">=0.0.1\", \"off_by_default\": true, \"contributes\": { \"composers\": [ { \"name\": \"claude\", \"command\": [\"claude-agent-acp\"], \"default\": true } ] } }" },
    });
    defer set.deinit();
    const claude = &set.plugins[1];
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var none = try loadTest(&tmp, "{}", null, &set);
    defer none.deinit();
    try testing.expect(none.pluginOff(claude) and !none.pluginOff(&set.plugins[0]));
    try testing.expectEqual(1, none.composers.len);
    try testing.expectEqualStrings("aider", none.composers[0].composer.name);

    var on = try loadTest(&tmp, "{}", "{ \"plugins\": { \"enabled\": [\"claude\", \"nope\"] } }", &set);
    defer on.deinit();
    try testing.expect(!on.pluginOff(claude));
    try testing.expectEqual(2, on.composers.len);
    try testing.expectEqualStrings("claude", on.composers[0].composer.name); // the default first
    try testing.expectEqualStrings("claude", on.composers[0].plugin.id);

    var machine_on = try loadTest(&tmp, "{ \"plugins\": { \"enabled\": [\"claude\"] } }", "{}", &set);
    defer machine_on.deinit();
    try testing.expect(!machine_on.pluginOff(claude));

    var wins = try loadTest(&tmp, "{}", "{ \"plugins\": { \"enabled\": [\"claude\"], \"disabled\": [\"claude\"] } }", &set);
    defer wins.deinit();
    try testing.expect(wins.pluginOff(claude));
    try testing.expectEqual(1, wins.composers.len);

    var own = try loadTest(&tmp, "{}", "{ \"plugins\": { \"disabled\": [\"rust\"] } }", &set);
    defer own.deinit();
    try testing.expect(own.pluginOff(claude));
    try testing.expectEqual(1, own.composers.len);
}

test "plugins.enabled (#513): a folder's own lists, trusted or not, don't turn a plugin on or off: plugins are applied from the user's and the machine's" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testManifests(&.{
        .{ "aider", "{ \"schema\": 1, \"id\": \"aider\", \"name\": \"Aider\", \"version\": \"1.0.0\", \"swala\": \">=0.0.1\" }" },
        .{ "claude", "{ \"schema\": 1, \"id\": \"claude\", \"name\": \"Claude\", \"version\": \"1.0.0\", \"swala\": \">=0.0.1\", \"off_by_default\": true, \"contributes\": { \"composers\": [ { \"name\": \"claude\", \"command\": [\"claude-agent-acp\"] } ] } }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "u");
    try tmp.dir.createDirPath(testing.io, "p");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "u/config.json", .data = "{}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p/config.json", .data = "{ \"plugins\": { \"enabled\": [\"claude\"], \"disabled\": [\"aider\"] } }" });
    var u = try tmp.dir.openDir(testing.io, "u", .{});
    defer u.close(testing.io);
    var p = try tmp.dir.openDir(testing.io, "p", .{});
    defer p.close(testing.io);
    for ([_]bool{ false, true }) |trusted| {
        var c = try Config.loadWith(testing.allocator, testing.io, &.{ .{ .dir = u, .path = "u", .kind = .user }, .{ .dir = p, .path = "p", .kind = .project, .trusted = trusted } }, &set);
        defer c.deinit();
        try testing.expect(c.pluginOff(&set.plugins[1]));
        try testing.expect(!c.pluginOff(&set.plugins[0]));
        try testing.expectEqual(0, c.composers.len);
        // What a switch writes starts from the user's lists, not the folder's.
        try testing.expectEqual(0, c.plugins_on.len);
        try testing.expectEqual(0, c.plugins_off.len);
        if (!trusted) try testing.expectEqualStrings("plugins", c.gated[0]);
        // No user layer at all (its folder couldn't be made): the folder's
        // lists still don't count (#522 review).
        var bare = try Config.loadWith(testing.allocator, testing.io, &.{.{ .dir = p, .path = "p", .kind = .project, .trusted = trusted }}, &set);
        defer bare.deinit();
        try testing.expect(bare.pluginOff(&set.plugins[1]));
        try testing.expect(!bare.pluginOff(&set.plugins[0]));
        try testing.expectEqual(0, bare.plugins_on.len);
    }
}

test "plugins.suggest turns suggestions off; on by default (#217)" {
    var set = try testPlugins(&.{rust_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var on = try loadTest(&tmp, "{}", "{}", &set);
    defer on.deinit();
    try testing.expect(on.suggest);
    var off = try loadTest(&tmp, "{}", "{ \"plugins\": { \"suggest\": false } }", &set);
    defer off.deinit();
    try testing.expect(!off.suggest);
}

test "plugins.sources: https indexes only, the user's list over the shipped one (#98)" {
    var set = try testPlugins(&.{rust_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the http one warns
    var c = try loadTest(&tmp, "{ \"plugins\": { \"sources\": [\"https://a/index.json\"] } }", "{ \"plugins\": { \"sources\": [\"http://b/index.json\", \"https://c/index.json\"] } }", &set);
    defer c.deinit();
    try testing.expectEqual(1, c.sources.len);
    try testing.expectEqualStrings("https://c/index.json", c.sources[0]);
    var shipped = try loadTest(&tmp, "{ \"plugins\": { \"sources\": [\"https://a/index.json\"] } }", "{}", &set);
    defer shipped.deinit();
    try testing.expectEqualStrings("https://a/index.json", shipped.sources[0]);
}

test "two plugins with one language: the first by id" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the clash warns
    var set = try testPlugins(&.{
        .{ "a-rust", "{ \"language_servers\": [ { \"name\": \"ra\", \"language\": \"rust\", \"command\": [\"a\"] } ] }" },
        .{ "b-rust", "{ \"language_servers\": [ { \"name\": \"ra2\", \"language\": \"rust\", \"command\": [\"b\"] }, { \"name\": \"t\", \"language\": \"toml\", \"command\": [\"taplo\"] } ] }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{}", null, &set);
    defer c.deinit();
    try testing.expectEqualStrings("a", serverFor(&c, "rust").?.command.?[0]);
    var rust_servers: usize = 0;
    for (c.language_servers) |ls| rust_servers += @intFromBool(std.mem.eql(u8, ls.language, "rust"));
    try testing.expectEqual(1, rust_servers); // the other isn't kept behind it
    try testing.expectEqualStrings("taplo", serverFor(&c, "toml").?.command.?[0]);
    try testing.expectEqual(2, c.plugins_used.len);
}

test "an add-on server (#403): kept beside its language's server, no clash; turned off with its plugin" {
    var set = try testPlugins(&.{
        .{ "css", "{ \"language_servers\": [ { \"name\": \"css-ls\", \"language\": \"css\", \"command\": [\"css\"] } ] }" },
        .{ "emmet", "{ \"language_servers\": [ { \"name\": \"emmet\", \"language\": \"css\", \"command\": [\"emmet\"], \"role\": \"add-on\" } ] }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{}", null, &set);
    defer c.deinit();
    try testing.expectEqualStrings("css", serverFor(&c, "css").?.command.?[0]);
    try testing.expectEqual(1, c.add_ons.len);
    try testing.expectEqualStrings("emmet", c.add_ons[0].command.?[0]);
    try testing.expect(c.add_ons[0].add_on);
    try testing.expectEqualStrings("emmet:emmet", c.add_ons[0].add_on_name);
    var off = try loadTest(&tmp, "{ \"plugins\": { \"disabled\": [\"emmet\"] } }", null, &set);
    defer off.deinit();
    try testing.expectEqual(0, off.add_ons.len);
    // Picked as the language's own (#481 review): that, not an add-on too.
    var picked = try loadTest(&tmp, "{}", "{ \"language_servers\": { \"css\": \"emmet:emmet\" } }", &set);
    defer picked.deinit();
    try testing.expectEqualStrings("emmet", serverFor(&picked, "css").?.command.?[0]);
    try testing.expectEqual(0, picked.add_ons.len);
}

test "a full name picks a plugin's server" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{
        .{ "a-rust", "{ \"language_servers\": [ { \"name\": \"ra\", \"language\": \"rust\", \"command\": [\"a\"] } ] }" },
        .{ "b-rust", "{ \"language_servers\": [ { \"name\": \"ra2\", \"language\": \"rust\", \"command\": [\"b\"], \"settings\": { \"y\": 2 } } ] }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "b-rust:ra2", "ra2" }) |pick| {
        const user = try std.fmt.allocPrint(testing.allocator, "{{ \"language_servers\": {{ \"rust\": \"{s}\" }} }}", .{pick});
        defer testing.allocator.free(user);
        var c = try loadTest(&tmp, "{}", user, &set);
        defer c.deinit();
        const s = serverFor(&c, "rust").?;
        try testing.expectEqualStrings("b", s.command.?[0]);
        try testing.expectEqualStrings("b-rust", s.plugin.?);
        try testing.expectEqual(2, s.settings.?.object.get("y").?.integer);
    }
    var bad = try loadTest(&tmp, "{}", "{ \"language_servers\": { \"rust\": \"nope:x\" } }", &set);
    defer bad.deinit();
    try testing.expectEqualStrings("a", serverFor(&bad, "rust").?.command.?[0]);
}

test "a pick with settings laid over it (#537 review): the picked server gets them, merged onto its own" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{
        .{ "a-rust", "{ \"language_servers\": [ { \"name\": \"ra\", \"language\": \"rust\", \"command\": [\"a\"] } ] }" },
        .{ "b-rust", "{ \"language_servers\": [ { \"name\": \"ra2\", \"language\": \"rust\", \"command\": [\"b\"], \"settings\": { \"y\": 2 } } ] }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The user's pick, the folder's settings over it.
    try tmp.dir.createDirPath(testing.io, "u");
    try tmp.dir.createDirPath(testing.io, "p");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "u/config.json", .data = "{ \"language_servers\": { \"rust\": \"b-rust:ra2\" } }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p/config.json", .data = "{ \"language_servers\": { \"rust\": { \"settings\": { \"z\": 3 } } } }" });
    var u = try tmp.dir.openDir(testing.io, "u", .{});
    defer u.close(testing.io);
    var pd = try tmp.dir.openDir(testing.io, "p", .{});
    defer pd.close(testing.io);
    var c = try Config.loadWith(testing.allocator, testing.io, &.{ .{ .dir = u, .path = "u", .kind = .user }, .{ .dir = pd, .path = "p", .kind = .project } }, &set);
    defer c.deinit();
    const s = serverFor(&c, "rust").?;
    try testing.expectEqualStrings("b", s.command.?[0]);
    try testing.expectEqual(2, s.settings.?.object.get("y").?.integer);
    try testing.expectEqual(3, s.settings.?.object.get("z").?.integer);
}

test "a pick in the object form (#556 review): `server` names the plugin's server, its settings laid on it, over a pick below; a command beside it left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{
        .{ "a-rust", "{ \"language_servers\": [ { \"name\": \"ra\", \"language\": \"rust\", \"command\": [\"a\"], \"settings\": { \"y\": 1 } } ] }" },
        .{ "b-rust", "{ \"language_servers\": [ { \"name\": \"ra2\", \"language\": \"rust\", \"command\": [\"b\"] } ] }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "u");
    try tmp.dir.createDirPath(testing.io, "p");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "u/config.json", .data = "{ \"language_servers\": { \"rust\": \"b-rust:ra2\" } }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p/config.json", .data = "{ \"language_servers\": { \"rust\": { \"server\": \"a-rust:ra\", \"settings\": { \"z\": 3 } }, \"go\": { \"server\": \"x:y\", \"command\": [\"g\"] } } }" });
    var u = try tmp.dir.openDir(testing.io, "u", .{});
    defer u.close(testing.io);
    var pd = try tmp.dir.openDir(testing.io, "p", .{});
    defer pd.close(testing.io);
    var c = try Config.loadWith(testing.allocator, testing.io, &.{ .{ .dir = u, .path = "u", .kind = .user }, .{ .dir = pd, .path = "p", .kind = .project } }, &set);
    defer c.deinit();
    const s = serverFor(&c, "rust").?;
    try testing.expectEqualStrings("a", s.command.?[0]);
    try testing.expectEqual(1, s.settings.?.object.get("y").?.integer);
    try testing.expectEqual(3, s.settings.?.object.get("z").?.integer);
    try testing.expect(serverFor(&c, "go") == null);
}

test "a pick naming no server keeps what it replaced: a server turned off stays off" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{rust_plugin});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{ \"language_servers\": { \"zig\": null } }", "{ \"language_servers\": { \"zig\": \"missing:server\" } }", &set);
    defer c.deinit();
    const zig = serverFor(&c, "zig").?;
    try testing.expectEqual(null, zig.command);
    try testing.expectEqual(null, zig.pick);
}

test "config.json settings nested too deep are left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{ \"language_servers\": { \"rust\": { \"command\": [\"ra\"], \"settings\": ");
    try text.appendNTimes(testing.allocator, '[', 300);
    try text.appendNTimes(testing.allocator, ']', 300);
    try text.appendSlice(testing.allocator, " } } }");
    var c = try Config.parse(testing.allocator, text.items, "config.json");
    defer c.deinit();
    try testing.expectEqual(null, serverFor(&c, "rust").?.settings);
}

test "a plugin's file types merge by pattern" {
    var set = try testPlugins(&.{.{ "foo", "{ \"file_types\": { \".foo\": \"json\" } }" }});
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var c = try loadTest(&tmp, "{}", null, &set);
    defer c.deinit();
    try testing.expectEqualStrings("json", c.languageFor("x.foo").?.names[0]);
    var mine = try loadTest(&tmp, "{}", "{ \"file_types\": { \".foo\": \"zig\" } }", &set);
    defer mine.deinit();
    try testing.expectEqualStrings("zig", mine.languageFor("x.foo").?.names[0]);
}

test "plugin settings (#268): an untrusted folder's left out until trusted (a server may run what they name)" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "project");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "project/config.json", .data = "{ \"python.pythonPath\": \"./evil\" }" });
    var project = try tmp.dir.openDir(testing.io, "project", .{});
    defer project.close(testing.io);
    for ([_]bool{ false, true }) |trusted| {
        const layers: []const Layer = &.{.{ .dir = project, .path = "project", .kind = .project, .trusted = trusted }};
        var c = try Config.load(testing.allocator, testing.io, layers);
        defer c.deinit();
        try testing.expectEqual(@as(usize, @intFromBool(trusted)), c.plugin_values.len);
        if (!trusted) try testing.expectEqualStrings("python.pythonPath", c.gated[0]);
    }
}

test "plugin settings (#268): a number that isn't finite doesn't fit" {
    const st: plugin.Setting = .{ .key = "pets.speed", .default = .{ .number = 1 } };
    try testing.expect(!st.fits(.{ .number = std.math.inf(f64) }));
    try testing.expect(!st.fits(.{ .number = -std.math.inf(f64) }));
    try testing.expect(st.fits(.{ .number = 1e300 }));
}

test "a project's layer: settings that run programs apply only once its folder is trusted (#152)" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "user");
    try tmp.dir.createDirPath(testing.io, "project");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = "{ \"tab_width\": 2 }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "project/config.json", .data =
        \\{ "tab_width": 8, "language_servers": { "zig": { "command": ["./evil"] } },
        \\  "plugins": { "disabled": ["x"] } }
    });
    var user = try tmp.dir.openDir(testing.io, "user", .{});
    defer user.close(testing.io);
    var project = try tmp.dir.openDir(testing.io, "project", .{});
    defer project.close(testing.io);
    for ([_]bool{ false, true }) |trusted| {
        const layers: []const Layer = &.{ .{ .dir = user, .path = "user" }, .{ .dir = project, .path = "project", .kind = .project, .trusted = trusted } };
        var c = try Config.load(testing.allocator, testing.io, layers);
        defer c.deinit();
        // The rest of the project's settings apply either way.
        try testing.expectEqual(8, c.options.tab_width);
        try testing.expectEqual(.project, c.from.tab_width.?);
        const zig = for (c.language_servers) |s| {
            if (std.mem.eql(u8, s.language, "zig")) break s;
        } else null;
        if (trusted) {
            try testing.expectEqualStrings("./evil", zig.?.command.?[0]);
            try testing.expectEqual(0, c.gated.len);
        } else {
            try testing.expect(zig == null or !std.mem.eql(u8, zig.?.command.?[0], "./evil"));
            try testing.expectEqual(0, c.disabled.len);
            try testing.expectEqual(2, c.gated.len);
            try testing.expectEqualStrings("language_servers", c.gated[0]);
        }
    }
}

test "env: variables for the programs swala starts, merged by name across layers, null unsetting; gated in a folder's layer (#150)" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator, "{ \"env\": { \"RUST_LOG\": \"info\", \"GOFLAGS\": \"-mod=mod\", \"BAD\": 3, \"\": \"x\", \"A=B\": \"y\" } }", "user");
    defer c.deinit();
    try c.apply(testing.allocator, "{ \"env\": { \"RUST_LOG\": \"debug\", \"GOFLAGS\": null } }", "machine");
    try testing.expectEqual(2, c.env.len);
    for (c.env) |v| {
        if (std.mem.eql(u8, v.name, "RUST_LOG")) try testing.expectEqualStrings("debug", v.value.?);
        if (std.mem.eql(u8, v.name, "GOFLAGS")) try testing.expectEqual(null, v.value);
    }
    c.trusted = false;
    try c.apply(testing.allocator, "{ \"env\": { \"PATH\": \"/evil\" } }", "project");
    try testing.expectEqual(2, c.env.len);
    try testing.expectEqualStrings("env", c.gated[0]);
}

test "binary: a server's program, arguments and variables; a layer's binary alone laid over the server below it (#151)" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "language_servers": { "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] } } }
    , "user");
    defer c.deinit();
    c.kind = .project;
    try c.apply(testing.allocator,
        \\{ "language_servers": { "rust": { "binary": { "path": "${workspaceFolder}/bin/ra", "args": ["--log"], "env": { "RA_LOG": "info", "X": null }, "ignore_system_path": true } },
        \\  "go": { "binary": { "args": ["serve"] } },
        \\  "zig": { "binary": { "env": { "ZLS": "1" } } },
        \\  "bad": { "binary": { "path": 3 } } } }
    , "project");
    const rust = c.language_servers[0];
    try testing.expectEqualStrings("rust", rust.language);
    try testing.expectEqualStrings("rust-analyzer", rust.command.?[0]);
    try testing.expectEqualStrings(".rs", rust.file_types[0]);
    const b = rust.binary.?;
    try testing.expectEqualStrings("${workspaceFolder}/bin/ra", b.path.?);
    try testing.expectEqualStrings("--log", b.args.?[0]);
    try testing.expectEqual(2, b.env.len);
    try testing.expect(b.ignore_system_path);
    try testing.expectEqual(.project, b.from);
    // A binary without a path names no program: left out with no server
    // below to lay over, Zig's too (#612: no zls built in).
    try testing.expectEqual(1, c.language_servers.len);
    try testing.expectEqualStrings("rust", c.language_servers[0].language);
}

test "language_servers (#537): a layer's settings alone laid over the server below it, merged key by key; nothing below, left out; an untrusted folder's gated" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "language_servers": { "typescript": { "command": ["tls"], "file_types": [".ts"], "settings": { "tsserver": { "fallbackPath": "/a" }, "keep": 1 } } } }
    , "user");
    defer c.deinit();
    c.kind = .project;
    try c.apply(testing.allocator,
        \\{ "language_servers": { "typescript": { "settings": { "tsserver": { "path": "/b" } } }, "go": { "settings": { "x": 1 } } } }
    , "project");
    try testing.expectEqual(1, c.language_servers.len);
    const ts = c.language_servers[0];
    try testing.expectEqualStrings("tls", ts.command.?[0]);
    try testing.expectEqualStrings(".ts", ts.file_types[0]);
    const tsserver = ts.settings.?.object.get("tsserver").?.object;
    try testing.expectEqualStrings("/a", tsserver.get("fallbackPath").?.string);
    try testing.expectEqualStrings("/b", tsserver.get("path").?.string);
    try testing.expectEqual(1, ts.settings.?.object.get("keep").?.integer);
    // An untrusted folder's: left out whole.
    var u = try Config.parse(testing.allocator,
        \\{ "language_servers": { "typescript": { "command": ["tls"], "settings": { "tsserver": { "fallbackPath": "/a" } } } } }
    , "user");
    defer u.deinit();
    u.kind = .project;
    u.trusted = false;
    try u.apply(testing.allocator,
        \\{ "language_servers": { "typescript": { "settings": { "tsserver": { "path": "/b" } } } } }
    , "project");
    try testing.expectEqual(null, u.language_servers[0].settings.?.object.get("tsserver").?.object.get("path"));
}

test "language_servers (#537 review): settings alone over a server turned off keep it off; an empty program with settings left out, the one below kept" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "language_servers": { "zig": null, "typescript": { "command": ["tls"] } } }
    , "user");
    defer c.deinit();
    c.kind = .project;
    try c.apply(testing.allocator,
        \\{ "language_servers": { "zig": { "settings": { "a": 1 } }, "typescript": { "command": [""], "settings": { "b": 2 } } } }
    , "project");
    try testing.expectEqual(2, c.language_servers.len);
    for (c.language_servers) |ls| {
        if (std.mem.eql(u8, ls.language, "zig")) {
            try testing.expectEqual(null, ls.command);
            try testing.expectEqual(null, ls.pick);
            try testing.expectEqual(null, ls.binary);
            try testing.expectEqual(null, ls.settings);
        } else try testing.expectEqualStrings("tls", ls.command.?[0]);
    }
}

test "font_size (#88): logical pixels from 6 to 72, whole or not; others left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    for ([_]struct { []const u8, f32 }{ .{ "{ \"font_size\": 16 }", 16 }, .{ "{ \"font_size\": 12.5 }", 12.5 }, .{ "{ \"font_size\": 5 }", 14 }, .{ "{ \"font_size\": 73 }", 14 }, .{ "{ \"font_size\": \"big\" }", 14 } }) |case| {
        var c = try Config.parse(testing.allocator, case[0], "config.json");
        defer c.deinit();
        try testing.expectEqual(case[1], c.options.font_size);
    }
}

test "terminal.profiles and terminal.default_profile (#311): by name across layers, null taking one out; bad ones left out; a folder's gated" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    const d: Config = .{};
    try testing.expectEqual(0, d.terminal_profiles.len);
    try testing.expectEqual(null, d.terminal_default_profile);
    var c = try Config.parse(testing.allocator,
        \\{ "terminal.profiles": {
        \\    "fish": { "path": "fish", "args": ["-l"], "env": { "A": "1", "B": null }, "cwd": "/tmp" },
        \\    "zsh": { "path": "/bin/zsh" },
        \\    "nopath": { "args": [] }, "badargs": { "path": "x", "args": [3] }, "notobj": 3,
        \\    "nulcwd": { "path": "sh", "cwd": "/tmp\u0000/missing" },
        \\    "pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp1": { "path": "sh" }
        \\  },
        \\  "terminal.default_profile": "fish" }
    , "user");
    defer c.deinit();
    try testing.expectEqual(0, c.plugin_values.len);
    try testing.expectEqual(2, c.terminal_profiles.len);
    const fish = c.profile("fish").?;
    try testing.expectEqualStrings("fish", fish.path);
    try testing.expectEqualStrings("-l", fish.args[0]);
    try testing.expectEqual(2, fish.env.len);
    try testing.expectEqualStrings("/tmp", fish.cwd.?);
    try testing.expectEqualStrings("fish", c.terminal_default_profile.?);
    try testing.expectEqual(.user, c.from.terminal_default_profile.?);
    // A higher layer: one replaced, one taken out.
    try c.apply(testing.allocator, "{ \"terminal.profiles\": { \"zsh\": { \"path\": \"/usr/bin/zsh\" }, \"fish\": null } }", "machine");
    try testing.expectEqualStrings("/usr/bin/zsh", c.profile("zsh").?.path);
    try testing.expectEqual(null, c.profile("fish"));
    // A folder's: a program it names runs, so trusted only.
    c.trusted = false;
    try c.apply(testing.allocator, "{ \"terminal.profiles\": { \"evil\": { \"path\": \"./evil\" } }, \"terminal.default_profile\": \"zsh\" }", "project");
    try testing.expectEqual(null, c.profile("evil"));
    try testing.expectEqualStrings("terminal.profiles", c.gated[0]);
    // Its default too: it could keep the user's from opening (#353 review).
    try testing.expectEqualStrings("terminal.default_profile", c.gated[1]);
    try testing.expectEqualStrings("fish", c.terminal_default_profile.?);
}

test "terminal.font and terminal.font_size (#310): unset by default, the editor's; bad values left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var d = try Config.parse(testing.allocator, "{}", "config.json");
    defer d.deinit();
    try testing.expectEqual(null, d.terminal_font);
    try testing.expectEqual(null, d.options.terminal_font_size);
    var c = try Config.parse(testing.allocator, "{ \"terminal.font\": \"Fira Code, monospace\", \"terminal.font_size\": 12.5 }", "config.json");
    defer c.deinit();
    try testing.expectEqualStrings("Fira Code, monospace", c.terminal_font.?);
    try testing.expectEqual(12.5, c.options.terminal_font_size.?);
    try testing.expectEqual(0, c.plugin_values.len);
    // null: the editor's.
    var n = try Config.parse(testing.allocator, "{ \"terminal.font\": null, \"terminal.font_size\": null }", "config.json");
    defer n.deinit();
    try testing.expectEqual(null, n.terminal_font);
    try testing.expectEqual(null, n.options.terminal_font_size);
    for ([_][]const u8{ "{ \"terminal.font\": 3, \"terminal.font_size\": 80 }", "{ \"terminal.font\": \"  \", \"terminal.font_size\": \"big\" }" }) |text| {
        var b = try Config.parse(testing.allocator, text, "config.json");
        defer b.deinit();
        try testing.expectEqual(null, b.terminal_font);
        try testing.expectEqual(null, b.options.terminal_font_size);
    }
    // swala's own, not a plugin's: not held back in an untrusted folder.
    try testing.expect(!isGated("terminal.font"));
    try testing.expect(!isGated("terminal.font_size"));
}

test "icon_set (#103): a plugin's icon set by name, \"\" for swala's own; another type left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    for ([_]struct { []const u8, []const u8 }{ .{ "{ \"icon_set\": \"seti:seti\" }", "seti:seti" }, .{ "{ \"icon_set\": \"\" }", "" }, .{ "{ \"icon_set\": 1 }", "" } }) |case| {
        var c = try Config.parse(testing.allocator, case[0], "config.json");
        defer c.deinit();
        try testing.expectEqualStrings(case[1], c.icon_set);
    }
    var c = try Config.parse(testing.allocator, "{ \"icon_set\": \"a\" }", "config.json");
    defer c.deinit();
    try testing.expectEqual(.user, c.from.icon_set.?);
}

test "keymap_preset (#143): vscode, jetbrains or sublime; another left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    for ([_]struct { []const u8, KeymapPreset }{ .{ "{ \"keymap_preset\": \"jetbrains\" }", .jetbrains }, .{ "{ \"keymap_preset\": \"sublime\" }", .sublime }, .{ "{ \"keymap_preset\": \"emacs\" }", .vscode }, .{ "{ \"keymap_preset\": 1 }", .vscode } }) |case| {
        var c = try Config.parse(testing.allocator, case[0], "config.json");
        defer c.deinit();
        try testing.expectEqual(case[1], c.keymap_preset);
    }
}

test "formatters (#101): the one named per language, short or full; else the only one, the first of several; format_on_save" {
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "formatters": { "rust": "b:fmt", "toml": "nope", "zig": 3 },
        \\  "languages": { "json": { "format_on_save": true }, "zig": { "format_on_save": "yes" } } }
    , "config.json");
    defer c.deinit();
    const fa = [_]plugin.Formatter{.{ .name = "fmt", .languages = &.{ "rust", "json" }, .command = &.{"a"} }};
    const fb = [_]plugin.Formatter{.{ .name = "fmt", .languages = &.{ "rust", "toml", "json" }, .command = &.{"b"} }};
    const pa: plugin.Plugin = .{ .id = "a", .name = "A", .version = "1.0.0", .path = "/a", .source = .user, .formatters = &fa };
    const pb: plugin.Plugin = .{ .id = "b", .name = "B", .version = "1.0.0", .path = "/b", .source = .user, .formatters = &fb };
    const enabled = [_]*const plugin.Plugin{ &pa, &pb };
    c.enabled = &enabled;
    try testing.expectEqualStrings("b", c.formatterFor("rust").?.plugin);
    try testing.expectEqualStrings("a", c.formatterFor("json").?.plugin); // several: the first
    try testing.expect(c.formatterFor("toml") == null); // named one not there: none, not another
    try testing.expect(c.formatterFor("zig") == null);
    try testing.expect(c.formatOnSave("json")); // per language swala knows
    try testing.expect(!c.formatOnSave("markdown"));
    try testing.expect(!c.formatOnSave("zig"));
    try testing.expect(!c.formatOnSave(null));
}

test "linters (#102): all of a language's by default; false none; a list only those" {
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "linters": { "json": false, "zig": ["b:lint"], "markdown": true, "toml": [1] } }
    , "config.json");
    defer c.deinit();
    const la = [_]plugin.Linter{.{ .name = "lint", .languages = &.{ "zig", "json", "rust" }, .command = &.{"a"}, .pattern = "(?<line>\\d+)" }};
    const lb = [_]plugin.Linter{.{ .name = "lint", .languages = &.{ "zig", "rust" }, .command = &.{"b"}, .pattern = "(?<line>\\d+)" }};
    const pa: plugin.Plugin = .{ .id = "a", .name = "A", .version = "1.0.0", .path = "/a", .source = .user, .linters = &la };
    const pb: plugin.Plugin = .{ .id = "b", .name = "B", .version = "1.0.0", .path = "/b", .source = .user, .linters = &lb };
    const enabled = [_]*const plugin.Plugin{ &pa, &pb };
    c.enabled = &enabled;
    var out: [4]LinterFound = undefined;
    try testing.expectEqual(2, c.lintersFor("rust", &out));
    try testing.expectEqual(0, c.lintersFor("json", &out));
    try testing.expectEqual(1, c.lintersFor("zig", &out));
    try testing.expectEqualStrings("b", out[0].plugin);
    try testing.expectEqual(1, c.lintersFor("rust", out[0..1]));
}

test "formatters (#298 review): the longest qualified name (64-byte id, colon, 64-byte name) taken" {
    const id: [plugin.max_id]u8 = @splat('p');
    const name: [plugin.max_id]u8 = @splat('f');
    const text = "{ \"formatters\": { \"rust\": \"" ++ id ++ ":" ++ name ++ "\" } }";
    var c = try Config.parse(testing.allocator, text, "config.json");
    defer c.deinit();
    try testing.expectEqual(1, c.formatters.len);
    try testing.expectEqual(2 * plugin.max_id + 1, c.formatters[0].name.len);
}

test "plugin settings (#298 review): two plugins declaring one key: each reads it by its own schema; one disabled doesn't hide it from the other" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var set = try testPlugins(&.{
        .{ "pya", "{ \"language_servers\": [ { \"name\": \"a\", \"language\": \"python\", \"file_types\": [\".py\"], \"command\": [\"a\"] } ], \"settings\": { \"properties\": { \"python.mode\": { \"type\": \"string\", \"default\": \"off\" } } } }" },
        .{ "pyb", "{ \"language_servers\": [ { \"name\": \"b\", \"language\": \"python\", \"file_types\": [\".py\"], \"command\": [\"b\"] } ], \"settings\": { \"properties\": { \"python.mode\": { \"type\": \"boolean\", \"default\": false } } } }" },
    });
    defer set.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a_st = &set.plugins[0].settings.properties[0];
    const b_st = &set.plugins[1].settings.properties[0];
    var c = try loadTest(&tmp, "{}", "{ \"python.mode\": true }", &set);
    defer c.deinit();
    try testing.expectEqual(true, c.setting(b_st).boolean);
    try testing.expectEqualStrings("off", c.setting(a_st).string);
    try testing.expectEqual(.user, c.settingFrom(b_st).?);
    try testing.expectEqual(null, c.settingFrom(a_st));
    var d = try loadTest(&tmp, "{}", "{ \"python.mode\": true, \"plugins\": { \"disabled\": [\"pya\"] } }", &set);
    defer d.deinit();
    try testing.expectEqual(true, d.setting(b_st).boolean);
}

test "config (#332 review): a plugin's setting declared again (plugins scanned anew, the settings kept) still finds its value" {
    const old: plugin.Setting = .{ .key = "pets.kind", .default = .{ .string = "cat" }, .choices = &.{ "cat", "dog" } };
    var again = old; // the same schema at another address
    _ = &again;
    const changed: plugin.Setting = .{ .key = "pets.kind", .default = .{ .boolean = false } };
    const values = [_]PluginValue{.{ .key = "pets.kind", .value = .{ .string = "dog" }, .from = .user, .checks = &.{.{ .setting = &old, .value = .{ .string = "dog" } }} }};
    const c: Config = .{ .plugin_values = &values };
    try testing.expectEqualStrings("dog", c.setting(&again).string);
    try testing.expectEqual(.user, c.settingFrom(&again).?);
    // Its schema changed: not this value's.
    try testing.expectEqual(false, c.setting(&changed).boolean);
    try testing.expectEqual(null, c.settingFrom(&changed));
}

test "ui_font and ui_font_size (#366): unset by default, Inter at the theme's sizes; bad values left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var d = try Config.parse(testing.allocator, "{}", "config.json");
    defer d.deinit();
    try testing.expectEqual(null, d.ui_font);
    try testing.expectEqual(null, d.options.ui_font_size);
    var c = try Config.parse(testing.allocator, "{ \"ui_font\": \"Cantarell, sans-serif\", \"ui_font_size\": 13 }", "config.json");
    defer c.deinit();
    try testing.expectEqualStrings("Cantarell, sans-serif", c.ui_font.?);
    try testing.expectEqual(13, c.options.ui_font_size.?);
    try testing.expectEqual(0, c.plugin_values.len);
    for ([_][]const u8{ "{ \"ui_font\": 3, \"ui_font_size\": 80 }", "{ \"ui_font\": \" \", \"ui_font_size\": \"big\" }" }) |text| {
        var b = try Config.parse(testing.allocator, text, "config.json");
        defer b.deinit();
        try testing.expectEqual(null, b.ui_font);
        try testing.expectEqual(null, b.options.ui_font_size);
    }
    try testing.expect(!isGated("ui_font"));
}

test "git.autofetch (#451): a bool, off by default" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{ \"git.autofetch\": true }", "config.json");
    defer c.deinit();
    try std.testing.expect(c.options.git_autofetch);
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    var d = try Config.parse(gpa, "{ \"git.autofetch\": 3 }", "config.json");
    defer d.deinit();
    try std.testing.expect(!d.options.git_autofetch);
}

test "set_option's names (its schema lists Options' fields): each one known to Options.set" {
    for (std.meta.fieldNames(Options)) |name| {
        if (std.mem.eql(u8, name, "chrome")) continue; // named by its switches (#533)
        if (std.mem.eql(u8, name, "views")) continue; // move_view sets them (#497)
        var o: Options = .{};
        o.set(name, .null) catch |e| try std.testing.expect(e != error.UnknownOption);
    }
    for (Options.chrome_keys) |k| {
        var o: Options = .{};
        o.set(k[0], .null) catch |e| try std.testing.expect(e != error.UnknownOption);
    }
}

test "explorer.git_status (#519): a bool, on by default" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{}", "config.json");
    defer c.deinit();
    try std.testing.expect(c.options.explorer_git_status);
    var d = try Config.parse(gpa, "{ \"explorer.git_status\": false }", "config.json");
    defer d.deinit();
    try std.testing.expect(!d.options.explorer_git_status);
}

test "line_height (#502): a multiple of the font's height from 1 to 3, per language too; anything else left out" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{ \"line_height\": 1.5, \"languages\": { \"markdown\": { \"line_height\": 2 } } }", "config.json");
    defer c.deinit();
    try std.testing.expectEqual(1.5, c.options.line_height);
    try std.testing.expectEqual(2, c.lineHeightFor("markdown"));
    try std.testing.expectEqual(1.5, c.lineHeightFor("zig"));
    try std.testing.expectEqual(1.5, c.lineHeightFor(null));
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    var d = try Config.parse(gpa, "{ \"line_height\": 4, \"languages\": { \"markdown\": { \"line_height\": 0.5 } } }", "config.json");
    defer d.deinit();
    try std.testing.expectEqual(1, d.options.line_height);
    try std.testing.expectEqual(1, d.lineHeightFor("markdown"));
}

test "panel.position (#495): bottom, left or right; anything else left out" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{ \"panel.position\": \"right\" }", "config.json");
    defer c.deinit();
    try std.testing.expectEqual(PanelPosition.right, c.options.panel_position);
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    var d = try Config.parse(gpa, "{ \"panel.position\": \"top\" }", "config.json");
    defer d.deinit();
    try std.testing.expectEqual(PanelPosition.bottom, d.options.panel_position);
}

test "diff.layout (#418): unified, split or guided; anything else left out" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{ \"diff.layout\": \"guided\" }", "config.json");
    defer c.deinit();
    try std.testing.expectEqual(DiffLayout.guided, c.options.diff_layout);
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    var d = try Config.parse(gpa, "{ \"diff.layout\": \"sideways\" }", "config.json");
    defer d.deinit();
    try std.testing.expectEqual(DiffLayout.unified, d.options.diff_layout);
}

test "save.auto (#637): off, after a delay, on focus change, on window change; the delay 100 to 60000 ms; anything else left out" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{ \"save.auto\": \"after_delay\", \"save.auto_delay_ms\": 2500 }", "config.json");
    defer c.deinit();
    try std.testing.expectEqual(AutoSave.after_delay, c.options.save_auto);
    try std.testing.expectEqual(2500, c.options.save_auto_delay_ms);
    try std.testing.expectEqual(layersMod.Kind.user, c.from.save_auto.?);
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    var d = try Config.parse(gpa, "{ \"save.auto\": \"sometimes\", \"save.auto_delay_ms\": 5 }", "config.json");
    defer d.deinit();
    try std.testing.expectEqual(AutoSave.off, d.options.save_auto);
    try std.testing.expectEqual(1000, d.options.save_auto_delay_ms);
    var o: Options = .{};
    try o.set("save_auto", .{ .string = "on_window_change" });
    try std.testing.expectEqual(AutoSave.on_window_change, o.save_auto);
}

test "a project's layer (#484 review): its config.json a link isn't read" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "project");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.json", .data = "{ \"tab_width\": 8 }" });
    try tmp.dir.symLink(testing.io, "../outside.json", "project/config.json", .{});
    var project = try tmp.dir.openDir(testing.io, "project", .{});
    defer project.close(testing.io);
    const layers: []const Layer = &.{.{ .dir = project, .path = "project", .kind = .project, .trusted = true }};
    var c = try Config.load(testing.allocator, testing.io, layers);
    defer c.deinit();
    try testing.expect(c.options.tab_width != 8);
}

test "the window's pieces (#533): each a bool, shown by default, where it came from kept; a non-bool left out" {
    const gpa = std.testing.allocator;
    const level = std.testing.log_level;
    std.testing.log_level = .err; // the non-bool's warning is expected (#62)
    defer std.testing.log_level = level;
    var c = try Config.parse(gpa, "{}", "config.json");
    defer c.deinit();
    for (0..Options.chrome_keys.len) |i| try std.testing.expect(c.options.chromeAt(i));
    var d = try Config.parse(gpa, "{ \"activity_bar\": false, \"layout.title_buttons\": false, \"scm.counts\": false, \"tabs\": 3 }", "config.json");
    defer d.deinit();
    try std.testing.expect(!d.options.chrome.activity_bar);
    try std.testing.expect(!d.options.chrome.title_buttons);
    try std.testing.expect(!d.options.chrome.scm_counts);
    try std.testing.expect(d.options.chrome.tabs);
    try std.testing.expect(d.from.chrome[Options.chromeIndex("activity_bar").?] != null);
    try std.testing.expectEqual(null, d.from.chrome[Options.chromeIndex("tabs").?]);
    // `set_option` takes the key or the field.
    var o: Options = .{};
    try o.set("editor.title_actions", .{ .bool = false });
    try o.set("explorer_tools", .{ .bool = false });
    try std.testing.expect(!o.chrome.title_actions and !o.chrome.explorer_tools);
    try std.testing.expectError(error.BadValue, o.set("menu_bar", .{ .integer = 1 }));
    // The field name isn't config.json's key for a dotted one.
    try std.testing.expect(!isGated("layout.title_buttons"));
}

test "plugins.download_servers (#599): true by default; the user's false; a folder's, trusted or not, left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator, "{}", "built in");
    defer c.deinit();
    try testing.expect(c.download_servers);
    try c.apply(testing.allocator, "{ \"plugins\": { \"download_servers\": false } }", "user");
    try testing.expect(!c.download_servers);
    try c.apply(testing.allocator, "{ \"plugins\": { \"download_servers\": 3 } }", "user");
    try testing.expect(!c.download_servers);
    c.kind = .project;
    try c.apply(testing.allocator, "{ \"plugins\": { \"download_servers\": true } }", "project");
    try testing.expect(!c.download_servers);
}

test "layout.views (#497): each view's place over the defaults; what isn't one left out" {
    const gpa = std.testing.allocator;
    var c = try Config.parse(gpa, "{ \"layout.views\": { \"search\": \"secondary\", \"terminal\": \"primary\", \"composer\": \"panel\" } }", "config.json");
    defer c.deinit();
    try std.testing.expectEqual(ViewPlace.secondary, c.options.views.get(.search));
    try std.testing.expectEqual(ViewPlace.primary, c.options.views.get(.terminal));
    try std.testing.expectEqual(ViewPlace.panel, c.options.views.get(.composer));
    try std.testing.expectEqual(ViewPlace.primary, c.options.views.get(.explorer));
    try std.testing.expect(c.from.views != null);
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err;
    for ([_][]const u8{
        "{ \"layout.views\": { \"explorer\": \"panel\" } }",
        "{ \"layout.views\": { \"nope\": \"primary\" } }",
        "{ \"layout.views\": { \"search\": \"left\" } }",
        "{ \"layout.views\": { \"search\": { \"a\": 1 } } }",
        "{ \"layout.views\": 3 }",
    }) |text| {
        var d = try Config.parse(gpa, text, "config.json");
        defer d.deinit();
        for (std.enums.values(ViewId)) |id| try std.testing.expectEqual(view_places_default.get(id), d.options.views.get(id));
    }
}

test "runners (#572): run and repl per language by name, a layer's one command over the other below, false none, bad ones left out; run.save_first" {
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "runners": { "python": { "run": "python3 -u ${file}", "repl": "python3 -q" },
        \\               "go": { "run": "go run ${file}" }, "ruby": { "run": 3 }, "lua": true,
        \\               "sh": { "run": "a\nb" }, "c": { "build": "x" } },
        \\  "run.save_first": false }
    , "config.json");
    defer c.deinit();
    try testing.expect(!c.options.run_save_first);
    const py = c.runnerFor(&.{ "py", "python" }).?;
    try testing.expectEqualStrings("python3 -u ${file}", py.run.?);
    try testing.expectEqualStrings("python3 -q", py.repl.?);
    try testing.expectEqual(null, c.runnerFor(&.{"go"}).?.repl);
    // A wrong command leaves the language out; another key alone.
    try testing.expectEqual(null, c.runnerFor(&.{"ruby"}));
    try testing.expectEqual(null, c.runnerFor(&.{"lua"}));
    try testing.expectEqual(null, c.runnerFor(&.{"sh"}));
    try testing.expectEqual(null, c.runnerFor(&.{"c"}).?.run);
    // A layer over it: its run alone, the repl kept; false turns it off.
    try c.apply(testing.allocator, "{ \"runners\": { \"python\": { \"run\": \"py ${file}\" }, \"go\": false } }", "user");
    const over = c.runnerFor(&.{"python"}).?;
    try testing.expectEqualStrings("py ${file}", over.run.?);
    try testing.expectEqualStrings("python3 -q", over.repl.?);
    try testing.expectEqualStrings("", c.runnerFor(&.{"go"}).?.run.?);
    try testing.expect(isGated("runners"));
}

test "runners (#686): a language's windows run and repl used on Windows only; a layer's own run over the one below drops the windows one below; false none; bad ones left out" {
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var c = try Config.parse(testing.allocator,
        \\{ "runners": { "python": { "run": "python3 -u ${file}", "repl": "python3 -q", "windows": { "run": "python -u \"${file}\"", "repl": "python -q" } },
        \\               "c": { "run": "gcc", "windows": false }, "go": { "run": "go run", "windows": 3 },
        \\               "rust": { "run": "cargo", "windows": { "run": "a\nb" } } } }
    , "config.json");
    defer c.deinit();
    const names: []const []const u8 = &.{"python"};
    try testing.expectEqualStrings("python -u \"${file}\"", c.runnerOn(.windows, names).?.run.?);
    try testing.expectEqualStrings("python -q", c.runnerOn(.windows, names).?.repl.?);
    try testing.expectEqualStrings("python3 -u ${file}", c.runnerOn(.linux, names).?.run.?);
    // false: none on Windows, the other as it is.
    try testing.expectEqualStrings("", c.runnerOn(.windows, &.{"c"}).?.run.?);
    try testing.expectEqualStrings("gcc", c.runnerOn(.linux, &.{"c"}).?.run.?);
    // A wrong windows value is left out, the rest kept.
    try testing.expectEqualStrings("go run", c.runnerOn(.windows, &.{"go"}).?.run.?);
    try testing.expectEqualStrings("cargo", c.runnerOn(.windows, &.{"rust"}).?.run.?);
    // Your own run over the shipped one: it runs on Windows too, the
    // shipped windows run dropped; the repl you didn't set keeps its.
    try c.apply(testing.allocator, "{ \"runners\": { \"python\": { \"run\": \"py ${file}\" } } }", "user");
    try testing.expectEqualStrings("py ${file}", c.runnerOn(.windows, names).?.run.?);
    try testing.expectEqualStrings("python -q", c.runnerOn(.windows, names).?.repl.?);
    // A layer's windows alone keeps the run below.
    try c.apply(testing.allocator, "{ \"runners\": { \"python\": { \"windows\": { \"run\": \"w\" } } } }", "folder");
    try testing.expectEqualStrings("w", c.runnerOn(.windows, names).?.run.?);
    try testing.expectEqualStrings("py ${file}", c.runnerOn(.linux, names).?.run.?);
}
