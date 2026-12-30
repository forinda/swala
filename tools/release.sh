#!/bin/sh
# SPDX-License-Identifier: MIT
#
# Releases, run by .github/workflows/release.yml on every push to main
# (docs/releasing.md says how it fits together):
#
#   tools/release.sh publish   tag and release the version in build.zig.zon,
#                              if it has no tag yet (a release PR merged),
#                              with Linux binaries built from the tagged
#                              commit attached
#   tools/release.sh propose   open or update the release PR: the next
#                              version and its changelog section, from the
#                              pull requests merged since the last tag (or
#                              since the start, before the first release)
#                              and their change files (.changes/*.md)
#   tools/release.sh check-pr  a pull request titled as a breaking change
#                              (PR_TITLE) brings a change file since
#                              BASE_SHA (.github/workflows/changes.yml)
#   tools/release.sh log       the log `propose` reads, since the last tag,
#                              made readable (a check by hand)
#   tools/release.sh dist DIR  the release's files for the zon's version,
#                              built from HEAD into DIR (new or empty), nothing
#                              published (CI's package job, by hand)
#
# RELEASE_DRY_RUN=1 prints what would be pushed or published instead;
# outside CI (CI=true), that's the only way it runs.
# Needs git, zig and gh (GH_TOKEN), curl for the AppImage tooling and
# dpkg-deb;
# run from anywhere in the repository.
set -eu
# It pushes tags and publishes releases: for real only in CI (GitHub
# Actions sets CI=true), anywhere else as a dry run. `dist` publishes
# nothing.
if [ "${1:-}" != dist ] && [ "${RELEASE_DRY_RUN:-}" != 1 ] && [ "${CI:-}" != true ]; then
    echo "release.sh: not in CI; run it with RELEASE_DRY_RUN=1" >&2
    exit 1
fi
start=$(pwd)
cd "$(git rev-parse --show-toplevel)"
root=$(pwd)
branch=release/next
# Scratch files, and the worktree `propose` makes: gone however it exits.
scratch=$(mktemp -d)
tree=""
cleanup() {
    # Never stops the cleanup: the scratch folder goes either way.
    if [ -n "$tree" ]; then git -C "$root" worktree remove --force "$tree" || true; fi
    rm -rf "$scratch"
}
trap cleanup EXIT

run() {
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then echo "would run: $*"; else "$@"; fi
}

version_in_zon() {
    sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' build.zig.zon
}

# The version in build.zig.zon at commit $1.
version_at() {
    git show "$1:build.zig.zon" 2>/dev/null | sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p'
}

# The commit on main's first-parent line where .version became $1: the
# release pull request's merge, not a commit on its branch, nor a later
# edit to another field of the zon.
version_commit() {
    git rev-list --first-parent HEAD >"$scratch/line"
    found=""
    while read -r c; do
        if [ "$(version_at "$c")" != "$1" ]; then break; fi
        found=$c
    done <"$scratch/line"
    echo "$found"
}

# AppImages: appimagetool and its type-2 runtimes, pinned by version and
# checksum, fetched once per run. The tool runs on this machine (x86_64
# or aarch64) and packs any architecture with that architecture's
# runtime; nothing of them is compiled into swala.
# ponytail: no zsync update information yet (AppImageUpdate); add -u and
# the .zsync files to the release if people ask for updates in place.
appimagetool_url=https://github.com/AppImage/appimagetool/releases/download/1.9.1
appimagetool_x86_64=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
appimagetool_aarch64=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158
runtime_url=https://github.com/AppImage/type2-runtime/releases/download/20251108
runtime_x86_64=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d
runtime_aarch64=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444

# fetch URL SHA256 FILE: download, and stop unless it's the pinned file.
fetch() {
    curl -fsSL --retry 3 -o "$3" "$1"
    if ! echo "$2  $3" | sha256sum --check --quiet --strict; then
        echo "release.sh: $1 isn't the file pinned here" >&2
        exit 1
    fi
    chmod +x "$3"
}

