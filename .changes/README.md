# Change files

A pull request can add a file here, `.changes/<any-name>.md`, holding its line in the changelog, written for people
using swala. Without one, the pull request's title is its line. The release pull request gathers these files into
`CHANGELOG.md` and deletes them (`docs/releasing.md`).

Write one when the title isn't enough: a feature worth a sentence, or a change users must react to. **A breaking
change (a `!` in the title) must have one**, saying what changed and what to do instead; CI checks. For swala,
breaking means something a user relies on changed: a key in `config.json` or `keymap.json`, a keybinding, a command's
name, a command-line flag.

The file is a list item's text, markdown allowed; the section (Added, Changed, Fixed) and the **Breaking:** mark come
from the pull request's title, and its number is added:

```markdown
**Themes:** the `theme` key in `config.json` takes `"dark"` or `"light"`; `"default"` is gone, write `"dark"`.
```

Several files in one pull request make several lines.
