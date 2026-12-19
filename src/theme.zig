// SPDX-License-Identifier: MIT

//! swala's theme: zui's `Theme` (the window's colors and a style per kind
//! of code token, `zui.Theme.Syntax`) plus styles for capture names a
//! theme file names (`keyword.control.import`), and the way a
//! highlighter's capture names find their style.
//!
//! A capture name is dotted, most general first. Its style is that of
//! the longest prefix the theme knows, whole components only:
//! `keyword.control.import` takes `keyword.control` if the theme styles
//! it, else `keyword`. The theme knows its file's names, the
//! `zui.Theme.Syntax` names, and aliases for the names grammars' queries
//! use (`boolean` is a constant, `text.title` a heading); on a tie the
//! file's name wins. A name it doesn't know at all (`spell`) paints
//! nothing. Highlighters resolve each capture once (`resolve`), so
//! drawing is a table lookup (`style`).
//!
//! A theme is a pair (#81, `Pair`): a light and a dark variant, drawn as
//! the desktop's color scheme says. Its files are JSON, `<name>-light.json`
//! and `<name>-dark.json` (or one `<name>.json` for both), in `themes/` of
//! each settings layer (`layers.zig`), the user's
//! `$XDG_CONFIG_HOME/swala/themes/` (`~/.config` without it) first, then
//! the machine's and the shipped ones: a file the user has replaces the
//! shipped one. Picked with `"theme": "<name>"` in config.json
//! (`config.zig`), or `{ "light": "<name>", "dark": "<name>" }`; `default`
//! is `vscode` (#213: VS Code's Dark Modern and Light Modern, built in,
//! `theme_vscode.zig`; `vscode-dark` and `vscode-light` to inherit), `zui`
//! zui's two presets, `dark` and `light` one of them always:
//!
//! ```json
//! {
//!   "inherits": "dark",
//!   "palette": { "pink": "#f5c2e7" },
//!   "ui": { "background": "#11111b", "accent": "pink" },
//!   "syntax": {
//!     "keyword": "pink",
//!     "comment": { "italic": false },
//!     "keyword.control.import": { "color": "#cba6f7", "bold": true }
//!   }
//! }
//! ```
//!
//! - `inherits`: `dark`, `light` (the presets) or another theme file's
//!   name; `dark` when left out.
//! - `variant`: `light` or `dark`, which of a pair it is; what it
//!   inherits when left out.
//! - `palette`: names for colors, used anywhere a color goes.
//! - `ui`: the window's colors, by `zui.Theme.Colors` field.
//! - `terminal` (#94): the integrated terminal's colors, by name
//!   (`black` … `white`, `bright_black` … `bright_white`, `foreground`,
//!   `background`, `cursor`, `selection`); what's left out comes from what
//!   the file inherits, at the bottom `terminal/colors.zig`'s presets for
//!   its variant. Its normal colors are checked as syntax colors are.
//! - `syntax`: a color, or `color`, `bold`, `italic`; what's left out
//!   comes from the name's nearest parent in this theme, the file's own
//!   settings included (`keyword.control.import` from `keyword.control`
//!   if the file sets it, else from `keyword`). At most `max_rules`
//!   names.
//!
//! Colors are `#rrggbb` or `#rrggbbaa`. Files are read defensively: a
//! key swala doesn't know, a bad color or a value of the wrong kind is
//! logged with its place (`syntax.string`) and left out, the rest of the
//! file applies; a file that isn't JSON, too big, or inheriting in a
//! circle is an error.
//!
//! Prefix matching as Helix and Neovim do it:
//! https://docs.helix-editor.com/themes.html#scopes

const std = @import("std");
const icons_mod = @import("icons.zig");
const region = @import("region.zig");
const term_colors = @import("terminal/colors.zig");
const plugin = @import("plugin.zig");
const zui = @import("zui");

const log = std.log.scoped(.swala);

const TokenStyle = zui.Theme.TokenStyle;
const vscode = @import("theme_vscode.zig");
const Role = zui.Theme.Syntax;

/// What a capture is drawn as: an index into the theme's styles.
/// `plain` is the text color, over whatever was beneath.
pub const Style = u16;
pub const plain: Style = 0;

/// The styles of the roles come first, after `plain`.
const roles = std.enums.values(Role);

/// Capture names grammars' queries use that aren't a role's name, and
/// the role they're drawn as. Both of nvim-treesitter's schemes: the
/// older `text.*` (Markdown's queries) and the `markup.*` replacing it.
const aliases = [_]struct { []const u8, Role }{
    .{ "boolean", .constant },
    .{ "character", .string },
    .{ "constant.macro", .macro },
    .{ "constructor", .type },
    .{ "function.macro", .macro },
    .{ "markup.heading", .heading },
    .{ "markup.italic", .emphasis },
    .{ "markup.link", .link },
    .{ "markup.raw", .literal },
    .{ "markup.strong", .strong },
    .{ "module", .namespace },
    .{ "string.escape", .escape },
    .{ "string.special.key", .property },
    .{ "tag.attribute", .attribute },
    .{ "tag.delimiter", .punctuation },
    .{ "text.emphasis", .emphasis },
    .{ "text.literal", .literal },
    .{ "text.reference", .link },
    .{ "text.strong", .strong },
    .{ "text.title", .heading },
    .{ "text.uri", .link },
    .{ "variable.member", .property },
};

/// A capture name a theme file styles, beyond the roles.
pub const Rule = struct { name: []const u8, style: TokenStyle };

pub const Theme = struct {
    /// The window's colors and the roles' styles.
    ui: zui.Theme,
    /// From the theme file, in its order.
    rules: []const Rule = &.{},
    /// Made for high contrast (#269: `"high_contrast": true`): swala
    /// doesn't raise its colors again.
    high_contrast: bool = false,
    /// The terminal's colors a theme file set (#94); null: the presets
    /// for its variant (`terminalColors`).
    terminal: ?term_colors.Colors = null,
    /// File icons' colors by kind a theme file set (#356, `ui.icons`);
    /// null: the defaults (`icons.colorOf`).
    icons: std.EnumArray(icons_mod.Kind, ?zui.Color) = .initFill(null),
    /// The title bar's, activity bar's, side bar's, panel's and status
    /// bar's own colors a theme file set (#357, `ui.<region>`).
    regions: region.Regions = .initFill(.{}),
    /// Changes' colors a theme file set (#414, `ui.diff`); unset ones
    /// the defaults (`diff_colors.resolve`).
    diff: @import("diff_colors.zig").Own = .{},
    /// Owns `rules` and their names, for a loaded theme.
    arena: ?*std.heap.ArenaAllocator = null,

    /// The integrated terminal's colors in this theme (#94).
    pub fn terminalColors(t: *const Theme) term_colors.Colors {
        return t.terminal orelse term_colors.forUi(&t.ui);
    }

    pub const dark: Theme = .{ .ui = .dark };
    pub const light: Theme = .{ .ui = .light };
    /// The default pair (#213): VS Code's Dark Modern and Light Modern.
    pub const vscode_dark: Theme = .{ .ui = vscode.dark };
    pub const vscode_light: Theme = .{ .ui = vscode.light };

    pub fn deinit(t: *Theme) void {
        if (t.arena) |a| {
            const gpa = a.child_allocator;
            a.deinit();
            gpa.destroy(a);
        }
        t.* = undefined;
    }

    /// The style of capture `name`: its longest known prefix; null
    /// when the theme knows none of it (`spell`, `_hidden`).
    pub fn resolve(t: *const Theme, name: []const u8) ?Style {
        var best: ?Style = null;
        var best_len: usize = 0;
        const Find = struct {
            fn check(n: []const u8, prefix: []const u8, s: Style, wins_tie: bool, b: *?Style, len: *usize) void {
                if (!std.mem.startsWith(u8, n, prefix)) return;
                if (n.len > prefix.len and n[prefix.len] != '.') return;
                const longer = prefix.len > len.* or b.* == null;
                if (!longer and !(prefix.len == len.* and wins_tie)) return;
                b.* = s;
                len.* = prefix.len;
            }
        };
        Find.check(name, "none", plain, false, &best, &best_len);
        for (roles, 0..) |r, i| Find.check(name, @tagName(r), roleStyle(i), false, &best, &best_len);
        for (aliases) |a| Find.check(name, a[0], roleStyle(@backingInt(a[1])), false, &best, &best_len);
        // Last: the file's names, which win ties.
        for (t.rules, 0..) |r, i| Find.check(name, r.name, @intCast(1 + roles.len + i), true, &best, &best_len);
        return best;
    }

    fn roleStyle(i: usize) Style {
        return @intCast(1 + i);
    }

    /// How `s` is drawn; null for `plain`.
    pub fn style(t: *const Theme, s: Style) ?TokenStyle {
        if (s == plain) return null;
        if (s <= roles.len) return t.ui.syntax.get(roles[s - 1]);
        return t.rules[s - 1 - roles.len].style;
    }

    /// The name `s` was found by: a role's, a rule's, or "none".
    pub fn nameOf(t: *const Theme, s: Style) []const u8 {
        if (s == plain) return "none";
        if (s <= roles.len) return @tagName(roles[s - 1]);
        return t.rules[s - 1 - roles.len].name;
    }

    pub const LoadError = error{ OutOfMemory, BadTheme, TooBig } || std.Io.Dir.ReadFileAllocError;

    /// Theme `name`: a preset (`dark`, `light`) or `<name>.json` in
    /// `dir`, and the files it inherits from.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) LoadError!Theme {
        if (preset(name)) |p| return p;
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        var chain: std.ArrayList([]const u8) = .empty;
        var t = try loadFile(arena.allocator(), io, &.{dir}, name, &chain);
        t.arena = arena;
        return t;
    }

    /// `load` from the first of `dirs` holding each file (a file may
    /// inherit from one in a later folder).
    pub fn loadFrom(gpa: std.mem.Allocator, io: std.Io, dirs: []const std.Io.Dir, name: []const u8) LoadError!Theme {
        if (preset(name)) |p| return p;
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        var chain: std.ArrayList([]const u8) = .empty;
        var t = try loadFile(arena.allocator(), io, dirs, name, &chain);
        t.arena = arena;
        return t;
    }
};

