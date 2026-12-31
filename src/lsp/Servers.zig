// SPDX-License-Identifier: MIT

//! The language servers swala runs (#46): one per language that has a
//! file open and a server set (`language_servers` in config.json, a
//! plugin's; none built in, #612), each a `Client.zig`. Per frame,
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
// always watched, its stdin while output waits, its stderr when there's
// room: `watchIn`).
// Files past `max_file` aren't sent. Diagnostics for files that aren't open are dropped. A
// definition in a file with edits not yet sent is placed in its text as
// it is now. Config changes start servers for languages newly set but
// don't restart running ones.

const Servers = @This();
const std = @import("std");
const env_probe = @import("../env_probe.zig");
const tool_path = @import("../tool_path.zig");
const builtin = @import("builtin");
/// Where swala runs without a piece yet (#615), in its words.
pub const not_here = if (builtin.os.tag == .windows) "on Windows" else "on this system";
/// zui watches fds here, handles on Windows (z-ui#1064), where language
/// servers don't run.
const posix_fds = builtin.os.tag != .windows;
/// Where servers run (#670): Linux on its fds, Windows through zui's
/// `Sources` children.
pub const here = builtin.os.tag == .linux or builtin.os.tag == .windows;
const zui = @import("zui");
const Client = @import("Client.zig");
const position = @import("position.zig");
const Config = @import("../config.zig").Config;
const Files = @import("../files.zig").Files;
const Document = @import("../Document.zig");
const Buffer = @import("../Buffer.zig");
const decoration = @import("../decorations.zig");
const lenses_mod = @import("../lenses.zig");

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
/// Whether "language servers aren't on Windows yet" was said (#615).
said_unsupported: bool = false,
/// Room for a notice's text made here.
notice_buf: [512]u8 = undefined,
/// Where a definition reply goes: the view opens `path` and selects.
jump: ?Jump = null,
/// Programs said not installed this run, by a hash of their name: a
/// restart (a plugin turned on or off, settings changed) doesn't say
/// them again. ponytail: at most 32; past that, said again.
missing_said: [32]u64 = @splat(0),
missing_said_len: u8 = 0,
/// Where swala's own runtimes go (#259): `<data>/swala/runtimes`; none
/// in tests that don't say.
runtimes: ?[]const u8 = null,
/// swala's own Node build for this system (`runtime.node`; a test's
/// own in tests): what the download bar fetches and checks.
node_download: ?@import("download.zig").Download = runtime_.node,
/// swala's own Java for this system (#604: `runtime.java()`, by the libc
/// main found before `init`; a test's own in tests).
java_download: ?@import("download.zig").Download = null,
/// The Output panel's store (#361): each server's stderr goes to its
/// channel (`channelOf`). The app's; none in most tests.
output: ?*output_.Output = null,
/// Whether the folder open is trusted (#152; the app's): JSON schemas
/// come from the web only then (#505).
trusted: bool = false,
/// Where schemas fetched from the web are kept (#505,
/// `<cache>/swala/schemas`); null: none kept.
schema_cache: ?[]const u8 = null,
/// swala's installed folders a `file:` schema may be in besides the
/// folder (#505: the plugins' folders).
schema_share: []const []const u8 = &.{},
/// `${storage}`'s parent (#633): `<state>/swala/storage`; a plugin
/// server's own folder is `<storage>/<plugin>/<hash of the folder>`.
/// Set by main; null: `${storage}` left as it is.
storage: ?[]const u8 = null,
/// How a schema is fetched (#505): the frame's `fetch`; a test's own.
fetcher: ?*const fn (*zui.Ui.Frame, zui.net.Request) zui.net.FetchError!u32 = null,
/// Schemas being fetched for servers (#505), answered when they come.
schema_waits: std.ArrayList(SchemaWait) = .empty,
/// The Node found for servers that want one, once per folder (#259).
node: union(enum) { unknown, none, found: []u8 } = .unknown,
/// The Java found for servers that want one, once per folder (#604).
java: union(enum) { unknown, none, found: []u8 } = .unknown,
/// Find references (#261): the request waiting, and the places once in.
refs: Refs = .{},
/// Rename (#261): the range to rename once known, then the edit.
rename: Rename = .{},
/// Code actions (#261): those offered at the caret, then the one chosen.
actions: Actions = .{},
/// Signature help (#262): the question waiting, the answer shown.
signature: Signature = .{},
/// A document's or the workspace's symbols (#262), once in.
symbols: Symbols = .{},
/// The inlay hints asked for (#262): one question at a time, and what
/// it was for (not asked again until that changes).
inlay: ?Asked = null,
inlay_for: ?struct { doc: *Document, ops: usize, from: usize, to: usize } = null,
/// Formatting asked for (#262).
format: ?Asked = null,
/// Code lenses asked for (#570): one question at a time, and the text
/// it was for (not asked again until that changes or a refresh).
lens: ?Asked = null,
lens_for: ?struct { doc: *Document, ops: usize } = null,
/// Lenses being resolved (#570), at most `max_resolving` at once.
resolving: [max_resolving]?Resolve = @splat(null),

pub const Notice = struct { severity: zui.widgets.Severity, text: []const u8 };

/// A place to go: a file (absolute or relative to the working folder)
/// and a range in it.
pub const Jump = struct { path: []const u8, start: usize, end: usize, buf: [std.fs.max_path_bytes]u8 = undefined, peek: bool = false, preview: ?usize = null };

/// Most `codeLens/resolve`s waiting at once (#570).
pub const max_resolving = 8;

/// A lens being resolved: which set (`Lenses.givenOf`) and which lens.
const Resolve = struct { server: *Server, id: u64, doc: *Document, given: u64, index: usize };

const Asked = struct {
    server: *Server,
    id: u64,
    doc: *Document,
    ops: usize,
    at: usize,
    /// Who asked: a formatting's edits go in that author's undo history.
    author: Buffer.Author = Buffer.local,
    /// A definition to peek at (#402), not go to.
    peek: bool = false,
    /// A preview's (#402: Ctrl held over a name): asked at the pointer,
    /// not the caret; nothing said when there's none.
    preview: bool = false,
};

/// A place a references reply names: its file (absolute) and its range
/// in the text the server has, read in `encoding`.
pub const Reference = struct {
    path: []const u8,
    range: Client.Range,
    encoding: position.Encoding,
    /// Its line's text, when the file is open; else empty.
    line_text: []const u8 = "",
};

pub const Refs = struct {
    asked: ?Asked = null,
    /// Owns `places`.
    arena: ?std.heap.ArenaAllocator = null,
    places: []const Reference = &.{},
    /// Counts the answers, so the view sees a new one.
    serial: u64 = 0,

    fn free(r: *Refs) void {
        if (r.arena) |*a| a.deinit();
        r.* = .{ .serial = r.serial };
    }
};

pub const Rename = struct {
    /// `prepareRename` or `rename` waiting.
    asked: ?Asked = null,
    /// What to rename, in the text as it is now: its range and name
    /// (the prompt's to show), once known; `serial` counts them.
    ready: ?struct { doc: *Document, ops: usize, start: usize, end: usize } = null,
    name_buf: [256]u8 = undefined,
    name_len: usize = 0,
    serial: u64 = 0,

    pub fn name(r: *const Rename) []const u8 {
        return r.name_buf[0..r.name_len];
    }
};

pub const Signature = struct {
    asked: ?Asked = null,
    doc: ?*Document = null,
    /// The label shown ("" for none) and its active parameter's bytes.
    label_buf: [1024]u8 = undefined,
    label_len: usize = 0,
    bold: ?[2]usize = null,
    /// Where it was asked.
    at: usize = 0,

    pub fn label(g: *const Signature) []const u8 {
        return g.label_buf[0..g.label_len];
    }

    /// Hidden: Escape, or the text moved on past it.
    pub fn close(g: *Signature) void {
        g.label_len = 0;
        g.doc = null;
    }
};

pub const Symbols = struct {
    asked: ?Asked = null,
    /// The workspace's, for `query`; else `doc`'s.
    workspace: bool = false,
    doc: ?*Document = null,
    /// Owns `list` and the paths.
    arena: ?std.heap.ArenaAllocator = null,
    list: []const Symbol = &.{},
    serial: u64 = 0,
    /// `doc`'s op count when asked: places move with edits since.
    ops: usize = 0,
    /// The answer was an error (#556 review): asked again when the list
    /// is opened again.
    failed: bool = false,

    fn free(y: *Symbols) void {
        if (y.arena) |*a| a.deinit();
        y.* = .{ .serial = y.serial };
    }
};

/// A symbol: its file (absolute; a document symbol's, its document's)
/// and ranges in the server's units.
pub const Symbol = struct {
    name: []const u8,
    detail: []const u8,
    kind: u8,
    depth: u8,
    path: []const u8,
    place: Reference,
    /// The whole symbol's range (#532: breadcrumbs), `place` its name's.
    range: ?Client.Range = null,
};

pub const Actions = struct {
    /// The request for them, or the chosen one's resolve, waiting.
    asked: ?Asked = null,
    /// Owns `list`.
    arena: ?std.heap.ArenaAllocator = null,
    /// The actions offered, in order (each as it came, `raw`).
    list: []const Client.Action = &.{},
    server: ?*Server = null,
    doc: ?*Document = null,
    ops: usize = 0,
    serial: u64 = 0,

    fn free(a: *Actions) void {
        if (a.arena) |*x| x.deinit();
        a.* = .{ .serial = a.serial };
    }
};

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
    /// Plain text, not Markdown (#379 review).
    plain: bool = false,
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
    /// Add-on servers asked too (#403), their answers merged in.
    others: [max_beside]Other = undefined,
    others_len: usize = 0,

    pub const Other = struct { server: *Server, id: ?u64 };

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

    /// Whether any server's answer is still to come.
    pub fn waiting(c: *const Completion) bool {
        if (c.id != null) return true;
        for (c.others[0..c.others_len]) |o| if (o.id != null) return true;
        return false;
    }
};

pub const Server = struct {
    /// The LSP language id; owned.
    language: []u8,
    /// An add-on's name, `<plugin>:<server>` (#403); owned. Null: the
    /// language's own server, the one asked for hover and the rest.
    add_on: ?[]u8 = null,
    /// Owned.
    argv: [][]u8,
    /// How to install its program (#212); owned, empty for none.
    install_hint: []u8 = &.{},
    /// Not installed, its notice waiting for another's to be shown: tried
    /// again by `poll` once it has been.
    say_later: bool = false,
    /// Its plugin's download for this system (#99): `url` and `program`
    /// owned. The program goes to `argv[0]` (`<plugin>/bin/<name>`).
    download: ?Download = null,
    /// Not found, with a download: the window offers it (`offer`);
    /// `declined`: "Not now", for the run.
    wants_download: bool = false,
    declined: bool = false,
    /// Its own copy runs, but its plugin pins another version (#603): the
    /// window offers it, downloaded beside the one running.
    wants_update: bool = false,
    /// Its own copy is there but no Node runs it (#259): the window
    /// offers swala's own (`runtime.node`).
    runtime: ?runtime_.Kind = null,
    wants_runtime: bool = false,
    /// How its program is chosen and run (#151); `env` owned.
    tool: Client.Tool = .{},
    /// Its settings, copied (the config holding them goes on a reload),
    /// sent as `initializationOptions`; owned.
    init_options: ?std.json.Parsed(std.json.Value) = null,
    /// "lsp:<language>": its decorations' source; owned.
    source: []u8,
    /// "inlay:<language>": its inlay hints' (#262); owned.
    inlay_source: []u8,
    /// Its long task in words ("Indexing 40%"), from `$/progress`; the
    /// token it's for.
    progress_buf: [160]u8 = undefined,
    progress_len: usize = 0,
    progress_token: [Client.max_token]u8 = undefined,
    progress_token_len: usize = 0,
    progress_title: [96]u8 = undefined,
    progress_title_len: usize = 0,
    /// Its plugin settings as last given (#268), hashed.
    settings_hash: u64 = 0,
    /// What it was started with (`startHash`, #537): a change restarts it.
    start_hash: u64 = 0,
    /// Takes swala's JSON schemas (#505): `handledSchemaProtocols: []`
    /// and its settings made VS Code's (`jsonSettings`).
    json_schemas: bool = false,
    /// Started with its `untrusted_settings` laid over (#547): its
    /// plugin's own program, beside which the packages they name must be,
    /// whichever program runs; owned.
    untrusted: ?[]u8 = null,
    /// The version folder its settings' packages (`${download:…}`) were
    /// filled from: marked in use with its program's (#606 review: a
    /// `binary.path` elsewhere keeps them all the same); owned.
    packages_in: ?[]u8 = null,
    client: Client,
    docs: std.ArrayList(Entry) = .empty,
    /// The fds watched in `Sources`, to unwatch once they're closed.
    watched_from: i32 = -1,
    /// Its stderr's fd watched (#361), or -1.
    watched_err: i32 = -1,
    watched_to: i32 = -1,
    /// Windows: its stdin watched writable in `Sources` (a watch made
    /// again would put off its retry, so it's made once).
    watching_in: bool = false,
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
    return .{ .gpa = gpa, .config = config, .files = files, .launch = launch, .root = owned, .root_uri = try fileUri(gpa, "/", root), .java_download = runtime_.java() };
}

/// Asks each server to go (at most 500 ms in all), then frees all.
pub fn deinit(s: *Servers) void {
    s.forgetRuntimes();
    const each: u32 = @intCast(500 / @max(1, s.servers.items.len));
    for (s.servers.items) |sv| {
        for (sv.docs.items) |*e| sv.client.didClose(&e.lsp) catch {};
        sv.client.shutdown(each);
        s.freeServer(sv);
    }
    s.servers.deinit(s.gpa);
    for (s.schema_waits.items) |w| w.free(s.gpa);
    s.schema_waits.deinit(s.gpa);
    if (s.hover.text) |t| s.gpa.free(t);
    s.completion.free();
    s.refs.free();
    s.actions.free();
    s.symbols.free();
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
    for (s.servers.items) |sv| s.stopServer(sv, sources, each);
    s.servers.clearRetainingCapacity();
    s.definition = null;
    if (s.hover.text) |t| s.gpa.free(t);
    s.hover = .{};
    s.completion.free();
    s.refs.free(); // the old folder's places
    s.refs.serial +%= 1;
    s.rename.asked = null;
    s.rename.ready = null;
    s.actions.free();
    s.symbols.free();
    s.signature = .{};
    s.inlay = null;
    s.inlay_for = null;
    s.format = null;
    s.forgetRuntimes();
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
    s.drop(null, doc);
}

/// What #261's requests wait for from `sv` or about `doc` given up
/// (the server died, the file closed).
fn drop(s: *Servers, sv: ?*Server, doc: ?*Document) void {
    for ([_]*?Asked{ &s.refs.asked, &s.rename.asked, &s.actions.asked, &s.signature.asked, &s.symbols.asked, &s.inlay, &s.format, &s.lens }) |slot| if (slot.*) |a| {
        if (a.server == sv or a.doc == doc) slot.* = null;
    };
    for (&s.resolving) |*r| if (r.*) |x| if (x.server == sv or x.doc == doc) {
        r.* = null;
    };
    if (s.lens_for) |w| if (w.doc == doc or sv != null) {
        s.lens_for = null;
    };
    if (s.rename.ready) |r| if (r.doc == doc) {
        s.rename.ready = null;
    };
    if ((sv != null and s.actions.server == sv) or (doc != null and s.actions.doc == doc)) s.actions.free();
    if (doc != null and s.signature.doc == doc) s.signature.close();
    if (doc != null and s.symbols.doc == doc) s.symbols.free();
    // A server gone: the lines it was asked for are asked again of the
    // next one (its hints went with its decorations).
    if (s.inlay_for) |w| if (w.doc == doc or sv != null) {
        s.inlay_for = null;
    };
}

/// `doc` closed on `sv` alone: didClose, its decorations there cleared.
fn closeOn(s: *Servers, sv: *Server, doc: *Document) void {
    for (sv.docs.items, 0..) |*e, i| if (e.doc == doc) {
        doc.editor.decorations.clear(sv.source);
        doc.editor.decorations.clear(sv.inlay_source);
        doc.editor.lenses.clear(sv.source);
        if (sv.client.state != .dead) sv.client.didClose(&e.lsp) catch |err| log.info("{s}: didClose not sent: {t}", .{ sv.language, err });
        e.lsp.deinit(s.gpa);
        _ = sv.docs.orderedRemove(i);
        return;
    };
}

/// `sv` stopped: unwatched, its files closed and decorations cleared,
/// shut down within `ms`, freed. Still in `servers`: the caller takes it
/// out.
fn stopServer(s: *Servers, sv: *Server, sources: ?*zui.Sources, ms: u32) void {
    if (sources) |src| {
        if (comptime posix_fds) {
            if (sv.watched_from >= 0) src.unwatchFd(sv.watched_from);
            if (sv.watched_to >= 0) src.unwatchFd(sv.watched_to);
            if (sv.watched_err >= 0) src.unwatchFd(sv.watched_err);
        }
        if (sv.timer) |t| src.removeTimer(t);
    }
    for (sv.docs.items) |*e| {
        e.doc.editor.decorations.clear(sv.source);
        e.doc.editor.decorations.clear(sv.inlay_source);
        e.doc.editor.lenses.clear(sv.source);
        sv.client.didClose(&e.lsp) catch {};
    }
    sv.client.shutdown(ms);
    s.freeServer(sv);
}

fn freeServer(s: *Servers, sv: *Server) void {
    var w: usize = 0;
    while (w < s.schema_waits.items.len) {
        if (s.schema_waits.items[w].sv == sv) s.schema_waits.swapRemove(w).free(s.gpa) else w += 1;
    }
    for (sv.docs.items) |*e| e.lsp.deinit(s.gpa);
    sv.docs.deinit(s.gpa);
    sv.client.deinit();
    freeVars(s.gpa, sv.tool.env);
    for (sv.argv) |a| s.gpa.free(a);
    s.gpa.free(sv.argv);
    if (sv.packages_in) |p| s.gpa.free(p);
    if (sv.init_options) |*o| o.deinit();
    s.gpa.free(sv.language);
    s.gpa.free(sv.source);
    if (sv.add_on) |n| s.gpa.free(n);
    s.gpa.free(sv.inlay_source);
    s.gpa.free(sv.install_hint);
    if (sv.untrusted) |u| s.gpa.free(u);
    if (sv.download) |d| download.free(s.gpa, d);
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
    // A missing server's notice that waited for another's (#600 review).
    for (s.servers.items) |sv| if (sv.say_later and s.notice == null) {
        sv.say_later = false;
        s.start(sv);
    };
    for (f.timers) |t| for (s.servers.items) |sv| if (sv.timer == t) {
        sv.timer = null;
        s.start(sv);
    };
    // Every live server read and written each poll (#670): its watches
    // only wake the window (on Windows zui reads its pipes itself), and a
    // read with nothing there costs one EAGAIN.
    var heard: std.ArrayList(Client.Heard) = .empty;
    for (s.servers.items) |sv| if (sv.client.state != .dead) {
        heard.clearRetainingCapacity();
        try sv.client.readable(f.arena, &heard);
        for (heard.items) |h| try s.apply(sv, f, h);
        if (sv.client.wantsWrite()) sv.client.writable();
    };
    for (f.fetched) |done| for (s.schema_waits.items, 0..) |w, i| if (w.fetch == done.id) {
        var taken = s.schema_waits.swapRemove(i);
        // Listed again when redirected: its room was just freed.
        if (s.fetchedSchema(f, &taken, done.result) catch |e| {
            taken.free(s.gpa);
            return e;
        }) s.schema_waits.appendAssumeCapacity(taken) else taken.free(s.gpa);
        break;
    };
    for (s.servers.items) |sv| s.mourn(sv, f);
    s.takeErrors();
}

/// Each server's stderr, read so far, into its Output channel (#361).
fn takeErrors(s: *Servers) void {
    for (s.servers.items) |sv| {
        sv.client.readErrors();
        if (sv.client.errors.items.len == 0) continue;
        if (s.output) |o| {
            var buf: [output_.max_name]u8 = undefined;
            o.append(channelOf(sv, &buf), sv.client.errors.items);
        }
        sv.client.errors.clearRetainingCapacity();
    }
}

/// A server's Output channel (#361): "<program> (<language>)".
pub fn channelOf(sv: *const Server, buf: *[output_.max_name]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} ({s})", .{ std.fs.path.basename(sv.argv[0]), sv.language }) catch buf[0..];
}

/// After the view builds: new files opened on their servers, the
/// frame's edits and saves sent, pipes watched.
pub fn flush(s: *Servers, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    for (s.files.list.items) |o| {
        if (o.doc.isUntitled()) continue;
        if (try s.serverFor(o)) |sv| try s.sync(sv, &o.doc);
        // Its add-ons beside it (#403), each told of it and its edits.
        var buf: [max_beside]Set = undefined;
        const sets = addOnsFor(s.config, o, &buf);
        for (sets) |set| if (try s.serverOf(set)) |sv| try s.sync(sv, &o.doc);
        // One no longer among them (the add-ons changed): closed there.
        for (s.servers.items) |sv| {
            const name = sv.add_on orelse continue;
            const still = for (sets) |set| {
                if (std.mem.eql(u8, set.language, sv.language) and std.mem.eql(u8, set.add_on.?, name)) break true;
            } else false;
            if (!still) s.closeOn(sv, &o.doc);
        }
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

/// Asks the definition at `at` for Ctrl+hover's preview (#402), the
/// answer a `Jump` with `preview` set to `at`; quietly nothing when no
/// server can answer, or while a definition asked for otherwise waits.
pub fn askPreview(s: *Servers, doc: *Document, at: usize) error{OutOfMemory}!bool {
    if (s.definition != null) return false;
    const sv, const e = s.entryOf(doc) orelse return false;
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.ask(.definition, &e.lsp, at) orelse return false;
    s.definition = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = at, .preview = true };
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
    const c = &s.completion;
    if (c.id) |old| if (c.server) |o| try o.client.cancel(old);
    for (c.others[0..c.others_len]) |o| if (o.id) |old| try o.server.client.cancel(old);
    c.free();
    c.* = .{ .doc = doc, .at = at, .serial = c.serial };
    if (s.entryOf(doc)) |found| {
        const sv, const e = found;
        try sv.client.didChange(&e.lsp, &doc.editor.buffer);
        if (try sv.client.askCompletion(&e.lsp, at, trigger)) |id| {
            c.server = sv;
            c.id = id;
        }
    }
    // Its add-ons' too (#403), merged as they come.
    for (s.servers.items) |sv| {
        if (sv.add_on == null or sv.client.state != .ready or c.others_len == max_beside) continue;
        const e = entryIn(sv, doc) orelse continue;
        try sv.client.didChange(&e.lsp, &doc.editor.buffer);
        const id = try sv.client.askCompletion(&e.lsp, at, trigger) orelse continue;
        c.others[c.others_len] = .{ .server = sv, .id = id };
        c.others_len += 1;
    }
    return c.waiting();
}

/// Asks `doc`'s server where what is at `at` is used (#261); heard in
/// a later `poll` (`refs`). False when no server can (`notice` says why).
pub fn askReferences(s: *Servers, doc: *Document, at: usize) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return s.none(s.whyNot(doc));
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.askReferences(&e.lsp, at) orelse return s.none("This file's language server doesn't find references.");
    s.refs.asked = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = at };
    return true;
}

/// Asks what to rename at `at` (#261): `prepareRename` when the server
/// says before, else the word there at once. Once known it's
/// `rename.ready`, for the prompt.
pub fn askRename(s: *Servers, doc: *Document, at: usize) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return s.none(s.whyNot(doc));
    if (!sv.client.caps.rename) return s.none("This file's language server doesn't rename.");
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    s.rename.ready = null;
    const ops = doc.editor.buffer.log.items.len;
    if (try sv.client.askPrepareRename(&e.lsp, at)) |id| {
        s.rename.asked = .{ .server = sv, .id = id, .doc = doc, .ops = ops, .at = at };
        return true;
    }
    const w = wordAt(&doc.editor.buffer.text, at);
    if (w[0] == w[1]) return s.none("Nothing to rename here.");
    s.setRename(doc, w[0], w[1], null);
    return true;
}

/// Renames what `rename.ready` names to `name`: the server's edit,
/// applied across files once it comes.
pub fn renameTo(s: *Servers, name: []const u8) error{OutOfMemory}!bool {
    const r = s.rename.ready orelse return false;
    s.rename.ready = null;
    if (r.doc.editor.buffer.log.items.len != r.ops) return s.none("The text changed; rename again.");
    const sv, const e = s.entryOf(r.doc) orelse return s.none(s.whyNot(r.doc));
    try sv.client.didChange(&e.lsp, &r.doc.editor.buffer);
    const id = try sv.client.askRename(&e.lsp, r.start, name) orelse return s.none("This file's language server doesn't rename.");
    s.rename.asked = .{ .server = sv, .id = id, .doc = r.doc, .ops = r.doc.editor.buffer.log.items.len, .at = r.start };
    return true;
}

fn setRename(s: *Servers, doc: *Document, from: usize, to: usize, placeholder: ?[]const u8) void {
    const r = &s.rename;
    const b = &doc.editor.buffer;
    const n = @min(to - from, r.name_buf.len);
    var len: usize = 0;
    if (placeholder) |p| {
        len = @min(p.len, r.name_buf.len);
        @memcpy(r.name_buf[0..len], p[0..len]);
    } else {
        len = b.text.copy(from, r.name_buf[0..n]).len;
    }
    while (len > 0 and len < r.name_buf.len and !std.unicode.utf8ValidateSlice(r.name_buf[0..len])) len -= 1;
    r.name_len = len;
    r.ready = .{ .doc = doc, .ops = b.log.items.len, .start = from, .end = to };
    r.serial +%= 1;
}

/// The run of word bytes (letters, digits, `_`, any byte past ASCII)
/// around `at`.
// ponytail: bytes, not Unicode word boundaries; the server's
// `prepareRename` says better where it has one.
fn wordAt(text: *const Buffer.Rope, at: usize) [2]usize {
    const word = struct {
        fn is(ch: u8) bool {
            return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
        }
    }.is;
    var a = @min(at, text.len());
    var b = a;
    while (a > 0 and word(text.byteAt(a - 1))) a -= 1;
    while (b < text.len() and word(text.byteAt(b))) b += 1;
    return .{ a, b };
}

