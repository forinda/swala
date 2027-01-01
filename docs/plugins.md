# Plugins

A plugin is a folder holding a `plugin.json`, named for its id: `~/.local/share/swala/plugins/<id>/`
(`$XDG_DATA_HOME/swala/plugins/` when that's set), or a distribution's in `swala/plugins/` in each of
`$XDG_DATA_DIRS`; the same id in both, yours is used. Install them from the Plugins view ([Installing
plugins](#installing-plugins)), or add the folder yourself and start swala again. A plugin brings language servers, debuggers, grammars, file types, themes and icon
sets for now (formatters and linters come later):

```jsonc [~/.local/share/swala/plugins/rust/plugin.json]
{
  "schema": 1,
  "id": "rust",                        // the folder's name: a-z, 0-9 and -
  "name": "Rust",
  "version": "1.2.0",
  "authors": ["Ada Lovelace <ada@example.org>"],
  "tags": ["rust", "language-server"],
  "swala": ">=0.3.0",                  // the swala versions it works with
  "icon": "icon.svg",                  // an SVG or PNG in its folder, shown in the Plugins view
  "off_by_default": false,             // true: off until "plugins": { "enabled": [...] } names it
  "contributes": {
    "file_types": { ".ron": "json" },
    "language_servers": [
      { "name": "rust-analyzer", "language": "rust", "file_types": [".rs"],
        "command": ["rust-analyzer"],  // on PATH, or "bin/<name>" in the plugin's folder
        "install_hint": "rustup component add rust-analyzer", // said once when it isn't there
        "download": {                    // offered when it isn't on PATH or installed
          "linux-x86_64": { "url": "https://github.com/rust-lang/rust-analyzer/releases/download/2025-01-06/rust-analyzer-x86_64-unknown-linux-gnu.gz",
                            "sha256": "<64 hex digits>", "size": 18000000, "format": "gz",
                            "version": "2025-01-06" } },  // optional: names its folder, said in the offer
        "settings": { "checkOnSave": true } }
    ],
    "linters": [
      { "name": "clippy", "languages": ["rust"], "when": "save",  // open, save or both (the default)
        "command": ["lint", "--format=short", "{file}"],         // {file}: the saved file; without it, the text on stdin
        "pattern": "^[^:]+:(?<line>\\d+):(?<column>\\d+): (?<severity>\\w+): (?<message>.*)$" }
    ],
    "debuggers": [
      { "type": "lldb-dap", "title": "LLDB", "languages": ["rust", "c"], // launch.json's "type"
        "command": ["lldb-dap"],         // on PATH, or "bin/<name>"; speaks the Debug Adapter Protocol on stdin/stdout
        "install_hint": "apt install lldb",
        "configurations": [              // offered for the shown file's language
          { "name": "Debug the file", "request": "launch", "program": "${fileDirname}/${fileBasenameNoExtension}" } ] }
    ],
    "runners": [
      { "tag": "rust-main", "title": "Rust", "languages": ["rust"], // runs what runnables tag rust-main
        "command": ["cargo", "run", "--", "${args}"],                // "${args}" alone: the arguments you gave, one each
        "debug": { "type": "lldb-dap", "program": "${workspaceFolder}/target/debug/${workspaceFolderBasename}" } }, // optional: Debug
      { "tag": "rust-test", "languages": ["rust"],           // a tag ending -test: Run Test, Debug Test
        "command": ["cargo", "test", "--", "--exact", "${test}"], // ${test}: the test's name, quotes taken off
        "all": ["cargo", "test"],                             // optional: Run All, the file's tests
        "result_pattern": "^test (?<test>\\S+) \\.\\.\\. (?<status>ok|FAILED)" } // optional: each test's result
    ],
    "composers": [
      { "name": "agent", "title": "Agent",   // an agent for composers
        "command": ["agent-acp"],        // on PATH, or "bin/<name>"; speaks the Agent Client Protocol on stdin/stdout
        "install_hint": "npm install -g agent-acp", "runtime": "node" }
    ],
    "formatters": [
      { "name": "rustfmt", "languages": ["rust"],  // "formatters": { "rust": "rust:rustfmt" } picks one of several
        "command": ["rustfmt", "--emit=stdout"] }  // on PATH, or "bin/<name>"; the text on stdin, formatted on stdout
    ],
    "snippets": [
      { "language": "rust", "path": "snippets/rust.json" }, // VS Code's snippet files, in the plugin's folder
      { "path": "snippets/all.code-snippets" }              // no language: each entry's "scope" says
    ],
    "themes": [
      { "name": "ocean", "title": "Ocean",      // "theme": "rust:ocean"
        "light": "themes/ocean-light.json", "dark": "themes/ocean-dark.json" } // both, in the plugin's folder
    ],
    "icon_sets": [
      { "name": "seti", "title": "Seti",          // "icon_set": "rust:seti"
        "set": "icons/seti.json",                 // an Iconify JSON set in the plugin's folder
        "files": { "types": { ".rs": "rust" }, "names": { "Cargo.toml": "cargo" },
                   "folders": { "src": "folder-src" }, "file": "file", "folder": "folder",
                   "globs": [ { "glob": ".github/workflows/*.yml", "icon": "github-actions" },
                              { "glob": "*.test.ts", "icon": "test-ts" },
                              { "glob": "/docs/", "icon": "folder-docs", "kind": "folder" } ],
                   "folders_open": { "src": "folder-src-open" }, "folder_open": "folder-open",
                   "light": { "cargo": "cargo-light" },        // an icon's light-theme variant
                   "languages": { "rust": "rust" } } }         // by swala's language name
    ],
    "grammars": [
      { "name": "rust", "names": ["rs"], "file_types": [".rs"], "files": [],
        "symbol": "tree_sitter_rust",           // the default: tree_sitter_<name>, - as _
        "highlights": "queries/highlights.scm", // in the plugin's folder
        "injections": "queries/injections.scm", // optional
        "runnables": "queries/runnables.scm",   // optional: entry points to run (Run and Debug)
        "later_wins": true,                     // nvim-treesitter's queries: the last pattern wins
        "lexer": { "line_comments": ["//"], "block_comments": ["/*", "*/"], "quotes": ["\"", "'"], "numbers": true } },
      { "name": "dotenv", "file_types": [".env"], "files": [".env", ".env.*"],  // a name and a *: a prefix
        "lexer": { "line_comments": ["#"], "quotes": ["\"", "'"], "interpolate": ["\""], // $VAR in "…"
                   "keywords": ["export"], "key_value": "=", "variables": "$",
                   "conceal": "values" } }  // lexer rules alone; values hidden until shown
    ]
  }
}
```

A grammar's `lexer` also gives Toggle Line Comment its marker (the first of `line_comments`) and Toggle Block Comment
its `block_comments`, an opening and a closing marker of at most 8 characters each.

An icon set's `globs` are rules tried in order before its maps. Each is gitignore-style over the path from the folder
open: `*`, `?`, `[a-z]`, `**` for any number of folders. A rule without a `/` matches the name at any depth, a leading
`/` anchors it to the folder's root, and a trailing `/` (or `"kind": "folder"`) takes folders only; `"kind": "file"`
files only. A rule with a `/` inside matches at any depth too (`src/components` is `**/src/components`). A set takes at
most 1,024 rules and 4,096 entries in each map; the rest are left out, warned. `languages` finds a file's language as
the editor does: config.json's `file_types` first (`"Zonfile": "zig"` gets the set's `zig` icon), then its name.

A language server is found on `PATH` first, then as `bin/<name>` in the plugin's folder. With a `download` for this
system (`linux-x86_64`, `linux-aarch64`; on a musl system, such as Alpine without glibc, `linux-x86_64-musl` and
`linux-aarch64-musl` only, since a glibc build can't start there: with no such entry nothing is offered and the
server's `install_hint` is said), swala downloads it by itself the first time a file of its language opens, its
progress a button in the status bar ("Downloading rust-analyzer 41%"; pressed, or `cancel_server_download`, it
cancels). With no folder open, or in one you haven't trusted, the bar asks first, since a server can run the project's code (ZLS builds
its `build.zig`). `swala --plugin install`
and `update` download a plugin's servers with it, a line each. With `"plugins": { "download_servers": false }` in
your config.json nothing downloads by itself: a bar over the editor asks first ("rust-analyzer isn't installed.
Download it (18.0 MB)?"); a folder's `.swala/config.json` can't change this. The download is checked against its `sha256` and is never
larger than `size`. The program is taken out of it by `format` and put in a folder of its version, then the server
starts:

- `gz`: one gzipped file.
- `tar.gz`, `tar.xz`: the regular file at `program` in the archive.
- `zip`: the entry named `program`, stored or deflated.
- `none`: the download is the program.

Downloads live apart from the plugin, in `$XDG_DATA_HOME/swala/servers/<plugin>/<program>/` (else
`~/.local/share/swala/...`; with neither, nothing is offered): a folder per version, `<version>-<sha256's first 12
digits>` (only the digits without a `version`), and a file `current` naming the one that runs. A download goes into a
folder of its own first and becomes a version once it's whole, so one cut short never runs. When a plugin update pins
another version, it's downloaded the same way (or the bar offers it: "rust-analyzer 2025-02-03 is out (18.0 MB).
Download it?"); it's put beside the
one running, which keeps going, and is used the next time the server starts (Restart, a restart after it stops, or
swala's next start; a server with packages, `with`, at swala's next start). Older versions are deleted at the next start
unless another swala still runs them. A plugin's old `bin/` from before swala 0.11 is moved into a version once.

A Node.js server published on npm whose script needs the files beside it says `"unpack": "all"` with a `tar.gz`
or a `zip`: the whole package is unpacked into the version's `<name>.pkg/`, without its top folder when every entry is
under one (npm's `package/`; an archive with several at its root, as Eclipse JDT LS's, is unpacked as it is), and
`<name>` is a link to `program` in it (`"program": "langserver.index.js"`). A package installed again replaces the old one whole.
Links in a package, a tar's or a zip's, are passed over and never written (a bundled Java's `legal/` copies of its
licenses); execute bits are kept.
An archive of up to 512 MiB and 65,536 entries is taken, unpacked to at most 2 GiB for a `tar.gz` (unpacked as it's
read, so none of it is held in memory) or 1 GiB for a `zip` (read whole); paths that leave the folder are refused.

A server that needs other packages beside it lists them in `with` (at most 4), each a gzipped tar with its own
`name`, `url`, `sha256` and `size`:

```jsonc
"with": [ { "name": "typescript", "url": "https://registry.npmjs.org/typescript/-/typescript-5.9.3.tgz",
            "sha256": "<64 hex digits>", "size": 4377468 } ]
```

They're downloaded first, one after another ("Downloading typescript-language-server (1 of 2, typescript)…"), each unpacked whole into
the version's `<name>.with/<package>/`, and then the program. The offer counts all of them in its size. In the server's
`settings`, `${download:<package>}` is that package's folder, so a server can be told where it is:
`"settings": { "tsserver": { "fallbackPath": "${download:typescript}/lib/tsserver.js" } }`. When the plugin's own copy
is what would run and a package isn't there (it was installed before the plugin brought one), the download is offered
again. Packages with dependencies of their own aren't resolved: each is taken as it is published.

A server's `untrusted_settings` (an object) are laid over its `settings` while the folder open isn't trusted, so it
runs none of the folder's code; the typescript plugin's point `tsserver.path` at its own TypeScript
(`"untrusted_settings": { "tsserver": { "path": "${download:typescript}/lib/tsserver.js" } }`). They win over
your own settings for that server there. A package they name that isn't installed keeps the server from starting in
such a folder, whichever program would run, and its download is offered; one that nothing fills (the server
has no download, as one of your own) keeps it from starting there.

A download that fails or is cancelled is said once, in a notice with Try Again (and in the log), and isn't tried again
until you press it, run `retry_server_downloads` or Reload Plugins, or start swala again; what it fetched so far is
kept for that. The command line leaves Node.js, a catalog's server and plugins turned off to the window. The bar, when it asks, shows progress with Cancel; Not Now holds until swala
restarts.
The file is checked against its SHA-256 again as it's unpacked. Once it's installed, the bar's notice says whether the
server is running; one that didn't start (a folder mounted `noexec`, say) is said apart, with the log saying why.
`url` must be `https://`, and a bad entry is left out with a warning in the log.

One language has one server, the first plugin's by id (another plugin's server for it is left out, warned in the
log; config.json picks one). A server that says `"role": "add-on"` runs beside it instead (Emmet's beside CSS's, at
most 4 a file): it's told of the file and its edits, its diagnostics are kept apart from the main server's and its completions are merged with the main server's; hover, definitions, references, renames, formatting and
code actions only ever go to the main server. One picked in config.json as a language's own server
(`"css": "emmet:emmet-language-server-css"`) runs as that alone, and one whose plugin is turned off stops.

A server's diagnostics come either way LSP allows: pushed by the server (`textDocument/publishDiagnostics`) or pulled
by swala (`textDocument/diagnostic`, for a server that offers `diagnosticProvider`, as JetBrains' kotlin-lsp does).
swala asks once for each text it sends, an ask for an older text cancelled; an answer for a text changed since is
dropped and asked again, and `workspace/diagnostic/refresh` asks every open file again. Other files' reports in an
answer are shown on those files when they're open.
`"role": "main"` is the default.

A server that says `"json_schemas": true` is VS Code's JSON language server (`vscode-json-language-server`): swala
tells it to fetch no schema itself (`handledSchemaProtocols: []`) and answers its requests for them
(`vscode/content`) as [Configuring › JSON schemas](configuring.md#json-schemas) says, and gives it its settings
VS Code's way (`json.validate`, `json.format`, `json.schemas` as `{ fileMatch, url }`).

A server whose program is a Node.js script says `"runtime": "node"`. swala then runs the plugin's own copy with
Node.js: the `node` on `PATH` when it's version 22.22.2 or later (typescript-language-server 6.1.0's minimum,
compared whole), else swala's own. When there's neither, the bar offers to download Node.js (a pinned release from
nodejs.org, checked against its SHA-256) into `~/.local/share/swala/runtimes/`, shared by every plugin. Only the `node` program is installed, not npm. A program
found on `PATH` runs as it is. swala's Node.js is nodejs.org's glibc build: on a musl system such as Alpine it isn't
offered, and swala says to install Node.js 22.22.2 or later yourself. `node --version` is given 2 seconds.

A Java or Kotlin server says `"runtime": "java"`. Its `command` is the JVM's command line, `${runtime}` first in place
of the program, and its `download` is unpacked whole (`"unpack": "all"`); `${package}` in its arguments is that
unpacked package's folder, and `${storage}` (in any server's command or settings) a folder of its own for the
plugin and the project, `~/.local/state/swala/storage/<plugin>/<hash of the folder>/`, made when the server starts
(JDT LS's `-data` workspace). A download entry's `vars` (at most 8, names of `a-z`, `0-9`, `_`, one-line values)
give `${download.<name>}` in the server's command and settings that system's value, as JDT LS's configuration folder:

```json
"x86_64-linux": { "url": "…", "sha256": "…", "size": 50600952, "format": "tar.gz", "unpack": "all",
  "program": "plugins/org.eclipse.equinox.launcher_1.8.0.v20260804-1928.jar", "vars": { "config": "config_linux" } }
```



```json
"runtime": "java",
"command": ["${runtime}", "-Xmx1G", "-jar", "${package}/plugins/launcher.jar"]
```

swala runs it with `$JAVA_HOME/bin/java` when `JAVA_HOME` is an absolute path, else the `java` on `PATH`, each when
`java --version` says feature release 21 or later (given 2 seconds; Java 8 has no `--version` and is passed over).
Both come from the same environment as `PATH`, the folder's `env` only once it's trusted. When there's neither, swala
downloads its own Java (Eclipse Temurin's 21 JRE, about 52 MB, pinned with its SHA-256; Alpine's build on musl) into
`~/.local/share/swala/runtimes/java-<version>/`, by itself as a server's download, shared by every plugin. A program of
the server's name on `PATH` isn't used: a system's wrapper takes other arguments. A debugger or composer can't say
`"runtime": "java"`. A `binary.path` for such a server names the server's own program (its command's first word), not
a Java: to pick the Java, set `JAVA_HOME`.

Instead of `download`, a server can describe a `catalog` that swala asks which build fits when it's offered. The zig
plugin's, for ZLS, picks the build that matches the Zig on `PATH`:

```json
"catalog": {
  "ask": ["zig", "version"],
  "url": "https://releases.zigtools.org/v1/zls/select-version?zig_version=${answer}&compatibility=only-runtime",
  "build": { "url": "/${arch}-${os}/tarball", "sha256": "/${arch}-${os}/shasum", "size": "/${arch}-${os}/size",
             "version": "/version", "message": "/message" },
  "minisign": "RWR+9B91GBZ0zOjh6Lr17+zKf5BoSuFvrx2xSeDE57uIYvnKBGmMjOex",
  "format": "tar.xz",
  "program": "zls"
}
```

- `ask` (optional): a program found on the folder's `PATH` and its arguments, run in the folder open, off the window's
  thread, for at most 5 seconds. Its output, trimmed, is `${answer}`: 1 to 64 of `A-Z a-z 0-9 . _ + -`, else
  nothing is asked. It isn't run in a folder you haven't trusted; with no folder open, only when you press Download.
- `url`: the question, an `https://` URL whose host is written out (no variable in it). It takes `${answer}`
  (percent-encoded; only with `ask`), `${os}` and `${arch}` (`linux`, `x86_64` or `aarch64`).
- `build`: where the build is in the catalog's JSON answer, as JSON pointers (RFC 6901, `/a/b`; `${os}` and
  `${arch}` in them): its `url` (`https://`), `sha256` (64 hex digits) and `size` (bytes, up to 512 MiB), and
  optionally its `version` (its install folder's name, `<version>-<sha12>`) and `message` (a string there is the
  catalog's "no build", said as it is).
- `minisign`: the public key the builds are signed with, required. The build's signature is fetched from
  `signature_url` (default `${url}.minisig`; it takes `${url}`, `${version}`, `${os}`, `${arch}`) and must hold
  under that key, its trusted comment naming the file: a signature for another file, such as an older release, is
  refused.
- `format` and `program`: as a download's.

A catalog described wrong is left out, warned with what's wrong, and the server is found on `PATH` alone. When the
`ask` program isn't there, the catalog has no build, or its answer doesn't read, the bar says so. Try Again after a
signature that didn't hold, or didn't come, asks the catalog afresh.

> [!WARNING]
> A catalog given by name, as the old `"catalog": "zigtools"`, is refused the same way: write the object out.

A linter runs when a file opens, when it's saved, or both. Each line of its output (stdout, then stderr) that its
`pattern` matches is a problem, shown in the Problems panel, the gutter and as an underline like a language server's.
The pattern is swala's regex with named groups:

- `line` is required.
- `column`, `end_line` and `end_column` are optional. They count from 1, columns in characters. With no column, the
  problem marks its whole line; with no end, the word at the column.
- `severity` reads `error`, `warning`, `info`/`note` or `hint`. Without one, the problem is a warning.
- `message` is optional (else the whole line), as is `code` (shown after the message).

A new run's problems replace the last run's. Each run has 5 seconds, and its exit code doesn't matter. A run still
going when the next one is due is run again once it ends. A result for text changed since its run began is dropped.
The `linters` setting turns them off per language. Linters run only on files in a trusted folder, open or not: many read the config beside the file as code. A file opened before its folder was trusted is linted once it is. A linter turned off while it runs has its result dropped.

A debugger (`debuggers`) is a debug adapter: a program speaking the [Debug Adapter
Protocol](https://microsoft.github.io/debug-adapter-protocol/) on stdin and stdout, started for launch configurations of
its `type` ([Launch configurations](configuring.md#launch-configurations)); the first enabled plugin's by id when two
bring the same type. `runtime: "node"` runs its own copy with Node.js, as a language server's. Its `configurations`
(at most 8, each a one-line `name` and `request` launch or attach; its `type` the debugger's) are offered for files of
its `languages` after the folder's own, and run in a folder not trusted too. One not installed says its
`install_hint`; downloading one comes later.

A runner (`runners`, at most 16) runs a file's entry point: the code lenses Run and Debug above each match of its
grammar's `runnables` query whose pattern says `(#set! tag <the runner's tag>)` (`@run` the node, its line the lens's;
`@symbol` its name, `${symbol}`; `(#set! parent <kind>)` keeps only those whose `@run` node's parent is of that
kind, such as `source_file` for a top-level one). Patterns are looked for at most 4 levels below the root, in the
lines shown and around them. Its `command` is a program on PATH or `bin/<name>`, its arguments filled as launch
configurations' are (`${file}`, `${fileDirname}`, `${workspaceFolder}`, `${symbol}`…), and an argument that is
`${args}` alone becomes the arguments you gave it, one each. It runs in a new terminal, without a shell, in the
folder open, and only when the folder is trusted. `debug` is a launch configuration (its `type` a debugger's) for
Debug: its `args`, `env` and `cwd` are what Run would be given; there is no build step before it yet. swala's own Zig
grammar has a runnables query for `main` (tag `zig-main`) and for each `test` (tag `zig-test`).

A runner whose tag ends `-test` runs tests: its lenses are Run Test and Debug Test, a string `@symbol` has its quotes
taken off, and `${test}` (in `command` and in `debug`'s strings) is the test's name. Its output is kept; `all` (a
command as `command` is) adds Run All above the file's first test, run with `${symbol}` empty, and `result_pattern`
(a regex of at most 1024 bytes with `test` and `status` groups, over each line of the output) gives each test's own
result: a status starting `pass`, `ok` or `success` passed, `fail`, `error`, `not ok` or `panic` failed (any case),
others (skipped) left out. Without one the run's exit is the result of what it ran.

A composer (`composers`, at most 8) is an agent: a program speaking the [Agent Client
Protocol](https://agentclientprotocol.com/) on stdin and stdout, which reads, edits and runs code in your folder at
your request. `runtime: "node"` runs its own copy with Node.js. Its `install_hint` is shown under Start as
`Needs <program>: <hint>`, and said again when it isn't installed. `default`
puts it first among the composers offered, and only a plugin swala ships may say so (in one you install it's left
out, warned). A plugin of composers is best `off_by_default`: what an agent does is asked for, not given. Composers
are shown and started by the composer view ([Composer](composer.md)).

A formatter is given the file's text on stdin and writes the formatted text on stdout, run in the folder open. It has
5 seconds, and its output may be at most 8 times the input and 16 MiB. A non-zero exit, or output that isn't UTF-8,
changes nothing, and the first line it wrote on stderr is shown. With no formatter for a language, Format Document
asks its language server. As linters, a formatter runs only on files in a trusted folder (prettier, for one, runs a
`.prettierrc.cjs` beside the file); elsewhere Format Document says why, and a save with `format_on_save` saves the
file unformatted.

Formatters and linters start in the environment their program was found in (the login shell's, the folder's, config's
`env`), in a process group of their own: at the 5 seconds, it's killed with whatever it started, even one that closed
its output and kept running.

A grammar is a [tree-sitter](https://tree-sitter.github.io/) parser compiled as a shared library, at
`grammars/<name>/<arch>-<os>.so` in the plugin's folder (`x86_64-linux.so`, `aarch64-linux.so`; `.dylib` and `.dll`
elsewhere), with its queries. swala comes with JSON, Zig and Markdown (and colors XML and SVG with a simple lexer until a plugin brings a grammar for them); other languages are grammar plugins, so swala
stays small and only the languages you use are loaded: a grammar is loaded the first time a file in its language
opens, and Markdown fences and other languages' injections find it by name. One that won't load (a missing library,
a missing symbol, an ABI the runtime doesn't take), or whose highlights query doesn't compile, is colored by its
`lexer` rules instead, and the log says why; so is one that crashed swala last time, and every one in a static
musl build of swala, which can't load libraries (the releases link glibc and load them). A grammar with a language's
name swala or an earlier plugin has already is left out. Grammars are native code running inside swala: only
plugins in the folders above are loaded, never a project's own. On Linux and Windows each grammar library is tried first in a
child process of its own, `swala --plugin probe <library> <symbol>` with its queries on stdin: loaded, its language
function called, its ABI checked, its queries compiled and a sample parsed, within 2 seconds. Only one that passes is
loaded into swala; one that fails, crashes or hangs is colored by its `lexer` rules, said once in the window and in
Output's `Grammars` channel, and never brought into swala. The probe catches a library that fails or crashes while
loading, compiling its queries or parsing its sample; one that passes is parsed in swala from then on, so a grammar
that crashes only on some later text still takes swala down (and is turned off at the next start).
The answer is kept in `~/.cache/swala/grammars.txt` (on Windows `%LOCALAPPDATA%\swala\grammars.txt`) by the library's path, size and time, so a library is tried once
per version; a probe that ran out of time is tried again at the next start. A grammar with `lexer` rules and no
`highlights` (`.env`'s) has no library: its files are colored by those rules alone.

`"conceal": "values"` (with `key_value`) hides each key's value, from after the sign to a comment or the line's end,
as bullets, a bullet a column; the lines with a caret show theirs, so you can edit them. Copying copies the real text.
The eye in the status bar ("Show Values", a toggle button for screen readers) or Toggle Concealed Values in the
palette (`toggle_conceal`) shows a file's values until you hide them again; `conceal` false in config.json shows them everywhere.
Concealing keeps values off the screen (screen shares, someone looking over your shoulder); the file itself is as it
was.

`swala --plugin check <folder>...` checks plugins as swala reads them and as the
[plugins repo](https://github.com/forinda/swala-plugins) takes them: every problem is printed with its place and the
exit status is 1 on any. Beyond the manifest, it wants `authors` and `tags`, a grammar library for each target the
repo builds (`x86_64-linux`, `aarch64-linux`), each at most 32 MiB, the one for this system loading, and the
queries compiling; and the folder no more than an install takes (128 MiB unpacked, 4096 files and folders). The
largest grammars fit well: SQL's library is 13.6 MB, C++'s, C#'s and Kotlin's 5–6 MB, each built in seconds. A
grammar's `source` (`{ "repository": "https://…", "rev": "<40 hex>", "path": "src" }`) is what the repo builds it
from. It reads each plugin as one you install, so a composer's `default` is a problem; `--shipped` reads them as
swala's own. Loading a grammar runs its code: check only plugins you would install. A swala that can't load grammar
libraries (a static musl build) says so as a problem for each grammar, so its check never passes: check with
a release build on glibc Linux (another machine, a VM or a container) or on Windows.

Plugins sit between the machine's settings and yours: a plugin's server replaces the shipped or machine one for its
language, and yours replaces the plugin's. Two plugins with a server for one language: the first by id is used, and
the log says how to pick the other by its full name, `<plugin>:<server>`:
`"language_servers": { "rust": "other-rust:ra" }`. `"plugins": { "disabled": ["rust"] }` turns a plugin off
without removing it. A plugin that is `off_by_default` stays off until `"plugins": { "enabled": ["claude"] }` names
it; `disabled` wins over `enabled`. A plugin whose manifest is wrong, or whose `swala` range leaves this version out, is left out
and the log says why; the plugins in use are logged at the start.

### A plugin's settings

A plugin can declare settings of its own in `contributes.settings`, a small part of JSON Schema:

```json
"settings": {
  "title": "Pets",
  "properties": {
    "pets.kind":   { "type": "string", "enum": ["cat", "dog"], "enum_titles": ["Cat", "Dog"], "default": "cat", "description": "Which pet walks in the panel." },
    "pets.speed":  { "type": "integer", "minimum": 1, "maximum": 10, "default": 3 },
    "pets.sleepy": { "type": "boolean", "default": true },
    "python.analysis.typeCheckingMode": { "type": "string", "enum": ["off", "basic", "strict"], "default": "basic", "server": "pyright" }
  }
}
```

Keys start with the plugin's id or a language it contributes, then a dot. Types are `boolean`, `number` and
`integer` (`minimum`, `maximum`), `string` (`enum` with `enum_titles`, `max_length`), `array` of strings and
`object` of strings (`"additionalProperties": { "type": "string" }`, at most 64 entries: the JSON plugin's
`json.schemas`, edited in config.json, the settings window counting its entries); every
setting has a `default`; a `description` is one line of plain text; at most 64 a plugin. One that's wrong is left out
and the log says why.

Their values go in config.json like any setting (`"pets.kind": "dog"`), so layers, Reset and "Set by you" work as for
the rest; a value that doesn't fit its setting is warned of and the default used. In the settings window, the plugin's
entry under Plugins in the sidebar (or Plugins › the plugin › "<title> settings") opens a page of them, under the plugin's icon, name and version (Show details opens its details tab): a switch, a number field within its bounds, a list of the
choices, or a text field. A folder's own `.swala/config.json` can set them only once the folder is trusted (a server
may run what they name). A plugin turned off keeps its values in config.json.

Settings with `"server"` are that language server's: it reads them through `workspace/configuration` (each key's
dots as nested objects) and is told of a change (`workspace/didChangeConfiguration`). A code plugin reads its own with
the `setting(key_ptr, key_len, out_ptr, out_cap)` import (the value as JSON, its length returned; -1 for a key it
hasn't), and its optional `settings_changed` export is called when they change.

## Language plugins

swala itself colors JSON, Markdown and Zig, and runs no language server or composer of its own. Language support
comes from plugins in the [index](https://github.com/forinda/swala-plugins), installed from the Plugins view or with
`swala --plugin install <id>`. When you open a file swala knows but has no server for (a `.zig`, a `.json`), or one
it can't color (a `.ts`), the suggestion bar offers its plugin. These five used to come with swala and live in the
index now:

- **TypeScript** (`typescript`): `typescript-language-server` for `.ts`, `.mts`, `.cts`, `.tsx`, `.js`, `.mjs`,
  `.cjs` and `.jsx` files, and their colors (TypeScript and TSX). It uses the project's own TypeScript from
  `node_modules`, else TypeScript 5.9.3 downloaded with it. It also brings TypeScript 7's own language server
  (`tsc --lsp`, its servers named `typescript-7`, `typescript-7-tsx`, `typescript-7-js` and `typescript-7-jsx`):
  picked per language (`"typescript": "typescript:typescript-7"`), or through TypeScript: Select TypeScript
  Version…, it runs TypeScript 7.1.2's native `tsc`, downloaded on Linux (x86_64 and aarch64) and needing no Node.js;
  elsewhere a `tsc7` on `PATH` or the server's `binary.path`. The status bar shows the TypeScript in use ("TS 5.9.3"),
  its description where it comes from (the project's, swala's, the settings'); pressed, the versions.
- **Emmet** (`emmet`): `emmet-language-server`, its abbreviations offered as completions in HTML, CSS, SCSS, Less,
  SVG and XML. It isn't suggested by file (it adds to each language's own server): install it from the Plugins view.
- **JSON** (`json`): VS Code's JSON language server for `.json` and `.jsonc` files: each checked against its
  `$schema` or a `json.schemas` entry, with completion and hover from the schema, and formatting. swala's own files
  get swala's schemas ([Configuring › JSON schemas](configuring.md#json-schemas)).
- **Zig** (`zig`): ZLS for `.zig` and `.zon` files. The `zls` on `PATH` is used first.
  Otherwise swala offers to download the ZLS build that matches your Zig from zigtools, checked by its signature.
  From swala 0.11.0, no ZLS runs without the plugin, even one on `PATH`, unless your own `language_servers`
  sets one (`"zig": { "command": ["zls"] }`, [Configuring](configuring.md)).
- **Claude** (`claude`), off by default: Claude as a composer, through Claude's Agent Client Protocol adapter
  (`claude-agent-acp`, from npm: `npm install -g @agentclientprotocol/claude-agent-acp@0.119.2`, Node.js 22 or
  later). Turn it on with its switch in the Plugins view, or `"plugins": { "enabled": ["claude"] }`. A
  `plugins.enabled` naming a plugin that isn't installed has the suggestion bar offer it, once the index is
  fetched (even with `plugins.suggest` off: you named it).

Each server is found on `PATH` first. If typescript-language-server isn't there, swala offers to download its pinned
release from npm, with TypeScript 5.9.3 for projects that have none, and then Node.js too if there's none on `PATH`
(version 22.22.2 or later). Emmet's and the JSON server come with libraries of their own, so they are installed
with npm (`npm install -g @olrtg/emmet-language-server`, `npm install -g vscode-langservers-extracted`), as their
install hints say, and need Node.js and npm on `PATH`.

What swala downloaded for these before they moved, in `$XDG_DATA_HOME/swala/servers/<id>/` (else
`~/.local/share/swala/servers/<id>/`), is kept: install the
plugin again from the index and it uses that download until swala fetches the version the plugin pins.

### Distribution plugins

A distribution may still ship plugins in `share/swala/plugins/` (each folder of `$XDG_DATA_DIRS`); a plugin of the
same id in your plugins folder replaces one. `swala --plugin check --shipped <folder>` checks one as a
distribution's. A newer swala's archive unpacked over an older one's prefix leaves the older one's
`share/swala/plugins/` behind: delete it, or those old copies keep loading (swala notices the folder go, as it
notices any plugin folder come or go).

## Installing plugins

The **Plugins** view (`Ctrl+Shift+X`, View › Plugins, or its button in the activity bar) is swala's plugin
marketplace, in the side bar in the explorer's place:

- **Installed** lists your plugins and the distribution's, each with its icon, its version and what it says it does;
  "Off" when it's turned off, "Update" when the index has a newer version.
- **Browse** lists what the indexes offer that isn't installed, with the icons the index names (fetched once into
  `~/.cache/swala/plugin-icons/`, each checked against its SHA-256).
- The search field matches name, id, description, tags and publisher, and takes filters: `@installed`, `@enabled`,
  `@disabled`, `@updates`, `@builtin` (the distribution's), `@tag:<tag>` and `@contributes:<kind>` (`grammars`,
  `language_servers`, `formatters`, `linters`, `themes`, `icon_sets`, `file_types`, `settings`, `panels`, `composers`). The filter
  button beside it adds them.
- A plugin pressed opens its details in a tab, a preview the next one replaces; a double press or Enter keeps it.
  The tab's top row is its icon, name and version, who made it, what it does, where it comes from and the swala
  versions it works with. Below it: Update or Install, a **…** menu (Remove (a distribution's can only be turned
  off), Open README in the Markdown preview, its settings in the settings window), its tags, and a switch turning it
  on or off (`plugins.disabled`; for a plugin off by default, `plugins.enabled`, and "Off by default" among its
  facts). Then two tabs: **General**, its `README.md` and everything it contributes, and
  **Settings**, its settings with their values and where each is set. A plugin from an index other than swala's own
  is asked about before it installs. A distribution's plugin is offered the index's version whenever the two differ
  ("Install <name> <version> over the built-in", also under `@updates`): it installs as your copy, which is used
  over the built-in one.
- A plugin that brings file icons has **Use as file icons** in its details (pressed while its set is in use), and one
  that brings themes **Use theme…** (the theme picker over its themes alone): each writes `icon_set` or `theme` to
  your config.json. Installing or turning one on asks in a notice: "Use Vivid's file icons?" (Use, Not Now). With
  the plugin whose set is in use turned off or removed, swala's own icons are drawn, and that's said.

Settings' sidebar lists the plugins with settings; its **Plugins** row shows this view.

A plugin's **icon** (`"icon"` in `plugin.json`) is a path in its folder to an SVG or a PNG of at most 256×256, at most
64 KiB. An SVG keeps its own colors (`currentColor` is the theme's text color) and draws what swala's icons draw:
paths and shapes, solid fills and strokes, no text, images, gradients, masks or filters. It's shown in the list, larger
at the top of the details tab, and in the tab itself (an SVG; a PNG's tab shows the fallback). A plugin without one,
or whose icon doesn't load, is drawn by what it contributes: a theme a palette, a language its files' icon, an icon
set a file tree, others a puzzle piece. `swala --plugin check` reads the icon as the view does and says what's wrong.
An index offers a plugin's icon as `"icon": { "url": "https://…", "sha256": "<64 hex digits>" }`.

An install takes effect at once: no restart. So does one from the command line (`swala --plugin install`, `update`,
`remove`) while swala runs: it watches the plugins folders and says what changed ("Plugins: installed gruvbox-theme
1.0.0."). A plugin's files edited by hand are used after `reload_plugins` ("Developer: Reload Plugins" in the palette). A panel's `.wasm` rebuilt at the same path is the exception
while its panel runs: that code keeps running until swala starts again (a module at another path starts afresh). The archive's SHA-256 is checked against the index before anything is
written, it is unpacked into a hidden folder, its manifest read as swala reads it, and only then moved into
`~/.local/share/swala/plugins/<id>/`; an interrupted install leaves nothing behind. Paths outside the plugin's folder
and links in an archive are refused.

From a terminal: `swala --plugin install <id>`, `swala --plugin update <id>`, `swala --plugin remove <id>`,
`swala --plugin list`.

The index is `plugins.sources` in config.json, the [plugins repo](https://github.com/forinda/swala-plugins)'s by
default, fetched over HTTPS at most once a day and kept in `~/.cache/swala/plugins/index.json`;
`reload_plugins` and `swala --plugin update` always fetch it, and `swala --plugin install <id>` fetches it again when the id isn't in
the kept one (a plugin published since). Add your own index
(`https` only) to `sources`; a plugin whose id the plugins repo also has comes from the plugins repo. Plugins from any
other source are marked "Not reviewed: from <host>" and install only once you confirm. A plugin's grammars and
code run inside swala: install only plugins you trust. Agents and remote clients can list plugins, never install
them.

## Suggestions

When a file is shown that swala can't color, or whose language has no server, swala suggests the plugin that would,
from the plugins index (`index.json` of the [plugins repo](https://github.com/forinda/swala-plugins)'s releases),
read from `~/.cache/swala/plugins/index.json` (`$XDG_CACHE_HOME/swala/...`) and never fetched for this. The first
plugin by id whose `file_types` or `files` match the file (or whose `languages` name its language), that fits this
swala and isn't installed or turned off, shows in a bar over the editor: Download opens its archive, to unpack into
the plugins folder (Install, where the Plugins page can, installs it as above); Don't Suggest keeps it from being suggested again (`~/.local/state/swala/plugin-suggestions`);
closing it is "not now". A plugin is suggested at most once a run, one at a time. `"plugins": { "suggest": false }`
turns suggestions off. `list_plugins` tells agents what's installed and suggested; they can't install plugins.
