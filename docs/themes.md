# Themes

A theme has a light and a dark variant, and swala draws the one your desktop's color scheme asks for, switching as
it changes (dark when the desktop has no preference). Its files are JSON, `<name>-light.json` and `<name>-dark.json`
in `~/.config/swala/themes/`, picked with `"theme": "<name>"`; one `<name>.json` serves both (swala says so once).
Themes are also read from `themes/` beside the shipped and the machine's `config.json` (`/usr/share/swala/themes/`,
`/etc/xdg/swala/themes/`); a file of yours with the same name replaces theirs. Both variants' colors are checked
for contrast (4.5:1 for code, WCAG 1.4.3), each named in the warning.

Plugins bring themes too (`contributes.themes`). `"theme": "<plugin>:<name>"` names one in full; `"<name>"` alone
works while only one source has it: your own `themes/` first, then the plugins turned on, then the machine's and
the shipped ones. A plugin's theme inherits only `dark`, `light`, `vscode-dark`, `vscode-light` or a file in its own
folder, and one without both variants is left out. If its plugin is removed or turned off, the default theme is
drawn, said once, until it's back; the settings window shows it as missing, with Reset. The window lists themes by
their `"title"` and `"author"` (optional in any theme file) and plugins' with the plugin that brings them. Ctrl+K Ctrl+T
(`select_theme`, View › Color Theme…) lists the same themes in the palette: each one is previewed as it's highlighted,
Enter writes it to your config.json (comments kept, the style kept), Escape puts the one before back.

An icon set gives files their icons in the tabs, the explorer, source control, project search and the problems
panel. A file's icon is the first of the set's rules (`globs`) that matches its path in the folder open (the explorer
knows the path; elsewhere only rules without a `/` apply), then its whole name's, its type's (the longest, `.d.ts`
before `.ts`), its language's (by its name, as swala detects it), then the set's default. A folder's is a rule's, then
its name's, then the default; an open folder's own icon (`folders_open`, `folder_open`) when the set has one. Under a
light theme an icon with a light variant (`light`) is drawn as that. Icons take the theme's text color unless the set gives them colors of their own, and screen readers read
the file's name. The set is untrusted: read once (at most 8 MiB), each icon loaded the first time a file needs it
and kept; one that won't load (text, masks, filters and other things zui doesn't draw) is warned about once and
swala's icon drawn in its place. Pick a set with `icon_set` or in the settings window (Appearance › File icons).

A theme file starts from `dark` or `light` and changes what it names: the window's colors and a style per capture
name (the names grammars give code, most general first: `keyword.control.import` falls back to `keyword`).
`"variant": "light"` or `"dark"` says which of a pair it is; left out, it's what it inherits.

```jsonc
{
  "inherits": "dark",
  "palette": { "pink": "#f5c2e7" },
  "ui": { "background": "#11111b", "accent": "pink" },
  "syntax": {
    "keyword": "pink",
    "comment": { "italic": false },
    "keyword.control.import": { "color": "#cba6f7", "bold": true }
  }
}
```

A syntax color that reads at less than 4.5:1 on the theme's background is logged when the theme loads, with its
name and ratio. With the desktop's high contrast on, every syntax color is raised to 7:1, keeping its hue, as the
window's own colors are; switching back gives the theme's colors again.

A `terminal` section sets the integrated terminal's colors: the 16 ANSI colors by name (`black`, `red`, `green`,
`yellow`, `blue`, `magenta`, `cyan`, `white`, and `bright_black` through `bright_white`), `foreground`, `background`,
`cursor` and `selection`, each a color or a palette name. What a file leaves out comes from what it inherits, and
otherwise from swala's palette for its variant, chosen so each normal color reads at 4.5:1 on the background. Exceptions:
the color that matches the background (black on a dark one, white and bright white on a light one) and bright black,
which is used for dim text. A file's own terminal color under 4.5:1 is logged when the theme loads.

```jsonc
"terminal": { "background": "#11111b", "red": "#f38ba8", "bright_black": "#585b70" }
```

`ui` also colors the window's regions apart: `title_bar`, `activity_bar`, `side_bar`, `secondary_side_bar` (the
side bar's colors when it sets none), `panel` (the bottom panes) and `status_bar`, each an object of `background`, `foreground` and `border`; the activity bar also takes `active` (the
open view's mark) and `badge` (its counts). Each is a color or a palette name. A region left out is drawn as before, in
the window's surface and text colors. A region's text is raised, keeping its hue, to read at 4.5:1 on its background
(7:1 under high contrast). The title bar's menus open in its colors.
`ui.divider` colors the lines between the regions and the dividers you drag (by default the border at half
opacity; the border under high contrast).

```jsonc
"ui": {
  "status_bar": { "background": "#007acc", "foreground": "#ffffff" },
  "activity_bar": { "background": "#10141c", "active": "#ffb000" }
}
```

The explorer colors each file's and folder's icon by what it is; files swala doesn't know are muted. `ui.icons` sets
those colors by kind, each a color or a palette name: `javascript`, `typescript`, `json`, `markdown`, `zig`, `python`,
`rust`, `go`, `c`, `html`, `css`, `shell`, `git`, `node`, `prettier`, `eslint`, `docker`, `env`, `image`, `archive`,
and the folders `folder_src`, `folder_test`, `folder_github`, `folder_node_modules`, `folder_docs`. A kind left out
takes the language's or tool's own color. Each is raised, keeping its hue, to read at 3:1 on the side bar (4.5:1 under
high contrast). A plugin's icon set draws its own icons in the muted color.

```jsonc
"ui": { "icons": { "typescript": "blue", "folder_src": "#42a5f5" } }
```

Changes are drawn green (added) and red (removed) by default: the diff view, Review Changes and the change bars in the
gutter. `ui.diff` sets them, each a color or a palette name: `added`, `removed`, `changed` (the gutter's bar on a
changed line), `added_word`, `removed_word` (the words changed within a line), and `current`, `incoming` (a merge
conflict's two sides: green as added lines and blue by default, filled at 18%). `added`, `removed` and `changed`
are raised to read at 3:1 on the background (4.5:1 under high contrast); a changed line's fill is its color at 18%,
its changed words at 45% unless set.

```jsonc
"ui": { "diff": { "added": "#40a02b", "removed": "#d20f39" } }
```

## High contrast

When the desktop asks for high contrast, swala raises the theme's colors to 7:1, keeping their hues. A theme made for
high contrast can be used instead: name it in `theme_high_contrast` (a theme's name, or `{ "light": …, "dark": … }`;
Settings › Appearance › High contrast theme). It's switched in while the desktop asks for high contrast and out when
it stops, its light or dark variant following the desktop's color scheme as the theme's does. A theme file that says
`"high_contrast": true` is drawn as it is, its colors not raised again. One that isn't there is said once in the
log, and the theme is raised as without one.
