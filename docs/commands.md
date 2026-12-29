# Commands

Every action is a named command with JSON arguments: the palette runs those without required arguments, keys run any
(keymap.json), and other programs run them all (`swala --remote`, below). `swala --remote list_commands` prints each
with its description and a JSON Schema of its arguments.

| Command | Does |
|---|---|
| `move` | Move every caret by `motion` (left, right, word_left, word_right, up, down, line_start, line_end, doc_start, doc_end); `extend` selects |
| `insert` | Type `text` at every selection |
| `delete` | Delete the selection, else the character before each caret (`forward`: after) |
| `add_cursor`, `add_cursor_at` | A cursor below the last caret (`up`: above the first), or at byte offset `at` |
| `add_next_match`, `skip_match` | With one empty selection, the word at the caret selected; else the next occurrence of the last selection's text added as a selection (case-sensitive, wrapping, ones selected skipped); `skip_match` moves the last one added on instead |
| `collapse` | Keep only the first selection |
| `select`, `select_all` | One selection from `tail` to `head`; the whole text |
| `undo`, `redo` | This author's last change |
| `find`, `find_next`, `find_previous` | Look for `query` (`regex`, `case_sensitive`, `whole_word`) and select a match |
| `select_all_matches` | Every match of the find query selected |
| `replace`, `replace_all` | Replace the selected match, or every match, `with` a text (`$1` groups) |
| `select_matches`, `split_selections`, `split_lines` | Selections from a `pattern`'s matches, the pieces between them, or lines |
| `keep_matching`, `drop_matching` | Keep or drop the selections a `pattern` matches |
| `replace_in_selections` | Replace a `pattern`'s matches inside the selections (`preview` lists the edits only) |
| `upper_case`, `lower_case`, `title_case` | Change the selections' case |
| `toggle_line_comment` | Comment out each line holding a caret or selection with its language's line marker (`//`, `#`) at the block's smallest indentation, blank lines left alone; uncomment them when all already are. A language with block markers only (Markdown, XML) wraps each line's text in them. One undo step |
| `toggle_block_comment` | Wrap each selection (an empty one: its line's text) in its language's block markers (`/* */`, `<!-- -->`), or unwrap it when it already is (or the markers are just around the selection); the selection stays on its text. A language without markers says so |
| `trim_selections`, `sort_selections`, `unique_selections`, `reverse_selections` | Trim, sort (`numeric`, `reverse`), deduplicate, reverse |
| `align_selections`, `rotate_selections`, `number_selections` | Align in a column, rotate the texts (`backward`), number (`start`, `step`, `width`) |
| `decorate`, `clear_decorations` | Underline or highlight byte ranges from a `source` (with a `message` and a `hint`), or drop them |
| `next_problem`, `previous_problem` | Select the next or previous error, warning or info |
| `continue_debugging`, `pause_debugging`, `step_over`, `step_into`, `step_out`, `restart_debugging` | Go on from a pause (with nothing debugged, at the window, start debugging), pause, step over, into, out (each answers `done`, or `done` false and `why`); start the session again (the person's alone) |
| `toggle_run_and_debug`, `select_frame`, `expand_variable`, `add_watch`, `remove_watch`, `edit_breakpoint_here` | The Run and Debug view; show frame `index` of pause `pause`; open or close variable `node`; add a watch `expression` (an agent's only in a trusted folder; none at the window: the view's field), take out watch `index`; the Edit Breakpoint dialog on the caret's line |
| `toggle_debug_console`, `clear_debug_console`, `debug_evaluate` | The Debug Console (its field with the keys); empty it; evaluate an `expression` in the frame shown as the console does (an agent's only in a trusted folder; none at the window: the console's field, holding the selection or the expression at the caret), answering a `token` whose result comes into `debug_session`'s `evaluations` |
| `start_debugging`, `stop_debugging`, `list_launch_configurations`, `debug_session`, `open_launch_json` | Start a launch configuration by `name` (none: the only one, else a list, the one started last first; a folder's own only in a trusted folder; the person's alone); end it (`terminate`: the program too, true by default); the configurations offered as JSON (`gated`: waits for trust); the session's state as JSON (idle, starting, configuring, running, stopped, ending; why it stopped, the exit code; the last console evaluations); open `.swala/launch.json`, made when missing |
| `toggle_composer`, `new_composer_session`, `composer_send`, `cancel_composer`, `answer_permission`, `select_composer_mode`, `undo_composer_edit`, `review_composer_edit`, `composer_sessions`, `open_composer_session`, `composer_session` | The composer in the side bar (offered only while a plugin's composer is on); start its agent afresh (a trusted folder's); send `text` as a message; stop the turn running (its questions answered cancelled); answer permission question `index` with option `option` (the person's alone); switch to mode `mode` (the person's alone; made once the agent answers); take back the agent's last write to `path` (a trusted folder's); show the file at `path` and what swala applied there beside what was before; the folder's sessions, newest first, as JSON; reopen session `id` (a trusted folder's); the composer as JSON (state, mode and modes, the transcript, the questions waiting, the writes) |
| `toggle_breakpoint`, `edit_breakpoint`, `remove_all_breakpoints`, `list_breakpoints` | Set or take out a breakpoint on a `line` (from 1) of a `path` (absolute; none: the shown file; no line: each caret's); set its `condition`, `hit_condition`, `log_message` or `enabled` (only those given change); take them all out; every breakpoint as JSON with its state |
| `next_conflict`, `previous_conflict` | The caret to the next or previous merge conflict's `<<<<<<<` line, wrapping |
| `accept_current`, `accept_incoming`, `accept_both` | Each merge conflict holding a caret becomes its current side (ours), its incoming side (theirs), or both, the markers removed, as one undo step; with none at a caret it says so |
| `save` | Save the file |
| `search_project`, `project_results`, `replace_project` | Search the project as the Search view does (the side bar left as it is), read the results, replace them all |
| `list_plugins` | The plugins installed (and whether they're on) and those suggested this run |
| `go_to_definition`, `peek_definition`, `show_hover` | Ask the language server; `peek_definition` shows the definition's lines in a panel below the caret's line |
| `pipe_selections`, `pipe_result` | Each selection run through a program (`argv`, no shell: quotes group words, nothing expands) and replaced by its output, or with `filter` kept only where it exits 0; one undo step, a selection edited meanwhile skipped, at most 8 programs at once, 5 s each. Off unless config.json's `pipe` is `user` (the window) or `agents` (agents and remote clients too). Without `argv` the window asks for the command line. `pipe_result`: what the last run replaced, kept, dropped, skipped and why any failed |
| `go_to_line` | The palette with `:` typed, for a line and a column after a colon (`:12:5`): the line shown as you type, Enter moves the caret there. Lines and columns count from 1, a column in characters; past the end goes to the last line or the line's end |
| `trigger_signature_help`, `go_to_symbol`, `go_to_workspace_symbol`, `toggle_outline` | The call's signature above the caret, the file's or the workspace's symbols in the palette (with `@` or `#` typed), the Outline in the side bar |
| `select_typescript_version` | The TypeScript versions this folder can use, in the palette: swala's (typescript-language-server with the TypeScript it brings), the project's (`node_modules/typescript`: its tsserver through typescript-language-server for TypeScript 6 and older, its native `tsc --lsp` (npm's `@typescript/typescript-<system>` package, no Node.js) from 7) and TypeScript 7 (swala's native `tsc`), the one in force marked. One chosen is written into the folder's `.swala/config.json` (`language_servers` for TypeScript, TSX, JavaScript and JSX), only in a trusted folder (the person's alone: it picks a program), and the servers start again with it. TypeScript: Select TypeScript Version… in the palette; the status bar's TypeScript version opens it too |
| `format_document`, `format_selection` | The file formatted by its language's formatter (a plugin's, else the server's), or the selection by its server, in one undo step of the author that asked |
| `find_references`, `rename_symbol`, `code_actions` | Where what's at the caret is used (the References list), rename it across files (a prompt for the new name), the server's fixes and refactors there (a menu) |
| `trigger_completion`, `complete`, `accept_completion` | Open suggestions at the caret, read the rows shown, put row `index` in |
| `insert_snippet`, `snippets` | Put the snippet called `name` in at each selection and fill in its tab stops; with no name, the palette lists the snippets offered in the file's language (Insert Snippet…). `snippets`: those offered, each one's name, prefixes, description, where it comes from (`folder`, `user`, `plugin:<id>`, `machine`, `shipped`) and body |
| `expand_snippet`, `next_tab_stop`, `previous_tab_stop`, `end_snippet` | Put a snippet `body` in at each selection (one undo step, each selection its own copy: its text as `$TM_SELECTED_TEXT`, its line's indentation after each line break) and select its first tab stop; the next stop, the one before, or stop filling it in. A body that doesn't parse is refused and nothing changes |
| `toggle_problems`, `problems` | The problems panel; the problems as JSON |
| `toggle_output` | The bottom panel on Output (what swala, its language servers and its grammars said), or closed when it shows Output |
| `toggle_terminal`, `new_terminal` | The terminal dock shown (a terminal opened if none is) or hidden; another terminal |
| `new_terminal_with_profile` | A terminal profile picked in the palette, then a terminal running it |
| `split_terminal` | Another terminal beside the shown one in its tab, running its profile (else the default); with none open, the first |
| `focus_next_terminal_split`, `focus_previous_terminal_split` | The keys to the next or previous terminal of the shown split tab, wrapping (Alt+Right, Alt+Left over a split tab) |
| `kill_terminal` | The active terminal closed, its shell hung up; the last one closing hides the panel |
| `open_diff` | The file's changes since HEAD in the text's place, Unified, Split or Guided (Guided: HEAD's lines left and yours right, a band between joining each change to the lines it replaces, with » rolling it back and + staging it; the layout kept as `diff.layout`) (a file chosen in Source Control too, and a change's Open diff): a header with the file's status, its folder and name, its added and removed counts, how much is staged (Not staged, Staged, Partly staged), Roll back file and Stage file (Unstage file once all is staged); each change a card under git's `@@ -a,n +b,m @@` header with its own Roll back and Stage (Shift+click or Shift+arrows select lines in a change: "N lines selected", then Roll back lines and Stage lines act on those alone); a footer counting the changes. Escape closes them; Enter or a double click on a line, or Open File in the header (`open_file_from_diff`), shows the text there; the tab reads "name (Changes)" while they show, and another file shown (a tab, the Explorer) is its text. A file new to the repository shows every line added (Untracked, or Added once staged); a file in no repository or one git ignores says so |
| `open_file_from_diff` | From the diff view, the file's text at the selected row's line (a change's header: its first line), in view, the keys there (Ctrl+K O; Open File in the diff's header); `open_diff` goes back |
| `revert_change` | The change against HEAD at the caret (in the diff view or Review Changes, the selected row's) back to HEAD's lines, unsaved; undo brings it back |
| `markdown_preview` | The shown Markdown file's preview in a new editor group right of the text: it follows the text's edits and scroll; a click on a block puts the caret on its line; links open (web and mail through the desktop, `#heading` scrolls, other paths open beside the document in swala); images only from local files beside the document, so nothing is fetched; HTML shown as text. In the palette as "Open Markdown Preview to the Side" |
| `markdown_preview_toggle` | The shown Markdown file's preview in the text's place, its tab named "Preview <file>", or the text again |
| `image_toggle_text` | The SVG image shown as its text (its source, colored), or as its picture again; other images have no text. In the palette as "Image: Open as Text" while an SVG shows; the image's Open as Text button |
| `image_info` | The image shown, as JSON: its format, width and height, bytes, zoom, whether it's fitted or still decoding, and why it can't be shown; for agents, not in the palette |
| `notebook_toggle_json` | The shown notebook (`.ipynb`) as its cells, or as its JSON text; in the palette as "Notebook: Show as JSON or Cells" |
| `notebook_cells` | The shown notebook's cells as JSON: `kind`, `id`, `source`, `execution_count`, `run`, `outputs` (`kind`, stream `name`, `text`, `image` type), and `selected` and `editing` |
| `notebook_select_cell`, `notebook_next_cell`, `notebook_previous_cell` | Select cell `index` (from 0), the next, the previous |
| `notebook_edit_cell`, `notebook_stop_editing` | The selected cell's editor gets the keys (a Markdown cell shows its text), or the list of cells gets them back |
| `notebook_insert_cell_above`, `notebook_insert_cell_below` | An empty cell of `kind` (`code`, `markdown`, `raw`; `code` by default) above or below the selected one, edited |
| `notebook_delete_cell`, `notebook_move_cell_up`, `notebook_move_cell_down` | The selected cell deleted or moved one; undo on the list of cells puts it back |
| `notebook_cell_to_code`, `notebook_cell_to_markdown`, `notebook_cell_to_raw` | The selected cell's kind changed (a code cell's outputs go) |
| `notebook_set_source` | Cell `index`'s source made `text`, as the asker's edit: their undo, not yours |
| `notebook_run_cell`, `notebook_run_cell_and_select_below` | The selected code cell run by the notebook's kernel when there is one (none yet: said); the second then selects the next cell, past the last a new code cell |
| `split_editor` | The shown file in a new editor group right of the active one, which gets the keys; closing a group's last tab closes it; at most 4 groups |
| `split_editor_down`, `split_editor_up`, `split_editor_left` | The shown file in a new editor group below or above the active one (in its column), or left of its column, which gets the keys; at most 4 groups |
| `focus_group_1` … `focus_group_4` | The keys to that editor group, if there is one |
| `stage_change`, `unstage_change` | The change at the caret (in Review Changes, the selected row's) put in git's index as the saved file has it, or taken back out to HEAD's lines |
| `stage_file`, `unstage_file` | The whole file (in Review Changes, the selected row's) staged as saved, or its index entry put back to HEAD's |
| `revert_file` | The whole file shown back to HEAD's text, unsaved; undo brings it back (the diff view's Roll back file). A file new to the repository (untracked) is deleted instead, asked first, and only from the window; one staged as new is unstaged first |
| `review_changes` | Every changed file's changes since HEAD in one list, a header per file: Enter on a line opens its file there, `revert_change` reverts a change in its file; Escape closes it |
| `next_change`, `previous_change`, `show_change` | The caret to the next or previous change against HEAD (wrapping); `show_change` (or a change bar clicked) opens the change at the caret in place: under its first line, a block with HEAD's lines (− in red, syntax colored, read-only), "Change 2 of 3 · 2 lines from the last commit, replaced by 6", Roll back, Stage, Open diff, Previous and Next change and Hide; the text moves down for it, and Escape, Hide or an edit closes it. The tab row counts the file's changes ("3 changes since the last commit") |
| `compare_conflict` | The merge conflict at the caret (or the next) in the diff view, Split: its current side on the left, its incoming side on the right; Enter goes back to it, Escape closes it |
| `toggle_tab_moves_focus`, `show_accessibility_help` | Tab moves the focus between regions, or types a tab again; the keys a keyboard or screen reader user needs, said |
| `toggle_conceal` | the shown file's concealed values (a `.env` file's) shown, or hidden again |
| `zoom_in`, `zoom_out`, `zoom_reset` | The text a 10% step bigger or smaller (50% to 300%), or back to `font_size`; for this run, config.json unchanged |
| `window_zoom_in`, `window_zoom_out`, `window_zoom_reset` | The whole window a 10% step bigger or smaller (50% to 300%), or back to `window_zoom`; for this run, config.json unchanged |
| `toggle_panel`, `focus_problems`, `focus_explorer` | The bottom panel shown on the tab shown last, or hidden; the problems or the explorer shown and focused |
| `toggle_maximized_panel` | The bottom panel given the text's room, or giving it back (shown on its last tab when hidden) |
| `move_panel` | The panel at `position`: `bottom`, `left` or `right` of the editor, written as `panel.position` in your config.json; with none, the palette lists the three (View › Panel Position…; an agent or remote client names one) |
| `open_settings` | The Settings tab, or its window when it was moved into one |
| `open_keyboard_shortcuts`, `list_keybindings` | The settings at Keyboard Shortcuts ([Keyboard Shortcuts](keys.md#keyboard-shortcuts)); every binding and every action a key can run as JSON: title, action, keys, source (`built_in`, `shipped`, `machine`, `user`), `removed` (unbound by a keymap.json), conflicts |
| `reload_plugins` | Scans the plugins folders again and uses what's there, though nothing changed (a plugin's files edited by hand), and fetches the plugins index again |
| `reload_from_disk` | Reads the file shown again from disk as one undo step: unsaved edits dropped, Ctrl+Z brings them back |
| `compare_with_disk` | Shows the file's text beside what's on disk now |
| `cancel_server_download` | Stops the language server download running by itself; it isn't tried again until `retry_server_downloads`, Reload Plugins or a restart |
| `retry_server_downloads` | Tries again the language server downloads that failed or were cancelled this run |
| `select_theme` | The color themes in the palette, the current one highlighted: each previewed as it's highlighted, Enter writes it to the user's config.json, Escape puts the one before back |
| `select_font` | The installed monospaced families in the palette ("Preferences: Editor Font"), the one in use highlighted, `monospace` first: Enter writes `font` to the user's config.json, its fallback kept |
| `select_ui_font` | The installed font families in the palette ("Preferences: Interface Font"), the one in use highlighted, Inter (default) first: Enter writes `ui_font` to the user's config.json |
| `show_welcome` | The Welcome tab: ways to start, the folders and files opened lately |
| `show_about` | The About swala tab: swala, its build and the system as `swala --info` prints them, with Copy |
| `show_release_notes`, `release_notes` | What's New: the release notes built in, this version's and those before it ([What's New](using.md#whats-new)); the same as JSON (each version, its date and items; `since` a version leaves it and older out) |
| `next_tab`, `previous_tab` | The next or previous open file's tab, wrapping |
| `close_tab` | Close the file shown (with changes, the window asks first) |
| `close_other_tabs` | Close every tab of the editor group but the one shown |
| `close_tabs_to_right` | Close the tabs right of the one shown |
| `close_all_tabs` | Close every tab of the editor group; pinned tabs stay |
| `close_saved_tabs` | Close the editor group's tabs without unsaved edits; pinned tabs stay |
| `keep_open` | Make the preview tab a tab for good |
| `toggle_pin_tab` | Pin the shown tab, or unpin it: first in the row, no close button, left by the closes, kept in the session |
| `reveal_in_explorer` | Show the explorer with the shown file's row selected |
| `move_to_group` | Move the shown tab into editor group `group` (1 to 4), or 0 a new group beside the active one: `side` `left`, `right` (the default), `up` or `down` |
| `copy_breadcrumbs_path` | Copy the shown file's path and the symbols around the caret, from its language server |
| `switch_tab`, `switch_tab_back` | The file used before the one shown, or the one used longest ago |
| `reopen_closed_tab` | Open again the file whose tab was closed last |
| `new_file` | An untitled file in a new tab; saving it asks where |
| `new_window` | Start another swala window with nothing open (the Welcome tab), a process of its own; only from swala's own window, not for agents or `--remote`; Linux only |
| `open_folder_in_new_window` | Open a folder in a new swala window: `path` (absolute or inside the folder open), else the explorer menu's folder row, else the folder dialog; the folder this window has open is refused; only from swala's own window; Linux only |
| `open_folder` | Ask the desktop's folder dialog for a folder and make it the project: project search, quick open, the explorer and the language servers follow it; the old folder's tabs close first (Save Changes? for unsaved ones) |
| `toggle_explorer` | Show or hide the explorer: the project's folders and files as a tree (ignore rules apply); a file chosen opens in a tab. With no folder open it shows an Open Folder button |
| `toggle_activity_bar`, `toggle_status_bar`, `toggle_menu_bar`, `toggle_tabs` | Show or hide the activity bar, the status bar, the menu bar (hidden, the palette has its items) or the tab strip (hidden, the title names the file shown; its editor title actions and tab menu go with it); each written to your config.json (`activity_bar`, `status_bar`, `menu_bar`, `tabs`); Customize Layout… lists them checked |
| `toggle_title_buttons`, `toggle_customize_button` | Show or hide the title row's layout buttons (side bar, panel, secondary side bar) or its Customize Layout button (`layout.title_buttons`, `layout.customize_button`) |
| `toggle_editor_title_actions` | Show or hide the buttons at the tab strip's end: Previous Change, Next Change, Open Changes (off without changes against HEAD), Split Editor, and a Markdown file's preview buttons (`editor.title_actions`) |
| `toggle_explorer_tools`, `toggle_scm_counts` | Show or hide the explorer's header tools (`explorer.header_tools`) or Source Control's lines added and removed (`scm.counts`) |
| `customize_layout` | A menu of the window's pieces, each checked while it shows, and the panel's position; a choice toggles it (View › Customize Layout…, the title row's button) |
| `toggle_secondary_side_bar` | Show or hide the secondary side bar, right of the editor (View › Secondary Side Bar), with the view it hid; hidden, the text gets the keys; whether it shows and its width come back with the folder |
| `toggle_primary_side_bar` | Hide the side bar left of the editor, or show the view it hid again (the Explorer at first); the title row's first button |
| `move_view` | A view to a place: `view` `explorer`, `search`, `source_control`, `outline`, `run_and_debug`, `composer`, `plugins` or `terminal`; `place` `primary`, `secondary` or `panel` (the terminal and composer only), written as `layout.views` in your config.json; with neither, the palette asks for both (View › Move View…; an agent or remote client names them) |
| `new_file_in_explorer`, `new_folder_in_explorer` | Ask for a name in the explorer, under the selected folder; slashes make folders; Enter makes it (a file opens) |
| `refresh_explorer` | Read the explorer's tree again from the disk |
| `collapse_explorer` | Close every folder of the explorer |
| `reveal_in_file_manager`, `open_in_terminal`, `find_in_folder` | The file or folder in the desktop's file manager; a new terminal in the folder (or the file's folder); project search with its files field set to that folder (Open in Terminal is the person's alone). Each takes `path` (from the folder open, or absolute inside it), else the explorer's selected row while it has the keys, else the file shown |
| `open_changes`, `mention_in_composer` | The file with its diff against HEAD; the file or folder as an @-mention in the composer's message (`path` as above) |
| `cut_file`, `copy_file`, `paste_file` | Take a file or folder, then move or copy it into a folder (`path` as above, a file's folder for Paste); a name taken there asks Replace (what was there goes to the trash) or Keep Both ("name copy.txt"); a move carries its open tabs, breakpoints and language servers along. An agent's only in a trusted folder |
| `copy_path`, `copy_relative_path` | Copy the absolute path, or the path from the folder open |
| `rename_file` | Rename a file or folder to `name` (none: the explorer's name field asks); its open tabs, breakpoints and language servers follow. An agent's only in a trusted folder |
| `delete_file` | Move a file or folder to the trash, asked first; its tabs close. Refused while an open file inside has unsaved edits, or when the trash is on another disk. An agent's only in a trusted folder |
| `switch_branch` | Show Source Control's branch picker: switch to a branch (refused when your changes would be lost), make one from the current branch, rename, delete or fast-forward one |
| `fetch` | Fetch every remote of the folder's Git repository in the background (HTTPS through git's credential helpers, SSH through your `ssh`): its branches updated under `refs/remotes/<remote>/` as its refspecs say, a branch that isn't a fast-forward only where the refspec has `+`; tags pointing at what's fetched come too (never moved once here), deleted branches are pruned when `fetch.prune` or `remote.<name>.prune` says so, and a remote on this machine (a path, `file://`) is reached through git's own `git-upload-pack`, only from a trusted folder (its hooks and config would run); the status bar says how it's going (pressed, it cancels) and a notice what moved. Git: Fetch in the palette, Fetch in Source Control; an agent or `--remote` client may run it only in a trusted folder |
| `push` | Push the branch checked out to its upstream in the background (a pack written by swala, its objects delta-compressed as git's are, over HTTPS or SSH), refused in words when the remote's branch has commits yours doesn't (pull first), when a hook or a protected branch refuses it (its own message); a branch with no upstream is published: pushed under its name to its remote (origin) and made to track it. Where a branch with an upstream goes follows git's `push.default` (`simple`, git's default: to its upstream only when that has its name, else refused, saying so; `upstream`; `current`; `nothing` refuses; Sync's push follows it too), and git's `push.pushOption`s are sent when the remote takes push options; both read from your git config files and the repository's (its `push.pushOption` only once the folder is trusted). Git: Push in the palette, Push or Publish Branch in Source Control; an agent or `--remote` client may run it only in a trusted folder |
| `force_push` | Push the branch checked out over the remote's branch, but only if that's still where you last fetched it (as `git push --force-with-lease`): work others pushed since is never overwritten, and you're told to fetch first. Git: Push (Force with Lease) in the palette; yours alone to run, never an agent's |
| `push_tags` | Push every tag the remote lacks (as `git push --tags`), to the remote the branch pushes to: an annotated tag with its tag object and what it points at; a tag the remote has at another commit is left as it is there and said; a tag of a tree or blob isn't pushed, and said. Git: Push Tags in the palette, Push Tags in Source Control's … menu; an agent or `--remote` client may run it only in a trusted folder |
| `pull` | Pull the branch checked out: its upstream's remote fetched in the background, then the branch fast-forwarded to its upstream, the files with it (refused, naming the files, when your changes or unsaved edits would be lost, as a branch switch is); a branch that has diverged from its upstream is said and left to git to merge or rebase (swala only fast-forwards, as `git pull --ff-only`). Git: Pull in the palette, Pull in Source Control; an agent or `--remote` client may run it only in a trusted folder |
| `sync` | Pull, then push the branch checked out, one notice saying both; nothing is pushed when the pull stops. Source Control's Sync button says what it will do, as last fetched: "Pull 1, then push 2", "Pull 1", "Push 2". Git: Sync in the palette; an agent or `--remote` client may run it only in a trusted folder |
| `publish_branch` | Publish the branch checked out, which has no upstream: pushed under its name to origin (or the only remote) and made to track it; a branch tracking one already is said and left alone. Git: Publish Branch in the palette, Publish Branch in Source Control (in Sync's place); an agent or `--remote` client may run it only in a trusted folder |
| `continue_operation` | Continue the merge, rebase, cherry-pick, revert or `git am` under way, as git's own `--continue` (taking the message git prepared), once no file is in conflict. Git: Continue in the palette, Continue on Source Control's bar. Run by git itself, only in a trusted folder with git on `PATH`; refused while a file has unsaved edits; an agent's only in a trusted folder |
| `skip_operation` | Skip the commit a rebase, cherry-pick, revert or `git am` stopped at (`--skip`); a merge can't be skipped. Git: Skip in the palette; as `continue_operation` otherwise |
| `abort_operation` | Abort the merge, rebase, cherry-pick, revert or `git am` under way, back to where it started (`--abort`); a bisect ends with `git bisect reset`. Git: Abort in the palette; as `continue_operation` otherwise |
| `commit` | Commit what's staged on the branch checked out: `message` (else Source Control's message box; none typed there, the box is shown and focused), `amend` (replace the last commit: its author and parents kept, an empty message keeps its message). Written by swala itself (trees, the commit, the branch moved under its lock, a reflog line), as `git commit -m` does: the message cleaned up as `--cleanup=whitespace`; the author and committer are `user.name` and `user.email` from your git config files and the repository's. The repository's `pre-commit` and `commit-msg` hooks run first (`core.hooksPath` too), only in a trusted folder: a repository with one refuses to commit until the folder is trusted. Refused on a detached HEAD, during a merge, rebase, cherry-pick or revert (finish it with Continue), with files in conflict, or with nothing staged. Git: Commit in the palette; an agent's only in a trusted folder |
| `stash` | Stash the work tree's changes (`git stash push`): with no arguments Source Control's Stash dialog asks for a message, "Include untracked files" and "Keep staged changes"; as arguments `message`, `include_untracked`, `keep_index` and `staged` (Stash Staged in Source Control's … menu: only what's staged). Git: Stash… in the palette. Run by git itself for now, only in a trusted folder (git runs programs a repository's config names), refused while a file has unsaved edits; an agent or `--remote` client may run it only in a trusted folder and repository |
| `stash_apply` | Apply a stash (`index`, 0 the newest by default) to the work tree, keeping it: Apply on its row in Source Control's Stashes. A conflict is said and the stash kept. Git: Apply Latest Stash in the palette; an agent or `--remote` client may run it only in a trusted folder and repository |
| `stash_pop` | Apply a stash (`index`, 0 by default) and drop it, as `git stash pop`; with a conflict it's kept. Pop on its row, Git: Pop Latest Stash in the palette; an agent or `--remote` client may run it only in a trusted folder and repository |
| `stash_drop` | Ask whether to drop a stash (`index`, 0 by default): "Drop Stash?", its changes lost. Drop on its row, Git: Drop Latest Stash… in the palette; always asked, an agent's too; an agent or `--remote` client may ask only in a trusted folder and repository |
| `switch_worktree` | The repository's worktrees in the palette (main first, then the linked ones by path), each by its folder's name and branch, the current one marked; one chosen opens its folder as Open Folder does, one whose folder is gone can't be. Switch Worktree… in the palette |
| `show_stash` | A stash's changes (`index`, 0 by default) against the commit it was made on, in Review Changes, read-only (its untracked files too when `stash.showIncludeUntracked` is set in git's config). A stash's row chosen does it too; Git: Show Latest Stash in the palette |
| `rebase_list_toggle` | A rebase's todo (`git-rebase-todo`) as its text as written, or as its list again: a row per commit, its command a dropdown (Git: Toggle Rebase Todo List in the palette) |
| `rebase_onto` | Show Source Control's branch picker asking which branch to rebase the current one onto, then run `git rebase -i <branch>` with this swala as git's editor: the todo opens as its list, closing its tab hands it back (Git: Rebase onto… in the palette; only in a trusted folder, with no unsaved edits) |
| `manage_remotes` | Show the Remotes popup under Source Control's branch row (also Remotes… in its … menu, Git: Manage Remotes… in the palette): each remote with its fetch and push URLs; type a name and Enter, then its URL, to add one; Rename and Remove (asked first) on each |
| `list_remotes` | The Git remotes, by name, with their fetch URL and push URL (`pushurl`, else `url`), as `git remote -v` lists them, a URL's credentials shown as `***` (all of an HTTPS URL's user and password, an SSH URL's password) |
| `add_remote`, `rename_remote`, `remove_remote` | Add a remote (`name`, `url`: the default fetch refspec; a URL that reads as an option or runs a program, such as `ext::` or another remote helper, is refused), rename one (`name`, `new_name`: its remote-tracking branches moved, the branches tracking it following) or remove one (`name`: its remote-tracking branches deleted, branches tracking it stop tracking; not asked), as `git remote` does; an agent or `--remote` client may change remotes only in a trusted folder |
| `toggle_source_control` | Show or hide the Source Control view: what changed in the project's Git repository, Staged and Unstaged, each file's lines added and removed; a file chosen opens with its changes; Stage, Unstage and Roll back (asked first) on each file and each group |
| `show_plugins` | Show or hide the Plugins view in the side bar: installed plugins and what the index offers, searched and filtered; one pressed opens its details in a tab ([Plugins](plugins.md#installing-plugins)) |
| `trust_folder` | Trust the folder open: its own settings that run programs (`.swala/config.json`'s `language_servers`, `plugins`, `env`; and the folder's own shell environment) apply, now and next time. Only from swala's window (palette, keys); agents are refused |
| `restrict_folder` | Take back the folder open's trust: its own settings that run programs are left out |
| `open_file` | The desktop's open dialog (xdg-desktop-portal); each file chosen opens in a tab |
| `quick_open` | The palette on the project's files (ignore rules apply), matched as typed; the one chosen opens in a tab. A prefix typed first switches its list: `>` commands, `:` a line, `@` the file's symbols, `#` the workspace's, `?` the prefixes |
| `set_option` | Set a setting while swala runs (`name`, `value`) |

## Driving it from outside

The first swala to start serves its commands on a Unix socket (`$XDG_RUNTIME_DIR/swala.sock`, or `SWALA_SOCKET`),
only you can connect to. `swala --remote` sends one:

```sh
swala --remote list_commands                     # every command, its description and arguments
swala --remote insert '{"text": "hello\n"}'
swala --remote find '{"query": "fn \\w+", "regex": true}'
swala --remote search_project '{"query": "TODO"}'
swala --remote project_results
```

It prints the reply, and exits with status 1 when the command failed (the message on stderr) and 2 on wrong usage.
The protocol is JSON-RPC 2.0, one message per line: `list_commands`, and `run_command` with `name`, `args` and
`author` (a number: an agent's edits are its own, undone separately from yours), and `info`: the running swala's rows
of `swala --info`, each `{"key", "label", "value"}`. Any program can speak it. A few
commands are only for the person at the window and refused here, whatever author is named: `trust_folder`,
`toggle_terminal`, `new_terminal`, `new_terminal_with_profile`, `split_terminal`, `focus_next_terminal_split`, `focus_previous_terminal_split`, `kill_terminal`, `open_in_terminal`, `toggle_panel` and
`toggle_maximized_panel` (a terminal is a shell taking the keys, and the panel may come back on it).
