// SPDX-License-Identifier: MIT

//! A plugin suggested (#217): an info bar over the editor when the file
//! shown has a plugin in the index that would color it or give it a
//! language server (`suggest.zig` picks it). "Install" downloads the
//! plugin's archive and installs it into the user's plugins folder
//! (#98, `plugin_install.zig`), checked against the index's checksum;
//! without a plugins folder, "Download" opens the archive through the
//! desktop. "Don't Suggest" keeps it from being suggested again (the
//! state folder's `plugin-suggestions`); closing it is "not now". One bar
//! at a time, each plugin at most once a run. #612: swala ships no
//! language plugins, so a file swala knows with no server is offered its
//! plugin, and the bar says when what swala downloaded for it is kept
//! (`<data>/swala/servers/<id>/`); a plugin `plugins.enabled` names but
//! isn't installed is offered once an index is here (`offerMissing`),
//! with `plugins.suggest` off too (asked for by name).
// ponytail: unpacked on the frame thread (at most `archive.max_unpacked`).
// ponytail: an add-on (Emmet) is never offered by file (the index leaves
// its languages out), only found in Plugins; offer it when its program is
// on PATH once the index lists commands.
// ponytail: a missing plugins.enabled plugin is offered only once an index
// is cached or fetched: with no network on a first run, a later run.

const std = @import("std");
const zui = @import("zui");
const suggest = @import("../suggest.zig");
const archive = @import("../plugin_archive.zig");
const plugin_install = @import("../plugin_install.zig");
const plugin_index = @import("../plugin_index.zig");
const log = std.log.scoped(.plugins);
const View = @import("../view.zig").View;

pub const Installed = struct { id: []const u8, enabled: bool };

pub const Plugins = struct {
    io: std.Io,
    /// The user's plugins folder (`plugin.userRoot`).
    root: []const u8,
    /// swala's version, which the plugin must fit.
    version: []const u8,
};

pub const Fetching = struct { id: u32, url: []const u8 };

pub const Refresh = struct {
    io: std.Io,
    /// The cached index (`suggest.indexPath`).
    path: []const u8,
    /// `plugins.sources`.
    sources: []const []const u8,
};

/// A plugin being downloaded: what the request was for, owned.
pub const Installing = struct {
    id: u32,
    plugin: []u8 = &.{},
    name: []u8 = &.{},
    version: []u8 = &.{},
    /// The index it's from.
    source: []u8 = &.{},
    sha256: [64]u8 = undefined,

    /// One for `e`, its strings copied.
    pub fn of(gpa: std.mem.Allocator, id: u32, e: *const suggest.Entry) error{OutOfMemory}!Installing {
        var i: Installing = .{ .id = id, .sha256 = e.sha256[0..64].* };
        errdefer i.deinit(gpa);
        i.plugin = try gpa.dupe(u8, e.id);
        i.name = try gpa.dupe(u8, e.name);
        i.version = try gpa.dupe(u8, e.version);
        i.source = try gpa.dupe(u8, e.source);
        return i;
    }

    fn deinit(i: Installing, gpa: std.mem.Allocator) void {
        gpa.free(i.plugin);
        gpa.free(i.name);
        gpa.free(i.version);
        gpa.free(i.source);
    }
};

