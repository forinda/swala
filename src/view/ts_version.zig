// SPDX-License-Identifier: MIT

//! TypeScript: Select TypeScript Version… (#537), as VS Code's: the
//! palette lists swala's TypeScript (the `typescript` plugin's
//! typescript-language-server over its pinned TypeScript), the project's
//! (`node_modules/typescript`: a tsserver for TypeScript 6 and older,
//! TypeScript 7's own `tsc --lsp` for 7 and newer) and TypeScript 7 (the
//! plugin's pinned native `tsc`), the one in force marked. One chosen is
//! written into the folder's `.swala/config.json` (`language_servers`
//! for TypeScript, TSX, JavaScript and JSX): a key gated by the folder's
//! trust, so an untrusted folder is refused here and its choice never
//! read. The config reloads and the servers start again with it
//! (`Servers.reconfigure`).
//! typescript-language-server's version notification and where its
//! tsserver comes from: https://github.com/typescript-language-server/typescript-language-server#typescriptversion-notification

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Config = @import("../config.zig").Config;
const settings_window = @import("../settings_window.zig");

/// The languages the `typescript` plugin serves, with their servers'
/// names past the plugin's ("typescript-language-server" + suffix,
/// "typescript-7" + suffix) and file types.
pub const languages = [_]struct { name: []const u8, suffix: []const u8, file_types: []const u8 }{
    .{ .name = "typescript", .suffix = "", .file_types = "[\".ts\", \".mts\", \".cts\"]" },
    .{ .name = "typescriptreact", .suffix = "-tsx", .file_types = "[\".tsx\"]" },
    .{ .name = "javascript", .suffix = "-js", .file_types = "[\".js\", \".mjs\", \".cjs\"]" },
    .{ .name = "javascriptreact", .suffix = "-jsx", .file_types = "[\".jsx\"]" },
};

/// TypeScript 7's native package for this system, as npm names it
/// (`@typescript/typescript-<os>-<cpu>`), its program `lib/tsc`.
pub const native_tsc = "node_modules/@typescript/typescript-" ++ switch (@import("builtin").os.tag) {
    .windows => "win32",
    .macos => "darwin",
    else => |t| @tagName(t),
} ++ "-" ++ switch (@import("builtin").cpu.arch) {
    .x86_64 => "x64",
    .aarch64 => "arm64",
    else => |a| @tagName(a),
} ++ "/lib/tsc" ++ if (@import("builtin").os.tag == .windows) ".exe" else "";

/// Largest `node_modules/typescript/package.json` read.
pub const max_package = 64 * 1024;

const untrusted = "Trust this folder to choose its TypeScript version: an untrusted folder's language servers aren't read from its settings.";

pub const Kind = enum {
    /// typescript-language-server over swala's pinned TypeScript.
    swala,
    /// typescript-language-server over the project's tsserver (≤ 6).
    project,
    /// The project's TypeScript 7 `tsc --lsp`.
    project_7,
    /// The plugin's pinned TypeScript 7 `tsc`.
    typescript_7,
};

pub const Option = struct {
    kind: Kind,
    label: []const u8,
    detail: []const u8,
};

pub const State = struct {
    /// What the palette lists while it's in `.typescript` mode.
    options: [4]Option = undefined,
    len: usize = 0,
    current: ?Kind = null,
    arena: std.heap.ArenaAllocator.State = .{},

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.arena.promote(gpa).deinit();
        s.* = undefined;
    }
};

/// The version in a download's file name: "typescript-5.9.3.tgz",
/// "typescript-linux-x64-7.1.2.tgz" → "5.9.3", "7.1.2"; null otherwise.
pub fn versionInUrl(url: []const u8) ?[]const u8 {
    const base = std.fs.path.basenamePosix(url);
    if (!std.mem.endsWith(u8, base, ".tgz")) return null;
    const stem = base[0 .. base.len - 4];
    const dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse return null;
    const v = stem[dash + 1 ..];
    _ = std.SemanticVersion.parse(v) catch return null;
    return v;
}

