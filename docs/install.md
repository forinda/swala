# Installing

Each [release](https://github.com/forinda/swala/releases) has Linux builds for x86_64 and aarch64 (glibc 2.31 or later,
no other libraries: Ubuntu 20.04, Debian 11, Fedora 32 and since, with a Wayland or X11 desktop; not musl systems such as
Alpine, where you [build it](building.md)), as an AppImage, a Debian package and an archive, and a [Windows](#windows)
zip for x86_64. The
examples are for x86_64 (for aarch64, write `aarch64` in its place, and `arm64` for `amd64`):

```sh
v=0.1.0  # the release you want (AppImages and .debs from the release after v0.1.0)
curl -fLO https://github.com/forinda/swala/releases/download/v$v/SHA256SUMS
```

## AppImage

One file to download and run (releases after v0.1.0):

```sh
curl -fLO https://github.com/forinda/swala/releases/download/v$v/swala-v$v-x86_64.AppImage
sha256sum --check --ignore-missing SHA256SUMS
chmod +x swala-v$v-x86_64.AppImage
./swala-v$v-x86_64.AppImage <file>
```

Without FUSE (some containers, minimal systems), run it unpacked: `./swala-v$v-x86_64.AppImage --appimage-extract-and-run <file>`.
It adds no launcher entry by itself, so desktops show its logo only once a tool such as Gear Lever or
AppImageLauncher integrates it; the `.deb`, or the archive's prefix installed (below), adds the entry.

## Debian and Ubuntu

Releases after v0.1.0 have a `.deb`; installing it puts swala on your `PATH`, in the app launcher with its logo:

```sh
curl -fLO https://github.com/forinda/swala/releases/download/v$v/swala_${v}_amd64.deb
sha256sum --check --ignore-missing SHA256SUMS
sudo apt install ./swala_${v}_amd64.deb
```

`sudo apt remove swala` removes it. There's no apt repository yet: a new version is installed the same way.

## Archive

```sh
curl -fLO https://github.com/forinda/swala/releases/download/v$v/swala-v$v-x86_64-linux.tar.gz
sha256sum --check --ignore-missing SHA256SUMS
tar -xzf swala-v$v-x86_64-linux.tar.gz
swala-v$v-x86_64-linux/bin/swala [file]
```

The archive is an install prefix: `bin/swala`, the desktop entry and icon, and the licenses of what's compiled in with it (tree-sitter, its
grammars and queries, libghostty-vt and uucode, Unicode and X11 data, the fonts, glibc's start files, Zig's runtime) in `share/licenses/swala/`. To install
it for yourself, with `~/.local/bin` on your `PATH`:

```sh
cp -r swala-v$v-x86_64-linux/bin swala-v$v-x86_64-linux/share ~/.local/
update-desktop-database ~/.local/share/applications
gtk-update-icon-cache -f -t ~/.local/share/icons/hicolor  # if the icon doesn't show; or log in again
```

## Windows

Each release has `swala-v$v-x86_64-windows.zip` for Windows 10 and 11 (x86_64). Check it against `SHA256SUMS`, unzip it
anywhere and run `swala.exe` in its folder: it reads its shipped settings from the `share\` folder beside it, so keep the
two together. `swala.exe --version` prints when its output goes to a pipe (`swala.exe --version | more`); in a console
window flags print nothing.

```powershell
Get-FileHash swala-v$v-x86_64-windows.zip  # compare with its line in SHA256SUMS
Expand-Archive swala-v$v-x86_64-windows.zip
```

swala.exe isn't signed: SmartScreen warns about it the first time ("Windows protected your PC"); More info, then Run
anyway. Your settings are in `%APPDATA%\swala` (`config.json`, keymaps, themes, plugins), its state (sessions, recent
folders, unsaved text) and caches in `%LOCALAPPDATA%\swala`.

Not on Windows yet: screen readers (zui has no UI Automation yet), an installer. Each says so
when you reach for it. The terminal runs (Windows 10 version 1809 or later), and so do the debugger, Run File, tasks,
tests and Run lenses ([Running and debugging](running.md) says what's different there), and the composer's agents. Language servers run, though a big file reaches one in a few seconds
for now (about 3 s a megabyte). Grammar plugins load (a `.dll` each, tried first in a child
as on Linux). Formatters and linters from plugins run, found on `PATH` with `PATHEXT` as cmd.exe finds them (a `PATH` folder on a share,
`\\host\share`, is passed over: reaching one sends your Windows credentials to its host; a mapped drive letter works), and
`--remote` and `--wait` work (Windows 10 1803 or later): git for Windows takes `git config --global core.editor "'C:/path/to/swala.exe' --wait"`.

swala comes with JSON, Markdown and Zig colors and no language servers or composers: those are plugins from the
[index](plugins.md#language-plugins), offered when you open a file that needs one (with no network, none is
offered).

That puts swala in your desktop's app launcher with its logo (`share/applications/io.github.forinda.swala.desktop`,
`share/icons/hicolor/scalable/apps/io.github.forinda.swala.svg`), and its windows show the logo in the task bar.
Started from the launcher with no file, swala shows its Welcome tab (from v0.3.0; before, an untitled document).
Opening several files from a file manager opens them all in tabs, the first shown, and says in the window which it
couldn't open (from v0.2.0; v0.1.0 opened the first).
