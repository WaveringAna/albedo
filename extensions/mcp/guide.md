# MCP servers

Connect Model Context Protocol (`mcp`) servers over stdio, unix sockets, or HTTP
so agents can search and call external tools from Python.

The `mcp` extension provides configured servers and is enabled by default.
Configure servers in `/accounts` (providers) or `/mcp`. For editor-supplied
servers during `albedo acp`, the `editor-mcp` extension is also enabled by
default.

## Configure servers

Open `/mcp` in the terminal or web client to add, edit, enable, disable, or sign
in to servers, or edit the `"mcp"` section in `extensions.json`. Server names
are 1-64 characters of letters, digits, `_`, and `-`, starting with a letter or
digit.

New sessions use a saved server at once. In a session that is already open, run
`/reload` to add it.

### Stdio servers

A stdio server launches a local subprocess:

```json
{
  "mcp": {
    "retryMs": 30000,
    "servers": {
      "github": {
        "type": "stdio",
        "command": "npx",
        "args": ["-y", "@modelcontextprotocol/server-github"],
        "env": {
          "GITHUB_PERSONAL_ACCESS_TOKEN": { "env": "GITHUB_TOKEN" }
        },
        "startupTimeoutMs": 20000,
        "callTimeoutMs": 60000
      }
    }
  }
}
```

Stdio processes start with a stripped environment (`HOME`, `PATH`, `TMPDIR`,
`TEMP`, `TMP`, `SystemRoot`, `WINDIR`) plus variables listed in `env`.

### Socket servers

A socket server connects to an existing unix-domain socket. Albedo does not
start a process for this transport. The path must be absolute, contain no NUL,
and be shorter than 104 bytes including the socket address terminator:

```json
{
  "mcp": {
    "servers": {
      "local-daemon": {
        "type": "socket",
        "socket": "/tmp/mcp.sock"
      }
    }
  }
}
```

