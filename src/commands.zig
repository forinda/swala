// SPDX-License-Identifier: MIT

//! The command registry (#265): every command swala runs by name, with
//! a description and a JSON Schema (https://json-schema.org) of its
//! arguments, for agents and scripts to discover (`list_json`) and run
//! (`run`) as any author. The editor's commands (`Editor.Command`) are
//! read from the union itself, so a new one is listed as soon as it has
//! a description; the view's own (`save`, `set_option`) are added here.

const std = @import("std");
const lsp_info = @import("view/lsp_info.zig");
const formatting = @import("view/formatting.zig");
const stage = @import("view/stage.zig");
const Editor = @import("Editor.zig");
const Buffer = @import("Buffer.zig");
const View = @import("view.zig").View;
const config = @import("config.zig");
const Repo = @import("git/Repo.zig");

/// What each editor command does, one line, by name (a missing one is a
/// compile error). No quotes or backslashes: they go into JSON as is.
const editor_descriptions = .{
    .move = "Move every caret by `motion`; `extend` selects as it moves.",
    .insert = "Type `text` at every selection, replacing what is selected.",
    .delete = "Delete what is selected, else the character before each caret (after it when `forward`).",
    .add_cursor = "Add a cursor below the last caret, or above the first when `up`.",
    .add_cursor_at = "Add a cursor at byte offset `at` (clamped to the text).",
    .add_next_match = "With one empty selection, select the word at the caret; else add the next occurrence of the last selection's text as a selection (case-sensitive, wrapping).",
    .skip_match = "Move the selection added last on to the next occurrence of its text.",
    .collapse = "Keep only the first selection.",
    .select = "One selection from byte offset `tail` to `head` (clamped).",
    .select_all = "Select the whole text.",
    .undo = "Undo this author's last change.",
    .redo = "Redo this author's last undone change.",
    .find = "Look for `query` (text, or a regular expression when `regex`), and select the next match from the first selection.",
    .find_next = "Select the next match of the find query, wrapping at the end.",
    .find_previous = "Select the previous match of the find query, wrapping at the start.",
    .select_all_matches = "Select every match of the find query: one selection each.",
    .replace = "Replace the selected match with `with` ($1 or ${name}: a group; $$: a dollar sign), then select the next.",
    .replace_all = "Replace every match of the find query with `with`, as one undo step.",
    .decorate = "Replace the decorations from `source` with `items`: byte ranges underlined by tone (error, warning, info: wavy; hint: straight), or highlighted (highlight), with a `message` on hover and a `hint` after the line. They follow edits.",
    .clear_decorations = "Drop the decorations from `source`.",
    .next_problem = "Select the next error, warning or info decoration after the caret, wrapping.",
    .previous_problem = "Select the error, warning or info decoration before the caret, wrapping.",
    .next_conflict = "Put the caret at the next merge conflict's start (its <<<<<<< line) after the caret, wrapping.",
    .previous_conflict = "Put the caret at the merge conflict before the caret, wrapping.",
    .accept_current = "Resolve each merge conflict holding a caret to its current side (ours, HEAD's), markers removed, as one undo step; refused with no conflict at a caret.",
    .accept_incoming = "Resolve each merge conflict holding a caret to its incoming side (theirs), markers removed, as one undo step.",
    .accept_both = "Resolve each merge conflict holding a caret to both sides, current then incoming, markers removed, as one undo step.",
    .select_matches = "Within each selection, select every non-empty match of the regular expression `pattern` (empty: the find query). Returns how many selections there were and are.",
    .split_selections = "Split each selection on the matches of `pattern` (empty: the find query): the pieces between them, empty ones dropped.",
    .split_lines = "One selection per line of each selection, line breaks left out.",
    .keep_matching = "Keep the selections that hold a match of `pattern` (empty: the find query).",
    .drop_matching = "Drop the selections that hold a match of `pattern` (empty: the find query).",
    .replace_in_selections = "Replace each match of `pattern` (empty: the find query) inside the selections with `with` ($1 or ${name}: a group; $$: a dollar sign), as one undo step. With `preview`, change nothing and list the edits it would make.",
    .upper_case = "Each selection in upper case (simple case mapping).",
    .lower_case = "Each selection in lower case (simple case mapping).",
    .title_case = "Each word of each selection with its first letter in upper case, the rest lower.",
    .trim_selections = "Remove spaces, tabs and line breaks at both ends of each selection.",
    .sort_selections = "Sort several selections' texts among themselves, or one selection's lines: by bytes, or `numeric` by the number each starts with (those without one last); `reverse` the other way.",
    .unique_selections = "Remove repeated lines of one selection, or empty and drop selections whose text an earlier one has.",
    .reverse_selections = "Reverse the order of several selections' texts, or of one selection's lines.",
    .align_selections = "Pad with spaces so that the n-th selection of each line starts in one column.",
    .rotate_selections = "Move each selection's text (or one selection's line) to the next, the last to the first; `backward` the other way.",
    .number_selections = "Replace each selection, and type at each caret, `start`, `start` + `step`, ... with zeros in front up to `width` digits.",
};

