// SPDX-License-Identifier: MIT

//! The Plugins view (#348): plugins listed in the side bar, in the
//! explorer's place, as VS Code's Extensions view, JetBrains' Plugins and
//! Atom's packages; one picked opens its details in a tab.
//!
//! The list: a search field with a filter menu over a tree list of two
//! sections, Installed and Browse (what the plugins index offers that
//! isn't installed), each folding. The search takes `@` words as VS
//! Code's does (`parseQuery`): `@installed`, `@enabled`, `@disabled`,
//! `@updates`, `@builtin`, `@tag:<tag>`, `@contributes:<kind>`; the rest
//! of it is matched against a plugin's name, id, description, publisher
//! and tags, any case. A press on a plugin opens its details as a
//! preview tab (the next press replaces it); a double click or Enter
//! keeps it.
//!
//! The details tab (`buildDetails`): the manifest, as rows: the plugin's
//! name, version, publisher, authors, where it comes from, its tags; Use
//! (`plugins.disabled`), Update, Remove (yours only: a distribution's is
//! only turned off), Install, asking first for one that isn't reviewed
//! or comes from another source than the one installed (#104); its
//! settings page in the settings window (#268); what it contributes, a
//! list per kind; its README.md opened in the Markdown preview.
//!
//! The app draws both into the rects the view sets aside
//! (`View.plugins_area`, `View.plugin_tab_area`) and does what the
//! `Outcome` asks: installs, removals, opening the settings, a README.
//!
//! Spec: https://code.visualstudio.com/docs/editor/extension-marketplace

const std = @import("std");
const zui = @import("zui");
const config = @import("config.zig");
const plugin = @import("plugin.zig");
const suggest = @import("suggest.zig");
const plugin_index = @import("plugin_index.zig");
const plugin_install = @import("plugin_install.zig");
const sw = @import("settings_window.zig");
const plugin_icon = @import("plugin_icon.zig");
const md = @import("markdown.zig");
const md_blocks = @import("markdown_blocks.zig");

const Io = std.Io;
const Rect = zui.DrawList.Rect;

/// What the view and the tab are drawn from: the settings window's
/// Plugins data, the config (for `plugins.disabled`), where to write.
pub const Context = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: *const config.Config,
    /// The user's folder (`layers.Layers.user_path`): `plugins.disabled`
    /// is written into its config.json.
    user_path: ?[]const u8,
    /// The user's config.json can't be read: nothing is written.
    user_broken: bool = false,
    page: sw.PluginsPage,
    /// Where the index's plugin icons are fetched to (#360):
    /// `<cache>/plugin-icons`; null: Browse draws fallbacks.
    icon_dir: ?[]const u8 = null,
    /// The README's code blocks in their languages' colors (#401).
    code_colors: ?md_blocks.Colors = null,
    /// Code blocks' fonts (the editor's).
    code_faces: ?[]const zui.text.Face = null,
};

/// What a frame asks of the app.
pub const Outcome = struct {
    /// config.json was written (`plugins.disabled`): read it again.
    wrote: bool = false,
    /// A plugin to install or update, by id.
    install: ?[]const u8 = null,
    /// A plugin of the user's to remove, by id.
    remove: ?[]const u8 = null,
    /// A plugin's settings page to open in the settings window, by id.
    settings: ?[]const u8 = null,
    /// A plugin's details to show in the tab: `pin` keeps the tab (Enter,
    /// a double click); else it's a preview the next replaces.
    details: ?Details = null,
    /// A README.md to open in the Markdown preview, absolute.
    readme: ?[]const u8 = null,
    /// The theme picker over this plugin's themes (#405), by id.
    themes: ?[]const u8 = null,
};

pub const Details = struct { id: []const u8, pin: bool };

/// What the search asks for: its `@` words, and the rest as text.
pub const Filter = struct {
    installed: bool = false,
    enabled: bool = false,
    disabled: bool = false,
    updates: bool = false,
    builtin: bool = false,
    tag: ?[]const u8 = null,
    contributes: ?Kind = null,
    /// The words that aren't `@` words, joined by single spaces; in the
    /// allocator `parseQuery` was given.
    text: []const u8 = "",
};

/// What a plugin can contribute, for `@contributes:`.
pub const Kind = enum { language_servers, formatters, linters, themes, icon_sets, settings, panels, grammars, file_types, composers };

/// The filter menu's words, as typed into the search.
pub const filter_words = [_][]const u8{ "@installed", "@enabled", "@disabled", "@updates", "@builtin", "@contributes:language_servers", "@contributes:formatters", "@contributes:themes" };

/// `q` read as VS Code's extension search: `@` words, the rest text; an
/// unknown `@` word is text too.
pub fn parseQuery(a: std.mem.Allocator, q: []const u8) error{OutOfMemory}!Filter {
    var out: Filter = .{};
    var rest: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, q, " \t");
    while (it.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "@installed")) {
            out.installed = true;
        } else if (std.ascii.eqlIgnoreCase(word, "@enabled")) {
            out.enabled = true;
        } else if (std.ascii.eqlIgnoreCase(word, "@disabled")) {
            out.disabled = true;
        } else if (std.ascii.eqlIgnoreCase(word, "@updates")) {
            out.updates = true;
        } else if (std.ascii.eqlIgnoreCase(word, "@builtin")) {
            out.builtin = true;
        } else if (std.ascii.startsWithIgnoreCase(word, "@tag:") and word.len > 5) {
            out.tag = word[5..];
        } else if (std.ascii.startsWithIgnoreCase(word, "@contributes:") and std.meta.stringToEnum(Kind, word[13..]) != null) {
            out.contributes = std.meta.stringToEnum(Kind, word[13..]);
        } else {
            if (rest.items.len > 0) try rest.append(a, ' ');
            try rest.appendSlice(a, word);
        }
    }
    out.text = rest.items;
    return out;
}

/// A row of the list: an installed plugin or one the index offers.
pub const Item = union(enum) {
    installed: *const plugin.Plugin,
    offered: *const suggest.Entry,

    fn id(it: Item) []const u8 {
        return switch (it) {
            inline else => |p| p.id,
        };
    }

    /// What it's drawn with when its own icon isn't there (#360).
    fn fallback(it: Item) zui.icons.Icon {
        return switch (it) {
            .installed => |p| plugin_icon.fallbackOf(p),
            .offered => |e| plugin_icon.fallback(e.kinds, if (e.file_types.len > 0) e.file_types else e.files),
        };
    }
};

/// Whether an installed plugin is turned off (`plugins.disabled`).
/// Whether `p` is the only plugin turned on with an icon set `name`.
fn bareIsOnly(c: *const config.Config, p: *const plugin.Plugin, name: []const u8) bool {
    for (c.enabled) |o| {
        if (o == p or std.mem.eql(u8, o.id, p.id)) continue;
        for (o.icon_sets) |set| if (std.mem.eql(u8, set.name, name)) return false;
    }
    return true;
}

fn off(c: *const config.Config, p: *const plugin.Plugin) bool {
    return c.pluginOff(p);
}

/// What the index offers for installed `p`: a newer version; for a
/// distribution's plugin (#400) any other, as the copy installed for the
/// user is used over the built-in one whatever their versions.
pub fn newerOf(pp: sw.PluginsPage, p: *const plugin.Plugin) ?*const suggest.Entry {
    const ix = pp.index orelse return null;
    return offerFor(ix, p);
}

/// `newerOf` over an index (the app counts the updates badge by it).
pub fn offerFor(ix: *const suggest.Index, p: *const plugin.Plugin) ?*const suggest.Entry {
    const e = plugin_index.find(ix, p.id) orelse return null;
    if (p.source == .distribution) return if (std.mem.eql(u8, e.version, p.version)) null else e;
    return if (sw.isNewer(e.version, p.version)) e else null;
}

/// Whether installed `p` contributes `k`.
fn contributes(p: *const plugin.Plugin, k: Kind) bool {
    return switch (k) {
        .language_servers => p.language_servers.len > 0,
        .formatters => p.formatters.len > 0,
        .linters => p.linters.len > 0,
        .themes => p.themes.len > 0,
        .icon_sets => p.icon_sets.len > 0,
        .settings => p.settings.properties.len > 0,
        .panels => if (p.code) |code| code.panels.len > 0 else false,
        .grammars => p.grammars.len > 0,
        .file_types => p.file_types.len > 0,
        .composers => p.composers.len > 0,
    };
}

/// Whether `text` is in any of `words`, any case.
fn any(text: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(w, text) != null) return true;
    return false;
}

