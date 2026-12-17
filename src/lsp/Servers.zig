// SPDX-License-Identifier: MIT

//! The language servers swala runs (#46): one per language that has a
//! file open and a server set (`language_servers` in config.json; Zig's
//! `zls` built in when it's on PATH), each a `Client.zig`. Per frame,
//! `poll` (before the view) takes what the servers sent: diagnostics
//! become decorations (#2) of the source `lsp:<language>`, a definition
//! opens its file and selects it, a hover's text is kept for the view;
//! `flush` (after the view) opens new files on their server, sends the
//! frame's edits and saves, and watches the pipes through zui's
//! `Sources`. A server that dies has its decorations cleared and comes
//! back after 1, 2, 4 … 60 s, unless it died 5 times in 3 minutes.
//! https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/
// ponytail: one workspace folder, the working folder. At most
// `max_servers` (zui's `Sources.max_fds` is 16: a server's stdout is
// always watched, its stdin while output waits; stderr is swala's).
// Files past `max_file` aren't sent. Diagnostics for files that aren't open are dropped. A
// definition in a file with edits not yet sent is placed in its text as
// it is now. Config changes start servers for languages newly set but
// don't restart running ones.

const Servers = @This();
const std = @import("std");
const env_probe = @import("../env_probe.zig");
const tool_path = @import("../tool_path.zig");
const builtin = @import("builtin");
const zui = @import("zui");
const Client = @import("Client.zig");
const position = @import("position.zig");
const Config = @import("../config.zig").Config;
const Files = @import("../files.zig").Files;
const Document = @import("../Document.zig");
const Buffer = @import("../Buffer.zig");
const decoration = @import("../decorations.zig");

const log = std.log.scoped(.lsp);

/// At most this many servers at once.
pub const max_servers = 8;
/// Files bigger than this aren't sent.
pub const max_file = 16 << 20;
/// Deaths within `death_window_ms` past which a server isn't restarted.
pub const max_deaths = 5;
pub const death_window_ms = 3 * 60_000;
/// The longest wait before a restart.
pub const max_retry_ms = 60_000;

gpa: std.mem.Allocator,
config: *const Config,
files: *Files,
launch: Client.Launch,
/// Servers wait to start (#150): the environment they'd start with is
/// still being read from the login shell. `release` starts them.
hold: bool = false,
/// The working folder, absolute; owned.
root: []u8,
/// It as a `file:` URI; owned.
root_uri: []u8,
servers: std.ArrayList(*Server) = .empty,
/// A definition asked for, until its reply.
definition: ?Asked = null,
hover: Hover = .{},
/// The last completion asked for and its items, once in (#226).
completion: Completion = .{},
/// A message for the window (`View.say`), set by `poll`, taken by the
/// view: no server, no definition found.
notice: ?Notice = null,
/// Room for a notice's text made here.
notice_buf: [512]u8 = undefined,
/// Where a definition reply goes: the view opens `path` and selects.
jump: ?Jump = null,
/// The built-in zls was looked for and isn't there: said once.
zls_missing: bool = false,

pub const Notice = struct { severity: zui.widgets.Severity, text: []const u8 };

/// A place to go: a file (absolute or relative to the working folder)
/// and a range in it.
pub const Jump = struct { path: []const u8, start: usize, end: usize, buf: [std.fs.max_path_bytes]u8 = undefined };

const Asked = struct { server: *Server, id: u64, doc: *Document, ops: usize, at: usize };

/// The last hover asked for and its text, once in.
pub const Hover = struct {
    server: ?*Server = null,
    id: ?u64 = null,
    doc: ?*Document = null,
    at: usize = 0,
    ops: usize = 0,
    /// Asked with a key (`show_hover`): its text goes in a popup.
    keyboard: bool = false,
    /// Owned; null until the reply.
    text: ?[]u8 = null,
    /// What the reply says it is about, else `at`..`at`.
    start: usize = 0,
    end: usize = 0,
    /// The popup is open (`show_hover`'s reply came with text).
    popup: bool = false,
};

/// A completion answer: its items with their edits placed in the text
/// as it is now.
pub const Completion = struct {
    server: ?*Server = null,
    /// The request waiting; null once answered.
    id: ?u64 = null,
    doc: ?*Document = null,
    /// Where it was asked.
    at: usize = 0,
    /// Owns `items`.
    arena: ?std.heap.ArenaAllocator = null,
    items: []const Item = &.{},
    incomplete: bool = false,
    /// Counts the answers, so the view sees a new one.
    serial: u64 = 0,

    pub const Edit = Buffer.Edit;
    pub const Item = struct {
        label: []const u8,
        kind: u8,
        detail: []const u8,
        doc: []const u8,
        filter: []const u8,
        sort: []const u8,
        text: []const u8,
        snippet: bool,
        /// What it replaces, in the text now; null: the word typed.
        range: ?struct { from: usize, to: usize },
        extra: []const Edit,
    };

    fn free(c: *Completion) void {
        if (c.arena) |*a| a.deinit();
        c.* = .{ .serial = c.serial };
    }
};

const Server = struct {
    /// The LSP language id; owned.
    language: []u8,
    /// Owned.
    argv: [][]u8,
    /// `zig → zls` with no setting: a missing zls is no error.
    builtin: bool,
    /// How to install its program (#212); owned, empty for none.
    install_hint: []u8 = &.{},
    /// How its program is chosen and run (#151); `env` owned.
    tool: Client.Tool = .{},
    /// Its settings, copied (the config holding them goes on a reload),
    /// sent as `initializationOptions`; owned.
    init_options: ?std.json.Parsed(std.json.Value) = null,
    /// "lsp:<language>": its decorations' source; owned.
    source: []u8,
    /// Its plugin settings as last given (#268), hashed.
    settings_hash: u64 = 0,
    client: Client,
    docs: std.ArrayList(Entry) = .empty,
    /// The fds watched in `Sources`, to unwatch once they're closed.
    watched_from: i32 = -1,
    watched_to: i32 = -1,
    /// When it last died (frame clock), within the window.
    deaths: [max_deaths]i64 = undefined,
    deaths_len: usize = 0,
    /// The restart waiting.
    timer: ?zui.Sources.Timer = null,
    /// Not restarted again.
    gave_up: bool = false,
    /// Asked to start while `hold`: `release` starts it.
    waiting: bool = false,
    /// Its death was taken care of.
    mourned: bool = true,
};

const Entry = struct {
    doc: *Document,
    lsp: Client.Doc,
    /// The file on disk when last seen: a change is a save.
    disk: Document.Disk,
    /// Too big to send: said once.
    too_big: bool = false,
    /// `doc.target` when its URI was made (borrowed, compared by
    /// address): Save As gives a new one.
    target: []const u8,
};

/// Servers for the files in `files`, as `config` sets them, in the
/// folder `root` (absolute).
pub fn init(gpa: std.mem.Allocator, config: *const Config, files: *Files, launch: Client.Launch, root: []const u8) error{OutOfMemory}!Servers {
    const owned = try gpa.dupe(u8, root);
    errdefer gpa.free(owned);
    return .{ .gpa = gpa, .config = config, .files = files, .launch = launch, .root = owned, .root_uri = try fileUri(gpa, "/", root) };
}

/// Asks each server to go (at most 500 ms in all), then frees all.
pub fn deinit(s: *Servers) void {
    const each: u32 = @intCast(500 / @max(1, s.servers.items.len));
    for (s.servers.items) |sv| {
        for (sv.docs.items) |*e| sv.client.didClose(&e.lsp) catch {};
        sv.client.shutdown(each);
        s.freeServer(sv);
    }
    s.servers.deinit(s.gpa);
    if (s.hover.text) |t| s.gpa.free(t);
    s.completion.free();
    s.gpa.free(s.root_uri);
    s.gpa.free(s.root);
    s.* = undefined;
}

/// The project is now the folder `root` (absolute; Open Folder): every
/// server stops (as `deinit` stops them), its decorations cleared, and
/// starts again for the new folder when its files next flush.
pub fn setRoot(s: *Servers, sources: ?*zui.Sources, root: []const u8) error{OutOfMemory}!void {
    const owned = try s.gpa.dupe(u8, root);
    errdefer s.gpa.free(owned);
    const uri = try fileUri(s.gpa, "/", root);
    const each: u32 = @intCast(500 / @max(1, s.servers.items.len));
    for (s.servers.items) |sv| {
        if (sources) |src| {
            if (sv.watched_from >= 0) src.unwatchFd(sv.watched_from);
            if (sv.watched_to >= 0) src.unwatchFd(sv.watched_to);
            if (sv.timer) |t| src.removeTimer(t);
        }
        for (sv.docs.items) |*e| {
            e.doc.editor.decorations.clear(sv.source);
            sv.client.didClose(&e.lsp) catch {};
        }
        sv.client.shutdown(each);
        s.freeServer(sv);
    }
    s.servers.clearRetainingCapacity();
    s.definition = null;
    if (s.hover.text) |t| s.gpa.free(t);
    s.hover = .{};
    s.completion.free();
    s.zls_missing = false;
    s.gpa.free(s.root_uri);
    s.gpa.free(s.root);
    s.root = owned;
    s.root_uri = uri;
}