/// Asks for the code actions over `from`..`to` in `doc` (#261), the
/// server's diagnostics there as context; heard in a later `poll`
/// (`actions`).
pub fn askCodeActions(s: *Servers, doc: *Document, from: usize, to: usize) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return s.none(s.whyNot(doc));
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const m = &(e.lsp.mirror orelse return false);
    const enc = sv.client.caps.encoding;
    var diags: std.ArrayList(Client.Diagnostic) = .empty;
    defer diags.deinit(s.gpa);
    for (doc.editor.decorations.sets.items) |set| if (std.mem.eql(u8, set.source, sv.source)) for (set.items) |d| {
        if (d.end < from or d.start > to) continue;
        try diags.append(s.gpa, .{
            .range = .{ .start = position.of(m, d.start, enc), .end = position.of(m, d.end, enc) },
            .severity = switch (d.tone) {
                .@"error" => 1,
                .warning => 2,
                .info => 3,
                else => 4,
            },
            .message = d.message,
        });
    };
    const id = try sv.client.askCodeActions(&e.lsp, from, to, diags.items) orelse return s.none("This file's language server doesn't offer code actions.");
    s.actions.free();
    s.actions.asked = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = from };
    return true;
}

const stale_actions = "The text changed since the actions were offered; ask for them again.";

/// Runs action `k` of those offered: its edit applied, then its
/// command sent; resolved first when it came without either.
pub fn chooseAction(s: *Servers, arena: std.mem.Allocator, k: usize) error{OutOfMemory}!void {
    const sv = s.actions.server orelse return;
    if (k >= s.actions.list.len) return;
    const a = s.actions.list[k];
    if (a.disabled) |why| {
        s.notice = .{ .severity = .info, .text = s.say("Not available: {s}", .{why}) };
        return;
    }
    // Its ranges are for the text the actions were asked about.
    if (s.actions.doc) |d| if (d.editor.buffer.log.items.len != s.actions.ops) {
        s.notice = .{ .severity = .info, .text = stale_actions };
        return;
    };
    if (a.edit == null and a.command == null) if (try sv.client.resolveAction(&a)) |id| {
        s.actions.asked = .{ .server = sv, .id = id, .doc = s.actions.doc.?, .ops = s.actions.ops, .at = 0 };
        return;
    };
    try s.runAction(sv, arena, a);
}

fn runAction(s: *Servers, sv: *Server, arena: std.mem.Allocator, a: Client.Action) error{OutOfMemory}!void {
    if (a.edit) |edit| if (try s.applyEdit(sv, arena, edit)) |why| {
        s.notice = .{ .severity = .warning, .text = why };
        return;
    };
    if (a.command) |cmd| _ = try sv.client.executeCommand(cmd);
}

/// Asks for signature help at `at` in `doc` (#262): `trigger`, the
/// character typed; `again` while one shows. False when no server can
/// (`keyboard`: asked for, said why).
pub fn askSignature(s: *Servers, doc: *Document, at: usize, trigger: ?u8, again: bool, keyboard: bool) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return if (keyboard) s.none(s.whyNot(doc)) else false;
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.askSignature(&e.lsp, at, trigger, again) orelse return if (keyboard) s.none("This file's language server doesn't show signatures.") else false;
    if (s.signature.asked) |old| try old.server.client.cancel(old.id);
    s.signature.asked = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = at };
    return true;
}

/// The characters that ask `doc`'s server for signature help.
pub fn signatureTriggersOf(s: *Servers, doc: *const Document) []const u8 {
    const sv, _ = s.entryOf(doc) orelse return "";
    return sv.client.caps.signatureTriggers();
}

/// Asks for `doc`'s symbols (`workspace` false), or the workspace's
/// matching `query` through `doc`'s server; a newer question cancels
/// the older.
pub fn askSymbols(s: *Servers, doc: *Document, workspace: bool, query: []const u8) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return s.none(s.whyNot(doc));
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = (if (workspace) try sv.client.askWorkspaceSymbols(query) else try sv.client.askSymbols(&e.lsp)) orelse
        return s.none(if (workspace) "This file's language server doesn't search the workspace's symbols." else "This file's language server doesn't list symbols.");
    if (s.symbols.asked) |old| try old.server.client.cancel(old.id);
    s.symbols.asked = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = @intFromBool(workspace) };
    return true;
}

/// Signature help dismissed (Escape, a press outside, the caret moved
/// off): hidden, and a question still waiting cancelled, so its answer
/// doesn't show it again.
pub fn dismissSignature(s: *Servers) error{OutOfMemory}!void {
    if (s.signature.asked) |a| {
        s.signature.asked = null;
        try a.server.client.cancel(a.id);
    }
    s.signature.close();
}

/// Asks for the inlay hints over `from`..`to` in `doc` (the lines
/// shown), unless asked for just that already, or a question waits.
pub fn askInlayHints(s: *Servers, doc: *Document, from: usize, to: usize) error{OutOfMemory}!void {
    const ops = doc.editor.buffer.log.items.len;
    if (s.inlay_for) |w| if (w.doc == doc and w.ops == ops and w.from == from and w.to == to) return;
    if (s.inlay != null) return;
    const sv, const e = s.entryOf(doc) orelse return;
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.askInlayHints(&e.lsp, from, to) orelse return;
    s.inlay = .{ .server = sv, .id = id, .doc = doc, .ops = ops, .at = from };
    s.inlay_for = .{ .doc = doc, .ops = ops, .from = from, .to = to };
}

/// Asks for `doc`'s code lenses (#570), unless asked for this text
/// already or a question waits.
// ponytail: the whole document asked again per text change, one
// question at a time, no rest timer; add one if servers lag.
pub fn askCodeLens(s: *Servers, doc: *Document) error{OutOfMemory}!void {
    const ops = doc.editor.buffer.log.items.len;
    if (s.lens_for) |w| if (w.doc == doc and w.ops == ops) return;
    if (s.lens != null) return;
    const sv, const e = s.entryOf(doc) orelse return;
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.askCodeLens(&e.lsp) orelse return;
    s.lens = .{ .server = sv, .id = id, .doc = doc, .ops = ops, .at = 0 };
    s.lens_for = .{ .doc = doc, .ops = ops };
}

/// Asks the server to fill in `doc`'s lenses not resolved yet whose line
/// starts in `from`..`to` (those in view).
pub fn resolveLenses(s: *Servers, doc: *Document, from: usize, to: usize) error{OutOfMemory}!void {
    const sv, const e = s.entryOf(doc) orelse return;
    if (!sv.client.caps.code_lens_resolve) return;
    const l = &doc.editor.lenses;
    const given = l.givenOf(sv.source) orelse return;
    for (l.of(sv.source), 0..) |lens, i| {
        if (lens.at < from or lens.at > to or lens.command.len > 0 or lens.raw.len == 0) continue;
        const busy = for (s.resolving) |r| {
            if (r) |x| if (x.doc == doc and x.given == given and x.index == i) break true;
        } else false;
        if (busy) continue;
        const slot = for (&s.resolving) |*r| {
            if (r.* == null) break r;
        } else return;
        _ = e;
        const id = try sv.client.resolveCodeLens(lens.raw) orelse return;
        slot.* = .{ .server = sv, .id = id, .doc = doc, .given = given, .index = i };
    }
}

/// Runs lens `index` of `source`'s set in `doc`: its command sent to the
/// server (`workspace/executeCommand`), or `showReferences` as Find
/// References at its place. Null when sent, else why not.
pub fn runLens(s: *Servers, doc: *Document, source: []const u8, index: usize) error{OutOfMemory}!?[]const u8 {
    const lenses = doc.editor.lenses.of(source);
    if (index >= lenses.len) return "No such code lens.";
    const lens = lenses[index];
    if (lens.command.len == 0) return "This lens isn't ready yet.";
    const sv, const e = s.entryOf(doc) orelse return s.whyNot(doc);
    if (!std.mem.eql(u8, sv.source, source)) return "That lens's language server isn't running.";
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const cmd = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), lens.command, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "This lens's command doesn't read.",
    };
    const name = if (cmd == .object) cmd.object.get("command") orelse return "This lens has no command." else return "This lens has no command.";
    if (name != .string or name.string.len == 0) return "This lens has no command.";
    // VS Code's own command (servers send it for reference counts):
    // Find References at the place it names (`[uri, position, locations]`).
    if (std.mem.eql(u8, name.string, "editor.action.showReferences") or std.mem.endsWith(u8, name.string, ".showReferences")) {
        const args = cmd.object.get("arguments") orelse return "This lens doesn't say where.";
        if (args != .array or args.array.items.len < 2) return "This lens doesn't say where.";
        const pos = Client.positionFrom(args.array.items[1]) orelse return "This lens doesn't say where.";
        const m = &(e.lsp.mirror orelse return "This file isn't open on its server yet.");
        const at = doc.editor.buffer.follow(position.offset(m, pos, sv.client.caps.encoding), .right, e.lsp.sent);
        _ = try s.askReferences(doc, at);
        return null;
    }
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    _ = try sv.client.executeCommand(cmd) orelse return "This file's language server can't run commands now.";
    return null;
}

/// Code lenses turned off: none asked, those shown dropped.
pub fn dropLenses(s: *Servers) void {
    for (s.servers.items) |sv| for (sv.docs.items) |*e| e.doc.editor.lenses.clear(sv.source);
    s.lens_for = null;
    s.resolving = @splat(null);
}

/// Inlay hints turned off: none asked, those shown dropped.
pub fn dropInlayHints(s: *Servers) void {
    for (s.servers.items) |sv| for (sv.docs.items) |*e| e.doc.editor.decorations.clear(sv.inlay_source);
    s.inlay_for = null;
}

/// Asks `doc`'s server to format it (`range`: the selection only); its
/// edits applied in one step once in, in `author`'s undo history. False
/// when no server can.
pub fn askFormat(s: *Servers, doc: *Document, range: ?[2]usize, tab_size: u32, spaces: bool, author: Buffer.Author) error{OutOfMemory}!bool {
    const sv, const e = s.entryOf(doc) orelse return s.none(s.whyNot(doc));
    try sv.client.didChange(&e.lsp, &doc.editor.buffer);
    const id = try sv.client.askFormatting(&e.lsp, range, tab_size, spaces) orelse
        return s.none(if (range != null) "This file's language server doesn't format a selection." else "This file's language server doesn't format.");
    s.format = .{ .server = sv, .id = id, .doc = doc, .ops = doc.editor.buffer.log.items.len, .at = 0, .author = author };
    return true;
}

/// The servers' long tasks in words, for the status bar: the first
/// running one's ("zls: Indexing 40%"), or empty.
pub fn progressText(s: *const Servers, buf: []u8) []const u8 {
    for (s.servers.items) |sv| if (sv.progress_len > 0 and sv.client.state != .dead)
        return std.fmt.bufPrint(buf, "{s}: {s}", .{ std.fs.path.basename(sv.argv[0]), sv.progress_buf[0..sv.progress_len] }) catch buf[0..0];
    return "";
}

/// Tells each server whose folder holds them that files changed outside
/// swala (`workspace/didChangeWatchedFiles`): `created`, `changed`,
/// `deleted`, absolute paths.
pub fn filesChanged(s: *Servers, created: []const []const u8, changed: []const []const u8, deleted: []const []const u8) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var events: std.ArrayList(Client.FileEvent) = .empty;
    for ([_][]const []const u8{ created, changed, deleted }, 1..) |list, kind| for (list) |path| {
        if (!under(s.root, path)) continue;
        try events.append(a, .{ .uri = try fileUri(a, "/", path), .type = @intCast(kind) });
    };
    for (s.servers.items) |sv| try sv.client.didChangeWatchedFiles(events.items);
}

/// A server whose program its plugin can download, not declined (#99):
/// the window offers it.
pub fn offer(s: *Servers) ?*Server {
    for (s.servers.items) |sv| if ((sv.wants_download or sv.wants_runtime or sv.wants_update) and !sv.declined) return sv;
    return null;
}

/// The Node that runs servers wanting one (#259): `node` on the merged
/// `PATH` when it's `runtime.min_version` or later, else swala's own when
/// it's there; asked once per folder.
pub fn nodePath(s: *Servers) ?[]const u8 {
    switch (s.node) {
        .found => |p| return p,
        .none => return null,
        .unknown => {},
    }
    s.node = .none;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: ?[]const u8 = if (s.root.len > 0) s.root else null;
    if (@import("../format.zig").program(&buf, s.gpa, s.files.io, s.files.env, root, s.config.env, "node")) |sys| {
        var text: runtime_.VersionText = undefined;
        const m = runtime_.nodeVersion(s.gpa, s.files.io, sys, &text);
        if (runtime_.newEnough(m)) {
            s.node = .{ .found = s.gpa.dupe(u8, sys) catch return null };
            return s.node.found;
        }
        log.info("{s}: Node.js {?f} is older than {s}; not used", .{ sys, m, runtime_.min_text });
    }
    const dir = runtime_.nodeBin(&buf, s.runtimes orelse return null) catch return null;
    var full: [std.fs.max_path_bytes]u8 = undefined;
    const own = std.fmt.bufPrint(&full, "{s}/node", .{dir}) catch return null;
    if (!s.regularFile(own)) return null;
    s.node = .{ .found = s.gpa.dupe(u8, own) catch return null };
    return s.node.found;
}

/// Whether a program named as `sv`'s own copy is on the PATH its
/// servers start with (and `sv` looks there).
fn onPath(s: *Servers, sv: *const Server) bool {
    if (sv.tool.ignore_system_path) return false;
    const e = s.files.env orelse return false;
    const root: ?[]const u8 = if (s.root.len > 0) s.root else null;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var map = e.merged(a, root, s.config.env) catch return false;
    // Its own variables over them, as `tool_path.resolve` lays them when
    // it starts: the PATH looked on is the one it would run with.
    for (sv.tool.env) |v| if (v.value) |val| {
        map.put(v.name, tool_path.fill(a, val, &map, root) catch return false) catch return false;
    } else {
        _ = map.orderedRemove(v.name);
    };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const name = std.fs.path.basename(sv.argv[0]);
    return env_probe.which(&buf, s.files.io, &map, name).ptr != name.ptr;
}

fn forgetNode(s: *Servers) void {
    if (s.node == .found) s.gpa.free(s.node.found);
    s.node = .unknown;
}

/// The runtimes found forgotten: looked for again when next wanted.
pub fn forgetRuntimes(s: *Servers) void {
    s.forgetNode();
    if (s.java == .found) s.gpa.free(s.java.found);
    s.java = .unknown;
}

/// The Java that runs servers wanting one (#604): `$JAVA_HOME/bin/java`
/// (an absolute `JAVA_HOME` in the merged environment, as trusted as its
/// `PATH`), then `java` on the merged `PATH`, each when it's feature
/// release `runtime.java_min` or later, else swala's own when it's
/// there; asked once per folder.
// ponytail: `java --version` on the frame thread, up to twice
// (`runtime.probe_ms` each) the first time a folder wants Java, and a
// config.json change to `env.JAVA_HOME` isn't seen until the folder or
// its trust changes (Node's the same); the env probe's thread is the
// upgrade.
pub fn javaPath(s: *Servers) ?[]const u8 {
    switch (s.java) {
        .found => |p| return p,
        .none => return null,
        .unknown => {},
    }
    s.java = .none;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: ?[]const u8 = if (s.root.len > 0) s.root else null;
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home: ?[]const u8 = home: {
        const e = s.files.env orelse break :home null;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        var map = e.merged(arena.allocator(), root, s.config.env) catch break :home null;
        const h = map.get("JAVA_HOME") orelse break :home null;
        if (!std.fs.path.isAbsolute(h)) break :home null;
        break :home std.fmt.bufPrint(&home_buf, "{s}/bin/java", .{std.mem.trimEnd(u8, h, "/")}) catch null;
    };
    const path = @import("../format.zig").program(&buf, s.gpa, s.files.io, s.files.env, root, s.config.env, "java");
    for ([_]?[]const u8{ home, path }) |c| {
        const sys = c orelse continue;
        if (!s.regularFile(sys)) continue;
        const v = runtime_.javaVersion(s.gpa, s.files.io, sys);
        if (v != null and v.? >= runtime_.java_min) {
            s.java = .{ .found = s.gpa.dupe(u8, sys) catch return null };
            return s.java.found;
        }
        log.info("{s}: Java {?d} is older than {d} or doesn't say; not used", .{ sys, v, runtime_.java_min });
    }
    const dir = runtime_.javaDir(&buf, s.runtimes orelse return null) catch return null;
    var full: [std.fs.max_path_bytes]u8 = undefined;
    const own = std.fmt.bufPrint(&full, "{s}/java", .{dir}) catch return null;
    if (!s.regularFile(own)) return null;
    s.java = .{ .found = s.gpa.dupe(u8, own) catch return null };
    return s.java.found;
}

/// swala's own Node in place (#259): every server waiting for one starts.
/// Returns whether every one of them is running.
pub fn runtimeInstalled(s: *Servers) bool {
    s.forgetRuntimes();
    var all = true;
    for (s.servers.items) |x| if (x.wants_runtime) {
        x.wants_runtime = false;
        x.gave_up = false;
        s.start(x);
        if (x.client.state == .dead and !s.hold) all = false;
    };
    return all;
}

/// "Not now": not offered again this run.
pub fn decline(sv: *Server) void {
    sv.declined = true;
}

/// Its program downloaded and in place: started now. Returns whether
/// `sv` is running (or waiting to start); false: it failed to launch
/// (the log says why), for the window to say apart from the install.
pub fn installed(s: *Servers, sv: *Server) bool {
    // Every server waiting for this program (one program serving
    // several languages, #105) starts with it.
    // Matched by the program the download put in place, the plugin's
    // own (`untrusted`) when set (#568 review): each starts its own.
    for (s.servers.items) |x| if (x == sv or (x.wants_download and std.mem.eql(u8, x.untrusted orelse x.argv[0], sv.untrusted orelse sv.argv[0]))) {
        x.wants_download = false;
        x.gave_up = false;
        s.start(x);
    };
    return sv.client.state != .dead or sv.waiting;
}

/// `sv` and every server waiting for the same program (#603) pointed at
/// `program` (a catalog's build, installed where it wasn't known before).
pub fn pointAt(s: *Servers, sv: *Server, program: []const u8) error{OutOfMemory}!void {
    const was = try s.gpa.dupe(u8, sv.untrusted orelse sv.argv[0]);
    defer s.gpa.free(was);
    for (s.servers.items) |x| if (x == sv or std.mem.eql(u8, x.untrusted orelse x.argv[0], was)) {
        const new = try s.gpa.dupe(u8, program);
        if (x.untrusted) |u| {
            if (std.mem.eql(u8, x.argv[0], u)) {
                const again = try s.gpa.dupe(u8, program);
                s.gpa.free(x.argv[0]);
                x.argv[0] = again;
            }
            s.gpa.free(u);
            x.untrusted = new;
        } else {
            s.gpa.free(x.argv[0]);
            x.argv[0] = new;
        }
    };
}

/// Whether `path` is a regular file: a place a server names is opened
/// only then (a FIFO would hold the open, and the window).
pub fn regularFile(s: *const Servers, path: []const u8) bool {
    return if (s.files.dir.statFile(s.files.io, path, .{})) |st| st.kind == .file else |_| false;
}

/// Whether `doc`'s server offers code actions: the gutter's light bulb.
pub fn offersActions(s: *Servers, doc: *const Document) bool {
    const sv, _ = s.entryOf(doc) orelse return false;
    return sv.client.caps.code_action;
}

/// What `doc`'s server can do, for the menus.
pub fn capsOf(s: *Servers, doc: *const Document) ?Client.Capabilities {
    const sv, _ = s.entryOf(doc) orelse return null;
    return sv.client.caps;
}

/// `place` in `doc` (the file it names, open): its offsets.
pub fn offsetsOf(place: Reference, doc: *const Document) [2]usize {
    const text = &doc.editor.buffer.text;
    const a = position.offset(text, place.range.start, place.encoding);
    return .{ a, @max(a, position.offset(text, place.range.end, place.encoding)) };
}

/// Applies `edit` from `sv` across files (#261): every file's edits
/// placed first (an open file's in the text the server has, moved
/// through edits since; a closed file's opened as it is), then each
/// file changed in one step (one undo), and a file that had no unsaved
/// edits saved when it is in the folder open (one outside, a server's
/// say, is left unsaved for you to look at). Nothing changes when one can't be placed: a stale
/// version, a file that can't be opened, edits that overlap. Null when
/// applied, else why not.
fn applyEdit(s: *Servers, sv: *Server, arena: std.mem.Allocator, edit: Client.WorkspaceEdit) error{OutOfMemory}!?[]const u8 {
    return s.applyEditSaving(sv, arena, edit, true, Buffer.local);
}

/// `applyEdit`; `save` false leaves every file unsaved (formatting).
fn applyEditSaving(s: *Servers, sv: *Server, arena: std.mem.Allocator, edit: Client.WorkspaceEdit, save: bool, author: Buffer.Author) error{OutOfMemory}!?[]const u8 {
    if (edit.unsupported) return "The edit creates, renames or deletes files, or is too big; nothing was changed.";
    const enc = sv.client.caps.encoding;
    const Plan = struct { o: *Files.Open, edits: []Buffer.Edit };
    const plan = try arena.alloc(Plan, edit.files.len);
    for (edit.files, plan, 0..) |fe, *p, i| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = uriPath(fe.uri, &buf) orelse return "The edit names a place that isn't a file here; nothing was changed.";
        const was = s.files.find(path);
        const entry: ?*Entry = if (was) |o| for (sv.docs.items) |*e| {
            if (e.doc == &o.doc and e.lsp.mirror != null) break e;
        } else null else null;
        if (fe.version) |v| if (entry == null or entry.?.lsp.version != v)
            return "The edit is for an older version of a file; nothing was changed.";
        const o = was orelse blk: {
            const regular = if (s.files.dir.statFile(s.files.io, path, .{})) |st| st.kind == .file else |_| false;
            break :blk (if (regular) s.files.open(path) else error.NotAFile) catch |err| {
                log.warn("{s}: not opened to edit: {t}", .{ path, err });
                return "A file the edit changes couldn't be opened; nothing was changed.";
            };
        };
        for (plan[0..i]) |q| if (q.o == o) return "The edit changes a file twice; nothing was changed.";
        const b = &o.doc.editor.buffer;
        const edits = try arena.alloc(Buffer.Edit, fe.edits.len);
        // Every start and end placed in one sweep of the text.
        const ends = try arena.alloc(position.Position, 2 * fe.edits.len);
        for (fe.edits, 0..) |te, k| {
            ends[2 * k] = te.range.start;
            ends[2 * k + 1] = te.range.end;
        }
        const at = try arena.alloc(usize, ends.len);
        try position.offsets(arena, if (entry) |e| &e.lsp.mirror.? else &b.text, ends, enc, at);
        for (fe.edits, edits, 0..) |te, *out, k| {
            const from = at[2 * k];
            const to = @max(from, at[2 * k + 1]);
            out.* = if (entry) |e|
                .{ .from = b.follow(from, .left, e.lsp.sent), .to = b.follow(to, .right, e.lsp.sent), .text = te.text }
            else
                .{ .from = from, .to = to, .text = te.text };
        }
        // In order, those at one place as listed (LSP's rule).
        std.mem.sort(Buffer.Edit, edits, {}, struct {
            fn lt(_: void, x: Buffer.Edit, y: Buffer.Edit) bool {
                return x.from < y.from;
            }
        }.lt);
        if (edits.len > 1) for (edits[1..], 0..) |x, k| if (x.from < edits[k].to) return "The edit's changes overlap; nothing was changed.";
        p.* = .{ .o = o, .edits = edits };
    }
    var unsaved: usize = 0;
    for (plan) |p| {
        const doc = &p.o.doc;
        const clean = !doc.modified();
        doc.editor.buffer.edit(author, p.edits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s}: edit refused: {t}", .{ doc.path, err });
                continue;
            },
        };
        _ = try doc.editor.finder.sync(&doc.editor.buffer);
        // Outside the folder: left for you to look at, auto save too (#637 review).
        if (!under(s.root, doc.target)) p.o.auto_hold = true;
        if (save and clean and !doc.isUntitled() and under(s.root, doc.target)) doc.save() catch |err| {
            log.warn("{s}: edited, not saved: {t}", .{ doc.path, err });
            unsaved += 1;
        };
    }
    if (unsaved > 0) s.notice = .{ .severity = .warning, .text = s.say("Changed; {d} {s} couldn't be saved (see the log).", .{ unsaved, if (unsaved == 1) "file" else "files" }) };
    return null;
}

/// Whether `path` (absolute) is inside the folder `root`.
fn under(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len > root.len and (path[root.len] == '/' or std.mem.endsWith(u8, root, "/"));
}

/// A notice's text made in `notice_buf`.
fn say(s: *Servers, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(&s.notice_buf, fmt, args) catch s.notice_buf[0..];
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
    for (s.servers.items) |sv| if (sv.add_on == null and std.mem.eql(u8, sv.language, set.language)) {
        if (!sv.gave_up and sv.client.state != .dead) return "This file's language server is starting; try again in a moment.";
        break;
    };
    return "This file's language server isn't running.";
}

fn setNone(s: *Servers, text: []const u8) void {
    _ = s.none(text);
}

/// `v` copied into `a` (through JSON text: the frame's arena it came
/// in goes).
fn copyIn(a: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!std.json.Value {
    const text = std.json.Stringify.valueAlloc(a, v, .{}) catch return error.OutOfMemory;
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // it was just written
    };
}

/// Add-on servers asked beside a file's own, at most (#403).
pub const max_beside = 4;

