// SPDX-License-Identifier: MIT

//! Plugins (#96, E40 #85): a folder each, `plugin.json` saying what it
//! contributes: file types, language servers, formatters (#101), grammars,
//! themes, icon sets and code (`wasm`, #234: a WebAssembly module run by
//! `code_plugin.zig`); linters come with their story and are passed over
//! quietly until then.
//!
//! ```json
//! {
//!   "schema": 1,
//!   "id": "rust",                        // the folder's name
//!   "name": "Rust",
//!   "version": "1.2.0",
//!   "swala": ">=0.3.0",                  // the versions it works with
//!   "contributes": {
//!     "file_types": { ".rs": "rust" },
//!     "language_servers": [
//!       { "name": "rust-analyzer", "language": "rust", "file_types": [".rs"],
//!         "command": ["rust-analyzer"], "settings": { "checkOnSave": true } }
//!     ]
//!   }
//! }
//! ```
//!
//! Everything in it is untrusted: bounded, checked, and what's wrong left
//! out with a warning naming the plugin. A command is a program on PATH or
//! `bin/<name>` inside the plugin's folder, never anywhere else.
//! Plugins are found in `$XDG_DATA_HOME/swala/plugins/` (the user's) and
//! `swala/plugins/` in each of `$XDG_DATA_DIRS` (a distribution's).

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const Io = std.Io;
const jsonc = @import("jsonc.zig");
const config = @import("config.zig");
const layers = @import("layers.zig");
const languages = @import("syntax/languages.zig");
const plugin_icon = @import("plugin_icon.zig");
const lexer = @import("syntax/lexer.zig");
const highlight = @import("syntax/highlight.zig");
const ColorTheme = @import("theme.zig").Theme;
const code_plugin = @import("code_plugin.zig");
const plugin_archive = @import("plugin_archive.zig");

const log = std.log.scoped(.swala);

/// Warnings given while reading plugins: what `check` counts as
/// problems. Plugins are read on one thread at a time.
// ponytail: a global count; a problems list passed down if `check`
// ever needs them as data, not log lines.
pub var problems: usize = 0;

fn warn(comptime format: []const u8, args: anytype) void {
    problems += 1;
    if (@import("builtin").is_test) last_warning = std.fmt.bufPrint(&last_buf, format, args) catch "";
    log.warn(format, args);
}

/// Tests: the last warning's text.
var last_buf: [512]u8 = undefined;
var last_warning: []const u8 = "";

/// Where a plugin was found.
pub const Source = enum { distribution, user };

/// A language server a plugin contributes.
pub const Server = struct {
    /// Its name in the plugin; its full name is `<plugin>:<name>`.
    name: []const u8,
    /// The LSP language id it serves.
    language: []const u8,
    /// The files it takes (`.rs`, `Cargo.toml`); none: its language's.
    file_types: []const []const u8 = &.{},
    /// The program and its arguments (`bin/` made absolute).
    command: []const []const u8,
    /// Sent as `initializationOptions`.
    settings: ?std.json.Value = null,
    /// How to install its program, said when it isn't there (#212).
    install_hint: []const u8 = "",
    /// Its program for this system, downloaded when it isn't on `PATH`
    /// or in `bin/` (#99); `command[0]` is then `bin/<name>`.
    download: ?Download = null,
    /// What runs its own copy (#259: `"node"`).
    runtime: ?@import("lsp/runtime.zig").Kind = null,
    /// `"role": "add-on"` (#403): it runs beside the file's own server
    /// (Emmet's beside CSS's), its diagnostics and completions taken;
    /// hover, definitions, renames, formatting and actions never go to it.
    add_on: bool = false,
    /// `"json_schemas": true` (#505): VS Code's JSON server, which swala
    /// tells to fetch no schema itself and answers its requests for them.
    json_schemas: bool = false,
    /// `"untrusted_settings"` (#547): laid over `settings` while the
    /// folder isn't trusted, so the server runs none of the folder's code
    /// (typescript's own tsserver, not the project's).
    untrusted_settings: ?std.json.Value = null,
};

pub const Download = @import("lsp/download.zig").Download;
const minisign = @import("lsp/minisign.zig");

/// A formatter a plugin contributes (#101): a program given a file's text
/// on stdin that writes it formatted on stdout (`format.zig` runs it).
pub const Formatter = struct {
    /// Its name in the plugin; its full name is `<plugin>:<name>`.
    name: []const u8,
    /// The LSP language ids it formats.
    languages: []const []const u8,
    /// The program and its arguments: on `PATH`, or `bin/<name>` made
    /// absolute.
    command: []const []const u8,
};

/// A linter a plugin contributes (#102): a program run on a file when it
/// opens or is saved, each line of its output `pattern` matches a
/// problem (`view/linting.zig` runs it).
pub const Linter = struct {
    name: []const u8,
    languages: []const []const u8,
    /// The program and its arguments, `{file}` in them the file's path
    /// (then nothing on stdin; else the text on stdin).
    command: []const []const u8,
    on_open: bool = true,
    on_save: bool = true,
    /// swala's regex with named groups: `line` (needed), `column`,
    /// `end_line`, `end_column` (1-based; columns in code points),
    /// `severity`, `message`, `code`. Checked when read.
    pattern: []const u8,

    /// Whether `{file}` is in its arguments.
    pub fn takesPath(l: *const Linter) bool {
        for (l.command[1..]) |a| if (std.mem.indexOf(u8, a, "{file}") != null) return true;
        return false;
    }
};

/// A debug adapter a plugin contributes (#325): a program speaking the
/// Debug Adapter Protocol on stdin and stdout, for launch configurations
/// of its `type` (`debug/launch.zig`).
pub const Debugger = struct {
    /// The configurations' `type` it serves ("lldb-dap", "debugpy").
    type: []const u8,
    /// Its name in words ("LLDB"); the type when none.
    title: []const u8 = "",
    /// The LSP language ids it debugs: its default configurations are
    /// offered for their files.
    languages: []const []const u8,
    /// The program and its arguments: on `PATH`, or `bin/<name>` made
    /// absolute.
    command: []const []const u8,
    /// How to install its program, said when it isn't there.
    install_hint: []const u8 = "",
    /// What runs its own copy (`"node"`).
    runtime: ?@import("lsp/runtime.zig").Kind = null,
    /// Its default configurations, each an object with a one-line `name`
    /// and `request` launch or attach (its `type` is the debugger's).
    // ponytail: no `download` or `catalog` yet: an adapter not installed
    // says its install_hint; offered for download once the download bar
    // takes adapters as well as servers.
    configurations: []const std.json.Value = &.{},
};

/// An agent a plugin contributes for composers (#513, #508): a program
/// speaking the Agent Client Protocol on stdin and stdout
/// (`acp/Client.zig`).
pub const Composer = struct {
    /// Its name in the plugin (`validId`).
    name: []const u8,
    /// Its name in words ("Claude"); the name when none.
    title: []const u8 = "",
    /// The program and its arguments: on `PATH`, or `bin/<name>` made
    /// absolute.
    command: []const []const u8,
    /// How to install its program, said when it isn't there.
    install_hint: []const u8 = "",
    /// What runs its own copy (`"node"`).
    runtime: ?@import("lsp/runtime.zig").Kind = null,
    /// Offered first; only a distribution's plugin may say so (one the
    /// user installed can't put itself first).
    default: bool = false,
};

/// A runner a plugin contributes (#571): how to run a file's entry point
/// that a grammar's runnables query tagged `tag` (`zig-main`, `go-main`).
pub const Runner = struct {
    /// The runnables query's tag (`validId`).
    tag: []const u8,
    /// Its name in words ("Go"); the tag when none.
    title: []const u8 = "",
    languages: []const []const u8,
    /// The program and its arguments (on `PATH`, or `bin/<name>` made
    /// absolute): `${file}`, `${fileDirname}`, `${symbol}`, launch.json's
    /// variables, and an argument that is `${args}` alone the run's
    /// arguments, one each.
    command: []const []const u8,
    /// A launch configuration template for Debug (an object with a
    /// debugger's `type`); none: Run alone.
    debug: ?std.json.Value = null,
    /// A test runner's (#573) command for every test in the file (Run
    /// All), checked as `command` is; none: no Run All.
    all: ?[]const []const u8 = null,
    /// A pattern over each line of a test run's output with `test` and
    /// `status` groups (`PASS`, `ok`, `FAIL`…): each test's own result.
    result_pattern: ?[]const u8 = null,
};

/// Runners one plugin contributes, at most.
pub const max_runners = 16;

/// Composers one plugin contributes, at most.
pub const max_composers = 8;

/// Debuggers one plugin contributes, at most, and default
/// configurations one debugger has.
pub const max_debuggers = 16;
pub const max_default_configurations = 8;

/// Linters one plugin contributes, at most.
pub const max_linters = 16;

/// Formatters one plugin contributes, at most.
pub const max_formatters = 16;

/// A plugin as its manifest says.
pub const Plugin = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    /// Its folder, absolute.
    path: []const u8,
    source: Source,
    /// Who made it, as written ("Ada Lovelace <ada@example.org>").
    authors: []const []const u8 = &.{},
    /// Who publishes it, and what it is in a line (#100); "" when the
    /// manifest gives none or one that isn't a line of text.
    publisher: []const u8 = "",
    description: []const u8 = "",
    /// Words to find it by (`rust`, `language-server`): `validId`'s form.
    tags: []const []const u8 = &.{},
    /// Its file types for languages swala knows (others it leaves out).
    file_types: []const config.FileType = &.{},
    language_servers: []const Server = &.{},
    /// Its formatters (#101).
    formatters: []const Formatter = &.{},
    /// Its linters (#102).
    linters: []const Linter = &.{},
    /// Its debug adapters (#325).
    debuggers: []const Debugger = &.{},
    /// Its agents for composers (#513).
    composers: []const Composer = &.{},
    /// How to run entry points its grammars' runnables tag (#571).
    runners: []const Runner = &.{},
    /// Off until `plugins.enabled` names it (#513): what it does is
    /// asked for, not given (an agent that edits files).
    off_by_default: bool = false,
    grammars: []const Grammar = &.{},
    themes: []const Theme = &.{},
    /// Snippet files (#558): VS Code's format, by language.
    snippets: []const SnippetFile = &.{},
    icon_sets: []const IconSet = &.{},
    /// Its WebAssembly code (#234), run by `code_plugin.zig`.
    code: ?Code = null,
    /// The settings it declares (#268), shown on its page.
    settings: Settings = .{},
    /// Its own icon (#360): an SVG or PNG in its folder, absolute; ""
    /// when it names none (`plugin_icon.fallbackOf` is drawn).
    icon: []const u8 = "",
};

/// Settings a plugin declares (#268): `contributes.settings`, a bounded
/// JSON Schema subset (https://json-schema.org/understanding-json-schema).
pub const Settings = struct {
    /// Its page's title; the plugin's name when none is given.
    title: []const u8 = "",
    /// In the manifest's order, at most `max_settings`.
    properties: []const Setting = &.{},
};

/// One setting a plugin declares (#268), stored in config.json under
/// `key` like any setting.
pub const Setting = struct {
    /// Starts with the plugin's id or a language it contributes, then a
    /// dot: `pets.kind`, `python.analysis.typeCheckingMode`.
    key: []const u8,
    default: Value,
    /// One line of plain text, at most `max_description` bytes.
    description: []const u8 = "",
    /// A number's bounds; an integer's are whole.
    minimum: ?f64 = null,
    maximum: ?f64 = null,
    /// An integer's bounds as integers: compared without rounding (an
    /// f64 has no 2^53 + 1).
    int_minimum: ?i64 = null,
    int_maximum: ?i64 = null,
    /// A string's choices and their titles (the choices when none).
    choices: []const []const u8 = &.{},
    titles: []const []const u8 = &.{},
    /// A string's longest value in bytes.
    max_length: usize = max_setting_string,
    /// The language server it's for (its `name`), when one.
    server: ?[]const u8 = null,

    /// Whether `v` fits: its type, bounds, choices and length.
    pub fn fits(st: *const Setting, v: Value) bool {
        if (std.meta.activeTag(v) != std.meta.activeTag(st.default)) return false;
        switch (v) {
            .boolean => return true,
            .number => |n| return std.math.isFinite(n) and !(if (st.minimum) |m| n < m else false) and !(if (st.maximum) |m| n > m else false),
            .integer => |n| return !(if (st.int_minimum) |m| n < m else false) and !(if (st.int_maximum) |m| n > m else false),
            .string => |t| {
                if (t.len > st.max_length or !shown(t)) return false;
                if (st.choices.len == 0) return true;
                for (st.choices) |c| if (std.mem.eql(u8, c, t)) return true;
                return false;
            },
            .strings => |l| {
                if (l.len > max_setting_items) return false;
                for (l) |t| if (t.len > st.max_length or !shown(t)) return false;
                return true;
            },
            .map => |m| {
                if (m.len > max_setting_items) return false;
                for (m) |e| if (e.key.len == 0 or e.key.len > st.max_length or e.value.len > st.max_length or !shown(e.key) or !shown(e.value)) return false;
                return true;
            },
        }
    }
};

/// One entry of an object-of-strings setting (#505).
pub const Pair = struct { key: []const u8, value: []const u8 };

/// A setting's value (#268), as its type says.
pub const Value = union(enum) {
    boolean: bool,
    number: f64,
    integer: i64,
    string: []const u8,
    strings: []const []const u8,
    /// An object of strings (#505: a glob to a schema's URL), in the
    /// order written.
    map: []const Pair,

    /// `j` read as a value of `like`'s type; null when it isn't one.
    pub fn of(like: std.meta.Tag(Value), j: std.json.Value) ?Value {
        return switch (like) {
            .boolean => if (j == .bool) .{ .boolean = j.bool } else null,
            .number => switch (j) {
                .integer => |n| .{ .number = @floatFromInt(n) },
                .float => |n| .{ .number = n },
                else => null,
            },
            .integer => if (j == .integer) .{ .integer = j.integer } else null,
            .string => if (j == .string) .{ .string = j.string } else null,
            // Its items borrowed from `j`'s strings; at most
            // `max_setting_items` read.
            .strings, .map => null,
        };
    }

    /// `j` as a list of strings in `a`; null when it isn't one.
    pub fn stringsOf(a: std.mem.Allocator, j: std.json.Value) error{OutOfMemory}!?Value {
        if (j != .array or j.array.items.len > max_setting_items) return null;
        const out = try a.alloc([]const u8, j.array.items.len);
        for (j.array.items, out) |x, *o| o.* = if (x == .string) x.string else return null;
        return .{ .strings = out };
    }

    /// `j` as an object of strings in `a` (#505), in its order; null
    /// when it isn't one, or has more than `max_setting_items`.
    pub fn mapOf(a: std.mem.Allocator, j: std.json.Value) error{OutOfMemory}!?Value {
        if (j != .object or j.object.count() > max_setting_items) return null;
        const out = try a.alloc(Pair, j.object.count());
        var it = j.object.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) {
            if (e.value_ptr.* != .string) return null;
            out[i] = .{ .key = e.key_ptr.*, .value = e.value_ptr.string };
        }
        return .{ .map = out };
    }

    /// `j` read as a value of `like`'s type, lists and objects too.
    pub fn read(a: std.mem.Allocator, like: std.meta.Tag(Value), j: std.json.Value) error{OutOfMemory}!?Value {
        return switch (like) {
            .strings => Value.stringsOf(a, j),
            .map => Value.mapOf(a, j),
            else => Value.of(like, j),
        };
    }
};

/// Settings read from one manifest; the rest are left out.
pub const max_settings = 64;
/// A setting's key, at most, in bytes.
pub const max_setting_key = 128;
/// A string setting's value, at most, in bytes; a list's items, at most.
pub const max_setting_string = 1024;
pub const max_setting_items = 64;
/// A string setting's choices, at most.
pub const max_choices = 64;

/// A plugin's code (#234): a WebAssembly module and the panels it draws.
pub const Code = struct {
    /// Absolute, inside the plugin's folder.
    module: []const u8,
    /// Where in `module` the path inside the plugin's folder starts.
    module_from: usize = 0,
    panels: []const Panel,

    pub const Panel = struct {
        /// `validId`'s form: `<plugin>:<id>` names it.
        id: []const u8,
        /// One line, up to `max_panel_title` bytes.
        title: []const u8,
    };
};

/// Panels read from one manifest; the rest are left out.
pub const max_panels = 4;
/// A panel's title's bytes, at most.
pub const max_panel_title = 48;
/// A module's size limit, in bytes.
pub const max_module = 4 * 1024 * 1024;

/// A theme a plugin contributes (#86): `name` (`validId`'s form; in
/// config.json `<plugin>:<name>`), its title as shown, and its two
/// variants' files, absolute, inside the plugin's folder.
pub const Theme = struct {
    name: []const u8,
    title: []const u8,
    light: []const u8,
    dark: []const u8,
};

/// A snippet file a plugin contributes (#558): `path` absolute, inside
/// its folder; `language` its snippets' (null: a global file, each
/// entry's `scope` saying).
pub const SnippetFile = struct { language: ?[]const u8 = null, path: []const u8 };

/// Most snippet files a plugin contributes.
pub const max_snippet_files = 32;

/// An icon set a plugin contributes (#103): an Iconify JSON set in its
/// folder (`set`, absolute) and which of its icons files get.
pub const IconSet = struct {
    name: []const u8,
    title: []const u8,
    set: []const u8,
    files: FileIcons,
};

/// Icon names by file type (`.zig`, without case), whole file name and
/// folder name, with a default for files and one for folders ("": none).
/// #383: rules over paths first (`globs`), open folders' own, light
/// variants, and icons by language.
pub const FileIcons = struct {
    types: []const NamedIcon = &.{},
    names: []const NamedIcon = &.{},
    folders: []const NamedIcon = &.{},
    /// Folder names to their icon while open.
    folders_open: []const NamedIcon = &.{},
    /// Icon names to their light-theme variant.
    light: []const NamedIcon = &.{},
    /// swala language names to an icon, for files no type or name has.
    languages: []const NamedIcon = &.{},
    /// Tried first, in order.
    globs: []const GlobIcon = &.{},
    file: []const u8 = "",
    folder: []const u8 = "",
    folder_open: []const u8 = "",
};

pub const NamedIcon = struct { key: []const u8, icon: []const u8 };

/// A gitignore-style pattern over a path from the project's root, and its
/// icon (#383).
pub const GlobIcon = struct {
    glob: []const u8,
    icon: []const u8,
    kind: Kind = .any,

    pub const Kind = enum { any, file, folder };
};

/// The longest glob a set's rule takes.
pub const max_glob = 256;

/// Icon sets read from one manifest, and entries per map; the rest are
/// left out.
pub const max_icon_sets = 8;
pub const max_icon_entries = 4096;
/// Glob rules per icon set (#383).
pub const max_icon_globs = 1024;

/// Themes read from one manifest; the rest are left out.
pub const max_themes = 32;

/// A tree-sitter grammar a plugin contributes (#215): its language, whose
/// queries `scan` reads from these files.
pub const Grammar = struct {
    language: *languages.Language,
    /// Absolute.
    highlights: []const u8,
    injections: ?[]const u8 = null,
    /// Its runnables query (#571): entry points to run, absolute.
    runnables: ?[]const u8 = null,
};

/// The enabled plugins' languages, for `languages.plugins`: one with a
/// name a built-in or an earlier one has is left out, warned; at most
/// `languages.max_plugins`.
pub fn languagesOf(a: std.mem.Allocator, enabled: []const *const Plugin) error{OutOfMemory}![]const *const languages.Language {
    var out: std.ArrayList(*const languages.Language) = .empty;
    for (enabled) |p| for (p.grammars) |g| {
        if (out.items.len == languages.max_plugins) {
            warn("{s}: over {d} plugin grammars; the rest left out", .{ p.path, languages.max_plugins });
            return out.items;
        }
        const taken = taken: for (g.language.names) |n| {
            if (languages.byName(n) != null) break :taken n;
            for (out.items) |l| for (l.names) |m| if (std.ascii.eqlIgnoreCase(n, m)) break :taken n;
        } else null;
        if (taken) |n| {
            warn("{s}: grammar {s}: the language {s} is there already; left out", .{ p.path, g.language.names[0], n });
            continue;
        }
        try out.append(a, g.language);
    };
    return out.items;
}

/// Grammars read from one manifest; the rest are left out.
pub const max_grammars = 16;
/// A grammar's library for one system, at most (#318): the largest the
/// plugins repo builds (SQL's, 13.6 MB; C++, C#, Kotlin's 5–6 MB) with
/// room to grow. `--plugin check` refuses one over it.
pub const max_library = 32 * 1024 * 1024;
/// A query file's size limit, in bytes.
pub const max_query = 1024 * 1024;

/// A manifest's size limit, in bytes: room for an icon set with every map
/// full (#383), about 1.7 MB written out.
pub const max_manifest = 2 * 1024 * 1024;
/// Language servers read from one manifest; the rest are left out.
pub const max_servers = 16;
/// An install hint's bytes, at most (#212).
pub const max_install_hint = 200;

/// One line of UTF-8 text with no control characters.
fn oneLine(t: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(t)) return false;
    for (t) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}
/// File types read from one manifest; the rest are left out.
pub const max_file_types = 256;
/// The longest plugin id or server name, in bytes.
pub const max_id = 64;
/// Authors read from one manifest; the rest are left out.
pub const max_authors = 16;
/// The longest author kept, in bytes; longer ones are left out.
pub const max_author = 128;
/// Tags read from one manifest; the rest are left out.
pub const max_tags = 16;
/// The longest tag kept, in bytes; longer ones are left out.
pub const max_tag = 32;

/// Reads a plugin's manifest `text`, found in folder `id` at `path`
/// (absolute), for this swala (`swala_version`). Null when the plugin is
/// left out (warned): not JSON or not an object, a missing or wrong
/// field, another id, or a version range it isn't for. Items within it
/// that are wrong are left out alone. Strings point into `a`.
pub fn parse(a: std.mem.Allocator, text: []const u8, id: []const u8, path: []const u8, source: Source, swala_version: []const u8) error{OutOfMemory}!?Plugin {
    var place: jsonc.Place = undefined;
    const root = jsonc.parse(a, text, &place) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            warn("{s}/plugin.json:{d}:{d}: not JSON; plugin left out", .{ path, place.line, place.column });
            return null;
        },
    };
    if (root != .object) return refuse(path, "not a JSON object");
    const o = root.object;
    const schema = o.get("schema") orelse return refuse(path, "no schema");
    if (schema != .integer or schema.integer != 1) return refuse(path, "schema: not 1");
    const own_id = str(o, "id") orelse return refuse(path, "id: not a string");
    if (!validId(own_id) or !std.mem.eql(u8, own_id, id)) return refuse(path, "id: not the folder's name (a-z, 0-9 and -, up to 64)");
    const name = str(o, "name") orelse return refuse(path, "name: not a string");
    if (name.len == 0 or name.len > 256 or !shown(name)) return refuse(path, "name: not a line of text");
    const version = str(o, "version") orelse return refuse(path, "version: not a string");
    _ = std.SemanticVersion.parse(version) catch return refuse(path, "version: not a version (1.2.0)");
    const range = str(o, "swala") orelse return refuse(path, "swala: not a string");
    const ok = fits(range, swala_version) orelse return refuse(path, "swala: not a version range (>=0.3.0 <0.5.0)");
    if (!ok) {
        warn("{s}/plugin.json: for swala {s}, not {s}; plugin left out", .{ path, range, swala_version });
        return null;
    }
    var p: Plugin = .{ .id = own_id, .name = name, .version = version, .path = path, .source = source };
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "contributes")) {
            if (e.value_ptr.* != .object) {
                warn("{s}/plugin.json: contributes: not an object; left out", .{path});
                continue;
            }
            try contributions(a, &p, e.value_ptr.object);
        } else if (std.mem.eql(u8, k, "authors")) {
            p.authors = try stringsOf(a, path, k, e.value_ptr.*, max_authors, authorOk);
        } else if (std.mem.eql(u8, k, "tags")) {
            p.tags = try stringsOf(a, path, k, e.value_ptr.*, max_tags, tagOk);
        } else if (std.mem.eql(u8, k, "publisher") or std.mem.eql(u8, k, "description")) {
            // A line of text (an author's rules), else left out.
            const line = if (e.value_ptr.* == .string and lineOk(e.value_ptr.string)) e.value_ptr.string else {
                warn("{s}/plugin.json: {s}: not a line of text; left out", .{ path, k });
                continue;
            };
            if (k[0] == 'p') p.publisher = line else p.description = line;
        } else if (std.mem.eql(u8, k, "icon")) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const there = if (e.value_ptr.* == .string) plugin_icon.pathIn(&buf, path, e.value_ptr.string) else null;
            p.icon = try a.dupe(u8, there orelse {
                warn("{s}/plugin.json: icon: not a path to an .svg or .png in its folder; left out", .{path});
                continue;
            });
        } else if (std.mem.eql(u8, k, "off_by_default")) {
            if (e.value_ptr.* == .bool) p.off_by_default = e.value_ptr.bool else warn("{s}/plugin.json: off_by_default: not true or false; left out", .{path});
        } else if (!known(k, &.{ "schema", "id", "name", "version", "swala", "license", "homepage" }))
            warn("{s}/plugin.json: {s}: not a setting; left out", .{ path, k });
    }
    return p;
}