/// Whether `it` shows under `f`.
pub fn matches(f: Filter, c: *const config.Config, pp: sw.PluginsPage, it: Item) bool {
    switch (it) {
        .installed => |p| {
            if (f.enabled and off(c, p)) return false;
            if (f.disabled and !off(c, p)) return false;
            if (f.updates and newerOf(pp, p) == null) return false;
            if (f.builtin and p.source != .distribution) return false;
            if (f.tag) |t| if (!any(t, p.tags)) return false;
            if (f.contributes) |k| if (!contributes(p, k)) return false;
            return f.text.len == 0 or any(f.text, &.{ p.name, p.id, p.description, p.publisher }) or any(f.text, p.tags);
        },
        .offered => |e| {
            if (f.installed or f.enabled or f.disabled or f.updates or f.builtin) return false;
            if (f.tag) |t| if (!any(t, e.tags)) return false;
            if (f.contributes) |k| if (!any(@tagName(k), e.kinds)) return false;
            return f.text.len == 0 or any(f.text, &.{ e.name, e.id, e.description, e.publisher }) or any(f.text, e.tags);
        },
    }
}

/// The list's rows: a section's heading or a plugin.
const Row = union(enum) { installed_head: usize, browse_head: usize, item: Item };

/// The view's state, kept while swala runs.
pub const State = struct {
    query: std.ArrayList(u8) = .empty,
    installed_open: bool = true,
    browse_open: bool = true,
    selected: usize = 0,
    /// The list's id, for the focus (Escape back to the text).
    list_id: zui.Id = .none,
    /// The last press: a second on the same row soon after pins it.
    last_press: ?struct { row: usize, at: i64 } = null,
    /// A plugin to install once confirmed (not reviewed, or another
    /// source than the one installed), by id.
    confirm_buf: [plugin.max_id]u8 = undefined,
    confirm_len: usize = 0,
    /// The details page's height last frame: what it scrolls.
    details_h: f32 = 0,
    /// Why the last change wasn't saved; empty when it was.
    failed_buf: [160]u8 = undefined,
    failed: []const u8 = "",
    /// Plugins' icons (#360), loaded once.
    icons: plugin_icon.Cache = .{},
    /// The details' tab: 0 General, 1 Settings.
    tab: usize = 0,
    /// The README shown, read once per plugin (#360 design).
    readme_id: std.ArrayList(u8) = .empty,
    readme_text: ?[]u8 = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.query.deinit(gpa);
        s.icons.deinit(gpa);
        s.readme_id.deinit(gpa);
        if (s.readme_text) |t| gpa.free(t);
        s.* = undefined;
    }

    /// The rows for `ctx` under the search, in `a`.
    fn rows(s: *const State, a: std.mem.Allocator, ctx: Context) ![]const Row {
        const flt = try parseQuery(a, s.query.items);
        var inst: std.ArrayList(Row) = .empty;
        for (ctx.page.installed) |*p| if (matches(flt, ctx.config, ctx.page, .{ .installed = p })) try inst.append(a, .{ .item = .{ .installed = p } });
        var browse: std.ArrayList(Row) = .empty;
        if (ctx.page.index) |ix| for (ix.entries) |*e| {
            const here = for (ctx.page.installed) |p| {
                if (std.mem.eql(u8, p.id, e.id)) break true;
            } else false;
            if (!here and matches(flt, ctx.config, ctx.page, .{ .offered = e })) try browse.append(a, .{ .item = .{ .offered = e } });
        };
        var out: std.ArrayList(Row) = .empty;
        try out.append(a, .{ .installed_head = inst.items.len });
        if (s.installed_open) try out.appendSlice(a, inst.items);
        if (ctx.page.index != null) {
            try out.append(a, .{ .browse_head = browse.items.len });
            if (s.browse_open) try out.appendSlice(a, browse.items);
        }
        return out.items;
    }

    /// `it`'s own icon (#360), loaded or fetched the first time it's
    /// drawn; null: the fallback.
    fn iconOf(s: *State, f: *zui.Ui.Frame, ctx: Context, it: Item) ?*const plugin_icon.Loaded {
        switch (it) {
            .installed => |p| return s.icons.installed(ctx.gpa, ctx.io, p),
            .offered => |e| {
                const dir = ctx.icon_dir orelse return null;
                if (e.icon_sha256.len == 0) return null;
                if (s.icons.offered(ctx.gpa, ctx.io, dir, e.icon_sha256)) |l| return l;
                s.icons.fetch(f, ctx.io, dir, e.icon_url, e.icon_sha256);
                return null;
            },
        }
    }

    /// Plugin `id`'s icon for its tab: its own when it's a vector one,
    /// else its fallback.
    pub fn tabIcon(s: *State, f: *zui.Ui.Frame, ctx: Context, id: []const u8) zui.icons.Icon {
        const it = itemOf(ctx, id) orelse return zui.icons.lucide.puzzle;
        return plugin_icon.tabIcon(s.iconOf(f, ctx, it), it.fallback());
    }

    /// The view in `rect`: the search and its filter menu over the list.
    pub fn build(s: *State, f: *zui.Ui.Frame, rect: Rect, ctx: Context) !Outcome {
        const ws = zui.widgets;
        const a = f.arena;
        var out: Outcome = .{};
        try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.surface } });
        const sc = f.scale;
        const pad = @round(f.theme.spacing.md * sc);
        const fh = ws.controlHeight(f);
        try f.beginNode(.{ .role = .group, .label = "Plugins", .bounds = rect });
        defer f.endNode();
        var y = rect.y + pad;
        const mw = @min(@max(0, rect.w - 2 * pad), @round(36 * sc));
        const field_w = @max(0, rect.w - 3 * pad - mw);
        if (field_w > 0) _ = try ws.searchField(f, @src(), .{ .x = rect.x + pad, .y = y, .w = field_w, .h = fh }, ctx.gpa, &s.query, .{ .label = "Search plugins", .placeholder = "Search plugins (@ to filter)" });
        // The filter menu: its word added to the search.
        var items: [filter_words.len]ws.MenuItem = undefined;
        for (filter_words, &items) |w, *it| it.* = .{ .label = w };
        if (mw > 0) if (try ws.menuButton(f, @src(), .{ .x = rect.x + rect.w - pad - mw, .y = y, .w = mw, .h = fh }, "", &items, .{ .icon = zui.icons.lucide.list_filter, .label = "Filter plugins" })) |p| {
            const w = filter_words[p.item];
            if (std.mem.indexOf(u8, s.query.items, w) == null) {
                if (s.query.items.len > 0 and s.query.items[s.query.items.len - 1] != ' ') try s.query.append(ctx.gpa, ' ');
                try s.query.appendSlice(ctx.gpa, w);
                try s.query.append(ctx.gpa, ' ');
            }
        };
        y += fh + pad;
        // What the last install did, or the one under way.
        const status: []const u8 = if (ctx.page.installing) |id| try std.fmt.allocPrint(a, "Installing {s}…", .{sw.nameOf(ctx.page, id)}) else ctx.page.status;
        if (status.len > 0) {
            try ws.label(f, .{ .x = rect.x + pad, .y = y, .w = @max(0, rect.w - 2 * pad), .h = fh }, status, .{ .color = f.theme.colors.text_muted });
            y += fh;
        }
        const list = try s.rows(a, ctx);
        const row_h = @round(2 * f.theme.text_sizes.body * 1.4 + 6);
        if (s.selected >= list.len) s.selected = list.len -| 1;
        const lr: Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = @max(0, rect.y + rect.h - y) };
        var l = try ws.beginList(f, @src(), lr, list.len, &s.selected, .{ .label = "Plugins", .tree = true, .row_h = row_h });
        s.list_id = l.id;
        while (l.next() catch |err| {
            _ = try l.end();
            return err;
        }) |row| try s.drawRow(f, row, list[row.index], ctx);
        const r = try l.end();
        // A section's heading opens and closes it.
        for ([_]?usize{ r.toggle, r.activated, r.pressed }) |hit| if (hit) |i| if (i < list.len) switch (list[i]) {
            .installed_head => {
                s.installed_open = !s.installed_open;
                return out;
            },
            .browse_head => {
                s.browse_open = !s.browse_open;
                return out;
            },
            .item => {},
        };
        if (r.expand) |i| if (i < list.len) switch (list[i]) {
            .installed_head => s.installed_open = true,
            .browse_head => s.browse_open = true,
            .item => {},
        };
        if (r.collapse) |i| if (i < list.len) switch (list[i]) {
            .installed_head => s.installed_open = false,
            .browse_head => s.browse_open = false,
            .item => {},
        };
        // A plugin pressed: its details as a preview; Enter or a second
        // press soon after keeps the tab.
        if (r.activated) |i| if (i < list.len and list[i] == .item) {
            out.details = .{ .id = list[i].item.id(), .pin = true };
        };
        if (r.pressed) |i| if (i < list.len and list[i] == .item) {
            const twice = if (s.last_press) |lp| lp.row == i and f.time_ms - lp.at <= 400 else false;
            s.last_press = .{ .row = i, .at = f.time_ms };
            out.details = .{ .id = list[i].item.id(), .pin = twice };
        };
        if (r.changed and out.details == null) if (s.selected < list.len and list[s.selected] == .item) {
            out.details = .{ .id = list[s.selected].item.id(), .pin = false };
        };
        return out;
    }

    fn drawRow(s: *State, f: *zui.Ui.Frame, row: zui.widgets.ListRow, it: Row, ctx: Context) !void {
        const a = f.arena;
        const c = f.theme.colors;
        const node = &f.semantics.nodes.items[row.node];
        switch (it) {
            .installed_head, .browse_head => |n| {
                const unfolded = if (it == .installed_head) s.installed_open else s.browse_open;
                const title = if (it == .installed_head) "Installed" else "Browse";
                node.label = try std.fmt.allocPrint(a, "{s} ({d})", .{ title, n });
                const content = try row.disclosure(0, if (unfolded) .open else .closed);
                try zui.widgets.label(f, content, node.label, .{ .color = c.text_muted });
            },
            .item => |item| {
                const content = try row.disclosure(1, .leaf);
                const inset = @round(4 * f.scale);
                const half = content.h / 2;
                const name, const version, const line, const mark = switch (item) {
                    .installed => |p| .{ p.name, p.version, if (p.description.len > 0) p.description else p.publisher, if (off(ctx.config, p)) "Off" else if (newerOf(ctx.page, p) != null) "Update" else "" },
                    .offered => |e| .{ e.name, e.version, if (e.description.len > 0) e.description else e.publisher, "" },
                };
                node.label = name;
                node.description = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{ version, if (mark.len > 0) ", " else "", mark, if (line.len > 0) ": " else "", line });
                // #360: its icon, left of its name (decorative: the row says it).
                const side = @max(0, @min(content.h - 2 * inset, @round(32 * f.scale)));
                try plugin_icon.draw(f, .{ .x = content.x + inset, .y = content.y + (content.h - side) / 2, .w = side, .h = side }, s.iconOf(f, ctx, item), item.fallback());
                const tx = content.x + 3 * inset + side;
                const mw = if (mark.len > 0) @ceil(zui.text.width(f.faces, mark, f.theme.text_sizes.caption * f.scale)) + 2 * inset else 0;
                const tw = @max(0, content.x + content.w - tx - inset - mw);
                try zui.widgets.label(f, .{ .x = tx, .y = content.y, .w = tw, .h = half }, try std.fmt.allocPrint(a, "{s}  {s}", .{ name, version }), .{});
                try zui.widgets.label(f, .{ .x = tx, .y = content.y + half, .w = tw, .h = half }, line, .{ .color = c.text_muted, .size = f.theme.text_sizes.caption });
                if (mark.len > 0) try zui.widgets.label(f, .{ .x = content.x + content.w - mw, .y = content.y, .w = mw - inset, .h = half }, mark, .{ .color = c.accent, .size = f.theme.text_sizes.caption });
            },
        }
    }

    /// Plugin `id`'s details in `rect`: the tab's page.
    pub fn buildDetails(s: *State, f: *zui.Ui.Frame, rect: Rect, ctx: Context, id: []const u8) !Outcome {
        const ws = zui.widgets;
        const a = f.arena;
        const c = ctx.config;
        const pp = ctx.page;
        var out: Outcome = .{};
        const sc = f.scale;
        const pad = @round(f.theme.spacing.xl * sc);
        const gap = @round(f.theme.spacing.lg * sc);
        const width = @max(0, @min(rect.w - 2 * pad, @round(720 * sc)));
        const x = rect.x + pad;
        try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.background } });
        const installed: ?*const plugin.Plugin = for (pp.installed) |*p| {
            if (std.mem.eql(u8, p.id, id)) break p;
        } else null;
        const offered: ?*const suggest.Entry = if (pp.index) |ix| plugin_index.find(ix, id) else null;
        const sid = f.id(@src(), 0);
        const scr = try f.state(zui.Scroll, sid);
        const bar = @round(8 * sc);
        const bounds: zui.Scroll.Bounds = .{ .hit = rect, .view = rect, .content_w = rect.w, .content_h = s.details_h, .step = @round(48 * sc), .bar = bar };
        try scr.update(f, sid, bounds);
        try scr.begin(f, rect);
        const top = rect.y - @as(f32, @floatCast(scr.y));
        var y = top + pad;
        const busy = pp.installing != null;
        const locked = ctx.user_broken or ctx.user_path == null;
        if (installed == null and offered == null) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, id, "This plugin isn't installed any more, and the plugins index doesn't offer it.", .{});
            y += try g.end() + gap;
        }
        // The header (#360 design: A + B + E): its icon, then its name
        // and version, who makes it, what it does, and facts in a line.
        const name = if (installed) |p| p.name else if (offered) |e| e.name else id;
        const version = if (installed) |p| p.version else if (offered) |e| e.version else "";
        const desc = if (installed) |p| p.description else if (offered) |e| e.description else "";
        const muted = f.theme.colors.text_muted;
        const line_h = @round(f.theme.text_sizes.body * 1.5 * sc);
        if (installed != null or offered != null) {
            const it: Item = if (installed) |p| .{ .installed = p } else .{ .offered = offered.? };
            const side = @round(64 * sc);
            try plugin_icon.draw(f, .{ .x = x, .y = y, .w = side, .h = side }, s.iconOf(f, ctx, it), it.fallback());
            const tx = x + side + gap;
            const tw = @max(0, width - side - gap);
            try f.beginNode(.{ .role = .group, .label = try std.fmt.allocPrint(a, "{s} {s}", .{ name, version }), .bounds = .{ .x = x, .y = y, .w = width, .h = side } });
            var ty = y;
            const title_h = @round(f.theme.text_sizes.title * 1.4 * sc);
            const name_w = @min(tw, @ceil(zui.text.width(f.faces, name, f.theme.text_sizes.title * sc)) + gap);
            try ws.label(f, .{ .x = tx, .y = ty, .w = name_w, .h = title_h }, name, .{ .role = .title });
            try ws.label(f, .{ .x = tx + name_w, .y = ty, .w = @max(0, tw - name_w), .h = title_h }, version, .{ .color = muted, .size = f.theme.text_sizes.caption });
            ty += title_h;
            const publisher = if (installed) |p| p.publisher else offered.?.publisher;
            const authors = if (installed) |p| try std.mem.join(a, ", ", p.authors) else "";
            const who = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ publisher, if (publisher.len > 0 and authors.len > 0) " · " else "", authors });
            if (who.len > 0) {
                try ws.label(f, .{ .x = tx, .y = ty, .w = tw, .h = line_h }, who, .{ .color = muted });
                ty += line_h;
            }
            if (desc.len > 0) {
                try ws.label(f, .{ .x = tx, .y = ty, .w = tw, .h = line_h }, desc, .{});
                ty += line_h;
            }
            // "Reviewed" by where the copy installed came from, not the
            // entry offered now (#379 review).
            var src_buf: [suggest.max_url]u8 = undefined;
            const came = if (installed != null and pp.io != null and pp.root != null) plugin_install.sourceOf(pp.io.?, pp.root.?, installed.?.id, &src_buf) else null;
            const from: []const u8 = if (installed) |p| switch (p.source) {
                .user => if (offered) |e| (if (plugin_index.reviewed(e) and came != null and std.mem.eql(u8, came.?, e.source)) "Reviewed · Installed by you" else "Installed by you") else "Installed by you",
                .distribution => if (p.off_by_default) "Comes with your system" else "Comes with your system: it can only be turned off",
            } else if (plugin_index.reviewed(offered.?)) "swala's plugins (reviewed)" else try std.fmt.allocPrint(a, "{s} (not reviewed)", .{plugin_index.hostOf(offered.?.source)});
            const starts_off: []const u8 = if (installed) |p| (if (p.off_by_default) " · Off by default" else "") else "";
            const works: []const u8 = if (offered) |e| (if (e.swala.len > 0) try std.fmt.allocPrint(a, " · swala {s}", .{e.swala}) else "") else "";
            try ws.label(f, .{ .x = tx, .y = ty, .w = tw, .h = line_h }, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ from, starts_off, works }), .{ .color = muted, .size = f.theme.text_sizes.caption });
            ty += line_h;
            f.endNode();
            y = @max(y + side, ty) + gap;
        }
        // What can be done with it, in a row: the main action, the rest
        // in a menu, its tags, and the switch turning it on or off.
        const status: []const u8 = if (pp.installing) |i| try std.fmt.allocPrint(a, "Installing {s}…", .{sw.nameOf(pp, i)}) else pp.status;
        const bh = ws.controlHeight(f);
        var readme_path: ?[]const u8 = null;
        if (installed) |p| {
            const readme = try std.fs.path.join(a, &.{ p.path, "README.md" });
            const there = if (pp.io) |io| (if (Io.Dir.cwd().statFile(io, readme, .{})) |st| st.kind == .file else |_| false) else false;
            if (there) readme_path = readme;
        }
        if (installed != null or offered != null) {
            var ax = x;
            const pad_b = @round(f.theme.spacing.lg * sc);
            if (installed) |p| {
                const mine = p.source == .user and pp.root != null;
                if (newerOf(pp, p)) |e| {
                    // A distribution's: the index's installed as the user's copy (#400).
                    const over = p.source == .distribution;
                    const t = if (over)
                        try std.fmt.allocPrint(a, "Install {s} {s} over the built-in", .{ p.name, e.version })
                    else
                        try std.fmt.allocPrint(a, "Update {s} to {s}", .{ p.name, e.version });
                    const bw = @ceil(zui.text.width(f.faces, t, f.theme.text_sizes.body * sc)) + 2 * pad_b;
                    if (try ws.button(f, @src(), .{ .x = ax, .y = y, .w = bw, .h = bh }, t, .{ .kind = .primary, .disabled = busy or pp.root == null or e.sha256.len != 64 or e.url.len == 0 })) {
                        var buf: [suggest.max_url]u8 = undefined;
                        const was = if (over) null else if (pp.io) |io| plugin_install.sourceOf(io, pp.root.?, p.id, &buf) else null;
                        s.ask(e, over or (if (was) |src| std.mem.eql(u8, src, e.source) else false), &out);
                    }
                    ax += bw + @round(8 * sc);
                }
                // The rest in a menu: Remove, the README in the preview, settings.
                var items: [3]ws.MenuItem = undefined;
                var acts: [3]enum { remove, readme, settings } = undefined;
                var n: usize = 0;
                if (mine) {
                    items[n] = .{ .label = try std.fmt.allocPrint(a, "Remove {s}", .{p.name}), .disabled = busy };
                    acts[n] = .remove;
                    n += 1;
                }
                if (readme_path != null) {
                    items[n] = .{ .label = "Open README" };
                    acts[n] = .readme;
                    n += 1;
                }
                if (p.settings.properties.len > 0) {
                    items[n] = .{ .label = try std.fmt.allocPrint(a, "{s} settings", .{p.settings.title}) };
                    acts[n] = .settings;
                    n += 1;
                }
                // Its icon set or themes, one press from use (#405).
                if (!off(c, p) and p.icon_sets.len > 0) {
                    const value = try std.fmt.allocPrint(a, "{s}:{s}", .{ p.id, p.icon_sets[0].name });
                    // A bare name only while no other plugin turned on has a
                    // set of it: else none is used (`icon_set.find`).
                    const in_use = std.mem.eql(u8, c.icon_set, value) or (std.mem.eql(u8, c.icon_set, p.icon_sets[0].name) and bareIsOnly(c, p, c.icon_set));
                    const t = "Use as file icons";
                    const bw = @ceil(zui.text.width(f.faces, t, f.theme.text_sizes.body * sc)) + 2 * pad_b;
                    if (try ws.button(f, @src(), .{ .x = ax, .y = y, .w = bw, .h = bh }, t, .{ .disabled = locked }) and !in_use)
                        out.wrote = s.writeKey(ctx, "icon_set", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(value, .{})})) or out.wrote;
                    const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
                    node.role = .toggle_button;
                    node.state.pressed = in_use;
                    ax += bw + @round(8 * sc);
                }
                if (!off(c, p) and p.themes.len > 0) {
                    const t = "Use theme…";
                    const bw = @ceil(zui.text.width(f.faces, t, f.theme.text_sizes.body * sc)) + 2 * pad_b;
                    if (try ws.button(f, @src(), .{ .x = ax, .y = y, .w = bw, .h = bh }, t, .{ .disabled = locked })) out.themes = p.id;
                    ax += bw + @round(8 * sc);
                }
                if (n > 0) {
                    if (try ws.menuButton(f, @src(), .{ .x = ax, .y = y, .w = @round(bh * 1.7), .h = bh }, "", items[0..n], .{ .icon = zui.icons.lucide.ellipsis, .label = try std.fmt.allocPrint(a, "More for {s}", .{p.name}) })) |pk| switch (acts[pk.item]) {
                        .remove => out.remove = p.id,
                        .readme => out.readme = readme_path,
                        .settings => out.settings = p.id,
                    };
                    ax += @round(bh * 1.7) + @round(8 * sc);
                }
                // The switch at the row's end; on a line of its own when
                // the row has no room for it.
                var on = !off(c, p);
                const use = try std.fmt.allocPrint(a, "Use {s}", .{p.name});
                const sw_w = @ceil(zui.text.width(f.faces, use, f.theme.text_sizes.body * sc)) + @round(56 * sc);
                var sw_x = x + width - sw_w;
                if (sw_x < ax) {
                    if (ax > x) y += bh + @round(8 * sc);
                    sw_x = x;
                }
                if (try ws.toggle(f, @src(), .{ .x = sw_x, .y = y, .w = sw_w, .h = bh }, use, &on, .{ .disabled = locked })) {
                    // One off by default is turned on by plugins.enabled
                    // (#513), and out of disabled, which wins.
                    // A list at config.json's limit takes no more: what
                    // reads it would refuse it whole (#522 review).
                    const list = if (p.off_by_default) c.plugins_on else c.plugins_off;
                    const adding = if (p.off_by_default) on else !on;
                    if (adding and list.len >= config.max_args and !config.Config.contains(list, p.id)) {
                        s.failed = std.fmt.bufPrint(&s.failed_buf, "plugins.{s} holds {d} plugins already, its most: take one out first.", .{ if (p.off_by_default) "enabled" else "disabled", config.max_args }) catch "That list is full: take a plugin out first.";
                    } else if (p.off_by_default) {
                        const first = s.writeIds(ctx, "enabled", try sw.idsWith(a, c.plugins_on, p.id, on));
                        // Out of disabled too; a failure there stays said,
                        // and what was written is still reloaded.
                        if (first and on and config.Config.contains(c.plugins_off, p.id))
                            _ = s.writeIds(ctx, "disabled", try sw.idsWith(a, c.plugins_off, p.id, false));
                        out.wrote = first or out.wrote;
                    } else out.wrote = s.writeIds(ctx, "disabled", try sw.idsWith(a, c.plugins_off, p.id, !on)) or out.wrote;
                }
            } else if (offered) |e| {
                const t = try std.fmt.allocPrint(a, "Install {s}", .{e.name});
                const bw = @ceil(zui.text.width(f.faces, t, f.theme.text_sizes.body * sc)) + 2 * pad_b;
                if (try ws.button(f, @src(), .{ .x = ax, .y = y, .w = bw, .h = bh }, t, .{ .kind = .primary, .disabled = busy or pp.root == null or e.sha256.len != 64 }))
                    s.ask(e, true, &out);
                ax += bw + @round(8 * sc);
                if (e.size > 0) try ws.label(f, .{ .x = ax, .y = y, .w = @max(0, x + width - ax), .h = bh }, try std.fmt.allocPrint(a, "{Bi:.1}", .{e.size}), .{ .color = muted, .size = f.theme.text_sizes.caption });
            }
            y += bh + @round(8 * sc);
            // Its tags, as chips.
            const tags = if (installed) |p| p.tags else offered.?.tags;
            if (tags.len > 0) {
                var cx = x;
                const ch = @round(f.theme.text_sizes.caption * 1.8 * sc);
                for (tags) |t| {
                    const cw = @ceil(zui.text.width(f.faces, t, f.theme.text_sizes.caption * sc)) + @round(18 * sc);
                    if (cx + cw > x + width) break;
                    try f.draw(.{ .rect = .{ .bounds = .{ .x = cx, .y = y, .w = cw, .h = ch }, .color = f.theme.colors.surface, .radius = .all(ch / 2) } });
                    try ws.label(f, .{ .x = cx, .y = y, .w = cw, .h = ch }, t, .{ .color = muted, .size = f.theme.text_sizes.caption, .@"align" = .center });
                    cx += cw + @round(6 * sc);
                }
                y += ch + @round(8 * sc);
            }
            if (status.len > 0) {
                try ws.label(f, .{ .x = x, .y = y, .w = width, .h = line_h }, status, .{ .color = muted });
                y += line_h;
            }
            y += gap - @round(8 * sc);
        }
        if (s.failed.len > 0) {
            var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Not saved", s.failed, .{});
            y += try g.end() + gap;
        }
        // Asked first: not reviewed, or from another source.
        if (s.confirm_len > 0) if (pp.index) |ix| if (plugin_index.find(ix, s.confirm_buf[0..s.confirm_len])) |e| {
            const host = plugin_index.hostOf(e.source);
            const why = if (!plugin_index.reviewed(e))
                try std.fmt.allocPrint(a, "{s} isn't reviewed: it comes from {s}, not swala's plugins. A plugin runs with your permissions.", .{ e.name, if (host.len > 0) host else "elsewhere" })
            else
                try std.fmt.allocPrint(a, "This {s} comes from swala's plugins, not where the one installed came from. A plugin runs with your permissions.", .{e.name});
            var asking = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, try std.fmt.allocPrint(a, "Install {s}?", .{e.name}), "", .{});
            _ = try asking.actionRow(@src(), why, .{ .activatable = false });
            if (try asking.buttonRow(@src(), try std.fmt.allocPrint(a, "Install {s} anyway", .{e.name}), .{ .disabled = busy, .suggested = true })) {
                out.install = e.id;
                s.confirm_len = 0;
            }
            if (try asking.buttonRow(@src(), "Cancel", .{})) s.confirm_len = 0;
            y += try asking.end() + gap;
        };
        // Two tabs: General (its README, what it adds) and Settings.
        if (installed != null or offered != null) {
            const has_settings = if (installed) |p| p.settings.properties.len > 0 else false;
            const names: []const []const u8 = if (has_settings) &.{ "General", "Settings" } else &.{"General"};
            if (s.tab >= names.len) s.tab = 0;
            _ = try ws.tabs(f, @src(), .{ .x = x, .y = y, .w = width, .h = bh }, names, &s.tab, .{ .label = try std.fmt.allocPrint(a, "{s} details", .{name}) });
            y += bh + gap;
            if (s.tab == 0) {
                if (installed) |p| {
                    if (readme_path) |rp| if (s.readmeOf(ctx, p.id, rp)) |text| {
                        y = try md_blocks.draw(f, try md.parse(a, text), x, y, width, .{ .code_faces = ctx.code_faces, .colors = ctx.code_colors }) + gap;
                    };
                    y = try contributionsOf(f, p, x, y, width, gap, false);
                } else if (offered) |e| if (e.kinds.len > 0 or e.languages.len > 0) {
                    var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Contributes", "", .{});
                    for (e.kinds, 0..) |k, i| _ = try g.actionRow(@src(), k, .{ .key = i, .activatable = false });
                    if (e.languages.len > 0) _ = try g.actionRow(@src(), "Languages", .{ .value = try std.mem.join(a, ", ", e.languages), .activatable = false });
                    y += try g.end() + gap;
                };
            } else if (installed) |p| {
                var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, p.settings.title, "", .{});
                for (p.settings.properties, 0..) |*st, i| {
                    const from: []const u8 = if (c.settingFrom(st)) |k| switch (k) {
                        .user => "set by you",
                        .machine => "set for this machine",
                        .shipped => "set by your system",
                        else => "set by this folder",
                    } else "default";
                    _ = try g.actionRow(@src(), st.key, .{ .key = i, .subtitle = if (st.description.len > 0) try std.fmt.allocPrint(a, "{s} ({s})", .{ st.description, from }) else from, .value = try valueText(a, c.setting(st)), .activatable = false });
                }
                if (try g.actionRow(@src(), "Change these settings", .{ .end_icon = zui.icons.lucide.chevron_right })) out.settings = p.id;
                y += try g.end() + gap;
            }
        }
        y += pad - gap;
        try scr.end(f);
        s.details_h = y - top + bar;
        try scr.bars(f, sid, bounds, f.theme.scrollbar());
        return out;
    }

    /// Plugin `id`'s README at `path`, read once while it's the one
    /// shown: a regular file, at most `max_readme`; null when it can't
    /// be read.
    fn readmeOf(s: *State, ctx: Context, id: []const u8, path: []const u8) ?[]const u8 {
        if (!std.mem.eql(u8, s.readme_id.items, id)) {
            if (s.readme_text) |t| ctx.gpa.free(t);
            s.readme_text = null;
            s.readme_id.clearRetainingCapacity();
            s.readme_id.appendSlice(ctx.gpa, id) catch return null;
            var why: []const u8 = "";
            const dir = std.fs.path.dirname(path) orelse return null;
            plugin.regularInside(ctx.io, path, dir.len + 1, &why) catch return null;
            s.readme_text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(max_readme)) catch null;
        }
        return s.readme_text;
    }

    /// Installs `e` at once when it's reviewed and from the source
    /// already used (`same`); else asks first.
    fn ask(s: *State, e: *const suggest.Entry, same: bool, out: *Outcome) void {
        if (plugin_index.reviewed(e) and same) {
            out.install = e.id;
            return;
        }
        const n = @min(e.id.len, s.confirm_buf.len);
        @memcpy(s.confirm_buf[0..n], e.id[0..n]);
        s.confirm_len = n;
    }

    /// `plugins.<key>` (disabled, enabled) written as `value`; true when
    /// it was.
    fn writeIds(s: *State, ctx: Context, key: []const u8, value: []const u8) bool {
        sw.writeSettingIn(ctx.gpa, ctx.io, ctx.user_path, "plugins", key, value) catch |e| {
            s.failed = switch (e) {
                error.Broken => "Your config.json changed and can't be read: nothing was written.",
                error.NoHome => "There's no home folder to save settings in.",
                else => std.fmt.bufPrint(&s.failed_buf, "config.json couldn't be written: {t}.", .{e}) catch "config.json couldn't be written.",
            };
            std.log.warn("plugins: plugins.{s}: {s}", .{ key, s.failed });
            return false;
        };
        s.failed = "";
        return true;
    }

    /// `key` written to the user's config.json as `value` (JSON); false,
    /// said in the view, when it can't be.
    fn writeKey(s: *State, ctx: Context, key: []const u8, value: []const u8) bool {
        sw.writeSetting(ctx.gpa, ctx.io, ctx.user_path, key, value) catch |e| {
            s.failed = std.fmt.bufPrint(&s.failed_buf, "config.json couldn't be written: {t}.", .{e}) catch "config.json couldn't be written.";
            return false;
        };
        s.failed = "";
        return true;
    }
};

