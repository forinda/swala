// SPDX-License-Identifier: MIT

//! `swala --plugin install|update|remove|list [<id>]` (#98): plugins
//! managed without the window. It prints what it did, and fails (exit 1)
//! saying why. Plugins go in the user's folder (`plugin.userRoot`); a
//! distribution's are only listed, never removed (turn them off with
//! `plugins.disabled`). The index is the cached one when fresh
//! (`plugin_index.fresh`), else fetched from `plugins.sources`; `update`
//! always fetches it.

const std = @import("std");
const Io = std.Io;
const zui = @import("zui");
const plugin = @import("plugin.zig");
const plugin_index = @import("plugin_index.zig");
const plugin_install = @import("plugin_install.zig");
const archive = @import("plugin_archive.zig");
const suggest = @import("suggest.zig");
const layers = @import("layers.zig");
const config = @import("config.zig");
const installs = @import("lsp/installs.zig");
const download = @import("lsp/download.zig");

/// Reads a URL's body whole, within `limit` bytes; an error when it can't
/// (a status other than 2xx too).
pub const Get = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, url: []const u8, limit: usize) anyerror![]u8,

    fn call(g: Get, gpa: std.mem.Allocator, url: []const u8, limit: usize) anyerror![]u8 {
        return g.get(g.ctx, gpa, url, limit);
    }
};

pub const Env = struct {
    /// Where a yes or no is read, for a plugin from another source than
    /// the plugins repo's (#104); null: refused.
    confirm: ?*Io.Reader = null,
    gpa: std.mem.Allocator,
    io: Io,
    places: layers.Places,
    /// `plugins.sources`.
    sources: []const []const u8,
    /// `plugins.disabled` and `plugins.enabled` (#513), for `list`.
    disabled: []const []const u8 = &.{},
    enabled: []const []const u8 = &.{},
    /// The cached index (`suggest.indexPath`); null: none kept.
    index_path: ?[]const u8,
    version: []const u8,
    now: Io.Timestamp,
    get: Get,
    out: *Io.Writer,
    /// `plugins.download_servers` (#599): a plugin's servers downloaded
    /// with it.
    download_servers: bool = true,
    /// `PATH`, where a server's program found already needs no download.
    path: []const u8 = "",
};

pub const usage = "usage: swala --plugin install|update|remove <id>, swala --plugin list";

