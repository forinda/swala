// SPDX-License-Identifier: MIT

//! A language server's download offered (#99): an info bar over the
//! editor when a plugin's server isn't on `PATH` or in its `bin/` and the
//! plugin pins a download for this system (`lsp/download.zig`). "Download"
//! fetches it through zui's `Frame.download` (checked against its SHA-256,
//! at most its `size`, resumable), the program is taken out and put in
//! place and the server starts; the bar shows its progress with Cancel.
//! "Not now" (or closing the bar) holds for the run; a failure says why
//! and offers to try again.
//!
//! A server asked of a catalog (#263, #611, `lsp/catalog.zig`) takes its
//! steps after Download: the catalog's `ask` program run in the folder
//! (ZLS's: `zig version`; not in a folder not trusted), the catalog's
//! answer for this system, the build's signature, then the build,
//! checked against the answer's SHA-256 and the signature under the
//! plugin's key before it's unpacked.
// ponytail: unpacked on the frame thread (a program of up to
// `download.max_program` bytes), as plugin installs are.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const installs = @import("../lsp/installs.zig");
const Servers = @import("../lsp/Servers.zig");
const download = @import("../lsp/download.zig");
const catalog = @import("../lsp/catalog.zig");
const minisign = @import("../lsp/minisign.zig");
const format = @import("../format.zig");
const runtime = @import("../lsp/runtime.zig");
const log = std.log.scoped(.lsp);

/// The download bar's state: the offer shown (`server`), the request in
/// flight (`id`, what it is: `step`), why the last one failed, a
/// catalog's answer and signature (in `arena`), and a `zig version`
/// probe running (`probe`). `reset` drops all but `serial` and a probe
/// still running (its thread ends by its timeout; `deinit` waits).
pub const State = struct {
    /// The download in flight, and the server it's for.
    id: ?u32 = null,
    server: ?*Servers.Server = null,
    /// Why the last one failed (for `server`); empty: it didn't.
    why_buf: [160]u8 = undefined,
    why_len: usize = 0,
    revealed: bool = true,
    text_buf: [320]u8 = undefined,
    /// Tells one offer's bar from the next (zui's state per key).
    serial: u64 = 0,
    /// What `id` is (#263): a catalog's answer or a signature fetched, or
    /// the file downloaded.
    step: enum { file, version, catalog, signature } = .file,
    /// A catalog's answer and the signature it pointed to; in `arena`.
    found: ?Found = null,
    signature: []const u8 = "",
    arena: ?std.heap.ArenaAllocator = null,
    /// `zig version` running off the frame (#263), for `step` `.version`.
    probe: ?*format.Job = null,
    /// `probe` was asked for an offer since reset (another folder's,
    /// another environment's): its answer is no one's, and a new ask
    /// waits for it to end (`probed`) and asks afresh.
    probe_stale: bool = false,
    /// The download's `with` packages in place so far (#359): they come
    /// first, one at a time, then the program.
    part: usize = 0,
    /// A package is in: the next part starts on the next frame.
    more: bool = false,
    /// Tests drive `pump` with their own `f`: the frame's `build` starts
    /// nothing by itself.
    manual: bool = false,
    /// `cancel_server_download` (#599), done in the next frame.
    cancel_asked: bool = false,
    /// #599: the downloads that failed or were cancelled this run, by
    /// `keyOf`: not tried again until Try Again or Reload Plugins.
    failed: [max_failed]u64 = undefined,
    failed_len: usize = 0,

    const Found = @FieldType(catalog.Answer, "found");

    /// Back to no offer, `serial` kept.
    pub fn reset(s: *State) void {
        if (s.arena) |*a| a.deinit();
        s.* = .{ .serial = s.serial, .probe = s.probe, .probe_stale = s.probe != null, .manual = s.manual, .failed = s.failed, .failed_len = s.failed_len };
    }

    /// `reset`, and a probe still running waited for and freed.
    pub fn deinit(s: *State) void {
        s.reset();
        if (s.probe) |j| j.deinit();
        s.probe = null;
    }

    /// A `zig version` asked no longer wanted: its answer dropped (the
    /// job freed once it ends).
    pub fn cancelProbe(s: *State) void {
        if (s.step == .version) s.step = .file;
        // Its Zig may be another by the next ask: not reused.
        if (s.probe != null) s.probe_stale = true;
    }

    /// The catalog's answer and signature dropped: the next Download
    /// asks again (a signature that failed or didn't come).
    fn forgetCatalog(s: *State) void {
        s.found = null;
        s.signature = "";
    }

    /// The download for `sv`: its pinned one, or the catalog's answer.
    fn downloadOf(s: *const State, sv: *const Servers.Server) download.Download {
        const dl = sv.download.?;
        if (dl.catalog != null) if (s.found) |f| return f.download;
        return dl;
    }

    /// `key` kept among the failures (the oldest let go past `max_failed`).
    fn remember(s: *State, key: u64) void {
        if (s.hasFailed(key)) return;
        if (s.failed_len == max_failed) {
            std.mem.copyForwards(u64, s.failed[0 .. max_failed - 1], s.failed[1..]);
            s.failed_len -= 1;
        }
        s.failed[s.failed_len] = key;
        s.failed_len += 1;
    }

    fn hasFailed(s: *const State, key: u64) bool {
        return std.mem.indexOfScalar(u64, s.failed[0..s.failed_len], key) != null;
    }

    fn why(s: *const State) []const u8 {
        return s.why_buf[0..s.why_len];
    }

    fn fail(s: *State, comptime fmt: []const u8, args: anytype) void {
        const text: []const u8 = std.fmt.bufPrint(&s.why_buf, fmt, args) catch blk: {
            // Too long to show whole: still a reason, never none.
            const short = "it failed; the log says why";
            @memcpy(s.why_buf[0..short.len], short);
            break :blk s.why_buf[0..short.len];
        };
        s.why_len = text.len;
        s.id = null;
    }
};

