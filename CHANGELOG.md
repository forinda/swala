# Changelog

What changed in each release of swala. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may change what you rely on (config keys, keybindings, command names), and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

## [0.1.0] - 2026-12-09

### Added

- release binaries for Linux (x86_64, aarch64) and swala --version ([#34](https://github.com/forinda/swala/pull/34))

### Fixed

- **build:** the read-only hook takes only GitHub REST paths and known gh flags ([#44](https://github.com/forinda/swala/pull/44))
- **build:** the read-only hook splits words as the shell does ([#43](https://github.com/forinda/swala/pull/43))
- **build:** read-only agents held to commands that read ([#42](https://github.com/forinda/swala/pull/42))
- **build:** stacked pull requests each get a changelog line ([#40](https://github.com/forinda/swala/pull/40))

[Unreleased]: https://github.com/forinda/swala/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/forinda/swala/releases/tag/v0.1.0