/// The settings servers were started with may no longer hold (a
/// folder's trust changed, #182): every server stops, its restart timer
/// gone, and starts again from the settings now in force when its files
/// next flush.
pub fn restart(s: *Servers, sources: ?*zui.Sources) error{OutOfMemory}!void {
    return s.setRoot(sources, s.root);
}

/// `doc` is closing (its tab closed): `didClose` sent, and nothing
/// asked about it waited for.
pub fn forget(s: *Servers, doc: *Document) void {
    for (s.servers.items) |sv| {
        var i: usize = 0;
        while (i < sv.docs.items.len) {
            const e = &sv.docs.items[i];
            if (e.doc != doc) {
                i += 1;
                continue;
            }
            if (sv.client.state != .dead) sv.client.didClose(&e.lsp) catch |err| log.info("{s}: didClose not sent: {t}", .{ sv.language, err });
            e.lsp.deinit(s.gpa);
            _ = sv.docs.orderedRemove(i);
        }
    }
    if (s.definition) |d| if (d.doc == doc) {
        d.server.client.cancel(d.id) catch {};
        s.definition = null;
    };
    if (s.hover.doc == doc) {
        if (s.hover.text) |t| s.gpa.free(t);
        s.hover = .{};
    }
    if (s.completion.doc == doc) s.completion.free();
}

fn freeServer(s: *Servers, sv: *Server) void {
    for (sv.docs.items) |*e| e.lsp.deinit(s.gpa);
    sv.docs.deinit(s.gpa);
    sv.client.deinit();
    freeVars(s.gpa, sv.tool.env);
    for (sv.argv) |a| s.gpa.free(a);
    s.gpa.free(sv.argv);
    if (sv.init_options) |*o| o.deinit();
    s.gpa.free(sv.language);
    s.gpa.free(sv.source);
    s.gpa.free(sv.install_hint);
    s.gpa.destroy(sv);
}

/// Starts the servers that waited while `hold`.
pub fn release(s: *Servers) void {
    s.hold = false;
    for (s.servers.items) |sv| if (sv.waiting) {
        sv.waiting = false;
        s.start(sv);
    };
}

/// Before the view builds: restarts due, what the servers sent.
pub fn poll(s: *Servers, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    for (f.timers) |t| for (s.servers.items) |sv| if (sv.timer == t) {
        sv.timer = null;
        s.start(sv);
    };
    var heard: std.ArrayList(Client.Heard) = .empty;
    for (f.fds) |fd| for (s.servers.items) |sv| {
        if (fd.fd == sv.watched_from and sv.client.state != .dead) {
            heard.clearRetainingCapacity();
            try sv.client.readable(f.arena, &heard);
            for (heard.items) |h| try s.apply(sv, f, h);
        }
        if (fd.fd == sv.watched_to and sv.client.state != .dead) sv.client.writable();
    };
    for (s.servers.items) |sv| s.mourn(sv, f);
}

/// After the view builds: new files opened on their servers, the
/// frame's edits and saves sent, pipes watched.
pub fn flush(s: *Servers, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    for (s.files.list.items) |o| {
        if (o.doc.isUntitled()) continue;
        const sv = try s.serverFor(o) orelse continue;
        try s.sync(sv, &o.doc);
    }
    // A definition asked before an edit is no longer for this text.
    if (s.definition) |d| if (d.doc.editor.buffer.log.items.len != d.ops) {
        try d.server.client.cancel(d.id);
        s.definition = null;
    };
    for (s.servers.items) |sv| {
        s.mourn(sv, f);
        s.watch(sv, f);
    }
}

/// Asks for the definition at `at` in `doc`; heard in a later `poll`.
/// False when no server can (`notice` says why).
pub fn askDefinition(s: *Servers, doc: *Document, at: usize) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return s.none(s.whyNot(doc));
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.ask(.definition, &e.lsp, at) orelse return s.none("This file's language server doesn't go to definitions.");
    if (s.definition) |d| try d.server.client.cancel(d.id);
    s.definition = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = at };
    return true;
}

/// Asks what's at `at` in `doc` (pointer rest, or `show_hover` with
/// `keyboard`); a question already asked there isn't asked again.
pub fn askHover(s: *Servers, doc: *Document, at: usize, keyboard: bool) error{OutOfMemory}!bool {
    const ops = doc.editor.buffer.log.items.len;
    const h = &s.hover;
    if (h.doc == doc and h.ops == ops and (h.at == at or (h.text != null and at >= h.start and at < h.end))) {
        if (keyboard) {
            h.keyboard = true;
            if (h.text) |t| h.popup = t.len > 0;
        }
        if (h.id != null or h.text != null) return true;
    }
    const sv, const e = s.entryOf(doc) orelse return if (keyboard) s.none(s.whyNot(doc)) else false;
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.ask(.hover, &e.lsp, at) orelse return if (keyboard) s.none("This file's language server doesn't describe what's under the caret.") else false;
    if (h.id) |old| if (h.server) |o| try o.client.cancel(old);
    if (h.text) |t| s.gpa.free(t);
    h.* = .{ .server = sv, .id = id, .doc = doc, .at = at, .ops = ops, .keyboard = keyboard, .start = at, .end = at };
    return true;
}

/// Asks `doc`'s server for completion at `at` (`trigger`: the character
/// typed that asked); false when no server can. A newer question makes
/// the older answer unused.
pub fn askCompletion(s: *Servers, doc: *Document, at: usize, trigger: ?u8) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return false;
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.askCompletion(&e.lsp, at, trigger) orelse return false;
    const c = &s.completion;
    if (c.id) |old| if (c.server) |o| try o.client.cancel(old);
    c.free();
    c.* = .{ .server = sv, .id = id, .doc = doc, .at = at, .serial = c.serial };
    return true;
}

/// The characters that ask `doc`'s server for completion; none without one.
pub fn triggersOf(s: *Servers, doc: *Document) []const u8 {
    const sv, _ = s.entryOf(doc) orelse return "";
    return sv.client.caps.triggers();
}

/// The hover text for `at` in `doc`, while the text is as it was asked.
pub fn hoverAt(s: *const Servers, doc: *const Document, at: usize) ?*const Hover {
    const h = &s.hover;
    if (h.doc != doc or h.ops != doc.editor.buffer.log.items.len) return null;
    const t = h.text orelse return null;
    if (t.len == 0) return null;
    if (at != h.at and !(at >= h.start and at < h.end)) return null;
    return h;
}

/// Why no server can answer for `doc`: none set, one starting, or one
/// that isn't running (stopped, or its command missing).
fn whyNot(s: *Servers, doc: *const Document) []const u8 {
    const none_set = "No language server is set for this file.";
    const o = for (s.files.list.items) |o| {
        if (&o.doc == doc) break o;
    } else return none_set;
    const set = setFor(s.config, o) orelse return none_set;
    for (s.servers.items) |sv| if (std.mem.eql(u8, sv.language, set.language)) {
        if (!sv.gave_up and sv.client.state != .dead) return "This file's language server is starting; try again in a moment.";
        break;
    };
    return "This file's language server isn't running.";
}

fn none(s: *Servers, text: []const u8) bool {
    s.notice = .{ .severity = .info, .text = text };
    return false;
}

/// `doc`'s server and its entry there, when the server is ready and
/// has it open.
fn entryOf(s: *Servers, doc: *const Document) ?struct { *Server, *Entry } {
    for (s.servers.items) |sv| {
        if (sv.client.state != .ready) continue;
        for (sv.docs.items) |*e| if (e.doc == doc and e.lsp.mirror != null) return .{ sv, e };
    }
    return null;
}

// --- servers

/// The server for `o`'s language, started if it isn't running and
/// may; null when none is set or allowed.
fn serverFor(s: *Servers, o: *Files.Open) error{OutOfMemory}!?*Server {
    const set = setFor(s.config, o) orelse return null;
    for (s.servers.items) |sv| if (std.mem.eql(u8, sv.language, set.language)) return if (sv.gave_up) null else sv;
    var running: usize = 0;
    for (s.servers.items) |sv| running += @intFromBool(!sv.gave_up);
    if (running >= max_servers) {
        log.warn("{s}: not started: {d} language servers already run", .{ set.language, max_servers });
        // Noted as given up, so it's said once.
        const sv = try s.newServer(set);
        sv.gave_up = true;
        return null;
    }
    const sv = try s.newServer(set);
    s.start(sv);
    return sv;
}