/// A theme's two variants, light and dark (#81): what config.json's
/// `theme` names, drawn as the desktop's color scheme says. Both have
/// the same names in the same order, so a capture resolves to the same
/// `Style` in either: switching swaps colors only, and what highlighters
/// resolved stays good.
pub const Pair = struct {
    light: Theme,
    dark: Theme,
    /// Holds the aligned rules.
    arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(p: *Pair) void {
        p.light.deinit();
        p.dark.deinit();
        if (p.arena) |a| {
            const gpa = a.child_allocator;
            a.deinit();
            gpa.destroy(a);
        }
        p.* = undefined;
    }

    pub fn get(p: *const Pair, scheme: zui.Theme.Scheme) *const Theme {
        return if (scheme == .light) &p.light else &p.dark;
    }

    /// The light variant of theme `light_name` and the dark one of
    /// `dark_name`, from the first of `dirs` holding each file (the
    /// user's folder first). A name: `dark` or `light` (that preset for
    /// both), `default` or `vscode` (#213), `zui` (the presets), or a theme: `<name>-light.json`
    /// and `<name>-dark.json`, else `<name>.json` whatever its variant
    /// (said once when one name has a single variant). What can't be
    /// used is the default's variant, with a warning; colors that don't
    /// read are warned of per variant.
    /// `load`, with the enabled plugins' themes (#86): `<plugin>:<name>`
    /// names one in full; a bare name is the first of `dirs[0..own]`'s
    /// (the user's), else the one plugin with it, else the rest of
    /// `dirs`'. A plugin's theme reads only its own folder.
    pub fn loadWith(gpa: std.mem.Allocator, io: std.Io, dirs: []const std.Io.Dir, own: usize, plugins: []const *const plugin.Plugin, light_name: []const u8, dark_name: []const u8) Pair {
        const light = find(io, dirs[0..@min(own, dirs.len)], plugins, light_name);
        const dark = if (std.mem.eql(u8, light_name, dark_name)) light else find(io, dirs[0..@min(own, dirs.len)], plugins, dark_name);
        if (light == .files and dark == .files) return load(gpa, io, dirs, light_name, dark_name);
        var p: Pair = .{
            .light = fromFound(gpa, io, dirs, light, light_name, .light),
            .dark = fromFound(gpa, io, dirs, dark, dark_name, .dark),
        };
        // Warnings name a plugin's theme in full.
        var bufs: [2][300]u8 = undefined;
        p.finish(gpa, labelOf(&bufs[0], light, light_name), labelOf(&bufs[1], dark, dark_name));
        return p;
    }

    fn labelOf(buf: []u8, found: Found, name: []const u8) []const u8 {
        return switch (found) {
            .plugin => |pt| std.fmt.bufPrint(buf, "{s}:{s}", .{ pt.plugin.id, pt.theme.name }) catch name,
            else => name,
        };
    }

    /// Whether `name` leads to a theme for `slot` (#269): a preset (as
    /// `variant` takes them), a plugin's, or a file in `dirs`
    /// (`<name>-<slot>.json` or `<name>.json`); nothing warned.
    pub fn there(io: std.Io, dirs: []const std.Io.Dir, plugins: []const *const plugin.Plugin, name: []const u8, slot: zui.Theme.Scheme) bool {
        if (preset(name) != null) return true;
        for ([_][]const u8{ "default", "vscode", "zui" }) |n| if (std.mem.eql(u8, name, n)) return true;
        if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
            for (plugins) |p| if (std.mem.eql(u8, p.id, name[0..colon])) if (themeIn(p, name[colon + 1 ..]) != null) return true;
            return false;
        }
        var buf: [256]u8 = undefined;
        // As `find` and `variant` read them: a variant's own file, not
        // its base's (`sea.json` doesn't load as "sea-dark").
        if (exists(io, dirs, std.fmt.bufPrint(&buf, "{s}-{t}", .{ name, slot }) catch name) or exists(io, dirs, name)) return true;
        for (plugins) |p| if (themeIn(p, name) != null) return true;
        return false;
    }

    /// Where a theme's name leads.
    const Found = union(enum) {
        /// `dirs`, as `load` reads them.
        files,
        /// A plugin's theme.
        plugin: struct { plugin: *const plugin.Plugin, theme: *const plugin.Theme, variant: ?zui.Theme.Scheme = null },
        /// Not there (warned once): the default.
        missing,
    };

    /// `<name>-light`/`<name>-dark`: one variant for both slots, as the
    /// settings window writes "always light" or "always dark".
    fn split(name: []const u8) struct { []const u8, ?zui.Theme.Scheme } {
        if (std.mem.cutSuffix(u8, name, "-light")) |b| return .{ b, .light };
        if (std.mem.cutSuffix(u8, name, "-dark")) |b| return .{ b, .dark };
        return .{ name, null };
    }

    /// `p`'s theme `name`, else, named with a variant, that variant.
    fn themeIn(p: *const plugin.Plugin, name: []const u8) ?Found {
        for (p.themes) |*t| if (std.mem.eql(u8, t.name, name)) return .{ .plugin = .{ .plugin = p, .theme = t } };
        const base, const v = split(name);
        if (v == null) return null;
        for (p.themes) |*t| if (std.mem.eql(u8, t.name, base)) return .{ .plugin = .{ .plugin = p, .theme = t, .variant = v } };
        return null;
    }

    fn find(io: std.Io, own: []const std.Io.Dir, plugins: []const *const plugin.Plugin, name: []const u8) Found {
        if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
            const id = name[0..colon];
            const theme = name[colon + 1 ..];
            for (plugins) |p| if (std.mem.eql(u8, p.id, id)) if (themeIn(p, theme)) |f| return f;
            log.warn("theme {s}: no plugin {s} with it turned on; using the default theme", .{ name, id });
            return .missing;
        }
        var buf: [256]u8 = undefined;
        if (exists(io, own, std.fmt.bufPrint(&buf, "{s}-light", .{name}) catch name) or exists(io, own, name)) return .files;
        var found: Found = .files;
        for (plugins) |p| if (themeIn(p, name)) |f| {
            if (found == .plugin) {
                log.warn("theme {s}: in plugins {s} and {s}; name the one meant (\"{s}:{s}\"); using the default theme", .{ name, found.plugin.plugin.id, p.id, p.id, name });
                return .missing;
            }
            found = f;
        };
        return found;
    }

    fn fromFound(gpa: std.mem.Allocator, io: std.Io, dirs: []const std.Io.Dir, found: Found, name: []const u8, want: zui.Theme.Scheme) Theme {
        const fallback: Theme = if (want == .light) .vscode_light else .vscode_dark;
        switch (found) {
            .missing => return fallback,
            .files => {
                var one = false;
                return variant(gpa, io, dirs, name, want, &one);
            },
            .plugin => |pt| {
                const path = if ((pt.variant orelse want) == .light) pt.theme.light else pt.theme.dark;
                // Only its own folder: `inherits` names a preset or a
                // file beside it.
                const folder = std.fs.path.dirname(path) orelse path;
                const base = std.fs.path.basename(path);
                var dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch |e| {
                    log.warn("theme {s}:{s} ({t}): {t}; using the default {t} theme", .{ pt.plugin.id, pt.theme.name, want, e, want });
                    return fallback;
                };
                defer dir.close(io);
                return Theme.loadFrom(gpa, io, &.{dir}, base[0 .. base.len - ".json".len]) catch |e| {
                    log.warn("theme {s}:{s} ({t}): {t}; using the default {t} theme", .{ pt.plugin.id, pt.theme.name, want, e, want });
                    return fallback;
                };
            },
        }
    }

    pub fn load(gpa: std.mem.Allocator, io: std.Io, dirs: []const std.Io.Dir, light_name: []const u8, dark_name: []const u8) Pair {
        var light_one = false;
        var dark_one = false;
        var p: Pair = .{
            .light = variant(gpa, io, dirs, light_name, .light, &light_one),
            .dark = variant(gpa, io, dirs, dark_name, .dark, &dark_one),
        };
        if (std.mem.eql(u8, light_name, dark_name) and (light_one or dark_one))
            log.warn("theme {s}: no {t} variant; its {t} one is used for both", .{ light_name, @as(zui.Theme.Scheme, if (light_one) .light else .dark), @as(zui.Theme.Scheme, if (light_one) .dark else .light) });
        p.finish(gpa, light_name, dark_name);
        return p;
    }

    /// Unreadable colors warned of per variant, then the names aligned.
    fn finish(p: *Pair, gpa: std.mem.Allocator, light_name: []const u8, dark_name: []const u8) void {
        for ([_]struct { *const Theme, []const u8 }{ .{ &p.light, light_name }, .{ &p.dark, dark_name } }) |v| {
            var bufs: [16][128]u8 = undefined;
            var found: [16][]const u8 = undefined;
            for (unreadable(v[0], &bufs, &found)) |m| log.warn("theme {s} ({t}): syntax.{s} (WCAG 1.4.3)", .{ v[1], v[0].ui.scheme, m });
            for (unreadableTerminal(v[0], &bufs, &found)) |m| log.warn("theme {s} ({t}): terminal.{s} (WCAG 1.4.3)", .{ v[1], v[0].ui.scheme, m });
        }
        p.align_(gpa) catch {
            // Out of memory: the presets, whose names agree.
            p.light.deinit();
            p.dark.deinit();
            p.* = .{ .light = .light, .dark = .dark };
        };
    }

    /// Gives both variants every name either styles, in one order, each
    /// drawn as it was in that variant.
    fn align_(p: *Pair, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        if (p.light.rules.len == 0 and p.dark.rules.len == 0) return;
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        for (p.light.rules) |r| try names.append(a, r.name);
        for (p.dark.rules) |r| {
            for (p.light.rules) |l| {
                if (std.mem.eql(u8, l.name, r.name)) break;
            } else try names.append(a, r.name);
        }
        var aligned: [2][]Rule = undefined;
        for ([_]*Theme{ &p.light, &p.dark }, &aligned) |t, *out| {
            out.* = try a.alloc(Rule, names.items.len);
            for (names.items, out.*) |n, *r| {
                const plain_style: TokenStyle = .{ .color = t.ui.colors.text };
                const st = if (t.resolve(n)) |x| t.style(x) orelse plain_style else plain_style;
                r.* = .{ .name = n, .style = st };
            }
        }
        p.light.rules = aligned[0];
        p.dark.rules = aligned[1];
        p.arena = arena;
    }

    fn variant(gpa: std.mem.Allocator, io: std.Io, dirs: []const std.Io.Dir, name: []const u8, want: zui.Theme.Scheme, one: *bool) Theme {
        if (preset(name)) |t| return t;
        const fallback: Theme = if (want == .light) .vscode_light else .vscode_dark;
        if (std.mem.eql(u8, name, "default") or std.mem.eql(u8, name, "vscode")) return fallback;
        // zui's presets, the default before #213.
        if (std.mem.eql(u8, name, "zui")) return if (want == .light) .light else .dark;
        var buf: [256]u8 = undefined;
        const own = std.fmt.bufPrint(&buf, "{s}-{t}", .{ name, want }) catch name;
        const file = if (own.len < buf.len - 5 and exists(io, dirs, own)) own else name;
        const t = Theme.loadFrom(gpa, io, dirs, file) catch |e| {
            log.warn("theme {s}: {t}; using the default {t} theme", .{ name, e, want });
            return fallback;
        };
        one.* = t.ui.scheme != want;
        return t;
    }

    fn exists(io: std.Io, dirs: []const std.Io.Dir, name: []const u8) bool {
        var buf: [262]u8 = undefined;
        const file = std.fmt.bufPrint(&buf, "{s}.json", .{name}) catch return false;
        for (dirs) |d| {
            _ = d.statFile(io, file, .{}) catch continue;
            return true;
        }
        return false;
    }
};

