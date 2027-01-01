# Editing

## Multiple cursors

Everything you type or delete happens at every cursor.

| Key | Does |
|---|---|
| Ctrl+Alt+Up, Ctrl+Alt+Down | Add a cursor above or below |
| Alt+click | Add a cursor where you click |
| Escape | Go back to one cursor |

## Find and replace

Ctrl+F opens the find bar with the selection as its query. Ctrl+H adds the replacement field.

| Key | Does |
|---|---|
| Alt+C, Alt+W, Alt+R | Toggle match case, whole word, regex |
| Enter, Shift+Enter (or F3, Shift+F3) | Next and previous match |
| Alt+Enter | Select every match |
| Ctrl+Alt+Enter | Replace all |

Regular expressions are swala's own, close to Rust's regex crate. There are no backreferences or lookaround, so
every search runs in linear time. Replacements take `$1`, `${name}`, `$0` for the whole match and `$$` for a dollar.

## Project search

Ctrl+Shift+F searches every file in the project as you type, in the side bar. It has the find bar's options and a
file filter. Results are a tree by file; Enter or a click opens a match. Replace all is one undo step per file.

Good to know:

- Files your ignore files exclude are skipped, as are those `.gitattributes` marks `binary`, generated or vendored.
- Replace all leaves alone a file changed since the search. At most 10,000 matches are listed.

## Undo and redo

Ctrl+Z undoes. Ctrl+Shift+Z or Ctrl+Y redoes. Each edit command is one step.

## The palette

One box for files, commands, lines and symbols. The first character you type picks the list.

| Type | Key | Lists |
|---|---|---|
| nothing | Ctrl+P | The folder's files |
| `>` | Ctrl+Shift+P | Commands, with their shortcuts |
| `:` | Ctrl+G | A line: `:12` or `:12:5` |
| `@` | Ctrl+Shift+O | The file's symbols |
| `#` | Ctrl+T | The workspace's symbols |
| `?` | | These prefixes |

Symbols need a language server. Themes, fonts and terminal profiles have pickers of their own.

## Context menus

A right click on the text, or Shift+F10, opens its menu: clipboard, language server actions, Format Document, and
Stage or Roll Back Change. Items that can't act are off. A right click on the line numbers offers Toggle Breakpoint
and Edit Breakpoint….

## Selection commands

These work on every selection at once. A single selection works on its lines.

| Key | Does |
|---|---|
| Ctrl+K S | Select the matches of a regex inside the selections |
| Ctrl+K Shift+S | Split the selections at a regex |
| Shift+Alt+I | Split the selections into lines |
| Ctrl+K K, Ctrl+K Shift+K | Keep or drop the selections that match |
| Ctrl+K R | Replace in the selections, with `$1` groups |
| Ctrl+K U, L, T | Upper, lower and title case |

Trim, sort, unique, reverse, rotate, align and number are in the palette. A pattern left empty uses the find query.
Each command is one undo step. See [commands](commands.md) for the full list.

## Formatting and linting

**Format Document** (Ctrl+Shift+I) runs a plugin's formatter, else the language server's. **Format Selection**
(Ctrl+K Ctrl+F) formats the selection through the server. Either is one undo step. If it fails, nothing changes and
the window says why.

To format on save, set `"languages": { "rust": { "format_on_save": true } }`.

**Linters** from [plugins](plugins.md) run when a file opens or is saved. Their problems show with the server's.

## Syntax highlighting

JSON, Zig and Markdown are colored through tree-sitter. A file's language comes from its extension, else its first
line (`#!` or an Emacs or Vim modeline). Set it yourself with `file_types` in `config.json`.

Good to know:

- Files over 16 MB (`SWALA_SYNTAX_MAX_MB`) and parses over 3 seconds (`SWALA_SYNTAX_BUDGET_MS`) get simpler colors.
- A grammar that crashed swala isn't run again until you delete its flag in `~/.local/state/swala`.

## The explorer

Opening a folder shows the explorer in the side bar. Its header has New File, New Folder, Refresh and Collapse All.

New File and New Folder ask for a name above the tree. Slashes make the folders on the way, as in
`src/lib/util.ts`. Enter makes it, Escape cancels.

In a repository, a changed file shows its status color and letter, such as M for modified. `explorer.git_status`
turns this off.

A right click on a row, or Shift+F10, opens its menu: new files, reveal, open in terminal, find in folder,
clipboard, copy path, rename and delete.

| Key | Does |
|---|---|
| F2 | Rename |
| Delete | Move to the trash, after asking |
| Ctrl+X, Ctrl+C, Ctrl+V | Cut, copy, paste |

Files dragged in from a file manager open as tabs, or are copied into the explorer folder they're dropped on.
A row dragged onto a folder moves there; hold Ctrl to copy.

Good to know:

- Delete is refused while a file inside has unsaved edits. On Windows and macOS it is off for now.
- Restore a deleted file from your trash, `~/.local/share/Trash` by default.
- Nothing inside `.git` or `.swala` is touched.

## Tabs

A file clicked in the explorer opens in the preview tab, which the next click replaces. Edit it, double-click it or
open it with Enter to keep it. A dot on a tab means unsaved changes.

| Key | Does |
|---|---|
| Ctrl+Tab | Back to the file used last; hold Ctrl and press Tab again to go further |
| Ctrl+Shift+T | Reopen closed files, the last first |
| Ctrl+K Enter | Keep the preview tab open |
| Ctrl+K Shift+Enter | Pin or unpin the tab |

A pinned tab comes first and stays through Close Others, Close All and Ctrl+W.

A right click on a tab opens its menu: the Close variants, Keep Open, Pin, Split Right, Move to Group, Reveal in
Explorer, Copy Breadcrumbs Path, then the file's own items.

## Files

- **Saving:** Ctrl+S. An untitled file asks where, in the desktop's save dialog.
- **Large files** open at once, whatever their size.
- **Binary files** open as a page saying they aren't shown. Open Anyway shows the text.
- **`.gitattributes`:** a new line follows the file's `eol`. A file marked `binary` opens with a warning.
- **Right-to-left text** (Hebrew, Arabic) shows in reading order.

### Changed on disk

When another program changes an open file without unsaved edits, swala reads it again as one undo step. Ctrl+Z
brings back what you saw. A file over 4 MiB isn't read again by itself: a notice offers Reload and Compare. Past
64 MiB neither can read it and says so: close the file and open it again.

With unsaved edits, a notice offers Reload (drop your edits) and Compare (yours beside the disk's). Saving won't
overwrite the newer file. `reload_from_disk` and `compare_with_disk` do the same any time.

A file deleted on disk keeps its tab, marked "(deleted)". Saving makes it again.

### Quitting with unsaved changes

With a folder open and `hot_exit` on (the default), quitting asks nothing. Your changes come back with the folder
next time, and are backed up as you type.

With `hot_exit` off, or no folder open, quitting asks "Save Changes?". Closing one changed tab always asks.
