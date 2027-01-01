# Source control

swala reads and writes git repositories itself. Every command is in [Commands](commands.md) and every key in
[Keys](keys.md).

## The Source Control view

Press Ctrl+Shift+G, or its button in the activity bar, to open it in the explorer's place. The button counts the
changed files.

Changes are listed under "Staged" and "Unstaged". Each file shows its lines added and removed (+12 −3) and a
colored letter: M modified, A added, D deleted, U untracked, C conflict. Choose a file to see its changes. A double
click or Alt+Enter opens its text instead.

### Stage and roll back

A file's row has ↶ Roll back and + Stage, or − Unstage. The group headers have Stage all, Unstage all and Roll back
all. Roll back asks first, and deletes an untracked file.

| Key | Does |
|---|---|
| Ctrl+Alt+A | Stage the change at the caret |
| Ctrl+Shift+Alt+A | Unstage the change at the caret |
| Ctrl+K Alt+A | Stage the whole file |
| Ctrl+K Shift+Alt+A | Unstage the whole file |

swala stages the file as saved, so save it first.

### Commit

Type a message in the box under the branch row and press Commit, or Ctrl+Enter. Check Amend to replace the last
commit instead.

Your git `user.name` and `user.email` sign it. The repository's `pre-commit` and `commit-msg` hooks run first, as
with `git commit`, and their output goes to Output's Git channel. Hooks run only in a trusted folder.

## Branches

The branch button names the branch, with ↑2 ↓1 for commits to push and to pull. Press it, or run Switch Branch…
(`switch_branch`), to find a branch or type a new name to create one.

Switching updates your files as `git switch` does. It's refused, naming the files, when it would lose your changes,
unsaved edits included.

A branch's row has Merge (fast-forward only for now), Rename and Delete. Delete on a remote branch deletes it on the
remote. For rebasing, see [As git's editor](using.md#as-gits-editor).

## Push, pull and fetch

| Button or command | Does |
|---|---|
| Pull (`pull`) | Fetches the upstream and fast-forwards the branch |
| Sync (`sync`) | Pulls, then pushes: "Pull 1, then push 2" |
| Publish Branch (`publish_branch`) | Pushes a branch with no upstream to origin and tracks it |
| Fetch (`fetch`) | Fetches every remote. Cancel Fetch stops it |
| Git: Push (`push`) | Pushes the branch to its upstream |
| `force_push` | Pushes over the remote's branch, only if it's where you last fetched it |
| Push Tags (`push_tags`) | Pushes the tags the remote lacks |

`git.autofetch` fetches every 3 minutes in a trusted folder.

Good to know:
- SSH remotes use your own `ssh`, agent and keys. HTTPS remotes use git's credential helpers.
- A folder's own `core.sshCommand` and `credential.helper` count only once it's trusted.

## Remotes, stashes and worktrees

- **Remotes**: Remotes… in the … menu at the branch row's end, or `manage_remotes`. Add, rename or remove a remote.
- **Stashes**: listed under "Stashes" with Apply, Pop and Drop. Choose one to see its changes (`show_stash`). The …
  menu beside Push has Stash… and Stash Staged. Trusted folders only.
- **Worktrees**: listed under "Worktrees" when there's more than one. Choose one, or run Switch Worktree…
  (`switch_worktree`), to open its folder.

## Operations under way

While a merge, rebase, cherry-pick, revert, `git am` or bisect is under way, a bar at the top of Source Control says
so, and the status bar shows "feat/x · REBASING 2/3".

| Button | Does |
|---|---|
| Continue (`continue_operation`) | Goes on. Resolve and stage conflicts first |
| Skip (`skip_operation`) | Skips the current commit |
| Abort (`abort_operation`) | Stops it |

These run git itself, so they need a trusted folder and git on `PATH`.

## Changes in the explorer

A changed file's name takes its status color, with its letter at the row's end. A folder holding changes is colored
too. `explorer.git_status` turns this off.

## Merge conflicts

A file in conflict shows each side tinted: the current side (ours) green, the incoming side (theirs) blue. Each
block has Accept current, Accept incoming, Accept both and Compare.

| Key | Does |
|---|---|
| Ctrl+K N, Ctrl+K Shift+N | Next, previous conflict |
| Ctrl+K C | Accept the current side |
| Ctrl+K I | Accept the incoming side |
| Ctrl+K B | Accept both |

The tab counts what's left: "a.zig (2 conflicts)". Source Control lists conflicted files first, under "Merge
Changes". Once a file has none left, Mark resolved stages it.

## Blame

The caret's line shows who last changed it, muted at the line's end: "Ada, 3 days ago · Fix the parser". The status
bar names it too, and pressing it gives Open Commit and Copy ID. The `inline_blame` setting turns it off.

| Command | Does |
|---|---|
| Git: Toggle Blame Annotations (`toggle_blame_annotations`) | A column naming each line's author and age |
| Git: Show Line History (`show_line_history`) | The commits that changed the selected lines |
| Git: Show File History (`show_file_history`) | The commits that changed a file or folder |

In a file's history, Alt+PageDown and Alt+PageUp step to older and newer versions. Git: Restore This Revision puts
that version's text in the file.

With `git_code_lens` on, each function and type shows its latest change above it.

Good to know:
- Renames aren't followed. Binary files and files over 16 MiB aren't blamed.