/// Runs `cmd` (with `id` where it takes one); true when it did what was
/// asked.
pub fn run(e: Env, cmd: []const u8, id: ?[]const u8) error{ OutOfMemory, WriteFailed }!bool {
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = plugin.userRoot(&root_buf, e.places) orelse return fail(e, "no plugins folder: neither XDG_DATA_HOME nor HOME is set", .{});
    plugin_install.cleanup(e.io, root);
    var set = try plugin.scan(e.gpa, e.io, e.places, e.version);
    defer set.deinit();

    if (std.mem.eql(u8, cmd, "list")) {
        if (id != null) return fail(e, "{s}", .{usage});
        for (set.plugins) |p| {
            const off = config.Config.contains(e.disabled, p.id) or (p.off_by_default and !config.Config.contains(e.enabled, p.id));
            var src_buf: [suggest.max_url + 1]u8 = undefined;
            const from = if (p.source == .user) plugin_install.sourceOf(e.io, root, p.id, &src_buf) else null;
            try e.out.print("{s} {s} ({t}{s}", .{ p.id, p.version, p.source, if (off) ", off" else "" });
            if (from) |u| if (!std.mem.eql(u8, u, plugin_index.default_source)) try e.out.print(", not reviewed: from {s}", .{plugin_index.hostOf(u)});
            try e.out.writeAll(")\n");
        }
        return true;
    }
    const which = id orelse return fail(e, "{s}", .{usage});
    if (!plugin.validId(which)) return fail(e, "{s}: not a plugin id (a-z, 0-9 and -)", .{which});
    const have = set.get(which);
    const mine = if (have) |p| p.source == .user else false;

    if (std.mem.eql(u8, cmd, "remove")) {
        if (have == null) return fail(e, "{s}: not installed", .{which});
        if (!mine) return fail(e, "{s}: your system's plugin; turn it off instead (plugins.disabled in config.json)", .{which});
        plugin_install.remove(e.io, root, which) catch |err| return fail(e, "{s}: not removed: {t}", .{ which, err });
        try e.out.print("removed {s}\n", .{which});
        return true;
    }
    const updating = std.mem.eql(u8, cmd, "update");
    if (!updating and !std.mem.eql(u8, cmd, "install")) return fail(e, "{s}", .{usage});
    if (updating and !mine) return fail(e, "{s}: not installed{s}", .{ which, if (have != null) " (your system's plugin is updated with your system)" else "" });
    if (!updating and mine) return fail(e, "{s}: already installed; swala --plugin update {s}", .{ which, which });

    var cached = false;
    var index = try loadIndex(e, updating, &cached);
    defer index.deinit();
    // Not in the cache: published since it was written, maybe (#272).
    if (cached and plugin_index.find(&index, which) == null) {
        const fetched = try loadIndex(e, true, &cached);
        index.deinit();
        index = fetched;
    }
    const entry = plugin_index.find(&index, which) orelse return fail(e, "{s}: not in the plugins index", .{which});
    if (!(plugin.fits(entry.swala, e.version) orelse false)) return fail(e, "{s} {s} is for swala {s}, not {s}", .{ which, entry.version, entry.swala, e.version });
    if (entry.sha256.len == 0 or entry.url.len == 0) return fail(e, "{s}: the index gives no archive and checksum for it", .{which});
    if (updating and std.mem.eql(u8, entry.version, have.?.version)) {
        try e.out.print("{s} {s} is up to date\n", .{ which, entry.version });
        return true;
    }
    // Not the plugins repo's: asked each time (#104).
    if (!plugin_index.reviewed(entry)) {
        try e.out.print("{s} {s} is not reviewed: from {s}. Install it? [y/N] ", .{ which, entry.version, plugin_index.hostOf(entry.source) });
        try e.out.flush();
        if (!saysYes(e.confirm)) {
            try e.out.writeAll("\n");
            return fail(e, "{s}: not installed", .{which});
        }
    }
    const gz = e.get.call(e.gpa, entry.url, archive.max_archive) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(e, "{s}: its archive couldn't be downloaded: {t}", .{ which, err }),
    };
    defer e.gpa.free(gz);
    const done = plugin_install.install(e.gpa, e.io, root, which, gz, entry.sha256, entry.version, e.version, entry.source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Checksum => return fail(e, "{s}: the archive isn't the one the index names (its checksum); nothing installed", .{which}),
        error.WrongVersion => return fail(e, "{s}: the archive is another version than the index's {s}; nothing installed", .{ which, entry.version }),
        error.Busy => return fail(e, "{s}: another swala is changing plugins; try again", .{which}),
        else => return fail(e, "{s}: not installed: {t}", .{ which, err }),
    };
    switch (done) {
        .installed => try e.out.print("installed {s} {s}\n", .{ which, entry.version }),
        // A copy swala couldn't read has no version to say.
        .updated => if (have) |h| try e.out.print("updated {s} {s} to {s}\n", .{ which, h.version, entry.version }) else try e.out.print("updated {s} to {s}\n", .{ which, entry.version }),
    }
    if (e.download_servers) try fetchServers(e, which);
    return true;
}

/// #599: the servers `id`'s plugin pins that aren't there downloaded into
/// their homes (`installs`), a line each; one that fails is said, the
/// plugin kept. A catalog's server (its build depends on what its
/// `ask` answers in the folder: run here it'd ask in the shell's working
/// folder) and Node are left to the window.
/// ponytail: each download held in memory whole (at most its pinned
/// size); one at a time.
fn fetchServers(e: Env, id: []const u8) error{ OutOfMemory, WriteFailed }!void {
    var set = try plugin.scan(e.gpa, e.io, e.places, e.version);
    defer set.deinit();
    const p = set.get(id) orelse return;
    // Turned off: its servers never start, so none is fetched.
    if (config.Config.contains(e.disabled, id) or (p.off_by_default and !config.Config.contains(e.enabled, id))) return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const OnPath = struct {
        e: Env,
        pub fn call(o: @This(), name: []const u8) bool {
            var it = std.mem.tokenizeScalar(u8, o.e.path, ':');
            while (it.next()) |dir| {
                if (!std.fs.path.isAbsolute(dir)) continue;
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
                const st = Io.Dir.cwd().statFile(o.e.io, full, .{}) catch continue;
                if (st.kind != .file) continue;
                // One that runs, as `env_probe.which` finds (#606 review).
                if (comptime Io.File.Permissions.has_executable_bit)
                    Io.Dir.cwd().access(o.e.io, full, .{ .execute = true }) catch continue;
                return true;
            }
            return false;
        }
    };
    const on: OnPath = .{ .e = e };
    const wants = try installs.wantsOf(arena.allocator(), e.io, id, p.language_servers, on);
    for (wants) |w| {
        fetchOne(e, w) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try e.out.print("{s} couldn't be downloaded: {s}\n", .{ w.name, whyOf(err) });
                continue;
            },
        };
        try e.out.print("downloaded {s}{s}{s} for {s}\n", .{ w.name, if (w.dl.version.len > 0) " " else "", w.dl.version, id });
    }
}

