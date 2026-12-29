# Hooks (`albedo_ext_hooks`)

`"hooks"` ([`extension.gleam`](src/albedo_ext_hooks/extension.gleam), off by
default) runs Claude Code compatible command hooks configured in
`$ALBEDO_HOME/hooks.json`, and Python hooks a session sets for itself.

The file is limited to 1 MiB. A larger file fails open with a note naming it,
without starting the helper. The helper bounds its own read too, so a file that
grows past the limit after the extension's check also fails open. The helper
decodes the file strictly as UTF-8 before parsing it, because Python's
`json.loads` would otherwise accept UTF-16 or UTF-32 bytes and strip a
byte-order mark. A file in another encoding, or with a byte-order mark, fails
open.

- **Requires**: `[]`
- **Uses**: `[KernelEvents, Sessions]`
- **Tables**: `["session_hooks"]`
- **Plugins**: `TransferPlugin`, `ToolPlugin` (the `hooks` binding),
  `StartupPlugin` (returning `StartedHook`)

The extension maps SDK turn events (`Prompted`, `Calling`, `Called`, `Stopping`)
to `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, and `Stop`. It keeps raw
model-facing prompt text on `UserPromptSubmit` and maps inner `run`,
`files.edit`, and `files.write` calls to `Bash`, `Edit`, and `Write`.

[`albedo_hook_command.py`](../../python/runtime/process/albedo_hook_command.py)
runs matching hooks with JSON on stdin in the session workspace (or the helper
directory if the workspace is missing). The default per-command timeout is 600
s. Exit status 2 blocks, while other failures and invalid output fail open with
a note, so command hooks are not a fail-closed security boundary. A
`permissionDecision` of `ask` blocks as `deny` does, because Albedo has no
approval prompt.

The merged verdict is kept within 8 MiB. When it would be larger, the helper
keeps the decision fields (`block`, `halt`, `arguments`) whole. It then keeps
context, then notes, in order while they fit, and adds a note counting what it
dropped. When the decision fields alone do not fit, the verdict halts the turn.
The extension reads at most 16 MiB of the helper's output. Past that it sees
`Overflowed` rather than part of an answer and ends the turn, because the part
it dropped may have held a block. This is the one failure that fails closed. A
helper that overflowed stays `Overflowed` when it then outlives the wait or its
cancellation cleanup fails.

Commands run in separate process groups cleaned up on completion or timeout. The
extension stops waiting for the helper after 660 s, using the SDK helper owner's
5 s cancellation handshake and returning `StartFailed` on cleanup failure,
unless the helper had already overflowed.

## Compaction hooks

Use `PreCompact` and `PostCompact` in the same `hooks.json`. A matcher tests the
trigger: `manual` for `/compact`, `auto` for the strategy's threshold, or
`overflow` when a provider refuses a request that is too large. Omit the matcher
to run for all three.

- `PreCompact` runs before the strategy folds. Its JSON includes `strategy`,
  `trigger`, `history_items` (the number of history inputs, not the number to
  evict), and `before_tokens`. A command can return
  `{"hookSpecificOutput":{"additionalContext":"Saved a helper at bin/check"}}`.
  Albedo passes up to 4,000 characters of combined context to every summary,
  merge, and notes rewrite in that fold, after its own instructions. It does not
  add that text to the transcript. A fold that does not use a summarizer, such
  as a visual archive without a notes layer, ignores it.
- `PostCompact` runs after a new fold is committed, before the next main request
  is built. Its JSON includes `strategy`, `trigger`, `before_tokens`,
  `after_tokens`, `folds` (leading stored-fold inputs), and `remaining_items`
  (all inputs in the new projection, including folds). A token count is null
  when the strategy did not measure or estimate it. If a committed fold could
  not be projected, all three fields about the new projection are null. No post
  hook runs for a no-op or a failed fold.

Both events include the usual `session_id`, `cwd`, and `hook_event_name`, not
raw transcript text. Both fail open, even on a denial or output overflow. The
command timeout is capped at 10 s and the whole helper has 12 s per phase, plus
its existing cleanup wait. `systemMessage` and failure notes use the hook note
channel. Compaction progress shows the phase running and the hook running in it;
hooks.json's commands run as one hook, named `hooks.json`.

## Session hooks

A session sets its own hooks from its kernel with the `hooks` binding
([`hooks.py`](../../python/bindings/execution/albedo_plugins/hooks.py)):
`await hooks.set(name, event, fn, matcher="")`, `await hooks.list()`,
`await hooks.remove(name)`, and `await hooks.clear()`. A hook is a plain
module-level `def` or `async def` without closures, called as `fn(event)` on
`PreCompact`, `PostCompact`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, or
`Stop`. Its matcher means what a `hooks.json` matcher does for that event. The
table `session_hooks` ([`session.gleam`](src/albedo_ext_hooks/session.gleam))
keeps each hook's source, keyed by session and name, until the session is
deleted. [`transfer.gleam`](src/albedo_ext_hooks/transfer.gleam) carries those
rows on session moves. A fork does not copy them. A session keeps at most 64
hooks, each name at most 64 bytes and each source at most 16 KiB. A session
cannot register a command, so text the model reads can never start a host
process this way.

`event` is a record of the fields a `hooks.json` command reads on stdin, plus
`event`, the event's name. A hook returns `None` or `""` to proceed, a string to
add it as context (`additionalContext`), or a dict with `block`, `halt`,
`arguments`, `context`, or `notes`, or with Claude Code's `decision` and
`reason`, `continue` and `stopReason`, `updatedInput`, `additionalContext`, or
`systemMessage`. Their verdicts merge as commands' do, and the session's hooks
run after the commands, seeing the arguments those rewrote. `PreCompact` and
`PostCompact` still cannot block or halt, and their context steers the fold as a
command's does.

The daemon runs a session's hooks in its kernel
([`running.gleam`](src/albedo_ext_hooks/running.gleam)). For each step it reads
the session's hooks for the event, and when there are any it posts a
`session_hook` frame through the `KernelEvents` capability, which boots a kernel
when the session keeps none. The frame carries a fresh nonce, the input, and
each hook's name, matcher, and source. The kernel
([`hooks_runtime.py`](../../python/bindings/execution/albedo_plugins/hooks_runtime.py))
runs the hooks whose matcher matches, the function `hooks.set` installed when
its source is unchanged and otherwise one rebuilt from the source in the
session's namespace, as after a restart. The binding and executor share the
[live functions and recursion guard](../../python/bindings/execution/albedo_plugins/hooks_state.py)
so registering a hook does not load the executor. The kernel answers the merged
verdict on `hooks.answer`. The daemon waits 30 s for it (12 s on `PostCompact`),
and a hook that raises, returns something else, or outlasts the wait fails open
with a note. The wait is keyed by session and nonce, so a kernel answers only
its own session's runs and an answer after the wait is refused as stale. A
resent frame whose run is under way or whose deadline passed runs nothing. On
`PreCompact` and `PostCompact` the kernel names each hook on `hooks.started` as
it begins, and compaction progress shows that name (the first hook's until the
kernel names one).

On `PreCompact`, `await event.ask(question)` puts a question to the session's
model through `hooks.ask`, which the waiting run answers with the event's `ask`:
at the end of the request the session was about to send, as a
`<system-note origin="hook">`, under the session's prompt and tools, so the
model answers with everything about to fold in view and a warm provider cache
serves that prefix. The question is a summarizer call: it runs no hooks and adds
nothing to the transcript. It fails when the fold writes no summary or notes
rewrite (a planned fold without a notes layer), when the provider just refused
the request as too long, or when the model call fails, and `ask` raises then. A
run asks at most 4 questions, and its wait grows by the time each takes, up to
180 s each. Compaction progress shows the asking hook as asking the model until
the reply arrives. Other events' hooks have no model to ask.

A call a cell makes (`run`, `files.edit`, `files.write`) holds the kernel's loop
until its hooks answer, so a frame for it would wait out its deadline. The
kernel runs the session's `PreToolUse` and `PostToolUse` hooks on those calls
itself, before reporting them to the daemon
([`albedo_hook.py`](../../python/runtime/wire/albedo_hook.py)), on a thread with
its own loop bounded at 30 s: such a hook cannot await the kernel's tools. Those
calls carry a `within`, empty outside a cell, and the extension reads no session
hooks for them. The kernel reads the session's hooks once, on the first such
call. A call a hook itself makes runs no session hooks.

See [the core hooks contract](../../robot-docs/hooks.md).
