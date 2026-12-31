# Using swala

## The window

On GNOME, where apps draw their own window frame, swala's logo, menus, the window's title and the minimize,
maximize and close buttons share one row, the buttons on the side and in the order GNOME's button layout sets
(Tweaks › Windows › Titlebar Buttons); drag its blank space to move the window, double-click it to maximize,
right-click it for the window menu. Where the desktop draws the frame (KDE), the menus are a row of their own under it.
Down the left edge, the activity bar's buttons open the Explorer, project Search and the Problems panel (the open ones
marked), and Settings at the bottom; hover one for its shortcut. Opening a folder shows the explorer, its name at
the top, with New File, New Folder, Refresh and Collapse All buttons beside it. New File and New Folder ask for a name
above the tree, in the selected folder (or a selected file's folder, else the folder's root); slashes make the folders
on the way (`src/lib/util.ts`); Enter (or clicking away) makes it and opens a file,
Escape (or clicking away with nothing typed) cancels, and a name that's there already, empty,
absolute, with `..` or through a folder that's a link is said under the field. A double click below the tree's rows starts a new file at the root. Empty
folders are listed too. Source Control (Ctrl+Shift+G, or its button in the activity bar, which counts the changed files) takes the explorer's place: the repository's changes under "Staged" and "Unstaged" (each group folds; the arrow, Left and Right), each file with its folder, its lines added and removed (+12 −3: HEAD to the index in Staged, the index to the file in Unstaged) and its letter in color (M modified, A added, D deleted and struck through, U untracked, C conflict); a file chosen opens with its changes, and a double click or Alt+Enter opens its text instead. On the row under the pointer or the one selected: ↶ Roll back and + Stage, or − Unstage in Staged; on the groups' headers Unstage all, Roll back all and Stage all. Roll back is asked first: a changed or deleted file gets the index's text back (through its tab when open, saved), an untracked file is deleted. Along its top the branch button names the branch (or the commit, detached) and how far it is from the branch it tracks (↑2 ↓1: commits to push and to pull, as last fetched); beside it Pull fetches the branch's upstream and fast-forwards the branch to it (`pull`; refused, naming the files, when your changes would be lost; a branch that has diverged is said and left to git to merge or rebase), Sync pulls then pushes and says what it will do ("Pull 1, then push 2"; `sync`), with Publish Branch in its place when the branch has no upstream (`publish_branch`: pushed under its name to origin, or to the only remote when there's no origin, and made to track it), and Fetch fetches every remote (`fetch`, Git: Fetch in the palette; Cancel Fetch while it runs, as is the status bar's progress; the other buttons are off meanwhile, saying why). `push` pushes the branch to its upstream (Git: Push in the palette; refused, saying why, when the remote has commits yours doesn't: pull first; `force_push` pushes over the remote's branch only if it's where you last fetched it; git's `push.default` and `push.pushOption` count). Under them "Tracks origin/main · fetched 3 min ago" says what the branch tracks and when it last fetched (`git.autofetch` fetches every 3 minutes in a trusted folder, saying only a failure; tags pointing at what's fetched come too, as `git fetch` brings them (`remote.<name>.tagOpt` `--tags` or `--no-tags` as git reads it; a tag already here is never moved), `fetch.prune` or `remote.<name>.prune` removes the remote branches deleted there (said in the notice), and a remote on this machine (a path or `file://`) is reached through git's own `git-upload-pack` and `git-receive-pack`, only from a trusted folder (that repository's hooks and config would run); SSH remotes go through your own `ssh` (or `GIT_SSH_COMMAND`, `core.sshCommand`, then `GIT_SSH`), its agent and keys, with no prompt: a key to add or a host to accept is said; HTTPS ones ask git's credential helpers (on Windows a helper written as a shell command, `!…`, or as a path with spaces whose program has no `.exe` (or `.com`, `.bat`, `.cmd`), isn't run), and a folder's own `core.sshCommand` and `credential.helper` count only once it's trusted); the branch button opens the branch picker (also `switch_branch`, Switch Branch… in the palette): type to find a branch, or a new name and Enter to make it from the current one and switch to it. Choosing a branch switches the files and Git's index to it, as `git switch` does; it's refused, naming the files, when your changes to a file it changes would be lost (commit, stash or roll them back first; unsaved edits count too), and the open files it changes are reloaded. A remote branch (origin/feature) is switched to through a local branch of its name, made to track it when there's none. Under the branch row the message box takes a commit message: Commit (or Ctrl+Enter in the box) commits what's staged on the branch, said with its short id and subject ("Committed a1b2c3d on main: Fix the thing"), and the box empties; Amend, checked, replaces the last commit instead (its author kept; an empty box keeps its message). swala writes the commit itself (`commit`; your git `user.name` and `user.email` sign it, said when git doesn't know them) and runs the repository's `pre-commit` and `commit-msg` hooks first, as `git commit` does, their words in Output's Git channel; a hook refusing stops the commit. Hooks are programs the repository holds: they run only in a trusted folder, and a repository with one refuses to commit until you trust it. A detached HEAD, a merge, rebase, cherry-pick or revert under way, files in conflict, or nothing staged are said instead. While a merge, rebase, cherry-pick, revert, `git am` or bisect is under way, a bar at the top of Source Control says which ("Rebasing feat/x onto main · 2 of 3 · 1 file in conflict", "Merging feat/y into main", "Cherry-picking a1b2c3d"), and the status bar shows it beside the branch ("feat/x · REBASING 2/3", as git's prompt does). On the bar: Continue (`continue_operation`; off, saying why, while files are in conflict: resolve them and stage them first), Skip (`skip_operation`, for a rebase, cherry-pick, revert or `git am`) and Abort (`abort_operation`; a bisect's ends it with `git bisect reset`). git's own commands do these for now (`git rebase --continue`, `git merge --abort` …, taking the message git prepared), only in a trusted folder and with git on `PATH`, their output in Output's Git channel; a file with unsaved edits stops them, the open files are read again after, and a stop at the next conflict is said. Stashes are listed after the changes under "Stashes" (it folds too), newest first, each by its message and how long ago it was made; on its row Apply (it's kept), Pop (applied and dropped) and Drop (asked first), and the row chosen shows its changes in Review Changes, read-only (`show_stash`). The … menu beside Push has Stash… (a message, "Include untracked files", "Keep staged changes") and Stash Staged (only what's staged). git's own `git stash` does the writing for now, in a trusted folder only (git runs programs a repository's config names), its output in Output's Git channel; a file with unsaved edits stops it (the stash would take the file on disk), the open files are read again after, and a conflict on Apply or Pop is said, the stash kept; git runs only when the repository's work tree and git folder are trusted, not only a folder inside it. A repository with more than one worktree (`git worktree add`) lists them under "Worktrees", each by its folder's name and branch (or commit), the current one checked; one chosen opens its folder in this window, as Open Folder does (unsaved edits asked about first), and one whose folder is gone (prunable, as `git worktree list` says) or locked is said so. Switch Worktree… in the palette (`switch_worktree`) lists them too. The status bar shows the branch on the left, "feat (worktree)" in a linked worktree with the main one's folder in its description; pressed, it opens Switch Worktree… there, else the branch picker. On a branch's row: Merge it into the current branch (fast-forward only for now), Rename it, Delete it (asked first, saying how many of its commits aren't in the current branch); on a remote branch's row (origin/feature), Delete deletes it on the remote it's fetched from, asked first, naming that remote and branch, and refused when it's no longer at the commit you were asked about. The … button at the row's end has Push Tags (`push_tags`: the tags the remote lacks; one it has at another commit is left there) and Remotes… (also `manage_remotes`, Git: Manage Remotes… in the palette): each remote with its fetch and push URLs; type a new name and Enter, then its URL, to add one (a URL that reads as an option or would run a program, such as `ext::` or another remote helper, is refused); on a remote's row Rename it (its remote-tracking branches move and the branches tracking it follow) or Remove it (asked first: its remote-tracking branches go, and branches tracking it stop tracking), as `git remote` does (a config value continued on the next line with a trailing backslash, where it would edit, is refused: edit that with git). The Plugins view (Ctrl+Shift+X, its button counting the updates offered) takes it too: plugins installed and offered, a plugin's details opening in a tab ([Plugins](plugins.md#installing-plugins)). It's read when the folder opens (shown or not: the activity bar's count is right from the start), after a save and when the window gets the focus back, never holding up a frame. Ctrl+Alt+A stages the change at the caret (or Review Changes' selected row) and Ctrl+Shift+Alt+A unstages it; Ctrl+K Alt+A and Ctrl+K Shift+Alt+A do a whole file. swala writes git's index itself, under `index.lock` as git does, and stages the file as saved (a file with unsaved edits is refused until it's saved). A split index (`git update-index --split-index`) and a sparse one (`git sparse-checkout set --sparse-index`) are read; swala writes a full index back, which git reads as it is and splits or makes sparse again on its next write where `core.splitIndex` or `index.sparse` is set. Review Changes' headers say how many of a file's changes are staged. Each file in the explorer has an icon for its kind (code, text, config, image, script, archive…), folders open or closed. In a repository, a changed file's name is in its status color with its letter at the row's end (M modified, A added, D deleted, U untracked, C conflict; a screen reader hears "Modified"), and a folder holding changes takes the strongest of their colors (a conflict over a change over an addition), so a closed folder still shows there's work inside; they follow Source Control's status (read after a save and when the window gets the focus back), and `explorer.git_status` turns them off. Files git ignores aren't listed in the explorer at all. A right click on a row (or Shift+F10, the Menu key) opens its menu: New File…, New Folder…; Reveal in File Manager, Open in Integrated Terminal, Find in Folder…; Open Changes, Mention in Composer; Cut, Copy, Paste; Copy Path, Copy Relative Path; Rename…, Delete (one below the rows is the folder open's). What doesn't apply is off: Paste with nothing cut or copied, Open Changes outside a repository or on a folder, Rename and Delete on the folder open. On the tree F2 renames, Delete deletes, Ctrl+X, Ctrl+C and Ctrl+V cut, copy and paste. A rename or move carries open tabs, breakpoints and the language servers' view of the file along. Delete asks first and moves it to your trash (`$XDG_DATA_HOME/Trash`, by default `~/.local/share/Trash`, as the file manager's; restore it from there), closing its tabs; it's refused while an open file inside has unsaved edits, and when the file is on another disk than the trash; on Windows and macOS Delete is off for now (no Recycle Bin or Finder trash yet). A paste whose name is taken asks Replace (what was there goes to the trash) or Keep Both ("a copy.txt"); a copy into its own folder keeps both. Nothing inside `.git` or `.swala` is touched (in any case a disk may fold to), nor a path through a link. Files dragged in from a file manager open as tabs when dropped on the text or the tabs (a folder dropped alone opens as the folder, unsaved edits asked about first), are copied into the folder they're dropped on in the explorer (below the rows: the folder open; a name taken keeps both), are typed as quoted paths into the terminal, and become `@` mentions in the composer's box when they're inside the folder open. An explorer row dragged onto a folder moves it there (Ctrl held copies it; a name taken asks, as a paste does), onto the text opens it, and out of the window gives other apps its file to copy (never to move). The target is outlined while a drag is over it, and Escape cancels the drag. Editor groups sit in columns, and a column can hold groups stacked one over another: a tab dragged out of its strip, or a file dragged in, onto the outer quarter of a side of a group's text opens in a new group on that side (the half it would take is tinted, and a screen reader hears where it'd go); onto the middle of another group's text or its tab strip it moves there. Ctrl held copies a file's tab, leaving it where it was too (a page tab always moves), and a group's only tab dropped on a side of its own group opens the file in both. At four groups a side drops in that group. From the keyboard, Split Editor Down, Up and Left in the Command Palette split the shown file that way, and a tab's Move to Group has New Group Left, Right, Above and Below. With several groups each tab strip is named by its group's place ("Group 2 (bottom left)"). Stacked groups are kept in the folder's session. Only files on this computer are taken (at most 64 a drop); what's left out is said. Buttons at the title row's end toggle the side bar, the panel and the secondary side bar (each pressed while it shows, its key in its tooltip; the side bar's brings back the view it hid, Search or Source Control as much as the explorer, and with no folder open shows the explorer's Open Folder button), and Customize Layout… beside them lists the window's pieces, each checked while it shows, and the panel's position. Each piece can be hidden: the activity bar, the status bar, the menu bar (the Command Palette still has its items; hidden, Alt doesn't bring it back yet), the tab strip (the title names the file shown; Ctrl+Tab and Ctrl+PageUp/Down still switch), those buttons, the buttons at the tab strip's end (Previous Change, Next Change, Open Changes, Split Editor), the explorer's header tools and Source Control's counts: from Customize Layout… (also in View), the palette's Toggle commands or the settings window's Appearance section, each kept in your config.json. The secondary side bar (Ctrl+Alt+B, View › Secondary Side Bar) opens right of the editor, its width by its divider (Left and Right on it); Escape on its Close gives the text the keys, and whether it shows and its width come back with the folder. Any side view can live in either side bar, and the terminal and the composer in the panel too: Move View… (View › Move View…, `move_view`) asks for the view, then the place, and each view's header has a … button, Move to…, with the other places it can go. A view moved shows where it went and gets the keys; it keeps what it holds (Search's results, the terminal's shells and splits, the composer's session, still running). An agent can move views too, but never gives them the keys. Views in the secondary side bar get a toggle each along its header; the activity bar lists only the primary side bar's (the terminal gets a button there while it lives there). Each side bar's toggle (the title row's buttons, `toggle_primary_side_bar`, Ctrl+Alt+B) hides its view and brings that one back. Where views live is written to your config.json as `layout.views`; a folder that sets its own keeps the move to this window. Dragging views between places isn't there yet. F6 and Shift+F6 move between the explorer (or Source Control), the text (or the diff's rows), the open panels, the secondary side bar and the status bar; Escape in the
explorer goes back to the text. Along the bottom, the status bar shows the problems' count (click it for the panel) and, on the right, the
caret's line and column, the tab size, the line ending and the language. The title reads `● file — folder — swala` (the dot while the file has unsaved changes); a file's tab with unsaved changes has a dot where its close button goes, the close button again under the pointer. A binary file (a NUL in its first 8000 bytes, as git decides, or `.gitattributes` marking it `binary`) opens as a page saying it isn't shown, with its size; Open Anyway shows its text. A right click on a tab (or Shift+F10, the Menu key, on the tab strip: the shown tab's) opens its menu: Close, Close Others, Close to the Right, Close Saved (every tab without unsaved edits), Close All; Keep Open (the preview tab made a tab for good, Ctrl+K Enter), Pin (Ctrl+K Shift+Enter: a pinned tab comes first, shows a pin and no close button, stays through Close Others, to the Right, Saved and All and Ctrl+W (its menu's Close closes it), and is kept in the folder's session; Unpin puts it back); Split Right, Move to Group (another editor group, or a new group to the left, right, above or below; a group left with no tab closes); Reveal in Explorer, Copy Breadcrumbs Path (the file and the symbols around the caret, `src/a.zig > Parser > next`, from its language server); then the file's own items, as the explorer's menu has them, Rename… and Delete included (New File, Cut and Paste are off there). A page tab (Welcome, About or What's New, Settings, a plugin's details) has a menu too: Close, Close Others, Close to the Right, Close All, Split Right and Move to Group, which take the page to that group (a new group starts with the file behind the page). Close Others and Close All close page tabs as well as files, from a file's tab too, as do their commands (`close_other_tabs` with a page shown keeps that page). Closing the last tab leaves the editor empty, with the ways in (New File, Open File…, Go to File…) and their keys; Ctrl+N makes an untitled file.
What swala tells you (a save that failed, a plugin installed, a file that couldn't open) shows in a card in the
bottom right corner, above the status bar, over the text (above the panel when it's open below, left of it when it's on
the right, so its controls stay reachable): information goes after 8 seconds, a warning stays until
you close it (its × or Escape in the text).

## Starting it

```sh
swala                 # the Welcome tab, no folder open
swala notes.md        # a file (several: the first, the rest named in the window)
swala ~/code/app      # a folder: the project (File › Open Folder… changes it while swala runs)
swala .               # the folder you're in, as the project
swala -- -notes.md    # a file whose name starts with -
swala --wait COMMIT_EDITMSG  # a file, returning once you've closed it (git's editor, below)
swala -n ~/code/other # a new window (--new-window): the folder, or the Welcome tab with none
swala --version
swala --info          # swala, its build and your system, beside the impala (see below)
swala --help          # every option and environment variable (also -h)
```

An option swala doesn't have is an error naming it, exit status 2.

`swala --new-window` (`-n`) opens what it's given in a window of its own and, given nothing, the Welcome tab: the last
folder isn't reopened. In swala, File › New Window (Ctrl+Shift+N) does the same, and File › Open Folder in New Window…
(or Open in New Window on an explorer folder's menu, or the button beside a recent folder on the Welcome tab) opens a
folder there; the folder this window has open is refused. Each window is a swala of its own (its settings, fonts,
plugins and language servers loaded again) and stays open when the first closes.

> [!WARNING]
> New windows are Linux only for now. Don't open the same folder in two windows: they share its session and
> unsaved-text backups, so one can overwrite the other's.

Only a folder you name (or open with File › Open Folder…) is the project: project search, quick open and the explorer
work on it, and say so when there's none. The folder you start swala in isn't taken for one. File › Close Folder
(Ctrl+K F, `close_folder`) closes it: its tabs close (Save Changes? asks about unsaved ones; Cancel keeps all), the
Welcome tab shows, and swala started with no arguments opens no folder until you open one again. File › Save As…
(Ctrl+Shift+S) saves the file shown under another name, its tab that file from then on; File › Save All (Ctrl+Alt+S)
saves every file with unsaved changes, saying any it couldn't (changed on disk since) while the rest are saved, and
asks where for each untitled one in turn. With no arguments swala
shows the Welcome tab (Help › Welcome brings it back): New File, Open File…, Open Folder…, Go to File and the Command
Palette, then the folders and files you opened lately (the last 10, kept in `$XDG_STATE_HOME/swala/recent.txt`; one
that's gone is dropped). A file you open inside the folder open isn't listed: the folder is, as other editors list a
workspace and not its files; a file opened on its own, or from outside the folder, is. Tab moves through them and Enter opens one; a folder opens as the project. swala needs a desktop session, Wayland or X11 (on Wayland when there is one); without one it says what's missing and exits (see
[Troubleshooting](troubleshooting.md)).

### As git's editor

`swala --wait <file>...` opens the files and returns once you've closed every one of their tabs (or the window), exit
status 0; 1 when one can't be read, 2 for a folder. With a swala already running, they open as tabs there (over its
`--remote` socket) and `--wait` returns when you close them there; without one, it opens a window of its own, which
closes once you've closed them (Save Changes? first for any other file with unsaved edits). So git can use it for
commit, merge and tag messages and an interactive rebase's todo list:

```sh
git config --global core.editor "swala --wait"   # or GIT_EDITOR="swala --wait"
```

A commit, merge, tag or squash message (`COMMIT_EDITMSG`, `MERGE_MSG`, `TAG_EDITMSG`, `SQUASH_MSG`) opens as
git-commit, its `#` comment lines muted. Save, then close the tab: git goes on with what you saved.

A rebase's todo (`git-rebase-todo`) opens as a list, the rebase list: a row per commit, its command a dropdown (pick,
reword, edit, squash, fixup, drop), its short id and subject; other lines (`exec`, `break`, `label`, `reset`, `merge`,
anything swala doesn't know) are rows shown as written, and comments and blank lines aren't shown. Drag a row to a new
place, or move the selected one with Alt+Up and Alt+Down; p, r, e, s, f and d set its command, as in git's own
editor. Each change is an edit of the file's text, undone with Ctrl+Z as any other; Edit as Text (or
`rebase_list_toggle`, Git: Toggle Rebase Todo List in the palette) shows the text as written, and the same command
the list again. Save, then close the tab: git goes on with what you saved. A todo of more than 10,000 lines shows its
first 10,000; the rest are in the text.

Git: Rebase onto… in the palette (`rebase_onto`), or Rebase on a branch's row in Source Control's branch picker, runs
`git rebase -i <branch>` in the folder with this swala as git's editor: the todo opens as its list, and a reword's or
squash's message as a tab. Once git ends swala says so (a stop, for a conflict or an `edit`, in git's words: continue
or abort it with git), reads Source Control again and the open files without unsaved edits from disk. Only in a
trusted folder (git runs the repository's hooks), with no unsaved edits, and from the swala serving the `--remote`
socket (git reaches it there).

## swala --info

`swala --info` prints what a bug report wants, neofetch-style: swala's impala in ASCII art beside a title, a rule
and a row per fact (Build, Built (the build's date and the Zig it was built with), zui, Libraries, OS, Kernel, Uptime,
Desktop, Terminal, Shell, CPU, Memory), then the terminal's 16 colors as swatches. When a swala is running, its own
rows follow, asked over the `--remote` socket: its memory, files open and time up, Font, Theme, Keymap, the language
Servers running and their versions, Plugins, the Settings folders found and the Folder open (trusted or not, its git
branch). A fact swala can't find is left out, and a swala that doesn't answer within a second is too. It has no user
or host names and writes `~` for your home folder, but the folder's path and its git branch are there as they are:
read it over before you post it.

```sh
swala --info                  # in color on a terminal (24-bit when COLORTERM says truecolor, else 16 colors)
swala --info --color never    # plain; also when piped or NO_COLOR is set; --color always forces it
swala --info --json           # the same facts as JSON, for scripts and bug templates
```

The rows go below the art when the terminal is too narrow for both, and a row longer than the room it has (twenty plugins) ends in "…" there; `--json` has it whole. Help › About swala (`show_about`) shows the same
in the window, with the window's size (Display) too, and a **Copy** button that puts the plain text on the clipboard.

## What's New

After an update, swala opens **What's New in swala X.Y.Z** beside Welcome once: the release notes built into it,
each version since the one you ran last (newest first), breaking changes first under their own heading, links to
the pull requests and the full release notes on GitHub. No network: the notes come with the build. A first install
shows Welcome instead, and a development build shows nothing. swala remembers the last version run in
`version.txt` in its state folder (`~/.local/state/swala`). Help › What's New (`show_release_notes`) shows them
any time; `release_notes.show_on_update` set to `false` in config.json (or the settings' **Show What's New after an
update**) stops it opening by itself. With a file named on the command line its tab opens behind that file. The page
has the keys when it opens: the arrows, Page Up/Down, Space, Home and End scroll it, and Tab goes from link to link. It
shares the About tab's place: one or the other shows.

## Editing

- **Multiple cursors:** Ctrl+Alt+Up and Ctrl+Alt+Down add a cursor above or below, Alt+click adds one where you click,
  Escape goes back to one. Everything you type or delete happens at every cursor.
- **Find and replace:** Ctrl+F opens the find bar (the selection as its query), Ctrl+H with the replacement field.
  Match case, whole word and regex are toggles in the field (Alt+C, Alt+W, Alt+R). Enter and Shift+Enter (or F3,
  Shift+F3) go to the next and previous match, Alt+Enter selects every match, Ctrl+Alt+Enter replaces all. The count
  says "3 of 12"; on a big file it counts while the search runs ("Searching", then "3 of at least 120").
- **Regular expressions** are swala's own, close to Rust's regex crate: classes `[a-z]`, `\d \w \s`, Unicode
  categories `\p{L}`, groups `(...)`, `(?:...)`, `(?<name>...)`, repetition `* + ? {n,m}` (lazy with `?`), anchors
  `^ $ \b`, flags `(?i)`, `(?m)`, `(?s)`, `(?x)`. No backreferences or lookaround: every search runs in linear time.
  Replacements take `$1`, `${name}`, `$0` (the whole match) and `$$` (a dollar sign).
- **Project search:** Ctrl+Shift+F searches every file in the project that `.gitignore`, `.ignore`,
  `.git/info/exclude` and your global ignore file don't exclude (git's `core.excludesFile`, else
  `$XDG_CONFIG_HOME/git/ignore`, or `~/.config/git/ignore` without it), as you type, with the same options and a file filter. Files `.gitattributes` marks
  `binary` or `-text` are skipped, and so are those it marks `linguist-generated` or `linguist-vendored`. Search shows in the
  side bar, in the explorer's place (the Search button in the activity bar, or Ctrl+Shift+F, which also gives its field the
  keys when it's there already; Escape gives the text the keys and leaves it there; another side view takes its place and
  its results wait for it). Results are a tree by file, each with its folder and its count of matches (Left and Right, or
  its arrow, fold it), each match its line from a little before the match; Enter or a click opens one.
  Replace all changes every match, one undo step per file; a file changed since the search is left alone and
  counted. At most 10,000 matches are listed.