/// `c` as drawn over `bg`: its alpha blended (in linear light, as the
/// renderer does), opaque.
/// `c` as it shows over `bg`: opaque.
pub fn over(c: zui.Color, bg: zui.Color) zui.Color {
    var o = c;
    o.a = 255;
    var b = bg;
    b.a = 255;
    return b.mix(o, @as(f32, @floatFromInt(c.a)) / 255);
}

/// `c` mixed toward white (on a dark `bg`) or black (on a light one) in
/// steps of 1/64 until it reads at `min` on `bg`, opaque; as zui's
/// `Theme.highContrast` raises its own syntax colors, keeping the hue.
pub fn raised(c: zui.Color, bg: zui.Color, min: f32) zui.Color {
    const shown = over(c, bg);
    const black: zui.Color = .hex(0x000000);
    const white: zui.Color = .hex(0xffffff);
    const to = if (zui.Theme.contrast(bg, white) >= zui.Theme.contrast(bg, black)) white else black;
    var k: u8 = 0;
    while (k <= 64) : (k += 1) {
        const m = shown.mix(to, @as(f32, @floatFromInt(k)) / 64);
        if (zui.Theme.contrast(m, bg) >= min) return m;
    }
    return to;
}

/// Text's least contrast with its background (WCAG 1.4.3, AA).
pub const min_contrast = 4.5;

/// The theme's syntax colors that don't read on its background at
/// `min_contrast` (WCAG 1.4.3), as messages written into `bufs`: the
/// roles' (`keyword`) first, then the file's names in its order. At most
/// `bufs.len`.
pub fn unreadable(t: *const Theme, bufs: [][128]u8, out: [][]const u8) []const []const u8 {
    const bg = t.ui.colors.background;
    var n: usize = 0;
    const Check = struct {
        fn one(name: []const u8, c: zui.Color, back: zui.Color, b: [][128]u8, o: [][]const u8, count: *usize) void {
            if (count.* == o.len) return;
            const ratio = zui.Theme.contrast(over(c, back), back);
            if (ratio >= min_contrast) return;
            o[count.*] = std.fmt.bufPrint(&b[count.*], "{s}: #{x:0>2}{x:0>2}{x:0>2} on #{x:0>2}{x:0>2}{x:0>2} is {d:.1}:1, under {d:.1}:1", .{ name, c.r, c.g, c.b, back.r, back.g, back.b, ratio, min_contrast }) catch return;
            count.* += 1;
        }
    };
    for (roles) |r| Check.one(@tagName(r), t.ui.syntax.get(r).color, bg, bufs, out, &n);
    for (t.rules) |r| Check.one(r.name, r.style.color, bg, bufs, out, &n);
    return out[0..n];
}

/// The terminal's normal colors a theme file set that don't read on its
/// terminal background at `min_contrast` (#94), as `unreadable` says them.
pub fn unreadableTerminal(t: *const Theme, bufs: [][128]u8, out: [][]const u8) []const []const u8 {
    const c = t.terminal orelse return out[0..0];
    var n: usize = 0;
    for (c.ansi, 0..) |a, i| if (c.held(i) and n < out.len) {
        const ratio = zui.Theme.contrast(over(a, c.background), c.background);
        if (ratio >= min_contrast) continue;
        out[n] = std.fmt.bufPrint(&bufs[n], "{s}: #{x:0>2}{x:0>2}{x:0>2} is {d:.1}:1, under {d:.1}:1", .{ term_colors.names[i], a.r, a.g, a.b, ratio, min_contrast }) catch continue;
        n += 1;
    };
    return out[0..n];
}

/// Capture names a theme (with what it inherits) styles, at most: far
/// more than any needs, and few enough that loading stays quick.
pub const max_rules = 1024;

/// Files a theme may inherit through, at most.
const max_depth = 16;
/// The biggest theme file read.
const max_size = 1 << 20;

fn preset(name: []const u8) ?Theme {
    if (std.mem.eql(u8, name, "dark")) return .dark;
    if (std.mem.eql(u8, name, "light")) return .light;
    if (std.mem.eql(u8, name, "vscode-dark")) return .vscode_dark;
    if (std.mem.eql(u8, name, "vscode-light")) return .vscode_light;
    return null;
}

