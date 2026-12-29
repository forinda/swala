// SPDX-License-Identifier: MIT

//! Plugin suggestions (#217): a bar for a file swala can't color, once a
//! run per plugin; "Don't Suggest" kept in the state folder.

const std = @import("std");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const suggest = @import("../../suggest.zig");
const bar = @import("../suggest_bar.zig");

const index =
    \\{ "schema": 1, "plugins": [
    \\  { "id": "python", "version": "0.1.0", "name": "Python", "swala": ">=0.0.1",
    \\    "kinds": ["grammars", "language_servers"], "languages": ["python"],
    \\    "file_types": [".py"], "files": [], "url": "https://example.org/python.tar.gz" } ] }
;
const want: suggest.Want = .{ .name = "x.py", .language = null, .has_server = false };

test "suggestions (#217): a bar for an unknown file; once a run; Don't Suggest kept; off by setting" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = &h.view.suggestion;
    s.index = try suggest.parse(std.testing.allocator, index);
    s.store = .{ .io = std.testing.io, .dir = tmp.dir };
    try h.w.resize(900, 300, 1);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "the Python plugin (grammar, language server)") != null);
    // Agents see it (and can't install: no command does).
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const installed = [_]bar.Installed{.{ .id = "zig-extra", .enabled = false }};
        s.installed = &installed;
        defer s.installed = &.{};
        const got = (try @import("../../commands.zig").run(&h.view, arena.allocator(), 7, "list_plugins", null)).?;
        try std.testing.expectEqualStrings("{\"installed\":[{\"id\":\"zig-extra\",\"enabled\":false}],\"suggested\":[\"python\"],\"showing\":\"python\"}", got);
    }
    // Closed (not now): not suggested again this run.
    h.clickNode(.button, "Close");
    try h.frame();
    try std.testing.expect(!s.revealed);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try std.testing.expect(!s.revealed);
    // Next run: suggested again; Don't Suggest keeps it from the next.
    for (s.shown.items) |x| std.testing.allocator.free(x);
    s.shown.clearRetainingCapacity();
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    h.clickNode(.button, "Don't Suggest Python");
    try h.frame();
    try std.testing.expect(!s.revealed);
    const kept = try suggest.loadDeclined(std.testing.allocator, std.testing.io, tmp.dir);
    defer {
        for (kept) |k| std.testing.allocator.free(k);
        std.testing.allocator.free(kept);
    }
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings("python", kept[0]);
    // Off: nothing.
    for (s.declined.items) |x| std.testing.allocator.free(x);
    s.declined.clearRetainingCapacity();
    for (s.shown.items) |x| std.testing.allocator.free(x);
    s.shown.clearRetainingCapacity();
    s.on = false;
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try std.testing.expect(!s.revealed);
}

const moved_index =
    \\{ "schema": 1, "plugins": [
    \\  { "id": "claude", "version": "1.0.0", "name": "Claude", "swala": ">=0.0.1",
    \\    "kinds": ["composers"], "languages": [], "file_types": [], "files": [], "url": "https://example.org/claude.tar.gz" },
    \\  { "id": "zig", "version": "1.1.0", "name": "Zig", "swala": ">=0.0.1",
    \\    "kinds": ["language_servers"], "languages": ["zig"], "file_types": [".zig"], "files": [], "url": "https://example.org/zig.tar.gz" } ] }
;

test "plugins out (#612): a Zig file with no server is offered the zig plugin, what swala downloaded for it said kept" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "swala/plugins");
    try tmp.dir.createDirPath(std.testing.io, "swala/servers/zig/zls");
    const plugins = try std.fmt.allocPrint(std.testing.allocator, "{s}/swala/plugins", .{root});
    defer std.testing.allocator.free(plugins);
    const s = &h.view.suggestion;
    s.index = try suggest.parse(std.testing.allocator, moved_index);
    s.plugins = .{ .io = std.testing.io, .root = plugins, .version = "0.11.0" };
    try h.w.resize(900, 300, 1);
    try bar.consider(&h.view, .{ .name = "a.zig", .language = "zig", .has_server = false }, .{}, "0.11.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Zig files: the Zig plugin (language server) would help.") != null);
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "It used to come with swala; the server it downloaded is still there") != null);
}

test "plugins out (#612 review): a plugin swala never shipped isn't said to have come with it" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "swala/plugins");
    try tmp.dir.createDirPath(std.testing.io, "swala/servers/python/pyright");
    const plugins = try std.fmt.allocPrint(std.testing.allocator, "{s}/swala/plugins", .{root});
    defer std.testing.allocator.free(plugins);
    const s = &h.view.suggestion;
    s.index = try suggest.parse(std.testing.allocator, index);
    s.plugins = .{ .io = std.testing.io, .root = plugins, .version = "0.11.0" };
    try h.w.resize(900, 300, 1);
    try bar.consider(&h.view, want, .{}, "0.11.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "the Python plugin") != null);
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "downloaded") == null);
}