/// The view's own commands, after the editor's.
const view_commands = [_]struct { name: []const u8, description: []const u8, args: []const u8 }{
    .{ .name = "save", .description = "Save the file (refused when it changed on disk since); an untitled one asks where, in the window's save dialog.", .args = schemaOf(struct {}) },
    .{ .name = "search_project", .description = "Search every file in the folder (ignore rules apply) for `query`, as the project search panel does; read the results with project_results.", .args = schemaOf(struct { query: []const u8, regex: bool = false, case_sensitive: bool = false, whole_word: bool = false, files: []const u8 = "" }) },
    .{ .name = "replace_project", .description = "Replace every match of the finished project search with `with` ($1, ${name} fill from groups), one undo step per file; files changed since the search are left alone. Returns what changed.", .args = schemaOf(struct { with: []const u8 }) },
    .{ .name = "complete", .description = "The completion popup's rows as shown (label, kind, detail), best first; trigger_completion opens it.", .args = schemaOf(struct {}) },
    .{ .name = "accept_completion", .description = "Accept the completion popup's row `index` (from complete): its text in place of the word, with its imports.", .args = schemaOf(struct { index: u32 }) },
    .{ .name = "list_plugins", .description = "The plugins installed (id, enabled) and those suggested this run for files shown (#217); agents can't install them.", .args = schemaOf(struct {}) },
    .{ .name = "project_results", .description = "The project search's results so far: done, files searched, matches (path, line, column, text).", .args = schemaOf(struct {}) },
    .{ .name = "go_to_definition", .description = "Ask the file's language server where what is at the caret is defined, and open it there once it answers.", .args = schemaOf(struct {}) },
    .{ .name = "peek_definition", .description = "Ask the file's language server for the definition at the first caret and show its lines in a panel below the caret's line, without leaving the file: Enter opens it, Escape closes.", .args = schemaOf(struct {}) },
    .{ .name = "find_references", .description = "Ask the file's language server where what is at the caret is used, its declaration included, and list the places in the References panel once it answers.", .args = schemaOf(struct {}) },
    .{ .name = "rename_symbol", .description = "Ask the file's language server what is at the caret to rename, and ask for its new name in a prompt there; the server's edit is applied across files, one undo step per file.", .args = schemaOf(struct {}) },
    .{ .name = "code_actions", .description = "Ask the file's language server for the code actions at the caret (fixes, refactors) and show them in a menu there.", .args = schemaOf(struct {}) },
    .{ .name = "trigger_signature_help", .description = "Ask the file's language server for the signature of the call at the caret, and show it above the caret, its current parameter bold.", .args = schemaOf(struct {}) },
    .{ .name = "go_to_symbol", .description = "Ask the file's language server for the file's symbols and list them in the palette; one chosen is shown.", .args = schemaOf(struct {}) },
    .{ .name = "go_to_workspace_symbol", .description = "List the workspace's symbols in the palette, asking the file's language server as you type; one chosen opens.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_outline", .description = "Show or hide the Outline in the side bar: the shown file's symbols from its language server, nested; one chosen is shown.", .args = schemaOf(struct {}) },
    .{ .name = "pipe_selections", .description = "Run each selection through a program (argv, no shell) and replace it with the program's output; with filter, keep only the selections it exits 0 for. Off unless config.json's pipe allows (user: the window; agents: agents and remote clients too). Without argv, the window asks for the command line.", .args = schemaOf(struct { argv: []const []const u8 = &.{}, filter: bool = false }) },
    .{ .name = "pipe_result", .description = "What the last pipe_selections did: done, replaced, kept, dropped, skipped (edited meanwhile), failed, and why.", .args = schemaOf(struct {}) },
    .{ .name = "format_document", .description = "Ask the file's language server to format the file, and apply its edits in one undo step.", .args = schemaOf(struct {}) },
    .{ .name = "format_selection", .description = "Ask the file's language server to format the first selection (the whole file when nothing is selected), and apply its edits in one undo step.", .args = schemaOf(struct {}) },
    .{ .name = "show_hover", .description = "Ask the file's language server about what is at the caret, and show its answer in a popup at the caret.", .args = schemaOf(struct {}) },
    .{ .name = "open_folder", .description = "Ask the desktop's folder dialog for a folder and make it the project: project search, quick open, the explorer and the language servers follow it. Open tabs stay.", .args = schemaOf(struct {}) },
    .{ .name = "switch_branch", .description = "Show Source Control's branch picker: switch to a branch (refused when local changes would be lost), make one from the current branch, rename, delete or fast-forward one.", .args = schemaOf(struct {}) },
    .{ .name = "fetch", .description = "Fetch every remote of the project's Git repository in the background, over HTTPS or SSH: their branches updated under refs/remotes, progress in the status bar (pressed, it cancels), what moved said when done.", .args = schemaOf(struct {}) },
    .{ .name = "push", .description = "Push the branch checked out to its upstream in the background (over HTTPS or SSH), refused when the remote's branch has commits it doesn't (pull first); a branch with no upstream is published: pushed under its name to origin and made to track it.", .args = schemaOf(struct {}) },
    .{ .name = "push_tags", .description = "Push every tag the remote lacks in the background (as git push --tags): an annotated tag with what it points at; one the remote has at another commit is left there and said.", .args = schemaOf(struct {}) },
    .{ .name = "pull", .description = "Pull the branch checked out: its upstream's remote fetched in the background, then the branch fast-forwarded to its upstream (refused, naming the files, when local changes or unsaved edits would be lost); a branch that has diverged is said and left to git to merge or rebase.", .args = schemaOf(struct {}) },
    .{ .name = "sync", .description = "Pull, then push the branch checked out, saying both in one notice; nothing is pushed when the pull stops (diverged, or a change in the way). Source Control's Sync button says what it will do: Pull 1, then push 2.", .args = schemaOf(struct {}) },
    .{ .name = "publish_branch", .description = "Publish the branch checked out, which has no upstream: pushed under its name to origin (or the only remote) and made to track it. A branch that tracks one already is said and left alone.", .args = schemaOf(struct {}) },
    .{ .name = "force_push", .description = "Push the branch checked out over the remote's branch, but only if that is still where it was last fetched (as git push --force-with-lease): work pushed by others since is never overwritten.", .args = schemaOf(struct {}) },
    .{ .name = "commit", .description = "Commit what's staged on the branch checked out: message (else Source Control's message box), amend (replace the last commit, keeping its author; an empty message keeps its message). The repository's pre-commit and commit-msg hooks run first, only in a trusted folder; refused on a detached HEAD, during a merge, rebase, cherry-pick or revert, with files in conflict, or with nothing staged. An agent's only in a trusted folder.", .args = schemaOf(struct { message: []const u8 = "", amend: bool = false }) },
    .{ .name = "continue_operation", .description = "Continue the merge, rebase, cherry-pick, revert or git am under way (git's own --continue, taking the message git prepared), once no file is in conflict; Source Control's bar says what's under way. Only in a trusted folder, with git on PATH.", .args = schemaOf(struct {}) },
    .{ .name = "skip_operation", .description = "Skip the commit a rebase, cherry-pick, revert or git am stopped at (git's --skip). Only in a trusted folder, with git on PATH.", .args = schemaOf(struct {}) },
    .{ .name = "abort_operation", .description = "Abort the merge, rebase, cherry-pick, revert or git am under way, back to where it started (git's --abort); a bisect ends with git bisect reset. Only in a trusted folder, with git on PATH.", .args = schemaOf(struct {}) },
    .{ .name = "stash", .description = "Stash the work tree's changes (git stash push): with no arguments Source Control's Stash dialog asks; message, include_untracked, keep_index (keep staged changes) and staged (stash only what's staged) as git's options. Only in a trusted folder.", .args = schemaOf(struct { message: []const u8 = "", include_untracked: bool = false, keep_index: bool = false, staged: bool = false }) },
    .{ .name = "stash_apply", .description = "Apply stash index (0, the newest, by default) to the work tree, keeping it; a conflict is said and the stash kept. Only in a trusted folder.", .args = schemaOf(struct { index: u32 = 0 }) },
    .{ .name = "stash_pop", .description = "Apply stash index (0, the newest, by default) and drop it; with a conflict it's kept. Only in a trusted folder.", .args = schemaOf(struct { index: u32 = 0 }) },
    .{ .name = "stash_drop", .description = "Ask the person whether to drop stash index (0, the newest, by default): its changes are lost.", .args = schemaOf(struct { index: u32 = 0 }) },
    .{ .name = "show_stash", .description = "Show stash index's changes (0, the newest, by default) in Review Changes, read-only.", .args = schemaOf(struct { index: u32 = 0 }) },
    .{ .name = "switch_worktree", .description = "List the repository's worktrees in the palette (each by its folder and branch, the current one marked, one whose folder is gone said); one chosen opens its folder as Open Folder does.", .args = schemaOf(struct {}) },
    .{ .name = "manage_remotes", .description = "Show the Remotes popup under Source Control's branch row: each remote with its fetch and push URLs; add one, rename or remove one (asked first).", .args = schemaOf(struct {}) },
    .{ .name = "list_remotes", .description = "The project's Git remotes, by name, with their fetch URL and push URL (pushurl, else url), as git remote -v lists them.", .args = schemaOf(struct {}) },
    .{ .name = "add_remote", .description = "Add a Git remote `name` at `url` with the default fetch refspec, as git remote add does; a URL that reads as an option or would run a program (ext::, another remote helper) is refused. An agent's only in a trusted folder.", .args = schemaOf(struct { name: []const u8, url: []const u8 }) },
    .{ .name = "rename_remote", .description = "Rename the Git remote `name` to `new_name` as git remote rename does: its remote-tracking branches moved, the branches tracking it and its fetch refspec following. An agent's only in a trusted folder.", .args = schemaOf(struct { name: []const u8, new_name: []const u8 }) },
    .{ .name = "remove_remote", .description = "Remove the Git remote `name` as git remote remove does, with its remote-tracking branches; branches tracking it stop tracking. Not asked first: Remove in the Remotes popup asks. An agent's only in a trusted folder.", .args = schemaOf(struct { name: []const u8 }) },
    .{ .name = "toggle_source_control", .description = "Show or hide the Source Control view: what changed in the project's Git repository, staged and not; a file chosen opens.", .args = schemaOf(struct {}) },
    .{ .name = "trust_folder", .description = "Trust the folder open: its own settings that run programs (.swala/config.json's language_servers, plugins) apply, now and next time. Only from swala's own window (the palette, a key): refused for agents.", .args = schemaOf(struct {}) },
    .{ .name = "restrict_folder", .description = "Take back the folder open's trust: its own settings that run programs are left out.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_explorer", .description = "Show or hide the explorer: the project's folders and files as a tree (ignore rules apply); a file chosen opens in a tab.", .args = schemaOf(struct {}) },
    .{ .name = "new_file_in_explorer", .description = "New File in the explorer: a name field under the selected folder; slashes make folders; Enter makes it and opens it.", .args = schemaOf(struct {}) },
    .{ .name = "new_folder_in_explorer", .description = "New Folder in the explorer: a name field under the selected folder; slashes make the folders above it.", .args = schemaOf(struct {}) },
    .{ .name = "refresh_explorer", .description = "Read the explorer's tree again from the disk.", .args = schemaOf(struct {}) },
    .{ .name = "collapse_explorer", .description = "Close every folder of the explorer.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_problems", .description = "Show or hide the problems panel: the errors, warnings and infos of the open files.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_output", .description = "Show or hide Output: what swala, its language servers and its plugins said.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_terminal", .description = "Show the terminal dock and give its terminal the keys (one opened if none is), or hide it and give the text the keys back.", .args = schemaOf(struct {}) },
    .{ .name = "new_terminal", .description = "Open another terminal in the dock: the shell in the folder open, in the environment language servers get.", .args = schemaOf(struct {}) },
    .{ .name = "show_plugins", .description = "Show the Plugins view in the side bar: installed plugins and what the index offers, searched; one picked opens its details in a tab.", .args = schemaOf(struct {}) },
    .{ .name = "new_terminal_with_profile", .description = "Pick a terminal profile (terminal.profiles, else the shells in /etc/shells) in the palette and open a terminal running it.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_panel", .description = "Show or hide the bottom panel (the problems).", .args = schemaOf(struct {}) },
    .{ .name = "reload_plugins", .description = "Scan the plugins folders again: plugins installed, updated or removed from the command line, or edited by hand, used at once; the plugins index fetched again.", .args = schemaOf(struct {}) },
    .{ .name = "select_theme", .description = "Pick a color theme from a list, each previewed as it's highlighted; Enter keeps it (written to the user's config.json), Escape puts the one before back.", .args = schemaOf(struct {}) },
    .{ .name = "go_to_line", .description = "Open the palette on a field for a line number, and a column after a colon (12:5); Enter moves the caret there.", .args = schemaOf(struct {}) },
    .{ .name = "select_font", .description = "Pick the editor's font from the installed families in the palette; Enter writes it to the user's config.json, its fallback kept.", .args = schemaOf(struct {}) },
    .{ .name = "select_ui_font", .description = "Pick the interface's font (menus, panels, dialogs) from the installed families in the palette; Enter writes it to the user's config.json.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_maximized_panel", .description = "Give the bottom panes the text's room, or give it back (opens the problems when no pane is open).", .args = schemaOf(struct {}) },
    .{ .name = "focus_explorer", .description = "Show the explorer and give it the keys.", .args = schemaOf(struct {}) },
    .{ .name = "focus_problems", .description = "Show the problems panel and give it the keys.", .args = schemaOf(struct {}) },
    .{ .name = "next_change", .description = "Go to the next change against HEAD (the gutter's bars), wrapping round.", .args = schemaOf(struct {}) },
    .{ .name = "previous_change", .description = "Go to the change against HEAD before the caret, wrapping round.", .args = schemaOf(struct {}) },
    .{ .name = "compare_conflict", .description = "Show the merge conflict at the caret (or the next one) in the diff view: its current side on the left, its incoming side on the right, Split; Enter goes back to it.", .args = schemaOf(struct {}) },
    .{ .name = "show_change", .description = "Show HEAD's lines of the change at the caret in place, under its first line, with Roll back, Stage and Open diff; Escape closes them.", .args = schemaOf(struct {}) },
    .{ .name = "open_diff", .description = "Show the file's changes since HEAD in the text's place, inline or side by side; Escape closes them.", .args = schemaOf(struct {}) },
    .{ .name = "revert_file", .description = "Put the whole file shown back to HEAD's text, unsaved; undo brings it back.", .args = schemaOf(struct {}) },
    .{ .name = "revert_change", .description = "Put the change at the caret (in the diff view or Review Changes, the selected row's) back to HEAD's lines, unsaved; undo brings it back.", .args = schemaOf(struct {}) },
    .{ .name = "markdown_preview", .description = "The shown Markdown file's preview in a new editor group right of the text, following its scroll; the keys stay with the text.", .args = schemaOf(struct {}) },
    .{ .name = "trigger_completion", .description = "Open completion at the caret: the file's language server's suggestions, else words from the open files.", .args = schemaOf(struct {}) },
    .{ .name = "rebase_list_toggle", .description = "A rebase's todo (git-rebase-todo) shown as its text as written, or as its list again: commits as rows, each command a dropdown.", .args = schemaOf(struct {}) },
    .{ .name = "rebase_onto", .description = "Open Source Control's branch picker to rebase the current branch onto the branch chosen, with `git rebase -i` and swala as its editor (its todo opens as a list; closing its tab hands it back). Only in a trusted folder.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_toggle_json", .description = "The notebook shown (an .ipynb file) as its cells, or as its JSON text.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_cells", .description = "The shown notebook's cells as JSON: kind, id, source, execution count, run state, outputs (kind, stream name, text, image type), and which is selected and edited.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_select_cell", .description = "Select cell `index` (from 0) of the shown notebook.", .args = schemaOf(struct { index: u32 }) },
    .{ .name = "notebook_next_cell", .description = "Select the notebook's next cell.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_previous_cell", .description = "Select the notebook's previous cell.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_edit_cell", .description = "Give the selected cell's editor the keys (a Markdown cell shows its text).", .args = schemaOf(struct {}) },
    .{ .name = "notebook_stop_editing", .description = "Give the list of cells the keys back (a Markdown cell is drawn again).", .args = schemaOf(struct {}) },
    .{ .name = "notebook_insert_cell_above", .description = "Add an empty cell of `kind` (code, markdown or raw; code by default) above the selected one, and edit it.", .args = schemaOf(struct { kind: enum { code, markdown, raw } = .code }) },
    .{ .name = "notebook_insert_cell_below", .description = "Add an empty cell of `kind` (code, markdown or raw; code by default) below the selected one, and edit it.", .args = schemaOf(struct { kind: enum { code, markdown, raw } = .code }) },
    .{ .name = "notebook_delete_cell", .description = "Delete the selected cell; undo on the list of cells brings it back.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_move_cell_up", .description = "Move the selected cell up one.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_move_cell_down", .description = "Move the selected cell down one.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_cell_to_code", .description = "Make the selected cell a code cell.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_cell_to_markdown", .description = "Make the selected cell a Markdown cell (a code cell's outputs go).", .args = schemaOf(struct {}) },
    .{ .name = "notebook_cell_to_raw", .description = "Make the selected cell a raw cell (a code cell's outputs go).", .args = schemaOf(struct {}) },
    .{ .name = "notebook_set_source", .description = "Make cell `index`'s source `text`, as the asker's edit (its undo theirs).", .args = schemaOf(struct { index: u32, text: []const u8 }) },
    .{ .name = "notebook_run_cell", .description = "Run the selected code cell with the notebook's kernel, when there is one.", .args = schemaOf(struct {}) },
    .{ .name = "notebook_run_cell_and_select_below", .description = "Run the selected code cell, then select the next (past the last, a new code cell).", .args = schemaOf(struct {}) },
    .{ .name = "markdown_preview_toggle", .description = "The shown Markdown file's preview in the text's place, or the text again.", .args = schemaOf(struct {}) },
    .{ .name = "split_editor", .description = "The shown file in a new editor group right of the active one, which gets the keys; each group has its own tabs, and closing its last tab closes it. At most 4 groups.", .args = schemaOf(struct {}) },
    .{ .name = "focus_group_1", .description = "The keys to the first editor group.", .args = schemaOf(struct {}) },
    .{ .name = "focus_group_2", .description = "The keys to the second editor group, if there is one.", .args = schemaOf(struct {}) },
    .{ .name = "focus_group_3", .description = "The keys to the third editor group, if there is one.", .args = schemaOf(struct {}) },
    .{ .name = "focus_group_4", .description = "The keys to the fourth editor group, if there is one.", .args = schemaOf(struct {}) },
    .{ .name = "stage_change", .description = "Stage the change at the caret (in Review Changes, the selected row's): the saved file's lines put in git's index.", .args = schemaOf(struct {}) },
    .{ .name = "unstage_change", .description = "Unstage the change at the caret (in Review Changes, the selected row's): the index's lines put back to HEAD's.", .args = schemaOf(struct {}) },
    .{ .name = "stage_file", .description = "Stage the whole file (in Review Changes, the selected row's) as it is saved.", .args = schemaOf(struct {}) },
    .{ .name = "unstage_file", .description = "Unstage the whole file (in Review Changes, the selected row's): the index's entry back to HEAD's.", .args = schemaOf(struct {}) },
    .{ .name = "review_changes", .description = "Every changed file's changes since HEAD in one list in the text's place: Enter on a line opens its file there, revert_change reverts a change; Escape closes it.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_tab_moves_focus", .description = "Make Tab move the focus between regions instead of typing a tab, or type it again.", .args = schemaOf(struct {}) },
    .{ .name = "toggle_conceal", .description = "Show the shown file's concealed values (a .env file's), or hide them again.", .args = schemaOf(struct {}) },
    .{ .name = "show_accessibility_help", .description = "Say the keys for moving between regions, the command palette and Tab's mode.", .args = schemaOf(struct {}) },
    .{ .name = "zoom_in", .description = "Make the text bigger, a step of 10%, for this run (to 300%).", .args = schemaOf(struct {}) },
    .{ .name = "zoom_out", .description = "Make the text smaller, a step of 10%, for this run (to 50%).", .args = schemaOf(struct {}) },
    .{ .name = "zoom_reset", .description = "Put the text back to its size in config.json (font_size).", .args = schemaOf(struct {}) },
    .{ .name = "window_zoom_in", .description = "Make the whole window bigger, a step of 10%, for this run (to 300%).", .args = schemaOf(struct {}) },
    .{ .name = "window_zoom_out", .description = "Make the whole window smaller, a step of 10%, for this run (to 50%).", .args = schemaOf(struct {}) },
    .{ .name = "window_zoom_reset", .description = "Put the whole window back to its zoom in config.json (window_zoom).", .args = schemaOf(struct {}) },
    .{ .name = "show_welcome", .description = "Show the Welcome tab: ways to start and the folders and files opened lately.", .args = schemaOf(struct {}) },
    .{ .name = "show_about", .description = "Show the About swala tab: swala, its build and the system, as swala --info prints them, with a Copy button.", .args = schemaOf(struct {}) },
    .{ .name = "open_settings", .description = "Open the settings window: the settings most people change, written to your config.json.", .args = schemaOf(struct {}) },
    .{ .name = "next_tab", .description = "Show the next open file's tab, wrapping round.", .args = schemaOf(struct {}) },
    .{ .name = "previous_tab", .description = "Show the previous open file's tab, wrapping round.", .args = schemaOf(struct {}) },
    .{ .name = "switch_tab", .description = "Show the file used before the one shown; pressed again while Ctrl is held, one further back.", .args = schemaOf(struct {}) },
    .{ .name = "switch_tab_back", .description = "Show the open file used longest ago; pressed again while Ctrl is held, the next newer.", .args = schemaOf(struct {}) },
    .{ .name = "reopen_closed_tab", .description = "Open again the file whose tab was closed last.", .args = schemaOf(struct {}) },
    .{ .name = "quick_open", .description = "Open the palette of the project's files (ignore rules apply), matched as typed: the one chosen opens in a tab.", .args = schemaOf(struct {}) },
    .{ .name = "new_file", .description = "Open an untitled file in a new tab; saving it asks where.", .args = schemaOf(struct {}) },
    .{ .name = "open_file", .description = "Ask the desktop's open dialog for files; each one chosen opens in a tab. Needs xdg-desktop-portal.", .args = schemaOf(struct {}) },
    .{ .name = "close_other_tabs", .description = "Close every tab of the editor group but the one shown; one with unsaved changes asks first, and the rest wait.", .args = schemaOf(struct {}) },
    .{ .name = "close_tabs_to_right", .description = "Close the tabs right of the one shown; one with unsaved changes asks first, and the rest wait.", .args = schemaOf(struct {}) },
    .{ .name = "close_all_tabs", .description = "Close every tab of the editor group; one with unsaved changes asks first, and the rest wait.", .args = schemaOf(struct {}) },
    .{ .name = "close_tab", .description = "Close the file shown; with unsaved changes the window asks first (Save, Discard or Cancel).", .args = schemaOf(struct {}) },
    .{ .name = "problems", .description = "The errors, warnings and infos of the open files, from every source: path, line and column (from 1, columns in code points), severity, message, source.", .args = schemaOf(struct {}) },
    .{ .name = "set_option", .description = "Set an option while swala runs, as config.json would.", .args = std.fmt.comptimePrint(
        \\{{"type":"object","properties":{{"name":{{"enum":{s}}},"value":{{}}}},"required":["name","value"],"additionalProperties":false}}
    , .{enumList(std.meta.fieldNames(config.Options))}) },
};

