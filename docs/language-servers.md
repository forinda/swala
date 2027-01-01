# Language servers

swala runs a language server for the files you open and shows what it says in the text. Servers come from plugins
(Zig files get `zls` with the zig plugin, see [Plugins › Language plugins](plugins.md#language-plugins)) or from
`language_servers` in `config.json`.

> [!WARNING]
> A language server runs with your rights and may run the project's own code: `zls` builds the project's
> `build.zig` to find its packages. In a folder you don't trust, set `"zig": null` first.

## What a server gives you

Not every server offers every feature. Where it doesn't, the matching Go menu items are disabled.

| Key | Does |
|---|---|
| F8, Shift+F8 | Next or previous error or warning |
| F12 | Go to definition |
| Ctrl+K Ctrl+I | Show the hover card at the caret |
| Shift+F12 | Find references, listed in the bottom panel's References |
| F2 | Rename everywhere the server says |
| Ctrl+Period | Code actions: the server's fixes and refactors |
| Ctrl+Shift+Space | Signature help |
| Ctrl+Shift+O | The file's symbols in the palette (`@`) |
| Ctrl+T | The workspace's symbols (`#`) |

- **Problems** are underlined in the text and marked in the gutter. Ctrl+Shift+M lists every open file's in the
  [bottom panel](using.md#the-bottom-panel).
- **Hover**: rest the pointer on a name for a card with its signature and documentation. Ctrl+C on it copies.
- **Rename** changes each file in one undo step. If the server refuses or the text changed since, nothing changes
  and the window says why.
- **Code actions** also open from the light bulb in the gutter on the caret's line.
- **Signature help** also shows when you type a character the server names, often `(` or `,`. Escape hides it.
- **Outline**: View › Outline shows the file's symbols in the side bar.
- **Inlay hints**, such as types and parameter names, are drawn muted after their line's end. `inlay_hints`
  (`false`) turns them off.
- **Code lenses**, such as "Run test" or "3 references", show as muted labels above their line; press one to run it.
  Show Code Lens Actions in the palette opens them from the keyboard. `code_lens` (`false`) turns them off.
- A server's long task shows in the status bar, as "zls: Indexing 40%".

Formatting is in [Editing](editing.md#formatting-and-linting); running files, tests and tasks in [Running code](running.md).

## Completion

Suggestions open under the caret as you type a word, after a character like `.`, or on Ctrl+Space. They come from
the language server, or with none, from the words of the open files. Up and Down choose, Enter or Tab put one in,
Escape closes the list.

`"completion": false` in config.json stops the list opening as you type; Ctrl+Space still asks.

## TypeScript's version

For TypeScript and JavaScript files the status bar shows the TypeScript in use, such as "TS 5.9.3". To pick another,
press it or run `select_typescript_version` from the palette: swala's, the project's, or TypeScript 7. The choice is
saved in the folder's `.swala/config.json` and its servers restart with it.

An untrusted folder can't choose, and runs swala's own TypeScript rather than the project's. A `language_servers`
entry in your own config.json replaces that server and runs the `command` you set, trusted folder or not.

## The environment servers start in

On Linux and macOS, servers start in your login shell's environment, so direnv, mise or asdf apply. Started from the desktop, swala asks
`$SHELL -l -i` for it, with `SWALA_RESOLVING_ENVIRONMENT=1` set so your rc files can skip slow setup. Started from a
terminal, swala keeps the environment it was given. Each folder you trust is asked too. On Windows no shell is
asked: servers get the environment swala started with.

`env` in `config.json` adds or unsets variables on top.

## Choosing a server's program

A server's `binary` says where its program is and how it runs:

```jsonc
"language_servers": {
  "rust": { "binary": { "path": "${userHome}/sdk/bin/rust-analyzer", "args": [], "env": { "RA_LOG": "info" } } },
  "zig": { "binary": { "path": "${workspaceFolder}/tools/zls" } }  // this folder's own zls
}
```

swala looks for the program at `binary.path`, then on the `PATH`, then in the plugin. `ignore_system_path` skips the
`PATH`. If `binary.path` isn't a program, the server isn't started and the window says why.

Press the server's name in the status bar to see its program, whether it runs and where `binary` was set.

Good to know:
- `${env:NAME}`, `${workspaceFolder}` and `${userHome}` are filled in; a `null` in `env` unsets a variable.
- A folder's own `binary.path` is used only once you trust the folder.
- A server that stops is restarted, up to five times in three minutes. At most 8 run at once.

Every setting is in [configuring.md](configuring.md).