/// `<name>.json` in `dir` over what it inherits, in `a`; `chain` holds
/// the files being read, to catch a circle.
fn loadFile(a: std.mem.Allocator, io: std.Io, dirs: []const std.Io.Dir, name: []const u8, chain: *std.ArrayList([]const u8)) Theme.LoadError!Theme {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null or std.mem.startsWith(u8, name, ".")) {
        log.warn("theme \"{s}\": not a theme name", .{name});
        return error.BadTheme;
    }
    for (chain.items) |n| if (std.mem.eql(u8, n, name)) {
        log.warn("theme {s}: inherits from itself", .{name});
        return error.BadTheme;
    };
    if (chain.items.len >= max_depth) {
        log.warn("theme {s}: inherits through more than {d} files", .{ name, max_depth });
        return error.BadTheme;
    }
    try chain.append(a, name);
    defer _ = chain.pop();

    const file = try std.fmt.allocPrint(a, "{s}.json", .{name});
    const text = for (dirs, 0..) |dir, i| {
        break dir.readFileAlloc(io, file, a, .limited(max_size)) catch |e| switch (e) {
            error.FileNotFound => if (i + 1 < dirs.len) continue else return e,
            error.StreamTooLong => {
                log.warn("theme {s}: over {d} bytes", .{ file, max_size });
                return error.TooBig;
            },
            else => |other| return other,
        };
    } else return error.FileNotFound;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        log.warn("theme {s}: not JSON: {t}", .{ file, e });
        return error.BadTheme;
    };
    if (root != .object) {
        log.warn("theme {s}: not a JSON object", .{file});
        return error.BadTheme;
    }
    const obj = root.object;

    var t: Theme = .dark;
    if (obj.get("inherits")) |v| switch (v) {
        .string => |base| t = preset(base) orelse try loadFile(a, io, dirs, base, chain),
        else => log.warn("theme {s}: inherits: not a name; inheriting dark", .{file}),
    };
    if (obj.get("variant")) |v| {
        const scheme: ?zui.Theme.Scheme = if (v == .string) std.meta.stringToEnum(zui.Theme.Scheme, v.string) else null;
        if (scheme) |sc| t.ui.scheme = sc else log.warn("theme {s}: variant: not \"light\" or \"dark\"; left out", .{file});
    }
    var rules: std.ArrayList(Rule) = .empty;
    try rules.appendSlice(a, t.rules);

    var palette: std.StringHashMapUnmanaged(zui.Color) = .empty;
    const place: Place = .{ .file = file };
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "inherits") or std.mem.eql(u8, key, "variant") or std.mem.eql(u8, key, "title") or std.mem.eql(u8, key, "author")) continue;
        if (std.mem.eql(u8, key, "high_contrast")) {
            if (v == .bool) t.high_contrast = v.bool else log.warn("theme {s}: high_contrast: not true or false; left out", .{file});
            continue;
        }
        if (std.mem.eql(u8, key, "palette")) {
            const p = place.at("palette");
            const entries = p.object(v) orelse continue;
            var pit = entries.iterator();
            while (pit.next()) |e| {
                const c = p.at(e.key_ptr.*).hexColor(e.value_ptr.*) orelse continue;
                try palette.put(a, e.key_ptr.*, c);
            }
        } else if (!std.mem.eql(u8, key, "ui") and !std.mem.eql(u8, key, "syntax") and !std.mem.eql(u8, key, "terminal")) {
            log.warn("theme {s}: {s}: not a theme key; left out", .{ file, key });
        }
    }
    if (obj.get("ui")) |v| ui: {
        const p = place.at("ui");
        const entries = p.object(v) orelse break :ui;
        var uit = entries.iterator();
        next: while (uit.next()) |e| {
            const field = e.key_ptr.*;
            if (std.meta.stringToEnum(region.Region, field)) |which| {
                const rp = p.at(field);
                const keys = rp.object(e.value_ptr.*) orelse continue;
                var c = t.regions.get(which);
                var rit = keys.iterator();
                inner: while (rit.next()) |re| {
                    const k = re.key_ptr.*;
                    inline for (region.Colors.keys) |key_name| if (std.mem.eql(u8, k, key_name)) {
                        if (rp.at(k).color(re.value_ptr.*, &palette)) |col| @field(c, key_name) = col;
                        continue :inner;
                    };
                    log.warn("theme {s}: ui.{s}.{s}: not a region color; left out", .{ file, field, k });
                }
                t.regions.set(which, c);
                continue;
            }
            if (std.mem.eql(u8, field, "diff")) {
                const dp = p.at("diff");
                const keys = dp.object(e.value_ptr.*) orelse continue;
                var dit = keys.iterator();
                inner: while (dit.next()) |de| {
                    const k = de.key_ptr.*;
                    inline for (@import("diff_colors.zig").Own.keys) |key_name| if (std.mem.eql(u8, k, key_name)) {
                        if (dp.at(k).color(de.value_ptr.*, &palette)) |col| @field(t.diff, key_name) = col;
                        continue :inner;
                    };
                    log.warn("theme {s}: ui.diff.{s}: not a diff color; left out", .{ file, k });
                }
                continue;
            }
            if (std.mem.eql(u8, field, "icons")) {
                const ip = p.at("icons");
                const kinds = ip.object(e.value_ptr.*) orelse continue;
                var kit = kinds.iterator();
                while (kit.next()) |ke| {
                    const kind = std.meta.stringToEnum(icons_mod.Kind, ke.key_ptr.*) orelse {
                        log.warn("theme {s}: ui.icons.{s}: not an icon kind; left out", .{ file, ke.key_ptr.* });
                        continue;
                    };
                    if (ip.at(ke.key_ptr.*).color(ke.value_ptr.*, &palette)) |c| t.icons.set(kind, c);
                }
                continue;
            }
            inline for (comptime std.meta.fieldNames(zui.Theme.Colors)) |f_name| if (std.mem.eql(u8, field, f_name)) {
                if (p.at(field).color(e.value_ptr.*, &palette)) |c| @field(t.ui.colors, f_name) = c;
                continue :next;
            };
            log.warn("theme {s}: ui.{s}: not a window color; left out", .{ file, field });
        }
    }
    if (obj.get("terminal")) |v| term: {
        const p = place.at("terminal");
        const entries = p.object(v) orelse break :term;
        var c = t.terminalColors();
        var tit = entries.iterator();
        next: while (tit.next()) |e| {
            const k = e.key_ptr.*;
            for (term_colors.names, 0..) |n, i| if (std.mem.eql(u8, k, n)) {
                if (p.at(k).color(e.value_ptr.*, &palette)) |col| c.ansi[i] = col;
                continue :next;
            };
            inline for (.{ "foreground", "background", "cursor", "selection" }) |f| if (std.mem.eql(u8, k, f)) {
                if (p.at(k).color(e.value_ptr.*, &palette)) |col| @field(c, f) = col;
                continue :next;
            };
            log.warn("theme {s}: terminal.{s}: not a terminal color; left out", .{ file, k });
        }
        t.terminal = c;
    }
    if (obj.get("syntax")) |v| syntax: {
        const p = place.at("syntax");
        const entries = p.object(v) orelse break :syntax;
        // Roles first: names the file adds start from what their prefix
        // is in this theme.
        var sit = entries.iterator();
        while (sit.next()) |e| if (std.meta.stringToEnum(Role, e.key_ptr.*)) |role| {
            if (p.at(e.key_ptr.*).tokenStyle(e.value_ptr.*, t.ui.syntax.get(role), &palette)) |st| t.ui.syntax.set(role, st);
        };
        // Then the other names, parents before children whatever the
        // file's order: `keyword.control.import` starts from what
        // `keyword.control` is in this theme, the file's own included.
        var names: std.ArrayList([]const u8) = .empty;
        for (entries.keys()) |k| if (std.meta.stringToEnum(Role, k) == null) try names.append(a, k);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.count(u8, x, ".") < std.mem.count(u8, y, ".");
            }
        }.less);
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        for (rules.items, 0..) |r, i| try index.put(a, r.name, i);
        var capped = false;
        for (names.items) |rule| {
            const own = index.get(rule);
            t.rules = rules.items;
            const plain_style: TokenStyle = .{ .color = t.ui.colors.text };
            const base: TokenStyle = if (own) |i| rules.items[i].style else if (t.resolve(rule)) |st| t.style(st) orelse plain_style else plain_style;
            const st = p.at(rule).tokenStyle(entries.get(rule).?, base, &palette) orelse continue;
            if (own) |i| {
                rules.items[i].style = st;
            } else if (rules.items.len >= max_rules) {
                if (!capped) log.warn("theme {s}: syntax: over {d} names; the rest left out", .{ file, max_rules });
                capped = true;
            } else {
                try index.put(a, rule, rules.items.len);
                try rules.append(a, .{ .name = rule, .style = st });
            }
        }
    }
    t.rules = rules.items;
    t.arena = null;
    return t;
}

