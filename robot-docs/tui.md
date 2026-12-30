# Terminal client

The Go terminal client uses Bubble Tea, Bloom, Lip Gloss, and the daemon client.
The dispatcher launches the sibling `albedo-tui` for the default interface and
the `new`, `resume`, and `login` commands. The [web client](web.md) is another
client of the daemon.

## Application and screens

### Layout, routes, and components

The [client](../cli/internal/terminalclient/client.go) runs the Bubble Tea event
loop, and each route registers a renderer, input handler, and resize handler
together. The [workspace](../cli/internal/tui/app.go) binds those routes to
daemon operations, including remote attachment and sign-in.
[Session transitions](../cli/internal/tui/sessions.go) own attachment handoff
and session refresh. [Command handling](../cli/internal/tui/commands.go)
coordinates settings and account changes. Individual
[screens](../cli/internal/tui/screens) own their models, input and views.

[Chat](../cli/internal/tui/chat.go) routes messages for the open session. The
[composer](../cli/internal/tui/composer.go) handles typing, shell input and
queue edits. [Attachments](../cli/internal/tui/attachments.go) handle pastes,
thumbnails and external editing. The [stream](../cli/internal/tui/stream.go)
joins live events with older history. The
[view](../cli/internal/tui/chat_view.go) lays out the viewport and resolves row
actions.

The outer client runs on the alternate screen and owns focus, mouse mode, window
titles, and navigation animation. It reserves two columns on each side at widths
of 40 or more and one row above and below at heights of 16 or more. Screens
receive the remaining area and pointer coordinates relative to it.

The composer grows as the draft wraps. Chat and session previews give the
transcript rail an extra column when their text pane has at least 48 columns,
and filter chips use two columns between them when the complete strip fits.