fn whyOf(err: anyerror) []const u8 {
    return switch (err) {
        error.Checksum => "it isn't the file its plugin pins",
        error.TooLarge => "it's bigger than its plugin says",
        error.NotInArchive => "its program isn't in the download",
        else => @errorName(err),
    };
}

fn fetchOne(e: Env, w: installs.Want) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const partial = try installs.partialOf(&pb, w);
    Io.Dir.cwd().deleteTree(e.io, partial) catch {};
    try Io.Dir.cwd().createDirPath(e.io, partial);
    errdefer Io.Dir.cwd().deleteTree(e.io, partial) catch {};
    var bin = try Io.Dir.cwd().openDir(e.io, partial, .{});
    defer bin.close(e.io);
    for (w.dl.with) |pkg| {
        const bytes = try e.get.call(e.gpa, pkg.url, pkg.size);
        defer e.gpa.free(bytes);
        var nb: [2 * std.fs.max_name_bytes + 32]u8 = undefined;
        try bin.writeFile(e.io, .{ .sub_path = try std.fmt.bufPrint(&nb, ".{s}.with-{s}.download", .{ w.name, pkg.name }), .data = bytes });
        try download.installPackage(e.gpa, e.io, bin, w.name, pkg);
    }
    const bytes = try e.get.call(e.gpa, w.dl.url, w.dl.size);
    defer e.gpa.free(bytes);
    try download.installFrom(e.gpa, e.io, bin, w.name, w.dl, bytes);
    var out: [std.fs.max_path_bytes]u8 = undefined;
    _ = try installs.finish(e.io, w, partial, null, &out);
}

/// A line saying yes (`y`, `yes`, case aside) from `r`.
fn saysYes(r: ?*Io.Reader) bool {
    const in = r orelse return false;
    const line = in.takeDelimiterInclusive('\n') catch in.buffered();
    const word = std.mem.trim(u8, line, " \t\r\n");
    return std.ascii.eqlIgnoreCase(word, "y") or std.ascii.eqlIgnoreCase(word, "yes");
}

fn fail(e: Env, comptime fmt: []const u8, args: anytype) error{WriteFailed}!bool {
    try e.out.print(fmt ++ "\n", args);
    return false;
}

/// The index: the cache when fresh and not `force`d, else fetched from
/// every source and cached; a source that fails is said and skipped, and
/// when all fail the cache is used as it is. `cached`: the fresh cache
/// was read, nothing fetched.
fn loadIndex(e: Env, force: bool, cached: *bool) error{ OutOfMemory, WriteFailed }!suggest.Index {
    cached.* = false;
    if (!force) if (e.index_path) |p| if (plugin_index.fresh(e.io, p, e.now)) {
        if (try plugin_index.cachedFor(e.gpa, e.io, p, e.sources)) |bytes| {
            defer e.gpa.free(bytes);
            cached.* = true;
            return suggest.parse(e.gpa, bytes);
        }
    };
    var bodies: std.ArrayList(plugin_index.Body) = .empty;
    defer {
        for (bodies.items) |b| e.gpa.free(b.bytes);
        bodies.deinit(e.gpa);
    }
    for (e.sources) |url| {
        const body = e.get.call(e.gpa, url, suggest.max_index) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try e.out.print("{s}: {t}; left out\n", .{ url, err });
            continue;
        };
        bodies.append(e.gpa, .{ .url = url, .bytes = body }) catch |err| {
            e.gpa.free(body);
            return err;
        };
    }
    var merged = try plugin_index.merge(e.gpa, bodies.items);
    for (merged.broken) |url| try e.out.print("{s}: not a plugins index; left out\n", .{url});
    // None answered with an index: the last good one, as it is.
    if (merged.broken.len == bodies.items.len) {
        merged.deinit();
        const p = e.index_path orelse return .{ .arena = .init(e.gpa) };
        const bytes = try plugin_index.cachedFor(e.gpa, e.io, p, e.sources) orelse return .{ .arena = .init(e.gpa) };
        defer e.gpa.free(bytes);
        return suggest.parse(e.gpa, bytes);
    }
    for (merged.clashes) |c| try e.out.print("{s} in {s} too: that one isn't used\n", .{ c.id, c.source });
    if (e.index_path) |p| plugin_index.write(e.gpa, e.io, p, &merged, e.sources) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try e.out.print("{s}: {t}; the index isn't kept\n", .{ p, err });
    };
    return merged;
}