fn sameAddOn(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

/// `doc`'s entry on `sv`, when it has it open.
fn entryIn(sv: *Server, doc: *const Document) ?*Entry {
    for (sv.docs.items) |*e| if (e.doc == doc and e.lsp.mirror != null) return e;
    return null;
}

/// The add-on servers that take `o` (#403), at most `max_beside`, in
/// `buf`: enabled plugins' with `"role": "add-on"`, matched as
/// `setFor` matches.
pub fn addOnsFor(config: *const Config, o: *const Files.Open, buf: *[max_beside]Set) []const Set {
    var n: usize = 0;
    for (config.add_ons) |ls| {
        if (n == buf.len) break;
        if (!takes(ls, o)) continue;
        const command = ls.command orelse continue;
        buf[n] = .{ .language = ls.language, .command = command, .settings = ls.settings, .bundled = command.len > 0 and std.fs.path.isAbsolute(command[0]), .install_hint = ls.install_hint, .download = ls.download, .runtime = ls.runtime, .add_on = ls.add_on_name, .json_schemas = ls.json_schemas, .untrusted_settings = ls.untrusted_settings, .plugin = ls.plugin };
        n += 1;
    }
    return buf[0..n];
}

/// Whether a server set in config.json or by a plugin takes `o`: its
/// `file_types`, else its language.
fn takes(ls: anytype, o: *const Files.Open) bool {
    const base = std.fs.path.basename(o.doc.path);
    return if (ls.file_types.len > 0) for (ls.file_types) |t| {
        if (patternHits(t, base)) break true;
    } else false else if (o.language) |l| for (l.names) |n| {
        if (std.mem.eql(u8, n, ls.language)) break true;
    } else false else false;
}

fn none(s: *Servers, text: []const u8) bool {
    s.notice = .{ .severity = .info, .text = text };
    return false;
}

/// `doc`'s server and its entry there, when the server is ready and
/// has it open.
fn entryOf(s: *Servers, doc: *const Document) ?struct { *Server, *Entry } {
    for (s.servers.items) |sv| {
        if (sv.client.state != .ready or sv.add_on != null) continue;
        for (sv.docs.items) |*e| if (e.doc == doc and e.lsp.mirror != null) return .{ sv, e };
    }
    return null;
}

// --- servers

/// The server for `o`'s language, started if it isn't running and
/// may; null when none is set or allowed.
fn serverFor(s: *Servers, o: *Files.Open) error{OutOfMemory}!?*Server {
    const set = setFor(s.config, o) orelse return null;
    return s.serverOf(set);
}

/// The server `set` names, started if it isn't running and may: the
/// language's own, or an add-on by its name.
fn serverOf(s: *Servers, set: Set) error{OutOfMemory}!?*Server {
    for (s.servers.items) |sv| if (std.mem.eql(u8, sv.language, set.language) and sameAddOn(sv.add_on, set.add_on)) return if (sv.gave_up) null else sv;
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

/// `${storage}` for `set` (#633): its plugin's folder for this
/// project, made; null without a plugin or `storage`, or when it
/// can't be made (warned).
fn storageOf(s: *Servers, buf: []u8, set: Set) ?[]const u8 {
    const base = s.storage orelse return null;
    const id = set.plugin orelse return null;
    // Only for a server that names it: no folder made for the rest.
    const named = for (0..set.argvLen()) |i| {
        if (std.mem.indexOf(u8, set.arg(i), "${storage}") != null) break true;
    } else names(set.settings) or names(set.untrusted_settings);
    if (!named) return null;
    const path = std.fmt.bufPrint(buf, "{s}/{s}/{x:0>16}", .{ base, id, std.hash.Wyhash.hash(0, s.root) }) catch return null;
    std.Io.Dir.cwd().createDirPath(s.files.io, path) catch |e| {
        log.warn("{s}: its storage folder {s} can't be made: {t}", .{ set.language, path, e });
        return null;
    };
    return path;
}

/// Whether a string in `v` holds `${storage}`.
fn names(v: ?std.json.Value) bool {
    return switch (v orelse return false) {
        .string => |t| std.mem.indexOf(u8, t, "${storage}") != null,
        .array => |arr| for (arr.items) |x| {
            if (names(x)) break true;
        } else false,
        .object => |o| for (o.values()) |x| {
            if (names(x)) break true;
        } else false,
        else => false,
    };
}

/// `text` with `${storage}` (when there's one) and each
/// `${download.<name>}` of `vars` filled in; other variables as written.
/// One pass over `text`: what a value holds is put in as written, never
/// read for variables again (#661 review: nested values grew without
/// bound).
fn fillText(a: std.mem.Allocator, text: []const u8, store: ?[]const u8, vars: []const download.Var) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "${")) |at| {
        try out.appendSlice(a, text[i..at]);
        const end = std.mem.indexOfScalarPos(u8, text, at, '}') orelse {
            i = at;
            break;
        };
        const name = text[at + 2 .. end];
        const value: ?[]const u8 = if (std.mem.eql(u8, name, "storage")) store else if (std.mem.startsWith(u8, name, "download.")) for (vars) |x| {
            if (std.mem.eql(u8, x.name, name["download.".len..])) break x.value;
        } else null else null;
        try out.appendSlice(a, value orelse text[at .. end + 1]);
        i = end + 1;
    }
    try out.appendSlice(a, text[@min(i, text.len)..]);
    return out.toOwnedSlice(a);
}

/// `fillText` over every string in `v` (an arena's).
fn fillJson(a: std.mem.Allocator, v: *std.json.Value, store: ?[]const u8, vars: []const download.Var) error{OutOfMemory}!void {
    switch (v.*) {
        .string => |t| if (std.mem.indexOf(u8, t, "${") != null) {
            v.* = .{ .string = try fillText(a, t, store, vars) };
        },
        .array => |*arr| for (arr.items) |*x| try fillJson(a, x, store, vars),
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |e| try fillJson(a, e.value_ptr, store, vars);
        },
        else => {},
    }
}

fn newServer(s: *Servers, set: Set) error{OutOfMemory}!*Server {
    try s.servers.ensureUnusedCapacity(s.gpa, 1);
    const sv = try s.gpa.create(Server);
    errdefer s.gpa.destroy(sv);
    const language = try s.gpa.dupe(u8, set.language);
    errdefer s.gpa.free(language);
    // An add-on's decorations kept apart from the main server's (#403).
    const source = if (set.add_on) |n| try std.fmt.allocPrint(s.gpa, "lsp:{s}:{s}", .{ set.language, n }) else try std.fmt.allocPrint(s.gpa, "lsp:{s}", .{set.language});
    errdefer s.gpa.free(source);
    const inlay_source = if (set.add_on) |n| try std.fmt.allocPrint(s.gpa, "inlay:{s}:{s}", .{ set.language, n }) else try std.fmt.allocPrint(s.gpa, "inlay:{s}", .{set.language});
    errdefer s.gpa.free(inlay_source);
    const add_on = if (set.add_on) |n| try s.gpa.dupe(u8, n) else null;
    errdefer if (add_on) |n| s.gpa.free(n);
    const argv = try s.gpa.alloc([]u8, set.argvLen());
    var n: usize = 0;
    errdefer {
        for (argv[0..n]) |a| s.gpa.free(a);
        s.gpa.free(argv);
    }
    // #633: `${storage}` a plugin server's folder for this project.
    var store_buf: [std.fs.max_path_bytes]u8 = undefined;
    const store = s.storageOf(&store_buf, set);
    // #633: `${download.<name>}` this system's value.
    const dl_vars: []const download.Var = if (set.download) |d| d.vars else &.{};
    for (argv, 0..) |*a, i| {
        a.* = try fillText(s.gpa, set.arg(i), store, dl_vars);
        n += 1;
    }
    const b = set.binary orelse Binary{};
    const vars = try copyVars(s.gpa, b.env);
    errdefer freeVars(s.gpa, vars);
    // #547: in a folder not trusted, what keeps it from the folder's own
    // code laid over its settings.
    var merged_arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer merged_arena.deinit();
    const given = if (!s.trusted) if (set.untrusted_settings) |u| try Config.mergeJson(merged_arena.allocator(), set.settings, u) else set.settings else set.settings;
    var init_options = if (given) |v| try copyValue(s.gpa, v) else null;
    errdefer if (init_options) |*o| o.deinit();
    // #505: it fetches no schema itself, whatever its settings say: it
    // asks swala (`vscode/content`), which keeps to the folder's trust.
    if (set.json_schemas) {
        if (init_options == null) init_options = try copyValue(s.gpa, .{ .object = .empty });
        const o = &init_options.?;
        if (o.value != .object) o.value = .{ .object = .empty };
        try o.value.object.put(o.arena.allocator(), "handledSchemaProtocols", .{ .array = .init(o.arena.allocator()) });
    }
    if (init_options) |*o| try fillJson(o.arena.allocator(), &o.value, store, dl_vars);
    // #359: `${download:<name>}` the folder of a package the download
    // brings, beside the program it puts in place: the command's, never
    // `binary.path`'s (#379 review: the packages stay where it put them).
    var packages_in: ?[]u8 = null;
    errdefer if (packages_in) |p| s.gpa.free(p);
    if (init_options) |*o| if (set.download) |d| if (d.with.len > 0 and set.command.len > 0) {
        const program = set.command[0];
        try download.fillPackages(o.arena.allocator(), &o.value, std.fs.path.dirname(program) orelse ".", std.fs.path.basename(program), d.with);
        if (std.fs.path.isAbsolute(program)) packages_in = try s.gpa.dupe(u8, std.fs.path.dirname(program).?);
    };
    const hint = try s.gpa.dupe(u8, set.install_hint);
    errdefer s.gpa.free(hint);
    const dl: ?Download = if (set.download) |d| try download.copy(s.gpa, d) else null;
    errdefer if (dl) |d| download.free(s.gpa, d);
    sv.* = .{
        .language = language,
        .add_on = add_on,
        .argv = argv,
        .install_hint = hint,
        .download = dl,
        .runtime = set.runtime,
        .init_options = init_options,
        .source = source,
        .inlay_source = inlay_source,
        .json_schemas = set.json_schemas,
        .packages_in = packages_in,
        .client = .init(s.gpa),
        .tool = .{
            .env = vars,
            .explicit = b.path != null,
            // #604 review: a Java server's PATH program of its name (a
            // system's wrapper) takes other arguments: never looked for.
            .ignore_system_path = b.ignore_system_path or set.runtime == .java,
            .bundled = set.bundled,
            .from = fromText(set.binary),
        },
    };
    errdefer sv.client.deinit();
    sv.client.schemas = set.json_schemas;
    if (!s.trusted and set.untrusted_settings != null and set.command.len > 0) sv.untrusted = try s.gpa.dupe(u8, set.command[0]);
    errdefer if (sv.untrusted) |u| s.gpa.free(u);
    sv.start_hash = try startHash(s.gpa, set);
    // Configured before it's listed: a failure leaves nothing behind.
    try s.configure(sv);
    s.servers.appendAssumeCapacity(sv);
    return sv;
}

/// Plugin settings changed (config.json read again, #268): each server
/// whose settings differ is given them, and told when it runs. An
/// add-on no longer set (its plugin off, #403) is stopped.
pub fn reconfigure(s: *Servers, sources: ?*zui.Sources) error{OutOfMemory}!void {
    // #537: a main server's command or settings changed: all start again
    // as they are now (`restart`), each when its files next flush.
    // ponytail: every server restarts for one's change; per server when
    // settings change often.
    for (s.servers.items) |sv| if (sv.add_on == null) {
        const entry = for (s.config.language_servers) |ls| {
            if (std.mem.eql(u8, ls.language, sv.language)) break ls;
        } else null;
        const now = if (entry) |ls| setOf(ls) else null;
        if (now == null or try startHash(s.gpa, now.?) != sv.start_hash) return s.restart(sources);
    };
    var i: usize = 0;
    while (i < s.servers.items.len) {
        const sv = s.servers.items[i];
        const name = sv.add_on orelse {
            i += 1;
            continue;
        };
        const kept = for (s.config.add_ons) |ls| {
            if (std.mem.eql(u8, ls.language, sv.language) and std.mem.eql(u8, ls.add_on_name, name)) break true;
        } else false;
        if (kept) {
            i += 1;
            continue;
        }
        // Not waited for in completion's merged list.
        const c = &s.completion;
        var n: usize = 0;
        for (c.others[0..c.others_len]) |o| if (o.server != sv) {
            c.others[n] = o;
            n += 1;
        };
        c.others_len = n;
        s.stopServer(sv, sources, 200);
        _ = s.servers.orderedRemove(i);
    }
    for (s.servers.items) |sv| try s.configure(sv);
}

/// `sv` given its plugin's settings (#268) when they changed.
fn configure(s: *Servers, sv: *Server) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // An add-on's own entry (#403), never its language's main server's:
    // that one's settings aren't the add-on's to have.
    const ls = if (sv.add_on) |name| for (s.config.add_ons) |ls| {
        if (std.mem.eql(u8, ls.language, sv.language) and std.mem.eql(u8, ls.add_on_name, name)) break ls;
    } else return else for (s.config.language_servers) |ls| {
        if (std.mem.eql(u8, ls.language, sv.language)) break ls;
    } else return;
    const given = try s.config.serverSettings(a, ls);
    const v = if (sv.json_schemas) try jsonSettings(a, given, try s.schemaMap(a, ls)) else given;
    const h = if (v) |x| std.hash.Wyhash.hash(0, try std.json.Stringify.valueAlloc(a, x, .{})) else 0;
    if (h == sv.settings_hash) return;
    try sv.client.configure(v);
    // Only once they're in: a failure tries again next time.
    sv.settings_hash = h;
}

/// `v` copied into an arena of its own: written out and read back
/// (config.zig keeps settings within `max_settings_depth`, so the writer's
/// depth limit isn't reached).
/// Whether a `${download:`, `${download.` or `${storage}` is left in
/// any string of `v` (#547; #633 review: a var the download doesn't give,
/// a storage folder that couldn't be made).
fn unfilled(v: std.json.Value) bool {
    return switch (v) {
        .string => |t| std.mem.indexOf(u8, t, "${download:") != null or std.mem.indexOf(u8, t, "${download.") != null or std.mem.indexOf(u8, t, "${storage}") != null,
        .array => |a| for (a.items) |x| {
            if (unfilled(x)) break true;
        } else false,
        .object => |o| for (o.values()) |x| {
            if (unfilled(x)) break true;
        } else false,
        else => false,
    };
}

fn copyValue(gpa: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!std.json.Parsed(std.json.Value) {
    const text = try std.json.Stringify.valueAlloc(gpa, v, .{});
    defer gpa.free(text);
    return std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable, // the writer's own output
    };
}

/// `sv`'s program moved to its install's `current` version, when that's
/// another one there. ponytail: not with packages (`with`): their
/// settings were filled from the old version's folder; those switch at
/// swala's next start.
fn followCurrent(s: *Servers, sv: *Server) void {
    const prog = sv.argv[0];
    if (!std.fs.path.isAbsolute(prog)) return;
    const ver = std.fs.path.dirname(prog) orelse return;
    const home = std.fs.path.dirname(ver) orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const now = installs.program(&buf, s.files.io, home, std.fs.path.basename(prog), null) catch return;
    if (std.mem.eql(u8, now, prog) or std.mem.endsWith(u8, std.fs.path.dirname(now) orelse "", "/.none")) return;
    if (!s.regularFile(now)) return;
    const copy = s.gpa.dupe(u8, now) catch return;
    s.gpa.free(sv.argv[0]);
    sv.argv[0] = copy;
}

fn start(s: *Servers, sv: *Server) void {
    if (sv.gave_up or sv.client.state != .dead) return;
    if (s.hold) {
        sv.waiting = true;
        return;
    }
    // ponytail: Linux and Windows (#670); macOS wants its own spawn and
    // pipes, which zui's `Sources.spawn` doesn't do there yet.
    if (!here) {
        log.info("{s}: language servers run on Linux and Windows only for now", .{sv.language});
        // #615: said once a run, not only logged.
        if (!s.said_unsupported) {
            s.said_unsupported = true;
            s.notice = .{ .severity = .info, .text = "Language servers aren't " ++ not_here ++ " yet: files open without them." };
        }
        sv.gave_up = true;
        return;
    }
    // #259: its own copy there, a Node to run it: the system's or
    // swala's own; none: the window offers swala's.
    // Only when the copy is what runs: `tool_path.resolve` prefers a
    // binary.path, then a program of its name on PATH.
    sv.tool.node = null;
    sv.tool.java = null;
    // #359: its own copy runs, but a package it brings isn't there (put
    // in before it brought one): offered again, as a whole.
    // #547: in an untrusted folder its settings point at a package it
    // brings (its own TypeScript): there, or it isn't started (else the
    // folder's own would run).
    // #547: fail closed: a `${download:…}` its untrusted settings name
    // that nothing filled (no download, a user's own server) could let it
    // fall back to the folder's own.
    if (sv.untrusted != null) if (sv.init_options) |o| if (unfilled(o.value)) {
        log.warn("{s}: its settings for a folder not trusted name a package swala doesn't have; not started until the folder is trusted", .{sv.language});
        s.notice = .{ .severity = .warning, .text = s.say("The {s} language server isn't started: this folder isn't trusted and swala's own copy of what it runs isn't there.", .{sv.language}) };
        sv.gave_up = true;
        return;
    };
    // #603 (#606 review): a version committed since its command was
    // made (an update beside the one that ran) is what this start runs.
    if (sv.download) |d| if (d.with.len == 0 and sv.untrusted == null and sv.tool.bundled and !sv.tool.explicit) s.followCurrent(sv);
    const own = sv.untrusted orelse sv.argv[0];
    if (sv.download) |d| if (d.with.len > 0 and std.fs.path.isAbsolute(own) and (sv.untrusted != null or sv.tool.bundled and !sv.tool.explicit and s.regularFile(sv.argv[0]) and !s.onPath(sv))) {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        for (d.with) |p| {
            const dir = download.packageDir(&dir_buf, std.fs.path.dirname(own).?, std.fs.path.basename(own), p.name) catch {
                if (sv.untrusted == null) continue;
                sv.gave_up = true;
                return;
            };
            const there = if (s.files.dir.statFile(s.files.io, dir, .{})) |st| st.kind == .directory else |_| false;
            if (!there) {
                log.info("{s}: {s} it brings isn't installed; its plugin can download it", .{ sv.argv[0], p.name });
                sv.wants_download = true;
                sv.gave_up = true;
                return;
            }
        }
    };
    // #604: Java's servers: the copy always (PATH's program of its name
    // takes other options), run by the system's Java or swala's own.
    if (sv.runtime == .java and sv.tool.bundled and !sv.tool.explicit and !s.regularFile(sv.argv[0])) {
        // #604 review: its copy not downloaded yet; never PATH's program.
        if (sv.download != null) {
            log.info("{s}: not downloaded; its plugin can download it", .{sv.argv[0]});
            sv.wants_download = true;
        }
        sv.gave_up = true;
        return;
    } else if (sv.runtime == .java and sv.tool.bundled and !sv.tool.explicit and std.fs.path.isAbsolute(sv.argv[0])) {
        if (s.javaPath()) |j| sv.tool.java = j else if (s.java_download != null and s.runtimes != null) {
            log.info("{s}: no Java {d} or later to run it; swala can download one", .{ sv.argv[0], runtime_.java_min });
            sv.wants_runtime = true;
            sv.gave_up = true;
            return;
        } else {
            s.notice = .{ .severity = .info, .text = s.say("{s} needs Java {d} or later. Install it, or set JAVA_HOME to one.", .{ std.fs.path.basename(sv.argv[0]), runtime_.java_min }) };
            sv.gave_up = true;
            return;
        }
    } else if (sv.runtime == .node and sv.tool.bundled and !sv.tool.explicit and std.fs.path.isAbsolute(sv.argv[0]) and s.regularFile(sv.argv[0]) and !s.onPath(sv)) {
        if (s.nodePath()) |n| sv.tool.node = n else if (s.node_download != null and s.runtimes != null and !runtime_.nodeRunsHere(s.files.io)) {
            // swala's Node is glibc's: on another libc, the system's.
            s.notice = .{ .severity = .info, .text = s.say("{s} needs Node.js {s} or later. Install it: swala's own build doesn't run on this system.", .{ std.fs.path.basename(sv.argv[0]), runtime_.min_text }) };
            sv.gave_up = true;
            return;
        } else if (s.node_download != null and s.runtimes != null) {
            log.info("{s}: no Node.js {s} or later to run it; swala can download one", .{ sv.argv[0], runtime_.min_text });
            sv.wants_runtime = true;
            sv.gave_up = true;
            return;
        }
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
        error.NotFound => if (sv.download != null and sv.tool.bundled) {
            // Its plugin downloads it (#99): the window offers to.
            log.info("{s}: not found; its plugin can download it", .{sv.argv[0]});
            sv.wants_download = true;
            sv.gave_up = true;
            return;
        } else if (sv.install_hint.len > 0) {
            // A plugin's server not installed (#212): how to, said once
            // a run.
            // By the program as configured (#600 review: two plugins'
            // `/a/bin/server` and `/b/bin/server` apart).
            const said = std.hash.Wyhash.hash(0, sv.argv[0]);
            if (std.mem.indexOfScalar(u64, s.missing_said[0..s.missing_said_len], said) != null) {
                sv.gave_up = true;
                return;
            }
            // Another's notice not shown yet: this one tries again next
            // frame (a lookup on PATH, nothing forked) rather than
            // overwriting it.
            if (s.notice != null) {
                sv.say_later = true;
                return;
            }
            sv.gave_up = true;
            if (s.missing_said_len < s.missing_said.len) {
                s.missing_said[s.missing_said_len] = said;
                s.missing_said_len += 1;
            }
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
    if (sv.client.state != .dead) s.noteVersion(sv);
}

/// #603: a downloaded server running from its version folder marks it in
/// use (kept while it runs), and is offered the version its plugin pins
/// when that's another.
/// Whether `dir` is a version folder of an install: its home has a
/// `current` that reads.
fn versionFolder(io: std.Io, dir: []const u8) bool {
    if (!installs.validName(std.fs.path.basename(dir))) return false;
    var home = std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(dir) orelse return false, .{}) catch return false;
    defer home.close(io);
    var cb: [128]u8 = undefined;
    return installs.readCurrent(io, home, &cb) != null;
}

fn noteVersion(s: *Servers, sv: *Server) void {
    const d = sv.download orelse return;
    const io = s.files.io;
    // The packages its settings name, wherever its program is
    // (`binary.path`'s too, #606 review).
    if (sv.packages_in) |p| if (versionFolder(io, p)) installs.markInUseWith(io, p, installs.ownPid(), @import("../syntax/crash.zig").procAlive);
    if (!sv.tool.bundled or !std.fs.path.isAbsolute(sv.argv[0])) return;
    const dir = std.fs.path.dirname(sv.argv[0]) orelse return;
    // A program in a version folder of an install, `current` or not: one
    // another swala moved `current` past still runs here (#606 review).
    if (!versionFolder(io, dir)) return;
    installs.markInUseWith(io, dir, installs.ownPid(), @import("../syntax/crash.zig").procAlive);
    if (d.catalog != null) return;
    var vb: [installs.max_name]u8 = undefined;
    sv.wants_update = !std.mem.eql(u8, std.fs.path.basename(dir), installs.versionName(&vb, d));
}

/// The server for a file, as the status bar shows it (#151).
pub const Shown = struct {
    /// The program's name.
    name: []const u8,
    /// Its path, state, where `binary` was set and its variables.
    details: []const u8,
    /// typescript-language-server's tsserver, "TS 5.9.3" (#537); null
    /// for other servers and until it says.
    ts: ?[]const u8 = null,
    /// Where that tsserver comes from, in words.
    ts_details: []const u8 = "",
};

pub fn shownFor(s: *Servers, arena: std.mem.Allocator, doc: *const Document) error{OutOfMemory}!?Shown {
    const o = for (s.files.list.items) |o| {
        if (&o.doc == doc) break o;
    } else return null;
    const set = setFor(s.config, o) orelse return null;
    const sv = for (s.servers.items) |sv| {
        if (sv.add_on == null and std.mem.eql(u8, sv.language, set.language)) break sv;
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
    var shown: Shown = .{ .name = std.fs.path.basename(program), .details = w.written() };
    if (sv.client.typescriptVersion()) |t| {
        shown.ts = try std.fmt.allocPrint(arena, "TS {s}", .{t[0]});
        shown.ts_details = try std.fmt.allocPrint(arena, "TypeScript {s}: {s}", .{ t[0], switch (t[1]) {
            .workspace => "the project's (node_modules/typescript)",
            .bundled => "swala's",
            .user_setting => if (sv.untrusted != null) "swala's (the folder isn't trusted)" else "tsserver.path in the settings",
            .none => "from the language server",
        } });
    } else if (std.mem.eql(u8, shown.name, "tsc7") or std.mem.eql(u8, shown.name, "tsc") and sv.argv.len > 1 and std.mem.eql(u8, sv.argv[1], "--lsp")) {
        // TypeScript 7's own server says no version: the plugin's
        // `tsc7`, or a `tsc --lsp` (the project's).
        shown.ts = "TS 7";
        shown.ts_details = if (shown.name.len == 4) "TypeScript 7: swala's native tsc" else "TypeScript 7: the project's native tsc";
    }
    return shown;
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
        e.doc.editor.decorations.clear(sv.inlay_source);
        e.doc.editor.lenses.clear(sv.source);
        e.lsp.deinit(s.gpa);
    }
    sv.progress_len = 0;
    sv.docs.clearRetainingCapacity();
    if (s.definition) |d| if (d.server == sv) {
        s.definition = null;
    };
    if (s.hover.server == sv) {
        if (s.hover.text) |t| s.gpa.free(t);
        s.hover = .{};
    }
    if (s.completion.server == sv) s.completion.free();
    for (s.completion.others[0..s.completion.others_len]) |*o| if (o.server == sv) {
        o.id = null;
    };
    s.drop(sv, null);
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
    watchIn(f.sources orelse return, sv);
}

/// Its pipes watched in `sources` (#379 review): stdout always, stdin
/// while output waits, stderr when there's room. zui watches at most
/// `Sources.max_fds`: stdin taking stderr's place when full (stderr is
/// still read each frame, it only wakes no frame then). A watch that
/// failed isn't recorded, so the next frame tries again.
fn watchIn(sources: *zui.Sources, sv: *Server) void {
    if (sv.client.state == .dead) return;
    if (comptime !posix_fds) {
        // zui watches a child's stdout and stderr itself; its stdin only
        // while output waits.
        const c = sv.client.child orelse return;
        const stdin = (sources.pipes(c.process) orelse return).stdin orelse return;
        if (sv.client.wantsWrite() and !sv.watching_in) {
            if (sources.watchFd(stdin, .{ .writable = true })) |_| {
                sv.watching_in = true;
            } else |e| log.warn("{s}: its input isn't watched: {t}", .{ sv.argv[0], e });
        } else if (!sv.client.wantsWrite() and sv.watching_in) {
            sources.unwatchFd(stdin);
            sv.watching_in = false;
        }
        return;
    }
    const from = sv.client.from.fdOf();
    const to = sv.client.to.fdOf();
    const err = sv.client.err.fdOf();
    if (sv.watched_from != from and from >= 0) {
        if (sources.watchFd(from, .{ .readable = true })) |_| {
            sv.watched_from = from;
        } else |e| log.warn("{s}: its output isn't watched: {t}", .{ sv.argv[0], e });
    }
    if (sv.client.wantsWrite()) {
        if (sv.watched_to != to and to >= 0) {
            if (sources.watchFd(to, .{ .writable = true })) |_| {
                sv.watched_to = to;
            } else |e| if (sv.watched_err >= 0) {
                // stderr gives its place to stdin, which can't wait.
                sources.unwatchFd(sv.watched_err);
                sv.watched_err = -1;
                if (sources.watchFd(to, .{ .writable = true })) |_| {
                    sv.watched_to = to;
                } else |e2| log.warn("{s}: its input isn't watched: {t}", .{ sv.argv[0], e2 });
            } else log.warn("{s}: its input isn't watched: {t}", .{ sv.argv[0], e });
        }
    } else if (sv.watched_to >= 0) {
        sources.unwatchFd(sv.watched_to);
        sv.watched_to = -1;
    }
    // Its stderr wakes the window too (#361), when there's room; none:
    // read each frame all the same, quietly tried again later.
    if (sv.watched_err != err and err >= 0 and !sv.client.wantsWrite()) {
        if (sources.watchFd(err, .{ .readable = true })) |_| {
            sv.watched_err = err;
        } else |_| {}
    }
}

fn unwatch(s: *Servers, sv: *Server, f: *zui.Ui.Frame) void {
    _ = s;
    if (comptime posix_fds) if (f.sources) |sources| {
        if (sv.watched_from >= 0) sources.unwatchFd(sv.watched_from);
        if (sv.watched_to >= 0) sources.unwatchFd(sv.watched_to);
        if (sv.watched_err >= 0) sources.unwatchFd(sv.watched_err);
    };
    sv.watched_from = -1;
    sv.watched_to = -1;
    sv.watched_err = -1;
    // Windows: the stdin watch went with its child (`Sources.kill`).
    sv.watching_in = false;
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
        return pull(sv, e);
    }
    try sv.client.didChange(&e.lsp, b);
    if (!std.meta.eql(e.disk, doc.disk)) {
        e.disk = doc.disk;
        try sv.client.didSave(&e.lsp);
    }
    try pull(sv, e);
}