/// The longest README shown in a plugin's details.
pub const max_readme = 256 << 10;

/// A plugin setting's value in words.
fn valueText(a: std.mem.Allocator, v: plugin.Value) ![]const u8 {
    return switch (v) {
        .boolean => |b| if (b) "on" else "off",
        .number => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .string => |t| t,
        .strings => |l| try std.mem.join(a, ", ", l),
        .map => |m| try std.fmt.allocPrint(a, "{d} entries", .{m.len}),
    };
}

/// Installed `p`'s contributions, a group per kind it has, from `y`;
/// where the next goes.
fn contributionsOf(f: *zui.Ui.Frame, p: *const plugin.Plugin, x: f32, y_in: f32, width: f32, gap: f32, with_settings: bool) !f32 {
    const ws = zui.widgets;
    const a = f.arena;
    var y = y_in;
    if (p.language_servers.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Language servers", "", .{});
        for (p.language_servers, 0..) |sv, i| _ = try g.actionRow(@src(), sv.name, .{ .key = i, .subtitle = try std.mem.join(a, " ", sv.command), .value = sv.language, .activatable = false });
        y += try g.end() + gap;
    }
    if (p.formatters.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Formatters", "", .{});
        for (p.formatters, 0..) |fm, i| _ = try g.actionRow(@src(), fm.name, .{ .key = i, .subtitle = try std.mem.join(a, " ", fm.command), .value = try std.mem.join(a, ", ", fm.languages), .activatable = false });
        y += try g.end() + gap;
    }
    if (p.linters.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Linters", "", .{});
        for (p.linters, 0..) |ln, i| _ = try g.actionRow(@src(), ln.name, .{ .key = i, .subtitle = try std.mem.join(a, " ", ln.command), .value = try std.mem.join(a, ", ", ln.languages), .activatable = false });
        y += try g.end() + gap;
    }
    if (p.composers.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Composers", "", .{});
        for (p.composers, 0..) |cm, i| _ = try g.actionRow(@src(), if (cm.title.len > 0) cm.title else cm.name, .{ .key = i, .subtitle = try std.mem.join(a, " ", cm.command), .value = if (cm.default) "Default" else "", .activatable = false });
        y += try g.end() + gap;
    }
    if (p.file_types.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "File types", "", .{});
        for (p.file_types, 0..) |ft, i| _ = try g.actionRow(@src(), ft.pattern, .{ .key = i, .value = ft.language, .activatable = false });
        y += try g.end() + gap;
    }
    if (p.themes.len > 0 or p.icon_sets.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Themes and icons", "", .{});
        for (p.themes, 0..) |t, i| _ = try g.actionRow(@src(), t.title, .{ .key = i, .value = "Theme", .activatable = false });
        for (p.icon_sets, 0..) |t, i| _ = try g.actionRow(@src(), t.title, .{ .key = 1000 + i, .value = "File icons", .activatable = false });
        y += try g.end() + gap;
    }
    if (with_settings and p.settings.properties.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Settings", "", .{});
        for (p.settings.properties, 0..) |st, i| _ = try g.actionRow(@src(), st.key, .{ .key = i, .subtitle = st.description, .value = @tagName(st.default), .activatable = false });
        y += try g.end() + gap;
    }
    if (p.code) |code| if (code.panels.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Panels", "", .{});
        for (code.panels, 0..) |pn, i| _ = try g.actionRow(@src(), pn.title, .{ .key = i, .activatable = false });
        y += try g.end() + gap;
    };
    if (p.grammars.len > 0) {
        var g = try ws.beginPreferencesGroup(f, @src(), .{ .x = x, .y = y, .w = width, .h = 0 }, "Grammars", "", .{});
        for (p.grammars, 0..) |gr, i| _ = try g.actionRow(@src(), if (gr.language.names.len > 0) gr.language.names[0] else "grammar", .{ .key = i, .activatable = false });
        y += try g.end() + gap;
    }
    return y;
}