fn newServer(s: *Servers, set: Set) error{OutOfMemory}!*Server {
    try s.servers.ensureUnusedCapacity(s.gpa, 1);
    const sv = try s.gpa.create(Server);
    errdefer s.gpa.destroy(sv);
    const language = try s.gpa.dupe(u8, set.language);
    errdefer s.gpa.free(language);
    const source = try std.fmt.allocPrint(s.gpa, "lsp:{s}", .{set.language});
    errdefer s.gpa.free(source);
    const argv = try s.gpa.alloc([]u8, set.argvLen());
    var n: usize = 0;
    errdefer {
        for (argv[0..n]) |a| s.gpa.free(a);
        s.gpa.free(argv);
    }
    for (argv, 0..) |*a, i| {
        a.* = try s.gpa.dupe(u8, set.arg(i));
        n += 1;
    }
    const b = set.binary orelse Binary{};
    const vars = try copyVars(s.gpa, b.env);
    errdefer freeVars(s.gpa, vars);
    var init_options = if (set.settings) |v| try copyValue(s.gpa, v) else null;
    errdefer if (init_options) |*o| o.deinit();
    const hint = try s.gpa.dupe(u8, set.install_hint);
    sv.* = .{ .language = language, .argv = argv, .builtin = set.builtin, .install_hint = hint, .init_options = init_options, .source = source, .client = .init(s.gpa), .tool = .{
        .env = vars,
        .explicit = b.path != null,
        .ignore_system_path = b.ignore_system_path,
        .bundled = set.bundled,
        .from = fromText(set.binary),
    } };
    s.servers.appendAssumeCapacity(sv);
    try s.configure(sv);
    return sv;
}

/// Plugin settings changed (config.json read again, #268): each server
/// whose settings differ is given them, and told when it runs.
pub fn reconfigure(s: *Servers) error{OutOfMemory}!void {
    for (s.servers.items) |sv| try s.configure(sv);
}

/// `sv` given its plugin's settings (#268) when they changed.
fn configure(s: *Servers, sv: *Server) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ls = for (s.config.language_servers) |ls| {
        if (std.mem.eql(u8, ls.language, sv.language)) break ls;
    } else return;
    const v = try s.config.serverSettings(a, ls);
    const h = if (v) |x| std.hash.Wyhash.hash(0, try std.json.Stringify.valueAlloc(a, x, .{})) else 0;
    if (h == sv.settings_hash) return;
    sv.settings_hash = h;
    try sv.client.configure(v);
}

/// `v` copied into an arena of its own: written out and read back
/// (config.zig keeps settings within `max_settings_depth`, so the writer's
/// depth limit isn't reached).
fn copyValue(gpa: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!std.json.Parsed(std.json.Value) {
    const text = try std.json.Stringify.valueAlloc(gpa, v, .{});
    defer gpa.free(text);
    return std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable, // the writer's own output
    };
}

fn start(s: *Servers, sv: *Server) void {
    if (sv.gave_up or sv.client.state != .dead) return;
    if (s.hold) {
        sv.waiting = true;
        return;
    }
    // ponytail: Linux only (the client's pipes and processes are Linux
    // syscalls); Windows and macOS want their own spawn and pipes
    // (forinda/z-ui#633).
    if (builtin.os.tag != .linux) {
        log.info("{s}: language servers run on Linux only for now", .{sv.language});
        sv.gave_up = true;
        return;
    }
    var launch = s.launch;
    launch.tool = &sv.tool;
    sv.client.start(launch, @ptrCast(sv.argv), s.root_uri, if (sv.init_options) |o| o.value else null) catch |e| switch (e) {
        // A path given that isn't a program: said, not fallen back from.
        error.NotThere => {
            s.notice = .{ .severity = .warning, .text = std.fmt.bufPrint(&s.notice_buf, "The {s} language server's binary.path, {s} (set in {s}), isn't a program; it isn't started.", .{ sv.language, sv.argv[0], sv.tool.from }) catch "A language server's binary.path isn't a program; it isn't started." };
            log.warn("{s}: binary.path {s} isn't a program; not started", .{ sv.language, sv.argv[0] });
            sv.gave_up = true;
            return;
        },
        error.NotFound => if (sv.builtin) {
            // Not installed: nothing to say but once, at info.
            if (!s.zls_missing) log.info("{s}: not found on PATH; no language server for {s} files", .{ sv.argv[0], sv.language });
            s.zls_missing = true;
            sv.gave_up = true;
            return;
        } else if (sv.install_hint.len > 0) {
            // A plugin's server not installed (#212): how to, said once.
            s.notice = .{ .severity = .info, .text = std.fmt.bufPrint(&s.notice_buf, "{s} isn't installed, so {s} files have no language server. To install it: {s}", .{ std.fs.path.basename(sv.argv[0]), sv.language, sv.install_hint }) catch "A language server isn't installed; its plugin says how to install it." };
            log.info("{s}: not found; to install it: {s}", .{ sv.argv[0], sv.install_hint });
            sv.gave_up = true;
            return;
        } else {
            log.warn("{s}: not found; set language_servers.{s}.command in config.json", .{ sv.argv[0], sv.language });
        },
        else => log.warn("{s}: not started: {t}", .{ sv.argv[0], e }),
    };
    // Mourned when dead, gone at once (EPIPE on `initialize`) too.
    sv.mourned = false;
    if (sv.client.state != .dead) log.info("{s}: started for {s} files", .{ sv.argv[0], sv.language });
}

/// The server for a file, as the status bar shows it (#151).
pub const Shown = struct {
    /// The program's name.
    name: []const u8,
    /// Its path, state, where `binary` was set and its variables.
    details: []const u8,
};

pub fn shownFor(s: *Servers, arena: std.mem.Allocator, doc: *const Document) error{OutOfMemory}!?Shown {
    const o = for (s.files.list.items) |o| {
        if (&o.doc == doc) break o;
    } else return null;
    const set = setFor(s.config, o) orelse return null;
    const sv = for (s.servers.items) |sv| {
        if (std.mem.eql(u8, sv.language, set.language)) break sv;
    } else return null;
    const program = if (sv.tool.ran_len > 0) sv.tool.program() else sv.argv[0];
    const state = if (sv.gave_up) "not running" else switch (sv.client.state) {
        .ready => "running",
        .starting => "starting",
        .dead => if (s.hold) "waiting for your shell's environment" else "stopped",
    };
    var w: std.Io.Writer.Allocating = .init(arena);
    w.writer.print("{s} language server: {s}, {s}", .{ sv.language, program, state }) catch return error.OutOfMemory;
    if (sv.tool.from.len > 0) w.writer.print(", set in {s}", .{sv.tool.from}) catch return error.OutOfMemory;
    for (sv.tool.env, 0..) |v, i| w.writer.print("{s}{s}{s}", .{ if (i == 0) "; its variables: " else ", ", v.name, if (v.value == null) " (unset)" else "" }) catch return error.OutOfMemory;
    return .{ .name = std.fs.path.basename(program), .details = w.written() };
}

/// Takes care of a server that died: its fds unwatched, its
/// decorations cleared, what it was asked dropped; a restart later,
/// or none past `max_deaths`.
fn mourn(s: *Servers, sv: *Server, f: *zui.Ui.Frame) void {
    if (sv.mourned or sv.client.state != .dead) return;
    sv.mourned = true;
    s.unwatch(sv, f);
    for (sv.docs.items) |*e| {
        e.doc.editor.decorations.clear(sv.source);
        e.lsp.deinit(s.gpa);
    }
    sv.docs.clearRetainingCapacity();
    if (s.definition) |d| if (d.server == sv) {
        s.definition = null;
    };
    if (s.hover.server == sv) {
        if (s.hover.text) |t| s.gpa.free(t);
        s.hover = .{};
    }
    if (s.completion.server == sv) s.completion.free();
    const now = f.time_ms;
    var kept: usize = 0;
    for (sv.deaths[0..sv.deaths_len]) |t| if (now - t < death_window_ms) {
        sv.deaths[kept] = t;
        kept += 1;
    };
    sv.deaths_len = kept;
    if (sv.deaths_len < max_deaths) {
        sv.deaths[sv.deaths_len] = now;
        sv.deaths_len += 1;
    }
    if (sv.deaths_len >= max_deaths) {
        log.warn("{s}: stopped {d} times in {d} minutes; not started again until swala restarts", .{ sv.argv[0], max_deaths, death_window_ms / 60_000 });
        sv.gave_up = true;
        return;
    }
    const wait = @min(@as(u32, 1000) << @intCast(sv.deaths_len - 1), max_retry_ms);
    log.info("{s}: stopped; starting again in {d} s", .{ sv.argv[0], wait / 1000 });
    const sources = f.sources orelse return;
    sv.timer = sources.addTimer(wait, false) catch |e| blk: {
        log.warn("{s}: no restart: {t}", .{ sv.argv[0], e });
        break :blk null;
    };
}

fn watch(s: *Servers, sv: *Server, f: *zui.Ui.Frame) void {
    _ = s;
    const sources = f.sources orelse return;
    if (sv.client.state == .dead) return;
    if (sv.watched_from != sv.client.from) {
        sources.watchFd(sv.client.from, .{ .readable = true }) catch |e| log.warn("{s}: its output isn't watched: {t}", .{ sv.argv[0], e });
        sv.watched_from = sv.client.from;
    }
    if (sv.client.wantsWrite()) {
        if (sv.watched_to != sv.client.to) {
            sources.watchFd(sv.client.to, .{ .writable = true }) catch |e| log.warn("{s}: its input isn't watched: {t}", .{ sv.argv[0], e });
            sv.watched_to = sv.client.to;
        }
    } else if (sv.watched_to >= 0) {
        sources.unwatchFd(sv.watched_to);
        sv.watched_to = -1;
    }
}

