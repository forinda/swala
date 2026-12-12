# Changelog

What changed in each release of swala. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may change what you rely on (config keys, keybindings, command names), and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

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

[Unreleased]: https://github.com/forinda/swala/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/forinda/swala/releases/tag/v0.2.0
[0.1.0]: https://github.com/forinda/swala/releases/tag/v0.1.0
