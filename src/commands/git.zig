// SPDX-License-Identifier: MIT
//! Git (#482's area): Source Control, branches, fetch and push, commits, merges and rebases, stashes, worktrees, remotes.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const fetching = @import("../view/fetching.zig");
const Repo = @import("../git/Repo.zig");
const blaming = @import("../view/blaming.zig");

fn fileHistoryJson(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try @import("../view/file_history.zig").json(v, c.arena);
}

fn lineHistoryJson(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try @import("../view/line_history.zig").json(v, c.arena);
}

fn blameJson(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try blaming.json(v, c.arena);
}

pub const commands = [_]Spec{
    .{
        .name = "toggle_inline_blame",
        .title = "Git: Toggle Inline Blame",
        .description = "Show or hide the commit that last changed the caret's line, at the line's end and in the status bar (the inline_blame setting, for this run).",
        .run = simple(blaming.toggle),
    },
    .{
        .name = "toggle_blame_annotations",
        .title = "Git: Toggle Blame Annotations",
        .description = "Show or hide each line's author and date in a column left of the line numbers, lines of one commit grouped and shaded by age (newer warmer); a click on one opens its commit.",
        .run = simple(@import("../view/blame_gutter.zig").toggle),
    },
    .{
        .name = "show_line_history",
        .title = "Git: Show Line History",
        .description = "List the commits that changed the selected lines (the caret's line with none), newest first, as git log -L gives them from HEAD; one chosen opens its changes. Lines typed since HEAD have none.",
        .run = simple(@import("../view/line_history.zig").show),
    },
    .{
        .name = "older_revision",
        .title = "Git: Older Revision",
        .description = "While a file history's revision is shown, the commit before it in the history (an older one).",
        .run = simple(@import("../view/file_history.zig").older),
        .keys = &.{"alt+pagedown"},
    },
    .{
        .name = "newer_revision",
        .title = "Git: Newer Revision",
        .description = "While a file history's revision is shown, the commit after it in the history (a newer one).",
        .run = simple(@import("../view/file_history.zig").newer),
        .keys = &.{"alt+pageup"},
    },
    .{
        .name = "compare_revision_with_working",
        .title = "Git: Compare Revision with Working File",
        .description = "While a file history's revision is shown, that version beside the file's text now.",
        .run = simple(@import("../view/file_history.zig").compareWithWorking),
    },
    .{
        .name = "restore_revision",
        .title = "Git: Restore This Revision",
        .description = "While a file history's revision is shown, put that version's text in the file, asked first (Restore This Version?): one undo step, not saved.",
        .run = simple(@import("../view/file_history.zig").askRestore),
    },
    .{
        .name = "file_history",
        .title = null,
        .description = "The last show_file_history's commits, JSON: {ready, of, folder, commits: [{commit, author, time (seconds since the epoch), summary, added, deleted}]}; {ready: false} while it's read.",
        .run = fileHistoryJson,
        .action = false,
    },
    .{
        .name = "line_history",
        .title = null,
        .description = "The last show_line_history's commits, JSON: {ready, of, commits: [{commit, author, time (seconds since the epoch), summary, ranges: [[from, to]] (the lines in that commit, from 1)}]}; {ready: false} while it's read.",
        .run = lineHistoryJson,
        .action = false,
    },
    .{
        .name = "blame",
        .title = null,
        .description = "The file shown's lines and the commits that last changed them, as git blame gives them from HEAD, JSON: {ready, file, lines: [{line (from 1), commit (null: not committed yet), author, time (seconds since the epoch), summary}]}; {ready: false} while it's read.",
        .run = blameJson,
        .action = false,
    },
    .{
        .name = "toggle_source_control",
        .title = "Toggle Source Control",
        .description = "Show or hide the Source Control view: what changed in the project's Git repository, staged and not; a file chosen opens.",
        .run = simple(View.toggleSourceControl),
        .in_fields = true,
        .keys = &.{"ctrl+shift+g"},
    },
    .{
        .name = "commit",
        .title = "Git: Commit",
        .description = "Commit what's staged on the branch checked out: message (else Source Control's message box), amend (replace the last commit, keeping its author; an empty message keeps its message). The repository's pre-commit and commit-msg hooks run first, only in a trusted folder; refused on a detached HEAD, during a merge, rebase, cherry-pick or revert, with files in conflict, or with nothing staged. An agent's only in a trusted folder.",
        .args = spec.schema(struct { message: []const u8 = "", amend: bool = false }),
        .run = commit,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keyCommit,
    },
    .{
        .name = "switch_branch",
        .title = "Switch Branch…",
        .description = "Show Source Control's branch picker: switch to a branch (refused when local changes would be lost), make one from the current branch, rename, delete or fast-forward one.",
        .run = simple(@import("../view/branches.zig").request),
        .in_fields = true,
    },
    .{
        .name = "fetch",
        .title = "Git: Fetch",
        .description = "Fetch every remote of the project's Git repository in the background, over HTTPS or SSH: their branches updated under refs/remotes, progress in the status bar (pressed, it cancels), what moved said when done.",
        .run = simple(fetching.request),
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "pull",
        .title = "Git: Pull",
        .description = "Pull the branch checked out: its upstream's remote fetched in the background, then the branch fast-forwarded to its upstream (refused, naming the files, when local changes or unsaved edits would be lost); a branch that has diverged is said and left to git to merge or rebase.",
        .run = simple(fetching.requestPull),
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "push",
        .title = "Git: Push",
        .description = "Push the branch checked out to its upstream in the background (over HTTPS or SSH), refused when the remote's branch has commits it doesn't (pull first); a branch with no upstream is published: pushed under its name to origin and made to track it.",
        .run = simple(fetching.requestPush),
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "sync",
        .title = "Git: Sync",
        .description = "Pull, then push the branch checked out, saying both in one notice; nothing is pushed when the pull stops (diverged, or a change in the way). Source Control's Sync button says what it will do: Pull 1, then push 2.",
        .run = simple(fetching.requestSync),
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "publish_branch",
        .title = "Git: Publish Branch",
        .description = "Publish the branch checked out, which has no upstream: pushed under its name to origin (or the only remote) and made to track it. A branch that tracks one already is said and left alone.",
        .run = simple(fetching.requestPublish),
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "push_tags",
        .title = "Git: Push Tags",
        .description = "Push every tag the remote lacks in the background (as git push --tags): an annotated tag with what it points at; one the remote has at another commit is left there and said.",
        .run = simple(fetching.requestPushTags),
        .who = .trusted_folder,
        .in_fields = true,
    },
    .{
        .name = "force_push",
        .title = "Git: Push (Force with Lease)",
        .description = "Push the branch checked out over the remote's branch, but only if that is still where it was last fetched (as git push --force-with-lease): work pushed by others since is never overwritten.",
        .run = simple(fetching.requestForcePush),
        .who = .person,
        .in_fields = true,
    },
    .{
        .name = "rebase_onto",
        .title = "Git: Rebase onto…",
        .description = "Open Source Control's branch picker to rebase the current branch onto the branch chosen, with `git rebase -i` and swala as its editor (its todo opens as a list; closing its tab hands it back). Only in a trusted folder.",
        .run = simple(@import("../view/rebasing.zig").request),
        .in_fields = true,
    },
    .{
        .name = "rebase_list_toggle",
        .title = "Git: Toggle Rebase Todo List",
        .description = "A rebase's todo (git-rebase-todo) shown as its text as written, or as its list again: commits as rows, each command a dropdown.",
        .run = simple(@import("../view/rebase_list.zig").toggle),
        .in_fields = true,
        .redraw = true,
    },
    .{
        .name = "continue_operation",
        .title = "Git: Continue",
        .description = "Continue the merge, rebase, cherry-pick, revert or git am under way (git's own --continue, taking the message git prepared), once no file is in conflict; Source Control's bar says what's under way. Only in a trusted folder, with git on PATH.",
        .run = sequence,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keySequence,
    },
    .{
        .name = "skip_operation",
        .title = "Git: Skip",
        .description = "Skip the commit a rebase, cherry-pick, revert or git am stopped at (git's --skip). Only in a trusted folder, with git on PATH.",
        .run = sequence,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keySequence,
    },
    .{
        .name = "abort_operation",
        .title = "Git: Abort",
        .description = "Abort the merge, rebase, cherry-pick, revert or git am under way, back to where it started (git's --abort); a bisect ends with git bisect reset. Only in a trusted folder, with git on PATH.",
        .run = sequence,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keySequence,
    },
    .{
        .name = "stash",
        .title = "Git: Stash…",
        .description = "Stash the work tree's changes (git stash push): with no arguments Source Control's Stash dialog asks; message, include_untracked, keep_index (keep staged changes) and staged (stash only what's staged) as git's options. Only in a trusted folder.",
        .args = spec.schema(struct { message: []const u8 = "", include_untracked: bool = false, keep_index: bool = false, staged: bool = false }),
        .run = stashes,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keyStash,
    },
    .{
        .name = "stash_apply",
        .title = "Git: Apply Latest Stash",
        .description = "Apply stash index (0, the newest, by default) to the work tree, keeping it; a conflict is said and the stash kept. Only in a trusted folder.",
        .args = spec.schema(struct { index: u32 = 0 }),
        .run = stashes,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keyStash,
    },
    .{
        .name = "stash_pop",
        .title = "Git: Pop Latest Stash",
        .description = "Apply stash index (0, the newest, by default) and drop it; with a conflict it's kept. Only in a trusted folder.",
        .args = spec.schema(struct { index: u32 = 0 }),
        .run = stashes,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keyStash,
    },
    .{
        .name = "stash_drop",
        .title = "Git: Drop Latest Stash…",
        .description = "Ask the person whether to drop stash index (0, the newest, by default): its changes are lost.",
        .args = spec.schema(struct { index: u32 = 0 }),
        .run = stashes,
        .who = .trusted_repo,
        .in_fields = true,
        .key = keyStash,
    },
    .{
        .name = "show_stash",
        .title = "Git: Show Latest Stash",
        .description = "Show stash index's changes (0, the newest, by default) in Review Changes, read-only.",
        .args = spec.schema(struct { index: u32 = 0 }),
        .run = stashes,
        .in_fields = true,
        .key = keyStash,
    },
    .{
        .name = "switch_worktree",
        .title = "Switch Worktree…",
        .description = "List the repository's worktrees in the palette (each by its folder and branch, the current one marked, one whose folder is gone said); one chosen opens its folder as Open Folder does.",
        .run = simple(@import("../view/worktrees.zig").request),
        .in_fields = true,
        .opens_palette = true,
    },
    .{
        .name = "manage_remotes",
        .title = "Git: Manage Remotes…",
        .description = "Show the Remotes popup under Source Control's branch row: each remote with its fetch and push URLs; add one, rename or remove one (asked first).",
        .run = remotes,
        .in_fields = true,
    },
    .{
        .name = "list_remotes",
        .title = null,
        .description = "The project's Git remotes, by name, with their fetch URL and push URL (pushurl, else url), as git remote -v lists them.",
        .run = remotes,
        .action = false,
    },
    .{
        .name = "add_remote",
        .title = null,
        .description = "Add a Git remote `name` at `url` with the default fetch refspec, as git remote add does; a URL that reads as an option or would run a program (ext::, another remote helper) is refused. An agent's only in a trusted folder.",
        .args = spec.schema(struct { name: []const u8, url: []const u8 }),
        .run = remotes,
        .who = .trusted_folder,
        .action = false,
    },
    .{
        .name = "rename_remote",
        .title = null,
        .description = "Rename the Git remote `name` to `new_name` as git remote rename does: its remote-tracking branches moved, the branches tracking it and its fetch refspec following. An agent's only in a trusted folder.",
        .args = spec.schema(struct { name: []const u8, new_name: []const u8 }),
        .run = remotes,
        .who = .trusted_folder,
        .action = false,
    },
    .{
        .name = "remove_remote",
        .title = null,
        .description = "Remove the Git remote `name` as git remote remove does, with its remote-tracking branches; branches tracking it stop tracking. Not asked first: Remove in the Remotes popup asks. An agent's only in a trusted folder.",
        .args = spec.schema(struct { name: []const u8 }),
        .run = remotes,
        .who = .trusted_folder,
        .action = false,
    },
};