/// At most this many failures remembered (the oldest dropped).
pub const max_failed = 32;

/// #599: the next download wanted started, when downloads go by
/// themselves (`plugins.download_servers`): one at a time, a server
/// whose download failed this run passed over. `f` as `start`'s.
pub fn pump(v: *View, f: anytype) !void {
    const s = &v.server_download;
    const servers = v.servers orelse return;
    if (!byItself(v, servers)) return;
    if (s.id != null or s.step != .file or s.probe != null) return;
    // The bar's offer from while downloads asked first (#606 review):
    // nothing under way for it yet, so started now.
    if (s.server) |sv| {
        if (s.why_len > 0 or sv.declined or s.hasFailed(keyOf(servers, sv))) return;
        if (!(sv.wants_download or sv.wants_runtime or sv.wants_update)) return;
        s.part = 0;
        s.more = false;
        s.serial +%= 1;
        return start(v, f, sv);
    }
    const sv = for (servers.servers.items) |x| {
        if ((x.wants_download or x.wants_runtime or x.wants_update) and !x.declined and !s.hasFailed(keyOf(servers, x))) break x;
    } else return;
    s.server = sv;
    s.why_len = 0;
    s.part = 0;
    s.more = false;
    s.serial +%= 1;
    try start(v, f, sv);
}

/// #599: whether downloads go by themselves: `plugins.download_servers`,
/// and a folder open and trusted. A server starts once downloaded,
/// and some run the project's code (ZLS its `build.zig`): in a folder
/// not trusted the bar asks first.
pub fn byItself(v: *const View, servers: *const Servers) bool {
    if (!servers.config.download_servers) return false;
    // No folder open: files from anywhere, none of them trusted as a
    // folder is; the bar asks (#599 security review).
    return v.project.root.len > 0 and v.trust.trusts(v.project.root);
}

/// #599: the downloads that failed tried again (Try Again, Reload Plugins).
pub fn retryFailed(v: *View) void {
    v.server_download.failed_len = 0;
    // Its notice goes too (#606 review): news of the retry can show.
    if (v.notice.retry) v.notice.revealed = false;
}

/// The runtime a server waiting for one wants (#604).
fn kindOf(sv: *const Servers.Server) runtime.Kind {
    return sv.runtime orelse .node;
}

fn ownRuntime(servers: *const Servers, k: runtime.Kind) ?@import("../lsp/download.zig").Download {
    return switch (k) {
        .node => servers.node_download,
        .java => servers.java_download,
    };
}

/// What a failure is remembered by: the program (or its runtime) and its pin.
fn keyOf(servers: *const Servers, sv: *const Servers.Server) u64 {
    var h = std.hash.Wyhash.init(0);
    if (sv.wants_runtime) {
        const k = sv.runtime orelse .node;
        h.update(@tagName(k));
        if (ownRuntime(servers, k)) |d| h.update(&d.sha256);
    } else {
        h.update(ownOf(sv));
        // The whole install, its packages' pins too (#606 review).
        if (sv.download) |d| {
            var vb: [@import("../lsp/installs.zig").max_name]u8 = undefined;
            h.update(@import("../lsp/installs.zig").versionName(&vb, d));
        }
    }
    return h.final();
}