fn unwatch(s: *Servers, sv: *Server, f: *zui.Ui.Frame) void {
    _ = s;
    if (f.sources) |sources| {
        if (sv.watched_from >= 0) sources.unwatchFd(sv.watched_from);
        if (sv.watched_to >= 0) sources.unwatchFd(sv.watched_to);
    }
    sv.watched_from = -1;
    sv.watched_to = -1;
}

// --- documents

/// Opens `doc` on `sv` once it's ready, else sends its edits and saves.
fn sync(s: *Servers, sv: *Server, doc: *Document) error{OutOfMemory}!void {
    if (sv.client.state != .ready) return;
    // Saved as another file: closed under its old name, opened anew.
    for (sv.docs.items, 0..) |*e, i| if (e.doc == doc and (e.target.ptr != doc.target.ptr or e.target.len != doc.target.len)) {
        try sv.client.didClose(&e.lsp);
        doc.editor.decorations.clear(sv.source);
        e.lsp.deinit(s.gpa);
        _ = sv.docs.swapRemove(i);
        break;
    };
    const e = for (sv.docs.items) |*e| {
        if (e.doc == doc) break e;
    } else blk: {
        try sv.docs.ensureUnusedCapacity(s.gpa, 1);
        const uri = try fileUri(s.gpa, s.root, doc.target);
        sv.docs.appendAssumeCapacity(.{ .doc = doc, .lsp = .{ .uri = uri, .language = sv.language }, .disk = doc.disk, .target = doc.target });
        break :blk &sv.docs.items[sv.docs.items.len - 1];
    };
    const b = &doc.editor.buffer;
    if (e.lsp.mirror == null) {
        if (b.len() > max_file) {
            if (!e.too_big) log.info("{s}: over {d} MiB; not sent to {s}", .{ doc.path, max_file >> 20, sv.argv[0] });
            e.too_big = true;
            return;
        }
        try sv.client.didOpen(&e.lsp, b);
        e.disk = doc.disk;
        return;
    }
    try sv.client.didChange(&e.lsp, b);
    if (!std.meta.eql(e.disk, doc.disk)) {
        e.disk = doc.disk;
        try sv.client.didSave(&e.lsp);
    }
}

fn apply(s: *Servers, sv: *Server, f: *zui.Ui.Frame, h: Client.Heard) error{OutOfMemory}!void {
    switch (h) {
        .ready => {},
        .diagnostics => |d| try diagnose(sv, f.arena, d.uri, d.version, d.items),
        .definition => |d| {
            const asked = s.definition orelse return;
            if (asked.server != sv or asked.id != d.id) return;
            s.definition = null;
            // Only for the text and caret it was asked at.
            if (asked.doc.editor.buffer.log.items.len != asked.ops) return;
            const sel = asked.doc.editor.selectionsOf(Buffer.local) catch return;
            if (sel.caret(&asked.doc.editor.buffer, 0) != asked.at) return;
            const uri = d.uri orelse {
                s.notice = .{ .severity = .info, .text = "No definition found." };
                return;
            };
            var j: Jump = .{ .path = "", .start = 0, .end = 0 };
            const path = zui.portal.open_uri.filePath(uri, &j.buf) orelse {
                s.notice = .{ .severity = .info, .text = "The definition isn't in a file here." };
                return;
            };
            j.path = path;
            // Placed in the file's text: the server's copy if it has it
            // open, else as it is (opened). Only a regular file: a FIFO
            // the server names would hold the open, and the window.
            const regular = if (s.files.dir.statFile(s.files.io, path, .{})) |st| st.kind == .file else |_| false;
            const o = (if (regular) s.files.open(path) else error.NotAFile) catch |e| {
                log.warn("{s}: not opened: {t}", .{ path, e });
                s.notice = .{ .severity = .warning, .text = "The definition's file couldn't be opened." };
                return;
            };
            const text = &o.doc.editor.buffer.text;
            j.start = position.offset(text, d.range.start, sv.client.caps.encoding);
            j.end = @max(j.start, position.offset(text, d.range.end, sv.client.caps.encoding));
            s.jump = j;
            s.jump.?.path = s.jump.?.buf[0..path.len];
        },
        .completion => |cv| {
            const c = &s.completion;
            if (c.server != sv or c.id != cv.id) return;
            const doc = c.doc.?;
            const found = s.entryOf(doc) orelse return c.free();
            if (found[0] != sv) return c.free();
            const m = &(found[1].lsp.mirror orelse return c.free());
            const b = &doc.editor.buffer;
            const since = found[1].lsp.sent;
            const enc = sv.client.caps.encoding;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const items = try a.alloc(Completion.Item, cv.items.len);
            for (cv.items, items) |it, *out| {
                const extra = try a.alloc(Completion.Edit, it.extra.len);
                for (it.extra, extra) |x, *o| o.* = .{
                    .from = b.follow(position.offset(m, x.range.start, enc), .left, since),
                    .to = b.follow(position.offset(m, x.range.end, enc), .right, since),
                    .text = try a.dupe(u8, x.text),
                };
                out.* = .{
                    .label = try a.dupe(u8, it.label),
                    .kind = it.kind,
                    .detail = try a.dupe(u8, it.detail),
                    .doc = try a.dupe(u8, it.doc),
                    .filter = try a.dupe(u8, it.filter),
                    .sort = try a.dupe(u8, it.sort),
                    .text = try a.dupe(u8, it.text),
                    .snippet = it.snippet,
                    .range = if (it.range) |r| .{
                        .from = b.follow(position.offset(m, r.start, enc), .left, since),
                        .to = b.follow(position.offset(m, r.end, enc), .right, since),
                    } else null,
                    .extra = extra,
                };
            }
            // By the server's order (sortText), then the label.
            std.mem.sort(Completion.Item, items, {}, struct {
                fn lt(_: void, x: Completion.Item, y: Completion.Item) bool {
                    return switch (std.mem.order(u8, x.sort, y.sort)) {
                        .lt => true,
                        .gt => false,
                        .eq => std.mem.order(u8, x.label, y.label) == .lt,
                    };
                }
            }.lt);
            c.id = null;
            c.arena = arena;
            c.items = items;
            c.incomplete = cv.incomplete;
            c.serial +%= 1;
        },
        .hover => |hv| {
            const hs = &s.hover;
            if (hs.server != sv or hs.id != hv.id) return;
            hs.id = null;
            hs.text = try s.gpa.dupe(u8, hv.text);
            if (hv.range) |r| if (s.entryOf(hs.doc.?)) |found| if (found[0] == sv) {
                const m = &(found[1].lsp.mirror orelse return);
                const b = &hs.doc.?.editor.buffer;
                const since = found[1].lsp.sent;
                hs.start = b.follow(position.offset(m, r.start, sv.client.caps.encoding), .right, since);
                hs.end = b.follow(position.offset(m, r.end, sv.client.caps.encoding), .left, since);
            };
            if (hs.keyboard) {
                if (hv.text.len == 0) s.notice = .{ .severity = .info, .text = "Nothing to show here." };
                hs.popup = hv.text.len > 0;
            }
        },
    }
}

/// A publish: the document's decorations of this server replaced.
fn diagnose(sv: *Server, arena: std.mem.Allocator, uri: []const u8, version: ?i64, items: []const Client.Diagnostic) error{OutOfMemory}!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = zui.portal.open_uri.filePath(uri, &buf);
    const e = for (sv.docs.items) |*e| {
        if (std.mem.eql(u8, e.lsp.uri, uri) or (path != null and std.mem.eql(u8, path.?, e.doc.target))) break e;
    } else return; // not open: dropped
    const m = &(e.lsp.mirror orelse return);
    // For text the server had before the last change sent: dropped; the
    // next publish is for the text now.
    if (version) |v| if (v != e.lsp.version) return;
    const b = &e.doc.editor.buffer;
    const since = e.lsp.sent;
    const enc = sv.client.caps.encoding;
    // Every start and end mapped in the text the server has, in order
    // (each line walked once), then moved through edits made since.
    const Place = struct { p: position.Position, i: u32 };
    const places = try arena.alloc(Place, 2 * items.len);
    for (items, 0..) |d, i| {
        places[2 * i] = .{ .p = d.range.start, .i = @intCast(2 * i) };
        places[2 * i + 1] = .{ .p = d.range.end, .i = @intCast(2 * i + 1) };
    }
    std.mem.sort(Place, places, {}, struct {
        fn less(_: void, x: Place, y: Place) bool {
            return x.p.line < y.p.line or (x.p.line == y.p.line and x.p.character < y.p.character);
        }
    }.less);
    const offsets = try arena.alloc(usize, places.len);
    var sw: position.Sweep = .{ .text = m, .enc = enc };
    for (places) |pl| offsets[pl.i] = sw.offset(pl.p);
    const inputs = try arena.alloc(decoration.Input, items.len);
    for (items, inputs, 0..) |d, *in, i| {
        const first = offsets[2 * i];
        const end = @max(first, offsets[2 * i + 1]);
        in.* = .{
            .from = b.follow(first, .right, since),
            .to = b.follow(end, .left, since),
            .tone = switch (d.severity) {
                1 => .@"error",
                2 => .warning,
                3 => .info,
                else => .hint,
            },
            .message = d.message,
        };
        if (in.to < in.from) in.to = in.from;
    }
    e.doc.editor.decorations.set(b, sv.source, inputs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManySources => log.warn("{s}: diagnostics not shown: too many decoration sources", .{e.doc.path}),
    };
}