/// Every command as a JSON array of `{"name", "description", "args"}`,
/// `args` a JSON Schema of its arguments object.
pub const list_json: []const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var out: []const u8 = "[";
    for (@typeInfo(Editor.Command).@"union".field_names, @typeInfo(Editor.Command).@"union".field_types, 0..) |name, T, i| {
        if (!@hasField(@TypeOf(editor_descriptions), name)) @compileError("no description for the command " ++ name);
        const d = @field(editor_descriptions, name);
        checkPlain(d);
        out = out ++ (if (i > 0) "," else "") ++ entry(name, d, schemaOf(T));
    }
    for (view_commands) |c| {
        checkPlain(c.description);
        out = out ++ "," ++ entry(c.name, c.description, c.args);
    }
    break :blk out ++ "]";
};

fn entry(comptime name: []const u8, comptime description: []const u8, comptime args: []const u8) []const u8 {
    return "{\"name\":\"" ++ name ++ "\",\"description\":\"" ++ description ++ "\",\"args\":" ++ args ++ "}";
}

fn checkPlain(comptime text: []const u8) void {
    for (text) |c| if (c == '"' or c == '\\' or c < 0x20) @compileError("a description with a character JSON would need escaped: " ++ text);
}

/// A JSON Schema for `T` as std.json parses it: structs are objects
/// (fields with a default are optional, others refused), enums strings.
fn schemaOf(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "{\"type\":\"boolean\"}",
        .int => |i| if (i.signedness == .unsigned) "{\"type\":\"integer\",\"minimum\":0}" else "{\"type\":\"integer\"}",
        .@"enum" => "{\"enum\":" ++ enumList(std.meta.fieldNames(T)) ++ "}",
        .pointer => |p| if (T == []const u8) "{\"type\":\"string\"}" else if (p.size == .slice) "{\"type\":\"array\",\"items\":" ++ schemaOf(p.child) ++ "}" else @compileError("no schema for " ++ @typeName(T)),
        .@"struct" => |s| blk: {
            var props: []const u8 = "";
            var required: []const u8 = "";
            for (s.field_names, s.field_types, s.field_attrs) |name, FT, attrs| {
                props = props ++ (if (props.len > 0) "," else "") ++ "\"" ++ name ++ "\":" ++ schemaOf(FT);
                if (attrs.default_value_ptr == null) required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ name ++ "\"";
            }
            break :blk "{\"type\":\"object\",\"properties\":{" ++ props ++ "}," ++
                (if (required.len > 0) "\"required\":[" ++ required ++ "]," else "") ++
                "\"additionalProperties\":false}";
        },
        else => @compileError("no schema for " ++ @typeName(T)),
    };
}

