---
name: ui-reviewer
description: "Read-only review of swala's screens (view, find bar, palette, project panel, dialogs) against the desktop UI review checklist (laws of UX, GNOME and KDE guidelines). Use on a branch that changes what swala draws or how it is used. Inline, in this conversation, without spawning an agent: the `ui-reviewer` agent's instructions run here."
---

# ui-reviewer, inline

The `ui-reviewer` agent (`.claude/agents/ui-reviewer.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/ui-reviewer.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It is read-only: no edits, no writes, and Bash only for commands that only read (the agent has a hook enforcing that; inline, it's on you).
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
