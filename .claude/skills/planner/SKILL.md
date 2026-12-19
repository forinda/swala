---
name: planner
description: "Plans a swala story before it is built. Use first for any medium or large story; give it the issue number. Read-only; returns the plan, decisions for the maintainer first, for the caller to save. Inline, in this conversation, without spawning an agent: the `planner` agent's instructions run here."
---

# planner, inline

The `planner` agent (`.claude/agents/planner.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/planner.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It is read-only: no edits, no writes, and Bash only for commands that only read (the agent has a hook enforcing that; inline, it's on you).
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