/// Pulled diagnostics (#652): `e`'s asked for the text the server has,
/// once; an ask for an older text cancelled.
fn pull(sv: *Server, e: *Entry) error{OutOfMemory}!void {
    if (!sv.client.caps.diagnostic) return;
    const d = &e.lsp;
    if (d.pulled == d.version) return;
    if (d.pull_id) |old| try sv.client.cancel(old);
    d.pull_id = try sv.client.askDiagnostics(d, d.pull_result);
    d.pulled = d.version;
}

/// A pulled report (#652) for the ask still waiting: a full one's
/// items as the file's diagnostics (as a publish's: the same source, so
/// a server that also pushes isn't shown twice), unchanged keeping them;
/// one for a text changed since dropped, asked again by `pull`.
fn pulled(s: *Servers, sv: *Server, arena: std.mem.Allocator, p: Client.Pulled) error{OutOfMemory}!void {
    const e = for (sv.docs.items) |*e| {
        if (e.lsp.pull_id == p.id) break e;
    } else return;
    const d = &e.lsp;
    d.pull_id = null;
    if (p.refused) {
        if (p.retrigger) d.pulled = -1;
        return;
    }
    if (d.pull_result) |old| s.gpa.free(old);
    d.pull_result = null;
    if (d.pulled != d.version) return;
    if (p.result_id) |rid| d.pull_result = try s.gpa.dupe(u8, rid);
    if (p.full) try diagnose(sv, arena, d.uri, d.version, p.items);
    // Other files' full reports, in the text they have.
    for (p.related) |r| if (r.full) try diagnose(sv, arena, r.uri, null, r.items);
}

/// The most schemas fetched at once for the servers (#505).
pub const max_schema_waits = 64;

/// A schema being fetched for a server's `vscode/content` (#505).
const SchemaWait = struct {
    sv: *Server,
    /// The server's run (`Client.serial`): another run's request isn't
    /// answered.
    serial: u32,
    id: union(enum) { int: i64, text: []u8 },
    uri: []u8,
    fetch: u32,
    /// The cache's copy past `schemas.fresh_s`, answered when fetching fails.
    stale: ?[]u8 = null,
    /// Where a redirect sent it (null: `uri`), and how many it followed.
    at: ?[]u8 = null,
    hops: u8 = 0,
    /// When the whole fetch, redirects and all, is given up (frame time).
    deadline_ms: i64,

    fn idValue(w: *const SchemaWait) std.json.Value {
        return switch (w.id) {
            .int => |n| .{ .integer = n },
            .text => |t| .{ .string = t },
        };
    }

    fn free(w: SchemaWait, gpa: std.mem.Allocator) void {
        if (w.id == .text) gpa.free(w.id.text);
        gpa.free(w.uri);
        if (w.stale) |t| gpa.free(t);
        if (w.at) |t| gpa.free(t);
    }
};

/// What `schemas.decide` is told, the folder and swala's folders as real
/// paths (documents' URIs are their real targets), in `a`.
fn schemaCtx(s: *const Servers, a: std.mem.Allocator) error{OutOfMemory}!schemas.Ctx {
    const real = struct {
        fn of(sv: *const Servers, al: std.mem.Allocator, p: []const u8) error{OutOfMemory}![]const u8 {
            return std.Io.Dir.cwd().realPathFileAlloc(sv.files.io, p, al) catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => p,
            };
        }
    }.of;
    const share = try a.alloc([]const u8, s.schema_share.len);
    for (s.schema_share, share) |p, *o| o.* = try real(s, a, p);
    return .{ .root = try real(s, a, s.root), .trusted = s.trusted, .share = share };
}

fn frameFetch(f: *zui.Ui.Frame, req: zui.net.Request) zui.net.FetchError!u32 {
    return f.fetch(req);
}

// ponytail: a file's or the cache's schema (up to 8 MiB) read on the
// frame, and every answer queued whole; a worker and a byte budget a
// frame if many big schemas stall frames.
// ponytail: the web's addresses aren't checked (loopback, private): a
// trusted folder may reach them, as its servers can; zui's Net would
// need to resolve and connect to the address checked.
/// A schema's content asked for (#505): swala's own, a file in the folder
/// or swala's folders, the web (cached) only in a trusted folder.
fn schemaContent(s: *Servers, sv: *Server, f: *zui.Ui.Frame, id: std.json.Value, uri: []const u8) error{OutOfMemory}!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const ctx = try s.schemaCtx(arena.allocator());
    switch (schemas.decide(&buf, uri, ctx)) {
        .own => |o| {
            const t = try own_schemas.text(s.gpa, o);
            defer s.gpa.free(t);
            try sv.client.answerContent(id, t);
        },
        .file => |p| switch (try schemas.readFile(s.gpa, s.files.io, p, ctx)) {
            .text => |t| {
                defer s.gpa.free(t);
                try sv.client.answerContent(id, t);
            },
            .refused => |why| try sv.client.refuseContent(id, why),
        },
        .refused => |why| try sv.client.refuseContent(id, why),
        .web => {
            // A file from outside the folder rides on no trust of its own:
            // the request doesn't say which file asked.
            if (outsideOpen(sv, ctx.root)) return sv.client.refuseContent(id, outside_why);
            const cache: schemas.Cache = .{ .dir = s.schema_cache };
            const now_s: i64 = @intCast(@divFloor(std.Io.Clock.real.now(s.files.io).nanoseconds, std.time.ns_per_s));
            const got = try cache.read(s.gpa, s.files.io, uri, now_s);
            if (got) |g| if (g.fresh) {
                defer s.gpa.free(g.text);
                return sv.client.answerContent(id, g.text);
            };
            // Owned by the wait once it's listed; until then freed here, once.
            var stale: ?[]u8 = if (got) |g| g.text else null;
            defer if (stale) |t| s.gpa.free(t);
            if (s.schema_waits.items.len >= max_schema_waits)
                return if (stale) |t| sv.client.answerContent(id, t) else sv.client.refuseContent(id, "Too many schemas are being fetched; it's asked again later");
            // Room and copies first: a fetch started is always waited for.
            // Freed by hand, no errdefer (#556 review): a reply failing
            // after the frees below mustn't free them again.
            try s.schema_waits.ensureUnusedCapacity(s.gpa, 1);
            const owned_uri = try s.gpa.dupe(u8, uri);
            const wid: @FieldType(SchemaWait, "id") = if (id == .integer) .{ .int = id.integer } else .{ .text = s.gpa.dupe(u8, id.string) catch |e| {
                s.gpa.free(owned_uri);
                return e;
            } };
            const fid = s.startFetch(f, uri, schema_total_ms) catch |e| {
                s.gpa.free(owned_uri);
                if (wid == .text) s.gpa.free(wid.text);
                if (stale) |t| return sv.client.answerContent(id, t);
                var why: [160]u8 = undefined;
                return sv.client.refuseContent(id, std.fmt.bufPrint(&why, "The schema can't be fetched: {t}", .{e}) catch "The schema can't be fetched");
            };
            s.schema_waits.appendAssumeCapacity(.{ .sv = sv, .serial = sv.client.serial, .id = wid, .uri = owned_uri, .fetch = fid, .stale = stale, .deadline_ms = f.time_ms + schema_total_ms });
            stale = null;
        },
    }
}

/// A schema fetched for `w` (#505): kept and answered, or its stale copy,
/// or refused saying why.
/// A schema fetched from `url`: redirects not followed by Net, so each
/// hop is checked here (`fetchedSchema`).
/// A schema's whole fetch, redirects and all (#556 review: one deadline).
const schema_total_ms = 60_000;

const outside_why = "A file from outside this folder is open: remote schemas aren't fetched while it is";

/// A file open on `sv` outside the folder `root` (real paths): the web's
/// schemas ride on the folder's trust, and the request doesn't say which
/// file asked.
fn outsideOpen(sv: *const Server, root: ?[]const u8) bool {
    for (sv.docs.items) |e| if (!recent.inside(root orelse "", e.target)) return true;
    return false;
}

fn startFetch(s: *Servers, f: *zui.Ui.Frame, url: []const u8, total_ms: u32) zui.net.FetchError!u32 {
    const fetch = s.fetcher orelse frameFetch;
    const headers = [_]zui.net.Header{.{ .name = "Accept", .value = "application/schema+json, application/json" }};
    return fetch(f, .{
        .url = url,
        .headers = &headers,
        .timeouts = .{ .connect_ms = @min(15_000, total_ms), .idle_ms = @min(30_000, total_ms), .total_ms = total_ms },
        .limits = .{ .body_bytes = schemas.max_schema, .redirects = 0 },
    });
}

pub const max_schema_hops = 5;

/// A wait's fetch come back: answered, or (a redirect allowed) fetched
/// again from where it points, `w` then listed again: true.
fn fetchedSchema(s: *Servers, f: *zui.Ui.Frame, w: *SchemaWait, result: zui.net.Error!zui.net.Response) error{OutOfMemory}!bool {
    // Its server still running the same process.
    const live = for (s.servers.items) |x| {
        if (x == w.sv) break x.client.state != .dead and x.client.serial == w.serial;
    } else false;
    if (!live) return false;
    if (!s.trusted) {
        try w.sv.client.refuseContent(w.idValue(), "Remote schemas are fetched only in a trusted folder: trust this folder to have swala fetch it");
        return false;
    }
    // Checked again (#556 review): one may have opened while it waited.
    {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const ctx = try s.schemaCtx(arena.allocator());
        if (outsideOpen(w.sv, ctx.root)) {
            try w.sv.client.refuseContent(w.idValue(), outside_why);
            return false;
        }
    }
    var why_buf: [200]u8 = undefined;
    const why: []const u8 = if (result) |res| blk: {
        if (res.status >= 300 and res.status < 400) if (res.header("location")) |loc| {
            if (w.hops == max_schema_hops) break :blk "The schema's address redirected too many times";
            const left = w.deadline_ms - f.time_ms;
            if (left <= 0) break :blk "The schema took too long to fetch";
            const from = w.at orelse w.uri;
            const next = http.resolveLocation(s.gpa, from, loc) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed => break :blk "The schema's address redirected somewhere that isn't a web address",
            };
            // An https schema never fetched over http: anyone between
            // could have written it.
            if (!http.redirectAllowed(startsIgnoreCase(from, "https:"), next)) {
                s.gpa.free(next);
                break :blk "The schema's https address redirected to http; not taken";
            }
            const fid = s.startFetch(f, next, @intCast(@min(left, schema_total_ms))) catch |e| {
                s.gpa.free(next);
                break :blk std.fmt.bufPrint(&why_buf, "Fetching the schema failed: {t}", .{e}) catch "Fetching the schema failed";
            };
            if (w.at) |t| s.gpa.free(t);
            w.at = next;
            w.hops += 1;
            w.fetch = fid;
            return true;
        };
        if (!res.ok()) break :blk std.fmt.bufPrint(&why_buf, "Fetching the schema failed: HTTP {d}", .{res.status}) catch "Fetching the schema failed";
        (schemas.Cache{ .dir = s.schema_cache }).write(s.files.io, w.uri, res.body);
        try w.sv.client.answerContent(w.idValue(), res.body);
        return false;
    } else |e| std.fmt.bufPrint(&why_buf, "Fetching the schema failed: {t}", .{e}) catch "Fetching the schema failed";
    if (w.stale) |t| try w.sv.client.answerContent(w.idValue(), t) else try w.sv.client.refuseContent(w.idValue(), why);
    return false;
}

fn startsIgnoreCase(t: []const u8, prefix: []const u8) bool {
    return t.len >= prefix.len and std.ascii.eqlIgnoreCase(t[0..prefix.len], prefix);
}

/// swala's own schemas and the files they're for (#505): patterns as VS
/// Code's JSON service reads them (`**/` before each).
const own_associations = [_]struct { own: schemas.Own, files: []const []const u8 }{
    .{ .own = .config, .files = &.{ "swala/config.json", ".swala/config.json" } },
    .{ .own = .keymap, .files = &.{ "swala/keymap.json", ".swala/keymap.json" } },
    .{ .own = .plugin, .files = &.{"swala/plugins/*/plugin.json"} },
    .{ .own = .launch, .files = &.{".swala/launch.json"} },
    .{ .own = .theme, .files = &.{ "swala/themes/*.json", ".swala/themes/*.json" } },
};

/// A JSON server's settings (#505), as VS Code's JSON server reads them
/// from didChangeConfiguration: validation and formatting on, `json.schemas`
/// (globs to URLs) as its `[{ fileMatch, url }]`, then swala's own.
/// The `json.schemas` setting of `ls`'s plugin (#505), for each of its
/// servers that takes schemas (json's and jsonc's): null when it has none.
fn schemaMap(s: *const Servers, a: std.mem.Allocator, ls: @import("../config.zig").LanguageServer) error{OutOfMemory}!?std.json.Value {
    const id = ls.plugin orelse return null;
    for (s.config.enabled) |p| if (std.mem.eql(u8, p.id, id)) {
        for (p.settings.properties) |*st| if (std.mem.eql(u8, st.key, "json.schemas"))
            return try Config.jsonOf(a, s.config.setting(st));
    };
    return null;
}

pub fn jsonSettings(a: std.mem.Allocator, given: ?std.json.Value, map: ?std.json.Value) error{OutOfMemory}!?std.json.Value {
    var root: std.json.ObjectMap = .empty;
    if (given) |g| if (g == .object) {
        var it = g.object.iterator();
        while (it.next()) |e| try root.put(a, e.key_ptr.*, e.value_ptr.*);
    };
    var json: std.json.ObjectMap = .empty;
    const before = if (root.get("json")) |j| j else std.json.Value.null;
    if (before == .object) {
        var it = before.object.iterator();
        while (it.next()) |e| try json.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    // On unless the settings turn them off; their other keys kept.
    inline for (.{ "validate", "format" }) |name| {
        var on: std.json.ObjectMap = .empty;
        if (json.get(name)) |o| if (o == .object) {
            var it = o.object.iterator();
            while (it.next()) |e| try on.put(a, e.key_ptr.*, e.value_ptr.*);
        };
        if (on.get("enable") == null) try on.put(a, "enable", .{ .bool = true });
        try json.put(a, name, .{ .object = on });
    }
    var list: std.json.Array = .init(a);
    if (map) |m| if (m == .object) {
        var it = m.object.iterator();
        while (it.next()) |e| if (e.value_ptr.* == .string) try list.append(try association(a, &.{e.key_ptr.*}, e.value_ptr.string));
    };
    for (own_associations) |o| try list.append(try association(a, o.files, o.own.uri()));
    try json.put(a, "schemas", .{ .array = list });
    try root.put(a, "json", .{ .object = json });
    return .{ .object = root };
}

fn association(a: std.mem.Allocator, files: []const []const u8, url: []const u8) error{OutOfMemory}!std.json.Value {
    var fm: std.json.Array = .init(a);
    for (files) |f| try fm.append(.{ .string = f });
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "fileMatch", .{ .array = fm });
    try o.put(a, "url", .{ .string = url });
    return .{ .object = o };
}