fn contributions(a: std.mem.Allocator, p: *Plugin, c: std.json.ObjectMap) error{OutOfMemory}!void {
    var it = c.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (std.mem.eql(u8, k, "file_types")) {
            if (v != .object) {
                warn("{s}/plugin.json: contributes.file_types: not an object; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(config.FileType) = .empty;
            var fit = v.object.iterator();
            while (fit.next()) |f| {
                if (out.items.len == max_file_types) break;
                const pattern = f.key_ptr.*;
                if (pattern.len == 0 or f.value_ptr.* != .string) {
                    warn("{s}/plugin.json: contributes.file_types.{s}: not a language's name; left out", .{ p.path, pattern });
                    continue;
                }
                // Kept by name: a plugin's grammar isn't registered while
                // plugins are scanned, so it's looked up when a file is
                // opened (`Config.languageFor`); a name with no grammar
                // finds none there, and the server's file types decide.
                try out.append(a, .{ .pattern = pattern, .language = f.value_ptr.string });
            }
            p.file_types = out.items;
        } else if (std.mem.eql(u8, k, "language_servers")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.language_servers: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Server) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_servers) {
                    warn("{s}/plugin.json: contributes.language_servers: over {d}; the rest left out", .{ p.path, max_servers });
                    break;
                }
                if (try server(a, p.path, i, item)) |s| try out.append(a, s);
            }
            p.language_servers = out.items;
        } else if (std.mem.eql(u8, k, "grammars")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.grammars: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Grammar) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_grammars) {
                    warn("{s}/plugin.json: contributes.grammars: over {d}; the rest left out", .{ p.path, max_grammars });
                    break;
                }
                if (try grammar(a, p.path, i, item)) |g| try out.append(a, g);
            }
            p.grammars = out.items;
        } else if (std.mem.eql(u8, k, "settings")) {
            p.settings = try settingsOf(a, p.path, v);
        } else if (std.mem.eql(u8, k, "wasm")) {
            p.code = try codeOf(a, p.path, v);
        } else if (std.mem.eql(u8, k, "themes")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.themes: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Theme) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_themes) {
                    warn("{s}/plugin.json: contributes.themes: over {d}; the rest left out", .{ p.path, max_themes });
                    break;
                }
                if (try themeOf(a, p.path, i, item)) |t| try out.append(a, t);
            }
            p.themes = out.items;
        } else if (std.mem.eql(u8, k, "snippets")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.snippets: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(SnippetFile) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_snippet_files) {
                    warn("{s}/plugin.json: contributes.snippets: over {d}; the rest left out", .{ p.path, max_snippet_files });
                    break;
                }
                const o = if (item == .object) item.object else {
                    warn("{s}/plugin.json: snippets[{d}]: not an object; left out", .{ p.path, i });
                    continue;
                };
                // Given but not a string: refused, not taken as global
                // (#568 review).
                if (o.get("language")) |x| if (x != .string) {
                    warn("{s}/plugin.json: snippets[{d}]: language: not a string; left out", .{ p.path, i });
                    continue;
                };
                const lang = str(o, "language");
                if (lang) |l| if (!@import("snippets.zig").validLanguage(l)) {
                    warn("{s}/plugin.json: snippets[{d}]: language: not a language's name; left out", .{ p.path, i });
                    continue;
                };
                const file = (if (o.get("path")) |x| try inside(a, p.path, x) else null) orelse {
                    warn("{s}/plugin.json: snippets[{d}]: path: not a file inside the plugin's folder; left out", .{ p.path, i });
                    continue;
                };
                try out.append(a, .{ .language = lang, .path = file });
            }
            p.snippets = out.items;
        } else if (std.mem.eql(u8, k, "icon_sets")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.icon_sets: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(IconSet) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_icon_sets) {
                    warn("{s}/plugin.json: contributes.icon_sets: over {d}; the rest left out", .{ p.path, max_icon_sets });
                    break;
                }
                if (try iconSetOf(a, p.path, i, item)) |t| try out.append(a, t);
            }
            p.icon_sets = out.items;
        } else if (std.mem.eql(u8, k, "composers")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.composers: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Composer) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_composers) {
                    warn("{s}/plugin.json: contributes.composers: over {d}; the rest left out", .{ p.path, max_composers });
                    break;
                }
                if (try composerOf(a, p.path, p.source, i, item)) |one| try out.append(a, one);
            }
            p.composers = out.items;
        } else if (std.mem.eql(u8, k, "debuggers")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.debuggers: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Debugger) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_debuggers) {
                    warn("{s}/plugin.json: contributes.debuggers: over {d}; the rest left out", .{ p.path, max_debuggers });
                    break;
                }
                if (try debuggerOf(a, p.path, i, item)) |d| try out.append(a, d);
            }
            p.debuggers = out.items;
        } else if (std.mem.eql(u8, k, "runners")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.runners: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Runner) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_runners) {
                    warn("{s}/plugin.json: contributes.runners: over {d}; the rest left out", .{ p.path, max_runners });
                    break;
                }
                if (try runnerOf(a, p.path, i, item)) |r| try out.append(a, r);
            }
            p.runners = out.items;
        } else if (std.mem.eql(u8, k, "formatters")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.formatters: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Formatter) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_formatters) {
                    warn("{s}/plugin.json: contributes.formatters: over {d}; the rest left out", .{ p.path, max_formatters });
                    break;
                }
                if (try formatterOf(a, p.path, i, item)) |f| try out.append(a, f);
            }
            p.formatters = out.items;
        } else if (std.mem.eql(u8, k, "linters")) {
            if (v != .array) {
                warn("{s}/plugin.json: contributes.linters: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Linter) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_linters) {
                    warn("{s}/plugin.json: contributes.linters: over {d}; the rest left out", .{ p.path, max_linters });
                    break;
                }
                if (try linterOf(a, p.path, i, item)) |l| try out.append(a, l);
            }
            p.linters = out.items;
        } else warn("{s}/plugin.json: contributes.{s}: not a kind of contribution; left out", .{ p.path, k });
    }
    // Settings' keys and servers checked against the rest (#268).
    var kept: usize = 0;
    const props: []Setting = @constCast(p.settings.properties);
    for (props) |st| {
        if (!settingKeyOwned(p, st.key)) {
            warn("{s}/plugin.json: contributes.settings.{s}: not under the plugin's id or a language it contributes; left out", .{ p.path, st.key });
            continue;
        }
        if (st.server) |name| if (for (p.language_servers) |sv| {
            if (std.mem.eql(u8, sv.name, name)) break false;
        } else true) {
            warn("{s}/plugin.json: contributes.settings.{s}: server {s} isn't the plugin's; left out", .{ p.path, st.key, name });
            continue;
        };
        // A server's settings nest by their keys' dots: one key inside
        // another kept for the same server can't be both a value and an
        // object.
        if (st.server) |sv| if (for (props[0..kept]) |*o| {
            if (o.server == null or !std.mem.eql(u8, o.server.?, sv)) continue;
            if (keyInside(o.key, st.key) or keyInside(st.key, o.key)) break o.key;
        } else null) |other| {
            warn("{s}/plugin.json: contributes.settings.{s}: inside {s} (or it inside it) for the same server; left out", .{ p.path, st.key, other });
            continue;
        };
        props[kept] = st;
        kept += 1;
    }
    p.settings.properties = props[0..kept];
    if (p.settings.title.len == 0) p.settings.title = p.name;
}

/// Whether `key` starts with `p`'s id or a language it contributes, then
/// a dot.
fn settingKeyOwned(p: *const Plugin, key: []const u8) bool {
    const under = struct {
        fn f(k: []const u8, prefix: []const u8) bool {
            return prefix.len > 0 and k.len > prefix.len + 1 and std.mem.startsWith(u8, k, prefix) and k[prefix.len] == '.';
        }
    }.f;
    if (under(key, p.id)) return true;
    for (p.language_servers) |sv| if (under(key, sv.language)) return true;
    for (p.file_types) |ft| if (under(key, ft.language)) return true;
    for (p.grammars) |g| if (g.language.names.len > 0 and under(key, g.language.names[0])) return true;
    return false;
}

/// `{ "title", "properties": { "<key>": { "type", "default", … } } }`
/// (#268); a wrong property is left out alone, warned.
fn settingsOf(a: std.mem.Allocator, path: []const u8, v: std.json.Value) error{OutOfMemory}!Settings {
    var out: Settings = .{};
    if (v != .object) {
        warn("{s}/plugin.json: contributes.settings: not an object; left out", .{path});
        return out;
    }
    if (v.object.get("title")) |t| {
        if (t == .string and lineOk(t.string) and t.string.len <= max_panel_title) out.title = t.string else warn("{s}/plugin.json: contributes.settings.title: not a line of text; left out", .{path});
    }
    const props = v.object.get("properties") orelse return out;
    if (props != .object) {
        warn("{s}/plugin.json: contributes.settings.properties: not an object; left out", .{path});
        return out;
    }
    var list: std.ArrayList(Setting) = .empty;
    var it = props.object.iterator();
    while (it.next()) |e| {
        if (list.items.len == max_settings) {
            warn("{s}/plugin.json: contributes.settings: over {d}; the rest left out", .{ path, max_settings });
            break;
        }
        const key = e.key_ptr.*;
        if (settingOf(a, path, key, e.value_ptr.*)) |st| {
            try list.append(a, st);
        } else |why| switch (why) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Wrong => {},
        }
    }
    out.properties = list.items;
    return out;
}

/// Whether `key` is `outer` or a key inside it (`outer.` then more).
fn keyInside(outer: []const u8, key: []const u8) bool {
    return std.mem.startsWith(u8, key, outer) and (key.len == outer.len or key[outer.len] == '.');
}

/// A property's key and schema; `error.Wrong` (warned) when it isn't one
/// swala takes.
fn settingOf(a: std.mem.Allocator, path: []const u8, key: []const u8, v: std.json.Value) error{ OutOfMemory, Wrong }!Setting {
    // Named by its folder: two plugins' warnings told apart.
    const bad = struct {
        fn f(p: []const u8, k: []const u8, comptime why: []const u8) error{Wrong} {
            warn("{s}/plugin.json: contributes.settings.{s}: " ++ why ++ "; left out", .{ p, k });
            return error.Wrong;
        }
    }.f;
    if (key.len == 0 or key.len > max_setting_key) return bad(path, "?", "a key too long or empty");
    for (key) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return bad(path, "?", "a key of letters, digits, dots, _ and - only");
    if (v != .object) return bad(path, key, "not an object");
    const o = v.object;
    const ty = o.get("type") orelse return bad(path, key, "no type");
    if (ty != .string) return bad(path, key, "a type not a string");
    const kind: std.meta.Tag(Value) = if (std.mem.eql(u8, ty.string, "boolean")) .boolean else if (std.mem.eql(u8, ty.string, "number")) .number else if (std.mem.eql(u8, ty.string, "integer")) .integer else if (std.mem.eql(u8, ty.string, "string")) .string else if (std.mem.eql(u8, ty.string, "array")) blk: {
        const items = o.get("items") orelse return bad(path, key, "a list without items");
        const it = if (items == .object) items.object.get("type") else null;
        if (it == null or it.? != .string or !std.mem.eql(u8, it.?.string, "string")) return bad(path, key, "a list of something other than strings");
        break :blk .strings;
    } else if (std.mem.eql(u8, ty.string, "object")) blk: {
        // #505: an object of strings only (`additionalProperties` a string).
        const ap = o.get("additionalProperties") orelse return bad(path, key, "an object without additionalProperties");
        const at = if (ap == .object) ap.object.get("type") else null;
        if (at == null or at.? != .string or !std.mem.eql(u8, at.?.string, "string")) return bad(path, key, "an object of something other than strings");
        break :blk .map;
    } else return bad(path, key, "a type swala doesn't take (boolean, number, integer, string, array of strings, object of strings)");
    var st: Setting = .{ .key = key, .default = undefined };
    if (o.get("description")) |d| {
        if (d != .string or !lineOk(d.string)) return bad(path, key, "a description not a line of text");
        st.description = d.string;
    }
    inline for (.{ "minimum", "maximum" }) |name| if (o.get(name)) |m| {
        const n = Value.of(.number, m) orelse return bad(path, key, name ++ " not a number");
        @field(st, name) = n.number;
        if (kind == .integer) {
            if (m != .integer) return bad(path, key, name ++ " not a whole number");
            @field(st, "int_" ++ name) = m.integer;
        }
    };
    if (o.get("max_length")) |m| {
        if (m != .integer or m.integer < 1) return bad(path, key, "max_length not a count");
        st.max_length = @min(@as(usize, @intCast(m.integer)), max_setting_string);
    }
    if (o.get("enum")) |en| {
        if (kind != .string or en != .array or en.array.items.len == 0 or en.array.items.len > max_choices) return bad(path, key, "enum not a list of strings");
        const cs = try a.alloc([]const u8, en.array.items.len);
        for (en.array.items, cs) |x, *c| c.* = if (x == .string and lineOk(x.string)) x.string else return bad(path, key, "enum not a list of strings");
        st.choices = cs;
        st.titles = cs;
        if (o.get("enum_titles")) |et| {
            if (et != .array or et.array.items.len != cs.len) return bad(path, key, "enum_titles not one per choice");
            const ts = try a.alloc([]const u8, cs.len);
            for (et.array.items, ts) |x, *t| t.* = if (x == .string and lineOk(x.string)) x.string else return bad(path, key, "enum_titles not lines of text");
            st.titles = ts;
        }
    }
    if (o.get("server")) |sv| {
        if (sv != .string or !validId(sv.string)) return bad(path, key, "server not a server's name");
        st.server = sv.string;
    }
    const d = o.get("default") orelse return bad(path, key, "no default");
    st.default = (try Value.read(a, kind, d)) orelse return bad(path, key, "a default not of its type");
    if (!st.fits(st.default)) return bad(path, key, "a default out of its bounds or choices");
    return st;
}

/// `{ "name", "title", "set": "<file>.json", "files": { "types",
/// "names", "folders", "file", "folder" } }`; null, warned, when its set
/// isn't a `.json` file inside the plugin's folder. A wrong entry of its
/// map is left out alone.
fn iconSetOf(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?IconSet {
    if (v != .object) {
        warn("{s}/plugin.json: icon_sets[{d}]: not an object; left out", .{ path, i });
        return null;
    }
    const o = v.object;
    const name = str(o, "name") orelse "";
    if (!validId(name)) {
        warn("{s}/plugin.json: icon_sets[{d}]: no name (a-z, 0-9 and -); left out", .{ path, i });
        return null;
    }
    const title = str(o, "title") orelse name;
    if (title.len == 0 or title.len > 128 or !shown(title)) {
        warn("{s}/plugin.json: icon set {s}: title: not a line of text; left out", .{ path, name });
        return null;
    }
    const set = (if (o.get("set")) |x| try inside(a, path, x) else null) orelse "";
    if (!std.mem.endsWith(u8, set, ".json")) {
        warn("{s}/plugin.json: icon set {s}: set: not a .json file inside the plugin's folder; left out", .{ path, name });
        return null;
    }
    var files: FileIcons = .{};
    if (o.get("files")) |fv| if (fv == .object) {
        const m = fv.object;
        files.types = try iconMap(a, path, name, m, "types", true);
        files.names = try iconMap(a, path, name, m, "names", false);
        files.folders = try iconMap(a, path, name, m, "folders", false);
        files.folders_open = try iconMap(a, path, name, m, "folders_open", false);
        files.light = try iconMap(a, path, name, m, "light", false);
        files.languages = try iconMap(a, path, name, m, "languages", false);
        files.globs = try globRules(a, path, name, m);
        files.file = iconName(path, name, m, "file");
        files.folder = iconName(path, name, m, "folder");
        files.folder_open = iconName(path, name, m, "folder_open");
    } else warn("{s}/plugin.json: icon set {s}: files: not an object; left out", .{ path, name });
    return .{ .name = name, .title = title, .set = set, .files = files };
}

/// `files.<key>`: keys (types: `.ext`, lowercased; else names) to icon
/// names (`validId`'s form), at most `max_icon_entries`.
fn iconMap(a: std.mem.Allocator, path: []const u8, set: []const u8, m: std.json.ObjectMap, key: []const u8, types: bool) error{OutOfMemory}![]const NamedIcon {
    const v = m.get(key) orelse return &.{};
    if (v != .object) {
        warn("{s}/plugin.json: icon set {s}: files.{s}: not an object; left out", .{ path, set, key });
        return &.{};
    }
    var out: std.ArrayList(NamedIcon) = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (out.items.len == max_icon_entries) {
            warn("{s}/plugin.json: icon set {s}: files.{s}: over {d}; the rest left out", .{ path, set, key, max_icon_entries });
            break;
        }
        const k = e.key_ptr.*;
        const ok = if (types) extensionOk(k) else fileNameOk(k) and std.mem.indexOfScalar(u8, k, '*') == null;
        const icon = if (e.value_ptr.* == .string and validId(e.value_ptr.string)) e.value_ptr.string else "";
        if (!ok or icon.len == 0) {
            warn("{s}/plugin.json: icon set {s}: files.{s}.{s}: not a name and an icon's; left out", .{ path, set, key, k });
            continue;
        }
        try out.append(a, .{ .key = if (types) try std.ascii.allocLowerString(a, k) else k, .icon = icon });
    }
    return out.items;
}

/// `files.globs`: `{ "glob", "icon", "kind" }` rules in order, at most
/// `max_icon_globs`; a wrong one left out alone.
fn globRules(a: std.mem.Allocator, path: []const u8, set: []const u8, m: std.json.ObjectMap) error{OutOfMemory}![]const GlobIcon {
    const v = m.get("globs") orelse return &.{};
    if (v != .array) {
        warn("{s}/plugin.json: icon set {s}: files.globs: not a list; left out", .{ path, set });
        return &.{};
    }
    var out: std.ArrayList(GlobIcon) = .empty;
    for (v.array.items, 0..) |r, i| {
        if (out.items.len == max_icon_globs) {
            warn("{s}/plugin.json: icon set {s}: files.globs: over {d}; the rest left out", .{ path, set, max_icon_globs });
            break;
        }
        const o = if (r == .object) r.object else {
            warn("{s}/plugin.json: icon set {s}: files.globs[{d}]: not an object; left out", .{ path, set, i });
            continue;
        };
        const glob = str(o, "glob") orelse "";
        const icon = str(o, "icon") orelse "";
        const kind: ?GlobIcon.Kind = if (o.get("kind")) |k| (if (k == .string) std.meta.stringToEnum(GlobIcon.Kind, k.string) else null) else .any;
        const glob_ok = glob.len > 0 and glob.len <= max_glob and pathText(glob);
        if (!glob_ok or !validId(icon) or kind == null) {
            warn("{s}/plugin.json: icon set {s}: files.globs[{d}]: not a glob, an icon's name and a kind (file, folder); left out", .{ path, set, i });
            continue;
        }
        try out.append(a, .{ .glob = glob, .icon = icon, .kind = kind.? });
    }
    return out.items;
}

fn iconName(path: []const u8, set: []const u8, m: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = m.get(key) orelse return "";
    if (v == .string and validId(v.string)) return v.string;
    warn("{s}/plugin.json: icon set {s}: files.{s}: not an icon's name; left out", .{ path, set, key });
    return "";
}

/// `{ "name", "title", "light", "dark" }`: both variants, `.json` files
/// inside the plugin's folder; null, warned, otherwise.
fn themeOf(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Theme {
    if (v != .object) {
        warn("{s}/plugin.json: themes[{d}]: not an object; left out", .{ path, i });
        return null;
    }
    const o = v.object;
    const name = str(o, "name") orelse "";
    if (!validId(name)) {
        warn("{s}/plugin.json: themes[{d}]: no name (a-z, 0-9 and -); left out", .{ path, i });
        return null;
    }
    const title = str(o, "title") orelse name;
    if (title.len == 0 or title.len > 128 or !shown(title)) {
        warn("{s}/plugin.json: theme {s}: title: not a line of text; left out", .{ path, name });
        return null;
    }
    var files: [2][]const u8 = undefined;
    for ([_][]const u8{ "light", "dark" }, &files) |k, *f| {
        const file = (if (o.get(k)) |x| try inside(a, path, x) else null) orelse "";
        if (!std.mem.endsWith(u8, file, ".json")) {
            warn("{s}/plugin.json: theme {s}: {s}: not a .json file inside the plugin's folder; left out (a theme needs both variants)", .{ path, name, k });
            return null;
        }
        f.* = file;
    }
    return .{ .name = name, .title = title, .light = files[0], .dark = files[1] };
}

/// `{ "module": "pets.wasm", "api": 1, "panels": [ { "id", "title" } ] }`;
/// null, warned, when any of it is wrong: code half read never runs.
fn codeOf(a: std.mem.Allocator, path: []const u8, v: std.json.Value) error{OutOfMemory}!?Code {
    if (v != .object) return codeRefused(path, "not an object");
    const o = v.object;
    var c: Code = .{ .module = "", .panels = &.{} };
    var api = false;
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (std.mem.eql(u8, k, "module")) {
            c.module = try inside(a, path, val) orelse return codeRefused(path, "module: not a file inside the plugin's folder");
            c.module_from = path.len + 1;
        } else if (std.mem.eql(u8, k, "api")) {
            // Only API 1 exists: a later one is a plugin for a later swala.
            if (val != .integer or val.integer != 1) return codeRefused(path, "api: not 1");
            api = true;
        } else if (std.mem.eql(u8, k, "panels")) {
            if (val != .array) return codeRefused(path, "panels: not a list");
            var out: std.ArrayList(Code.Panel) = .empty;
            for (val.array.items) |item| {
                if (out.items.len == max_panels) {
                    warn("{s}/plugin.json: contributes.wasm.panels: over {d}; the rest left out", .{ path, max_panels });
                    break;
                }
                if (item != .object) return codeRefused(path, "panels: an entry not an object");
                const id = str(item.object, "id") orelse "";
                const title = str(item.object, "title") orelse "";
                if (!validId(id)) return codeRefused(path, "panels: an id not a-z, 0-9 and -");
                if (title.len == 0 or title.len > max_panel_title or !oneLine(title)) return codeRefused(path, "panels: a title not one line of text");
                for (out.items) |q| if (std.mem.eql(u8, q.id, id)) return codeRefused(path, "panels: an id twice");
                try out.append(a, .{ .id = id, .title = title });
            }
            c.panels = out.items;
        } else return codeRefused(path, k);
    }
    if (c.module.len == 0) return codeRefused(path, "no module");
    if (!api) return codeRefused(path, "no api");
    return c;
}

fn codeRefused(path: []const u8, why: []const u8) ?Code {
    warn("{s}/plugin.json: contributes.wasm: {s}; code left out", .{ path, why });
    return null;
}

fn server(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Server {
    if (v != .object) {
        warn("{s}/plugin.json: language_servers[{d}]: not an object; left out", .{ path, i });
        return null;
    }
    const o = v.object;
    const name = str(o, "name") orelse "";
    const language = str(o, "language") orelse "";
    if (!validId(name) or !languageId(language)) {
        warn("{s}/plugin.json: language_servers[{d}]: no name (a-z, 0-9 and -) or language id; left out", .{ path, i });
        return null;
    }
    var s: Server = .{ .name = name, .language = language, .command = &.{} };
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "command") or std.mem.eql(u8, k, "file_types")) {
            const list = config.Config.strings(a, e.value_ptr.*) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Bad => {
                    warn("{s}/plugin.json: language_servers.{s}.{s}: not a list of strings within limits; server left out", .{ path, name, k });
                    return null;
                },
            };
            if (k[0] == 'c') s.command = list else s.file_types = list;
        } else if (std.mem.eql(u8, k, "settings") or std.mem.eql(u8, k, "untrusted_settings")) {
            if (config.deeperThan(e.value_ptr.*, config.max_settings_depth)) {
                warn("{s}/plugin.json: language_servers.{s}.{s}: nested over {d} deep; left out", .{ path, name, k, config.max_settings_depth });
            } else if (k[0] == 's') {
                s.settings = e.value_ptr.*;
            } else if (e.value_ptr.* == .object) {
                s.untrusted_settings = e.value_ptr.*;
            } else warn("{s}/plugin.json: language_servers.{s}.untrusted_settings: not an object; left out", .{ path, name });
        } else if (std.mem.eql(u8, k, "install_hint")) {
            const ok = e.value_ptr.* == .string and e.value_ptr.string.len <= max_install_hint and oneLine(e.value_ptr.string);
            if (ok) s.install_hint = e.value_ptr.string else warn("{s}/plugin.json: language_servers.{s}.install_hint: not one line of text up to {d} bytes; left out", .{ path, name, max_install_hint });
        } else if (std.mem.eql(u8, k, "json_schemas")) {
            // #505: VS Code's JSON server, which asks swala for schemas.
            if (e.value_ptr.* == .bool) s.json_schemas = e.value_ptr.bool else warn("{s}/plugin.json: language_servers.{s}.json_schemas: not true or false; left out", .{ path, name });
        } else if (std.mem.eql(u8, k, "download")) {
            if (s.download == null) s.download = try downloadOf(a, path, name, e.value_ptr.*) else warn("{s}/plugin.json: language_servers.{s}: both download and catalog; the first kept", .{ path, name });
        } else if (std.mem.eql(u8, k, "role")) {
            const role = e.value_ptr.*;
            if (role == .string and std.mem.eql(u8, role.string, "add-on")) s.add_on = true else if (!(role == .string and std.mem.eql(u8, role.string, "main")))
                warn("{s}/plugin.json: language_servers.{s}.role: not \"main\" or \"add-on\"; left out", .{ path, name });
        } else if (std.mem.eql(u8, k, "runtime")) {
            s.runtime = if (e.value_ptr.* == .string) @import("lsp/runtime.zig").Kind.parse(e.value_ptr.string) else null;
            if (s.runtime == null) warn("{s}/plugin.json: language_servers.{s}.runtime: not a runtime swala knows (node, java); left out", .{ path, name });
        } else if (std.mem.eql(u8, k, "catalog")) {
            // #263: asked of a catalog when offered, on the systems swala
            // downloads for.
            // #611: described here, read on every system (checks catch
            // its mistakes anywhere).
            const d = try catalogOf(a, path, name, e.value_ptr.*);
            if (d != null and s.download != null) {
                warn("{s}/plugin.json: language_servers.{s}: both download and catalog; the first kept", .{ path, name });
            } else if (d != null and @import("lsp/download.zig").system != null) s.download = d;
        } else if (!known(k, &.{ "name", "language" }))
            warn("{s}/plugin.json: language_servers.{s}.{s}: not a setting; left out", .{ path, name, k });
    }
    if (s.command.len == 0) {
        warn("{s}/plugin.json: language_servers.{s}: no command; server left out", .{ path, name });
        return null;
    }
    // #604: a Java server's command is the JVM's line, `${runtime}` its
    // program: the plugin's own copy stands there (`bin/<name>`, a link
    // into the package unpacked whole), Java put in its place to run.
    if (s.runtime == .java) {
        if (!std.mem.eql(u8, s.command[0], "${runtime}") or s.download == null or !s.download.?.whole) {
            warn("{s}/plugin.json: language_servers.{s}: a Java server's command starts with ${{runtime}} and its download is unpacked whole (\"unpack\": \"all\"); server left out", .{ path, name });
            return null;
        }
        const cmd = try a.dupe([]const u8, s.command);
        cmd[0] = name;
        s.command = cmd;
    }
    // A download: the program is the plugin's own, in `bin/`, found on
    // `PATH` first.
    if (s.download != null and std.mem.indexOfScalar(u8, s.command[0], '/') == null) {
        const cmd = try a.dupe([]const u8, s.command);
        cmd[0] = try std.fmt.allocPrint(a, "bin/{s}", .{s.command[0]});
        s.command = cmd;
    }
    const program = s.command[0];
    if (std.mem.startsWith(u8, program, "bin/")) {
        const base = program["bin/".len..];
        if (base.len == 0 or std.mem.indexOfScalar(u8, base, '/') != null or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
            warn("{s}/plugin.json: language_servers.{s}.command: not a program in bin/; server left out", .{ path, name });
            return null;
        }
        const cmd = try a.dupe([]const u8, s.command);
        cmd[0] = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, program });
        s.command = cmd;
    } else if (program.len == 0 or std.mem.indexOfScalar(u8, program, '/') != null) {
        warn("{s}/plugin.json: language_servers.{s}.command: neither a program's name nor bin/<name>; server left out", .{ path, name });
        return null;
    }
    return s;
}

