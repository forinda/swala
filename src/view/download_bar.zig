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
//! A server asked of a catalog (#263, `lsp/catalog.zig`) takes three
//! steps after Download: the catalog's answer for this system (zigtools:
//! for the Zig on the merged `PATH`), the build's `.minisig`, then the
//! build, checked against the catalog's SHA-256 and the signature under
//! the catalog's pinned key before it's unpacked.
// ponytail: unpacked on the frame thread (a program of up to
// `download.max_program` bytes), as plugin installs are.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Servers = @import("../lsp/Servers.zig");
const download = @import("../lsp/download.zig");
const catalog = @import("../lsp/catalog.zig");
const minisign = @import("../lsp/minisign.zig");
const format = @import("../format.zig");
const runtime = @import("../lsp/runtime.zig");
const log = std.log.scoped(.lsp);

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
    step: enum { file, catalog, signature } = .file,
    /// A catalog's answer and the signature it pointed to; in `arena`.
    found: ?Found = null,
    signature: []const u8 = "",
    arena: ?std.heap.ArenaAllocator = null,

    const Found = @FieldType(catalog.Answer, "found");

    /// Back to no offer, `serial` kept.
    pub fn reset(s: *State) void {
        if (s.arena) |*a| a.deinit();
        s.* = .{ .serial = s.serial };
    }

    /// The download for `sv`: its pinned one, or the catalog's answer.
    fn downloadOf(s: *const State, sv: *const Servers.Server) download.Download {
        const dl = sv.download.?;
        if (dl.catalog != null) if (s.found) |f| return f.download;
        return dl;
    }

    fn why(s: *const State) []const u8 {
        return s.why_buf[0..s.why_len];
    }

    fn fail(s: *State, comptime fmt: []const u8, args: anytype) void {
        const text: []const u8 = std.fmt.bufPrint(&s.why_buf, fmt, args) catch "";
        s.why_len = text.len;
        s.id = null;
    }
};

/// What a download is for: the program's folder and name, and the
/// download; for a server wanting Node (#259), swala's own Node.
const Target = struct { bin: []const u8, name: []const u8, dl: download.Download };

fn targetOf(s: *const State, servers: *const Servers, sv: *const Servers.Server, buf: []u8) ?Target {
    if (sv.wants_runtime) return .{
        .bin = runtime.nodeBin(buf, servers.runtimes orelse return null) catch return null,
        .name = "node",
        .dl = runtime.node orelse return null,
    };
    return .{ .bin = std.fs.path.dirname(sv.argv[0]) orelse return null, .name = nameOf(sv), .dl = s.downloadOf(sv) };
}

/// The program's name: `argv[0]`'s base name.
fn nameOf(sv: *const Servers.Server) []const u8 {
    return std.fs.path.basename(sv.argv[0]);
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
    try answered(v, f, f.fetched);
    try take(v, f.downloaded);
    const sv = s.server orelse servers.offer() orelse return 0;
    if (s.server != sv) {
        // A new offer: its own bar.
        s.server = sv;
        s.why_len = 0;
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
    const name = if (sv.wants_runtime) "Node.js" else t.name;
    var w: std.Io.Writer = .fixed(&s.text_buf);
    var actions: [2]zui.Action = undefined;
    var n_actions: usize = 2;
    var severity: zui.widgets.Severity = .question;
    if (s.id != null and s.step == .catalog) {
        w.print("Asking which {s} fits…", .{name}) catch {};
        actions[0] = .{ .name = "cancel", .label = "Cancel" };
        n_actions = 1;
    } else if (s.id) |id| {
        if (s.found) |fd| w.print("Downloading {s} {s}", .{ name, fd.version }) catch {} else w.print("Downloading {s}", .{name}) catch {};
        if (f.progressOf(id)) |p| if (p.fraction()) |x| w.print(": {d}%", .{@as(u32, @intFromFloat(x * 100))}) catch {};
        w.writeAll("…") catch {};
        actions[0] = .{ .name = "cancel", .label = "Cancel" };
        n_actions = 1;
        f.redraw_in = @min(f.redraw_in orelse 250, 250);
    } else if (s.why_len > 0) {
        w.print("{s} couldn't be downloaded: {s}.", .{ name, s.why() }) catch {};
        actions = .{ .{ .name = "download", .label = "Try Again" }, .{ .name = "later", .label = "Not Now" } };
        severity = .@"error";
    } else if (sv.wants_runtime) {
        w.print("{s} needs Node.js {d} or later, which isn't installed. Download Node.js {s} ({d:.1} MB)?", .{ nameOf(sv), runtime.min_major, runtime.node_version, @as(f64, @floatFromInt(dl.size)) / 1e6 }) catch {};
        actions = .{ .{ .name = "download", .label = "Download" }, .{ .name = "later", .label = "Not Now" } };
    } else if (dl.catalog != null) {
        w.print("{s} isn't installed, so {s} files have no language server. Download the build that fits your Zig?", .{ name, sv.language }) catch {};
        actions = .{ .{ .name = "download", .label = "Download" }, .{ .name = "later", .label = "Not Now" } };
    } else {
        w.print("{s} isn't installed, so {s} files have no language server. Download it ({d:.1} MB)?", .{ name, sv.language, @as(f64, @floatFromInt(dl.size)) / 1e6 }) catch {};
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
            s.fail("cancelled", .{});
        } else try start(v, f, sv),
        else => {
            Servers.decline(sv);
            s.reset();
        },
    };
    return r.height;
}

