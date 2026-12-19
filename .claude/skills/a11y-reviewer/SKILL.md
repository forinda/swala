---
name: a11y-reviewer
description: "Read-only accessibility review of swala - semantic tree, keyboard and focus, contrast of themes, reduced motion, high contrast, screen reader text. Use on any change to what swala draws or how it takes input. Inline, in this conversation, without spawning an agent: the `a11y-reviewer` agent's instructions run here."
---

# a11y-reviewer, inline

The `a11y-reviewer` agent (`.claude/agents/a11y-reviewer.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/a11y-reviewer.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It is read-only: no edits, no writes, and Bash only for commands that only read (the agent has a hook enforcing that; inline, it's on you).
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