test "plugins out (#612): a plugin plugins.enabled names but isn't installed is offered once" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    const s = &h.view.suggestion;
    s.index = try suggest.parse(std.testing.allocator, moved_index);
    s.missing = &.{"claude"};
    try h.w.resize(900, 300, 1);
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "plugins.enabled turns on the Claude plugin, but it isn't installed.") != null);
    h.clickNode(.button, "Close");
    try h.frame();
    try h.frame();
    try std.testing.expect(!s.revealed);
    // A config reload looks again (`listInstalled`): shown this run, not again.
    s.missing_done = false;
    try h.frame();
    try h.frame();
    try std.testing.expect(!s.revealed);
}

test "plugins out (#606 review): two missing plugins: the second offered once the first is closed" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    const s = &h.view.suggestion;
    s.index = try suggest.parse(std.testing.allocator, moved_index);
    s.missing = &.{ "claude", "zig" };
    try h.w.resize(900, 300, 1);
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "the Claude plugin") != null);
    h.clickNode(.button, "Close");
    try h.frame();
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "the Zig plugin, but it isn't installed") != null);
    h.clickNode(.button, "Close");
    try h.frame();
    try h.frame();
    try std.testing.expect(!s.revealed and s.missing_done);
}

test "plugins out (#612 review): a missing plugin is offered with suggestions off, once a later index has it; never once declined" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    const s = &h.view.suggestion;
    s.on = false; // plugins.enabled names it: asked for, whatever plugins.suggest says
    s.index = try suggest.parse(std.testing.allocator, index); // no claude in it yet
    s.missing = &.{"claude"};
    try h.w.resize(900, 300, 1);
    try h.frame();
    try std.testing.expect(!s.revealed);
    // The day's fetch has it.
    s.next = try suggest.parse(std.testing.allocator, moved_index);
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "turns on the Claude plugin") != null);
    // Declined: never again, a reload or not.
    h.clickNode(.button, "Don't Suggest Claude");
    try h.frame();
    for (s.shown.items) |x| std.testing.allocator.free(x);
    s.shown.clearRetainingCapacity();
    s.missing_done = false;
    try h.frame();
    try h.frame();
    try std.testing.expect(!s.revealed);
}

const archive = @import("../../plugin_archive.zig");
const plugin_index = @import("../../plugin_index.zig");

fn installIndex(gpa: std.mem.Allocator, url: []const u8, gz: []const u8) ![]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz, &d, .{});
    return std.fmt.allocPrint(gpa,
        \\{{ "schema": 1, "plugins": [ {{ "id": "python", "version": "0.1.0", "name": "Python", "swala": ">=0.0.1",
        \\  "kinds": ["grammars"], "languages": ["python"], "file_types": [".py"], "files": [],
        \\  "url": "{s}", "source": "{s}", "sha256": "{s}" }} ] }}
    , .{ url, @import("../../plugin_index.zig").default_source, &std.fmt.bytesToHex(d, .lower) });
}

/// Shows the bar again and presses Install.
fn pressInstall(h: *Harness) !void {
    const s = &h.view.suggestion;
    for (s.shown.items) |x| std.testing.allocator.free(x);
    s.shown.clearRetainingCapacity();
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Download it into") == null);
    h.clickNode(.button, "Install");
    try h.frame();
    try std.testing.expect(!s.revealed);
}

/// An archive's answer for the python entry, as Install would get it.
fn answer(h: *Harness, body: []const u8) !void {
    return answerStatus(h, 200, body);
}

fn answerStatus(h: *Harness, status: u16, body: []const u8) !void {
    const s = &h.view.suggestion;
    s.installing = try .of(std.testing.allocator, 41, &s.index.?.entries[0]);
    bar.take(&h.view, &.{ .{ .id = 40, .result = error.Network }, .{ .id = 41, .result = .{ .status = status, .headers = &.{}, .body = body, .url = "" } } });
    try std.testing.expect(s.installing == null);
    try h.frame();
}

