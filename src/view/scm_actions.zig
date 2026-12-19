// SPDX-License-Identifier: MIT

//! What Source Control's buttons do (#420): Stage and Unstage a file or
//! a group (through `stage.zig`, as the stage commands), and Roll back:
//! a changed or deleted file gets the index's text back, an untracked
//! file is deleted. A roll back is asked first ("Roll Back Changes?"):
//! it loses work. A file open with unsaved edits isn't rolled back or
//! staged (said why); one open without them is changed through its
//! document (one undo step) and saved.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Buffer = @import("../Editor.zig").Buffer;
const scm = @import("../scm_panel.zig");
const SourceControl = scm.SourceControl;
const staging = @import("../staging.zig");
const stage = @import("stage.zig");

const log = std.log.scoped(.swala);

/// A roll back waiting for its answer.
pub const Ask = struct {
    /// All the Unstaged group's files, or the one in `full`.
    all: bool,
    full: std.ArrayList(u8) = .empty,
    /// The file's path in the work tree: `full`'s last `rel_len` bytes.
    rel_len: usize = 0,
    code: u8 = 0,

    pub fn deinit(a: *Ask, gpa: std.mem.Allocator) void {
        a.full.deinit(gpa);
    }

    fn rel(a: *const Ask) []const u8 {
        return a.full.items[a.full.items.len - a.rel_len ..];
    }
};

/// Does what Source Control asked.
pub fn take(v: *View, o: SourceControl.Outcome) !bool {
    switch (o) {
        .open => |path| {
            // A changed file opens with its changes shown (#24).
            const moved = try v.openFile(path);
            v.diff_view.open(null);
            return moved;
        },
        .branches => |at| {
            try @import("branches.zig").show(v, at);
            return false;
        },
        .fetch => try @import("fetching.zig").request(v),
        .cancel_fetch => v.fetcher.cancel(),
        .push => try @import("fetching.zig").requestPush(v),
        .stage => |file| try stage.stageAt(v, file.full, file.rel, true),
        .unstage => |file| try stage.stageAt(v, file.full, file.rel, false),
        .stage_all, .unstage_all => {
            const staging_ = o == .stage_all;
            var done: usize = 0;
            var failed: usize = 0;
            var last: []const u8 = "";
            for (v.scm.rows()) |r| if (r.code != 0 and r.group == (if (staging_) SourceControl.Group.unstaged else .staged)) {
                if (try stage.stageQuiet(v, r.full, r.text, staging_)) done += 1 else {
                    failed += 1;
                    last = std.fs.path.basename(r.text);
                }
            };
            const verb = if (staging_) "Staged" else "Unstaged";
            const s = if (done == 1) "" else "s";
            if (failed == 0)
                v.say(.info, "{s} {d} file{s}.", .{ verb, done, s })
            else if (failed == 1)
                v.say(.warning, "{s} {d} file{s}; {s} couldn't be.", .{ verb, done, s, last })
            else
                v.say(.warning, "{s} {d} file{s}; {d} couldn't be (the log says why).", .{ verb, done, s, failed });
        },
        .roll_back => |file| try ask(v, .{ .all = false, .code = file.code }, file.full, file.rel),
        .roll_back_all => try ask(v, .{ .all = true }, "", ""),
    }
    return false;
}

fn ask(v: *View, a: Ask, full: []const u8, rel: []const u8) !void {
    if (v.scm_ask) |*old| old.deinit(v.editor.gpa);
    v.scm_ask = a;
    try v.scm_ask.?.full.appendSlice(v.editor.gpa, full);
    v.scm_ask.?.rel_len = rel.len;
    v.scm_ask_open = true;
}

