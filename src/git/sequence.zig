// SPDX-License-Identifier: MIT

//! Which operation git has under way in a repository, from the files it
//! leaves in the git folder while one stops for the person
//! (https://git-scm.com/docs/gitrepository-layout): `MERGE_HEAD` (a
//! merge), `rebase-merge/` or `rebase-apply/` (a rebase; `rebase-apply/`
//! with `applying` is `git am`), `CHERRY_PICK_HEAD`, `REVERT_HEAD`,
//! `BISECT_LOG`. Each is per worktree: the worktree's own git folder.

const std = @import("std");

pub const Op = enum {
    merge,
    rebase,
    cherry_pick,
    revert,
    bisect,
    /// `git am`, applying mailed patches (`rebase-apply/applying`).
    am,
};

/// The operation under way in `git_dir`, if any; a rebase first (a
/// cherry-pick or a merge may stop inside one), bisect last (anything
/// may run while bisecting).
pub fn inProgress(io: std.Io, git_dir: []const u8) ?Op {
    if (there(io, git_dir, "rebase-merge")) return .rebase;
    if (there(io, git_dir, "rebase-apply")) return if (there(io, git_dir, "rebase-apply/applying")) .am else .rebase;
    if (there(io, git_dir, "MERGE_HEAD")) return .merge;
    if (there(io, git_dir, "CHERRY_PICK_HEAD")) return .cherry_pick;
    if (there(io, git_dir, "REVERT_HEAD")) return .revert;
    if (there(io, git_dir, "BISECT_LOG")) return .bisect;
    return null;
}

fn there(io: std.Io, git_dir: []const u8, name: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ git_dir, name }) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