/// A debugger as the manifest gives it, checked: a formatter's type,
/// languages and command, then its own keys; a bad one of those left
/// out alone.
fn debuggerOf(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Debugger {
    const f = try toolNamed(a, path, "debuggers", "type", i, v, &.{ "title", "install_hint", "runtime", "configurations" }) orelse return null;
    var d: Debugger = .{ .type = f.name, .languages = f.languages, .command = f.command };
    const o = v.object;
    if (o.get("title")) |t| {
        if (t == .string and t.string.len <= max_install_hint and oneLine(t.string)) d.title = t.string else warn("{s}/plugin.json: debuggers.{s}.title: not one line of text; left out", .{ path, d.type });
    }
    if (o.get("install_hint")) |t| {
        if (t == .string and t.string.len <= max_install_hint and oneLine(t.string)) d.install_hint = t.string else warn("{s}/plugin.json: debuggers.{s}.install_hint: not one line of text up to {d} bytes; left out", .{ path, d.type, max_install_hint });
    }
    if (o.get("runtime")) |t| {
        d.runtime = if (t == .string) @import("lsp/runtime.zig").Kind.parse(t.string) else null;
        if (d.runtime == .java) d.runtime = null; // #604: servers only
        if (d.runtime == null) warn("{s}/plugin.json: debuggers.{s}.runtime: not a runtime swala knows for debuggers (node); left out", .{ path, d.type });
    }
    if (o.get("configurations")) |cs| {
        if (cs != .array) {
            warn("{s}/plugin.json: debuggers.{s}.configurations: not a list; left out", .{ path, d.type });
            return d;
        }
        var out: std.ArrayList(std.json.Value) = .empty;
        for (cs.array.items, 0..) |c, k| {
            if (out.items.len == max_default_configurations) {
                warn("{s}/plugin.json: debuggers.{s}.configurations: over {d}; the rest left out", .{ path, d.type, max_default_configurations });
                break;
            }
            const name = if (c == .object) str(c.object, "name") orelse "" else "";
            const request = if (c == .object) str(c.object, "request") orelse "" else "";
            const ok = name.len > 0 and name.len <= @import("debug/launch.zig").max_name and oneLine(name) and
                (std.mem.eql(u8, request, "launch") or std.mem.eql(u8, request, "attach")) and
                !config.deeperThan(c, config.max_settings_depth);
            if (ok) try out.append(a, c) else warn("{s}/plugin.json: debuggers.{s}.configurations[{d}]: not an object with a name and request launch or attach; left out", .{ path, d.type, k });
        }
        d.configurations = out.items;
    }
    return d;
}

/// A runner as the manifest gives it, checked: a formatter's fields named
/// by `tag`; a `title` and a `debug` template that aren't right left out
/// alone.
fn runnerOf(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Runner {
    const f = try toolNamed(a, path, "runners", "tag", i, v, &.{ "title", "debug", "all", "result_pattern" }) orelse return null;
    var r: Runner = .{ .tag = f.name, .languages = f.languages, .command = f.command };
    const o = v.object;
    if (o.get("title")) |t| {
        if (t == .string and t.string.len <= max_install_hint and oneLine(t.string)) r.title = t.string else warn("{s}/plugin.json: runners.{s}.title: not one line of text; left out", .{ path, r.tag });
    }
    if (o.get("debug")) |d| {
        const ok = d == .object and validId(str(d.object, "type") orelse "") and !config.deeperThan(d, config.max_settings_depth);
        if (ok) r.debug = d else warn("{s}/plugin.json: runners.{s}.debug: not an object with a debugger's type; left out", .{ path, r.tag });
    }
    if (o.get("all")) |all| {
        const list = config.Config.strings(a, all) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bad => null,
        };
        if (list != null and list.?.len > 0) {
            r.all = try programIn(a, path, "runners", r.tag, list.?);
        } else warn("{s}/plugin.json: runners.{s}.all: not a command; left out", .{ path, r.tag });
    }
    if (o.get("result_pattern")) |rp| r.result_pattern = try resultPattern(a, path, r.tag, rp);
    return r;
}

/// A test runner's `result_pattern`, checked: one that compiles, with
/// `test` and `status` groups, of at most 1024 bytes; else null, warned.
fn resultPattern(a: std.mem.Allocator, path: []const u8, tag: []const u8, v: std.json.Value) error{OutOfMemory}!?[]const u8 {
    const text = if (v == .string and v.string.len > 0 and v.string.len <= 1024) v.string else {
        warn("{s}/plugin.json: runners.{s}.result_pattern: not a pattern of at most 1024 bytes; left out", .{ path, tag });
        return null;
    };
    var re = @import("regex/Regex.zig").compile(a, text, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            warn("{s}/plugin.json: runners.{s}.result_pattern: not a pattern swala reads ({t}); left out", .{ path, tag, e });
            return null;
        },
    };
    defer re.deinit(a);
    if (re.groupNamed("test") == null or re.groupNamed("status") == null) {
        warn("{s}/plugin.json: runners.{s}.result_pattern: no (?<test>...) and (?<status>...) groups; left out", .{ path, tag });
        return null;
    }
    return text;
}

/// A linter as the manifest gives it, checked: a formatter's name,
/// languages and command, `when` and a `pattern` that compiles with a
/// `line` group.
fn linterOf(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Linter {
    const f = try toolOf(a, path, "linters", i, v, &.{ "when", "pattern" }) orelse return null;
    var l: Linter = .{ .name = f.name, .languages = f.languages, .command = f.command, .pattern = "" };
    const o = v.object;
    if (o.get("when")) |w| {
        const ok = w == .string and for ([_][]const u8{ "open", "save", "both" }) |x| {
            if (std.mem.eql(u8, w.string, x)) break true;
        } else false;
        if (!ok) {
            warn("{s}/plugin.json: linters.{s}.when: not open, save or both; linter left out", .{ path, l.name });
            return null;
        }
        l.on_open = w.string[0] != 's';
        l.on_save = w.string[0] != 'o';
    }
    l.pattern = str(o, "pattern") orelse "";
    if (l.pattern.len == 0 or l.pattern.len > 1024) {
        warn("{s}/plugin.json: linters.{s}.pattern: no pattern; linter left out", .{ path, l.name });
        return null;
    }
    var re = @import("regex/Regex.zig").compile(a, l.pattern, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            warn("{s}/plugin.json: linters.{s}.pattern: not a pattern swala reads ({t}); linter left out", .{ path, l.name, e });
            return null;
        },
    };
    defer re.deinit(a);
    if (re.groupNamed("line") == null) {
        warn("{s}/plugin.json: linters.{s}.pattern: no (?<line>...) group; linter left out", .{ path, l.name });
        return null;
    }
    return l;
}

/// A formatter as the manifest gives it, checked: a name, the languages
/// it formats, and a command (a program on `PATH`, or `bin/<name>` in the
/// plugin's folder, made absolute).
fn formatterOf(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Formatter {
    return toolOf(a, path, "formatters", i, v, &.{});
}

/// A formatter's or linter's name, languages and command; keys in
/// `more` are the caller's.
fn toolOf(a: std.mem.Allocator, path: []const u8, kind: []const u8, i: usize, v: std.json.Value, comptime more: []const []const u8) error{OutOfMemory}!?Formatter {
    return toolNamed(a, path, kind, "name", i, v, more);
}

/// `toolOf` with its name under `key` (a debugger's `type`).
fn toolNamed(a: std.mem.Allocator, path: []const u8, kind: []const u8, comptime key: []const u8, i: usize, v: std.json.Value, comptime more: []const []const u8) error{OutOfMemory}!?Formatter {
    if (v != .object) {
        warn("{s}/plugin.json: {s}[{d}]: not an object; left out", .{ path, kind, i });
        return null;
    }
    const o = v.object;
    const name = str(o, key) orelse "";
    if (!validId(name)) {
        warn("{s}/plugin.json: {s}[{d}]: no " ++ key ++ " (a-z, 0-9 and -); left out", .{ path, kind, i });
        return null;
    }
    var f: Formatter = .{ .name = name, .languages = &.{}, .command = &.{} };
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "command") or std.mem.eql(u8, k, "languages")) {
            const list = config.Config.strings(a, e.value_ptr.*) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Bad => {
                    warn("{s}/plugin.json: {s}.{s}.{s}: not a list of strings within limits; left out", .{ path, kind, name, k });
                    return null;
                },
            };
            if (k[0] == 'c') f.command = list else f.languages = list;
        } else if (!known(k, &.{key}) and !known(k, more))
            warn("{s}/plugin.json: {s}.{s}.{s}: not a setting; left out", .{ path, kind, name, k });
    }
    for (f.languages) |l| if (!languageId(l)) {
        warn("{s}/plugin.json: {s}.{s}.languages: {s} isn't a language id; left out", .{ path, kind, name, l });
        return null;
    };
    if (f.command.len == 0 or f.languages.len == 0) {
        warn("{s}/plugin.json: {s}.{s}: no command or languages; left out", .{ path, kind, name });
        return null;
    }
    f.command = try programIn(a, path, kind, name, f.command) orelse return null;
    return f;
}

/// `command` (not empty) with its program checked: a name found on
/// `PATH`, or `bin/<name>` made absolute in the plugin's folder; else
/// null, warned.
fn programIn(a: std.mem.Allocator, path: []const u8, kind: []const u8, name: []const u8, command: []const []const u8) error{OutOfMemory}!?[]const []const u8 {
    const program = command[0];
    if (std.mem.startsWith(u8, program, "bin/")) {
        const base = program["bin/".len..];
        if (base.len == 0 or std.mem.indexOfScalar(u8, base, '/') != null or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
            warn("{s}/plugin.json: {s}.{s}.command: not a program in bin/; left out", .{ path, kind, name });
            return null;
        }
        const cmd = try a.dupe([]const u8, command);
        cmd[0] = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, program });
        return cmd;
    }
    if (program.len == 0 or std.mem.indexOfScalar(u8, program, '/') != null) {
        warn("{s}/plugin.json: {s}.{s}.command: neither a program's name nor bin/<name>; left out", .{ path, kind, name });
        return null;
    }
    return command;
}

/// A composer as the manifest gives it, checked: a `validId` name and a
/// command (as a formatter's), then its own keys, a bad one of those
/// left out alone. `default` only from a distribution's plugin.
fn composerOf(a: std.mem.Allocator, path: []const u8, source: Source, i: usize, v: std.json.Value) error{OutOfMemory}!?Composer {
    if (v != .object) {
        warn("{s}/plugin.json: composers[{d}]: not an object; left out", .{ path, i });
        return null;
    }
    const o = v.object;
    const name = str(o, "name") orelse "";
    if (!validId(name)) {
        warn("{s}/plugin.json: composers[{d}]: no name (a-z, 0-9 and -); left out", .{ path, i });
        return null;
    }
    const command = if (o.get("command")) |c| config.Config.strings(a, c) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Bad => &.{},
    } else &.{};
    if (command.len == 0) {
        warn("{s}/plugin.json: composers.{s}: no command (a list of strings); left out", .{ path, name });
        return null;
    }
    var c: Composer = .{ .name = name, .command = try programIn(a, path, "composers", name, command) orelse return null };
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const t = e.value_ptr.*;
        if (std.mem.eql(u8, k, "title") or std.mem.eql(u8, k, "install_hint")) {
            if (t == .string and t.string.len <= max_install_hint and oneLine(t.string)) {
                if (k[0] == 't') c.title = t.string else c.install_hint = t.string;
            } else warn("{s}/plugin.json: composers.{s}.{s}: not one line of text up to {d} bytes; left out", .{ path, name, k, max_install_hint });
        } else if (std.mem.eql(u8, k, "runtime")) {
            c.runtime = if (t == .string) @import("lsp/runtime.zig").Kind.parse(t.string) else null;
            if (c.runtime == .java) c.runtime = null; // #604: servers only
            if (c.runtime == null) warn("{s}/plugin.json: composers.{s}.runtime: not a runtime swala knows for composers (node); left out", .{ path, name });
        } else if (std.mem.eql(u8, k, "default")) {
            if (t != .bool) {
                warn("{s}/plugin.json: composers.{s}.default: not true or false; left out", .{ path, name });
            } else if (t.bool and source != .distribution) {
                warn("{s}/plugin.json: composers.{s}.default: only a plugin swala ships may be the default; left out", .{ path, name });
            } else c.default = t.bool;
        } else if (!known(k, &.{ "name", "command" }))
            warn("{s}/plugin.json: composers.{s}.{s}: not a setting; left out", .{ path, name, k });
    }
    return c;
}

/// This system's entry of a server's `download`, checked: an `https://`
/// URL, a SHA-256 in hex, a size within `download.max_size`, a known
/// format and, for an archive, the program's relative path in it. Other
/// systems' entries are passed over; a bad one is warned of and left out
/// (the server stays, as found on `PATH` or in `bin/`).
fn downloadOf(a: std.mem.Allocator, path: []const u8, name: []const u8, v: std.json.Value) error{OutOfMemory}!?Download {
    // This system's key now (#580): a musl system takes only a `-musl`
    // entry; none there, no download, and the install hint is said.
    var key_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&key_buf) orelse return null;
    if (v != .object) {
        warn("{s}/plugin.json: language_servers.{s}.download: not an object; left out", .{ path, name });
        return null;
    }
    const t = v.object.get(sys) orelse return null;
    const bad = "{s}/plugin.json: language_servers.{s}.download.{s}: {s}; left out";
    if (t != .object) {
        warn(bad, .{ path, name, sys, "not an object" });
        return null;
    }
    const o = t.object;
    const url = str(o, "url") orelse "";
    if (!std.mem.startsWith(u8, url, "https://") or url.len > 2048 or !oneLine(url)) {
        warn(bad, .{ path, name, sys, "url isn't an https:// URL" });
        return null;
    }
    var sha: [32]u8 = undefined;
    const hex = str(o, "sha256") orelse "";
    if (hex.len != 64 or (std.fmt.hexToBytes(&sha, hex) catch null) == null) {
        warn(bad, .{ path, name, sys, "sha256 isn't 64 hex digits" });
        return null;
    }
    const size = o.get("size") orelse .null;
    if (size != .integer or size.integer < 1 or size.integer > @import("lsp/download.zig").max_size) {
        warn(bad, .{ path, name, sys, "size isn't a number of bytes up to 512 MiB" });
        return null;
    }
    const format = formatOf(str(o, "format") orelse "") orelse {
        warn(bad, .{ path, name, sys, "format isn't gz, tar.gz, tar.xz, zip or none" });
        return null;
    };
    const program = str(o, "program") orelse "";
    if (!programFits(format, program)) {
        warn(bad, .{ path, name, sys, "program isn't a relative path in the archive" });
        return null;
    }
    // #359: the package unpacked whole, and packages with it.
    var whole = false;
    if (o.get("unpack")) |u| {
        if (u != .string or !std.mem.eql(u8, u.string, "all")) {
            warn(bad, .{ path, name, sys, "unpack isn't \"all\"" });
            return null;
        }
        if (format != .tar_gz and format != .zip) {
            warn(bad, .{ path, name, sys, "unpack \"all\" takes a tar.gz or a zip" });
            return null;
        }
        whole = true;
    }
    var with: []const @import("lsp/download.zig").Package = &.{};
    if (o.get("with")) |w| {
        const max_with = @import("lsp/download.zig").max_with;
        if (w != .array or w.array.items.len > max_with) {
            warn(bad, .{ path, name, sys, "with isn't a list of up to 4 packages" });
            return null;
        }
        const list = try a.alloc(@import("lsp/download.zig").Package, w.array.items.len);
        for (w.array.items, list) |item, *out| {
            out.* = packageOf(item) orelse {
                warn(bad, .{ path, name, sys, "a package in with isn't { name (a-z, 0-9, -, _, .), an https:// url, sha256, size }" });
                return null;
            };
        }
        with = list;
    }
    // #603: the version it pins, leading its install folder's name.
    var version: []const u8 = "";
    if (o.get("version")) |vv| {
        if (vv != .string or !@import("lsp/installs.zig").validVersion(vv.string)) {
            warn(bad, .{ path, name, sys, "version isn't 1 to 40 of A-Z, a-z, 0-9, ., _, +, - (not starting with .)" });
            return null;
        }
        version = vv.string;
    }
    // #633: this system's values for `${download.<name>}`.
    var vars: []const @import("lsp/download.zig").Var = &.{};
    if (o.get("vars")) |vv| {
        const dl = @import("lsp/download.zig");
        const why = "vars isn't an object of up to 8 names (a-z, 0-9, _) and one-line strings";
        if (vv != .object or vv.object.count() > dl.max_vars) {
            warn(bad, .{ path, name, sys, why });
            return null;
        }
        const list = try a.alloc(dl.Var, vv.object.count());
        var it = vv.object.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) {
            const k = e.key_ptr.*;
            const ok_name = k.len > 0 and k.len <= 32 and for (k) |c| {
                if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') break false;
            } else true;
            if (!ok_name or e.value_ptr.* != .string or e.value_ptr.string.len > 256 or !oneLine(e.value_ptr.string)) {
                warn(bad, .{ path, name, sys, why });
                return null;
            }
            list[i] = .{ .name = k, .value = e.value_ptr.string };
        }
        vars = list;
    }
    return .{ .url = url, .sha256 = sha, .size = @intCast(size.integer), .format = format, .program = program, .whole = whole, .with = with, .version = version, .vars = vars };
}

/// A download's `format` by its name.
fn formatOf(f: []const u8) ?@import("lsp/download.zig").Format {
    const formats = [_]struct { []const u8, @import("lsp/download.zig").Format }{ .{ "gz", .gz }, .{ "tar.gz", .tar_gz }, .{ "tar.xz", .tar_xz }, .{ "zip", .zip }, .{ "none", .none } };
    for (formats) |x| if (std.mem.eql(u8, x[0], f)) return x[1];
    return null;
}

/// An archive's `program`: a relative path in it, no `.` or `..`.
fn programFits(format: @import("lsp/download.zig").Format, program: []const u8) bool {
    if (format != .tar_gz and format != .tar_xz and format != .zip) return true;
    var parts = std.mem.splitScalar(u8, program, '/');
    return program.len > 0 and program.len <= 1024 and while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..") or !oneLine(p)) break false;
    } else true;
}

/// A server's `catalog` (#611): the placeholder download its answer
/// fills, or null (warned, naming what's wrong).
fn catalogOf(a: std.mem.Allocator, path: []const u8, name: []const u8, value: std.json.Value) error{OutOfMemory}!?Download {
    const cat = @import("lsp/catalog.zig");
    const v = value;
    // A name (the old `"zigtools"` too, #622): what it stands for is the
    // plugin's to write out.
    if (v == .string) {
        warn("{s}/plugin.json: language_servers.{s}.catalog: not a catalog object (write it out, docs/plugins.md); left out", .{ path, name });
        return null;
    }
    const bad = "{s}/plugin.json: language_servers.{s}.catalog: {s}; left out";
    if (v != .object) {
        warn(bad, .{ path, name, "not an object" });
        return null;
    }
    const o = v.object;
    for (o.keys()) |k| if (!known(k, &.{ "ask", "url", "build", "minisign", "signature_url", "format", "program" }))
        warn("{s}/plugin.json: language_servers.{s}.catalog.{s}: not a setting; left out", .{ path, name, k });
    var ask: []const []const u8 = &.{};
    if (o.get("ask")) |x| {
        if (x != .array or x.array.items.len == 0) {
            warn(bad, .{ path, name, "ask isn't a list of program and arguments" });
            return null;
        }
        const list = try a.alloc([]const u8, x.array.items.len);
        for (list, x.array.items) |*out, item| out.* = if (item == .string) item.string else "";
        ask = list;
    }
    const b = o.get("build") orelse .null;
    if (b != .object) {
        warn(bad, .{ path, name, "build isn't an object of url, sha256 and size pointers" });
        return null;
    }
    const key = minisign.PublicKey.parse(str(o, "minisign") orelse "") catch {
        warn(bad, .{ path, name, "minisign isn't a minisign public key" });
        return null;
    };
    const c: cat.Catalog = .{
        .ask = ask,
        .url = str(o, "url") orelse "",
        .build = .{
            .url = str(b.object, "url") orelse "",
            .sha256 = str(b.object, "sha256") orelse "",
            .size = str(b.object, "size") orelse "",
            .version = str(b.object, "version") orelse "",
            .message = str(b.object, "message") orelse "",
        },
        .key = key,
        .signature_url = str(o, "signature_url") orelse "${url}.minisig",
    };
    if (cat.refusal(&c)) |why| {
        warn(bad, .{ path, name, why });
        return null;
    }
    const format = formatOf(str(o, "format") orelse "") orelse {
        warn(bad, .{ path, name, "format isn't gz, tar.gz, tar.xz, zip or none" });
        return null;
    };
    const program = str(o, "program") orelse "";
    if (!programFits(format, program)) {
        warn(bad, .{ path, name, "program isn't a relative path in the archive" });
        return null;
    }
    return .{ .url = "", .sha256 = @splat(0), .size = 0, .format = format, .program = program, .catalog = c };
}

/// One of a download's `with` (#359), checked; null when it isn't one.
fn packageOf(v: std.json.Value) ?@import("lsp/download.zig").Package {
    if (v != .object) return null;
    const o = v.object;
    const name = str(o, "name") orelse return null;
    if (name.len == 0 or name.len > 64 or name[0] == '.') return null;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_' and c != '.') return null;
    const url = str(o, "url") orelse return null;
    if (!std.mem.startsWith(u8, url, "https://") or url.len > 2048 or !oneLine(url)) return null;
    var sha: [32]u8 = undefined;
    const hex = str(o, "sha256") orelse return null;
    if (hex.len != 64 or (std.fmt.hexToBytes(&sha, hex) catch null) == null) return null;
    const size = o.get("size") orelse return null;
    if (size != .integer or size.integer < 1 or size.integer > @import("lsp/download.zig").max_size) return null;
    return .{ .name = name, .url = url, .sha256 = sha, .size = @intCast(size.integer) };
}

fn grammar(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Grammar {
    if (v != .object) {
        warn("{s}/plugin.json: grammars[{d}]: not an object; left out", .{ path, i });
        return null;
    }
    const o = v.object;
    const name = str(o, "name") orelse "";
    if (!validId(name)) {
        warn("{s}/plugin.json: grammars[{d}]: no name (a-z, 0-9 and -); left out", .{ path, i });
        return null;
    }
    const l = try a.create(languages.Language);
    l.* = .{ .names = &.{}, .extensions = &.{}, .highlights = "", .injections = "" };
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(a, name);
    var g: Grammar = .{ .language = l, .highlights = "" };
    var symbol: []const u8 = "";
    // What only a tree-sitter grammar uses: none of it without highlights.
    const needs_grammar = o.get("symbol") != null or o.get("injections") != null or o.get("runnables") != null or o.get("source") != null;
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const val = e.value_ptr.*;
        const bad = blk: {
            if (std.mem.eql(u8, k, "names")) {
                for (try stringsOf(a, path, k, val, max_tags, validId)) |n| try names.append(a, n);
            } else if (std.mem.eql(u8, k, "file_types")) {
                l.extensions = try stringsOf(a, path, k, val, max_file_types, extensionOk);
                if (val == .array and l.extensions.len != val.array.items.len) break :blk true;
            } else if (std.mem.eql(u8, k, "files")) {
                l.files = try stringsOf(a, path, k, val, max_file_types, fileNameOk);
                if (val == .array and l.files.len != val.array.items.len) break :blk true;
            } else if (std.mem.eql(u8, k, "symbol")) {
                symbol = if (val == .string and symbolOk(val.string)) val.string else break :blk true;
            } else if (std.mem.eql(u8, k, "highlights")) {
                g.highlights = try inside(a, path, val) orelse break :blk true;
            } else if (std.mem.eql(u8, k, "injections")) {
                g.injections = try inside(a, path, val) orelse break :blk true;
            } else if (std.mem.eql(u8, k, "runnables")) {
                g.runnables = try inside(a, path, val) orelse break :blk true;
            } else if (std.mem.eql(u8, k, "later_wins")) {
                l.later_wins = if (val == .bool) val.bool else break :blk true;
            } else if (std.mem.eql(u8, k, "source")) {
                // Where the plugins repo builds it from (#97): swala
                // itself doesn't use it.
                if (!try sourceOk(a, val)) break :blk true;
            } else if (std.mem.eql(u8, k, "lexer")) {
                l.lexer = try lexerRules(a, val) orelse break :blk true;
            } else if (!std.mem.eql(u8, k, "name")) warn("{s}/plugin.json: grammars.{s}.{s}: not a setting; left out", .{ path, name, k });
            break :blk false;
        };
        if (bad) {
            warn("{s}/plugin.json: grammars.{s}.{s}: not what it should be; grammar left out", .{ path, name, k });
            return null;
        }
    }
    l.names = names.items;
    if (g.highlights.len == 0) {
        // Lexer rules alone (#210): no library, no queries.
        if (o.get("lexer") != null and !needs_grammar) return g;
        warn("{s}/plugin.json: grammars.{s}: no highlights query (or lexer rules alone); grammar left out", .{ path, name });
        return null;
    }
    const lib = try a.create(languages.Library);
    const sym = if (symbol.len > 0) try a.dupeSentinel(u8, symbol, 0) else blk: {
        const z = try std.fmt.allocPrintSentinel(a, "tree_sitter_{s}", .{name}, 0);
        std.mem.replaceScalar(u8, z, '-', '_');
        break :blk z;
    };
    lib.* = .{ .path = try std.fmt.allocPrint(a, "{s}/grammars/{s}/{t}-{t}{s}", .{ path, name, builtin.cpu.arch, builtin.os.tag, builtin.os.tag.dynamicLibSuffix() }), .symbol = sym };
    l.library = lib;
    return g;
}

