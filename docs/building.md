# Building from source

Zig 0.17, nothing else: no system libraries. zui and libghostty-vt (the terminal's screen) come as packages, pinned
to releases in `build.zig.zon`, and `zig build` fetches them (libghostty-vt's from github.com and
deps.files.ghostty.org).

```sh
git clone https://github.com/forinda/swala
cd swala
zig build run -- [file]                                  # a debug build
zig build -Doptimize=ReleaseSafe --prefix ~/.local       # install for yourself: bin, desktop entry, icon, licenses
zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-gnu.2.31  # an aarch64 build, from any machine
zig build test                                           # every test
zig build bench                                          # the benchmarks (a release build); --check src/bench/budgets.zon
zig build -Ddebug-server run                             # with zui's debug server (screenshots, the widget tree, input)
zig build --fork=../z-ui run                             # against a local zui checkout instead of the pinned release
```

The releases are built as `zig build -Doptimize=ReleaseSafe -Dtarget=<arch>-linux-gnu.2.31`: linked to the system's
glibc, 2.31 or later, so they run on any glibc distribution since 2020 and load grammar plugins with `dlopen`. A static
musl build (`-Dtarget=<arch>-linux-musl`) runs anywhere but loads no grammar plugins: those languages are colored by
their lexer rules.

## Testing on Windows

Without Windows, `zig build test -Dtarget=x86_64-windows` compiles the tests for it (errors other than "unable to
spawn" are real), and CI's `windows-latest` job runs them on every pull request.

With a Windows VM you can reach over SSH, run them there yourself. A [dockur/windows](https://github.com/dockur/windows)
container works well on Linux: real Windows under KVM, its SSH on `localhost:2222`. Once, in the VM:

- Install Zig 0.17 and Git.
- Put your public key in `C:\ProgramData\ssh\administrators_authorized_keys` (only Administrators and SYSTEM may
  access it, or Windows' OpenSSH ignores it).
- Make PowerShell the SSH shell (Windows' OpenSSH starts `cmd.exe` by default), in an administrator PowerShell:
  `New-ItemProperty -Path HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -Value C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -PropertyType String -Force`

Windows has no rsync, so push your branch and have the VM fetch it, from your fork or from `forinda/swala`:

```sh
ssh -p 2222 dev@localhost 'if (!(Test-Path C:\src\swala)) { git clone -q https://github.com/forinda/swala.git C:\src\swala }; cd C:\src\swala; git fetch -q https://github.com/<you>/swala.git <branch>; git checkout -q -B <branch> FETCH_HEAD; git clean -fdq; zig build test; "rc=$LASTEXITCODE"'
```

`git clean` removes files a failed run left (a golden image written by its first run), so each run tests the commit
fetched, as CI's fresh clone does; ignored caches stay. `rc=0` and nothing else is a pass. Pass the command to `ssh`
as one string, not through a shell variable holding `ssh ...` (zsh doesn't split it).