/// `Get` over zui's `Net`, for the command line: each request waited for.
pub const NetGet = struct {
    net: zui.net,
    io: Io,
    user_agent: []const u8,

    pub fn init(gpa: std.mem.Allocator, io: Io, user_agent: []const u8) NetGet {
        var n: NetGet = .{ .net = .init(gpa), .io = io, .user_agent = user_agent };
        n.net.io = io;
        return n;
    }

    pub fn deinit(n: *NetGet) void {
        n.net.deinit();
    }

    pub fn getter(n: *NetGet) Get {
        return .{ .ctx = n, .get = get };
    }

    fn nowMs(io: Io) i64 {
        return @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
    }

    fn get(ctx: *anyopaque, gpa: std.mem.Allocator, url: []const u8, limit: usize) anyerror![]u8 {
        const n: *NetGet = @ptrCast(@alignCast(ctx));
        const id = try n.net.fetch(.{
            .url = url,
            .headers = &.{.{ .name = "User-Agent", .value = n.user_agent }},
            .limits = .{ .body_bytes = limit },
        }, nowMs(n.io));
        while (true) {
            _ = n.net.poll(nowMs(n.io));
            if (n.net.answered()) {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                for (try n.net.take(arena.allocator())) |f| if (f.id == id) {
                    const r = try f.result;
                    if (!r.ok()) return error.HttpStatus;
                    return gpa.dupe(u8, r.body);
                };
            }
            try n.io.sleep(.fromMilliseconds(20), .awake);
        }
    }
};

// Tests.

const testing = std.testing;

/// Serves fixed bodies by URL; counts requests.
const Fake = struct {
    bodies: []const struct { []const u8, []const u8 },
    asked: usize = 0,

    fn getter(f: *Fake) Get {
        return .{ .ctx = f, .get = get };
    }

    fn get(ctx: *anyopaque, gpa: std.mem.Allocator, url: []const u8, limit: usize) anyerror![]u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.asked += 1;
        for (f.bodies) |b| if (std.mem.eql(u8, b[0], url)) {
            if (b[1].len > limit) return error.TooLarge;
            return gpa.dupe(u8, b[1]);
        };
        return error.HttpStatus;
    }
};

fn manifest(comptime version: []const u8) []const u8 {
    return "{ \"schema\": 1, \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"" ++ version ++ "\", \"swala\": \">=0.1.0\" }";
}

fn indexOf(gpa: std.mem.Allocator, version: []const u8, gz: []const u8) ![]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &d, .{});
    return std.fmt.allocPrint(gpa, "{{ \"schema\": 1, \"plugins\": [ {{ \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"{s}\", \"swala\": \">=0.1.0\", \"url\": \"https://p/pets.tar.gz\", \"sha256\": \"{s}\" }} ] }}", .{ version, &std.fmt.bytesToHex(d, .lower) });
}

const Rig = struct {
    tmp: testing.TmpDir,
    home: [std.fs.max_path_bytes]u8 = undefined,
    home_len: usize = 0,
    index_path: [std.fs.max_path_bytes]u8 = undefined,
    index_len: usize = 0,
    out: Io.Writer.Allocating,
    enabled: []const []const u8 = &.{},
    download_servers: bool = true,
    disabled: []const []const u8 = &.{},
    path: []const u8 = "",

    fn init(r: *Rig) !void {
        r.* = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .out = .init(testing.allocator) };
        r.home_len = try r.tmp.dir.realPath(testing.io, &r.home);
        r.index_len = (try std.fmt.bufPrint(&r.index_path, "{s}/.cache/swala/plugins/index.json", .{r.home[0..r.home_len]})).len;
    }

    fn deinit(r: *Rig) void {
        r.out.deinit();
        r.tmp.cleanup();
    }

    fn run(r: *Rig, fake: *Fake, cmd: []const u8, id: ?[]const u8) !bool {
        return r.runWith(fake, &.{plugin_index.default_source}, null, cmd, id);
    }

    fn runWith(r: *Rig, fake: *Fake, sources: []const []const u8, confirm: ?*Io.Reader, cmd: []const u8, id: ?[]const u8) !bool {
        r.out.clearRetainingCapacity();
        return plugin_cli.run(.{
            .gpa = testing.allocator,
            .io = testing.io,
            // No XDG_DATA_DIRS of the machine's: an empty folder list.
            .places = .{ .home = r.home[0..r.home_len], .xdg_data_dirs = r.home[0..r.home_len] },
            .sources = sources,
            .enabled = r.enabled,
            .download_servers = r.download_servers,
            .disabled = r.disabled,
            .path = r.path,
            .confirm = confirm,
            .index_path = r.index_path[0..r.index_len],
            .version = "0.4.0",
            .now = Io.Clock.real.now(testing.io),
            .get = fake.getter(),
            .out = &r.out.writer,
        }, cmd, id);
    }

    fn said(r: *Rig) []const u8 {
        return r.out.written();
    }
};