/// Where a value is in a theme file, for messages: `syntax.string`.
const Place = struct {
    file: []const u8,
    parent: []const u8 = "",
    /// The level between, in `ui.side_bar.border` (#379 review).
    mid: []const u8 = "",
    key: []const u8 = "",

    /// Three levels are all a theme file has: `syntax`, `syntax.string`,
    /// `ui.side_bar.border`.
    fn at(p: Place, key: []const u8) Place {
        if (p.parent.len == 0) return .{ .file = p.file, .parent = key };
        if (p.key.len == 0) return .{ .file = p.file, .parent = p.parent, .key = key };
        return .{ .file = p.file, .parent = p.parent, .mid = p.key, .key = key };
    }

    /// Its dotted name in `buf`, cut to fit.
    fn name(p: Place, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll(p.parent) catch {};
        if (p.mid.len > 0) w.print(".{s}", .{p.mid}) catch {};
        if (p.key.len > 0) w.print(".{s}", .{p.key}) catch {};
        return w.buffered();
    }

    fn warn(p: Place, comptime what: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        log.warn("theme {s}: {s}: " ++ what ++ "; left out", .{ p.file, p.name(&buf) } ++ args);
    }

    fn object(p: Place, v: std.json.Value) ?std.json.ObjectMap {
        if (v == .object) return v.object;
        p.warn("not an object", .{});
        return null;
    }

    /// `#rrggbb` or `#rrggbbaa`.
    fn hexColor(p: Place, v: std.json.Value) ?zui.Color {
        if (v == .string) if (parseHex(v.string)) |c| return c;
        p.warn("not a color (#rrggbb or #rrggbbaa)", .{});
        return null;
    }

    /// A hex color or a palette name.
    fn color(p: Place, v: std.json.Value, palette: *const std.StringHashMapUnmanaged(zui.Color)) ?zui.Color {
        if (v == .string) {
            if (parseHex(v.string)) |c| return c;
            if (palette.get(v.string)) |c| return c;
        }
        p.warn("not a color (#rrggbb, #rrggbbaa or a palette name)", .{});
        return null;
    }

    /// A color, or `color`/`bold`/`italic`, over `base`; null when none
    /// of it could be used.
    fn tokenStyle(p: Place, v: std.json.Value, base: TokenStyle, palette: *const std.StringHashMapUnmanaged(zui.Color)) ?TokenStyle {
        var st = base;
        var used = false;
        switch (v) {
            .string => if (p.color(v, palette)) |c| {
                st.color = c;
                used = true;
            },
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    const k = e.key_ptr.*;
                    const val = e.value_ptr.*;
                    if (std.mem.eql(u8, k, "color")) {
                        if (p.color(val, palette)) |c| {
                            st.color = c;
                            used = true;
                        }
                    } else if (std.mem.eql(u8, k, "bold") or std.mem.eql(u8, k, "italic")) {
                        if (val != .bool) {
                            p.warn("{s}: not true or false", .{k});
                            continue;
                        }
                        if (k[0] == 'b') st.bold = val.bool else st.italic = val.bool;
                        used = true;
                    } else p.warn("{s}: not color, bold or italic", .{k});
                }
            },
            else => p.warn("not a color or an object", .{}),
        }
        return if (used) st else null;
    }
};

fn parseHex(s: []const u8) ?zui.Color {
    if (s.len != 7 and s.len != 9 or s[0] != '#') return null;
    for (s[1..]) |ch| if (!std.ascii.isHex(ch)) return null;
    const n = std.fmt.parseInt(u32, s[1..], 16) catch return null;
    return if (s.len == 7) .hex(@intCast(n)) else .hexa(n);
}

const testing = std.testing;

fn roleOf(t: *const Theme, name: []const u8) ?[]const u8 {
    return t.nameOf(t.resolve(name) orelse return null);
}

test "capture names find the role of their longest known prefix, whole components only" {
    const t = &Theme.dark;
    try testing.expectEqualStrings("keyword", roleOf(t, "keyword").?);
    try testing.expectEqualStrings("keyword", roleOf(t, "keyword.control.import").?);
    try testing.expectEqualStrings("constant", roleOf(t, "boolean").?);
    try testing.expectEqualStrings("property", roleOf(t, "string.special.key").?);
    try testing.expectEqualStrings("string", roleOf(t, "string.special.url").?);
    try testing.expectEqualStrings("heading", roleOf(t, "text.title").?);
    try testing.expectEqualStrings("heading", roleOf(t, "markup.heading.1").?);
    try testing.expectEqualStrings("literal", roleOf(t, "markup.raw.block").?);
    try testing.expectEqualStrings("macro", roleOf(t, "function.macro").?);
    try testing.expectEqualStrings("function", roleOf(t, "function.call").?);
    try testing.expectEqual(plain, t.resolve("none").?);
    try testing.expectEqual(null, t.resolve("spell"));
    try testing.expectEqual(null, t.resolve("_hidden"));
    try testing.expectEqual(null, t.resolve("keywords"));
    // Drawn in the role's style.
    try testing.expectEqual(t.ui.syntax.get(.constant), t.style(t.resolve("boolean").?).?);
    try testing.expectEqual(null, t.style(plain));
}

test "a theme's own names: the longest prefix wins, and on a tie over the aliases" {
    const red: TokenStyle = .{ .color = .hex(0xff0000) };
    const blue: TokenStyle = .{ .color = .hex(0x0000ff), .bold = true };
    const t: Theme = .{ .ui = .dark, .rules = &.{
        .{ .name = "keyword.control", .style = red },
        .{ .name = "string.special.key", .style = blue },
    } };
    try testing.expectEqualStrings("keyword.control", roleOf(&t, "keyword.control.import").?);
    try testing.expectEqual(red, t.style(t.resolve("keyword.control.import").?).?);
    try testing.expectEqualStrings("keyword", roleOf(&t, "keyword.function").?);
    try testing.expectEqual(blue, t.style(t.resolve("string.special.key").?).?);
}

fn writeFiles(dir: std.Io.Dir, files: []const [2][]const u8) !void {
    for (files) |f| try dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
}

test "a theme file (#269): high_contrast true marks it designed for high contrast, inherited too; anything else isn't" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    try writeFiles(tmp.dir, &.{
        .{ "hc.json", "{ \"inherits\": \"dark\", \"high_contrast\": true }" },
        .{ "child.json", "{ \"inherits\": \"hc\" }" },
        .{ "plain.json", "{ \"inherits\": \"dark\" }" },
        .{ "wrong.json", "{ \"inherits\": \"dark\", \"high_contrast\": \"yes\" }" },
    });
    inline for (.{ .{ "hc", true }, .{ "child", true }, .{ "plain", false }, .{ "wrong", false } }) |c| {
        var t = try Theme.load(testing.allocator, testing.io, tmp.dir, c[0]);
        defer t.deinit();
        try testing.expectEqual(c[1], t.high_contrast);
    }
}

test "a theme file: inherits a preset, names colors, sets the window's and the code's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "mine.json",
        \\{
        \\  "inherits": "light",
        \\  "palette": { "red": "#ff0000" },
        \\  "ui": { "background": "#101010", "accent": "red" },
        \\  "syntax": {
        \\    "keyword": "red",
        \\    "comment": { "italic": false },
        \\    "keyword.control": { "bold": true },
        \\    "string.special.url": { "color": "#00ff0080", "italic": true }
        \\  }
        \\}
    }});
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "mine");
    defer t.deinit();
    try testing.expectEqual(.light, t.ui.scheme);
    try testing.expectEqual(zui.Color.hex(0x101010), t.ui.colors.background);
    try testing.expectEqual(zui.Color.hex(0xff0000), t.ui.colors.accent);
    try testing.expectEqual(zui.Color.hex(0xff0000), t.ui.syntax.get(.keyword).color);
    // What's left out is kept from what the name had.
    try testing.expectEqual(zui.Theme.light.syntax.get(.comment).color, t.ui.syntax.get(.comment).color);
    try testing.expect(!t.ui.syntax.get(.comment).italic);
    const control = t.style(t.resolve("keyword.control.flow").?).?;
    try testing.expectEqual(zui.Color.hex(0xff0000), control.color); // keyword's, as this file set it
    try testing.expect(control.bold);
    const url = t.style(t.resolve("string.special.url").?).?;
    try testing.expectEqual(zui.Color.hexa(0x00ff0080), url.color);
    try testing.expect(url.italic);
    // Untouched: the preset's.
    try testing.expectEqual(zui.Theme.light.syntax.get(.string), t.ui.syntax.get(.string));
    try testing.expectEqual(zui.Theme.light.colors.text, t.ui.colors.text);
}