/// #599: what's downloading by itself, for the status bar ("Downloading
/// ra 41%"); null when nothing is.
pub fn progress(v: *View, f: *zui.Ui.Frame, buf: []u8) ?[]const u8 {
    const s = &v.server_download;
    const servers = v.servers orelse return null;
    if (!byItself(v, servers)) return null;
    const sv = s.server orelse return null;
    const name = if (sv.wants_runtime) kindOf(sv).title() else nameOf(sv);
    if (s.step == .version or (s.id != null and s.step == .catalog)) return std.fmt.bufPrint(buf, "Asking which {s} fits…", .{name}) catch null;
    const id = s.id orelse return null;
    var w: std.Io.Writer = .fixed(buf);
    w.print("Downloading {s}", .{name}) catch {};
    if (f.progressOf(id)) |p| if (p.fraction()) |x| w.print(" {d}%", .{@as(u32, @intFromFloat(x * 100))}) catch {};
    return w.buffered();
}

/// #599: the download running by itself cancelled (the status bar's
/// button): a failure for the run, said once.
pub fn cancel(v: *View, f: anytype) void {
    const s = &v.server_download;
    if (s.id) |id| {
        f.cancel(id);
        if (s.step == .signature) s.forgetCatalog();
        s.fail("cancelled", .{});
    } else if (s.step == .version) {
        s.cancelProbe();
        s.fail("cancelled", .{});
    }
}

/// #599: a download that failed by itself said once (Try Again on the
/// notice) and remembered, the state cleared for the next.
fn sayFailed(v: *View, servers: *const Servers, sv: *const Servers.Server) void {
    const s = &v.server_download;
    s.remember(keyOf(servers, sv));
    const name = if (sv.wants_runtime) kindOf(sv).title() else nameOf(sv);
    log.warn("{s}: not downloaded: {s}", .{ name, s.why() });
    // Asked for: what it leaves, not a warning.
    if (std.mem.eql(u8, s.why(), "cancelled"))
        v.say(.info, "Stopped downloading {s}; {s} files have no language server until you try again.", .{ name, sv.language })
    else
        v.say(.warning, "{s} couldn't be downloaded: {s}.", .{ name, s.why() });
    v.notice.retry = true;
    s.reset();
}

/// What a download is for: the folder it goes into and the program's
/// name, and the download; for a server wanting Node (#259), swala's own
/// Node. A server's (#603): a partial folder of its home
/// (`installs.partialName`), made its version whole once installed.
const Target = struct {
    bin: []const u8,
    name: []const u8,
    dl: download.Download,
    /// The server's home (`<data>/swala/servers/<plugin>/<program>`),
    /// null for Node.
    home: ?[]const u8 = null,
    version_buf: [installs.max_name]u8 = undefined,
    version_len: usize = 0,

    fn version(t: *const Target) []const u8 {
        return t.version_buf[0..t.version_len];
    }
};

fn targetOf(s: *const State, servers: *const Servers, sv: *const Servers.Server, buf: []u8) ?Target {
    if (sv.wants_runtime) return switch (kindOf(sv)) {
        .node => .{
            .bin = runtime.nodeBin(buf, servers.runtimes orelse return null) catch return null,
            .name = "node",
            .dl = servers.node_download orelse return null,
        },
        // #604: `<runtimes>/java-<version>/java`, a link into `java.pkg/`.
        .java => .{
            .bin = runtime.javaDir(buf, servers.runtimes orelse return null) catch return null,
            .name = "java",
            .dl = servers.java_download orelse return null,
        },
    };
    const dl = s.downloadOf(sv);
    // Never a folder that isn't an install's home (#606 review): a
    // commit prunes in it.
    const home = installs.homeOf(ownOf(sv)) orelse return null;
    var t: Target = .{ .bin = "", .name = nameOf(sv), .dl = dl, .home = home };
    const v = installs.versionName(&t.version_buf, dl);
    t.version_len = v.len;
    var pb: [installs.max_name + 32]u8 = undefined;
    const partial = installs.partialName(&pb, installs.ownPid(), v) catch return null;
    t.bin = std.fmt.bufPrint(buf, "{s}/{s}", .{ home, partial }) catch return null;
    return t;
}

