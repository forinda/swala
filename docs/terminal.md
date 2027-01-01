# Terminal

swala has a terminal in the bottom panel. It runs your shell in the folder you have open (your home folder with none), with the environment language servers get.

- Linux: your `$SHELL`, else `/bin/sh`.
- Windows (10 version 1809 or later): PowerShell (`pwsh.exe` on `PATH`, else PowerShell 7's own folder), else Windows PowerShell, else Command Prompt (`%COMSPEC%`, else `%SystemRoot%\System32\cmd.exe`). Its home folder is `%USERPROFILE%`.

## Opening a terminal

| Key | Does |
|---|---|
| Ctrl+\` | Show or hide the terminal, opening one if none is open (`toggle_terminal`) |
| Ctrl+Shift+\` | Open another terminal (`new_terminal`) |
| Ctrl+Shift+5 | Split the terminal shown (`split_terminal`) |
| Ctrl+PageDown, Ctrl+PageUp | Next or previous terminal |
| Ctrl+Shift+C, Ctrl+Shift+V | Copy, paste |
| Ctrl+F | Find in the terminal |

With two or more, the terminals are listed down the panel's right side. Close one with its button, Delete on the list, or Kill Terminal (`kill_terminal`). A shell that ends stays until you close it; Enter closes it.

## Profiles

A profile is another program a terminal can run, such as fish or a `nix develop` shell. Set them in `terminal.profiles` and the default in `terminal.default_profile` (see [configuring](configuring.md)). With none set, swala offers the shells `/etc/shells` lists; on Windows, PowerShell, Windows PowerShell, Command Prompt and Git Bash (`%ProgramFiles%\Git\bin\bash.exe`, as a login shell) where they are. A profile can't run a `.bat` or `.cmd` file itself: run `cmd.exe` with `/c` and the file.

Open one with Terminal: Create New Terminal (With Profile)… (`new_terminal_with_profile`) or the strip's New Terminal with Profile dropdown.

Good to know:
- A profile whose program isn't there runs nothing, and swala says so.
- A folder's own profiles apply only once the folder is trusted.

## Split terminals

Ctrl+Shift+5 opens another terminal beside the one shown, in the same tab. Drag the divider, or move it with the arrow keys. The split with the keys is outlined. Alt+Left and Alt+Right, F6 or a click move the keys between splits.

Splits are side by side only. Closing one gives its room to its neighbour.

## Keys in the terminal

Keys go to the shell, Escape, Ctrl+C, Ctrl+W and Ctrl+K included. The window keeps a few: the palette, quick open, Ctrl+\`, Ctrl+J, Ctrl+Comma, switching tabs, zoom and F6. See [keys](keys.md).

## Selecting, links and the menu

The wheel and Shift+PageUp/PageDown scroll back through the last 10 MiB of output. Drag, double-click or triple-click to select; a middle click pastes the selection.

Ctrl+click opens a link. A `file://` link opens in a swala tab, never in another app. When a program like `htop` or `tmux` takes the mouse, hold Shift to select or scroll.

Right-click (or Shift+F10) for Copy, Paste, Select All, Clear, New Terminal and Kill Terminal. Clear wipes the scrollback without sending anything to the program.

## Find

Ctrl+F searches the scrollback and the screen. Enter goes to older matches, Shift+Enter to newer ones, Escape closes. Match Case and Whole Word work; Regex doesn't yet. A full-screen program like less or vim gets Ctrl+F itself.

## Look and screen readers

The terminal uses the editor's font and the theme's terminal colors (see [themes](themes.md)). On Linux, screen readers read it as a document, a line per row (Windows has no screen reader support yet). New output is announced politely; what you type isn't read back.