test "a theme file is read defensively: unknown keys, bad colors and wrong kinds are left out" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "odd.json",
        \\{
        \\  "inherits": 5,
        \\  "colour": "#ffffff",
        \\  "palette": { "ok": "#123456", "bad": "#12345", "num": 3 },
        \\  "ui": { "background": "nope", "text": "ok", "glow": "#ffffff" },
        \\  "syntax": {
        \\    "string": "#zzzzzz",
        \\    "number": "bad",
        \\    "keyword": { "color": "ok", "bold": "yes" },
        \\    "comment": [1, 2],
        \\    "type": "ok"
        \\  }
        \\}
    }});
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "odd");
    defer t.deinit();
    const base = zui.Theme.dark; // `inherits` wasn't a name
    try testing.expectEqual(base.colors.background, t.ui.colors.background);
    try testing.expectEqual(zui.Color.hex(0x123456), t.ui.colors.text);
    try testing.expectEqual(base.syntax.get(.string), t.ui.syntax.get(.string));
    try testing.expectEqual(base.syntax.get(.number), t.ui.syntax.get(.number));
    try testing.expectEqual(base.syntax.get(.comment), t.ui.syntax.get(.comment));
    try testing.expectEqual(zui.Color.hex(0x123456), t.ui.syntax.get(.keyword).color);
    try testing.expect(!t.ui.syntax.get(.keyword).bold);
    try testing.expectEqual(zui.Color.hex(0x123456), t.ui.syntax.get(.type).color);
}

test "theme files inherit from each other; a circle, broken JSON or a missing file is an error" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "base.json", "{\"inherits\": \"light\", \"syntax\": {\"keyword\": \"#111111\"}}" },
        .{ "child.json", "{\"inherits\": \"base\", \"syntax\": {\"string\": \"#222222\"}}" },
        .{ "a.json", "{\"inherits\": \"b\"}" },
        .{ "b.json", "{\"inherits\": \"a\"}" },
        .{ "broken.json", "{\"syntax\": {" },
        .{ "list.json", "[1, 2]" },
    });
    const gpa = testing.allocator;
    var t = try Theme.load(gpa, testing.io, tmp.dir, "child");
    defer t.deinit();
    try testing.expectEqual(.light, t.ui.scheme);
    try testing.expectEqual(zui.Color.hex(0x111111), t.ui.syntax.get(.keyword).color);
    try testing.expectEqual(zui.Color.hex(0x222222), t.ui.syntax.get(.string).color);
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "a"));
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "broken"));
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "list"));
    try testing.expectError(error.FileNotFound, Theme.load(gpa, testing.io, tmp.dir, "none"));
    // The presets, by name; and names that would leave the directory aren't read.
    var d = try Theme.load(gpa, testing.io, tmp.dir, "dark");
    defer d.deinit();
    try testing.expectEqual(.dark, d.ui.scheme);
    try testing.expectError(error.BadTheme, Theme.load(gpa, testing.io, tmp.dir, "../x"));
}

test "a value's place in a theme file, for messages" {
    const p: Place = .{ .file = "t.json" };
    try testing.expectEqualStrings("syntax", p.at("syntax").parent);
    try testing.expectEqualStrings("", p.at("syntax").key);
    try testing.expectEqualStrings("syntax", p.at("syntax").at("string").parent);
    try testing.expectEqualStrings("string", p.at("syntax").at("string").key);
    // #379 review: three levels named whole.
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ui.side_bar.border", p.at("ui").at("side_bar").at("border").name(&buf));
    try testing.expectEqualStrings("ui.icons.zig", p.at("ui").at("icons").at("zig").name(&buf));
    try testing.expectEqualStrings("syntax.string", p.at("syntax").at("string").name(&buf));
}

test "the example in this file's doc (and the website's) loads as described" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "mine.json",
        \\{
        \\  "inherits": "dark",
        \\  "palette": { "pink": "#f5c2e7" },
        \\  "ui": { "background": "#11111b", "accent": "pink" },
        \\  "syntax": {
        \\    "keyword": "pink",
        \\    "comment": { "italic": false },
        \\    "keyword.control.import": { "color": "#cba6f7", "bold": true }
        \\  }
        \\}
    }});
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "mine");
    defer t.deinit();
    try testing.expectEqual(zui.Color.hex(0xf5c2e7), t.ui.colors.accent);
    try testing.expectEqual(zui.Color.hex(0xf5c2e7), t.ui.syntax.get(.keyword).color);
    try testing.expectEqual(TokenStyle{ .color = .hex(0xcba6f7), .bold = true }, t.style(t.resolve("keyword.control.import").?).?);
    try testing.expectEqual(1, t.rules.len);
}

test "a theme file's own names: parents first whatever the key order, and no more than max_rules" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The child is written first; it still starts from its parent's red.
    try writeFiles(tmp.dir, &.{.{
        "order.json",
        \\{"syntax": {"keyword.control.import": {"bold": true}, "keyword.control": "#ff0000", "string.x": 3}}
    }});
    const gpa = testing.allocator;
    var t = try Theme.load(gpa, testing.io, tmp.dir, "order");
    defer t.deinit();
    const import = t.style(t.resolve("keyword.control.import").?).?;
    try testing.expectEqual(zui.Color.hex(0xff0000), import.color);
    try testing.expect(import.bold);
    // A value with nothing usable adds no name.
    try testing.expectEqual(2, t.rules.len);

    // Hostile: far more names than a theme needs. Loads, capped, quickly.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "{\"syntax\": {");
    for (0..50_000) |i| try big.print(gpa, "{s}\"r{d}\": \"#123456\"", .{ if (i > 0) "," else "", i });
    try big.appendSlice(gpa, "}}");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.json", .data = big.items });
    var b = try Theme.load(gpa, testing.io, tmp.dir, "big");
    defer b.deinit();
    try testing.expectEqual(max_rules, b.rules.len);
    try testing.expect(b.resolve("r0") != null);
}

test "raised: a color mixed toward white on dark or black on light until it reads; one that reads stays" {
    const black: zui.Color = .hex(0x000000);
    const white: zui.Color = .hex(0xffffff);
    const dim = raised(.hex(0x203040), black, 7);
    try testing.expect(zui.Theme.contrast(dim, black) >= 7);
    try testing.expect(dim.b > dim.r); // its hue kept
    const pale = raised(.hex(0xc0d0ff), white, 7);
    try testing.expect(zui.Theme.contrast(pale, white) >= 7);
    try testing.expectEqual(zui.Color.hex(0xffffff), raised(.hex(0xffffff), black, 7));
    // Translucent: made opaque.
    try testing.expectEqual(255, raised(.hexa(0xffffff80), black, 7).a);
}

test "a theme file's syntax colors are checked against its background when it loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dim.json", .data =
        \\{ "ui": { "background": "#000000" },
        \\  "syntax": { "keyword": "#202020", "string": "#e0e0e0", "comment.block": "#303030" } }
    });
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "dim");
    defer t.deinit();
    var buf: [8][128]u8 = undefined;
    var found: [8][]const u8 = undefined;
    const fails = unreadable(&t, &buf, &found);
    try testing.expectEqual(2, fails.len);
    try testing.expectEqualStrings("keyword: #202020 on #000000 is 1.3:1, under 4.5:1", fails[0]);
    try testing.expectEqualStrings("comment.block: #303030 on #000000 is 1.6:1, under 4.5:1", fails[1]);
    // The presets pass.
    try testing.expectEqual(0, unreadable(&Theme.dark, &buf, &found).len);
    try testing.expectEqual(0, unreadable(&Theme.light, &buf, &found).len);
}

test "variant: a file says which it is, else it's what it inherits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "a.json", "{ \"inherits\": \"dark\", \"variant\": \"light\" }" },
        .{ "b.json", "{ \"inherits\": \"light\" }" },
        .{ "c.json", "{ \"inherits\": \"b\" }" },
    });
    for ([_]struct { []const u8, zui.Theme.Scheme }{ .{ "a", .light }, .{ "b", .light }, .{ "c", .light } }) |want| {
        var t = try Theme.load(testing.allocator, testing.io, tmp.dir, want[0]);
        defer t.deinit();
        try testing.expectEqual(want[1], t.ui.scheme);
    }
}

fn pairOf(dirs: []const std.Io.Dir, light: []const u8, dark: []const u8) Pair {
    return Pair.load(testing.allocator, testing.io, dirs, light, dark);
}

