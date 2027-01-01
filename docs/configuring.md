# Configuring

## Settings

Ctrl+Comma (or Open Settings in the palette, or the gear in the activity bar) opens a Settings tab with the
settings most people change: tab width,
line numbers, the theme and whether it follows the desktop's light or dark style or stays one, and the fonts. The
rows are flat, a faint line between them, under each section's name. Under each row's title it says where its
value comes from (built in, shipped with swala, set for this machine, or set by you) and its key in config.json
("Set by you · tab_width"); a value of yours has a Reset row, which takes it out of your file so the one below
shows again. The theme and fonts apply at once. Open config.json at the top opens your own file (made, as `{}`,
when you have none yet), never the shipped or the machine's.

A sidebar on the left lists the sections: Editor, Appearance, Font, Terminal, then Plugins with each plugin that has
settings under it, its icon before its name. A plugin's page starts with its icon, name, version and publisher, and
Show details opens its details tab. Picking a section scrolls the page to it, and the sidebar follows as you scroll; Up and Down in it
move between sections. The search above both finds settings by their title or their key in config.json (`tab_width`,
`terminal.font`), plugins' too: only the rows that match show, the sidebar keeps the sections that have any, each
with how many, and the count is said above the rows. In a narrow window the sidebar folds into a Section list above
the rows.

The Editor font and Fallback font rows pick from the fonts installed: type to search, Enter to pick (a family that isn't installed can be
typed too, and its row says so). "Show only monospaced fonts", on by default, keeps proportional families out of
the Editor font list. The Fallback font draws the characters the font lacks (CJK, Greek, symbols); any family, or None.
They write `"font": "<font>, <fallback>"`; families past the second, written by hand, are kept. A preview of code
in the font shows under the rows. While `$SWALA_FONT` is set, the Editor font row says so and the font written waits for a
run without it.

"Move into New Window" at the top moves the settings into a window of their own, and "Move into Main Window" there
brings them back as a tab. Closing that window (its close button, or the desktop's) closes the settings; Ctrl+Comma
opens the tab again. Ctrl+W, or the tab's ×, closes the tab.

### A folder's own settings

A folder can carry settings of its own in `.swala/config.json`, read over yours while it's open (a row from it
says "Set by this folder"). Those that run programs, `language_servers`, `plugins`, `env`, `terminal.profiles`, `terminal.default_profile`, `runners` and plugins' own settings
(dotted keys like `python.pythonPath`, which a server may run), are that folder's code
running on your machine: they apply only once you trust the folder, as VS Code's workspace trust does
(`plugins.enabled` and `plugins.disabled` never come from a folder, trusted or not: which plugins run is yours to say). Until then a
bar names them and offers Trust Folder; closing it leaves them off, and the bar asks again the next time the folder
opens. Trusted folders are kept in `~/.local/state/swala/trusted.txt` (`$XDG_STATE_HOME/swala`), one per line, and
a folder trusted trusts those inside it. The `trust_folder` and `restrict_folder` commands (the palette) change it.
The rest of a folder's settings (tab width, languages, file types, theme, font) apply either way.

With a folder open the settings have two tabs, User and Folder. User shows and changes your own settings, a row the
folder sets too noting "this folder sets its own". Folder shows what's in force in that folder: "Set by this folder"
for its own settings, "Inherited: set by you" (or built in, shipped) for the rest. Its changes and Reset go to the
folder's `.swala/config.json`, made when first needed; a `.swala` that's a link isn't written through. While the
folder isn't trusted, the settings that run programs are off on its tab, each saying why. The folder's
`.swala/config.json` is watched as your own is: an edit applies within a second, and one that doesn't read keeps the
settings in use and says why.

A change is saved at once into the tab's `config.json`: only that key, set where it is or added after the last one,
so the other settings and comments stay. A `config.json` that can't be read is never written over: the window says
so and offers to open it.

### Snippets