/// The project's TypeScript: its version (from
/// `node_modules/typescript/package.json`, a regular file of at most
/// `max_package`, `version` a semantic version) and whether what its
/// kind of server needs is there (`lib/tsserver.js` before 7, its
/// native `native_tsc` from 7: run without Node). Null without one.
pub fn projectVersion(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir) ?struct { version: []const u8, major: usize, runnable: bool } {
    const st = root.statFile(io, "node_modules/typescript/package.json", .{}) catch return null;
    if (st.kind != .file or st.size > max_package) return null;
    const text = root.readFileAlloc(io, "node_modules/typescript/package.json", a, .limited(max_package)) catch return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return null;
    if (parsed != .object) return null;
    const v = parsed.object.get("version") orelse return null;
    if (v != .string) return null;
    const sv = std.SemanticVersion.parse(v.string) catch return null;
    // ponytail: the native package where npm hoists it; one a pnpm
    // store keeps under `node_modules/.pnpm/` isn't found yet.
    const need = if (sv.major >= 7) native_tsc else "node_modules/typescript/lib/tsserver.js";
    const runnable = if (root.statFile(io, need, .{})) |n| n.kind == .file else |_| false;
    return .{ .version = v.string, .major = sv.major, .runnable = runnable };
}

/// The choice in force for TypeScript files, from the config's server.
pub fn currentOf(c: *const Config, project: bool) Kind {
    const ls = for (c.language_servers) |ls| {
        if (std.mem.eql(u8, ls.language, "typescript")) break ls;
    } else return if (project) .project else .swala;
    if (ls.server) |n| if (std.mem.startsWith(u8, n, "typescript-7")) return .typescript_7;
    if (ls.binary) |b| if (b.path) |p| if (std.mem.indexOf(u8, p, "node_modules") != null) return .project_7;
    if (ls.settings) |v| if (v == .object) if (v.object.get("tsserver")) |t| if (t == .object and t.object.get("path") != null) return .swala;
    return if (project) .project else .swala;
}

/// `select_typescript_version`: the palette of versions.
pub fn request(v: *View) !void {
    if (!v.hasProject()) return;
    const fs = v.files orelse return v.say(.info, "Open a folder to choose its TypeScript version.", .{});
    if (!v.trust.trusts(v.project.root)) return v.say(.warning, untrusted, .{});
    const gpa = v.editor.gpa;
    var arena = v.ts_version.arena.promote(gpa);
    _ = arena.reset(.retain_capacity);
    defer v.ts_version.arena = arena.state;
    const a = arena.allocator();
    const io = fs.io;
    var root = std.Io.Dir.cwd().openDir(io, v.project.root, .{}) catch return v.say(.info, "The folder open can't be read.", .{});
    defer root.close(io);
    const c = fs.config;
    const p = for (c.enabled) |p| {
        if (std.mem.eql(u8, p.id, "typescript")) break p;
    } else return v.say(.info, "The TypeScript plugin is off: turn it on in Plugins to choose a version.", .{});
    var swala_v: ?[]const u8 = null;
    var ts7_v: ?[]const u8 = null;
    var has_7 = false;
    for (p.language_servers) |s| {
        // Only where swala's copy is what's downloaded (an absolute
        // program): `${download:typescript}` is filled beside it.
        if (std.mem.eql(u8, s.name, "typescript-language-server")) if (s.download) |d| if (d.with.len > 0 and std.fs.path.isAbsolute(s.command[0])) {
            swala_v = versionInUrl(d.with[0].url) orelse "";
        };
        if (std.mem.eql(u8, s.name, "typescript-7")) {
            has_7 = true;
            if (s.download) |d| ts7_v = versionInUrl(d.url);
        }
    }
    const st = &v.ts_version;
    st.len = 0;
    const add = struct {
        fn add(s: *State, al: std.mem.Allocator, kind: Kind, comptime fmt: []const u8, ver: ?[]const u8, detail: []const u8) !void {
            s.options[s.len] = .{ .kind = kind, .label = if (ver) |x| try std.fmt.allocPrint(al, fmt ++ " ({s})", .{x}) else fmt, .detail = detail };
            s.len += 1;
        }
    }.add;
    if (swala_v) |sv| try add(st, a, .swala, "Use swala's Version", if (sv.len > 0) sv else null, "typescript-language-server with the TypeScript swala brings");
    const proj = projectVersion(a, io, root);
    if (proj) |pv| if (pv.runnable) {
        if (pv.major >= 7)
            try add(st, a, .project_7, "Use the Project's Version", pv.version, "TypeScript 7's own language server, the project's native tsc --lsp")
        else
            try add(st, a, .project, "Use the Project's Version", pv.version, "typescript-language-server with node_modules/typescript");
    };
    if (has_7) try add(st, a, .typescript_7, "Use TypeScript 7", ts7_v, "TypeScript 7's native tsc --lsp, which swala brings: no Node needed");
    if (st.len == 0) return v.say(.info, "No TypeScript to choose here: swala's isn't installed on this system and the folder has none.", .{});
    st.current = currentOf(c, proj != null and proj.?.runnable and proj.?.major < 7);
    if (st.current == .project_7 and (proj == null or proj.?.major < 7)) st.current = null;
    try v.openPalette(.typescript);
}

