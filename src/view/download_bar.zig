// SPDX-License-Identifier: MIT

//! A language server's download offered (#99): an info bar over the
//! editor when a plugin's server isn't on `PATH` or in its `bin/` and the
//! plugin pins a download for this system (`lsp/download.zig`). "Download"
//! fetches it through zui's `Frame.download` (checked against its SHA-256,
//! at most its `size`, resumable), the program is taken out and put in
//! place and the server starts; the bar shows its progress with Cancel.
//! "Not now" (or closing the bar) holds for the run; a failure says why
//! and offers to try again.
// ponytail: unpacked on the frame thread (a program of up to
// `download.max_program` bytes), as plugin installs are.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Servers = @import("../lsp/Servers.zig");
const download = @import("../lsp/download.zig");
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

    fn why(s: *const State) []const u8 {
        return s.why_buf[0..s.why_len];
    }

    fn fail(s: *State, comptime fmt: []const u8, args: anytype) void {
        const text: []const u8 = std.fmt.bufPrint(&s.why_buf, fmt, args) catch "";
        s.why_len = text.len;
        s.id = null;
    }
};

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
    s.* = .{ .serial = s.serial };
    return null;
}

/// The bar, over the editor in `area`; its height (0 when none shows).
pub fn build(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect) !f32 {
    const s = &v.server_download;
    const servers = v.servers orelse return 0;
    _ = live(s, servers, f);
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
        s.* = .{ .serial = s.serial };
        return 0;
    }
    const dl = sv.download.?;
    const name = nameOf(sv);
    var w: std.Io.Writer = .fixed(&s.text_buf);
    var actions: [2]zui.Action = undefined;
    var n_actions: usize = 2;
    var severity: zui.widgets.Severity = .question;
    if (s.id) |id| {
        w.print("Downloading {s}", .{name}) catch {};
        if (f.progressOf(id)) |p| if (p.fraction()) |x| w.print(": {d}%", .{@as(u32, @intFromFloat(x * 100))}) catch {};
        w.writeAll("…") catch {};
        actions[0] = .{ .name = "cancel", .label = "Cancel" };
        n_actions = 1;
        f.redraw_in = @min(f.redraw_in orelse 250, 250);
    } else if (s.why_len > 0) {
        w.print("{s} couldn't be downloaded: {s}.", .{ name, s.why() }) catch {};
        actions = .{ .{ .name = "download", .label = "Try Again" }, .{ .name = "later", .label = "Not Now" } };
        severity = .@"error";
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
            s.* = .{ .serial = s.serial };
        },
    };
    return r.height;
}

/// Starts downloading `sv`'s program beside it: `bin/.<name>.download`.
fn start(v: *View, f: *zui.Ui.Frame, sv: *Servers.Server) !void {
    const s = &v.server_download;
    const dl = sv.download.?;
    const bin = std.fs.path.dirname(sv.argv[0]) orelse return s.fail("no folder for it", .{});
    const io = v.servers.?.files.io;
    std.Io.Dir.cwd().createDirPath(io, bin) catch |e| return s.fail("{s} couldn't be made ({t})", .{ bin, e });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = download.partPath(&buf, bin, nameOf(sv)) catch return s.fail("its path is too long", .{});
    s.why_len = 0;
    s.id = f.download(dl.url, path, .{
        .headers = &.{.{ .name = "User-Agent", .value = "swala" }},
        .sha256 = dl.sha256,
        .resumable = true,
        .limits = .{ .body_bytes = dl.size },
    }) catch |e| return s.fail("{t}", .{e});
    log.info("{s}: downloading {s}", .{ nameOf(sv), dl.url });
}

/// The download's answer, when it's in (`Frame.downloaded`): installed
/// and started, or why not.
pub fn take(v: *View, downloaded: []const zui.Ui.Downloaded) !void {
    const s = &v.server_download;
    const servers = v.servers orelse return;
    const id = s.id orelse return;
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
        const bin_path = std.fs.path.dirname(sv.argv[0]).?;
        var bin = std.Io.Dir.cwd().openDir(io, bin_path, .{}) catch |e| return s.fail("{t}", .{e});
        defer bin.close(io);
        download.install(v.editor.gpa, io, bin, nameOf(sv), sv.download.?) catch |e| return s.fail("it couldn't be unpacked ({t})", .{e});
        log.info("{s}: installed in {s}", .{ nameOf(sv), bin_path });
        v.say(.info, "{s} is installed; it starts now.", .{nameOf(sv)});
        servers.installed(sv);
        s.* = .{ .serial = s.serial };
    };
}