const plugin_cli = @This();

test "plugin cli (#513): list says a plugin off by default is off until plugins.enabled names it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.createDirPath(testing.io, ".local/share/swala/plugins/agent");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = ".local/share/swala/plugins/agent/plugin.json", .data = "{ \"schema\": 1, \"id\": \"agent\", \"name\": \"Agent\", \"version\": \"1.0.0\", \"swala\": \">=0.0.1\", \"off_by_default\": true }" });
    var fake: Fake = .{ .bodies = &.{} };
    try testing.expect(try r.run(&fake, "list", null));
    try testing.expectEqualStrings("agent 1.0.0 (user, off)\n", r.said());
    r.enabled = &.{"agent"};
    try testing.expect(try r.run(&fake, "list", null));
    try testing.expectEqualStrings("agent 1.0.0 (user)\n", r.said());
}

test "plugin cli (#98): install, list, update, remove" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const v1 = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0") }});
    defer testing.allocator.free(v1);
    const index1 = try indexOf(testing.allocator, "1.0.0", v1);
    defer testing.allocator.free(index1);
    var fake: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index1 }, .{ "https://p/pets.tar.gz", v1 } } };

    try testing.expect(try r.run(&fake, "install", "pets"));
    try testing.expectEqualStrings("installed pets 1.0.0\n", r.said());
    try testing.expect(!try r.run(&fake, "install", "pets"));
    try testing.expectEqualStrings("pets: already installed; swala --plugin update pets\n", r.said());
    try testing.expect(try r.run(&fake, "list", null));
    try testing.expectEqualStrings("pets 1.0.0 (user)\n", r.said());
    // The index cached for a day: a second install reads no index.
    try testing.expect(try r.run(&fake, "remove", "pets"));
    const asked = fake.asked;
    try testing.expect(try r.run(&fake, "install", "pets"));
    try testing.expectEqual(asked + 1, fake.asked);

    // Update: the index fetched again; the same version is up to date.
    try testing.expect(try r.run(&fake, "update", "pets"));
    try testing.expectEqualStrings("pets 1.0.0 is up to date\n", r.said());
    const v2 = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("2.0.0") }});
    defer testing.allocator.free(v2);
    const index2 = try indexOf(testing.allocator, "2.0.0", v2);
    defer testing.allocator.free(index2);
    var fake2: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index2 }, .{ "https://p/pets.tar.gz", v2 } } };
    try testing.expect(try r.run(&fake2, "update", "pets"));
    try testing.expectEqualStrings("updated pets 1.0.0 to 2.0.0\n", r.said());

    try testing.expect(try r.run(&fake2, "remove", "pets"));
    try testing.expectEqualStrings("removed pets\n", r.said());
    try testing.expect(!try r.run(&fake2, "remove", "pets"));
    try testing.expect(!try r.run(&fake2, "update", "pets"));
}

test "plugin cli (#272): an id not in the fresh cached index fetches it once more before refusing" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // The index before pets was published: cached by a first try.
    var before: Fake = .{ .bodies = &.{.{ plugin_index.default_source, "{ \"schema\": 1, \"plugins\": [] }" }} };
    try testing.expect(!try r.run(&before, "install", "pets"));
    try testing.expectEqualStrings("pets: not in the plugins index\n", r.said());
    try testing.expectEqual(1, before.asked); // fetched, not again
    // Published since, the cache still fresh: fetched again, installed.
    const v1 = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0") }});
    defer testing.allocator.free(v1);
    const index1 = try indexOf(testing.allocator, "1.0.0", v1);
    defer testing.allocator.free(index1);
    var after: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index1 }, .{ "https://p/pets.tar.gz", v1 } } };
    try testing.expect(try r.run(&after, "install", "pets"));
    try testing.expectEqualStrings("installed pets 1.0.0\n", r.said());
    try testing.expectEqual(2, after.asked); // the index, the archive
    // In neither: one fetch, then refused.
    try testing.expect(!try r.run(&after, "install", "cats"));
    try testing.expectEqualStrings("cats: not in the plugins index\n", r.said());
    try testing.expectEqual(3, after.asked);
}