/// Committing (#328): its arguments checked there.
fn commit(v: *View, c: Call) Error!?[]const u8 {
    @import("../view/committing.zig").run(v, c.author, c.value()) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadArguments => error.BadArguments,
        error.NotAllowed => error.NotAllowed,
    };
    return null;
}

/// Merges, rebases … under way (#428).
fn sequence(v: *View, c: Call) Error!?[]const u8 {
    @import("../view/sequencing.zig").run(v, c.author, c.name, c.value()) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadArguments => error.BadArguments,
        error.NotAllowed => error.NotAllowed,
    };
    return null;
}

/// Stashes (#431): their arguments checked there.
fn stashes(v: *View, c: Call) Error!?[]const u8 {
    @import("../view/stashes.zig").run(v, c.author, c.name, c.value()) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadArguments => error.BadArguments,
        error.NotAllowed => error.NotAllowed,
    };
    return null;
}

/// The remotes' commands (#454).
fn remotes(v: *View, c: Call) Error!?[]const u8 {
    const git_remotes = @import("../git/remotes.zig");
    const view_remotes = @import("../view/remotes.zig");
    const Kind = enum { manage_remotes, list_remotes, add_remote, rename_remote, remove_remote };
    const kind = std.meta.stringToEnum(Kind, c.name) orelse unreachable;
    const o = c.args;
    const keys: []const []const u8 = switch (kind) {
        .manage_remotes, .list_remotes => &.{},
        .add_remote => &.{ "name", "url" },
        .rename_remote => &.{ "name", "new_name" },
        .remove_remote => &.{"name"},
    };
    if (o.count() != keys.len) return error.BadArguments;
    var vals: [2][]const u8 = undefined;
    for (keys, 0..) |k, i| {
        const x = o.get(k) orelse return error.BadArguments;
        vals[i] = if (x == .string) x.string else return error.BadArguments;
    }
    if (kind == .manage_remotes) {
        try view_remotes.request(v);
        return null;
    }
    const bg = v.project.background orelse return error.NotStarted;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = buf[0 .. std.Io.Dir.cwd().realPathFile(bg.io, v.project.root, &buf) catch return error.NotStarted];
    var repo = (Repo.discover(v.editor.gpa, bg.io, abs, .{}) catch return error.NotStarted) orelse return error.NotStarted;
    defer repo.deinit();
    if (kind != .list_remotes and v.fetcher.busy()) return error.Busy;
    const gpa = v.editor.gpa;
    const done = switch (kind) {
        .manage_remotes => unreachable,
        .list_remotes => {
            const Out = struct { name: []const u8, url: []const u8, push_url: []const u8 };
            const list = git_remotes.list(c.arena, &repo) catch return error.OutOfMemory;
            const out = try c.arena.alloc(Out, list.len);
            // A password a URL holds isn't handed out (agents, --remote).
            for (list, out) |r, *x| x.* = .{ .name = r.name, .url = try git_remotes.redacted(c.arena, r.url), .push_url = try git_remotes.redacted(c.arena, git_remotes.pushUrl(r)) };
            return std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(out, .{})}) catch return error.OutOfMemory;
        },
        .add_remote => git_remotes.add(gpa, &repo, vals[0], vals[1]),
        .rename_remote => git_remotes.rename(gpa, &repo, vals[0], vals[1]),
        .remove_remote => git_remotes.remove(gpa, &repo, vals[0]),
    };
    // Source Control read again even on a failure: a removal changes the
    // config before a ref it can't delete.
    v.scm.stale = true;
    done catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadUrl, error.BadName, error.NotFound, error.Exists => return error.BadArguments,
        else => {
            std.log.scoped(.swala).warn("{s}: {s}", .{ c.name, view_remotes.refusal(e) });
            return error.NotStarted;
        },
    };
    return null;
}

/// Committing from a key: Source Control's message box.
fn keyCommit(v: *View, _: []const u8) Error!void {
    try @import("../view/committing.zig").request(v, v.scm.box.message.items, v.scm.box.amend, true);
}

fn keyStash(v: *View, name: []const u8) Error!void {
    try @import("../view/stashes.zig").fromKey(v, name);
}

fn keySequence(v: *View, name: []const u8) Error!void {
    const seq = @import("../view/sequencing.zig");
    try seq.act(v, if (std.mem.eql(u8, name, "continue_operation")) .proceed else if (std.mem.eql(u8, name, "skip_operation")) .skip else .abort);
}
