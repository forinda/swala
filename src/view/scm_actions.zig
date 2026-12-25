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
const write = @import("../git/write.zig");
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
    /// For `all`: the rows the question was about, as they were when it
    /// opened (each `full`, `rel_len`, `code`), and the folder open then;
    /// rows come since aren't rolled back (#469).
    rows: std.ArrayList(Row) = .empty,
    root: std.ArrayList(u8) = .empty,

    pub const Row = struct { full: []u8, rel_len: usize, code: u8 };

    pub fn deinit(a: *Ask, gpa: std.mem.Allocator) void {
        a.full.deinit(gpa);
        for (a.rows.items) |r| gpa.free(r.full);
        a.rows.deinit(gpa);
        a.root.deinit(gpa);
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
            // A file with merge conflicts opens on them, not its diff (#429).
            if (@import("conflict_blocks.zig").of(v).len == 0) v.diff_view.open(null) else v.diff_view.shown = false;
            return moved;
        },
        .open_text => |path| {
            const moved = try v.openFile(path);
            if (!moved) return false; // not opened: the view as it was
            v.diff_view.shown = false;
            v.focus_text_now = true; // the keys on the text (#489 review)
            return moved;
        },
        .branches => |at| {
            try @import("branches.zig").show(v, at);
            return false;
        },
        .fetch => try @import("fetching.zig").request(v),
        .cancel_fetch => v.fetcher.cancel(),
        .push => try @import("fetching.zig").requestPush(v),
        .push_tags => try @import("fetching.zig").requestPushTags(v),
        .pull => try @import("fetching.zig").requestPull(v),
        .sync => try @import("fetching.zig").requestSync(v),
        .publish => try @import("fetching.zig").requestPublish(v),
        .remotes => |at| try @import("remotes.zig").show(v, at),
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
        .commit => try @import("committing.zig").request(v, v.scm.box.message.items, v.scm.box.amend, true),
        .operation => |a| try @import("sequencing.zig").act(v, a),
        .stash_ask, .stash_staged, .stash_apply, .stash_pop, .stash_drop, .show_stash => try @import("stashes.zig").take(v, o),
        .open_worktree => |w| try @import("worktrees.zig").choose(v, w.path, w.unopenable, w.current),
    }
    return false;
}

/// Asks about rolling back the one file `full` (`rel` in its work tree,
/// Source Control's letter `code`): the diff view's Roll back (#486).
pub fn askOne(v: *View, full: []const u8, rel: []const u8, code: u8) !void {
    // `Ask.rel` is `full`'s last `rel.len` bytes: only a `full` ending
    // with `rel` keeps that true.
    if (!std.mem.endsWith(u8, full, rel)) return v.say(.info, "{s}: its path in the work tree couldn't be told: left as it is.", .{rel});
    return ask(v, .{ .all = false, .code = code }, full, rel);
}

fn ask(v: *View, a: Ask, full: []const u8, rel: []const u8) !void {
    if (v.scm_ask) |*old| old.deinit(v.editor.gpa);
    v.scm_ask = a;
    try v.scm_ask.?.full.appendSlice(v.editor.gpa, full);
    v.scm_ask.?.rel_len = rel.len;
    if (a.all) {
        const q = &v.scm_ask.?;
        try q.root.appendSlice(v.editor.gpa, v.project.root);
        for (v.scm.rows()) |r| if (r.code != 0 and r.group == .unstaged) {
            const full_ = try v.editor.gpa.dupe(u8, r.full);
            errdefer v.editor.gpa.free(full_);
            try q.rows.append(v.editor.gpa, .{ .full = full_, .rel_len = r.text.len, .code = r.code });
        };
    }
    v.scm_ask_open = true;
}

/// Whether Source Control still lists `row` with the same letter, unstaged.
fn stillListed(v: *View, row: Ask.Row) bool {
    for (v.scm.rows()) |r| if (r.group == .unstaged and r.code == row.code and std.mem.eql(u8, r.full, row.full)) return true;
    return false;
}