test "plugin cli (#98): a checksum mismatch installs nothing; not in the index, a bad id, no command" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const v1 = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0") }});
    defer testing.allocator.free(v1);
    const index1 = try indexOf(testing.allocator, "1.0.0", v1);
    defer testing.allocator.free(index1);
    const other = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("6.6.6") }});
    defer testing.allocator.free(other);
    var fake: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index1 }, .{ "https://p/pets.tar.gz", other } } };
    try testing.expect(!try r.run(&fake, "install", "pets"));
    try testing.expectEqualStrings("pets: the archive isn't the one the index names (its checksum); nothing installed\n", r.said());
    try testing.expect(try r.run(&fake, "list", null));
    try testing.expectEqualStrings("", r.said());
    try testing.expect(!try r.run(&fake, "install", "rust"));
    try testing.expectEqualStrings("rust: not in the plugins index\n", r.said());
    try testing.expect(!try r.run(&fake, "install", "../x"));
    try testing.expectEqualStrings("../x: not a plugin id (a-z, 0-9 and -)\n", r.said());
    try testing.expect(!try r.run(&fake, "install", null));
    try testing.expect(!try r.run(&fake, "frobnicate", "pets"));
}

test "plugin cli (#98): a distribution's plugin is never removed; another swala's isn't installed" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // The rig's data dirs are its home: swala/plugins there is the system's.
    try r.tmp.dir.createDirPath(testing.io, "swala/plugins/pets");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "swala/plugins/pets/plugin.json", .data = manifest("1.0.0") });
    var none: Fake = .{ .bodies = &.{} };
    try testing.expect(!try r.run(&none, "remove", "pets"));
    try testing.expectEqualStrings("pets: your system's plugin; turn it off instead (plugins.disabled in config.json)\n", r.said());
    _ = try r.tmp.dir.statFile(testing.io, "swala/plugins/pets/plugin.json", .{});

    const gz = try archive.testArchive(testing.allocator, &.{.{ .name = "cats/plugin.json", .data = "{}" }});
    defer testing.allocator.free(gz);
    const later = "{ \"schema\": 1, \"plugins\": [ { \"id\": \"cats\", \"name\": \"Cats\", \"version\": \"1.0.0\", \"swala\": \">=9.0.0\", \"url\": \"https://p/cats.tar.gz\", \"sha256\": \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\" } ] }";
    var fake: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, later }, .{ "https://p/cats.tar.gz", gz } } };
    try testing.expect(!try r.run(&fake, "install", "cats"));
    try testing.expectEqualStrings("cats 1.0.0 is for swala >=9.0.0, not 0.4.0\n", r.said());
}

test "plugin cli (#98): with the index unreachable, the cache is used" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const v1 = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0") }});
    defer testing.allocator.free(v1);
    const index1 = try indexOf(testing.allocator, "1.0.0", v1);
    defer testing.allocator.free(index1);
    var fake: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index1 }, .{ "https://p/pets.tar.gz", v1 } } };
    try testing.expect(try r.run(&fake, "install", "pets"));
    var offline: Fake = .{ .bodies = &.{.{ "https://p/pets.tar.gz", v1 }} };
    try testing.expect(try r.run(&offline, "update", "pets"));
    try testing.expectEqualStrings(plugin_index.default_source ++ ": HttpStatus; left out\npets 1.0.0 is up to date\n", r.said());
}