/// Test-only: where `sv`'s download goes (its partial folder), and where
/// its program is once installed (#603).
pub fn pathsFor(v: *View, sv: *const Servers.Server, partial: []u8, program: []u8) ?struct { []const u8, []const u8 } {
    const t = targetOf(&v.server_download, v.servers orelse return null, sv, partial) orelse return null;
    const prog = std.fmt.bufPrint(program, "{s}/{s}/{s}", .{ t.home orelse return null, t.version(), t.name }) catch return null;
    return .{ t.bin, prog };
}

/// The plugin's own program: in a folder not trusted, the one its
/// packages go beside (#568 review), not a `binary.path` run instead.
fn ownOf(sv: *const Servers.Server) []const u8 {
    return sv.untrusted orelse sv.argv[0];
}

/// The program's name: its own program's base name.
fn nameOf(sv: *const Servers.Server) []const u8 {
    return std.fs.path.basename(ownOf(sv));
}

/// `s.server` when it's still one of `servers`' (a folder switched or
/// settings reloaded free them); else the bar is dropped, its download
/// cancelled.
fn live(s: *State, servers: *Servers, f: ?*zui.Ui.Frame) ?*Servers.Server {
    const sv = s.server orelse return null;
    for (servers.servers.items) |x| if (x == sv) return sv;
    if (s.id) |id| if (f) |fr| fr.cancel(id);
    s.reset();
    return null;
}

/// The bar, over the editor in `area`; its height (0 when none shows).
pub fn build(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect) !f32 {
    const s = &v.server_download;
    const servers = v.servers orelse return 0;
    _ = live(s, servers, f);
    try probed(v, f);
    try answered(v, f, f.fetched);
    try take(v, f.downloaded);
    try proceed(v, f);
    // Taken each frame, whichever way downloads go (#606 review): one
    // asked with nothing downloading by itself isn't kept for the next.
    const cancel_asked = s.cancel_asked;
    s.cancel_asked = false;
    if (byItself(v, servers)) {
        // #599: by itself, no bar; a failure said once.
        if (cancel_asked) cancel(v, f);
        if (live(s, servers, f)) |sv| if (s.why_len > 0) sayFailed(v, servers, sv);
        if (!s.manual) try pump(v, f);
        return 0;
    }
    const sv = s.server orelse servers.offer() orelse return 0;
    if (s.server != sv) {
        // A new offer: its own bar.
        s.server = sv;
        s.why_len = 0;
        s.part = 0;
        s.more = false;
        s.revealed = true;
        s.serial +%= 1;
    }
    if (!s.revealed) {
        // Closed: "Not now".
        if (s.id) |id| f.cancel(id);
        Servers.decline(sv);
        s.reset();
        return 0;
    }
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const t = targetOf(s, servers, sv, &tbuf) orelse {
        Servers.decline(sv);
        s.reset();
        return 0;
    };
    const dl = t.dl;
    const name = if (sv.wants_runtime) kindOf(sv).title() else t.name;
    var w: std.Io.Writer = .fixed(&s.text_buf);
    var actions: [2]zui.Action = undefined;
    var n_actions: usize = 2;
    var severity: zui.widgets.Severity = .question;
    if (s.step == .version or (s.id != null and s.step == .catalog)) {
        w.print("Asking which {s} fits…", .{name}) catch {};
        actions[0] = .{ .name = "cancel", .label = "Cancel" };
        n_actions = 1;
    } else if (s.id) |id| {
        if (s.found) |fd| w.print("Downloading {s} {s}", .{ name, fd.download.version }) catch {} else if (!sv.wants_runtime and dl.with.len > 0)
            w.print("Downloading {s} ({d} of {d}, {s})", .{ name, s.part + 1, dl.with.len + 1, if (s.part < dl.with.len) dl.with[s.part].name else name }) catch {}
        else
            w.print("Downloading {s}", .{name}) catch {};
        if (f.progressOf(id)) |p| if (p.fraction()) |x| w.print(": {d}%", .{@as(u32, @intFromFloat(x * 100))}) catch {};
        w.writeAll("…") catch {};
        actions[0] = .{ .name = "cancel", .label = "Cancel" };
        n_actions = 1;
        f.redrawIn(250);
    } else if (s.why_len > 0) {
        w.print("{s} couldn't be downloaded: {s}.", .{ name, s.why() }) catch {};
        actions = .{ .{ .name = "download", .label = "Try Again" }, .{ .name = "later", .label = "Not Now" } };
        severity = .@"error";
    } else if (sv.wants_runtime) {
        const k = kindOf(sv);
        w.print("{s} needs {s} {s} or later, which isn't installed. Download {s} {s} ({d:.1} MB)?", .{ nameOf(sv), k.title(), k.minText(), k.title(), k.ownVersion(), @as(f64, @floatFromInt(dl.size)) / 1e6 }) catch {};
        actions = .{ .{ .name = "download", .label = "Download" }, .{ .name = "later", .label = "Not Now" } };
    } else if (sv.wants_update and !sv.wants_download) {
        var size = dl.size;
        for (dl.with) |p| size += p.size;
        w.print("{s} {s} is out ({d:.1} MB). Download it?", .{ name, if (dl.version.len > 0) dl.version else "update", @as(f64, @floatFromInt(size)) / 1e6 }) catch {};
        actions = .{ .{ .name = "download", .label = "Download" }, .{ .name = "later", .label = "Not Now" } };
    } else if (dl.catalog) |c| {
        // #611: the words from what it asks, no key of their own.
        if (c.ask.len > 0)
            w.print("{s} isn't installed, so {s} files have no language server. Download the build that fits your {s}?", .{ name, sv.language, c.ask[0] }) catch {}
        else
            w.print("{s} isn't installed, so {s} files have no language server. Download it?", .{ name, sv.language }) catch {};
        actions = .{ .{ .name = "download", .label = "Download" }, .{ .name = "later", .label = "Not Now" } };
    } else {
        var size = dl.size;
        for (dl.with) |p| size += p.size;
        w.print("{s} isn't installed, so {s} files have no language server. Download it ({d:.1} MB)?", .{ name, sv.language, @as(f64, @floatFromInt(size)) / 1e6 }) catch {};
        actions = .{ .{ .name = "download", .label = "Download" }, .{ .name = "later", .label = "Not Now" } };
    }
    const r = try zui.widgets.infoBar(f, @src(), area, w.buffered(), &s.revealed, .{
        .severity = severity,
        .key = s.serial,
        .actions = actions[0..n_actions],
    });
    for (r.pressed) |k| switch (k) {
        0 => if (s.id) |id| {
            f.cancel(id);
            if (s.step == .signature) s.forgetCatalog();
            s.fail("cancelled", .{});
        } else if (s.step == .version) {
            s.cancelProbe();
            s.fail("cancelled", .{});
        } else try start(v, f, sv),
        else => {
            Servers.decline(sv);
            s.reset();
        },
    };
    return r.height;
}

