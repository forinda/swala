// SPDX-License-Identifier: MIT

//! Staging from the window (#202): `stage_change` (Ctrl+Alt+A),
//! `unstage_change` (Ctrl+Shift+Alt+A), `stage_file` (Ctrl+K Alt+A) and
//! `unstage_file` (Ctrl+K Shift+Alt+A), through `staging.zig`. In Review
//! Changes they take the selected row's change or file; elsewhere (the
//! diff view too) the shown file and the change at the caret's line (the
//! diff view's selected row). The staged text is the file as saved: one
//! with unsaved edits is refused with a word to save it first. What
//! happened is said; Source Control and the review read again.

const std = @import("std");
const View = @import("../view.zig").View;
const Buffer = @import("../Editor.zig").Buffer;
const staging = @import("../staging.zig");

/// A file, and for a change the work tree's lines it covers: a change's
/// own, or none past the caret's line (`len` 0: the change on that line,
/// or a deletion just before it; not one after it).
/// `exact`: `rel` is a Source Control row's path, which the file must
/// still resolve to (#469).
const Target = struct { path: []const u8, rel: []const u8, line: ?u32, len: u32 = 0, exact: bool = false };

/// The file and line the commands act on, or null (said why).
fn target(v: *View, change: bool) ?Target {
    if (v.review.shown) {
        const r = &v.review;
        if (r.stash != null) {
            v.say(.info, "A stash's changes aren't staged from here: apply or pop it.", .{});
            return null;
        }
        const res = r.result orelse return null;
        const fi = r.selected_file orelse {
            v.say(.info, "No file selected: choose a row of one.", .{});
            return null;
        };
        if (fi >= res.files.len) return null;
        const file = res.files[fi];
        if (!change) return .{ .path = file.path, .rel = file.rel, .line = null };
        const sc = r.selected_change orelse {
            v.say(.info, "No change selected: choose a line of one.", .{});
            return null;
        };
        const h = file.hunks[sc[1]];
        return .{ .path = file.path, .rel = file.rel, .line = h.b, .len = h.b_len };
    }
    const doc = v.document orelse return null;
    if (doc.isUntitled()) {
        v.say(.info, "Save the file first: an untitled file isn't in Git.", .{});
        return null;
    }
    const rel = std.fs.path.basename(doc.path);
    if (!change) return .{ .path = doc.path, .rel = rel, .line = null };
    if (v.diff_view.shown) if (v.diff_view.selected_hunk) |k| if (k < v.git_marks.hunks.len) {
        const h = v.git_marks.hunks[k];
        return .{ .path = doc.path, .rel = rel, .line = h.b, .len = h.b_len };
    };
    return .{ .path = doc.path, .rel = rel, .line = caretLine(v) orelse return null };
}

fn caretLine(v: *View) ?u32 {
    const b = &v.editor.buffer;
    const caret = (v.editor.selectionsOf(Buffer.local) catch return null).caret(b, 0);
    return @intCast(b.text.lineOf(caret) orelse return null);
}

/// Whether the file at `path` has unsaved edits (said if so).
fn unsaved(v: *View, t: Target) bool {
    const fs = v.files orelse return false;
    for (fs.list.items) |o| if (std.mem.eql(u8, o.doc.path, t.path) and o.doc.modified()) {
        v.say(.info, "Save {s} first: what's staged is the file as saved.", .{t.rel});
        return true;
    };
    return false;
}

/// How much of a file's change since HEAD is staged (#415).
pub const Staged = enum {
    /// The index has HEAD's (nothing staged).
    none,
    /// The index has the file as it is (all staged).
    all,
    /// Some of it.
    part,
    /// Not a file in Git, or its index couldn't be read.
    unknown,

    pub fn words(s: Staged) []const u8 {
        return switch (s) {
            .none => "Not staged",
            .all => "Staged",
            .part => "Partly staged",
            .unknown => "",
        };
    }
};

/// How much of the shown file's change is staged: its index entry
/// against HEAD's, and against the text (as saved: one with unsaved
/// edits is never all staged).
pub fn stagedOf(v: *View) Staged {
    const doc = v.document orelse return .unknown;
    if (doc.isUntitled()) return .unknown;
    const io = if (v.files) |fs| fs.io else return .unknown;
    var c = (staging.Ctx.open(v.editor.gpa, io, doc.path) catch return .unknown) orelse return .unknown;
    defer c.deinit();
    const head = c.headEntry() catch return .unknown;
    // In neither HEAD nor the index: untracked, nothing staged (Stage
    // file adds it). Gone from the index only: a deletion, not this.
    const index = (c.indexEntry() catch return .unknown) orelse return if (head == null) .none else .unknown;
    if (head) |hd| if (std.meta.eql(hd.oid, index.oid) and hd.mode == index.mode) return .none;
    if (doc.modified()) return .part;
    const len = v.editor.buffer.len();
    const text = v.editor.gpa.alloc(u8, len) catch return .unknown;
    defer v.editor.gpa.free(text);
    _ = v.editor.buffer.text.copy(0, text);
    const object = @import("../git/object.zig");
    if (!std.meta.eql(object.hash(.blob, text), index.oid)) return .part;
    // The bytes staged; the executable bit too (#469)?
    if (index.mode == 0o100644 or index.mode == 0o100755) {
        const exec = c.diskExecutable() catch return .unknown;
        if (exec != (index.mode == 0o100755)) return .part;
    }
    return .all;
}