test "plugin cli (#104): another source's plugins asked for each time and marked; clashes and broken sources said" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const cats_manifest = "{ \"schema\": 1, \"id\": \"cats\", \"name\": \"Cats\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" }";
    const cats = try archive.testArchive(testing.allocator, &.{.{ .name = "cats/plugin.json", .data = cats_manifest }});
    defer testing.allocator.free(cats);
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cats, &d, .{});
    const other = try std.fmt.allocPrint(testing.allocator, "{{ \"schema\": 1, \"plugins\": [ {{ \"id\": \"cats\", \"name\": \"Cats\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\", \"url\": \"https://o/cats.tar.gz\", \"sha256\": \"{s}\" }}, {{ \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"9.0.0\", \"swala\": \">=0.1.0\" }} ] }}", .{&std.fmt.bytesToHex(d, .lower)});
    defer testing.allocator.free(other);
    const ours = "{ \"schema\": 1, \"plugins\": [ { \"id\": \"pets\", \"name\": \"Pets\", \"version\": \"1.0.0\", \"swala\": \">=0.1.0\" } ] }";
    var fake: Fake = .{ .bodies = &.{ .{ "https://o.example/i.json", other }, .{ plugin_index.default_source, ours }, .{ "https://b.example/i.json", "<html>" }, .{ "https://o/cats.tar.gz", cats } } };
    const sources = [_][]const u8{ "https://o.example/i.json", "https://b.example/i.json", plugin_index.default_source };

    // No one to ask: refused.
    try testing.expect(!try r.runWith(&fake, &sources, null, "install", "cats"));
    try testing.expectEqualStrings(
        \\https://b.example/i.json: not a plugins index; left out
        \\pets in https://o.example/i.json too: that one isn't used
        \\cats 1.0.0 is not reviewed: from o.example. Install it? [y/N] 
        \\cats: not installed
        \\
    , r.said());
    var no: Io.Reader = .fixed("n\n");
    try testing.expect(!try r.runWith(&fake, &sources, &no, "install", "cats"));
    try testing.expect(std.mem.endsWith(u8, r.said(), "cats: not installed\n"));
    var yes: Io.Reader = .fixed("Y\n");
    try testing.expect(try r.runWith(&fake, &sources, &yes, "install", "cats"));
    try testing.expect(std.mem.endsWith(u8, r.said(), "installed cats 1.0.0\n"));
    try testing.expect(try r.runWith(&fake, &sources, null, "list", null));
    try testing.expectEqualStrings("cats 1.0.0 (user, not reviewed: from o.example)\n", r.said());
}

test "plugin cli (review of #256): an unreadable copy replaced; every index a web page keeps the cached one" {
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const v1 = try archive.testArchive(testing.allocator, &.{.{ .name = "pets/plugin.json", .data = manifest("1.0.0") }});
    defer testing.allocator.free(v1);
    const index1 = try indexOf(testing.allocator, "1.0.0", v1);
    defer testing.allocator.free(index1);
    var fake: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index1 }, .{ "https://p/pets.tar.gz", v1 } } };
    // A copy there that swala can't read: not listed, so installed over.
    try r.tmp.dir.createDirPath(testing.io, ".local/share/swala/plugins/pets");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = ".local/share/swala/plugins/pets/plugin.json", .data = "{" });
    try testing.expect(try r.run(&fake, "install", "pets"));
    try testing.expectEqualStrings("updated pets to 1.0.0\n", r.said());
    // Cached; then the source answers with a web page: the cache stays.
    var page: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, "<html>" }, .{ "https://p/pets.tar.gz", v1 } } };
    try testing.expect(try r.run(&page, "update", "pets"));
    try testing.expectEqualStrings(plugin_index.default_source ++ ": not a plugins index; left out\npets 1.0.0 is up to date\n", r.said());
}

fn serverManifest(gpa: std.mem.Allocator, sum: [32]u8) ![]u8 {
    return serverManifestOf(gpa, sum, "1.0.0", "1.0");
}

fn serverManifestOf(gpa: std.mem.Allocator, sum: [32]u8, version: []const u8, server_version: []const u8) ![]u8 {
    var key_buf: [32]u8 = undefined;
    const sys = @import("lsp/download.zig").key(&key_buf).?;
    return std.fmt.allocPrint(gpa,
        \\{{ "schema": 1, "id": "rust", "name": "Rust", "version": "{s}", "swala": ">=0.1.0",
        \\  "contributes": {{ "language_servers": [ {{ "name": "ra", "language": "rust", "command": ["ra-test-599"],
        \\    "download": {{ "{s}": {{ "url": "https://p/ra.gz", "sha256": "{s}", "size": 100, "format": "gz", "program": "ra", "version": "{s}" }} }} }} ] }} }}
    , .{ version, sys, &std.fmt.bytesToHex(sum, .lower), server_version });
}

fn rustIndexOf(gpa: std.mem.Allocator, gz: []const u8) ![]u8 {
    return rustIndexOfVersion(gpa, gz, "1.0.0");
}

fn rustIndexOfVersion(gpa: std.mem.Allocator, gz: []const u8, version: []const u8) ![]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &d, .{});
    return std.fmt.allocPrint(gpa, "{{ \"schema\": 1, \"plugins\": [ {{ \"id\": \"rust\", \"name\": \"Rust\", \"version\": \"{s}\", \"swala\": \">=0.1.0\", \"url\": \"https://p/rust.tar.gz\", \"sha256\": \"{s}\" }} ] }}", .{ version, &std.fmt.bytesToHex(d, .lower) });
}