Snippets are VS Code's snippet files, read from a `snippets/` folder in each settings folder: yours
(`~/.config/swala/snippets/`), a trusted folder's (`.swala/snippets/`), the machine's and a distribution's, and from
plugins. `<language>.json` holds one language's snippets (`zig.json`, by swala's language names); `global.json` and any
`*.code-snippets` file hold snippets for every language, or for those an entry's `scope` names (`"scope": "python,zig"`).

```jsonc
// ~/.config/swala/snippets/zig.json
{
  "Test": {
    "prefix": "test",                       // a string or a list; typed, it's a suggestion
    "body": ["test \"${1:name}\" {", "\t$0", "}"], // a string or a list of lines
    "description": "A test block"
  }
}
```

A body has tab stops `$1`, `$2`…, `$0` the end (the end when it has none); `${1:default}` (nested, a default can hold
other stops), `${1|one,two|}` (its first choice), and the same number twice is filled in together. Variables:
`$TM_SELECTED_TEXT`, `$TM_FILENAME`, `$TM_FILENAME_BASE`, `$TM_LINE_NUMBER`, `$TM_LINE_INDEX`, `$CLIPBOARD`,
`$CURRENT_YEAR`, `$CURRENT_YEAR_SHORT`, `$CURRENT_MONTH`, `$CURRENT_DATE`, `$CURRENT_HOUR`, `$CURRENT_MINUTE`,
`$CURRENT_SECOND`; `${NAME:default}` when it's empty; one swala doesn't know is its name. `\$`, `\}` and `\\` are
the characters themselves. A transform (`${TM_FILENAME/(.*)/${1:/upcase}/}`) is read and its value put in
unchanged, and a choice puts in its first option.

A snippet's prefix shows among the suggestions as you type, and Insert Snippet… in the palette lists them all. Once one
is in, Tab and Shift+Tab move between its tab stops, typing in a stop types in every place it's used, and the last stop,
Escape, an undo or moving the caret out of it stops filling it in. Of two snippets with one name in one language, the
first read is kept: the folder's, then yours, then plugins', then the machine's and a distribution's. An untrusted
folder's snippets aren't read. A file that isn't JSON, or an entry that doesn't read (a body that doesn't parse, a
prefix with spaces), is left out and said in the log. Changes are read within a second. A body's tab is put in as a tab and
a variable's value as it is, its lines not indented again. A snippet using `$CLIPBOARD` waits up to a second for the
clipboard, then uses its default; it isn't put in when the text or the caret moved meanwhile. A snippet writes at most
1 MiB a place.

### Launch configurations

A folder's debug configurations are in `.swala/launch.json`, as VS Code's `launch.json` (Open launch.json in the
palette makes one):

```jsonc [.swala/launch.json]
{
  "version": "0.2.0",
  "configurations": [
    { "name": "Run tests", "type": "lldb-dap", "request": "launch",   // request: launch or attach
      "program": "${workspaceFolder}/zig-out/bin/test", "args": [], "cwd": "${workspaceFolder}" },
    { "name": "Attach", "type": "debugpy", "request": "attach",
      "debugServer": 5678 }                                             // an adapter already listening on 127.0.0.1
  ]
}
```

`name`, `type` (a debugger a plugin brings, [Plugins](plugins.md)) and `request` are needed; every other key is the
debugger's own and is sent to it as written, each string's variables filled in: `${workspaceFolder}`,
`${workspaceFolderBasename}`, `${file}`, `${fileBasename}`, `${fileBasenameNoExtension}`, `${fileDirname}`,
`${fileExtname}`, `${relativeFile}`, `${relativeFileDirname}`, `${lineNumber}`, `${selectedText}`, `${pathSeparator}`,
`${userHome}` and `${env:NAME}`. A configuration using another (`${input:…}`, `${command:pickProcess}`) is refused,
naming it; `compounds`, `inputs`, `preLaunchTask` and `postDebugTask` are passed over for now. The file is read when
it's used, at most 1 MiB; one that isn't JSON is refused with its line and column, a configuration that isn't one is
left out. A folder's configurations name programs to run: they start only once you trust the folder (listed meanwhile
as "Needs a trusted folder"). A plugin's own configurations (Debug the file) start either way.

