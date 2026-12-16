# licenses

Notices for data compiled into swala that isn't code under `vendor/` (whose directories keep their own licenses).
`build.zig` installs these, with `vendor/`'s licenses and the fonts', into `share/licenses/swala/`; the release
archives carry them (`docs/releasing.md`).

| File | For |
|---|---|
| `unicode.txt` | Unicode License v3 (https://www.unicode.org/license.txt): tables generated from the Unicode Character Database, zui's (grapheme clusters, bidi, line breaks, case, general categories) and swala's (`src/regex/fold_tables.zig`) |
| `x11-keysyms.txt` | the notices of X11's `keysymdef.h`, which zui's keysym table is generated from (`src/ui/platform/keysym_table.zig` in zui) |
| `vscode-themes.txt` | the MIT notice of VS Code's default themes, which swala's default theme takes its colors from (`src/theme_vscode.zig`) |

ponytail: zui's notices are copied here by hand; once zui ships its own (forinda/z-ui, the fonts' are already in the
package), swala installs them from the dependency like the fonts.
