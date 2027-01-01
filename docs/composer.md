# Composer

The composer is a coding agent in the side bar. It reads, edits and runs code in your open folder when you ask it to.

## Setting it up

1. Install the claude plugin from the Plugins view and turn it on: its switch there, or `"plugins": { "enabled": ["claude"] }` in config.json.
2. Install Claude's adapter: `npm install -g @agentclientprotocol/claude-agent-acp`.

Then open the composer with `Ctrl+Alt+I`, View › Composer, or the robot in the activity bar.

It works on Linux and Windows. On Windows, a terminal the agent asks for that runs a `.cmd` or `.bat` (npm's
programs) goes through cmd.exe, each argument passed as one word.

An agent runs programs, so it starts only in a trusted folder. Press Start to open a session. New Session
(`new_composer_session`) starts afresh.

## Talking to the agent

| Key | Does |
|---|---|
| `Enter` | Sends the message |
| `Shift+Enter` | Starts a new line |
| `Escape` | Stops the agent's turn |
| `@` | Mentions a file, `@selection` or `@problems` |
| `/` (first word) | Lists the agent's own commands |

Each tool call shows as a card with its status. When the agent asks before acting, its question is a card with
buttons. Only you can answer it.

## Edits and programs

The agent sees open files as they are, unsaved edits included. Each write is one undo step. A file with unsaved
edits is changed in its tab and left for you to save.

An edit's card has Review, to compare before and after, and Undo, to take the write back.

A program the agent runs opens in a terminal tab of its own, such as "Agent: sh". Closing the tab ends it.

## Recent sessions

Under Start, Recent sessions lists the folder's newest eight. Press one to reopen it.

Good to know:

- The agent can't reach outside the folder, into `.git` or `.swala`, or a binary file.
- It can write only a file it has read and nobody changed since.
- Its stderr is in Output's `Agent: <name>` channel.