// --- tests

const testing = std.testing;

const test_index =
    \\{ "schema": 1, "plugins": [
    \\  { "id": "pets", "name": "Pets", "version": "2.0.0", "swala": ">=0.1.0", "url": "https://x/pets.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["panels"],
    \\    "source": "https://github.com/forinda/swala-plugins/releases/download/index/index.json" },
    \\  { "id": "cats", "name": "Cats", "version": "1.0.0", "swala": ">=0.1.0", "url": "https://x/cats.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["grammars"],
    \\    "description": "Meows.", "tags": ["felines"], "source": "https://o.example/i.json",
    \\    "icon": { "url": "https://o.example/cats.png", "sha256": "CATS_ICON_SHA256_CATS_ICON_SHA256_CATS_ICON_SHA256_CATS_ICON_SHA2" } },
    \\  { "id": "rust", "name": "Rust", "version": "0.9.0", "swala": ">=0.1.0", "url": "https://x/r.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["grammars"],
    \\    "source": "https://github.com/forinda/swala-plugins/releases/download/index/index.json" },
    \\  { "id": "zig-extra", "name": "Zig Extra", "version": "1.0.0", "swala": ">=0.1.0", "url": "https://x/z.tar.gz",
    \\    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "kinds": ["language_servers"],
    \\    "file_types": [".zig"], "source": "https://github.com/forinda/swala-plugins/releases/download/index/index.json" } ] }