pub const State = struct {
    index: ?suggest.Index = null,
    /// Ids said not to suggest; owned.
    declined: std.ArrayList([]u8) = .empty,
    /// Ids suggested this run; owned.
    shown: std.ArrayList([]u8) = .empty,
    /// The state folder, where `declined` is kept.
    store: ?struct { io: std.Io, dir: std.Io.Dir } = null,
    /// The plugins installed (`list_plugins`), borrowed from the set.
    installed: []const Installed = &.{},
    /// `plugins.suggest` in config.json.
    on: bool = true,
    /// Plugins offered for the file shown (#615): a file's plugin brings a
    /// grammar or a language server, neither of which runs off Linux yet,
    /// so there nothing is offered for a file. The tests turn it on.
    by_file: bool = @import("builtin").os.tag == .linux,
    /// The bar: its plugin, while shown.
    current: ?*const suggest.Entry = null,
    revealed: bool = false,
    /// Install pressed for a plugin from another source: the bar asks
    /// before it downloads (review of #256).
    confirming: bool = false,
    serial: u64 = 0,
    /// Where Install puts plugins (#98); null: no Install.
    plugins: ?Plugins = null,
    /// The archive Install is downloading.
    installing: ?Installing = null,
    /// A plugin was installed: the app scans the plugins again (#100).
    changed: bool = false,
    /// Where the index is kept and fetched from (#98); null: read only.
    refresh: ?Refresh = null,
    /// The indexes being fetched: their requests' ids, and sources (as
    /// `refresh` names them).
    fetching: std.ArrayList(Fetching) = .empty,
    /// The indexes fetched so far; their bytes owned.
    bodies: std.ArrayList(plugin_index.Body) = .empty,
    /// Whether the indexes were asked for this run.
    refreshed: bool = false,
    /// `reload_plugins` asked: fetched though the cache is fresh.
    force: bool = false,
    /// How many index requests were sent this run.
    asked: usize = 0,
    /// The fetched index, waiting for no bar to borrow `index`.
    next: ?suggest.Index = null,
    /// Ids `plugins.enabled` names that aren't installed (#612), offered
    /// once an index is here; borrowed.
    missing: []const []const u8 = &.{},
    /// `missing` looked at with an index.
    missing_done: bool = false,
    buf: [320]u8 = undefined,
    len: usize = 0,
    said: [200]u8 = undefined,
    said_len: usize = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.index) |*i| i.deinit();
        for (s.declined.items) |x| gpa.free(x);
        s.declined.deinit(gpa);
        for (s.shown.items) |x| gpa.free(x);
        s.shown.deinit(gpa);
        if (s.installing) |i| i.deinit(gpa);
        s.fetching.deinit(gpa);
        for (s.bodies.items) |x| gpa.free(x.bytes);
        s.bodies.deinit(gpa);
        if (s.next) |*i| i.deinit();
        s.* = .{};
    }

    pub fn text(s: *const State) []const u8 {
        return s.buf[0..s.len];
    }

    /// What the last install did, for the Plugins page (#100).
    pub fn status(s: *const State) []const u8 {
        return s.said[0..s.said_len];
    }
};

/// Suggests a plugin for `want` if the index has one and none is shown.
pub fn consider(v: *View, want: suggest.Want, skip: suggest.Skip, version: []const u8) error{OutOfMemory}!void {
    const s = &v.suggestion;
    if (!s.on or !s.by_file or s.revealed) return;
    const index = s.index orelse return;
    var full = skip;
    full.declined = @ptrCast(s.declined.items);
    full.shown = @ptrCast(s.shown.items);
    const e = suggest.pick(index.entries, want, full, version) orelse return;
    try s.shown.append(v.editor.gpa, try v.editor.gpa.dupe(u8, e.id));
    s.confirming = false;
    var w: std.Io.Writer = .fixed(&s.buf);
    const name = shortName(e);
    w.print("{s} files: the {s} plugin (", .{ name, name }) catch {};
    var n: usize = 0;
    for (e.kinds) |k| {
        const word = if (std.mem.eql(u8, k, "grammars")) "grammar" else if (std.mem.eql(u8, k, "language_servers")) "language server" else continue;
        w.print("{s}{s}", .{ if (n > 0) ", " else "", word }) catch {};
        n += 1;
    }
    if (n == 0) w.writeAll("colors") catch {};
    w.writeAll(") would help.") catch {};
    reviewed(e, &w);
    if (!installable(s, e)) w.writeAll(" Download it into ~/.local/share/swala/plugins/.") catch {};
    if (kept(s, e.id)) w.writeAll(" It used to come with swala; the server it downloaded is still there and is used once the plugin is installed.") catch {};
    show(v, e, &w);
}

/// The plugins swala shipped before #612.
const shipped = [_][]const u8{ "typescript", "emmet", "json", "zig", "claude" };

/// What swala downloaded for plugin `id`, one it shipped, is there
/// (#612): the servers folder beside the plugins folder.
fn kept(s: *const State, id: []const u8) bool {
    for (shipped) |x| {
        if (std.mem.eql(u8, x, id)) break;
    } else return false;
    const p = s.plugins orelse return false;
    const data = std.fs.path.dirname(p.root) orelse return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/servers/{s}", .{ data, id }) catch return false;
    const st = std.Io.Dir.cwd().statFile(p.io, path, .{}) catch return false;
    return st.kind == .directory;
}