fn apply(s: *Servers, sv: *Server, f: *zui.Ui.Frame, h: Client.Heard) error{OutOfMemory}!void {
    switch (h) {
        .ready => {},
        .code_lens_refresh => s.lens_for = null,
        .pulled => |p| try s.pulled(sv, f.arena, p),
        .diagnostic_refresh => for (sv.docs.items) |*e| {
            e.lsp.pulled = -1;
        },
        .code_lens => |cl| {
            const asked = s.lens orelse return;
            if (asked.server != sv or asked.id != cl.id) return;
            s.lens = null;
            if (s.lens_for == null) return; // turned off meanwhile
            const found = s.entryOf(asked.doc) orelse return;
            if (found[0] != sv) return;
            const m = &(found[1].lsp.mirror orelse return);
            const b = &asked.doc.editor.buffer;
            const since = found[1].lsp.sent;
            const inputs = try f.arena.alloc(lenses_mod.Input, cl.lenses.len);
            var n: usize = 0;
            for (cl.lenses) |lens| {
                const line_at = m.lineStart(lens.line) orelse continue; // past its text
                inputs[n] = .{ .line_start = b.followLineStart(line_at, since), .title = lens.title, .command = lens.command, .raw = lens.raw };
                n += 1;
            }
            for (&s.resolving) |*r| if (r.*) |x| if (x.doc == asked.doc) {
                r.* = null; // for the set this replaces
            };
            asked.doc.editor.lenses.set(b, sv.source, inputs[0..n]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManySources => log.warn("{s}: code lenses not shown: too many sources", .{asked.doc.path}),
            };
        },
        .code_lens_resolved => |cr| {
            const slot = for (&s.resolving) |*r| {
                if (r.*) |x| if (x.server == sv and x.id == cr.id) break r;
            } else return;
            const x = slot.*.?;
            slot.* = null;
            const lens = cr.lens orelse return;
            if (lens.command.len == 0) return;
            try x.doc.editor.lenses.resolve(sv.source, x.given, x.index, lens.title, lens.command);
        },
        .diagnostics => |d| try diagnose(sv, f.arena, d.uri, d.version, d.items),
        .definition => |d| {
            const asked = s.definition orelse return;
            if (asked.server != sv or asked.id != d.id) return;
            s.definition = null;
            // Only for the text and caret it was asked at.
            if (asked.doc.editor.buffer.log.items.len != asked.ops) return;
            if (!asked.preview) {
                const sel = asked.doc.editor.selectionsOf(asked.author) catch return;
                if (sel.caret(&asked.doc.editor.buffer, 0) != asked.at) return;
            }
            const uri = d.uri orelse {
                if (!asked.preview) s.notice = .{ .severity = .info, .text = "No definition found." };
                return;
            };
            var j: Jump = .{ .path = "", .start = 0, .end = 0, .peek = asked.peek, .preview = if (asked.preview) asked.at else null };
            const path = uriPath(uri, &j.buf) orelse {
                if (!asked.preview) s.notice = .{ .severity = .info, .text = "The definition isn't in a file here." };
                return;
            };
            j.path = path;
            // Placed in the file's text: the server's copy if it has it
            // open, else as it is (opened). Only a regular file: a FIFO
            // the server names would hold the open, and the window.
            const regular = if (s.files.dir.statFile(s.files.io, path, .{})) |st| st.kind == .file else |_| false;
            const was_open = s.files.find(path) != null;
            const o = (if (regular) s.files.open(path) else error.NotAFile) catch |e| {
                log.warn("{s}: not opened: {t}", .{ path, e });
                if (!asked.preview) s.notice = .{ .severity = .warning, .text = "The definition's file couldn't be opened." };
                return;
            };
            // A Ctrl+hover's file kept only for its card; a jump or a
            // peek reusing it holds it from then on.
            if (asked.preview) {
                if (!was_open) o.preview_only = true;
            } else o.preview_only = false;
            const text = &o.doc.editor.buffer.text;
            j.start = position.offset(text, d.range.start, sv.client.caps.encoding);
            j.end = @max(j.start, position.offset(text, d.range.end, sv.client.caps.encoding));
            s.jump = j;
            s.jump.?.path = s.jump.?.buf[0..path.len];
        },
        .completion => |cv| {
            const c = &s.completion;
            // The main server's answer, or an add-on's (#403).
            const other = for (c.others[0..c.others_len]) |*o| {
                if (o.server == sv and o.id != null and o.id.? == cv.id) break o;
            } else null;
            if (other == null and (c.server != sv or c.id != cv.id)) return;
            if (other) |o| o.id = null else c.id = null;
            const doc = c.doc orelse return;
            const entry = entryIn(sv, doc) orelse return;
            const m = &(entry.lsp.mirror orelse return);
            const b = &doc.editor.buffer;
            const since = entry.lsp.sent;
            const enc = sv.client.caps.encoding;
            if (c.arena == null) c.arena = .init(s.gpa);
            const a = c.arena.?.allocator();
            const before = c.items.len;
            const items = try a.alloc(Completion.Item, before + cv.items.len);
            @memcpy(items[0..before], c.items);
            for (cv.items, items[before..]) |it, *out| {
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
            // By the server's order (sortText), then the label; a later
            // answer's after those already listed, so the rows the view
            // shows keep their indices (#481 review).
            std.mem.sort(Completion.Item, items[before..], {}, struct {
                fn lt(_: void, x: Completion.Item, y: Completion.Item) bool {
                    return switch (std.mem.order(u8, x.sort, y.sort)) {
                        .lt => true,
                        .gt => false,
                        .eq => std.mem.order(u8, x.label, y.label) == .lt,
                    };
                }
            }.lt);
            c.items = items;
            c.incomplete = c.incomplete or cv.incomplete;
            c.serial +%= 1;
        },
        .references => |rv| {
            const asked = s.refs.asked orelse return;
            if (asked.server != sv or asked.id != rv.id) return;
            s.refs.asked = null;
            // The last answer's places go whatever this one says: they
            // were for another question.
            s.refs.free();
            s.refs.serial +%= 1;
            if (rv.refused) |why| {
                s.notice = .{ .severity = .info, .text = if (why.len > 0) s.say("No references: {s}", .{why}) else "No references found." };
                return;
            }
            if (rv.places.len == 0) {
                s.notice = .{ .severity = .info, .text = "No references found." };
                return;
            }
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            var places: std.ArrayList(Reference) = .empty;
            for (rv.places) |l| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = uriPath(l.uri, &buf) orelse continue;
                var pl: Reference = .{ .path = try a.dupe(u8, path), .range = l.range, .encoding = sv.client.caps.encoding };
                // The line, from an open file's text as the server has it.
                for (sv.docs.items) |*e| if (std.mem.eql(u8, e.doc.target, path)) if (e.lsp.mirror) |*m| {
                    const at = position.offset(m, .{ .line = l.range.start.line, .character = 0 }, .utf8);
                    const end = @min(m.lineEndAt(at), at + 200);
                    pl.line_text = try Client.sanitize(a, std.mem.trim(u8, try m.dupe(a, at, end), " \t\r"));
                };
                try places.append(a, pl);
            }
            // By file, then place.
            std.mem.sort(Reference, places.items, {}, struct {
                fn lt(_: void, x: Reference, y: Reference) bool {
                    return switch (std.mem.order(u8, x.path, y.path)) {
                        .lt => true,
                        .gt => false,
                        .eq => x.range.start.line < y.range.start.line or (x.range.start.line == y.range.start.line and x.range.start.character < y.range.start.character),
                    };
                }
            }.lt);
            s.refs.arena = arena;
            s.refs.places = places.items;
        },
        .prepare_rename => |pr| {
            const asked = s.rename.asked orelse return;
            if (asked.server != sv or asked.id != pr.id) return;
            s.rename.asked = null;
            if (asked.doc.editor.buffer.log.items.len != asked.ops) return;
            if (pr.refused) |why| {
                s.notice = .{ .severity = .info, .text = if (why.len > 0) s.say("Can't rename this: {s}", .{why}) else "Nothing to rename here." };
                return;
            }
            const found = s.entryOf(asked.doc) orelse return;
            const b = &asked.doc.editor.buffer;
            const from, const to = if (pr.range) |r| blk: {
                const m = &(found[1].lsp.mirror orelse return);
                const a = b.follow(position.offset(m, r.start, sv.client.caps.encoding), .right, found[1].lsp.sent);
                break :blk .{ a, @max(a, b.follow(position.offset(m, r.end, sv.client.caps.encoding), .left, found[1].lsp.sent)) };
            } else wordAt(&b.text, asked.at);
            if (from == to) return s.setNone("Nothing to rename here.");
            s.setRename(asked.doc, from, to, pr.placeholder);
        },
        .rename => |rv| {
            const asked = s.rename.asked orelse return;
            if (asked.server != sv or asked.id != rv.id) return;
            s.rename.asked = null;
            // An edit for text since changed would land in the wrong
            // place (a reply needn't name the version it's for).
            if (asked.doc.editor.buffer.log.items.len != asked.ops) {
                s.notice = .{ .severity = .warning, .text = "Not renamed: the file changed while the language server worked. Try again." };
                return;
            }
            const edit = rv.edit orelse {
                const why = rv.refused orelse "";
                s.notice = .{ .severity = .warning, .text = if (why.len > 0) s.say("Not renamed: {s}", .{why}) else "Not renamed: the language server gave no edit." };
                return;
            };
            if (try s.applyEdit(sv, f.arena, edit)) |why| {
                s.notice = .{ .severity = .warning, .text = why };
                return;
            }
            if (s.notice == null) {
                var n: usize = 0;
                for (edit.files) |fe| n += fe.edits.len;
                s.notice = .{ .severity = .info, .text = s.say("Renamed {d} {s} in {d} {s}.", .{ n, if (n == 1) "place" else "places", edit.files.len, if (edit.files.len == 1) "file" else "files" }) };
            }
        },
        .code_actions => |cv| {
            const asked = s.actions.asked orelse return;
            if (asked.server != sv or asked.id != cv.id) return;
            s.actions.asked = null;
            if (asked.doc.editor.buffer.log.items.len != asked.ops) return;
            if (cv.actions.len == 0) {
                s.notice = .{ .severity = .info, .text = "No code actions here." };
                return;
            }
            s.actions.free();
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            // Kept whole (sent back to resolve), read again from a copy.
            const list = try a.alloc(Client.Action, cv.actions.len);
            for (cv.actions, list) |x, *o| o.* = try Client.actionOf(a, try copyIn(a, x.raw)) orelse unreachable;
            s.actions.arena = arena;
            s.actions.list = list;
            s.actions.server = sv;
            s.actions.doc = asked.doc;
            s.actions.ops = asked.ops;
            s.actions.serial +%= 1;
        },
        .resolved => |rv| {
            const asked = s.actions.asked orelse return;
            if (asked.server != sv or asked.id != rv.id) return;
            s.actions.asked = null;
            if (asked.doc.editor.buffer.log.items.len != asked.ops) {
                s.notice = .{ .severity = .info, .text = stale_actions };
                return;
            }
            const a = rv.action orelse {
                s.notice = .{ .severity = .warning, .text = if (rv.refused) |why| s.say("The action failed: {s}", .{why}) else "The action failed." };
                return;
            };
            try s.runAction(sv, f.arena, a);
        },
        .executed => |ev| if (ev.refused) |why| {
            s.notice = .{ .severity = .warning, .text = s.say("The command failed: {s}", .{why}) };
        },
        .signature => |sg| {
            const asked = s.signature.asked orelse return;
            if (asked.server != sv or asked.id != sg.id) return;
            s.signature.asked = null;
            const g = &s.signature;
            if (sg.label.len == 0 or asked.doc.editor.buffer.log.items.len != asked.ops) return g.close();
            const n = @min(sg.label.len, g.label_buf.len);
            @memcpy(g.label_buf[0..n], sg.label[0..n]);
            g.label_len = n;
            g.bold = if (sg.bold) |b| (if (b[1] <= n) b else null) else null;
            g.doc = asked.doc;
            g.at = asked.at;
        },
        .symbols, .workspace_symbols => |sy| {
            const asked = s.symbols.asked orelse return;
            if (asked.server != sv or asked.id != sy.id) return;
            s.symbols.asked = null;
            const workspace = h == .workspace_symbols;
            s.symbols.free();
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const list = try a.alloc(Symbol, sy.list.len);
            var n: usize = 0;
            for (sy.list) |y| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = if (y.uri.len > 0) uriPath(y.uri, &buf) orelse continue else asked.doc.target;
                const p_ = try a.dupe(u8, path);
                list[n] = .{
                    .name = try a.dupe(u8, y.name),
                    .detail = try a.dupe(u8, y.detail),
                    .kind = y.kind,
                    .depth = y.depth,
                    .path = p_,
                    .place = .{ .path = p_, .range = y.selection, .encoding = sv.client.caps.encoding },
                    .range = y.range,
                };
                n += 1;
            }
            s.symbols.arena = arena;
            s.symbols.list = list[0..n];
            s.symbols.workspace = workspace;
            s.symbols.doc = asked.doc;
            s.symbols.ops = asked.ops;
            s.symbols.failed = sy.failed;
            s.symbols.serial +%= 1;
        },
        .inlay_hints => |ih| {
            const asked = s.inlay orelse return;
            if (asked.server != sv or asked.id != ih.id) return;
            s.inlay = null;
            // Turned off while it was asked: dropped.
            if (s.inlay_for == null) return;
            const found = s.entryOf(asked.doc) orelse return;
            if (found[0] != sv) return;
            const m = &(found[1].lsp.mirror orelse return);
            const b = &asked.doc.editor.buffer;
            const since = found[1].lsp.sent;
            const inputs = try f.arena.alloc(decoration.Input, ih.hints.len);
            // Hints come in order: each line walked once.
            var sw: position.Sweep = .{ .text = m, .enc = sv.client.caps.encoding };
            for (ih.hints, inputs) |hint, *in| {
                const at = b.follow(sw.offset(hint.at), .right, since);
                in.* = .{ .from = at, .to = at, .tone = .hint, .hint = hint.label };
            }
            asked.doc.editor.decorations.set(b, sv.inlay_source, inputs) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManySources => log.warn("{s}: inlay hints not shown: too many decoration sources", .{asked.doc.path}),
            };
        },
        .formatted => |fm| {
            const asked = s.format orelse return;
            if (asked.server != sv or asked.id != fm.id) return;
            s.format = null;
            const edits = fm.edits orelse {
                const why = fm.refused orelse "";
                s.notice = .{ .severity = .warning, .text = if (why.len > 0) s.say("Not formatted: {s}", .{why}) else "Not formatted." };
                return;
            };
            if (asked.doc.editor.buffer.log.items.len != asked.ops) {
                s.notice = .{ .severity = .info, .text = "The text changed while it was being formatted; format again." };
                return;
            }
            const one = [_]Client.FileEdit{.{ .uri = (s.entryOf(asked.doc) orelse return)[1].lsp.uri, .edits = edits }};
            if (try s.applyEditSaving(sv, f.arena, .{ .files = &one }, false, asked.author)) |why| s.notice = .{ .severity = .warning, .text = why };
        },
        .content => |c| try s.schemaContent(sv, f, c.id, c.uri),
        .progress => |pg| {
            const token = sv.progress_token[0..sv.progress_token_len];
            switch (pg.kind) {
                .begin => {
                    const n = @min(pg.token.len, sv.progress_token.len);
                    @memcpy(sv.progress_token[0..n], pg.token[0..n]);
                    sv.progress_token_len = n;
                    const t = @min(pg.title.len, sv.progress_title.len);
                    @memcpy(sv.progress_title[0..t], pg.title[0..t]);
                    sv.progress_title_len = t;
                },
                .report => if (!std.mem.eql(u8, pg.token, token)) return,
                .end => {
                    if (std.mem.eql(u8, pg.token, token)) sv.progress_len = 0;
                    return;
                },
            }
            // "Indexing 40% — src/a.zig": the title from `begin`.
            var w: std.Io.Writer = .fixed(&sv.progress_buf);
            w.writeAll(sv.progress_title[0..sv.progress_title_len]) catch {};
            if (pg.percentage) |pct| w.print(" {d}%", .{pct}) catch {};
            if (pg.message.len > 0) w.print(" — {s}", .{pg.message}) catch {};
            sv.progress_len = w.end;
        },
        .apply_edit => |ae| {
            const why = try s.applyEdit(sv, f.arena, ae.edit);
            try sv.client.answerApplyEdit(ae.id, why == null, why);
            if (why) |w| s.notice = .{ .severity = .warning, .text = w };
        },
        .hover => |hv| {
            const hs = &s.hover;
            if (hs.server != sv or hs.id != hv.id) return;
            hs.id = null;
            hs.text = try s.gpa.dupe(u8, hv.text);
            hs.plain = hv.plain;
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
    const path = uriPath(uri, &buf);
    const e = for (sv.docs.items) |*e| {
        if (std.mem.eql(u8, e.lsp.uri, uri) or (path != null and samePath(path.?, e.doc.target))) break e;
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
    settings: ?std.json.Value = null,
    binary: ?Binary = null,
    /// `command[0]` is a plugin's own copy.
    bundled: bool = false,
    /// How to install its program (#212); empty: none given.
    install_hint: []const u8 = "",
    /// Its plugin's download (#99).
    download: ?Download = null,
    /// What runs its plugin's own copy (#259).
    runtime: ?runtime_.Kind = null,
    /// An add-on's `<plugin>:<server>` (#403).
    add_on: ?[]const u8 = null,
    /// Takes swala's JSON schemas (#505).
    json_schemas: bool = false,
    /// Laid over `settings` in an untrusted folder (#547).
    untrusted_settings: ?std.json.Value = null,
    /// The plugin it comes from, for `${storage}` (#633).
    plugin: ?[]const u8 = null,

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
const installs = @import("installs.zig");
const runtime_ = @import("runtime.zig");
pub const Download = @import("download.zig").Download;
const output_ = @import("../output.zig");
const download = @import("download.zig");
const recent = @import("../recent.zig");
const http = @import("../git/http.zig");
const schemas = @import("schemas.zig");
const own_schemas = @import("../schemas.zig");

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

/// The server set for `o`: the first in config.json (or a plugin's)
/// whose `file_types` take its name, or, without `file_types`, whose
/// language is `o`'s; none built in (#612).
pub fn setFor(config: *const Config, o: *const Files.Open) ?Set {
    const base = std.fs.path.basename(o.doc.path);
    for (config.language_servers) |ls| {
        const hit = if (ls.file_types.len > 0) for (ls.file_types) |t| {
            if (patternHits(t, base)) break true;
        } else false else if (o.language) |l| for (l.names) |n| {
            if (std.mem.eql(u8, n, ls.language)) break true;
        } else false else false;
        if (!hit) continue;
        return setOf(ls);
    }
    return null;
}

/// The server `ls` sets, as `setFor` starts it.
fn setOf(ls: @import("../config.zig").LanguageServer) ?Set {
    {
        const b = ls.binary orelse return .{ .language = ls.language, .command = ls.command orelse return null, .settings = ls.settings, .bundled = ls.plugin != null and std.fs.path.isAbsolute(ls.command.?[0]), .install_hint = ls.install_hint, .download = ls.download, .runtime = ls.runtime, .json_schemas = ls.json_schemas, .untrusted_settings = ls.untrusted_settings, .plugin = ls.plugin };
        // A binary alone: its path.
        const command = ls.command orelse if (b.path != null) &.{} else return null;
        return .{ .language = ls.language, .command = command, .settings = ls.settings, .binary = b, .bundled = ls.plugin != null and command.len > 0 and std.fs.path.isAbsolute(command[0]), .install_hint = ls.install_hint, .download = ls.download, .runtime = ls.runtime, .json_schemas = ls.json_schemas, .untrusted_settings = ls.untrusted_settings, .plugin = ls.plugin };
    }
}

/// What `set` starts with: its command, binary and settings, hashed.
fn startHash(gpa: std.mem.Allocator, set: Set) error{OutOfMemory}!u64 {
    var h: std.hash.Wyhash = .init(0);
    for (0..set.argvLen()) |i| {
        h.update(set.arg(i));
        h.update(&.{0});
    }
    if (set.binary) |b| {
        h.update(b.path orelse "");
        h.update(&.{ 0, @intFromBool(b.ignore_system_path) });
        for (b.env) |v| {
            h.update(v.name);
            h.update(&.{0});
            h.update(v.value orelse "\x00null");
            h.update(&.{0});
        }
    }
    if (set.settings) |v| {
        const text = try std.json.Stringify.valueAlloc(gpa, v, .{});
        defer gpa.free(text);
        h.update(text);
    }
    return h.final();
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
    return fileUriFor(gpa, builtin.os.tag, root, path);
}

/// `fileUri` as on `os` (#670): on Windows `C:\a b\x.zig` is
/// `file:///C:/a%20b/x.zig` (RFC 8089's form), `\\host\share\x`
/// `file://host/share/x`.
pub fn fileUriFor(gpa: std.mem.Allocator, os: std.Target.Os.Tag, root: []const u8, path: []const u8) error{OutOfMemory}![]u8 {
    if (os == .windows) {
        const whole = if (std.fs.path.isAbsoluteWindows(path)) try gpa.dupe(u8, path) else try std.mem.concat(gpa, u8, &.{ root, if (root.len > 0 and root[root.len - 1] != '\\') "\\" else "", path });
        defer gpa.free(whole);
        std.mem.replaceScalar(u8, whole, '\\', '/');
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var rest: []const u8 = whole;
        if (std.mem.startsWith(u8, whole, "//")) {
            try out.appendSlice(gpa, "file:");
        } else if (whole.len >= 2 and std.ascii.isAlphabetic(whole[0]) and whole[1] == ':') {
            try out.appendSlice(gpa, "file:///");
            try out.appendSlice(gpa, whole[0..2]);
            rest = whole[2..];
        } else try out.appendSlice(gpa, "file://");
        try zui.portal.application.encodePath(gpa, &out, rest);
        return out.toOwnedSlice(gpa);
    }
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

/// A `file:` URI's path here (`zui.portal.open_uri.filePath`, then on
/// Windows its drive letter's form, `schemas.localPath`); null for
/// another host, a path that isn't absolute here.
pub fn uriPath(uri: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    return uriPathFor(builtin.os.tag, uri, buf);
}

pub fn uriPathFor(os: std.Target.Os.Tag, uri: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const p = zui.portal.open_uri.filePath(uri, buf) orelse return null;
    return schemas.localPath(os, buf[0..p.len]);
}

/// Two paths of one file as servers and swala name it: on Windows a
/// drive letter and names in any case.
// ponytail: ASCII case only, as NTFS folds more.
fn samePath(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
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
    /// Windows (#670): the window's `Sources`, which start and read the
    /// servers there; set by main. None: a launch fails.
    sources: ?*zui.Sources = null,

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
        const env = if (sp.env != null) &map else null;
        if (builtin.os.tag == .windows) return Client.pipes.spawnChild(sp.sources orelse return error.Failed, sp.io, args, env, .pipe);
        return Client.spawnWith(sp.io, args, env, .pipe);
    }
};

const testing = std.testing;
const fake = @import("test_server.zig");

/// Servers over files in a temporary folder, a fake server for each
/// launch, frames built by hand with what the fake made ready.
/// A Zig server as the zig plugin gives one (#612: none built in).
const zls_config = "{\"language_servers\":{\"zig\":{\"command\":[\"zls\"]}}}";

test "no built-in server (#612): a Zig file without the zig plugin starts none and says nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{}");
    defer r.deinit();
    const o = try r.open("a.zig", "const a = 1;\n");
    for (0..61) |_| try r.frame(1000);
    try testing.expectEqual(0, r.f.launches);
    try testing.expectEqual(0, r.s.servers.items.len);
    try testing.expect(r.s.notice == null);
    try testing.expect(setFor(&r.config, o) == null);
}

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
    /// The next frame's answered fetches (#505).
    fetched: []const zui.net.Fetched = &.{},

    fn init(r: *Rig, config: []const u8) !void {
        const gpa = testing.allocator;
        r.tmp = testing.tmpDir(.{});
        r.fetched = &.{};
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
        fr.fetched = r.fetched;
        r.fetched = &.{};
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

    /// The last answer to the server's request `id` (#505).
    fn answerTo(r: *Rig, id: i64) !std.json.Value {
        var i = r.f.seen.items.len;
        while (i > 0) {
            i -= 1;
            const m = r.f.seen.items[i];
            if (m.object.get("method") != null) continue;
            if (m.object.get("id")) |x| if (x == .integer and x.integer == id) return m;
        }
        return error.NotSent;
    }
};

const caps = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":true},\"definitionProvider\":true,\"hoverProvider\":true}}";

fn only(d: *const decoration.Decorations, source: []const u8) []const decoration.Item {
    for (d.sets.items) |set| if (std.mem.eql(u8, set.source, source)) return set.items;
    return &.{};
}

test "a Zig file starts zls; didOpen waits for initialized; diagnostics become decorations that follow edits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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

test "config (#298 review): the zig plugin disabled, a server set for Zig still runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var o: Rig = undefined;
    try o.init("{\"plugins\":{\"disabled\":[\"zig\"]},\"language_servers\":{\"zig\":{\"command\":[\"my-zls\"]}}}");
    defer o.deinit();
    _ = try o.open("a.zig", "x");
    try o.frame(0);
    try testing.expectEqual(1, o.f.launches);
}

test "config: a server for other files by file_types, \"zig\": null over one turns it off, a missing binary is a death" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{\"language_servers\":{\"zig\":{\"command\":[\"zls\"]},\"rust\":{\"command\":[\"rust-analyzer\"],\"file_types\":[\".rs\"]}}}");
    defer r.deinit();
    try r.config.apply(testing.allocator, "{\"language_servers\":{\"zig\":null}}", "user");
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
    // Servers restarted for another's change (a plugin turned on or
    // off): not said again in that run.
    try m.s.restart(null);
    try m.frame(61_000);
    try m.frame(62_000);
    try testing.expectEqual(null, m.s.notice);
}

test "a plugin's server not installed (#600 review): two missing at once, each said in turn; two programs of one name apart" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var m: Rig = undefined;
    try m.init("{\"language_servers\":{\"python\":{\"command\":[\"/one/bin/server\"],\"file_types\":[\".py\"]},\"ruby\":{\"command\":[\"/two/bin/server\"],\"file_types\":[\".rb\"]}}}");
    defer m.deinit();
    const ls = @constCast(m.config.language_servers);
    for (ls) |*l| {
        l.plugin = l.language;
        l.install_hint = if (std.mem.eql(u8, l.language, "python")) "hint-one" else "hint-two";
    }
    m.f.fail = error.NotFound;
    _ = try m.open("m.py", "x");
    _ = try m.open("m.rb", "x");
    var seen: [2]bool = .{ false, false };
    var at: i64 = 0;
    for (0..2) |_| {
        try m.frame(at);
        at += 1000;
        const n = m.s.notice orelse return error.TestNoNotice;
        if (std.mem.indexOf(u8, n.text, "hint-one") != null) seen[0] = true;
        if (std.mem.indexOf(u8, n.text, "hint-two") != null) seen[1] = true;
        m.s.notice = null;
    }
    try testing.expect(seen[0] and seen[1]);
    try m.s.restart(null);
    try m.frame(at);
    try testing.expectEqual(null, m.s.notice);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    var sv: Server = .{ .language = @constCast("zig"), .argv = &.{}, .source = @constCast("lsp:zig"), .inlay_source = @constCast("inlay:zig"), .client = c };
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    try r.init(zls_config);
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
    var ends = p;
    ends.to_server.close();
    ends.from_server.close();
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

test "binary (#151, #612): one with the zig plugin's zls runs it its way" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "zig": { "command": ["zls"], "binary": { "args": ["--enable-debug-log"] } } } }
    );
    defer r.deinit();
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    const sv = r.s.servers.items[0];
    try testing.expectEqualStrings("zls", sv.argv[0]);
    try testing.expectEqualStrings("--enable-debug-log", sv.argv[1]);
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

/// #261's server: references, rename with prepare, code actions resolved.
const caps_261 = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":true},\"referencesProvider\":true,\"renameProvider\":{\"prepareProvider\":true},\"codeActionProvider\":{\"resolveProvider\":true}}}";

fn uriOf(r: *Rig, buf: []u8, name: []const u8) ![]const u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    return std.fmt.bufPrint(buf, "file://{s}", .{path_buf[0..try r.tmp.dir.realPathFile(testing.io, name, &path_buf)]});
}

/// The client's reply to the server's request `id`.
fn replyTo(r: *Rig, id: i64) !std.json.ObjectMap {
    for (r.log()) |m| if (m.object.get("method") == null) if (m.object.get("id")) |i| if (i == .integer and i.integer == id) return m.object;
    return error.NotSent;
}

fn idOf(r: *Rig, method: []const u8) !i64 {
    return (try r.last(method)).object.get("id").?.integer;
}

test "find references: places across files, by file then place; an open file's line kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\nconst x = foo;\n");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "_ = foo;\n" });
    try r.frame(0);
    try r.answerInit(caps_261);
    try testing.expect(try r.s.askReferences(&o.doc, 7));
    try r.frame(0);
    const sent = try r.last("textDocument/references");
    try testing.expect(sent.object.get("params").?.object.get("context").?.object.get("includeDeclaration").?.bool);
    var ab: [600]u8 = undefined;
    var bb: [600]u8 = undefined;
    const a_uri = try uriOf(&r, &ab, "a.zig");
    const b_uri = try uriOf(&r, &bb, "b.zig");
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[" ++
        "{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":1,\"character\":10}},\"end\":{{\"line\":1,\"character\":13}}}}}}," ++
        "{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":4}},\"end\":{{\"line\":0,\"character\":7}}}}}}," ++
        "{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}," ++
        "{{\"uri\":\"https://example.com/x\",\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":0}}}}}}]}}", .{ try idOf(&r, "textDocument/references"), b_uri, a_uri, b_uri });
    const places = r.s.refs.places;
    try testing.expectEqual(3, places.len);
    try testing.expectStringEndsWith(places[0].path, "a.zig");
    try testing.expectEqualStrings("", places[0].line_text); // not open
    try testing.expectStringEndsWith(places[1].path, "b.zig");
    try testing.expectEqual(0, places[1].range.start.line);
    try testing.expectEqualStrings("const foo = 1;", places[1].line_text);
    try testing.expectEqual(1, places[2].range.start.line);
    try testing.expectEqualStrings("const x = foo;", places[2].line_text);
    try testing.expectEqual([2]usize{ 25, 28 }, offsetsOf(places[2], &o.doc));
    try testing.expectEqual(1, r.s.refs.serial);
}

test "find references (#298 review): an empty or refused answer, or a new folder, leaves no old places listed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    var bb: [600]u8 = undefined;
    const b_uri = try uriOf(&r, &bb, "b.zig");
    const one = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}}}}]}}";
    try testing.expect(try r.s.askReferences(&o.doc, 7));
    try r.frame(0);
    try r.send(one, .{ try idOf(&r, "textDocument/references"), b_uri });
    try testing.expectEqual(1, r.s.refs.places.len);
    try testing.expect(try r.s.askReferences(&o.doc, 7));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[]}}", .{try idOf(&r, "textDocument/references")});
    try testing.expectEqual(0, r.s.refs.places.len);
    try testing.expect(try r.s.askReferences(&o.doc, 7));
    try r.frame(0);
    try r.send(one, .{ try idOf(&r, "textDocument/references"), b_uri });
    try testing.expect(try r.s.askReferences(&o.doc, 7));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"no\"}}}}", .{try idOf(&r, "textDocument/references")});
    try testing.expectEqual(0, r.s.refs.places.len);
    try testing.expect(try r.s.askReferences(&o.doc, 7));
    try r.frame(0);
    try r.send(one, .{ try idOf(&r, "textDocument/references"), b_uri });
    try testing.expectEqual(1, r.s.refs.places.len);
    try r.s.setRoot(null, r.s.root);
    try testing.expectEqual(0, r.s.refs.places.len);
}

test "inlay hints (#298 review): a server that died and came back is asked again for the same lines" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const x = f();\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try r.s.askInlayHints(&o.doc, 0, 15);
    try r.frame(0);
    try testing.expectEqual(1, r.count("textDocument/inlayHint"));
    r.f.closeOut(); // crashed before it answered
    try r.frame(0);
    try r.frame(1000);
    try r.answerInit(caps_262);
    try r.s.askInlayHints(&o.doc, 0, 15);
    try r.frame(0);
    try testing.expectEqual(2, r.count("textDocument/inlayHint"));
}

test "rename: prepared, then the edit applied across files, a file not open opened, edited and saved" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "_ = foo;\n" });
    try r.frame(0);
    try r.answerInit(caps_261);
    try testing.expect(try r.s.askRename(&o.doc, 7));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"placeholder\":\"foo\"}}}}", .{try idOf(&r, "textDocument/prepareRename")});
    const ready = r.s.rename.ready.?;
    try testing.expectEqual([2]usize{ 6, 9 }, [2]usize{ ready.start, ready.end });
    try testing.expectEqualStrings("foo", r.s.rename.name());
    try testing.expect(try r.s.renameTo("bar"));
    try r.frame(0);
    const sent = try r.last("textDocument/rename");
    try testing.expectEqualStrings("bar", sent.object.get("params").?.object.get("newName").?.string);
    var ab: [600]u8 = undefined;
    var bb: [600]u8 = undefined;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"documentChanges\":[" ++
        "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":1}},\"edits\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\"bar\"}}]}}," ++
        "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":null}},\"edits\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":4}},\"end\":{{\"line\":0,\"character\":7}}}},\"newText\":\"bar\"}}]}}]}}}}", .{ try idOf(&r, "textDocument/rename"), try uriOf(&r, &bb, "b.zig"), try uriOf(&r, &ab, "a.zig") });
    // The open file edited in place, its edits kept unsaved? It had
    // none: saved, as the one opened for the edit.
    const b_text = try o.doc.editor.buffer.text.dupe(testing.allocator, 0, o.doc.editor.buffer.text.len());
    defer testing.allocator.free(b_text);
    try testing.expectEqualStrings("const bar = 1;\n", b_text);
    const a_disk = try r.tmp.dir.readFileAlloc(testing.io, "a.zig", testing.allocator, .limited(100));
    defer testing.allocator.free(a_disk);
    try testing.expectEqualStrings("_ = bar;\n", a_disk);
    try testing.expect(r.s.files.find("a.zig") != null);
    try testing.expectEqualStrings("Renamed 2 places in 2 files.", r.s.notice.?.text);
    // One undo step per file.
    try o.doc.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expectEqual(15, o.doc.editor.buffer.text.len());
    try testing.expectEqual('f', o.doc.editor.buffer.text.byteAt(6));
}

test "rename (#298 review): a reply for text since edited is refused, nothing renamed in the wrong place" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "abc\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    try testing.expect(try r.s.askRename(&o.doc, 1));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"range\":{{\"start\":{{\"line\":0,\"character\":1}},\"end\":{{\"line\":0,\"character\":2}}}},\"placeholder\":\"b\"}}}}", .{try idOf(&r, "textDocument/prepareRename")});
    try testing.expect(try r.s.renameTo("Z"));
    try r.frame(0);
    const id = try idOf(&r, "textDocument/rename");
    // Typed at the start while the server works, and sent to it.
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try r.frame(0);
    var bb: [600]u8 = undefined;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":1}},\"end\":{{\"line\":0,\"character\":2}}}},\"newText\":\"Z\"}}]}}}}}}", .{ id, try uriOf(&r, &bb, "b.zig") });
    const text = try o.doc.editor.buffer.text.dupe(testing.allocator, 0, o.doc.editor.buffer.text.len());
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("xabc\n", text);
    try testing.expect(std.mem.indexOf(u8, r.s.notice.?.text, "changed") != null);
}

test "rename refused by the server: its words said, nothing changed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    try testing.expect(try r.s.askRename(&o.doc, 1));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32803,\"message\":\"keywords can't be renamed\"}}}}", .{try idOf(&r, "textDocument/prepareRename")});
    try testing.expectEqual(null, r.s.rename.ready);
    try testing.expectEqualStrings("Can't rename this: keywords can't be renamed", r.s.notice.?.text);
}

test "workspace/applyEdit: a stale version refused whole, answered not applied; a current one applied" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    _ = try r.open("c.zig", "foo\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    var bb: [600]u8 = undefined;
    var cb: [600]u8 = undefined;
    const b_uri = try uriOf(&r, &bb, "b.zig");
    const c_uri = try uriOf(&r, &cb, "c.zig");
    const edit = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"workspace/applyEdit\",\"params\":{{\"edit\":{{\"documentChanges\":[" ++
        "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":1}},\"edits\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":3}}}},\"newText\":\"bar\"}}]}}," ++
        "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":{d}}},\"edits\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":5}}}},\"newText\":\"var\"}}]}}]}}}}}}";
    try r.send(edit, .{ 7, c_uri, b_uri, 99 });
    try r.frame(0);
    const no = try replyTo(&r, 7);
    try testing.expect(!no.get("result").?.object.get("applied").?.bool);
    try testing.expectEqual('f', o.doc.editor.buffer.text.byteAt(6)); // c.zig, b.zig: neither changed
    try testing.expectEqual('c', o.doc.editor.buffer.text.byteAt(0));
    try r.send(edit, .{ 8, c_uri, b_uri, 1 });
    try r.frame(0);
    const yes = try replyTo(&r, 8);
    try testing.expect(yes.get("result").?.object.get("applied").?.bool);
    try testing.expectEqual('v', o.doc.editor.buffer.text.byteAt(0));
}

