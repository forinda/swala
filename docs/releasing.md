# Releasing swala

Releases are made from what was merged: each pull request is a line in the changelog, its change file's text
(`.changes/<name>.md`, see `.changes/README.md`) or else its title. Nobody edits `CHANGELOG.md` or writes release
notes by hand. zui releases the same way (its `docs/releasing.md`); `tools/changelog.zig` is the same file in both.

## How a release happens

1. **Merging to main.** Every push to main (a merged pull request, mostly) runs `.github/workflows/release.yml`. That runs
   `tools/release.sh propose`, which reads the pull requests merged since the last `v*` tag (since the start, before
   the first release): their titles and the change files each added (`tools/changelog.zig next`). If any of them
   matter to users (`feat`, `fix`, `refactor`, `perf`, a `!`, a title that isn't a conventional commit, or a change
   file), it keeps one pull request open from `release/next`, titled `chore(release): vX.Y.Z`. That pull request:
   - sets `.version` in `build.zig.zon` to the next version (a breaking change bumps the minor version before 1.0,
     the major after; a feature the minor; anything else the patch);
   - puts that version's section in `CHANGELOG.md`, under `[Unreleased]`, with the links updated;
   - deletes the change files it used.

   It is rewritten (force-pushed) on every push to main, so it always covers everything merged since the last
   release, and edits to its branch or description don't last. It stays open until someone merges it: a release
   happens when we choose, not on every feature.
2. **Reading it.** Each line comes from a change file or a pull request title. A title is read from its merge commit,
   so it has to be right **before** the pull request merges (the Changes check runs again on every title edit);
   renaming a merged pull request on GitHub changes nothing here. A wrong line from a change file is fixed by editing
   that file on main; a wrong title line, by a note under `[Unreleased]` on main. The next push to main rewrites the
   release pull request. A note about the whole release goes under `## [Unreleased]` on main; it ends up at the top
   of the section. Titles go in as plain text: an `@name` mentions nobody, and links and HTML are escaped.
