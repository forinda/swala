# AGENTS.md

Guidance for AI agents (and humans) working in this repo.

## What this is

swala is a code editor written in Zig on [zui](https://github.com/forinda/z-ui), the UI kit built from scratch
alongside it (window system protocols, renderer, fonts, text layout and widgets, all our own). swala grew up inside
the z-ui repository and moved here (forinda/z-ui#322); its history came with it. Docs live on the website,
https://forinda.github.io/z-ui-website/ (editor pages: Editor core, Regex, Performance). Status: pre-alpha, nothing
stable.

## Commands

Zig 0.17. zui is a package dependency pinned to a release (`build.zig.zon`, zui v0.5.0): a change on zui's main
never breaks swala; swala moves to a new zui release when it chooses to.

- **A new zui release:** `zig fetch --save=z_ui git+https://github.com/forinda/z-ui#vX.Y.Z`, then follow zui's
  CHANGELOG.md for what to rename (its breaking lines say what to write instead). Check the `.z_ui` entry after: when
  it was a `.path`, `zig fetch --save` keeps that key and writes the URL into it; it must read `.url` and `.hash`.
- **Working on zui and swala together:** clone zui beside swala and build with `--fork=../z-ui` (any `zig build`
  command), which uses that checkout instead of the pinned release, uncommitted changes included. Once the zui
  change is released, move to that release.

```sh
zig build test                        # swala's tests
zig build test --fork=../z-ui         # the same, against a local zui checkout
zig build run -- <file>               # run swala
zig build run -Ddebug-server -- <file> # with zui's debug server (a Unix socket for tests and agents)
zig build bench                       # benchmarks (release build): JSON lines on stdout, a table on stderr
zig build bench -- --check src/bench/budgets.zon  # held to their budgets, as CI runs it (exit 1 past any)
zig fmt src tools build.zig           # format; CI checks with --check
```

Run `zig fmt --check src tools build.zig` and `zig build test` before calling work done.

## Layout

| Path | What |
|---|---|
| `build.zig` | executable `swala` (`src/main.zig`) and `bench` (always ReleaseFast) on the `zui` module of the `z_ui` dependency, with tree-sitter from `vendor/` and libc (`addTreeSitter`); the version from `build.zig.zon` (`swala --version`, checked by `zig build test` on Linux); third-party licenses installed into `share/licenses/swala/`; the desktop entry and icon installed into `share/applications/` and `share/icons/hicolor/scalable/apps/` (`assets/`); `zig build test` also runs `swala` with two files, and with none, in no environment (exit 1 and the no-display message on stderr: past the arguments to the window) |
| `assets/` | `logo.svg` (installed as the app's icon), `io.github.forinda.swala.desktop` (the desktop entry: `Exec=swala %F`, `StartupNotify`, `Icon` the app id, text MIME types; checked by a test in `main.zig`) |
| `CHANGELOG.md` | what changed per release (Keep a Changelog), generated from PR titles by the release PR |
| `tools/changelog.zig` | the changelog from the commits (the same file as zui's): `next` (main's first-parent log since the last tag → the next version's section in CHANGELOG.md, the version in build.zig.zon), `notes` (a version's section: release notes), `breaking`; tested in `zig build test` |
| `tools/release.sh`, `.github/workflows/release.yml`, `changes.yml` | on every push to main: `publish` (tag and release the zon's version if unreleased, nothing at 0.0.0; with static musl Linux archives, AppImages (`appimagetool` and its runtimes pinned by version and SHA-256) and `.deb`s (`dpkg-deb`; licenses in `usr/share/doc/swala/copyright`) for x86_64 and aarch64 built from the tagged commit, the install prefix plus musl's and Zig's licenses, and `SHA256SUMS`), `dist DIR` (those files from HEAD, nothing published: CI's `package` job, the x86_64 AppImage unpacked and run for `--version`; the amd64 `.deb` installed, run and removed in Debian, lintian), `propose` (the release PR on `release/next`, in a worktree, with the change files gathered and deleted); on PRs: `check-pr` (a `!` title brings a change file); runs for real only in CI, `RELEASE_DRY_RUN=1` elsewhere |
| `.changes/` | change files: a PR's changelog text in place of its title (`README.md` says how) |
| `licenses/` | notices for data compiled in that isn't under `vendor/` (Unicode, X11 keysyms), installed with the rest (`README.md`) |
| `docs/releasing.md` | how a release happens, the first one, dry runs |
| `tools/gen_fold.zig` | regenerates `src/regex/fold_tables.zig` from the UCD's `CaseFolding.txt` (statuses C and S; URL in its header) |
| `src/bench/`, `bench_main.zig` | `zig build bench`: `stats.zig` (median, min, max, spread as median absolute deviation; a JSON line per result; `Counting`: an allocator counting bytes in use, their peak, allocations), `suite.zig` (`Bench`: frames after typing and scrolling on 1 MB/100 MB/1 GB files, startup cold and warm (`startup.Startup.init` and a first headless frame in a home of its own, `Home`: config, a theme file, keymap.json, 1200 fonts as hard links dated an hour back; `startup_warm_1MB/<phase>` per phase and the first frame's build, render, present; self-checked: the warm start's catalog cached, the cold one's scanned), `font_catalog_cold`/`_warm`, heap per open file, find MB/s, project search over a tree, reparse after an edit; generated inputs kept in `.zig-cache/bench`; self-checks that each did its work; `tiny` scale in tests), `bench_main.zig` (the exe, always ReleaseFast: `--filter`, `--samples`, `--warmup`, `--dir`, `--tiny`; `--check <budgets.zon>` exits 1 past a budget, naming it, `--summary <file.md>` a Markdown table of each number beside its budget, `--propose` budgets for the numbers just measured; everything allocated counted, `stats.Counting`: allocations per operation and peak KiB in each result); `budget.zig` (#27: `Budget` per benchmark: best sample (at most ms or bytes, at least MB/s), allocations per operation, peak KiB; `check`: past any, no budget, or a budget for no benchmark in a full run; a startup's phases need none; `summary`, `propose`: times 10× (a tenth for MB/s), counts and bytes a quarter over), `budgets.zon` (the budgets, changed on purpose in the PR that moves a number; `zig build test` checks it names every benchmark of a full run, `Bench.list_only`, and nothing else); CI job `bench` (ubuntu-latest: `--check`, the table in the job summary, JSON and table as the `bench` artifact) |
| `src/project/` | project search: `glob.zig` (gitignore-style globs: `*`, `?`, `[..]`, `**`, linear), `ignore.zig` (`Rules`: .gitignore lines scoped to their folder, negation, last match wins), `walk.zig` (the files to search: ignore files read per folder, hidden files, `.git` and links skipped, include/exclude globs, sorted), `search.zig` (`Search`: a coordinator thread walks, workers search files (open buffers as they are), results polled per frame, capped, stopped by a newer search; each file's `Version`: the buffer's op count or the file's `Document.Disk`), `replace.zig` (`apply`: a finished search's matches replaced per file in one step through `Files`, files changed since refused, clean files saved) |
| `src/regex/` | swala's regex engine, a search linear in the text (iterating every match can be quadratic: `ponytail:` in `Regex.zig`): `syntax.zig` (parser: Perl classes, `\p{..}`, groups, lazy and counted repetition, flags `imsx`; backreferences and lookaround refused with an error naming them; bounded), `class.zig` (code point sets, case closing by simple case folding, orbits in `fold_tables.zig`), `compile.zig` (Thompson program), `pike.zig` (Pike VM with captures, explicit stack), `literals.zig` (prefix prefilter, required literal), `input.zig` (haystacks in pieces: `Bytes`, `Pieces`, a rope; UTF-8 across pieces), `Regex.zig` (`compile`, `Matcher.find`/`group`/`iterator`, `Options.stop`: a flag that ends a search early, checked by the VM and every scan for literals (at least once a MiB); tests: a span table also run over 1-byte pieces, random patterns checked against a backtracking reference) |
| `src/syntax/` | syntax trees: `tree_sitter.zig` (binding to the vendored C runtime: `Parser` reading any `len`/`leafAt` text in place (the rope), UTF-8 only, 4 GiB limit; `Tree`, `Node`, `Query` with a `Diagnostic`, `QueryCursor` (byte range, captures); `memory`: tree-sitter's allocator hooked to count bytes in use; grammars compiled in: JSON, Zig, Markdown (block and inline), their `highlights_*`/`injections_*`; `Parser.setIncludedRanges` for embedded languages; the raw API as `c`); `Syntax.zig`: a buffer's tree kept in step with its op log (`update`: each op as a `Tree.edit`, reparse with the edited tree, report the changed ranges and the edited text); `Background.zig`: that tree parsed on a worker thread per document (`submit` ops and a snapshot, never waiting; a newer submit cancels the parse through the progress check; `take` the published tree and changed ranges; `done` calls `Ui.wake`; limits: `max_bytes` cap and `budget_ms` per parse, after which it gives up (`gaveUp`), crash flags raised around each parse); `lexer.zig`: a per-language lexer (comments, strings, numbers, Markdown headings and code spans), one line at a time, for when tree-sitter isn't used (`Highlights.useLexer`); `crash.zig`: crash flags per language in the state dir (`crashed-<language>-<pid>`, up while parsing; a flag left by a process that's gone turns that grammar off at the next start; `Names.install`: SIGINT/SIGTERM/SIGHUP remove ours), `stateDir`; `highlight.zig`: `Highlighter` (a highlights.scm over a byte range: predicates `#eq?`/`#match?`/`#any-of?` and `#not-` forms evaluated here with our regex, others leave their pattern out; overlapping captures: the smaller node wins, then the pattern written first), captures styled by the theme (resolved once per capture: `Highlighter.styles`), `Highlights` (spans per line for the view, cached until the tree or text changes, old spans moved through edits the tree hasn't seen; injections parsed lazily for what shows, over their content's bytes, painted over the host), `Set` (each language's highlighter and parser, made on first use), `#lua-match?` translated to our regex; `languages.zig`: the grammars swala has, `detect` (extension, else a `#!` line or Emacs/Vim modeline), `byName` (injections, fenced code info strings) |
| `src/` | swala (`main.zig`: `swala [file]...` (none: an untitled document; several: the first opened, the rest named in the window, `sayNotOpened`, and the log), `Startup.init` (startup.zig) for the set-up, `SWALA_STARTUP_EXIT=1` (the run ends once the first frame is shown, for `hyperfine`), the startup line logged once the first frame is shown (`App.timeStartup`); the window (its app id `io.github.forinda.swala`, `app_id`, brought to the front with a launcher's `XDG_ACTIVATION_TOKEN`; why it can't open, `noWindow`: on stderr per case what's wrong and, on a second line, what to do, then exit 1: no `XDG_RUNTIME_DIR`, no `WAYLAND_DISPLAY`, no socket at its path, a socket nothing answers at, a path too long, a missing interface; tested from the errors zui gives in those environments), zui's AT-SPI bridge for screen readers, the desktop's settings through its portals (high contrast for the window's colors, not yet the syntax colors (#55), reduced motion, caret blink; the theme stays config.json's: `follow_system` off), a minimum window size (240×120); `startup.zig` (#26): `Startup.init`: config.json, fonts (the catalog through zui's `scanCached` in `cacheDir`: `$XDG_CACHE_HOME/swala/fonts.cache`, else `~/.cache/swala`; `catalogFor`), theme, syntax set-up and crash flags, the file (`error.CannotOpen`, `open_error`), the view and keymap.json, as `main` and the startup benchmark run them; `Phases`: nanoseconds per `Phase` (config, fonts, theme, syntax, file, view, keymap, window, servers, run, first frame), formatted as the `startup` scope's info line; `log.zig`: `SWALA_LOG` filter and log lines; `config.zig`: config.json (font, theme, `Options`: tab width and line numbers, per-language tab width, `file_types`), `set_option`; `jsonc.zig`: lenient JSON (comments, trailing commas) with line:column errors; `commands.zig`: the command registry (every command's name, description and JSON Schema of its arguments, `list_json` built at compile time from `Editor.Command`; `run` as any author; `no_args`: the commands the palette offers); `remote.zig`: `swala --remote`, JSON-RPC over a Unix socket in `$XDG_RUNTIME_DIR` (`list_commands`, `run_command`: a command's JSON result or a failure, `Reply`), served on a thread, commands run while no frame is built; `files.zig`: the files open (`Files`: each a Document with its highlighting and parse, opened once, kept; `find` by the document's real path, `open`, `untitled`), `View.show` puts one in the window; `project_panel.zig`: project search below the text (Ctrl+Shift+F: query, options, file globs, replacement with a preview per row, Replace all; results as a list, Enter opens the file at the match; `search_project`, `project_results`, `replace_project`); `watch.zig`: a thread polling a file's mtime, waking the UI on change (config.json reloads); `theme.zig`: swala's `Theme` (zui's plus a theme file's capture names), `resolve` (capture name → style by longest dotted prefix, aliases like `boolean` → constant), `load` (JSON theme files: `inherits`, `palette`, `ui`, `syntax`; read defensively), `pick` (config.json's `theme`), `themesDir`; `lines.zig`: lines of the rope by number or estimate, visible lines and columns for drawing only what shows (`columnsFrom`: ASCII a byte at a time, the grapheme segmenter from the first byte that isn't); `rope.zig`: immutable balanced tree over owned or mapped (`mmap`) text, snapshots shared across threads (atomic counts), newlines counted in the background (a `Done` callback when finished), snapshots, `save` via temp file + rename; `mapped.zig`: file mappings that survive other programs truncating the file (SIGBUS handler maps zeros over the fault); `Buffer.zig`: edits as operations (author, replica, Lamport clock), anchors, undo/redo per author; `selection.zig`: cursors and selections, multi-cursor, moves by grapheme and column, typing as one undo step; `Editor.zig`: headless core, per-author selections, named `Command`s, JSON for agents; `find.zig`: find queries (literal, whole word, case, regex) compiled to our regex, replacement templates (`$1`, `${name}`), `Finder` (matches kept through edits, searched again on a worker thread over a rope snapshot, stopped by a newer query or edit); `find_bar.zig`: the find bar above the text, zui's (`zui.widgets.findBar`; Ctrl+F, Ctrl+H: query, options as toggle buttons (Alt+C/W/R), count as a status node, previous/next (Enter, Shift+Enter, F3, Ctrl+G), replace one/all; swala's Alt+Enter selects every match, Ctrl+Alt+Enter replaces all from the query field too; keys the bar takes don't also run their bindings: `passes`; it opens at once, not sliding in, so typing right after Ctrl+F lands in it); `Document.zig`: an Editor over a file, or `untitled` (no file: titled "Untitled", `save` refused with `Untitled`), save (refuses files changed on disk), `saveAs` (a path the dialog chose: that file from then on, a file replaced keeping its permissions), modified state via `Buffer.mark`; `keymap.zig`: key strokes and chords bound to actions (commands, save, `set_option`), `Keymap.default` (Ctrl+Shift+P: `open_palette`), `shortcut` (a command's keys as text), keymap.json layered over it (`load`, `apply`: bad bindings reported and left out, reloaded on change); `view.zig`: the window's view of the Editor: lines, line numbers in zui's gutter (`zui.widgets.gutter`; the caret's line in the text color; a click on a number selects its line), carets, selections, keys and clicks as commands; syntax colors from `View.syntax`; lines with right-to-left text laid out whole (one run, tab stops kept) and hit-tested with `zui.text.hit`; `say`: a notice in zui's info bar above the text (a status for info, an alert for warnings; from the second frame, so screen readers hear it come), closed by its button or Escape in the text; Ctrl+S on an untitled document asks where through zui's save dialog (`Frame.chooseFile` `.save`, `saveAs`), the document that asked saved where the answer says (`saveTo`: a file open in another document refused; a save that works closes a save notice); no portal, a dialog that failed or a save that failed: a notice in words, the text kept; a modified untitled document isn't left for a project search result; `swala --remote save` on it: `Untitled`) |
| `vendor/` | third-party code swala builds from source (tree-sitter's runtime, grammars); `README.md` lists versions, licenses and how to update; zui never links it |
## Rules

- **From scratch.** No third-party dependencies but zui (ours) and tree-sitter (decided in forinda/z-ui#251): its C
  runtime and grammars are vendored in `vendor/` (see its README) and built by `build.zig`, which links libc into
  swala (the system libc, dynamically). Adding any dependency is a deliberate change discussed in an issue first.
- **zui stays a UI kit.** What swala needs from zui that isn't there yet goes to zui as a general piece (an issue in
  forinda/z-ui), not editor code in the kit. Editor-only code lives here.
- **Untrusted input is parsed defensively.** Files opened in swala, config and theme files, clipboard data, project
  trees and git data are bounds-checked: malformed input returns an error, never reads out of bounds or panics.
- **Editor foundations for AI and collaboration:** buffer edits are operations with an author and replica id,
  positions are anchors, every action is a named command, the editor core runs headless.
- **Fast everywhere,** not only while typing; claims are measured (`zig build bench`, numbers in the PR).
- **Tests first.** Write the failing test, watch it fail, then implement. Bug fixes start with a reproducing test.
  Behavior that can't run in CI is verified by hand on a real system (zui's debug server) and said so in the PR.
- **Docs change with the code.** A change to behavior or what is built comes with a website pull request
  ([forinda/z-ui-website](https://github.com/forinda/z-ui-website)); the two link each other.
- **Explain as you go.** Every file starts with the license header (`// SPDX-License-Identifier: MIT`) and a `//!` header saying what it does and linking the
  spec it follows. Public declarations get `///` docs.
- **Logging.** `SWALA_LOG` picks levels per scope, `SWALA_LOG_FILE` where they go (`src/log.zig`).
- **Keep it small.** Deliberate shortcuts get a `ponytail:` comment naming the limit and the upgrade path.
- **Changelog.** A PR's line in the changelog is its change file (`.changes/<name>.md`, optional) or else its
  title, gathered at release (`tools/changelog.zig`). Titles are conventional commits written for users; one that
  breaks what users rely on (config or keymap keys, keybindings, command names, flags) has a `!` and must add a change
  file saying what to do instead (CI: `changes.yml`). Nothing to add to `CHANGELOG.md` by hand; a note on a whole
  release can go under `[Unreleased]`. Releases: `docs/releasing.md`.
- **Code style** as zui's [CONTRIBUTING.md § Code style](https://github.com/forinda/z-ui/blob/main/CONTRIBUTING.md#code-style).

## Work tracking

Epics (label `epic`) hold stories (label `story`) as sub-issues; every story belongs to one milestone (swala v0.1.0
first). One branch and one PR per story: `<issue>-short-name`, PR body says `Closes #<issue>`. Issues from before
the move were transferred from forinda/z-ui; closed ones stayed there and still show under their epics.

## Agents

Claude Code setup in `.claude/`:

- **Agents** (`agents/`): `planner` (read-only; returns a story's plan, decisions for the maintainer first) and
  read-only reviewers: `ui-reviewer`, `a11y-reviewer`, `editor-reviewer` (commands, keymaps, undo, large files),
  `zui-boundary` (editor code stays here; zui needs become zui issues).
- **Skill** `skills/story/SKILL.md`: a story from issue to PR, and which reviewers run for which changes.
- **Hooks** (`settings.json`, scripts in `hooks/`): `zig fmt --check` on each edited `.zig` file; a refusal of
  `git commit` and `gh` text naming projects outside this work; for the planner and reviewers (in their frontmatter),
  `read-only-bash.sh`: Bash commands that only read. `.claude/settings.local.json` is yours, gitignored.

The UI reviewers read the [Desktop UI review checklist](https://forinda.github.io/z-ui-website/design/ui-checklist).

## Commits and PRs

Conventional commits with a scope (`feat(find):`, `fix(view):`, `docs:`, `test:`…). AI attribution lines
(`Co-Authored-By`, "Generated with") are fine.