/// The next part of a download whose package just went in (#359): run
/// by the bar each frame, by tests with their own `f`.
pub fn proceed(v: *View, f: anytype) !void {
    const s = &v.server_download;
    if (!s.more) return;
    s.more = false;
    const sv = live(s, v.servers orelse return, null) orelse return;
    try start(v, f, sv);
}

/// Starts downloading `sv`'s program beside it: `bin/.<name>.download`.
/// `f`: a `*zui.Ui.Frame`, or in tests anything with its `fetch` and
/// `download`.
pub fn begin(v: *View, f: anytype, sv: *Servers.Server) !void {
    return start(v, f, sv);
}

fn start(v: *View, f: anytype, sv: *Servers.Server) !void {
    const s = &v.server_download;
    // A catalog's server: asked first, and again when there's no
    // signature to check the build by (one failed or never came).
    if (!sv.wants_runtime) if (sv.download.?.catalog != null) if (s.found == null or s.signature.len == 0) {
        s.forgetCatalog();
        return ask(v, f, sv);
    };
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const t = targetOf(s, v.servers.?, sv, &tbuf) orelse return s.fail("no folder for it", .{});
    const dl = t.dl;
    const bin = t.bin;
    const io = v.servers.?.files.io;
    std.Io.Dir.cwd().createDirPath(io, bin) catch |e| return s.fail("{s} couldn't be made ({t})", .{ bin, e });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // #359: its packages first, one a time.
    if (!sv.wants_runtime and s.part < dl.with.len) {
        const pkg = dl.with[s.part];
        const part = download.packagePartPath(&buf, bin, t.name, pkg.name) catch return s.fail("its path is too long", .{});
        s.why_len = 0;
        s.id = f.download(pkg.url, part, .{
            .headers = &.{.{ .name = "User-Agent", .value = "swala" }},
            .sha256 = pkg.sha256,
            .resumable = true,
            .limits = .{ .body_bytes = pkg.size },
        }) catch |e| return s.fail("{t}", .{e});
        s.step = .file;
        log.info("{s}: downloading {s}", .{ pkg.name, pkg.url });
        return;
    }
    const path = download.partPath(&buf, bin, t.name) catch return s.fail("its path is too long", .{});
    s.why_len = 0;
    s.id = f.download(dl.url, path, .{
        .headers = &.{.{ .name = "User-Agent", .value = "swala" }},
        .sha256 = dl.sha256,
        .resumable = true,
        .limits = .{ .body_bytes = dl.size },
    }) catch |e| return s.fail("{t}", .{e});
    s.step = .file;
    log.info("{s}: downloading {s}", .{ t.name, dl.url });
}

