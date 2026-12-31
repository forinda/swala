# Troubleshooting

When reporting a problem, paste what `swala --info` prints (or Help › About swala's **Copy**): the version, the build
and your system in a few lines.

- **"XDG_RUNTIME_DIR is not set, nor DISPLAY" or "neither WAYLAND_DISPLAY nor DISPLAY is set"**: there's no desktop
  session where you ran it (SSH, a TTY, a container). Run it in your desktop session. The second line of each message
  says what to do.
- **"cannot open a window on the X server at ..."**: with no Wayland session swala opens on the X server `DISPLAY`
  names, and that one isn't running or won't let swala in (`xauth`). `ZUI_BACKEND=x11` or `ZUI_BACKEND=wayland` picks
  one of the two whatever the session.
- **"there is no Wayland socket at ..." or "nothing answers at the Wayland socket ..."**: `WAYLAND_DISPLAY` names a
  socket no compositor runs at (one that stopped, another session's). Set it to your session's socket (in
  `$XDG_RUNTIME_DIR`, `wayland-0` for most), or restart your session.
- **The launcher doesn't find it** after installing the archive into `~/.local`: `~/.local/bin` has to be on your
  desktop session's `PATH`. Debian's and Ubuntu's `~/.profile` add it at login once it exists; elsewhere add it there.
- **Fonts:** swala uses the fonts `font` (or `SWALA_FONT`) names, `monospace` by default (the system's), then its
  bundled JetBrains Mono. A font it can't read is named in the log.
- **Logs** go to stderr, or to `SWALA_LOG_FILE`, and to Output's `swala` channel (Ctrl+K Ctrl+H). A language
  server's own messages (its stderr) are in its channel there. `SWALA_LOG=debug` shows everything but the terminal's screen, whose scopes (`stream`, `osc`, `screen`, …) show errors only unless named (`SWALA_LOG=stream:debug`).
- **Zig, TypeScript or JSON files have no language server:** swala runs none of its own (since 0.11.0); install the
  `zig`, `typescript` or `json` plugin (`swala --plugin install zig`, or the suggestion bar's Install). A `zls` on
  `PATH` isn't used without the zig plugin, unless your own `language_servers` sets it. An older swala's `share/swala/plugins/` left in its install prefix (an
  archive unpacked over it) keeps loading its old copies and keeps the bar from offering the new ones: delete it.
- **A downloaded language server misbehaves:** each one swala downloaded is in
  `$XDG_DATA_HOME/swala/servers/<plugin>/<program>/` (else `~/.local/share/swala/servers/<plugin>/<program>/`),
  a folder per version and `current` naming the one that runs.
  Delete the program's folder (with swala closed) and the next file of its language downloads it again.
- **A Java or Kotlin server uses the wrong Java:** swala takes `$JAVA_HOME/bin/java`, then `java` on `PATH`, when
  it's 21 or later, else its own in `~/.local/share/swala/runtimes/java-<version>/` (the Output panel's `swala` channel
  says which were passed over). That Java only runs the server: the JDK your project builds with is the server's own
  setting (JDT LS's `java.configuration.runtimes`).
- **A language server's download failed:** it's said once with Try Again and not tried again this run; Try Again or
  Reload Plugins tries it. `"plugins": { "download_servers": false }` makes swala ask before each download.
- **No syntax colors for a language:** a grammar that crashed swala (loading its library, compiling its queries or
  parsing) is turned off, for its files and where other files embed it; **Reload Plugins** (`reload_plugins`) tries it
  again (it deletes the flags, `crashed-<language>-*` in `~/.local/state/swala`, of swalas no longer running, and
  colors its open files with it). A flag can also be left by a swala killed hard while it parsed. swala says so when it starts, and Output's `Grammars` channel names the flag
  and the grammar's library. A grammar whose check failed before it was loaded (it crashed or hung its probe, or isn't a
  grammar swala takes) is said the same way, with why; a new version of its library is checked again, or delete
  `~/.cache/swala/grammars.txt` to check them all again.
