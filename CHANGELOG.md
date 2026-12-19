# Changelog

What changed in each release of swala. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may change what you rely on (config keys, keybindings, command names), and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

## [0.6.3] - 2026-12-19

### Fixed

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

[Unreleased]: https://github.com/forinda/swala/compare/v0.6.3...HEAD
[0.6.3]: https://github.com/forinda/swala/releases/tag/v0.6.3
[0.6.2]: https://github.com/forinda/swala/releases/tag/v0.6.2
[0.6.1]: https://github.com/forinda/swala/releases/tag/v0.6.1
[0.6.0]: https://github.com/forinda/swala/releases/tag/v0.6.0
[0.5.0]: https://github.com/forinda/swala/releases/tag/v0.5.0
[0.4.0]: https://github.com/forinda/swala/releases/tag/v0.4.0
[0.3.0]: https://github.com/forinda/swala/releases/tag/v0.3.0
[0.2.0]: https://github.com/forinda/swala/releases/tag/v0.2.0
[0.1.0]: https://github.com/forinda/swala/releases/tag/v0.1.0