# appimage PREFIX ARCH FILE: the install prefix as an AppImage.
# The AppDir: the prefix as usr/, AppRun a link to the binary (it needs
# only the system's glibc, nothing the AppDir would set up), the desktop entry and icon at
# the top, where appimagetool and desktops look, and .DirIcon.
appimage() {
    host=$(uname -m)
    tool="$scratch/appimagetool"
    if [ ! -e "$tool" ]; then
        eval "sum=\${appimagetool_$host:-}"
        if [ -z "$sum" ]; then
            echo "release.sh: no appimagetool pinned for $host" >&2
            exit 1
        fi
        fetch "$appimagetool_url/appimagetool-$host.AppImage" "$sum" "$tool"
    fi
    runtime="$scratch/runtime-$2"
    if [ ! -e "$runtime" ]; then
        eval "sum=\$runtime_$2"
        fetch "$runtime_url/runtime-$2" "$sum" "$runtime"
    fi
    app=io.github.forinda.swala
    appdir="$scratch/$2.AppDir"
    mkdir -p "$appdir/usr"
    cp -R "$1/bin" "$1/share" "$appdir/usr/"
    ln -s usr/bin/swala "$appdir/AppRun"
    cp "$1/share/applications/$app.desktop" "$appdir/"
    cp "$1/LICENSE" "$appdir/usr/share/licenses/swala/LICENSE"
    cp "$1/share/icons/hicolor/scalable/apps/$app.svg" "$appdir/"
    # ponytail: .DirIcon is the SVG; the spec asks a 256x256 PNG, which
    # some thumbnailers want. A committed PNG of the logo would fix it.
    ln -s "$app.svg" "$appdir/.DirIcon"
    # Unpacked and run, the tool needs no FUSE (CI's containers lack it).
    APPIMAGE_EXTRACT_AND_RUN=1 ARCH="$2" "$tool" --runtime-file "$runtime" "$appdir" "$3"
}

# The .deb's Maintainer field: a name and an address that takes mail
# (Debian Policy 3.3).
maintainer="Felix Orinda <forinda82@gmail.com>"

# deb PREFIX ARCH VERSION DIR: the install prefix as a Debian package,
# DIR/swala_<version>_<amd64|arm64>.deb, for `apt install`: the prefix under usr/,
# the licenses in usr/share/doc/swala/copyright (Debian's place for them,
# so not also in usr/share/licenses), the changelog beside them, and
# DEBIAN/control. Depends on glibc 2.31 (libc6), all the binary links to. Native version (no
# Debian revision): swala packages itself.
# ponytail: no apt repository (signed Release file, hosting, a key), so
# `apt update` doesn't bring new versions; that's its own story.
deb() {
    case $2 in
    x86_64) debarch=amd64 ;;
    aarch64) debarch=arm64 ;;
    *)
        echo "release.sh: no Debian architecture for $2" >&2
        exit 1
        ;;
    esac
    pkg="$scratch/$2.deb"
    doc="$pkg/usr/share/doc/swala"
    mkdir -p "$pkg/DEBIAN" "$doc"
    cp -R "$1/bin" "$1/share" "$pkg/usr/"
    rm -r "$pkg/usr/share/licenses"
    {
        echo "swala: MIT, below. Source: https://github.com/forinda/swala"
        echo "What it compiles in keeps its own license, after it."
        echo
        cat "$tree/LICENSE"
        for f in "$1"/share/licenses/swala/*; do
            printf '\n%s\n\n' "-- ${f##*/} --"
            # Debian ships Apache 2.0 itself: pointed to, not copied.
            if grep -q 'Apache License' "$f" && grep -q 'Version 2.0, January 2004' "$f"; then
                echo "Copyright its contributors (Apache-2.0's template names no holder)."
                echo "Apache-2.0: /usr/share/common-licenses/Apache-2.0"
            else
                cat "$f"
            fi
        done
    } >"$doc/copyright"
    # A Debian changelog of one entry, pointing to the release's notes.
    {
        echo "swala ($3) unstable; urgency=medium"
        echo
        echo "  * https://github.com/forinda/swala/releases/tag/v$3"
        echo
        echo " -- $maintainer  $(git -C "$tree" log -1 --format=%cD)"
    } | gzip -9n >"$doc/changelog.gz"
    # With its debug info on purpose: ReleaseSafe's stack traces for bug
    # reports.
    mkdir -p "$pkg/usr/share/lintian/overrides"
    printf '%s\n' "swala: unstripped-binary-or-object" \
        >"$pkg/usr/share/lintian/overrides/swala"
    cat >"$pkg/DEBIAN/control" <<CONTROL