/// A path inside the plugin's folder (`queries/h.scm`), made absolute;
/// null when it isn't one.
fn inside(a: std.mem.Allocator, root: []const u8, v: std.json.Value) error{OutOfMemory}!?[]const u8 {
    if (v != .string) return null;
    const rel = v.string;
    if (rel.len == 0 or rel.len > 256 or rel[0] == '/' or std.mem.indexOfAny(u8, rel, "\\\x00") != null) return null;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    return try std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel });
}

/// `{ "repository": "https://…", "rev": "<40 hex>", "path": "src" }`.
fn sourceOk(a: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!bool {
    if (v != .object) return false;
    var it = v.object.iterator();
    while (it.next()) |e| {
        const val = e.value_ptr.*;
        if (val != .string) return false;
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "repository")) {
            if (!std.mem.startsWith(u8, val.string, "https://") or val.string.len > 256 or !printable(val.string)) return false;
        } else if (std.mem.eql(u8, k, "rev")) {
            if (val.string.len != 40) return false;
            for (val.string) |ch| if (!std.ascii.isHex(ch) or std.ascii.isUpper(ch)) return false;
        } else if (std.mem.eql(u8, k, "path")) {
            if (try inside(a, "", val) == null) return false;
        } else return false;
    }
    return v.object.get("repository") != null and v.object.get("rev") != null;
}

fn lexerRules(a: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!?lexer.Rules {
    if (v != .object) return null;
    var r: lexer.Rules = .{};
    var interpolate: []const std.json.Value = &.{};
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (std.mem.eql(u8, k, "numbers")) {
            r.numbers = if (val == .bool) val.bool else return null;
        } else if (std.mem.eql(u8, k, "line_comments")) {
            if (val != .array or val.array.items.len > 4) return null;
            const out = try a.alloc([]const u8, val.array.items.len);
            for (out, val.array.items) |*o, item| o.* = if (item == .string and item.string.len > 0 and item.string.len <= 8 and printable(item.string)) item.string else return null;
            r.line_comments = out;
        } else if (std.mem.eql(u8, k, "block_comments")) {
            // #557: an opening and a closing marker.
            if (val != .array or val.array.items.len != 2) return null;
            for (val.array.items) |item| if (item != .string or item.string.len == 0 or item.string.len > 8 or !printable(item.string)) return null;
            r.block_comments = .{ val.array.items[0].string, val.array.items[1].string };
        } else if (std.mem.eql(u8, k, "quotes")) {
            if (val != .array or val.array.items.len > 4) return null;
            const out = try a.alloc(lexer.Rules.Quote, val.array.items.len);
            for (out, val.array.items) |*o, item| o.* = if (item == .string and item.string.len == 1 and printable(item.string)) .{ .char = item.string[0] } else return null;
            r.quotes = out;
        } else if (std.mem.eql(u8, k, "interpolate")) {
            if (val != .array or val.array.items.len > 4) return null;
            interpolate = val.array.items;
        } else if (std.mem.eql(u8, k, "keywords")) {
            if (val != .array or val.array.items.len > 64) return null;
            const out = try a.alloc([]const u8, val.array.items.len);
            for (out, val.array.items) |*o, item| o.* = if (item == .string and item.string.len > 0 and item.string.len <= 32 and printable(item.string)) item.string else return null;
            r.keywords = out;
        } else if (std.mem.eql(u8, k, "key_value")) {
            r.key_value = if (val == .string and val.string.len == 1 and printable(val.string)) val.string[0] else return null;
        } else if (std.mem.eql(u8, k, "conceal")) {
            // What to hide until shown (#220): a key's value.
            r.conceal = if (val == .string and std.mem.eql(u8, val.string, "values")) true else return null;
        } else if (std.mem.eql(u8, k, "variables")) {
            r.variables = if (val == .string and val.string.len == 1 and printable(val.string)) val.string[0] else return null;
        } else return null;
    }
    if (r.conceal and r.key_value == null) return null;
    // Each a quote the rules have.
    for (interpolate) |item| {
        if (item != .string or item.string.len != 1) return null;
        const q = for (r.quotes) |*q| {
            if (q.char == item.string[0]) break @constCast(q);
        } else return null;
        q.interpolate = true;
    }
    return r;
}

fn printable(s: []const u8) bool {
    for (s) |ch| if (ch <= ' ' or ch >= 0x7f) return false;
    return true;
}

fn extensionOk(s: []const u8) bool {
    return s.len >= 2 and s.len <= 32 and s[0] == '.' and printable(s) and std.mem.indexOfAny(u8, s, "/\\") == null;
}

/// A file name, or a prefix and a `*` (`.env.*`).
fn fileNameOk(s: []const u8) bool {
    const star = std.mem.indexOfScalar(u8, s, '*');
    if (star) |i| if (i == 0 or i != s.len - 1) return false;
    return s.len > 0 and s.len <= 64 and printable(s) and std.mem.indexOfAny(u8, s, "/\\") == null and !std.mem.eql(u8, s, ".") and !std.mem.eql(u8, s, "..");
}

fn symbolOk(s: []const u8) bool {
    if (s.len == 0 or s.len > max_id or std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn mib(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / (1024 * 1024);
}

/// Warns when the plugin folder `dir` is more than an install takes
/// (#318): more than `plugin_archive.max_entries` files and folders
/// below it, or a tar of it (headers, padding and GNU long names
/// counted, as `tools/package.sh` makes it) past `max_unpacked`, the
/// limit on what an install decompresses. A file that can't be read
/// is warned of too.
fn installable(a: std.mem.Allocator, io: Io, dir: []const u8) error{OutOfMemory}!void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |e| {
        warn("{s}: {t}", .{ dir, e });
        return;
    };
    defer d.close(io);
    var w = try d.walk(a);
    defer w.deinit();
    const block = 512;
    const top = std.fs.path.basename(dir).len + 1; // "<id>/"
    // The top folder's header, and the two blocks ending the archive.
    var tar: u64 = block + 2 * block;
    var entries: usize = 0;
    while (w.next(io) catch |e| {
        warn("{s}: {t}", .{ dir, e });
        return;
    }) |e| {
        entries += 1;
        tar += block;
        // A name past 100 bytes: GNU tar's long name entry before it.
        const name_len = top + e.path.len + @intFromBool(e.kind == .directory);
        if (name_len > 100) tar += block + std.mem.alignForward(u64, name_len + 1, block);
        if (e.kind != .file) continue;
        const st = e.dir.statFile(io, e.basename, .{ .follow_symlinks = false }) catch |err| {
            warn("{s}/{s}: {t}; its size not known", .{ dir, e.path, err });
            continue;
        };
        tar += std.mem.alignForward(u64, st.size, block);
    }
    // GNU tar writes whole records of 20 blocks.
    const record = 20 * block;
    tar = (tar + record - 1) / record * record;
    // The top folder isn't counted (`plugin_archive.untar`).
    if (entries > plugin_archive.max_entries) warn("{s}: {d} files and folders, over the {d} an install takes", .{ dir, entries, plugin_archive.max_entries });
    if (tar > plugin_archive.max_unpacked) warn("{s}: {d:.1} MiB as a tar, over the {d} MiB an install unpacks", .{ dir, mib(tar), plugin_archive.max_unpacked >> 20 });
}

/// The targets the plugins repo builds grammars for (#97): a grammar
/// plugin ships a library for each.
pub const targets = [_][]const u8{ "x86_64-linux", "aarch64-linux" };

/// Checks the plugin in folder `path` as swala reads it, and as the
/// plugins repo takes it (#97): every problem warned of with its place,
/// and counted. Beyond what reading it warns of: no authors or tags; a
/// grammar without its library for one of `need` (`<arch>-<os>`), or
/// whose library for this system won't load or whose queries don't
/// compile.
///
/// It loads that library: native code that runs as it loads. Check only
/// plugins you'd install, or somewhere with nothing to lose (the plugins
/// repo's CI: a read-only token, no secrets).
pub fn check(gpa: std.mem.Allocator, io: Io, path: []const u8, swala_version: []const u8, need: []const []const u8, source: Source) error{OutOfMemory}!usize {
    const before = problems;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // The folder's own name, however it's spelled (`.`, `rust/.`).
    const dir = Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            warn("{s}: {t}", .{ path, e });
            return problems - before;
        },
    };
    const manifest = try std.fmt.allocPrint(a, "{s}/plugin.json", .{dir});
    const text = try readFile(a, io, manifest, max_manifest) orelse return problems - before;
    // Read as `source`'s (#513): a user's for the plugins repo, so a
    // composer's `default` is a problem; `--shipped`, swala's own.
    var p = try parse(a, text, std.fs.path.basename(dir), dir, source, swala_version) orelse return problems - before;
    p.grammars = try readQueries(a, io, p.grammars);
    try installable(a, io, dir);
    if (p.authors.len == 0) warn("{s}: authors: none; the plugins repo needs one at least", .{manifest});
    if (p.tags.len == 0) warn("{s}: tags: none; the plugins repo needs one at least", .{manifest});
    // #360: its icon, read as the Plugins view would.
    if (p.icon.len > 0) {
        var icon = plugin_icon.load(gpa, io, p.path, p.icon) catch |e| blk: {
            warn("{s}: icon: {s}", .{ manifest, switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => "over 64 KiB, or a PNG over 256×256",
                error.NotAnImage => "not an SVG or PNG swala can draw (no text, masks, filters, gradients or images in an SVG)",
                error.Unreadable => "can't be read, or isn't a regular file in the plugin's folder (a link on its way is refused)",
            } });
            break :blk null;
        };
        if (icon) |*l| l.deinit(gpa);
    }
    if (p.code) |c| if (try moduleOf(a, io, c)) |bytes| {
        var why: []const u8 = "";
        if (code_plugin.load(gpa, bytes, &why)) |m| {
            var mod = m;
            mod.deinit();
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => warn("{s}: not a plugin's code: {s}", .{ c.module, why }),
        }
    };
    for (p.grammars) |g| {
        const l = g.language;
        const name = l.names[0];
        if (l.library == null) continue; // lexer rules alone (#210)
        for (need) |t| {
            const os = std.meta.stringToEnum(std.Target.Os.Tag, t[(std.mem.indexOfScalar(u8, t, '-') orelse 0) + 1 ..]) orelse .linux;
            const lib = try std.fmt.allocPrint(a, "{s}/grammars/{s}/{s}{s}", .{ dir, name, t, os.dynamicLibSuffix() });
            const st = Io.Dir.cwd().statFile(io, lib, .{}) catch {
                warn("{s}: grammar {s}: no library for {s}", .{ lib, name, t });
                continue;
            };
            // Within the budget (#318).
            if (st.size > max_library) warn("{s}: grammar {s}: {d:.1} MiB, over swala's {d} MiB for a grammar's library", .{ lib, name, mib(st.size), max_library >> 20 });
        }
        // This system's library, whatever the repo builds. A build that
        // loads none (Windows, a static musl build) can't check it: a
        // problem, so a check there is never taken for a pass (review of
        // #354).
        const host = try std.fmt.allocPrint(a, "{t}-{t}", .{ builtin.cpu.arch, builtin.os.tag });
        if (!languages.Library.loads_grammars) {
            warn("{s}: grammar {s}: this swala can't load grammar libraries (Windows, or a static build), so its library and queries weren't checked: check it with a release build", .{ manifest, name });
            continue;
        }
        if (l.tsLanguage() == null) {
            warn("{s}: grammar {s}: its library for {s} won't load", .{ manifest, name, host });
            continue;
        }
        var h = highlight.Highlighter.of(gpa, l, &ColorTheme.dark) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                warn("{s}: grammar {s}: its queries: {t}", .{ manifest, name, e });
                continue;
            },
        };
        defer h.deinit();
        if (h.disabled > 0) warn("{s}: grammar {s}: {d} query pattern(s) left out (above)", .{ manifest, name, h.disabled });
    }
    return problems - before;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Whether `version` is in `range`: comparators (`>=`, `>`, `<=`, `<`,
/// `=`, each with a whole version) one space apart, all to hold. Null:
/// `range` isn't one (`^1.2`, empty).
pub fn fits(range: []const u8, version: []const u8) ?bool {
    const v = std.SemanticVersion.parse(version) catch return null;
    if (range.len == 0) return null;
    var all = true;
    var it = std.mem.splitScalar(u8, range, ' ');
    while (it.next()) |c| {
        const ops = [_][]const u8{ ">=", "<=", ">", "<", "=" };
        const op = for (ops) |op| {
            if (std.mem.startsWith(u8, c, op)) break op;
        } else return null;
        const w = std.SemanticVersion.parse(c[op.len..]) catch return null;
        const order = v.order(w);
        const holds = switch (op[0]) {
            '>' => order == .gt or (op.len == 2 and order == .eq),
            '<' => order == .lt or (op.len == 2 and order == .eq),
            else => order == .eq,
        };
        all = all and holds;
    }
    return all;
}

/// A plugin's or a server's name: `[a-z0-9][a-z0-9-]*`, up to `max_id`.
/// Text a path can hold: valid UTF-8, spaces too, no control characters.
fn pathText(s: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |ch| if (ch < ' ' or ch == 0x7f) return false;
    return true;
}

pub fn validId(s: []const u8) bool {
    if (s.len == 0 or s.len > max_id or s[0] == '-') return false;
    for (s) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    return true;
}

fn languageId(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| if (ch <= ' ' or ch >= 0x7f or ch == '"' or ch == '\\') return false;
    return true;
}

/// The strings of `v` that `ok` takes, up to `max`; the rest warned of.
fn stringsOf(a: std.mem.Allocator, path: []const u8, key: []const u8, v: std.json.Value, max: usize, ok: fn ([]const u8) bool) error{OutOfMemory}![]const []const u8 {
    if (v != .array) {
        warn("{s}/plugin.json: {s}: not a list; left out", .{ path, key });
        return &.{};
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (out.items.len == max) {
            warn("{s}/plugin.json: {s}: over {d}; the rest left out", .{ path, key, max });
            break;
        }
        if (item == .string and ok(item.string)) try out.append(a, item.string) else warn("{s}/plugin.json: {s}: an entry that isn't one; left out", .{ path, key });
    }
    return out.items;
}

fn authorOk(s: []const u8) bool {
    return s.len > 0 and s.len <= max_author and shown(s);
}

/// A description's length limit, in bytes.
pub const max_description = 512;

fn lineOk(s: []const u8) bool {
    return s.len <= max_description and shown(s);
}

/// `s` is text that draws as it reads: UTF-8 without controls (C0, DEL,
/// C1), format characters (bidi controls, zero-width ones) or line and
/// paragraph separators, so a name or line can't pass for another.
pub fn shown(s: []const u8) bool {
    var it = (std.unicode.Utf8View.init(s) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (zui.text.category.of(cp)) {
        .cc, .cf, .zl, .zp, .cs, .cn => return false,
        else => {},
    };
    return true;
}

test "text a plugin shows: no controls, bidi or invisible characters" {
    try testing.expect(shown("Rust: rust-analyzer, ünïcode ✓"));
    for ([_][]const u8{ "a\x07b", "a\x7fb", "a\u{85}b", "a\u{202e}b", "a\u{200b}b", "a\u{2066}b", "a\u{feff}b", "a\u{2028}b", "a\xffb" }) |bad|
        try testing.expect(!shown(bad));
}

fn tagOk(s: []const u8) bool {
    return s.len <= max_tag and validId(s);
}

fn str(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn known(k: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |l| if (std.mem.eql(u8, k, l)) return true;
    return false;
}

fn refuse(path: []const u8, why: []const u8) ?Plugin {
    warn("{s}/plugin.json: {s}; plugin left out", .{ path, why });
    return null;
}

/// The plugins found, sorted by id; strings in its arena.
pub const Set = struct {
    arena: std.heap.ArenaAllocator,
    plugins: []const Plugin = &.{},

    /// Frees every plugin and its strings.
    pub fn deinit(s: *Set) void {
        s.arena.deinit();
    }

    /// The plugin with `id`, if found; it lives as long as the set.
    pub fn get(s: *const Set, id: []const u8) ?*const Plugin {
        for (s.plugins) |*p| if (std.mem.eql(u8, p.id, id)) return p;
        return null;
    }
};

/// At most this many plugins are read.
pub const max_plugins = 256;

/// The plugins in the user's folder (`$XDG_DATA_HOME/swala/plugins`, else
/// `~/.local/share/swala/plugins`) and a distribution's (`swala/plugins`
/// in each of `$XDG_DATA_DIRS`), for this swala (`swala_version`). The
/// same id twice: the user's, else the first data dir's. Folders that
/// are links, start with a dot or hold no readable manifest are skipped.
pub fn scan(gpa: std.mem.Allocator, io: Io, places: layers.Places, swala_version: []const u8) error{OutOfMemory}!Set {
    var set: Set = .{ .arena = .init(gpa) };
    errdefer set.deinit();
    const a = set.arena.allocator();
    var found: std.ArrayList(Plugin) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    for (try roots(a, places)) |r| {
        const root = r.path;
        const source = r.source;
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |e| {
            if (e != error.FileNotFound) log.info("{s}: {t}; no plugins from there", .{ root, e });
            continue;
        };
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch |e| {
            log.info("{s}: {t}; the rest of its plugins left out", .{ root, e });
            break;
        }) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            if (e.kind == .sym_link) {
                warn("{s}/{s}: a link; plugins must be folders of their own, left out", .{ root, e.name });
                continue;
            }
            if (e.kind != .directory) continue;
            if (seen.contains(e.name)) {
                log.info("{s}/{s}: another copy is used", .{ root, e.name });
                continue;
            }
            if (found.items.len == max_plugins) {
                warn("{s}: over {d} plugins; the rest left out", .{ root, max_plugins });
                break;
            }
            const id = try a.dupe(u8, e.name);
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, id });
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const manifest = std.fmt.bufPrint(&name_buf, "{s}/plugin.json", .{id}) catch continue;
            // A regular file only: opening a FIFO would wait for a writer.
            const st = dir.statFile(io, manifest, .{}) catch |err| {
                warn("{s}/plugin.json: {t}; plugin left out", .{ path, err });
                continue;
            };
            if (st.kind != .file) {
                warn("{s}/plugin.json: not a regular file; plugin left out", .{path});
                continue;
            }
            const text = dir.readFileAlloc(io, manifest, a, .limited(max_manifest)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    warn("{s}/plugin.json: {t}; plugin left out", .{ path, err });
                    continue;
                },
            };
            var p = try parse(a, text, id, path, source, swala_version) orelse continue;
            p.grammars = try readQueries(a, io, p.grammars);
            p.language_servers = try ownHomes(a, io, p, places);
            try seen.put(a, id, {});
            try found.append(a, p);
        }
    }
    std.mem.sort(Plugin, found.items, {}, struct {
        fn less(_: void, x: Plugin, y: Plugin) bool {
            return std.mem.order(u8, x.id, y.id) == .lt;
        }
    }.less);
    set.plugins = found.items;
    return set;
}

/// Each grammar with its queries read; one whose highlights can't be
/// read left out, warned. A missing injections file: nothing embedded.
fn readQueries(a: std.mem.Allocator, io: Io, grammars: []const Grammar) error{OutOfMemory}![]const Grammar {
    var out: std.ArrayList(Grammar) = .empty;
    for (grammars) |g| {
        // Lexer rules alone have none.
        if (g.highlights.len > 0) g.language.highlights = try readQuery(a, io, g.highlights) orelse continue;
        if (g.injections) |i| g.language.injections = try readQuery(a, io, i) orelse "";
        if (g.runnables) |r| g.language.runnables = try readQuery(a, io, r) orelse "";
        try out.append(a, g);
    }
    return out.items;
}

fn moduleOf(a: std.mem.Allocator, io: Io, c: Code) error{OutOfMemory}!?[]const u8 {
    var why: []const u8 = "";
    return readModule(a, io, c.module, c.module_from, &why) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        warn("{s}: {s}; left out", .{ c.module, why });
        return null;
    };
}

/// A plugin's module, read whole: a regular file within `max_module`
/// bytes, at `path`, whose part from `from` on lies inside the plugin's
/// folder: no link on it, so nothing leads out. Why not, in `why`.
pub fn readModule(gpa: std.mem.Allocator, io: Io, path: []const u8, from: usize, why: *[]const u8) ![]u8 {
    try regularInside(io, path, from, why);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_module)) catch |e| {
        why.* = @errorName(e);
        return e;
    };
}

/// Whether `path`, from byte `from` (past its plugin's folder), is a
/// regular file reached through folders only: a link on the way (it may
/// lead out of the folder) or a FIFO (opening it would wait) refused.
pub fn regularInside(io: Io, path: []const u8, from: usize, why: *[]const u8) !void {
    // Each folder on the way, then the file, as itself: a link is refused.
    var end = from;
    while (true) {
        const next = std.mem.indexOfScalarPos(u8, path, end, '/');
        const part = path[0 .. next orelse path.len];
        const st = Io.Dir.cwd().statFile(io, part, .{ .follow_symlinks = false }) catch |e| {
            why.* = @errorName(e);
            return e;
        };
        if (st.kind == .sym_link) {
            why.* = "a link on its path: it may lead out of the plugin's folder";
            return error.NotInside;
        }
        if (next) |n| {
            if (st.kind != .directory) {
                why.* = "not a folder on its path";
                return error.NotAFile;
            }
            end = n + 1;
        } else {
            if (st.kind != .file) {
                why.* = "not a regular file";
                return error.NotAFile;
            }
            break;
        }
    }
}

fn readQuery(a: std.mem.Allocator, io: Io, path: []const u8) error{OutOfMemory}!?[]const u8 {
    return readFile(a, io, path, max_query);
}

fn readFile(a: std.mem.Allocator, io: Io, path: []const u8, max: usize) error{OutOfMemory}!?[]const u8 {
    // A regular file only: opening a FIFO would wait for a writer.
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch |e| {
        warn("{s}: {t}; left out", .{ path, e });
        return null;
    };
    if (st.kind != .file) {
        warn("{s}: not a regular file; left out", .{path});
        return null;
    }
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            warn("{s}: {t}; left out", .{ path, e });
            return null;
        },
    };
}

/// The user's plugins folder: `$XDG_DATA_HOME/swala/plugins`, else
/// `~/.local/share/swala/plugins`; null without either (or too long).
/// A folder plugins are found in, and whose they are.
pub const Root = struct { path: []const u8, source: Source };

/// The folders `scan` reads, the user's first, in `a` (#275: watched for
/// plugins installed while swala runs).
pub fn roots(a: std.mem.Allocator, places: layers.Places) error{OutOfMemory}![]const Root {
    var list: std.ArrayList(Root) = .empty;
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (userRoot(&user_buf, places)) |r| try list.append(a, .{ .path = try a.dupe(u8, r), .source = .user });
    const dirs = if (places.xdg_data_dirs) |d| (if (d.len == 0) "/usr/local/share:/usr/share" else d) else "/usr/local/share:/usr/share";
    var it = std.mem.splitScalar(u8, dirs, ':');
    while (it.next()) |d| if (absolute(d)) |dir|
        try list.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/swala/plugins", .{std.mem.trimEnd(u8, dir, "/")}), .source = .distribution });
    return list.items;
}