/// The palette in `.typescript` mode.
pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !void {
    const st = &v.ts_version;
    const items = try f.arena.alloc(zui.widgets.PaletteItem, st.len);
    var initial: ?usize = null;
    for (st.options[0..st.len], items, 0..) |o, *it, i| {
        const cur = st.current == o.kind;
        if (cur) initial = i;
        it.* = .{ .label = o.label, .detail = if (cur) try std.fmt.allocPrint(f.arena, "Current: {s}", .{o.detail}) else o.detail };
    }
    const chosen = try zui.widgets.palette(f, @import("../view.zig").palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "TypeScript version", .placeholder = "Select the TypeScript version this folder uses", .return_focus = v.palette_return, .initial = initial }) orelse return;
    try choose(v, st.options[chosen].kind);
}

/// `kind` written for the folder's four languages; refused, said, in an
/// untrusted folder (its `language_servers` aren't read until trusted).
pub fn choose(v: *View, kind: Kind) !void {
    if (!v.hasProject()) return v.say(.info, "Open a folder to choose its TypeScript version.", .{});
    if (!v.trust.trusts(v.project.root)) return v.say(.warning, untrusted, .{});
    const fs = v.files orelse return;
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var edits: [languages.len]settings_window.Edit = undefined;
    for (languages, &edits) |l, *e| {
        const value: ?[]const u8 = switch (kind) {
            // Named, not taken out (#556 review): a pick of TypeScript 7
            // in the user's settings would come through otherwise.
            .project => try std.fmt.allocPrint(a, "\"typescript:typescript-language-server{s}\"", .{l.suffix}),
            .swala => try std.fmt.allocPrint(a, "{{ \"server\": \"typescript:typescript-language-server{s}\", \"settings\": {{ \"tsserver\": {{ \"path\": \"${{download:typescript}}/lib/tsserver.js\" }} }} }}", .{l.suffix}),
            .typescript_7 => try std.fmt.allocPrint(a, "\"typescript:typescript-7{s}\"", .{l.suffix}),
            .project_7 => try std.fmt.allocPrint(a, "{{ \"command\": [\"tsc\", \"--lsp\", \"--stdio\"], \"file_types\": {s}, \"binary\": {{ \"path\": \"${{workspaceFolder}}/" ++ native_tsc ++ "\" }} }}", .{l.file_types}),
        };
        e.* = .{ .key = l.name, .value = value };
    }
    // All four in one write, read again once.
    settings_window.writeFolderSettingsIn(gpa, fs.io, v.project.root, "language_servers", &edits) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Link => v.say(.warning, "The folder's .swala is a link: nothing written.", .{}),
        error.Broken => v.say(.warning, ".swala/config.json isn't a JSON object: nothing written. Fix it, then choose again.", .{}),
        else => v.say(.warning, "The TypeScript version couldn't be written to .swala/config.json: {t}.", .{e}),
    };
    v.settings_wrote = true;
    v.say(.info, "TypeScript: {s}, written to .swala/config.json; its language servers start again with it.", .{switch (kind) {
        .swala => "swala's version",
        .project, .project_7 => "the project's version",
        .typescript_7 => "TypeScript 7",
    }});
}