3. **Merging it.** On that push, `tools/release.sh publish` sees a version in `build.zig.zon` with no release. From
   the commit that set the version (the release pull request's merge, even if the run is for a later push), it builds
   the release's files:
   - `swala-vX.Y.Z-x86_64-linux.tar.gz` and `swala-vX.Y.Z-aarch64-linux.tar.gz`: `ReleaseSafe`
     binaries linked to glibc 2.31 or later (`<arch>-linux-gnu.2.31`, so grammar plugins load), as install prefixes (`bin/swala`, third-party licenses in `share/licenses/swala/`: those `build.zig`
     installs, plus glibc's and Zig's), with `LICENSE` and
     `README.md`;
   - `swala-vX.Y.Z-x86_64.AppImage` and `swala-vX.Y.Z-aarch64.AppImage`: the same prefix as an AppDir (`usr/`, `AppRun`
     a link to `usr/bin/swala`, the desktop entry and icon at the top, `.DirIcon`), packed by `appimagetool` with the
     type-2 runtime for its architecture, both downloaded at pinned versions and checked against pinned SHA-256s
     (`tools/release.sh`; to move to newer ones, change the URLs and sums together);
   - `swala_X.Y.Z_amd64.deb` and `swala_X.Y.Z_arm64.deb`: the prefix under `usr/` with `DEBIAN/control` (`Depends: libc6 (>= 2.31)`), the licenses in `usr/share/doc/swala/copyright` (Debian's place; Apache 2.0 pointed to in
     `/usr/share/common-licenses`), a one-entry Debian changelog pointing to the release, a lintian override for the
     unstripped binary on purpose; built by `dpkg-deb -Zxz --root-owner-group`;
   - `swala-vX.Y.Z-x86_64-windows.zip` (#615): a folder of that name with `swala.exe` and `swala.pdb` at its top (built
     for `x86_64-windows`, a window program: no console), `share/swala/config.json`, the licenses in
     `share/licenses/swala/` with mingw-w64's runtime's (`mingw-w64.txt`, from Zig's `lib/libc/mingw/COPYING`) and
     Zig's, `LICENSE`, `README.md`; zipped by `zip -rX`. CI's `package-windows` job unzips it on `windows-latest`,
     checks its files and that `swala.exe --version` prints `swala X.Y.Z`;
   - `SHA256SUMS` over them all.

   The binary for the runner's architecture (x86_64 on GitHub's runners) must print `swala X.Y.Z` for `--version`,
   bare and from its AppImage unpacked (`--appimage-extract`); the aarch64 ones are built but not run. CI's `package` job
   also installs the amd64 `.deb` in a Debian container, runs `swala --version`, removes it, and runs lintian (its
   errors fail the job). Then `publish` tags `vX.Y.Z` on that commit and
   creates the GitHub release with the version's section as its notes (`tools/changelog.zig notes`) and those files
   attached. Then `propose` runs and finds nothing new yet.

   If `publish` fails (a version with no changelog section, a build that fails), the job fails before tagging and
   `propose` doesn't run. Fix the cause and re-run the workflow. A tag pushed by a run that failed before its release
   is picked up: the files are built from the tagged commit and the release is created for it.
4. **Afterwards.** Download an archive and run it (the README's install steps) and close the milestone. The website
   needs nothing: once a release is published the job sends forinda/swala-website a `swala-release` repository dispatch
   (`WEBSITE_DISPATCH_TOKEN`, a repository secret: a fine-grained token for that repository alone with Contents read
   and write), its Pages workflow builds and deploys it to GitHub Pages, and its install page is built for the
   newest release, with a picker for the others (read from GitHub's releases at its build). Without the secret the
   step says so and the website is rebuilt by hand (its Actions tab, Pages, Run workflow).

A tag is never moved once pushed: a fix ships as the next patch version.

## The first release

swala's version is `0.0.0` until its first release, and `publish` does nothing at that version. The first release
pull request covers everything merged to main since swala got its own repository (forinda/z-ui#322). The history
from before then came in through that merge's second parent, so it isn't read. Pull request titles alone don't say
what swala is, so write the first release's introduction as a note under `## [Unreleased]` before merging its
release pull request: it goes at the top of the first section. That section is `[0.1.0]` when anything in it is a
feature, `[0.0.1]` if it holds only fixes.

## Change files

A pull request titled as a breaking change (`!` before the colon) must add a change file saying what users do
instead: `.github/workflows/changes.yml` runs `tools/release.sh check-pr` on every pull request, and again when its
title is edited. For anything else a change file is optional, for when the title isn't enough. The title still decides
the section and the version bump; the file only gives the text.

## Setup and limits

- **Repository setting.** The workflow's token has to be allowed to open pull requests: Settings → Actions →
  General → "Allow GitHub Actions to create and approve pull requests".
- **CI on the release pull request waits for approval.** Its workflows start, but GitHub holds them as "action
  required" because the workflow's bot opened it: the pull request shows as unstable until someone presses "Approve
  and run workflows" on it. Merging without them is fine, since it only changes `CHANGELOG.md` and `build.zig.zon`:
  before it tags, `publish` builds the Linux binaries and checks that `--version` gives the new version. It runs no
  tests and doesn't wait for CI on main, which starts with the merge: look that the last run on main passed before
  merging. If main ever requires status checks to merge, approve the runs first.
- **Merge commits.** The changelog reads GitHub's "Merge pull request #N" commits (their body is the title) and
  squash merges ("title (#N)"). Rebase merges would put every commit on main and list each one. A stack of pull
  requests, each merged into the branch below it, reaches main as one merge; every pull request merged inside it with
  a "Merge pull request #N" merge commit gets its own line too, with the change files it brought. One squash-merged
  into another branch gets no line of its own: its change files go to the pull request that took it to main. A
  batch (a pull request from a `batch-*` branch holding a release's stories) gets no line of its own unless it brings
  a change file: it is listed as its stories, the pull requests merged inside it and the commits on its branch that
  came through none of them (its review fixes), each by its subject. `RELEASE_DRY_RUN=1 tools/release.sh log` prints
  what the next release would read. The
  history brought over from forinda/z-ui is never looked into: its pull request numbers are z-ui's.

## By hand

Outside CI, `tools/release.sh` runs only as a dry run (`RELEASE_DRY_RUN=1`): it prints what it would push or
publish. `propose` works in a temporary worktree, so the checkout isn't touched. `dist` publishes nothing, so it runs
anywhere; CI's `package` job runs it on every pull request:

```sh
RELEASE_DRY_RUN=1 tools/release.sh propose   # the next version, its section and the PR it would open
RELEASE_DRY_RUN=1 tools/release.sh publish   # whether the zon's version would be tagged and released; builds and lists the files
tools/release.sh dist zig-out/release         # the release's files for the zon's version, built from HEAD into a new or empty folder
zig run tools/changelog.zig -- notes 0.1.0   # a released version's notes (once 0.1.0 is out)
```

`tools/changelog.zig next` itself rewrites `CHANGELOG.md` and `build.zig.zon` in the current directory; use the
dry run above to see its output instead.