/// Starts downloading `sv`'s program beside it: `bin/.<name>.download`.
/// `f`: a `*zui.Ui.Frame`, or in tests anything with its `fetch` and
/// `download`.
fn start(v: *View, f: anytype, sv: *Servers.Server) !void {
    const s = &v.server_download;
    if (!sv.wants_runtime) if (sv.download.?.catalog) |kind| if (s.found == null) return ask(v, f, sv, kind);
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const t = targetOf(s, v.servers.?, sv, &tbuf) orelse return s.fail("no folder for it", .{});
    const dl = t.dl;
    const bin = t.bin;
    const io = v.servers.?.files.io;
    std.Io.Dir.cwd().createDirPath(io, bin) catch |e| return s.fail("{s} couldn't be made ({t})", .{ bin, e });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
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

/// A catalog asked which build fits (#263): zigtools for the Zig on the
/// merged `PATH`.
fn ask(v: *View, f: anytype, sv: *Servers.Server, kind: catalog.Kind) !void {
    const s = &v.server_download;
    const servers = v.servers.?;
    const fs = servers.files;
    const gpa = v.editor.gpa;
    var zig_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root: ?[]const u8 = if (v.project.root.len > 0) v.project.root else null;
    const zig = format.program(&zig_buf, gpa, fs.io, fs.env, root, fs.config.env, "zig") orelse
        return s.fail("Zig isn't installed, and {s} needs it; install Zig first", .{nameOf(sv)});
    const version = catalog.zigVersion(gpa, fs.io, zig) orelse return s.fail("{s} didn't say its version", .{zig});
    defer gpa.free(version);
    var url_buf: [512]u8 = undefined;
    const url = catalog.url(&url_buf, kind, version) catch return s.fail("Zig's version {s} can't be asked of the catalog", .{version});
    s.why_len = 0;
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
    if (s.step == .file) return;
    const sv = live(s, servers, null) orelse return;
    for (fetched) |got| if (got.id == id) {
        s.id = null;
        const res = got.result catch |e| return s.fail("the catalog couldn't be reached ({t})", .{e});
        if (res.status != 200) return s.fail("the catalog answered {d}", .{res.status});
        if (s.arena == null) s.arena = .init(v.editor.gpa);
        const a = s.arena.?.allocator();
        switch (s.step) {
            .catalog => {
                const ans = catalog.answer(a, sv.download.?.catalog.?, res.body, download.system orelse "") catch
                    return s.fail("the catalog's answer couldn't be read", .{});
                switch (ans) {
                    .none => |why| return s.fail("{s}", .{why}),
                    .found => |fd| s.found = fd,
                }
                s.id = f.fetch(.{ .url = s.found.?.signature, .headers = &.{.{ .name = "User-Agent", .value = "swala" }}, .limits = .{ .body_bytes = 4 << 10 } }) catch |e| return s.fail("{t}", .{e});
                s.step = .signature;
            },
            .signature => {
                s.signature = try a.dupe(u8, res.body);
                try start(v, f, sv);
            },
            .file => unreachable,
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
        if (dl.catalog) |kind| signed(v.editor.gpa, io, bin, nameOf(sv), kind, s.signature, s.found.?.file) catch |e| {
            var buf: [std.fs.max_name_bytes + 16]u8 = undefined;
            if (std.fmt.bufPrint(&buf, ".{s}.download", .{nameOf(sv)})) |p| bin.deleteFile(io, p) catch {} else |_| {}
            return s.fail("{s}", .{switch (e) {
                error.WrongKey, error.BadSignature, error.Malformed => "its signature doesn't hold under the catalog's key",
                else => @errorName(e),
            }});
        };
        download.install(v.editor.gpa, io, bin, t.name, dl) catch |e| return s.fail("it couldn't be unpacked ({t})", .{e});
        log.info("{s}: installed in {s}", .{ t.name, bin_path });
        if (sv.wants_runtime) {
            v.say(.info, "Node.js {s} is installed; {s} starts now.", .{ runtime.node_version, nameOf(sv) });
            servers.runtimeInstalled();
        } else {
            v.say(.info, "{s} is installed; it starts now.", .{nameOf(sv)});
            servers.installed(sv);
        }
        s.reset();
    };
}

/// The download in `bin` checked against `sig` under `kind`'s key, as
/// the file `file` (#263).
fn signed(gpa: std.mem.Allocator, io: std.Io, bin: std.Io.Dir, name: []const u8, kind: catalog.Kind, sig: []const u8, file: []const u8) !void {
    var buf: [std.fs.max_name_bytes + 16]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".{s}.download", .{name});
    const bytes = try bin.readFileAlloc(io, path, gpa, .limited(download.max_size));
    defer gpa.free(bytes);
    try minisign.verify(kind.key(), sig, bytes, file);
}