/// The first of `s.missing` the index has (#612): "Install the Claude
/// plugin: …", once.
pub fn offerMissing(v: *View, version: []const u8) error{OutOfMemory}!void {
    const s = &v.suggestion;
    // Not `s.on`: plugins.enabled asked for these by name.
    if (s.revealed or s.missing_done) return;
    const index = s.index orelse return;
    const skip: suggest.Skip = .{ .declined = @ptrCast(s.declined.items), .shown = @ptrCast(s.shown.items) };
    // Each offered once (`shown`); done only when none is left to offer.
    const e = for (s.missing) |id| {
        if (suggest.pickId(index.entries, id, skip, version)) |e| break e;
    } else {
        s.missing_done = true;
        return;
    };
    try s.shown.append(v.editor.gpa, try v.editor.gpa.dupe(u8, e.id));
    s.confirming = false;
    var w: std.Io.Writer = .fixed(&s.buf);
    w.print("plugins.enabled turns on the {s} plugin, but it isn't installed.", .{shortName(e)}) catch {};
    reviewed(e, &w);
    if (!installable(s, e)) w.writeAll(" Download it into ~/.local/share/swala/plugins/.") catch {};
    show(v, e, &w);
}

/// An index's name, at most 64 bytes (whole characters) in the bar's text,
/// so the sentences after it fit.
fn shortName(e: *const suggest.Entry) []const u8 {
    if (e.name.len <= 64) return e.name;
    var n: usize = 64;
    while (n > 0 and e.name[n] & 0xC0 == 0x80) n -= 1;
    return e.name[0..n];
}

/// Not the plugins repo's (#104): said before Install is pressed, right
/// after the offer, so a long text never cuts it off.
fn reviewed(e: *const suggest.Entry, w: *std.Io.Writer) void {
    if (plugin_index.reviewed(e)) return;
    const host = plugin_index.hostOf(e.source);
    if (host.len > 0) w.print(" Not reviewed: from {s}.", .{host}) catch {} else w.writeAll(" Not reviewed.") catch {};
}

/// The bar shown for `e`, its text `w`'s.
fn show(v: *View, e: *const suggest.Entry, w: *std.Io.Writer) void {
    const s = &v.suggestion;
    s.len = w.end;
    s.current = e;
    s.revealed = true;
    s.serial +%= 1;
}

fn installable(s: *const State, e: *const suggest.Entry) bool {
    return s.plugins != null and s.installing == null and e.sha256.len == 64 and e.url.len > 0;
}

/// The bar across the top of `area`; its height.
pub fn build(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect) !f32 {
    const s = &v.suggestion;
    try startRefresh(v, f);
    take(v, f.fetched);
    if (s.current == null) if (s.next) |n| {
        if (s.index) |*i| i.deinit();
        s.index = n;
        s.next = null;
        s.missing_done = false; // a newer index may have them
    };
    if (s.current == null) try offerMissing(v, @import("build_options").version);
    const e = s.current orelse return 0;
    if (!s.revealed) return 0;
    var dont_buf: [96]u8 = undefined;
    const dont = std.fmt.bufPrint(&dont_buf, "Don't Suggest {s}", .{e.name}) catch "Don't Suggest";
    const install = installable(s, e);
    const actions = [_]zui.Action{
        if (install) .{ .name = "install", .label = if (s.confirming) "Install Anyway" else "Install" } else .{ .name = "download", .label = "Download", .enabled = e.url.len > 0 },
        .{ .name = "decline", .label = dont },
    };
    const r = try zui.widgets.infoBar(f, @src(), area, s.text(), &s.revealed, .{
        .severity = .question,
        .key = s.serial,
        .actions = &actions,
    });
    for (r.pressed) |k| switch (k) {
        0 => {
            if (install and !plugin_index.reviewed(e) and !s.confirming) {
                // Not the plugins repo's: asked once more, as the
                // Plugins page and the command line ask.
                s.confirming = true;
                var w: std.Io.Writer = .fixed(&s.buf);
                w.print("{s} {s} is not reviewed: from {s}. Install it anyway?", .{ e.name, e.version, plugin_index.hostOf(e.source) }) catch {};
                s.len = w.end;
                continue;
            }
            if (install) try startInstall(v, f, e) else _ = f.openUri(e.url) catch |err| v.say(.warning, "The download didn't open: {t}.", .{err});
            s.revealed = false;
        },
        else => {
            try decline(v, e.id);
            s.revealed = false;
        },
    };
    if (!s.revealed) s.current = null;
    return r.height;
}