Package: swala
Version: $3
Architecture: $debarch
Maintainer: $maintainer
Depends: libc6 (>= 2.31)
Installed-Size: $(du -sk --apparent-size "$pkg/usr" | cut -f1)
Section: editors
Priority: optional
Homepage: https://github.com/forinda/swala
Description: fast code editor built from scratch in Zig
 swala is a code editor for Wayland desktops on its own UI kit, zui: its
 own renderer, font engine and text layout. Files of any size open at
 once, every action is a named command, and a running editor can be
 driven over a socket.
CONTROL
    (cd "$pkg" && find usr -type f -exec md5sum {} + >DEBIAN/md5sums)
    chmod -R u=rwX,go=rX "$pkg"
    # xz: what lintian takes (dpkg-deb's default is zstd on Ubuntu).
    dpkg-deb -Zxz --root-owner-group --build "$pkg" "$4/swala_$3_$debarch.deb" >/dev/null
}

# The release's files, built from commit $1 for version $2 into
# $scratch/dist: per target, swala-v<version>-<arch>-linux.tar.gz and
# swala-v<version>-<arch>.AppImage, swala_<version>_<amd64|arm64>.deb,
# and SHA256SUMS over them. Each archive is a folder of that name: the
# install prefix (bin/swala, the third-party licenses in
# share/licenses/swala/), LICENSE and README.md. Linked to the system's
# glibc, 2.31 or later (Ubuntu 20.04, Debian 11, Fedora 32 and since), so
# dlopen loads grammar plugins (built for that glibc too): a static musl
# binary can't run a library's relocations (std's own loader), and v0.5.0
# crashed on them. glibc's start files and Zig's runtime (its standard
# library, compiler-rt) are in it, as in every Zig program: glibc's
# LICENSES and Zig's LICENSE, from the Zig that builds it, join the
# licenses. ReleaseSafe
# keeps safety checks and debug info, for stack traces in bug reports. Built in a worktree at that commit: the release
# PR's merge, whatever this run checked out.
# #615: and swala-v<version>-x86_64-windows.zip: swala.exe (and its .pdb,
# for stack traces) at the folder's top, share/ beside it (where it reads
# its shipped settings), mingw-w64's runtime license with Zig's.
# ponytail: macOS when zui has its window; aarch64 Windows when asked.
build_dist() {
    git worktree add -q --detach "$scratch/tree" "$1"
    tree="$scratch/tree"
    dist="$scratch/dist"
    mkdir -p "$dist"
    zig_lib=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')
    for arch in x86_64 aarch64; do
        name="swala-v$2-$arch-linux"
        out="$scratch/stage/$name"
        (cd "$tree" && zig build -Doptimize=ReleaseSafe -Dtarget="$arch-linux-gnu.2.31" --prefix "$out")
        cp "$zig_lib/libc/glibc/LICENSES" "$out/share/licenses/swala/glibc.txt"
        cp "$zig_lib/../LICENSE" "$out/share/licenses/swala/zig.txt"
        cp "$tree/LICENSE" "$tree/README.md" "$out/"
        tar -C "$scratch/stage" --owner=0 --group=0 --numeric-owner -czf "$dist/$name.tar.gz" "$name"
        appimage "$out" "$arch" "$dist/swala-v$2-$arch.AppImage"
        deb "$out" "$arch" "$2" "$dist"
    done
    name="swala-v$2-x86_64-windows"
    out="$scratch/stage/$name"
    (cd "$tree" && zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-windows --prefix "$out")
    mv "$out/bin/swala.exe" "$out/bin/swala.pdb" "$out/"
    rmdir "$out/bin"
    cp "$zig_lib/libc/mingw/COPYING" "$out/share/licenses/swala/mingw-w64.txt"
    cp "$zig_lib/../LICENSE" "$out/share/licenses/swala/zig.txt"
    cp "$tree/LICENSE" "$tree/README.md" "$out/"
    (cd "$scratch/stage" && TZ=UTC zip -qrX "$dist/$name.zip" "$name")
    # The binary runs and is the version it says, before anything is
    # published, bare and from its AppImage (unpacked: no FUSE needed):
    # the one for the runner's architecture (x86_64 on GitHub's
    # ubuntu-latest). The others are built, never run here.
    host=$(uname -m)
    (cd "$scratch" && "$dist/swala-v$2-$host.AppImage" --appimage-extract >/dev/null)
    for bin in "$scratch/stage/swala-v$2-$host-linux/bin/swala" "$scratch/squashfs-root/AppRun"; do
        got=$("$bin" --version)
        if [ "$got" != "swala $2" ]; then
            echo "release.sh: $bin says \"$got\", not \"swala $2\"" >&2
            exit 1
        fi
    done
    (cd "$dist" && sha256sum -- *.tar.gz *.AppImage *.deb *.zip >SHA256SUMS)
    git worktree remove --force "$tree"
    tree=""
}

