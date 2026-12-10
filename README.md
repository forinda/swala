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

## Selection commands

Commands that work on every selection at once, from the palette (Ctrl+Shift+P) or a key: select the matches of a
regular expression inside the selections (Ctrl+K S), split them at it (Ctrl+K Shift+S) or into lines (Shift+Alt+I),
keep or drop those that match (Ctrl+K K, Ctrl+K Shift+K), replace in them with `$1` groups (Ctrl+K R, with a count of
what it would replace), upper, lower and title case (Ctrl+K U, L, T), and trim, sort, unique, reverse, rotate, align
and number them. A single selection works on its lines. Those that need a pattern ask for it (empty: the find query);
each says what it did, and each is one undo step. An agent gets the same commands with their arguments.

## Language servers

swala runs a language server for the files you open and shows what it says: errors and warnings underlined and in
the gutter (F8 goes to the next), go to definition (F12), what a name is when the pointer rests on it (Ctrl+K Ctrl+I
shows all of it at the caret), and the problems of every open file in a panel (Ctrl+Shift+M). Zig files get `zls`
when it is on your `PATH`. Others are set in `config.json`, by
[language id](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocumentItem):

```json
{
  "language_servers": {
    "rust": { "command": ["rust-analyzer"], "file_types": [".rs"] },
    "typescript": { "command": ["typescript-language-server", "--stdio"], "file_types": [".ts", ".tsx"] },
    "zig": null
  }
}
```

`null` turns a language's server off. A server runs with your rights and may run the project's own code: `zls`
builds the project's `build.zig` to find its packages. In a folder you don't trust, set `"zig": null` first. A server that stops is started again after a few seconds, up to five times in
three minutes. Linux only for now; at most 8 servers at once.

## Building

Zig 0.17, nothing else. zui comes as a package, pinned to a release in `build.zig.zon`; `zig build` fetches it.

```sh
git clone https://github.com/forinda/swala
cd swala
zig build run -- [file]
zig build test
zig build bench
```

## License

[MIT](LICENSE). Releases up to v0.1.0 are under MPL-2.0. What swala compiles in keeps its own license (`vendor/`, `licenses/`).