fn enumList(comptime names: []const []const u8) []const u8 {
    var out: []const u8 = "[";
    for (names, 0..) |n, i| out = out ++ (if (i > 0) "," else "") ++ "\"" ++ n ++ "\"";
    return out ++ "]";
}

/// The commands that run with no arguments (none required), with their
/// descriptions: what a command palette offers.
pub const no_args: []const Described = blk: {
    @setEvalBranchQuota(100_000);
    var out: []const Described = &.{};
    for (@typeInfo(Editor.Command).@"union".field_names, @typeInfo(Editor.Command).@"union".field_types) |name, T| {
        const required = for (@typeInfo(T).@"struct".field_attrs) |a| {
            if (a.default_value_ptr == null) break true;
        } else false;
        if (!required) out = out ++ [_]Described{.{ .name = name, .description = @field(editor_descriptions, name) }};
    }
    for (view_commands) |c| if (std.mem.indexOf(u8, c.args, "\"required\"") == null) {
        out = out ++ [_]Described{.{ .name = c.name, .description = c.description }};
    };
    break :blk out;
};

/// What the command palette lists: a command and its title.
pub const Titled = struct { name: []const u8, title: []const u8 };

/// Each command the palette could run, by name: its title there, in
/// title case as GNOME's menus are; null leaves it out (what only an
/// agent reads, as data). A command with no entry doesn't compile.
const titles = .{
    .delete = "Delete Left",
    .add_cursor = "Add Cursor Below",
    .add_next_match = "Add Next Occurrence",
    .skip_match = "Skip to Next Occurrence",
    .collapse = "Keep First Selection",
    .select_all = "Select All",
    .undo = "Undo",
    .redo = "Redo",
    .find_next = "Find Next",
    .find_previous = "Find Previous",
    .select_all_matches = "Select All Matches",
    .clear_decorations = null,
    .next_problem = "Next Problem",
    .previous_problem = "Previous Problem",
    .next_conflict = "Merge Conflict: Next Conflict",
    .previous_conflict = "Merge Conflict: Previous Conflict",
    .accept_current = "Merge Conflict: Accept Current",
    .accept_incoming = "Merge Conflict: Accept Incoming",
    .accept_both = "Merge Conflict: Accept Both",
    .select_matches = "Select Matches",
    .split_selections = "Split Selections",
    .split_lines = "Split Selections into Lines",
    .keep_matching = "Keep Selections Matching",
    .drop_matching = "Drop Selections Matching",
    .replace_in_selections = "Replace in Selections",
    .upper_case = "Upper Case",
    .lower_case = "Lower Case",
    .title_case = "Title Case",
    .trim_selections = "Trim Selections",
    .sort_selections = "Sort Selections",
    .unique_selections = "Unique Selections",
    .reverse_selections = "Reverse Selections",
    .align_selections = "Align Selections",
    .rotate_selections = "Rotate Selections",
    .number_selections = "Number Selections",
    .save = "Save",
    .project_results = null,
    .pipe_result = null,
    .list_plugins = null,
    .complete = null,
    .go_to_definition = "Go to Definition",
    .peek_definition = "Peek Definition",
    .show_hover = "Show Hover",
    .find_references = "Find References",
    .rename_symbol = "Rename Symbol",
    .code_actions = "Code Actions",
    .trigger_signature_help = "Show Signature Help",
    .go_to_symbol = "Go to Symbol in File",
    .go_to_workspace_symbol = "Go to Symbol in Workspace",
    .toggle_outline = "Toggle Outline",
    .format_document = "Format Document",
    .format_selection = "Format Selection",
    .toggle_problems = "Toggle Problems",
    .toggle_output = "Toggle Output",
    .toggle_terminal = "View: Toggle Terminal",
    .new_terminal = "Terminal: Create New Terminal",
    .new_terminal_with_profile = "Terminal: Create New Terminal (With Profile)…",
    .show_plugins = "View: Show Plugins",
    .toggle_panel = "Toggle Panel",
    .toggle_maximized_panel = "Toggle Maximized Panel",
    .select_theme = "Preferences: Color Theme",
    .go_to_line = "Go to Line…",
    .pipe_selections = "Selection: Pipe Through Command…",
    .select_font = "Preferences: Editor Font",
    .select_ui_font = "Preferences: Interface Font",
    .reload_plugins = "Developer: Reload Plugins",
    .focus_explorer = "Focus Explorer",
    .focus_problems = "Focus Problems",
    .next_change = "Go to Next Change",
    .previous_change = "Go to Previous Change",
    .show_change = "Show Change Against HEAD",
    .compare_conflict = "Merge Conflict: Compare Current and Incoming",
    .open_diff = "Open Changes",
    .revert_change = "Revert Change",
    .revert_file = "Roll Back File",
    .review_changes = "Review Changes",
    .stage_change = "Stage Change",
    .unstage_change = "Unstage Change",
    .stage_file = "Stage File",
    .unstage_file = "Unstage File",
    .split_editor = "Split Editor",
    .markdown_preview = "Open Markdown Preview to the Side",
    .markdown_preview_toggle = "Toggle Markdown Preview",
    .notebook_toggle_json = "Notebook: Show as JSON or Cells",
    .notebook_cells = null,
    .notebook_next_cell = "Notebook: Select Next Cell",
    .notebook_previous_cell = "Notebook: Select Previous Cell",
    .notebook_edit_cell = "Notebook: Edit Cell",
    .notebook_stop_editing = "Notebook: Stop Editing Cell",
    .notebook_insert_cell_above = "Notebook: Insert Code Cell Above",
    .notebook_insert_cell_below = "Notebook: Insert Code Cell Below",
    .notebook_delete_cell = "Notebook: Delete Cell",
    .notebook_move_cell_up = "Notebook: Move Cell Up",
    .notebook_move_cell_down = "Notebook: Move Cell Down",
    .notebook_cell_to_code = "Notebook: Change Cell to Code",
    .notebook_cell_to_markdown = "Notebook: Change Cell to Markdown",
    .notebook_cell_to_raw = "Notebook: Change Cell to Raw",
    .notebook_run_cell = "Notebook: Run Cell",
    .notebook_run_cell_and_select_below = "Notebook: Run Cell and Select Below",
    .trigger_completion = "Trigger Suggest",
    .focus_group_1 = "Focus First Editor Group",
    .focus_group_2 = "Focus Second Editor Group",
    .focus_group_3 = "Focus Third Editor Group",
    .focus_group_4 = "Focus Fourth Editor Group",
    .toggle_tab_moves_focus = "Toggle Tab Key Moves Focus",
    .toggle_conceal = "Toggle Concealed Values",
    .show_accessibility_help = "Show Accessibility Help",
    .zoom_in = "Zoom In",
    .zoom_out = "Zoom Out",
    .zoom_reset = "Reset Zoom",
    .window_zoom_in = "Zoom Window In",
    .window_zoom_out = "Zoom Window Out",
    .window_zoom_reset = "Reset Window Zoom",
    .toggle_explorer = "Toggle Explorer",
    .new_file_in_explorer = "Explorer: New File",
    .new_folder_in_explorer = "Explorer: New Folder",
    .refresh_explorer = "Explorer: Refresh",
    .collapse_explorer = "Explorer: Collapse All",
    .toggle_source_control = "Toggle Source Control",
    .switch_branch = "Switch Branch…",
    .manage_remotes = "Git: Manage Remotes…",
    .rebase_list_toggle = "Git: Toggle Rebase Todo List",
    .rebase_onto = "Git: Rebase onto…",
    .list_remotes = null,
    .fetch = "Git: Fetch",
    .push = "Git: Push",
    .force_push = "Git: Push (Force with Lease)",
    .push_tags = "Git: Push Tags",
    .pull = "Git: Pull",
    .sync = "Git: Sync",
    .publish_branch = "Git: Publish Branch",
    .commit = "Git: Commit",
    .continue_operation = "Git: Continue",
    .skip_operation = "Git: Skip",
    .abort_operation = "Git: Abort",
    .stash = "Git: Stash…",
    .stash_apply = "Git: Apply Latest Stash",
    .stash_pop = "Git: Pop Latest Stash",
    .stash_drop = "Git: Drop Latest Stash…",
    .show_stash = "Git: Show Latest Stash",
    .switch_worktree = "Switch Worktree…",
    .trust_folder = "Trust Folder",
    .restrict_folder = "Restrict Folder",
    .open_folder = "Open Folder…",
    .open_settings = "Open Settings",
    .show_welcome = "Welcome",
    .show_about = "About swala",
    .next_tab = "Next Tab",
    .previous_tab = "Previous Tab",
    .close_tab = "Close Tab",
    .close_other_tabs = "Close Other Tabs",
    .close_tabs_to_right = "Close Tabs to the Right",
    .close_all_tabs = "Close All Tabs",
    .switch_tab = "Switch to Last Used Tab",
    .switch_tab_back = "Switch to Least Recently Used Tab",
    .reopen_closed_tab = "Reopen Closed Tab",
    .new_file = "New File",
    .open_file = "Open File…",
    .quick_open = "Go to File",
    .problems = null,
};

