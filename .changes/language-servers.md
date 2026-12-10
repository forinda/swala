**Language servers**: diagnostics underlined and in the gutter, go to definition (F12), hover (rest the pointer;
Ctrl+K Ctrl+I shows all of it), a problems panel (Ctrl+Shift+M) and the `problems` command; `zls` for Zig when it's
on your `PATH`, others set under `language_servers` in `config.json` (see the README). **Breaking:** Ctrl+K is now
the start of the default chord Ctrl+K Ctrl+I, so a plain `"ctrl+k"` binding in your `keymap.json` no longer runs
(it's reported as shadowed). Bind it to another key, or unbind the chord with `"ctrl+k ctrl+i": null`.