test "suggestions (#98): Install downloads the plugin into the plugins folder" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const gz = try archive.testArchive(gpa, &.{.{ .name = "python/plugin.json", .data = "{ \"schema\": 1, \"id\": \"python\", \"name\": \"Python\", \"version\": \"0.1.0\", \"swala\": \">=0.0.1\" }" }});
    defer gpa.free(gz);
    const other = try archive.testArchive(gpa, &.{.{ .name = "python/plugin.json", .data = "{ \"schema\": 1, \"id\": \"python\", \"name\": \"Python\", \"version\": \"6.6.6\", \"swala\": \">=0.0.1\" }" }});
    defer gpa.free(other);
    // Nothing listens there: the real download fails, offline.
    const text = try installIndex(gpa, "https://127.0.0.1:1/python.tar.gz", gz);
    defer gpa.free(text);
    const s = &h.view.suggestion;
    s.index = try suggest.parse(gpa, text);
    s.plugins = .{ .io = std.testing.io, .root = root, .version = "0.3.0" };
    try h.w.resize(900, 300, 1);

    // Unreachable: said so (answered in that frame or a later one).
    try pressInstall(&h);
    var tries: usize = 0;
    while (s.installing != null and tries < 500) : (tries += 1) {
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
        try h.frame();
    }
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .alert, "Python couldn't be downloaded") != null);

    // Not found: nothing installed.
    try answerStatus(&h, 404, gz);
    try std.testing.expect(harness.nodeWith(&h.ui, .alert, "couldn't be downloaded: HTTP 404") != null);
    // Kept for the Plugins page (#100).
    try std.testing.expectEqualStrings("Python couldn't be downloaded: HTTP 404.", s.status());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "python", .{}));

    // Another archive than the index names: nothing installed.
    try answer(&h, other);
    try std.testing.expect(harness.nodeWith(&h.ui, .alert, "isn't the one the index names") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "python", .{}));

    // The archive: installed, and said.
    try answer(&h, gz);
    _ = try tmp.dir.statFile(std.testing.io, "python/plugin.json", .{});
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Installed Python 0.1.0") != null);
    try std.testing.expect(s.changed);
    try std.testing.expectEqualStrings("Installed Python 0.1.0.", s.status());
    // The Plugins page installs by id (#100): refused for one the index
    // doesn't have, or while another downloads.
    s.changed = false;
    try std.testing.expect(bar.installableById(s, "python") != null);
    try std.testing.expect(bar.installableById(s, "nope") == null);
    s.installing = try .of(gpa, 41, &s.index.?.entries[0]);
    try std.testing.expect(bar.installableById(s, "python") == null);
}

test "suggestions (#98): a stale index fetched from plugins.sources, cached, used once no bar shows" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    const index_path = try std.fmt.bufPrint(&index_buf, "{s}/cache/index.json", .{dir});
    const s = &h.view.suggestion;
    s.index = try suggest.parse(gpa, index); // python 0.1.0
    s.refresh = .{ .io = std.testing.io, .path = index_path, .sources = &.{ "https://127.0.0.1:1/a.json", "https://127.0.0.1:1/b.json" } };
    try h.w.resize(900, 300, 1);
    // Asked once a run (nothing listens: they fail, nothing changes).
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(2, s.asked);
    var tries: usize = 0;
    while (s.fetching.items.len > 0 and tries < 500) : (tries += 1) {
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
        try h.frame();
    }
    try std.testing.expectEqual(2, s.asked);
    try std.testing.expectEqualStrings("0.1.0", s.index.?.entries[0].version);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "cache/index.json", .{}));

    // Answers: merged and cached; a bar shown borrows the index, so the
    // new one waits for it to close.
    try bar.consider(&h.view, want, .{}, "0.3.0");
    const newer =
        \\{ "schema": 1, "plugins": [ { "id": "python", "version": "0.2.0", "name": "Python", "swala": ">=0.0.1",
        \\  "kinds": ["grammars"], "languages": ["python"], "file_types": [".py"], "files": [], "url": "https://x/p.tar.gz" } ] }
    ;
    const broken =
        \\{ "schema": 1, "plugins": [ { "id": "python", "version": "6.6.6", "name": "Python", "swala": ">=0.0.1",
        \\  "kinds": ["grammars"], "languages": ["python"], "file_types": [".py"], "files": [], "url": "https://x/p.tar.gz" } ] }
    ;
    try s.fetching.appendSlice(gpa, &.{ .{ .id = 6, .url = "https://a/i" }, .{ .id = 7, .url = "https://b/i" }, .{ .id = 8, .url = "https://c/i" } });
    // A server error's body isn't an index, whatever it holds.
    bar.take(&h.view, &.{.{ .id = 6, .result = .{ .status = 500, .headers = &.{}, .body = broken, .url = "" } }});
    bar.take(&h.view, &.{.{ .id = 7, .result = .{ .status = 200, .headers = &.{}, .body = newer, .url = "" } }});
    // Merged only once every source answered.
    try std.testing.expectEqual(1, s.fetching.items.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "cache/index.json", .{}));
    bar.take(&h.view, &.{.{ .id = 8, .result = error.Network }});
    try std.testing.expectEqual(0, s.fetching.items.len);
    try std.testing.expectEqualStrings("0.1.0", s.index.?.entries[0].version);
    const kept = try tmp.dir.readFileAlloc(std.testing.io, "cache/index.json", gpa, .limited(1 << 20));
    defer gpa.free(kept);
    try std.testing.expect(std.mem.indexOf(u8, kept, "0.2.0") != null);
    try h.frame();
    h.clickNode(.button, "Close");
    try h.frame();
    try h.frame();
    try std.testing.expectEqualStrings("0.2.0", s.index.?.entries[0].version);
}