/// The question, while one waits: "Roll Back Changes?" with Cancel and
/// Roll Back (Delete for an untracked file).
pub fn dialog(v: *View, f: *zui.Ui.Frame) !void {
    const a = &(v.scm_ask orelse return);
    if (!v.scm_ask_open) return drop(v);
    const gpa = v.editor.gpa;
    var untracked: usize = 0;
    var files: usize = 0;
    if (a.all) for (v.scm.rows()) |r| if (r.code != 0 and r.group == .unstaged) {
        files += 1;
        if (r.code == 'U') untracked += 1;
    };
    const name = std.fs.path.basename(a.rel());
    const said = if (a.all)
        try std.fmt.allocPrint(f.arena, "Roll back {d} file{s}? Your unstaged changes to them are lost{s}", .{ files, if (files == 1) "" else "s", if (untracked > 0) try std.fmt.allocPrint(f.arena, ", and {d} untracked file{s} will be deleted.", .{ untracked, if (untracked == 1) "" else "s" }) else "." })
    else if (a.code == 'U')
        try std.fmt.allocPrint(f.arena, "{s} isn't in Git: it will be deleted.", .{name})
    else if (a.code == 'D')
        try std.fmt.allocPrint(f.arena, "Bring {s} back as Git's index has it?", .{name})
    else
        try std.fmt.allocPrint(f.arena, "Roll back {s}? Your unstaged changes to it are lost.", .{name});
    const verb = if (!a.all and a.code == 'U') "Delete" else "Roll Back";
    const s = f.scale;
    const ctrl = zui.widgets.controlHeight(f);
    const gap = @round(f.theme.spacing.sm * s);
    const pad = @round(f.theme.spacing.lg * s);
    const w = @min(f.width, 420 * s);
    const text_h = 2 * ctrl;
    const h = 2 * pad + ctrl + gap + text_h + pad + ctrl;
    const r = try zui.widgets.beginDialog(f, @src(), &v.scm_ask_open, w, h, .{ .title = "Roll Back Changes?" }) orelse return;
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const bw = @min(110 * s, @max(0, (r.w - gap) / 2));
    const y = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    // Destructive: in the theme's error color, as Save Changes? draws
    // Discard.
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ctrl }, verb, .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } });
    if (cancel or go) v.scm_ask_open = false;
    try zui.widgets.endDialog(f);
    if (!go) {
        if (!v.scm_ask_open) drop(v);
        return;
    }
    if (a.all) {
        var done: usize = 0;
        var left: usize = 0;
        for (v.scm.rows()) |row| if (row.code != 0 and row.group == .unstaged) {
            if (try rollBack(v, row.full, row.text, row.code)) done += 1 else left += 1;
        };
        // One refused alone: its reason (said by rollBack) stays.
        if (left == 0)
            v.say(.info, "Rolled back {d} file{s}.", .{ done, if (done == 1) "" else "s" })
        else if (done > 0 or left > 1)
            v.say(.warning, "Rolled back {d} file{s}; {d} left as {s} (unsaved edits, or see the log).", .{ done, if (done == 1) "" else "s", left, if (left == 1) "it was" else "they were" });
    } else if (try rollBack(v, a.full.items, a.rel(), a.code)) {
        v.say(.info, "{s} {s}.", .{ if (a.code == 'U') "Deleted" else "Rolled back", name });
    }
    _ = gpa;
    drop(v);
}

fn drop(v: *View) void {
    if (v.scm_ask) |*a| a.deinit(v.editor.gpa);
    v.scm_ask = null;
}