- **Undo and redo:** Ctrl+Z, Ctrl+Shift+Z or Ctrl+Y. Each edit command is one step.
- **The palette:** one box, whose list the first character of what's typed picks, as VS Code's quick open:
  nothing, the folder's files (Ctrl+P); `>` the commands (Ctrl+Shift+P: every command that needs no arguments by its
  title, "Select All Matches", with its shortcut); `:` a line, `:12` or `:12:5` (Ctrl+G: the line shown as you type,
  the caret moved on Enter, Escape scrolling back; past the end, the last line or the line's end); `@` the file's
  symbols (Ctrl+Shift+O); `#` the workspace's (Ctrl+T); `?` these prefixes, one chosen opening its list. Each key
  opens the box with its prefix typed, and typing or deleting one switches the list at once (a screen reader hears
  the list's name). With no folder open, or no language server for `@` and `#`, the list's one row says so, and `:`
  still goes to a line of the file shown. The other pickers (themes, fonts, profiles) are lists of their own.
- **Context menus:** a right click on the text opens its menu at the pointer (Shift+F10 or the Menu key, under the
  text): Cut, Copy, Paste; Go to Definition, Find References, Rename Symbol…, Code Actions…, Format Document; Stage
  Change, Roll Back Change. A right click outside the selection moves the caret there first; one inside keeps it.
  Items that can't act are off: Cut and Copy with nothing selected, the language items without a server that does
  them, the change items without a change on the caret's line. A right click on the line numbers offers Toggle
  Breakpoint and Edit Breakpoint… for that line (F9 and the palette do them by key).

## Merge conflicts

A file a merge, a rebase or a cherry-pick left in conflict shows git's blocks as they are, each side tinted: the
current side (`<<<<<<< HEAD` to `=======`, ours) green, the incoming side (to `>>>>>>>`, theirs) blue, diff3's base
(after `|||||||`) muted, and the marker lines in muted text. On each block's first line, after the marker, flat
buttons Accept current, Accept incoming, Accept both and Compare; the gutter has a bar on each of its lines (the first
names it: "Conflict 1 of 3, lines 12 to 20"; a click takes the caret there), and the file's tab says how many are
left ("a.zig (2 conflicts)"). Ctrl+K N and Ctrl+K Shift+N go to the next and previous one, Ctrl+K C, Ctrl+K I and
Ctrl+K B accept the current side, the incoming one or both at the caret; each is one undo step. Compare
(`compare_conflict`) shows the two sides in the diff view, Split. Markers are read as git writes them: seven
characters at a line's start, a label after `<<<<<<<` and `>>>>>>>`; a block with no `=======` or no end is plain
text, and a file over 16 MiB isn't searched. Source Control lists conflicted files first, under "Merge Changes", each
with how many conflicts are left in it on disk; one opened shows its conflicts (not its diff), and once none are
left its row offers Mark resolved, which stages it as `git add` does.

## Blame

The commit that last changed the caret's line shows muted at the line's end: its author, how long ago and its
subject ("Ada, 3 days ago · Fix the parser"), or "You · Not committed yet" for a line you've changed since HEAD
(typed, saved or not). It hides while you type and comes back a moment after. The status bar names it too (author
and when); pointing at it shows the commit's message, author, date and id, and pressing it opens a menu: Open Commit
(Review Changes of that commit against its parent) and Copy ID. swala blames the file itself from HEAD, as
`git blame` does, on a thread of its own (it's read again when the window gets the focus back and after a commit);
renames aren't followed, a binary file isn't blamed, and nor is a file over 16 MiB. The `inline_blame` setting turns
it off, and Git: Toggle Inline Blame (`toggle_inline_blame`) does for this run. Agents read it with `blame`.

With `git_code_lens` on (off by default; per language too, under `languages`), each function, method and type the
file's language server lists gets lenses on the row above it: its latest change ("Ada, 2 days ago", or "You, not
committed yet" when you've changed it since HEAD) and, when more than one person wrote its lines, "3 authors". The
first opens that commit's changes in Review Changes; the second says who wrote what share of its lines. They're
worked out again when the blame, the symbols or the text change (the symbols are asked again once you stop typing),
and follow the `code_lens` setting too.

Git: Toggle Blame Annotations (`toggle_blame_annotations`) adds a column left of the line numbers naming each line's
author and how long ago ("Ada · 3 days ago"), the lines of one commit grouped (the first named, the rest a bar), each
bar shaded by its commit's age among the file's (newer warmer); a click on a name opens that commit's changes.
Git: Show Line History (`show_line_history`) lists the commits that changed the selected lines (the caret's line with
none), newest first, as `git log -L` does from HEAD, merges included; one chosen opens its changes. Lines typed since
HEAD have no history and are left out. Both read on a thread, a newer ask cancelling the older. Agents read the last
history with `line_history`.

Git: Show File History (`show_file_history`; the explorer's and tabs' menus, the text's menu) lists the commits that
changed a file, or anything under a folder, newest first, as `git log -- <path>` does from HEAD (renames aren't
followed). A file's commit opens as a diff of that commit's change to it; Alt+PageDown and Alt+PageUp
(`older_revision`, `newer_revision`) step to the older and newer ones while it shows, Git: Compare Revision with
Working File puts that version beside your text, and Git: Restore This Revision puts its text in the file once you
say yes (one undo step, not saved). A folder's commit opens in Review Changes. The git lens's "N authors" opens the
file's history too. Agents read the last history with `file_history`.

## Selection commands

Commands that work on every selection at once, from the palette or a key: select the matches of a regular expression
inside the selections (Ctrl+K S), split them at it (Ctrl+K Shift+S) or into lines (Shift+Alt+I), keep or drop those
that match (Ctrl+K K, Ctrl+K Shift+K), replace in them with `$1` groups (Ctrl+K R, with a count of what it would
replace), upper, lower and title case (Ctrl+K U, L, T), and trim, sort, unique, reverse, rotate, align and number
them. A single selection works on its lines. Those that need a pattern ask for it (empty: the find query); each says
what it did, and each is one undo step.

## Language servers

swala runs a language server for the files you open and shows what it says: errors and warnings underlined and in
the gutter (F8 and Shift+F8 go to the next and previous), go to definition (F12), what a name is when the pointer rests
on it (a card with its signature and documentation, its code in its language's colors (a fence's language, else the
file's; one swala has no grammar for in one color; the same in the Markdown preview, a plugin's README and notebooks'
Markdown cells), kept open while the pointer is on the name or the card, scrolled
when long, always within the text, never over the panels below it; a server's plain text shown as written, not as Markdown; a key hides it, but
Ctrl+C with the pointer on it copies; Ctrl+K Ctrl+I shows the same at the caret), and the problems of every open file in a panel (Ctrl+Shift+M focuses it, Ctrl+J shows or hides the bottom panel).

**TypeScript's version.** For TypeScript and JavaScript files the status bar shows the TypeScript in use beside the
server ("TS 5.9.3"; "TS 7" for TypeScript 7's own server), its description saying where it comes from: the project's
(`node_modules/typescript`), swala's, or the settings'. Pressed, or TypeScript: Select TypeScript Version… in the palette
(`select_typescript_version`), it lists swala's version (once swala has downloaded its typescript-language-server), the project's when the folder has one (TypeScript 6 and older
through its tsserver, 7 and newer through its native `tsc --lsp` (npm's `@typescript/typescript-<system>` package, no Node.js)) and TypeScript 7, the one in force
marked. The choice is the folder's, written into its `.swala/config.json`, and its servers start again with it, no
restart of swala needed. An untrusted folder can't choose (its `language_servers` aren't read until it's trusted); the status bar's version is left out when the bar is too narrow for it.

**The bottom panel** holds Problems (its tab counting them, "Problems (3)"), References while there are some,
Output, Terminal, the Debug Console once a session has started and each plugin's panel:
a tab each along its top, one showing at a time. The shown panel's own buttons sit at the strip's end (Output's
channel, Copy All and Clear; the terminal's New Terminal with Profile dropdown, New Terminal, Split Terminal and Kill Terminal), then Maximize
Panel Size and Hide Panel. Ctrl+J (`toggle_panel`, View › Panel) hides it and brings it back on the tab shown last, the
terminal included; each panel's own key (Ctrl+Shift+M, Ctrl+K Ctrl+H, Ctrl+\`, Ctrl+Shift+Y) shows
it there. Ctrl+PageDown and Ctrl+PageUp with the panel's keys go through its tabs (over a terminal, through the
terminals while there are two or more); F6 stops on its tabs, then its panel. On the tabs the arrows show each panel
and keep the keys there; a click gives the panel the keys. Escape in it hides it, but over a
terminal, where Escape is the shell's. In a narrow window the shown panel's own buttons give way to the tabs (their
commands stay in the palette). The folder remembers its height and the tab shown last; it opens hidden.

Where the server offers them (Go's items are disabled where it doesn't):

- **Find references** (Shift+F12) lists where what's at the caret is used, its declaration too, in the bottom panel's
  References list, by file and line; Enter opens one. The panel's Problems and References switch between its two lists.

**Output** (Ctrl+K Ctrl+H, View › Output, or the panel's Output tab) shows what was said, one channel at a time:
`swala` (its own log lines, at the level `SWALA_LOG` picks), each language server's stderr (`zls (zig)`), each
code plugin's log lines (`Plugin: <id>`), and `Grammars` (a grammar that crashed swala last time: its language, its flag, its library). Each keeps its last 256 KiB
of whole lines, colors and other escape sequences left out. Copy All puts the channel on the clipboard, Clear empties
it. The Filter lines field above the text shows only the lines that match, with Match Case and Use Regular Expression
beside it (Alt+C and Alt+R in the field, as in the find bar) and the count ("3 of 120 lines"; a pattern that isn't
one says why); Escape in it empties it first. The Debug Console has the same filter. The view stays at the newest line while it's there; scroll up and it stays put. A grammar that crashed swala is
said once when swala starts, in a warning with Show Output. A server's stderr no longer goes to swala's.
- **Rename** (F2) asks for the new name in a prompt at the name, selected; Enter renames it everywhere the server says.
  Each file changes in one step (Ctrl+Z undoes it there); a file that wasn't open is opened, and one with no unsaved
  edits is saved, unless it is outside the folder open: that one is left unsaved for you to look at. If the server refuses, or the edit is for text that changed since, or it would create, rename or
  delete files, nothing changes and the window says why.
- **Code actions** (Ctrl+Period) shows the server's fixes and refactors at the caret in a menu. On the caret's line, a
  problem's marker in the gutter becomes a light bulb that opens them. An action's edit is applied as a rename's is,
  and its command runs on the server. A server's own edits (`workspace/applyEdit`) are applied the same way.
- **Signature help**: typing a character the server names (often `(` and `,`), or Ctrl+Shift+Space, shows the call's
  signature above the caret, the parameter you are on in bold. Typing goes on into the text; it follows the caret and
  hides when the server has nothing to say or on Escape.
- **Symbols**: Ctrl+Shift+O lists the file's symbols in the palette (`@`), nested ones indented; Ctrl+T searches the
  workspace's (`#`), asking the server again as you type. View › Outline shows the file's symbols in the side bar.
- **Inlay hints** (types, parameter names) the server offers for the lines shown are drawn muted after their line's
  end, not between characters yet; the `inlay_hints` setting (`false`) turns them off.
- **Code lenses** the server offers ("Run test", "3 references") show as a row of muted labels above their line; a
  press runs one through the server, and a reference count opens Find References there. Show Code Lens Actions (in the
  palette) lists the caret line's lenses in a menu, for the keyboard. A lens the server fills in later shows once it's
  in view; one it can't run is said in its words. The `code_lens` setting (`false`) turns them off.
- <a id="run-file"></a>**Run File** (`Ctrl+Alt+N`, the ▶ on the editor's title row, the text's menu, the Run menu) runs the
  shown file with its language's command (config.json's `runners`: `python3 -u`, `node`, `zig run`, a C file compiled
  and run…) in a terminal tab of its own: running it again closes the last run's tab. It saves the file first
  (`run.save_first`); an untitled file runs through a copy, its language from its `#!` line or modeline. **Run
  Selection in REPL** sends the selection, or the caret's line, to the language's REPL (`runners.<language>.repl`),
  one terminal per language, started the first time. **Stop Running** (`Ctrl+Alt+M`) kills what Run File started.
  A program not installed is said; both run only in a trusted folder.
- **Run and Debug** above an entry point (a Zig `main`, or whatever a plugin's runner takes): Run starts it in a new
  terminal, Debug in the debugger when its runner says how. Each run is kept as a run configuration (the last five,
  until swala quits): Edit Run Configuration… (Run menu) sets its arguments (words, `'quoted parts'` whole),
  environment (`NAME=value …`) and working folder, and the next Run, Run Without Debugging (the caret's entry point)
  or Run Last (`Ctrl+F5`) runs it the same way. A file with unsaved edits is saved first. Runs only in a trusted
  folder: they run the project's code.
- <a id="tests"></a>**Run Test and Debug Test** above each test (a Zig `test`, or whatever a plugin's test runner
  takes), and **Run All** above the file's first when its runner can run them all. Once a run ends its result shows
  until you edit the file: "Run Test (passed)", "Run Test (failed)", the counts on Run All and in the status bar
  ("Tests: 3 passed, 1 failed"; press it to run the failures again), a failed test's line underlined as an error.
  Each test's own result comes from the run's output when the runner says how to read it, else the run's exit stands
  for what it ran. **Rerun Last Test** and **Rerun Failed Tests** (the Run menu, the palette) run them again: one
  failed, that test; several, the file's tests (Run All) or, when the runner can't, the first of them.
- <a id="tasks"></a>**Tasks**: Run Task… (the Run menu, the palette) lists the folder's `.swala/tasks.json` tasks, then
  what its package.json (`npm: <script>`), Makefile (`make: <target>`), justfile (`just: <recipe>`) and build.zig
  (`zig: <step>`) hold, and runs the one you pick in a terminal tab of its own. **Run Build Task** (`Ctrl+Shift+B`) runs
  the default build task, or the only one, else asks. **Rerun Last Task** and **Terminate Task** follow the last one.
  A package.json, Makefile, justfile or build.zig shown has **Run script** / **Run** lenses above each, run in that
  file's folder. tasks.json is VS Code's subset:

  ```jsonc [.swala/tasks.json]
  { "version": "2.0.0", "tasks": [
    { "label": "build", "type": "shell",            // shell: through /bin/sh -c; process: the program itself
      "command": "zig build", "args": [],           // ${workspaceFolder}, ${file}… filled
      "options": { "cwd": "${workspaceFolder}", "env": { "A": "1" } },
      "group": { "kind": "build", "isDefault": true }, // or "build", "test"
      "problemMatcher": "^(?<file>[^:]+):(?<line>\\d+):(?<column>\\d+): (?<severity>\\w+): (?<message>.*)$" } ] }
  ```

  A `problemMatcher` is a regex with `file` and `line` groups (and `column`, `end_line`, `end_column`, `severity`,
  `message`, `code`, as a plugin linter's): once the task ends, each line it matches is a problem in that file when the
  file is open, listed in the Problems panel; named matchers (`$tsc`) aren't read yet. Tasks run only in a trusted
  folder, and one naming the shown file (`${file}`…) only when that file's folder is trusted too. In a shell task's
  `command` each variable's value is passed through the environment (`SWALA_VAR_0`…), never read as code.
- **Format Document** (Ctrl+Shift+I) runs the language's formatter: a plugin's (see [plugins](plugins.md)), else the
  language server's. Format Selection (Ctrl+K Ctrl+F) formats the selection through the server. The result goes in
  as one undo step, changing only what differs, so carets elsewhere stay. If the text changed while it worked, or the
  formatter failed, nothing changes and the window says why (a formatter's first line of errors). With
  `"languages": { "rust": { "format_on_save": true } }`, Ctrl+S formats first, then saves.
- **Linters** from plugins run when a file opens or is saved; their problems show with the language server's (see
  [plugins](plugins.md)).
- A server's long task (indexing) shows in the status bar, as "zls: Indexing 40%", until it ends. Files created or
  deleted in the folder outside swala are told to the servers when the window gets the focus back.
 The bottom panel has a divider above it: drag it, or Tab to it and move it with the arrow keys (Home and End to the
limits); its height and the explorer's width come back with the folder. `toggle_maximized_panel` (the strip's Maximize
Panel Size) gives it the text's room, and back. View › Panel Position… (`move_panel`) puts the panel left or right of
the editor instead, its whole height, the divider beside it moved with Left and Right (its width kept apart from its
height); the choice is written as `panel.position`.
> [!WARNING]
> A language server runs with your rights and may run the project's own code: `zls` builds the project's
> `build.zig` to find its packages. In a folder you don't trust, set `"zig": null` first.

Language servers come from plugins ([Plugins › Language plugins](plugins.md#language-plugins): Zig files get `zls`
with the zig plugin), or are set in `config.json` (`language_servers`, below). TypeScript and JavaScript files in a
folder you don't trust run swala's own
TypeScript, not the project's `node_modules/typescript` (the status bar says "swala's (the folder isn't trusted)"):
trusting the folder starts them again on the project's (or swala's when the project has none), or the version Select
TypeScript Version… picked. That holds for the typescript plugin's servers; a `language_servers` entry of your own
with its own `command` replaces them, and runs as you set it. A server that stops is started again after a few
seconds, up to five times in three minutes. At most 8 run at once.

### Completion

Suggestions open under the caret as you type a word (from its second letter), after a character the server says asks
for them (`.` in most languages), or on Ctrl+Space. They come from the file's language server, or, with none, from
the words of the open files. Typing narrows them, Up and Down choose, Enter or Tab put one in (with any import the
server adds along with it: one undo takes both back), and Escape closes them; the chosen one's documentation shows
beside them. A snippet goes in with its placeholders' defaults and the caret where it says. `"completion": false`
in config.json turns the typing trigger off; Ctrl+Space still asks.

Servers start in your login shell's environment, as a terminal would give it: started from the desktop, swala asks
`$SHELL -l -i` for it once (in your home folder, with `SWALA_RESOLVING_ENVIRONMENT=1` set so your rc files can skip
slow setup), and in each folder you trust, so direnv, mise or asdf apply there. Servers wait until it comes; past 3
seconds the window says so, and past 10 swala gives up and says that too. Started from a terminal, swala keeps the
environment it was given (it already came through your shell), though trusted folders are still asked. `env` in
`config.json` adds or unsets variables on top, and a server's program is found on the `PATH` that results.

A server's `binary` says where its program is and how it runs, over what its `command` says:

```jsonc
"language_servers": {
  "rust": { "binary": { "path": "${userHome}/sdk/bin/rust-analyzer", "args": [], "env": { "RA_LOG": "info" } } },
  "zig": { "binary": { "path": "${workspaceFolder}/tools/zls" } }  // this folder's own zls
}
```

Set alone in a layer, `binary` is laid over the server a lower layer (or a plugin) sets; with none below, it's left out. The
program is, first to last: `binary.path` (a folder's own, once you trust it, then yours), the program found on the
`PATH` above, then a plugin's own copy; `ignore_system_path` skips the `PATH`. A `binary.path` that isn't a program is
said in the window and the server isn't started: no other program is tried in its place. `${env:NAME}`,
`${workspaceFolder}` and `${userHome}` are filled in in `path`, `args` and `env`'s values; a `null` in `env` unsets a
variable. The status bar names the open file's server: press it to see its program, whether it runs, where `binary`
was set and its variables.

## Terminal

Ctrl+\` (`toggle_terminal`, View › Terminal) shows the bottom panel's Terminal tab and gives it the keys, opening a
terminal if none is open; pressed again, it hides the panel and the text has the keys back. Ctrl+Shift+\`
(`new_terminal`, or the strip's New Terminal) opens another; with two or more they're listed down the panel's right
side, each named by its number and the shell or the title the program set, with a button closing it (Delete on the list
closes the one selected). Kill Terminal (`kill_terminal`) closes the active one, its shell hung up. A terminal runs
your `$SHELL` (else `/bin/sh`) in the folder open, or your home folder, in the environment language servers get (your
login shell's, the folder's, then `env` from config.json), with `TERM=xterm-256color`, `COLORTERM=truecolor` and
`TERM_PROGRAM=swala`.

**Profiles:** `terminal.profiles` in config.json names other programs a terminal can run (fish, a `nix develop`
shell, a container's), and `terminal.default_profile` the one Ctrl+\` and Ctrl+Shift+\` open. With none set, the shells
`/etc/shells` lists that are installed are offered (never written into config.json). Terminal: Create New Terminal
(With Profile)… (`new_terminal_with_profile`) picks one in the palette; its tab shows the profile's name beside the
title the program sets. A profile whose program isn't there is said, and nothing runs in its place. A folder's own
profiles (`.swala/config.json`) apply once the folder is trusted, as language servers do.

**Split terminals:** Ctrl+Shift+5 (`split_terminal`, the strip's Split Terminal, or the terminal's menu) opens another
terminal beside the one shown, in the same tab: its own shell (the one beside it ran, if that was a profile; else the
default), its own screen, a divider between them that you drag or move with the arrow keys. The one with the keys is
outlined; Alt+Left and Alt+Right move the keys between a split tab's terminals (`focus_previous_terminal_split`,
`focus_next_terminal_split`; over a tab that isn't split those keys stay the shell's), and so do F6 and a click. Each
reads to a screen reader as "Terminal 2, split 2 of 2: bash", its number as in the terminals' list. A split you close (Kill, or Enter once its shell has exited and
it says so) gives its room and the keys to the one beside it; closed from the terminals' list, the keys stay in the
list. The last one closes the tab. In the terminals' list a split tab is one row ("1: bash (2 splits)") with its
splits under it; closing that row closes them all. Ctrl+PageUp/Down go by tab. Find (Ctrl+F), selection, copy and
paste act on the split with the keys. Splits are side by side only, and a folder's session doesn't keep them (it
doesn't keep terminals). The strip's New Terminal with Profile dropdown lists the profiles, the default marked;
choosing one opens a new terminal tab running it (in a narrow panel it's left out; the palette's command stays). It's drawn in the editor's font and the theme's terminal colors (see [themes](themes.md)), bold and
italic text drawn heavier and slanted from that font. The cursor takes the shape the program sets (block, bar or
underline) and blinks when it asks, at your desktop's caret blink pace (not at all when blinking is off).

The keys go to the shell, Escape, Ctrl+C, Ctrl+W and Ctrl+K included, except the window's own: the palette
(Ctrl+Shift+P), quick open (Ctrl+P), Ctrl+\` and Ctrl+Shift+\`, Ctrl+Shift+M, Ctrl+J (the panel), Ctrl+Comma, switching tabs, zoom (Ctrl+=, Ctrl+-, Ctrl+0, and with Shift the window's), the theme
picker and project search. Over the terminal, Ctrl+PageDown and Ctrl+PageUp move to the next and previous terminal. F6
moves on to the next region. Ctrl+Shift+V pastes (bracketed when the program asks for
it). The wheel and Shift+PageUp/PageDown scroll back through the last 10 MiB of output; typing goes back to the
bottom. A shell that ends says how, and its tab stays until closed (Enter closes it); closing a tab hangs its shell up. The dock's
height is kept with the folder's other sizes.

Drag over the text to select it, double-click to select a word, triple-click a line, and Shift+click to select from
where you last pressed. The selection stays on its text as output scrolls it. Once you let go it's the primary
selection, which a middle click pastes (a middle click in the terminal pastes yours); Ctrl+Shift+C copies it to the
clipboard. Ctrl+click opens a link: one a program wrote (OSC 8), or a plain `http://`, `https://` or `file://` URL;
the pointer turns into a hand over one, and a tooltip shows where it goes (a program's link can show one address and
go to another; anything but plain ASCII in it is shown escaped). A `file://` link opens the file in a tab here, never
in the desktop's app for it, so output can't start a program. A program that takes the mouse (`htop`, `vim` with
`mouse=a`, `tmux`) is told its presses, releases, wheel and, when it asks, motion; hold Shift to select or scroll back
instead.

A right click on the terminal (Shift+F10 or the Menu key with its keys) opens its menu: Copy (off with nothing
selected), Paste, Select All (the scrollback too), Clear (the scrollback and the lines above the cursor's go, its line
at the top; nothing is sent to the program), New Terminal and Kill Terminal. Not while a program has the mouse or a full-screen program (less, vim)
shows: those keys and clicks are its.

Ctrl+F over the terminal finds text in its scrollback (the last 10 MiB) and on its screen: the find bar over the
grid's right side, the matches highlighted (the current one stronger and outlined), Enter going to older matches and
Shift+Enter to newer ones, the view scrolled to each (below the bar), "1 of 4" counted from the newest. New output is counted in
while it's open; matches that fall out of the scrollback are dropped. Match Case and Whole Word work; Regex isn't
available in the terminal yet (it says so). Escape closes it and gives the shell its keys back. A full-screen program
(less, vim) gets Ctrl+F itself.

Screen readers read the terminal as a document, a line per row, its caret the cursor; scrolled back, the lines shown.
New output is announced politely, its last three lines at most every half second; what you type isn't read back as
it echoes. Linux only.

## Breakpoints

`F9` sets a breakpoint on each caret's line, or takes out the one there; so does a click left of the line numbers,
and a click on a breakpoint takes it out (a click on a number still selects its line). Each is a red dot in the
gutter, read as "Breakpoint on line 12"; on a line with a problem it names both ("Breakpoint on line 12; Error: …"),
and the problem stays a keystroke away (`F8`, the hover, Problems). Each one set or taken out is said ("Breakpoint
removed from line 12 (it had: x > 1)", so a condition taken out by mistake can be typed again). A disabled breakpoint
is a ring. A condition, a hit count or a log message makes it
a conditional breakpoint (a dot with "=") or a logpoint (a diamond); agents set them through `edit_breakpoint`.

Breakpoints follow the text as you edit: a line typed above moves them down, a line joined into the one above takes
its breakpoint along. A formatter or a reload that keeps a line keeps its breakpoint. Deleting a breakpoint's line hides it, and the undo that brings the line back brings it back.
They're kept per folder in swala's state folder beside its session (never in the project, since a debugger runs
conditions and log messages as code); with no folder open, for the run. A debugger that can't bind one, or can't
do conditions, hit counts or logpoints, shows it as an outline and says why in its label.

### Starting a debugger

Start Debugging… in the palette starts a launch configuration: the folder's own in `.swala/launch.json`
([Launch configurations](configuring.md#launch-configurations)), then those a plugin's debugger brings for the shown
file's language ("Debug the file"). With several, it lists them, the one started last first. swala starts
the debugger, sends it your breakpoints (again as you change them), and says what happens: "Debugging Run tests",
"Paused on line 12 of main.zig: breakpoint", "Debugging Run tests ended (exit 3)", or why it couldn't start. What the
program and the debugger write goes to Output's Debug channel. Stop Debugging ends it, and the program with it when the
debugger can. Starting a debugger is yours alone: agents can't (it runs programs), and they set a breakpoint's
condition or log message, or add a watch expression, only in a trusted folder. One session runs at a time.

### Run and Debug

Paused, swala shows the frame's file with the caret on its line, the line highlighted ("Paused here: breakpoint" is
read with the caret there) and an arrow in the gutter ("Paused on line 12: breakpoint") until it goes on. `F5` continues, `F10` steps over, `F11` into, `Shift+F11` out,
`Shift+F5` stops, `Ctrl+Shift+F5` restarts (the debugger's own restart, else stopped and started again); Pause has no
key: the toolbar, the Run menu and the palette have it. While debugging, the menu bar's keys (`F10`, `Alt`) are off;
the debug keys go to the shell while the terminal has the keys.

The Run and Debug view (`Ctrl+Shift+D`, the activity bar's bug, View › Run and Debug; it shows itself the first time
a session starts) has the toolbar (Continue or Pause, Step Over, Step Into, Step Out, Restart, Stop; with nothing
running, Start Debugging and Open launch.json), a field adding a watch expression (Enter), and a tree: Call Stack (the
paused thread's frames; Enter on one shows it), Variables (the frame's scopes; Right and Left open and close them a
level at a time, and what you open stays open across steps), Watch (each expression's value in the frame shown;
Delete removes one) and Breakpoints (Enter goes to one, Space turns it on or off, Delete takes it out, F2 edits it).
Watch expressions are kept per folder in swala's state folder, never in the project.

Edit Breakpoint… (Run › Edit Breakpoint…, the palette) opens a dialog on the caret's line: Condition, Hit count,
Log message and Enabled, filled from the breakpoint there. Save sets them (an empty field clears its value), Remove
takes it out, Escape changes nothing.

The Debug Console (`Ctrl+Shift+Y`, View › Debug Console, a tab of the bottom panel listed once a session has started)
shows the program's output and what you evaluate, in the order they came; Output's Debug channel keeps a copy. Type an
expression in its field and press Enter: it's evaluated in the frame shown (while running, globally), echoed as
`> expression` and answered below; screen readers hear the answer. Up and Down bring back what you typed before (the
last 100, not kept between runs); Escape closes the panel; Copy All copies it, Clear empties it. Evaluate in Debug
Console… (the palette) opens the field with the selection or the expression at the caret in it. Results are text: to
open a structure, add it as a watch. A new session, or another folder, starts the console empty.

Paused, resting the pointer on a name, an `a.b` or `p->q` chain, or a one-line selection shows its value
("a.b: i32 = 3") over it in place of the language server's card, when the debugger can evaluate for hovers; while it
waits, or when the evaluation fails, the server's card shows as before. A key hides it until the pointer moves.

A debugger that asks to run its program in a terminal (DAP's `runInTerminal`, `console: integratedTerminal` in many
launch configurations) gets a new terminal tab running it, said in a notice; the text keeps the keys. Only debuggers
swala started itself may ask (not one reached through `debugServer`), never for a shell command line, and one program
at a time; an external terminal asked for runs in a tab too.

## Composer

The composer is an agent in the side bar: it reads, edits and runs code in the folder you have open, when you ask it
to. It is there only while a plugin brings one and is turned on: the claude plugin (install it from the Plugins view),
off until you turn it on (its switch in the Plugins view, or `"plugins": { "enabled": ["claude"] }`), and needs Claude's Agent Client Protocol
adapter (`npm install -g @agentclientprotocol/claude-agent-acp`). Then `Ctrl+Alt+I`, View › Composer or the activity
bar's robot shows it.

An agent runs programs, so it starts only in a trusted folder (else the view offers Trust Folder). Start opens a
session at the folder's root; an agent that wants you signed in first shows its ways of signing in as buttons. What
it writes on stderr is in Output's `Agent: <name>` channel; if it stops, the view says why and offers Start Again,
the transcript kept.

The transcript shows your messages and the agent's (as Markdown), its thoughts folded (press one to read it), each
tool call as a card (what kind, its title, its status in words: Waiting, Running, Done, Failed; and what it shows:
text, a diff, a terminal), and its plan as a checklist. A diff shows its file's whole path and each side's first 40 lines, wrapped, with Show All for the rest (it says how many lines aren't shown); characters that could hide or reorder text (bidi and zero-width ones, controls, bytes that aren't UTF-8) show as escapes such as `<U+202E>`. When the agent asks before acting, its question is a card
outlined in the warning color with its choices as buttons, also said aloud; only you can answer, an agent or a
remote client can't. Type in the box at the bottom: `Enter` sends, `Shift+Enter` starts a new line, `Escape` stops the
turn (Send turns into Stop while the agent works, and Stop answers its questions as cancelled). The mode picker beside
Send switches the agent's mode, once the agent agrees. Typing `@` in the box lists the folder's files (as quick open walks them),
`@selection` and `@problems`; Up and Down move, `Enter` or `Tab` puts one in, `Escape` closes the list. A mentioned
file inside the folder goes with the message as a link, or with its text when the agent takes embedded context (at
most 1 MiB a file and 8 MiB a message; bigger files, binary ones and those past that go as links); `@selection` sends
the editor's selection and `@problems` the open files' problems (only of files inside the folder, as the agent's
own reads are). A mention outside the folder, or of a `.git` or
`.swala` folder, stays plain text. `/` as the message's first word lists the agent's own commands. The list follows
the word at the caret, anywhere in the message. A mention put in from the list is a chip: the caret steps over it and
`Backspace` removes it whole. New Session (the header's button, `new_composer_session`)
starts it afresh. A screen reader hears the agent's newest words as a status, at most every 2 seconds.

Each folder keeps its sessions: under Start, Recent sessions lists the newest eight by their first message and when
they began. Press one to reopen it: the agent replays it into the transcript. An agent that can't reopen sessions
has its sessions listed as such, and when one is asked for anyway, a new session starts and swala says so. The
composer used last in a folder is picked again there. `composer_sessions` lists them all (at most 200 a folder, the
oldest dropped) and `open_composer_session` reopens one by its `id`. They're kept in swala's state folder
(`sessions/<hash>.composer.json`), never in the project.

The agent reads and writes files through swala, so it sees what you see: an open file's text as it is, unsaved
edits too. A write changes only the lines that differ, as one undo step of its own (your carets and breakpoints stay
where they were), and is saved when the file had no unsaved edits; a file with unsaved edits is changed in its tab and
left for you to save. A new file is made and opened. The agent can only write a file it has read, and only if no one
changed it since (you typing, another program): else it's told to read it again, and your text stays. It can't reach
past the folder (links are followed first), into a `.git` or `.swala` folder, a binary file or one past 64 MiB; it's
told why. A card whose diff swala wrote has Review (the file shown, and what swala applied beside what was there:
`review_composer_edit`) and Undo (that write taken back: `undo_composer_edit`; refused once you edited the lines
since). A program the agent runs opens in a terminal tab of its own ("Agent: sh"), in
the folder or a folder inside it, without taking the keys; at most 8 at once. The agent reads the last of its output as
plain text (at most 1 MiB, or less if it asks) and its exit code; it can stop the program or let the terminal go, and
all of them are let go when the session ends or the folder changes. Its card shows the terminal's last lines and Show
Terminal. Closing the tab yourself ends the program.

## Images

An image file opens as its picture, not its bytes: PNG, JPEG, GIF and WebP (animations play; only the first frame
under reduced motion), BMP, ICO, JPEG 2000 and SVG, told by what the file holds, not only its name (a PNG named
`.txt` shows as an image; a text file named `.png` as text). It starts fitted to the tab, never enlarged past its own
pixels. The wheel zooms about the pointer; with the image's keys, + and - zoom, 0 fits it again, 1 shows it at 100%
and the arrows pan; a drag pans too. Past 8× its pixels are drawn as squares with a grid between them. The status bar
shows its size in pixels, the file's size, the zoom ("Fit 100%") and its format. An SVG's Open as Text button, above
the picture, (`image_toggle_text`) shows its source, colored, and the command again goes back to the picture. A file
that's damaged, or larger than 256 MiB or 64 million pixels, is said in a notice and shown as it would be without the
viewer: an SVG's text, another's binary page (Open Anyway). An image file changed since it was saved (an empty `.svg`
being typed into) shows as text. Images are decoded off the window's thread, and again when the file changes on disk. Screen readers hear "Image: logo.png, 512 by 512 pixels" and the zoom. Ctrl+Plus,
Ctrl+Minus and Ctrl+0 still zoom the font, and there's no checkerboard under transparency yet.

## Videos

A video file plays in its tab: WebM and Matroska (VP8, VP9) and MP4 and QuickTime (VP9), told by what the file holds.
It opens paused on its first picture (nothing plays until asked, so reduced motion is respected); Space or K plays and
pauses, as does a click on the picture, J and L go 10 seconds back and on, Left and Right 5, Home and End go to the
start and the end, F shows it fullscreen (the window fullscreen and the video over all of it, its picture centred in its
own aspect on black; Escape or F leaves), and the bar along the bottom has the same controls, the time and a seek bar. Subtitle files beside it with its
name (`clip.vtt`, `clip.en.srt`: WebVTT or SubRip) are offered in the bar's captions menu as "Captions" or "Captions
(en)", off until chosen; C turns them on and off. The status bar shows its size in pixels, the file's size, its length
and its codec; `video_info` gives the same to agents. A video whose codec swala doesn't decode (H.264, AV1) is said so,
as is one that's damaged or larger than 256 MiB, and shows the binary page; one that stops decoding while it plays is
said too. A playing video pauses when you leave it: another tab shown, its tab closed. Screen readers hear
"Video: clip.webm, 64 by 48 pixels" and its state and time ("Paused, 0:00 of 0:01"). There's no sound yet, and a
Matroska file's own subtitle tracks aren't offered.

## Audio

A WAV file plays in its tab: its name, the time, play and pause, a seek bar, mute and the volume. Nothing plays until
asked; Space or K plays and pauses, J and L go 10 seconds back and on, Left and Right 5, Home and End go to the start
and the end, Up and Down change the volume and M mutes. Sound goes to the desktop's sound server (PulseAudio, or
PipeWire through pipewire-pulse); without one the page says so and Play is off. A playing sound pauses when you leave
it. The status bar shows its length, sample rate, channels and the file's size; `audio_info` gives the same to agents.
A damaged file, or one past what swala reads (256 MiB, about six minutes of stereo), is said so and shows the binary
page. Screen readers hear "Audio: beep.wav, 0:02" and its state and time ("Paused, 0:00 of 0:02"). Other formats (Ogg,
FLAC, MP3) come as zui decodes them.

## Notebooks

A Jupyter notebook (`.ipynb`, nbformat 4) opens as its cells: code cells as editors colored in the notebook's
language, Markdown cells drawn as Markdown (a double click or Enter edits one, Escape draws it again), raw cells as
text, each code cell's outputs under it. Screen readers get a list, "Cells", of "Code cell 3", "Markdown cell 4".
Show JSON (`notebook_toggle_json`) shows the file's text instead; a file swala can't read as a notebook says why,
with its JSON a button away.

- **The keys** are VS Code's. In a cell, Escape leaves it, Ctrl+Enter runs it, Shift+Enter runs it and goes to the
  next (past the last, a new code cell), Ctrl+Z and Ctrl+Shift+Z undo and redo what was typed in that cell. On the
  list of cells: Up and Down (or K and J) select, Enter edits, A and B add a code cell above and below, D D deletes,
  M, Y and R make it Markdown, code and raw, Alt+Up and Alt+Down move it, Ctrl+Z undoes the last change to the
  notebook. Every one is a command (`notebook_*`, [Commands](commands.md)).
- **Saving** is the file's, as for any other (Ctrl+S, hot exit, Save Changes?): what's typed in a cell changes only
  that cell's source in the file; a cell moved or deleted keeps its bytes; a cell added or retyped is written as
  nbformat does, with only the fields nbformat defines (a code cell made Markdown or raw loses its outputs and
  execution count, as in Jupyter). Everything else in the file, metadata swala doesn't know and outputs included, is
  kept byte for byte.
- **Outputs** are those the file holds: streams as text in their ANSI colors (stderr on a red tint), errors as
  their traceback, results and displays as their PNG, JPEG or SVG image, else their text (HTML is shown as its
  plain text, and says so; a type swala doesn't show is named as such). A long output shows its first 5,000 lines.
  Screen readers read each as "Output 1 of cell 2: stdout", its text without the escapes.
- **Running cells** needs a kernel, which swala doesn't have yet.

## Syntax highlighting

JSON (`.json`, `.jsonc`), Zig (`.zig`, `.zon`) and Markdown (`.md`, `.markdown`, with code blocks colored in their
own language), through tree-sitter; git's messages and rebase todo lists by a lexer ([As git's editor](#as-gits-editor)). A file's language comes from its extension, else its first line (`#!`, an
Emacs `-*- mode: x -*-` or a Vim `vim: ft=x` modeline), or from `file_types` in `config.json`. Files over 16 MB
(`SWALA_SYNTAX_MAX_MB`) and parses that take over 3 seconds (`SWALA_SYNTAX_BUDGET_MS`) are colored by a small lexer
instead. A grammar that crashed swala isn't run again until you delete its flag in `~/.local/state/swala`.

## Files

- **Saving:** Ctrl+S. An untitled document asks where, in the desktop's save dialog.
- **Changed on disk:** a file another program changes (an agent, a formatter, `git checkout`) is read again when you
  have no unsaved edits in it, as one undo step, so Ctrl+Z brings back what you saw. With unsaved edits it isn't: a
  notice says so once, with Reload (drop your edits; Ctrl+Z still has them) and Compare (yours beside the disk's), and
  saving refuses to overwrite the newer file (and says so, with the same two). A file over 4 MiB is said the same
  way rather than read again at once; past 64 MiB Reload and Compare can't read it and say so (close and open it
  again). A file deleted on disk keeps its tab and text, marked "(deleted)" and counted
  as unsaved; saving makes it again. swala looks when its window gets the focus back and every two seconds while it
  has it. File: Reload from Disk (`reload_from_disk`) and File: Compare with Disk (`compare_with_disk`) do the same
  any time.
- **`.gitattributes`:** a new line gets the file's `eol` (`lf` or `crlf`), else LF. A file marked `binary` or `-text`
  opens with a warning that editing it may damage it.
- **Large files** open at once, whatever their size: they're mapped, not read, and their lines counted in the
  background (until then the line numbers are hidden and scrolling is by estimate).
- **Right-to-left text** (Hebrew, Arabic) shows in reading order, with carets, selections and clicks where its letters
  are. On a line longer than 4 KiB only the part in view is laid out. Where that can't be done (a right-to-left run
  longer than about 256 columns, or brackets opened or closed outside the part in view, as in minified JSON), the
  letters still show in reading order but carets, selections and clicks go by column, in the order the text is stored.
- **Quitting with unsaved changes** asks nothing while `hot_exit` is on (the default) and a folder is open: they come
  back with the folder next time, and they're backed up two seconds after you stop typing, so a crash or a kill keeps
  them too. With it off, or with no folder open (a file opened on its own has no session to keep it), quitting asks
  "Save Changes?": Cancel keeps the window, Discard closes it, Save saves every changed file and then closes. Closing
  one changed tab always asks, `hot_exit` or not.
- **Tabs:** a file opened gets its tab right of the one shown. A file clicked in the explorer opens in the preview
  tab (its description says "Preview"), which the next file clicked there takes over, until you edit it, click it
  twice or open it with Enter. Closing the file shown shows the one you used before it. Ctrl+Tab goes back to the
  file used last; hold Ctrl and press Tab again to go further back, and let go to stay. Ctrl+Shift+T opens again the
  files you closed, the last first.