/// The commands the palette lists, in `no_args` order, each with its
/// title from `titles`; those titled null are left out.
pub const palette: []const Titled = blk: {
    var out: []const Titled = &.{};
    for (no_args) |c| {
        if (!@hasField(@TypeOf(titles), c.name)) @compileError("no palette title for the command " ++ c.name ++ " (null leaves it out)");
        const t: ?[]const u8 = @field(titles, c.name);
        if (t) |title| out = out ++ [_]Titled{.{ .name = c.name, .title = title }};
    }
    break :blk out;
};

/// A command's name and what it does.
pub const Described = struct { name: []const u8, description: []const u8 };

pub const Error = Editor.Error || error{
    /// No command has that name.
    UnknownCommand,
    /// Only the person at the keyboard may run it (`trust_folder`: an
    /// agent trusting a folder would let it run programs unasked).
    NotAllowed,
    /// The arguments don't fit the command's schema.
    BadArguments,
    /// The file couldn't be saved (`save`): logged with the reason.
    NotSaved,
    /// A search couldn't start (no threads), or a replace couldn't run:
    /// logged with the reason.
    NotStarted,
    /// The project search is still running.
    Busy,
    /// An untitled document (`save`): not saved; the window asks
    /// where, in the save dialog.
    Untitled,
};