/// A catalog asked which build fits (#263, #611): its `ask` program run
/// first (ZLS's: `zig version`), in the folder open, its answer the
/// question's; a catalog that asks nothing asked at once.
fn ask(v: *View, f: anytype, sv: *Servers.Server) !void {
    const s = &v.server_download;
    const servers = v.servers.?;
    const fs = servers.files;
    const gpa = v.editor.gpa;
    const c = sv.download.?.catalog.?;
    if (c.ask.len == 0) {
        s.why_len = 0;
        return question(v, f, sv, "");
    }
    const root: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
    // It runs a program: not in a folder not trusted (#611). With none
    // open, only when Download is pressed (`byItself` never is then).
    if (root) |r| if (!v.trust.trusts(r))
        return s.fail("its build is picked by running {s}; trust the folder first", .{c.ask[0]});
    var prog_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prog = format.program(&prog_buf, gpa, fs.io, fs.env, root, fs.config.env, c.ask[0]) orelse
        return s.fail("{s} isn't installed, and {s} needs it; install {s} first", .{ c.ask[0], nameOf(sv), c.ask[0] });
    s.why_len = 0;
    s.step = .version;
    // One still running from before: its answer is this one's, unless
    // it's from before a reset (`probed` asks again once it ends).
    if (s.probe != null) return;
    // `zig version` on a thread of its own, bounded: a Zig that hangs
    // doesn't stop the window (`probed` takes its answer).
    var env = try format.envFor(gpa, fs.env, root, fs.config.env);
    defer if (env) |*e| e.deinit();
    var argv_buf: [8][]const u8 = undefined;
    argv_buf[0] = prog;
    for (c.ask[1..], argv_buf[1..c.ask.len]) |x, *o| o.* = x;
    // No folder open: not swala's own working folder (it may be any
    // project's, untrusted; #611 review), the root.
    s.probe = format.Job.start(gpa, fs.io, argv_buf[0..c.ask.len], root orelse "/", "", .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, .{ .env = if (env) |*e| e else null, .timeout_ms = catalog.ask_ms }) catch |e| {
        s.step = .file;
        return s.fail("{s} didn't start ({t})", .{ c.ask[0], e });
    };
}

/// The `ask` probe's answer, once it's in: the catalog asked with it.
/// `f`: as `start`'s.
pub fn probed(v: *View, f: anytype) !void {
    const s = &v.server_download;
    const j = s.probe orelse return;
    if (!j.done()) return;
    const stale = s.probe_stale;
    defer j.deinit();
    s.probe = null;
    s.probe_stale = false;
    if (s.step != .version) return; // cancelled, or the bar gone
    if (stale) {
        // Asked for since: its own probe now.
        const servers = v.servers orelse return;
        const sv = live(s, servers, null) orelse return;
        // `ask` sets `.version` again when it starts one; else its
        // failure shows.
        s.step = .file;
        return ask(v, f, sv);
    }
    s.step = .file;
    const servers = v.servers orelse return;
    const sv = live(s, servers, null) orelse return;
    const c = sv.download.?.catalog orelse return;
    const said = switch (j.outcome) {
        .text => |t| std.mem.trim(u8, t, " \t\r\n"),
        // Its catalog may have changed while it ran (a reload): no `ask`
        // indexed blind (#611 review).
        .failed => |why| return s.fail("{s} didn't answer ({s})", .{ if (c.ask.len > 0) c.ask[0] else "its program", why }),
    };
    return question(v, f, sv, said);
}

/// The catalog asked with `said` (`ask`'s answer, trimmed).
fn question(v: *View, f: anytype, sv: *Servers.Server, said: []const u8) !void {
    const s = &v.server_download;
    const c = &sv.download.?.catalog.?;
    var url_buf: [catalog.max_template]u8 = undefined;
    const url = catalog.question(&url_buf, c, said, download.system orelse "") catch
        return s.fail("{s}'s answer isn't one swala can ask with", .{if (c.ask.len > 0) c.ask[0] else "its catalog"});
    s.id = f.fetch(.{ .url = url, .headers = &.{.{ .name = "User-Agent", .value = "swala" }}, .limits = .{ .body_bytes = 64 << 10 } }) catch |e| return s.fail("{t}", .{e});
    s.step = .catalog;
    log.info("{s}: asking {s}", .{ nameOf(sv), url });
}