/// Where each server's download lives (#603): not in the plugin's folder
/// (a distribution's is the user's to read, not write; an update replaces
/// a user's) but `<data>/swala/servers/<id>/<program>/<version>/`, the
/// version `current` names, else the one its pins name (where a download
/// goes; a catalog's: under `.none`, none yet). Today's `bin/` moved there
/// once (`installs.migrate`). With no data folder, or a program named
/// `bin` or starting with `.`, the download is left out.
fn ownHomes(a: std.mem.Allocator, io: Io, p: Plugin, places: layers.Places) error{OutOfMemory}![]const Server {
    const installs = @import("lsp/installs.zig");
    const own = try std.fmt.allocPrint(a, "{s}/bin/", .{p.path});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const data: ?[]const u8 = if (userRoot(&buf, places)) |u| std.fs.path.dirname(u) else null;
    const out = try a.dupe(Server, p.language_servers);
    for (out) |*s| {
        const d = s.download orelse continue;
        if (!std.mem.startsWith(u8, s.command[0], own)) continue;
        const n = s.command[0][own.len..];
        const root = data orelse {
            s.download = null; // nowhere to put it: its install hint said
            continue;
        };
        if (std.mem.eql(u8, n, "bin") or n[0] == '.') {
            warn("{s}: server {s}: a program named {s} can't be downloaded; left out", .{ p.path, s.name, n });
            s.download = null;
            continue;
        }
        // ponytail: keyed by plugin id alone, so a plugin replacing
        // another of the same id (a user's over a distribution's, another
        // index's, #612's moved plugins) finds its `current` and runs it
        // until it updates to its own pin; key by source and index once
        // plugins say where they're from.
        var hb: [std.fs.max_path_bytes]u8 = undefined;
        const home = std.fmt.bufPrint(&hb, "{s}/servers/{s}/{s}", .{ root, p.id, n }) catch continue;
        var vb: [installs.max_name]u8 = undefined;
        const want: ?[]const u8 = if (d.catalog != null) null else installs.versionName(&vb, d);
        // As "migrated", never the pin (#606 review): an old program
        // isn't the pinned release, so the pin's download follows. First
        // a user's plugin's own bin/, kept (its formatters may run the
        // same program), then where a distribution's plugin downloaded
        // before #603 (#612: the plugins swala shipped come from the
        // index now, by the same id). Once one is moved in, the other
        // does nothing.
        var lb: [std.fs.max_path_bytes]u8 = undefined;
        // What still runs where it was when it couldn't be moved in
        // (#606 review): its command kept, not one into an empty home.
        var stays: ?[]const u8 = null;
        if (p.source != .distribution) {
            if (std.fmt.bufPrint(&lb, "{s}/bin", .{p.path})) |own_bin| {
                if (!installs.migrateKeeping(io, own_bin, home, n, "migrated", true)) stays = try legacyProgram(a, io, own_bin, n);
            } else |_| {}
        }
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&sb, "{s}/servers/{s}/bin", .{ root, p.id })) |shipped| {
            if (!installs.migrate(io, shipped, home, n, "migrated") and stays == null) stays = try legacyProgram(a, io, shipped, n);
        } else |_| {}
        if (Io.Dir.cwd().openDir(io, home, .{ .iterate = true })) |dir_| {
            var dir = dir_;
            defer dir.close(io);
            installs.tidyHome(io, dir, @import("syntax/crash.zig").procAlive);
        } else |_| {}
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const cmd = try a.dupe([]const u8, s.command);
        const there = if (Io.Dir.cwd().openDir(io, home, .{})) |dir_| blk: {
            var dir = dir_;
            defer dir.close(io);
            var cb: [128]u8 = undefined;
            break :blk installs.readCurrent(io, dir, &cb) != null;
        } else |_| false;
        cmd[0] = if (!there and stays != null) stays.? else try a.dupe(u8, installs.program(&pb, io, home, n, want) catch continue);
        s.command = cmd;
        // Run from where it was: nothing downloaded over it (#606 review:
        // a download's home is an install's, never the plugin's folder).
        if (!there and stays != null) s.download = null;
    }
    return out;
}

/// `<dir>/<name>` when it's a file there (through a link), else null; in `a`.
fn legacyProgram(a: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return if (st.kind == .file) path else null;
}

pub fn userRoot(buf: []u8, places: layers.Places) ?[]const u8 {
    if (absolute(places.xdg_data_home)) |h| return std.fmt.bufPrint(buf, "{s}/swala/plugins", .{std.mem.trimEnd(u8, h, "/")}) catch null;
    if (absolute(places.home)) |h| return std.fmt.bufPrint(buf, "{s}/.local/share/swala/plugins", .{std.mem.trimEnd(u8, h, "/")}) catch null;
    return null;
}

fn absolute(p: ?[]const u8) ?[]const u8 {
    const s = p orelse return null;
    return if (s.len > 0 and std.fs.path.isAbsolute(s)) s else null;
}

const testing = std.testing;

const rust_manifest =
    \\{
    \\  "schema": 1,
    \\  "id": "rust",
    \\  "name": "Rust",
    \\  "version": "1.2.0",
    \\  "description": "rust-analyzer and file types for Rust.",
    \\  "publisher": "swala-plugins",
    \\  "authors": ["Ada Lovelace <ada@example.org>", "The rust-analyzer team"],
    \\  "tags": ["rust", "language-server"],
    \\  "license": "MIT",
    \\  "homepage": "https://example.org",
    \\  "swala": ">=0.3.0",
    \\  "contributes": {
    \\    "file_types": { ".rs": "rust", ".ron": "json" },
    \\    "language_servers": [
    \\      { "name": "rust-analyzer", "language": "rust", "file_types": [".rs"],
    \\        "command": ["rust-analyzer"], "settings": { "checkOnSave": true },
    \\        "download": { "linux-x86_64": { "url": "https://x", "sha256": "00", "size": 1, "format": "gz", "program": "ra" } } }
    \\    ],
    \\    "themes": [ { "name": "ocean", "light": "themes/l.json", "dark": "themes/d.json" } ]
    \\  }
    \\}
;

fn parseTest(a: std.mem.Allocator, text: []const u8, id: []const u8) !?Plugin {
    return parse(a, text, id, "/p/rust", .user, "0.3.0");
}

test "a manifest's settings (#268): each type, bounds and choices; a title" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "pets", "name": "Pets", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "settings": { "title": "Pet panel", "properties": {
        \\    "pets.kind": { "type": "string", "enum": ["cat", "dog"], "enum_titles": ["Cat", "Dog"], "default": "cat", "description": "Which pet walks in the panel." },
        \\    "pets.speed": { "type": "number", "minimum": 1, "maximum": 10, "default": 3 },
        \\    "pets.count": { "type": "integer", "minimum": 1, "maximum": 4, "default": 2 },
        \\    "pets.sleepy": { "type": "boolean", "default": true },
        \\    "pets.name": { "type": "string", "max_length": 8, "default": "Rex" },
        \\    "pets.toys": { "type": "array", "items": { "type": "string" }, "default": ["ball"] } } } } }
    , "pets")).?;
    try testing.expectEqualStrings("Pet panel", p.settings.title);
    const ps = p.settings.properties;
    try testing.expectEqual(6, ps.len);
    try testing.expectEqualStrings("pets.kind", ps[0].key);
    try testing.expectEqualStrings("cat", ps[0].default.string);
    try testing.expectEqualStrings("Dog", ps[0].titles[1]);
    try testing.expectEqualStrings("Which pet walks in the panel.", ps[0].description);
    try testing.expectEqual(3, ps[1].default.number);
    try testing.expectEqual(10, ps[1].maximum.?);
    try testing.expectEqual(2, ps[2].default.integer);
    try testing.expect(ps[3].default.boolean);
    try testing.expectEqual(8, ps[4].max_length);
    try testing.expectEqualStrings("ball", ps[5].default.strings[0]);
    // What fits.
    try testing.expect(ps[0].fits(.{ .string = "dog" }));
    try testing.expect(!ps[0].fits(.{ .string = "fish" }));
    try testing.expect(!ps[1].fits(.{ .number = 11 }));
    try testing.expect(ps[2].fits(.{ .integer = 4 }));
    try testing.expect(!ps[4].fits(.{ .string = "Rexanderson" }));
    try testing.expect(!ps[3].fits(.{ .string = "yes" }));
    try testing.expectEqual(Value{ .integer = 3 }, Value.of(.integer, .{ .integer = 3 }).?);
    try testing.expectEqual(Value{ .number = 3 }, Value.of(.number, .{ .integer = 3 }).?);
    try testing.expectEqual(null, Value.of(.integer, .{ .float = 2.5 }));
    try testing.expectEqual(null, Value.of(.boolean, .{ .string = "true" }));
}

test "a manifest's settings (#505): an object of strings (a glob to a URL); one not of strings, nested or too long left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a,
        \\{ "schema": 1, "id": "json", "name": "JSON", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "settings": { "properties": {
        \\    "json.schemas": { "type": "object", "additionalProperties": { "type": "string" }, "default": { "*.app.json": "https://example.com/app.json" } },
        \\    "json.bad": { "type": "object", "additionalProperties": { "type": "number" }, "default": {} },
        \\    "json.bare": { "type": "object", "default": {} },
        \\    "json.nested": { "type": "object", "additionalProperties": { "type": "string" }, "default": { "a": { "b": "c" } } } } } } }
    , "json")).?;
    const ps = p.settings.properties;
    try testing.expectEqual(1, ps.len);
    try testing.expectEqualStrings("json.schemas", ps[0].key);
    try testing.expectEqualStrings("*.app.json", ps[0].default.map[0].key);
    try testing.expectEqualStrings("https://example.com/app.json", ps[0].default.map[0].value);
    // Read from a layer's JSON: fits, or doesn't.
    const ok = try std.json.parseFromSliceLeaky(std.json.Value, a, "{ \"x.json\": \"file:///s.json\" }", .{});
    const v = (try Value.read(a, .map, ok)).?;
    try testing.expect(ps[0].fits(v));
    const nested = try std.json.parseFromSliceLeaky(std.json.Value, a, "{ \"x.json\": [1] }", .{});
    try testing.expectEqual(null, try Value.read(a, .map, nested));
    var many: std.ArrayList(Pair) = .empty;
    for (0..max_setting_items + 1) |_| try many.append(a, .{ .key = "k", .value = "v" });
    try testing.expect(!ps[0].fits(.{ .map = many.items }));
    try testing.expect(!ps[0].fits(.{ .map = &.{.{ .key = "k", .value = "a\nb" }} }));
}

test "a manifest's settings (#268): wrong ones left out alone, warned; a server's and a language's keys" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = problems;
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "python", "name": "Python", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {
        \\    "settings": { "properties": {
        \\      "python.analysis.typeCheckingMode": { "type": "string", "enum": ["off", "basic", "strict"], "default": "basic", "server": "pyright" },
        \\      "rust.other": { "type": "boolean", "default": true },
        \\      "python.bad type": { "type": "boolean", "default": true },
        \\      "python.nodefault": { "type": "boolean" },
        \\      "python.wrongdefault": { "type": "number", "default": "x" },
        \\      "python.outofbounds": { "type": "number", "minimum": 1, "maximum": 2, "default": 3 },
        \\      "python.spoof": { "type": "boolean", "default": true, "description": "a\u202eb" },
        \\      "python.what": { "type": "object", "default": {} },
        \\      "python.noserver": { "type": "boolean", "default": true, "server": "nope" } } },
        \\    "language_servers": [ { "name": "pyright", "language": "python", "file_types": [".py"], "command": ["pyright-langserver", "--stdio"] } ] } }
    , "python")).?;
    try testing.expectEqualStrings("Python", p.settings.title);
    try testing.expectEqual(1, p.settings.properties.len);
    try testing.expectEqualStrings("pyright", p.settings.properties[0].server.?);
    try testing.expectEqual(before + 8, problems);
}

test "a manifest's settings (#268): at most max_settings" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{ \"schema\": 1, \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"contributes\": { \"settings\": { \"properties\": {");
    for (0..max_settings + 5) |k| try text.print(a, "{s}\"pets.s{d}\": {{ \"type\": \"boolean\", \"default\": true }}", .{ if (k > 0) "," else "", k });
    try text.appendSlice(a, "} } } }");
    const p = (try parseTest(a, text.items, "pets")).?;
    try testing.expectEqual(max_settings, p.settings.properties.len);
}

test "a manifest's themes (#86): both variants, inside its folder, else left out naming it" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = problems;
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "themes": [
        \\    { "name": "ocean", "title": "Ocean Deep", "light": "themes/ocean-light.json", "dark": "themes/ocean-dark.json" },
        \\    { "name": "half", "light": "themes/half-light.json" },
        \\    { "name": "out", "light": "../x.json", "dark": "themes/out-dark.json" },
        \\    { "name": "plain", "light": "p.json", "dark": "p.json" },
        \\    { "name": "Bad Name", "light": "a.json", "dark": "b.json" },
        \\    { "name": "notjson", "light": "a.txt", "dark": "b.json" },
        \\    { "name": "spoof", "title": "Oce\u202ean", "light": "a.json", "dark": "b.json" } ] } }
    , "rust")).?;
    try testing.expectEqual(2, p.themes.len);
    try testing.expectEqualStrings("ocean", p.themes[0].name);
    try testing.expectEqualStrings("Ocean Deep", p.themes[0].title);
    try testing.expectEqualStrings("/p/rust/themes/ocean-light.json", p.themes[0].light);
    try testing.expectEqualStrings("/p/rust/themes/ocean-dark.json", p.themes[0].dark);
    // No title: its name.
    try testing.expectEqualStrings("plain", p.themes[1].title);
    try testing.expectEqual(before + 5, problems);
}

test "a manifest's snippets (#558): files inside its folder, by language or global; wrong ones left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = problems;
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "snippets": [
        \\    { "language": "rust", "path": "snippets/rust.json" },
        \\    { "path": "snippets/all.code-snippets" },
        \\    { "language": "rust", "path": "../out.json" },
        \\    { "language": "a/b", "path": "x.json" },
        \\    { "language": 123, "path": "snippets/num.json" },
        \\    "nope" ] } }
    , "rust")).?;
    try testing.expectEqual(2, p.snippets.len);
    try testing.expectEqualStrings("rust", p.snippets[0].language.?);
    try testing.expectEqualStrings("/p/rust/snippets/rust.json", p.snippets[0].path);
    try testing.expectEqual(null, p.snippets[1].language);
    try testing.expectEqual(before + 4, problems);
}

test "a manifest's icon sets (#103): an Iconify file inside its folder, and a map; wrong entries left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = problems;
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "icon_sets": [
        \\    { "name": "seti", "title": "Seti", "set": "icons/seti.json",
        \\      "files": { "types": { ".zig": "zig", ".RS": "rust", "zig": "bad", ".x": 5 },
        \\                 "names": { "build.zig": "zig-build", "a/b": "bad", "x": "Not An Id" }, "folders": { "src": "folder-src" },
        \\                 "file": "file", "folder": "folder" } },
        \\    { "name": "out", "set": "../x.json", "files": {} },
        \\    { "name": "png", "set": "i.png", "files": {} },
        \\    { "name": "spoof", "title": "Se\u202eti", "set": "i.json", "files": {} },
        \\    { "name": "nomap", "set": "i.json" } ] } }
    , "rust")).?;
    try testing.expectEqual(2, p.icon_sets.len);
    const s = p.icon_sets[0];
    try testing.expectEqualStrings("Seti", s.title);
    try testing.expectEqualStrings("/p/rust/icons/seti.json", s.set);
    try testing.expectEqual(2, s.files.types.len);
    try testing.expectEqualStrings(".rs", s.files.types[1].key); // lowercased
    try testing.expectEqualStrings("rust", s.files.types[1].icon);
    try testing.expectEqual(1, s.files.names.len);
    try testing.expectEqualStrings("folder-src", s.files.folders[0].icon);
    try testing.expectEqualStrings("folder", s.files.folder);
    // No map: plain defaults (none), and its title its name.
    try testing.expectEqualStrings("nomap", p.icon_sets[1].title);
    try testing.expectEqualStrings("", p.icon_sets[1].files.file);
    try testing.expectEqual(before + 7, problems);
}

test "an icon set's further maps (#383): globs, open folders, light variants, languages; wrong entries left out alone; 4,096 per map" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = problems;
    const p = (try parseTest(a,
        \\{ "schema": 1, "id": "vivid", "name": "V", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "icon_sets": [ { "name": "v", "set": "i.json", "files": {
        \\    "globs": [ { "glob": ".github/workflows/*.yml", "icon": "actions" },
        \\               { "glob": "tests", "icon": "folder-test", "kind": "folder" },
        \\               { "glob": "", "icon": "x" }, { "glob": "a", "icon": "Not An Id" }, { "glob": "b", "icon": "b", "kind": "link" }, 5 ],
        \\    "folders_open": { "src": "folder-src-open", "a/b": "bad" },
        \\    "light": { "toml": "toml-light", "x": "Bad Id" },
        \\    "languages": { "zig": "zig", "": "bad" },
        \\    "folder_open": "folder-open" } } ] } }
    , "vivid")).?;
    const f = p.icon_sets[0].files;
    try testing.expectEqual(2, f.globs.len);
    try testing.expectEqualStrings(".github/workflows/*.yml", f.globs[0].glob);
    try testing.expectEqual(GlobIcon.Kind.any, f.globs[0].kind);
    try testing.expectEqual(GlobIcon.Kind.folder, f.globs[1].kind);
    try testing.expectEqual(1, f.folders_open.len);
    try testing.expectEqual(1, f.light.len);
    try testing.expectEqualStrings("toml-light", f.light[0].icon);
    try testing.expectEqual(1, f.languages.len);
    try testing.expectEqualStrings("folder-open", f.folder_open);
    try testing.expectEqual(before + 7, problems);
    // 4,096 types taken, the rest left out (warned once).
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{ \"schema\": 1, \"id\": \"big\", \"name\": \"B\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"contributes\": { \"icon_sets\": [ { \"name\": \"b\", \"set\": \"i.json\", \"files\": { \"types\": {");
    for (0..max_icon_entries + 10) |i| try text.print(a, "{s}\".t{d}\": \"i\"", .{ if (i == 0) "" else ",", i });
    try text.appendSlice(a, "} } } ] } }");
    const big = (try parseTest(a, text.items, "big")).?;
    try testing.expectEqual(4096, max_icon_entries);
    try testing.expectEqual(max_icon_entries, big.icon_sets[0].files.types.len);
}

test "an icon set's glob rules take spaces and UTF-8; not control characters or broken UTF-8 (review of #385)" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // the warnings are what's tested
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = problems;
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "g", "name": "G", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "icon_sets": [ { "name": "g", "set": "i.json", "files": { "globs": [
        \\    { "glob": "My Documents/*.txt", "icon": "a" }, { "glob": "Café/*.md", "icon": "b" },
        \\    { "glob": "a\tb", "icon": "c" }, { "glob": "x\u007fy", "icon": "d" }, { "glob": "\u0000", "icon": "e" } ] } } ] } }
    , "g")).?;
    const g = p.icon_sets[0].files.globs;
    try testing.expectEqual(2, g.len);
    try testing.expectEqualStrings("My Documents/*.txt", g[0].glob);
    try testing.expectEqualStrings("Café/*.md", g[1].glob);
    try testing.expectEqual(before + 3, problems);
}

test "a manifest holding a full icon set is one swala reads (#383)" {
    // Every map at max_icon_entries and every rule, names as long as
    // Material Icon Theme's longest common ones, an entry a line indented
    // as a formatter writes it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{ \"schema\": 1, \"id\": \"full\", \"name\": \"F\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\",\n  \"contributes\": { \"icon_sets\": [ { \"name\": \"f\", \"set\": \"i.json\", \"files\": {\n");
    const maps = [_]struct { []const u8, []const u8 }{
        .{ "types", ".types-{d:0>5}.config.json" },   .{ "names", "file-name-{d:0>5}.config.json" },
        .{ "folders", "folder-name-{d:0>5}-folder" }, .{ "folders_open", "folder-name-{d:0>5}-folder" },
        .{ "light", "file-icon-name-{d:0>5}-icon" },  .{ "languages", "language-name-{d:0>5}-lang" },
    };
    const before = problems;
    inline for (maps) |m| {
        try text.print(a, "        \"{s}\": {{\n", .{m[0]});
        for (0..max_icon_entries) |i| try text.print(a, "          \"" ++ m[1] ++ "\": \"folder-icon-name-{d:0>5}-open\",\n", .{ i, i });
        text.items.len -= 2;
        try text.appendSlice(a, "\n        },\n");
    }
    try text.appendSlice(a, "        \"globs\": [\n");
    for (0..max_icon_globs) |i| try text.print(a, "          {{ \"glob\": \"**/some/folder/path-{d:0>5}/*.config.json\", \"icon\": \"icon-name-{d:0>5}\", \"kind\": \"file\" }},\n", .{ i, i });
    text.items.len -= 2;
    try text.appendSlice(a, "\n        ] } } ] } }\n");
    try testing.expect(text.items.len <= max_manifest);
    const p = (try parseTest(a, text.items, "full")).?;
    const f = p.icon_sets[0].files;
    inline for (maps) |m| try testing.expectEqual(max_icon_entries, @field(f, m[0]).len);
    try testing.expectEqual(max_icon_globs, f.globs.len);
    try testing.expectEqual(before, problems);
}

test "a manifest gives its servers and file types" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // its pinned download's made-up checksum is warned of
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(), rust_manifest, "rust")).?;
    try testing.expectEqualStrings("Rust", p.name);
    try testing.expectEqualStrings("1.2.0", p.version);
    try testing.expectEqualStrings("/p/rust", p.path);
    // For the Plugins page (#100).
    try testing.expectEqualStrings("swala-plugins", p.publisher);
    try testing.expectEqualStrings("rust-analyzer and file types for Rust.", p.description);
    try testing.expectEqual(1, p.language_servers.len);
    const s = p.language_servers[0];
    try testing.expectEqualStrings("rust-analyzer", s.name);
    try testing.expectEqualStrings("rust", s.language);
    try testing.expectEqualStrings(".rs", s.file_types[0]);
    try testing.expectEqualStrings("rust-analyzer", s.command[0]);
    try testing.expect(s.settings.?.object.get("checkOnSave").?.bool);
    // Kept by name, looked up when a file opens: `.rs` names a language
    // swala has no grammar for, so only its server uses it.
    try testing.expectEqual(2, p.file_types.len);
    for (p.file_types) |t| {
        if (std.mem.eql(u8, t.pattern, ".ron")) try testing.expectEqualStrings("json", t.language);
    }
}

fn withCommand(a: std.mem.Allocator, cmd: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [
        \\    {{ "name": "ra", "language": "rust", "command": {s} }},
        \\    {{ "name": "ok", "language": "go", "command": ["gopls"] }} ] }} }}
    , .{cmd});
}

test "a server's install_hint (#212): kept; one not printable text or too long left out, the server staying" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\{ "schema": 1, "id": "py", "name": "Python", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "language_servers": [
        \\    { "name": "pyright", "language": "python", "command": ["pyright-langserver", "--stdio"], "install_hint": "npm i -g pyright" },
        \\    { "name": "bad", "language": "go", "command": ["gopls"], "install_hint": "line\nbreak" },
        \\    { "name": "num", "language": "c", "command": ["clangd"], "install_hint": 3 } ] } }
    ;
    const p = (try parseTest(a, manifest, "py")).?;
    try testing.expectEqual(3, p.language_servers.len);
    try testing.expectEqualStrings("npm i -g pyright", p.language_servers[0].install_hint);
    try testing.expectEqualStrings("", p.language_servers[1].install_hint);
    try testing.expectEqualStrings("", p.language_servers[2].install_hint);
    const many: [max_install_hint + 1]u8 = @splat('a');
    const long = try std.fmt.allocPrint(a, "{{ \"schema\": 1, \"id\": \"py\", \"name\": \"P\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"contributes\": {{ \"language_servers\": [ {{ \"name\": \"x\", \"language\": \"python\", \"command\": [\"x\"], \"install_hint\": \"{s}\" }} ] }} }}", .{&many});
    const q = (try parseTest(a, long, "py")).?;
    try testing.expectEqualStrings("", q.language_servers[0].install_hint);
}

test "bin/ commands are made absolute; others refused" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals warn
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a, try withCommand(a, "[\"bin/ra\", \"--x\"]"), "rust")).?;
    try testing.expectEqualStrings("/p/rust/bin/ra", p.language_servers[0].command[0]);
    try testing.expectEqualStrings("--x", p.language_servers[0].command[1]);
    for ([_][]const u8{ "[\"/usr/bin/ra\"]", "[\"../x\"]", "[\"bin/../x\"]", "[\"bin/a/b\"]", "[\"bin/..\"]", "[\"bin/\"]", "[\"a/b\"]", "[]", "[1]" }) |cmd| {
        const q = (try parseTest(a, try withCommand(a, cmd), "rust")).?;
        try testing.expectEqual(1, q.language_servers.len);
        try testing.expectEqualStrings("ok", q.language_servers[0].name);
    }
}

test "a manifest is refused whole" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(null, try parseTest(a, rust_manifest, "go")); // not its folder
    for ([_][]const u8{
        "{ \"schema\": 1, \"id\": \"Rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" }",
        "{ \"schema\": 2, \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" }",
        "{ \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" }",
        "{ \"schema\": 1, \"id\": \"rust\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" }",
        "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"swala\": \">=0.1.0\" }",
        "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\" }",
        "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"version\": \"x\", \"swala\": \">=0.1.0\" }",
        "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=9.0.0\" }",
        "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \"^0.1\" }",
        "[1]",
        "{ nope",
    }) |text| try testing.expectEqual(null, try parseTest(a, text, "rust"));
    const long_buf: [65]u8 = @splat('a');
    const long: []const u8 = &long_buf;
    const t = try std.fmt.allocPrint(a, "{{ \"schema\": 1, \"id\": \"{s}\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" }}", .{long});
    try testing.expectEqual(null, try parseTest(a, t, long));
}

test "authors and tags" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a, rust_manifest, "rust")).?;
    try testing.expectEqual(2, p.authors.len);
    try testing.expectEqualStrings("Ada Lovelace <ada@example.org>", p.authors[0]);
    try testing.expectEqualStrings("language-server", p.tags[1]);
    // Wrong ones are left out alone; the plugin stays.
    const head = "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", ";
    for ([_][]const u8{
        "\"authors\": \"Ada\", \"tags\": \"rust\" }",
        "\"authors\": [\"\", \"a\\u0007b\"], \"tags\": [\"Rust\", \"a b\", 3] }",
    }) |rest| {
        const q = (try parseTest(a, try std.mem.concat(a, u8, &.{ head, rest }), "rust")).?;
        try testing.expectEqual(0, q.authors.len);
        try testing.expectEqual(0, q.tags.len);
    }
}

test "versions" {
    try testing.expectEqual(true, fits(">=0.3.0", "0.3.0"));
    try testing.expectEqual(false, fits(">=0.3.0", "0.2.9"));
    try testing.expectEqual(false, fits(">=0.3.0 <0.5.0", "0.5.0"));
    try testing.expectEqual(true, fits(">=0.3.0 <0.5.0", "0.4.7"));
    try testing.expectEqual(true, fits("=0.1.0", "0.1.0"));
    try testing.expectEqual(true, fits(">0.1.0 <=0.2.0", "0.2.0"));
    try testing.expectEqual(null, fits("^1.2", "1.2.0"));
    try testing.expectEqual(null, fits("", "1.0.0"));
    try testing.expectEqual(null, fits(">=1.0.0  ", "1.0.0"));
}