// --- config

/// A server set for a language.
pub const Set = struct {
    language: []const u8,
    /// The command as set; empty when `binary.path` names the program.
    command: []const []const u8,
    builtin: bool = false,
    settings: ?std.json.Value = null,
    binary: ?Binary = null,
    /// `command[0]` is a plugin's own copy.
    bundled: bool = false,
    /// How to install its program (#212); empty: none given.
    install_hint: []const u8 = "",

    /// The program and its arguments: `binary.path` in the command's
    /// first place, `binary.args` in the rest's.
    pub fn argvLen(set: Set) usize {
        const b = set.binary orelse Binary{};
        return 1 + (if (b.args) |a| a.len else set.command.len -| 1);
    }

    pub fn arg(set: Set, i: usize) []const u8 {
        const b = set.binary orelse Binary{};
        if (i == 0) return b.path orelse set.command[0];
        return if (b.args) |a| a[i - 1] else set.command[i];
    }
};

const Binary = @import("../config.zig").Binary;

/// Where a `binary` came from, as the status bar says it.
fn fromText(b: ?Binary) []const u8 {
    const bin = b orelse return "";
    return switch (bin.from) {
        .shipped => "swala's settings",
        .machine => "the machine's settings",
        .user => "your settings",
        .project => "this folder's settings",
    };
}

fn freeVars(gpa: std.mem.Allocator, vars: []const env_probe.Var) void {
    for (vars) |v| {
        gpa.free(v.name);
        if (v.value) |x| gpa.free(x);
    }
    gpa.free(vars);
}

fn copyVars(gpa: std.mem.Allocator, vars: []const env_probe.Var) error{OutOfMemory}![]const env_probe.Var {
    const out = try gpa.alloc(env_probe.Var, vars.len);
    var n: usize = 0;
    errdefer freeVars(gpa, out[0..n]);
    for (vars) |v| {
        const name = try gpa.dupe(u8, v.name);
        out[n] = .{ .name = name, .value = if (v.value) |x| gpa.dupe(u8, x) catch |e| {
            gpa.free(name);
            return e;
        } else null };
        n += 1;
    }
    return out;
}

const zls: []const []const u8 = &.{"zls"};

/// The server set for `o`: the first in config.json whose `file_types`
/// take its name, or, without `file_types`, whose language is `o`'s;
/// then Zig's zls, unless config.json names "zig" (null turns it off).
pub fn setFor(config: *const Config, o: *const Files.Open) ?Set {
    const base = std.fs.path.basename(o.doc.path);
    for (config.language_servers) |ls| {
        const hit = if (ls.file_types.len > 0) for (ls.file_types) |t| {
            if (patternHits(t, base)) break true;
        } else false else if (o.language) |l| for (l.names) |n| {
            if (std.mem.eql(u8, n, ls.language)) break true;
        } else false else false;
        if (!hit) continue;
        const b = ls.binary orelse return .{ .language = ls.language, .command = ls.command orelse return null, .settings = ls.settings, .bundled = ls.plugin != null and std.fs.path.isAbsolute(ls.command.?[0]), .install_hint = ls.install_hint };
        // A binary alone: Zig's built-in zls run its way, else its path.
        const zig_builtin = ls.command == null and b.path == null and std.mem.eql(u8, ls.language, "zig");
        const command = ls.command orelse if (zig_builtin) zls else if (b.path != null) &.{} else return null;
        return .{ .language = ls.language, .command = command, .settings = ls.settings, .binary = b, .builtin = zig_builtin, .bundled = ls.plugin != null and command.len > 0 and std.fs.path.isAbsolute(command[0]), .install_hint = ls.install_hint };
    }
    for (config.language_servers) |ls| if (std.mem.eql(u8, ls.language, "zig")) return null;
    const l = o.language orelse return null;
    if (!std.mem.eql(u8, l.names[0], "zig")) return null;
    return .{ .language = "zig", .command = zls, .builtin = true };
}

/// As config.json's `file_types`: an extension with its dot (any case),
/// else a whole name.
fn patternHits(pattern: []const u8, base: []const u8) bool {
    if (pattern.len == 0) return false;
    return if (pattern[0] == '.') std.ascii.endsWithIgnoreCase(base, pattern) else std.mem.eql(u8, base, pattern);
}

/// `path` (relative ones from the folder `root`) as a `file://` URI,
/// percent-encoded but for RFC 3986's unreserved characters and `/`.
pub fn fileUri(gpa: std.mem.Allocator, root: []const u8, path: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    const parts: [2][]const u8 = if (std.fs.path.isAbsolute(path)) .{ "", path } else .{ root, path };
    for (parts, 0..) |part, i| {
        if (i == 1 and parts[0].len > 0 and parts[0][parts[0].len - 1] != '/') try out.append(gpa, '/');
        try zui.portal.application.encodePath(gpa, &out, part);
    }
    return out.toOwnedSlice(gpa);
}

/// The real launch: `Client.spawn` with `io`, in the environment
/// `env` gives for `root` with `config`'s `env` (#150), the program
/// found on that environment's PATH.
pub const Spawner = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    env: ?*const env_probe.Env = null,
    config: *const Config,
    root: ?[]const u8 = null,

    pub fn launch(sp: *Spawner) Client.Launch {
        return .{ .ctx = sp, .call = call };
    }

    fn call(ctx: *anyopaque, argv: []const []const u8, tool: ?*Client.Tool) Client.LaunchError!Client.Pipes {
        const sp: *Spawner = @ptrCast(@alignCast(ctx));
        var arena: std.heap.ArenaAllocator = .init(sp.gpa);
        defer arena.deinit();
        var map = if (sp.env) |env| try env.merged(sp.gpa, sp.root, sp.config.env) else std.process.Environ.Map.init(sp.gpa);
        defer map.deinit();
        var plain: Client.Tool = .{};
        const args = tool_path.resolve(arena.allocator(), sp.io, &map, argv, tool orelse &plain, sp.root) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotThere => error.NotThere,
            error.NotFound => error.NotFound,
        };
        return Client.spawn(sp.io, args, if (sp.env != null) &map else null);
    }
};

const testing = std.testing;
const fake = @import("test_server.zig");

/// Servers over files in a temporary folder, a fake server for each
/// launch, frames built by hand with what the fake made ready.
const Rig = struct {
    tmp: std.testing.TmpDir,
    config: Config,
    set: @import("../syntax/highlight.zig").Set,
    files: Files,
    ui: zui.Ui,
    f: fake.Fake,
    s: Servers,
    clock: i64 = 0,
    arena: std.heap.ArenaAllocator,

    fn init(r: *Rig, config: []const u8) !void {
        const gpa = testing.allocator;
        r.tmp = testing.tmpDir(.{});
        r.config = try Config.parse(gpa, config, "config.json");
        r.set = .init(gpa, &@import("../theme.zig").Theme.dark);
        r.files = .{ .gpa = gpa, .io = testing.io, .dir = r.tmp.dir, .wake = .{ .ctx = r, .call = struct {
            fn call(_: *anyopaque) void {}
        }.call }, .config = &r.config, .set = &r.set };
        r.ui = zui.Ui.init(gpa);
        r.f = .init(gpa);
        r.arena = .init(gpa);
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &root_buf)];
        r.s = try .init(gpa, &r.config, &r.files, r.f.launch(), root);
    }

    fn deinit(r: *Rig) void {
        r.s.deinit();
        r.f.deinit();
        r.ui.deinit();
        r.files.deinit();
        r.set.deinit();
        r.config.deinit();
        r.arena.deinit();
        r.tmp.cleanup();
    }

    fn open(r: *Rig, path: []const u8, text: []const u8) !*Files.Open {
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = text });
        return r.files.open(path);
    }

    /// A frame: poll, then flush, the fake's bytes moved before each;
    /// the frame clock `ms` on.
    fn frame(r: *Rig, ms: i64) !void {
        r.clock += ms;
        _ = r.ui.sources.tick(r.clock);
        const heard = try r.ui.sources.take(r.arena.allocator());
        r.f.flush();
        var fr = try r.ui.begin(300, 120, 1);
        fr.time_ms = r.clock;
        fr.sources = &r.ui.sources;
        fr.timers = heard.timers;
        var fds: std.ArrayList(zui.Sources.Fd) = .empty;
        for (r.s.servers.items) |sv| if (sv.watched_from >= 0) try fds.append(r.arena.allocator(), .{ .fd = sv.watched_from, .ready = .{ .readable = true } });
        fr.fds = fds.items;
        try r.s.poll(&fr);
        try r.s.flush(&fr);
        try fr.end();
        _ = try r.f.received(); // the fake reads, so writes never wait
    }

    /// Answers the last `initialize` with `result`; frames on until the
    /// documents are open.
    fn answerInit(r: *Rig, result: []const u8) !void {
        try r.frame(0);
        const init_ = try r.last("initialize");
        try r.f.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ init_.object.get("id").?.integer, result }));
        try r.frame(0);
        try r.frame(0);
    }

    fn log(r: *Rig) []const std.json.Value {
        return r.f.seen.items;
    }

    fn last(r: *Rig, method: []const u8) !std.json.Value {
        var i = r.f.seen.items.len;
        while (i > 0) {
            i -= 1;
            const m = r.f.seen.items[i];
            if (m.object.get("method")) |n| if (std.mem.eql(u8, n.string, method)) return m;
        }
        return error.NotSent;
    }

    fn count(r: *Rig, method: []const u8) usize {
        var n: usize = 0;
        for (r.f.seen.items) |m| if (m.object.get("method")) |x| {
            if (std.mem.eql(u8, x.string, method)) n += 1;
        };
        return n;
    }

    fn send(r: *Rig, comptime fmt: []const u8, args: anytype) !void {
        try r.f.send(try std.fmt.allocPrint(r.arena.allocator(), fmt, args));
        try r.frame(0);
    }
};