/// File `full` (`rel` in its work tree) as Git's index has it, or gone
/// when untracked; true when done (else said why). Only a file of the
/// folder open's repository, its folder within the work tree (no link
/// out of it), and an untracked one only while the index still hasn't
/// it.
pub fn rollBack(v: *View, full: []const u8, rel: []const u8, code: u8) !bool {
    const gpa = v.editor.gpa;
    const fs = v.files orelse return false;
    const io = fs.io;
    const open = fs.find(full);
    if (open) |o| if (o.doc.modified()) {
        v.say(.info, "Save or undo your edits to {s} first.", .{rel});
        return false;
    };
    defer {
        v.scm.stale = true;
        v.review.stale = true;
        v.diff_view.staged = null;
    }
    // Its folder resolved within the work tree (a folder that's a link
    // out of it isn't): `Ctx.open`.
    var c = (staging.Ctx.open(gpa, io, full) catch |e| {
        v.say(.warning, "{s}: Git's index couldn't be read ({t}).", .{ rel, e });
        return false;
    }) orelse {
        v.say(.info, "{s}: its folder isn't in the repository's work tree (gone, or a link out of it).", .{rel});
        return false;
    };
    defer c.deinit();
    const tree = c.repo.work_tree orelse return false;
    if (!try sameRepo(gpa, io, v.project.root, tree)) {
        v.say(.info, "{s} isn't in the folder open's repository: left as it is.", .{rel});
        return false;
    }
    // Still the file the row named: a folder made a link to another
    // folder of the repository resolves to another file (#469).
    if (!staging.samePath(c.rel, rel)) {
        v.say(.info, "{s} is now {s} (a folder became a link): left as it is.", .{ rel, c.rel });
        return false;
    }
    var wt = std.Io.Dir.cwd().openDir(io, tree, .{}) catch |e| {
        v.say(.warning, "{s} couldn't be reached ({t}).", .{ rel, e });
        return false;
    };
    defer wt.close(io);
    const entry = (indexEntryOf(&c) catch |e| {
        v.say(.warning, "{s}: Git's index couldn't be read ({t}).", .{ rel, e });
        return false;
    });
    if (code == 'U') {
        if (entry != null) {
            v.say(.info, "{s} is in Git's index now: not deleted.", .{rel});
            return false;
        }
        wt.deleteFile(io, c.rel) catch |e| {
            v.say(.warning, "{s} couldn't be deleted ({t}).", .{ rel, e });
            return false;
        };
        return true;
    }
    const e = entry orelse {
        v.say(.info, "{s} isn't in Git's index.", .{rel});
        return false;
    };
    const text = try c.blob(e.oid);
    const link = e.mode == 0o120000;
    writeReplacing(io, wt, c.rel, text, if (link) .link else if (e.mode == 0o100755) .executable else .plain) catch |err| {
        v.say(.warning, "{s} couldn't be written ({t}).", .{ rel, err });
        return false;
    };
    // Open: its document takes the file's text back as one undo step,
    // marked saved (a link's target isn't text to show).
    if (open) |o| if (!link) o.doc.reload() catch |err| {
        v.say(.warning, "{s} was rolled back, but its tab couldn't read it again ({t}).", .{ rel, err });
        return false;
    };
    return true;
}

/// Whether `tree` is the work tree of the repository the folder `root`
/// is in.
fn sameRepo(gpa: std.mem.Allocator, io: std.Io, root: []const u8, tree: []const u8) !bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(io, root, &buf) catch return false];
    var repo = (@import("../git/Repo.zig").discover(gpa, io, abs, .{}) catch return false) orelse return false;
    defer repo.deinit();
    return std.mem.eql(u8, repo.work_tree orelse return false, tree);
}

const Kind = enum { plain, executable, link };

/// The index's stage-0 entry for the file, a link's too (staging's
/// `indexEntry` takes text only); a submodule or a file in conflict
/// refused.
fn indexEntryOf(c: *staging.Ctx) !?staging.Entry {
    var x = (c.repo.readIndex(c.repo.gpa) catch return error.Unreadable) orelse return null;
    defer x.deinit();
    var conflicted = false;
    for (x.entries) |e| if (std.mem.eql(u8, e.path, c.rel)) {
        if (e.stage != 0) {
            conflicted = true;
            continue;
        }
        if (e.mode != 0o100644 and e.mode != 0o100755 and e.mode != 0o120000) return error.NotTracked;
        return .{ .oid = e.oid, .mode = e.mode };
    };
    if (conflicted) return error.Conflicted;
    return null;
}

/// `text` written to `path` (in `dir`) as a new file, or a link to
/// `text`, renamed over what's there: a link at `path` is replaced,
/// never written through; a write that stops leaves the old file.
fn writeReplacing(io: std.Io, dir: std.Io.Dir, path: []const u8, text: []const u8, kind: Kind) !void {
    const folder = std.fs.path.dirname(path);
    var rand: [8]u8 = undefined;
    io.random(&rand);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = if (folder) |d|
        try std.fmt.bufPrint(&tmp_buf, "{s}/.{s}.swala-{x}", .{ d, std.fs.path.basename(path), rand })
    else
        try std.fmt.bufPrint(&tmp_buf, ".{s}.swala-{x}", .{ std.fs.path.basename(path), rand });
    if (kind == .link) {
        try dir.symLink(io, text, tmp, .{});
    } else {
        const mode: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit) .fromMode(if (kind == .executable) 0o755 else 0o644) else .default_file;
        dir.writeFile(io, .{ .sub_path = tmp, .data = text, .flags = .{ .exclusive = true, .permissions = mode } }) catch |e| {
            dir.deleteFile(io, tmp) catch {};
            return e;
        };
    }
    dir.rename(tmp, dir, path, io) catch |e| {
        dir.deleteFile(io, tmp) catch {};
        return e;
    };
}