/// A catalog's answer, then the signature it pointed to (#263); the
/// build's download started once both are in.
pub fn answered(v: *View, f: anytype, fetched: []const zui.Ui.Fetched) !void {
    const s = &v.server_download;
    const servers = v.servers orelse return;
    const id = s.id orelse return;
    if (s.step == .file or s.step == .version) return;
    const sv = live(s, servers, null) orelse return;
    for (fetched) |got| if (got.id == id) {
        s.id = null;
        // No signature this time: the next try asks the catalog again.
        errdefer if (s.step == .signature) s.forgetCatalog();
        const res = got.result catch |e| {
            if (s.step == .signature) s.forgetCatalog();
            return s.fail("the catalog couldn't be reached ({t})", .{e});
        };
        if (res.status != 200) {
            if (s.step == .signature) s.forgetCatalog();
            return s.fail("the catalog answered {d}", .{res.status});
        }
        if (s.arena == null) s.arena = .init(v.editor.gpa);
        const a = s.arena.?.allocator();
        switch (s.step) {
            .catalog => {
                const ans = try catalog.answer(a, sv.download.?, res.body, download.system orelse "");
                switch (ans) {
                    .none => |why| return s.fail("{s}", .{why}),
                    .bad => |why| return s.fail("the catalog's answer couldn't be read: {s}", .{why}),
                    .found => |fd| s.found = fd,
                }
                s.id = f.fetch(.{ .url = s.found.?.signature, .headers = &.{.{ .name = "User-Agent", .value = "swala" }}, .limits = .{ .body_bytes = 4 << 10 } }) catch |e| return s.fail("{t}", .{e});
                s.step = .signature;
            },
            .signature => {
                s.signature = try a.dupe(u8, res.body);
                try start(v, f, sv);
            },
            .file, .version => unreachable,
        }
    };
}