publish() {
    version=$(version_in_zon)
    if [ "$version" = 0.0.0 ]; then
        # Before the first release pull request merges.
        echo "nothing released yet (version 0.0.0)"
        return
    fi
    tag="v$version"
    if gh release view "$tag" >/dev/null 2>&1; then
        echo "$tag is released; nothing to publish"
        return
    fi
    notes="$scratch/notes.md"
    # A version without its changelog section fails here, before any tag.
    zig run tools/changelog.zig -- notes "$version" >"$notes"
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
        # Tagged by a run that failed before its release: finish it.
        echo "$tag is tagged; publishing its release"
        commit=$(git rev-list -n 1 "$tag")
        build_dist "$commit" "$version"
    else
        # The commit that set the version: the release PR's merge, even
        # when this run is for a later push (runs waiting are replaced).
        commit=$(version_commit "$version")
        # Built before the tag: a build that fails leaves nothing behind.
        build_dist "$commit" "$version"
        run git tag -a "$tag" -m "swala $tag" "$commit"
        run git push origin "$tag"
    fi
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then
        (cd "$scratch/dist" && ls -l && cat SHA256SUMS && for f in *.tar.gz; do tar -tzvf "$f"; done && for f in *.zip; do unzip -l "$f"; done)
    fi
    run gh release create "$tag" --verify-tag --title "swala $tag" --notes-file "$notes" "$scratch"/dist/*
    # The workflow's next step rebuilds the website for it (swala #493).
    if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "released=$tag" >>"$GITHUB_OUTPUT"; fi
}

# The empty tree: what the first commit's files were added to.
empty_tree=$(git hash-object -t tree /dev/null)

# The change files a commit added (.changes/*.md but the README), into
# $scratch/added.
changes_added() {
    git diff --name-only --diff-filter=A "$1" "$2" -- .changes/ >"$scratch/diff"
    grep -E '^\.changes/[^/]+\.md$' "$scratch/diff" | grep -v '^\.changes/README\.md$' >"$scratch/added" || true
}

# The log tools/changelog.zig reads: each commit on main's first-parent
# line since $last (all of it when $last is empty: no release yet), with
# the change files it added; the files that are
# still there go into $scratch/files, for the release commit to remove.
# A stack of pull requests, each merged into the branch below it, reaches
# main as one merge: the pull requests merged inside it are listed too.
# A change file belongs to the first of them, oldest first, whose merge
# added it: the merges below it in the stack add it again. Oldest by
# ancestry (--topo-order), not by date: a rebased or amended merge can
# be dated before the merges it holds. The history brought over from
# forinda/z-ui ($imported) is never looked into: its pull request numbers
# are z-ui's.
# A batch (a pull request from a `batch-*` branch, docs/releasing.md)
# holds its stories: it is listed as them, not itself, unless it brings
# a change file of its own: the pull requests merged inside it, and the
# commits on it that came through none of them (stories committed on
# the batch's branch, its review fixes), each by its subject.
# Each step writes a file first: a failing git command stops the script
# instead of reading as nothing to release.
imported=c05f8d5581f84b800d606372baab2af7e947421c
build_log() {
    git rev-list --first-parent "${last:+$last..}HEAD" >"$scratch/main"
    # Newest first: each merge, then the merges inside it.
    : >"$scratch/commits"
    : >"$scratch/batches"
    while read -r c; do
        echo "$c" >>"$scratch/commits"
        if git rev-parse -q --verify "$c^2" >/dev/null; then
            git rev-list --topo-order --merges --grep='^Merge pull request #' \
                "$c^2" "^$c^1" "^$imported" >"$scratch/inner"
            git log -1 --format=%s "$c" >"$scratch/subject"
            if grep -Eq '^Merge pull request #[0-9]+ from [^ ]+/batch-' "$scratch/subject"; then
                echo "$c" >>"$scratch/batches"
                # Its commits that came through none of its pull requests.
                sed 's/$/^2/; s/^/^/' "$scratch/inner" >"$scratch/not"
                git rev-list --topo-order --no-merges "$c^2" "^$c^1" "^$imported" --stdin \
                    <"$scratch/not" >>"$scratch/inner"
            fi
            cat "$scratch/inner" >>"$scratch/commits"
        fi
    done <"$scratch/main"
    # Who brought each change file, oldest first: $scratch/own/<commit>.
    # A file a merge adds is someone else's only if a merge inside it
    # (reached through its second parent, not already on its first)
    # added it first: a file deleted and added again later is the later
    # pull request's.
    mkdir "$scratch/own"
    : >"$scratch/claims"
    sed -n '1!G;h;$p' "$scratch/commits" >"$scratch/oldest"
    while read -r c; do
        parent=$(git rev-parse -q --verify "$c^1") || parent=$empty_tree
        changes_added "$parent" "$c"
        : >"$scratch/own/$c"
        while read -r f; do
            inside=""
            while read -r cf k; do
                [ "$cf" = "$f" ] || continue
                git merge-base --is-ancestor "$k" "$c" || continue
                if git rev-parse -q --verify "$c^1" >/dev/null &&
                    git merge-base --is-ancestor "$k" "$c^1"; then continue; fi
                inside=1
            done <"$scratch/claims"
            if [ -z "$inside" ]; then
                echo "$f" >>"$scratch/own/$c"
                echo "$f $c" >>"$scratch/claims"
            fi
        done <"$scratch/added"
    done <"$scratch/oldest"
    : >"$scratch/log"
    : >"$scratch/files"
    while read -r c; do
        if grep -qx "$c" "$scratch/batches" && [ ! -s "$scratch/own/$c" ]; then continue; fi
        git log -1 --format='%s%x1f%b%x1f' "$c" >>"$scratch/log"
        cp "$scratch/own/$c" "$scratch/added"
        while read -r f; do
            # The file as main has it now (fixed after its pull request), or
            # as it came if it's gone since or main's is a later one's.
            last=$(grep "^$f " "$scratch/claims" | tail -n 1 | cut -d' ' -f2)
            if [ "$last" = "$c" ] && git cat-file -e "HEAD:$f" 2>/dev/null; then
                git show "HEAD:$f" >>"$scratch/log"
                echo "$f" >>"$scratch/files"
            else
                git show "$c:$f" >>"$scratch/log"
            fi
            printf '\035' >>"$scratch/log"
        done <"$scratch/added"
        printf '\036\n' >>"$scratch/log"
    done <"$scratch/commits"
}

propose() {
    # No tag before the first release: then everything on main counts.
    if git describe --tags --abbrev=0 --match 'v*' >"$scratch/last" 2>/dev/null; then
        last=$(cat "$scratch/last")
        since="since $last"
    else
        last=""
        since="since the start (no release yet)"
    fi
    build_log
    # The release commit is made in a worktree of its own, on top of
    # HEAD: the checkout it runs in stays as it was.
    git worktree add -q --detach "$scratch/tree" HEAD
    tree="$scratch/tree"
    cd "$tree"
    version=$(zig run "$root/tools/changelog.zig" -- next "$(date -u +%F)" <"$scratch/log")
    # The change files are in the changelog now.
    if [ -n "$version" ]; then
        while read -r f; do git rm -q -- "$f"; done <"$scratch/files"
    fi
    open=$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')
    if [ -z "$version" ]; then
        echo "nothing to release $since"
        if [ -n "$open" ]; then run gh pr close "$open" --comment "Nothing to release $since." --delete-branch; fi
        return
    fi
    body="$scratch/body.md"
    {
        echo "Merging this releases **swala v$version**: the release workflow tags \`v$version\` and publishes the GitHub release with these notes."
        echo
        echo "This pull request is rewritten on every push to main, from the pull requests merged $since: edits to this branch or this description don't last. A line is a pull request's change file (\`.changes/*.md\`; fix it by editing the file on main) or else its title as merged (renaming the pull request now changes nothing; add a note under \`## [Unreleased]\` on main instead)."
        echo
        echo "---"
        echo
        zig run "$root/tools/changelog.zig" -- notes "$version"
    } >"$body"
    git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
        commit -q -am "chore(release): v$version"
    if [ "${RELEASE_DRY_RUN:-}" = 1 ]; then git show --stat --format=%s HEAD; cat "$body"; fi
    run git push -f origin "HEAD:refs/heads/$branch"
    if [ -n "$open" ]; then
        run gh pr edit "$open" --title "chore(release): v$version" --body-file "$body"
    else
        run gh pr create --base main --head "$branch" --title "chore(release): v$version" --body-file "$body"
    fi
}

check_pr() {
    answer=$(zig run tools/changelog.zig -- breaking "$PR_TITLE")
    if [ "$answer" != breaking ]; then
        echo "not a breaking change: a change file is optional"
        return
    fi
    changes_added "$BASE_SHA" HEAD
    if [ -s "$scratch/added" ]; then
        echo "breaking change, with $(wc -l <"$scratch/added") change file(s)"
        return
    fi
    echo "This pull request is titled as a breaking change (a ! before the colon), so it needs a change file:" >&2
    echo "add .changes/<name>.md saying what changed and what users do instead (.changes/README.md)." >&2
    exit 1
}

case "${1:-}" in
publish) publish ;;
propose) propose ;;
check-pr) check_pr ;;
log)
    # What `propose` would read, since the last tag (a check by hand).
    last=$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null) || last=""
    build_log
    tr '\037\036\035' '|\n~' <"$scratch/log"
    ;;
dist)
    if [ -z "${2:-}" ]; then
        echo "usage: tools/release.sh dist DIR" >&2
        exit 2
    fi
    dest=$(cd "$start" && mkdir -p "$2" && cd "$2" && pwd)
    # Empty, so it holds this run's files only, as SHA256SUMS lists.
    if [ -n "$(ls -A "$dest")" ]; then
        echo "release.sh: $2 isn't empty" >&2
        exit 1
    fi
    build_dist HEAD "$(version_in_zon)"
    cp "$scratch"/dist/* "$dest/"
    (cd "$dest" && ls -l && cat SHA256SUMS)
    ;;
*)
    echo "usage: tools/release.sh publish|propose|check-pr|dist DIR" >&2
    exit 2
    ;;
esac
