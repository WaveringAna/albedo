# Add or change a terminal screen

Use this guide when changing the [terminal client](tui.md). Preserve its shared
layout and interaction rules instead of designing each list screen
independently.

## Compose the shared components

Build list screens from
[`terminalui.Page`](../cli/internal/terminalui/layout.go),
[`widgets.ListView`](../cli/internal/terminalclient/widgets/list.go),
[`chrome.Confirm`](../cli/internal/terminalclient/chrome/confirm.go), and
`Match` and `Words` from
[`pickersearch`](../cli/internal/terminalui/pickersearch/search.go). Embed
[`screenstate.PageStatus`](../cli/internal/tui/screens/screenstate/status.go)
for loading, saving, errors, and request generations.

Return the page from the screen's `Page` method and register it with
`terminalclient.BindPage` in `Workspace.mount`. The client renders the active
page at the current terminal size.

Let the frame own clipping, pane placement, and height calculations. Supply the
list, pane, summary, and footer. Do not add screen-specific terminal clipping or
`Height-N` layout constants. Put essential facts first in the pane because short
terminals clip the bottom of the pane. Put errors and notices in the footer, not
in data rows.

Keep list filtering live. Route movement and typing through `listView.update`,
and compute its command before returning the updated model. Use `setRows` to
preserve the cursor's row across reloads. Do not use bare letters as list
actions. Chat and the agents canvas have different input needs and do not use
the list layout.

Keep matcher behavior consistent with the
[web matcher](../web/src/lib/ui/format.ts) and the
[shared search cases](../apps/albedo/test/fixtures/search/cases.json). Change
both clients when changing matching rules.

## Keep requests within their screen generation

Carry the starting generation on every asynchronous request and reply. Use
`PageStatus.Settle` or an equivalent generation check before accepting a reply.
Commands can outlive a closed screen, so reopening the screen must use a new
generation. Also invalidate in-flight requests when their target changes.

Give each kind of reply its own counter. The
[Workspace](../cli/internal/tui/app.go) outlives every screen, so a counter two
kinds share there lets work of one kind silently drop the other's reply:
refreshing the session list once kept a session the user had just created from
opening. `ListingGen` and `CreationGen` have distinct types, so the compiler
refuses to mix them, and
[`go_reply_generations.py`](../test/checks/go_reply_generations.py), part of the
`go-lint` check, fails when one Workspace counter is compared with the `Gen` of
two message types. A part that owns its generation, such as `m.greeting.gen`, is
exempt.

Keep the user on a screen that says what is happening until a reply settles it.
Clear old messages when a refresh is asked for, not when it lands, so it cannot
wipe a failure reported meanwhile.

Keep the last valid rows after a failed refresh. A reply without a listing does
not establish that the listing is empty. Re-read state after a mutation,
including a refused mutation. Follow
[the webhooks model](../cli/internal/tui/screens/settings/integrations/webhooks/page.go)
for the load, save, and refresh flow.

## Preserve key meanings

Follow these conventions for new list actions:

- Show screen-specific actions in the footer with the primary action first,
  movement next, secondary actions after that, and Escape last.
- Use lowercase for navigation labels and menu headings, while keeping proper
  names, key names, and user content in their original casing.
- Prefer a short verb for an action or a noun for a destination. Use `back` for
  navigation, `cancel` for an edit or confirmation, `close` for a panel, `quit`
  for leaving the client, and `hide` when work continues.

The compact footer keeps labels and drops secondary actions as the terminal
narrows. F1 reads the same hint definitions to display the active screen's
shortcut list, and the footer records clickable cell spans for the hints it
displays. When defining hints in `chrome`, follow these rules:

- Set `Hint.AliasFor` to the primary binding when two shortcuts run the same
  action.
- Keep the input binding in `Hint.Key` and any custom caption in `Hint.Label`.
- Use the paired binding constants in `chrome` for labels such as ↑↓.

Use the row targets recorded when the page was drawn to handle list clicks. In
chat, use `ChatModel.chatLayout` for transcript, editor, and suggestion row
bounds. Include notices and wrapped input when sizing the viewport.

| Key                                          | Action                                                       |
| -------------------------------------------- | ------------------------------------------------------------ |
| Up, Down, Ctrl+P, Ctrl+N, Page Up, Page Down | Move through rows with `listView`.                           |
| Enter                                        | Run the row's main action.                                   |
| Shift+Enter or Alt+Enter                     | Apply the action to this session where session scope exists. |
| Ctrl+X                                       | Drop this session's choice and follow the global choice.     |
| Ctrl+D                                       | Delete, remove, or unlink after confirmation.                |
| Ctrl+E                                       | Edit.                                                        |
| Ctrl+O                                       | Add, create, or link.                                        |
| Ctrl+R                                       | Refresh or retry a load.                                     |
| Escape                                       | Go back, or cancel the current form or confirmation.         |