/// Runs the command `name` with `args` (an object, or null for none) as
/// `author`. Arguments are untrusted: what doesn't fit is `BadArguments`.
/// `arena` holds what parsing the arguments needs, and the result: JSON,
/// or null for commands that give none.
/// The commands that reach a remote through the user's ssh agent and
/// credential helpers (#451, #452, #453): an agent's or a remote
/// client's only in a trusted folder.
pub fn reachesRemote(name: []const u8) bool {
    for ([_][]const u8{ "fetch", "push", "push_tags", "pull", "sync", "publish_branch" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

pub fn run(v: *View, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Error!?[]const u8 {
    const given: std.json.Value = args orelse .{ .object = .empty };
    if (given != .object) return error.BadArguments;
    if (std.mem.eql(u8, name, "save")) {
        if (given.object.count() != 0) return error.BadArguments;
        if (!v.saveNow()) return if (v.document != null and v.document.?.isUntitled()) error.Untitled else error.NotSaved;
        return null;
    }
    if (std.mem.eql(u8, name, "search_project")) {
        const o = given.object;
        const q = o.get("query") orelse return error.BadArguments;
        if (q != .string or q.string.len == 0) return error.BadArguments;
        // Every argument checked before anything changes.
        var it = o.iterator();
        while (it.next()) |kv| {
            const known = for ([_][]const u8{ "query", "regex", "case_sensitive", "whole_word", "files" }) |k| {
                if (std.mem.eql(u8, k, kv.key_ptr.*)) break true;
            } else false;
            if (!known) return error.BadArguments;
        }
        var flags: [3]bool = .{ false, false, false };
        inline for (.{ "regex", "case_sensitive", "whole_word" }, &flags) |flag, *on| {
            if (o.get(flag)) |b| on.* = if (b == .bool) b.bool else return error.BadArguments;
        }
        var files: []const u8 = "";
        if (o.get("files")) |g| files = if (g == .string) g.string else return error.BadArguments;
        var p = &v.project;
        p.regex, p.case_sensitive, p.whole_word = flags;
        const gpa = v.editor.gpa;
        p.query.clearRetainingCapacity();
        try p.query.appendSlice(gpa, q.string);
        p.files.clearRetainingCapacity();
        try p.files.appendSlice(gpa, files);
        p.open = true;
        p.restart(v) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.scoped(.swala).warn("search_project: {t}", .{e});
                return error.NotStarted;
            },
        };
        if (p.invalid) return error.BadArguments;
        return "{\"started\":true}";
    }
    if (std.mem.eql(u8, name, "replace_project")) {
        const o = given.object;
        const with = o.get("with") orelse return error.BadArguments;
        if (with != .string or o.count() != 1) return error.BadArguments;
        const p = &v.project;
        if (p.search == null) return error.BadArguments; // nothing searched
        try p.poll(v.editor.gpa);
        if (!p.progress.done) return error.Busy;
        p.with.clearRetainingCapacity();
        try p.with.appendSlice(v.editor.gpa, with.string);
        const ran = p.replaceAll(v, arena, author) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.scoped(.swala).warn("replace_project: {t}", .{e});
                return error.NotStarted;
            },
        };
        const out = ran orelse return error.NotStarted; // no files to edit
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out, .{})}) catch return error.OutOfMemory;
    }
    if (std.mem.eql(u8, name, "complete")) {
        if (given.object.count() != 0) return error.BadArguments;
        return @import("view/completion.zig").json(v, arena) catch return error.OutOfMemory;
    }
    if (std.mem.eql(u8, name, "accept_completion")) {
        const i = given.object.get("index") orelse return error.BadArguments;
        if (given.object.count() != 1 or i != .integer or i.integer < 0 or i.integer >= v.completion.shown.items.len) return error.BadArguments;
        try @import("view/completion.zig").accept(v, @intCast(i.integer));
        return null;
    }
    if (std.mem.eql(u8, name, "list_plugins")) {
        if (given.object.count() != 0) return error.BadArguments;
        const s = &v.suggestion;
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{
            .installed = s.installed,
            .suggested = s.shown.items,
            .showing = if (s.revealed) if (s.current) |e| e.id else null else null,
        }, .{})}) catch return error.OutOfMemory;
    }
    if (std.mem.eql(u8, name, "project_results")) {
        if (given.object.count() != 0) return error.BadArguments;
        return v.project.json(v.editor.gpa, arena) catch return error.OutOfMemory; // writing to memory
    }
    // Trust is the person's to give (#152): not an agent's or a remote
    // client's, which could then run the folder's programs unasked.
    if (std.mem.eql(u8, name, "trust_folder") and author != Buffer.local) return error.NotAllowed;
    // A terminal runs a shell with the keys (#93): the person's to open,
    // not an agent's or a remote client's.
    // A fetch reaches the host the folder's config names, through the
    // user's ssh agent and credential helpers (#451): an agent's or a
    // remote client's only in a trusted folder.
    if (reachesRemote(name) and author != Buffer.local and !v.trust.trusts(v.project.root)) return error.NotAllowed;
    // Rewriting the remote's history is the person's call alone (#452).
    if (std.mem.eql(u8, name, "force_push") and author != Buffer.local) return error.NotAllowed;
    if (try remoteCommand(v, arena, author, name, given)) |out| return out;
    if ((std.mem.eql(u8, name, "toggle_terminal") or std.mem.eql(u8, name, "new_terminal") or std.mem.eql(u8, name, "new_terminal_with_profile")) and author != Buffer.local) return error.NotAllowed;
    // Committing (#328): its arguments checked there.
    if (std.mem.eql(u8, name, "commit")) {
        @import("view/committing.zig").run(v, author, given) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadArguments => error.BadArguments,
            error.NotAllowed => error.NotAllowed,
        };
        return null;
    }
    // Merges, rebases … under way (#428).
    if (@import("view/sequencing.zig").handles(name)) {
        @import("view/sequencing.zig").run(v, author, name, given) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadArguments => error.BadArguments,
            error.NotAllowed => error.NotAllowed,
        };
        return null;
    }
    // Notebooks (#320): their arguments checked there.
    if (@import("view/notebook_view.zig").handles(name)) {
        return @import("view/notebook_view.zig").run(v, arena, author, name, given) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadArguments, error.NotANotebook => error.BadArguments,
        };
    }
    // Stashes (#431): their arguments checked there.
    if (@import("view/stashes.zig").handles(name)) {
        @import("view/stashes.zig").run(v, author, name, given) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadArguments => error.BadArguments,
            error.NotAllowed => error.NotAllowed,
        };
        return null;
    }
    // Rolling a file back: its edit in the asker's undo history (#469).
    if (std.mem.eql(u8, name, "revert_file")) {
        if (given.object.count() != 0) return error.BadArguments;
        try @import("view/input.zig").revertFileAs(v, author);
        return null;
    }
    // Peek: at the asker's own caret.
    if (std.mem.eql(u8, name, "peek_definition")) {
        if (given.object.count() != 0) return error.BadArguments;
        try @import("view/peek.zig").peekDefinitionAs(v, author);
        return null;
    }
    // Piping selections through a program (#53): `pipe` in config.json
    // says who may.
    if (std.mem.eql(u8, name, "pipe_selections")) {
        const piping = @import("view/piping.zig");
        const o = given.object;
        var it = o.iterator();
        while (it.next()) |kv| if (!std.mem.eql(u8, kv.key_ptr.*, "argv") and !std.mem.eql(u8, kv.key_ptr.*, "filter")) return error.BadArguments;
        const filter = if (o.get("filter")) |f| (if (f == .bool) f.bool else return error.BadArguments) else false;
        const list = (o.get("argv") orelse {
            if (author != Buffer.local) return error.BadArguments;
            try piping.ask(v);
            return null;
        });
        if (list != .array or list.array.items.len == 0 or list.array.items.len > piping.max_args) return error.BadArguments;
        const argv = try arena.alloc([]const u8, list.array.items.len);
        for (list.array.items, argv) |x, *y| y.* = if (x == .string) x.string else return error.BadArguments;
        piping.start(v, author, argv, filter) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotAllowed => error.NotAllowed,
            error.BadArguments => error.BadArguments,
            error.NotStarted => error.NotStarted,
            error.TooLarge => error.TooLarge,
            error.Busy => error.Busy,
        };
        return null;
    }
    if (std.mem.eql(u8, name, "pipe_result")) {
        if (given.object.count() != 0) return error.BadArguments;
        return try @import("view/piping.zig").resultJson(v, arena);
    }
    // Formatting: its edit in the asker's undo history.
    if (std.mem.eql(u8, name, "format_document") or std.mem.eql(u8, name, "format_selection")) {
        if (given.object.count() != 0) return error.BadArguments;
        try formatting.formatAs(v, author, std.mem.eql(u8, name, "format_selection"));
        return null;
    }
    inline for (.{ .{ "go_to_definition", View.goToDefinition }, .{ "toggle_terminal", View.toggleTerminal }, .{ "new_terminal", View.newTerminal }, .{ "new_terminal_with_profile", View.newTerminalWithProfile }, .{ "show_hover", View.showHover }, .{ "find_references", View.findReferences }, .{ "rename_symbol", View.renameSymbol }, .{ "code_actions", View.codeActions }, .{ "trigger_signature_help", lsp_info.triggerSignature }, .{ "go_to_symbol", lsp_info.goToSymbol }, .{ "go_to_workspace_symbol", lsp_info.goToWorkspaceSymbol }, .{ "toggle_outline", lsp_info.toggleOutline }, .{ "format_document", formatting.formatDocument }, .{ "format_selection", formatting.formatSelection }, .{ "toggle_problems", View.toggleProblems }, .{ "toggle_output", View.toggleOutput }, .{ "toggle_panel", View.toggleProblems }, .{ "toggle_maximized_panel", View.toggleMaximizedPanel }, .{ "select_theme", View.selectTheme }, .{ "select_font", View.selectFont }, .{ "go_to_line", View.goToLine }, .{ "select_ui_font", View.selectUiFont }, .{ "reload_plugins", View.reloadPlugins }, .{ "focus_explorer", View.focusExplorer }, .{ "focus_problems", View.focusProblems }, .{ "next_change", nextChange }, .{ "previous_change", previousChange }, .{ "show_change", showChange }, .{ "compare_conflict", @import("view/conflict_blocks.zig").compareAtCaret }, .{ "open_diff", openDiff }, .{ "revert_change", revertChange }, .{ "revert_file", revertFile }, .{ "review_changes", reviewChanges }, .{ "stage_change", stage.stageChange }, .{ "unstage_change", stage.unstageChange }, .{ "stage_file", stage.stageFile }, .{ "unstage_file", stage.unstageFile }, .{ "split_editor", splitEditor }, .{ "markdown_preview", View.markdownPreview }, .{ "markdown_preview_toggle", View.toggleMarkdownPreview }, .{ "rebase_list_toggle", @import("view/rebase_list.zig").toggle }, .{ "rebase_onto", @import("view/rebasing.zig").request }, .{ "trigger_completion", @import("view/completion.zig").trigger }, .{ "focus_group_1", focusGroup(0) }, .{ "focus_group_2", focusGroup(1) }, .{ "focus_group_3", focusGroup(2) }, .{ "focus_group_4", focusGroup(3) }, .{ "toggle_tab_moves_focus", toggleTabMovesFocus }, .{ "toggle_conceal", toggleConceal }, .{ "show_accessibility_help", showAccessibilityHelp }, .{ "zoom_in", zoomIn }, .{ "zoom_out", zoomOut }, .{ "zoom_reset", zoomReset }, .{ "window_zoom_in", windowZoomIn }, .{ "window_zoom_out", windowZoomOut }, .{ "window_zoom_reset", windowZoomReset }, .{ "toggle_explorer", View.toggleExplorer }, .{ "new_file_in_explorer", View.newFileInExplorer }, .{ "new_folder_in_explorer", View.newFolderInExplorer }, .{ "refresh_explorer", View.refreshExplorer }, .{ "collapse_explorer", View.collapseExplorer }, .{ "toggle_source_control", View.toggleSourceControl }, .{ "switch_branch", @import("view/branches.zig").request }, .{ "switch_worktree", @import("view/worktrees.zig").request }, .{ "fetch", @import("view/fetching.zig").request }, .{ "push", @import("view/fetching.zig").requestPush }, .{ "force_push", @import("view/fetching.zig").requestForcePush }, .{ "push_tags", @import("view/fetching.zig").requestPushTags }, .{ "pull", @import("view/fetching.zig").requestPull }, .{ "sync", @import("view/fetching.zig").requestSync }, .{ "publish_branch", @import("view/fetching.zig").requestPublish }, .{ "show_plugins", View.showPlugins }, .{ "trust_folder", View.trustFolder }, .{ "restrict_folder", View.restrictFolder }, .{ "open_settings", View.openSettings }, .{ "next_tab", View.nextTab }, .{ "previous_tab", View.previousTab }, .{ "close_tab", View.closeShownTab }, .{ "close_other_tabs", View.closeOtherTabs }, .{ "close_tabs_to_right", View.closeTabsToRight }, .{ "close_all_tabs", View.closeAllTabs }, .{ "switch_tab", View.switchTabForward }, .{ "switch_tab_back", View.switchTabBack }, .{ "reopen_closed_tab", View.reopenClosedTab }, .{ "quick_open", View.quickOpen }, .{ "new_file", View.newFile }, .{ "open_file", View.openFile_ }, .{ "open_folder", View.openFolder }, .{ "show_welcome", View.showWelcome }, .{ "show_about", View.showAbout } }) |c| if (std.mem.eql(u8, name, c[0])) {
        if (given.object.count() != 0) return error.BadArguments;
        try c[1](v);
        // An agent's toggle (or focus_*) leaves the keys where they are.
        if (author != Buffer.local) {
            v.problems.focus_list = false;
            v.problems.give_back = false;
            v.explorer.focus_list = false;
            if (v.explorer.naming) |*n| n.focus = false;
        }
        return null;
    };
    if (std.mem.eql(u8, name, "problems")) {
        if (given.object.count() != 0) return error.BadArguments;
        const problems = @import("problems_panel.zig");
        return try problems.json(arena, try problems.collect(arena, try problems.docsOf(arena, v.files, v.document)));
    }
    if (std.mem.eql(u8, name, "set_option")) {
        const o = given.object;
        const n = o.get("name") orelse return error.BadArguments;
        const to = o.get("value") orelse return error.BadArguments;
        if (o.count() != 2 or n != .string) return error.BadArguments;
        v.setOption(n.string, to) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadArguments,
        };
        return null;
    }
    const known = for (std.meta.fieldNames(Editor.Command)) |f| {
        if (std.mem.eql(u8, f, name)) break true;
    } else false;
    if (!known) return error.UnknownCommand;
    // The palette's, with no text showing (a page, the empty group, a
    // binary file): nothing to do (review of #413). An agent's still runs.
    if (author == Buffer.local and @import("view/input.zig").textHidden(v) and !std.mem.eql(u8, name, "find") and !std.mem.eql(u8, name, "next_problem") and !std.mem.eql(u8, name, "previous_problem")) return null;
    var named: std.json.ObjectMap = .empty;
    try named.put(arena, name, given);
    const cmd = Editor.commandFrom(arena, .{ .object = named }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCommand => error.BadArguments,
    };
    const sum = if (author == Buffer.local) try v.runLocalSummary(arena, cmd) else try v.editor.runSummary(arena, author, cmd);
    if (!Editor.summarizes(cmd)) return null;
    return try summaryJson(arena, sum, cmd);
}