;

const test_settings = [_]plugin.Setting{.{ .key = "pets.kind", .default = .{ .string = "cat" }, .choices = &.{ "cat", "dog" }, .titles = &.{ "Cat", "Dog" } }};
const test_formatters = [_]plugin.Formatter{.{ .name = "petfmt", .languages = &.{"pet"}, .command = &.{ "petfmt", "-" } }};
const test_composers = [_]plugin.Composer{.{ .name = "petbot", .title = "Pet Bot", .command = &.{"petbot-acp"} }};
const test_installed = [_]plugin.Plugin{
    .{ .id = "pets", .name = "Pets", .version = "1.0.0", .path = "/u/pets", .source = .user, .publisher = "Ada", .authors = &.{"Ada Lovelace"}, .description = "A pet in a panel.", .tags = &.{"fun"}, .formatters = &test_formatters, .composers = &test_composers, .settings = .{ .title = "Pet panel", .properties = &test_settings } },
    .{ .id = "rust", .name = "Rust", .version = "1.0.0", .path = "/s/rust", .source = .distribution, .description = "Rust support.", .file_types = &.{.{ .pattern = ".rs", .language = "rust" }} },
};
const test_vivid: plugin.Plugin = .{ .id = "vivid", .name = "Vivid", .version = "1.0.0", .path = "/u/vivid", .source = .user, .description = "Icons and a theme.", .icon_sets = &.{.{ .name = "vivid", .title = "Vivid", .set = "/u/vivid/icons.json", .files = .{} }}, .themes = &.{.{ .name = "night", .title = "Night", .light = "l.json", .dark = "d.json" }} };

