// SPDX-License-Identifier: MIT

//! The trust question (#152): an info bar when the folder open has
//! settings of its own that run programs (`config.gated_keys`) and isn't
//! trusted: "Trust Folder" applies them and keeps the folder trusted;
//! closing it leaves them off for now (asked again next time it opens).
//! The `trust_folder` and `restrict_folder` commands change it any time.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Editor = @import("../Editor.zig");

/// The question, while asked.
pub const Ask = struct {
    revealed: bool = false,
    buf: [256]u8 = undefined,
    len: usize = 0,
    /// Counts the questions: a new one is a bar of its own.
    serial: u64 = 0,

    pub fn text(a: *const Ask) []const u8 {
        return a.buf[0..a.len];
    }
};

/// Whether `root` (the folder open) is trusted.
pub fn trusts(v: *const View, root: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return v.trust.trusts(absolute(v, root, &buf));
}

fn absolute(v: *const View, root: []const u8, buf: []u8) []const u8 {
    if (std.fs.path.isAbsolute(root)) return root;
    const store = v.trust_store orelse return root;
    const n = std.Io.Dir.cwd().realPathFile(store.io, root, buf) catch return root;
    return buf[0..n];
}

/// Asks about `gated` (the settings left out), or stops asking when
/// there are none.
pub fn askTrust(v: *View, gated: []const []const u8) void {
    const a = &v.trust_ask;
    if (gated.len == 0) {
        a.revealed = false;
        return;
    }
    var w: std.Io.Writer = .fixed(&a.buf);
    w.writeAll("This folder's settings run programs (") catch {};
    for (gated, 0..) |g, i| w.print("{s}{s}", .{ if (i > 0) ", " else "", g }) catch {};
    w.writeAll("): they stay off until you trust it.") catch {};
    a.len = w.end;
    if (!a.revealed) a.serial +%= 1;
    a.revealed = true;
}

/// The `trust_folder` command: the folder open trusted, kept.
pub fn trustFolder(v: *View) Editor.Error!void {
    return setTrust(v, true);
}

/// The `restrict_folder` command: its trust taken back.
// ponytail: only the folder's own line goes; a folder it's in that is
// trusted still trusts it.
pub fn restrictFolder(v: *View) Editor.Error!void {
    return setTrust(v, false);
}

fn setTrust(v: *View, trusted: bool) Editor.Error!void {
    const root = v.project_root orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = absolute(v, root, &buf);
    v.trust.set(v.editor.gpa, abs, trusted) catch return error.OutOfMemory;
    if (v.trust_store) |st| v.trust.save(v.editor.gpa, st.io, st.dir);
    v.trust_changed = true;
}

const actions = [_]zui.Action{.{ .name = "trust_folder", .label = "Trust Folder" }};

/// The bar across the top of `area`; its height.
pub fn build(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect) !f32 {
    const a = &v.trust_ask;
    if (!a.revealed or v.frames_built == 0) return 0;
    const r = try zui.widgets.infoBar(f, @src(), area, a.text(), &a.revealed, .{
        .severity = .question,
        .key = a.serial,
        .actions = &actions,
    });
    if (r.pressed.len > 0) {
        try trustFolder(v);
        a.revealed = false;
    }
    return r.height;
}
