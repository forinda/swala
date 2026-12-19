---
name: zui-boundary
description: "Read-only check that editor code stays in swala and that what swala needs from zui becomes a zui issue for a general piece. Use when a swala change works around zui, or a branch touches both repos. Inline, in this conversation, without spawning an agent: the `zui-boundary` agent's instructions run here."
---

# zui-boundary, inline

The `zui-boundary` agent (`.claude/agents/zui-boundary.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/zui-boundary.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It is read-only: no edits, no writes, and Bash only for commands that only read (the agent has a hook enforcing that; inline, it's on you).
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