/// Pets' own icon (#360): an SVG in its colors.
const test_svg =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
    \\<path fill="#e8833a" d="M4 2h16a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z"/>
    \\<path fill="#ffffff" d="M12 7a5 5 0 1 0 0 10a5 5 0 1 0 0-10z"/>
    \\</svg>
;

test "the details tab (#405): a plugin's icon set one press from use, pressed while in use; Use theme… asks the picker for its themes" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.installed[1] = test_vivid;
    h.details = "vivid";
    try h.frame();
    try testing.expect(!h.node(.toggle_button, "Use as file icons").?.state.pressed);
    try h.click(.toggle_button, "Use as file icons");
    try testing.expect(h.out.wrote);
    try testing.expectEqualStrings("vivid:vivid", h.config.icon_set);
    try h.frame();
    try testing.expect(h.node(.toggle_button, "Use as file icons").?.state.pressed);
    try h.click(.button, "Use theme…");
    try testing.expectEqualStrings("vivid", h.out.themes.?);
    // A bare name (#481 review): in use while it's the only set of it;
    // another plugin's set of the name makes it ambiguous, used by none.
    h.config.icon_set = "vivid";
    try h.frame();
    try testing.expect(h.node(.toggle_button, "Use as file icons").?.state.pressed);
    var twin = test_vivid;
    twin.id = "twin";
    const enabled = [_]*const plugin.Plugin{ &h.installed[1], &twin };
    h.config.enabled = &enabled;
    defer h.config.enabled = &.{};
    try h.frame();
    try testing.expect(!h.node(.toggle_button, "Use as file icons").?.state.pressed);
}

test "parseQuery (#348): @ words and the text left" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const q = try parseQuery(arena.allocator(), "rust  @installed @tag:lang @contributes:formatters @nope server");
    try testing.expect(q.installed and !q.enabled);
    try testing.expectEqualStrings("lang", q.tag.?);
    try testing.expectEqual(Kind.formatters, q.contributes.?);
    try testing.expectEqualStrings("rust @nope server", q.text);
    const all = try parseQuery(arena.allocator(), "@ENABLED @disabled @updates @builtin @contributes:nothing");
    try testing.expect(all.enabled and all.disabled and all.updates and all.builtin);
    try testing.expectEqual(null, all.contributes);
    try testing.expectEqualStrings("@contributes:nothing", all.text);
}

