---
name: story
description: Build one swala story from its issue to its pull request - plan, tests first, implement, verify, review, docs PR. Use when asked to build, implement or pick up a story (an issue number in forinda/swala).
---

# Building a swala story

One story, one branch, one pull request. The issue's "Done when" list is the bar.

## 1. Read

- The issue and its comments: `gh api repos/forinda/swala/issues/<N> --jq '.title,.body'` and
  `gh api repos/forinda/swala/issues/<N>/comments --jq '.[].body'`.
- `AGENTS.md`: its rules, and the layout rows for what the story touches. zui's
  [CONTRIBUTING.md § Code style](https://github.com/forinda/z-ui/blob/main/CONTRIBUTING.md#code-style).
- The pieces to build on: `Editor` and its `Command`s, `Buffer` ops, the rope, the keymap, and the zui widgets the
  screen uses. Reuse what exists.

## 2. Branch and plan

- Branch `<issue>-short-name` from `main`.
- Medium or large story (more than one file of real logic, a new command or config key, background work): run the
  `planner` agent first. Save its report to `docs/superpowers/plans/<issue>-<name>.md` (gitignored). Bring its
  "Decisions for the maintainer" to the maintainer before building on them.
- Something needed from zui: a zui issue for a general piece (`zui-boundary` drafts it). Work on both with
  `--fork=../z-ui`; swala moves to the zui release that has it.

## 3. Tests first

- Write each test, run it, see it fail, then write the code. Note every red result: the test and how it failed.
- A red that is only a compile error doesn't count: add a stub, see it fail on behaviour, then implement.
- Test the edge cases: large files and long lines, undo grouping, several cursors and authors, edits racing a
  background parse or search, untrusted files (config, themes, keymaps, project trees), out of memory
  (`std.testing.checkAllAllocationFailures`), two events in one frame. The editor core is tested headless.
- What only a real desktop shows is checked by hand with zui's debug server (`zig build run -Ddebug-server -- <file>`),
  harmlessly (kill what you start), and said so in the PR.

## 4. Design rules

- The simplest correct design. Every action a named command. A renamed or removed command, config key, keymap key
  or keybinding is breaking: a `!` in the PR title and `.changes/<name>.md` saying what to do instead.
- Fast everywhere: a hot path changed comes with `zig build bench` numbers before and after, in the PR.
- The license header (`// SPDX-License-Identifier: MIT`) and a `//!` header linking the spec in every file, `///` on public declarations, `ponytail:` on
  deliberate limits, logging through `src/log.zig`.

## 5. Verify

Check each command's exit status directly:

```sh
zig fmt --check src tools build.zig
zig build test
zig build test --fork=../z-ui   # also, when the story needs an unreleased zui change
```

Update the `AGENTS.md` rows for what changed.

## 6. Review

Run the reviewers for what the branch touches, committed or not (`git diff --stat main...HEAD`, `git diff --stat HEAD`,
`git status --short`), in parallel (or inline, one after another, through the skill of the same name when no
agents are to be spawned):

| Change | Reviewers |
|---|---|
| editor code: `Buffer`, `selection`, `Editor`, `commands`, `keymap`, `find`, `project/`, `syntax/`, `regex/`, `rope` | `editor-reviewer` |
| what is drawn or typed into: `view.zig`, `find_bar.zig`, `project_panel.zig`, `theme.zig`, `main.zig` | `ui-reviewer`, `a11y-reviewer` |
| a zui need, a workaround of zui, or a `--fork=../z-ui` branch | `zui-boundary` |

Fix each finding with a test first, or say in the PR why it stands. Decisions they raise go to the maintainer.

## 7. Docs

Behaviour or what's built changed: a pull request in forinda/swala-website (read its `AGENTS.md`), cloned beside
this repo (`../swala-website`): the same change made to `docs/` made to its `src/pages/guide/` pages (frontmatter on
top; links by route, `/guide/keys`, not `.md` files). Run `pnpm test`, `pnpm format:check`, `pnpm check` and
`pnpm build`. Commit as `docs: <what> (swala story #N)`, no AI attribution lines. The UI checklist the reviewers read
stays on zui's site (forinda/z-ui-website).

## 8. Commit and pull request

- Conventional commits with a scope (`feat(find):`, `fix(view):`…), written for users. Each commit ends with:

  ```text
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  Claude-Session: https://claude.ai/code/session_<id>
  ```

  with the current session's URL (when the session gives its own attribution lines, those win).
- The PR body says `Closes #<N>` and names the docs PR; the docs PR names this one. Edit a body with
  `gh api -X PATCH repos/OWNER/REPO/pulls/P -F body=@file` (`gh pr edit` fails here). PR bodies end with
  "🤖 Generated with [Claude Code](https://claude.com/claude-code)" and the session URL.

## 9. Report

Report: the commands and API added; design choices and limits (`ponytail:` notes); how each test failed first;
bench numbers; by-hand checks; anything breaking; the PR URLs. Not done after about 45 minutes: report where you
are, what's left and what blocks you, then carry on if asked.
