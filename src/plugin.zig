// SPDX-License-Identifier: MIT

//! Plugins (#96, E40 #85): a folder each, `plugin.json` saying what it
//! contributes. This story reads language servers and file types; the
//! other kinds (themes, icon sets, formatters, linters) come with their
//! stories and are passed over quietly until then.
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
const Io = std.Io;
const jsonc = @import("jsonc.zig");
const config = @import("config.zig");
const layers = @import("layers.zig");
const languages = @import("syntax/languages.zig");

const log = std.log.scoped(.swala);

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
};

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
    /// Words to find it by (`rust`, `language-server`): `validId`'s form.
    tags: []const []const u8 = &.{},
    /// Its file types for languages swala knows (others it leaves out).
    file_types: []const config.FileType = &.{},
    language_servers: []const Server = &.{},
};

/// A manifest's size limit, in bytes.
pub const max_manifest = 256 * 1024;
/// Language servers read from one manifest; the rest are left out.
pub const max_servers = 16;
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
            log.warn("{s}/plugin.json:{d}:{d}: not JSON; plugin left out", .{ path, place.line, place.column });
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
    const version = str(o, "version") orelse return refuse(path, "version: not a string");
    _ = std.SemanticVersion.parse(version) catch return refuse(path, "version: not a version (1.2.0)");
    const range = str(o, "swala") orelse return refuse(path, "swala: not a string");
    const ok = fits(range, swala_version) orelse return refuse(path, "swala: not a version range (>=0.3.0 <0.5.0)");
    if (!ok) {
        log.warn("{s}/plugin.json: for swala {s}, not {s}; plugin left out", .{ path, range, swala_version });
        return null;
    }
    var p: Plugin = .{ .id = own_id, .name = name, .version = version, .path = path, .source = source };
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "contributes")) {
            if (e.value_ptr.* != .object) {
                log.warn("{s}/plugin.json: contributes: not an object; left out", .{path});
                continue;
            }
            try contributions(a, &p, e.value_ptr.object);
        } else if (std.mem.eql(u8, k, "authors")) {
            p.authors = try stringsOf(a, path, k, e.value_ptr.*, max_authors, authorOk);
        } else if (std.mem.eql(u8, k, "tags")) {
            p.tags = try stringsOf(a, path, k, e.value_ptr.*, max_tags, tagOk);
        } else if (!known(k, &.{ "schema", "id", "name", "version", "swala", "description", "publisher", "license", "homepage" }))
            log.warn("{s}/plugin.json: {s}: not a setting; left out", .{ path, k });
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
                log.warn("{s}/plugin.json: contributes.file_types: not an object; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(config.FileType) = .empty;
            var fit = v.object.iterator();
            while (fit.next()) |f| {
                if (out.items.len == max_file_types) break;
                const pattern = f.key_ptr.*;
                if (pattern.len == 0 or f.value_ptr.* != .string) {
                    log.warn("{s}/plugin.json: contributes.file_types.{s}: not a language's name; left out", .{ p.path, pattern });
                    continue;
                }
                // A language swala has no grammar for: its server's file
                // types still take these files.
                const lang = languages.byName(f.value_ptr.string) orelse continue;
                try out.append(a, .{ .pattern = pattern, .language = lang.names[0] });
            }
            p.file_types = out.items;
        } else if (std.mem.eql(u8, k, "language_servers")) {
            if (v != .array) {
                log.warn("{s}/plugin.json: contributes.language_servers: not a list; left out", .{p.path});
                continue;
            }
            var out: std.ArrayList(Server) = .empty;
            for (v.array.items, 0..) |item, i| {
                if (out.items.len == max_servers) {
                    log.warn("{s}/plugin.json: contributes.language_servers: over {d}; the rest left out", .{ p.path, max_servers });
                    break;
                }
                if (try server(a, p.path, i, item)) |s| try out.append(a, s);
            }
            p.language_servers = out.items;
        } else if (known(k, &.{ "formatters", "linters", "themes", "icon_sets" })) {
            log.debug("{s}/plugin.json: contributes.{s}: not used yet", .{ p.path, k });
        } else log.warn("{s}/plugin.json: contributes.{s}: not a kind of contribution; left out", .{ p.path, k });
    }
}

