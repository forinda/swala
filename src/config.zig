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
//!   "tab_width": 4,                      // 1 to 16
//!   "line_numbers": true,
//!   "languages": { "markdown": { "tab_width": 2 } },
//!   "file_types": { ".jsonl": "json", "Zonfile": "zig" },
//!   "language_servers": {                // by LSP language id (#46)
//!     "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] },
//!     "zig": null,                       // no zls (built in when on PATH)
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
const Io = std.Io;
const jsonc = @import("jsonc.zig");
const languages = @import("syntax/languages.zig");

const log = std.log.scoped(.swala);

/// What `set_option` changes while swala runs.
pub const Options = struct {
    /// Columns between tab stops, 1 to 16.
    tab_width: u8 = 4,
    /// Line numbers in a gutter left of the text.
    line_numbers: bool = true,

    pub const SetError = error{ UnknownOption, BadValue };

    /// Sets option `name` to `value`.
    pub fn set(o: *Options, name: []const u8, value: std.json.Value) SetError!void {
        if (std.mem.eql(u8, name, "tab_width")) {
            o.tab_width = tabWidth(value) orelse return error.BadValue;
        } else if (std.mem.eql(u8, name, "line_numbers")) {
            if (value != .bool) return error.BadValue;
            o.line_numbers = value.bool;
        } else return error.UnknownOption;
    }

    /// `value` as a tab width, if it is one.
    fn tabWidth(value: std.json.Value) ?u8 {
        if (value != .integer or value.integer < 1 or value.integer > max_tab_width) return null;
        return @intCast(value.integer);
    }

    pub const max_tab_width = 16;
};

/// One language's own settings.
/// Where the settings the settings window shows come from.
pub const From = struct {
    font: ?layersMod.Kind = null,
    theme: ?layersMod.Kind = null,
    tab_width: ?layersMod.Kind = null,
    line_numbers: ?layersMod.Kind = null,
};

/// The theme drawn in the desktop's light and dark color schemes: a
/// name (`default`, `dark`, `light`, a theme file's) for each.
pub const Themes = struct { light: []const u8 = "default", dark: []const u8 = "default" };

pub const Language = struct { name: []const u8, tab_width: ?u8 = null };

/// Files named `pattern` (an extension with its dot, else a whole file
/// name; `.eslintrc` is both) are in `language`.
pub const FileType = struct { pattern: []const u8, language: []const u8 };

/// A language server to run (#46): `language_servers` in config.json.
pub const LanguageServer = struct {
    /// The LSP language id (`zig`, `rust`, `typescript`): the key.
    language: []const u8,
    /// The program and its arguments; null turns the language's server
    /// off (`"zig": null`: no built-in zls).
    command: ?[]const []const u8,
    /// The files it takes (as `file_types`' patterns: `.rs`, `Cargo.lock`);
    /// none: the files swala knows to be in `language`.
    file_types: []const []const u8 = &.{},
};

/// Limits on `language_servers` (untrusted, as all of config.json).
pub const max_language_servers = 64;
pub const max_args = 64;
pub const max_arg_len = 4096;