test "suggestions (#98): an entry without a checksum isn't installed, only opened" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    const s = &h.view.suggestion;
    s.index = try suggest.parse(gpa, index); // no sha256
    s.plugins = .{ .io = std.testing.io, .root = "/nowhere", .version = "0.3.0" };
    try h.w.resize(900, 300, 1);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .button, "Install") == null);
    try std.testing.expect(harness.nodeWith(&h.ui, .button, "Download") != null);
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Download it into") != null);
}

test "suggestions (#98): a fresh cache is not fetched again" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Kept from these sources.
    const kept = try std.mem.replaceOwned(u8, std.testing.allocator, index, "\"schema\": 1,", "\"schema\": 1, \"sources\": [\"https://127.0.0.1:1/a.json\"],");
    defer std.testing.allocator.free(kept);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "index.json", .data = kept });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    const s = &h.view.suggestion;
    s.refresh = .{ .io = std.testing.io, .path = try std.fmt.bufPrint(&index_buf, "{s}/index.json", .{dir}), .sources = &.{"https://127.0.0.1:1/a.json"} };
    try h.frame();
    try std.testing.expect(s.refreshed);
    try std.testing.expectEqual(0, s.asked);
    // From other sources: fetched (nothing listens; they fail).
    s.refreshed = false;
    s.refresh.?.sources = &.{"https://127.0.0.1:1/b.json"};
    try h.frame();
    try std.testing.expectEqual(1, s.asked);
}

test "suggestions: reload_plugins fetches the index again though the cache is fresh" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const kept = try std.mem.replaceOwned(u8, std.testing.allocator, index, "\"schema\": 1,", "\"schema\": 1, \"sources\": [\"https://127.0.0.1:1/a.json\"],");
    defer std.testing.allocator.free(kept);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "index.json", .data = kept });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    const s = &h.view.suggestion;
    s.refresh = .{ .io = std.testing.io, .path = try std.fmt.bufPrint(&index_buf, "{s}/index.json", .{dir}), .sources = &.{"https://127.0.0.1:1/a.json"} };
    try h.frame();
    try std.testing.expectEqual(0, s.asked);
    try harness.runJsonForTest(&h.view, "{\"reload_plugins\": {}}");
    try h.frame();
    try std.testing.expectEqual(1, s.asked);
    // Once: the frames after don't ask again.
    try h.frame();
    try std.testing.expectEqual(1, s.asked);
}

test "suggestions (#104): a plugin from another source says it isn't reviewed" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    const s = &h.view.suggestion;
    const entry =
        \\{ "schema": 1, "plugins": [ { "id": "python", "version": "0.1.0", "name": "Python", "swala": ">=0.0.1",
        \\  "kinds": ["grammars"], "languages": ["python"], "file_types": [".py"], "files": [], "source": "
    ;
    const tail = "\" } ] }";
    try h.w.resize(900, 300, 1);
    s.index = try suggest.parse(gpa, entry ++ "https://o.example/i.json" ++ tail);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Not reviewed: from o.example.") != null);
    h.clickNode(.button, "Close");
    try h.frame();
    s.index.?.deinit();
    s.index = try suggest.parse(gpa, entry ++ plugin_index.default_source ++ tail);
    for (s.shown.items) |x| gpa.free(x);
    s.shown.clearRetainingCapacity();
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "the Python plugin") != null);
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Not reviewed") == null);
}