Do not clear the filter on Escape instead of going back. Keep ordinary typing,
including spaces, available to the filter. Existing exceptions include Ctrl+R
for rename in the
[session picker](../cli/internal/tui/screens/pickers/sessions/session_viewer.go)
and
[login profile picker](../cli/internal/tui/screens/settings/accounts/login.go).
The [agents canvas](../cli/internal/tui/screens/agents/operations.go) uses
Ctrl+X to delete and Ctrl+F to search. The
[Discord channel view](../cli/internal/tui/screens/settings/integrations/discord/page.go)
uses Space to cycle delivery. Preserve existing exceptions when changing those
screens rather than applying the table blindly.

## Confirm consequential actions

Use `confirm` for destructive or far-reaching actions, including replacing a
secret or enabling an option that reloads a session. Let Enter accept and let
Escape or Ctrl+C cancel, while ignoring all other keys. Do not introduce a bare
`y` confirmation or cancel on any other key. Cheap, reversible toggles can act
directly.

Name the affected scope in the confirmation prompt. Because some terminals send
plain Enter for Shift+Enter, the prompt must show whether a choice is global or
session-only before acceptance. If an action cannot succeed, explain the reason
instead of asking a question that can only fail.

## Follow the Bubble Tea rules

The update path owns UI state. Commands do I/O and return typed results, and
rendering only describes the current state. A command captures its inputs before
it returns and never reads the live model. When you forward a message to a
component, keep both the model and the command it returns.

Route a key to the first owner that wants it: application controls, then the
open modal, then the focused input, then the screen's navigation keys. Printable
keys belong to a focused input, so typing `q` or `j` in a filter must not quit
or move. A modal consumes the key that closes it, so that key does not also act
on the row underneath.

Bump a request's generation when the user's intent changes, such as a new
filter, not only when the next request starts. Otherwise an old reply can land
during a debounce. Give every timer, subscription, and stream an owner and a
stop condition. Re-arm a one-shot subscription once, and stop when its channel
closes.

Measure text in terminal cells with `ansi.StringWidth` or `lipgloss.Width`,
never `len` or a rune count, because styled text, wide characters, and emoji
differ. The `forbidigo` rule in [`cli/.golangci.yml`](../cli/.golangci.yml)
forbids `utf8.RuneCountInString` in `internal/tui`, `internal/terminalui`, and
`internal/cli`. In Lip Gloss v2, `Style.Width(n)` sets the whole block, padding
and border included. Do not subtract the frame again. Handle a zero-size first
resize and very small terminals without panicking.

Split panes with Bloom's `flex.Split`, as the
[page layout](../cli/internal/terminalui/layout.go) does, and translate pointer
coordinates through the same rectangles you drew. The
[client](../cli/internal/terminalclient/client.go) keeps its entrance transition
in an `anim.Presence` and reads `Progress()` while drawing.

Run an interactive child process, such as an editor or sign-in, through
`tea.Exec` or `tea.ExecProcess` so the two programs never read the terminal at
the same time. Keep expensive Markdown and highlighting out of the render path
unless it is cached, and key the cache by content, width, and theme.

## Know the patched dependencies

The client builds against local copies of three dependencies, wired up by
`replace` lines in [go.mod](../cli/go.mod). Each patch file explains its changes
and how to apply them to a new release.

- [Bubble Tea](../cli/third_party/bubbletea.patch) keeps only the on-screen rows
  of a tall frame, and delivers an `Exec` result before any later key, so a key
  typed as an editor closes cannot act on the old state.
- [Ultraviolet](../cli/third_party/ultraviolet.patch) shrinks a cell from 112 to
  40 bytes by holding style and link by pointer. Compare cells with
  `Cell.Equal`, not `==`.
- [Chroma](../cli/third_party/chroma.patch) builds lexers and styles on first
  use instead of at startup, and retries a match that timed out while the
  machine was stalled.

Read the version from `go.mod` before using a Charm API, and do not mix v1
examples into this v2 code. Do not upgrade a Charm module as incidental cleanup.

## Check the screen

Register relevant states in the
[shot gallery](../cli/internal/testutil/tuishots/gallery.go) and inspect the
rendered result at wide and narrow sizes. Cover filtering, loading, empty
results, errors, forms, and confirmations where applicable. Because ordinary
test runs skip rendering the gallery, set `ALBEDO_SHOT_DIR` and run
`go -C cli test ./internal/tui/... -run TestShotGallery -count=1` for all screen
packages. Render the gallery with
`python3 test/manual/tui_shot.py "$ALBEDO_SHOT_DIR"`. Set
`ALBEDO_SHOT_THEME=light` for both commands to draw the light theme. See the
[manual checks](../test/manual/README.md) for prerequisites and the
[UI review rules](../AGENTS.md#inspect-ui-changes) for cleanup.

When keys change, update the affected key-routing tests and gallery states that
show the footer. Keep focused tests for stale replies and in-flight rendering
when those behaviors change.

## Related pages

- [All topics](README.md)
- [Change Albedo](contributing.md)
- [Terminal client](tui.md)
- [Web client](web.md)