const testing = std.testing;

test "versionInUrl (#537): an npm tarball's version, else none" {
    try testing.expectEqualStrings("5.9.3", versionInUrl("https://registry.npmjs.org/typescript/-/typescript-5.9.3.tgz").?);
    try testing.expectEqualStrings("7.1.2", versionInUrl("https://registry.npmjs.org/@typescript/typescript-linux-x64/-/typescript-linux-x64-7.1.2.tgz").?);
    try testing.expectEqual(null, versionInUrl("https://example.com/typescript-latest.tgz"));
    try testing.expectEqual(null, versionInUrl("https://example.com/typescript-5.9.3.zip"));
    try testing.expectEqual(null, versionInUrl(""));
}

test "projectVersion (#537): node_modules/typescript's version and what runs it; hostile package.json files are none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    try testing.expectEqual(null, projectVersion(a, io, tmp.dir));
    try tmp.dir.createDirPath(io, "node_modules/typescript/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/typescript/package.json", .data = "{ \"name\": \"typescript\", \"version\": \"5.8.2\" }" });
    // No tsserver.js: there, not runnable.
    try testing.expect(!projectVersion(a, io, tmp.dir).?.runnable);
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/typescript/lib/tsserver.js", .data = "" });
    const five = projectVersion(a, io, tmp.dir).?;
    try testing.expectEqualStrings("5.8.2", five.version);
    try testing.expectEqual(5, five.major);
    try testing.expect(five.runnable);
    // 7: its own tsc, not a tsserver.
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/typescript/package.json", .data = "{ \"version\": \"7.1.2\" }" });
    try testing.expect(!projectVersion(a, io, tmp.dir).?.runnable);
    // Node's shim alone isn't enough: the native program is run.
    try tmp.dir.createDirPath(io, "node_modules/.bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/.bin/tsc", .data = "" });
    try testing.expect(!projectVersion(a, io, tmp.dir).?.runnable);
    try tmp.dir.createDirPath(io, std.fs.path.dirname(native_tsc).?);
    try tmp.dir.writeFile(io, .{ .sub_path = native_tsc, .data = "" });
    try testing.expect(projectVersion(a, io, tmp.dir).?.runnable);
    // Not JSON, not an object, no version, not a version, too big, a folder.
    for ([_][]const u8{ "{", "[]", "{}", "{\"version\": 7}", "{\"version\": \"seven\"}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/typescript/package.json", .data = bad });
        try testing.expectEqual(null, projectVersion(a, io, tmp.dir));
    }
    const big = try a.alloc(u8, max_package + 1);
    @memset(big, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/typescript/package.json", .data = big });
    try testing.expectEqual(null, projectVersion(a, io, tmp.dir));
    try tmp.dir.deleteFile(io, "node_modules/typescript/package.json");
    try tmp.dir.createDirPath(io, "node_modules/typescript/package.json");
    try testing.expectEqual(null, projectVersion(a, io, tmp.dir));
}

test "currentOf (#537): the choice in force, from the config's TypeScript server" {
    const cases = [_]struct { []const u8, bool, Kind }{
        .{ "{}", false, .swala },
        .{ "{}", true, .project },
        .{ "{ \"language_servers\": { \"typescript\": { \"command\": [\"tls\"], \"settings\": { \"tsserver\": { \"path\": \"/x\" } } } } }", true, .swala },
        .{ "{ \"language_servers\": { \"typescript\": { \"command\": [\"tls\"], \"settings\": { \"tsserver\": { \"fallbackPath\": \"/x\" } } } } }", true, .project },
        .{ "{ \"language_servers\": { \"typescript\": { \"command\": [\"tsc\"], \"binary\": { \"path\": \"${workspaceFolder}/node_modules/.bin/tsc\" } } } }", false, .project_7 },
    };
    for (cases) |k| {
        var c = try Config.parse(testing.allocator, k[0], "config.json");
        defer c.deinit();
        try testing.expectEqual(k[2], currentOf(&c, k[1]));
    }
}