/// `id` never suggested again, kept in the state folder.
pub fn decline(v: *View, id: []const u8) error{OutOfMemory}!void {
    const s = &v.suggestion;
    const gpa = v.editor.gpa;
    for (s.declined.items) |x| if (std.mem.eql(u8, x, id)) return;
    try s.declined.append(gpa, try gpa.dupe(u8, id));
    if (s.store) |st| suggest.saveDeclined(st.io, st.dir, @ptrCast(s.declined.items));
}

/// The index's entry for `id` when it can be installed now (#100: the
/// Plugins page's Install and Update).
pub fn installableById(s: *const State, id: []const u8) ?*const suggest.Entry {
    const index = &(s.index orelse return null);
    const e = plugin_index.find(index, id) orelse return null;
    return if (installable(s, e)) e else null;
}

/// Starts installing `id` from the index (#100); nothing when it can't.
pub fn installById(v: *View, f: *zui.Ui.Frame, id: []const u8) error{OutOfMemory}!void {
    if (installableById(&v.suggestion, id)) |e| try startInstall(v, f, e);
}

/// `v.say`, and kept for the Plugins page.
pub fn report(v: *View, level: anytype, comptime fmt: []const u8, args: anytype) void {
    const s = &v.suggestion;
    s.said_len = if (std.fmt.bufPrint(&s.said, fmt, args)) |t| t.len else |_| 0;
    v.say(level, fmt, args);
}