test "unknown keys are left out; the rest stays" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "rust", "name": "R", "version": "1.0.0", "swala": ">=0.1.0", "bogus": 1,
        \\  "contributes": { "bogus": [], "linters": [], "icon_sets": [],
        \\    "language_servers": [ { "name": "ra", "language": "rust", "command": ["ra"], "extra": 1 }, 7 ] } }
    , "rust")).?;
    try testing.expectEqual(1, p.language_servers.len);
}

test "every prefix and byte flip of a manifest" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var buf: [rust_manifest.len]u8 = undefined;
    for (0..rust_manifest.len + 1) |n| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = try parseTest(arena.allocator(), rust_manifest[0..n], "rust");
    }
    for (0..rust_manifest.len) |i| {
        @memcpy(&buf, rust_manifest);
        buf[i] ^= 0xff;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = try parseTest(arena.allocator(), &buf, "rust");
    }
}

fn manifestFor(a: std.mem.Allocator, id: []const u8, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "{s}", "name": "{s}", "version": "{s}", "swala": ">=0.0.1",
        \\  "contributes": {{ "language_servers": [ {{ "name": "s", "language": "{s}", "command": ["bin/s"] }} ] }} }}
    , .{ id, id, version, id });
}

fn putPlugin(dir: Io.Dir, under: []const u8, id: []const u8, text: []const u8) !void {
    var buf: [256]u8 = undefined;
    const sub = try std.fmt.bufPrint(&buf, "{s}/swala/plugins/{s}", .{ under, id });
    try dir.createDirPath(testing.io, sub);
    var d = try dir.openDir(testing.io, sub, .{});
    defer d.close(testing.io);
    try d.writeFile(testing.io, .{ .sub_path = "plugin.json", .data = text });
}

fn tmpRoot(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    return buf[0..try tmp.dir.realPath(testing.io, buf)];
}

test "plugins come from the user's folder and the distribution's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putPlugin(tmp.dir, "home", "rust", try manifestFor(a, "rust", "1.0.0"));
    try putPlugin(tmp.dir, "dist", "go", try manifestFor(a, "go", "1.0.0"));
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    var set = try scan(testing.allocator, testing.io, .{
        .xdg_data_home = try std.fmt.allocPrint(a, "{s}/home", .{root}),
        .xdg_data_dirs = try std.fmt.allocPrint(a, "rel:{s}/dist", .{root}),
    }, "1.0.0");
    defer set.deinit();
    try testing.expectEqual(2, set.plugins.len);
    try testing.expectEqualStrings("go", set.plugins[0].id);
    try testing.expectEqual(Source.distribution, set.plugins[0].source);
    try testing.expectEqualStrings("rust", set.plugins[1].id);
    try testing.expectEqual(Source.user, set.plugins[1].source);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/home/swala/plugins/rust", .{root}), set.plugins[1].path);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/home/swala/plugins/rust/bin/s", .{root}), set.plugins[1].language_servers[0].command[0]);
    try testing.expect(set.get("go") != null);
    try testing.expect(set.get("nope") == null);
}

test "the user's copy wins" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .warn; // the shadowed copy is logged at info
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putPlugin(tmp.dir, "home", "rust", try manifestFor(a, "rust", "2.0.0"));
    try putPlugin(tmp.dir, "dist", "rust", try manifestFor(a, "rust", "1.0.0"));
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    var set = try scan(testing.allocator, testing.io, .{
        .xdg_data_home = try std.fmt.allocPrint(a, "{s}/home", .{root}),
        .xdg_data_dirs = try std.fmt.allocPrint(a, "{s}/dist", .{root}),
    }, "1.0.0");
    defer set.deinit();
    try testing.expectEqual(1, set.plugins.len);
    try testing.expectEqualStrings("2.0.0", set.plugins[0].version);
}

test "what isn't a plugin is skipped" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putPlugin(tmp.dir, "home", "good", try manifestFor(a, "good", "1.0.0"));
    try putPlugin(tmp.dir, "home", "broken", "{ nope");
    try putPlugin(tmp.dir, "home", ".rust.new", try manifestFor(a, ".rust.new", "1.0.0"));
    try putPlugin(tmp.dir, "elsewhere", "linked", try manifestFor(a, "linked", "1.0.0"));
    try tmp.dir.createDirPath(testing.io, "home/swala/plugins/empty");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "home/swala/plugins/x", .data = "" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    try tmp.dir.symLink(testing.io, try std.fmt.allocPrint(a, "{s}/elsewhere/swala/plugins/linked", .{root}), "home/swala/plugins/linked", .{ .is_directory = true });
    var set = try scan(testing.allocator, testing.io, .{ .xdg_data_home = try std.fmt.allocPrint(a, "{s}/home", .{root}), .xdg_data_dirs = "/nonexistent" }, "1.0.0");
    defer set.deinit();
    try testing.expectEqual(1, set.plugins.len);
    try testing.expectEqualStrings("good", set.plugins[0].id);
}

test "no places, no plugins" {
    var set = try scan(testing.allocator, testing.io, .{ .xdg_data_dirs = "/nonexistent" }, "1.0.0");
    defer set.deinit();
    try testing.expectEqual(0, set.plugins.len);
}

test "a plugin.json that isn't a regular file is skipped without blocking" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "home/swala/plugins/fifo");
    const linux = std.os.linux;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "home/swala/plugins/fifo/plugin.json", linux.S.IFIFO | 0o600, 0)));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putPlugin(tmp.dir, "home", "good", try manifestFor(a, "good", "1.0.0"));
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    var set = try scan(testing.allocator, testing.io, .{ .xdg_data_home = try std.fmt.allocPrint(a, "{s}/home", .{root}), .xdg_data_dirs = "/nonexistent" }, "1.0.0");
    defer set.deinit();
    try testing.expectEqual(1, set.plugins.len);
}

test "settings nested too deep are left out; the server stays" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{ \"schema\": 1, \"id\": \"rust\", \"name\": \"R\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"contributes\": { \"language_servers\": [ { \"name\": \"ra\", \"language\": \"rust\", \"command\": [\"ra\"], \"settings\": ");
    try text.appendNTimes(a, '[', 300);
    try text.appendNTimes(a, ']', 300);
    try text.appendSlice(a, " } ] } }");
    const p = (try parseTest(a, text.items, "rust")).?;
    try testing.expectEqual(1, p.language_servers.len);
    try testing.expectEqual(null, p.language_servers[0].settings);
}

fn withCode(a: std.mem.Allocator, code: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "pets", "name": "Pets", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "wasm": {s} }} }}
    , .{code});
}

test "wasm (#234): a module inside the folder, API 1, its panels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a, try withCode(a,
        \\{ "module": "pets.wasm", "api": 1, "panels": [ { "id": "pets", "title": "Pets" }, { "id": "yard", "title": "Yard" } ] }
    ), "pets")).?;
    const c = p.code.?;
    try testing.expectEqualStrings("/p/rust/pets.wasm", c.module);
    try testing.expectEqual(2, c.panels.len);
    try testing.expectEqualStrings("yard", c.panels[1].id);
    try testing.expectEqualStrings("Pets", c.panels[0].title);
}

test "wasm (#234): what isn't right leaves the code out, warned" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals warn
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        \\{ "module": "../x.wasm", "api": 1, "panels": [] }
        ,
        \\{ "module": "/abs.wasm", "api": 1, "panels": [] }
        ,
        \\{ "module": "p.wasm", "api": 2, "panels": [] }
        ,
        \\{ "module": "p.wasm", "panels": [] }
        ,
        \\{ "module": "p.wasm", "api": 1, "panels": [ { "id": "Bad Id", "title": "x" } ] }
        ,
        \\{ "module": "p.wasm", "api": 1, "panels": [ { "id": "a", "title": "two\nlines" } ] }
        ,
        \\{ "module": "p.wasm", "api": 1, "panels": [ { "id": "a", "title": "a" }, { "id": "a", "title": "b" } ] }
        ,
        \\{ "module": "p.wasm", "api": 1, "panels": [], "wasi": true }
        ,
        \\[ "p.wasm" ]
    }) |code| {
        const before = problems;
        const p = (try parseTest(a, try withCode(a, code), "pets")).?;
        try testing.expectEqual(null, p.code);
        try testing.expect(problems > before);
    }
    // Panels past the limit are left out, the rest kept.
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "{ \"module\": \"p.wasm\", \"api\": 1, \"panels\": [");
    for (0..max_panels + 2) |i| try list.print(a, "{s}{{ \"id\": \"p{d}\", \"title\": \"P\" }}", .{ if (i == 0) "" else ",", i });
    try list.appendSlice(a, "] }");
    const p = (try parseTest(a, try withCode(a, list.items), "pets")).?;
    try testing.expectEqual(max_panels, p.code.?.panels.len);
}

fn withGrammars(a: std.mem.Allocator, grammars: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "grammars": [ {s} ] }} }}
    , .{grammars});
}

/// This system's library name, as a plugin ships it.
fn libraryFor(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "/p/rust/grammars/{s}/{t}-{t}{s}", .{ name, builtin.cpu.arch, builtin.os.tag, builtin.os.tag.dynamicLibSuffix() });
}

test "grammars (#215): each one's language, its library for this system, and defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a, try withGrammars(a,
        \\{ "name": "rust", "names": ["rs"], "file_types": [".rs"], "files": ["Cargo.lock"],
        \\  "highlights": "queries/highlights.scm", "injections": "queries/injections.scm", "later_wins": true,
        \\  "lexer": { "line_comments": ["//"], "block_comments": ["/*", "*/"], "quotes": ["\"", "'"], "numbers": true } },
        \\{ "name": "ron-lang", "symbol": "tree_sitter_ron2", "highlights": "q/h.scm" }
    ), "rust")).?;
    try testing.expectEqual(2, p.grammars.len);
    const g = p.grammars[0];
    const l = g.language;
    try testing.expectEqualStrings("rust", l.names[0]);
    try testing.expectEqualStrings("rs", l.names[1]);
    try testing.expectEqualStrings(".rs", l.extensions[0]);
    try testing.expectEqualStrings("Cargo.lock", l.files[0]);
    try testing.expect(l.later_wins);
    try testing.expect(l.grammar == null);
    try testing.expectEqualStrings(try libraryFor(a, "rust"), l.library.?.path);
    try testing.expectEqualStrings("tree_sitter_rust", l.library.?.symbol);
    try testing.expectEqualStrings("/p/rust/queries/highlights.scm", g.highlights);
    try testing.expectEqualStrings("/p/rust/queries/injections.scm", g.injections.?);
    try testing.expectEqualStrings("//", l.lexer.line_comments[0]);
    try testing.expectEqualStrings("*/", l.lexer.block_comments.?[1]); // #557
    try testing.expectEqual(2, l.lexer.quotes.len);
    try testing.expectEqual('\'', l.lexer.quotes[1].char);
    try testing.expect(l.lexer.numbers);
    const r = p.grammars[1].language;
    try testing.expectEqualStrings("tree_sitter_ron2", r.library.?.symbol);
    try testing.expectEqual(null, p.grammars[1].injections);
    try testing.expect(!r.later_wins);
    // A name with a dash: its default symbol has an underscore.
    const q = (try parseTest(a, try withGrammars(a, "{ \"name\": \"ron-lang\", \"highlights\": \"h.scm\" }"), "rust")).?;
    try testing.expectEqualStrings("tree_sitter_ron_lang", q.grammars[0].language.library.?.symbol);
}

test "grammars (#210): one with lexer rules alone: no library, no queries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a, try withGrammars(a,
        \\{ "name": "dotenv", "names": ["env"], "file_types": [".env"], "files": [".env", ".env.*"],
        \\  "lexer": { "line_comments": ["#"], "quotes": ["\"", "'"], "interpolate": ["\""],
        \\             "keywords": ["export"], "key_value": "=", "variables": "$", "conceal": "values" } }
    ), "rust")).?;
    try testing.expectEqual(1, p.grammars.len);
    const l = p.grammars[0].language;
    try testing.expectEqual(null, l.library);
    try testing.expectEqualStrings("", p.grammars[0].highlights);
    try testing.expectEqualStrings(".env.*", l.files[1]);
    try testing.expect(l.lexer.quotes[0].interpolate and !l.lexer.quotes[1].interpolate);
    try testing.expectEqualStrings("export", l.lexer.keywords[0]);
    try testing.expectEqual('=', l.lexer.key_value.?);
    try testing.expectEqual('$', l.lexer.variables.?);
    try testing.expect(l.lexer.conceal); // #220
}

test "grammars (#215): one that's wrong is left out alone" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals warn
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = "{ \"name\": \"ok\", \"highlights\": \"h.scm\" }";
    for ([_][]const u8{
        "1",
        "{ \"highlights\": \"h.scm\" }",
        "{ \"name\": \"Bad Name\", \"highlights\": \"h.scm\" }",
        "{ \"name\": \"x\" }",
        "{ \"name\": \"x\", \"highlights\": \"/etc/h.scm\" }",
        "{ \"name\": \"x\", \"highlights\": \"../h.scm\" }",
        "{ \"name\": \"x\", \"highlights\": \"q/../../h.scm\" }",
        "{ \"name\": \"x\", \"highlights\": \"q\\\\h.scm\" }",
        "{ \"name\": \"x\", \"highlights\": \"\" }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"injections\": \"../i.scm\" }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"symbol\": \"bad symbol\" }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"symbol\": \"9x\" }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"file_types\": [\"rs\"] }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"files\": [\"a/b\"] }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"lexer\": { \"quotes\": [\"ab\"] } }",
        "{ \"name\": \"x\", \"highlights\": \"h.scm\", \"later_wins\": 1 }",
        // Lexer rules alone (#210): nothing that needs a grammar, and rules that are ones.
        "{ \"name\": \"x\", \"lexer\": {}, \"symbol\": \"y\" }",
        "{ \"name\": \"x\", \"lexer\": {}, \"injections\": \"i.scm\" }",
        "{ \"name\": \"x\", \"lexer\": {}, \"source\": { \"repository\": \"https://e.org/g\", \"rev\": \"0123456789abcdef0123456789abcdef01234567\" } }",
        "{ \"name\": \"x\", \"lexer\": { \"key_value\": \"ab\" } }",
        // Concealing (#220): "values" only, and only with a key sign.
        "{ \"name\": \"x\", \"lexer\": { \"key_value\": \"=\", \"conceal\": \"all\" } }",
        "{ \"name\": \"x\", \"lexer\": { \"key_value\": \"=\", \"conceal\": true } }",
        "{ \"name\": \"x\", \"lexer\": { \"conceal\": \"values\" } }",
        "{ \"name\": \"x\", \"lexer\": { \"variables\": \" \" } }",
        "{ \"name\": \"x\", \"lexer\": { \"keywords\": [\"a b\"] } }",
        "{ \"name\": \"x\", \"lexer\": { \"quotes\": [\"'\"], \"interpolate\": [\"\\\"\"] } }",
        "{ \"name\": \"x\", \"lexer\": {}, \"files\": [\"*\"] }",
        "{ \"name\": \"x\", \"lexer\": {}, \"files\": [\"a*b\"] }",
    }) |bad| {
        const p = (try parseTest(a, try withGrammars(a, try std.fmt.allocPrint(a, "{s}, {s}", .{ bad, ok })), "rust")).?;
        testing.expectEqual(1, p.grammars.len) catch |e| {
            std.debug.print("kept: {s}\n", .{bad});
            return e;
        };
        try testing.expectEqualStrings("ok", p.grammars[0].language.names[0]);
    }
}

test "grammars (#215): scan reads their queries; one without its highlights is left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putPlugin(tmp.dir, "home", "rust", try withGrammars(a,
        \\{ "name": "rust", "highlights": "h.scm", "injections": "i.scm", "runnables": "r.scm" },
        \\{ "name": "gone", "highlights": "missing.scm" },
        \\{ "name": "ron", "highlights": "h.scm", "injections": "missing.scm", "runnables": "missing.scm" }
    ));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "home/swala/plugins/rust/h.scm", .data = "(string) @string" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "home/swala/plugins/rust/i.scm", .data = "(comment) @injection.content" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "home/swala/plugins/rust/r.scm", .data = "(main) @run" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    var set = try scan(testing.allocator, testing.io, .{ .xdg_data_home = try std.fmt.allocPrint(a, "{s}/home", .{root}), .xdg_data_dirs = try std.fmt.allocPrint(a, "{s}/none", .{root}) }, "1.0.0");
    defer set.deinit();
    const gs = set.plugins[0].grammars;
    try testing.expectEqual(2, gs.len);
    try testing.expectEqualStrings("rust", gs[0].language.names[0]);
    try testing.expectEqualStrings("(string) @string", gs[0].language.highlights);
    try testing.expectEqualStrings("(comment) @injection.content", gs[0].language.injections);
    try testing.expectEqualStrings("(main) @run", gs[0].language.runnables); // #571
    try testing.expectEqualStrings("", gs[1].language.runnables);
    // A missing injections file: nothing embedded.
    try testing.expectEqualStrings("ron", gs[1].language.names[0]);
    try testing.expectEqualStrings("", gs[1].language.injections);
}

test "grammars (#215): the enabled plugins' languages; a name taken already is left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = (try parseTest(a, try withGrammars(a,
        \\{ "name": "rust", "highlights": "h.scm" },
        \\{ "name": "json", "highlights": "h.scm" },
        \\{ "name": "toml", "names": ["md"], "highlights": "h.scm" }
    ), "rust")).?;
    const two = (try parseTest(a, try withGrammars(a,
        \\{ "name": "ron", "names": ["rust"], "highlights": "h.scm" },
        \\{ "name": "go", "highlights": "h.scm" }
    ), "rust")).?;
    const got = try languagesOf(a, &.{ &one, &two });
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("rust", got[0].names[0]);
    try testing.expectEqualStrings("go", got[1].names[0]);
}

fn copyFile(io: Io, from: []const u8, to_dir: Io.Dir, to: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, from, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    try to_dir.writeFile(io, .{ .sub_path = to, .data = bytes });
}

/// A grammar plugin in `tmp/p/<id>`, its library the test grammar for
/// this system; its path.
fn putGrammarPlugin(a: std.mem.Allocator, tmp: *testing.TmpDir, id: []const u8, manifest: []const u8, highlights: []const u8) ![]const u8 {
    const host = try std.fmt.allocPrint(a, "{t}-{t}", .{ builtin.cpu.arch, builtin.os.tag });
    const lib_dir = try std.fmt.allocPrint(a, "p/{s}/grammars/g", .{id});
    try tmp.dir.createDirPath(testing.io, lib_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "p/{s}/plugin.json", .{id}), .data = manifest });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "p/{s}/h.scm", .{id}), .data = highlights });
    try copyFile(testing.io, @import("build_options").test_grammar, tmp.dir, try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ lib_dir, host, builtin.os.tag.dynamicLibSuffix() }));
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    return std.fmt.allocPrint(a, "{s}/p/{s}", .{ try tmpRoot(tmp, &root_buf), id });
}

fn grammarManifest(a: std.mem.Allocator, id: []const u8, extra: []const u8, grammar_extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "{s}", "name": "G", "version": "1.0.0", "swala": ">=0.1.0"{s},
        \\  "contributes": {{ "grammars": [ {{ "name": "g", "symbol": "tree_sitter_testgrammar", "highlights": "h.scm"{s} }} ] }} }}
    , .{ id, extra, grammar_extra });
}

test "plugin check (#513): a composer's default is a problem in a plugin for the repo, not in one swala ships (--shipped)" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "p/agent");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p/agent/plugin.json", .data =
        \\{ "schema": 1, "id": "agent", "name": "Agent", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "authors": ["A <a@example.org>"], "tags": ["agent"],
        \\  "contributes": { "composers": [ { "name": "agent", "command": ["agent-acp"], "default": true } ] } }
    });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/p/agent", .{try tmpRoot(&tmp, &root_buf)});
    defer testing.allocator.free(path);
    try testing.expect(try check(testing.allocator, testing.io, path, "1.0.0", &.{}, .user) > 0);
    try testing.expectEqual(0, try check(testing.allocator, testing.io, path, "1.0.0", &.{}, .distribution));
}

test "plugin check (#97): a plugin the repo takes has no problems" {
    // This build loads no grammar libraries (Windows, Linux without libc).
    if (!languages.Library.loads_grammars) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try std.fmt.allocPrint(a, "{t}-{t}", .{ builtin.cpu.arch, builtin.os.tag });
    const path = try putGrammarPlugin(a, &tmp, "good", try grammarManifest(a, "good", ", \"authors\": [\"A <a@example.org>\"], \"tags\": [\"g\"]",
        \\, "source": { "repository": "https://github.com/example/tree-sitter-g", "rev": "0123456789abcdef0123456789abcdef01234567", "path": "src" }
    ), "(string) @string");
    try testing.expectEqual(0, try check(testing.allocator, testing.io, path, "1.0.0", &.{host}, .user));
}

test "plugin check (#97): every problem counted" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // each problem is warned of
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try std.fmt.allocPrint(a, "{t}-{t}", .{ builtin.cpu.arch, builtin.os.tag });
    // No authors, no tags, an unknown key, another target's library
    // missing, a query that doesn't compile: five. Where no grammar
    // loads (Windows, a static musl build) the fifth is that its library
    // and queries couldn't be checked: a problem too, never a pass
    // (review of #354).
    const loads: usize = 1;
    const path = try putGrammarPlugin(a, &tmp, "bad", try grammarManifest(a, "bad", ", \"colour\": 1", ""), "((((");
    try testing.expectEqual(4 + loads, try check(testing.allocator, testing.io, path, "1.0.0", &.{ host, "riscv64-plan9" }, .user));
    // A symbol the library doesn't have; a source that isn't pinned.
    const sym = try putGrammarPlugin(a, &tmp, "sym", try grammarManifest(a, "sym", ", \"authors\": [\"A\"], \"tags\": [\"g\"]", ""), "(string) @string");
    var m = try std.fmt.allocPrint(a, "{s}/plugin.json", .{sym});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = m, .data = try std.mem.replaceOwned(u8, a, try grammarManifest(a, "sym", ", \"authors\": [\"A\"], \"tags\": [\"g\"]", ""), "tree_sitter_testgrammar", "tree_sitter_nope") });
    try testing.expectEqual(loads, try check(testing.allocator, testing.io, sym, "1.0.0", &.{host}, .user));
    for ([_][]const u8{
        \\, "source": { "repository": "http://example.org/g", "rev": "0123456789abcdef0123456789abcdef01234567" }
        ,
        \\, "source": { "repository": "https://example.org/g", "rev": "main" }
        ,
        \\, "source": { "repository": "https://example.org/g", "rev": "0123456789abcdef0123456789abcdef01234567", "path": "../x" }
        ,
        \\, "source": "https://example.org/g"
    }) |src| {
        m = try std.fmt.allocPrint(a, "{s}/plugin.json", .{sym});
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = m, .data = try grammarManifest(a, "sym", ", \"authors\": [\"A\"], \"tags\": [\"g\"]", src) });
        testing.expect(try check(testing.allocator, testing.io, sym, "1.0.0", &.{host}, .user) > 0) catch |e| {
            std.debug.print("taken: {s}\n", .{src});
            return e;
        };
    }
    // Lexer rules alone (#210): no library to want, no queries to compile.
    const lexed = try std.fmt.allocPrint(a, "{s}/lexed", .{std.fs.path.dirname(sym).?});
    try Io.Dir.cwd().createDirPath(testing.io, lexed);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{lexed}), .data =
        \\{ "schema": 1, "id": "lexed", "name": "L", "version": "1.0.0", "swala": ">=0.1.0", "authors": ["A"], "tags": ["l"],
        \\  "contributes": { "grammars": [ { "name": "l", "file_types": [".l"], "lexer": { "line_comments": ["#"] } } ] } }
    });
    try testing.expectEqual(0, try check(testing.allocator, testing.io, lexed, "1.0.0", &.{ host, "riscv64-plan9" }, .user));
    // A folder named by a path ending in `.` is the folder (review of #221).
    try testing.expectEqual(0, try check(testing.allocator, testing.io, try std.fmt.allocPrint(a, "{s}/.", .{lexed}), "1.0.0", &.{host}, .user));
    // A manifest over max_manifest, which swala wouldn't read.
    const big = try std.fmt.allocPrint(a, "{s}/big", .{std.fs.path.dirname(sym).?});
    try Io.Dir.cwd().createDirPath(testing.io, big);
    const padded = try std.mem.concat(a, u8, &.{ "{ \"schema\": 1, \"id\": \"big\", \"name\": \"B\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"authors\": [\"A\"], \"tags\": [\"b\"]", try a.alloc(u8, 0), "}" });
    const spaces = try a.alloc(u8, max_manifest);
    @memset(spaces, ' ');
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{big}), .data = try std.mem.concat(a, u8, &.{ padded[0 .. padded.len - 1], spaces, "}" }) });
    try testing.expect(try check(testing.allocator, testing.io, big, "1.0.0", &.{host}, .user) > 0);
    // A query pattern the highlighter leaves out is a problem; and this
    // system's library is checked even when the repo builds none for it.
    if (languages.Library.loads_grammars) {
        const off = try putGrammarPlugin(a, &tmp, "off", try grammarManifest(a, "off", ", \"authors\": [\"A\"], \"tags\": [\"g\"]", ""), "((string) @string (#unknown-match? @string \"x\"))");
        try testing.expectEqual(1, try check(testing.allocator, testing.io, off, "1.0.0", &.{host}, .user));
        try testing.expectEqual(1, try check(testing.allocator, testing.io, off, "1.0.0", &.{"riscv64-plan9"}, .user) - 1); // its library missing, and the pattern
    }
    // No folder, no manifest.
    try testing.expectEqual(1, try check(testing.allocator, testing.io, try std.fmt.allocPrint(a, "{s}/none", .{sym}), "1.0.0", &.{host}, .user));
}