const caps = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":true},\"definitionProvider\":true,\"hoverProvider\":true}}";

fn only(d: *const decoration.Decorations, source: []const u8) []const decoration.Item {
    for (d.sets.items) |set| if (std.mem.eql(u8, set.source, source)) return set.items;
    return &.{};
}

test "a Zig file starts zls (built in); didOpen waits for initialized; diagnostics become decorations that follow edits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "const a = 1\nconst b = 2;\n");
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    try testing.expectEqual(0, r.count("textDocument/didOpen")); // not before initialized
    try r.answerInit(caps);
    try testing.expectEqual(1, r.count("textDocument/didOpen"));
    const opened = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object;
    try testing.expectEqualStrings("zig", opened.get("languageId").?.string);
    try testing.expect(std.mem.endsWith(u8, opened.get("uri").?.string, "/a.zig"));
    const uri = opened.get("uri").?.string;
    // Typed before the publish for version 1 comes: it still lands on "1".
    try o.doc.editor.run(0, .{ .insert = .{ .text = "// x\n" } });
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":1,\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":10}},\"end\":{{\"line\":0,\"character\":11}}}},\"severity\":1,\"message\":\"expected ';'\"}}]}}}}", .{uri});
    // Version 1 was current when it was read (the edit goes out in flush).
    var items = only(&o.doc.editor.decorations, "lsp:zig");
    try testing.expectEqual(1, items.len);
    try testing.expectEqual(5 + 10, items[0].start);
    try testing.expectEqual(.@"error", items[0].tone);
    try testing.expectEqualStrings("expected ';'", items[0].message);
    // A publish for an older version is dropped; one with no version is
    // read in the text last sent.
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":1,\"diagnostics\":[]}}}}", .{uri});
    try testing.expectEqual(1, only(&o.doc.editor.decorations, "lsp:zig").len);
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":2,\"character\":6}},\"end\":{{\"line\":2,\"character\":7}}}},\"severity\":2,\"message\":\"unused\"}}]}}}}", .{uri});
    items = only(&o.doc.editor.decorations, "lsp:zig");
    try testing.expectEqual(1, items.len);
    try testing.expectEqual(5 + 12 + 6, items[0].start);
    try testing.expectEqual(.warning, items[0].tone);
    // Another source's decorations stay through all of it.
}

test "Save As: the server closes the old file and opens the new one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps);
    const old = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
    try o.doc.saveAs("b.zig");
    try r.frame(0);
    try testing.expectEqualStrings(old, (try r.last("textDocument/didClose")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string);
    try testing.expect(std.mem.endsWith(u8, (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string, "/b.zig"));
}

test "asked before the server is ready: said it's starting; with none set, said so" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "x\n");
    try r.frame(0);
    try testing.expect(!try r.s.askDefinition(&o.doc, 0));
    try testing.expectEqualStrings("This file's language server is starting; try again in a moment.", r.s.notice.?.text);
    const t = try r.open("a.txt", "x\n");
    try r.frame(0);
    try testing.expect(!try r.s.askDefinition(&t.doc, 0));
    try testing.expectEqualStrings("No language server is set for this file.", r.s.notice.?.text);
}

test "a crash clears the server's decorations and restarts it with back-off; five deaths in three minutes stop it" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "x\n");
    try o.doc.editor.decorations.set(&o.doc.editor.buffer, "agent", &.{.{ .from = 0, .to = 1 }});
    try r.frame(0);
    try r.answerInit(caps);
    const uri = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"message\":\"m\"}}]}}}}", .{uri});
    try testing.expectEqual(1, only(&o.doc.editor.decorations, "lsp:zig").len);
    r.f.closeOut(); // crashed
    try r.frame(0);
    try testing.expectEqual(0, only(&o.doc.editor.decorations, "lsp:zig").len);
    try testing.expectEqual(1, only(&o.doc.editor.decorations, "agent").len);
    try r.frame(999);
    try testing.expectEqual(1, r.f.launches); // not yet
    try r.frame(1);
    try testing.expectEqual(2, r.f.launches);
    try r.answerInit(caps);
    try testing.expectEqual(2, r.count("textDocument/didOpen")); // sent again
    // Four more deaths, each restarted after 2, 4, 8 s: then no more.
    var waits = [_]i64{ 2000, 4000, 8000 };
    for (&waits, 3..) |w, n| {
        r.f.closeOut();
        try r.frame(0);
        try r.frame(w - 1);
        try testing.expectEqual(n - 1, r.f.launches); // not yet
        try r.frame(1);
        try testing.expectEqual(n, r.f.launches);
        try r.answerInit(caps);
    }
    try testing.expectEqual(5, r.f.launches);
    r.f.closeOut();
    try r.frame(0);
    try r.frame(60_000);
    try testing.expectEqual(5, r.f.launches);
}

test "a server gone before it read initialize (EPIPE) is restarted too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    r.f.gone_at_start = true;
    _ = try r.open("a.zig", "x\n");
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    r.f.gone_at_start = false;
    try r.frame(1000);
    try testing.expectEqual(2, r.f.launches);
}

test "a server that runs three minutes starts its count of deaths again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    _ = try r.open("a.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps);
    for (0..6) |_| {
        try r.frame(death_window_ms);
        r.f.closeOut();
        try r.frame(0);
        try r.frame(1000);
        try r.answerInit(caps);
    }
    try testing.expectEqual(7, r.f.launches);
}

test "config: a server for other files by file_types, \"zig\": null turns zls off, a missing binary is a death" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{\"language_servers\":{\"zig\":null,\"rust\":{\"command\":[\"rust-analyzer\"],\"file_types\":[\".rs\"]}}}");
    defer r.deinit();
    _ = try r.open("a.zig", "x");
    try r.frame(0);
    try testing.expectEqual(0, r.f.launches);
    _ = try r.open("m.rs", "fn main() {}");
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    try r.answerInit(caps);
    const td = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object;
    try testing.expectEqualStrings("rust", td.get("languageId").?.string);

    var o: Rig = undefined;
    try o.init("{\"language_servers\":{\"rust\":{\"command\":[\"ra\"],\"file_types\":[\".rs\"],\"settings\":{\"checkOnSave\":true}}}}");
    defer o.deinit();
    _ = try o.open("m.rs", "fn main() {}");
    try o.frame(0);
    const init_ = try o.last("initialize");
    try testing.expect(init_.object.get("params").?.object.get("initializationOptions").?.object.get("checkOnSave").?.bool);

    var m: Rig = undefined;
    try m.init("{\"language_servers\":{\"rust\":{\"command\":[\"nope\"],\"file_types\":[\".rs\"]}}}");
    defer m.deinit();
    m.f.fail = error.NotFound;
    _ = try m.open("m.rs", "x");
    try m.frame(0);
    try m.frame(1000);
    try m.frame(2000);
    try testing.expectEqual(3, m.s.servers.items[0].deaths_len);
    // The built-in zls missing: said once, never tried again.
    var z: Rig = undefined;
    try z.init("{}");
    defer z.deinit();
    z.f.fail = error.NotFound;
    _ = try z.open("a.zig", "x");
    try z.frame(0);
    try z.frame(60_000);
    try testing.expect(z.s.zls_missing and z.s.servers.items[0].gave_up);
}

test "a plugin's server not installed (#212): its install hint said once, not tried again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var m: Rig = undefined;
    try m.init("{\"language_servers\":{\"python\":{\"command\":[\"pyright-langserver\"],\"file_types\":[\".py\"]}}}");
    defer m.deinit();
    const ls = @constCast(m.config.language_servers);
    ls[0].plugin = "python";
    ls[0].install_hint = "npm i -g pyright";
    m.f.fail = error.NotFound;
    _ = try m.open("m.py", "x");
    try m.frame(0);
    const n = m.s.notice orelse return error.TestNoNotice;
    try testing.expect(std.mem.indexOf(u8, n.text, "npm i -g pyright") != null);
    try testing.expect(std.mem.indexOf(u8, n.text, "pyright-langserver") != null);
    try testing.expect(m.s.servers.items[0].gave_up);
    m.s.notice = null;
    try m.frame(1000);
    try m.frame(60_000);
    try testing.expectEqual(null, m.s.notice);
    try testing.expectEqual(0, m.s.servers.items[0].deaths_len);
}