### JSON schemas

With the json plugin's server installed ([Plugins › Language plugins](plugins.md#language-plugins)), a
`.json` or `.jsonc` file is checked against its schema, and its completion and hover come from it. The schema is the
file's own `$schema`, else the `json.schemas` entries whose globs match the file:

```jsonc
"json.schemas": {
  "*.app.json": "https://example.com/app.schema.json",   // a glob without / matches the name anywhere
  "config/settings.json": "file:///home/me/code/app/schemas/settings.json"
}
```

swala's own files have swala's schemas when they don't name one: `config.json` (every setting, its description and
default), `keymap.json` (every command a key can run), a plugin's `plugin.json`, `.swala/launch.json` and theme files.

swala fetches every schema the server needs; the server fetches none itself:

- `https:` and `http:` only in a trusted folder: opening a file whose `$schema` names a URL would otherwise make swala
  reach any address. In a folder not trusted, the file's `$schema` shows the error "Remote schemas are fetched only in
  a trusted folder" in the Problems panel; trusting the folder fetches it. A trusted folder's files can reach
  addresses on your network, as its language servers can.
- Not while a file from outside the folder is open on the JSON server: the server doesn't say which file asked, and
  that file has no trust of its own.
- At most 8 MiB, 15 s to connect, a minute in all; redirects followed at most 5 times, never from `https:` to `http:`. A failure is
  said at the file's `$schema` in the Problems panel ("Fetching the schema failed: HTTP 404").
- Kept a day in `~/.cache/swala/schemas/` (`$XDG_CACHE_HOME/swala/schemas`), at most 256; an older copy is still
  used when fetching it again fails.
- `file:` only inside the folder open or a plugins folder, links resolved first.

## config.json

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

```jsonc [~/.config/swala/config.json]
{
  "font": "JetBrains Mono, monospace", // fonts in order, then the bundled JetBrains Mono, then system fallbacks
  "theme": "dark",                     // dark, light, or a theme file's name
  "font_size": 14,                     // logical pixels, 6 to 72
  "ui_font": null,                     // the interface's; null: the bundled Inter
  "ui_font_size": null,                // null: 14
  "terminal.font": null,               // the terminal's; null: the editor's
  "terminal.font_size": null,
  "terminal.line_height": null,        // null: the editor's
  "terminal.profiles": { "fish": { "path": "fish", "args": ["-l"] } },
  "terminal.default_profile": "fish",  // null: $SHELL (Windows: PowerShell, else Windows PowerShell, else Command Prompt)
  "window_zoom": 100,                  // the whole window, 50 to 300%
  "keymap_preset": "vscode",           // vscode, jetbrains or sublime
  "pipe": "off",                       // pipe_selections: off, user, or agents too
  "icon_set": "",                      // file icons: "" swala's, or a plugin's set
  "tab_width": 4,                      // 1 to 16
  "line_height": 1,                    // a multiple of the font's height, 1 to 3
  "line_numbers": true,
  "hot_exit": true,
  "save.auto": "off",                  // or after_delay, on_focus_change, on_window_change
  "save.auto_delay_ms": 1000,          // after_delay's wait, 100 to 60000
  "vim_mode": false,
  "completion": true,                  // suggestions as you type
  "conceal": true,                     // .env values as bullets until shown
  "inlay_hints": true,                 // language servers' type and parameter hints
  "code_lens": true,                   // language servers' lenses above lines (Run, 3 references)
  "inline_blame": true,                // the caret's line's last commit at its end and in the status bar
  "git_code_lens": false,              // above each symbol its latest change and its authors (per language too)
  "diff.layout": "unified",            // the diff view's: unified, split or guided (its switch writes it)
  "panel.position": "bottom",          // the panel's place: bottom, left or right of the editor (move_panel writes it)
  "layout.views": {},                  // where views live, e.g. { "search": "secondary", "terminal": "primary" } (move_view writes it)
  "git.autofetch": false,              // true: fetch every remote every 3 minutes while a trusted repository folder is open
  "explorer.git_status": true,         // explorer rows colored and lettered by their Git status, folders holding changes colored
  "release_notes.show_on_update": true, // What's New opens once after an update (Help › What's New any time)
  "activity_bar": true,                // the window's pieces, each shown unless false (Customize Layout… writes them):
  "status_bar": true,
  "menu_bar": true,                    // hidden, the Command Palette has its items
  "tabs": true,                        // hidden, the title names the file shown
  "layout.title_buttons": true,        // the title row's side bar, panel and secondary side bar buttons
  "layout.customize_button": true,     // and its Customize Layout button
  "editor.title_actions": true,        // Previous Change, Next Change, Open Changes, Split Editor at the tab strip's end
  "explorer.header_tools": true,       // New File, New Folder, Refresh, Collapse All over the explorer
  "scm.counts": true,                  // Source Control's lines added and removed
  "languages": { "markdown": { "tab_width": 2, "line_height": 1.6 } },
  "file_types": { ".jsonl": "json", "Zonfile": "zig" },
  "language_servers": {                // by LSP language id
    "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] },
    "typescript": { "command": ["typescript-language-server", "--stdio"], "file_types": [".ts", ".tsx"] },
    "zig": null                        // the zig plugin's zls off
  }
}
```

