<p align="center">
  <img src="assets/logo.svg" width="128" height="128" alt="swala logo: an impala's head with a lightning bolt for its blaze">
</p>

<h1 align="center">swala</h1>

<p align="center">A fast code editor in Zig, built from scratch on <a href="https://github.com/forinda/z-ui">zui</a>.</p>

*Swala* is Swahili for impala: quick on its feet, and gone before you blink. That's the goal for the editor.

> **Status: pre-alpha.** swala is moving here from [forinda/z-ui](https://github.com/forinda/z-ui), where it grew up
> alongside the UI kit (z-ui#322). Until the move lands, its code lives in `src/editor/` there.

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

## Building

Zig 0.17. During the move swala builds against a local checkout of zui next to this one (`../z-ui`, a `.path`
dependency in `build.zig.zon`); once zui is released it depends on a tagged version.

```sh
zig build run -- <file>
zig build test
```

## License

[MPL-2.0](LICENSE).