test "a pair: <name>-light.json and <name>-dark.json; the same styles in both, so switching keeps what highlighters resolved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "sea-light.json", "{ \"inherits\": \"light\", \"syntax\": { \"keyword.control\": \"#0000aa\" } }" },
        .{ "sea-dark.json", "{ \"inherits\": \"dark\", \"syntax\": { \"string.special\": \"#aaaaff\" } }" },
    });
    var p = pairOf(&.{tmp.dir}, "sea", "sea");
    defer p.deinit();
    try testing.expectEqual(.light, p.light.ui.scheme);
    try testing.expectEqual(.dark, p.dark.ui.scheme);
    // Each capture resolves to the same style in both, drawn each its way.
    for ([_][]const u8{ "keyword.control.flow", "string.special.url", "keyword", "comment" }) |name| {
        try testing.expectEqual(p.light.resolve(name), p.dark.resolve(name));
    }
    const kc = p.light.resolve("keyword.control").?;
    try testing.expectEqual(zui.Color.hex(0x0000aa), p.light.style(kc).?.color);
    try testing.expectEqual(zui.Theme.dark.syntax.get(.keyword).color, p.dark.style(kc).?.color); // dark has none of its own
    const ss = p.dark.resolve("string.special").?;
    try testing.expectEqual(zui.Color.hex(0xaaaaff), p.dark.style(ss).?.color);
    try testing.expectEqual(zui.Theme.light.syntax.get(.string).color, p.light.style(ss).?.color);
}

test "a pair: presets, default, a two-name pick, and a theme with one variant used for both (said once)" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "night.json", "{ \"inherits\": \"dark\", \"ui\": { \"background\": \"#000000\" } }" },
        .{ "paper.json", "{ \"inherits\": \"light\" }" },
    });
    var d = pairOf(&.{tmp.dir}, "default", "default");
    defer d.deinit();
    try testing.expectEqual(Theme.vscode_light.ui.colors.background, d.light.ui.colors.background);
    try testing.expectEqual(Theme.vscode_dark.ui.colors.background, d.dark.ui.colors.background);
    var always = pairOf(&.{tmp.dir}, "dark", "dark");
    defer always.deinit();
    try testing.expectEqual(zui.Theme.dark.colors.background, always.light.ui.colors.background);
    var two = pairOf(&.{tmp.dir}, "paper", "night");
    defer two.deinit();
    try testing.expectEqual(.light, two.light.ui.scheme);
    try testing.expectEqual(zui.Color.hex(0x000000), two.dark.ui.colors.background);
    var one = pairOf(&.{tmp.dir}, "night", "night");
    defer one.deinit();
    try testing.expectEqual(zui.Color.hex(0x000000), one.light.ui.colors.background); // its dark, for both
    try testing.expectEqual(zui.Color.hex(0x000000), one.dark.ui.colors.background);
    var gone = pairOf(&.{tmp.dir}, "nope", "nope");
    defer gone.deinit();
    try testing.expectEqual(Theme.vscode_light.ui.colors.background, gone.light.ui.colors.background); // the default pair
    try testing.expectEqual(Theme.vscode_dark.ui.colors.background, gone.dark.ui.colors.background);
}

test "VS Code's colors (#213): the default pair; zui's presets by name; every pair reads" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // mine.json has no light variant: said, as expected
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{ "mine.json", "{ \"inherits\": \"vscode-dark\", \"ui\": { \"accent\": \"#ff8800\" } }" }});
    var v = pairOf(&.{tmp.dir}, "vscode", "vscode");
    defer v.deinit();
    // Dark Modern's editor and Light Modern's.
    try testing.expectEqual(zui.Color.hex(0x1f1f1f), v.dark.ui.colors.background);
    try testing.expectEqual(zui.Color.hex(0xffffff), v.light.ui.colors.background);
    try testing.expectEqual(.light, v.light.ui.scheme);
    // Dark+ and Light+ token colors.
    try testing.expectEqual(zui.Color.hex(0xce9178), v.dark.ui.syntax.get(.string).color);
    try testing.expectEqual(zui.Color.hex(0xa31515), v.light.ui.syntax.get(.string).color);
    // The old default, by name.
    var old = pairOf(&.{tmp.dir}, "zui", "zui");
    defer old.deinit();
    try testing.expectEqual(zui.Theme.dark.colors.background, old.dark.ui.colors.background);
    try testing.expectEqual(zui.Theme.light.colors.background, old.light.ui.colors.background);
    // A file inherits it.
    var mine = pairOf(&.{tmp.dir}, "mine", "mine");
    defer mine.deinit();
    try testing.expectEqual(zui.Color.hex(0x1f1f1f), mine.dark.ui.colors.background);
    try testing.expectEqual(zui.Color.hex(0xff8800), mine.dark.ui.colors.accent);
    // Contrast: swala's check and zui's audit, plain and high contrast.
    for ([_]Theme{ Theme.vscode_dark, Theme.vscode_light }) |t| {
        var bufs: [16][128]u8 = undefined;
        var found: [16][]const u8 = undefined;
        try testing.expectEqual(0, unreadable(&t, &bufs, &found).len);
        try t.ui.expectReadable();
        try t.ui.highContrast().expectReadable();
    }
}

test "a pair: the user's folder first, then the shipped ones; a file inherits across them" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // light colors on its dark background: warned of, per variant
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "user");
    try tmp.dir.createDirPath(testing.io, "shipped");
    var dirs: [2]std.Io.Dir = .{ try tmp.dir.openDir(testing.io, "user", .{}), try tmp.dir.openDir(testing.io, "shipped", .{}) };
    defer for (&dirs) |*x| x.close(testing.io);
    try writeFiles(dirs[1], &.{
        .{ "sea-light.json", "{ \"inherits\": \"light\", \"ui\": { \"accent\": \"#000080\" } }" },
        .{ "sea-dark.json", "{ \"inherits\": \"dark\", \"ui\": { \"accent\": \"#8080ff\" } }" },
    });
    try writeFiles(dirs[0], &.{.{ "sea-dark.json", "{ \"inherits\": \"sea-light\", \"variant\": \"dark\", \"ui\": { \"background\": \"#111111\" } }" }});
    var p = pairOf(&dirs, "sea", "sea");
    defer p.deinit();
    try testing.expectEqual(zui.Color.hex(0x000080), p.light.ui.colors.accent); // shipped
    try testing.expectEqual(zui.Color.hex(0x111111), p.dark.ui.colors.background); // the user's
    try testing.expectEqual(zui.Color.hex(0x000080), p.dark.ui.colors.accent); // inherited from the shipped light
    try testing.expectEqual(.dark, p.dark.ui.scheme);
}