const Harness = struct {
    tmp: testing.TmpDir,
    dir: Io.Dir,
    user_buf: [std.fs.max_path_bytes]u8,
    user_path: []const u8,
    config: config.Config,
    font: zui.Font,
    faces: [1]zui.text.Face,
    ui: zui.Ui,
    w: zui.headless.Window,
    state: State = .{},
    index: suggest.Index,
    page: sw.PluginsPage = undefined,
    /// Pets with its icon in the test's folder (#360).
    installed: [test_installed.len]plugin.Plugin = test_installed,
    icon_path: []u8 = &.{},
    icon_dir: []u8 = &.{},
    index_text: []u8 = &.{},
    /// The details tab's plugin; null: the list.
    details: ?[]const u8 = null,
    out: Outcome = .{},
    readme_buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init(h: *Harness) !void {
        const io = testing.io;
        h.tmp = testing.tmpDir(.{});
        try h.tmp.dir.createDirPath(io, "user");
        h.dir = try h.tmp.dir.openDir(io, "user", .{ .iterate = true });
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = dir_buf[0..try h.tmp.dir.realPath(io, &dir_buf)];
        h.user_path = try std.fmt.bufPrint(&h.user_buf, "{s}/user", .{root});
        h.config = try h.load();
        h.font = try zui.Font.parse(zui.fonts.mono);
        h.ui = zui.Ui.init(testing.allocator);
        h.faces = .{.{ .font = &h.font, .id = try h.ui.glyphs.addFont(h.font) }};
        h.ui.faces = &h.faces;
        h.ui.reduced_motion = true;
        h.w = try .open(testing.allocator, 360, 700, 1);
        h.state = .{};
        h.details = null;
        h.out = .{};
        // #360: Pets' icon an SVG in its folder; Cats' a PNG the index
        // names, fetched already into the cache.
        try h.tmp.dir.writeFile(io, .{ .sub_path = "pets.svg", .data = test_svg });
        h.icon_path = try std.fmt.allocPrint(testing.allocator, "{s}/pets.svg", .{root});
        h.installed = test_installed;
        h.installed[0].icon = h.icon_path;
        h.installed[0].path = h.icon_path[0 .. h.icon_path.len - "/pets.svg".len];
        try h.tmp.dir.createDirPath(io, "icons");
        h.icon_dir = try std.fmt.allocPrint(testing.allocator, "{s}/icons", .{root});
        const px = try testing.allocator.alloc(u32, 32 * 32);
        defer testing.allocator.free(px);
        for (px, 0..) |*p, i| p.* = if ((i / 32 + i % 32) % 8 < 4) 0xffd08770 else 0xff5e81ac;
        const png = try zui.png.encode(testing.allocator, .{ .pixels = px, .width = 32, .height = 32, .stride = 32 });
        defer testing.allocator.free(png);
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(png, &sum, .{});
        const hex = std.fmt.bytesToHex(sum, .lower);
        try h.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&dir_buf, "icons/{s}", .{&hex}), .data = png });
        h.index_text = try std.mem.replaceOwned(u8, testing.allocator, test_index, "CATS_ICON_SHA256_CATS_ICON_SHA256_CATS_ICON_SHA256_CATS_ICON_SHA2", &hex);
        h.index = try suggest.parse(testing.allocator, h.index_text);
        h.page = .{ .installed = &h.installed, .index = &h.index, .root = "/u", .version = "0.4.0" };
        try h.frame();
    }

    fn deinit(h: *Harness) void {
        h.w.close();
        h.ui.deinit();
        h.state.deinit(testing.allocator);
        h.index.deinit();
        testing.allocator.free(h.index_text);
        testing.allocator.free(h.icon_path);
        testing.allocator.free(h.icon_dir);
        h.config.deinit();
        h.dir.close(testing.io);
        h.tmp.cleanup();
    }

    fn load(h: *Harness) !config.Config {
        return config.Config.loadWith(testing.allocator, testing.io, &.{.{ .dir = h.dir, .path = "user", .kind = .user }}, null);
    }

    fn build(h: *Harness, f: *zui.Ui.Frame) !void {
        const ctx: Context = .{ .gpa = testing.allocator, .io = testing.io, .config = &h.config, .user_path = h.user_path, .page = h.page, .icon_dir = h.icon_dir };
        const out = if (h.details) |id| try h.state.buildDetails(f, f.client, ctx, id) else try h.state.build(f, f.client, ctx);
        if (out.install) |x| h.out.install = x;
        if (out.remove) |x| h.out.remove = x;
        if (out.settings) |x| h.out.settings = x;
        if (out.details) |x| h.out.details = x;
        if (out.themes) |x| h.out.themes = x;
        // In the frame's arena: kept here.
        if (out.readme) |x| {
            @memcpy(h.readme_buf[0..x.len], x);
            h.out.readme = h.readme_buf[0..x.len];
        }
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

    /// Whether any node's label is `label`.
    fn has(h: *Harness, label: []const u8) bool {
        for (h.ui.semantics) |n| if (std.mem.eql(u8, n.label, label)) return true;
        return false;
    }

    /// `item` chosen from the menu button `menu`.
    fn pick(h: *Harness, menu: []const u8, item: []const u8) !void {
        const m = for (h.ui.semantics) |n| {
            if (std.mem.eql(u8, n.label, menu)) break n;
        } else return error.NoMenu;
        try h.click(m.role, menu);
        try h.frame(); // the popup, laid out
        const it = for (h.ui.semantics) |n| {
            if (std.mem.eql(u8, n.label, item)) break n;
        } else return error.NoItem;
        try h.click(it.role, item);
    }

    fn click(h: *Harness, role: zui.semantics.Role, label: []const u8) !void {
        const b = h.node(role, label).?.bounds;
        const p: zui.Event.Point = .{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 };
        h.w.inject(.{ .pointer_motion = p });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.x, .y = p.y } });
        h.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = p.x, .y = p.y } });
        try h.frame();
    }

    fn key(h: *Harness, k: zui.Key) !void {
        h.w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = .{}, .pressed = true } });
        try h.frame();
    }

    fn search(h: *Harness, text: []const u8) !void {
        try h.click(.search_input, "Search plugins");
        h.w.inject(.{ .key = .{ .sym = .a, .code = 0, .mods = .{ .ctrl = true }, .pressed = true } });
        h.w.inject(.{ .text = .init(text) });
        h.w.inject(.{ .key = .{ .sym = .enter, .code = 0, .mods = .{}, .pressed = true } });
        try h.frame();
        try h.frame();
    }
};

test "the list (#348): Installed and Browse, each folding; marks; a press previews the details, a second keeps them" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try testing.expect(h.node(.tree, "Plugins") != null);
    try testing.expect(h.node(.treeitem, "Installed (2)") != null);
    // Not installed ones only: Pets and Rust are.
    try testing.expect(h.node(.treeitem, "Browse (2)") != null);
    try testing.expect(h.node(.treeitem, "Cats") != null);
    try testing.expectEqualStrings("1.0.0, Update: A pet in a panel.", h.node(.treeitem, "Pets").?.description);
    try h.click(.treeitem, "Installed (2)");
    try testing.expect(h.node(.treeitem, "Pets") == null);
    try h.click(.treeitem, "Installed (2)");
    try testing.expect(h.node(.treeitem, "Pets") != null);
    try h.click(.treeitem, "Cats");
    try testing.expectEqualStrings("cats", h.out.details.?.id);
    try testing.expect(!h.out.details.?.pin);
    try h.click(.treeitem, "Cats");
    try testing.expect(h.out.details.?.pin);
    // A second press later: still a preview.
    h.w.advance(500);
    try h.click(.treeitem, "Zig Extra");
    h.w.advance(500);
    try h.click(.treeitem, "Zig Extra");
    try testing.expectEqualStrings("zig-extra", h.out.details.?.id);
    try testing.expect(!h.out.details.?.pin);
    // Enter keeps it.
    try h.key(.enter);
    try testing.expect(h.out.details.?.pin);
    // Left on a heading folds it, Right opens it.
    try h.click(.treeitem, "Installed (2)");
    try h.click(.treeitem, "Installed (2)");
    try testing.expect(h.node(.treeitem, "Pets") != null);
    try h.key(.left);
    try testing.expect(h.node(.treeitem, "Pets") == null);
    try h.key(.right);
    try testing.expect(h.node(.treeitem, "Pets") != null);
}

test "the list (#348): searched by text and @ words; the filter menu adds its word" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.search("felines");
    try testing.expect(h.node(.treeitem, "Cats") != null);
    try testing.expect(h.node(.treeitem, "Zig Extra") == null);
    try testing.expect(h.node(.treeitem, "Installed (0)") != null);
    try h.search("@installed");
    try testing.expect(h.node(.treeitem, "Pets") != null and h.node(.treeitem, "Rust") != null);
    try testing.expect(h.node(.treeitem, "Browse (0)") != null);
    try h.search("@builtin");
    try testing.expect(h.node(.treeitem, "Rust") != null and h.node(.treeitem, "Pets") == null);
    try h.search("@updates");
    // Rust is a distribution's, the index's version another (#400): offered too.
    try testing.expect(h.node(.treeitem, "Pets") != null and h.node(.treeitem, "Rust") != null);
    try h.search("@contributes:formatters");
    try testing.expect(h.node(.treeitem, "Pets") != null and h.node(.treeitem, "Rust") == null);
    try h.search("@contributes:language_servers");
    try testing.expect(h.node(.treeitem, "Zig Extra") != null and h.node(.treeitem, "Cats") == null);
    try h.search("@disabled");
    try testing.expect(h.node(.treeitem, "Installed (0)") != null);
    try h.search("@tag:fun");
    try testing.expect(h.node(.treeitem, "Pets") != null and h.node(.treeitem, "Rust") == null);
    try h.search("@tag:felines");
    try testing.expect(h.node(.treeitem, "Cats") != null and h.node(.treeitem, "Zig Extra") == null);
    // Turned off: under @disabled, not @enabled.
    try h.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"plugins\": {\"disabled\": [\"pets\"]}}" });
    const fresh = try h.load();
    h.config.deinit();
    h.config = fresh;
    try h.search("@enabled");
    try testing.expect(h.node(.treeitem, "Rust") != null and h.node(.treeitem, "Pets") == null);
    try h.search("@disabled");
    try testing.expect(h.node(.treeitem, "Pets") != null and h.node(.treeitem, "Rust") == null);
    // The menu: its word added after what's typed.
    try h.search("pet");
    try h.click(.button, "Filter plugins");
    try h.click(.menuitem, "@installed");
    try h.frame();
    try testing.expectEqualStrings("pet @installed ", h.state.query.items);
}

test "the Use switch (#513): a plugin off by default is off until turned on, written to plugins.enabled; turned on, out of plugins.disabled too" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.installed[0].off_by_default = true;
    h.details = "pets";
    try h.frame();
    try testing.expect(h.node(.label, "Installed by you · Off by default · swala >=0.1.0") != null);
    try testing.expect(!h.node(.@"switch", "Use Pets").?.state.checked);
    try h.click(.@"switch", "Use Pets");
    try testing.expectEqual(1, h.config.enabled_ids.len);
    try testing.expectEqualStrings("pets", h.config.enabled_ids[0]);
    try testing.expect(h.node(.@"switch", "Use Pets").?.state.checked);
    try h.click(.@"switch", "Use Pets");
    try testing.expectEqual(0, h.config.enabled_ids.len);
    try testing.expectEqual(0, h.config.disabled.len);
    // Named in disabled too (it wins): turned on, taken out of it.
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = "{ \"plugins\": { \"disabled\": [\"pets\"], \"enabled\": [\"pets\"] } }" });
    const fresh = try h.load();
    h.config.deinit();
    h.config = fresh;
    try h.frame();
    try testing.expect(!h.node(.@"switch", "Use Pets").?.state.checked);
    try h.click(.@"switch", "Use Pets");
    try testing.expectEqual(0, h.config.disabled.len);
    try testing.expectEqualStrings("pets", h.config.enabled_ids[0]);
    try testing.expect(h.node(.@"switch", "Use Pets").?.state.checked);
}