const Op = union(enum) {
    stage_change,
    unstage_change,
    stage_file,
    unstage_file,
    stage_lines: struct { head: []const u32, work: []const u32, reviewed: ?[]const u8 = null },
};

fn run(v: *View, op: Op) !void {
    const change = op == .stage_change or op == .unstage_change;
    const t = target(v, change) orelse return;
    _ = try runOn(v, op, t, false);
}

/// Stages (or unstages) the file at `full` (`rel` in its work tree, as
/// said): Source Control's row buttons (#420).
pub fn stageAt(v: *View, full: []const u8, rel: []const u8, on: bool) !void {
    _ = try runOn(v, if (on) .stage_file else .unstage_file, .{ .path = full, .rel = rel, .line = null, .exact = true }, false);
}

/// `stageAt` saying only what went wrong; true when done (Stage all).
pub fn stageQuiet(v: *View, full: []const u8, rel: []const u8, on: bool) !bool {
    return runOn(v, if (on) .stage_file else .unstage_file, .{ .path = full, .rel = rel, .line = null, .exact = true }, true);
}

fn runOn(v: *View, op: Op, t: Target, quiet: bool) !bool {
    if (op != .unstage_file and unsaved(v, t)) return false;
    const gpa = v.editor.gpa;
    const io = if (v.files) |fs| fs.io else return false;
    var c = (staging.Ctx.open(gpa, io, t.path) catch |e| {
        say(v, t, e);
        return false;
    }) orelse {
        v.say(.info, "{s} isn't in a Git repository.", .{t.rel});
        return false;
    };
    defer c.deinit();
    if (t.exact and !staging.samePath(c.rel, t.rel)) {
        v.say(.info, "{s} is now {s} (a folder became a link): left as it is.", .{ t.rel, c.rel });
        return false;
    }
    const result = switch (op) {
        .stage_change => staging.stageChange(&c, t.line.?, t.len),
        .unstage_change => if (staging.indexLine(&c, t.line.?)) |l| staging.unstageChange(&c, l) else |e| e,
        .stage_file => staging.stageFile(&c),
        .stage_lines => |p| staging.stageLines(&c, p.head, p.work, p.reviewed),
        .unstage_file => staging.unstageFile(&c),
    };
    result catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoChange => {
            if (!quiet) v.say(.info, "{s}", .{switch (op) {
                .stage_change, .stage_lines => "Nothing to stage here: the change is staged already.",
                else => "Nothing staged here.",
            }});
            return false;
        },
        else => {
            say(v, t, e);
            return false;
        },
    };
    v.scm.stale = true;
    v.review.stale = true;
    v.diff_view.staged = null; // #415: read again
    v.git_marks.stale(); // Added or Untracked again (#490 review)
    if (quiet) return true;
    v.say(.info, "{s} {s}.", .{ switch (op) {
        .stage_change => "Staged a change in",
        .stage_lines => "Staged lines in",
        .unstage_change => "Unstaged a change in",
        .stage_file => "Staged",
        .unstage_file => "Unstaged",
    }, c.rel });
    return true;
}

fn say(v: *View, t: Target, e: anyerror) void {
    v.say(.warning, "{s}", .{switch (e) {
        error.Locked => "Git's index is locked by another program (index.lock); try again once it's done.",
        error.NotTracked => "Only regular files can be staged here.",
        error.Changed => "Git's index changed while staging (another program staged this file); look again and retry.",
        error.Conflicted => "The file is in conflict: settle it, then stage the whole file.",
        error.Ambiguous => "Part of a change that's partly staged already: pick all of its removed lines, or stage the whole change.",
        error.Stale => "The file changed on disk since it was shown: look at it again, then pick the lines.",
        else => "Git's index couldn't be written.",
    }});
    std.log.scoped(.swala).warn("staging {s}: {t}", .{ t.path, e });
}

pub fn stageChange(v: *View) !void {
    return run(v, .stage_change);
}
pub fn unstageChange(v: *View) !void {
    return run(v, .unstage_change);
}
/// Stage lines (#417): HEAD's removed lines `head` and the text's added
/// lines `work`, through `staging.stageLines`.
pub fn stageLines(v: *View, head: []const u32, work: []const u32) !void {
    // The text the lines were picked in, to hold the file to (#469).
    const gpa = v.editor.gpa;
    const text = try gpa.alloc(u8, v.editor.buffer.len());
    defer gpa.free(text);
    _ = v.editor.buffer.text.copy(0, text);
    return run(v, .{ .stage_lines = .{ .head = head, .work = work, .reviewed = text } });
}

pub fn stageFile(v: *View) !void {
    return run(v, .stage_file);
}
pub fn unstageFile(v: *View) !void {
    return run(v, .unstage_file);
}