/// The remotes' commands (#454); null when `name` isn't one. A change
/// from an agent or a remote client only in a trusted folder: a remote's
/// URL is where fetch and push go, through the user's keys.
fn remoteCommand(v: *View, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, given: std.json.Value) Error!??[]const u8 {
    const remotes = @import("git/remotes.zig");
    const view_remotes = @import("view/remotes.zig");
    const Kind = enum { manage_remotes, list_remotes, add_remote, rename_remote, remove_remote };
    const kind = std.meta.stringToEnum(Kind, name) orelse return null;
    const o = given.object;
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
        return @as(?[]const u8, null);
    }
    if (kind != .list_remotes and author != Buffer.local and !v.trust.trusts(v.project.root)) return error.NotAllowed;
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
            const list = remotes.list(arena, &repo) catch return error.OutOfMemory;
            const out = try arena.alloc(Out, list.len);
            // A password a URL holds isn't handed out (agents, --remote).
            for (list, out) |r, *x| x.* = .{ .name = r.name, .url = try remotes.redacted(arena, r.url), .push_url = try remotes.redacted(arena, remotes.pushUrl(r)) };
            return @as(?[]const u8, std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out, .{})}) catch return error.OutOfMemory);
        },
        .add_remote => remotes.add(gpa, &repo, vals[0], vals[1]),
        .rename_remote => remotes.rename(gpa, &repo, vals[0], vals[1]),
        .remove_remote => remotes.remove(gpa, &repo, vals[0]),
    };
    // Source Control read again even on a failure: a removal changes the
    // config before a ref it can't delete.
    v.scm.stale = true;
    done catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadUrl, error.BadName, error.NotFound, error.Exists => return error.BadArguments,
        else => {
            std.log.scoped(.swala).warn("{s}: {s}", .{ name, view_remotes.refusal(e) });
            return error.NotStarted;
        },
    };
    return @as(?[]const u8, null);
}

/// A selection command's summary as JSON: `{"selections_before": 2,
/// "selections": 30, "changed": 0, "text": "2 selections, now 30"}`, and
/// a preview's edits (`preview`: from, to, old, new).
fn summaryJson(arena: std.mem.Allocator, sum: Editor.Summary, cmd: Editor.Command) error{OutOfMemory}![]const u8 {
    var buf: [128]u8 = undefined;
    const is_preview = cmd == .replace_in_selections and cmd.replace_in_selections.preview;
    const Out = struct {
        selections_before: usize,
        selections: usize,
        changed: usize,
        text: []const u8,
        preview: ?[]const Editor.PreviewEdit,
    };
    // The file's text may not be UTF-8; JSON must be.
    const sanitize = @import("lsp/Client.zig").sanitize;
    const edits = try arena.alloc(Editor.PreviewEdit, sum.preview.len);
    for (edits, sum.preview) |*e, p| e.* = .{ .from = p.from, .to = p.to, .old = try sanitize(arena, p.old), .new = try sanitize(arena, p.new) };
    const out: Out = .{ .selections_before = sum.selections_before, .selections = sum.selections, .changed = sum.changed, .text = Editor.describe(sum, cmd, &buf), .preview = if (is_preview) edits else null };
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out, .{ .emit_null_optional_fields = false })});
}

const testing = std.testing;

test "the palette lists the commands that need no arguments" {
    for ([_][]const u8{ "undo", "redo", "select_all", "find_next", "save", "add_cursor" }) |n| {
        for (no_args) |c| {
            if (std.mem.eql(u8, c.name, n)) break;
        } else return error.TestMissing;
    }
    for (no_args) |c| for ([_][]const u8{ "move", "insert", "set_option", "find", "replace_all" }) |n|
        try testing.expect(!std.mem.eql(u8, c.name, n));
}