fn server(a: std.mem.Allocator, path: []const u8, i: usize, v: std.json.Value) error{OutOfMemory}!?Server {
    if (v != .object) {
        log.warn("{s}/plugin.json: language_servers[{d}]: not an object; left out", .{ path, i });
        return null;
    }
    const o = v.object;
    const name = str(o, "name") orelse "";
    const language = str(o, "language") orelse "";
    if (!validId(name) or !languageId(language)) {
        log.warn("{s}/plugin.json: language_servers[{d}]: no name (a-z, 0-9 and -) or language id; left out", .{ path, i });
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
                    log.warn("{s}/plugin.json: language_servers.{s}.{s}: not a list of strings within limits; server left out", .{ path, name, k });
                    return null;
                },
            };
            if (k[0] == 'c') s.command = list else s.file_types = list;
        } else if (std.mem.eql(u8, k, "settings")) {
            if (config.deeperThan(e.value_ptr.*, config.max_settings_depth)) {
                log.warn("{s}/plugin.json: language_servers.{s}.settings: nested over {d} deep; left out", .{ path, name, config.max_settings_depth });
            } else s.settings = e.value_ptr.*;
        } else if (!known(k, &.{ "name", "language", "download", "install_hint" }))
            log.warn("{s}/plugin.json: language_servers.{s}.{s}: not a setting; left out", .{ path, name, k });
    }
    if (s.command.len == 0) {
        log.warn("{s}/plugin.json: language_servers.{s}: no command; server left out", .{ path, name });
        return null;
    }
    const program = s.command[0];
    if (std.mem.startsWith(u8, program, "bin/")) {
        const base = program["bin/".len..];
        if (base.len == 0 or std.mem.indexOfScalar(u8, base, '/') != null or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
            log.warn("{s}/plugin.json: language_servers.{s}.command: not a program in bin/; server left out", .{ path, name });
            return null;
        }
        const cmd = try a.dupe([]const u8, s.command);
        cmd[0] = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, program });
        s.command = cmd;
    } else if (program.len == 0 or std.mem.indexOfScalar(u8, program, '/') != null) {
        log.warn("{s}/plugin.json: language_servers.{s}.command: neither a program's name nor bin/<name>; server left out", .{ path, name });
        return null;
    }
    return s;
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
        log.warn("{s}/plugin.json: {s}: not a list; left out", .{ path, key });
        return &.{};
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (out.items.len == max) {
            log.warn("{s}/plugin.json: {s}: over {d}; the rest left out", .{ path, key, max });
            break;
        }
        if (item == .string and ok(item.string)) try out.append(a, item.string) else log.warn("{s}/plugin.json: {s}: an entry that isn't one; left out", .{ path, key });
    }
    return out.items;
}

fn authorOk(s: []const u8) bool {
    if (s.len == 0 or s.len > max_author or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |ch| if (ch < ' ' or ch == 0x7f) return false;
    return true;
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
    log.warn("{s}/plugin.json: {s}; plugin left out", .{ path, why });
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

    var roots: std.ArrayList(struct { []const u8, Source }) = .empty;
    if (absolute(places.xdg_data_home)) |h| {
        try roots.append(a, .{ try std.fmt.allocPrint(a, "{s}/swala/plugins", .{std.mem.trimEnd(u8, h, "/")}), .user });
    } else if (absolute(places.home)) |h| try roots.append(a, .{ try std.fmt.allocPrint(a, "{s}/.local/share/swala/plugins", .{std.mem.trimEnd(u8, h, "/")}), .user });
    const dirs = if (places.xdg_data_dirs) |d| (if (d.len == 0) "/usr/local/share:/usr/share" else d) else "/usr/local/share:/usr/share";
    var it = std.mem.splitScalar(u8, dirs, ':');
    while (it.next()) |d| if (absolute(d)) |dir|
        try roots.append(a, .{ try std.fmt.allocPrint(a, "{s}/swala/plugins", .{std.mem.trimEnd(u8, dir, "/")}), .distribution });

    for (roots.items) |r| {
        const root, const source = r;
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
                log.warn("{s}/{s}: a link; plugins must be folders of their own, left out", .{ root, e.name });
                continue;
            }
            if (e.kind != .directory) continue;
            if (seen.contains(e.name)) {
                log.info("{s}/{s}: another copy is used", .{ root, e.name });
                continue;
            }
            if (found.items.len == max_plugins) {
                log.warn("{s}: over {d} plugins; the rest left out", .{ root, max_plugins });
                break;
            }
            const id = try a.dupe(u8, e.name);
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, id });
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const manifest = std.fmt.bufPrint(&name_buf, "{s}/plugin.json", .{id}) catch continue;
            // A regular file only: opening a FIFO would wait for a writer.
            const st = dir.statFile(io, manifest, .{}) catch |err| {
                log.warn("{s}/plugin.json: {t}; plugin left out", .{ path, err });
                continue;
            };
            if (st.kind != .file) {
                log.warn("{s}/plugin.json: not a regular file; plugin left out", .{path});
                continue;
            }
            const text = dir.readFileAlloc(io, manifest, a, .limited(max_manifest)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("{s}/plugin.json: {t}; plugin left out", .{ path, err });
                    continue;
                },
            };
            const p = try parse(a, text, id, path, source, swala_version) orelse continue;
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

test "a manifest gives its servers and file types" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = (try parseTest(arena.allocator(), rust_manifest, "rust")).?;
    try testing.expectEqualStrings("Rust", p.name);
    try testing.expectEqualStrings("1.2.0", p.version);
    try testing.expectEqualStrings("/p/rust", p.path);
    try testing.expectEqual(1, p.language_servers.len);
    const s = p.language_servers[0];
    try testing.expectEqualStrings("rust-analyzer", s.name);
    try testing.expectEqualStrings("rust", s.language);
    try testing.expectEqualStrings(".rs", s.file_types[0]);
    try testing.expectEqualStrings("rust-analyzer", s.command[0]);
    try testing.expect(s.settings.?.object.get("checkOnSave").?.bool);
    // `.rs` is for a language swala has no grammar for: only its server uses it.
    try testing.expectEqual(1, p.file_types.len);
    try testing.expectEqualStrings(".ron", p.file_types[0].pattern);
    try testing.expectEqualStrings("json", p.file_types[0].language);
}

fn withCommand(a: std.mem.Allocator, cmd: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "1.0.0", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [
        \\    {{ "name": "ra", "language": "rust", "command": {s} }},
        \\    {{ "name": "ok", "language": "go", "command": ["gopls"] }} ] }} }}
    , .{cmd});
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
        \\  "contributes": { "bogus": [], "formatters": [], "linters": [], "icon_sets": [],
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