test "plugin cli (#599): install downloads the plugin's server into its home; a payload not the pinned one said, the plugin still installed; download_servers false fetches none" {
    if (@import("lsp/download.zig").system == null) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const payload = try archive.testGzip(testing.allocator, "#!/bin/sh\n");
    defer testing.allocator.free(payload);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &sum, .{});
    const m = try serverManifest(testing.allocator, sum);
    defer testing.allocator.free(m);
    const gz = try archive.testArchive(testing.allocator, &.{.{ .name = "rust/plugin.json", .data = m }});
    defer testing.allocator.free(gz);
    const index = try rustIndexOf(testing.allocator, gz);
    defer testing.allocator.free(index);
    var fake: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index }, .{ "https://p/rust.tar.gz", gz }, .{ "https://p/ra.gz", payload } } };
    // A file of its name on PATH that can't run: downloaded all the same
    // (#606 review).
    try r.tmp.dir.createDirPath(testing.io, "pathbin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "pathbin/ra-test-599", .data = "", .flags = .{ .permissions = .fromMode(0o644) } });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    r.path = try std.fmt.bufPrint(&path_buf, "{s}/pathbin", .{r.home[0..r.home_len]});
    try testing.expect(try r.run(&fake, "install", "rust"));
    r.path = "";
    try testing.expectEqualStrings("installed rust 1.0.0\ndownloaded ra-test-599 1.0 for rust\n", r.said());
    var vb: [@import("lsp/installs.zig").max_name]u8 = undefined;
    const version = @import("lsp/installs.zig").versionName(&vb, .{ .url = "", .sha256 = sum, .size = 1, .format = .gz, .version = "1.0" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const prog = try std.fmt.bufPrint(&pb, ".local/share/swala/servers/rust/ra-test-599/{s}/ra-test-599", .{version});
    const st = try r.tmp.dir.statFile(testing.io, prog, .{});
    try testing.expect(st.permissions.toMode() & 0o100 != 0);
    const cur = try r.tmp.dir.readFileAlloc(testing.io, ".local/share/swala/servers/rust/ra-test-599/current", testing.allocator, .limited(128));
    defer testing.allocator.free(cur);
    try testing.expectEqualStrings(version, std.mem.trim(u8, cur, "\n"));

    // Other bytes at the pinned URL: said, the plugin kept, exit 0.
    try testing.expect(try r.run(&fake, "remove", "rust"));
    try r.tmp.dir.deleteTree(testing.io, ".local/share/swala/servers");
    var bad: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index }, .{ "https://p/rust.tar.gz", gz }, .{ "https://p/ra.gz", "not it" } } };
    try testing.expect(try r.run(&bad, "install", "rust"));
    try testing.expectEqualStrings("installed rust 1.0.0\nra-test-599 couldn't be downloaded: it isn't the file its plugin pins\n", r.said());

    // Downloads turned off: the payload not asked for.
    try testing.expect(try r.run(&fake, "remove", "rust"));
    r.download_servers = false;
    var none: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index }, .{ "https://p/rust.tar.gz", gz } } };
    try testing.expect(try r.run(&none, "install", "rust"));
    try testing.expectEqualStrings("installed rust 1.0.0\n", r.said());

    // Turned off: nothing fetched for it.
    try testing.expect(try r.run(&fake, "remove", "rust"));
    r.download_servers = true;
    r.disabled = &.{"rust"};
    try testing.expect(try r.run(&fake, "install", "rust"));
    try testing.expectEqualStrings("installed rust 1.0.0\n", r.said());
    r.disabled = &.{};
    try testing.expect(try r.run(&fake, "remove", "rust"));
    try testing.expect(try r.run(&none, "install", "rust"));
    // An update pinning another build: downloaded beside it (#599 review).
    const payload2 = try archive.testGzip(testing.allocator, "#!/bin/sh\n# 2\n");
    defer testing.allocator.free(payload2);
    var sum2: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload2, &sum2, .{});
    const m2 = try serverManifestOf(testing.allocator, sum2, "1.1.0", "2.0");
    defer testing.allocator.free(m2);
    const gz2 = try archive.testArchive(testing.allocator, &.{.{ .name = "rust/plugin.json", .data = m2 }});
    defer testing.allocator.free(gz2);
    const index2 = try rustIndexOfVersion(testing.allocator, gz2, "1.1.0");
    defer testing.allocator.free(index2);
    var fake2: Fake = .{ .bodies = &.{ .{ plugin_index.default_source, index2 }, .{ "https://p/rust.tar.gz", gz2 }, .{ "https://p/ra.gz", payload2 } } };
    try testing.expect(try r.run(&fake2, "update", "rust"));
    try testing.expectEqualStrings("updated rust 1.0.0 to 1.1.0\ndownloaded ra-test-599 2.0 for rust\n", r.said());
}
