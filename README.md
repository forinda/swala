<p align="center">
  <img src="assets/logo.svg" width="128" height="128" alt="swala logo: an impala's head with a lightning bolt for its blaze">
</p>

<h1 align="center">swala</h1>

<p align="center">A fast code editor in Zig, built from scratch on <a href="https://github.com/forinda/z-ui">zui</a>.</p>

*Swala* is Swahili for impala: quick on its feet, and gone before you blink. That's the goal for the editor.

> **Status: pre-alpha.** swala grew up inside [forinda/z-ui](https://github.com/forinda/z-ui), alongside the UI kit,
> and moved here with its history (forinda/z-ui#322).

## What it is

- **Fast everywhere**, not only while typing: files of any size open at once (mapped, never read whole), typing a
  character on a 1 GB file costs what it does on a 1 MB one, and every claim is measured (`zig build bench`).
- **From scratch:** its own window system code, renderer, font engine, text layout and regex engine, through zui.
  tree-sitter is the one third-party library, for syntax trees.
- **Built for agents and collaboration:** every action is a named command with JSON arguments, edits are operations
  with an author, the core runs headless, and `swala --remote` drives a running editor over a socket.
- Project search and replace across files, a command palette, multiple cursors, find with our own regex engine,
  syntax highlighting for JSON, Zig and Markdown, themes and keymaps as JSON files.

## Platforms

Linux (Wayland) today; Windows and macOS come with zui v1.0.

## Installing

Each [release](https://github.com/forinda/swala/releases) has static Linux builds for x86_64 and aarch64 (no
libraries needed, any distribution with a Wayland desktop), as an AppImage, a Debian package and an archive. The
examples are for x86_64 (for aarch64, write `aarch64` in its place, and `arm64` for `amd64`):

```sh
v=0.1.0  # the release you want (AppImages and .debs from the release after v0.1.0)
curl -fLO https://github.com/forinda/swala/releases/download/v$v/SHA256SUMS
```

### AppImage

One file to download and run (releases after v0.1.0):

```sh
curl -fLO https://github.com/forinda/swala/releases/download/v$v/swala-v$v-x86_64.AppImage
sha256sum --check --ignore-missing SHA256SUMS
chmod +x swala-v$v-x86_64.AppImage
./swala-v$v-x86_64.AppImage <file>
```

Without FUSE (some containers, minimal systems), run it unpacked: `./swala-v$v-x86_64.AppImage --appimage-extract-and-run <file>`.
It adds no launcher entry by itself, so desktops show its logo only once a tool such as Gear Lever or
AppImageLauncher integrates it; the `.deb`, or the archive's prefix installed (below), adds the entry.

### Debian and Ubuntu

Releases after v0.1.0 have a `.deb`; installing it puts swala on your `PATH`, in the app launcher with its logo:

```sh
curl -fLO https://github.com/forinda/swala/releases/download/v$v/swala_${v}_amd64.deb
sha256sum --check --ignore-missing SHA256SUMS
sudo apt install ./swala_${v}_amd64.deb
```

`sudo apt remove swala` removes it. There's no apt repository yet: a new version is installed the same way.

### Archive

```sh
curl -fLO https://github.com/forinda/swala/releases/download/v$v/swala-v$v-x86_64-linux.tar.gz
sha256sum --check --ignore-missing SHA256SUMS
tar -xzf swala-v$v-x86_64-linux.tar.gz
swala-v$v-x86_64-linux/bin/swala [file]
```

The archive is an install prefix: `bin/swala`, the desktop entry and icon, and the licenses of what's compiled in with it (tree-sitter, its
grammars and queries, Unicode and X11 data, the fonts, musl, Zig's runtime) in `share/licenses/swala/`. To install
it for yourself, with `~/.local/bin` on your `PATH`:

```sh
cp -r swala-v$v-x86_64-linux/bin swala-v$v-x86_64-linux/share ~/.local/
update-desktop-database ~/.local/share/applications
gtk-update-icon-cache -f -t ~/.local/share/icons/hicolor  # if the icon doesn't show; or log in again
```

That puts swala in your desktop's app launcher with its logo (`share/applications/io.github.forinda.swala.desktop`,
`share/icons/hicolor/scalable/apps/io.github.forinda.swala.svg`), and its windows show the logo in the task bar.
Started from the launcher with no file, swala opens an untitled document; Ctrl+S asks where to save it (the
desktop's save dialog, through xdg-desktop-portal). Opening several files from a file manager opens the first: swala
edits one file at a time for now, and says in the window which files it didn't open.

## The window

On GNOME, where apps draw their own window frame, swala's logo, menus, the window's title and the minimize,
maximize and close buttons share one row; drag its blank space to move the window, double-click it to maximize,
right-click it for the window menu. Where the desktop draws the frame (KDE), the menus are a row of their own under it.
Down the left edge, the activity bar's buttons open the Explorer, project Search and the Problems panel (the open ones
marked), and Settings at the bottom; hover one for its shortcut. Opening a folder shows the explorer, its name at
the top. Source Control (Ctrl+Shift+G, or its button in the activity bar, which counts the changed files) takes the explorer's place: the repository's changes under "Staged Changes" and "Changes", each with its letter (M modified, A added, D deleted, U untracked, C conflict) and folder; a file chosen opens. It's read again when it opens, after a save and when the window gets the focus back, never holding up a frame. Each file in the explorer has an icon for its kind (code, text, config, image, script, archive…), folders open or closed. F6 and Shift+F6 move between the explorer, the text, the open panels and the status bar; Escape in the
explorer goes back to the text. Along the bottom, the status bar shows the problems' count (click it for the panel) and, on the right, the
caret's line and column, the tab size, the line ending and the language. The title reads `● file — folder — swala` (the dot while the file has unsaved changes).

## Starting it

```sh
swala                 # the Welcome tab, no folder open
swala notes.md        # a file (several: the first, the rest named in the window)
swala ~/code/app      # a folder: the project (File › Open Folder… changes it while swala runs)
swala .               # the folder you're in, as the project
swala --version
```

Only a folder you name (or open with File › Open Folder…) is the project: project search, quick open and the explorer
work on it, and say so when there's none. The folder you start swala in isn't taken for one. With no arguments swala
shows the Welcome tab (Help › Welcome brings it back): New File, Open File…, Open Folder…, Go to File and the Command
Palette, then the folders and files you opened lately (the last 10, kept in `$XDG_STATE_HOME/swala/recent.txt`; one
that's gone is dropped). A file you open inside the folder open isn't listed: the folder is, as other editors list a
workspace and not its files; a file opened on its own, or from outside the folder, is. Tab moves through them and Enter opens one; a folder opens as the project. swala needs a Wayland desktop session; without one it says what's missing and exits (see
[Troubleshooting](#troubleshooting)).

## Using it

### Editing

- **Multiple cursors:** Ctrl+Alt+Up and Ctrl+Alt+Down add a cursor above or below, Alt+click adds one where you click,
  Escape goes back to one. Everything you type or delete happens at every cursor.
- **Find and replace:** Ctrl+F opens the find bar (the selection as its query), Ctrl+H with the replacement field.
  Match case, whole word and regex are toggles in the field (Alt+C, Alt+W, Alt+R). Enter and Shift+Enter (or F3,
  Shift+F3) go to the next and previous match, Alt+Enter selects every match, Ctrl+Alt+Enter replaces all. The count
  says "3 of 12"; on a big file it counts while the search runs.
- **Regular expressions** are swala's own, close to Rust's regex crate: classes `[a-z]`, `\d \w \s`, Unicode
  categories `\p{L}`, groups `(...)`, `(?:...)`, `(?<name>...)`, repetition `* + ? {n,m}` (lazy with `?`), anchors
  `^ $ \b`, flags `(?i)`, `(?m)`, `(?s)`, `(?x)`. No backreferences or lookaround: every search runs in linear time.
  Replacements take `$1`, `${name}`, `$0` (the whole match) and `$$` (a dollar sign).
- **Project search:** Ctrl+Shift+F searches every file in the project that `.gitignore`, `.ignore`,
  `.git/info/exclude` and your global ignore file don't exclude (git's `core.excludesFile`, else
  `$XDG_CONFIG_HOME/git/ignore`, or `~/.config/git/ignore` without it), as you type, with the same options and a file filter. Files `.gitattributes` marks
  `binary` or `-text` are skipped, and so are those it marks `linguist-generated` or `linguist-vendored`. Results are listed by file; Enter or a click opens one.
  Replace all changes every match, one undo step per file; a file changed since the search is left alone and
  counted. At most 10,000 matches are listed.
- **Undo and redo:** Ctrl+Z, Ctrl+Shift+Z or Ctrl+Y. Each edit command is one step.
- **The command palette:** Ctrl+Shift+P lists every command that needs no arguments by its title ("Select All
  Matches", with its shortcut), filtered as you type.

### Selection commands

Commands that work on every selection at once, from the palette or a key: select the matches of a regular expression
inside the selections (Ctrl+K S), split them at it (Ctrl+K Shift+S) or into lines (Shift+Alt+I), keep or drop those
that match (Ctrl+K K, Ctrl+K Shift+K), replace in them with `$1` groups (Ctrl+K R, with a count of what it would
replace), upper, lower and title case (Ctrl+K U, L, T), and trim, sort, unique, reverse, rotate, align and number
them. A single selection works on its lines. Those that need a pattern ask for it (empty: the find query); each says
what it did, and each is one undo step.

### Language servers

swala runs a language server for the files you open and shows what it says: errors and warnings underlined and in
the gutter (F8 and Shift+F8 go to the next and previous), go to definition (F12), what a name is when the pointer rests
on it (Ctrl+K Ctrl+I shows all of it at the caret), and the problems of every open file in a panel (Ctrl+Shift+M focuses it, Ctrl+J shows or hides the bottom panel). The panes along the bottom (a plugin's panel, Problems, Search) each have a
divider above them: drag it, or Tab to it and move it with the arrow keys (Home and End to the limits); their heights and
the explorer's width come back with the folder. `toggle_maximized_panel` gives the bottom panes the text's room, and back.
Zig files get `zls` when it is on your `PATH`; others are set in `config.json` (`language_servers`, below). A server
runs with your rights and may run the project's own code: `zls` builds the project's `build.zig` to find its
packages. In a folder you don't trust, set `"zig": null` first. A server that stops is started again after a few
seconds, up to five times in three minutes. At most 8 run at once.

#### Completion

Suggestions open under the caret as you type a word (from its second letter), after a character the server says asks
for them (`.` in most languages), or on Ctrl+Space. They come from the file's language server, or, with none, from
the words of the open files. Typing narrows them, Up and Down choose, Enter or Tab put one in (with any import the
server adds along with it: one undo takes both back), and Escape closes them; the chosen one's documentation shows
beside them. A snippet goes in with its placeholders' defaults and the caret where it says. `"completion": false`
in config.json turns the typing trigger off; Ctrl+Space still asks.

Servers start in your login shell's environment, as a terminal would give it: started from the desktop, swala asks
`$SHELL -l -i` for it once (in your home folder, with `SWALA_RESOLVING_ENVIRONMENT=1` set so your rc files can skip
slow setup), and in each folder you trust, so direnv, mise or asdf apply there. Servers wait until it comes; past 3
seconds the window says so, and past 10 swala gives up and says that too. Started from a terminal, swala keeps the
environment it was given (it already came through your shell), though trusted folders are still asked. `env` in
`config.json` adds or unsets variables on top, and a server's program is found on the `PATH` that results.

A server's `binary` says where its program is and how it runs, over what its `command` says:

```jsonc
"language_servers": {
  "rust": { "binary": { "path": "${userHome}/sdk/bin/rust-analyzer", "args": [], "env": { "RA_LOG": "info" } } },
  "zig": { "binary": { "path": "${workspaceFolder}/tools/zls" } }  // this folder's own zls
}
```

Set alone in a layer, `binary` is laid over the server a lower layer (or a plugin, or Zig's built-in zls) sets. The
program is, first to last: `binary.path` (a folder's own, once you trust it, then yours), the program found on the
`PATH` above, then a plugin's own copy; `ignore_system_path` skips the `PATH`. A `binary.path` that isn't a program is
said in the window and the server isn't started: no other program is tried in its place. `${env:NAME}`,
`${workspaceFolder}` and `${userHome}` are filled in in `path`, `args` and `env`'s values; a `null` in `env` unsets a
variable. The status bar names the open file's server: press it to see its program, whether it runs, where `binary`
was set and its variables.

### Syntax highlighting

JSON (`.json`, `.jsonc`), Zig (`.zig`, `.zon`) and Markdown (`.md`, `.markdown`, with code blocks colored in their
own language), through tree-sitter. A file's language comes from its extension, else its first line (`#!`, an
Emacs `-*- mode: x -*-` or a Vim `vim: ft=x` modeline), or from `file_types` in `config.json`. Files over 16 MB
(`SWALA_SYNTAX_MAX_MB`) and parses that take over 3 seconds (`SWALA_SYNTAX_BUDGET_MS`) are colored by a small lexer
instead. A grammar that crashed swala isn't run again until you delete its flag in `~/.local/state/swala`.

### Files

- **Saving:** Ctrl+S. An untitled document asks where, in the desktop's save dialog.
- **Changed on disk:** swala refuses to save over a file another program changed since you opened it, and says so.
- **`.gitattributes`:** a new line gets the file's `eol` (`lf` or `crlf`), else LF. A file marked `binary` or `-text`
  opens with a warning that editing it may damage it.
- **Large files** open at once, whatever their size: they're mapped, not read, and their lines counted in the
  background (until then the line numbers are hidden and scrolling is by estimate).
- **Closing with unsaved changes** asks "Save Changes?": Cancel keeps the window, Discard closes it, Save saves every
  changed file and then closes.
- **Tabs:** a file opened gets its tab right of the one shown. A file clicked in the explorer opens in the preview
  tab (its description says "Preview"), which the next file clicked there takes over, until you edit it, click it
  twice or open it with Enter. Closing the file shown shows the one you used before it. Ctrl+Tab goes back to the
  file used last; hold Ctrl and press Tab again to go further back, and let go to stay. Ctrl+Shift+T opens again the
  files you closed, the last first.

### Key bindings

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
| `Ctrl+Alt+Up`, `Ctrl+Alt+Down` | A cursor above or below (`add_cursor`) |
| `Ctrl+C`, `Ctrl+Insert` | Copy |
| `Ctrl+X`, `Shift+Delete` | Cut |
| `Ctrl+V`, `Shift+Insert` | Paste |
| `Ctrl+S` | Save (`save`) |
| `Ctrl+F`, `Ctrl+H` | The find bar, the replace bar |
| `F3`, `Shift+F3` | Next, previous match (`find_next`, `find_previous`) |
| `Ctrl+Shift+L` | Select every match (`select_all_matches`) |
| `Ctrl+Shift+P` | The command palette |
| `Ctrl+Shift+F` | Project search |
| `F8`, `Shift+F8` | Next, previous problem (`next_problem`, `previous_problem`) |
| `F12` | Go to definition (`go_to_definition`) |
| `Ctrl+K Ctrl+I` | What's at the caret (`show_hover`) |
| `Ctrl+Space` | Suggestions at the caret (`trigger_completion`) |
| `Ctrl+Shift+M` | Show the problems panel and focus it (`focus_problems`) |
| `Ctrl+J` | Show or hide the bottom panel: the problems (`toggle_panel`) |
| `Ctrl+Comma` | The Settings tab (`open_settings`) |
| `Ctrl+Tab` | The file used before the one shown; held, each Tab one further back (`switch_tab`) |
| `Ctrl+Shift+Tab` | The same from the other end: the file used longest ago (`switch_tab_back`) |
| `Ctrl+PageDown`, `Ctrl+PageUp` | The next or previous tab in the strip (`next_tab`, `previous_tab`) |
| `Ctrl+Shift+T` | Open again the file closed last (`reopen_closed_tab`) |
| `Ctrl+W` | Close the file shown, asking first when it has changes (`close_tab`) |
| `Ctrl+K Ctrl+W` | Close every tab of the editor group (`close_all_tabs`); a right click on a tab also offers Close Others and Close to the Right |
| `Ctrl+P` | Go to a file of the project by fuzzy name (`quick_open`) |
| `Ctrl+N` | An untitled file in a new tab (`new_file`) |
| `Ctrl+K Ctrl+O` | Open a folder as the project (`open_folder`) |
| `Ctrl+K Ctrl+T` | Pick a color theme, each previewed as it's highlighted (`select_theme`) |
| `Ctrl+B` | Show or hide the explorer, the project's folders and files (`toggle_explorer`) |
| `Alt+F5`, `Shift+Alt+F5` | The next, previous change against HEAD: the gutter's bars (`next_change`, `previous_change`) |
| `Ctrl+Backslash` | The shown file in a new editor group right of the active one, with its own tabs (`split_editor`) |
| `Ctrl+K V` | The shown Markdown file's preview beside it, following its scroll (`markdown_preview`) |
| `Ctrl+Shift+V` | The shown Markdown file's preview in its place, or the text again (`markdown_preview_toggle`) |
| `Ctrl+1`, `Ctrl+2`, `Ctrl+3`, `Ctrl+4` | The keys to the first to fourth editor group (`focus_group_1` to `focus_group_4`) |
| `Ctrl+Alt+Z` | The change against HEAD at the caret, or the diff view's or Review Changes' selected row, back to HEAD's lines, unsaved (`revert_change`) |
| `Ctrl+M` | Tab moves the focus between regions (as F6), shown in the status bar; again, it types a tab (`toggle_tab_moves_focus`) |
| `Shift+Alt+F1` | Accessibility help: the keys for regions, the palette and Tab's mode (`show_accessibility_help`) |
| `Ctrl+Equal`, `Ctrl+Minus`, `Ctrl+0` (and the keypad's `Ctrl+KpAdd`, `Ctrl+KpSubtract`, `Ctrl+Kp0`) | The text bigger, smaller, back to `font_size`: 10% steps from 50% to 300%, for this run; also Ctrl+wheel over the text (`zoom_in`, `zoom_out`, `zoom_reset`) |
| `Ctrl+Shift+Equal`, `Ctrl+Shift+Minus`, `Ctrl+Shift+0` | The whole window bigger, smaller, back to `window_zoom`: panels, popups and the settings window too, 10% steps from 50% to 300%, for this run (`window_zoom_in`, `window_zoom_out`, `window_zoom_reset`) |
| `Ctrl+Shift+E` | Show the explorer and focus it (`focus_explorer`) |
| `Ctrl+Shift+G` | Show or hide Source Control, what changed in the project's Git repository (`toggle_source_control`) |
| `Ctrl+O` | Open files through the desktop's file dialog, each in a tab (`open_file`) |
| `Ctrl+K S`, `Ctrl+K Shift+S` | Select matches, split at them (`select_matches`, `split_selections`) |
| `Shift+Alt+I` | One selection per line (`split_lines`) |
| `Ctrl+K K`, `Ctrl+K Shift+K` | Keep, drop the selections that match (`keep_matching`, `drop_matching`) |
| `Ctrl+K R` | Replace in the selections (`replace_in_selections`) |
| `Ctrl+K U`, `Ctrl+K L`, `Ctrl+K T` | Upper, lower, title case (`upper_case`, `lower_case`, `title_case`) |

In the find bar: `Enter`/`Shift+Enter` next and previous, `Alt+Enter` select all matches, `Ctrl+Alt+Enter` replace
all, `Alt+C`/`Alt+W`/`Alt+R` its options, `Escape` back to the text.

### Commands

Every action is a named command with JSON arguments: the palette runs those without required arguments, keys run any
(keymap.json), and other programs run them all (`swala --remote`, below). `swala --remote list_commands` prints each
with its description and a JSON Schema of its arguments.

| Command | Does |
|---|---|
| `move` | Move every caret by `motion` (left, right, word_left, word_right, up, down, line_start, line_end, doc_start, doc_end); `extend` selects |
| `insert` | Type `text` at every selection |
| `delete` | Delete the selection, else the character before each caret (`forward`: after) |
| `add_cursor`, `add_cursor_at` | A cursor below the last caret (`up`: above the first), or at byte offset `at` |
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
| `trim_selections`, `sort_selections`, `unique_selections`, `reverse_selections` | Trim, sort (`numeric`, `reverse`), deduplicate, reverse |
| `align_selections`, `rotate_selections`, `number_selections` | Align in a column, rotate the texts (`backward`), number (`start`, `step`, `width`) |
| `decorate`, `clear_decorations` | Underline or highlight byte ranges from a `source` (with a `message` and a `hint`), or drop them |
| `next_problem`, `previous_problem` | Select the next or previous error, warning or info |
| `save` | Save the file |
| `search_project`, `project_results`, `replace_project` | Search the project, read the results, replace them all |
| `list_plugins` | The plugins installed (and whether they're on) and those suggested this run |
| `go_to_definition`, `show_hover` | Ask the language server |
| `trigger_completion`, `complete`, `accept_completion` | Open suggestions at the caret, read the rows shown, put row `index` in |
| `toggle_problems`, `problems` | The problems panel; the problems as JSON |
| `open_diff` | The file's changes since HEAD in the text's place, inline or side by side (a change bar clicked, a file chosen in Source Control, too); Escape closes them, Enter on a line goes there |
| `revert_change` | The change against HEAD at the caret (in the diff view or Review Changes, the selected row's) back to HEAD's lines, unsaved; undo brings it back |
| `markdown_preview` | The shown Markdown file's preview in a new editor group right of the text: it follows the text's edits and scroll; a click on a block puts the caret on its line; links open (web and mail through the desktop, `#heading` scrolls, other paths open beside the document in swala); images only from local files beside the document, so nothing is fetched; HTML shown as text. In the palette as "Open Markdown Preview to the Side" |
| `markdown_preview_toggle` | The shown Markdown file's preview in the text's place, its tab named "Preview <file>", or the text again |
| `split_editor` | The shown file in a new editor group right of the active one, which gets the keys; closing a group's last tab closes it; at most 4 groups |
| `focus_group_1` … `focus_group_4` | The keys to that editor group, if there is one |
| `review_changes` | Every changed file's changes since HEAD in one list, a header per file: Enter on a line opens its file there, `revert_change` reverts a change in its file; Escape closes it |
| `next_change`, `previous_change`, `show_change` | The caret to the next or previous change against HEAD (wrapping); what the lines of the change at the caret were |
| `toggle_tab_moves_focus`, `show_accessibility_help` | Tab moves the focus between regions, or types a tab again; the keys a keyboard or screen reader user needs, said |
| `toggle_conceal` | the shown file's concealed values (a `.env` file's) shown, or hidden again |
| `zoom_in`, `zoom_out`, `zoom_reset` | The text a 10% step bigger or smaller (50% to 300%), or back to `font_size`; for this run, config.json unchanged |
| `window_zoom_in`, `window_zoom_out`, `window_zoom_reset` | The whole window a 10% step bigger or smaller (50% to 300%), or back to `window_zoom`; for this run, config.json unchanged |
| `toggle_panel`, `focus_problems`, `focus_explorer` | The bottom panel shown or hidden; the problems or the explorer shown and focused |
| `toggle_maximized_panel` | The bottom panes given the text's room, or giving it back (the problems opened when no pane is) |
| `open_settings` | The Settings tab, or its window when it was moved into one |
| `select_theme` | The color themes in the palette, the current one highlighted: each previewed as it's highlighted, Enter writes it to the user's config.json, Escape puts the one before back |
| `show_welcome` | The Welcome tab: ways to start, the folders and files opened lately |
| `next_tab`, `previous_tab` | The next or previous open file's tab, wrapping |
| `close_tab` | Close the file shown (with changes, the window asks first) |
| `close_other_tabs` | Close every tab of the editor group but the one shown |
| `close_tabs_to_right` | Close the tabs right of the one shown |
| `close_all_tabs` | Close every tab of the editor group |
| `switch_tab`, `switch_tab_back` | The file used before the one shown, or the one used longest ago |
| `reopen_closed_tab` | Open again the file whose tab was closed last |
| `new_file` | An untitled file in a new tab; saving it asks where |
| `open_folder` | Ask the desktop's folder dialog for a folder and make it the project: project search, quick open, the explorer and the language servers follow it; the old folder's tabs close first (Save Changes? for unsaved ones) |
| `toggle_explorer` | Show or hide the explorer: the project's folders and files as a tree (ignore rules apply); a file chosen opens in a tab |
| `toggle_source_control` | Show or hide the Source Control view: what changed in the project's Git repository, staged and not; a file chosen opens |
| `trust_folder` | Trust the folder open: its own settings that run programs (`.swala/config.json`'s `language_servers`, `plugins`, `env`; and the folder's own shell environment) apply, now and next time. Only from swala's window (palette, keys); agents are refused |
| `restrict_folder` | Take back the folder open's trust: its own settings that run programs are left out |
| `open_file` | The desktop's open dialog (xdg-desktop-portal); each file chosen opens in a tab |
| `quick_open` | The palette of the project's files (ignore rules apply), matched as typed; the one chosen opens in a tab |
| `set_option` | Set a setting while swala runs (`name`, `value`) |

## Configuring

### Settings

Ctrl+Comma (or Open Settings in the palette, or the gear in the activity bar) opens a Settings tab with the
settings most people change: tab width,
line numbers, the theme and whether it follows the desktop's light or dark style or stays one, and the font. Each
row says where its value comes from (built in, shipped with swala, set for this machine, or set by you); a value
of yours has a Reset row, which takes it out of your file so the one below shows again. The theme and font apply
the next time swala starts.

"Move into New Window" at the top moves the settings into a window of their own, and "Move into Main Window" there
brings them back as a tab. Closing that window (its close button, or the desktop's) closes the settings; Ctrl+Comma
opens the tab again. Ctrl+W, or the tab's ×, closes the tab.

#### A folder's own settings

A folder can carry settings of its own in `.swala/config.json`, read over yours while it's open (a row from it
says "Set by this folder"). Those that run programs, `language_servers`, `plugins` and `env`, are that folder's code
running on your machine: they apply only once you trust the folder, as VS Code's workspace trust does. Until then a
bar names them and offers Trust Folder; closing it leaves them off, and the bar asks again the next time the folder
opens. Trusted folders are kept in `~/.local/state/swala/trusted.txt` (`$XDG_STATE_HOME/swala`), one per line, and
a folder trusted trusts those inside it. The `trust_folder` and `restrict_folder` commands (the palette) change it.
The rest of a folder's settings (tab width, languages, file types, theme, font) apply either way.

A change is saved at once into your `config.json`: only that key, set where it is or added after the last one, so
your other settings and comments stay. A `config.json` of yours that can't be read is never written over: the
window says so and offers to open it.

### config.json

`~/.config/swala/config.json` (`$XDG_CONFIG_HOME/swala/config.json` when that's set). Every setting is optional;
comments and trailing commas are fine. swala watches the file and applies changes while it runs, the theme and font included; a mistake is
reported in the log by its file and place (`languages.markdown.tab_width`) and the value below it kept.

Settings come in layers, each setting taken from the most specific one that sets it:

1. built into swala;
2. shipped: `/usr/share/swala/config.json` (each `swala/` in `$XDG_DATA_DIRS`), every setting at its default, with
   a comment on each. An update of swala replaces it, so don't edit it: new defaults reach you this way;
3. the machine's: `/etc/xdg/swala/config.json` (each `swala/` in `$XDG_CONFIG_DIRS`), for distributions and
   admins;
4. yours: `~/.config/swala/config.json`, holding only what you changed.

`languages`, `file_types` and `language_servers` merge by their keys: your `"rust"` server replaces the shipped
one, and `null` turns one off. Removing your file, or a setting from it, brings back the one below. A file that
isn't JSON is left out whole, and the layers below it still apply.

```jsonc
{
  "font": "JetBrains Mono, monospace", // fonts in order, the bundled JetBrains Mono always last
  "theme": "dark",                     // dark, light, or a theme file's name
  "font_size": 14,                     // logical pixels, 6 to 72
  "window_zoom": 100,                  // the whole window, 50 to 300%
  "keymap_preset": "vscode",           // vscode, jetbrains or sublime
  "icon_set": "",                      // file icons: "" swala's, or a plugin's set
  "tab_width": 4,                      // 1 to 16
  "line_numbers": true,
  "hot_exit": true,
  "vim_mode": false,
  "completion": true,                  // suggestions as you type
  "conceal": true,                     // .env values as bullets until shown
  "languages": { "markdown": { "tab_width": 2 } },
  "file_types": { ".jsonl": "json", "Zonfile": "zig" },
  "language_servers": {                // by LSP language id
    "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] },
    "typescript": { "command": ["typescript-language-server", "--stdio"], "file_types": [".ts", ".tsx"] },
    "zig": null                        // no zls
  }
}
```

| Setting | Default | What |
|---|---|---|
| `font` | `"monospace"` | Font families in order, comma-separated (`SWALA_FONT` wins over it) |
| `theme` | `"default"` | a theme, drawn light or dark as your desktop's color scheme says: `default` (swala's pair: `vscode`, VS Code's Dark Modern and Light Modern colors, raised where they don't read at 4.5:1; swala isn't VS Code), `zui` (the toolkit's own pair, the default before 0.3.0), `dark` or `light` (always that one of `zui`), or a theme's `<name>` (one may inherit `vscode-dark` or `vscode-light`); `{ "light": "<name>", "dark": "<name>" }` picks one for each |
| `font_size` | `14` | The text's size in logical pixels, 6 to 72; Ctrl+= and Ctrl+- zoom it for the run |
| `window_zoom` | `100` | The whole window's zoom in percent, 50 to 300; Ctrl+Shift+= and Ctrl+Shift+- zoom it for the run |
| `icon_set` | `""` | File icons: `""` for swala's own, or a plugin's icon set, `"<plugin>:<set>"` or the set's name alone while one plugin has it ([Plugins](#plugins)); where the set has no icon for a file, swala's is drawn |
| `keymap_preset` | `"vscode"` | Which editor's keys swala starts from: `vscode`, `jetbrains` or `sublime` ([Keymap presets](#keymap-presets)); keymap.json goes over them |
| `tab_width` | `4` | Columns between tab stops, 1 to 16 |
| `line_numbers` | `true` | Line numbers in a gutter left of the text |
| `hot_exit` | `true` | Quitting asks nothing: unsaved changes and untitled files are kept (in swala's state folder, `backups/`) and come back with the folder's tabs next time; a file changed on disk since is flagged and not overwritten. `false` asks to save them instead |
| `vim_mode` | `false` | Vim's modal editing over the keymap preset ([Vim mode](#vim-mode)) |
| `completion` | `true` | Suggestions at the caret as you type ([Completion](#completion)) |
| `languages` | none | Per language (`json`, `zig`, `markdown`): its own `tab_width` |
| `file_types` | none | A file name's extension (with its dot) or whole name → a language |
| `language_servers` | `zls` for Zig, when on `PATH` | By [language id](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocumentItem): `command` (the program and its arguments), `file_types` and `settings` (sent to it as `initializationOptions`), `binary` (its program: `path`, `args`, `env`, `ignore_system_path`; [above](#language-servers)); `null` turns one off; a string picks a plugin's server (`"rust": "rust:rust-analyzer"`) |
| `plugins` | `{ "disabled": [], "sources": [...] }` | `disabled`: plugins turned off by id, still installed; `sources`: the indexes plugins are installed from; `suggest`: false stops suggestions ([Plugins](#plugins)) |
| `env` | none | Variables for the programs swala starts (language servers), over your login shell's: `{ "RUST_LOG": "info" }`; `null` unsets one. In a folder's own settings, only once you trust it |

`font_size`, `tab_width`, `line_numbers`, `hot_exit`, `vim_mode` and `completion` can also be set from a key or a script with `set_option`.

### Plugins

A plugin is a folder holding a `plugin.json`, named for its id: `~/.local/share/swala/plugins/<id>/`
(`$XDG_DATA_HOME/swala/plugins/` when that's set), or a distribution's in `swala/plugins/` in each of
`$XDG_DATA_DIRS`; the same id in both, yours is used. Install them from the Plugins page ([Installing
plugins](#installing-plugins)), or add the folder yourself and start swala again. A plugin brings language servers, grammars, file types, themes and icon
sets for now (formatters and linters come later):

```jsonc
{
  "schema": 1,
  "id": "rust",                        // the folder's name: a-z, 0-9 and -
  "name": "Rust",
  "version": "1.2.0",
  "authors": ["Ada Lovelace <ada@example.org>"],
  "tags": ["rust", "language-server"],
  "swala": ">=0.3.0",                  // the swala versions it works with
  "contributes": {
    "file_types": { ".ron": "json" },
    "language_servers": [
      { "name": "rust-analyzer", "language": "rust", "file_types": [".rs"],
        "command": ["rust-analyzer"],  // on PATH, or "bin/<name>" in the plugin's folder
        "install_hint": "rustup component add rust-analyzer", // said once when it isn't there
        "settings": { "checkOnSave": true } }
    ],
    "themes": [
      { "name": "ocean", "title": "Ocean",      // "theme": "rust:ocean"
        "light": "themes/ocean-light.json", "dark": "themes/ocean-dark.json" } // both, in the plugin's folder
    ],
    "icon_sets": [
      { "name": "seti", "title": "Seti",          // "icon_set": "rust:seti"
        "set": "icons/seti.json",                 // an Iconify JSON set in the plugin's folder
        "files": { "types": { ".rs": "rust" }, "names": { "Cargo.toml": "cargo" },
                   "folders": { "src": "folder-src" }, "file": "file", "folder": "folder" } }
    ],
    "grammars": [
      { "name": "rust", "names": ["rs"], "file_types": [".rs"], "files": [],
        "symbol": "tree_sitter_rust",           // the default: tree_sitter_<name>, - as _
        "highlights": "queries/highlights.scm", // in the plugin's folder
        "injections": "queries/injections.scm", // optional
        "later_wins": true,                     // nvim-treesitter's queries: the last pattern wins
        "lexer": { "line_comments": ["//"], "quotes": ["\"", "'"], "numbers": true } },
      { "name": "dotenv", "file_types": [".env"], "files": [".env", ".env.*"],  // a name and a *: a prefix
        "lexer": { "line_comments": ["#"], "quotes": ["\"", "'"], "interpolate": ["\""], // $VAR in "…"
                   "keywords": ["export"], "key_value": "=", "variables": "$",
                   "conceal": "values" } }  // lexer rules alone; values hidden until shown
    ]
  }
}
```

A grammar is a [tree-sitter](https://tree-sitter.github.io/) parser compiled as a shared library, at
`grammars/<name>/<arch>-<os>.so` in the plugin's folder (`x86_64-linux.so`, `aarch64-linux.so`; `.dylib` and `.dll`
elsewhere), with its queries. swala comes with JSON, Zig and Markdown; other languages are grammar plugins, so swala
stays small and only the languages you use are loaded: a grammar is loaded the first time a file in its language
opens, and Markdown fences and other languages' injections find it by name. One that won't load (a missing library,
a missing symbol, an ABI the runtime doesn't take), or whose highlights query doesn't compile, is colored by its
`lexer` rules instead, and the log says why; so is one that crashed swala last time. A grammar with a language's
name swala or an earlier plugin has already is left out. Grammars are native code running inside swala: only
plugins in the folders above are loaded, never a project's own. A grammar with `lexer` rules and no `highlights`
(`.env`'s) has no library: its files are colored by those rules alone.

`"conceal": "values"` (with `key_value`) hides each key's value, from after the sign to a comment or the line's end,
as bullets, a bullet a column; the lines with a caret show theirs, so you can edit them. Copying copies the real text.
The eye in the status bar ("Show Values", a toggle button for screen readers) or Toggle Concealed Values in the
palette (`toggle_conceal`) shows a file's values until you hide them again; `conceal` false in config.json shows them everywhere.
Concealing keeps values off the screen (screen shares, someone looking over your shoulder); the file itself is as it
was.

`swala --plugin check <folder>...` checks plugins as swala reads them and as the
[plugins repo](https://github.com/forinda/swala-plugins) takes them: every problem is printed with its place and the
exit status is 1 on any. Beyond the manifest, it wants `authors` and `tags`, a grammar library for each target the
repo builds (`x86_64-linux`, `aarch64-linux`), the one for this system loading, and the queries compiling. A
grammar's `source` (`{ "repository": "https://…", "rev": "<40 hex>", "path": "src" }`) is what the repo builds it
from. Loading a grammar runs its code: check only plugins you would install.

Plugins sit between the machine's settings and yours: a plugin's server replaces the shipped or machine one for its
language, and yours replaces the plugin's. Two plugins with a server for one language: the first by id is used, and
the log says how to pick the other by its full name, `<plugin>:<server>`:
`"language_servers": { "rust": "other-rust:ra" }`. `"plugins": { "disabled": ["rust"] }` turns a plugin off
without removing it. A plugin whose manifest is wrong, or whose `swala` range leaves this version out, is left out
and the log says why; the plugins in use are logged at the start.

#### Installing plugins

Settings (`Ctrl+,`) › **Plugins** is swala's plugin marketplace:

- **Browse** lists what the indexes offer that isn't installed. The search field matches name, id, tags, kind
  (what `contributes` has: `grammars`, `language_servers`, `themes`, `icon_sets`, `wasm`) and language, fuzzily. Each row says what the plugin
  brings; pressing it installs it.
- **Installed** has a row per plugin: its version, who made it, what it brings. Opened, it has a switch (on or off,
  `plugins.disabled`), Update when the index has a newer version, and Remove for your own plugins (a distribution's
  can only be turned off).

An install takes effect at once: no restart. The archive's SHA-256 is checked against the index before anything is
written, it is unpacked into a hidden folder, its manifest read as swala reads it, and only then moved into
`~/.local/share/swala/plugins/<id>/`; an interrupted install leaves nothing behind. Paths outside the plugin's folder
and links in an archive are refused.

From a terminal: `swala --plugin install <id>`, `swala --plugin update <id>`, `swala --plugin remove <id>`,
`swala --plugin list`.

The index is `plugins.sources` in config.json, the [plugins repo](https://github.com/forinda/swala-plugins)'s by
default, fetched over HTTPS at most once a day and kept in `~/.cache/swala/plugins/index.json`. Add your own index
(`https` only) to `sources`; a plugin whose id the plugins repo also has comes from the plugins repo. Plugins from any
other source are marked "Not reviewed: from <host>" and install only once you confirm. A plugin's grammars and
code run inside swala: install only plugins you trust. Agents and remote clients can list plugins, never install
them.

#### Suggestions

When a file is shown that swala can't color, or whose language has no server, swala suggests the plugin that would,
from the plugins index (`index.json` of the [plugins repo](https://github.com/forinda/swala-plugins)'s releases),
read from `~/.cache/swala/plugins/index.json` (`$XDG_CACHE_HOME/swala/...`) and never fetched for this. The first
plugin by id whose `file_types` or `files` match the file (or whose `languages` name its language), that fits this
swala and isn't installed or turned off, shows in a bar over the editor: Download opens its archive, to unpack into
the plugins folder (Install, where the Plugins page can, installs it as above); Don't Suggest keeps it from being suggested again (`~/.local/state/swala/plugin-suggestions`);
closing it is "not now". A plugin is suggested at most once a run, one at a time. `"plugins": { "suggest": false }`
turns suggestions off. `list_plugins` tells agents what's installed and suggested; they can't install plugins.

### Themes

A theme has a light and a dark variant, and swala draws the one your desktop's color scheme asks for, switching as
it changes (dark when the desktop has no preference). Its files are JSON, `<name>-light.json` and `<name>-dark.json`
in `~/.config/swala/themes/`, picked with `"theme": "<name>"`; one `<name>.json` serves both (swala says so once).
Themes are also read from `themes/` beside the shipped and the machine's `config.json` (`/usr/share/swala/themes/`,
`/etc/xdg/swala/themes/`); a file of yours with the same name replaces theirs. Both variants' colors are checked
for contrast (4.5:1 for code, WCAG 1.4.3), each named in the warning.

Plugins bring themes too (`contributes.themes`). `"theme": "<plugin>:<name>"` names one in full; `"<name>"` alone
works while only one source has it: your own `themes/` first, then the plugins turned on, then the machine's and
the shipped ones. A plugin's theme inherits only `dark`, `light`, `vscode-dark`, `vscode-light` or a file in its own
folder, and one without both variants is left out. If its plugin is removed or turned off, the default theme is
drawn, said once, until it's back; the settings window shows it as missing, with Reset. The window lists themes by
their `"title"` and `"author"` (optional in any theme file) and plugins' with the plugin that brings them. Ctrl+K Ctrl+T
(`select_theme`, View › Color Theme…) lists the same themes in the palette: each one is previewed as it's highlighted,
Enter writes it to your config.json (comments kept, the style kept), Escape puts the one before back.

An icon set gives files their icons in the tabs, the explorer, source control, project search and the problems
panel: a file's whole name
first, then its type (the longest, `.d.ts` before `.ts`), then the set's default; a folder's name, then its
default. Icons take the theme's text color unless the set gives them colors of their own, and screen readers read
the file's name. The set is untrusted: read once (at most 8 MiB), each icon loaded the first time a file needs it
and kept; one that won't load (text, masks, filters and other things zui doesn't draw) is warned about once and
swala's icon drawn in its place. Pick a set with `icon_set` or in the settings window (Appearance › File icons).

A theme file starts from `dark` or `light` and changes what it names: the window's colors and a style per capture
name (the names grammars give code, most general first: `keyword.control.import` falls back to `keyword`).
`"variant": "light"` or `"dark"` says which of a pair it is; left out, it's what it inherits.

```jsonc
{
  "inherits": "dark",
  "palette": { "pink": "#f5c2e7" },
  "ui": { "background": "#11111b", "accent": "pink" },
  "syntax": {
    "keyword": "pink",
    "comment": { "italic": false },
    "keyword.control.import": { "color": "#cba6f7", "bold": true }
  }
}
```

A syntax color that reads at less than 4.5:1 on the theme's background is logged when the theme loads, with its
name and ratio. With the desktop's high contrast on, every syntax color is raised to 7:1, keeping its hue, as the
window's own colors are; switching back gives the theme's colors again.

### Keymap presets

`keymap_preset` in config.json (or Keymap in the settings window) picks which editor's keys swala starts from, as Zed's
base keymaps do; it applies at once, and keymap.json goes over it. `vscode` is the [Key bindings](#key-bindings) above.
The others change only keys of actions swala has, from each editor's Linux keymap; every other key stays VS Code's:

| Action | `jetbrains` | `sublime` |
|---|---|---|
| Command palette | `Ctrl+Shift+A` (not `Ctrl+Shift+P`) | |
| Quick open | `Ctrl+Shift+N` (not `Ctrl+P`); `Ctrl+E` the file used before | |
| Go to definition | `Ctrl+B` (not `F12`) | |
| Explorer | `Alt+1` (not `Ctrl+B`) | `Ctrl+K Ctrl+B` (not `Ctrl+B`) |
| Problems | `Alt+6`; next, previous `F2`, `Shift+F2` (not `F8`) | next, previous `F4`, `Shift+F4` (not `F8`) |
| Settings | `Ctrl+Alt+S` (not `Ctrl+Comma`) | |
| What's at the caret | `Ctrl+Q` (not `Ctrl+K Ctrl+I`) | |
| Replace | `Ctrl+R` (not `Ctrl+H`) | |
| Close tab | `Ctrl+F4` (not `Ctrl+W`) | |
| Next, previous tab | `Alt+Right`, `Alt+Left` (not `Ctrl+PageDown`, `Ctrl+PageUp`) | |
| Redo | `Ctrl+Shift+Z` only (not `Ctrl+Y`) | |
| Select all matches | | `Alt+F3` (not `Ctrl+Shift+L`) |
| Split into lines | | `Ctrl+Shift+L` (not `Shift+Alt+I`) |
| Add a cursor above, below | | `Alt+Shift+Up`, `Alt+Shift+Down` (not `Ctrl+Alt+Up`, `Ctrl+Alt+Down`) |

### Vim mode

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

### keymap.json

`~/.config/swala/keymap.json` binds keys over the preset's, and is watched as `config.json` is. It layers as
`config.json` does (`keymap.json` in the same folders), each binding from the most specific file, `null` unbinding
one from below. A key is strokes
joined by `+` (`ctrl`, `shift`, `alt`, `super`), a chord strokes separated by a space. The value is a command with
its arguments, one of `save`, `copy`, `cut`, `paste`, `open_find`, `open_replace`, `open_palette`,
`open_project_search`, `go_to_definition`, `show_hover`, `toggle_problems`, `toggle_panel`, `toggle_maximized_panel`, `focus_problems`, `focus_explorer`, `zoom_in`, `zoom_out`, `zoom_reset`, `window_zoom_in`, `window_zoom_out`, `window_zoom_reset`, `next_change`, `previous_change`, `show_change`, `open_diff`, `revert_change`, `review_changes`, `split_editor`, `markdown_preview`, `markdown_preview_toggle`, `trigger_completion`, `focus_group_1`, `focus_group_2`, `focus_group_3`, `focus_group_4`, `toggle_tab_moves_focus`, `toggle_conceal`, `show_accessibility_help`, `open_settings`, `select_theme`, `next_tab`, `previous_tab`, `close_tab`, `close_other_tabs`, `close_tabs_to_right`, `close_all_tabs`, `switch_tab`, `switch_tab_back`, `reopen_closed_tab`, `quick_open`, `new_file`, `open_file`, `open_folder`, `toggle_explorer`, `toggle_source_control`, `trust_folder`, `restrict_folder`, `show_welcome`, or `null` to unbind:

```jsonc
{
  "ctrl+d": { "add_cursor": {} },
  "ctrl+shift+s": "save",
  "ctrl+k ctrl+l": { "set_option": { "name": "line_numbers", "value": false } },
  "ctrl+y": null
}
```

Bad keys, unknown commands and wrong arguments are reported in the log and left out; so is a binding that can never
run (`ctrl+k` alone with `ctrl+k ctrl+c` bound).

There's no EditorConfig support yet.

### Environment variables

| Variable | What |
|---|---|
| `SWALA_FONT` | Fonts, as `font` in `config.json` (wins over it) |
| `SWALA_FONT_DISCOVERY` | `off`: don't scan the system's fonts (the bundled ones only) |
| `SWALA_LOG` | What the log shows: a level for everything (`debug`), per part (`wayland:debug,font:info`) or both (`warn,font:debug`). Levels `off`, `error`, `warn`, `info`, `debug`; default `warn` (`info` in debug builds) |
| `SWALA_LOG_FILE` | Write the log here instead of to stderr (replaced each run) |
| `SWALA_SOCKET` | The `--remote` socket (default `$XDG_RUNTIME_DIR/swala.sock`) |
| `SWALA_SYNTAX_MAX_MB` | Files over this many MB (16) are colored by the lexer, not tree-sitter |
| `SWALA_SYNTAX_BUDGET_MS` | Parses over this many ms (3000) give way to the lexer |
| `SWALA_STARTUP_EXIT` | `1`: exit once the first frame is shown (for timing a start) |
| `SWALA_RESOLVING_ENVIRONMENT` | Set to `1` while swala asks your login shell for its environment, so rc files can skip slow setup (and a swala started from one doesn't ask again) |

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
`author` (a number: an agent's edits are its own, undone separately from yours). Any program can speak it.

## Building from source

Zig 0.17, nothing else: no system libraries. zui comes as a package, pinned to a release in `build.zig.zon`, and
`zig build` fetches it.

```sh
git clone https://github.com/forinda/swala
cd swala
zig build run -- [file]                                  # a debug build
zig build -Doptimize=ReleaseSafe --prefix ~/.local       # install for yourself: bin, desktop entry, icon, licenses
zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-musl  # a static aarch64 build, from any machine
zig build test                                           # every test
zig build bench                                          # the benchmarks (a release build); --check src/bench/budgets.zon
zig build -Ddebug-server run                             # with zui's debug server (screenshots, the widget tree, input)
zig build --fork=../z-ui run                             # against a local zui checkout instead of the pinned release
```

The releases are built as `zig build -Doptimize=ReleaseSafe -Dtarget=<arch>-linux-musl`: static, so they run on any
distribution.

### Testing on Windows

Without Windows, `zig build test -Dtarget=x86_64-windows` compiles the tests for it (errors other than "unable to
spawn" are real), and CI's `windows-latest` job runs them on every pull request.

With a Windows VM you can reach over SSH, run them there yourself. A [dockur/windows](https://github.com/dockur/windows)
container works well on Linux: real Windows under KVM, its SSH on `localhost:2222`. Once, in the VM:

- Install Zig 0.17 and Git.
- Put your public key in `C:\ProgramData\ssh\administrators_authorized_keys` (only Administrators and SYSTEM may
  access it, or Windows' OpenSSH ignores it).
- Make PowerShell the SSH shell (Windows' OpenSSH starts `cmd.exe` by default), in an administrator PowerShell:
  `New-ItemProperty -Path HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -Value C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -PropertyType String -Force`

Windows has no rsync, so push your branch and have the VM fetch it, from your fork or from `forinda/swala`:

```sh
ssh -p 2222 dev@localhost 'if (!(Test-Path C:\src\swala)) { git clone -q https://github.com/forinda/swala.git C:\src\swala }; cd C:\src\swala; git fetch -q https://github.com/<you>/swala.git <branch>; git checkout -q -B <branch> FETCH_HEAD; git clean -fdq; zig build test; "rc=$LASTEXITCODE"'
```

`git clean` removes files a failed run left (a golden image written by its first run), so each run tests the commit
fetched, as CI's fresh clone does; ignored caches stay. `rc=0` and nothing else is a pass. Pass the command to `ssh`
as one string, not through a shell variable holding `ssh ...` (zsh doesn't split it).

## Troubleshooting

- **"XDG_RUNTIME_DIR is not set" or "WAYLAND_DISPLAY is not set"**: there's no Wayland session where you ran it (SSH,
  a TTY, a container, an X11 session). Run it in your desktop session. The second line of each message says what to
  do.
- **"there is no Wayland socket at ..." or "nothing answers at the Wayland socket ..."**: `WAYLAND_DISPLAY` names a
  socket no compositor runs at (one that stopped, another session's). Set it to your session's socket (in
  `$XDG_RUNTIME_DIR`, `wayland-0` for most), or restart your session.
- **The launcher doesn't find it** after installing the archive into `~/.local`: `~/.local/bin` has to be on your
  desktop session's `PATH`. Debian's and Ubuntu's `~/.profile` add it at login once it exists; elsewhere add it there.
- **Fonts:** swala uses the fonts `font` (or `SWALA_FONT`) names, `monospace` by default (the system's), then its
  bundled JetBrains Mono. A font it can't read is named in the log.
- **Logs** go to stderr, or to `SWALA_LOG_FILE`. `SWALA_LOG=debug` shows everything.
- **No syntax colors for a language:** a grammar that crashed swala is turned off; delete its flag in
  `~/.local/state/swala` to try it again.

## Releases

Versions follow semver: before 1.0, a breaking change bumps the minor version. Each release ships static Linux builds
for x86_64 and aarch64 as an AppImage, a `.deb` and an archive, with `SHA256SUMS`; the zui release it's built on is the one
`build.zig.zon` pins at its tag. What changed is in [CHANGELOG.md](CHANGELOG.md). How a release is made:
[docs/releasing.md](docs/releasing.md).

## License

[MIT](LICENSE). Releases up to v0.1.0 are under MPL-2.0. What swala compiles in keeps its own license (`vendor/`, `licenses/`).