test "the list names every command, with its arguments as a JSON Schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), list_json, .{});
    try testing.expectEqual(@typeInfo(Editor.Command).@"union".field_names.len + view_commands.len, list.array.items.len);
    var found: usize = 0;
    for (list.array.items) |e| {
        try testing.expect(e.object.get("description").?.string.len > 0);
        const name = e.object.get("name").?.string;
        const args = e.object.get("args").?.object;
        try testing.expectEqualStrings("object", args.get("type").?.string);
        if (std.mem.eql(u8, name, "insert")) {
            found += 1;
            try testing.expectEqualStrings("string", args.get("properties").?.object.get("text").?.object.get("type").?.string);
            try testing.expectEqualStrings("text", args.get("required").?.array.items[0].string);
        } else if (std.mem.eql(u8, name, "move")) {
            found += 1;
            const motion = args.get("properties").?.object.get("motion").?.object.get("enum").?.array.items;
            try testing.expectEqualStrings("left", motion[0].string);
            // `extend` has a default: optional.
            try testing.expectEqual(1, args.get("required").?.array.items.len);
        } else if (std.mem.eql(u8, name, "set_option")) {
            found += 1;
            try testing.expectEqualStrings("tab_width", args.get("properties").?.object.get("name").?.object.get("enum").?.array.items[0].string);
        } else if (std.mem.eql(u8, name, "decorate")) {
            found += 1;
            const items = args.get("properties").?.object.get("items").?.object;
            try testing.expectEqualStrings("array", items.get("type").?.string);
            const item = items.get("items").?.object;
            try testing.expectEqualStrings("object", item.get("type").?.string);
            try testing.expect(item.get("properties").?.object.get("tone").?.object.get("enum").?.array.items.len == 5);
            try testing.expectEqual(2, item.get("required").?.array.items.len); // from, to
        } else if (std.mem.eql(u8, name, "clear_decorations")) {
            found += 1;
        }
    }
    try testing.expectEqual(5, found);
}

fn testView(gpa: std.mem.Allocator, editor: *Editor) !View {
    return View.init(gpa, &.{}, editor);
}

fn parse(arena: std.mem.Allocator, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
}

test "run: an editor command as any author; unknown names and bad arguments are refused" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = try Editor.init(gpa, "abc");
    defer editor.deinit();
    var view = try testView(gpa, &editor);
    defer view.deinit();
    const agent: Buffer.Author = 7;
    _ = try run(&view, a, agent, "move", try parse(a, "{\"motion\": \"doc_end\"}"));
    _ = try run(&view, a, agent, "insert", try parse(a, "{\"text\": \"!\"}"));
    // The user's caret didn't move with the agent's.
    _ = try run(&view, a, Buffer.local, "insert", try parse(a, "{\"text\": \"<\"}"));
    // No arguments: as `{}`; undo is the agent's own.
    _ = try run(&view, a, agent, "undo", null);
    const text = try editor.buffer.text.dupe(gpa, 0, editor.buffer.text.len());
    defer gpa.free(text);
    try testing.expectEqualStrings("<abc", text);
    try testing.expectError(error.UnknownCommand, run(&view, a, agent, "launch", null));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", null));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", try parse(a, "{\"text\": 5}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "move", try parse(a, "{\"motion\": \"sideways\"}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "insert", try parse(a, "{\"text\": \"x\", \"extra\": 1}")));
    try testing.expectError(error.BadArguments, run(&view, a, agent, "undo", try parse(a, "[]")));
}

test "run: set_option and save" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "x" });
    var doc = try @import("Document.zig").open(gpa, testing.io, tmp.dir, "f.txt");
    defer doc.deinit();
    var view = try testView(gpa, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    defer @import("lines.zig").setTabWidth(4);
    _ = try run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"line_numbers\", \"value\": false}"));
    try testing.expect(!view.options.line_numbers);
    try testing.expectError(error.BadArguments, run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"tab_width\", \"value\": 99}")));
    try testing.expectError(error.BadArguments, run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"colour\", \"value\": 1}")));
    // Set to what config.json already says: the window goes there, from
    // wherever the keys took it (#206 review).
    view.window_zoom = 130;
    _ = try run(&view, a, Buffer.local, "set_option", try parse(a, "{\"name\": \"window_zoom\", \"value\": 100}"));
    try testing.expectEqual(100, view.window_zoom);
    _ = try run(&view, a, Buffer.local, "insert", try parse(a, "{\"text\": \"y\"}"));
    _ = try run(&view, a, Buffer.local, "save", null);
    const saved = try tmp.dir.readFileAlloc(testing.io, "f.txt", gpa, .limited(64));
    defer gpa.free(saved);
    try testing.expectEqualStrings("yx", saved);
}

test "run: a selection command answers with what it did; a preview with its edits" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var editor = try Editor.init(gpa, "a=1\nb=2\n");
    defer editor.deinit();
    var view = try testView(gpa, &editor);
    defer view.deinit();
    const agent: Buffer.Author = 7;
    _ = try run(&view, a, agent, "select_all", null);
    try testing.expectEqualStrings(
        \\{"selections_before":1,"selections":2,"changed":0,"text":"1 selection, now 2"}
    , (try run(&view, a, agent, "split_lines", null)).?);
    try testing.expectEqualStrings(
        \\{"selections_before":2,"selections":2,"changed":2,"text":"Would replace 2","preview":[{"from":0,"to":3,"old":"a=1","new":"1=a"},{"from":4,"to":7,"old":"b=2","new":"2=b"}]}
    , (try run(&view, a, agent, "replace_in_selections", try parse(a, "{\"pattern\": \"(\\\\w)=(\\\\d)\", \"with\": \"$2=$1\", \"preview\": true}"))).?);
    try testing.expectEqual(null, try run(&view, a, agent, "select_all", null));
    try testing.expectError(error.NothingLeft, run(&view, a, agent, "keep_matching", try parse(a, "{\"pattern\": \"z\"}")));
    // A preview of text that isn't UTF-8 is still JSON: U+FFFD (review).
    const edits = [_]Editor.PreviewEdit{.{ .from = 0, .to = 2, .old = "\xffx", .new = "y" }};
    const answer = try summaryJson(a, .{ .selections_before = 1, .selections = 1, .changed = 1, .preview = &edits }, .{ .replace_in_selections = .{ .preview = true } });
    try testing.expect(std.unicode.utf8ValidateSlice(answer));
    try testing.expect(std.mem.indexOf(u8, answer, "\"old\":\"\u{FFFD}x\"") != null);
    // In the list, with their schemas; the palette has them (all defaulted).
    for ([_][]const u8{ "select_matches", "number_selections", "replace_in_selections", "split_lines" }) |n| {
        for (no_args) |c| {
            if (std.mem.eql(u8, c.name, n)) break;
        } else return error.TestMissing;
    }
}

test "#57 review: save on an untitled document says it isn't saved: the window asks where" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try @import("Document.zig").untitled(gpa, testing.io, tmp.dir);
    defer doc.deinit();
    var view = try testView(gpa, &doc.editor);
    defer view.deinit();
    view.document = &doc;
    try testing.expectError(error.Untitled, run(&view, arena.allocator(), Buffer.local, "save", null));
    try testing.expect(view.save_wanted);
}

fn zoomIn(v: *View) error{}!void {
    v.zoomIn();
}

fn zoomOut(v: *View) error{}!void {
    v.zoomOut();
}

fn zoomReset(v: *View) error{}!void {
    v.zoomReset();
}

fn windowZoomIn(v: *View) error{}!void {
    v.windowZoomIn();
}

fn windowZoomOut(v: *View) error{}!void {
    v.windowZoomOut();
}

fn windowZoomReset(v: *View) error{}!void {
    v.windowZoomReset();
}

fn toggleConceal(v: *View) error{}!void {
    @import("view/input.zig").toggleConceal(v);
}

fn toggleTabMovesFocus(v: *View) error{}!void {
    @import("view/input.zig").toggleTabMovesFocus(v);
}

fn showAccessibilityHelp(v: *View) error{}!void {
    @import("view/input.zig").showAccessibilityHelp(v);
}

fn nextChange(v: *View) !void {
    try @import("view/input.zig").goToChange(v, false);
}

fn previousChange(v: *View) !void {
    try @import("view/input.zig").goToChange(v, true);
}

fn showChange(v: *View) error{}!void {
    @import("view/input.zig").showChange(v);
}

fn openDiff(v: *View) error{}!void {
    @import("view/input.zig").openDiff(v);
}

fn revertChange(v: *View) !void {
    try @import("view/input.zig").revertChange(v);
}

fn revertFile(v: *View) !void {
    try @import("view/input.zig").revertFile(v);
}

fn splitEditor(v: *View) !void {
    if (try @import("view/groups.zig").split(v)) v.group_focus = true;
}

fn focusGroup(comptime k: usize) fn (*View) error{}!void {
    return struct {
        fn run(v: *View) error{}!void {
            @import("view/groups.zig").focus(v, k);
        }
    }.run;
}

fn reviewChanges(v: *View) error{}!void {
    @import("view/input.zig").reviewChanges(v);
}