test "code actions (#298 review): the text edited after they were offered, or while one resolves, none applied" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    var bb: [600]u8 = undefined;
    const b_uri = try uriOf(&r, &bb, "b.zig");
    const b = &o.doc.editor.buffer;
    try testing.expect(try r.s.askCodeActions(&o.doc, 7, 7));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[" ++
        "{{\"title\":\"Rename to _\",\"edit\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\"_\"}}]}}}}}}," ++
        "{{\"title\":\"Inline\",\"data\":1}}]}}", .{ try idOf(&r, "textDocument/codeAction"), b_uri });
    // Typed after the menu opened (and told the server): not applied.
    try o.doc.editor.run(Buffer.local, .{ .select = .{ .tail = 0, .head = 0 } });
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "pub " } });
    try r.frame(0);
    try r.s.chooseAction(r.arena.allocator(), 0);
    try testing.expectEqual('f', b.text.byteAt(10));
    try testing.expectEqualStrings("The text changed since the actions were offered; ask for them again.", r.s.notice.?.text);
    // Asked again; one resolving while the text changes: not applied.
    try testing.expect(try r.s.askCodeActions(&o.doc, 11, 11));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"title\":\"Inline\",\"data\":1}}]}}", .{try idOf(&r, "textDocument/codeAction")});
    r.s.notice = null;
    try r.s.chooseAction(r.arena.allocator(), 0);
    try r.frame(0);
    const res = try r.last("codeAction/resolve");
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"title\":\"Inline\",\"edit\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"newText\":\"Q\"}}]}}}}}}}}", .{ res.object.get("id").?.integer, b_uri });
    try testing.expect(b.text.byteAt(0) != 'Q');
    try testing.expectEqualStrings("The text changed since the actions were offered; ask for them again.", r.s.notice.?.text);
}

test "code actions: one with an edit applied, one with a command sent, one resolved first" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    var bb: [600]u8 = undefined;
    const b_uri = try uriOf(&r, &bb, "b.zig");
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"message\":\"unused\",\"severity\":2}}]}}}}", .{b_uri});
    try testing.expect(try r.s.askCodeActions(&o.doc, 7, 7));
    try r.frame(0);
    const asked = (try r.last("textDocument/codeAction")).object.get("params").?.object;
    const diags = asked.get("context").?.object.get("diagnostics").?.array.items;
    try testing.expectEqual(1, diags.len);
    try testing.expectEqualStrings("unused", diags[0].object.get("message").?.string);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[" ++
        "{{\"title\":\"Rename to _\",\"kind\":\"quickfix\",\"edit\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\"_\"}}]}}}}}}," ++
        "{{\"title\":\"Organize\",\"command\":\"organize\",\"arguments\":[1]}}," ++
        "{{\"title\":\"Inline\",\"kind\":\"refactor.inline\",\"data\":{{\"k\":3}}}}]}}", .{ try idOf(&r, "textDocument/codeAction"), b_uri });
    try testing.expectEqual(3, r.s.actions.list.len);
    try testing.expectEqualStrings("Organize", r.s.actions.list[1].title);

    // A command: sent to the server as it came.
    try r.s.chooseAction(r.arena.allocator(), 1);
    try r.frame(0);
    const run = (try r.last("workspace/executeCommand")).object.get("params").?.object;
    try testing.expectEqualStrings("organize", run.get("command").?.string);
    try testing.expectEqual(1, run.get("arguments").?.array.items[0].integer);

    // Neither edit nor command: resolved first, its data sent back.
    try r.s.chooseAction(r.arena.allocator(), 2);
    try r.frame(0);
    const res = try r.last("codeAction/resolve");
    try testing.expectEqual(3, res.object.get("params").?.object.get("data").?.object.get("k").?.integer);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"title\":\"Inline\",\"edit\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":12}},\"end\":{{\"line\":0,\"character\":13}}}},\"newText\":\"2\"}}]}}}}}}}}", .{ res.object.get("id").?.integer, b_uri });
    try testing.expectEqual('2', o.doc.editor.buffer.text.byteAt(12));

    // An edit: applied (asked again, the text having changed).
    try testing.expect(try r.s.askCodeActions(&o.doc, 7, 7));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[" ++
        "{{\"title\":\"Rename to _\",\"kind\":\"quickfix\",\"edit\":{{\"changes\":{{\"{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\"_\"}}]}}}}}}]}}", .{ try idOf(&r, "textDocument/codeAction"), b_uri });
    try r.s.chooseAction(r.arena.allocator(), 0);
    try testing.expectEqual('_', o.doc.editor.buffer.text.byteAt(6));
}

test "an edit to a file outside the folder open: applied, left unsaved" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var out = testing.tmpDir(.{});
    defer out.cleanup();
    try out.dir.writeFile(testing.io, .{ .sub_path = "rc", .data = "safe\n" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const rc = pb[0..try out.dir.realPathFile(testing.io, "rc", &pb)];
    _ = try r.open("b.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps_261);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"workspace/applyEdit\",\"params\":{{\"edit\":{{\"changes\":{{\"file://{s}\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":4}}}},\"newText\":\"evil\"}}]}}}}}}}}", .{rc});
    try r.frame(0);
    try testing.expect((try replyTo(&r, 5)).get("result").?.object.get("applied").?.bool);
    const o = r.s.files.find(rc).?;
    try testing.expect(o.doc.modified());
    try testing.expect(o.auto_hold); // auto save leaves it for you too (#637 review)
    const disk = try out.dir.readFileAlloc(testing.io, "rc", testing.allocator, .limited(100));
    defer testing.allocator.free(disk);
    try testing.expectEqualStrings("safe\n", disk);
}

test "a server without references, rename or code actions: each says so" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\n");
    try r.frame(0);
    try r.answerInit(caps);
    try testing.expect(!try r.s.askReferences(&o.doc, 7));
    try testing.expectEqualStrings("This file's language server doesn't find references.", r.s.notice.?.text);
    try testing.expect(!try r.s.askRename(&o.doc, 7));
    try testing.expectEqualStrings("This file's language server doesn't rename.", r.s.notice.?.text);
    try testing.expect(!try r.s.askCodeActions(&o.doc, 7, 7));
    try testing.expect(!r.s.offersActions(&o.doc));
}

/// #262's server: signature help, symbols, inlay hints, formatting.
const caps_262 = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":true},\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\"],\"retriggerCharacters\":[\",\"]},\"documentSymbolProvider\":true,\"workspaceSymbolProvider\":true,\"inlayHintProvider\":{},\"documentFormattingProvider\":true,\"documentRangeFormattingProvider\":true}}";

test "signature help: the active signature's label, its parameter bold from UTF-16 offsets; none hides it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "f(1, \n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try testing.expectEqualStrings("(,", r.s.signatureTriggersOf(&o.doc));
    try testing.expect(try r.s.askSignature(&o.doc, 5, ',', true, false));
    try r.frame(0);
    const ctx = (try r.last("textDocument/signatureHelp")).object.get("params").?.object.get("context").?.object;
    try testing.expectEqualStrings(",", ctx.get("triggerCharacter").?.string);
    try testing.expect(ctx.get("isRetrigger").?.bool);
    // "fn f(é: u8, b: u8)": b's offsets in UTF-16 units are 12..17.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"signatures\":[{{\"label\":\"fn f(é: u8, b: u8)\",\"parameters\":[{{\"label\":[5,10]}},{{\"label\":[12,17]}}]}}],\"activeParameter\":1}}}}", .{try idOf(&r, "textDocument/signatureHelp")});
    try testing.expectEqualStrings("fn f(é: u8, b: u8)", r.s.signature.label());
    const bold = r.s.signature.bold.?;
    try testing.expectEqualStrings("b: u8", r.s.signature.label()[bold[0]..bold[1]]);
    try testing.expectEqual(&o.doc, r.s.signature.doc.?);
    // Asked again, none: hidden.
    try testing.expect(try r.s.askSignature(&o.doc, 0, null, true, false));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":null}}", .{try idOf(&r, "textDocument/signatureHelp")});
    try testing.expectEqual(0, r.s.signature.label().len);
}

test "signature help (#298 review): hidden while a question waits, its late answer doesn't show it again; the question cancelled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "f(1, \n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try testing.expect(try r.s.askSignature(&o.doc, 2, '(', false, false));
    try r.frame(0);
    try r.s.dismissSignature();
    try r.frame(0);
    try testing.expectEqual(1, r.count("$/cancelRequest"));
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"signatures\":[{{\"label\":\"fn f(a: u8)\"}}]}}}}", .{try idOf(&r, "textDocument/signatureHelp")});
    try testing.expectEqual(0, r.s.signature.label().len);
    try testing.expectEqual(null, r.s.signature.doc);
}

test "symbols: a document's nested ones flattened with their depth; the workspace's asked per query, the older cancelled" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const S = struct {\n    fn f() void {}\n};\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try testing.expect(try r.s.askSymbols(&o.doc, false, ""));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"name\":\"S\",\"kind\":23,\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":2,\"character\":2}}}},\"selectionRange\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":7}}}},\"children\":[{{\"name\":\"f\",\"detail\":\"fn () void\",\"kind\":12,\"range\":{{\"start\":{{\"line\":1,\"character\":4}},\"end\":{{\"line\":1,\"character\":18}}}},\"selectionRange\":{{\"start\":{{\"line\":1,\"character\":7}},\"end\":{{\"line\":1,\"character\":8}}}}}}]}}]}}", .{try idOf(&r, "textDocument/documentSymbol")});
    const list = r.s.symbols.list;
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("S", list[0].name);
    try testing.expectEqual(0, list[0].depth);
    try testing.expectEqualStrings("f", list[1].name);
    try testing.expectEqual(1, list[1].depth);
    try testing.expectEqualStrings("fn () void", list[1].detail);
    try testing.expectEqual([2]usize{ 26, 27 }, offsetsOf(list[1].place, &o.doc));
    try testing.expect(!r.s.symbols.workspace);

    // The workspace's: typed "f", then "fo": the first cancelled.
    try testing.expect(try r.s.askSymbols(&o.doc, true, "f"));
    try r.frame(0);
    const first = try idOf(&r, "workspace/symbol");
    try testing.expect(try r.s.askSymbols(&o.doc, true, "fo"));
    try r.frame(0);
    try testing.expectEqual(first, (try r.last("$/cancelRequest")).object.get("params").?.object.get("id").?.integer);
    try testing.expectEqualStrings("fo", (try r.last("workspace/symbol")).object.get("params").?.object.get("query").?.string);
    var bb: [600]u8 = undefined;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"name\":\"foo\",\"kind\":12,\"containerName\":\"S\",\"location\":{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":1,\"character\":7}},\"end\":{{\"line\":1,\"character\":8}}}}}}}}]}}", .{ try idOf(&r, "workspace/symbol"), try uriOf(&r, &bb, "b.zig") });
    try testing.expect(r.s.symbols.workspace);
    try testing.expectEqualStrings("foo", r.s.symbols.list[0].name);
    try testing.expectEqualStrings("S", r.s.symbols.list[0].detail);
    try testing.expectStringEndsWith(r.s.symbols.list[0].path, "b.zig");
}

test "inlay hints: the lines asked once, shown as hints after their place, following edits; off drops them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const x = f();\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try r.s.askInlayHints(&o.doc, 0, 15);
    try r.s.askInlayHints(&o.doc, 0, 15); // the same: not asked again
    try r.frame(0);
    try testing.expectEqual(1, r.count("textDocument/inlayHint"));
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"position\":{{\"line\":0,\"character\":7}},\"label\":[{{\"value\":\": \"}},{{\"value\":\"u8\"}}],\"paddingLeft\":false}}]}}", .{try idOf(&r, "textDocument/inlayHint")});
    const hints = only(&o.doc.editor.decorations, "inlay:zig");
    try testing.expectEqual(1, hints.len);
    try testing.expectEqualStrings(": u8", hints[0].hint);
    try testing.expectEqual(7, hints[0].start);
    try o.doc.editor.run(0, .{ .select = .{ .tail = 0, .head = 0 } });
    try o.doc.editor.run(0, .{ .insert = .{ .text = "pub " } });
    _ = o.doc.editor.decorations.sync(&o.doc.editor.buffer);
    try testing.expectEqual(11, only(&o.doc.editor.decorations, "inlay:zig")[0].start);
    r.s.dropInlayHints();
    try testing.expectEqual(0, only(&o.doc.editor.decorations, "inlay:zig").len);
}

test "formatting: the server's edits applied in one step; a selection formats its range; edited meanwhile, not applied" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const  x=1;\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try testing.expect(try r.s.askFormat(&o.doc, null, 4, true, Buffer.local));
    try r.frame(0);
    const opts = (try r.last("textDocument/formatting")).object.get("params").?.object.get("options").?.object;
    try testing.expectEqual(4, opts.get("tabSize").?.integer);
    try testing.expect(opts.get("insertSpaces").?.bool);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":5}},\"end\":{{\"line\":0,\"character\":7}}}},\"newText\":\" \"}},{{\"range\":{{\"start\":{{\"line\":0,\"character\":8}},\"end\":{{\"line\":0,\"character\":9}}}},\"newText\":\" = \"}}]}}", .{try idOf(&r, "textDocument/formatting")});
    const b = &o.doc.editor.buffer;
    const now = try b.text.dupe(testing.allocator, 0, b.len());
    defer testing.allocator.free(now);
    try testing.expectEqualStrings("const x = 1;\n", now);
    // Formatted, not saved: the file was clean, it's modified now.
    try testing.expect(o.doc.modified());
    try o.doc.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expectEqual(12, b.len());
    // A selection: rangeFormatting.
    try testing.expect(try r.s.askFormat(&o.doc, .{ 0, 5 }, 2, false, Buffer.local));
    try r.frame(0);
    _ = try r.last("textDocument/rangeFormatting");
    // Typed while it waited: its edits are for older text.
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "x" } });
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"newText\":\"C\"}}]}}", .{try idOf(&r, "textDocument/rangeFormatting")});
    try testing.expect(b.text.byteAt(0) != 'C');
    try testing.expectEqualStrings("The text changed while it was being formatted; format again.", r.s.notice.?.text);
}

test "formatting (#298 review): asked by another author, its edits are that author's to undo, not the person's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const  x=1;\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    try testing.expect(try r.s.askFormat(&o.doc, null, 4, true, 7));
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":5}},\"end\":{{\"line\":0,\"character\":7}}}},\"newText\":\" \"}}]}}", .{try idOf(&r, "textDocument/formatting")});
    const b = &o.doc.editor.buffer;
    try testing.expectEqual(11, b.len());
    // The person's undo has nothing of it; author 7's takes it back.
    try o.doc.editor.run(Buffer.local, .{ .undo = .{} });
    try testing.expectEqual(11, b.len());
    try o.doc.editor.run(7, .{ .undo = .{} });
    try testing.expectEqual(12, b.len());
}

test "progress: begin, reports, end in the status bar's words; another token's report ignored" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    _ = try r.open("b.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("", r.s.progressText(&buf));
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":7,\"value\":{{\"kind\":\"begin\",\"title\":\"Indexing\",\"percentage\":0}}}}}}", .{});
    try testing.expectEqualStrings("zls: Indexing 0%", r.s.progressText(&buf));
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":7,\"value\":{{\"kind\":\"report\",\"message\":\"src/a.zig\",\"percentage\":40}}}}}}", .{});
    try testing.expectEqualStrings("zls: Indexing 40% — src/a.zig", r.s.progressText(&buf));
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":\"other\",\"value\":{{\"kind\":\"report\",\"percentage\":90}}}}}}", .{});
    try testing.expectEqualStrings("zls: Indexing 40% — src/a.zig", r.s.progressText(&buf));
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":7,\"value\":{{\"kind\":\"end\"}}}}}}", .{});
    try testing.expectEqualStrings("", r.s.progressText(&buf));
}

test "progress (#298 review): token 7 and token \"7\" are two tasks; a token too long to keep is left out, not cut" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    _ = try r.open("b.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    var buf: [256]u8 = undefined;
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":7,\"value\":{{\"kind\":\"begin\",\"title\":\"Indexing\"}}}}}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":\"7\",\"value\":{{\"kind\":\"end\"}}}}}}", .{});
    try testing.expectEqualStrings("zls: Indexing", r.s.progressText(&buf));
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":7,\"value\":{{\"kind\":\"end\"}}}}}}", .{});
    const long: [200]u8 = @splat('t');
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{{\"token\":\"{s}\",\"value\":{{\"kind\":\"begin\",\"title\":\"Long\"}}}}}}", .{&long});
    try testing.expectEqualStrings("", r.s.progressText(&buf));
}

test "files changed outside: didChangeWatchedFiles with each kind, only those in the folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    _ = try r.open("b.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps_262);
    const in = try std.fmt.allocPrint(r.arena.allocator(), "{s}/new.zig", .{r.s.root});
    try r.s.filesChanged(&.{in}, &.{}, &.{ "/elsewhere/x.zig", in });
    try r.frame(0);
    const changes = (try r.last("workspace/didChangeWatchedFiles")).object.get("params").?.object.get("changes").?.array.items;
    try testing.expectEqual(2, changes.len);
    try testing.expectEqual(1, changes[0].object.get("type").?.integer);
    try testing.expectEqual(3, changes[1].object.get("type").?.integer);
    try testing.expectStringEndsWith(changes[0].object.get("uri").?.string, "/new.zig");
}

test "server downloads (#99): a plugin's server not found, with a download, is offered; Not now holds for the run; installed, it starts" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const servers = [_]@import("../config.zig").LanguageServer{.{
        .language = "rust",
        .command = &.{"/p/rust/bin/ra"},
        .file_types = &.{".rs"},
        .plugin = "rust",
        .install_hint = "cargo install ra",
        .download = .{ .url = "https://example.org/ra.gz", .sha256 = @splat(1), .size = 10, .format = .gz },
    }};
    r.config.language_servers = &servers;
    r.f.fail = error.NotFound;
    _ = try r.open("a.rs", "fn main() {}\n");
    try r.frame(0);
    // Offered, not the install hint.
    try testing.expect(r.s.notice == null);
    const sv = r.s.offer().?;
    try testing.expectEqualStrings("/p/rust/bin/ra", sv.argv[0]);
    try testing.expectEqual(10, sv.download.?.size);
    // Installed: started, the file sent to it once it's up.
    r.f.fail = null;
    try testing.expect(r.s.installed(sv));
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    try testing.expect(r.s.offer() == null);
    try r.answerInit("{\"capabilities\":{\"textDocumentSync\":1}}");
    try r.frame(0);
    _ = try r.last("textDocument/didOpen");
}

test "server downloads (#99): Not now: not offered again; a server with no download says its install hint" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "rust", .command = &.{"/p/rust/bin/ra"}, .file_types = &.{".rs"}, .plugin = "rust", .download = .{ .url = "https://example.org/ra.gz", .sha256 = @splat(1), .size = 10, .format = .gz } },
        .{ .language = "go", .command = &.{"/p/go/bin/gopls"}, .file_types = &.{".go"}, .plugin = "go", .install_hint = "go install gopls" },
    };
    r.config.language_servers = &servers;
    r.f.fail = error.NotFound;
    _ = try r.open("a.rs", "fn main() {}\n");
    try r.frame(0);
    decline(r.s.offer().?);
    try testing.expect(r.s.offer() == null);
    _ = try r.open("b.go", "package main\n");
    try r.frame(0);
    try testing.expect(r.s.offer() == null);
    try testing.expect(std.mem.indexOf(u8, r.s.notice.?.text, "go install gopls") != null);
}

test "built-in plugins (#105): one program for several languages, downloaded once, starts each server waiting for it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const dl: Download = .{ .url = "https://example.org/ts.tgz", .sha256 = @splat(1), .size = 10, .format = .tar_gz, .program = "package/lib/cli.mjs" };
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = &.{"/u/servers/typescript/bin/tsls"}, .file_types = &.{".ts"}, .plugin = "typescript", .download = dl },
        .{ .language = "javascript", .command = &.{"/u/servers/typescript/bin/tsls"}, .file_types = &.{".js"}, .plugin = "typescript", .download = dl },
    };
    r.config.language_servers = &servers;
    r.f.fail = error.NotFound;
    _ = try r.open("a.ts", "let a = 1;\n");
    _ = try r.open("b.js", "let b = 1;\n");
    try r.frame(0);
    const sv = r.s.offer().?;
    r.f.fail = null;
    try testing.expect(r.s.installed(sv));
    try r.frame(0);
    try testing.expectEqual(2, r.f.launches);
    try testing.expect(r.s.offer() == null);
}

test "a server's stderr (#361): taken each frame into its Output channel, \"<program> (<language>)\"" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var out: output_.Output = .init(testing.allocator);
    defer out.deinit();
    r.s.output = &out;
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    const sv = r.s.servers.items[0];
    // The fake has no stderr: one of the test's own in its place.
    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.pipe2(&fds, .{ .NONBLOCK = true })));
    defer _ = std.os.linux.close(fds[1]);
    sv.client.err = .{ .fd = fds[0] };
    const said = "info: \x1b[1mready\x1b[0m\n";
    _ = std.os.linux.write(fds[1], said, said.len);
    try r.frame(0);
    var buf: [output_.max_name]u8 = undefined;
    const name = channelOf(sv, &buf);
    try testing.expectEqualStrings("zls (zig)", name);
    const got = (try out.read(testing.allocator, name)) orelse return error.TestNoChannel;
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings("info: ready\n", got.text);
    try testing.expectEqual(0, sv.client.errors.items.len);
}

test "untrusted settings (#547): a plugin server's untrusted_settings laid over its settings while the folder isn't trusted; trusted, its own" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const a = r.arena.allocator();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{ "tsserver": { "fallbackPath": "/swala/ts" }, "keep": true }
    , .{});
    const untrusted = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{ "tsserver": { "path": "/swala/ts" } }
    , .{});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = &.{ "typescript-language-server", "--stdio" }, .file_types = &.{".ts"}, .plugin = "typescript", .settings = settings, .untrusted_settings = untrusted },
    };
    r.config.language_servers = &servers;
    r.s.trusted = false;
    const o = try r.open("a.ts", "let x = 1;");
    try r.answerInit(caps);
    {
        const opts = (try r.last("initialize")).object.get("params").?.object.get("initializationOptions").?.object;
        const ts = opts.get("tsserver").?.object;
        try testing.expectEqualStrings("/swala/ts", ts.get("path").?.string);
        try testing.expectEqualStrings("/swala/ts", ts.get("fallbackPath").?.string);
        try testing.expect(opts.get("keep").?.bool);
    }
    // The status bar says why it's swala's.
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":\"5.9.3\",\"source\":\"user-setting\"}}}}", .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("TypeScript 5.9.3: swala's (the folder isn't trusted)", (try r.s.shownFor(arena.allocator(), &o.doc)).?.ts_details);
    // Trusted: started again on its own settings.
    r.s.trusted = true;
    try r.s.restart(null);
    try r.frame(0);
    try r.answerInit(caps);
    {
        const opts = (try r.last("initialize")).object.get("params").?.object.get("initializationOptions").?.object;
        try testing.expect(opts.get("tsserver").?.object.get("path") == null);
    }
}

test "JSON schemas (#505): handledSchemaProtocols [] whatever its settings; validation and swala's own schemas pushed; vscode/content from swala's own, a file in the folder, the web only when trusted (cached)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, r.arena.allocator(),
        \\{ "handledSchemaProtocols": ["https", "http", "file"], "provideFormatter": true }
    , .{});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "json", .command = &.{ "vscode-json-language-server", "--stdio" }, .file_types = &.{".json"}, .plugin = "json", .settings = settings, .json_schemas = true },
    };
    r.config.language_servers = &servers;
    try r.tmp.dir.createDirPath(testing.io, "cache");
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    r.s.schema_cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{r.s.root});
    const Fetches = struct {
        var asked: usize = 0;
        fn fetch(_: *zui.Ui.Frame, req: zui.net.Request) zui.net.FetchError!u32 {
            asked += 1;
            std.debug.assert(req.limits.body_bytes == schemas.max_schema);
            std.debug.assert(req.limits.redirects == 0); // followed by swala, each hop checked
            return 70 + @as(u32, @intCast(asked));
        }
    };
    Fetches.asked = 0;
    r.s.fetcher = Fetches.fetch;
    _ = try r.open("a.json", "{}");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "s.json", .data = "{\"type\":\"object\"}" });
    try r.answerInit(caps);
    const init_ = try r.last("initialize");
    const opts = init_.object.get("params").?.object.get("initializationOptions").?.object;
    try testing.expectEqual(0, opts.get("handledSchemaProtocols").?.array.items.len);
    try testing.expect(opts.get("provideFormatter").?.bool);
    const conf = (try r.last("workspace/didChangeConfiguration")).object.get("params").?.object.get("settings").?.object.get("json").?.object;
    try testing.expect(conf.get("validate").?.object.get("enable").?.bool);
    var own: usize = 0;
    for (conf.get("schemas").?.array.items) |a| {
        if (std.mem.eql(u8, a.object.get("url").?.string, "swala://schemas/config.json")) {
            own += 1;
            try testing.expectEqualStrings("swala/config.json", a.object.get("fileMatch").?.array.items[0].string);
        }
    }
    try testing.expectEqual(1, own);
    // swala's own.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"vscode/content\",\"params\":[\"swala://schemas/config.json\"]}}", .{});
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(40)).object.get("result").?.string, "swala config.json") != null);
    // A file in the folder.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"vscode/content\",\"params\":[\"file://{s}/s.json\"]}}", .{r.s.root});
    try testing.expectEqualStrings("{\"type\":\"object\"}", (try r.answerTo(41)).object.get("result").?.string);
    // The web, untrusted: refused saying why, nothing fetched.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"vscode/content\",\"params\":[\"https://example.com/s.json\"]}}", .{});
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(42)).object.get("error").?.object.get("message").?.string, "trusted folder") != null);
    try testing.expectEqual(0, Fetches.asked);
    // Trusted: fetched, answered once it comes, and cached.
    r.s.trusted = true;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":43,\"method\":\"vscode/content\",\"params\":[\"https://example.com/s.json\"]}}", .{});
    try testing.expectEqual(1, Fetches.asked);
    try testing.expectError(error.NotSent, r.answerTo(43));
    r.fetched = &.{.{ .id = 71, .result = .{ .status = 200, .headers = &.{}, .body = "{\"title\":\"web\"}", .url = "https://example.com/s.json" } }};
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqualStrings("{\"title\":\"web\"}", (try r.answerTo(43)).object.get("result").?.string);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":44,\"method\":\"vscode/content\",\"params\":[\"https://example.com/s.json\"]}}", .{});
    try testing.expectEqualStrings("{\"title\":\"web\"}", (try r.answerTo(44)).object.get("result").?.string);
    try testing.expectEqual(1, Fetches.asked);
    // A 404 with nothing cached: refused, the status said.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":45,\"method\":\"vscode/content\",\"params\":[\"https://example.com/gone.json\"]}}", .{});
    r.fetched = &.{.{ .id = 72, .result = .{ .status = 404, .headers = &.{}, .body = "", .url = "https://example.com/gone.json" } }};
    try r.frame(0);
    try r.frame(0);
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(45)).object.get("error").?.object.get("message").?.string, "404") != null);
    // A redirect is followed by swala, one hop at a time: https to https
    // fetched again; then to http refused.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":46,\"method\":\"vscode/content\",\"params\":[\"https://example.com/down.json\"]}}", .{});
    const moved = [_]zui.net.Header{.{ .name = "location", .value = "/moved.json" }};
    r.fetched = &.{.{ .id = 73, .result = .{ .status = 301, .headers = &moved, .body = "", .url = "https://example.com/down.json" } }};
    try r.frame(0);
    try testing.expectEqual(4, Fetches.asked);
    try testing.expectError(error.NotSent, r.answerTo(46));
    const down = [_]zui.net.Header{.{ .name = "location", .value = "http://example.com/plain.json" }};
    r.fetched = &.{.{ .id = 74, .result = .{ .status = 302, .headers = &down, .body = "", .url = "https://example.com/moved.json" } }};
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqual(4, Fetches.asked);
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(46)).object.get("error").?.object.get("message").?.string, "http") != null);
    // A file from outside the folder open on the server: the web refused
    // (the folder's trust isn't its), nothing fetched.
    const sv = r.s.servers.items[0];
    const was = sv.docs.items[0].target;
    sv.docs.items[0].target = "/elsewhere/x.json";
    defer sv.docs.items[0].target = was;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":47,\"method\":\"vscode/content\",\"params\":[\"https://example.com/other.json\"]}}", .{});
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(47)).object.get("error").?.object.get("message").?.string, "outside") != null);
    try testing.expectEqual(4, Fetches.asked);
}

