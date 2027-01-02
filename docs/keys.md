# Keys

## Key bindings

The defaults; `keymap.json` changes them ([below](#keymapjson)).

| Keys | Does |
|---|---|
| `Left`, `Right`, `Up`, `Down` | Move the carets (`move`) |
| `Shift+Left`, `Shift+Right`, `Shift+Up`, `Shift+Down` | Select as they move |
| `Ctrl+Left`, `Ctrl+Right` (`Ctrl+Shift+Left`, `Ctrl+Shift+Right`) | By word (selecting) |
| `Home`, `End` (`Shift+Home`, `Shift+End`) | To the line's start or end (selecting) |
| `Ctrl+Home`, `Ctrl+End` (`Ctrl+Shift+Home`, `Ctrl+Shift+End`) | To the text's start or end (selecting) |
| `Backspace`, `Shift+Backspace`, `Ctrl+Backspace` | Delete before each caret, or the selection (`delete`; by character for now) |
| `Delete`, `Ctrl+Delete` | Delete after each caret, or the selection |
| `Enter`, `Shift+Enter` | A line break (`insert`) |
| `Tab`, `Shift+Tab` | A tab |
| `Escape` | One caret again (`collapse`) |
| `Ctrl+A` | Select all (`select_all`) |
| `Ctrl+Z` | Undo (`undo`) |
| `Ctrl+Shift+Z`, `Ctrl+Y` | Redo (`redo`) |
| `Ctrl+Alt+Up`, `Ctrl+Alt+Down`, `Shift+Alt+Up`, `Shift+Alt+Down` | A cursor above or below (`add_cursor`; GNOME takes Ctrl+Alt+Up/Down for workspaces) |
| `Ctrl+D` | The word at the caret, then each next occurrence added as a selection (`add_next_match`) |
| `Ctrl+K Ctrl+D` | The last occurrence added moves on to the next (`skip_match`) |
| Double click, triple click | The word, the line; a drag after a double click extends by words |
| `Alt`+click | A cursor added there |
| `Ctrl+C`, `Ctrl+Insert` | Copy |
| `Ctrl+X`, `Shift+Delete` | Cut |
| `Ctrl+V`, `Shift+Insert` | Paste |
| `Ctrl+S` | Save (`save`) |
| `Ctrl+Shift+S` | Save As (`save_as`) |
| `Ctrl+Alt+S` | Save All (`save_all`; Settings in the JetBrains preset) |
| `Ctrl+F`, `Ctrl+H` | The find bar, the replace bar. Over the terminal, `Ctrl+F` finds in its scrollback (a full-screen program keeps it) |
| `F3`, `Shift+F3` | Next, previous match (`find_next`, `find_previous`) |
| `Ctrl+Shift+L` | Select every match (`select_all_matches`) |
| `Ctrl+Shift+P` | The command palette: the palette with `>` typed |
| `Ctrl+Shift+F` | Search in the side bar: shown, its field given the keys (`open_project_search`) |
| `F8`, `Shift+F8` | Next, previous problem (`next_problem`, `previous_problem`) |
| `F9` | Set or take out a breakpoint on each caret's line (`toggle_breakpoint`) |
| `F5` | Start debugging, or continue from a pause (`continue_debugging`) |
| `Shift+F5`, `Ctrl+Shift+F5` | Stop debugging (`stop_debugging`), restart it (`restart_debugging`) |
| `Ctrl+F5` | Run the entry point run last again (`run_last`) |
| `Ctrl+Alt+N`, `Ctrl+Alt+M` | Run the shown file (`run_file`), stop it (`stop_running`) |
| `Ctrl+Shift+B` | Run the build task (`run_build_task`) |
| `F10`, `F11`, `Shift+F11` | Step over, into, out (`step_over`, `step_into`, `step_out`); with nothing being debugged F10 is the menu bar's, and while debugging the menu bar's keys are off |
| `Ctrl+Shift+D` | The Run and Debug view (`toggle_run_and_debug`) |
| `Ctrl+Shift+Y` | The Debug Console (`toggle_debug_console`) |
| `Ctrl+Alt+I` | The composer (`toggle_composer`), while a plugin's composer is on |
| `F12` | Go to definition (`go_to_definition`); also Ctrl+click on a name. Holding Ctrl over a name underlines it and shows its definition's first lines in a card |
| `Alt+F12` | Peek at the definition (`peek_definition`): its lines in a panel below the caret's line, the file left as it is; the arrows and the wheel scroll it, Enter or a double click goes there, Escape closes it |
| `Ctrl+K Ctrl+I` | What's at the caret (`show_hover`) |
| `Shift+F12` | Where what's at the caret is used, in the References list (`find_references`) |
| `F2` | Rename what's at the caret across files (`rename_symbol`) |
| `Ctrl+Period` | The language server's code actions at the caret (`code_actions`) |
| `Ctrl+Shift+Space` | The signature of the call at the caret (`trigger_signature_help`) |
| `Ctrl+K P` | Pipe the selections through a command (`pipe_selections`), when config.json's `pipe` allows it |
| `Ctrl+G` | Go to a line: the palette with `:` typed, `:line:column` (`go_to_line`); in the find bar it still steps to the next match |
| `Ctrl+Shift+O` | The file's symbols: the palette with `@` typed (`go_to_symbol`) |
| `Ctrl+T` | The workspace's symbols: the palette with `#` typed (`go_to_workspace_symbol`) |
| `Ctrl+Shift+I` | Format the file with its formatter or language server (`format_document`) |
| `Ctrl+K Ctrl+F` | Format the selection (`format_selection`) |
| `Ctrl+K Ctrl+H` | Output in the bottom panel, or closed (`toggle_output`) |
| `Ctrl+Space` | Suggestions at the caret (`trigger_completion`) |
| `Tab`, `Shift+Tab` | While a snippet is being filled in: its next tab stop, the one before (`next_tab_stop`, `previous_tab_stop`); the last stop ends it. Fixed keys, ahead of `keymap.json`; with Tab moving the focus, use the palette's Snippet: Next Tab Stop and Snippet: Previous Tab Stop |
| `Escape` | While a snippet is being filled in: stop (`end_snippet`); the text and the selections stay (under Vim it leaves insert mode too) |
| `Ctrl+Shift+M` | Show the problems panel and focus it (`focus_problems`) |
| `Ctrl+J` | Show or hide the bottom panel, on the tab shown last (`toggle_panel`) |
| `Ctrl+Grave` (Ctrl+\`) | Show the terminal and give it the keys, a terminal opened if none is; again, hide it (`toggle_terminal`) |
| `Ctrl+Shift+Grave` | Open another terminal (`new_terminal`) |
| `Ctrl+Shift+5` | Split the shown terminal: another beside it in its tab (`split_terminal`); Alt+Left and Alt+Right then move between its terminals |
| `Ctrl+Comma` | The Settings tab (`open_settings`) |
| `Ctrl+K Ctrl+S` | The settings at Keyboard Shortcuts (`open_keyboard_shortcuts`) |
| `Ctrl+Tab` | The file used before the one shown; held, each Tab one further back (`switch_tab`) |
| `Ctrl+Shift+Tab` | The same from the other end: the file used longest ago (`switch_tab_back`) |
| `Ctrl+PageDown`, `Ctrl+PageUp` | The next or previous tab in the strip (`next_tab`, `previous_tab`) |
| `Ctrl+Shift+T` | Open again the file closed last (`reopen_closed_tab`) |
| `Ctrl+W` | Close the file shown, asking first when it has changes (`close_tab`) |
| `Ctrl+K Ctrl+W` | Close every tab of the editor group but the pinned (`close_all_tabs`); a right click on a tab, or Shift+F10 on the strip, opens its menu |
| `Ctrl+K Enter` | Keep the preview tab open for good (`keep_open`) |
| `Ctrl+K Shift+Enter` | Pin the shown tab, or unpin it (`toggle_pin_tab`) |
| `Ctrl+P` | Go to a file of the project by fuzzy name, the palette with nothing typed (`quick_open`); `>`, `:`, `@`, `#` or `?` first switches its list |
| `Ctrl+N` | An untitled file in a new tab (`new_file`) |
| `Ctrl+K Ctrl+O` | Open a folder as the project (`open_folder`) |
| `Ctrl+K F` | Close the folder (`close_folder`) |
| `Ctrl+Shift+N` | Another swala window, with nothing open (`new_window`; Linux; none in the `jetbrains` preset, where it's Go to File) |
| `Ctrl+K Ctrl+T` | Pick a color theme, each previewed as it's highlighted (`select_theme`) |
| `Ctrl+B` | Show or hide the explorer, the project's folders and files (`toggle_explorer`) |
| `Ctrl+Alt+B` | Show or hide the secondary side bar, right of the editor (`toggle_secondary_side_bar`) |
| `Ctrl+K O` | In the diff view: the file's text at the selected row's line (`open_file_from_diff`) |
| `Left`, `Right` | In the diff view: its lines scrolled sideways, the numbers kept in place (the wheel sideways too) |
| `Alt+F5`, `Shift+Alt+F5` | The next, previous change against HEAD: the gutter's bars (`next_change`, `previous_change`) |
| `Alt+PageDown`, `Alt+PageUp` | While a file history's revision shows, the older, newer one (`older_revision`, `newer_revision`) |
| `Ctrl+Backslash` | The shown file in a new editor group right of the active one, with its own tabs (`split_editor`) |
| `Ctrl+K V` | The shown Markdown file's preview beside it, following its scroll (`markdown_preview`) |
| `Ctrl+Shift+V` | The shown Markdown file's preview in its place, or the text again (`markdown_preview_toggle`); the preview stays with that file: another file shown in the group is its text, and only Markdown files have a preview. The same, and the preview to the side, are buttons at the end of a Markdown file's tab strip (Markdown Preview, pressed while it shows; Open Preview to the Side) |
| `P`, `R`, `E`, `S`, `F`, `D` | In the rebase list (a `git-rebase-todo`): the selected row's command pick, reword, edit, squash, fixup, drop, as in git's own editor |
| `Alt+Up`, `Alt+Down` | In the rebase list: the selected row moved up or down |
| `Ctrl+1`, `Ctrl+2`, `Ctrl+3`, `Ctrl+4` | The keys to the first to fourth editor group (`focus_group_1` to `focus_group_4`) |
| `Ctrl+Alt+A`, `Ctrl+Shift+Alt+A` | Stage or unstage the change at the caret, or Review Changes' selected row (`stage_change`, `unstage_change`) |
| `Ctrl+K Alt+A`, `Ctrl+K Shift+Alt+A` | Stage or unstage the whole file (`stage_file`, `unstage_file`) |
| `Ctrl+Alt+Z` | The change against HEAD at the caret, or the diff view's or Review Changes' selected row, back to HEAD's lines, unsaved (`revert_change`) |
| `Ctrl+M` | Tab moves the focus between regions (as F6), shown in the status bar; again, it types a tab (`toggle_tab_moves_focus`) |
| `Shift+F10`, `Menu` | The context menu of the text, the terminal or the explorer with the keys |
| `Ctrl+Alt+R` | The file or folder in the desktop's file manager: the explorer's selected row while the explorer has the keys, else the file shown (`reveal_in_file_manager`) |
| `Shift+Alt+F` | Project search in the folder (or the file's folder) (`find_in_folder`) |
| `Ctrl+Alt+C`, `Ctrl+Shift+Alt+C` | Copy the file's or folder's absolute path, or its path from the folder open (`copy_path`, `copy_relative_path`) |
| `F2`, `Delete`, `Ctrl+X`, `Ctrl+C`, `Ctrl+V` | In the explorer: rename the selected row, delete it (asked, to the trash), cut, copy, paste it (`rename_file`, `delete_file`, `cut_file`, `copy_file`, `paste_file`) |
| `Shift+Alt+F1` | Accessibility help: the keys for regions, the palette and Tab's mode (`show_accessibility_help`) |
| `Ctrl+Equal`, `Ctrl+Minus`, `Ctrl+0` (and the keypad's `Ctrl+KpAdd`, `Ctrl+KpSubtract`, `Ctrl+Kp0`) | The text bigger, smaller, back to `font_size`: 10% steps from 50% to 300%, for this run; also Ctrl+wheel over the text (`zoom_in`, `zoom_out`, `zoom_reset`). With a terminal's keys, or Ctrl+wheel over it, the terminal's own zoom instead, the text's left as it is. A zoom other than 100% shows in the status bar ("Zoom 120%", "Terminal 110%"); pressed, it's back to 100% |
| `Ctrl+Shift+Equal`, `Ctrl+Shift+Minus`, `Ctrl+Shift+0` | The whole window bigger, smaller, back to `window_zoom`: panels, popups and the settings window too, 10% steps from 50% to 300%, for this run (`window_zoom_in`, `window_zoom_out`, `window_zoom_reset`) |
| `Ctrl+Shift+E` | Show the explorer and focus it (`focus_explorer`) |
| `Ctrl+Shift+G` | Show or hide Source Control, what changed in the project's Git repository (`toggle_source_control`) |
| `Ctrl+Shift+X` | Show or hide the Plugins view (`show_plugins`) |
| `Ctrl+O` | Open files through the desktop's file dialog, each in a tab (`open_file`) |
| `Ctrl+K S`, `Ctrl+K Shift+S` | Select matches, split at them (`select_matches`, `split_selections`) |
| `Shift+Alt+I` | One selection per line (`split_lines`) |
| `Ctrl+K N`, `Ctrl+K Shift+N` | The next, previous merge conflict (`next_conflict`, `previous_conflict`) |
| `Ctrl+K C`, `Ctrl+K I`, `Ctrl+K B` | Accept the conflict's current side, its incoming side, or both (`accept_current`, `accept_incoming`, `accept_both`) |
| `Ctrl+K K`, `Ctrl+K Shift+K` | Keep, drop the selections that match (`keep_matching`, `drop_matching`) |
| `Ctrl+K R` | Replace in the selections (`replace_in_selections`) |
| `Ctrl+K U`, `Ctrl+K L`, `Ctrl+K T` | Upper, lower, title case (`upper_case`, `lower_case`, `title_case`) |
| `Ctrl+Slash` | Comment out the lines holding a caret, or uncomment them when all are (`toggle_line_comment`) |
| `Shift+Alt+A` | Wrap each selection (none: the line) in block comment markers, or unwrap it (`toggle_block_comment`) |

In the find bar: `Enter`/`Shift+Enter` next and previous, `Alt+Enter` select all matches, `Ctrl+Alt+Enter` replace
all, `Alt+C`/`Alt+W`/`Alt+R` its options, `Escape` back to the text.

In Source Control's commit message box: `Enter` starts a line, `Ctrl+Enter` commits (`commit`; no key of its own
elsewhere, bind one in keymap.json).

## Keymap presets

`keymap_preset` in config.json (or Keymap in the settings window) picks which editor's keys swala starts from, as Zed's
base keymaps do; it applies at once, and keymap.json goes over it. `vscode` is the [Key bindings](#key-bindings) above.
The others change only keys of actions swala has, from each editor's Linux keymap; every other key stays VS Code's:

| Action | `jetbrains` | `sublime` |
|---|---|---|
| Command palette | `Ctrl+Shift+A` (not `Ctrl+Shift+P`) | |
| Quick open | `Ctrl+Shift+N` (not `Ctrl+P`); `Ctrl+E` the file used before | |
| Go to definition | `Ctrl+B` (not `F12`) | |
| Find references | `Alt+F7` (not `Shift+F12`) | |
| Code actions | `Alt+Enter` (not `Ctrl+Period`) | |
| Signature help | `Ctrl+P` (not `Ctrl+Shift+Space`) | |
| Symbols in the file | `Ctrl+F12` (not `Ctrl+Shift+O`) | |
| Symbols in the workspace | `Ctrl+Alt+Shift+N` (not `Ctrl+T`) | |
| Format the file | `Ctrl+Alt+L` (not `Ctrl+Shift+I`) | |
| Explorer | `Alt+1` (not `Ctrl+B`) | `Ctrl+K Ctrl+B` (not `Ctrl+B`) |
| Secondary side bar | none (`Ctrl+Alt+B` is Go to Implementation there): the palette's Toggle Secondary Side Bar | |
| Problems | `Alt+6`; next, previous `F2`, `Shift+F2` (not `F8`) | next, previous `F4`, `Shift+F4` (not `F8`) |
| Settings | `Ctrl+Alt+S` (not `Ctrl+Comma`) | |
| What's at the caret | `Ctrl+Q` (not `Ctrl+K Ctrl+I`) | |
| Replace | `Ctrl+R` (not `Ctrl+H`) | |
| Close tab | `Ctrl+F4` (not `Ctrl+W`) | |
| Next, previous tab | `Alt+Right`, `Alt+Left` (not `Ctrl+PageDown`, `Ctrl+PageUp`) | |
| Redo | `Ctrl+Shift+Z` only (not `Ctrl+Y`) | |
| Toggle breakpoint | `Ctrl+F8` (not `F9`) | none (`F9` sorts lines there): the palette's Toggle Breakpoint |
| Debugging | start `Shift+F9`, continue `F9`, step over `F8`, into `F7`, out `Shift+F8`, stop `Ctrl+F2`, restart `Ctrl+F5`, Run and Debug `Alt+5` (not VS Code's) | |
| Block comment | `Ctrl+Shift+Slash` (not `Shift+Alt+A`) | `Ctrl+Shift+Slash` (not `Shift+Alt+A`) |
| Select all matches | | `Alt+F3` (not `Ctrl+Shift+L`) |
| Split into lines | | `Ctrl+Shift+L` (not `Shift+Alt+I`) |
| Add a cursor above, below | | `Alt+Shift+Up`, `Alt+Shift+Down` (not `Ctrl+Alt+Up`, `Ctrl+Alt+Down`) |

## Vim mode

`"vim_mode": true` in config.json (or `set_option`) puts Vim's modes over the keymap preset. The status bar shows the
mode (NORMAL, INSERT, VISUAL, VISUAL LINE), or the `:` line or search as you type it; normal mode draws a block caret.
Keys with Ctrl, Alt or Super stay the preset's (Ctrl+S saves, Ctrl+Shift+P opens the palette), but `Ctrl+R`, which
redoes in normal mode.

| Keys | What |
|---|---|
| `h` `j` `k` `l`, arrows | Left, down, up, right |
| `w` `b` `e`, `W` `B` `E` | Next word, back a word, word's end (capitals: words split only by spaces) |
| `0` `^` `$` | Line start, first non-blank, line end |
| `gg` `G` | First line, last line; `5G` line 5 |
| `f` `t` `F` `T` + a character, `;` `,` | To (or just before) it on the line, either way; again, the other way |
| `%` | The bracket matching the one at or after the caret |
| `d` `c` `y` `>` `<` + a motion | Delete, change, yank, indent, outdent over it; doubled (`dd`, `yy`, `>>`) whole lines |
| `gc` + a motion, `gcc` | Comment out its lines, or uncomment them (`toggle_line_comment`); in visual mode, the selection's lines |
| `x` `X` `D` `C` `s` `S` `Y` | `dl`, `dh`, `d$`, `c$`, `cl`, `cc`, `yy` |
| `p` `P` | Put after, before; lines go below or above |
| `"+` | Before a yank or put: the system clipboard |
| `i` `a` `I` `A` `o` `O` | Insert before, after, at the first non-blank, at the end, on a new line below, above; `Escape` back |
| `v` `V` | Visual, visual line; motions extend, operators act on it |
| `u`, `Ctrl+R` | Undo, redo |
| `.` | The last change again, typed text and all |
| `/` `?` + text, `n` `N` | Search forward, back; again, the other way |
| `:w` `:q` `:wq` `:x` `:<n>` | Save, quit, both, line n |

A count goes before a motion or an operator (`3w`, `d2w`, `2dd`). Every caret does the same: a motion moves each, and a
change at all of them is one undo step. Not yet: `r`, `J`, `~`, text objects (`iw`, `a(`), marks, macros, named
registers other than `+`, visual block.

## keymap.json

`~/.config/swala/keymap.json` binds keys over the preset's, and is watched as `config.json` is. It layers as
`config.json` does (`keymap.json` in the same folders), each binding from the most specific file, `null` unbinding
one from below. A key is strokes
joined by `+` (`ctrl`, `shift`, `alt`, `super`), a chord strokes separated by a space. The value is a command with
its arguments: any command [Commands](commands.md) lists (each can be bound), among them `save`, `copy`, `cut`, `paste`, `open_find`, `open_replace`, `open_palette`,
`open_project_search`, `go_to_definition`, `peek_definition`, `show_hover`, `find_references`, `rename_symbol`, `code_actions`, `trigger_signature_help`, `go_to_line`, `pipe_selections`, `go_to_symbol`, `go_to_workspace_symbol`, `toggle_outline`, `format_document`, `format_selection`, `toggle_problems`, `toggle_output`, `toggle_terminal`, `new_terminal`, `new_terminal_with_profile`, `split_terminal`, `focus_next_terminal_split`, `focus_previous_terminal_split`, `kill_terminal`, `toggle_panel`, `toggle_maximized_panel`, `move_panel`, `focus_problems`, `focus_explorer`, `zoom_in`, `zoom_out`, `zoom_reset`, `window_zoom_in`, `window_zoom_out`, `window_zoom_reset`, `next_change`, `previous_change`, `show_change`, `open_diff`, `open_file_from_diff`, `revert_change`, `revert_file`, `review_changes`, `stage_change`, `unstage_change`, `stage_file`, `unstage_file`, `split_editor`, `markdown_preview`, `markdown_preview_toggle`, `rebase_list_toggle`, `rebase_onto`, `trigger_completion`, `insert_snippet`, `focus_group_1`, `focus_group_2`, `focus_group_3`, `focus_group_4`, `toggle_tab_moves_focus`, `toggle_conceal`, `show_accessibility_help`, `open_settings`, `open_keyboard_shortcuts`, `select_theme`, `select_font`, `select_ui_font`, `reload_plugins`, `next_tab`, `previous_tab`, `close_tab`, `close_other_tabs`, `close_tabs_to_right`, `close_all_tabs`, `close_saved_tabs`, `keep_open`, `toggle_pin_tab`, `reveal_in_explorer`, `copy_breadcrumbs_path`, `switch_tab`, `switch_tab_back`, `reopen_closed_tab`, `quick_open`, `new_file`, `open_file`, `open_folder`, `close_folder`, `save_as`, `save_all`, `new_window`, `open_folder_in_new_window`, `toggle_explorer`, `toggle_secondary_side_bar`, `toggle_primary_side_bar`, `move_view`, `toggle_activity_bar`, `toggle_status_bar`, `toggle_menu_bar`, `toggle_tabs`, `toggle_title_buttons`, `toggle_customize_button`, `toggle_editor_title_actions`, `toggle_explorer_tools`, `toggle_scm_counts`, `customize_layout`, `new_file_in_explorer`, `new_folder_in_explorer`, `refresh_explorer`, `collapse_explorer`, `reveal_in_file_manager`, `open_in_terminal`, `find_in_folder`, `open_changes`, `mention_in_composer`, `cut_file`, `copy_file`, `paste_file`, `copy_path`, `copy_relative_path`, `rename_file`, `delete_file`, `toggle_source_control`, `show_plugins`, `trust_folder`, `restrict_folder`, `show_welcome`, `show_about`, `show_release_notes`, or `null` to unbind:

```jsonc [~/.config/swala/keymap.json]
{
  "ctrl+d": { "add_cursor": {} },
  "ctrl+shift+s": "save",
  "ctrl+k ctrl+l": { "set_option": { "name": "line_numbers", "value": false } },
  "ctrl+y": null
}
```

Bad keys, unknown commands and wrong arguments are reported in the log and left out; so is a binding that can never
run (`ctrl+k` alone with `ctrl+k ctrl+c` bound).

### Keyboard Shortcuts

The settings' Keyboard Shortcuts page (`Ctrl+K Ctrl+S`, `open_keyboard_shortcuts`) lists every action a key can
run, with its keys and where they come from ("built in", "from your keymap.json", "set for this machine"), and edits
your `keymap.json` for you, its comments and other bindings kept:

- **Search** by name or keys (`ctrl+s`), or press **Record Keys** and the keys themselves: they're put in quotes
  (`"Ctrl+S"`), which finds those keys exactly and chords starting with them. `@conflicts` shows only bindings that
  may not do what they say, `@source:user` (or `machine`, `shipped`, `builtin`) those from one place.
- **Add Keys…** or **Change Keys…** (Enter or a double click on a row) records up to four strokes: Enter keeps
  them, Escape cancels. A key already bound, keys sharing a start with another binding (the shorter would wait for
  the longer), or one the desktop usually takes (GNOME's and KDE's own) is said while you record. The old keys go:
  taken out of your file when only you bound them, else set to `null`.
- **Remove** (or Delete on a row) takes the keys away the same way. Keys something below you binds (the preset, a
  machine's file) are set to `null`: the row stays, "removed in your keymap.json", and **Reset** brings them back.
  Keys only you bound are taken out of your file; add them again to get them back. Reset takes your binding out, so
  what's below it (the preset's, a machine's) applies again.
- Actions that need arguments (`select`, `set_option` …) are listed too; their keys are set in keymap.json.
- Nothing can be changed there on the Folder tab, without a folder for your settings, or while your keymap.json
  can't be read: the page says which.
- A row marked "Waits for a longer chord" never runs alone (`ctrl+k` with `ctrl+k ctrl+c` bound); "Replaces …" names
  the preset's action it took the keys from.

Enter, Escape and Tab can't be recorded there (they keep, cancel and move the focus): bind them in `keymap.json`.
Bindings with arguments (`{ "insert": … }`, `set_option`) are removed or reset there and changed in the file.

There's no EditorConfig support yet.