test "the details tab (#348): the manifest; Use, Update asked first from another source, Remove; a distribution's only turned off" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.details = "pets";
    try h.frame();
    try testing.expect(h.node(.group, "Pets 1.0.0") != null);
    // The header (#360 design): who makes it, what it does, facts.
    try testing.expect(h.node(.label, "Ada · Ada Lovelace") != null);
    try testing.expect(h.node(.label, "A pet in a panel.") != null);
    // No source said for the copy installed (#379 review): not "Reviewed".
    try testing.expect(h.node(.label, "Installed by you · swala >=0.1.0") != null);
    try testing.expect(h.node(.label, "fun") != null); // its tag
    // General: what it adds; its settings in their own tab.
    try testing.expect(h.node(.group, "Formatters") != null);
    try testing.expect(h.node(.group, "Composers") != null); // #522 review
    try testing.expect(h.node(.group, "Settings") == null);
    try h.click(.tab, "Settings");
    try testing.expect(h.node(.group, "Pet panel") != null);
    try testing.expect(h.node(.button, "pets.kind") != null or h.node(.label, "pets.kind") != null or h.has("pets.kind"));
    try h.click(.button, "Change these settings");
    try testing.expectEqualStrings("pets", h.out.settings.?);
    h.out.settings = null;
    try h.click(.tab, "General");
    try testing.expect(h.node(.group, "Formatters") != null);
    // Turned off: plugins.disabled.
    try h.click(.@"switch", "Use Pets");
    try testing.expect(h.out.wrote);
    try testing.expectEqualStrings("pets", h.config.disabled[0]);
    try h.click(.@"switch", "Use Pets");
    try testing.expectEqual(0, h.config.disabled.len);
    try h.pick("More for Pets", "Pet panel settings");
    try testing.expectEqualStrings("pets", h.out.settings.?);
    // No source said for the one installed: asked first.
    try h.click(.button, "Update Pets to 2.0.0");
    try testing.expectEqual(null, h.out.install);
    try h.click(.button, "Install Pets anyway");
    try testing.expectEqualStrings("pets", h.out.install.?);
    try testing.expect(h.node(.button, "Install Pets anyway") == null);
    try h.pick("More for Pets", "Remove Pets");
    try testing.expectEqualStrings("pets", h.out.remove.?);
    // While a download runs: nothing else starts.
    h.out.remove = null;
    h.page.installing = "cats";
    try h.frame();
    try testing.expect(h.node(.label, "Installing Cats…") != null);
    try h.pick("More for Pets", "Remove Pets");
    try testing.expectEqual(null, h.out.remove);
    h.page.installing = null;
    // A distribution's: turned off only.
    h.details = "rust";
    try h.frame();
    try testing.expect(!h.has("More for Rust")); // nothing to remove
    try testing.expect(h.node(.label, "Comes with your system: it can only be turned off · swala >=0.1.0") != null);
}

test "the details tab (#400): a distribution's plugin is offered the index's version, older or newer, installed as the user's copy" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.details = "rust";
    try h.frame();
    // The built-in 1.0.0, the index's 0.9.0: still offered, as the user's copy wins.
    try h.click(.button, "Install Rust 0.9.0 over the built-in");
    try testing.expectEqualStrings("rust", h.out.install.?);
    // @updates lists it.
    try testing.expect(matches(.{ .updates = true }, &h.config, h.page, .{ .installed = &h.installed[1] }));
}

test "the details tab (#348): one offered; Install asks first for one not reviewed; its README" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.details = "cats";
    try h.frame();
    try testing.expect(h.node(.group, "Cats 1.0.0") != null);
    try testing.expect(h.node(.label, "o.example (not reviewed) · swala >=0.1.0") != null);
    try h.click(.button, "Install Cats");
    try testing.expectEqual(null, h.out.install);
    try testing.expect(h.node(.label, "Cats isn't reviewed: it comes from o.example, not swala's plugins. A plugin runs with your permissions.") != null);
    try h.click(.button, "Install Cats anyway");
    try testing.expectEqualStrings("cats", h.out.install.?);
    // Reviewed: at once.
    h.out.install = null;
    h.details = "zig-extra";
    try h.frame();
    try h.click(.button, "Install Zig Extra");
    try testing.expectEqualStrings("zig-extra", h.out.install.?);
    // An installed plugin's README.md: offered, opened in the preview.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = dir_buf[0..try h.tmp.dir.realPath(testing.io, &dir_buf)];
    try h.tmp.dir.createDirPath(testing.io, "pets");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "pets/README.md", .data = "# Pets\n\nA cat walks in a panel.\n" });
    var with_readme = test_installed;
    with_readme[0].path = try std.fmt.allocPrint(testing.allocator, "{s}/pets", .{root});
    defer testing.allocator.free(with_readme[0].path);
    h.page.installed = &with_readme;
    h.page.io = testing.io;
    h.page.root = root;
    h.details = "pets";
    try h.frame();
    // #379 review: "Reviewed" only when the copy installed came from the
    // reviewed index; another source, not.
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "pets/.source", .data = "https://example.org/other.json" });
    try h.frame();
    try testing.expect(h.node(.label, "Installed by you · swala >=0.1.0") != null);
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "pets/.source", .data = plugin_index.default_source });
    try h.frame();
    try testing.expect(h.node(.label, "Reviewed · Installed by you · swala >=0.1.0") != null);
    // Shown in General (#360 design), and opened in the preview.
    try testing.expect(h.has("A cat walks in a panel."));
    try h.pick("More for Pets", "Open README");
    // Joined with the system's separator.
    try testing.expectEqualStrings("README.md", std.fs.path.basename(h.out.readme.?));
    try testing.expectEqualStrings("pets", std.fs.path.basename(std.fs.path.dirname(h.out.readme.?).?));
    // Gone from both: said.
    h.details = "nothing";
    try h.frame();
    try testing.expect(h.node(.group, "nothing") != null);
}

test "plugin icons (#360): a tab shows a plugin's own vector icon, else its fallback; an unknown id a puzzle" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const T = struct {
        var got: [3]zui.icons.Icon = undefined;
        fn build(hh: *Harness, f: *zui.Ui.Frame) !void {
            const ctx: Context = .{ .gpa = testing.allocator, .io = testing.io, .config = &hh.config, .user_path = hh.user_path, .page = hh.page, .icon_dir = hh.icon_dir };
            got = .{ hh.state.tabIcon(f, ctx, "pets"), hh.state.tabIcon(f, ctx, "cats"), hh.state.tabIcon(f, ctx, "nothing") };
        }
    };
    h.w.advance(50);
    try h.ui.run(testing.io, &h.w, &h, T.build);
    try testing.expectEqual(2, T.got[0].shapes.len); // Pets' SVG
    try testing.expectEqual(plugin_icon.fallback(&.{"grammars"}, &.{}), T.got[1]); // a PNG: not a tab's
    try testing.expectEqual(zui.icons.lucide.puzzle, T.got[2]);
}

test "goldens (#348): the list and a plugin's details" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/plugins_list.png");
    try h.w.resize(760, 700, 1);
    h.details = "pets";
    try h.frame();
    try h.frame();
    try zui.testing.golden.expectMatchesFile(h.w.bitmap(), "src/testdata/golden/plugins_details.png");
}

test "parseQuery (#353 review): @contributes:icon_sets, as docs/plugins.md names it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const f = try parseQuery(arena.allocator(), "@contributes:icon_sets");
    try std.testing.expectEqual(Kind.icon_sets, f.contributes.?);
    try std.testing.expectEqualStrings("", f.text);
}

/// The installed plugin or index entry `id` names.
fn itemOf(ctx: Context, id: []const u8) ?Item {
    for (ctx.page.installed) |*p| if (std.mem.eql(u8, p.id, id)) return .{ .installed = p };
    if (ctx.page.index) |ix| if (plugin_index.find(ix, id)) |e| return .{ .offered = e };
    return null;
}

test "the Use switch (#522 review): plugins.enabled full (64): turning another on is refused in words, nothing written" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.installed[0].off_by_default = true;
    var list: std.Io.Writer.Allocating = .init(testing.allocator);
    defer list.deinit();
    try list.writer.writeAll("{ \"plugins\": { \"enabled\": [");
    for (0..config.max_args) |i| try list.writer.print("{s}\"p{d}\"", .{ if (i > 0) "," else "", i });
    try list.writer.writeAll("] } }");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "user/config.json", .data = list.written() });
    const fresh = try h.load();
    h.config.deinit();
    h.config = fresh;
    try testing.expectEqual(config.max_args, h.config.enabled_ids.len);
    h.details = "pets";
    try h.frame();
    try h.click(.@"switch", "Use Pets");
    try testing.expect(!h.out.wrote);
    try testing.expect(h.state.failed.len > 0);
    const after = try h.tmp.dir.readFileAlloc(testing.io, "user/config.json", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(list.written(), after);
}