test "JSON schemas (#556 review): a relative Location followed; one deadline across redirects; a file from outside the folder opened while one waits stops it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "json", .command = &.{ "vscode-json-language-server", "--stdio" }, .file_types = &.{".json"}, .plugin = "json", .json_schemas = true },
    };
    r.config.language_servers = &servers;
    try r.tmp.dir.createDirPath(testing.io, "cache");
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    r.s.schema_cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{r.s.root});
    const Fetches = struct {
        var asked: usize = 0;
        var url: [128]u8 = undefined;
        var url_len: usize = 0;
        var total_ms: u32 = 0;
        fn fetch(_: *zui.Ui.Frame, req: zui.net.Request) zui.net.FetchError!u32 {
            asked += 1;
            @memcpy(url[0..req.url.len], req.url);
            url_len = req.url.len;
            total_ms = req.timeouts.total_ms orelse 0;
            return 80 + @as(u32, @intCast(asked));
        }
    };
    Fetches.asked = 0;
    r.s.fetcher = Fetches.fetch;
    r.s.trusted = true;
    _ = try r.open("a.json", "{}");
    try r.answerInit(caps);
    // Relative to where it was: the same folder's next.json.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"vscode/content\",\"params\":[\"https://example.com/v1/s.json?x=1\"]}}", .{});
    try testing.expectEqual(1, Fetches.asked);
    try testing.expectEqual(60_000, Fetches.total_ms);
    const rel = [_]zui.net.Header{.{ .name = "location", .value = "next.json" }};
    r.fetched = &.{.{ .id = 81, .result = .{ .status = 302, .headers = &rel, .body = "", .url = "https://example.com/v1/s.json?x=1" } }};
    try r.frame(20_000);
    try testing.expectEqual(2, Fetches.asked);
    try testing.expectEqualStrings("https://example.com/v1/next.json", Fetches.url[0..Fetches.url_len]);
    // What's left of the minute, not a fresh one.
    try testing.expect(Fetches.total_ms <= 40_000);
    // Past the minute: given up, no third fetch.
    const again = [_]zui.net.Header{.{ .name = "location", .value = "/third.json" }};
    r.fetched = &.{.{ .id = 82, .result = .{ .status = 302, .headers = &again, .body = "", .url = "https://example.com/v1/next.json" } }};
    try r.frame(41_000);
    try r.frame(0);
    try testing.expectEqual(2, Fetches.asked);
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(50)).object.get("error").?.object.get("message").?.string, "long") != null);
    // A file from outside the folder opened while one waits: its
    // redirect not followed, its answer not given.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"vscode/content\",\"params\":[\"https://example.com/o.json\"]}}", .{});
    try testing.expectEqual(3, Fetches.asked);
    const sv = r.s.servers.items[0];
    const was = sv.docs.items[0].target;
    sv.docs.items[0].target = "/elsewhere/x.json";
    defer sv.docs.items[0].target = was;
    r.fetched = &.{.{ .id = 83, .result = .{ .status = 302, .headers = &again, .body = "", .url = "https://example.com/o.json" } }};
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqual(3, Fetches.asked);
    try testing.expect(std.mem.indexOf(u8, (try r.answerTo(51)).object.get("error").?.object.get("message").?.string, "outside") != null);
}

test "a server's packages (#359): ${download:<name>} in its settings is that package's folder beside its program" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const with = [_]download.Package{.{ .name = "typescript", .url = "https://example.org/t.tgz", .sha256 = @splat(2), .size = 5 }};
    const dl: Download = .{ .url = "https://example.org/ts.tgz", .sha256 = @splat(1), .size = 10, .format = .tar_gz, .program = "lib/cli.mjs", .whole = true, .with = &with };
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, r.arena.allocator(),
        \\{ "tsserver": { "fallbackPath": "${download:typescript}/lib" } }
    , .{});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = &.{"/u/servers/typescript/bin/tsls"}, .file_types = &.{".ts"}, .plugin = "typescript", .download = dl, .settings = settings },
    };
    r.config.language_servers = &servers;
    r.f.fail = error.NotFound;
    _ = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    const sv = r.s.offer().?;
    try testing.expectEqualStrings("/u/servers/typescript/bin/tsls.with/typescript/lib", sv.init_options.?.value.object.get("tsserver").?.object.get("fallbackPath").?.string);
}

test "a server's packages (#379 review): binary.path set: ${download:<name>} is still beside the plugin's own copy, where the download put it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const with = [_]download.Package{.{ .name = "typescript", .url = "https://example.org/t.tgz", .sha256 = @splat(2), .size = 5 }};
    const dl: Download = .{ .url = "https://example.org/ts.tgz", .sha256 = @splat(1), .size = 10, .format = .tar_gz, .program = "lib/cli.mjs", .whole = true, .with = &with };
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, r.arena.allocator(),
        \\{ "tsserver": { "fallbackPath": "${download:typescript}/lib" } }
    , .{});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = &.{"/u/servers/typescript/bin/tsls"}, .file_types = &.{".ts"}, .plugin = "typescript", .download = dl, .settings = settings, .binary = .{ .path = "/opt/tools/custom-tsls" } },
    };
    r.config.language_servers = &servers;
    r.f.fail = error.NotFound;
    _ = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    const sv = for (r.s.servers.items) |x| {
        if (std.mem.eql(u8, x.language, "typescript")) break x;
    } else return error.TestNoServer;
    try testing.expectEqualStrings("/u/servers/typescript/bin/tsls.with/typescript/lib", sv.init_options.?.value.object.get("tsserver").?.object.get("fallbackPath").?.string);
}

test "a server's packages (#359): its own copy there but a package not (installed before it had one): offered again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/bin/sh\n" });
    const program = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    const with = [_]download.Package{.{ .name = "typescript", .url = "https://example.org/t.tgz", .sha256 = @splat(2), .size = 5 }};
    const dl: Download = .{ .url = "https://example.org/ts.tgz", .sha256 = @splat(1), .size = 10, .format = .tar_gz, .program = "package/lib/cli.mjs", .with = &with };
    const cmd = try a.dupe([]const u8, &.{program});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .download = dl },
    };
    r.config.language_servers = &servers;
    _ = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    try testing.expectEqual(0, r.f.launches);
    const sv = r.s.offer() orelse return error.TestNotOffered;
    // Once it's there, it runs.
    try r.tmp.dir.createDirPath(testing.io, "ts/bin/tsls.with/typescript");
    try testing.expect(r.s.installed(sv));
    try testing.expectEqual(1, r.f.launches);
}

test "untrusted settings (#547): a package they name not installed: not started in an untrusted folder, whichever program would run; offered" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/bin/sh\n" });
    const program = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    const with = [_]download.Package{.{ .name = "typescript", .url = "https://example.org/t.tgz", .sha256 = @splat(2), .size = 5 }};
    const dl: Download = .{ .url = "https://example.org/ts.tgz", .sha256 = @splat(1), .size = 10, .format = .tar_gz, .program = "package/lib/cli.mjs", .with = &with };
    const cmd = try a.dupe([]const u8, &.{program});
    const untrusted = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{ "tsserver": { "path": "${download:typescript}/lib/tsserver.js" } }
    , .{});
    // The user's own program: not the plugin's copy, the package looked
    // for beside the copy all the same.
    try r.tmp.dir.createDirPath(testing.io, "mine");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "mine/tsls", .data = "#!/bin/sh\n" });
    try r.tmp.dir.createDirPath(testing.io, "mine/tsls.with/typescript");
    const mine = try std.fmt.allocPrint(a, "{s}/mine/tsls", .{root});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .download = dl, .untrusted_settings = untrusted, .binary = .{ .path = mine } },
    };
    r.config.language_servers = &servers;
    r.s.trusted = false;
    _ = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    try testing.expectEqual(0, r.f.launches);
    _ = r.s.offer() orelse return error.TestNotOffered;
    // Trusted: its own settings, nothing missing.
    r.s.trusted = true;
    try r.s.restart(null);
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
}

test "untrusted settings (#547): a ${download:...} left unfilled (no download to fill it) keeps the server from starting in an untrusted folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const untrusted = try std.json.parseFromSliceLeaky(std.json.Value, r.arena.allocator(),
        \\{ "tsserver": { "path": "${download:typescript}/lib/tsserver.js" } }
    , .{});
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = &.{ "typescript-language-server", "--stdio" }, .file_types = &.{".ts"}, .plugin = "typescript", .untrusted_settings = untrusted },
    };
    r.config.language_servers = &servers;
    r.s.trusted = false;
    _ = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    try testing.expectEqual(0, r.f.launches);
    r.s.trusted = true;
    try r.s.restart(null);
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
}

test "node runtime (#259): a plugin's own copy with no Node to run it is offered swala's; once in place it runs the server" {
    if (builtin.os.tag != .linux or runtime_.node == null) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    // The plugin's copy is there; no Node on PATH (no environment).
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/usr/bin/env node\n", .flags = .{ .permissions = .executable_file } });
    const cmd = try a.alloc([]const u8, 2);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    cmd[1] = "--stdio";
    const servers = [_]@import("../config.zig").LanguageServer{.{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .runtime = .node }};
    r.config.language_servers = &servers;
    r.s.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    _ = try r.open("a.ts", "let x = 1;\n");
    try r.frame(0);
    const sv = r.s.offer().?;
    try testing.expect(sv.wants_runtime);
    try testing.expectEqual(0, r.f.launches);
    // swala's own Node in place: the server starts, run by it.
    const own = try std.fmt.allocPrint(a, "runtimes/node-v{s}/bin", .{runtime_.node_version});
    try r.tmp.dir.createDirPath(testing.io, own);
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/node", .{own}), .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try testing.expect(r.s.runtimeInstalled());
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    try testing.expect(r.s.offer() == null);
    try testing.expect(std.mem.endsWith(u8, sv.tool.node.?, "/bin/node"));
}

fn fakeJava(dir: std.Io.Dir, sub: []const u8, feature: []const u8) !void {
    try dir.createDirPath(testing.io, sub);
    var p: [256]u8 = undefined;
    var t: [256]u8 = undefined;
    try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&p, "{s}/java", .{sub}), .data = try std.fmt.bufPrint(&t, "#!/bin/sh\necho 'openjdk {s}.0.5 2024-10-15 LTS'\n", .{feature}), .flags = .{ .permissions = .executable_file } });
}

test "java runtime (#604): PATH's Java 17 passed over, swala's own wanted; once in place it runs the copy, never PATH's program of its name" {
    if (builtin.os.tag != .linux or runtime_.java() == null) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "jv/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "jv/bin/jdtls", .data = "jar", .flags = .{ .permissions = .executable_file } });
    try fakeJava(r.tmp.dir, "sys", "17");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "sys/jdtls", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/sys", .{root}));
    r.s.files.env = &env;
    defer r.s.files.env = null;
    const cmd = try a.alloc([]const u8, 3);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/jv/bin/jdtls", .{root});
    cmd[1] = "-jar";
    cmd[2] = "${package}/launcher.jar";
    const servers = [_]@import("../config.zig").LanguageServer{.{ .language = "java", .command = cmd, .file_types = &.{".java"}, .plugin = "java", .runtime = .java }};
    r.config.language_servers = &servers;
    r.s.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    _ = try r.open("A.java", "class A {}\n");
    try r.frame(0);
    const sv = r.s.offer().?;
    try testing.expect(sv.wants_runtime);
    try testing.expectEqual(0, r.f.launches);
    // swala's own in place, as the download bar installs it.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    try fakeJava(r.tmp.dir, try runtime_.javaDir(&dir_buf, "runtimes"), "21");
    try testing.expect(r.s.runtimeInstalled());
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    try testing.expect(r.s.offer() == null);
    try testing.expect(std.mem.endsWith(u8, sv.tool.java.?, try std.fmt.allocPrint(a, "/runtimes/java-{s}/java", .{runtime_.java_version})));
    try testing.expect(sv.tool.node == null);
}

test "java runtime (#604 review): its copy not downloaded yet, a program of its name on PATH isn't run with the JVM's arguments; the download offered" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "sys");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "sys/jdtls", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/sys", .{root}));
    r.s.files.env = &env;
    defer r.s.files.env = null;
    const cmd = try a.alloc([]const u8, 3);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/jv/bin/jdtls", .{root});
    cmd[1] = "-jar";
    cmd[2] = "${package}/launcher.jar";
    const hash: [32]u8 = @splat(1);
    const servers = [_]@import("../config.zig").LanguageServer{.{ .language = "java", .command = cmd, .file_types = &.{".java"}, .plugin = "java", .runtime = .java, .download = .{ .url = "https://e.org/j.tar.gz", .sha256 = hash, .size = 1, .format = .tar_gz, .program = "launcher.jar", .whole = true } }};
    r.config.language_servers = &servers;
    _ = try r.open("A.java", "class A {}\n");
    try r.frame(0);
    try testing.expectEqual(0, r.f.launches);
    try testing.expect(r.s.offer().?.wants_download);
}

test "java runtime (#604): JAVA_HOME's Java first when new enough, then PATH's; a relative JAVA_HOME ignored" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try fakeJava(r.tmp.dir, "home21/bin", "21");
    try fakeJava(r.tmp.dir, "sys", "25");
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/sys", .{root}));
    try env.process.put("JAVA_HOME", try std.fmt.allocPrint(a, "{s}/home21", .{root}));
    r.s.files.env = &env;
    defer r.s.files.env = null;
    try testing.expect(std.mem.endsWith(u8, r.s.javaPath().?, "/home21/bin/java"));
    r.s.forgetRuntimes();
    try env.process.put("JAVA_HOME", "home21");
    try testing.expect(std.mem.endsWith(u8, r.s.javaPath().?, "/sys/java"));
    r.s.forgetRuntimes();
    // JAVA_HOME's too old: PATH's.
    try fakeJava(r.tmp.dir, "home17/bin", "17");
    try env.process.put("JAVA_HOME", try std.fmt.allocPrint(a, "{s}/home17", .{root}));
    try testing.expect(std.mem.endsWith(u8, r.s.javaPath().?, "/sys/java"));
}

test "node runtime (#298 review): a server of the same name on PATH, or a binary.path, runs without Node; none offered" {
    if (builtin.os.tag != .linux or runtime_.node == null) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    // The plugin's copy is there, and the system's on PATH; no Node.
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/usr/bin/env node\n", .flags = .{ .permissions = .executable_file } });
    try r.tmp.dir.createDirPath(testing.io, "sys");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "sys/tsls", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/sys", .{root}));
    r.s.files.env = &env;
    defer r.s.files.env = null;
    const cmd = try a.alloc([]const u8, 2);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    cmd[1] = "--stdio";
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .runtime = .node },
        .{ .language = "javascript", .command = cmd, .file_types = &.{".js"}, .plugin = "typescript", .runtime = .node, .binary = .{ .path = try std.fmt.allocPrint(a, "{s}/sys/tsls", .{root}), .ignore_system_path = true } },
    };
    r.config.language_servers = &servers;
    r.s.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    _ = try r.open("a.ts", "let x = 1;\n");
    _ = try r.open("b.js", "let y = 1;\n");
    try r.frame(0);
    try testing.expect(r.s.offer() == null);
    try testing.expectEqual(2, r.f.launches);
}

test "node runtime (#332 review): the PATH looked on is the server's own (binary.env): a program of its name elsewhere doesn't skip Node" {
    if (builtin.os.tag != .linux or runtime_.node == null) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    try r.tmp.dir.createDirPath(testing.io, "ts/bin");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "ts/bin/tsls", .data = "#!/usr/bin/env node\n", .flags = .{ .permissions = .executable_file } });
    try r.tmp.dir.createDirPath(testing.io, "sys");
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "sys/tsls", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try r.tmp.dir.createDirPath(testing.io, "empty");
    var env: env_probe.Env = .{ .gpa = testing.allocator, .process = .init(testing.allocator) };
    defer env.deinit();
    try env.process.put("PATH", try std.fmt.allocPrint(a, "{s}/sys", .{root}));
    r.s.files.env = &env;
    defer r.s.files.env = null;
    const cmd = try a.alloc([]const u8, 2);
    cmd[0] = try std.fmt.allocPrint(a, "{s}/ts/bin/tsls", .{root});
    cmd[1] = "--stdio";
    const vars = [_]env_probe.Var{.{ .name = "PATH", .value = try std.fmt.allocPrint(a, "{s}/empty", .{root}) }};
    const servers = [_]@import("../config.zig").LanguageServer{
        .{ .language = "typescript", .command = cmd, .file_types = &.{".ts"}, .plugin = "typescript", .runtime = .node, .binary = .{ .env = &vars } },
    };
    r.config.language_servers = &servers;
    r.s.runtimes = try std.fmt.allocPrint(a, "{s}/runtimes", .{root});
    _ = try r.open("a.ts", "let x = 1;\n");
    try r.frame(0);
    // Its PATH has no tsls: the plugin's copy runs, and wants Node.
    try testing.expect(r.s.offer() != null);
    try testing.expectEqual(0, r.f.launches);
}

fn newServerOnce(gpa: std.mem.Allocator) !void {
    const plugin = @import("../plugin.zig");
    const props = [_]plugin.Setting{.{ .key = "p.mode", .default = .{ .string = "fast" }, .server = "srv" }};
    const p: plugin.Plugin = .{ .id = "p", .name = "P", .version = "1", .path = "/p", .source = .user, .settings = .{ .properties = &props } };
    const enabled = [_]*const plugin.Plugin{&p};
    const servers = [_]@import("../config.zig").LanguageServer{.{ .language = "zig", .command = &.{"zls"}, .plugin = "p", .server = "srv" }};
    var config: Config = .{};
    config.enabled = &enabled;
    config.language_servers = &servers;
    var s: Servers = undefined;
    s.gpa = gpa;
    s.config = &config;
    s.servers = .empty;
    s.schema_waits = .empty;
    s.trusted = true;
    defer {
        for (s.servers.items) |sv| s.freeServer(sv);
        s.servers.deinit(gpa);
    }
    _ = try s.newServer(.{ .language = "zig", .command = &.{"zls"}, .install_hint = "get it", .download = .{ .url = "https://x/zls.tar.gz", .sha256 = @splat(0), .size = 1, .format = .tar_gz, .program = "zls" } });
}

/// The testing allocator, never growing in place: what Zig 0.17.1's
/// `checkAllAllocationFailures` does itself. Under 0.17.0 whether a list
/// grows in place depends on where the allocator put it, so the count of
/// allocations changes run to run (`NondeterministicMemoryUsage`).
const NoResize = struct {
    fn allocator() std.mem.Allocator {
        return .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(_: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(n, al, ra);
    }
    fn free(_: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, al, ra);
    }
};

test "out of memory anywhere making a server (#298 review): an error, no half-made server listed, nothing leaked" {
    try testing.checkAllAllocationFailures(NoResize.allocator(), newServerOnce, .{});
}

test "watchIn (#379 review): with zui's watches full, a server's stdin takes its stderr's place; a failed watch is tried again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var sources = zui.Sources.init(std.testing.allocator);
    defer sources.deinit();
    var pipes: [3][2]i32 = undefined;
    for (&pipes) |*p| try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(p, .{ .NONBLOCK = true })));
    defer for (pipes) |p| {
        _ = linux.close(p[0]);
        _ = linux.close(p[1]);
    };
    var argv0 = "fake".*;
    var argv = [_][]u8{&argv0};
    var sv: Server = undefined;
    sv.argv = &argv;
    sv.watched_from = -1;
    sv.watched_err = -1;
    sv.watched_to = -1;
    sv.client = .init(std.testing.allocator);
    defer sv.client.out.deinit(std.testing.allocator);
    sv.client.state = .ready;
    sv.client.from = .{ .fd = pipes[0][0] };
    sv.client.err = .{ .fd = pipes[1][0] };
    sv.client.to = .{ .fd = pipes[2][1] };
    // Others hold all but two of zui's watches.
    var dummy: [zui.Sources.max_fds - 2]i32 = undefined;
    for (&dummy) |*d| {
        d.* = @intCast(linux.eventfd(0, linux.EFD.NONBLOCK));
        try sources.watchFd(d.*, .{ .readable = true });
    }
    defer for (dummy) |d| {
        sources.unwatchFd(d);
        _ = linux.close(d);
    };
    watchIn(&sources, &sv);
    try std.testing.expectEqual(pipes[0][0], sv.watched_from);
    try std.testing.expectEqual(pipes[1][0], sv.watched_err);
    // Output waits: stdin can't wait for room, stderr gives way.
    try sv.client.out.appendSlice(std.testing.allocator, "x");
    watchIn(&sources, &sv);
    try std.testing.expectEqual(pipes[2][1], sv.watched_to);
    try std.testing.expectEqual(-1, sv.watched_err);
    // Written: stdin unwatched, stderr watched again.
    sv.client.written = 1;
    watchIn(&sources, &sv);
    try std.testing.expectEqual(-1, sv.watched_to);
    try std.testing.expectEqual(pipes[1][0], sv.watched_err);
}

/// Two fakes, launched by program: `addon` the second, any other the first.
const TwoFakes = struct {
    main: *fake.Fake,
    addon: fake.Fake,

    fn launch(t: *TwoFakes) Client.Launch {
        return .{ .ctx = t, .call = call };
    }

    fn call(ctx: *anyopaque, argv: []const []const u8, tool: ?*Client.Tool) Client.LaunchError!Client.Pipes {
        const t: *TwoFakes = @ptrCast(@alignCast(ctx));
        const into = if (argv.len > 0 and std.mem.eql(u8, argv[0], "addon")) &t.addon else t.main;
        return into.launch().call(into, argv, tool);
    }
};

test "add-ons (#403): a file's add-on server runs beside its own: both told of it and its edits, diagnostics kept apart, completions merged; hover only the main's; one dying leaves the other" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    // The main server a plugin's, with settings of its own.
    const plugin = @import("../plugin.zig");
    const props = [_]plugin.Setting{.{ .key = "css.mainOnly", .default = .{ .boolean = true }, .server = "css-ls" }};
    const p: plugin.Plugin = .{ .id = "css", .name = "CSS", .version = "1", .path = "/p", .source = .user, .settings = .{ .properties = &props } };
    const enabled = [_]*const plugin.Plugin{&p};
    const mains = [_]@import("../config.zig").LanguageServer{.{ .language = "css", .command = &.{"main"}, .file_types = &.{".css"}, .plugin = "css", .server = "css-ls" }};
    r.config.enabled = &enabled;
    r.config.language_servers = &mains;
    var two: TwoFakes = .{ .main = &r.f, .addon = .init(testing.allocator) };
    defer two.addon.deinit();
    r.s.launch = two.launch();
    const add_ons = [_]@import("../config.zig").LanguageServer{.{ .language = "css", .command = &.{"addon"}, .file_types = &.{".css"}, .plugin = "emmet", .server = "emmet", .add_on = true, .add_on_name = "emmet:emmet" }};
    r.config.add_ons = &add_ons;
    const g = &two.addon;
    const o = try r.open("a.css", "a { }");
    try r.frame(0);
    try testing.expectEqual(1, r.f.launches);
    try testing.expectEqual(1, g.launches);
    // Both answer initialize; both get the file.
    const completes = "{\"capabilities\":{\"textDocumentSync\":2,\"completionProvider\":{},\"hoverProvider\":true}}";
    try r.frame(0);
    g.flush();
    _ = try g.received();
    const gi = (try g.named(g.seen.items, "initialize"))[0];
    try g.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ gi.object.get("id").?.integer, completes }));
    try r.answerInit(completes);
    for (0..3) |_| {
        g.flush();
        try r.frame(0);
        _ = try g.received();
    }
    try testing.expectEqual(1, r.count("textDocument/didOpen"));
    try testing.expectEqual(1, (try g.named(g.seen.items, "textDocument/didOpen")).len);
    // An edit reaches both.
    try o.doc.editor.buffer.edit(0, &.{.{ .from = 4, .to = 4, .text = "x" }});
    try r.frame(0);
    _ = try g.received();
    try testing.expect(r.count("textDocument/didChange") >= 1);
    try testing.expect((try g.named(g.seen.items, "textDocument/didChange")).len >= 1);
    // Diagnostics from each, apart.
    var uri_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "file://{s}/a.css", .{r.s.root});
    const diag = "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"message\":\"{s}\"}}]}}}}";
    try r.f.send(try std.fmt.allocPrint(r.arena.allocator(), diag, .{ uri, "main says" }));
    try g.send(try std.fmt.allocPrint(r.arena.allocator(), diag, .{ uri, "addon says" }));
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqualStrings("main says", only(&o.doc.editor.decorations, "lsp:css")[0].message);
    try testing.expectEqualStrings("addon says", only(&o.doc.editor.decorations, "lsp:css:emmet:emmet")[0].message);
    // Completion asked of both, merged as they come.
    try testing.expect(try r.s.askCompletion(&o.doc, 1, null));
    try r.frame(0);
    _ = try g.received();
    const mid = (try r.last("textDocument/completion")).object.get("id").?.integer;
    const gc = try g.named(g.seen.items, "textDocument/completion");
    const gid = gc[gc.len - 1].object.get("id").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"label\":\"zulu\"}}]}}", .{mid});
    try testing.expect(r.s.completion.waiting());
    try g.send(try std.fmt.allocPrint(r.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"label\":\"alpha\"}}]}}", .{gid}));
    try r.frame(0);
    try testing.expect(!r.s.completion.waiting());
    try testing.expectEqual(2, r.s.completion.items.len);
    // The first answer's rows keep their places (#481 review).
    try testing.expectEqualStrings("zulu", r.s.completion.items[0].label);
    try testing.expectEqualStrings("alpha", r.s.completion.items[1].label);
    // Hover goes to the main server alone.
    const hovers = (try g.named(g.seen.items, "textDocument/hover")).len;
    try testing.expect(try r.s.askHover(&o.doc, 1, true));
    try r.frame(0);
    _ = try g.received();
    try testing.expectEqual(1, r.count("textDocument/hover"));
    try testing.expectEqual(hovers, (try g.named(g.seen.items, "textDocument/hover")).len);
    // The main server's settings are its, never the add-on's.
    for (r.s.servers.items) |sv| {
        const conf = sv.client.configuration;
        if (sv.add_on == null) {
            const text = try std.json.Stringify.valueAlloc(r.arena.allocator(), conf.?.value, .{});
            try testing.expect(std.mem.indexOf(u8, text, "mainOnly") != null);
        } else try testing.expect(conf == null);
    }
    // The add-on dies: the main's decorations stay.
    g.closeOut();
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqual(0, only(&o.doc.editor.decorations, "lsp:css:emmet:emmet").len);
    try testing.expectEqualStrings("main says", only(&o.doc.editor.decorations, "lsp:css")[0].message);
    // Its plugin turned off (#481 review): stopped, not asked again.
    r.config.add_ons = &.{};
    try r.s.reconfigure(null);
    try testing.expectEqual(1, r.s.servers.items.len);
    try testing.expect(r.s.servers.items[0].add_on == null);
    try testing.expect(!try r.s.askCompletion(&o.doc, 1, null) or r.s.completion.others_len == 0);
}

