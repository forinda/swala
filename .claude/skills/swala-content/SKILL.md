---
name: swala-content
description: "Plans and writes YouTube content for swala, the code editor built from scratch in Zig on zui - stream titles (human and emotional, provocative when the stream backs it up), descriptions, tags, thumbnail text and five thumbnail variants, a day-by-day content plan for the live 'building it with agents' series, and posters (SVG). Give it the day number, what's being built (issue numbers or 'today's commits'), and what you want back. Drafts only; publishes nothing. Inline, in this conversation, without spawning an agent: the `swala-content` agent's instructions run here."
---

# swala-content, inline

The `swala-content` agent (`.claude/agents/swala-content.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/swala-content.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It drafts files only where its instructions say (Write for drafts); it publishes nothing, and Bash stays to commands that only read.
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
4. Inline, Bash may also render the thumbnails to PNG (the command in its Thumbnail section) into the drafts' folder,
   and the PNGs are looked at before they're recommended.