/// The download's answer, when it's in (`Frame.downloaded`): installed
/// and started, or why not.
pub fn take(v: *View, downloaded: []const zui.Ui.Downloaded) !void {
    const s = &v.server_download;
    const servers = v.servers orelse return;
    const id = s.id orelse return;
    if (s.step != .file) return;
    const sv = live(s, servers, null) orelse return;
    for (downloaded) |got| if (got.id == id) {
        s.id = null;
        const saved = got.result catch |e| return s.fail("{s}", .{switch (e) {
            error.Checksum => "it isn't the file its plugin pins (its SHA-256 differs)",
            error.TooLarge => "it's larger than its plugin says",
            error.Cancelled => "cancelled",
            else => @errorName(e),
        }});
        if (saved.status < 200 or saved.status >= 300) return s.fail("the server answered {d}", .{saved.status});
        const io = servers.files.io;
        var tbuf: [std.fs.max_path_bytes]u8 = undefined;
        const t = targetOf(s, servers, sv, &tbuf) orelse return s.fail("no folder for it", .{});
        const bin_path = t.bin;
        var bin = std.Io.Dir.cwd().openDir(io, bin_path, .{}) catch |e| return s.fail("{t}", .{e});
        defer bin.close(io);
        const dl = t.dl;
        if (!sv.wants_runtime and s.part < dl.with.len) {
            const pkg = dl.with[s.part];
            download.installPackage(v.editor.gpa, io, bin, t.name, pkg) catch |e| return switch (e) {
                error.Checksum => s.fail("{s} isn't the package its plugin pins (its SHA-256 differs)", .{pkg.name}),
                else => s.fail("{s} couldn't be unpacked ({t})", .{ pkg.name, e }),
            };
            log.info("{s}: {s} installed", .{ t.name, pkg.name });
            s.part += 1;
            s.more = true;
            return;
        }
        const gpa = v.editor.gpa;
        if (dl.whole and dl.format == .tar_gz and dl.catalog == null) {
            // #633: unpacked from the file as it's read, its sum checked
            // on that read: a package past a gigabyte isn't held in memory.
            download.install(gpa, io, bin, t.name, dl) catch |e| return switch (e) {
                error.Checksum => s.fail("it isn't the file its plugin pins (its SHA-256 differs)", .{}),
                else => s.fail("it couldn't be unpacked ({t})", .{e}),
            };
        } else {
            // Read once: the signature checked and the program unpacked on
            // the same bytes, whatever happens to the file meanwhile.
            const bytes = download.readDownload(gpa, io, bin, t.name) catch |e| return s.fail("it couldn't be read ({t})", .{e});
            defer gpa.free(bytes);
            if (dl.catalog) |c| minisign.verify(c.key, s.signature, bytes, s.found.?.file) catch |e| {
                // Not this signature again: the next try asks afresh.
                s.forgetCatalog();
                var buf: [std.fs.max_name_bytes + 16]u8 = undefined;
                if (std.fmt.bufPrint(&buf, ".{s}.download", .{nameOf(sv)})) |p| bin.deleteFile(io, p) catch {} else |_| {}
                return s.fail("{s}", .{switch (e) {
                    error.WrongKey, error.BadSignature, error.Malformed => "its signature doesn't hold under the catalog's key",
                }});
            };
            download.installFrom(gpa, io, bin, t.name, dl, bytes) catch |e| return switch (e) {
                error.Checksum => s.fail("it isn't the file its plugin pins (its SHA-256 differs)", .{}),
                else => s.fail("it couldn't be unpacked ({t})", .{e}),
            };
        }
        log.info("{s}: installed in {s}", .{ t.name, bin_path });
        // #603: the partial made its version whole, `current` moved; the
        // version running (an update's old one) kept.
        if (t.home) |home_path| {
            var home = std.Io.Dir.cwd().openDir(io, home_path, .{ .iterate = true }) catch |e| return s.fail("{t}", .{e});
            defer home.close(io);
            const running = std.fs.path.basename(std.fs.path.dirname(ownOf(sv)) orelse "");
            installs.commit(io, home, std.fs.path.basename(bin_path), t.version(), running, @import("../syntax/crash.zig").procAlive) catch |e| return s.fail("it couldn't be put in place ({t})", .{e});
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const program = std.fmt.bufPrint(&pb, "{s}/{s}/{s}", .{ home_path, t.version(), t.name }) catch return s.fail("its path is too long", .{});
            if (!std.mem.eql(u8, program, ownOf(sv))) {
                if (!sv.wants_download) {
                    // An update beside the one running: used from the server's
                    // next start (`Servers.start` follows `current`).
                    v.say(.info, "{s} {s} is installed; it's used the next time the server starts.", .{ t.name, if (t.dl.version.len > 0) t.dl.version else t.version() });
                    sv.wants_update = false;
                    Servers.decline(sv);
                    return s.reset();
                }
                // Only a catalog's build lands where it wasn't known (a
                // pinned one's path is its version's from the scan); with
                // packages, settings filled from the old folder would be
                // stale: those wait for the next start.
                if (dl.with.len > 0) {
                    v.say(.info, "{s} is installed; it's used once swala starts again.", .{t.name});
                    // Not downloaded again meanwhile (#599 review).
                    sv.wants_download = false;
                    Servers.decline(sv);
                    return s.reset();
                }
                servers.pointAt(sv, program) catch return s.fail("out of memory", .{});
            }
        }
        // Installed, then started: a launch that fails (a folder
        // mounted noexec, a build for another libc) said apart.
        if (sv.wants_runtime) {
            if (servers.runtimeInstalled())
                v.say(.info, "{s} {s} is installed; {s} is running.", .{ kindOf(sv).title(), kindOf(sv).ownVersion(), nameOf(sv) })
            else {
                v.say(.warning, "{s} {s} is installed, but {s} didn't start; the log says why.", .{ kindOf(sv).title(), kindOf(sv).ownVersion(), nameOf(sv) });
                // Not downloaded again by itself (#599 review).
                s.remember(keyOf(servers, sv));
                Servers.decline(sv);
            }
        } else if (servers.installed(sv)) {
            v.say(.info, "{s} is installed and running.", .{nameOf(sv)});
        } else {
            v.say(.warning, "{s} is installed, but it didn't start; the log says why.", .{nameOf(sv)});
            // A launch that fails again (noexec) isn't downloaded again
            // by itself, over and over (#599 review).
            s.remember(keyOf(servers, sv));
            Servers.decline(sv);
        }
        s.reset();
    };
}

test "download bar (#298 review): a reason too long to show whole still gives one" {
    var s: State = .{};
    const long: [400]u8 = @splat('x');
    s.fail("{s}", .{&long});
    try std.testing.expectEqualStrings("it failed; the log says why", s.why());
    s.fail("{s}", .{"short"});
    try std.testing.expectEqualStrings("short", s.why());
}