fn startInstall(v: *View, f: *zui.Ui.Frame, e: *const suggest.Entry) error{OutOfMemory}!void {
    const s = &v.suggestion;
    const gpa = v.editor.gpa;
    const id = f.fetch(.{
        .url = e.url,
        .headers = &.{.{ .name = "User-Agent", .value = "swala" }},
        .limits = .{ .body_bytes = archive.max_archive },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return report(v, .warning, "{s} couldn't be downloaded: {t}.", .{ e.name, err }),
    };
    errdefer f.cancel(id);
    s.installing = try .of(gpa, id, e);
}

/// `plugins.sources` changed while running (a reload): fetched from
/// `sources` (borrowed) when next asked, answers on their way for the old
/// list dropped, and the index the old list gave replaced by the cache of
/// the new one (none: empty) once no bar borrows it.
pub fn retarget(v: *View, sources: []const []const u8) error{OutOfMemory}!void {
    const s = &v.suggestion;
    const gpa = v.editor.gpa;
    if (s.refresh == null) return;
    const r = &s.refresh.?;
    r.sources = sources;
    s.refreshed = false;
    s.fetching.clearRetainingCapacity();
    for (s.bodies.items) |x| gpa.free(x.bytes);
    s.bodies.clearRetainingCapacity();
    var next: suggest.Index = if (try plugin_index.cachedFor(gpa, r.io, r.path, sources)) |bytes| blk: {
        defer gpa.free(bytes);
        break :blk try suggest.parse(gpa, bytes);
    } else .{ .arena = .init(gpa) };
    errdefer next.deinit();
    if (s.next) |*n| n.deinit();
    s.next = next;
    if (s.current == null) {
        if (s.index) |*i| i.deinit();
        s.index = s.next;
        s.next = null;
        s.missing_done = false;
    }
}

/// The indexes fetched again at the next frame, however fresh the cache
/// (`reload_plugins`); not while a fetch is on its way.
pub fn refetch(v: *View) void {
    const s = &v.suggestion;
    if (s.refresh == null or s.fetching.items.len > 0) return;
    s.refreshed = false;
    s.force = true;
}

/// The indexes asked for once a run, when the cache is a day old or
/// missing, or when `refetch` asks.
fn startRefresh(v: *View, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    const s = &v.suggestion;
    const r = s.refresh orelse return;
    if (s.refreshed) return;
    s.refreshed = true;
    const force = s.force;
    s.force = false;
    // Fresh, and for these sources.
    if (!force and plugin_index.fresh(r.io, r.path, std.Io.Clock.real.now(r.io))) if (try plugin_index.cachedFor(v.editor.gpa, r.io, r.path, r.sources)) |bytes| {
        v.editor.gpa.free(bytes);
        return;
    };
    try s.fetching.ensureTotalCapacity(v.editor.gpa, r.sources.len);
    for (r.sources) |url| {
        const id = f.fetch(.{
            .url = url,
            .headers = &.{.{ .name = "User-Agent", .value = "swala" }},
            .limits = .{ .body_bytes = suggest.max_index },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.info("plugins index {s}: {t}", .{ url, err });
                continue;
            },
        };
        s.fetching.appendAssumeCapacity(.{ .id = id, .url = url });
        s.asked += 1;
    }
}

/// The indexes asked for among `fetched`: once all came, merged, cached,
/// and used once no bar borrows the index.
fn takeIndexes(v: *View, fetched: []const zui.Ui.Fetched) void {
    const s = &v.suggestion;
    const gpa = v.editor.gpa;
    if (s.fetching.items.len == 0) return;
    for (fetched) |x| {
        const at = for (s.fetching.items, 0..) |q, k| {
            if (q.id == x.id) break k;
        } else continue;
        const url = s.fetching.orderedRemove(at).url;
        const r = x.result catch |err| {
            log.info("plugins index: {t}", .{err});
            continue;
        };
        if (!r.ok()) {
            log.info("plugins index: HTTP {d}", .{r.status});
            continue;
        }
        const body = gpa.dupe(u8, r.body) catch continue;
        s.bodies.append(gpa, .{ .url = url, .bytes = body }) catch gpa.free(body);
    }
    if (s.fetching.items.len > 0 or s.bodies.items.len == 0) return;
    defer {
        for (s.bodies.items) |x| gpa.free(x.bytes);
        s.bodies.clearRetainingCapacity();
    }
    // In plugins.sources' order, not the answers' (review of #256).
    if (s.refresh) |r| std.sort.insertion(plugin_index.Body, s.bodies.items, r.sources, struct {
        fn lt(sources: []const []const u8, x: plugin_index.Body, y: plugin_index.Body) bool {
            return plugin_index.position(sources, x.url) < plugin_index.position(sources, y.url);
        }
    }.lt);
    var merged = plugin_index.merge(gpa, s.bodies.items) catch return;
    for (merged.broken) |url| log.warn("{s}: not a plugins index; left out", .{url});
    // None an index (a web page, a captive portal): the last good one
    // stays, cached and in use.
    if (merged.broken.len == s.bodies.items.len) {
        merged.deinit();
        return;
    }
    for (merged.clashes) |c| log.warn("plugin {s} in {s} too: that one isn't used", .{ c.id, c.source });
    if (s.refresh) |r| plugin_index.write(gpa, r.io, r.path, &merged, r.sources) catch |err| log.info("{s}: {t}; the plugins index isn't kept", .{ r.path, err });
    if (s.next) |*n| n.deinit();
    s.next = merged;
}

/// What came for the bar among `fetched`: the indexes, and the archive
/// Install asked for (installed, and what happened said).
pub fn take(v: *View, fetched: []const zui.Ui.Fetched) void {
    takeIndexes(v, fetched);
    const s = &v.suggestion;
    if (s.current == null) if (s.next) |n| {
        if (s.index) |*i| i.deinit();
        s.index = n;
        s.next = null;
        s.missing_done = false; // a newer index may have them
    };
    const i = s.installing orelse return;
    const got = for (fetched) |x| {
        if (x.id == i.id) break x;
    } else return;
    s.installing = null;
    defer i.deinit(v.editor.gpa);
    const p = s.plugins orelse return;
    const r = got.result catch |err| return report(v, .warning, "{s} couldn't be downloaded: {t}.", .{ i.name, err });
    if (!r.ok()) return report(v, .warning, "{s} couldn't be downloaded: HTTP {d}.", .{ i.name, r.status });
    _ = plugin_install.install(v.editor.gpa, p.io, p.root, i.plugin, r.body, &i.sha256, i.version, p.version, i.source) catch |err| return switch (err) {
        error.Checksum => report(v, .warning, "{s}: the download isn't the one the index names; nothing installed.", .{i.name}),
        error.WrongVersion => report(v, .warning, "{s}: the download is another version than the index's {s}; nothing installed.", .{ i.name, i.version }),
        error.Busy => report(v, .warning, "{s} wasn't installed: another swala is changing plugins; try again.", .{i.name}),
        else => report(v, .warning, "{s} wasn't installed: {t}.", .{ i.name, err }),
    };
    s.changed = true;
    report(v, .info, "Installed {s} {s}.", .{ i.name, i.version });
}
