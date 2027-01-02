# Running and debugging

swala can run the file you're editing, run entry points and tests from above their code, run the project's tasks,
and debug a program with breakpoints. Everything here runs the project's code, so it works only in a
[trusted folder](configuring.md#a-folders-own-settings), but for a plugin's own debug configurations (Debug the file), which start either way. It all
works on Linux and Windows. On Windows, shell commands run through cmd.exe.

## Running code

<a id="run-file"></a>
### Run File

Run File runs the shown file with its language's command, such as `python3 -u`, `node` or `zig run`. The output goes
to a terminal tab of its own. Running it again closes the last run's tab.

| Key or command | Does |
|---|---|
| Ctrl+Alt+N | Run File: also the ▶ on the editor's title row, the text's menu and the Run menu |
| Run Selection in REPL | Sends the selection, or the caret's line, to the language's REPL |
| Ctrl+Alt+M | Stop Running: kills what Run File started |

The commands come from config.json's `runners` (see [configuring](configuring.md)). The REPL's is
`runners.<language>.repl`. On Windows, `runners.<language>.windows` holds that system's `run` and `repl`.

Good to know:
- The file is saved first. `run.save_first` controls this.
- An untitled file runs through a copy. Its language comes from its `#!` line or modeline. The copy is in
  `$XDG_RUNTIME_DIR/swala/run` (`%LOCALAPPDATA%\swala\run` on Windows), deleted when its tab closes; a copy a swala
  that quit without closing it left is deleted when swala next starts.
- Each language gets one REPL terminal, started the first time you send to it.
- If the program isn't installed, swala says so.
- On Windows, a file name holding `&`, `%` or `^` stays a name when cmd.exe reads the command. A value holding `"`
  can't be quoted for cmd.exe, so swala refuses to run it. A command that makes cmd.exe read its words again (`call`,
  a batch file that uses `%1` unquoted) can still split them: give a value straight to the program.
- On Windows, a Run File command may start a `.cmd` or `.bat` file (it goes through cmd.exe). An entry point's
  runner and a process task start their program directly, so theirs can't be one.

### Run and Debug an entry point

Above an entry point, such as a Zig `main` or whatever a plugin's runner takes, swala shows **Run** and **Debug**.
Run starts it in a new terminal. Debug starts it in the debugger, when its runner says how.

Each run is kept as a run configuration. **Edit Run Configuration…** in the Run menu sets its arguments, environment
(`NAME=value …`) and working folder. The next run uses them.

| Key or command | Does |
|---|---|
| Run Without Debugging | Runs the entry point at the caret |
| Ctrl+F5 | Run Last: runs the last configuration again |
| Edit Run Configuration… | Sets arguments, environment and working folder |

Good to know:
- In arguments, a `'quoted part'` stays one word.
- swala keeps the last five configurations, until it quits.
- A file with unsaved edits is saved first.

<a id="tests"></a>
### Run Test and Debug Test

Above each test, such as a Zig `test`, swala shows **Run Test** and **Debug Test**. When the runner can run them all,
**Run All** sits above the file's first test.

When a run ends, its result shows until you edit the file: "Run Test (passed)" or "Run Test (failed)". Run All and
the status bar show the counts, such as "Tests: 3 passed, 1 failed". A failed test's line is underlined as an error.

To run tests again, use **Rerun Last Test** or **Rerun Failed Tests** from the Run menu or the palette. Pressing the
status bar's counts runs the failures again.

Good to know:
- With several failures, Rerun Failed Tests runs the file's tests with Run All. If the runner can't, it runs the first.
- When the runner can't read each test's result from the output, the run's exit code stands for all it ran.

<a id="tasks"></a>
## Tasks

**Run Task…** lists the folder's tasks and runs the one you pick in a terminal tab of its own. It's in the Run menu
and the palette. It lists `.swala/tasks.json` first, then what these files hold:

- package.json scripts (`npm: <script>`)
- Makefile targets (`make: <target>`)
- justfile recipes (`just: <recipe>`)
- build.zig steps (`zig: <step>`)

| Key or command | Does |
|---|---|
| Run Task… | Lists the tasks and runs the one you pick |
| Ctrl+Shift+B | Run Build Task: the default build task, or the only one, else asks |
| Rerun Last Task | Runs the last task again |
| Terminate Task | Stops the last task |

When a package.json, Makefile, justfile or build.zig is shown, **Run script** or **Run** sits above each entry. It
runs in that file's folder.

### tasks.json

`.swala/tasks.json` takes a subset of VS Code's format:

```jsonc
{ "version": "2.0.0", "tasks": [
  { "label": "build", "type": "shell",            // shell: /bin/sh -c (cmd.exe on Windows); process: the program
    "command": "zig build", "args": [],           // ${workspaceFolder}, ${file}… filled
    "options": { "cwd": "${workspaceFolder}", "env": { "A": "1" } },
    "group": { "kind": "build", "isDefault": true }, // or "build", "test"
    "problemMatcher": "^(?<file>[^:]+):(?<line>\\d+):(?<column>\\d+): (?<severity>\\w+): (?<message>.*)$" } ] }
```

A `problemMatcher` is a regex with `file` and `line` groups. It can also have `column`, `end_line`, `end_column`,
`severity`, `message` and `code`. When the task ends, each line it matches becomes a problem in that file, listed in
the Problems panel.

Good to know:
- Problems show only for files that are open.
- Named matchers such as `$tsc` aren't read yet.
- A task naming the shown file (`${file}`…) runs only when that file's folder is trusted too.

## Breakpoints

`F9` sets a breakpoint on each caret's line, or takes out the one there. A click left of the line numbers does the
same. A breakpoint is a red dot in the gutter.

| Mark | Means |
|---|---|
| Red dot | A breakpoint |
| Ring | A disabled breakpoint |
| Dot with "=" | A conditional breakpoint: a condition or a hit count |
| Diamond | A logpoint: a log message |
| Outline | The debugger couldn't bind it, or can't do its condition; its label says why |

**Edit Breakpoint…** (Run › Edit Breakpoint…, the palette) opens a dialog on the caret's line. It has Condition, Hit
count, Log message and Enabled. Save sets them, and an empty field clears its value. Remove takes the breakpoint out.
Escape changes nothing.

Breakpoints follow the text as you edit. A line typed above moves them down. Deleting a breakpoint's line hides it,
and undoing brings it back.

Good to know:
- Each breakpoint set or removed is said, with its condition, so you can type a lost one again.
- Breakpoints are kept per folder in swala's state folder, never in the project. With no folder open, they last for
  the run.

## Debugging

### Starting a debugger

**Start Debugging…** in the palette starts a launch configuration. It offers the folder's own from
`.swala/launch.json` (see [launch configurations](configuring.md#launch-configurations)), then those a plugin's
debugger brings for the file's language, such as "Debug the file". The one started last is listed first.

swala sends the debugger your breakpoints, and again as you change them. It says what happens: "Paused on line 12 of
main.zig: breakpoint", or the exit code when it ends. What the program and debugger write goes to Output's Debug
channel. **Stop Debugging** ends the session.

Good to know:
- One session runs at a time.
- Debugging works on Linux and Windows, with a debugger swala starts or one listening on a port (`debugServer`).
- Only you can start a debugger, never an agent. Agents can set a breakpoint's condition or log message, or add a
  watch, only in a trusted folder.

### Stepping

When the program pauses, swala shows the file at the paused line, highlighted, with an arrow in the gutter.

| Key | Does |
|---|---|
| F5 | Continue |
| F10 | Step over |
| F11 | Step into |
| Shift+F11 | Step out |
| Shift+F5 | Stop |
| Ctrl+Shift+F5 | Restart |

Pause has no key: use the toolbar, the Run menu or the palette. While debugging, the menu bar's keys (`F10`, `Alt`)
are off. When the terminal has the keys, the debug keys go to the shell.

### Run and Debug view

Open it with `Ctrl+Shift+D`, the activity bar's bug, or View › Run and Debug. It opens itself the first time a session
starts. It has a toolbar, a field to add a watch expression (Enter), and four sections:

| Section | Shows |
|---|---|
| Call Stack | The paused thread's frames. Enter shows one. |
| Variables | The frame's scopes. Right and Left open and close them. What you open stays open across steps. |
| Watch | Each expression's value in the frame shown. Delete removes one. |
| Breakpoints | Enter goes to one, Space turns it on or off, Delete removes it, F2 edits it. |

With nothing running, the toolbar has Start Debugging and Open launch.json. Watch expressions are kept per folder,
never in the project.

### Debug Console

The Debug Console (`Ctrl+Shift+Y`, View › Debug Console) shows the program's output and what you evaluate. It's a
tab of the bottom panel once a session has started.

Type an expression and press Enter. It's evaluated in the frame shown, or globally while running. Up and Down bring
back what you typed before. **Evaluate in Debug Console…** in the palette opens the field with the selection or the
expression at the caret.

Good to know:
- Results are text. To open a structure, add it as a watch.
- A new session, or another folder, starts the console empty.

### Values on hover

While paused, rest the pointer on a name, an `a.b` or `p->q` chain, or a one-line selection. Its value shows over it,
such as "a.b: i32 = 3", when the debugger can evaluate for hovers.

### Programs in a terminal

A debugger that asks to run its program in a terminal gets a new terminal tab for it. Many launch configurations ask
with `console: integratedTerminal`. Only debuggers swala started itself can ask, not one reached through
`debugServer`.