| Setting | Default | What |
|---|---|---|
| `font` | `"monospace"` | The text's font families in order, comma-separated (`SWALA_FONT` wins over it); the interface doesn't use them. After them come the bundled JetBrains Mono, then for characters none of them has (Chinese, Arabic, symbols, emoji) the system's DejaVu Sans Mono, Noto Sans Mono, Noto Sans CJK SC, Noto Sans Arabic, Hebrew and Devanagari, Noto Sans Symbols and Symbols 2, DejaVu Sans and the color emoji font, those installed, once swala has read its font list (a font setting naming a family, or the font picker). The terminal's fonts end the same way |
| `ui_font` | `null` | The interface's fonts (menus, panels, dialogs, settings), as `font`; `null` draws it in the bundled Inter on every system. Characters Inter lacks come from the system's sans fonts when swala has read its font list (a `font` naming a family, or the font picker), else the bundled JetBrains Mono: never the editor's `font` unless `ui_font` names it. The settings window has it under Appearance; `select_ui_font` (Preferences: Interface Font) and `select_font` pick either from the palette |
| `ui_font_size` | `null` | The interface's text size, 6 to 72 (headings and small text in proportion); `null`, 14 |
| `theme` | `"default"` | a theme, drawn light or dark as your desktop's color scheme says: `default` (swala's pair: `vscode`, VS Code's Dark Modern and Light Modern colors, raised where they don't read at 4.5:1; swala isn't VS Code), `zui` (the toolkit's own pair, the default before 0.3.0), `dark` or `light` (always that one of `zui`), or a theme's `<name>` (one may inherit `vscode-dark` or `vscode-light`); `{ "light": "<name>", "dark": "<name>" }` picks one for each |
| `font_size` | `14` | The text's size in logical pixels, 6 to 72; Ctrl+= and Ctrl+- zoom it for the run |
| `line_height` | `1` | Each line's height, a multiple of the font's, 1 to 3 (VS Code's `editor.lineHeight` as a multiple): the extra room split above and below the text, so carets, selections, underlines, line numbers and clicks stay with their line. A language's own in `languages`. The settings window has it under Font |
| `terminal.font` | `null` | The integrated terminal's fonts, as `font`; `null` draws it in the editor's font, following it when that changes. A family that isn't installed: the editor's, warned of in the log |
| `terminal.font_size` | `null` | The terminal's text size, 6 to 72; `null`, the editor's. Ctrl+= and Ctrl+- with the terminal's keys zoom it on its own |
| `terminal.line_height` | `null` | The terminal's line height, as `line_height`; `null`, the editor's |
| `terminal.profiles` | `{}` | Programs a terminal can run, by name (at most 128 bytes; a longer one is left out, warned): `path` (absolute, or a name found on `PATH`), `args`, `env` (a `null` value unsets), `cwd`. A higher layer's profile of the same name replaces one below; `null` takes it out. None set: the shells in `/etc/shells` that are installed; on Windows, PowerShell, Windows PowerShell, Command Prompt and Git Bash where they are. A folder's own apply once it's trusted |
| `terminal.default_profile` | `null` | The profile Ctrl+\` and Ctrl+Shift+\` open; `null`, `$SHELL` (else `/bin/sh`); on Windows, PowerShell, else Windows PowerShell, else Command Prompt. A folder's own applies once it's trusted |
| `window_zoom` | `100` | The whole window's zoom in percent, 50 to 300; Ctrl+Shift+= and Ctrl+Shift+- zoom it for the run |
| `icon_set` | `""` | File icons: `""` for swala's own, or a plugin's icon set, `"<plugin>:<set>"` or the set's name alone while one plugin has it ([Plugins](plugins.md)); where the set has no icon for a file, swala's is drawn |
| `keymap_preset` | `"vscode"` | Which editor's keys swala starts from: `vscode`, `jetbrains` or `sublime` ([Keymap presets](keys.md#keymap-presets)); keymap.json goes over them, edited by hand or on the settings' [Keyboard Shortcuts](keys.md#keyboard-shortcuts) page |
| `tab_width` | `4` | Columns between tab stops, 1 to 16 |
| `line_numbers` | `true` | Line numbers in a gutter left of the text |
| `hot_exit` | `true` | Quitting asks nothing: unsaved changes and untitled files are kept (in swala's state folder, `backups/`) and come back with the folder's tabs next time; a file changed on disk since is flagged and not overwritten. They're backed up two seconds after you stop typing too, so a crash keeps them; a backup goes when its file is saved or its tab closed. `false` asks to save them instead, and keeps no backups |
| `save.auto` | `"off"` | Files saving by themselves: `"after_delay"` once you stop typing for `save.auto_delay_ms`; `"on_focus_change"` when you show another file and when swala's window loses the focus; `"on_window_change"` only when the window loses the focus. Untitled files never (they need a name), nor a file deleted on disk or a language server's edit to a file outside the folder (each waits for your own save); a file changed on disk since is said, as Ctrl+S says it, not overwritten; format on save runs as for Ctrl+S. Settings › Editor › Auto save |
| `save.auto_delay_ms` | `1000` | How long after the last edit `"after_delay"` saves, 100 to 60000 milliseconds |
| `vim_mode` | `false` | Vim's modal editing over the keymap preset ([Vim mode](keys.md#vim-mode)) |
| `completion` | `true` | Suggestions at the caret as you type ([Completion](language-servers.md#completion)) |
| `languages` | none | Per language (`json`, `zig`, `markdown`): its own `tab_width`, `line_height`, `format_on_save` (`false`), and `git_code_lens` (over the setting) |
| `linters` | none | Plugins' linters per language: `false` runs none, a list of names (or `<plugin>:<name>`) only those |
| `formatters` | none | The formatter per language when plugins give several: its name or `<plugin>:<name>` |
| `runners` | Python, JavaScript, TypeScript, Zig, C, C++, Rust, Go, Java, Ruby, PHP, Bash | How Run File and Run Selection run a language's files, by language name: `{ "python": { "run": "python3 -u ${file}", "repl": "python3 -q" } }`, each a shell command with launch.json's variables (`${file}`, `${fileDirname}`, `${fileBasenameNoExtension}`…) filled in, each value passed through the environment (`SWALA_VAR_0`…) so the shell never reads it as code (on Windows, a command that makes cmd.exe read it again, such as `call`, still can: give values straight to the program); a layer's `run` alone keeps the `repl` below; `false` turns a language off; `"windows": { "run": …, "repl": … }` (or `false`) is used on Windows, through cmd.exe, and a layer's own `run` or `repl` stands there too; a bad `windows` value is left out alone, the rest kept ([Run File](running.md#run-file)) |
| `run.save_first` | `true` | Run File saves the file before it runs it |
| `file_types` | none | A file name's extension (with its dot) or whole name → a language |
| `language_servers` | none (plugins give them) | By [language id](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocumentItem): `command` (the program and its arguments), `file_types` and `settings` (sent to it as `initializationOptions`), `binary` (its program: `path`, `args`, `env`, `ignore_system_path`; [above](language-servers.md)); a layer's `settings` alone (or `binary` alone) is laid over the server set below it: `settings` merged key by key (`"typescript": { "settings": { "tsserver": { "path": "…" } } }`), a `binary` replacing the one below whole (repeat its `path`, `args` and `env`); settings alone over a server turned off leave it off; a change to a server's command or settings starts it again; `null` turns one off; a string picks a plugin's server (`"rust": "rust:rust-analyzer"`), or `server` in an object with `settings` or `binary` laid on it (`{ "server": "rust:rust-analyzer", "settings": {…} }`). A plugin's add-on servers (Emmet's) run beside the one set here ([Plugins](plugins.md)) |
| `plugins` | `{ "disabled": [], "enabled": [], "sources": [...] }` | `disabled`: plugins turned off by id, still installed; `enabled`: plugins that are off by default turned on (Claude's composer); `disabled` wins; both lists are read from your settings, else the machine's, never a folder's; `sources`: the indexes plugins are installed from; `suggest`: false stops suggestions; `download_servers` (true): a plugin's language servers and Node.js downloaded by themselves in a trusted folder, false asks first in a bar (yours or the machine's only, not a folder's) ([Plugins](plugins.md)) |
| `env` | none | Variables for the programs swala starts (language servers), over your login shell's: `{ "RUST_LOG": "info" }`; `null` unsets one. In a folder's own settings, only once you trust it |

`font_size`, `tab_width`, `line_numbers`, `hot_exit`, `save.auto`, `save.auto_delay_ms`, `vim_mode` and `completion` can also be set from a key or a script with `set_option`.

## Environment variables

| Variable | What |
|---|---|
| `SWALA_FONT` | Fonts, as `font` in `config.json` (wins over it) |
| `SWALA_FONT_DISCOVERY` | `off`: don't scan the system's fonts (the bundled ones only) |
| `XCURSOR_THEME`, `XCURSOR_SIZE`, `XCURSOR_PATH` | The mouse pointer's theme, size and icon folders, as the desktop sets them; on X11 the pointer comes from them (and from Wayland compositors without cursor-shape-v1) |
| `SWALA_LOG` | What the log shows: a level for everything (`debug`), per part (`wayland:debug,font:info`) or both (`warn,font:debug`). Levels `off`, `error`, `warn`, `info`, `debug`; default `warn` (`info` in debug builds) |
| `SWALA_LOG_FILE` | Write the log here instead of to stderr (replaced each run) |
| `SWALA_SOCKET` | The `--remote` socket (default `$XDG_RUNTIME_DIR/swala.sock`; on Windows `%LOCALAPPDATA%\swala\swala.sock`) |
| `SWALA_SYNTAX_MAX_MB` | Files over this many MB (16) are colored by the lexer, not tree-sitter |
| `SWALA_SYNTAX_BUDGET_MS` | Parses over this many ms (3000) give way to the lexer |
| `SWALA_STARTUP_EXIT` | `1`: exit once the first frame is shown (for timing a start) |
| `SWALA_RESOLVING_ENVIRONMENT` | Set to `1` while swala asks your login shell for its environment, so rc files can skip slow setup (and a swala started from one doesn't ask again) |