test "plugin themes (#86): named in full or alone while one source has it; the user's first, then plugins, then the rest" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "user", "shipped", "sea/themes", "reef/themes" }) |d| try tmp.dir.createDirPath(testing.io, d);
    const bg = "{ \"inherits\": \"dark\", \"ui\": { \"background\": \"#";
    try writeFiles(tmp.dir, &.{
        .{ "sea/themes/base.json", "{ \"inherits\": \"light\", \"ui\": { \"background\": \"#eeeeee\" } }" },
        .{ "sea/themes/ocean-light.json", "{ \"inherits\": \"base\", \"title\": \"Ocean\", \"author\": \"Ada\" }" },
        .{ "sea/themes/ocean-dark.json", bg ++ "000011\" } }" },
        .{ "sea/themes/tide-light.json", "{ \"inherits\": \"userbase\" }" },
        .{ "sea/themes/tide-dark.json", bg ++ "000022\" } }" },
        .{ "reef/themes/coral-light.json", "{ \"inherits\": \"light\" }" },
        .{ "reef/themes/coral-dark.json", bg ++ "000033\" } }" },
        .{ "reef/themes/tide-light.json", "{ \"inherits\": \"light\" }" },
        .{ "reef/themes/tide-dark.json", bg ++ "000044\" } }" },
        .{ "user/userbase.json", "{ \"inherits\": \"light\" }" },
        .{ "user/coral-light.json", "{ \"inherits\": \"light\" }" },
        .{ "user/coral-dark.json", bg ++ "000055\" } }" },
        .{ "shipped/ocean-light.json", "{ \"inherits\": \"light\" }" },
        .{ "shipped/ocean-dark.json", bg ++ "000066\" } }" },
    });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const a = testing.allocator;
    const at = struct {
        fn path(gpa: std.mem.Allocator, r: []const u8, rel: []const u8) ![]u8 {
            return std.fmt.allocPrint(gpa, "{s}/{s}", .{ r, rel });
        }
    };
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const sea: plugin.Plugin = .{ .id = "sea", .name = "Sea", .version = "1.0.0", .path = try at.path(aa, root, "sea"), .source = .user, .themes = &.{
        .{ .name = "ocean", .title = "Ocean", .light = try at.path(aa, root, "sea/themes/ocean-light.json"), .dark = try at.path(aa, root, "sea/themes/ocean-dark.json") },
        .{ .name = "tide", .title = "Tide", .light = try at.path(aa, root, "sea/themes/tide-light.json"), .dark = try at.path(aa, root, "sea/themes/tide-dark.json") },
    } };
    const reef: plugin.Plugin = .{ .id = "reef", .name = "Reef", .version = "1.0.0", .path = try at.path(aa, root, "reef"), .source = .user, .themes = &.{
        .{ .name = "coral", .title = "Coral", .light = try at.path(aa, root, "reef/themes/coral-light.json"), .dark = try at.path(aa, root, "reef/themes/coral-dark.json") },
        .{ .name = "tide", .title = "Tide", .light = try at.path(aa, root, "reef/themes/tide-light.json"), .dark = try at.path(aa, root, "reef/themes/tide-dark.json") },
    } };
    const plugins = [_]*const plugin.Plugin{ &sea, &reef };
    var dirs = [_]std.Io.Dir{ try tmp.dir.openDir(testing.io, "user", .{}), try tmp.dir.openDir(testing.io, "shipped", .{}) };
    defer for (&dirs) |*d| d.close(testing.io);
    const Case = struct { []const u8, ?u24 };
    for ([_]Case{
        .{ "sea:ocean", 0x000011 }, // in full
        .{ "ocean", 0x000011 }, // a plugin's before the shipped one
        .{ "coral", 0x000055 }, // the user's before a plugin's
        .{ "reef:coral", 0x000033 },
        .{ "reef:tide", 0x000044 },
        .{ "tide", null }, // two plugins have it: the default
        .{ "gone:ocean", null }, // its plugin gone or off: the default
        .{ "sea:nope", null },
    }) |c| {
        var p = Pair.loadWith(a, testing.io, &dirs, 1, &plugins, c[0], c[0]);
        defer p.deinit();
        try testing.expectEqual(if (c[1]) |x| zui.Color.hex(x) else Theme.vscode_dark.ui.colors.background, p.dark.ui.colors.background);
    }
    // Always one variant, as the settings window writes it.
    for ([_][2][]const u8{ .{ "sea:ocean", "sea:ocean-light" }, .{ "ocean", "ocean-light" } }) |names| {
        var one = Pair.loadWith(a, testing.io, &dirs, 1, &plugins, names[0], names[1]);
        defer one.deinit();
        try testing.expectEqual(zui.Color.hex(0xeeeeee), one.dark.ui.colors.background);
        try testing.expectEqual(zui.Color.hex(0xeeeeee), one.light.ui.colors.background);
    }
    var dk = Pair.loadWith(a, testing.io, &dirs, 1, &plugins, "sea:ocean-dark", "sea:ocean");
    defer dk.deinit();
    try testing.expectEqual(zui.Color.hex(0x000011), dk.light.ui.colors.background);
    // Inherits from its own folder; not from the user's.
    var p = Pair.loadWith(a, testing.io, &dirs, 1, &plugins, "sea:ocean", "sea:ocean");
    defer p.deinit();
    try testing.expectEqual(zui.Color.hex(0xeeeeee), p.light.ui.colors.background);
    var q = Pair.loadWith(a, testing.io, &dirs, 1, &plugins, "sea:tide", "sea:tide");
    defer q.deinit();
    try testing.expectEqual(Theme.vscode_light.ui.colors.background, q.light.ui.colors.background);
}

test "a theme file's terminal colors (#94): set by name or palette over what it inherits, the presets below; bad keys left out; low contrast said" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "base.json", .data =
        \\{ "inherits": "dark", "palette": { "rose": "#ff5577" },
        \\  "terminal": { "red": "rose", "background": "#101010", "nope": "#000000", "green": 3 } }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "child.json", .data =
        \\{ "inherits": "base", "terminal": { "blue": "#202020" } }
    });
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "child");
    defer t.deinit();
    const c = t.terminalColors();
    try testing.expectEqual(zui.Color.hex(0xff5577), c.ansi[1]);
    try testing.expectEqual(zui.Color.hex(0x101010), c.background);
    try testing.expectEqual(zui.Color.hex(0x202020), c.ansi[4]);
    // Green left as the preset's.
    try testing.expectEqual(Theme.dark.terminalColors().ansi[2], c.ansi[2]);
    var bufs: [16][128]u8 = undefined;
    var found: [16][]const u8 = undefined;
    const bad = unreadableTerminal(&t, &bufs, &found);
    try testing.expectEqual(1, bad.len);
    try testing.expect(std.mem.startsWith(u8, bad[0], "blue: #202020"));
    // A theme that sets none: the presets for its variant.
    try testing.expectEqual(null, Theme.light.terminal);
    try testing.expectEqual(Theme.light.ui.colors.background, Theme.light.terminalColors().background);
}

test "theme (#332 review): a variant's name is there only when loading finds it: a base file alone doesn't count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "sea.json", "{\"inherits\": \"dark\"}" },
        .{ "lake-dark.json", "{\"inherits\": \"dark\"}" },
    });
    const dirs = [_]std.Io.Dir{tmp.dir};
    try testing.expect(Pair.there(testing.io, &dirs, &.{}, "sea", .dark));
    try testing.expect(!Pair.there(testing.io, &dirs, &.{}, "sea-dark", .dark));
    try testing.expect(Pair.there(testing.io, &dirs, &.{}, "lake-dark", .dark));
}

test "theme (#332 review): whether a name is there follows its slot: the dark slot's own file counts for it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{
        .{ "sea.json", "{\"inherits\": \"dark\"}" },
        .{ "sea-dark-dark.json", "{\"inherits\": \"dark\"}" },
        .{ "lake-dark.json", "{\"inherits\": \"dark\"}" },
    });
    const dirs = [_]std.Io.Dir{tmp.dir};
    try testing.expect(Pair.there(testing.io, &dirs, &.{}, "sea-dark", .dark));
    try testing.expect(!Pair.there(testing.io, &dirs, &.{}, "sea-dark", .light));
    try testing.expect(Pair.there(testing.io, &dirs, &.{}, "lake", .dark));
    try testing.expect(!Pair.there(testing.io, &dirs, &.{}, "lake", .light));
    try testing.expect(Pair.there(testing.io, &dirs, &.{}, "sea", .light));
}

test "ui.icons (#356): a theme's icon colors by kind, from the palette too; an unknown kind or a bad color left out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "icons.json",
        \\{
        \\  "palette": { "blue": "#3178c6" },
        \\  "ui": { "icons": { "typescript": "blue", "json": "#cbcb41", "cobol": "#ffffff", "zig": "nope" } }
        \\}
    }});
    const was = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = was;
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "icons");
    defer t.deinit();
    try testing.expectEqual(zui.Color.hex(0x3178c6), t.icons.get(.typescript).?);
    try testing.expectEqual(zui.Color.hex(0xcbcb41), t.icons.get(.json).?);
    try testing.expectEqual(null, t.icons.get(.zig));
}

test "ui regions (#357): a region's background, foreground, border, the activity bar's active and badge; unknown keys and bad colors left out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "regions.json",
        \\{
        \\  "palette": { "navy": "#1e1e5a" },
        \\  "ui": {
        \\    "status_bar": { "background": "navy", "foreground": "#ffffff" },
        \\    "activity_bar": { "active": "#ff8800", "badge": "#00ff00", "glow": "#ffffff" },
        \\    "side_bar": { "border": "nope" },
        \\    "panel": 3
        \\  }
        \\}
    }});
    const was = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = was;
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "regions");
    defer t.deinit();
    try testing.expectEqual(zui.Color.hex(0x1e1e5a), t.regions.get(.status_bar).background.?);
    try testing.expectEqual(zui.Color.hex(0xffffff), t.regions.get(.status_bar).foreground.?);
    try testing.expectEqual(zui.Color.hex(0xff8800), t.regions.get(.activity_bar).active.?);
    try testing.expectEqual(zui.Color.hex(0x00ff00), t.regions.get(.activity_bar).badge.?);
    try testing.expectEqual(null, t.regions.get(.side_bar).border);
    try testing.expectEqual(@as(?zui.Color, null), t.regions.get(.panel).background);
}

test "ui.diff (#414): a theme's diff colors, from the palette too; an unknown key or a bad color left out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(tmp.dir, &.{.{
        "diffs.json",
        \\{
        \\  "palette": { "leaf": "#40a02b" },
        \\  "ui": { "diff": { "added": "leaf", "removed_word": "#d20f3980", "moved": "#ffffff", "removed": "nope" } }
        \\}
    }});
    const was = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = was;
    var t = try Theme.load(testing.allocator, testing.io, tmp.dir, "diffs");
    defer t.deinit();
    try testing.expectEqual(zui.Color.hex(0x40a02b), t.diff.added.?);
    try testing.expect(t.diff.removed_word != null);
    try testing.expectEqual(null, t.diff.removed);
}