/// The question, while one waits: "Roll Back Changes?" with Cancel and
/// Roll Back (Delete for an untracked file).
pub fn dialog(v: *View, f: *zui.Ui.Frame) !void {
    const a = &(v.scm_ask orelse return);
    if (!v.scm_ask_open) return drop(v);
    const gpa = v.editor.gpa;
    var untracked: usize = 0;
    var files: usize = 0;
    if (a.all) for (a.rows.items) |r| {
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
    const dlg = try zui.widgets.beginDialog(f, @src(), &v.scm_ask_open, w, h, .{ .title = "Roll Back Changes?" }) orelse return;
    const r = dlg.rect;
    try zui.widgets.label(f, .{ .x = r.x, .y = r.y, .w = r.w, .h = @max(0, @min(text_h, r.h - ctrl - pad)) }, said, .{ .wrap = true });
    const bw = @min(110 * s, @max(0, (r.w - gap) / 2));
    const y = r.y + r.h - ctrl;
    const cancel = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - 2 * bw - gap, .y = y, .w = bw, .h = ctrl }, "Cancel", .{});
    // Destructive: in the theme's error color, as Save Changes? draws
    // Discard.
    const go = try zui.widgets.button(f, @src(), .{ .x = r.x + r.w - bw, .y = y, .w = bw, .h = ctrl }, verb, .{ .kind = .primary, .style = .{ .colors = .{ .accent = f.theme.colors.invalid } } });
    if (cancel or go) v.scm_ask_open = false;
    try dlg.end();
    if (!go) {
        if (!v.scm_ask_open) drop(v);
        return;
    }
    if (a.all) {
        if (!std.mem.eql(u8, a.root.items, v.project.root)) {
            v.say(.info, "Another folder is open now: nothing rolled back.", .{});
            return drop(v);
        }
        var done: usize = 0;
        var left: usize = 0;
        var stale: usize = 0;
        var skipped: usize = 0;
        for (a.rows.items) |row| {
            // Gone from the list, or changed in kind, since it was asked.
            if (!stillListed(v, row)) {
                left += 1;
                skipped += 1;
                continue;
            }
            switch (try rollBack(v, row.full, row.full[row.full.len - row.rel_len ..], row.code)) {
                .done => done += 1,
                .stale => {
                    done += 1;
                    stale += 1;
                },
                .refused => left += 1,
            }
        }
        const s_ = if (done == 1) "" else "s";
        // One refused alone: its reason (said by rollBack) stays; so does
        // a lone tab that couldn't read its file again.
        // Left only for changing since the question: nothing said that
        // yet (#469).
        if (done == 0 and left == 1 and skipped == 1)
            v.say(.info, "Nothing rolled back: the file changed in Git since you were asked.", .{})
        else if (left == 0 and stale == 0)
            v.say(.info, "Rolled back {d} file{s}.", .{ done, s_ })
        else if (left == 0 and stale > 0) {
            if (done > 1) v.say(.warning, "Rolled back {d} files; {d} of their tabs couldn't read them again: close and reopen them.", .{ done, stale });
        } else if (done > 0 or left > 1)
            v.say(.warning, "Rolled back {d} file{s}{s}; {d} left as {s} (unsaved edits, changed since you were asked, or see the log).", .{ done, s_, if (stale > 0) " (some tabs not read again)" else "", left, if (left == 1) "it was" else "they were" });
    } else if (try rollBack(v, a.full.items, a.rel(), a.code) == .done) {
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
/// What `rollBack` did: `stale` the file restored but its tab not
/// read again (said).
pub const Rolled = enum { done, stale, refused };

pub fn rollBack(v: *View, full: []const u8, rel: []const u8, code: u8) !Rolled {
    const gpa = v.editor.gpa;
    const fs = v.files orelse return .refused;
    const io = fs.io;
    const open = fs.find(full);
    if (open) |o| if (o.doc.modified()) {
        v.say(.info, "Save or undo your edits to {s} first.", .{rel});
        return .refused;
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
        return .refused;
    }) orelse {
        v.say(.info, "{s}: its folder isn't in the repository's work tree (gone, or a link out of it).", .{rel});
        return .refused;
    };
    defer c.deinit();
    const tree = c.repo.work_tree orelse return .refused;
    if (!try sameRepo(gpa, io, v.project.root, tree)) {
        v.say(.info, "{s} isn't in the folder open's repository: left as it is.", .{rel});
        return .refused;
    }
    // Still the file the row named: a folder made a link to another
    // folder of the repository resolves to another file (#469).
    if (!staging.samePath(c.rel, rel)) {
        v.say(.info, "{s} is now {s} (a folder became a link): left as it is.", .{ rel, c.rel });
        return .refused;
    }
    var wt = std.Io.Dir.cwd().openDir(io, tree, .{}) catch |e| {
        v.say(.warning, "{s} couldn't be reached ({t}).", .{ rel, e });
        return .refused;
    };
    defer wt.close(io);
    const entry = (indexEntryOf(&c) catch |e| {
        v.say(.warning, "{s}: Git's index couldn't be read ({t}).", .{ rel, e });
        return .refused;
    });
    if (code == 'U') {
        // Git's own files are never deleted as untracked ones (#490 review).
        if (@import("../git_marks.zig").inGit(rel, @import("builtin").os.tag == .windows)) {
            v.say(.info, "{s} is git's own file: not deleted.", .{rel});
            return .refused;
        }
        if (entry != null) {
            v.say(.info, "{s} is in Git's index now: not deleted.", .{rel});
            return .refused;
        }
        // Under the index's lock, read again: another git staging it
        // meanwhile keeps it (#469).
        var lock = write.Lock.take(&c.repo) catch {
            v.say(.info, "Another git command holds the index (index.lock): {s} not deleted.", .{rel});
            return .refused;
        };
        defer lock.drop(&c.repo);
        // Only an index read under it that finds no entry lets it go: a
        // read that fails (an index that doesn't read, a conflict) refuses
        // (#469).
        const again = indexEntryOf(&c) catch |e| {
            v.say(.warning, "{s}: Git's index couldn't be read ({t}): not deleted.", .{ rel, e });
            return .refused;
        };
        if (again != null) {
            v.say(.info, "{s} is in Git's index now: not deleted.", .{rel});
            return .refused;
        }
        wt.deleteFile(io, c.rel) catch |e| {
            v.say(.warning, "{s} couldn't be deleted ({t}).", .{ rel, e });
            return .refused;
        };
        // Its tab (no unsaved edits: refused above) has no file now.
        if (open) |o| try @import("tabs.zig").closeTabNow(v, o);
        return .done;
    }
    const e = entry orelse {
        v.say(.info, "{s} isn't in Git's index.", .{rel});
        return .refused;
    };
    const text = try c.blob(e.oid);
    const link = e.mode == 0o120000;
    writeReplacing(io, wt, c.rel, text, if (link) .link else if (e.mode == 0o100755) .executable else .plain) catch |err| {
        v.say(.warning, "{s} couldn't be written ({t}).", .{ rel, err });
        return .refused;
    };
    // Open: its document takes the file's text back as one undo step,
    // marked saved (a link's target isn't text to show).
    // Now a link: a tab of the file's text has nothing to show.
    if (open) |o| if (link) try @import("tabs.zig").closeTabNow(v, o);
    if (open) |o| if (!link) o.doc.reload() catch |err| {
        v.say(.warning, "{s} was rolled back, but its tab couldn't read it again ({t}).", .{ rel, err });
        return .stale;
    };
    return .done;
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