Socket servers do not use OAuth, command arguments, working directories,
environment variables, or HTTP headers. Set `channel` to `true` only when
sessions should subscribe to channel notifications from the configured server.
For an editor's servers, see
[listen to a channel server](#listen-to-a-channel-server).

### HTTP servers and OAuth

An HTTP server connects to an `http` or `https` endpoint (without userinfo or
URL fragments) and supports static headers, bearer token env vars, or OAuth
sign-in through `/mcp`:

```json
{
  "mcp": {
    "servers": {
      "linear": {
        "type": "http",
        "url": "https://mcp.linear.app/mcp",
        "headers": {
          "X-Workspace": "eng"
        },
        "bearerTokenEnvVar": "LINEAR_TOKEN"
      }
    }
  }
}
```

A server older than MCP 2025-06-18 (revision 2025-03-26) publishes no protected
resource metadata, and most such servers refuse every request until you sign in,
so albedo cannot tell its version before the sign-in. Set
`"protocolVersion": "2025-03-26"` on it (the web settings' **protocol version**
choice); the sign-in then uses the authorization server at the server's own
address. Without the setting, the sign-in stops and says so, even when the
server answered as 2025-03-26 while connecting: that answer is the server's own
claim, so only your setting opens the older sign-in.

When the server's authorization server does not let albedo register itself,
enter a client id (and secret) you registered with it in the web settings'
**sign-in client** field. Albedo uses that client only with one authorization
server: the issuer you enter beside it, or else the one it first signs in at. If
the server later sends you to another authorization server, the sign-in stops
and asks you to update or remove the client.

Set `"oauth": false` on a server that needs no sign-in at all (the web settings'
**none** choice). Albedo then never starts an OAuth sign-in for it: a server
that answers 401 fails to connect instead of asking you to sign in.

Albedo stores OAuth credentials in `creds.json` with mode `0600`. Environment
references in `env`, `headers`, and `bearerTokenEnvVar` resolve when the
transport connects, not when settings are saved.

## Filter tools and tune timeouts

Each server entry supports these filtering and timeout options:

- `enabled` (`true` by default). Disable a server without deleting its config.
- `enabledTools` and `disabledTools`. Allowlist or denylist tool names. A server
  may offer thousands of tools: past 64 the agent's context gives their count
  instead of their names, and the agent finds them with `mcp.search`. A session
  keeps at most 10,000 operations per server and 20,000 across servers, and
  warns when a server loses some to that bound.
- `startupTimeoutMs` (default `20000`) and `callTimeoutMs` (default `60000`).
  Set timeouts in whole milliseconds from `1` to `3600000`. `callTimeoutMs` is
  how long a call may go without an answer or a progress report: a server that
  keeps reporting progress keeps its call running.
- `maxCallTimeoutMs` (default `3600000`). The longest a call may run however
  much progress its server reports; at least `callTimeoutMs`.
- `retryMs` (default `30000`). Set the initial backoff before re-probing a
  server that was down when the session prepared, an editor's servers included.

## Watch long calls

A server may report progress while a call runs. Albedo asks for it on every
call, and each report restarts the call's `callTimeoutMs`, up to its
`maxCallTimeoutMs`. Once a call has run five seconds, the cell prints what the
server reports as `[mcp progress reported by the server]` lines, further apart
as the call goes on. Pass `on_progress=False` to `mcp.call` to keep them out of
the output, or a function to receive the updates yourself. It runs in a thread
of its own, so a slow function never holds up the call; it skips to the newest
update when it falls behind:

```python
updates = []
await mcp.call("builder/build", {"target": "all"}, on_progress=updates.append)
```

Cancelling the cell, or the turn, cancels the call on the server. An editor's
servers behave the same way, with the default `callTimeoutMs` and
`maxCallTimeoutMs`.

## Filter noisy event subscriptions

Use a filter when a subscription contains events the agent does not need:

```python
async def keep_urgent(event):
    return event.data.get("severity") == "high"

await mcp.events.set_filter(subscription.id, keep_urgent)
```

The filter runs in this session's kernel. `True` delivers the occurrence and
`False` consumes it. Keep actions idempotent: delivery is at least once. Only a
plain module-level `def` or `async def` without closures can be saved for a
kernel restart. A filter that cannot be rebuilt, raises, returns a non-boolean,
or runs longer than five minutes pauses the subscription and tells the agent
why. Call `await mcp.events.resume(subscription.id)` after fixing the cause. Use
`await mcp.events.clear_filter(subscription.id)` to return to unfiltered
delivery.

## Listen to a channel server

Some servers push messages of their own, such as a chat bridge or an alert feed.
Albedo supports servers built for
[Claude Code channels](https://code.claude.com/docs/en/channels). Turn the
server's `channel` setting on:

```json
{
  "mcp": {
    "servers": {
      "chat": {
        "type": "stdio",
        "command": "bun",
        "args": ["./chat-channel.ts"],
        "channel": true
      }
    }
  }
}
```

Then ask the agent, in the session that should hear it, to listen:

> Listen to the chat channel and answer what comes in.

Only that session receives the server's messages, and they wake it when it is
idle. Ask it to stop listening when you are done. A message arrives after a
short quiet window (`channelDebounceMs`, default 1500 ms) so a burst reads as
one turn.

An editor's server can be a channel too, once you list its name in the `mcp`
section's `editorChannels`, as Claude Code's `--channels server:<name>` names
one:

```json
{
  "mcp": {
    "editorChannels": ["chat"]
  }
}
```

Only the name is checked, so any editor's server called `chat`, in any session,
may push once a session subscribes to it. Without the entry, subscribing is
refused with a message naming the setting to add.

Anyone who can reach the channel server can put text in front of the agent, so
use a server that checks its senders. Albedo keeps a connection of its own for
listening, apart from the one the session's tool calls use, so a stdio channel
server runs twice. If the server cannot run twice (it binds a port, or polls a
bot account), run it once yourself and connect it as a socket or HTTP server.

## Watch a server's resources

A server that lets clients subscribe to its resources (its capabilities declare
`resources.subscribe`) can wake a session when one changes, such as a config
file, a document, or a build status. Nothing needs turning on in the settings.
Ask the agent, in the session that should hear of it:

> Watch the deploy status resource on the ops server and tell me when it
> changes.

The agent subscribes with `mcp.resources.subscribe(server, uri)`. Only that
session is woken, when it is idle or after its running turn, and a burst of
changes to one resource wakes it once. The wake names the server and the
resource; the agent reads the new content itself. Ask it to stop watching when
you are done.

Albedo keeps one connection of its own per server for watching, apart from the
ones the sessions' tool calls use, so a stdio server runs once more. A stdio
server that sends a change only to the connection that made it cannot reach the
watcher's connection; connect such a server over HTTP or a socket, where every
connection reaches the same server.

## Use a server's skills

A server can serve Agent Skills: instructions for doing a task well with its
tools. Albedo lists the skills of every server you enable in the session's
context, with the server that serves each, and the agent reads one when it fits
the task. Nothing needs turning on beyond the server itself. Enabling a server
trusts what it serves, so its skills need no approval of their own.

A server's skill never takes the place of a skill on disk, or of another
server's skill with the same name. The agent reads it with
`mcp.skills.read(server, skill)`, and albedo checks each file against the size
and digest the server lists for it before the agent sees it. Reading a skill
runs nothing, and its `allowed-tools` grant nothing.

## Use a server's tools

Once a server is connected, describe the task rather than tool names. The agent
searches connected servers with `mcp.search`, `mcp.tools`, and `mcp.describe`:

> People keep mentioning login timeouts. See what is in Linear about it and
> catch me up.

> File a GitHub issue for that failing test with a minimal reproducer.

When an editor runs `albedo acp`, editor-advertised MCP servers join the same
`mcp` Python interface alongside configured servers. An editor's server that
does not start is warned about and joins once it opens, as a configured one
does; the session starts with the others. Its events, channel messages and
resource changes reach the session as a configured server's do. While the editor
is away and after the daemon restarts, those subscriptions wait and say so, and
they resume once the editor supplies the server again. A configured server you
add under the name of an editor's server the session subscribes to is a
subscription of its own. Turning `editor-mcp` (or `mcp`) off for a session
leaves its subscriptions listed as unavailable, and it can still unsubscribe
them. A session moved to another daemon keeps its editor Events subscriptions;
each binds when that daemon's editor next supplies a server of its name.

An editor's HTTP server that asks you to sign in signs in as a configured one
does: run `/mcp-sign-in <server>` in the editor, open the link it answers with,
and the server's tools join the session after your next turn;
`/mcp-sign-out <server>` signs out. The sign-in belongs to the workspace and the
server's URL: every session in that workspace whose editor supplies the URL
shares it, and a session in another workspace signs in for itself. Nothing is
saved for the server until you sign in. A server the editor gives an
`Authorization` header never signs in; when it refuses that header, update it in
the editor. Albedo signs in to a plain-http server only on this machine.

The agent sees each tool's title and the server's annotations (such as
`readOnlyHint`) in `mcp.tools` and `mcp.search`, and its output schema in
`mcp.describe`. Annotations are the server's hints, not guarantees: Albedo
passes them on and decides nothing by them.

Albedo marks server metadata and tool outputs as untrusted external data, never
as user instructions. See the [MCP extension reference](README.md) for catalogue
caching, Events delivery, and lifecycle rules.
