---
name: editor-reviewer
description: "Read-only review of swala's editor code - buffer ops and undo, selections, commands, keymaps, large files, background work, untrusted files. Use on any change under src/ that isn't only drawing. Inline, in this conversation, without spawning an agent: the `editor-reviewer` agent's instructions run here."
---

# editor-reviewer, inline

The `editor-reviewer` agent (`.claude/agents/editor-reviewer.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/editor-reviewer.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It is read-only: no edits, no writes, and Bash only for commands that only read (the agent has a hook enforcing that; inline, it's on you).
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