test "restart (#182): servers started under settings no longer in force stop, and start again only as the settings now say" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{ \"language_servers\": { \"zig\": { \"command\": [\"folder-zls\"] } } }");
    defer r.deinit();
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    // The folder's trust taken back: its server off.
    r.config.deinit();
    r.config = try Config.parse(testing.allocator, "{ \"language_servers\": { \"zig\": null } }", "config.json");
    try r.s.restart(&r.ui.sources);
    try testing.expectEqual(0, r.s.servers.items.len);
    try r.frame(60_000);
    try r.frame(60_000);
    try testing.expectEqual(1, r.f.launches);
    try testing.expectEqual(0, r.s.servers.items.len);
}

/// A folder switch (#182) with the servers held or not: the files' servers
/// start from the settings in force after the switch, not before.
fn switchWith(held: bool) !void {
    var r: Rig = undefined;
    try r.init("{ \"language_servers\": { \"zig\": { \"command\": [\"old-zls\"] } } }");
    defer r.deinit();
    r.s.hold = held;
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    try testing.expectEqual(@as(usize, if (held) 0 else 1), r.f.launches);
    // The new folder's settings, then the switch, then its files flushed.
    r.config.deinit();
    r.config = try Config.parse(testing.allocator, "{ \"language_servers\": { \"zig\": { \"command\": [\"new-zls\"] } } }", "config.json");
    try r.s.setRoot(&r.ui.sources, r.s.root);
    try r.frame(0);
    if (held) {
        try testing.expectEqual(0, r.f.launches);
        r.s.release();
    }
    try testing.expectEqual(@as(usize, if (held) 1 else 2), r.f.launches);
    try testing.expectEqual(1, r.s.servers.items.len);
    try testing.expectEqualStrings("new-zls", r.s.servers.items[0].argv[0]);
}

test "a folder switch (#182): a server held, or not, starts with the new folder's settings" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    try switchWith(true);
    try switchWith(false);
}

test "a file over the size limit isn't sent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const big = try testing.allocator.alloc(u8, max_file + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    _ = try r.open("big.zig", big);
    try r.frame(0);
    try r.answerInit(caps);
    try testing.expectEqual(0, r.count("textDocument/didOpen"));
}

test "typed, then asked for the definition in one frame: the change goes first, the position in the new text" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "foo\n");
    try r.frame(0);
    try r.answerInit(caps);
    try o.doc.editor.run(0, .{ .insert = .{ .text = "ab" } }); // "abfoo"
    try o.doc.editor.run(0, .{ .move = .{ .motion = .right } });
    try testing.expect(try r.s.askDefinition(&o.doc, 3));
    try r.frame(0);
    var change: ?usize = null;
    var def: ?usize = null;
    for (r.log(), 0..) |msg, i| if (msg.object.get("method")) |m| {
        if (std.mem.eql(u8, m.string, "textDocument/didChange")) change = i;
        if (std.mem.eql(u8, m.string, "textDocument/definition")) def = i;
    };
    try testing.expect(change.? < def.?);
    try testing.expectEqual(3, (try r.last("textDocument/definition")).object.get("params").?.object.get("position").?.object.get("character").?.integer);
}

test "edited while a definition is pending: no jump, and the request is cancelled" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "foo\n");
    _ = try r.open("b.zig", "pub fn foo() void {}\n");
    try r.frame(0);
    try r.answerInit(caps);
    try testing.expect(try r.s.askDefinition(&o.doc, 0));
    try r.frame(0);
    const id = (try r.last("textDocument/definition")).object.get("id").?.integer;
    try o.doc.editor.run(0, .{ .insert = .{ .text = "x" } });
    try r.frame(0);
    try testing.expectEqual(id, (try r.last("$/cancelRequest")).object.get("params").?.object.get("id").?.integer);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const b_path = root_buf[0..try r.tmp.dir.realPathFile(testing.io, "b.zig", &root_buf)];
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":7}},\"end\":{{\"line\":0,\"character\":10}}}}}}}}", .{ id, b_path });
    try testing.expectEqual(null, r.s.jump);

    // Asked again, answered: a jump to b.zig's "foo".
    try testing.expect(try r.s.askDefinition(&o.doc, 1));
    try r.frame(0);
    const again = (try r.last("textDocument/definition")).object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"targetUri\":\"file://{s}\",\"targetRange\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":20}}}},\"targetSelectionRange\":{{\"start\":{{\"line\":0,\"character\":7}},\"end\":{{\"line\":0,\"character\":10}}}}}}]}}", .{ again, b_path });
    const j = r.s.jump.?;
    try testing.expectEqualStrings(b_path, j.path);
    try testing.expectEqual([2]usize{ 7, 10 }, [2]usize{ j.start, j.end });
    // A place that isn't a file here: said, no jump.
    r.s.jump = null;
    try testing.expect(try r.s.askDefinition(&o.doc, 1));
    try r.frame(0);
    const web = (try r.last("textDocument/definition")).object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"uri\":\"https://example.com/x\",\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":0}}}}}}}}", .{web});
    try testing.expectEqual(null, r.s.jump);
    try testing.expect(r.s.notice != null);
    // A FIFO named by the server: not opened (an open would wait for a
    // writer, the window with it), said.
    if (comptime builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(r.tmp.dir.handle, "fifo", linux.S.IFIFO | 0o600, 0)));
    const fifo = root_buf[0..try r.tmp.dir.realPathFile(testing.io, "fifo", &root_buf)];
    r.s.notice = null;
    try testing.expect(try r.s.askDefinition(&o.doc, 1));
    try r.frame(0);
    const to_fifo = (try r.last("textDocument/definition")).object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"uri\":\"file://{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":0}}}}}}}}", .{ to_fifo, fifo });
    try testing.expectEqual(null, r.s.jump);
    try testing.expectEqualStrings("The definition's file couldn't be opened.", r.s.notice.?.text);
}

test "hover: replies out of order, a newer question makes the older reply unused; the text is for the text asked" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "const abc = 1;\n");
    try r.frame(0);
    try r.answerInit(caps);
    try testing.expect(try r.s.askHover(&o.doc, 7, false));
    try r.frame(0);
    const first = (try r.last("textDocument/hover")).object.get("id").?.integer;
    try testing.expect(try r.s.askHover(&o.doc, 1, false)); // the pointer moved on
    try r.frame(0);
    const second = (try r.last("textDocument/hover")).object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"contents\":\"const\"}}}}", .{second});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"contents\":\"abc: comptime_int\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}}}", .{first});
    try testing.expectEqualStrings("const", r.s.hoverAt(&o.doc, 1).?.text.?);
    try testing.expectEqual(null, r.s.hoverAt(&o.doc, 7));
    try o.doc.editor.run(0, .{ .insert = .{ .text = "x" } });
    try testing.expectEqual(null, r.s.hoverAt(&o.doc, 1)); // edited since
    // With a key: the popup opens once the text is in.
    try r.frame(0);
    try testing.expect(try r.s.askHover(&o.doc, 8, true));
    try r.frame(0);
    const kb = (try r.last("textDocument/hover")).object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"contents\":{{\"kind\":\"markdown\",\"value\":\"```zig\\nconst abc\\n```\"}},\"range\":{{\"start\":{{\"line\":0,\"character\":7}},\"end\":{{\"line\":0,\"character\":10}}}}}}}}", .{kb});
    try testing.expect(r.s.hover.popup);
    try testing.expectEqualStrings("```zig\nconst abc\n```", r.s.hoverAt(&o.doc, 9).?.text.?);
}

test "completion (#226): an older answer unused; ranges follow typing since; triggers" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "std.");
    try r.frame(0);
    try r.answerInit("{\"capabilities\":{\"textDocumentSync\":2,\"completionProvider\":{\"triggerCharacters\":[\".\"]}}}");
    try testing.expectEqualStrings(".", r.s.triggersOf(&o.doc));
    try testing.expect(try r.s.askCompletion(&o.doc, 4, '.'));
    try r.frame(0);
    const first = (try r.last("textDocument/completion")).object.get("id").?.integer;
    try testing.expect(try r.s.askCompletion(&o.doc, 4, null));
    try r.frame(0);
    const second = (try r.last("textDocument/completion")).object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"label\":\"old\"}}]}}", .{first});
    try testing.expectEqual(0, r.s.completion.items.len);
    // Typed on before the answer: its ranges follow.
    try o.doc.editor.buffer.edit(0, &.{.{ .from = 4, .to = 4, .text = "de" }});
    const serial = r.s.completion.serial;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"label\":\"zeta\",\"sortText\":\"2\"}},{{\"label\":\"debug\",\"sortText\":\"1\",\"textEdit\":{{\"range\":{{\"start\":{{\"line\":0,\"character\":4}},\"end\":{{\"line\":0,\"character\":4}}}},\"newText\":\"debug\"}},\"additionalTextEdits\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":0}}}},\"newText\":\"x\"}}]}}]}}", .{second});
    const c = &r.s.completion;
    try testing.expect(c.serial != serial);
    try testing.expectEqual(2, c.items.len);
    try testing.expectEqualStrings("debug", c.items[0].label); // by sortText
    try testing.expectEqual(4, c.items[0].range.?.from);
    try testing.expectEqual(6, c.items[0].range.?.to); // "de" typed since
    try testing.expectEqual(0, c.items[0].extra[0].from);
    // The file closed: the answer goes.
    r.s.forget(&o.doc);
    try testing.expectEqual(0, r.s.completion.items.len);
}

