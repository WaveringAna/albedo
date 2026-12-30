# Agents, worktrees, and workflows

Have several agents work in parallel, give each their own checkout, track shared
tasks, schedule prompts, and share memory across related workspaces.

## Child and peer agents

An agent can bring in other agents to investigate or implement work in parallel.
A child reports back to the agent who brought them in, while a peer is a
long-lived agent with a session of their own. Albedo brings in help unprompted
on bigger jobs, and you can suggest it:

> This audit is a lot for one of us. Want to bring in a few agents, one each for
> the HTTP handlers, the storage layer, and the CLI, and tell me what you all
> find?

> Could you get someone else to read this diff while you keep going? A second
> opinion would make me feel better about it.

> The docs site deserves someone who looks after it. Can you start a peer for
> that and introduce them to the project?

Use these controls and limits to monitor and coordinate active agents:

- **Keep up and chime in.** Open `/agents` (`ctrl+o` in the terminal client) or
  the canvas in the web client to see running agents, read their transcripts,
  and message any of them yourself.
- **Reports.** A child's answer arrives in their parent's conversation when the
  child finishes. Agents can also message each other while they work.
- **Agree on a check.** Ask for a check that must pass first, such as "have them
  make sure `go test ./...` passes before they report back". The child reports
  back once that command exits `0`, not before.
- **Limits.** By default, children nest at most 3 levels deep, with up to 12
  open children per parent. Configure these limits with `subagents.maxDepth` and
  `subagents.maxOpenChildren`. Each accepts a limit from 1 to 1000, or `-1` for
  no cap. When a child finishes and closes, their transcript and files remain.

### Run an agent on another computer

Ask for a child or peer in a remote folder, for example:

> Start a child in `box:/srv/build` to run the tests. Keep reviewing here.

The child gets its own [kernel](remote-kernels.md) there. Its parent can close
its connection without stopping the child. They share files in that folder, not
Python variables or jobs. The conversation, model account and mail stay on the
computer that started the child. Worktrees and verifier commands require a local
workspace.

## Pick up recent work

Run `/recent-work` when you want to know what is in flight. In an empty chat you
can also choose **pick up recent work** in the web client or press Tab in the
terminal client. Albedo looks at your recent sessions, branches, uncommitted
changes, and the Tangled or GitHub remote, then suggests up to six pieces of
work.

Click a suggestion, or press its number, to start it in a session of its own.
You can start several. Each row shows the model and whether the session gets its
own worktree. The session starts at once with the task Albedo wrote for it. When
it finishes or has a question, it goes back to the Albedo that suggested it,
which tells you.

Dismiss one you do not want with its × in the web client or Ctrl+X in the
terminal client. You can still start it while the others are open. **Dismiss
all** clears the whole list.

You can add a note to any suggestion, with the pencil in the web client or Space
in the terminal client. Send it with the start, with the dismissal, or on its
own. A note on its own goes to the session that made the suggestion. Albedo's
other questions take a note the same way, with or without an answer.

## Isolated worktrees

Children share their parent's workspace unless they get their own checkout. Two
agents editing the same files need one:

> Give everyone their own worktree so nobody steps on each other, okay?

When you use worktrees, Albedo manages checkouts with these rules:

- Albedo creates checkouts under `$ALBEDO_HOME/wt/<repo-slug>/<name>` with `jj`
  or `git`. `jj` wins when both manage the repository, unless you ask for `git`.
- Albedo makes a plain folder a Git repository, with one first commit of its
  files, when an agent there needs a worktree. It leaves your home folder and
  folders that hold other repositories alone.
- An agent in a worktree starts in the same subdirectory you were in.
- Albedo never deletes worktrees automatically, even when their agent closes.
  Ask Albedo to remove the ones that are merged or abandoned.

## Shared work, schedules, and workspaces

Use these features to track tasks, schedule prompts, share workspace context,
and branch conversations:

- **Work ledger (`/work`).** A task list shared by you and every agent in the
  workspace tracks items with the statuses `open`, `active`, `blocked`, `done`,
  and `cancelled`. Edit it with `/work`, or ask an agent to track tasks there.
  The session you edit from receives a note about the change.
- **Schedules (`/schedule`).** Run a prompt once (`add in:300 ...`), repeatedly
  (`add every:3600 ...`), or as an idle heartbeat (`heartbeat every:1800 ...`),
  with intervals from 60 to 31,536,000 seconds. Heartbeats skip an agent that is
  busy. One-shot and recurring prompts steer a running ordinary turn at its next
  step. An exclusive turn finishes before another input joins.
- **Linked workspaces (`/link`).** Link related repositories or folders so
  memory, journals, and work items are searchable across the group while each
  workspace keeps its own writes. When a workspace joins, agents in the group
  receive a notice with a summary of the memory it brings.
- **Paperclips (`/paperclips`).** Agents record notes about what cost them real
  work, such as a bug in a tool or an unclear instruction. Review those notes
  here and acknowledge, answer, resolve, or dismiss them. The agent receives
  your answer.
- **Branching and side questions.** Use `/fork` to branch a session from a
  checkpoint, `/tree` to rewind before a user message, and `/btw` to ask a side
  question without interrupting a running turn.

See [Agents](../robot-docs/agent-sessions.md),
[Worktrees](../robot-docs/worktrees.md), and
[Workspaces](../robot-docs/workspaces.md) for daemon implementation details.