test "suggestions (review of #256): a plugin from another source installs only once confirmed" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const plain = try installIndex(gpa, "https://127.0.0.1:1/python.tar.gz", "x");
    defer gpa.free(plain);
    // The same entry, from another index.
    const text = try std.mem.replaceOwned(u8, gpa, plain, @import("../../plugin_index.zig").default_source, "https://o.example/i.json");
    defer gpa.free(text);
    const s = &h.view.suggestion;
    s.index = try suggest.parse(gpa, text);
    s.plugins = .{ .io = std.testing.io, .root = root, .version = "0.3.0" };
    try h.w.resize(900, 300, 1);
    try bar.consider(&h.view, want, .{}, "0.3.0");
    try h.frame();
    try h.frame();
    // Install asks first: nothing downloads, the bar stays.
    h.clickNode(.button, "Install");
    try h.frame();
    try h.frame();
    try std.testing.expect(s.installing == null);
    try std.testing.expect(s.revealed);
    try std.testing.expect(harness.nodeWith(&h.ui, .status, "Install it anyway?") != null);
    // Confirmed: it downloads.
    h.clickNode(.button, "Install Anyway");
    try h.frame();
    try std.testing.expect(s.installing != null or harness.nodeWith(&h.ui, .alert, "couldn't be downloaded") != null);
    try std.testing.expect(!s.revealed);
}

test "suggestions (review of #256): indexes merged in plugins.sources' order; none an index keeps the last good one" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    const index_path = try std.fmt.bufPrint(&index_buf, "{s}/index.json", .{dir});
    const s = &h.view.suggestion;
    s.index = try suggest.parse(gpa, index); // python 0.1.0
    s.refresh = .{ .io = std.testing.io, .path = index_path, .sources = &.{ "https://a/i", "https://b/i" } };
    s.refreshed = true;
    const at =
        \\{ "schema": 1, "plugins": [ { "id": "python", "version": "VERSION", "name": "Python", "swala": ">=0.0.1",
        \\  "kinds": ["grammars"], "languages": ["python"], "file_types": [".py"], "files": [], "url": "https://x/p.tar.gz" } ] }
    ;
    const a = try std.mem.replaceOwned(u8, gpa, at, "VERSION", "0.2.0");
    defer gpa.free(a);
    const b = try std.mem.replaceOwned(u8, gpa, at, "VERSION", "0.3.0");
    defer gpa.free(b);
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // the clash and the web pages are said
    // b answers first; a is first in the sources: a's copy is used.
    try s.fetching.appendSlice(gpa, &.{ .{ .id = 6, .url = "https://a/i" }, .{ .id = 7, .url = "https://b/i" } });
    bar.take(&h.view, &.{.{ .id = 7, .result = .{ .status = 200, .headers = &.{}, .body = b, .url = "" } }});
    bar.take(&h.view, &.{.{ .id = 6, .result = .{ .status = 200, .headers = &.{}, .body = a, .url = "" } }});
    try std.testing.expectEqualStrings("0.2.0", s.index.?.entries[0].version);
    const kept = try tmp.dir.readFileAlloc(std.testing.io, "index.json", gpa, .limited(1 << 20));
    defer gpa.free(kept);

    // Every answer a web page, not an index: the index and the cache stay.
    try s.fetching.appendSlice(gpa, &.{ .{ .id = 8, .url = "https://a/i" }, .{ .id = 9, .url = "https://b/i" } });
    bar.take(&h.view, &.{ .{ .id = 8, .result = .{ .status = 200, .headers = &.{}, .body = "<html>", .url = "" } }, .{ .id = 9, .result = .{ .status = 200, .headers = &.{}, .body = "<html>", .url = "" } } });
    try std.testing.expectEqualStrings("0.2.0", s.index.?.entries[0].version);
    const after = try tmp.dir.readFileAlloc(std.testing.io, "index.json", gpa, .limited(1 << 20));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(kept, after);
}

test "suggestions (review of #256): plugins.sources changed while running: asked anew, the old list's answers dropped" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    const s = &h.view.suggestion;
    s.index = try suggest.parse(gpa, index); // python 0.1.0, from a
    s.refresh = .{ .io = std.testing.io, .path = try std.fmt.bufPrint(&index_buf, "{s}/index.json", .{dir}), .sources = &.{"https://a/i"} };
    s.refreshed = true;
    try s.fetching.append(gpa, .{ .id = 6, .url = "https://a/i" });
    try bar.retarget(&h.view, &.{"https://b/i"});
    try std.testing.expect(!s.refreshed);
    try std.testing.expectEqual(0, s.fetching.items.len);
    try std.testing.expectEqualStrings("https://b/i", s.refresh.?.sources[0]);
    // a's late answer: not taken.
    bar.take(&h.view, &.{.{ .id = 6, .result = .{ .status = 200, .headers = &.{}, .body = index, .url = "" } }});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "index.json", .{}));
    // a's index no longer offered.
    try std.testing.expectEqual(0, s.index.?.entries.len);
}