[Pages](../cli/internal/terminalui/layout.go) share terminal cells between the
filter, list, detail, and footer using Bloom flex tracks. The
[list index](../cli/internal/terminalui/list.go) maps selections to visible
lines and keeps section headings with their rows. Session notices wrap above the
list, leaving room for the selection and action keys. Chat composes its viewport
and input with the
[conversation renderer](../cli/internal/terminalui/conversation.go), preserving
terminal image sequences and transcript selection coordinates. The
[agents screen](../cli/internal/tui/screens/agents/view.go) owns its tree,
draft, and outstanding sends. It opens on
[a list](../cli/internal/tui/screens/agents/list.go) of all the session started,
grouped as the [web overview](web.md#transcript-streaming-scrolling-and-queues)
is, polling for the sessions outside its tree. `ctrl+t` swaps the list for the
graph of the tree and its mail, drawn into a
[viewport-sized buffer](../cli/internal/tui/screens/agents/canvas.go). Screens
share [palette and controls](../cli/internal/terminalclient/chrome/theme.go) and
the [picker search matcher](../cli/internal/terminalui/pickersearch/search.go).

Follow [Add or change a terminal screen](tui-contributing.md) for shared
components, keyboard conventions, confirmation behavior, and stale-request
handling.

### Mouse, keyboard, and dialogs

- **Chat.** The wheel scrolls the transcript or the open side question. Click
  the Sessions hint to return to the picker.
- **Session picker and folders.** Scrolling over the list changes the selection.
  The preview starts with the latest 16 history entries, and scrolling to its
  top loads earlier entries while keeping the selected session and visible
  messages in place. Click a session row to select it, then click the footer's
  Open hint or double-click the row to open it. When stacked below the list, the
  preview scrolls independently. Returning to a session retries a failed
  transcript preview. Click an active filter chip to open the filter menu on
  that option, and click a suggestion to apply it. In the folder picker, click
  or scroll a folder in the list or a session in its preview.
- **List and form screens.** Click a row to select it or a field to focus it.
  Scroll over the detail pane to read it while keeping the current selection. On
  a selected row, click a toggle indicator to change its displayed setting.
- **Discord and webhook setup.** Up and Down select a matching session, Left and
  Right edit the search, and Tab moves between fields. A search with no matches
  clears the destination and blocks creation until a session is selected.
- **Agents graph.** Click a node to inspect it. Scroll over the graph to
  navigate, or scroll over the tail to read earlier output.
- **Links.** Click a sign-in address or the last `/stats` card's handle to open
  it in the browser. Mouse mode sends the click to the client, so the terminal
  does not follow the OSC 8 link itself. A link opens only when the screen
  offers that address (`Workspace.ownLink`), because a name from elsewhere can
  hold a link of its own.
- **Footer, shortcuts, and dialogs.** Click a footer shortcut to run it. Press
  F1 or click its hint to view shortcuts for the current screen or active
  dialog, where aliases for the same action share a row. Use Up and Down to
  select an action and Enter to run it, or click a row. Press Escape or F1 to
  close the menu. The shortcuts and session filter menus use the terminal's
  default background. Dialogs accept clicks on their action hints.

## Starting the daemon

While the CLI waits for a daemon it started, the
[launch line](../cli/internal/terminal/launch.go) shows one status line on a
terminal's stderr, redrawn in place behind a twinkling star and cleared once the
daemon answers or the start fails.
[`localdaemon`](../cli/internal/localdaemon/startup_status.go) reads the lines
this start adds to `daemon.log`: Gleam's `Compiling` lines, counted because
Gleam prints no total
(`✦ starting albedo · recompiling gleam · albedo_ext_web_search (63)`), then the
daemon's `startup:` phases in plain words, such as `opening storage`. After the
restart question it says `restarting albedo`, first with
`stopping the running daemon`. A launch that attaches within 300 ms draws
nothing, and a stderr that is not a terminal or an editor's ACP session gets no
line. Anything else written to stderr meanwhile clears the line first.

## Terminal session restore

On terminals that advertise
[OSC 7577](https://www.superlogical.com/rex/docs/build/program-resume), the TUI
reports `albedo resume <id>` for the current local conversation. The terminal
decides whether to restore it. Switching conversations replaces the record.
Closing the last local session or explicitly quitting clears it. Terminal loss
or termination preserves the last report. An SSH attachment has no local resume
command. Custom Albedo homes do not publish a command because the restored shell
may use a different home.

## Program status

The TUI reports what the visible session is doing with
[OSC 7501](https://www.superlogical.com/rex/docs/build/program-status), which
Rex and Tern show on tabs and in notifications. `Workspace.ProgramStatus` in
[`app.go`](../cli/internal/tui/app.go) builds the report and Bubble Tea sends it
when it changes. Other terminals ignore it.

- `working` while a turn runs. A background job alone does not count, since a
  server left running would hide that the reply is done.
- `blocked` while the session waits for an answer (`question`), a sign-in
  (`auth`), or a terms or direnv approval (`permission`). Suggested sessions can
  wait, so they do not count.
- `done` when a reply finishes while the terminal is unfocused, until it is
  focused again.
- `error` after a failed turn, until the next one.
- `idle` otherwise, including after an interrupt. Nothing is reported while the
  client is still connecting.

Session names can be private, so the report carries no text unless
`ALBEDO_WINDOW_TITLE` is set. It then holds the open question or the session's
name.

## Herdr panes

When launched in a Herdr pane with `herdr` on PATH, the terminal client reports
idle, working, blocked, or unknown activity for the visible session. For local
sessions, it supplies `albedo resume <id>` so Herdr can reopen the conversation
using the same Albedo home. SSH-attached sessions report activity only. Closing
the TUI releases the pane report. Herdr is optional.

## Chat and events

Click in the chat composer to place the caret or drag to select draft text.
Click a command or reasoning level to highlight it, or use the wheel to move
through the choices.

`ctrl+c` clears a draft in the composer, with its pasted images and text, and
quits only when the composer is empty. While a queued message is being edited it
quits as before. Holding Backspace deletes characters for 0.6 seconds and then
whole words, at most one every 80 ms. A terminal reports a held key as repeated
presses, so [`heldBackspace`](../cli/internal/tui/composer.go) reads a hold from
presses no more than 110 ms apart; tapping is slower and always deletes one
character.

[`ChatModel.Init`](../cli/internal/tui/stream.go) starts the stream subscription
and status requests. Opening a session from the picker shows its cached
transcript preview, rendered with the same speaker labels, Markdown, tool
groups, and signoffs as chat, until the first stream reset supplies the chat
history. The subscription delivers daemon events as Bubble Tea messages, and the
subscription code handles cancellation and stream termination. The shared
[transcript package](../cli/internal/tui/chat/transcript) reduces live and
replayed events, retains history, and renders rows for chat and session
previews. Chat owns stream commands and the viewport. The session picker owns
preview requests.

The active turn shows elapsed time beside its animated face. A completed reply
ends with its outcome face, duration, and a clickable `⧉` control that copies
the original Markdown. When an idle session resumes, the client restores that
row from recorded history, including the outcome of a stopped response.

Loading [older history](../cli/internal/tui/stream.go) joins a reply across page
boundaries so its duration and copy action cover the whole reply. Older pages
and stream resets use each
[replayed row's position](../cli/internal/daemon/history.go) to stamp transcript
entries, including signoffs, while live commit events carry their own stamp and
retire provisional output. If a turn cannot start, the reason appears above the
transcript.

The sessions this one started show as a row each where they were started, with
the model, state and newest progress of each.
[`stream.go`](../cli/internal/tui/stream.go) reads them from
`GET /sessions?started_by=` and places them by creation time, so sessions an
agent started and sessions a click started read the same. Click a row to open
its session, or move to it with Alt+Up and Alt+Down and press Enter. A row whose
place is in older history appears once that history loads. A row is always one
line, so a change of state redraws it in place without laying out the
transcript. Closing a session out does lay it out again, because
[`List.Link`](../cli/internal/tui/chat/started/list.go) then ticks the links to
it in replies and strikes through the list items that are done.

A note made only of background job and cell completion lines folds to one
summary row that opens to the full text.
[`note.go`](../cli/internal/tui/chat/jobnote/note.go) reads those lines, and the
web client's [`job-note.ts`](../web/src/lib/runtime/job-note.ts) reads them the
same way. Change both with the
[shared cases](../apps/albedo/test/fixtures/job-notes/cases.json) when the
notice text in [`run.py`](../python/bindings/execution/albedo_plugins/run.py),
[`remote.py`](../python/bindings/execution/albedo_plugins/remote.py), or the
kernel's cell announcement changes. A line neither client can read leaves its
note unfolded.

Mail from a child of this session folds to `received mail from <name>`, and a
click opens the letter. Letters from other agents, webhooks and outside channels
stay open. `fromSubagent` in
[`render.go`](../cli/internal/tui/chat/transcript/render.go) recognizes a child
by the letter's `answer` flag or by its place in the started sessions above. The
web client folds the same letters by `agentBubbleRole` in
[`mailRole.ts`](../web/src/lib/chat/mailRole.ts), which also covers the
children's own children.

[`composer.go`](../cli/internal/tui/composer.go) parses shell input, submits
commands through the daemon client, and updates their output in chat. Only one
shell card retains expanded output. Closing the card or expanding another one
releases that output and invalidates the pending fetch. Reopening the same card
starts a fresh request. Shell output is external content, not an instruction to
the model.

## Reasoning controls

Chat headers and the model picker show model IDs by default. When the
[terminal preferences](#terminal-preferences) ask for display names, they show
the catalog's display names instead while keeping the session's API ID
unchanged. An ID shows only its last path segment (`accounts/x/routers/y` reads
`y`), unless another model of the same provider list shares that segment: the
model list then keeps the full ID for those rows. The chat loads names through
the [session-bound model catalog](../cli/internal/daemon/settings.go) when it
opens or when its model or provider changes. Late replies must match the chat
generation, session, provider, and model before changing the displayed name, and
missing names or failed reads fall back to the short ID.

The [model picker](../cli/internal/tui/screens/pickers/model/picker.go) keeps
the [host profile](models.md#display-names) in rows and the title. Search
matches the model name and full ID, so `nem` doesn't match across the slash in
the short label `nexus/minimax`. The chat header keeps the short name.

The same catalog read retains model and profile reasoning defaults so inherited
chat headers show the effective level. Unknown levels display
`Provider default`, and unsupported profile levels remain visible in the
selectors with an unsupported warning and a model-default bypass.

The [model picker](../cli/internal/tui/screens/pickers/model/picker.go)
separates the effective reasoning level from its source in the details pane.
Left and Right choose a level, with the actual default annotated. Ctrl+X resets
the staged choice to the profile or model default. When the profile has an
override, Ctrl+T switches the staged choice between the profile and model
default. Enter switches this session and has
[new sessions start on the same model](models.md#reasoning-defaults), which a
notice reports when it changes the default. The staged reasoning stays with this
session, and Escape cancels. Ctrl+S does the same and, after a confirmation,
saves the reasoning on the profile.

The [chat selector](../cli/internal/tui/composer.go), opened with `/effort`,
uses a vertical list. The actual default level is annotated instead of appearing
as a separate row. Up and Down preview levels, Ctrl+X resets to default, and
Ctrl+T switches the default source when a profile override exists. Previewing
does not save the choice. Enter applies it and Escape restores the composer. The
list keeps the highlight visible in short terminals. While a turn runs, a choice
of effort or tier is [queued](models.md#changes-during-a-turn): the chat header
shows it after an arrow (`gpt-5:low → high`) until it applies, and the selector
opens on it. [Models](models.md#reasoning-defaults) owns the saved choice and
provider resolution contract.

## Settings

Choose **settings** in the session picker or open `/settings` in chat to browse
**connections**, **agent**, and **preferences**. Type to filter destinations.
For example, searching for **Honcho** opens its settings, where **account**
leads to the Honcho sign-in. Press Enter to open the selected destination, and
press Escape to return to the same place in the index.

The [settings index](../cli/internal/tui/screens/settings/index.go) matches
enabled extensions in the global inventory to their
[declared settings](extensions.md#settings-panes). The
[workspace](../cli/internal/tui/commands.go) opens the corresponding screen and
keeps its return path. Open **extensions** from the session picker or type an
extension name in the settings index to reach its declared fields. Inside
**extensions**, **all settings** searches every declared field, and in **manage
extensions**, Ctrl+W opens the selected extension's settings when it has a pane.
Escape returns to the filtered list. Session-specific choices appear when a
session is open. Use the shared
[client conventions](contributing.md#preserve-client-conventions) when naming a
destination.

## Terminal preferences

The [terminal preferences](../cli/internal/tui/screens/settings/fields/prefs.go)
live in `tui.json` under the Albedo home. The client reads `tui.json` once at
start and uses the defaults if the file is missing or unreadable. A save
replaces the file atomically and keeps unknown keys so other versions can share
the file. Do not store daemon settings or anything another client needs in
`tui.json`.

`/config` lists the file as its last section under **terminal**, with fields
drawn using the same rows and keys as the daemon's sections. A pick there writes
the file instead of the daemon, so it takes no settings validator, and the saved
value applies to every open screen without a restart.

Under **chat**, **assistant name** sets the sender label for all web and
terminal clients connected to the daemon. Press Ctrl+X on the field to restore
`albedo`. **live output** picks the home's default
[live output pace](sessions.md#live-output-pace) with left and right, saved
through `PATCH /settings/ui`; each row and the detail pane say what `stream`,
`capped`, and `off` do, and Ctrl+X restores `capped`.

Under **daemon**, **Prometheus metrics** edits the [shared request](settings.md)
for the next daemon start. Enter toggles it. Ctrl+X saves off. The startup
result is separate. The
[settings form](../cli/internal/tui/screens/settings/fields/page.go) requires
both fields from the daemon. See
[operator setup](../docs/daemon-lifecycle.md#prometheus-metrics).

`/live-output` reads the open session's mode as
`live output: off (this session)` or `live output: capped (default)`. With
`stream`, `capped`, `off`, or `default` it patches the session configuration's
`live_output` under the session's configuration validator, `default` sending
null, and the menu names each choice's effect and the mode `default` follows.

`/tier` opens a [chat selector](../cli/internal/tui/composer.go) like
`/effort`'s: `default` (annotated with the provider default) followed by the
tiers the session's provider extension offers for the model, starting on the
session's own tier. Up and Down preview, Enter applies the choice to this
session, and Escape restores the composer. `/tier <id>` chooses one directly,
and `default` follows the provider default again. The chat header shows a chosen
tier between the model and its reasoning level.

`model names` picks `ids` (the default), `lowercase`, or `names`. `/config`
shows each choice as an example of how it formats one model, while `tui.json`
stores the choice by name. With `ids`, model rows, the chat header, and
reasoning levels show the model ID (shortened as above) and level joined by a
colon, such as `gpt-5:xhigh`. With `names`, they show the catalog's display
names, such as `GPT-5 · Extra high`, and with `lowercase`, they show the same
names in lowercase. Only `ids` joins the model and its level with a colon.

Non-name words such as Default, Previous setting, and Provider default match the
case of the surrounding names and are capitalized only under `names`. The model
picker's search still matches both the name and the ID, and its details show
whichever name the row leaves out, including the full ID when the row shows a
short one.

`sessionFilter` holds the tokens the start screen lists under
(`-is:children -is:empty` unless changed, and the old `-is:worktree` and
`-is:worktree -is:empty` defaults read as the new one), shown in `/config` as
**session filter**. The saved filter applies while the search box is empty, and
while the saved filter alone leaves worktrees, children, or empty sessions out,
pinned sessions it would drop are listed too.

Typing search text or `is:children` ignores the saved defaults and filters only
under the tokens in the box, so a saved browse exclusion never hides a search
result. A token typed in the search (`is:worktree`, `is:pinned`, `is:archived`,
`is:children`, or `is:empty`, with an optional leading `-`) replaces the saved
one for its field and is excluded from the words matched.

Each key matches the listed rows at once. Search text of 3 to 256 characters
also searches transcripts: after a 250 ms pause in typing,
[`SearchSessions`](../cli/internal/daemon/sessions.go) asks the daemon for one
page of sessions under the same filter, or among archived sessions in the
archive. The rows it finds join the local matches in the list's own order. A row
found by its transcript shows the matching text over its model and folder
columns, and its preview shows more of it above the conversation. The client
strips control characters and escapes from that text.

Moving to the last row reads the next page. A failed read leaves the rows in
place and shows the error in the footer, and another key on the last row tries
again. Changing the text or filter cancels the read in progress. Until the new
search answers, rows whose excerpt contains the new text stay listed. The
[search state](../cli/internal/tui/screens/pickers/sessions/session_search.go)
belongs to the picker, so an answer that arrives on another screen is kept.

When the filter changes, the screen fetches a fresh list from the daemon through
[`ListSessionsUnder`](../cli/internal/daemon/sessions.go) and shows the active
tokens as chips below the search box. Whitespace after a complete token promotes
it to a chip, including Unicode spaces in pasted text. Press `ctrl+t` to open a
floating filter menu, or press `Tab` while typing a token for completions. Only
the start screen lists under `sessionFilter`. CLI output, ID resolution, and
pickers that offer a session to act on list all sessions.

## Paired machines

On a home that joined a [mesh](../docs/mesh.md), the start screen also lists the
sessions of the machines that answer.
[`machines.Directory`](../cli/internal/tui/screens/pickers/machines/directory.go)
asks each one separately under the same `sessionFilter`, so a slow machine
delays only its own rows, and
[the picker](../cli/internal/tui/screens/pickers/sessions/machines.go) merges
them by activity. Only the outermost local client lists machines: an attached
view and `albedo --on` show one daemon.

`Workspace.Sessions` holds only this daemon's sessions. Rows from other machines
live in the picker with the place they belong to, so renames, pins, archiving
and deletion never reach the wrong daemon. A session both daemons know keeps the
local row, which opens it where it moved.

Opening a row, or **new session on** a machine, attaches to that daemon by its
pinned ID and runs its view over this one, as a move does. Escape on its session
list returns. An answer for a machine the user is no longer opening is closed
unseen. The attached view takes every message, so a chat open underneath stops
its stream and reopens with its draft on return.

A machine that does not answer shows the
[copies saved here](../cli/internal/attach/replica/reader.go) instead. Enter
opens one on the whole screen, where only scrolling works.

## Accounts

[`/accounts`](../cli/internal/tui/screens/settings/accounts/accounts.go), with
`/login` as an alias, lists sign-in accounts grouped by service, then the ACP
agents, API keys, MCP servers, tool sign-ins, services not yet signed in to, and
an advanced row. Service names and model lists live in `accountServices`, while
other sign-in services keep the daemon's label and detail. Each service section
ends with a row that adds an account, and a service with two or more accounts
numbers them and shows its rotation mode on the section rule.

With no accounts, keys, or setups, the screen shows first-run choices from the
daemon's model sign-ins followed by **API key or endpoint**, the agents Albedo
knows (**Antigravity** and **omp**), **Other ACP agent** and **MCP servers**. In
`/accounts`, **tool sign-ins** opens service accounts when a service is
available.

**ACP agents** lists each setup an [external agent](acp-client.md) runs, with
the Gemini mark (`✦`) for Antigravity, its model and its command. Enter edits
how it starts and ctrl+x removes it. The section ends with an add row for each
known agent no setup runs yet, and **add another ACP agent**. With no agent
setup, the known agents and **Other ACP agent** wait under **sign in to more**.
Each is a `customProviders` row with an `Agent`, whose command and `Flavor` the
form starts from. `knownAgents` is the rows that name a flavor, and the form's
**agent** choice, the lists and the labels all read it. These rows ask for a
name and then open
[`agentForm`](../cli/internal/tui/screens/settings/accounts/login_provider.go)
(`StepAgent`) instead of an endpoint and a key. The form holds the command, the
kind of agent, the environment and the fallback of the profile's
[`agent` object](settings.md#agent-launch-on-a-profile). It has no field for
`mode` or `models`: the form carries what the profile holds of them and saves
them back unchanged.

Ctrl+S checks the form. A new setup then has the daemon
[ask the agent](models.md#asking-the-agent) for its models (`askAgentModel`,
`daemon.BeginAgentEnquiry`):

1. The screen says the agent is being asked, and reads the enquiry again every
   `signInPollInterval`. While the agent waits for a sign-in it shows what the
   daemon says, which is where to finish.
2. An answer lists the agent's models, under the names the agent gives them, and
   the setup is saved with the one picked.
3. An agent that could not be asked puts the form back with the daemon's reason
   under its fields, which says what to run by hand.

Esc while the agent is asked goes back to the form and gives the enquiry up
(`daemon.CancelAgentEnquiry`), and so does closing the screen. A reply for an
enquiry that was left is dropped by its page generation. An edited setup is
saved as the form stands and asks the agent nothing. The setups list shows the
same two rows under **ACP agents**, and editing a saved agent setup reopens the
form.

**MCP servers** lists the configured servers with their address, read with the
settings (`MCPServers`). Enter on any of its rows sends `OpenMCPMsg`, which
opens the MCP servers page for the active session; without one the list says to
open a session first.

Press Enter to start sign-in or renew an account that needs it. The row stays in
its section while sign-in runs. For a device grant, confirm the displayed code
in your browser. Providers with manual sign-in also accept a code or callback
URL in the terminal, and Ctrl+O reopens the link when a browser opener is
available. Press Escape to cancel sign-in.

Because the daemon joins new model accounts to the service's profiles, provider
settings change behind the screen's copy. A setup saved after a sign-in
completes, or after a refused save, reads the settings ETag again
(`providersETag` in
[`login_provider.go`](../cli/internal/tui/screens/settings/accounts/login_provider.go)).
A save naming the ETag from before the sign-in is refused, and so is every
retry.

Tab cycles the service's rotation mode, and Alt+Up or Alt+Down reorder its
accounts. Both write through
[`daemon.SaveServiceRotation`](../cli/internal/daemon/settings.go), which owns
the client mapping from one service order and mode to the profiles of that
extension. Ctrl+R renames an account. Ctrl+X asks to sign out in the footer and
names what keeps running or stops. Signing out the last account of a service
[removes its setups](auth.md#accounts) too, and the footer says so. In **tool
sign-ins**, Enter on a connected saved account opens the same confirmation.
Environment accounts cannot be renamed or signed out. Ctrl+L on a limited
account, environment accounts included, calls `daemon.ClearAccountLimit` to
forget the limit when the provider lifted it early ([limits](auth.md#rotation)).

The advanced row opens the setups list in
[`login_accounts.go`](../cli/internal/tui/screens/settings/accounts/login_accounts.go).
It keeps profile selection, editing, renaming, removal, account pins, and the
setup forms. Do not show profiles or setups in the main accounts list.

The [folder picker](../cli/internal/tui/screens/pickers/folder/picker.go) owns
workspace search, host status, and folder previews. It shows connection progress
across the full list while a remote listing waits for host setup. Folder counts
appear once the listing arrives.

## MCP servers

The `/mcp` page
([`capability_pages.go`](../cli/internal/tui/screens/settings/extensions/capability_pages.go))
lists the configured MCP servers and, after them, the servers an ACP session's
editor supplied, read from `acp.mcp_servers` of `GET /sessions/{id}`
([`mcp_editor_servers.go`](../cli/internal/tui/screens/settings/extensions/mcp_editor_servers.go)).
An editor server's row is marked `editor`, or `unavailable` when the session
could not open it, and shows its kind and origin, never its URL. Its pane leads
with the daemon's `availability.reason` word for word (a stdio server that did
not start shows its reason too), then the kind, origin, where its sign-in
stands, the workspace that sign-in is for (`auth.workspace`, `~` for the home
directory) and the issuer once known. The editor owns these servers, so their
rows answer no toggle, edit, delete or enable key. A server with `auth` answers
ctrl+L, which signs in (or again) through
`PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}`
([`daemon.StartEditorServerSignIn`](../cli/internal/daemon/settings.go)), and,
while albedo keeps its sign-in record (`auth.stored`), ctrl+U, which asks naming
the workspace and then signs out through
`DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in`
([`daemon.SignOutEditorServer`](../cli/internal/daemon/settings.go)). A server
the editor gave an `Authorization` header has no `auth` and no sign-in key, and
one whose `auth.state` is `unavailable`, which albedo does not sign in to here,
has no sign-in key and says why. A sign-in that could not start, or any failure
the page shows, reads as text: its escape sequences and control characters go.

The page opens and follows a sign-in as it does a configured server's
([`mcp_sign_in.go`](../cli/internal/tui/screens/settings/extensions/mcp_sign_in.go)).
While one is in flight the pane leads with it: the authorization link whole
under a lead note, hard-wrapped with an OSC 8 hyperlink like the accounts
page's, for a terminal whose browser did not open, then the workspace. Esc or
ctrl+C cancels it. A start still in flight when the user cancels is cancelled
when the daemon answers, so its callback listener never stays open. A reload
that no longer lists the server at the origin (and workspace) the sign-in
started for cancels it. The footer of a page whose extension is off says
`configured MCP servers are off`, and says nothing of the extension when every
row is the editor's, which editor-mcp serves. See [ACP](acp.md#mcp-overlays).

## Moving a session

`/cd` to another host's folder opens the
[question box](../cli/internal/tui/screens/pickers/folder/transfer/question.go).
[Transfer requests](../cli/internal/tui/screens/pickers/folder/transfer/requests.go)
ask for preflight and follow the move when the user chooses yes. The
[workspace](../cli/internal/tui/sessions.go) opens the session on its new daemon
after the move. In a short terminal, the question and destination stay above the
scrolling profile choices. An unavailable preflight shows its reason under yes
and offers only no.

Once the target is live, the checklist lists the move's bindings and then, under
"notes from _host_", the notes the target gave when it went live (the move's
`lost` list), such as a webhook whose secret must be rotated there. They come
before finishing so that the user reads them before the source disarms. The
notes share the bindings' room, so a short terminal with many bindings can fold
them into "… and _N_ more".

A target that can't take this daemon's data refuses in the preflight or when a
move reaches staging. `cdRefusal` reads three codes for a person:

- `transfer_target_older`. Shows "The target daemon is older than this one and
  can't accept this session. Update albedo on _host_."
- `transfer_extension_unavailable`. Explains that an extension this session uses
  failed to load there, with no update advice.
- `transfer_unsupported`. Explains that the target may be older or one of its
  extensions failed to load there, since an older target can't say which.

The target's own words, which name what it lacks, stay below in faint text for
debugging. Other refusals show their reason as it came. The shot gallery's `cd`
screen covers these states. The rules behind the codes are in
[moves between versions](workspaces.md#moves-between-versions).

## Persona catalog editing

[`/personas`](../cli/internal/tui/screens/pickers/personas/page.go) lists the
active workspace's catalog, including global fallback entries. Ctrl+G switches
between that view and global entries alone. Typing filters the list. Enter or
Ctrl+E opens the selected definition in `$EDITOR`, then `$VISUAL`, then `nano`.
Editor commands can include quoted arguments. GUI editors must wait for the file
to close, such as `EDITOR="code --wait"`.

The [editor buffer](../cli/internal/tui/screens/pickers/personas/document.go) is
Markdown with editable `name`, `description`, `model`, `effort`, and `includes`
frontmatter. The body is the authored instructions, not flattened includes. The
ID and scope stay with the selected catalog entry. Include paths still resolve
against its original source on the daemon, not against the temporary editor
file.

On returning, press Enter to save a catalog revision, Ctrl+E to reopen the
draft, or Escape to discard it after confirmation. An unchanged edit saves
nothing. Writes use the ETag read before editing and do not retry or overwrite a
newer definition. Editor, validation, and save errors keep the draft for another
edit, with its private recovery path shown above the preview. Successful saves
and confirmed discards remove the recovery directory, while quitting with an
unsaved draft leaves it on disk.

Saves change neither source files nor existing sessions' pinned personas. Use
`/persona` separately to refresh a session's selection. This first terminal flow
edits existing entries. Create, duplicate, and archive remain available in web
Settings, and the CLI supports file import and archive. Follow the
[shared screen rules](tui-contributing.md) when extending this page.

## Persona selection

Starting a new session discovers personas for its workspace before admission. A
nonempty catalog opens a searchable picker with `No persona` first, while empty
or unavailable-extension catalogs keep ordinary creation. Pending discovery
clears old choices, and generations fence late catalog replies and queued
choices. A failed read returns to the session list with a visible error.

The picker then stays up with `Creating the session…` until the session opens.
Refreshing the list, recorded opens and preference saves do not affect that.
When the outcome is uncertain, the picker says it is checking and asks again
every 15 seconds. A refusal returns to the screen `new session` was chosen on
and shows the reason there. Escape returns there at once, and a session created
anyway joins the list without opening.

In an idle chat, `/persona` opens the same picker for the current session. The
selection is conditional on the configuration ETag captured when the picker
opened, and errors leave the picker available to retry. While applying, the
picker shows `Changing persona…` and disables Escape because the server may
already have accepted the update, though `ctrl+c` still quits.

Press `ctrl+o` to toggle whether the persona's model and effort defaults apply.
Without `ctrl+o`, the current model and effort stay unchanged. The adapter loads
the selected definition and sends resolved prompts plus an independent assistant
label, while `No persona` clears both adapter settings. A successful
configuration response updates the chat attribution.

Selecting a persona loads its current prompt value and pins that content. The
picker marks the exact catalog source ID, revision, and scope rather than a
matching display name. The adapter uses the definition's name as assistant
attribution, while Albedo branding, session titles, roles, and model display
names stay separate. `/model` can still change the model. See
[persona contracts](../extensions/personas/README.md) and the
[wide and narrow gallery](../cli/internal/tui/screens/pickers/personas/shot_test.go).

## Stats and wrapped

`/stats` opens the
[stats screen](../cli/internal/tui/screens/inspect/stats/view.go) on the current
year of the terminal's clock, and Tab switches it to all time and back. It reads
[`daemon.GetStats`](../cli/internal/daemon/history.go) with the terminal's UTC
offset, so days, hours and years begin where the person's do. It draws headline
tiles, turns per day as a calendar of shades (a column a week, the latest weeks
that fit), typed messages by hour as bars and by weekday and hour as dots, then
models, workspaces, tools beyond python, the longest sessions, a few highlights
and the extensions' own facts. From 104 columns the sections pair up side by
side. The page scrolls with the arrows, Page Up and Page Down. A scope read once
shows again at once, and Ctrl+R reads it again.

`/wrapped` plays a year's recap as story cards in the
[player](../cli/internal/tui/screens/inspect/stats/player.go): the year after
it, as in `/wrapped 2025`, or without one the current year in December and the
year before in any other month. Each card plays for a few seconds behind a
progress line, its figure counts up and its lines come in one after another. → ,
Space or Enter go on, ← goes back, P pauses, Esc or Q closes, and a click on the
left third of the screen goes back. The finale lets S open `/stats` and R
replay, and on it and the last card C copies a few plain lines of the year
through `terminalclient.CopyText`, which the footer confirms with `copied ♡`.
The last card asks about a mascot and links `@albedo.sh` with an OSC 8
hyperlink, and Enter there opens `/stats`. While the daemon counts a year with
no snapshot yet, a waiting card shows and the player asks again every two
seconds. The card names the phase in words
(`reading older history for the hourly counts`,
`counting kaomoji in 2026's messages`) over a progress bar from
`WrappedState.progress`, and it rolls into the story once the year is ready. A
count that moves is waited for however long it takes; one that stays still for
five minutes says it is taking longer than usual. A previous snapshot plays
while the daemon counts again.

The [facts](../cli/internal/tui/screens/inspect/stats/facts.go) give the year a
chronotype and up to two badges, and the web client follows the same rules. From
typed messages by hour, first match winning: the lighthouse (no hour under 60%
of the mean), the 3am philosopher (busiest at 1, 2 or 3am), the night owl (more
than a quarter before 6am), the early bird (busiest before 11am) and the
sunbeam. From at least 14 active days, one rhythm, first match winning: the
weekend warrior (at least 40% typed on Saturday and Sunday), the sprinter (the
busiest tenth of active days, at least one, holds at least 40% of the turns) and
the steady stream (active on at least 75% of the days from the first listed to
the last). The conductor started at least as many subagents as other sessions.
Shares are compared in whole numbers, so a boundary lands the same way in every
client. The chronotype heads its card with the badges under it, and the badges
also show on the finale, in the copied summary and under the hours on `/stats`.

The daemon sends facts and the
[cards](../cli/internal/tui/screens/inspect/stats/cards.go) put them in albedo's
words: lowercase, a kaomoji on every card, and a card left out when the year has
nothing for it. Each kaomoji sits on its own line, so an ambiguous-width glyph
can only shift itself, and `TestKaomojiMeasureTheSameEverywhere` keeps combining
marks out of them. A kaomoji the daemon counted is drawn as one line without
escapes.

At startup the [workspace](../cli/internal/tui/commands.go) asks `GET /wrapped`
for the current year. When it is available and unseen, and the client is still
on the screen it opened with an empty draft, the player opens over it: the story
when there is a report, even one the daemon is counting again, or the waiting
card while it counts a year for the first time. The player marks the year seen
once the first card is up, so no other client offers it again. On the greeting's
waiting card, Esc skips to the screen underneath, and the workspace goes on
asking every five seconds and leaves a notice
(`your 2026 wrapped is ready ✧ /wrapped`) once the year is ready. It gives up
after ten minutes without the count moving. A year that becomes ready after the
person has touched the starting screen gets the same notice instead of the
player. A daemon without the `stats` capability is never asked, and the command
menu leaves `/stats` and `/wrapped` out.

While `StatsReport.progress` says the daemon is still gathering the hourly
counts from older history, `/stats` says `still gathering older history · 63%`
above the tiles and reads the scope on screen again every two seconds until the
counts are whole.

## Screens and tests

Each settings screen owns its model, rendering, and gallery fixtures. The
[declared settings screen](../cli/internal/tui/screens/settings/fields/page.go)
edits fields, the
[extension manager](../cli/internal/tui/screens/settings/extensions/picker.go)
changes enabled extensions, and
[webhooks](../cli/internal/tui/screens/settings/integrations/webhooks/page.go)
and [Discord](../cli/internal/tui/screens/settings/integrations/discord/page.go)
own their service controls.
[Computers](../cli/internal/tui/screens/settings/integrations/computers/page.go)
links other machines, and leaving it reloads the session list's machines. Chat
gallery fixtures live in
[`gallery_test.go`](../cli/internal/tui/gallery_test.go).

The [Go client boundary](../docs/client-api.md) owns typed daemon operations and
transport recovery. Follow [Change the HTTP API](../docs/contributing-api.md)
when a screen needs a new public operation.

The hydration benchmark feeds the requested number of transcript rows, including
their commit events, into the TUI model, skipping workload sizes when a capture
is too short. It measures model updates before terminal output.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Web client](web.md)
- [Direnv approval prompt](../extensions/direnv/README.md#in-the-tui)
- [Questions](questions.md)
- [Session attachment](sessions.md)
- [Workspaces](workspaces.md)
