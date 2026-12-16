// SPDX-License-Identifier: MIT

//! A plugin suggested (#217): an info bar over the editor when the file
//! shown has a plugin in the index that would color it or give it a
//! language server (`suggest.zig` picks it). "Download" opens the
//! plugin's archive through the desktop, to unpack into the plugins
//! folder; "Don't Suggest" keeps it from being suggested again (the state
//! folder's `plugin-suggestions`); closing it is "not now". One bar at a
//! time, each plugin at most once a run.
// ponytail: no Install button until swala installs plugins itself (#98),
// which then also keeps the index this reads.

const std = @import("std");
const zui = @import("zui");
const suggest = @import("../suggest.zig");
const View = @import("../view.zig").View;

pub const Installed = struct { id: []const u8, enabled: bool };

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
    /// The bar: its plugin, while shown.
    current: ?*const suggest.Entry = null,
    revealed: bool = false,
    serial: u64 = 0,
    buf: [320]u8 = undefined,
    len: usize = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.index) |*i| i.deinit();
        for (s.declined.items) |x| gpa.free(x);
        s.declined.deinit(gpa);
        for (s.shown.items) |x| gpa.free(x);
        s.shown.deinit(gpa);
        s.* = .{};
    }

    pub fn text(s: *const State) []const u8 {
        return s.buf[0..s.len];
    }
};

/// Suggests a plugin for `want` if the index has one and none is shown.
pub fn consider(v: *View, want: suggest.Want, skip: suggest.Skip, version: []const u8) error{OutOfMemory}!void {
    const s = &v.suggestion;
    if (!s.on or s.revealed) return;
    const index = s.index orelse return;
    var full = skip;
    full.declined = @ptrCast(s.declined.items);
    full.shown = @ptrCast(s.shown.items);
    const e = suggest.pick(index.entries, want, full, version) orelse return;
    try s.shown.append(v.editor.gpa, try v.editor.gpa.dupe(u8, e.id));
    var w: std.Io.Writer = .fixed(&s.buf);
    w.print("{s} files: the {s} plugin (", .{ e.name, e.name }) catch {};
    var n: usize = 0;
    for (e.kinds) |k| {
        const word = if (std.mem.eql(u8, k, "grammars")) "grammar" else if (std.mem.eql(u8, k, "language_servers")) "language server" else continue;
        w.print("{s}{s}", .{ if (n > 0) ", " else "", word }) catch {};
        n += 1;
    }
    if (n == 0) w.writeAll("colors") catch {};
    w.writeAll(") would help. Download it into ~/.local/share/swala/plugins/.") catch {};
    s.len = w.end;
    s.current = e;
    s.revealed = true;
    s.serial +%= 1;
}

/// The bar across the top of `area`; its height.
pub fn build(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect) !f32 {
    const s = &v.suggestion;
    const e = s.current orelse return 0;
    if (!s.revealed) return 0;
    var dont_buf: [96]u8 = undefined;
    const dont = std.fmt.bufPrint(&dont_buf, "Don't Suggest {s}", .{e.name}) catch "Don't Suggest";
    const actions = [_]zui.Action{
        .{ .name = "download", .label = "Download", .enabled = e.url.len > 0 },
        .{ .name = "decline", .label = dont },
    };
    const r = try zui.widgets.infoBar(f, @src(), area, s.text(), &s.revealed, .{
        .severity = .question,
        .key = s.serial,
        .actions = &actions,
    });
    for (r.pressed) |k| switch (k) {
        0 => {
            _ = f.openUri(e.url) catch |err| v.say(.warning, "The download didn't open: {t}.", .{err});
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