pub const Config = struct {
    /// Holds the strings; null for the defaults.
    arena: ?std.heap.ArenaAllocator = null,
    /// Fonts, as `$SWALA_FONT` (which wins over it).
    font: []const u8 = "monospace",
    /// The theme for each of the desktop's color schemes (#81).
    theme: Themes = .{},
    options: Options = .{},
    languages: []const Language = &.{},
    file_types: []const FileType = &.{},
    language_servers: []const LanguageServer = &.{},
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
    /// The kind of layer `apply` is reading (`load` sets it).
    kind: layersMod.Kind = .user,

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
            } else if (std.mem.eql(u8, key, "tab_width") or std.mem.eql(u8, key, "line_numbers")) {
                if (c.options.set(key, v)) {
                    if (key[0] == 't') c.from.tab_width = c.kind else c.from.line_numbers = c.kind;
                } else |_| log.warn("{s}: {s}: {s}; left out", .{ file, key, if (key[0] == 't') "not a whole number from 1 to 16" else "not true or false" });
            } else if (std.mem.eql(u8, key, "languages")) {
                const over = try parseLanguages(a, v, file);
                // A setting left out or refused keeps the one below.
                for (over) |*l| if (l.tab_width == null) for (c.languages) |old| {
                    if (std.mem.eql(u8, old.name, l.name)) l.tab_width = old.tab_width;
                };
                c.languages = try merge(Language, "name", a, c.languages, over);
            } else if (std.mem.eql(u8, key, "file_types")) {
                c.file_types = try merge(FileType, "pattern", a, c.file_types, try parseFileTypes(a, v, file));
            } else if (std.mem.eql(u8, key, "language_servers")) {
                const all = try merge(LanguageServer, "language", a, c.language_servers, try parseLanguageServers(a, v, file));
                c.language_servers = all[0..@min(all.len, max_language_servers)];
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
                if (std.mem.eql(u8, f.key_ptr.*, "tab_width")) {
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

    fn parseLanguageServers(a: std.mem.Allocator, v: std.json.Value, file: []const u8) error{OutOfMemory}![]const LanguageServer {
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
            if (val != .object) {
                log.warn("{s}: language_servers.{s}: not an object or null; left out", .{ file, name });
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
                } else log.warn("{s}: language_servers.{s}.{s}: not a setting; left out", .{ file, name, k });
            }
            const cmd = ls.command orelse &.{};
            if (bad or cmd.len == 0 or cmd[0].len == 0) {
                if (!bad) log.warn("{s}: language_servers.{s}: no command; left out", .{ file, name });
                continue;
            }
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
        var c: Config = .{};
        errdefer c.deinit();
        for (layers, 0..) |l, i| {
            const bit = @as(u16, 1) << @intCast(@min(i, 15));
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ l.path, file_name }) catch file_name;
            const text = l.dir.readFileAlloc(io, file_name, gpa, .limited(max_size)) catch |e| switch (e) {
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
            try c.apply(gpa, text, name);
            if (!c.usable) c.broken |= bit;
            c.usable = before;
        }
        c.usable = c.broken == 0;
        return c;
    }

    const max_size = 1 << 20;

    /// The tab width for files in `language` (null: none known).
    pub fn tabWidthFor(c: *const Config, language: ?[]const u8) u8 {
        const lang = languages.byName(language orelse return c.options.tab_width) orelse return c.options.tab_width;
        for (c.languages) |l| if (std.mem.eql(u8, l.name, lang.names[0])) return l.tab_width orelse c.options.tab_width;
        return c.options.tab_width;
    }

    /// The language `file_types` gives a file at `path`, if any.
    pub fn languageFor(c: *const Config, path: []const u8) ?*const languages.Language {
        const base = std.fs.path.basename(path);
        for (c.file_types) |t| {
            const hit = if (t.pattern[0] == '.')
                std.ascii.endsWithIgnoreCase(base, t.pattern)
            else
                std.mem.eql(u8, base, t.pattern);
            if (hit) return languages.byName(t.language);
        }
        return null;
    }
};

/// Every setting's key, as config.json writes it.
pub const settings = [_][]const u8{ "font", "theme", "tab_width", "line_numbers", "languages", "file_types", "language_servers" };

/// A folder settings are read from (`layers.zig`).
const layersMod = @import("layers.zig");
pub const Layer = layersMod.Layer;

/// The file's name in the config directory.
pub const file_name = "config.json";

const testing = std.testing;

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
    try testing.expectEqual(d.options, c.options);
    try testing.expectEqual(0, c.languages.len);
    try testing.expectEqual(0, c.file_types.len);
    try testing.expectEqual(0, c.language_servers.len);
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