test "check (#234): a module reached through a link out of its folder is refused" {
    // Links need privileges on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals warn
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    // Outside every plugin's folder: a good module, in a folder.
    try Io.Dir.cwd().createDirPath(testing.io, try std.fmt.allocPrint(a, "{s}/elsewhere", .{root}));
    const outside = try std.fmt.allocPrint(a, "{s}/elsewhere/p.wasm", .{root});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = outside, .data = @embedFile("testdata/plugins/draw.wasm") });
    const cases = [_]struct { module: []const u8, link: []const u8, target: []const u8, dir: bool }{
        // The module a link to a file outside; a folder on its path a link outside.
        .{ .module = "p.wasm", .link = "p.wasm", .target = outside, .dir = false },
        .{ .module = "lib/p.wasm", .link = "lib", .target = try std.fmt.allocPrint(a, "{s}/elsewhere", .{root}), .dir = true },
    };
    for (cases, 0..) |c, i| {
        const dir = try std.fmt.allocPrint(a, "{s}/pets{d}", .{ root, i });
        try Io.Dir.cwd().createDirPath(testing.io, dir);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{dir}), .data = try std.fmt.allocPrint(a,
            \\{{ "schema": 1, "id": "pets{d}", "name": "P", "version": "1.0.0", "swala": ">=0.1.0", "authors": ["A"], "tags": ["pet"],
            \\  "contributes": {{ "wasm": {{ "module": "{s}", "api": 1, "panels": [ {{ "id": "pets", "title": "Pets" }} ] }} }} }}
        , .{ i, c.module }) });
        try Io.Dir.cwd().symLink(testing.io, c.target, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, c.link }), .{ .is_directory = c.dir });
        try testing.expectEqual(1, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
        // Panels read it the same way.
        var why: []const u8 = "";
        try testing.expectError(error.NotInside, readModule(testing.allocator, testing.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, c.module }), dir.len + 1, &why));
    }
}

/// A plugin's module with one page of memory and a byte of data at
/// `offset` (an i32 constant, 3 bytes of LEB128).
fn data_at(comptime offset: *const [3]u8) []const u8 {
    return "\x00asm\x01\x00\x00\x00" ++ "\x01\x0a\x02\x60\x01\x7f\x01\x7f\x60\x01\x7e\x00" ++ "\x03\x03\x02\x00\x01" ++
        "\x05\x03\x01\x00\x01" ++ "\x07\x0f\x02\x04init\x00\x00\x04tick\x00\x01" ++
        "\x0a\x09\x02\x04\x00\x41\x00\x0b\x02\x00\x0b" ++ "\x0b\x09\x01\x00\x41" ++ offset ++ "\x0b\x01x";
}

test "check (#234): a plugin's code is read and checked" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals warn
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const cases = [_]struct { module: ?[]const u8, problems: usize }{
        .{ .module = @embedFile("testdata/plugins/draw.wasm"), .problems = 0 },
        // Not WebAssembly; missing.
        .{ .module = "not wasm", .problems = 1 },
        .{ .module = null, .problems = 1 },
        // A module importing what API 1 hasn't: WASI's fd_write.
        .{ .module = "\x00asm\x01\x00\x00\x00\x01\x04\x01\x60\x00\x00\x02\x23\x01\x16wasi_snapshot_preview1\x08fd_write\x00\x00", .problems = 1 },
        // One page of memory and a byte of data at its end, then past it:
        // the second can't start, so it isn't ok.
        .{ .module = data_at("\xff\xff\x03"), .problems = 0 },
        .{ .module = data_at("\x80\x80\x04"), .problems = 1 },
    };
    for (cases, 0..) |c, i| {
        const dir = try std.fmt.allocPrint(a, "{s}/pets{d}", .{ root, i });
        try Io.Dir.cwd().createDirPath(testing.io, dir);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{dir}), .data = try std.fmt.allocPrint(a,
            \\{{ "schema": 1, "id": "pets{d}", "name": "P", "version": "1.0.0", "swala": ">=0.1.0", "authors": ["A"], "tags": ["pet"],
            \\  "contributes": {{ "wasm": {{ "module": "p.wasm", "api": 1, "panels": [ {{ "id": "pets", "title": "Pets" }} ] }} }} }}
        , .{i}) });
        if (c.module) |m| try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/p.wasm", .{dir}), .data = m });
        try testing.expectEqual(c.problems, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
    }
}

test "check (#318): a grammar's library over its budget, a plugin over what an install takes, refused" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals warn
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    // Each case a plugin with a grammar, its library for another system
    // `lib` bytes (sparse: nothing written), `extra` bytes and `files`
    // files more; this system's library missing, so each case has that
    // problem and the budgets' on top.
    const other = if (builtin.cpu.arch == .aarch64) "x86_64-linux" else "aarch64-linux";
    const cases = [_]struct { lib: u64, extra: u64 = 0, files: usize = 0, over: usize }{
        .{ .lib = 1, .over = 0 },
        .{ .lib = max_library, .over = 0 },
        .{ .lib = max_library + 1, .over = 1 },
        // Past what an install unpacks, by bytes (the tar's headers
        // counted: a file a little under the limit still past it), then
        // by entries: 6 below the folder before these, at the limit
        // and one past it.
        .{ .lib = 1, .extra = plugin_archive.max_unpacked, .over = 1 },
        .{ .lib = 1, .extra = plugin_archive.max_unpacked - 4096, .over = 1 },
        .{ .lib = 1, .extra = plugin_archive.max_unpacked - 64 * 1024, .over = 0 },
        .{ .lib = 1, .files = plugin_archive.max_entries - 6, .over = 0 },
        .{ .lib = 1, .files = plugin_archive.max_entries - 5, .over = 1 },
    };
    var base: ?usize = null;
    for (cases, 0..) |c, i| {
        const dir = try std.fmt.allocPrint(a, "{s}/big{d}", .{ root, i });
        try Io.Dir.cwd().createDirPath(testing.io, try std.fmt.allocPrint(a, "{s}/grammars/big", .{dir}));
        try Io.Dir.cwd().createDirPath(testing.io, try std.fmt.allocPrint(a, "{s}/queries", .{dir}));
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{dir}), .data = try std.fmt.allocPrint(a,
            \\{{ "schema": 1, "id": "big{d}", "name": "B", "version": "1.0.0", "swala": ">=0.1.0", "authors": ["A"], "tags": ["big"],
            \\  "contributes": {{ "grammars": [ {{ "name": "big", "file_types": [".big"], "highlights": "queries/highlights.scm" }} ] }} }}
        , .{i}) });
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/queries/highlights.scm", .{dir}), .data = "(identifier) @variable\n" });
        const sparse = struct {
            fn make(path: []const u8, len: u64) !void {
                const f = try Io.Dir.cwd().createFile(testing.io, path, .{});
                defer f.close(testing.io);
                try f.setLength(testing.io, len);
            }
        };
        try sparse.make(try std.fmt.allocPrint(a, "{s}/grammars/big/{s}.so", .{ dir, other }), c.lib);
        if (c.extra > 0) try sparse.make(try std.fmt.allocPrint(a, "{s}/data.bin", .{dir}), c.extra);
        for (0..c.files) |k| try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/queries/q{d}.scm", .{ dir, k }), .data = "" });
        const n = try check(testing.allocator, testing.io, dir, "1.0.0", &.{other}, .user);
        const b = base orelse blk: {
            base = n;
            break :blk n;
        };
        try testing.expectEqual(b + c.over, n);
    }
}

test "check (#353 review): a file whose size can't be read is a problem, not a pass" {
    if (builtin.os.tag != .linux or std.os.linux.geteuid() == 0) return error.SkipZigTest; // root reads anything
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var counts: [2]usize = undefined;
    for (&counts, 0..) |*n, i| {
        const dir = try std.fmt.allocPrint(a, "{s}/locked{d}", .{ root, i });
        try Io.Dir.cwd().createDirPath(testing.io, try std.fmt.allocPrint(a, "{s}/data", .{dir}));
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plugin.json", .{dir}), .data = try std.fmt.allocPrint(a,
            \\{{ "schema": 1, "id": "locked{d}", "name": "L", "version": "1.0.0", "swala": ">=0.1.0", "authors": ["A"], "tags": ["l"] }}
        , .{i}) });
        const data = try std.fmt.allocPrintSentinel(a, "{s}/data", .{dir}, 0);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/blob", .{data}), .data = "x" });
        // The second's folder listed but not entered: its file's size unknown.
        if (i == 1) _ = std.os.linux.chmod(data, 0o600);
        defer _ = std.os.linux.chmod(data, 0o755);
        n.* = try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user);
    }
    try testing.expectEqual(counts[0] + 1, counts[1]);
}

test "a server's download (#99): this system's entry read and checked; the command made bin/<name>; bad entries left out" {
    const sys = @import("lsp/download.zig").system orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = "abababababababababababababababababababababababababababababababab";
    const ok = try std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "ra", "language": "rust", "command": ["rust-analyzer", "--stdio"],
        \\    "download": {{ "{s}": {{ "url": "https://example.org/ra.zip", "sha256": "{s}", "size": 1000, "format": "zip", "program": "bin/ra" }},
        \\                  "windows-x86_64": {{ "url": "nope" }} }} }} ] }} }}
    , .{ sys, hash });
    const p = (try parseTest(a, ok, "rust")).?;
    const s = p.language_servers[0];
    try testing.expectEqualStrings("/p/rust/bin/rust-analyzer", s.command[0]);
    try testing.expectEqualStrings("--stdio", s.command[1]);
    const d = s.download.?;
    try testing.expectEqualStrings("https://example.org/ra.zip", d.url);
    try testing.expectEqual(0xab, d.sha256[31]);
    try testing.expectEqual(1000, d.size);
    try testing.expectEqual(.zip, d.format);
    try testing.expectEqualStrings("bin/ra", d.program);

    // Each bad entry: warned of and left out; the server stays.
    const was = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = was;
    for ([_][]const u8{
        "\"url\": \"http://example.org/ra\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1, \"format\": \"gz\"",
        "\"url\": \"https://example.org/ra\", \"sha256\": \"ab\", \"size\": 1, \"format\": \"gz\"",
        "\"url\": \"https://example.org/ra\", \"sha256\": \"" ++ hash ++ "\", \"size\": 0, \"format\": \"gz\"",
        "\"url\": \"https://example.org/ra\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1, \"format\": \"rar\"",
        "\"url\": \"https://example.org/ra\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1, \"format\": \"zip\", \"program\": \"../ra\"",
        "\"url\": \"https://example.org/ra\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1, \"format\": \"tar.gz\"",
        "\"url\": \"https://example.org/ra\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1, \"format\": \"tar.xz\"",
    }) |entry| {
        const text = try std.fmt.allocPrint(a,
            \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
            \\  "contributes": {{ "language_servers": [ {{ "name": "ra", "language": "rust", "command": ["rust-analyzer"],
            \\    "download": {{ "{s}": {{ {s} }} }} }} ] }} }}
        , .{ sys, entry });
        const q = (try parseTest(a, text, "rust")).?;
        try testing.expect(q.language_servers[0].download == null);
        try testing.expectEqualStrings("rust-analyzer", q.language_servers[0].command[0]);
    }
}

test "a server's download (#359): a package unpacked whole, packages with it; bad ones left out" {
    const sys = @import("lsp/download.zig").system orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = "abababababababababababababababababababababababababababababababab";
    const pkg = "\"url\": \"https://registry.npmjs.org/p.tgz\", \"sha256\": \"" ++ hash ++ "\", \"size\": 10, \"format\": \"tar.gz\", \"program\": \"lib/cli.mjs\"";
    const with_ts = "{ \"name\": \"typescript\", \"url\": \"https://registry.npmjs.org/typescript.tgz\", \"sha256\": \"" ++ hash ++ "\", \"size\": 20 }";
    const manifest =
        \\{{ "schema": 1, "id": "ts", "name": "TS", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "tsls", "language": "typescript", "command": ["tsls", "--stdio"],
        \\    "download": {{ "{s}": {{ {s} }} }} }} ] }} }}
    ;
    const ok = try std.fmt.allocPrint(a, manifest, .{ sys, pkg ++ ", \"unpack\": \"all\", \"with\": [" ++ with_ts ++ "]" });
    const d = (try parseTest(a, ok, "ts")).?.language_servers[0].download.?;
    try testing.expect(d.whole);
    try testing.expectEqual(1, d.with.len);
    try testing.expectEqualStrings("typescript", d.with[0].name);
    try testing.expectEqualStrings("https://registry.npmjs.org/typescript.tgz", d.with[0].url);
    try testing.expectEqual(20, d.with[0].size);
    // Without "unpack": only the program, as before.
    const plain = try std.fmt.allocPrint(a, manifest, .{ sys, pkg });
    try testing.expect(!(try parseTest(a, plain, "ts")).?.language_servers[0].download.?.whole);

    const was = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = was;
    for ([_][]const u8{
        // Whole but neither a tar.gz nor a zip (#633); an unknown unpack.
        "\"url\": \"https://e.org/p\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1, \"format\": \"tar.xz\", \"program\": \"p\", \"unpack\": \"all\"",
        pkg ++ ", \"unpack\": \"some\"",
        // A package named as a path, not https, too many, not a list.
        pkg ++ ", \"with\": [{ \"name\": \"../x\", \"url\": \"https://e.org/x\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1 }]",
        pkg ++ ", \"with\": [{ \"name\": \"x\", \"url\": \"http://e.org/x\", \"sha256\": \"" ++ hash ++ "\", \"size\": 1 }]",
        pkg ++ ", \"with\": [" ++ with_ts ++ "," ++ with_ts ++ "," ++ with_ts ++ "," ++ with_ts ++ "," ++ with_ts ++ "]",
        pkg ++ ", \"with\": {}",
    }) |entry| {
        const text = try std.fmt.allocPrint(a, manifest, .{ sys, entry });
        const q = (try parseTest(a, text, "ts")).?;
        testing.expect(q.language_servers[0].download == null) catch |e| {
            std.debug.print("taken: {s}\n", .{entry});
            return e;
        };
    }
}

test "a Java server (#604): `${runtime}` first, its package unpacked whole; else left out" {
    const sys = @import("lsp/download.zig").system orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = "abababababababababababababababababababababababababababababababab";
    const pkg = "\"url\": \"https://e.org/jdtls.tar.gz\", \"sha256\": \"" ++ hash ++ "\", \"size\": 10, \"format\": \"tar.gz\", \"program\": \"plugins/launcher.jar\"";
    const manifest =
        \\{{ "schema": 1, "id": "java", "name": "Java", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "jdtls", "language": "java", "runtime": "java",
        \\    "command": [{s}, "-jar", "${{package}}/plugins/launcher.jar"],
        \\    "download": {{ "{s}": {{ {s} }} }} }} ] }} }}
    ;
    const ok = (try parseTest(a, try std.fmt.allocPrint(a, manifest, .{ "\"${runtime}\"", sys, pkg ++ ", \"unpack\": \"all\"" }), "java")).?;
    const sv = ok.language_servers[0];
    try testing.expectEqual(.java, sv.runtime.?);
    try testing.expectEqualStrings("/p/rust/bin/jdtls", sv.command[0]);
    try testing.expectEqualStrings("${package}/plugins/launcher.jar", sv.command[2]);

    const was = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = was;
    // A program named, not `${runtime}`; the package not unpacked whole.
    try testing.expectEqual(0, (try parseTest(a, try std.fmt.allocPrint(a, manifest, .{ "\"jdtls\"", sys, pkg ++ ", \"unpack\": \"all\"" }), "java")).?.language_servers.len);
    try testing.expectEqual(0, (try parseTest(a, try std.fmt.allocPrint(a, manifest, .{ "\"${runtime}\"", sys, pkg }), "java")).?.language_servers.len);
    // A debugger or composer on Java: not a runtime they take.
    const dbg = (try parseTest(a,
        \\{ "schema": 1, "id": "java", "name": "Java", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "debuggers": [ { "type": "java", "title": "Java", "languages": ["java"], "command": ["jdb"], "runtime": "java" } ] } }
    , "java")).?;
    try testing.expect(dbg.debuggers[0].runtime == null);
}

const zig_catalog =
    \\{ "schema": 1, "id": "zig", "name": "Zig", "version": "1.0.0", "swala": ">=0.1.0",
    \\  "contributes": { "language_servers": [ { "name": "zls", "language": "zig", "command": ["zls"], "catalog":
    \\    { "ask": ["zig", "version"],
    \\      "url": "https://releases.zigtools.org/v1/zls/select-version?zig_version=${answer}&compatibility=only-runtime",
    \\      "build": { "url": "/${arch}-${os}/tarball", "sha256": "/${arch}-${os}/shasum", "size": "/${arch}-${os}/size", "version": "/version", "message": "/message" },
    \\      "minisign": "RWR+9B91GBZ0zOjh6Lr17+zKf5BoSuFvrx2xSeDE57uIYvnKBGmMjOex",
    \\      "format": "tar.xz", "program": "zls" } } ] } }
;

test "a server's catalog (#611): the object read whole, its key parsed; the command made bin/<name> as a download's" {
    if (@import("lsp/download.zig").system == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = problems;
    const p = (try parseTest(a, zig_catalog, "zig")).?;
    try testing.expectEqual(before, problems);
    const s = p.language_servers[0];
    try testing.expectEqualStrings("/p/rust/bin/zls", s.command[0]); // parseTest's folder
    const d = s.download.?;
    const c = d.catalog.?;
    try testing.expectEqual(.tar_xz, d.format);
    try testing.expectEqualStrings("zls", d.program);
    try testing.expectEqualStrings("version", c.ask[1]);
    try testing.expectEqualStrings("/${arch}-${os}/shasum", c.build.sha256);
    try testing.expectEqualStrings("${url}.minisig", c.signature_url);
    const want = try minisign.PublicKey.parse("RWR+9B91GBZ0zOjh6Lr17+zKf5BoSuFvrx2xSeDE57uIYvnKBGmMjOex");
    try testing.expectEqualSlices(u8, &want.id, &c.key.id);
}

test "a server's catalog (#611): one described wrong left out, what's wrong named; the server stays, found on PATH" {
    if (@import("lsp/download.zig").system == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const was = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = was;
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "\"ask\": [\"zig\", \"version\"]", "\"ask\": \"zig\"", "ask isn't a list of program and arguments" },
        .{ "\"ask\": [\"zig\", \"version\"]", "\"ask\": [\"/bin/zig\"]", "ask's program isn't a name found on PATH" },
        .{ "https://releases.zigtools.org", "http://releases.zigtools.org", "url isn't an https:// URL with its host written out" },
        .{ "https://releases.zigtools.org", "https://${answer}", "url isn't an https:// URL with its host written out" },
        .{ "${answer}&", "${nope}&", "url takes a variable it can't (${answer} needs ask; ${os}, ${arch})" },
        .{ "\"url\": \"/${arch}", "\"uri\": \"/${arch}", "build.url, sha256 and size aren't JSON pointers (/a/b)" },
        .{ "\"/${arch}-${os}/shasum\"", "\"shasum\"", "build.url, sha256 and size aren't JSON pointers (/a/b)" },
        .{ "\"RWR+", "\"XX", "minisign isn't a minisign public key" },
        .{ "\"tar.xz\"", "\"rar\"", "format isn't gz, tar.gz, tar.xz, zip or none" },
        .{ "\"program\": \"zls\"", "\"program\": \"../zls\"", "program isn't a relative path in the archive" },
    }) |x| {
        const json = try std.mem.replaceOwned(u8, a, zig_catalog, x[0], x[1]);
        try testing.expect(!std.mem.eql(u8, json, zig_catalog));
        const s = (try parseTest(a, json, "zig")).?.language_servers[0];
        try testing.expect(s.download == null);
        try testing.expectEqualStrings("zls", s.command[0]);
        try testing.expect(std.mem.endsWith(u8, last_warning, try std.fmt.allocPrint(a, "{s}; left out", .{x[2]})));
    }
}

test "a server's catalog (#622): a name, the old \"zigtools\" too, refused: warned, left out, the server found on PATH" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const was = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = was;
    for ([_][]const u8{ "zigtools", "elsewhere" }) |name| {
        const before = problems;
        const text = try std.fmt.allocPrint(a,
            \\{{ "schema": 1, "id": "zig", "name": "Zig", "version": "1.0.0", "swala": ">=0.1.0",
            \\  "contributes": {{ "language_servers": [ {{ "name": "zls", "language": "zig", "command": ["zls"], "catalog": "{s}" }} ] }} }}
        , .{name});
        const p = (try parseTest(a, text, "zig")).?;
        try testing.expectEqual(before + 1, problems);
        try testing.expect(std.mem.indexOf(u8, last_warning, "not a catalog object") != null);
        try testing.expect(p.language_servers[0].download == null);
        try testing.expectEqualStrings("zls", p.language_servers[0].command[0]);
    }
}

test "a plugin's formatters (#101): a name, languages and a command, bin/ made absolute; bad ones left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "rust", "name": "R", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "formatters": [
        \\    { "name": "rustfmt", "languages": ["rust"], "command": ["rustfmt", "--emit=stdout"] },
        \\    { "name": "own", "languages": ["rust", "toml"], "command": ["bin/fmt"] },
        \\    { "name": "Bad Name", "languages": ["rust"], "command": ["x"] },
        \\    { "name": "nolang", "languages": [], "command": ["x"] },
        \\    { "name": "abs", "languages": ["rust"], "command": ["/usr/bin/x"] },
        \\    { "name": "up", "languages": ["rust"], "command": ["bin/../x"] },
        \\    7 ] } }
    , "rust")).?;
    try testing.expectEqual(2, p.formatters.len);
    try testing.expectEqualStrings("rustfmt", p.formatters[0].name);
    try testing.expectEqualStrings("--emit=stdout", p.formatters[0].command[1]);
    try testing.expectEqualStrings("/p/rust/bin/fmt", p.formatters[1].command[0]);
    try testing.expectEqualStrings("toml", p.formatters[1].languages[1]);
}

test "a plugin's runners (#571): a tag, languages, a command (bin/ made absolute), a title and a debug template; bad ones left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "go", "name": "G", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "runners": [
        \\    { "tag": "go-main", "title": "Go", "languages": ["go"], "command": ["go", "run", "${file}", "${args}"],
        \\      "debug": { "type": "go", "mode": "debug", "program": "${file}" } },
        \\    { "tag": "own", "languages": ["go"], "command": ["bin/run"] },
        \\    { "tag": "Bad Tag", "languages": ["go"], "command": ["x"] },
        \\    { "tag": "nocmd", "languages": ["go"] },
        \\    { "tag": "baddebug", "languages": ["go"], "command": ["x"], "debug": 3 },
        \\    { "tag": "notype", "languages": ["go"], "command": ["x"], "debug": { "program": "x" } } ] } }
    , "go")).?;
    try testing.expectEqual(4, p.runners.len);
    try testing.expectEqualStrings("go-main", p.runners[0].tag);
    try testing.expectEqualStrings("Go", p.runners[0].title);
    try testing.expectEqualStrings("${args}", p.runners[0].command[3]);
    try testing.expectEqualStrings("go", p.runners[0].debug.?.object.get("type").?.string);
    try testing.expectEqualStrings("/p/rust/bin/run", p.runners[1].command[0]);
    try testing.expectEqual(null, p.runners[1].debug);
    // A debug template that isn't an object with a type: the runner
    // kept, without Debug.
    try testing.expectEqualStrings("baddebug", p.runners[2].tag);
    try testing.expectEqual(null, p.runners[2].debug);
    try testing.expectEqual(null, p.runners[3].debug);
}

test "a plugin's test runners (#573): a Run All command (its program checked as the command's) and a result pattern with test and status groups; a bad one left out, the runner kept" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "go", "name": "G", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "runners": [
        \\    { "tag": "go-test", "languages": ["go"], "command": ["go", "test", "-run", "^${test}$"],
        \\      "all": ["bin/gotest", "./..."], "result_pattern": "^--- (?<status>PASS|FAIL): (?<test>\\S+)" },
        \\    { "tag": "nogroups", "languages": ["go"], "command": ["x"], "result_pattern": "^(\\w+)$" },
        \\    { "tag": "badall", "languages": ["go"], "command": ["x"], "all": [], "result_pattern": "(" } ] } }
    , "go")).?;
    try testing.expectEqual(3, p.runners.len);
    try testing.expectEqualStrings("/p/rust/bin/gotest", p.runners[0].all.?[0]);
    try testing.expectEqualStrings("^--- (?<status>PASS|FAIL): (?<test>\\S+)", p.runners[0].result_pattern.?);
    try testing.expectEqual(null, p.runners[1].result_pattern);
    try testing.expectEqual(null, p.runners[2].all);
    try testing.expectEqual(null, p.runners[2].result_pattern);
}

test "a grammar's runnables query (#571): a path inside the folder, read with the others; one outside refuses the grammar" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseTest(a, try withGrammars(a,
        \\{ "name": "go", "file_types": [".go"], "highlights": "h.scm", "runnables": "queries/runnables.scm" },
        \\{ "name": "gox", "file_types": [".gox"], "highlights": "h.scm", "runnables": "../r.scm" }
    ), "rust")).?;
    try testing.expectEqual(1, p.grammars.len);
    try testing.expectEqualStrings("/p/rust/queries/runnables.scm", p.grammars[0].runnables.?);
}

test "a plugin's linters (#102): when, a pattern with a line group; bad ones left out" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "rust", "name": "R", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "linters": [
        \\    { "name": "clippy", "languages": ["rust"], "command": ["lint", "{file}"], "when": "save",
        \\      "pattern": "^[^:]+:(?<line>\\d+):(?<column>\\d+): (?<severity>\\w+): (?<message>.*)$" },
        \\    { "name": "stdin", "languages": ["rust"], "command": ["lint"], "pattern": "(?<line>\\d+)" },
        \\    { "name": "noline", "languages": ["rust"], "command": ["x"], "pattern": "(?<col>\\d+)" },
        \\    { "name": "badre", "languages": ["rust"], "command": ["x"], "pattern": "(\\1)" },
        \\    { "name": "badwhen", "languages": ["rust"], "command": ["x"], "when": "never", "pattern": "(?<line>\\d+)" },
        \\    { "name": "nopattern", "languages": ["rust"], "command": ["x"] } ] } }
    , "rust")).?;
    try testing.expectEqual(2, p.linters.len);
    try testing.expect(!p.linters[0].on_open and p.linters[0].on_save);
    try testing.expect(p.linters[0].takesPath());
    try testing.expect(p.linters[1].on_open and p.linters[1].on_save and !p.linters[1].takesPath());
}