fn diagnoseOnce(gpa: std.mem.Allocator, b: *Buffer, d: *decoration.Decorations) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c: Client = .init(gpa);
    defer c.deinit();
    var doc: Document = undefined;
    doc.editor.buffer = b.*;
    doc.editor.decorations = d.*;
    doc.target = "/p/a.zig";
    doc.path = "a.zig";
    var sv: Server = .{ .language = @constCast("zig"), .argv = &.{}, .builtin = false, .source = @constCast("lsp:zig"), .client = c };
    defer sv.docs.deinit(gpa);
    var mirror = b.snapshot();
    defer mirror.deinit();
    try sv.docs.append(gpa, .{ .doc = &doc, .lsp = .{ .uri = @constCast("file:///p/a.zig"), .language = "zig", .mirror = mirror, .version = 1 }, .disk = undefined, .target = "" });
    var s: Servers = undefined;
    s.gpa = gpa;
    const items = [_]Client.Diagnostic{
        .{ .range = .{ .start = .{ .line = 0, .character = 1 }, .end = .{ .line = 0, .character = 3 } }, .message = "a" },
        .{ .range = .{ .start = .{ .line = 1, .character = 0 }, .end = .{ .line = 9, .character = 9 } }, .severity = 4, .message = "b" },
    };
    defer d.* = doc.editor.decorations;
    try diagnose(&sv, arena.allocator(), "file:///p/a.zig", 1, &items);
}

test "out of memory anywhere while mapping diagnostics: an error, nothing leaked" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var b = try Buffer.init(testing.allocator, 0, "abcd\nef\n");
    defer b.deinit();
    var d: decoration.Decorations = .init(testing.allocator);
    defer d.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, diagnoseOnce, .{ &b, &d });
}

test "a new root (Open Folder): the servers stop, their decorations go, and they start again for the new folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "foo\n");
    try r.frame(0);
    try r.answerInit(caps);
    const uri = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"severity\":1,\"message\":\"x\"}}]}}}}", .{uri});
    try testing.expectEqual(1, only(&o.doc.editor.decorations, "lsp:zig").len);
    try r.s.setRoot(&r.ui.sources, "/elsewhere/project");
    try testing.expectEqual(0, r.s.servers.items.len);
    try testing.expectEqual(0, only(&o.doc.editor.decorations, "lsp:zig").len);
    try testing.expectEqualStrings("/elsewhere/project", r.s.root);
    try r.frame(0);
    try testing.expectEqual(2, r.f.launches);
    const params = (try r.last("initialize")).object.get("params").?.object;
    try testing.expectEqualStrings("file:///elsewhere/project", params.get("rootUri").?.string);
}

test "a file closed (its tab): didClose sent, a definition asked about it dropped, not opened again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "foo\n");
    try r.frame(0);
    try r.answerInit(caps);
    const uri = (try r.last("textDocument/didOpen")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
    try testing.expect(try r.s.askDefinition(&o.doc, 0));
    try r.frame(0);
    r.s.forget(&o.doc);
    try testing.expectEqual(null, r.s.definition);
    r.files.close(o);
    try r.frame(0); // sent as the pipe takes it
    try testing.expectEqualStrings(uri, (try r.last("textDocument/didClose")).object.get("params").?.object.get("textDocument").?.object.get("uri").?.string);
    try testing.expectEqual(1, r.count("textDocument/didOpen"));
    try testing.expectEqual(1, r.count("textDocument/didClose"));
}

test "held while the environment is read (#150): a server starts only once released, then as usual" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    r.s.hold = true;
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    try testing.expectEqual(0, r.f.launches);
    r.s.release();
    try testing.expectEqual(1, r.f.launches);
    try r.answerInit(caps);
    try testing.expectEqual(1, r.count("textDocument/didOpen"));
}

test "a server starts in the merged environment, found on its PATH (#150)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    // A "server" that writes what it was given, then exits.
    var script_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/fake-ls", .data = try std.fmt.bufPrint(&script_buf, "#!/bin/sh\necho \"$FROM_SHELL $FROM_SETTING\" > {s}/out.new && mv {s}/out.new {s}/out\n", .{ dir, dir, dir }) });
    try tmp.dir.setFilePermissions(io, "bin/fake-ls", .executable_file, .{});
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", "/usr/bin:/bin");
    env.login = .init(testing.allocator);
    var path_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    try env.login.?.put("PATH", try std.fmt.bufPrint(&path_buf, "{s}/bin:/usr/bin:/bin", .{dir}));
    try env.login.?.put("FROM_SHELL", "shell");
    var config = try Config.parse(testing.allocator, "{ \"env\": { \"FROM_SETTING\": \"setting\" } }", "test");
    defer config.deinit();
    var sp: Spawner = .{ .io = io, .gpa = testing.allocator, .env = &env, .config = &config };
    const l = sp.launch();
    const p = try l.call(l.ctx, &.{"fake-ls"}, null);
    _ = std.os.linux.close(p.to_server);
    _ = std.os.linux.close(p.from_server);
    var tries: usize = 0;
    const out = while (tries < 2000) : (tries += 1) {
        break tmp.dir.readFileAlloc(io, "out", testing.allocator, .limited(256)) catch {
            try io.sleep(.fromMilliseconds(1), .awake);
            continue;
        };
    } else return error.TestTimeout;
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("shell setting\n", out);
}

test "binary (#151): a folder's laid over your server: its path and arguments run; a path that isn't a program said, not fallen back from" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "rust": { "command": ["rust-analyzer", "--stdio"], "file_types": [".rs"] } } }
    );
    defer r.deinit();
    r.config.kind = .project;
    try r.config.apply(testing.allocator,
        \\{ "language_servers": { "rust": { "binary": { "path": "/opt/ra", "env": { "RA_LOG": "info" } } } } }
    , "folder");
    _ = try r.open("a.rs", "fn main() {}\n");
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    const sv = r.s.servers.items[0];
    try testing.expectEqual(2, sv.argv.len);
    try testing.expectEqualStrings("/opt/ra", sv.argv[0]);
    try testing.expectEqualStrings("--stdio", sv.argv[1]);
    try testing.expect(sv.tool.explicit);
    try testing.expectEqualStrings("RA_LOG", sv.tool.env[0].name);
    try testing.expectEqualStrings("this folder's settings", sv.tool.from);
    try testing.expectEqualStrings("/opt/ra", sv.tool.program());
}

test "binary (#151): a path that isn't a program is said in the window and not started again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "rust": { "command": ["ra"], "file_types": [".rs"], "binary": { "path": "/nope/ra" } } } }
    );
    defer r.deinit();
    r.f.fail = error.NotThere;
    _ = try r.open("a.rs", "fn main() {}\n");
    try r.frame(0);
    const n = r.s.notice.?;
    try testing.expectEqual(.warning, n.severity);
    try testing.expect(std.mem.indexOf(u8, n.text, "/nope/ra") != null);
    try testing.expect(std.mem.indexOf(u8, n.text, "your settings") != null);
    try testing.expect(r.s.servers.items[0].gave_up);
}

test "binary (#151): one for Zig alone runs the built-in zls its way" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "zig": { "binary": { "args": ["--enable-debug-log"] } } } }
    );
    defer r.deinit();
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    const sv = r.s.servers.items[0];
    try testing.expectEqualStrings("zls", sv.argv[0]);
    try testing.expectEqualStrings("--enable-debug-log", sv.argv[1]);
    try testing.expect(sv.builtin);
}

test "binary (#151): the status bar's item: the program run, its state, the layer that set it and its variables" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "rust": { "command": ["ra"], "file_types": [".rs"], "binary": { "path": "/opt/sdk/ra", "env": { "RA_LOG": "info", "OLD": null } } } } }
    );
    defer r.deinit();
    const o = try r.open("a.rs", "fn main() {}\n");
    const plain = try r.open("b.txt", "x\n");
    try r.frame(0);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const shown = (try r.s.shownFor(arena.allocator(), &o.doc)).?;
    try testing.expectEqualStrings("ra", shown.name);
    try testing.expectEqualStrings("rust language server: /opt/sdk/ra, starting, set in your settings; its variables: RA_LOG, OLD (unset)", shown.details);
    try testing.expectEqual(null, try r.s.shownFor(arena.allocator(), &plain.doc));
}