test "add-ons (#481 review): two plugins' add-ons of the same server name are two servers" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{\"language_servers\":{\"css\":null}}");
    defer r.deinit();
    var two: TwoFakes = .{ .main = &r.f, .addon = .init(testing.allocator) };
    defer two.addon.deinit();
    r.s.launch = two.launch();
    const add_ons = [_]@import("../config.zig").LanguageServer{
        .{ .language = "css", .command = &.{"addon"}, .file_types = &.{".css"}, .plugin = "one", .server = "server", .add_on = true, .add_on_name = "one:server" },
        .{ .language = "css", .command = &.{"addon"}, .file_types = &.{".css"}, .plugin = "two", .server = "server", .add_on = true, .add_on_name = "two:server" },
    };
    r.config.add_ons = &add_ons;
    _ = try r.open("a.css", "a { }");
    try r.frame(0);
    try testing.expectEqual(2, two.addon.launches);
    try testing.expectEqual(2, r.s.servers.items.len);
    try testing.expectEqualStrings("lsp:css:one:server", r.s.servers.items[0].source);
    try testing.expectEqualStrings("lsp:css:two:server", r.s.servers.items[1].source);
}

test "add-ons (#481 review): one no longer among a file's add-ons lets the file go" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init("{\"language_servers\":{\"css\":null}}");
    defer r.deinit();
    const first = [_]@import("../config.zig").LanguageServer{.{ .language = "css", .command = &.{"addon"}, .file_types = &.{".css"}, .plugin = "one", .server = "s", .add_on = true, .add_on_name = "one:s" }};
    r.config.add_ons = &first;
    const o = try r.open("a.css", "a { }");
    try r.frame(0);
    try r.answerInit("{\"capabilities\":{\"textDocumentSync\":2}}");
    try testing.expectEqual(1, r.count("textDocument/didOpen"));
    try testing.expectEqual(1, r.s.servers.items[0].docs.items.len);
    try o.doc.editor.decorations.set(&o.doc.editor.buffer, r.s.servers.items[0].source, &.{.{ .from = 0, .to = 1, .tone = .warning, .message = "old" }});
    // Its file types now another's: closed on it, its decorations gone.
    const other = [_]@import("../config.zig").LanguageServer{.{ .language = "css", .command = &.{"addon"}, .file_types = &.{".scss"}, .plugin = "one", .server = "s", .add_on = true, .add_on_name = "one:s" }};
    r.config.add_ons = &other;
    try r.frame(0);
    try testing.expectEqual(1, r.count("textDocument/didClose"));
    try testing.expectEqual(0, r.s.servers.items[0].docs.items.len);
    try testing.expectEqual(0, only(&o.doc.editor.decorations, "lsp:css:one:s").len);
}

test "shownFor (#537): typescript-language-server's tsserver version and where it comes from" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "typescript": { "command": ["tls"], "file_types": [".ts"] } } }
    );
    defer r.deinit();
    const o = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    try r.answerInit("{\"capabilities\":{}}");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, (try r.s.shownFor(arena.allocator(), &o.doc)).?.ts);
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":\"5.9.3\",\"source\":\"workspace\"}}}}", .{});
    const shown = (try r.s.shownFor(arena.allocator(), &o.doc)).?;
    try testing.expectEqualStrings("TS 5.9.3", shown.ts.?);
    try testing.expectEqualStrings("TypeScript 5.9.3: the project's (node_modules/typescript)", shown.ts_details);
}

test "reconfigure (#537): a server whose command or settings changed starts again with them; unchanged, it's left running" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "typescript": { "command": ["tls"], "file_types": [".ts"], "settings": { "tsserver": { "fallbackPath": "/a" } } } } }
    );
    defer r.deinit();
    _ = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    try r.answerInit("{\"capabilities\":{}}");
    try testing.expectEqual(1, r.count("initialize"));
    // The same settings read again: nothing restarts.
    try r.s.reconfigure(null);
    try r.frame(0);
    try testing.expectEqual(1, r.count("initialize"));
    r.config.deinit();
    r.config = try Config.parse(testing.allocator,
        \\{ "language_servers": { "typescript": { "command": ["tls"], "file_types": [".ts"], "settings": { "tsserver": { "fallbackPath": "/a", "path": "/b" } } } } }
    , "config.json");
    try r.s.reconfigure(null);
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqual(2, r.count("initialize"));
    const opts = (try r.last("initialize")).object.get("params").?.object.get("initializationOptions").?;
    try testing.expectEqualStrings("/b", opts.object.get("tsserver").?.object.get("path").?.string);
}

test "shownFor (#537): the typescript plugin's tsc7 is TypeScript 7" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(
        \\{ "language_servers": { "typescript": { "command": ["/opt/tsc7", "--lsp", "--stdio"], "file_types": [".ts"] } } }
    );
    defer r.deinit();
    const o = try r.open("a.ts", "let a = 1;\n");
    try r.frame(0);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const shown = (try r.s.shownFor(arena.allocator(), &o.doc)).?;
    try testing.expectEqualStrings("TS 7", shown.ts.?);
    try testing.expectEqualStrings("TypeScript 7: swala's native tsc", shown.ts_details);
}

test "reconfigure (#537 review): a Zig server unchanged runs on, turned off stops" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    _ = try r.open("a.zig", "const a = 1;\n");
    try r.frame(0);
    try r.answerInit("{\"capabilities\":{}}");
    try r.s.reconfigure(null);
    try r.frame(0);
    try testing.expectEqual(1, r.count("initialize"));
    try testing.expectEqual(1, r.s.servers.items.len);
    r.config.deinit();
    r.config = try Config.parse(testing.allocator, "{ \"language_servers\": { \"zig\": null } }", "config.json");
    try r.s.reconfigure(null);
    try r.frame(0);
    try r.frame(0);
    try testing.expectEqual(0, r.s.servers.items.len);
    try testing.expectEqual(1, r.count("initialize"));
}

test "jsonSettings (#505 review): validate and format on unless turned off, their other keys kept; json.schemas then swala's own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const given = try std.json.parseFromSliceLeaky(std.json.Value, a, "{ \"json\": { \"validate\": { \"enable\": false, \"comments\": \"ignore\" } }, \"http\": { \"proxy\": \"\" } }", .{});
    const map = try std.json.parseFromSliceLeaky(std.json.Value, a, "{ \"*.app.json\": \"https://x/app.json\", \"bad\": 3 }", .{});
    const v = (try jsonSettings(a, given, map)).?;
    const json = v.object.get("json").?.object;
    try testing.expect(!json.get("validate").?.object.get("enable").?.bool);
    try testing.expectEqualStrings("ignore", json.get("validate").?.object.get("comments").?.string);
    try testing.expect(json.get("format").?.object.get("enable").?.bool);
    try testing.expect(v.object.get("http") != null);
    const list = json.get("schemas").?.array.items;
    try testing.expectEqual(1 + own_associations.len, list.len);
    try testing.expectEqualStrings("*.app.json", list[0].object.get("fileMatch").?.array.items[0].string);
    try testing.expectEqualStrings("swala://schemas/config.json", list[1].object.get("url").?.string);
}

/// #570's server: code lenses, resolved on request.
const caps_570 = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":true},\"codeLensProvider\":{\"resolveProvider\":true},\"referencesProvider\":true,\"executeCommandProvider\":{\"commands\":[\"zls.run\"]}}}";

test "code lens (#570): asked once per text; the answer lands on its lines through edits made meanwhile; an edit or a refresh asks again; off drops them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "fn a() {}\ntest \"b\" {}\n");
    try r.frame(0);
    try r.answerInit(caps_570);
    try r.s.askCodeLens(&o.doc);
    try r.s.askCodeLens(&o.doc); // the same text: not asked again
    try r.frame(0);
    try testing.expectEqual(1, r.count("textDocument/codeLens"));
    // A line typed above while it waits: the lens follows its line.
    try o.doc.editor.run(0, .{ .select = .{ .tail = 0, .head = 0 } });
    try o.doc.editor.run(0, .{ .insert = .{ .text = "// x\n" } });
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":1,\"character\":0}}}},\"command\":{{\"title\":\"Run test\",\"command\":\"zls.run\"}}}}]}}", .{try idOf(&r, "textDocument/codeLens")});
    const got = o.doc.editor.lenses.of("lsp:zig");
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("Run test", got[0].title);
    try testing.expectEqual(15, got[0].at); // "test" now on line 3
    try r.s.askCodeLens(&o.doc); // the text moved since it was asked
    try r.frame(0);
    try testing.expectEqual(2, r.count("textDocument/codeLens"));
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[]}}", .{try idOf(&r, "textDocument/codeLens")});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"workspace/codeLens/refresh\"}}", .{});
    try r.s.askCodeLens(&o.doc); // no edit, but refreshed
    try r.frame(0);
    try testing.expectEqual(3, r.count("textDocument/codeLens"));
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}}}},\"command\":{{\"title\":\"x\",\"command\":\"y\"}}}}]}}", .{try idOf(&r, "textDocument/codeLens")});
    try testing.expect(o.doc.editor.lenses.any());
    r.s.dropLenses();
    try testing.expect(!o.doc.editor.lenses.any());
}

test "code lens (#570): unresolved lenses in range resolved, at most max_resolving at once; a resolve for a set replaced since dropped" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..20) |_| try text.appendSlice(testing.allocator, "fn f() {}\n");
    const o = try r.open("b.zig", text.items);
    try r.frame(0);
    try r.answerInit(caps_570);
    try r.s.askCodeLens(&o.doc);
    try r.frame(0);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    for (0..20) |k| try reply.print(testing.allocator, "{s}{{\"range\":{{\"start\":{{\"line\":{d},\"character\":0}}}},\"data\":{d}}}", .{ if (k == 0) "" else ",", k, k });
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{s}]}}", .{ try idOf(&r, "textDocument/codeLens"), reply.items });
    try r.s.resolveLenses(&o.doc, 0, 15 * 10); // lines 0..14
    try r.frame(0);
    try testing.expectEqual(max_resolving, r.count("codeLens/resolve"));
    try r.s.resolveLenses(&o.doc, 0, 15 * 10); // the same in flight: none more
    try r.frame(0);
    try testing.expectEqual(max_resolving, r.count("codeLens/resolve"));
    const first = try idOf(&r, "codeLens/resolve");
    const data = (try r.last("codeLens/resolve")).object.get("params").?.object.get("data").?.integer;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"range\":{{\"start\":{{\"line\":{d}}}}},\"command\":{{\"title\":\"2 references\",\"command\":\"zls.refs\"}}}}}}", .{ first, data });
    try testing.expectEqualStrings("2 references", o.doc.editor.lenses.of("lsp:zig")[@intCast(data)].title);
    // A new set: the answers still out are for the old one.
    try o.doc.editor.run(0, .{ .insert = .{ .text = "x" } });
    try r.s.askCodeLens(&o.doc);
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":0}}}},\"data\":0}}]}}", .{try idOf(&r, "textDocument/codeLens")});
    const stale = for (r.log()) |m| {
        const mm = m.object.get("method") orelse continue;
        if (mm == .string and std.mem.eql(u8, mm.string, "codeLens/resolve") and m.object.get("params").?.object.get("data").?.integer == 0) break m.object.get("id").?.integer;
    } else return error.NotSent;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"range\":{{\"start\":{{\"line\":0}}}},\"command\":{{\"title\":\"old\",\"command\":\"o\"}}}}}}", .{stale});
    try testing.expectEqualStrings("", o.doc.editor.lenses.of("lsp:zig")[0].title);
}

test "code lens (#570): runLens sends the command to the server; showReferences finds references there; unresolved says so; a refusal is said" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "const foo = 1;\nconst x = foo;\n");
    try r.frame(0);
    try r.answerInit(caps_570);
    try r.s.askCodeLens(&o.doc);
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[" ++
        "{{\"range\":{{\"start\":{{\"line\":0}}}},\"command\":{{\"title\":\"Run\",\"command\":\"zls.run\",\"arguments\":[\"a\",2]}}}}," ++
        "{{\"range\":{{\"start\":{{\"line\":0}}}},\"command\":{{\"title\":\"1 reference\",\"command\":\"editor.action.showReferences\",\"arguments\":[\"file:///b.zig\",{{\"line\":0,\"character\":6}},[]]}}}}," ++
        "{{\"range\":{{\"start\":{{\"line\":1}}}},\"data\":1}}]}}", .{try idOf(&r, "textDocument/codeLens")});
    try testing.expectEqual(null, try r.s.runLens(&o.doc, "lsp:zig", 0));
    try r.frame(0);
    const run = (try r.last("workspace/executeCommand")).object.get("params").?.object;
    try testing.expectEqualStrings("zls.run", run.get("command").?.string);
    try testing.expectEqual(2, run.get("arguments").?.array.items[1].integer);
    try testing.expectEqual(null, try r.s.runLens(&o.doc, "lsp:zig", 1));
    try r.frame(0);
    try testing.expectEqual(1, r.count("textDocument/references"));
    try testing.expectEqual(1, r.count("workspace/executeCommand")); // not sent
    try testing.expectEqualStrings("This lens isn't ready yet.", (try r.s.runLens(&o.doc, "lsp:zig", 2)).?);
    try testing.expect((try r.s.runLens(&o.doc, "lsp:zig", 9)) != null);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"no such command\"}}}}", .{try idOf(&r, "workspace/executeCommand")});
    try testing.expectEqualStrings("The command failed: no such command", r.s.notice.?.text);
}

test "code lens (#570): a server's death clears its lenses; a closed file's go with it" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("b.zig", "fn a() {}\n");
    try r.frame(0);
    try r.answerInit(caps_570);
    try r.s.askCodeLens(&o.doc);
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"range\":{{\"start\":{{\"line\":0}}}},\"command\":{{\"title\":\"Run\",\"command\":\"r\"}}}}]}}", .{try idOf(&r, "textDocument/codeLens")});
    try testing.expect(o.doc.editor.lenses.any());
    r.f.closeOut();
    try r.frame(0);
    try testing.expect(!o.doc.editor.lenses.any());
    try r.frame(1000);
    try r.answerInit(caps_570);
    try r.s.askCodeLens(&o.doc); // the new one asked
    try r.frame(0);
    try testing.expectEqual(2, r.count("textDocument/codeLens"));
}

const caps_652 = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":true},\"diagnosticProvider\":{\"interFileDependencies\":true,\"workspaceDiagnostics\":false}}}";

test "pull diagnostics (#652): asked once per text sent, a newer text cancelling the older; full replaces, unchanged keeps; a late answer dropped; refresh and retrigger ask again; related files decorated" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    const level = testing.log_level;
    defer testing.log_level = level;
    testing.log_level = .err; // the refusal is logged on purpose
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const o = try r.open("a.zig", "const a = 1\n");
    const other = try r.open("b.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps_652);
    try r.frame(0);
    try testing.expectEqual(2, r.count("textDocument/diagnostic")); // one per file, once
    var a_uri: []const u8 = "";
    var b_uri: []const u8 = "";
    var a_id: i64 = 0;
    for (r.log()) |m| {
        const method = m.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "textDocument/diagnostic")) continue;
        const uri = m.object.get("params").?.object.get("textDocument").?.object.get("uri").?.string;
        if (std.mem.endsWith(u8, uri, "/a.zig")) {
            a_uri = uri;
            a_id = m.object.get("id").?.integer;
        } else b_uri = uri;
    }
    // An edit before the answer: the old ask cancelled, a new one sent.
    try o.doc.editor.run(0, .{ .insert = .{ .text = "// x\n" } });
    try r.frame(0);
    try testing.expectEqual(3, r.count("textDocument/diagnostic"));
    try testing.expectEqual(a_id, (try r.last("$/cancelRequest")).object.get("params").?.object.get("id").?.integer);
    // The cancelled ask's answer, late: dropped.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"kind\":\"full\",\"items\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"message\":\"old\"}}]}}}}", .{a_id});
    try testing.expectEqual(0, only(&o.doc.editor.decorations, "lsp:zig").len);
    // The newer one's full report, with a related file's.
    const id2 = try idOf(&r, "textDocument/diagnostic");
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"kind\":\"full\",\"resultId\":\"r1\",\"items\":[{{\"range\":{{\"start\":{{\"line\":1,\"character\":10}},\"end\":{{\"line\":1,\"character\":11}}}},\"severity\":1,\"message\":\"expected ';'\"}}]," ++
        "\"relatedDocuments\":{{\"{s}\":{{\"kind\":\"full\",\"items\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"severity\":2,\"message\":\"b\"}}]}}}}}}}}", .{ id2, b_uri });
    var items = only(&o.doc.editor.decorations, "lsp:zig");
    try testing.expectEqual(1, items.len);
    try testing.expectEqual(5 + 10, items[0].start);
    try testing.expectEqualStrings("expected ';'", items[0].message);
    try testing.expectEqual(1, only(&other.doc.editor.decorations, "lsp:zig").len);
    // Nothing new to send: not asked again.
    try r.frame(0);
    try testing.expectEqual(3, r.count("textDocument/diagnostic"));
    // A refresh asks the open files again, with the last result.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"workspace/diagnostic/refresh\"}}", .{});
    try r.frame(0);
    try testing.expectEqual(5, r.count("textDocument/diagnostic"));
    var a_again: i64 = 0;
    for (r.log()) |m| {
        const method = m.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "textDocument/diagnostic")) continue;
        const p = m.object.get("params").?.object;
        if (std.mem.eql(u8, p.get("textDocument").?.object.get("uri").?.string, a_uri)) {
            a_again = m.object.get("id").?.integer;
            if (a_again > id2) try testing.expectEqualStrings("r1", p.get("previousResultId").?.string);
        }
    }
    // Unchanged: kept.
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"kind\":\"unchanged\",\"resultId\":\"r2\"}}}}", .{a_again});
    items = only(&o.doc.editor.decorations, "lsp:zig");
    try testing.expectEqual(1, items.len);
    // A refusal keeps them and isn't asked again; a retrigger is.
    try o.doc.editor.run(0, .{ .insert = .{ .text = "y" } });
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"boom\"}}}}", .{try idOf(&r, "textDocument/diagnostic")});
    try testing.expectEqual(1, only(&o.doc.editor.decorations, "lsp:zig").len);
    const before = r.count("textDocument/diagnostic");
    try r.frame(0);
    try testing.expectEqual(before, r.count("textDocument/diagnostic"));
    try o.doc.editor.run(0, .{ .insert = .{ .text = "z" } });
    try r.frame(0);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32802,\"message\":\"busy\",\"data\":{{\"retriggerRequest\":true}}}}}}", .{try idOf(&r, "textDocument/diagnostic")});
    try r.frame(0);
    try testing.expectEqual(before + 2, r.count("textDocument/diagnostic"));
}

test "pull diagnostics (#652): a server without the capability isn't asked" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    _ = try r.open("a.zig", "x\n");
    try r.frame(0);
    try r.answerInit(caps);
    try r.frame(0);
    try testing.expectEqual(0, r.count("textDocument/diagnostic"));
}

test "storage (#633): ${storage} in a plugin server's command and settings, a folder of its own per plugin and project, made when it starts" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &buf)];
    const a = r.arena.allocator();
    const cmd = try a.alloc([]const u8, 3);
    cmd[0] = "jdtls";
    cmd[1] = "-data";
    cmd[2] = "${storage}/ws";
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"index\": [\"${storage}\"]}", .{});
    const servers = [_]@import("../config.zig").LanguageServer{.{ .language = "java", .command = cmd, .file_types = &.{".java"}, .plugin = "java-kotlin", .settings = settings }};
    r.config.language_servers = &servers;
    r.s.storage = try std.fmt.allocPrint(a, "{s}/state/storage", .{root});
    _ = try r.open("A.java", "class A {}\n");
    try r.frame(0);
    var sv: ?*Server = null;
    for (r.s.servers.items) |x| if (std.mem.eql(u8, x.language, "java")) {
        sv = x;
    };
    const want = try std.fmt.allocPrint(a, "{s}/state/storage/java-kotlin/{x:0>16}", .{ root, std.hash.Wyhash.hash(0, r.s.root) });
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/ws", .{want}), sv.?.argv[2]);
    try testing.expectEqualStrings(want, sv.?.init_options.?.value.object.get("index").?.array.items[0].string);
    try testing.expectEqual(.directory, (try std.Io.Dir.cwd().statFile(testing.io, want, .{})).kind);
}

test "download vars (#633): ${download.<name>} in a server's command and settings, this system's value" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var r: Rig = undefined;
    try r.init(zls_config);
    defer r.deinit();
    const a = r.arena.allocator();
    const cmd = try a.alloc([]const u8, 3);
    cmd[0] = "jdtls";
    cmd[1] = "-configuration";
    cmd[2] = "${package}/${download.config}";
    const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"c\": \"${download.config}\", \"other\": \"${download.nope}\"}", .{});
    const vars = [_]download.Var{.{ .name = "config", .value = "config_linux" }};
    const dl: Download = .{ .url = "https://e.org/j.tar.gz", .sha256 = @splat(1), .size = 10, .format = .tar_gz, .program = "bin/jdtls", .vars = &vars };
    const servers = [_]@import("../config.zig").LanguageServer{.{ .language = "java", .command = cmd, .file_types = &.{".java"}, .plugin = "java", .settings = settings, .download = dl }};
    r.config.language_servers = &servers;
    _ = try r.open("A.java", "class A {}\n");
    try r.frame(0);
    var sv: ?*Server = null;
    for (r.s.servers.items) |x| if (std.mem.eql(u8, x.language, "java")) {
        sv = x;
    };
    try testing.expectEqualStrings("${package}/config_linux", sv.?.argv[2]);
    const o = sv.?.init_options.?.value.object;
    try testing.expectEqualStrings("config_linux", o.get("c").?.string);
    // A name it doesn't give stays as written.
    try testing.expectEqualStrings("${download.nope}", o.get("other").?.string);
}

test "fillText (#661 review): a value's own ${...} is left as written, never expanded again" {
    const a = std.testing.allocator;
    const vars = [_]download.Var{ .{ .name = "a", .value = "${download.b}${download.b}" }, .{ .name = "b", .value = "x" } };
    const got = try fillText(a, "<${download.a}|${download.b}|${storage}|${other}>", "${download.a}", &vars);
    defer a.free(got);
    try std.testing.expectEqualStrings("<${download.b}${download.b}|x|${download.a}|${other}>", got);
    const open = try fillText(a, "a${download.b} ${unclosed", null, &vars);
    defer a.free(open);
    try std.testing.expectEqualStrings("ax ${unclosed", open);
}

test "untrusted settings (#633 review): a ${download.<name>} or ${storage} left unfilled keeps the server from starting in an untrusted folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    for ([_][]const u8{ "{ \"home\": \"${download.config}\" }", "{ \"home\": \"${storage}/x\" }" }) |text| {
        var r: Rig = undefined;
        try r.init(zls_config);
        defer r.deinit();
        const untrusted = try std.json.parseFromSliceLeaky(std.json.Value, r.arena.allocator(), text, .{});
        const servers = [_]@import("../config.zig").LanguageServer{
            .{ .language = "typescript", .command = &.{ "typescript-language-server", "--stdio" }, .file_types = &.{".ts"}, .plugin = "typescript", .untrusted_settings = untrusted },
        };
        r.config.language_servers = &servers;
        r.s.trusted = false;
        _ = try r.open("a.ts", "let a = 1;\n");
        try r.frame(0);
        try testing.expectEqual(0, r.f.launches);
    }
}

test "#670: Windows file URIs: a drive letter's path and back, spaces encoded, a UNC host's refused coming back, either case of the drive" {
    const gpa = testing.allocator;
    const cases = [_]struct { root: []const u8, path: []const u8, uri: []const u8 }{
        .{ .root = "", .path = "C:\\Users\\a b\\x.zig", .uri = "file:///C:/Users/a%20b/x.zig" },
        .{ .root = "C:\\p", .path = "src\\m.zig", .uri = "file:///C:/p/src/m.zig" },
        .{ .root = "C:\\p\\", .path = "m.zig", .uri = "file:///C:/p/m.zig" },
        .{ .root = "", .path = "\\\\host\\share\\x", .uri = "file://host/share/x" },
    };
    for (cases) |c| {
        const uri = try fileUriFor(gpa, .windows, c.root, c.path);
        defer gpa.free(uri);
        try testing.expectEqualStrings(c.uri, uri);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("C:\\Users\\a b\\x.zig", uriPathFor(.windows, "file:///C:/Users/a%20b/x.zig", &buf).?);
    // VS Code's form: the drive lower case, its colon encoded.
    try testing.expectEqualStrings("c:\\p\\m.zig", uriPathFor(.windows, "file:///c%3A/p/m.zig", &buf).?);
    try testing.expectEqualStrings("C:\\", uriPathFor(.windows, "file:///C:", &buf).?);
    try testing.expectEqual(null, uriPathFor(.windows, "file://host/share/x", &buf));
    try testing.expectEqual(null, uriPathFor(.windows, "file:///usr/x", &buf));
    try testing.expectEqual(null, uriPathFor(.windows, "file:///C:x", &buf));
    // Elsewhere as it was.
    try testing.expectEqualStrings("/usr/x", uriPathFor(.linux, "file:///usr/x", &buf).?);
    const linux_uri = try fileUriFor(gpa, .linux, "/p", "a b.zig");
    defer gpa.free(linux_uri);
    try testing.expectEqualStrings("file:///p/a%20b.zig", linux_uri);
}
