# Using swala

This page is a tour of swala's window and how to start it. The other topic pages, listed under [More](#more), go
into each part in depth.

## The window

**Title row.** On GNOME, swala's logo, menus, the window title and the window buttons share one row along the top.
Drag its blank space to move the window, double-click it to maximize, right-click it for the window menu. Where the
desktop draws the frame (KDE), the menus are a row of their own under it.

The title reads `● file — folder — swala`. The dot shows while the file has unsaved changes.

**Activity bar.** Down the left edge, buttons open the Explorer, project Search and the Problems panel, with Settings
at the bottom. Hover one for its shortcut.

**Explorer.** Opening a folder shows the explorer, with New File, New Folder, Refresh and Collapse All beside the
folder's name. Each file has an icon for its kind. Files git ignores aren't listed. Its file menu, renaming,
deleting, drag and drop, tabs and editor groups are on the [Editing](editing.md) page.

**Source Control** (Ctrl+Shift+G) takes the explorer's place and shows the repository's changes, branches and
commits. See [Source control](source-control.md).

**Plugins** (Ctrl+Shift+X) takes that place too: plugins installed and offered. See [Plugins](plugins.md#installing-plugins).

**Status bar.** Along the bottom, the problems' count on the left (click it for the panel). On the right, the caret's
line and column, the tab size, the line ending and the language.

**Notices.** What swala tells you, such as a save that failed, shows in a card in the bottom right corner.
Information goes after 8 seconds. A warning stays until you close it with its × or Escape in the text.

### Moving around with the keyboard

F6 and Shift+F6 move between the explorer (or Source Control), the text, the open panels, the secondary side bar and
the status bar. Escape in the explorer goes back to the text.

### Customize the layout

Buttons at the end of the title row toggle the side bar, the panel and the secondary side bar. Customize Layout…
beside them (also in View) lists the window's pieces and the panel's position.

You can hide any of these pieces: the activity bar, the status bar, the menu bar, the tab strip, the title row's
buttons, the buttons at the tab strip's end, the explorer's header tools and Source Control's counts. Use Customize
Layout…, the palette's Toggle commands or the settings window's Appearance section. Each choice is kept in your
config.json.

Good to know:

- With the menu bar hidden, the Command Palette still has its items, but Alt doesn't bring the bar back yet.
- With the tab strip hidden, the title names the file shown, and Ctrl+Tab and Ctrl+PageUp/Down still switch.

### Secondary side bar

A second side bar right of the editor (Ctrl+Alt+B, View › Secondary Side Bar). Drag its divider, or use Left and Right
on it, to set its width. Whether it shows and its width come back with the folder.

### Moving views

Any side view can live in either side bar, and the terminal and the composer can also live in the panel. Use Move
View… (View › Move View…, `move_view`), or the … button, Move to…, in a view's header.

A moved view shows where it went and keeps what it holds: Search's results, the terminal's shells, the composer's
running session. Where views live is saved in your config.json as `layout.views`.

Good to know:

- The activity bar lists only the primary side bar's views. The secondary side bar has a toggle per view along its
  header.
- A folder that sets its own `layout.views` keeps a move to this window only.
- Dragging views between places isn't there yet.

## The bottom panel

The bottom panel holds Problems, References while there are some, Output, Terminal, the Debug Console once a debug
session has started, and each plugin's panel. A tab each along its top, one showing at a time. The shown panel's own
buttons sit at the end of the tab strip, then Maximize Panel Size and Hide Panel.

| Key | Does |
|---|---|
| Ctrl+J | Hides the panel, or brings it back on the tab shown last (`toggle_panel`, View › Panel) |
| Ctrl+Shift+M | Problems |
| Ctrl+K Ctrl+H | Output |
| Ctrl+\` | Terminal |
| Ctrl+Shift+Y | Debug Console |
| Ctrl+PageDown, Ctrl+PageUp | The next or previous tab, while the panel has the keys |
| Escape | Hides the panel (not over a terminal, where Escape is the shell's) |

Drag the divider above the panel to resize it, or Tab to it and use the arrow keys. Maximize Panel Size
(`toggle_maximized_panel`) gives it the text's room, and back. View › Panel Position… (`move_panel`) puts it left
or right of the editor instead; the choice is saved as `panel.position`.

Good to know:

- The folder remembers the panel's size and the tab shown last. It opens hidden.
- In a narrow window the panel's own buttons give way to the tabs. Their commands stay in the palette.

### Output

Output (Ctrl+K Ctrl+H, View › Output, or the panel's Output tab) shows messages, one channel at a time:

- `swala`: its own log lines, at the level `SWALA_LOG` picks.
- Each language server's error output, such as `zls (zig)`.
- Each code plugin's log, as `Plugin: <id>`.
- `Grammars`: a grammar that crashed swala last time.

Copy All puts the channel on the clipboard and Clear empties it. The Filter lines field shows only the lines that
match, with Match Case (Alt+C) and Use Regular Expression (Alt+R). The Debug Console has the same filter.

Good to know:

- Each channel keeps its last 256 KiB. Colors and other escape sequences are left out.
- The view follows the newest line until you scroll up.
- A grammar that crashed swala is reported once at startup, in a warning with Show Output.

## Starting it

```sh
swala                 # the Welcome tab, no folder open
swala notes.md        # a file (several: each in a tab, the first shown)
swala ~/code/app      # a folder: the project (File › Open Folder… changes it while swala runs)
swala .               # the folder you're in, as the project
swala -- -notes.md    # a file whose name starts with -
swala --wait COMMIT_EDITMSG  # a file, returning once you've closed it (git's editor, below)
swala -n ~/code/other # a new window (--new-window): the folder, or the Welcome tab with none
swala --version
swala --info          # swala, its build and your system, beside the impala (see below)
swala --help          # every option and environment variable (also -h)
```

An option swala doesn't have is an error naming it, with exit status 2. swala needs a desktop session, Wayland or
X11; without one it says what's missing and exits (see [Troubleshooting](troubleshooting.md)).

### The project

Only a folder you name, or open with File › Open Folder…, is the project. Project search, quick open and the
explorer work on it. The folder you start swala in isn't taken for one.

File › Close Folder (Ctrl+K F, `close_folder`) closes it. Its tabs close, asking about unsaved changes first, and
the Welcome tab shows.

### Welcome tab

With no arguments swala shows the Welcome tab (Help › Welcome brings it back). It has New File, Open File…, Open
Folder…, Go to File and the Command Palette, then the last 10 folders and files you opened. Tab moves through them and
Enter opens one.

Good to know:

- A file you opened inside a folder isn't listed: the folder is.
- The list is kept in `$XDG_STATE_HOME/swala/recent.txt`. One that's gone is dropped.

### Saving

| Key | Does |
|---|---|
| Ctrl+Shift+S | Save As…: the file shown under another name |
| Ctrl+Alt+S | Save All: every file with unsaved changes, asking where for each untitled one |

Save All says which files it couldn't save, such as one changed on disk since, and saves the rest.

### New windows

`swala --new-window` (`-n`) opens what it's given in a window of its own, or the Welcome tab when given nothing. In
swala, File › New Window (Ctrl+Shift+N) does the same. File › Open Folder in New Window… opens a folder there, as do
Open in New Window on an explorer folder's menu and the button beside a recent folder on the Welcome tab.

Each window is a swala of its own, with its settings, plugins and language servers loaded again. It stays open when
the first closes.

> [!WARNING]
> New windows are Linux only for now. Don't open the same folder in two windows: they share its session and
> unsaved-text backups, so one can overwrite the other's.

### As git's editor

`swala --wait <file>...` opens the files and returns once you've closed all their tabs, or the window. With a swala
already running, they open as tabs there. Set it as git's editor:

```sh
git config --global core.editor "swala --wait"   # or GIT_EDITOR="swala --wait"
```

Then edit, save, and close the tab: git goes on with what you saved. Commit, merge, tag and squash messages open with
their `#` comment lines muted.

**The rebase list.** An interactive rebase's todo (`git-rebase-todo`) opens as a list: a row per commit with its
command in a dropdown (pick, reword, edit, squash, fixup, drop), short id and subject.

| Key | Does |
|---|---|
| Drag, or Alt+Up / Alt+Down | Moves a commit |
| p, r, e, s, f, d | Sets the selected commit's command |
| Ctrl+Z | Undoes a change, as any edit |

Edit as Text (`rebase_list_toggle`) shows the file as written, and the same command brings the list back.

**Rebase onto.** Git: Rebase onto… in the palette (`rebase_onto`), or Rebase on a branch's row in the branch
picker, runs `git rebase -i <branch>` with this swala as the editor. When git ends, swala says so and reloads Source
Control and the open files.

Good to know:

- Exit status: 0 once closed, 1 when a file can't be read, 2 for a folder.
- Lines other than commits (`exec`, `break` and the like) show as written. Comments and blank lines are hidden.
- A todo of more than 10,000 lines shows its first 10,000 in the list.
- Rebase onto works only in a trusted folder, with no unsaved edits, and in the window serving the `--remote`
  socket (the first swala started): git opens the todo there. If git stops at a conflict or an `edit`, continue or
  abort with git.

## swala --info

`swala --info` prints what a bug report needs: swala's impala in ASCII art beside your build and system facts, then
your terminal's 16 colors. When a swala is running, its own facts follow: memory, font, theme, keymap, language
servers, plugins and the folder open.

```sh
swala --info                  # in color on a terminal (24-bit when COLORTERM says truecolor, else 16 colors)
swala --info --color never    # plain; also when piped or NO_COLOR is set; --color always forces it
swala --info --json           # the same facts as JSON, for scripts and bug templates
```

Help › About swala (`show_about`) shows the same in the window, with a **Copy** button for the plain text.

> [!WARNING]
> It leaves out user and host names and writes `~` for your home folder, but the folder's path and git branch are
> there as they are. Read it over before you post it.

## What's New

After an update, swala opens **What's New in swala X.Y.Z** once: the release notes for each version since the one you
ran last, newest first, breaking changes first. The notes come with the build, so no network is needed.

Help › What's New (`show_release_notes`) shows them any time. To stop it opening by itself, set
`release_notes.show_on_update` to `false`, or turn off **Show What's New after an update** in the settings.

Good to know:

- A first install shows Welcome instead, and a development build shows nothing.
- The arrows, Page Up/Down, Space, Home and End scroll the page. Tab goes from link to link.

## More

- [Editing](editing.md): text, selections, find, files, formatting.
- [Source control](source-control.md): changes, staging, commits, branches and remotes.
- [Language servers and completion](language-servers.md): go to definition, references, rename, completion.
- [Running and debugging](running.md): run files, tests and tasks, and the debugger.
- [Terminal](terminal.md): shells in the bottom panel.
- [Composer](composer.md): working with an agent.
- [Images, media and notebooks](media.md): images, videos, audio and Jupyter notebooks.
