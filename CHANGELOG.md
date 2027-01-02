# Changelog

What changed in each release of swala. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may change what you rely on (config keys, keybindings, command names), and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

## [0.12.0] - 2027-01-02

### Added

- agents and Jupyter kernels on Windows (v0.14 batch) ([#698](https://github.com/forinda/swala/pull/698))
- **diff:** long lines scroll sideways in the diff view ([#703](https://github.com/forinda/swala/pull/703))
- **jupyter:** kernels on Windows ([#696](https://github.com/forinda/swala/pull/696))
- **composer:** agents on Windows ([#695](https://github.com/forinda/swala/pull/695))
- **debug:** the debugger on Windows: stdio and debugServer adapters, runInTerminal in a terminal tab ([#687](https://github.com/forinda/swala/pull/687))
- **run:** Run File, Run Selection, entry points, test runs and tasks on Windows ([#688](https://github.com/forinda/swala/pull/688))
- **terminal:** the terminal runs on Windows through a pseudo-console ([#682](https://github.com/forinda/swala/pull/682))
- **lsp:** language servers on Windows ([#678](https://github.com/forinda/swala/pull/678))
- **syntax:** grammar plugins on Windows ([#677](https://github.com/forinda/swala/pull/677))
- **remote:** --remote and --wait on Windows ([#675](https://github.com/forinda/swala/pull/675))
- **format:** formatters and linters on Windows ([#674](https://github.com/forinda/swala/pull/674))

### Fixed

- CodeRabbit's third review of the v0.14 batch ([#704](https://github.com/forinda/swala/pull/704))
- CodeRabbit's second review of the v0.14 batch ([#702](https://github.com/forinda/swala/pull/702))
- CodeRabbit's review of the v0.14 batch ([#700](https://github.com/forinda/swala/pull/700))
- **run:** an untitled file's run copy is deleted when its tab closes ([#694](https://github.com/forinda/swala/pull/694))
- a drive's root trusted, and relative paths under it ([#692](https://github.com/forinda/swala/pull/692))
- CodeRabbit's second review of the v0.13 batch ([#691](https://github.com/forinda/swala/pull/691))
- CodeRabbit's findings on the v0.13 batch: Windows formatters jobbed before they run, a slow server's output let go as written, the socket's folders checked for junctions ([#685](https://github.com/forinda/swala/pull/685))
- **breakpoints:** lines counted once through the text after a big edit ([#665](https://github.com/forinda/swala/pull/665))

### Other

- v0.13 batch: formatters, --remote, grammars, language servers and the terminal on Windows ([#684](https://github.com/forinda/swala/pull/684))
- v0.13 batch: docs catch-up, breakpoints follow big edits in one pass ([#667](https://github.com/forinda/swala/pull/667))

## [0.11.0] - 2026-12-31

### Added

- **view:** audio files played in their tab ([#660](https://github.com/forinda/swala/pull/660))
- **view:** a video's fullscreen fills the window in its aspect; a video left pauses ([#657](https://github.com/forinda/swala/pull/657))
- **lsp:** pull diagnostics (textDocument/diagnostic), so servers that only answer when asked show their problems ([#653](https://github.com/forinda/swala/pull/653))
- **plugins:** a server's package unpacked whole from a zip or an archive without a top folder, and ${storage} ([#651](https://github.com/forinda/swala/pull/651))
- **view:** videos played in their tab with zui's video player ([#656](https://github.com/forinda/swala/pull/656))
- **release:** a Windows zip in each release: swala.exe for x86_64-windows, what isn't there yet said (#615) ([#635](https://github.com/forinda/swala/pull/635))
- **git:** a file's or folder's history, each revision's change, compared or restored ([#648](https://github.com/forinda/swala/pull/648))
- **git:** blame annotations in the gutter and a selection's line history, as git log -L ([#647](https://github.com/forinda/swala/pull/647))
- **git:** git lenses above each symbol, its latest change and its authors ([#646](https://github.com/forinda/swala/pull/646))
- **git:** blame, inline at the caret's line and in the status bar, with Open Commit (#575) ([#645](https://github.com/forinda/swala/pull/645))
- **run:** tasks.json, Run Task, Run Build Task and task lenses on scripts and targets (#574) ([#644](https://github.com/forinda/swala/pull/644))
- **debug:** Run Test and Debug Test on tests, with results and reruns (#573) ([#643](https://github.com/forinda/swala/pull/643))
- **run:** Run File and Run Selection in a terminal, per language ([#642](https://github.com/forinda/swala/pull/642))
- **debug:** Run and Debug on entry points, with run configurations ([#641](https://github.com/forinda/swala/pull/641))
- **lsp:** code lenses above lines, run by a press or from a menu ([#640](https://github.com/forinda/swala/pull/640))
- **files:** auto save after a delay, on focus change or on window change ([#639](https://github.com/forinda/swala/pull/639))
- **files:** Save As, Save All and Close Folder ([#638](https://github.com/forinda/swala/pull/638))
- **lsp:** "runtime": "java" runs Java and Kotlin's servers on JAVA_HOME's or PATH's Java 21, else swala's own Temurin JRE ([#634](https://github.com/forinda/swala/pull/634))
- **plugins:** a server's catalog described in its plugin's manifest ([#623](https://github.com/forinda/swala/pull/623))
- **view:** drag a tab or file to a side of the editor for a new group; groups stack in rows ([#621](https://github.com/forinda/swala/pull/621))
- **files:** open files changed on disk are read again ([#618](https://github.com/forinda/swala/pull/618))
- **view:** move views between the side bars and the panel ([#619](https://github.com/forinda/swala/pull/619))
- **tabs:** page tabs get the tab menu: close, close others, to the right, all, split right, move to group ([#620](https://github.com/forinda/swala/pull/620))
- **lsp:** downloaded servers kept per version, updates offered beside the one running ([#613](https://github.com/forinda/swala/pull/613))
- **Plugin language servers download by themselves**: in a trusted folder, the first file of a language whose plugin pins a server swala doesn't find downloads it (and Node.js when one needs it), its progress in the status bar, pressed to cancel; `swala --plugin install` and `update` download them too. `"plugins": { "download_servers": false }` in config.json asks first, as before. ([#617](https://github.com/forinda/swala/pull/617))

### Changed

- **Breaking:** **A plugin's `"catalog": "zigtools"` is no longer read**: a language server's `catalog` given by name is refused (warned, the server found on `PATH` alone). Write the catalog object in its place, as the plugins guide (docs/plugins.md) shows. ([#629](https://github.com/forinda/swala/pull/629))
- **Breaking:** **Language support comes only from plugins**: swala no longer ships the `typescript`, `emmet`, `json`, `zig` and `claude` plugins, nor runs `zls` by itself for Zig files. Install them from the Plugins view, the suggestion bar opening a file offers, or `swala --plugin install typescript` (and `emmet`, `json`, `zig`, `claude`). What swala downloaded for them in `~/.local/share/swala/servers/` is kept and used. swala still colors JSON, Markdown and Zig. A `language_servers.zig` with only a `binary` and no plugin below it no longer runs `zls`: install the zig plugin or give it a `command`. If you unpacked an archive over an older one, delete its `share/swala/plugins/` folder, or the old copies keep loading. ([#624](https://github.com/forinda/swala/pull/624))
- **explorer:** showing the side bar again keeps its tree, not walking the folder each time ([#630](https://github.com/forinda/swala/pull/630))
- Built on zui v0.20.0 ([#654](https://github.com/forinda/swala/pull/654))

### Fixed

- **plugins:** a damaged or hostile server download can no longer freeze swala on what follows its archive, nor grow its variables without end; a broken MP4's length no longer crashes the status bar ([#662](https://github.com/forinda/swala/pull/662))
- **plugins:** a streamed tar.gz's every header counted against its limits, and no name kept per header ([#658](https://github.com/forinda/swala/pull/658))
- **hover:** code blocks as each language server writes them ([#632](https://github.com/forinda/swala/pull/632))
- Reload Plugins tries grammars a crash flag turned off again; Copy All, Clear and the terminal menu's Copy, Clear say what they did ([#606](https://github.com/forinda/swala/pull/606))
- **view:** the side bar's title button brings back the view it hid, and with no folder open shows the explorer's Open Folder page ([#610](https://github.com/forinda/swala/pull/610))
- swala.exe compiles for Windows up to zui's window ([#616](https://github.com/forinda/swala/pull/616))

## [0.10.1] - 2026-12-28

### Fixed

- **lsp:** each missing server's install notice shown in turn, and two programs of one name told apart ([#602](https://github.com/forinda/swala/pull/602))
- **lsp:** a server that isn't installed is said once a run, not again each time a plugin is turned on or off ([#600](https://github.com/forinda/swala/pull/600))
- **lsp:** a language server that isn't installed is said without forking: no zombie left per try ([#597](https://github.com/forinda/swala/pull/597))

## [0.10.0] - 2026-12-28

### Added

- **terminal:** split terminals side by side and a New Terminal with Profile dropdown ([#591](https://github.com/forinda/swala/pull/591))
- **notes:** What's New after an update, from the changelog built in ([#590](https://github.com/forinda/swala/pull/590))
- **settings:** Keyboard Shortcuts page, recording and editing keymap.json ([#589](https://github.com/forinda/swala/pull/589))
- **view:** layout buttons, Customize Layout and a switch for each piece of the window ([#584](https://github.com/forinda/swala/pull/584))
- **files:** New Window and Open Folder in New Window ([#582](https://github.com/forinda/swala/pull/582))
- **plugins:** musl systems get a download's musl build, or none, not glibc's ([#581](https://github.com/forinda/swala/pull/581))
- **edit:** snippets with tab stops, from your snippet files and plugins
- **edit:** toggle line and block comments
- **settings:** watch the folder's .swala/config.json
- **view:** a secondary side bar right of the editor ([#555](https://github.com/forinda/swala/pull/555))
- **view:** the panel on the left or right of the editor ([#554](https://github.com/forinda/swala/pull/554))
- **view:** the palette as one box: > commands, : go to line, @​ and # symbols, ? the prefixes ([#553](https://github.com/forinda/swala/pull/553))
- **lsp:** JSON schemas: a built-in json plugin, remote $schema fetched by swala in trusted folders, schemas for swala's own files ([#550](https://github.com/forinda/swala/pull/550))
- **view:** image viewer: images open as pictures, zoom and pan ([#549](https://github.com/forinda/swala/pull/549))
- **lsp:** choose a folder's TypeScript version; TypeScript 7's own server ([#548](https://github.com/forinda/swala/pull/548))
- **explorer:** drag and drop files and folders into, around and out of swala ([#546](https://github.com/forinda/swala/pull/546))
- **explorer:** a file and folder menu: reveal, terminal, find in folder, cut, copy, paste, rename, delete to the trash ([#544](https://github.com/forinda/swala/pull/544))
- **tabs:** a tab's menu: close saved, keep open, pin, split right, move to group, reveal in explorer, copy breadcrumbs path, and the file's own items ([#545](https://github.com/forinda/swala/pull/545))
- **explorer:** files and folders colored by their git status ([#538](https://github.com/forinda/swala/pull/538))
- **editor:** line_height, a multiple of the font's height, per language and for the terminal ([#541](https://github.com/forinda/swala/pull/541))
- **emmet:** Emmet in SVG and XML files, colored as XML ([#534](https://github.com/forinda/swala/pull/534))

### Fixed

- review of the v0.10 batch, second round: a held button let go in its split, long profile names, the image test on slow runners ([#595](https://github.com/forinda/swala/pull/595))
- review of the v0.10 batch: shortcuts, keymap.json edits, split terminals, What's New ([#594](https://github.com/forinda/swala/pull/594))
- **view:** the #588 review: chrome toggles written as asked, Welcome's buttons in any group, no file actions on a plugin page, tabs kept while hidden, layout buttons clear of start-side window buttons
- **view:** the notice card above the bottom dock, left of a panel on the right ([#560](https://github.com/forinda/swala/pull/560))
- PR #568 second review round
- PR #568 review findings
- **rope:** files under 4 MiB are read into memory, so another program rewriting one can't scramble its colors and hints
- **edit:** snippets bound the work as well as the output, and a stop's crossed ends read as empty
- **edit:** snippet review findings: output budget, stop bias, $0 kept, clipboard wait, Escape keeps selections
- **edit:** only the comment toggles' refusals are toasted by View.run
- **edit:** comment toggles refuse in words from keys and Vim; block toggle joins carets and keeps its selection
- **typescript:** fail closed on an untrusted overlay's unfilled package
- **typescript:** an untrusted folder runs swala's tsserver, not the project's
- **explorer:** the name field losing the focus cancels it empty, else makes it
- **settings:** moved between a tab and its own window, the page keeps its scroll ([#543](https://github.com/forinda/swala/pull/543))
- PR #556 review findings
- **info:** a long row cut to the terminal's width, the art kept beside ([#539](https://github.com/forinda/swala/pull/539))
- **diff:** a change's Roll back and Stage outlined, read as buttons ([#540](https://github.com/forinda/swala/pull/540))
- **composer:** the install hint names its program and wraps ([#535](https://github.com/forinda/swala/pull/535))

## [0.9.0] - 2026-12-25

### Added

- **composer:** mentions at the caret, as chips ([#530](https://github.com/forinda/swala/pull/530))
- **plugins:** composers in plugins; Claude's ACP agent built in, off by default ([#522](https://github.com/forinda/swala/pull/522))
- **composer:** the composer in the side bar ([#523](https://github.com/forinda/swala/pull/523))
- **composer:** an agent's file reads and writes through swala's buffers, with Review and Undo ([#524](https://github.com/forinda/swala/pull/524))
- **composer:** an agent's terminals through the integrated terminal ([#525](https://github.com/forinda/swala/pull/525))
- **composer:** sessions kept per folder and reopened ([#526](https://github.com/forinda/swala/pull/526))
- **composer:** @​ mentions and the agent's / commands in the input ([#527](https://github.com/forinda/swala/pull/527))
- **acp:** an Agent Client Protocol client and a session's transcript, headless ([#520](https://github.com/forinda/swala/pull/520))
- **terminal:** find in the scrollback; filter Output and the Debug Console
- **menus:** right-click menus for the text, the gutter and the terminal
- **search:** Search in the side bar, next to the Explorer
- **diff:** open the file from the diff view
- **diff:** a new file shows its lines added, Untracked or Added; Roll back deletes an untracked one when asked ([#490](https://github.com/forinda/swala/pull/490))
- zui v0.13.0: on X11 when there's no Wayland, F10 alone the debugger's ([#485](https://github.com/forinda/swala/pull/485))

### Fixed

- **search:** the Search side bar paints its background; acp fs tests skipped off Linux ([#528](https://github.com/forinda/swala/pull/528))
- PR #507 review findings
- **search:** on Windows, a match in an open file follows its edits
- **terminal:** bound a find step's walk past matches that don't pass
- **fonts:** fallbacks for the text and the terminal, so CJK, symbols and emoji draw
- **git:** bound a commit's tree when flattening it
- **scm:** read git status when a folder opens, not only when Source Control shows
- **terminal:** the text cursor over its grid only, so the panel's divider shows the resize cursor

## [0.8.0] - 2026-12-24

### Added

- **view:** one bottom dock: a tab per panel, the shown panel's actions in its strip ([#369](https://github.com/forinda/swala/pull/369))
- **view:** right-to-left lines past 4 KiB laid out from the part in view: carets, selections and clicks where the letters are ([#333](https://github.com/forinda/swala/pull/333))
- **debug:** the Debug Console, values on hover while paused, and a debugger's program run in a terminal tab ([#327](https://github.com/forinda/swala/pull/327))
- **debug:** the Run and Debug view: pause, step, call stack, variables and watches; the paused line shown; Edit Breakpoint ([#326](https://github.com/forinda/swala/pull/326))
- **debug:** launch configurations from .swala/launch.json and plugins' debuggers, started as a debug session with your breakpoints ([#325](https://github.com/forinda/swala/pull/325))
- **debug:** breakpoints in the gutter: F9 and a click left of the numbers, kept through edits and per folder, commands for agents ([#324](https://github.com/forinda/swala/pull/324))
- **breakpoints:** breakpoints per file kept through edits, hidden with a deleted line and back with its undo, the setBreakpoints arguments and answer, persisted ([#324](https://github.com/forinda/swala/pull/324))
- **settings:** User and Folder tabs, the folder's settings written to its .swala/config.json ([#345](https://github.com/forinda/swala/pull/345))
- **editor:** pipe selections through a command (Ctrl+K P), off unless config.json's pipe allows ([#53](https://github.com/forinda/swala/pull/53))
- **lsp:** Ctrl held over a name: underlined, its definition's first lines in a card ([#402](https://github.com/forinda/swala/pull/402))
- **view:** Go to Line (Ctrl+G): the palette on a field for line\[:column\], Enter goes there ([#193](https://github.com/forinda/swala/pull/193))
- **lsp:** add-on servers beside a file's own ("role": "add-on", Emmet's): told of its edits, diagnostics apart, completions merged ([#403](https://github.com/forinda/swala/pull/403))
- **plugins:** Use as file icons and Use theme… in a plugin's details; offered when one is turned on; the set gone said ([#405](https://github.com/forinda/swala/pull/405))
- **lsp:** Peek Definition (Alt+F12): the definition's lines in a panel below the caret's line; Ctrl+click goes to a definition ([#402](https://github.com/forinda/swala/pull/402))
- **settings:** the interface font under Appearance; select_font and select_ui_font in the palette ([#399](https://github.com/forinda/swala/pull/399))
- **terminal:** its own zoom: Ctrl+= and Ctrl+wheel with its keys or over it; a zoom not 100% in the status bar, pressed back ([#398](https://github.com/forinda/swala/pull/398))
- **view:** editor actions at the end of a group's tab strip: Markdown Preview and Open Preview to the Side ([#395](https://github.com/forinda/swala/pull/395))
- **markdown:** code in hover cards, the preview, READMEs and notebooks' Markdown colored by its language (#401, #331)
- **plugins:** an icon set's languages found through config.json's file_types too ([#386](https://github.com/forinda/swala/pull/386))
- **notebook:** outputs shown as the file holds them: text in its ANSI colors, images, errors
- **notebook:** notebook view, cells as editors and Markdown drawn
- **notebook:** read and write .ipynb notebooks, bytes kept
- **scm:** a merge, rebase, cherry-pick, revert or bisect under way shown, with Continue, Skip and Abort ([#428](https://github.com/forinda/swala/pull/428))
- **git:** commit from Source Control: trees, the commit and the branch moved by swala itself ([#328](https://github.com/forinda/swala/pull/328))
- **git:** split and sparse indexes read; written back whole
- **jupyter:** kernels launched and run over Jupyter's messaging protocol
- **jupyter:** a ZMTP connection to a kernel's channel, never blocking
- **jupyter:** kernelspecs found in Jupyter's data folders
- **jupyter:** ZMTP 3.1 frames and Jupyter's signed wire messages
- **view:** merge conflicts tinted, Accept current, incoming or both, Compare, conflicts counted ([#429](https://github.com/forinda/swala/pull/429))
- **view:** a rebase todo as a list of commits to reorder, each command a dropdown; Rebase onto… from the branch picker
- **git:** read a rebase todo as rows and edit it as text
- **cli:** swala --wait opens files and returns once they're closed, so git can use swala as its editor
- **git:** manage remotes: list, add, rename, remove from Source Control's … menu and as commands
- **scm:** worktrees in Source Control, Switch Worktree… and the status bar's branch
- **scm:** stashes in Source Control: list, stash, apply, pop, drop and show
- **git:** fetch tags, prune deleted branches, fetch and push local remotes ([#463](https://github.com/forinda/swala/pull/463))
- **scm:** Pull and Sync in Source Control, "Pull 1, then push 2" ([#453](https://github.com/forinda/swala/pull/453))
- **git:** push tags, delete a remote branch, and follow push.default and push.pushOption
- **git:** pushes send delta-compressed thin packs, and walk only as far back as the remote's history needs

### Changed

- **commands:** compare_conflict beside the other merge conflict commands (#482 review)
- **commands:** the palette's order within each area, the common commands first (#482 review)
- **keymap:** the default keys of each command in its entry; the other presets stay tables ([#482](https://github.com/forinda/swala/pull/482))
- **keymap:** Action made from the command entries; a key runs its command as the entry says, flags for fields, the terminal and the text from it ([#482](https://github.com/forinda/swala/pull/482))
- **view:** the palette's modes a named PaletteMode, built through one exhaustive switch ([#482](https://github.com/forinda/swala/pull/482))
- **commands:** who may run each command in its entry; one check for agents and one for remote clients, stash writes gated for remote clients too ([#482](https://github.com/forinda/swala/pull/482))
- **commands:** each command one entry in its area's file under src/commands/; the registry, palette and dispatch made from them ([#482](https://github.com/forinda/swala/pull/482))
- **scm:** Source Control's line counts look each file up in one flattened HEAD and the sorted index

### Fixed

- **lsp:** a Ctrl+hover's file that Peek Definition reuses stays open when Ctrl is let go
- CodeRabbit's second review of #484
- CodeRabbit review of #484
- **commands:** toggle_panel and toggle_maximized_panel are the person's alone: the panel may come back on its terminal (#369 security review)
- **debug:** a restart waiting for the session to end starts nothing after a Stop or a folder switch, and only in the folder it was asked in (#326 review)
- **debug:** starting a debugger is the person's alone and breakpoint conditions an agent's only in a trusted folder; breakpoints sent again when a request fails; a session ends with its folder; the pause kept on screen; a broken launch.json still offers plugins' defaults (#325 review)
- **debug:** breakpoints kept through a formatter's or a reload's edit, identical lines back each on its own, each toggle said, a ring when disabled, markers in line order, written a second after a change (#324 review)
- **settings:** the folder's note first, Open in the tab row, every Folder row and plugin setting says where its value comes from, the tab panel only with tabs, the focus kept when they go (#345 review)
- **settings:** a folder's .swala/config.json that's a link neither read, written nor opened (#345 review)
- **remote:** #53 review: pipe_selections from a remote client only under pipe "agents", whatever author it names
- **lsp:** #481 review: an agent's peek checked against its own caret; a file let go by an add-on no longer among its add-ons
- **lsp:** #481 review: an add-on known by its plugin and server, picked as a language's own it isn't one too, turned off it stops; completion answers merged after the rows shown, an incomplete list asked again without waiting on add-ons
- #481 review: peek at the asker's caret, whole characters, the caret revealed; signature help hidden by a press outside; font palette cancels a theme preview, no default marked current for a font file; editor actions within their width; code colors follow a scheme switch and keep the cache past its size; icon associations uncached too; a bare icon set name ambiguous isn't in use; a plugin's Use offer kept in the plugins summary
- **view:** a pressed editor action marked by an accent bar, not a fill its icon was under 4.5:1 on ([#395](https://github.com/forinda/swala/pull/395))
- **lsp:** an add-on gets its own settings, never its language's server's; a trust taken back drops add-ons too (#403 review)
- **lsp:** signature help drawn in the window, not a popup that grabs: typing with completion opening beside it ended swala on GNOME
- **settings:** Move into Main Window shows the tab at once; a test of clicks in the settings window at scale 2 ([#407](https://github.com/forinda/swala/pull/407))
- **scm:** #479 review, second round: hooks, rebases and deleted conflicts as git has them
- **notebook:** #479 review: outputs read whole, colors carried across lines, edits kept on failure
- **jupyter:** #479 review: a kernel's start, heartbeat and writes made safe to fail
- **scm:** #479 review: conflicts, Compare and rebases held to the file and HEAD they're of
- **scm:** #479 review: commits and git's operations held to the repository and HEAD they were asked in
- **notebook:** a cell's view keyed by a serial never reused, dropped with the cell
- **format:** a cancel before the program starts isn't lost
- **git:** reflogs and COMMIT_EDITMSG never written through a link; hooks stopped once the folder isn't trusted
- **scm:** rebase onto the chosen ref's commit id, local or remote, never a name git reads as an option
- **git:** sparse expansion bounded by every entry visited; extended flags kept through a split index
- **jupyter:** a kernel flooding PINGs and never reading is given up
- **jupyter:** a 255-byte ZMTP command or property name no longer overflows
- **scm:** Pull stops when fetch wouldn't update the upstream; an open takes the keys only from Review Changes
- **git:** second review pass on #478: prune and upstream as git reads them, ambiguous helper paths, comments, focus
- **scm:** the picker's fast-forward merge holds HEAD's lock too, as Pull does
- **git:** remote rename and remove as git reads the config, and undone when packed-refs is locked
- **git:** the push walk's queue a priority queue; tag pushes size their report by the refs, leave out tags of trees
- **git:** a Windows helper path with spaces and no program extension is passed over, not split at its first space
- **git:** credential helpers' input stops with the fetch, a Windows path helper's words, file://localhost, the user's fetch.prune, a local service's cancel on Windows
- **scm:** pull holds HEAD's lock, goes only to the upstream fetched, stops once cancelled; upstream through the fetch refspecs
- **scm:** stash review fixes: Apply by commit, refs/stash read before git runs, a folder switch ends Drop Stash? and a shown stash, Switch Worktree's palette takes the frame's text
- **remote:** run open notifications, close Review Changes on --wait, Open diff from an inactive group shows its file
- **bench:** pack_write pushes the fixture in a shallow clone
- **git:** a credential helper isn't started once a fetch is cancelled, on every system
- **git:** credential helpers refuse control characters, find git by absolute path on Windows, log no helper's value, and stop when cancelled
- **git:** cancelling a fetch stops a credential helper that's waiting
- **git:** credential helpers run on Windows, without /bin/sh
- **scm:** a branch switch or fast-forward holds HEAD's and the branch's locks across the checkout
- **scm:** a branch switch works out open files' line ending and binary mark again
- **diff:** each editor group keeps its own change block
- **diff:** Guided keeps a change's band when its first row is scrolled off
- **scm:** worktrees named through . or .. aren't listed or trusted, and a long .git file doesn't overrun
- **git:** a cancel stops ssh on Windows too, through TerminateProcess
- **git:** a web remote URL's whole userinfo masked, a token as user name too
- **git:** a password in a remote's URL is never shown or handed out
- **scm:** stashes refuse paths outside the work tree, untrusted repositories and times out of range
- **git:** local remotes only from a trusted folder; followed tags' names kept ([#463](https://github.com/forinda/swala/pull/463))
- **scm:** a pull fast-forwards only the folder and repository it fetched for ([#453](https://github.com/forinda/swala/pull/453))
- **git:** a remote branch is deleted only as confirmed, and a folder's own push options wait for trust
- **view:** pages leave room for the panels below them ([#474](https://github.com/forinda/swala/pull/474))
- **plugins:** the index cache keeps plugins' icons ([#473](https://github.com/forinda/swala/pull/473))
- **terminal:** Ctrl+J toggles the panel instead of running the shell's line ([#472](https://github.com/forinda/swala/pull/472))
- **lsp:** initialize's capabilities sent as objects, so zls and marksman start ([#471](https://github.com/forinda/swala/pull/471))

## [0.7.0] - 2026-12-19

### Added

- **diff:** changes drawn green and red, or in a theme's ui.diff colors ([#425](https://github.com/forinda/swala/pull/425))
- **diff:** a header with the file's status, counts and staged state, Roll back file and Stage file ([#426](https://github.com/forinda/swala/pull/426))
- **diff:** each change a card under git's @​@​ header, with its own Roll back and Stage ([#432](https://github.com/forinda/swala/pull/432))
- **diff:** stage or roll back only the lines selected in a change ([#440](https://github.com/forinda/swala/pull/440))
- **diff:** a Guided layout, bands joining each change to the lines it replaces, » rolls back and + stages ([#443](https://github.com/forinda/swala/pull/443))
- **diff:** a change bar opens HEAD's lines in place in the file, with Roll back, Stage and Open diff ([#445](https://github.com/forinda/swala/pull/445))
- **scm:** each file's +/− counts, Stage, Unstage and Roll back on its row and on each group ([#446](https://github.com/forinda/swala/pull/446))
- **scm:** a branch button and picker: switch, make, rename, delete and fast-forward branches ([#447](https://github.com/forinda/swala/pull/447))
- **git:** receive a pack and index it, from scratch, as git index-pack ([#456](https://github.com/forinda/swala/pull/456))
- **git:** the smart protocol v2 client: pkt-lines, capabilities, ls-refs, fetch ([#457](https://github.com/forinda/swala/pull/457))
- **git:** fetch and push over HTTPS, with git's credential helpers ([#458](https://github.com/forinda/swala/pull/458))
- **git:** fetch and push over SSH, through the system's ssh ([#459](https://github.com/forinda/swala/pull/459))
- **git:** fetch from Source Control, with progress, cancel and autofetch ([#460](https://github.com/forinda/swala/pull/460))
- **git:** push and publish a branch, with a pack written from scratch ([#461](https://github.com/forinda/swala/pull/461))

### Fixed

- **editor:** double and triple click select a word and a line; Ctrl+D adds the next occurrence; Alt+click and add cursor keys that reach swala on GNOME ([#442](https://github.com/forinda/swala/pull/442))
- **scm:** staged lines held to the text they were picked in; Roll back lines linear in the change; an untracked file deleted only when the index read under the lock finds it absent, its open tab closed, as a file's made a link; Roll back all says when its one file changed since it asked
- **git:** one redirect budget for a login's request, and a reused Remote's 401 after a dropped login erases nothing; ssh's stderr reader looks at its stop flag between batches; a sparse file that can't be looked at isn't taken as absent; branch edits refused when the worktree list can't be read; Source Control's paths compared byte for byte off Windows; Roll back all acts on the rows it asked about, an untracked file deleted only under index.lock, a restored file with a stale tab counted as restored; an autofetch says a checked-out branch wasn't updated; Roll back acts on the opening shown, never on hidden text; a switch's stale-tab note comes first and nothing after the checkout fails it; a branch made for a refused switch is kept when another worktree has it out
- **git:** a login's redirects followed by swala, so one dropped on the way (A→B→A) is neither stored nor erased; ssh's stderr reader joined before ssh is reaped, a cancel's pid forgotten first, and a reader that can't start refuses the connection; a sparse file deleted after the switch was planned refuses it; a branch the main worktree has out isn't renamed or deleted from a linked one, whose own branch is
- **branches:** the notice ending a switch keeps what it left stale; a refused switch to a remote branch takes its new local branch back without the config's lock; the view draws in the theme it has this frame
- **scm:** a push goes only to the remote its branch names; a fetch says a checked-out branch isn't updated for that reason; rename refuses a branch another worktree has out; Staged counts the disk's executable bit; revert_file acts only on marks read for the file shown; Source Control's roll back and stage refuse a row whose folder became a link to another
- **git:** ssh's stderr read on a thread while it runs and its end bounded (stopped past a grace, a background holder of stderr not waited for); a sparse file left out and deleted by a switch doesn't refuse it; a deletion staged already doesn't make picked lines ambiguous, each staged replacement checked once; a tracking ref a fetch made during Publish is kept; Create is refused while a push runs
- **git:** a switch checks each path it replaces, deletes or makes is still as planned, under the index lock and before the first write
- **git:** an ssh that says more than a pipe holds still ends: its stderr drained (its last words kept for why) and our end of its output closed before it's waited for
- **git:** a login dropped on a redirect there and back isn't erased or stored; a push Cancel stopped mid-answer is said as unknown, and the tracking ref a fetch moved meanwhile is kept; scp-like URLs with a user before a bracketed IPv6 host; push reads each tree once and lets it go; bench indexes the fixture's pack when the repository has none; an empty XDG_CONFIG_HOME reads ~/.config/git/config for core.sshCommand; an autofetch due during a push doesn't redraw every frame; the diff layout picked is in force at once
- **git:** a branch's config edit is worked out before its ref moves and put back with it on failure; a nested rename's rollback goes in the order the names allow; a branch another worktree has checked out isn't deleted; branch headers with a comment or key after them are found
- **git:** no haves from a shallow repository; a cancel before ssh's pid is known can't be missed; branches: no switch, merge, rename or delete while a fetch or push runs, text typed after a deferred Enter isn't taken in, and another folder opened closes the picker
- **git:** a delta's claimed size can't overflow index-pack's budget; part of a staged replacement picked is refused; a switch checks skipped entries as status does (a FIFO never opened, the executable bit counted), refuses an index whose flags changed since, and writes names as long as a name can be
- **scm:** Roll back all says what it left as it was; hover stays off a change block's lines
- **branches:** Enter right after typing picks from the new list; a branch is made from HEAD as it is; Merge takes the ref chosen and refuses once HEAD moved; a conflict or a held lock stops a switch before files change; a remote branch's name is checked first; tracking not set, tabs left stale and a Delete after another folder opened are said
- **scm:** another folder opened drops the old one's rows and any read made for it; no line counts when the index can't be read; docs say where Publish Branch pushes
- **diff:** an agent's revert_file is its own undo step and leaves the person's selection where it is
- **view:** Shift+double click keeps its anchor while held; a fetch test no longer prints
- **diff:** the staged chip counts the mode and is the shown file's, read again on the focus back; an untracked file can be staged from the header; counts and status letters raised to text contrast
- **staging:** staging lines takes a HEAD line's replacement in the index with it, and a line put after an unterminated last one is a line of its own, as rolling back lines does
- **editor:** Ctrl+D follows its own author's last match while the text is unchanged, never adds a match overlapping a selection, and stops at max_selections
- **scm:** Roll back writes a link as a link and an open file with the index's mode, finds an open file that's gone, never deletes a file staged since it was listed, and touches only the folder open's repository
- **git:** a remote client can't force-push or sync an untrusted folder whatever author it names; trust taken back stops a running fetch or push; a switch never follows a link to take folders away; the status bar's cancel names what it cancels and keeps clear of the server button
- **git:** review of v0.7.0's branches and credentials: a helper's answer ends at its blank line, a redirect's 401 never erases the first server's login, ahead and behind exact, branch edits take their locks first and keep the ref whole, a switch locks the index and reads every blob before it deletes
- **git:** review of v0.7.0's sync: large delta copies read, index-pack's limits and frees, haves only what's stored, agent when offered, quoted config read and written, first url and pushurl, fetch checks before it writes, cancel reaches ssh and HTTPS
- **tabs:** closing the last tab leaves the editor empty, not Welcome and an untitled file swala made itself ([#412](https://github.com/forinda/swala/pull/412))
- **editor:** a binary file opens as a page saying it isn't shown, with Open Anyway, not a screen of stray bytes ([#410](https://github.com/forinda/swala/pull/410))
- **hover:** the hover card stays within the text, never over the panel below it or the tabs above ([#409](https://github.com/forinda/swala/pull/409))
- **plugins:** a built-in plugin is offered the index's version, installed as your copy, so TypeScript's grammars can replace the built-in server-only plugin ([#408](https://github.com/forinda/swala/pull/408))
- **markdown:** the preview stays with its file: another file in the group shows as text, and only Markdown files have one ([#406](https://github.com/forinda/swala/pull/406))
- **plugins:** reload_plugins fetches the plugins index again, so new versions show without waiting a day ([#393](https://github.com/forinda/swala/pull/393))
- **terminal:** the dock's tabs end a gap before New Terminal and Hide, with a divider between them ([#392](https://github.com/forinda/swala/pull/392))
- review of v0.6.3: stand-in initialised, no edits or saves with no text shown, files opened beside the empty group shown, binary page fits, hover card leaves a shrunk text, Install needs a checksum

## [0.6.2] - 2026-12-18

### Fixed

- **cli:** swala --help prints the usage instead of opening a file named --help; unknown options refused ([#389](https://github.com/forinda/swala/pull/389))

## [0.6.1] - 2026-12-18

### Fixed

- **icons:** icon sets match paths, open folders, light variants and languages, 4,096 entries a map ([#384](https://github.com/forinda/swala/pull/384))
- **icons:** glob rules take spaces and UTF-8; a long path's icon kept too

## [0.6.0] - 2026-12-18

### Added

- **settings:** flat rows with their source and key, Open config.json, plugins' icons and a plugin page header ([#378](https://github.com/forinda/swala/pull/378))
- **fonts:** the interface's own font, Inter by default, never the editor's; ui_font and ui_font_size ([#377](https://github.com/forinda/swala/pull/377))
- **themes:** colors for the title bar, activity bar, side bar, panel and status bar ([#375](https://github.com/forinda/swala/pull/375))
- **explorer:** file and folder icons colored by language or tool, a theme's own by kind ([#374](https://github.com/forinda/swala/pull/374))
- **explorer:** new file and new folder, nested paths, refresh and collapse all ([#373](https://github.com/forinda/swala/pull/373))
- **lsp:** the hover shows the whole answer in a card, its Markdown drawn ([#371](https://github.com/forinda/swala/pull/371))
- **plugins:** each plugin's own icon, and its details as a header, actions and tabs ([#370](https://github.com/forinda/swala/pull/370))
- **syntax:** a plugin's grammar checked in a child process first, so one that fails to load is turned off instead of crashing swala ([#365](https://github.com/forinda/swala/pull/365))
- **view:** the Output panel: swala's log, each language server's stderr, plugins' log lines, grammar crashes ([#364](https://github.com/forinda/swala/pull/364))
- **plugins:** a server's npm package unpacked whole, and packages downloaded with it ([#363](https://github.com/forinda/swala/pull/363))

### Fixed

- **lsp:** the hover card stays in the window and shows plain text as written; long Markdown no longer slows swala; New File and New Folder refuse a path through a linked folder ([#381](https://github.com/forinda/swala/pull/381))
- **syntax:** no grammar probed in a build that loads none ([#380](https://github.com/forinda/swala/pull/380))
- **problems:** the panel's Problems, References and Output as tabs, not buttons ([#376](https://github.com/forinda/swala/pull/376))
- grammar plugins load in the released binaries, and never crash a static build ([#354](https://github.com/forinda/swala/pull/354))

## [0.5.0] - 2026-12-18

### Added

- **dap:** a Debug Adapter Protocol client, over stdio or TCP ([#352](https://github.com/forinda/swala/pull/352))
- **plugins:** grammar libraries and plugin folders checked against their budgets ([#351](https://github.com/forinda/swala/pull/351))
- **plugins:** a Plugins view in the side bar, a plugin's details in a tab ([#350](https://github.com/forinda/swala/pull/350))
- **settings:** a sidebar of sections and a search over every setting ([#349](https://github.com/forinda/swala/pull/349))
- **terminal:** profiles, a default profile and Create New Terminal (With Profile) ([#346](https://github.com/forinda/swala/pull/346))
- **terminal:** a font and size of its own, the editor's by default ([#342](https://github.com/forinda/swala/pull/342))
- **hot-exit:** unsaved text backed up as you type, so a crash keeps it ([#341](https://github.com/forinda/swala/pull/341))
- **info:** swala --info and Help › About swala ([#338](https://github.com/forinda/swala/pull/338))
- **terminal:** the cursor in the program's shape, blinking when it asks ([#303](https://github.com/forinda/swala/pull/303))
- **terminal:** bold and italic text ([#302](https://github.com/forinda/swala/pull/302))
- **terminal:** screen readers follow the cursor and hear new output ([#301](https://github.com/forinda/swala/pull/301))
- **terminal:** programs that take the mouse are told its presses, wheel and motion ([#300](https://github.com/forinda/swala/pull/300))
- **terminal:** select and copy text, open links ([#299](https://github.com/forinda/swala/pull/299))
- **terminal:** a terminal dock under the text ([#297](https://github.com/forinda/swala/pull/297))
- **terminal:** the terminal's screen, read by libghostty-vt ([#296](https://github.com/forinda/swala/pull/296))
- **themes:** terminal colors per theme variant, readable by default ([#295](https://github.com/forinda/swala/pull/295))
- **terminal:** a pseudoterminal and the shell on it ([#294](https://github.com/forinda/swala/pull/294))
- **plugins:** Node.js downloaded for Node-based language servers when there's none ([#293](https://github.com/forinda/swala/pull/293))
- **plugins:** ZLS downloaded from zigtools to match your Zig, checked by its signature ([#292](https://github.com/forinda/swala/pull/292))
- **git:** stage and unstage a change or a whole file ([#290](https://github.com/forinda/swala/pull/290))
- **plugins:** TypeScript and Emmet as built-in plugins ([#289](https://github.com/forinda/swala/pull/289))
- **plugins:** linters from plugins, their problems shown as the language server's ([#288](https://github.com/forinda/swala/pull/288))
- **plugins:** formatters from plugins, and format on save ([#287](https://github.com/forinda/swala/pull/287))
- **plugins:** download a plugin's language server when it isn't installed ([#286](https://github.com/forinda/swala/pull/286))
- **lsp:** signature help, symbols, inlay hints, formatting and progress ([#285](https://github.com/forinda/swala/pull/285))
- **lsp:** find references, rename and code actions ([#284](https://github.com/forinda/swala/pull/284))
- **plugins:** settings a plugin declares, on a page of its own, read by its servers and code ([#283](https://github.com/forinda/swala/pull/283))
- **settings:** pick the font and a fallback from the fonts installed ([#282](https://github.com/forinda/swala/pull/282))
- **theme:** a high contrast theme used while the desktop asks for high contrast ([#281](https://github.com/forinda/swala/pull/281))
- **view:** notices in the bottom right corner, over the text ([#280](https://github.com/forinda/swala/pull/280))
- **plugins:** plugins changed from the command line are used while swala runs ([#279](https://github.com/forinda/swala/pull/279))
- **theme:** pick a color theme with a live preview (Ctrl+K Ctrl+T) ([#273](https://github.com/forinda/swala/pull/273))
- **view:** resize the bottom panes; their sizes kept per folder ([#271](https://github.com/forinda/swala/pull/271))

### Fixed

- review fixes for the v0.5.0 batch ([#353](https://github.com/forinda/swala/pull/353))
- **wasm:** compiled code checked against the interpreter before it runs ([#340](https://github.com/forinda/swala/pull/340))
- review of the v0.5.0 batch, twice over ([#343](https://github.com/forinda/swala/pull/343))
- #332's second review: staging at the caret and by mode, probes cancelled, Quick Open's list, watch lists per folder ([#336](https://github.com/forinda/swala/pull/336))
- Node offered by the server's own PATH, plugin code per copy, staging races, broken chords in the terminal (#332 review) ([#335](https://github.com/forinda/swala/pull/335))
- **terminal:** Alt keys, a folder gone, shells reaped after closing, wide characters, OSC colors (#298 review) ([#314](https://github.com/forinda/swala/pull/314))
- plugin settings per plugin, Node.js 22.22.2, Review's staged marks, formatting's author (#298 review) ([#313](https://github.com/forinda/swala/pull/313))
- remote terminals refused; themes, plugins and paste follow what asked (#298 review) ([#312](https://github.com/forinda/swala/pull/312))
- **lsp:** server downloads checked on the bytes unpacked; Node.js on musl and probes bounded (#298 review) ([#309](https://github.com/forinda/swala/pull/309))
- **format:** formatters only in trusted folders; tools bounded, in their environment (#298 review) ([#308](https://github.com/forinda/swala/pull/308))
- **lsp:** stale replies, server failures and workspace edits (#298 review) ([#307](https://github.com/forinda/swala/pull/307))
- **git:** staging can't lose another program's changes or stage a broken index ([#306](https://github.com/forinda/swala/pull/306))
- **plugins:** install fetches the index again when the id isn't in the cached one ([#278](https://github.com/forinda/swala/pull/278))
- **welcome:** a file opened inside the open folder isn't a recent file; the folder is ([#270](https://github.com/forinda/swala/pull/270))

## [0.4.0] - 2026-12-16

### Added

- **view:** file icons on tabs, on zui 0.8.0 ([#253](https://github.com/forinda/swala/pull/253))
- **plugins:** file icons from plugins' icon sets ([#250](https://github.com/forinda/swala/pull/250))
- **plugins:** themes from plugins ([#249](https://github.com/forinda/swala/pull/249))
- **plugins:** a Plugins page in the settings ([#248](https://github.com/forinda/swala/pull/248))
- **plugins:** plugins from other sources, marked not reviewed ([#247](https://github.com/forinda/swala/pull/247))
- **plugins:** install, update and remove plugins ([#246](https://github.com/forinda/swala/pull/246))
- **plugins:** run a plugin's WebAssembly code with API v1 ([#240](https://github.com/forinda/swala/pull/240))
- **plugins:** show a code plugin's panels in the window ([#241](https://github.com/forinda/swala/pull/241))
- **wasm:** read WebAssembly modules, Lime 1, defensively ([#237](https://github.com/forinda/swala/pull/237))
- **wasm:** validate modules and compile bodies for the interpreter ([#238](https://github.com/forinda/swala/pull/238))
- **wasm:** run WebAssembly functions in a bounded interpreter ([#239](https://github.com/forinda/swala/pull/239))

### Changed

- **wasm:** benchmark memory work and a module's start ([#242](https://github.com/forinda/swala/pull/242))
- **wasm:** a 2-3x faster interpreter ([#243](https://github.com/forinda/swala/pull/243))

### Fixed

- **plugins:** review of #256: a put-back gives back only the old copy's bin/, never the archive's
- **plugins:** review of #256: an update's staging waits for its backup, whatever cleanup's batch holds
- **plugins:** review of #256: the index cache written through a temporary file of its own
- **plugins:** review of #256: a failed put-back keeps the backup and the staging for the next start
- **plugins:** review of #256: unreviewed installs confirmed in the bar, one change at a time, interrupted updates put back, the index cached per sources
- **wasm:** review of #244: memory.grow pays for the copy when the memory moves
- **plugins:** review of #244: a plugin panel's input, focus, start and room
- **plugins:** review of #244: no links out of a plugin's folder, segments checked
- **wasm:** review of #244: fuel for memory work, depth, encodings, validation cost

### Other

- **Concealed values**: a `.env` file's values are drawn as bullets except on the lines with a caret; the eye in the status bar or Toggle Concealed Values shows them, and `"conceal": false` turns it off (#254, with the `.env` plugin 0.2.0).

## [0.3.0] - 2026-12-16

### Added

- E42 batch 2: VS Code theme, Markdown preview, install hints, plugin suggestions, completion ([#228](https://github.com/forinda/swala/pull/228))
- **lsp:** completion at the caret, from the language server or the open files' words ([#227](https://github.com/forinda/swala/pull/227))
- **plugins:** suggest the plugin for a file swala can't color or has no server for ([#225](https://github.com/forinda/swala/pull/225))
- **plugins:** a plugin's language server says how to install its program when it's missing ([#224](https://github.com/forinda/swala/pull/224))
- **markdown:** a preview of Markdown files, beside the text or in its place ([#223](https://github.com/forinda/swala/pull/223))
- **theme:** VS Code's Dark Modern and Light Modern colors as the default ([#222](https://github.com/forinda/swala/pull/222))
- **plugins:** grammar plugins, plugin check, lexer-only languages ([#221](https://github.com/forinda/swala/pull/221))
- **plugins:** tree-sitter grammars as plugins, loaded on demand ([#216](https://github.com/forinda/swala/pull/216))
- **plugins:** swala --plugin check ([#218](https://github.com/forinda/swala/pull/218))
- **plugins:** languages colored by lexer rules alone, and file name prefixes ([#219](https://github.com/forinda/swala/pull/219))
- window zoom: Ctrl+Shift+=/-/0 scale the whole window ([#206](https://github.com/forinda/swala/pull/206))
- swala v0.3.0 batch: hot exit, diffs and change bars, vim mode, keymap presets, editor groups, review changes ([#205](https://github.com/forinda/swala/pull/205))
- **view:** change bars in the gutter against HEAD, updated as you type off the frame thread; Alt+F5 and Shift+Alt+F5 go between changes ([#198](https://github.com/forinda/swala/pull/198))
- **view:** the file's changes since HEAD, inline or side by side, syntax colored, changed words marked, unchanged runs folded ([#199](https://github.com/forinda/swala/pull/199))
- **editor:** vim mode over any keymap preset ([#201](https://github.com/forinda/swala/pull/201))
- **view:** Review Changes and per-change revert ([#203](https://github.com/forinda/swala/pull/203))
- **view:** editor groups, and a tab menu to close others and those to the right ([#204](https://github.com/forinda/swala/pull/204))
- **git:** line diffs, Myers in linear space and histogram, with a cost cap, and word diffs within lines ([#196](https://github.com/forinda/swala/pull/196))
- **view:** the swala UI batch: welcome, sessions, title row, activity and status bars, settings tab, icons, source control, trust, environment, tabs ([#182](https://github.com/forinda/swala/pull/182))
- **view:** logo, menus, title and window buttons share one row where swala draws the frame ([#163](https://github.com/forinda/swala/pull/163))
- **view:** preview tab, tabs by recent use, reopen closed tabs ([#180](https://github.com/forinda/swala/pull/180))

### Fixed

- **git:** read packs by any name, as git does: git maintenance's loose-*.pack ([#207](https://github.com/forinda/swala/pull/207))
- **view:** Save while closing an untitled tab saves that tab, not the first untitled one ([#184](https://github.com/forinda/swala/pull/184))
- **view:** CodeRabbit's review of the swala UI batch ([#183](https://github.com/forinda/swala/pull/183))

## [0.2.0] - 2026-12-12

### Added

- **view:** a menu bar: File, Edit, Selection, View and Go ([#125](https://github.com/forinda/swala/pull/125))
- **view:** Open Folder: change the project while swala runs ([#133](https://github.com/forinda/swala/pull/133))
- **view:** tabs for the open files ([#127](https://github.com/forinda/swala/pull/127))
- **view:** quick open: Ctrl+P lists the project's files, Enter opens one in a tab ([#129](https://github.com/forinda/swala/pull/129))
- a new theme or font in config.json applies while swala runs ([#130](https://github.com/forinda/swala/pull/130))
- **view:** File › New and Open… open files in tabs ([#131](https://github.com/forinda/swala/pull/131))
- **view:** the explorer side bar: the project's folders and files as a tree ([#132](https://github.com/forinda/swala/pull/132))
- **git:** read repositories from scratch: refs, loose objects, packs with deltas, the index ([#114](https://github.com/forinda/swala/pull/114))
- **git:** status of the work tree, as git status --porcelain says it ([#115](https://github.com/forinda/swala/pull/115))
- **plugins:** plugins from local folders: language servers and file types ([#106](https://github.com/forinda/swala/pull/106))
- settings in layers: built in, shipped, the machine's, the user's ([#83](https://github.com/forinda/swala/pull/83))
- a settings window for the common settings, saved into your config.json ([#87](https://github.com/forinda/swala/pull/87))
- themes in light and dark pairs, following the desktop's color scheme ([#84](https://github.com/forinda/swala/pull/84))
- syntax colors follow high contrast; theme files' syntax colors checked at load ([#77](https://github.com/forinda/swala/pull/77))
- project search honors the global gitignore ([#75](https://github.com/forinda/swala/pull/75))
- read .gitattributes: binary, generated and vendored files, line endings ([#76](https://github.com/forinda/swala/pull/76))
- ask before closing with unsaved changes ([#71](https://github.com/forinda/swala/pull/71))
- **release:** an AppImage per architecture in each release ([#63](https://github.com/forinda/swala/pull/63))
- **release:** a .deb per architecture in each release ([#64](https://github.com/forinda/swala/pull/64))
- **zui v0.5.0**: the find bar is zui's (icons, tooltips, Alt+C, Alt+W and Alt+R for its options, Ctrl+G to step, a chevron for the replace row; Tab from the query now visits the option buttons before the replace field), line numbers are drawn by zui's gutter (the caret's line stands out; a click on a number selects its line), screen readers see the window over AT-SPI, and the desktop's high contrast and reduced motion settings apply. ([#65](https://github.com/forinda/swala/pull/65))
- swala in the app launcher and the task bar, with its logo ([#58](https://github.com/forinda/swala/pull/58))
- say what's missing when there's no Wayland display ([#59](https://github.com/forinda/swala/pull/59))
- start without a file, and say in the window which files weren't opened ([#61](https://github.com/forinda/swala/pull/61))
- **bench:** hold the benchmarks to budgets in CI ([#67](https://github.com/forinda/swala/pull/67))
- **editor:** selection commands, with a pattern prompt and summaries ([#69](https://github.com/forinda/swala/pull/69))

### Changed

- **Breaking:** **Language servers**: diagnostics underlined and in the gutter, go to definition (F12), hover (rest the pointer;
  Ctrl+K Ctrl+I shows all of it), a problems panel (Ctrl+Shift+M) and the `problems` command; `zls` for Zig when it's
  on your `PATH`, others set under `language_servers` in `config.json` (see the README). **Breaking:** Ctrl+K is now
  the start of the default chord Ctrl+K Ctrl+I, so a plain `"ctrl+k"` binding in your `keymap.json` no longer runs
  (it's reported as shadowed). Bind it to another key, or unbind the chord with `"ctrl+k ctrl+i": null`. ([#68](https://github.com/forinda/swala/pull/68))
- **view:** split view.zig into parts under view/ ([#126](https://github.com/forinda/swala/pull/126))
- first frame fast: the font catalog cached, ASCII columns a byte at a time, each phase of the start timed ([#66](https://github.com/forinda/swala/pull/66))

### Fixed

- **view:** usable controls: palette titles, project search toggles, Save Changes? and panel names ([#113](https://github.com/forinda/swala/pull/113))
- **settings:** a value confirmed in the frame the window closes is saved first ([#110](https://github.com/forinda/swala/pull/110))
- **editor:** text below zui's title bar on GNOME, the settings window closes, a text pointer over the text only, a blinking caret ([#109](https://github.com/forinda/swala/pull/109))

## [0.1.0] - 2026-12-09

### Added

- release binaries for Linux (x86_64, aarch64) and swala --version ([#34](https://github.com/forinda/swala/pull/34))

### Fixed

- **build:** the read-only hook takes only GitHub REST paths and known gh flags ([#44](https://github.com/forinda/swala/pull/44))
- **build:** the read-only hook splits words as the shell does ([#43](https://github.com/forinda/swala/pull/43))
- **build:** read-only agents held to commands that read ([#42](https://github.com/forinda/swala/pull/42))
- **build:** stacked pull requests each get a changelog line ([#40](https://github.com/forinda/swala/pull/40))

[Unreleased]: https://github.com/forinda/swala/compare/v0.12.0...HEAD
[0.12.0]: https://github.com/forinda/swala/releases/tag/v0.12.0
[0.11.0]: https://github.com/forinda/swala/releases/tag/v0.11.0
[0.10.1]: https://github.com/forinda/swala/releases/tag/v0.10.1
[0.10.0]: https://github.com/forinda/swala/releases/tag/v0.10.0
[0.9.0]: https://github.com/forinda/swala/releases/tag/v0.9.0
[0.8.0]: https://github.com/forinda/swala/releases/tag/v0.8.0
[0.7.0]: https://github.com/forinda/swala/releases/tag/v0.7.0
[0.6.2]: https://github.com/forinda/swala/releases/tag/v0.6.2
[0.6.1]: https://github.com/forinda/swala/releases/tag/v0.6.1
[0.6.0]: https://github.com/forinda/swala/releases/tag/v0.6.0
[0.5.0]: https://github.com/forinda/swala/releases/tag/v0.5.0
[0.4.0]: https://github.com/forinda/swala/releases/tag/v0.4.0
[0.3.0]: https://github.com/forinda/swala/releases/tag/v0.3.0
[0.2.0]: https://github.com/forinda/swala/releases/tag/v0.2.0
[0.1.0]: https://github.com/forinda/swala/releases/tag/v0.1.0
