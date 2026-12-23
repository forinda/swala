// SPDX-License-Identifier: MIT

//! Rebase onto… (#430): `rebase_onto` opens Source Control's branch
//! picker asking which branch; the one chosen, the current branch is
//! rebased onto it with `git rebase -i <branch>`, run in the folder on a
//! thread of its own, with this swala as git's editor (`swala --wait`
//! through the `--remote` socket this swala serves): the todo opens as
//! its list (`rebase_list.zig`), and a reword's or squash's message as a
//! tab; closing each hands it back to git. Once git ends: said (a stop,
//! for a conflict or an `edit`, in git's words: continue or abort it in
//! a terminal), Source Control read again, open files without unsaved
//! edits read again from disk.
//!
//! Only in a trusted folder: git runs the repository's hooks and its
//! config's programs. Refused with unsaved edits (the files git rewrites
//! would differ from what's shown).
//!
//! Spec: https://git-scm.com/docs/git-rebase
// ponytail: git itself runs it (swala's own git doesn't write commits
// yet); a stopped rebase is continued or aborted outside swala until
// Source Control does those (#428).

const std = @import("std");
const View = @import("../view.zig").View;
const format = @import("../format.zig");
const log = std.log.scoped(.swala);

pub const State = struct {
    job: ?*format.Job = null,
    /// What's rebased onto what, for what's said once it ends.
    what_buf: [320]u8 = undefined,
    what_len: usize = 0,

    pub fn deinit(s: *State) void {
        if (s.job) |j| j.deinit();
        s.* = .{};
    }
};

/// The `rebase_onto` command: the branch picker, asking onto which.
pub fn request(v: *View) !void {
    if (!try ready(v)) return;
    v.branches.rebasing = true;
    try @import("branches.zig").request(v);
}

/// Whether a rebase can start here; why not said.
fn ready(v: *View) !bool {
    if (!v.hasProject()) {
        v.say(.info, "Open a folder in a Git repository to rebase.", .{});
        return false;
    }
    if (v.rebasing.job != null) {
        v.say(.info, "A rebase is under way: finish its todo first (close its tab).", .{});
        return false;
    }
    // Its repository's folders too (a .git file may point elsewhere).
    if (!@import("stashes.zig").folderTrusted(v)) {
        v.say(.info, "A rebase runs the repository's hooks: trust the folder first.", .{});
        return false;
    }
    if (v.git_editor.len == 0 or v.remote_socket.len == 0) {
        v.say(.info, "This swala isn't taking files from git (another swala serves its socket): rebase from that one.", .{});
        return false;
    }
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const docs = try v.changedDocs(arena.allocator());
    if (docs.len > 0) {
        v.say(.info, "{s} Save or close them before rebasing.", .{try @import("save.zig").changedSentence(arena.allocator(), docs)});
        return false;
    }
    return true;
}

/// `git rebase -i <onto>` started in the folder, this swala its editor:
/// `onto` a commit's full hex id (a ref resolved by swala first, so git
/// never reads a name: not as an option, not as another ref of the same
/// short name); `name` what it was chosen as, for what's said.
pub fn start(v: *View, onto: []const u8, name: []const u8) !void {
    if (onto.len != 40 or @import("../git/object.zig").parseHex(onto) == null)
        return v.say(.warning, "{s} isn't a commit to rebase onto.", .{name});
    if (!try ready(v)) return;
    const gpa = v.editor.gpa;
    const fs = v.files orelse return;
    var env = if (fs.env) |e| try e.merged(gpa, v.project.root, &.{}) else blk: {
        var m: std.process.Environ.Map = .init(gpa);
        try m.put("PATH", "/usr/local/bin:/usr/bin:/bin");
        break :blk m;
    };
    defer env.deinit();
    // The repository trusted above, not one the environment names.
    @import("stashes.zig").dropRepoEnv(&env);
    try env.put("GIT_SEQUENCE_EDITOR", v.git_editor);
    try env.put("GIT_EDITOR", v.git_editor);
    try env.put("SWALA_SOCKET", v.remote_socket);
    const job = format.Job.start(gpa, fs.io, &.{ "git", "rebase", "-i", onto }, v.project.root, "", .{ .ctx = fs.wake.ctx, .call = fs.wake.call }, .{
        .any_exit = true,
        .env = &env,
        // As long as the person edits the todo.
        .timeout_ms = std.math.maxInt(u32),
    }) catch |e| return v.say(.warning, "git rebase didn't start ({t}).", .{e});
    v.rebasing.job = job;
    const branch = if (v.branches.current) |c| c else "the branch";
    const what = std.fmt.bufPrint(&v.rebasing.what_buf, "{s} onto {s}", .{ branch, name }) catch "the branch";
    v.rebasing.what_len = what.len;
    v.say(.info, "Rebasing {s}: its todo opens as a list.", .{what});
}

/// Each frame: a rebase that ended said, and what it changed read again.
pub fn poll(v: *View) void {
    const s = &v.rebasing;
    const j = s.job orelse return;
    if (!j.done()) return;
    defer {
        j.deinit();
        s.job = null;
    }
    const what = s.what_buf[0..s.what_len];
    if (j.outcome == .text and j.code == 0) {
        v.say(.info, "Rebased {s}.", .{what});
    } else {
        const why = firstLine(j.errors, if (j.outcome == .failed) j.outcome.failed else "git rebase failed");
        v.say(.warning, "Rebase stopped ({s}): {s} Continue or abort it with git.", .{ what, why });
    }
    // HEAD moved: everything read against it, as `sequencing.poll`.
    v.scm.stale = true;
    v.review.stale = true;
    v.diff_view.staged = null;
    v.git_marks.stale();
    if (v.files) |fs| for (fs.list.items) |o| {
        if (o.doc.isUntitled() or o.doc.modified()) continue;
        o.doc.reload() catch |e| log.info("rebase: {s} not read again: {t}", .{ o.doc.path, e });
    };
}

/// `text`'s first line that says something, printable, cut; else `none`.
fn firstLine(text: []const u8, none: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len == 0 or !std.unicode.utf8ValidateSlice(t)) continue;
        return t[0..@min(t.len, 200)];
    }
    return none;
}