test "distribution plugins (#105): one downloads its servers into the user's servers folder" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var sys_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&sys_buf) orelse "none";
    const sum: [64]u8 = @splat('a');
    // swala ships none since #612; a distribution still may.
    const manifest = try std.fmt.allocPrint(testing.allocator,
        \\{{ "schema": 1, "id": "typescript", "name": "TypeScript", "version": "1.4.0", "swala": ">=0.1.0", "authors": ["x"], "tags": ["x"],
        \\  "contributes": {{ "language_servers": [ {{ "name": "typescript-language-server", "language": "typescript", "file_types": [".ts"],
        \\    "command": ["typescript-language-server", "--stdio"], "runtime": "node",
        \\    "settings": {{ "tsserver": {{ "fallbackPath": "${{download:typescript}}/lib/tsserver.js" }} }},
        \\    "download": {{ "{s}": {{ "url": "https://x/tls.tgz", "sha256": "{s}", "size": 10, "format": "tar.gz", "program": "package/lib/cli.mjs", "version": "6.1.0",
        \\      "with": [ {{ "name": "typescript", "url": "https://x/ts.tgz", "sha256": "{s}", "size": 10 }} ] }} }} }} ] }} }}
    , .{ sys, &sum, &sum });
    defer testing.allocator.free(manifest);
    try tmp.dir.createDirPath(testing.io, "dist/swala/plugins/typescript");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dist/swala/plugins/typescript/plugin.json", .data = manifest });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    const dist = try std.fmt.allocPrint(testing.allocator, "{s}/dist", .{root});
    defer testing.allocator.free(dist);
    const home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{root});
    defer testing.allocator.free(home);
    var set = try scan(testing.allocator, testing.io, .{ .xdg_data_home = home, .xdg_data_dirs = dist }, "0.5.0");
    defer set.deinit();
    const p = set.get("typescript").?;
    try testing.expectEqual(.distribution, p.source);
    // #603: in its version's folder, the one its pins name.
    if (@import("lsp/download.zig").system != null) {
        var vb: [64]u8 = undefined;
        const v = @import("lsp/installs.zig").versionName(&vb, p.language_servers[0].download.?);
        const want = try std.fmt.allocPrint(testing.allocator, "{s}/swala/servers/typescript/typescript-language-server/{s}/typescript-language-server", .{ home, v });
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, p.language_servers[0].command[0]);
    }
    // #359: TypeScript downloaded with it, its fallback.
    if (@import("lsp/download.zig").system != null) for (p.language_servers[0..1]) |s| {
        try testing.expectEqualStrings("typescript", s.download.?.with[0].name);
        try testing.expectEqualStrings("${download:typescript}/lib/tsserver.js", s.settings.?.object.get("tsserver").?.object.get("fallbackPath").?.string);
    };
}

test "plugins out (#612): a user's zig plugin finds what swala 0.10.0 downloaded for its own" {
    if (@import("builtin").os.tag != .linux or @import("lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    var sys_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&sys_buf).?;
    const sum: [64]u8 = @splat('a');
    const manifest = try std.fmt.allocPrint(testing.allocator,
        \\{{ "schema": 1, "id": "zig", "name": "Zig", "version": "1.1.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "zls", "language": "zig", "file_types": [".zig"], "command": ["zls"],
        \\    "download": {{ "{s}": {{ "url": "https://x/zls.tar.xz", "sha256": "{s}", "size": 10, "format": "tar.xz", "program": "zls", "version": "0.15.1" }} }} }} ] }} }}
    , .{ sys, &sum });
    defer testing.allocator.free(manifest);
    try tmp.dir.createDirPath(io, "home/swala/plugins/zig");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/zig/plugin.json", .data = manifest });
    // Where 0.10.0 put its shipped zig plugin's download.
    try tmp.dir.createDirPath(io, "home/swala/servers/zig/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/servers/zig/bin/zls", .data = "old" });
    const home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{root});
    defer testing.allocator.free(home);
    var set = try scan(testing.allocator, io, .{ .xdg_data_home = home, .xdg_data_dirs = "/nonexistent" }, "0.11.0");
    defer set.deinit();
    const s = set.get("zig").?.language_servers[0];
    const want = try std.fmt.allocPrint(testing.allocator, "{s}/swala/servers/zig/zls/migrated/zls", .{home});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, s.command[0]);
    var rb: [8]u8 = undefined;
    try testing.expectEqualStrings("old", try Io.Dir.cwd().readFile(io, want, &rb));
    // Moved: 0.10.0's folder is gone.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "home/swala/servers/zig/bin", .{}));
}

test "plugins out (#612 review): a user's plugin's own bin/ wins over 0.10.0's shipped download" {
    if (@import("builtin").os.tag != .linux or @import("lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    var sys_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&sys_buf).?;
    const sum: [64]u8 = @splat('a');
    const manifest = try std.fmt.allocPrint(testing.allocator,
        \\{{ "schema": 1, "id": "zig", "name": "Zig", "version": "1.1.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "zls", "language": "zig", "file_types": [".zig"], "command": ["zls"],
        \\    "download": {{ "{s}": {{ "url": "https://x/zls.tar.xz", "sha256": "{s}", "size": 10, "format": "tar.xz", "program": "zls", "version": "0.15.1" }} }} }} ] }} }}
    , .{ sys, &sum });
    defer testing.allocator.free(manifest);
    try tmp.dir.createDirPath(io, "home/swala/plugins/zig/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/zig/plugin.json", .data = manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/zig/bin/zls", .data = "own" });
    try tmp.dir.createDirPath(io, "home/swala/servers/zig/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/servers/zig/bin/zls", .data = "old" });
    const home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{root});
    defer testing.allocator.free(home);
    var set = try scan(testing.allocator, io, .{ .xdg_data_home = home, .xdg_data_dirs = "/nonexistent" }, "0.11.0");
    defer set.deinit();
    var rb: [8]u8 = undefined;
    try testing.expectEqualStrings("own", try Io.Dir.cwd().readFile(io, set.get("zig").?.language_servers[0].command[0], &rb));
}

/// A zig plugin in the user's folder under `root`/home, its own
/// `bin/` holding what `setup` puts there; scanned; its zls command.
fn ownBinCommand(tmp: *testing.TmpDir, root: []const u8, setup: *const fn (Io.Dir) anyerror!void, out: []u8) ![]const u8 {
    const io = testing.io;
    var sys_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&sys_buf).?;
    const sum: [64]u8 = @splat('a');
    const manifest = try std.fmt.allocPrint(testing.allocator,
        \\{{ "schema": 1, "id": "zig", "name": "Zig", "version": "1.1.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "zls", "language": "zig", "file_types": [".zig"], "command": ["zls"],
        \\    "download": {{ "{s}": {{ "url": "https://x/zls.tar.xz", "sha256": "{s}", "size": 10, "format": "tar.xz", "program": "zls", "version": "0.15.1" }} }} }} ] }} }}
    , .{ sys, &sum });
    defer testing.allocator.free(manifest);
    try tmp.dir.createDirPath(io, "home/swala/plugins/zig/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/zig/plugin.json", .data = manifest });
    var bin = try tmp.dir.openDir(io, "home/swala/plugins/zig/bin", .{});
    defer bin.close(io);
    try setup(bin);
    const home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{root});
    defer testing.allocator.free(home);
    var set = try scan(testing.allocator, io, .{ .xdg_data_home = home, .xdg_data_dirs = "/nonexistent" }, "0.11.0");
    defer set.deinit();
    const ls = set.get("zig").?.language_servers[0];
    const cmd = ls.command[0];
    @memcpy(out[0..cmd.len], cmd);
    // Kept where it was: nothing downloaded into the plugin's folder.
    if (std.mem.indexOf(u8, cmd, "/plugins/zig/bin/") != null) try testing.expectEqual(null, ls.download);
    return out[0..cmd.len];
}

test "plugins out (#606 review): a program that's a relative link to a file beside it still runs: its plugin's own bin/ kept" {
    if (@import("builtin").os.tag != .linux or @import("lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const cmd = try ownBinCommand(&tmp, root, struct {
        fn f(bin: Io.Dir) !void {
            try bin.writeFile(testing.io, .{ .sub_path = "real-zls", .data = "own" });
            try bin.symLink(testing.io, "real-zls", "zls", .{});
        }
    }.f, &out);
    var rb: [8]u8 = undefined;
    try testing.expectEqualStrings("own", try Io.Dir.cwd().readFile(testing.io, cmd, &rb));
}

test "plugins out (#606 review): a program that can't be copied stays the one that runs" {
    if (@import("builtin").os.tag != .linux or @import("lsp/download.zig").system == null) return error.SkipZigTest;
    // Root reads what it can't.
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const cmd = try ownBinCommand(&tmp, root, struct {
        fn f(bin: Io.Dir) !void {
            try bin.writeFile(testing.io, .{ .sub_path = "zls", .data = "own", .flags = .{ .permissions = .fromMode(0o111) } });
        }
    }.f, &out);
    try testing.expect(std.mem.endsWith(u8, cmd, "/plugins/zig/bin/zls"));
    // Never a home outside `servers/` (#606 review).
    try testing.expectEqual(null, @import("lsp/installs.zig").homeOf(cmd));
}

test "plugins out (#612): a plugin installed over a version folder runs its current" {
    if (@import("builtin").os.tag != .linux or @import("lsp/download.zig").system == null) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    var sys_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&sys_buf).?;
    const sum: [64]u8 = @splat('a');
    const manifest = try std.fmt.allocPrint(testing.allocator,
        \\{{ "schema": 1, "id": "zig", "name": "Zig", "version": "1.1.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "zls", "language": "zig", "file_types": [".zig"], "command": ["zls"],
        \\    "download": {{ "{s}": {{ "url": "https://x/zls.tar.xz", "sha256": "{s}", "size": 10, "format": "tar.xz", "program": "zls", "version": "0.15.1" }} }} }} ] }} }}
    , .{ sys, &sum });
    defer testing.allocator.free(manifest);
    try tmp.dir.createDirPath(io, "home/swala/plugins/zig");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/zig/plugin.json", .data = manifest });
    try tmp.dir.createDirPath(io, "home/swala/servers/zig/zls/0.14.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/servers/zig/zls/0.14.0/zls", .data = "kept" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/servers/zig/zls/current", .data = "0.14.0" });
    const home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{root});
    defer testing.allocator.free(home);
    var set = try scan(testing.allocator, io, .{ .xdg_data_home = home, .xdg_data_dirs = "/nonexistent" }, "0.11.0");
    defer set.deinit();
    const want = try std.fmt.allocPrint(testing.allocator, "{s}/swala/servers/zig/zls/0.14.0/zls", .{home});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, set.get("zig").?.language_servers[0].command[0]);
}

test "servers by version (#603): a user's plugin's download in the servers folder too, its old bin/ moved there once; no data folder, no download" {
    if (@import("builtin").os.tag != .linux or @import("lsp/download.zig").system == null) return error.SkipZigTest;
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    var sys_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&sys_buf).?;
    const sum: [64]u8 = @splat('a');
    const manifest = try std.fmt.allocPrint(testing.allocator,
        \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "ra", "language": "rust", "file_types": [".rs"], "command": ["rust-analyzer"],
        \\    "download": {{ "{s}": {{ "url": "https://x/ra.gz", "sha256": "{s}", "size": 10, "format": "gz", "version": "2025-01-06" }} }} }} ] }} }}
    , .{ sys, &sum });
    defer testing.allocator.free(manifest);
    try tmp.dir.createDirPath(io, "home/swala/plugins/rust/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/rust/plugin.json", .data = manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/swala/plugins/rust/bin/rust-analyzer", .data = "old" });
    const home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{root});
    defer testing.allocator.free(home);
    // Not the machine's distribution plugins (#611: an installed older
    // swala's warn).
    var set = try scan(testing.allocator, io, .{ .xdg_data_home = home, .xdg_data_dirs = "/nonexistent" }, "0.5.0");
    defer set.deinit();
    const s = set.get("rust").?.language_servers[0];
    try testing.expectEqualStrings("2025-01-06", s.download.?.version);
    // Copied as "migrated" (#606 review): it runs until the pin's
    // download, which it isn't; the plugin's own bin/ left as it was.
    const want = try std.fmt.allocPrint(testing.allocator, "{s}/swala/servers/rust/rust-analyzer/migrated/rust-analyzer", .{home});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, s.command[0]);
    var rb: [8]u8 = undefined;
    try testing.expectEqualStrings("old", try Io.Dir.cwd().readFile(io, want, &rb));
    try testing.expectEqualStrings("old", try tmp.dir.readFile(io, "home/swala/plugins/rust/bin/rust-analyzer", &rb));
    // The pin is still wanted: not there.
    const OnPath = struct {
        pub fn call(_: @This(), _: []const u8) bool {
            return false;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const wants = try @import("lsp/installs.zig").wantsOf(arena.allocator(), io, "rust", set.get("rust").?.language_servers, OnPath{});
    try testing.expectEqual(1, wants.len);
    // No data folder: nowhere to put a download.
    var none = try scan(testing.allocator, io, .{ .xdg_data_dirs = home }, "0.5.0");
    defer none.deinit();
    try testing.expectEqual(null, none.get("rust").?.language_servers[0].download);
}

test "a manifest's settings (#298 review): a setting's warning names its plugin's folder; an integer's bounds compared as integers" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "pets", "name": "Pets", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "settings": { "properties": { "pets.nodefault": { "type": "boolean" } } } } }
    , "pets");
    try testing.expect(std.mem.startsWith(u8, last_warning, "/p/rust/plugin.json: "));
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "pets", "name": "Pets", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "settings": { "properties": {
        \\    "pets.big": { "type": "integer", "minimum": 0, "maximum": 9007199254740992, "default": 1 } } } } }
    , "pets")).?;
    const st = &p.settings.properties[0];
    try testing.expect(st.fits(.{ .integer = 9007199254740992 }));
    try testing.expect(!st.fits(.{ .integer = 9007199254740993 }));
    try testing.expect(!st.fits(.{ .integer = -1 }));
}

test "a manifest's settings (#298 review): one key inside another for the same server refused, both named; siblings kept" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "python", "name": "Python", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {
        \\    "settings": { "properties": {
        \\      "python.analysis.mode": { "type": "string", "default": "a", "server": "pyright" },
        \\      "python.analysis.extra": { "type": "boolean", "default": true, "server": "pyright" },
        \\      "python.analysis": { "type": "boolean", "default": true, "server": "pyright" } } },
        \\    "language_servers": [ { "name": "pyright", "language": "python", "file_types": [".py"], "command": ["pyright-langserver", "--stdio"] } ] } }
    , "python")).?;
    try testing.expectEqual(2, p.settings.properties.len);
    try testing.expect(std.mem.indexOf(u8, last_warning, "python.analysis") != null and std.mem.indexOf(u8, last_warning, "python.analysis.mode") != null);
}

test "a manifest's settings (#332 review): a key left out (not the plugin's) doesn't take a key inside it with it" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(),
        \\{ "schema": 1, "id": "python", "name": "Python", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {
        \\    "settings": { "properties": {
        \\      "python": { "type": "boolean", "default": true, "server": "pyright" },
        \\      "python.analysis": { "type": "boolean", "default": true, "server": "pyright" } } },
        \\    "language_servers": [ { "name": "pyright", "language": "python", "file_types": [".py"], "command": ["pyright-langserver", "--stdio"] } ] } }
    , "python")).?;
    try testing.expectEqual(1, p.settings.properties.len);
    try testing.expectEqualStrings("python.analysis", p.settings.properties[0].key);
}

test "plugin icon (#360): plugin.json's icon a path in its folder; check reads it: missing, too large, not an image are problems" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const dir = try std.fmt.allocPrint(a, "{s}/iconed", .{root});
    try Io.Dir.cwd().createDirPath(testing.io, dir);
    const manifest = try std.fmt.allocPrint(a, "{s}/plugin.json", .{dir});
    const write = struct {
        fn f(m: []const u8, icon: []const u8) !void {
            var b: [512]u8 = undefined;
            try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = m, .data = try std.fmt.bufPrint(&b,
                \\{{ "schema": 1, "id": "iconed", "name": "I", "version": "1.0.0", "swala": ">=0.1.0", "authors": ["A"], "tags": ["i"], "icon": {s},
                \\  "contributes": {{ "grammars": [ {{ "name": "i", "file_types": [".i"], "lexer": {{ "line_comments": ["#"] }} }} ] }} }}
            , .{icon}) });
        }
    }.f;
    const svg = try std.fmt.allocPrint(a, "{s}/icon.svg", .{dir});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = svg, .data = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\"><path fill=\"#f00\" d=\"M2 2h20v20H2z\"/></svg>" });
    try write(manifest, "\"icon.svg\"");
    const text = try Io.Dir.cwd().readFileAlloc(testing.io, manifest, a, .limited(4096));
    const p = (try parse(a, text, "iconed", dir, .user, "1.0.0")).?;
    try testing.expectEqualStrings(svg, p.icon);
    try testing.expectEqual(0, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
    // Outside its folder, not a string, not an image's name: left out, a problem.
    for ([_][]const u8{ "\"../icon.svg\"", "\"/etc/icon.svg\"", "3", "\"icon.gif\"" }) |bad| {
        try write(manifest, bad);
        const t = try Io.Dir.cwd().readFileAlloc(testing.io, manifest, a, .limited(4096));
        try testing.expectEqualStrings("", (try parse(a, t, "iconed", dir, .user, "1.0.0")).?.icon);
        try testing.expectEqual(1, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
    }
    // Missing, not an image, too large.
    try write(manifest, "\"none.svg\"");
    try testing.expectEqual(1, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = svg, .data = "not an icon" });
    try write(manifest, "\"icon.svg\"");
    try testing.expectEqual(1, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
    const big = try a.alloc(u8, plugin_icon.max_bytes + 10);
    @memset(big, ' ');
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = svg, .data = big });
    try testing.expectEqual(1, try check(testing.allocator, testing.io, dir, "1.0.0", &.{}, .user));
}

test "debuggers (#325): a full one read; a bad type, no languages, a command outside bin/, a bad runtime or configuration left out, warned" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\{ "schema": 1, "id": "lldb", "name": "LLDB", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": { "debuggers": [
        \\    { "type": "lldb-dap", "title": "LLDB", "languages": ["c", "zig"], "command": ["bin/lldb-dap", "--x"],
        \\      "install_hint": "apt install lldb", "runtime": "node",
        \\      "configurations": [ { "name": "Debug the file", "request": "launch", "program": "${file}" },
        \\                          { "name": "no request" }, 3, { "name": "two\nlines", "request": "attach" },
        \\                          { "name": "nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn", "request": "launch" } ] },
        \\    { "type": "Bad Type", "languages": ["c"], "command": ["x"] },
        \\    { "type": "nolang", "command": ["x"] },
        \\    { "type": "slash", "languages": ["c"], "command": ["/usr/bin/x"] },
        \\    { "type": "dots", "languages": ["c"], "command": ["bin/../x"] },
        \\    { "type": "rt", "languages": ["c"], "command": ["x"], "runtime": "python", "title": 3 },
        \\    7 ] } }
    ;
    const p = (try parseTest(a, manifest, "lldb")).?;
    try testing.expectEqual(2, p.debuggers.len);
    const d = p.debuggers[0];
    try testing.expectEqualStrings("lldb-dap", d.type);
    try testing.expectEqualStrings("LLDB", d.title);
    try testing.expectEqualStrings("apt install lldb", d.install_hint);
    try testing.expect(std.fs.path.isAbsolute(d.command[0]) and std.mem.endsWith(u8, d.command[0], "/bin/lldb-dap"));
    try testing.expectEqual(.node, d.runtime.?);
    try testing.expectEqual(1, d.configurations.len);
    try testing.expectEqualStrings("Debug the file", d.configurations[0].object.get("name").?.string);
    // The bad runtime and title left out alone: the debugger stays.
    try testing.expectEqualStrings("rt", p.debuggers[1].type);
    try testing.expect(p.debuggers[1].runtime == null);
    try testing.expectEqualStrings("", p.debuggers[1].title);
}

test "composers (#513): a full one read; off by default; default only for a distribution's plugin; a bad one left out alone, warned" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\{ "schema": 1, "id": "claude", "name": "Claude", "version": "1.0.0", "swala": ">=0.1.0", "off_by_default": true,
        \\  "contributes": { "composers": [
        \\    { "name": "claude", "title": "Claude", "command": ["claude-agent-acp"], "install_hint": "npm install -g x", "runtime": "node", "default": true },
        \\    { "name": "own", "command": ["bin/agent", "--acp"] },
        \\    { "name": "Bad Name", "command": ["x"] },
        \\    { "name": "nocommand" },
        \\    { "name": "slash", "command": ["/usr/bin/x"] },
        \\    { "name": "dots", "command": ["bin/../x"] },
        \\    { "name": "rough", "command": ["x"], "title": "two\nlines", "runtime": "python", "default": "yes", "extra": 1 },
        \\    7 ] } }
    ;
    const user = (try parseTest(a, manifest, "claude")).?;
    try testing.expect(user.off_by_default);
    try testing.expectEqual(3, user.composers.len);
    const c = user.composers[0];
    try testing.expectEqualStrings("claude", c.name);
    try testing.expectEqualStrings("Claude", c.title);
    try testing.expectEqualStrings("claude-agent-acp", c.command[0]);
    try testing.expectEqualStrings("npm install -g x", c.install_hint);
    try testing.expectEqual(.node, c.runtime.?);
    // A plugin of the user's own can't make itself the default.
    try testing.expect(!c.default);
    try testing.expect(std.fs.path.isAbsolute(user.composers[1].command[0]) and std.mem.endsWith(u8, user.composers[1].command[0], "/bin/agent"));
    // Bad title, runtime and default left out alone: the composer stays.
    const rough = user.composers[2];
    try testing.expectEqualStrings("rough", rough.name);
    try testing.expectEqualStrings("", rough.title);
    try testing.expect(rough.runtime == null and !rough.default);

    const shipped = (try parse(a, manifest, "claude", "/usr/share/swala/plugins/claude", .distribution, "0.3.0")).?;
    try testing.expect(shipped.composers[0].default);

    // At most max_composers; off_by_default must be a boolean.
    var many: std.Io.Writer.Allocating = .init(a);
    try many.writer.writeAll("{ \"schema\": 1, \"id\": \"many\", \"name\": \"M\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"off_by_default\": \"yes\", \"contributes\": { \"composers\": [");
    for (0..max_composers + 2) |i| try many.writer.print("{s}{{ \"name\": \"c{d}\", \"command\": [\"x\"] }}", .{ if (i > 0) "," else "", i });
    try many.writer.writeAll("] } }");
    const m = (try parseTest(a, many.written(), "many")).?;
    try testing.expectEqual(max_composers, m.composers.len);
    try testing.expect(!m.off_by_default);
}

test "a server's download on musl (#580): only a -musl entry offered; none, no download" {
    const sys = @import("lsp/download.zig").system orelse return error.SkipZigTest;
    const dl = @import("lsp/download.zig");
    const was = dl.libc;
    defer dl.libc = was;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = "abababababababababababababababababababababababababababababababab";
    const both = try std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "md", "name": "Md", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "mk", "language": "markdown", "command": ["marksman", "server"],
        \\    "download": {{ "{s}": {{ "url": "https://example.org/glibc", "sha256": "{s}", "size": 10, "format": "none" }},
        \\                  "{s}-musl": {{ "url": "https://example.org/musl", "sha256": "{s}", "size": 10, "format": "none" }} }} }} ] }} }}
    , .{ sys, hash, sys, hash });
    const glibc_only = try std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "md", "name": "Md", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "mk", "language": "markdown", "command": ["marksman", "server"],
        \\    "download": {{ "{s}": {{ "url": "https://example.org/glibc", "sha256": "{s}", "size": 10, "format": "none" }} }} }} ] }} }}
    , .{ sys, hash });
    dl.libc = .glibc;
    try testing.expectEqualStrings("https://example.org/glibc", (try parseTest(a, both, "md")).?.language_servers[0].download.?.url);
    dl.libc = .musl;
    try testing.expectEqualStrings("https://example.org/musl", (try parseTest(a, both, "md")).?.language_servers[0].download.?.url);
    try testing.expectEqual(null, (try parseTest(a, glibc_only, "md")).?.language_servers[0].download);
}

test "a download's vars (#633): this system's values for ${download.<name>}; bad ones leave the download out" {
    const sys = @import("lsp/download.zig").system orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = "abababababababababababababababababababababababababababababababab";
    const manifest =
        \\{{ "schema": 1, "id": "java", "name": "Java", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "jdtls", "language": "java", "command": ["jdtls", "-configuration", "${{package}}/${{download.config}}"],
        \\    "download": {{ "{s}": {{ "url": "https://e.org/j.tar.gz", "sha256": "{s}", "size": 10, "format": "tar.gz", "program": "bin/jdtls", "vars": {s} }} }} }} ] }} }}
    ;
    const ok = (try parseTest(a, try std.fmt.allocPrint(a, manifest, .{ sys, hash, "{ \"config\": \"config_linux\" }" }), "java")).?;
    const vars = ok.language_servers[0].download.?.vars;
    try testing.expectEqual(1, vars.len);
    try testing.expectEqualStrings("config", vars[0].name);
    try testing.expectEqualStrings("config_linux", vars[0].value);

    const was = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = was;
    for ([_][]const u8{ "[\"config\"]", "{ \"Bad Name\": \"x\" }", "{ \"config\": 1 }", "{ \"config\": \"a\\nb\" }" }) |bad|
        try testing.expect((try parseTest(a, try std.fmt.allocPrint(a, manifest, .{ sys, hash, bad }), "java")).?.language_servers[0].download == null);
}
