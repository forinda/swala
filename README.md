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
- `swala --info` (`--json`, `--color`): the version, build and system beside the impala, for bug reports.
- Project search and replace across files, a command palette, multiple cursors, find with our own regex engine,
  syntax highlighting for JSON, Zig and Markdown, themes and keymaps as JSON files.

## Platforms

Linux (Wayland or X11), and Windows 10 and 11 as a zip without language servers, the terminal, the debugger or agents
yet ([docs/install.md](docs/install.md#windows)); macOS comes with zui's window there.


## Installing

Each [release](https://github.com/forinda/swala/releases) has Linux builds for x86_64 and aarch64 (glibc 2.31 or later):
an AppImage, a Debian package and an archive, and a Windows zip for x86_64. How to install each, checksums first: [docs/install.md](docs/install.md).

## Documentation

On the website: **https://swala.forinda.org/** (made from the files below).

| | |
|---|---|
| [Installing](docs/install.md) | AppImage, Debian and Ubuntu, the archive |
| [Using swala](docs/using.md) | the window, the bottom panel, starting it, `--info`, What's New |
| [Editing](docs/editing.md) | cursors, find, the palette, selection commands, formatting, the explorer, tabs, files |
| [Source control](docs/source-control.md) | staging, committing, branches, push and pull, merge conflicts, blame |
| [Language servers](docs/language-servers.md) | what a server gives you, completion, a server's program |
| [Running and debugging](docs/running.md) | Run File, tests, tasks, breakpoints, the debugger |
| [Terminal](docs/terminal.md) | terminals, profiles, splits |
| [Composer](docs/composer.md) | coding agents in the side bar |
| [Images, media and notebooks](docs/media.md) | images, video, audio, Jupyter notebooks |
| [Keys](docs/keys.md) | the default key bindings, keymap presets, Vim mode, keymap.json |
| [Commands](docs/commands.md) | every command, and driving swala from outside (`swala --remote`) |
| [Configuring](docs/configuring.md) | the settings, a folder's own settings, config.json, environment variables |
| [Plugins](docs/plugins.md) | what plugins bring, installing them, suggestions |
| [Themes](docs/themes.md) | picking a theme, theme files |
| [Building from source](docs/building.md) | building, testing, testing on Windows |
| [Troubleshooting](docs/troubleshooting.md) | when something goes wrong |
| [Releasing](docs/releasing.md) | how a release is made |

## Releases

Versions follow semver: before 1.0, a breaking change bumps the minor version. Each release ships Linux builds (glibc 2.31 or later)
for x86_64 and aarch64 as an AppImage, a `.deb` and an archive, and a Windows zip for x86_64, with `SHA256SUMS`; the zui release it's built on is the one
`build.zig.zon` pins at its tag. What changed is in [CHANGELOG.md](CHANGELOG.md). How a release is made:
[docs/releasing.md](docs/releasing.md).

## License

[MIT](LICENSE). Releases up to v0.1.0 are under MPL-2.0. What swala compiles in keeps its own license (`vendor/`, `licenses/`).
