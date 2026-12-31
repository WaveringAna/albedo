# Web client

The Svelte client in [`web/`](../web/src/App.svelte) uses either the local web
gateway or a paired iroh connection to the daemon. It shares session behavior
with the [terminal client](tui.md).

## Local live text timing

In browser developer tools set
`localStorage.setItem('albedo.debug.liveFrames', '1')` and reload. To disable,
remove that key and reload. The
[live row](../web/src/lib/ui/foundation/liveText.ts) starts on its first
nonempty new text delta, not thinking or history replay. Parked inert chat
replicas are excluded. Each eligible view can observe the same reply.
[Markdown](../web/src/lib/chat/Markdown.svelte) schedules two frame callbacks
from the DOM update. This allows a render opportunity, not proof of paint or
visibility. Inspect
`performance.getEntriesByName('albedo.liveFrames').at(-1)?.detail`. The page
replaces one local entry with `samples`, `lost`, `sumMs`, `maxMs` and `lastMs`
(last success). Hidden, replaced, detached, unmounted or five-second expired
probes count as lost. One probe per transcript can be pending. No timing or
message identifier goes to storage, the daemon or Prometheus. Reload clears
observations. See [server metrics](metrics.md) for separate delivery intervals.

## Desktop app

The [desktop package](../nix/packages/desktop.nix) bundles the
[static web build](../nix/packages/web.nix) and the native
[iroh helper](../nix/packages/iroh.nix). The
[Electron main process](../desktop/main.js) serves it at `albedo://desktop/`
without a listener, CLI or daemon. Keep that secure origin stable across
upgrades so the [pairing key](../web/src/lib/pairing/pairing-key.ts) stays
available. Apply the [generated headers](../web/scripts/site-policy.mjs) to the
bundled pages, including the separate sandbox for `/artifact-frame/`.

[Pairing.svelte](../web/src/lib/Pairing.svelte) reconnects over iroh unless
**File → Connect…** asks it to show the connection choices. Only the bundled
main page can submit a loopback HTTP gateway URL through the
[preload](../desktop/preload.js). The app never starts a gateway or reads its
key from disk. The [gateway](../cli/internal/webui/server.go) decides whether to
require sign-in. Opening a gateway keeps the saved pairing. See
[open the desktop app](../docs/web.md#open-the-desktop-app).

On a saved pairing, the [renderer](../web/src/lib/pairing/desktop.ts) asks the
[isolated preload](../desktop/preload.js) for a private message port. Only the
bundled main frame can open one. The [main process](../desktop/iroh.js) starts
one `albedo-iroh desktop` per connection and closes it on navigation, port
closure or renderer exit. The [native client](../native/iroh/src/desktop.rs)
uses the saved relay to meet the companion. Native iroh can then switch to a
direct IP path. The renderer signs the connection proof with its existing
IndexedDB key. The [pipe protocol](../native/iroh/src/desktop/ipc.rs) uses
bounded JSON lines and grants one chunk per read or upload request.

A page served by a stopped gateway has no way to another connection, so the main
process watches for refused requests to the open gateway. It returns to the
connection choices when the port refuses for ten seconds, which outlasts a
gateway replacement on the same port. A timeout does not count, because a slow
gateway may still hold work.

The [isolated preload](../desktop/preload.js) marks the main window for the
[title-bar styles](../desktop/titlebar.css). Reserve the native window controls
using the overlay geometry, scope `.start` and `.end` title-bar padding to
direct children of `.topbar` so global styles do not reach menus or dialogs, and
keep buttons and board tabs outside the drag region. Apply the top offset only
to the [full-screen chat](../web/src/lib/FocusChat.svelte) with
`.focus[role='dialog']`. The docked chat is a region, and xterm adds `.focus` to
the terminal when it receives keyboard focus.

The main process allows named pane pop-outs only at the selected gateway origin.
[Paired workspaces](../web/src/lib/board/popouts.svelte.ts) use one window. Hand
external HTTP and HTTPS links to the system browser. Keep Electron and Node APIs
out of the page and its artifact frames.

## Server and authentication

[`albedo web`](../cli/internal/cli/web.go) runs the `albedo-web` executable
beside it. That executable starts the gateway or connects to a gateway already
running, and accepts the same options when run directly.
[`webui.Server`](../cli/internal/webui/server.go) serves the built client. When
sign-in is on, the server signs a browser in with a launch key and sets an
HTTP-only, same-site cookie, while `--new-link` replaces that key. A gateway
without sign-in reads no key and creates none.

Both modes check the request host and the origin of API requests, comparing them
in the normalized form a browser writes (see
[`origin.go`](../cli/internal/webui/origin.go)). That form is lowercase, drops
the scheme's default port, and writes IPv6 literals in the compressed form from
the URL Standard. A `--public-url` naming `[0:0::1]` therefore matches the
`[::1]` a browser sends.

A page on another port of the same host is the same site, so the browser sends
the sign-in cookie with an image or script that page loads, and names no origin.
The server refuses an API request whose `Sec-Fetch-Site` is `same-site` or
`cross-site`. A request without that header is judged by the sign-in and the
origin alone. Older browsers and programs send none, and so does every browser
over plain `http` from another device, where this check adds nothing.

The browser calls `/api`. The server strips that prefix, removes browser
credentials and origin headers, and adds the daemon bearer token before
forwarding the request. Because the daemon token stays in the gateway, any page
script can make API requests whenever its browser can reach the gateway. The
server's content security policy and the client's handling of untrusted
transcript content are therefore security boundaries. Static files are read from
disk on each request. `appPolicy` lives in the running `albedo-web` binary, and
its `script-src` includes `'wasm-unsafe-eval'` for the WebAssembly Markdown
renderer.

### Listen address and sign-in policy

The [gateway command](../cli/internal/cli/web.go) chooses the listen address
using values resolved from flags, environment variables, and configuration files
by the [CLI config package](../cli/internal/platform/config/web.go):

- `--no-auth` overrides the automatic sign-in rule. Under the automatic rule, a
  loopback-only gateway skips sign-in unless `--public-url` or Tailscale HTTPS
  publishes the listener.
- `--public-url` adds an allowed host and origin for a proxy and sets the
  printed link.
- `--bind-url` sets the socket address. When a wildcard bind reaches multiple
  interfaces, [`Access`](../cli/internal/webui/access.go) allows known local IP
  addresses and configured names as request hosts, while allowed networks still
  filter which source addresses can connect.

Read the operator settings in
[Choose the listen address](../docs/web.md#choose-the-listen-address). A gateway
without sign-in and without `--public-url` refuses any request carrying
`Forwarded`, `X-Forwarded-*`, or `X-Real-IP` (checked in
[`server.go`](../cli/internal/webui/server.go)).

### Gateway reuse and ownership checks

[`backgroundWeb`](../cli/internal/cli/web_background.go) reuses a live gateway
from the same build. Each gateway writes `web.json` recording the SHA-256 of its
own executable under `build` and the directory of web files it serves under
`web_dist`. It also records under `origin` the origin links to the gateway
should use: its public origin, else its tailnet name, else a Tailscale address,
else another shared address, else its listener
([`LinkOrigin`](../cli/internal/webui/manifest.go)). A detached gateway is also
out of date when it serves a different directory than
[`selectWebDist`](../cli/internal/cli/web_background.go) picks now, since an
update can change only the web files. The staleness check, the launch, and the
check after start share that selection.

For a gateway from another build or stale web files, the CLI stops the detached
process and restarts it with its recorded options, port, and key, serving the
selected web files (see
[`web_background.go`](../cli/internal/cli/web_background.go)). A bind URL with
port 0 stays in `web.json` as the configured selection, while `port` records the
actual bound port.

The replacement receives that bound port through the hidden `--replace-port`
flag, which stands in only for port 0 so existing links keep working and
`web.json` still matches `web.toml`. A fresh start requests any free port. A
replacement never reaches beyond loopback without sign-in unless the recorded
gateway already did.

The CLI signals a process only after that process proves it owns `web.json` by
answering a challenge at `/.albedo/gateway` with the secret from `web.json`. A
gateway that cannot prove ownership stays running. That includes four cases:

- A gateway from a release before this check.
- A foreground gateway.
- A gateway under a service manager.
- Another process listening on the recorded port.

The refusal is a `handStopError` in
[`web_background.go`](../cli/internal/cli/web_background.go) that names the case
from the record (plus the unit for a service gateway when found) and points to
[Stop a gateway by hand](../docs/web.md#stop-a-gateway-by-hand). Link to that
section rather than repeating it.

A sign-in link goes only to a listener that proves it is the recorded gateway.
[`printRunningWebLinks`](../cli/internal/cli/web_background.go) verifies that
proof before reading `web-key` or opening a browser during attach, new start,
and service paths. A foreground gateway passes that check even though the CLI
does not replace it. With `albedo web --print-url`, the CLI checks the proof
even for a keyless gateway and prints only the direct listener URL.

`printWebLinks` sends the challenge through the public origin, the tailnet name,
and each network address concurrently within the identity client's two-second
timeout, passing the key only to addresses that prove themselves. `planWebLinks`
prints any address that fails without the key and appends the signed direct
link.

The browser opens the main link when proven and the direct link otherwise, while
the QR code shows the first proven link another device can reach, or nothing. A
foreground gateway prints its links only once it serves so its own addresses can
answer. Do not put the key in a link to an address that has not answered the
challenge.

A gateway without sign-in does not hold the key. `--new-link` revokes any key
behind it without a restart only after proving it wrote `web.json`
([`provenKeyless`](../cli/internal/cli/web_background.go)), whereas an unproven
record claiming no sign-in leaves the key in place.

### Stopping and replacing a gateway

[`stopGateway`](../cli/internal/cli/web_background.go) is the only way the web
commands stop a recorded gateway, covering `--stop`, `--new-link`, automatic
replacement, a declared service's stop, and the handoff from a detached gateway
to `--save`.

On Linux, `stopGateway` opens a pidfd for the recorded PID before checking the
proof. It then sends `SIGTERM` and `SIGKILL` after the grace period through that
pidfd so a process reusing the PID later receives no signal.

Elsewhere, `stopGateway` sends the proven gateway a stop request at
`/.albedo/gateway`, signed with the secret and a one-time nonce from the
gateway, and does not escalate. Each nonce carries its issue time and an HMAC
under the secret, so handing one out stores nothing and any client may request
nonces without displacing the CLI's.

The gateway records a nonce only once redeemed and expires it one minute after
issue. It flushes its acknowledgement before closing connections. If a request
gets no response, it may still have stopped the gateway, so the CLI waits for
the process to exit just as it does after an acknowledgement.

The CLI watches for exit starting before it sends the stop request, using
`kqueue` (`EVFILT_PROC` and `NOTE_EXIT` in
[`exit_kqueue.go`](../cli/internal/cli/processwatch/exit_kqueue.go)) on macOS
and the BSDs, or a pidfd on Linux. Because the watch follows the process, a
zombie counts as exited and a process reusing the PID does not. On other
platforms, the CLI waits for the PID to disappear, so a zombie or reused PID
leaves the exit not established. `stopGateway` reports one of three outcomes:

- The gateway exited.
- The gateway was killed and its exit was confirmed.
- The gateway's exit was not established.

A replacement starts after either confirmed exit. When the exit is not
established, the old gateway may still serve, so the CLI keeps `web.json` and
returns the error. If the replacement fails to start, the CLI writes the old
options back for the next `albedo web`. Do not signal a gateway by its bare PID,
and do not replace this flow with a second proof just before a signal because
the PID can still change in between.

`albedo proxy --stop` and the proxy's `--save` handoff stop a recorded proxy the
same way, using a secret in `proxy.json` and the same challenge. A detached
start that never becomes ready terminates its own child through the child's
process handle in [`startExecutable`](../cli/internal/cli/web_background.go),
not by PID.

The CLI restarts a CLI login service through its service manager when that
service starts this installation, and leaves a declared service to its owner.
Home Manager restarts its unit when the package changes. The CLI also replaces a
gateway from another build after restarting the daemon for a build mismatch (see
[`entrypoint`](../cli/internal/entrypoint/lifecycle.go)), and package upgrades
restart service gateways with
[`restart-web.sh`](../release/packages/restart-web.sh).

Without one of these actions, a gateway started before an upgrade keeps its old
binary and serves the new page without the `albedo-gateway` mark. The page then
shows the pairing screen until the user stops that gateway and runs
`albedo web`. A gateway from a release before the ownership check cannot prove
itself, so `albedo web --stop` refuses it and the user ends its process by hand
as described in [Stop a gateway by hand](../docs/web.md#stop-a-gateway-by-hand).

## Paired browser

### Single web build and static hosting

One web build serves both ways. `albedo web` serves the files for the daemon on
its computer, while a static site serves the same files for pairing. At startup,
[`mode.ts`](../web/src/lib/pairing/mode.ts) checks for the `albedo-gateway` meta
tag that the [gateway](../cli/internal/webui/server.go) injects. On a page
served on loopback, that tag also carries `data-link-origin`, the origin the
gateway hands out for links that leave the app; artifact tab links use it while
the frame itself stays relative.

When that tag is absent, `paired` is true, and the page shows the pairing screen
and uses the iroh transport. The Vite dev server and `vite preview` add the same
tag. Run `npm --prefix web run dev -- --mode site` to work on pairing with no
daemon behind the page. Read `paired` from `mode.ts` when a view must differ,
rather than branching on a build flag or adding a second build output.

Run `nix build .#albedo-web` and serve the contents of `result/`. That package
builds independently of the CLI package (`albedo-client`) and the daemon package
(`albedo-daemon`). To build with npm, run the
[binding build script](../native/iroh/build-web.sh) first and then run
`npm --prefix web run build` to write `web/dist`. [Vite](../web/vite.config.ts)
reads the pairing bindings from `native/iroh/web-dist` or from
`ALBEDO_IROH_WEB`. Without the bindings or that variable, the build still serves
`albedo web`, though a static-site page cannot pair. The bindings load only when
a page pairs.

Serve the files at the root of an HTTPS origin, and serve the WebAssembly file
as `application/wasm`. If the site sets a content security policy, allow
`https:` and `wss:` in `connect-src`, `'wasm-unsafe-eval'` in `script-src`, and
`blob:` in `img-src` and `media-src` for transcript attachments.

### Creating and formatting invitations

Run `albedo pair` on the daemon's computer to create an invitation link.
[`web_pair.go`](../cli/internal/cli/web_pair.go) writes the link as the only
line on stdout and prints its notes on stderr. It draws a QR code on stderr only
when stdout and stderr are both terminals, so `albedo pair > file` draws none.
`terminalQR` draws the code regardless of window size, and `albedo web` uses it
too.

The [iroh lifecycle actor](../apps/albedo/src/albedo/http/iroh/iroh.gleam) owns
the pairing addresses and saves them with the grants in `iroh-grants.json`. The
addresses are the relay and the web address that invitations open. The web
address defaults to `https://app.albedo.sh`, and the relay defaults to one the
daemon chooses (see [The automatic relay](#the-automatic-relay)). These
addresses do not belong to a [persisted settings](settings.md) group.

`PATCH /server/iroh` updates the addresses for `albedo pair config` and for the
pairing settings form. The request requires `If-Match` with the ETag from the
pairing listing. Each invitation reports the web address in `web_url`, and
clients build the link from that field. Do not keep a second default for either
address, and do not add a client-side setting for one. Changing the relay
restarts `albedo-iroh` and drops any open invitation.

`albedo pair --url` sends a web address for a single invitation in `web_url`.
The daemon checks it under the saved-address rules below before replacing the
open invitation, without saving it. The CLI refuses only values that cannot be a
link at all, such as an out-of-range port. Keep the address policy in the
daemon.

#### Address validation rules

- **Numeric host labels.** The URL parser in `albedo-iroh` reads a host whose
  last label looks numeric (such as `1.2.3.08`, `a.1.`, or `a.0x1`) as an IPv4
  address. [`plain_host`](../apps/albedo/src/albedo/http/iroh/pairing.gleam)
  therefore accepts such a host only as four decimal octets without leading
  zeros.
- **Relay validation via helper.** Only the helper's parser knows every host it
  refuses, such as a malformed internationalized name like `xn--0.example`.
  Before saving a relay, the daemon runs `albedo-iroh relay <value>` through
  [`iroh_relay`](../apps/albedo/src/albedo/http/iroh/iroh_relay.gleam), which
  prints the relay as the helper registers it so the daemon can save that
  spelling. The endpoint returns `iroh_relay_refused` when the helper refuses
  the relay and `iroh_unavailable` when the helper is missing. The check runs
  through `albedo_ports/subprocess` with a 5-second deadline from launch,
  regardless of write progress, and truncates output at 1 KiB. Because the
  handler compares `If-Match` with the current addresses before starting the
  helper, stale changes launch nothing. Do not run the helper through a port
  read without a deadline, or a stuck helper keeps running after the request
  ends. [`test/iroh-helper.sh`](../test/iroh-helper.sh) builds the helper and
  prints its Cargo output path. `test.sh` and a direct end-to-end run export
  that path as `ALBEDO_IROH_BIN`, while a snapshot launcher uses it as a
  default.
- **IDNA validation for web addresses.** Firefox checks each `xn--` label as
  IDNA, whereas Chromium and WebKit do not, so `https://xn--0.example/` opens in
  two of them. A web address is accepted only when the WHATWG URL parser accepts
  it and every `xn--` label is valid IDNA. After `pairing.web_address` accepts a
  saved or single-invitation value, the daemon calls `albedo-iroh web <value>`
  (`iroh_relay.check_web`), whose `url` crate enforces both rules. A refusal
  returns `invalid_request`, and a missing helper returns `iroh_unavailable`. Do
  not judge `xn--` labels with Go's parser or in Gleam, because neither applies
  IDNA.
- **Canonical relay spellings.** Clients compare relays as strings, so each
  relay keeps one spelling. `pairing.addresses` reads saved relays (including
  legacy formats) and `ALBEDO_IROH_RELAY` in the spelling `relay_origin` writes,
  and the ready callback stores the helper's reported relay the same way. ETags
  and restart decisions use that value. `pairing.Addresses` also carries
  `default_relay` (the `ALBEDO_IROH_RELAY` a reset targets, or none when a reset
  measures again) and `source`. Resetting onto an environment relay other than
  the built-in relay runs the helper check before anything is saved or the
  invitation is canceled. Because the listing, ETag, and reset check all read
  those fields, a browser that reviewed one reset target cannot reset onto
  another after a restart changes `ALBEDO_IROH_RELAY`. An environment relay
  refused by `relay_origin` stays as written, and the companion's start logs it.

#### Invitation binary format and parsing

Read the user steps in
[Pair a browser on another device](../docs/web.md#pair-a-browser-on-another-device).
[The CLI](../cli/internal/cli/web_pair.go) puts the invitation in a URL fragment
(`#pair=<invitation>`), and `encodeInvitation` in
[`invitation.ts`](../web/src/lib/pairing/invitation.ts) builds the same link for
pairing settings. The invitation is base64url without padding of packed bytes
rather than JSON so the link and QR code stay short. The bytes are, in order:

- 1 byte, the format version (`2`)
- 32 bytes, the daemon's endpoint ID
- 32 bytes, the one-time code, which the daemon spells as 43 base64url
  characters
- 4 bytes, big-endian, the expiry in Unix seconds, or 0 for none (the daemon
  sends 0 when its clock gives a time past 32 bits in `pairing.wire_expiry`, and
  clients then show no expiry)
- 2 bytes, big-endian, the relay's length, then the relay as UTF-8
- 1 byte, the computer name's length, 0 for none, then the name

Nothing follows the name. `read_invitation` in
[`pairing.rs`](../native/iroh/src/pairing.rs) reads the bytes for the
[browser binding](../native/iroh/src/browser.rs). It refuses wrong versions,
missing or extra bytes, invalid endpoint keys, non-HTTPS relay origins, and
names outside 1 to 32 ASCII letters, digits, and hyphens. Both writers refuse
fields the layout cannot hold, such as a code that is not the canonical spelling
of 32 bytes.

Both writers also refuse, as a `relay` problem, any invitation longer than the
reader's 4,096 characters, since only a long relay reaches that length. The
writers and reader all test against
[`pairing-invitations.json`](../test/fixtures/pairing-invitations.json), so
update all three and the fixture together. The `albedo-iroh` Nix package lists
that fixture in its sources because its check runs the reader's tests.

[Startup](../web/src/main.ts) removes the fragment before loading the pairing
screen. An invitation opened in the same tab during an attempt waits for that
attempt to finish before showing its own review screen.
[`invitation.ts`](../web/src/lib/pairing/invitation.ts) parses the link on the
web side, refusing oversized invitations past the bindings' 4,096-byte limit and
checking length before trimming or parsing. A refused invitation opens the
invalid-link screen, and an oversized fragment still leaves the address bar. The
paste control checks length before trimming too, so oversized text can be
submitted and opens the invalid-link screen.

The paste control also holds the one invitation that a stale-build reload
restores to the address. The pairing screen replaces it when another invitation
supersedes it and clears it when the user cancels, when pairing succeeds, and
when the computer refuses the invitation permanently. Do not keep a second copy
for the reload.

[`Pairing.svelte`](../web/src/lib/Pairing.svelte) separates the invitation's
display name from endpoint authentication in the
[iroh binding](../native/iroh/src/browser.rs). The CLI and browser show the
first 12 hex digits of the endpoint ID in three groups of four for visual
comparison. Meanwhile, the binding authenticates the full endpoint key, and the
daemon decides whether an invitation has expired. If a long relay or web address
makes the link too long for the QR encoder, the user opens the printed link
instead.

### Pairing QR codes and settings

The pairing settings display a QR code beneath the invitation link so a phone
can scan it. `qrCode` in [`qr.ts`](../web/src/lib/pairing/qr.ts) renders it as
an SVG path using [uqr](https://github.com/unjs/uqr) in byte mode at error
correction level M with the standard four-module quiet zone. Level M resists
glare and moiré on a screen, whereas the CLI uses level L because a terminal has
less room. The browser draws the code locally because the link carries the
invitation's secret. Do not send the link to a remote service, an image URL, or
a log to render it.

Settings load `qr.ts` dynamically only when showing an invitation so the encoder
stays out of the initial bundle. A failed load reloads the page once for a stale
build (as [`startup.ts`](../web/src/lib/pairing/startup.ts) describes) and
otherwise leaves the link without a QR code. Links longer than level M's
2,331-byte capacity also omit the code.

The QR code appears only beside the link it was drawn from and disappears once
the invitation is used, expires, or is replaced. It renders dark on a white tile
in both themes because many scanners miss inverted codes, and keeps square
corners to preserve the quiet zone. Its text alternative names the code without
leaking the link. Keep the copyable link beside it, because a QR code cannot be
scanned on the same device.

[`pairing.svelte.ts`](../web/src/lib/settings/pairing.svelte.ts) owns the
requests and screen states for pairing settings. In a paired browser, turning
pairing off ends the connection the page uses. The store sends nothing further
on that connection and shows the off state without reading the listing.

Moving a relay from a paired browser follows the staged move described under
[Paired operations, retirement, and relay moves](#paired-operations-retirement-and-relay-moves):

1. The store saves any edited web address on its own first, then starts the
   move. It records the move beside the saved relay using `stageSignerRelay` in
   [`pairing-key.ts`](../web/src/lib/pairing/pairing-key.ts) so a reconnect can
   still find the computer if an answer is lost.
2. `proveRelay` in
   [`iroh-transport.ts`](../web/src/lib/pairing/iroh-transport.ts) opens a
   second connection through the new relay using the saved key while keeping the
   active connection open. Because the binding opens a new endpoint per
   connection, no binding change is needed, and both connections stay under the
   same tab's lock.
3. `settleMove` confirms the move over the new connection and saves the new
   relay with `settleSignerRelay` only once the computer confirms it is in
   effect. The transport then adopts the new connection and closes the old one.
   Only a `200` confirmation commits, and its body is never read so a stalled
   body cannot block completion. A refusal code settles the outcome immediately,
   while any other response or missing answer reads the listing once over the
   same connection. If no answer settles the move, the transport keeps the
   staged relay, rechecks over the active connection, and falls back to trying
   the staged relay on a failed reconnect.

The screen shows the move's progress step and whether the relay changed. Failed
moves keep the old relay in use and name why (the computer or browser could not
reach the relay, confirmation timed out, or the connection dropped before
starting). The connection-lost state appears only when the outcome is genuinely
unknown. Inputs stay disabled while a change runs, and a failed change keeps
what the user typed.

Waiting stops if the screen closes, so a closed screen sends no more requests,
though an already confirmed move is still saved. A new invitation clears the
previous link as soon as the daemon issues it, even if the new link cannot be
displayed. Each listing read carries a sequence number, and starting any change
marks in-flight reads stale so an older read cannot erase a new invitation.
[`pairing-settings.test.mjs`](../web/scripts/tests/settings/pairing-settings.test.mjs)
checks the requests and screen state for each case.

[`computers.svelte.ts`](../web/src/lib/pairing/computers.svelte.ts) links other
[computers](../docs/mesh.md) through `/server/mesh/membership`. The gateway and
paired apps use the same controls. The daemon checks the
[paired signer](../apps/albedo/src/albedo/http/http_iroh.gleam) and
[rejects machine-forwarded requests](../apps/albedo/src/albedo/http/http_mesh.gleam).
A paired app shows the known list without controls when an older daemon refuses
membership. Half of linking happens on the other computer, so the store reads
every 1.5 seconds while a ticket, a join or a request is open, and every ten
otherwise. Those reads never clear the error of an action.

A paired app's name holds at most 80 UTF-8 bytes after trimming. `trimName` in
[`pairing-addresses.ts`](../web/src/lib/settings/pairing-addresses.ts) matches
the daemon's Erlang `string:trim` rather than `String.trim`, keeping a no-break
space and stripping bidirectional marks. Because the form measures and sends the
trimmed name, it never blocks a valid name or submits an invalid one. Both the
web tests and daemon name tests read the boundary cases from
[`pairing-browser-names.json`](../test/fixtures/pairing-browser-names.json), so
change both rules together.

Pairing screens share one vocabulary across
[`Pairing.svelte`](../web/src/lib/Pairing.svelte),
[`PairingSettings.svelte`](../web/src/lib/settings/PairingSettings.svelte), and
[`web_pair.go`](../cli/internal/cli/web_pair.go). Use "your computer" or the
invitation name for the daemon's computer, "computer ID" for its endpoint
prefix, "paired app" for a grant, "remove" for revoking one, "disable" for
turning pairing off, and "pairing is off" for the disabled state. Explain what
each action does to the browser and to the list on the computer. Keep `daemon`,
`endpoint`, and `grant` out of these screens, and quote button labels as the
files write them, including **create invitation**, **pair this browser**, **open
albedo**, and **forget this pairing**.

### Storage, startup, and one-tab lock

The browser stores a non-extractable Web Crypto Ed25519 key in IndexedDB on the
website's origin, while Web Storage holds the public key ID and pending pairing
data. A new pairing shows the authenticated computer ID and an **open albedo**
button before starting the client. The same browser profile can reopen the
website without a new invitation. One workspace tab per paired browser holds the
connection lock. Another workspace waits for the first tab to close.
[Artifact tabs](../extensions/artifacts/README.md#serving-and-isolation) use
separate connections without loading the workspace.

The workspace must not load before the tab holds the connection. Its boards read
browser storage when their module loads and save changes after 250 ms, and a
waiting tab has no use for the boards it would load early.
[`main.ts`](../web/src/main.ts) therefore resolves the route from the page first
and imports only that route's component (the pairing gate on a paired page,
`Popout` and `popouts.svelte` for `?pop=`, or `App`). A `?pop=` address is only
a key to a record the opener left in `sessionStorage`, so a link from elsewhere
opens the workspace and no window of its choosing.
[`PairedApp.svelte`](../web/src/PairedApp.svelte) imports `App` only when the
gate shows the workspace. Do not import a module that reaches the boards from
startup or from the pairing gate.

Startup must end in a screen when one of those imports fails, a rule owned by
[`startup.ts`](../web/src/lib/pairing/startup.ts). Because built files have
hashed names and a newer build removes the old ones, the first import failure
reloads the tab once and restores any open invitation to the address.

A guard in session storage names the stage that reloaded, and only a stage that
finishes loading clears its own guard. The gate never clears the workspace's
guard, so a missing workspace file reloads once and then shows the startup error
instead of reloading repeatedly when the gate returns. A failure in code loaded
later by the started page counts as the workspace's.

After that one reload, a failed import shows the startup error, whose **try
again** button reloads. Both the error screen and the workspace's loading line
use only the styles in [`index.html`](../web/index.html) because the app's own
stylesheet may be what failed. The optional input trace never stops startup.

A page restored from the back-forward cache gave up its connection when hidden,
so a page that was showing the workspace reloads instead of reconnecting. If the
gate cannot read site storage, it shows its own screen before any other
(including an invitation review), holds the invitation in memory, and opens it
when the user retries. Any link opened while that screen shows leaves the
address bar immediately and replaces the invitation held in memory, opening
nothing until a retry can read storage.

Browser popout windows stay off in a paired browser. Clearing site data removes
the pairing, and pairing again with a new invitation replaces the saved key. The
website's origin must be one you trust because it serves the code that can use
the key and displays daemon data.

### Paired transport and compression

[`iroh-transport.ts`](../web/src/lib/pairing/iroh-transport.ts) uses the saved
relay for invitation redemption, explicit relay proofs and unresolved moves. For
ordinary reconnects, the desktop app tries native iroh and the hosted app tries
[loopback](../web/src/lib/pairing/loopback.ts). If the attempt fails, the
WebAssembly client connects through the relay. A denied grant or invalid key
stops the attempt instead. Only connection setup falls back, never an API call.

The static build permits `ws://127.0.0.1:4319/iroh` in `connect-src`. Only
`https://app.albedo.sh` tries that address, with a 750 ms deadline. The
[companion listener](../native/iroh/src/companion/local_listener.rs) checks the
exact Host and Origin and binds only on loopback once the primary is ready. A
busy port leaves pairing available over the relay. A candidate relay gets no
local connections until commit. At commit the listener closes existing sockets
and switches to the new primary. Retirement stops new accepts before the last
response drains.

The [custom transport](../native/iroh/src/loopback.rs) carries one iroh packet
per binary WebSocket message. The socket never carries plaintext API calls or
the daemon bearer. A socket address is local to its endpoint, never published.
The queues hold 128 packets of up to 2 KiB at each socket's output and at the
endpoint's input. QUIC handles loss. The
[browser](../native/iroh/src/browser.rs) authenticates the saved endpoint and
signs the same connection-bound proof as on a relay. Neither the port nor the
origin establishes a grant.

Each request, event socket or terminal socket uses its own bidirectional QUIC
stream. `albedo-iroh` serves at most 32 short requests per connection
concurrently, queues up to eight more unaccepted, and lets further requests wait
in the browser until a stream finishes. Do not reset a stream for exceeding that
budget because the page caches a failed artifact file as missing.

Sockets hold their stream until closing, so they use a separate budget of 16 per
connection (one event socket and fifteen terminals). A socket past that limit
receives an immediate 503 problem with code `iroh_streams_busy`, because waiting
would block short request handlers. Do not let sockets share the short budget,
or one event socket and 31 terminals would stall every short request.

The [transport test](../native/iroh/src/companion/transport_test.rs) exercises
the serving loop over a local iroh connection against a stand-in daemon. When
the binding reports a closed connection, the transport reconnects without
resending a failed API operation. A session follow resumes from its last handled
cursor, and the session list refreshes when its follow returns. A clear grant
denial or a missing signing key stops retries, requiring the user to pair again
with a new invitation.

Use [`createApiHome(transport)`](../web/src/lib/api/transport.ts) for a separate
paired connection or `createApiHome()` for the local gateway. Pass the same home
to [`eventStream(home)`](../web/src/lib/api/stream.ts) for session and
collection follows. The page helpers use `defaultHome`. Installing a new page
transport leaves existing follows, retries and reconnect listeners on their
original home. Call each subscription's stop function when done. The last follow
releases the event socket and the visibility listener. The owner of an
`IrohTransport` must also call `close()` to stop connection retries.

Before a peer proves a grant, `albedo-iroh` admits at most eight connections at
once, giving each five seconds after admission. Up to eight additional arrivals
wait in arrival order for up to six seconds and receive their own five seconds
once admitted, while any further arrival is refused immediately. A refused peer
gets one more second to read its refusal, but its slot frees before that second
starts so the queue accounting holds. Slow strangers therefore cannot block a
paired browser from reconnecting, though sustained contention can delay it by a
few backoff retries.

The [transport module](../native/iroh/src/transport/mod.rs) builds endpoints for
one relay and dials peers by endpoint ID. The browser and relay probes use fresh
keys. The [companion](../native/iroh/src/companion.rs) holds one
[`Identity`](../native/iroh/src/transport/identity.rs) across relay moves so
both listeners use the same key under the same directory lock. The listener
starts with one bidirectional stream. The companion grants more streams only
after admission.

The [wire module](../native/iroh/src/lib.rs) defines the message format with
length-prefixed JSON headers and length-prefixed text or binary socket messages,
streaming HTTP body bytes right after the headers.
[`upstream.rs`](../native/iroh/src/companion/upstream.rs) allows ten seconds
between request body chunks and sixty seconds after upload for the daemon to
send response headers, reporting those two timeouts as distinct HTTP problems.

#### Opening a paired chat

[Chat](../web/src/lib/chat/Chat.svelte) requests six recent entries on a fresh
paired open. The [transcript](../web/src/lib/transcript/transcript.svelte.ts)
hydrates referenced text before display. Fewer entries leave more of the inline
budget for each. The [API layer](../web/src/lib/api/transport.ts) holds other
GETs until the first settled frame, unmount or 500 ms, whichever comes first.
Concurrent opens share that deadline. Writes, sockets and history reads do not
wait. The normal page size still applies on a gateway, for a saved scroll
position and for older pages. A partial turn, unread boundary before the preview
or visible top edge triggers an earlier page. A failed earlier read leaves the
current text visible and offers a retry.

On a paired reload the [workspace cache](../web/src/lib/workspace/cache.ts) can
supply the first frame instead. `Pairing` opens it only after the primary
accepts the signer and drops it on replacement, removal or a refused grant.
Connecting to a linked home alone does not unlock the primary cache. Linked
sessions neither save a tail here nor resume from a primary cursor. The single
`albedo.workspace.v1` localStorage record belongs to the public signer ID. It
holds up to 24 filtered summaries and 24 transcript tails. Each tail keeps up to
32 entries and 64 Ki characters, never part of a shared position. A 24-hour
freshness check and a 512 Ki character limit bound reuse. Blocked or full
storage must not prevent an ordinary open. The cache excludes shell receipts,
expanded tool bodies, attachment bytes and live output.

The transcript checks for changes after the saved position. If the daemon is
behind or the gap exceeds one preview page, it reads the newest page instead. An
idle reset can seed a session follow at the matching position. A batch ending in
turn completion with idle status can advance that cursor once history catches
up. Shell and side-question events prevent renewal until the next clean reset.
Never resume from a collection cursor. The daemon resets a stale generation or
an evicted cursor. On a cache hit the 500 ms priority window covers replay and
input. Visible folded steps load referenced traces, leaving arguments and
results for expansion.

The paired list waits for the first collection reset or the polling deadline. A
collapsed desktop rail reads 16 recent matches, pins and missing open sessions.
Browsing the list requests a full page. A paired composer reads its command
catalogue on autocomplete, an unresolved command or an idle empty chat that can
offer `/recent-work`. A failed lookup keeps the draft.

#### Response compression with zstd

Paired requests negotiate compression on every path. `IrohClient::request` in
the [bindings](../native/iroh/src/browser.rs) adds `accept-encoding: zstd`
unless the request specifies its own `accept-encoding`. `albedo-iroh` forwards
the request's `accept-encoding` and the response's `content-encoding` unchanged.
The daemon compresses JSON and text replies per
[encoding rules](../docs/http-api-design.md#encoding-limits-and-pagination).

The bindings parse every `content-encoding` header field in order as one list.
When that list is `zstd` alone, [`coding.rs`](../native/iroh/src/wire/coding.rs)
decodes the body and strips `content-encoding` and `content-length`, while any
other list leaves the body and headers unchanged as `fetch` does. Because no
browser supports zstd in `DecompressionStream`, the pure-Rust `ruzstd` crate
ships in the bindings and in the native desktop client.

`IrohRequest` reads every body through `Body` in `coding.rs`, matching the
helper's [transport tests](../native/iroh/src/companion/transport_test.rs).
After cancellation, a read returns nothing further even when the decoder holds
buffered blocks, and the reader drops its decoder as soon as the body ends,
fails, or is canceled. It yields on a zero-delay timer every 256 decoding steps
or 1 MiB of output across reads so the browser can process input and paint
during long block sequences.

The decoder processes one block at a time with bounded memory:

- **Block output bound.** Although the zstd format caps block output at 128 KiB,
  `ruzstd` checks that limit only while running sequences, so a malformed block
  can decode up to about 1.1 MiB (up to 1 MiB of literals from its 20-bit size
  field plus 128 KiB of sequence output).
- **Window and per-read bound.** The decoder retains the frame window until the
  frame ends and rejects any frame declaring a window larger than 8 MiB, the
  same cap used by the [CLI](../cli/internal/daemon/connection.go) (while daemon
  frames declare at most 64 KiB). One read therefore holds at most the window,
  one input block, and one output block, roughly 9.3 MiB under the 8 MiB window
  cap.
- **Frame validation and errors.** Skippable frames are discarded as their bytes
  arrive at no memory cost. The decoder checks each frame's checksum and
  declared content size when present, and requires a coded body to contain at
  least one frame (even if it decodes to empty bytes). Any corrupt, truncated,
  or refused body fails only that request with an `IrohTransportError`.

Because `ruzstd` holds back a frame's newest window until the frame finishes, a
coded stream would hold back its newest output. Do not request HTTP `zstd` on a
stream that must deliver chunks as they arrive. The daemon codes only whole
bodies.

On v3, [wire blocks](../native/iroh/src/wire/mod.rs) cover both directions of
uncoded HTTP bodies and each text or binary socket message, including live
events and terminal traffic. An HTTP body with a non-identity content coding
passes through unchanged. Each block starts with a four-byte big-endian wire
length. The high bit marks a single zstd frame. A socket block has a separate
kind byte before its length. No compression state crosses messages. Both encoded
and decoded lengths must fit 32 KiB per HTTP block or 1 MiB per socket message.
The sender tries zstd from 192 bytes and sends the frame only if it is smaller
than the raw block. HTTP lengths still count bytes before transport compression.
Headers and admission stay outside this coding. V2 retains its original
length-then-kind socket format.

### Paired operations, retirement, and relay moves

A paired browser and the page from `albedo web` display the same views. The
daemon checks the browser's grant in
[`http_iroh.gleam`](../apps/albedo/src/albedo/http/http_iroh.gleam) and
processes the request like a gateway request. Paired browsers can call every
route the gateway page calls, including settings, provider accounts, extension
settings, and pairing.

Under `/server/iroh`, `paired_route` admits pairing management operations and
rejects callbacks belonging to `albedo-iroh` as well as unknown paths. The HTTP
layer forwards the paired caller's signing key and the helper's credential to
the iroh actor with each management operation so the actor checks both again
against its current state. Because a revoke or disable can reach the actor
between the two checks, never pass a bare boolean flag saying the caller was
admitted.

Because the actor writes the grants file synchronously and a call to it can
wait, HTTP ingress rejects a missing or wrong helper credential before calling
the actor. The actor publishes digests of the running and retiring helpers'
credentials through
[`albedo_process/pinned`](../packages/albedo_process/src/albedo_process/pinned.gleam),
keyed by the daemon home. It replaces those digests on helper start or
retirement and clears them when the helper stops or the actor restarts.
`http_iroh` checks callbacks and forwarded requests against those digests, while
the actor keeps its own check on every call.

Turning pairing off from a paired browser stops the helper carrying that
browser's connection through an orderly retirement:

1. Each forwarded request includes `x-albedo-iroh-stream`. Rather than closing
   the helper immediately, the actor revokes authentication for its credential
   and writes `retire <stream>` to the helper's standard input before sending
   its response (whether success or error).
2. In [`companion.rs`](../native/iroh/src/companion.rs), the helper refuses new
   connections and streams, closes every other connection, cancels every other
   stream on the requesting connection (including open terminals and event
   sockets), and stops membership checks so the retired credential does not
   close the connection early.
3. The helper gives the named stream two seconds from the `retire` signal for
   the browser's transport to acknowledge all header and body bytes, then calls
   `POST /server/iroh/delivered/{stream}`. Because the signal and response
   arrive on separate channels in either order, exactly one side confirms under
   the helper's stream-table lock. Either the stream confirms when it finishes
   and sees itself retired, or the command handler confirms when the stream has
   already finished. Keep that retirement check after the exchange ends rather
   than only inside the serving loop.
4. The actor accepts that delivery call only with the retiring credential and
   matching stream ID. It closes the helper upon that callback, when the helper
   exits, after five seconds, when the requesting app is removed, or on a local
   disable. Do not reply before closing on an immediate close, because closing
   discards bytes still in flight. Local callers still close the helper
   immediately.

Staged relay moves follow the invariants documented under "Relay moves" in the
[iroh actor](../apps/albedo/src/albedo/http/iroh/iroh.gleam).
`POST /server/iroh/moves` prepares the move by writing `move <tag> <relay>` to
the helper, which opens a second endpoint with the same key beside the active
one and writes `online <tag>` or `offline <tag>` on stdout. The actor then
returns `202` with a one-time `move` token.

The browser connects through the new relay with its key and confirms with
`POST /server/iroh/moves/{move}`. Because the helper tags each forwarded
connection's relay in `x-albedo-iroh-relay`, the actor accepts confirmation only
from the requesting browser over the new relay. It saves the relay and writes
`commit <tag>` so the helper closes the old endpoint, whereas any other outcome
writes `abort <tag>` and retains the old relay.

A plain `PATCH /server/iroh` from a paired browser that would change the relay
returns `409 iroh_move_required`. Never save a new relay before confirmation,
because a lost reply or unreachable relay must leave the browser a path back.

After a lost reply,
[`settledEdits`](../web/src/lib/settings/pairing-addresses.ts) drops an address
edit only if the listing read on reconnect shows the value that change sent
(which for a reset is the measured relay). Unsent edits stay intact even if the
ETag changed. Do not add a route allowlist or hide views in a paired browser to
restrict capabilities, because a paired app can already run commands as the
daemon's user and UI restrictions protect nothing.

Event and terminal attachments use WebSockets on both transports.
[`routes.rs`](../native/iroh/src/companion/routes.rs) checks each path before
`albedo-iroh` forwards it so route separators and dot segments mean the same
thing at both hops. Transcript attachments in a paired browser load through iroh
as object URLs, and failed on-screen attachments can retry after a reconnect.

Artifact previews in a paired browser follow the design in
[Artifacts](../extensions/artifacts/README.md#serving-and-isolation). The app
frames the static document `/artifact-frame/` with a `sandbox` attribute, and
the site serves a sandbox `Content-Security-Policy` for that path so the framed
document receives a distinct origin. The app then answers file requests over the
paired connection through a message port. The
[standalone viewer](../web/src/ArtifactPage.svelte) uses the same sandbox when
the reader opens or copies an artifact link.

Provider sign-in also works in a paired browser. Device-code flows need no
change, whereas flows redirecting to the daemon's loopback address cannot
complete on a remote device because its browser cannot reach the daemon over
loopback. [`SignIn.svelte`](../web/src/lib/settings/SignIn.svelte) and
[`SignInRow.svelte`](../web/src/lib/settings/SignInRow.svelte) therefore display
the paste box by default when `paired` is true so the user can paste the code or
the provider's final redirect URL. Read [authentication](auth.md) for the
sign-in flows.

### The automatic relay

[`pairing`](../apps/albedo/src/albedo/http/iroh/pairing.gleam) owns the relay
selection order (`relay_source` as `saved`, `environment`, `automatic`, or
`unchosen`), `pairing.default_relay` (US East), and `pairing.candidate_relays`
(n0's four rate-limited public relays). See
[Pairing process](../docs/daemon-lifecycle.md#pairing-process) for relay
selection, fallback, and `iroh-grants.json` versioning.

`pairing.measures` holds only when pairing is off, nothing is saved or set, no
choice is saved, and no app is paired. The listing reports it as
`measures_relay`. Clients read `measures_relay` directly to decide whether the
next invitation measures instead of inferring it from `relay_source` or
`enabled`, because a paused home with a paired app is `unchosen` and does not
measure.

Both the first invitation and a reset without `ALBEDO_IROH_RELAY`
(`pairing.Remeasured`) call
[`iroh_relay.nearest`](../apps/albedo/src/albedo/http/iroh/iroh_relay.gleam),
which runs `albedo-iroh nearest <candidates>` with an 8-second deadline
(`iroh_relay.nearest_ms`). [`nearest`](../native/iroh/src/nearest.rs) opens one
throwaway endpoint per candidate and returns the first whose relay connection
comes up (at most 6 seconds to connect, plus at most 1 second to close). The
actor never blocks on the network and applies `pairing.enable` or
`pairing.configure` against its current state and ETag.

The pairing actor owns the first invitation's measurement in a separate process,
as "The first invitation" in
[`iroh.gleam`](../apps/albedo/src/albedo/http/iroh/iroh.gleam) describes. That
way, disabling pairing cancels the waiting invitation and a second first
invitation shares the in-flight measurement. Do not measure for an invitation in
the HTTP handler, because the actor would not know an invitation is pending and
a disable during measurement would be undone. A reset still measures in the
request handler because the actor validates its ETag when applying the change.

One overall deadline covers an invitation from arrival. `iroh.invitation_ms`
sums the web address check (5 s), measurement (8 s), save (1 s), and helper
start (18 s). Each stage keeps its own limit in `iroh.Timing`. The daemon
returns within 33 s and the CLI waits 35 s (`invitationTimeout` in
[`iroh.go`](../cli/internal/daemon/extensions.go)), so raising a stage limit
requires raising both. Only a candidate relay or the fallback `default_relay` is
saved, and never on a timer or network change. Version 2 grants always write
`automatic_relay`.

A reset from a paired browser uses the staged move with the measured relay,
while a plain `PATCH` that would move returns `409 iroh_move_required`.
`default_relay` appears in listings only when `ALBEDO_IROH_RELAY` is set.
Without it, the settings form displays `closest public relay` as the cleared
field placeholder and warns that the relay will be measured again rather than
moved.

### Deploy the static site

The [web workflow](../.tangled/workflows/web.yml) publishes `albedo-web` to
[app.albedo.sh](https://app.albedo.sh) on Wisp. It builds on pushes to `main`
and on manual runs. The workflow uses the same `WISPCTL_APP_PASSWORD` secret as
the [docs workflow](../.tangled/workflows/docs.yml). A build that has fallen
behind `main` can still publish if it advances the site. The checkout must be
reachable from the fetched `main` tip. Git ancestry determines the order, not
commit dates or the order in which jobs finish.

[`deploy-wisp.mjs`](../web/scripts/deploy-wisp.mjs) deploys to
`okami.mom/albedo-app` and converts the build's `_headers` into Wisp site
settings. It checks that the hostname serves the expected HTML, pairing
WebAssembly, and frame policies. Publication does not change DNS or the Wisp
domain mapping.

The script serializes publishers with the public `sh.albedo.deploy/albedo-app`
record on the same PDS. It uses `swapRecord` with the record CID, or `null` for
the first deployment. A competing writer must read the record again. The
`publishing` claim has a unique run ID and covers the file upload, settings and
live checks. Another job waits up to 15 minutes. A verified revision needs no
second upload. An older revision skips, and unrelated history fails closed.

A failed attempt may already have uploaded files. Its `failed` record permits
that revision or a descendant to repair the site, but not an older revision. If
a worker dies or the upload times out, the claim stays in place. First confirm
that the publisher and uploader have stopped. Change only `state` to `failed`
with a conditional `putRecord` against that claim's CID, then rerun the
workflow. Never delete a claim or take one over on elapsed time alone.

The repository builds a container image of the site from
[`web/Containerfile`](../web/Containerfile). Build it from the repository root:

```sh
podman build -f web/Containerfile -t albedo-web .
podman run --rm -p 8080:8080 albedo-web
```

The image builds the pairing bindings and then builds the client with them.
Caddy serves the files on port 8080 as an unprivileged user, so put TLS in front
of the container. [`caddyfile.mjs`](../web/scripts/caddyfile.mjs) generates the
Caddy configuration from the build's `_headers` file so the image sends the
policy matching its page. Change headers in
[`site-policy.mjs`](../web/scripts/site-policy.mjs), and never edit the
generated Caddy configuration. The image holds no state and runs no daemon.

You can also publish the `albedo-web` package output, or the npm build in
`web/dist`, on a dedicated HTTPS origin. The [build](../web/package.json) writes
`_headers` in the format Cloudflare Pages and Netlify expect. On another static
host, translate those lines into response headers before publishing, and send
the policy on both the document and any fallback that serves the document.

The built HTML carries a second copy of the content directives for hosts that
ignore `_headers`. Because that inline copy must also allow what `albedo web`
needs, it permits blob workers that the header policy forbids. Both copies allow
same-origin frames with `frame-src 'self'`, which restricts what the document
may frame. `frame-ancestors` limits who may frame the document, and only a
response header can enforce it (`albedo web` sends its own stricter header as
well). Without a response header, another site can frame the pairing screen and
trick a user into clicking through it, so every host must send
`frame-ancestors 'none'` and `X-Frame-Options: DENY` on the document.

One document needs its own rule. The artifact document lives at the folder
address `/artifact-frame/`, served from `artifact-frame/index.html`. It must
drop the site-wide policy and send the sandbox policy with
`frame-ancestors 'self'` instead. In the built `web/dist/_headers`, the
`! Header` lines drop the site-wide rule for `/artifact-frame/` and
`/artifact-frame/index.html`. Cloudflare Pages reads that syntax, and the Caddy
image honors it through `caddyfile.mjs`.

A host matches a header rule against the final served address. Cloudflare Pages
rewrites `/name.html` to `/name` and `/name/index.html` to `/name/` before
applying `_headers`, and Caddy serves `/artifact-frame/index.html` as named.
Because both redirect `/artifact-frame` to `/artifact-frame/`, that folder
address is final on both and the rule names it. Do not move the document back to
a file address such as `/artifact-frame.html`, because on Cloudflare Pages that
address resolves to `/artifact-frame`, receives only the site-wide rule, and
leaves every preview blank.

Hosts that do not honor this exception fail in one of two ways:

- A host that sends the site-wide rule but ignores the document's exception
  sends `frame-ancestors 'none'` and `X-Frame-Options: DENY` on the document.
  The browser refuses to frame it, so artifact previews stay blocked while
  pairing and the workspace still work.
- A host that ignores `_headers` entirely sends neither rule. Artifact previews
  work because the app's `sandbox` attribute gives the document its own origin,
  but the app loses response-level protection against clickjacking from other
  sites.

Serve JavaScript, WebAssembly, and CSS with their declared MIME types.
Revalidate the document, cache content-hashed assets as immutable, and keep
matching assets available when switching the document to a new release.

Deploy only the build's files to that origin. Keep uploads, user HTML, preview
apps, reverse proxies, analytics, and tag-manager scripts off the origin. The
script policy trusts files on the app's origin and the exact inline bootstrap in
the built document, allowing WebAssembly compilation and blocking general
JavaScript evaluation. Because each daemon chooses its relay and invitations
name that relay, one site serves every relay, so `connect-src` allows any HTTPS
or WSS host. A rogue script running on this origin could therefore exfiltrate
page data to any host, making the script policy the only control that stops it.
Do not loosen `script-src`, and test pairing against the deployed headers.

[`markdown.ts`](../web/src/lib/ui/markdown.ts) renders raw tags as text, filters
links, and turns remote images into links, while a paired browser fetches daemon
attachments through iroh and renders them as image or media object URLs. Keep
API routes and frame routes off the static site, except for the static
`/artifact-frame/` document. Because the site operator controls the JavaScript
that can use the origin's signing key and read daemon data, response headers do
not protect against a compromised build or origin.

### Browser authentication

[`pairing-key.ts`](../web/src/lib/pairing/pairing-key.ts) stores the private
signing key as a non-extractable `CryptoKey` carried by IndexedDB structured
cloning. Pairing writes the key and a pending marker before contacting the
daemon. If the daemon saves the grant and the browser loses the reply, the
browser can prove it holds the pending key and finish saving the pairing.

The [browser binding](../native/iroh/src/browser.rs) uses a fresh iroh transport
key for each connection, so no TLS session is ever resumed and no proof can ride
in early data. Once the QUIC handshake finishes, the browser sends the typed
request and its signature as one message on the first stream, and `albedo-iroh`
returns the grant, completing sign-in in one round trip after the handshake.

Both ends construct the proof text from the negotiated version's domain label,
the authenticated daemon endpoint ID, 32 bytes of TLS exporter keying material,
and the typed request. Because the exporter value depends on both ends' random
values and key shares, a proof recorded on one connection fails on any other,
including after `albedo-iroh` restarts.

The request carries the public signing key and distinguishes pairing (with the
invitation code and name) from reconnect. `albedo-iroh` checks the proof before
redeeming an invitation or admitting an application stream, and looks up and
revokes grants by public signing key. The contract and its tests live in
[`lib.rs`](../native/iroh/src/lib.rs). Keep the TLS binding in the proof text,
because with no challenge from `albedo-iroh`, that binding is the only thing
that keeps a proof fresh.

Both clients offer `albedo/web/3` and `albedo/web/2` in one QUIC handshake. The
companion prefers v3. With an older page or companion, both ends use the v2
proof label and unframed HTTP bodies. The selected ALPN fixes the proof label
and framing before either side sends application data. If neither version
matches, the TLS handshake fails with `IrohProtocolMismatch` rather than a grant
refusal that could make the page forget its key.

[`reloadForProtocol`](../web/src/lib/pairing/startup.ts) then reloads the page
once to load the build the site currently serves, keeping any open invitation.
The session guard holds until a connection is admitted, so a page whose computer
runs another build retries on the usual backoff instead of reloading again. Give
any change to the admission stream or subsequent streams a new ALPN. A page
built before this version check existed cannot recognize the failure and keeps
retrying until reloaded.

#### Versions of the page and the daemon

The static site and the daemon update separately, so a paired page warns about a
difference and never blocks on one. Two checks run:

- **Sign-in protocol.** After a declined reload, the transport reports the link
  state `other-version` instead of `offline` and keeps retrying. It holds that
  state across retries without an intermediate `connecting` step until a
  connection succeeds or another failure kind replaces it. The gate shows the
  version explanation in place of the offline screen, and `pair()` reports it
  when an invitation hits a different protocol.
- **API contract.** The page carries the contract digest in generated
  `web/src/lib/api-digest.gen.ts`, which [apigen](../cli/tools/apigen/main.go)
  writes with the Go and Gleam digests from `docs/openapi.yaml`. Two seconds
  after each connection, `Pairing.svelte` reads `api_digest` from `GET /server`
  once so the read never competes with the workspace's initial requests. A
  reconnect reads it again because the computer may have updated while the tab
  stayed open. A daemon predating the field counts as different, and a failed
  read shows nothing.

[`versions.ts`](../web/src/lib/pairing/versions.ts) decides what to show from
the link state, both digests, and the pair the browser last dismissed.
Dismissals live in local storage for that exact pair of digests, so another page
build or daemon shows the notice again. Because a digest has no ordering and
nothing else in `GET /server` orders two builds (`protocol` is a constant and
`build` is a path label), the notice advises both actions (reloading the page
and updating Albedo on the computer) rather than guessing which side is older.
Do not compare `build` or capability numbers to guess.

This version check runs only on a paired page. Under `albedo web`, the gateway's
`CheckAPI` refuses a daemon with a different digest, so a mismatch there can
only come from a tab older than the gateway, and the gateway page has no
reconnect signal to recheck on.

Related tests live in
[`versions.test.mjs`](../web/scripts/tests/pairing/versions.test.mjs) (decision
model across connections, refusals, dismissals, and page builds),
[`iroh-transport.test.mjs`](../web/scripts/tests/pairing/iroh-transport.test.mjs)
(covering `other-version`), and the
[paired startup probe](../test/manual/paired-startup/probe.mjs) (driving both
states in a browser with fake bindings).

#### Grant decisions and tests

The daemon makes its pairing decisions in pure functions in
[`pairing.gleam`](../apps/albedo/src/albedo/http/iroh/pairing.gleam), covering
redeeming, revoking, renaming, turning pairing off, recording a connection,
changing addresses, and admitting a forwarded request. Each function takes the
grants, any waiting invitation, and clock readings as values. The iroh actor
reads the clocks, calls the functions, saves the returned state, and restarts
`albedo-iroh` when requested. One invitation admits one signer, though the same
signer can redeem it again unchanged. A different signer with the live code
receives `403 iroh_invitation_used`, while every other refusal returns
`403 iroh_invitation_forbidden` (the daemon checks the code first).
[`iroh_grants.gleam`](../apps/albedo/src/albedo/records/storage/iroh_grants.gleam)
owns the file format for saved grants.

Test these decisions with property and model tests in `gleam test`, and do not
add end-to-end scenarios for them:

- [`pairing_model_test`](../apps/albedo/test/albedo/lifecycle/pairing/pairing_model_test.gleam)
  replays generated pairing histories against a model, including wall-clock
  jumps, and checks each grant's pairing and last-connected times.
- [`pairing_configure_test`](../apps/albedo/test/albedo/lifecycle/pairing/pairing_configure_test.gleam)
  covers address changes, ETags, and restarts of `albedo-iroh`.
- [`iroh_routes_test`](../apps/albedo/test/albedo/http/iroh_routes_test.gleam)
  checks that a paired app reaches pairing management and never reaches
  `albedo-iroh` callbacks. Change this test together with `paired_route`.
- [`iroh_addresses_test`](../apps/albedo/test/albedo/http/iroh_addresses_test.gleam)
  fuzzes relay, web address, host, and name checks, and checks that an
  invitation's web address is refused before asking the pairing actor and that
  the handler measures relays exactly when a choice is due.
- The `pairing_addresses` contract
  ([`pairing_addresses_test.py`](../test/contract/pairing_addresses_test.py))
  checks that the CLI builds a link from every accepted web address and that the
  helper reads every accepted relay and candidate relay in the daemon's
  spelling.
- [`iroh_grants_test`](../apps/albedo/test/albedo/records/storage/iroh_grants_test.gleam)
  checks the `iroh-grants.json` codec.
- [`iroh_actor_test`](../apps/albedo/test/albedo/lifecycle/pairing/iroh_actor_test.gleam)
  drives the actor with a stand-in `albedo-iroh` to cover effects pure decisions
  cannot observe, such as a paired operation arriving after a revoke.

#### Trust boundary and browser probes

Copying Web Storage or JSON data cannot copy the private key, though code
running on the origin can ask Web Crypto to sign. Access to the browser profile,
the OS account, privileged browser extensions, and the integrity of the website
serving the client all belong to the trust boundary. Pairing requires Web Locks,
IndexedDB, and Web Crypto Ed25519 on a secure origin.

The [paired startup probe](../test/manual/paired-startup/probe.mjs) builds the
client with a fake pairing binding and drives headless Chrome with real site
storage and Web Locks. It verifies waiting-tab board isolation, the blocked
storage screen (including a link opened while blocked), stale-build reload
invitation preservation, missing workspace file reload and **try again**
recovery (on both page types), and isolation of ordinary pages when a popout
file is missing. Run it from the repository root in the Nix development shell
with `CHROME=$(command -v chrome-headless-shell)`. It needs no daemon or
network.

[`qr.test.mjs`](../web/scripts/tests/pairing/qr.test.mjs) checks what `qrCode`
draws for generated pairing links against the standard (smallest symbol size at
level M, quiet zone, finder and timing patterns, and valid format information).

Because no QR decoder is in the web dependencies, the
[QR probe](../test/manual/iroh-pairing/qr.mjs) decodes the rendered code with
`zbarimg` across desktop and phone widths and light and dark themes. It verifies
that each code decodes to its link, renders dark on a light tile with a quiet
zone, fits without horizontal scrolling, disappears when pairing is disabled,
and decodes cleanly across 40 generated links. Run the probe through the pairing
script (which owns the private daemon) using the same environment variables as
`probe.mjs`. It reads `zbarimg` from `PATH` or `ZBARIMG`, builds `zbar` from the
flake's nixpkgs when needed, and keeps screenshots in `ALBEDO_PAIRING_EVIDENCE`.

```sh
test/manual/iroh-pairing/run.sh test/manual/iroh-pairing/qr.mjs
```

The [pairing probe](../test/manual/iroh-pairing/run.sh) is the only test that
pairs a real browser. It starts a private snapshot daemon, a signed-in
`albedo web` gateway, and a static site serving `web/dist` with headers from
`web/dist/_headers`. [`probe.mjs`](../test/manual/iroh-pairing/probe.mjs) drives
the gateway's pairing settings and the static site in headless Chrome over the
real relay.

The probe verifies the paste box, recovery after an interrupted promotion,
refusal of a used invitation on a second browser, failure of copied Web Storage
and bad proofs, and non-extractability of the key.

It also exercises rename, disable and re-enable, reconnects after browser and
daemon restarts, pairing again while paired, and removal (checking that the
browser forgets its key and its old invitation fails). From the paired page, it
moves the relay and turns pairing off, checking that the page receives the
reply, follows the relay, and reconnects once re-enabled.

Its first invitation measures n0's four public relays for real and moves across
the other three so it passes regardless of which relay responds fastest, while
relay resets use a stand-in for `albedo-iroh nearest` returning a different
relay than a restored choice would give.

Run the probe from the repository root in the Nix development shell:

```sh
ALBEDO_CLI=/path/to/albedo ALBEDO_DAEMON=/path/to/albedo-daemon \
  ALBEDO_IROH_BIN="$(test/iroh-helper.sh)" \
  test/manual/iroh-pairing/run.sh
```

`ALBEDO_DAEMON` names a launcher from `test/snapshot-daemon.sh`. Build
`web/dist` first. The development shell supplies `playwright-core` via
`PLAYWRIGHT_MODULE` and `chrome-headless-shell`. Set `ALBEDO_BUILD` to the same
label for the CLI and daemon to avoid build-mismatch notices. On exit, the
script stops the daemon, gateway, and `albedo-iroh`, keeping screenshots in
`ALBEDO_PAIRING_EVIDENCE`.

## Gateway lifecycle

`albedo web install` installs a login service on Linux or macOS and waits for
the gateway to listen. The default service uses loopback on port 4317. The
install command accepts `--bind-url`, `--port`, repeatable `--allow`, and the
`--no-auth` override. See [`web.go`](../cli/internal/cli/web.go) and
[`web_background.go`](../cli/internal/cli/web_background.go).

Refreshing an active service restarts it in five cases:

- The bind URL changes.
- The port changes.
- The network selection or auth override changes.
- The running gateway comes from another build.
- The running gateway serves another web files directory than the refreshed
  definition selects.

`serviceWebDist` in [`web_lifecycle.go`](../cli/internal/cli/web_lifecycle.go)
selects that directory the same way the gateway does, and the post-restart check
compares the replacement's `web_dist` against it. Refreshing a stopped service
writes the definition for its next launch. A refresh from another shell keeps
saved `ALBEDO_WEB_DIST`, `ALBEDO_DAEMON`, and `ALBEDO_ROOT` values when that
shell gives no replacement. On macOS, stopping and starting the CLI service
reloads the plist. Stop a detached gateway before installing a service.

On Linux, retrying an install that left the unit disabled enables and starts it,
while an enabled unit that sits stopped stays stopped on a refresh. Before
controlling an existing CLI registration,
[Web service discovery](../cli/internal/platform/loginservice/web.go) checks for
systemd drop-ins and refuses any unsupported override.

It also verifies that the definition the manager loaded under the registration's
name belongs to this Albedo home. On Linux, the loaded `FragmentPath` must match
the unit file and its `Environment` must set this `ALBEDO_HOME`. On macOS, a
loaded job's plist path and `ALBEDO_HOME` must match. The CLI refuses another
home's or tool's definition under the same name before asking the manager to
stop, start, or refresh anything.

`albedo web status` and `albedo web status --json` inspect the service
registration, manager state, and live listener without starting a daemon.
`albedo web --stop` stops the gateway, and `albedo web uninstall` removes the
CLI registration. The older `--allow … --save` form still saves network choices,
while `--save` alone forgets them. Home Manager owns its own service definition
(read the
[Home Manager web service](../docs/home-manager.md#run-the-web-gateway-at-login)).

## Mesh machines on a gateway

A gateway page reads `GET /api/mesh/machines` at startup, on return to the page
and every 30 seconds while visible. The
[mesh store](../web/src/lib/pairing/mesh.svelte.ts) keeps each peer's last
session list when a read fails. It marks the peer offline and retries without
blocking the local list. Removing a peer from the index stops its list follow
and removes its rows. A failed index read does not remove a peer. A paired
browser instead reads `GET /api/server/mesh/machines` over its primary
connection. It stores the validated directory with its signer in IndexedDB.
Under the one-tab lock a saved route can connect before the primary wakes. Only
an authenticated connection opens the workspace. Each peer connection uses the
original signer and a separate iroh client. A refused peer retries; primary
revocation closes the clients and forgets the signer and directory. A relay move
for the primary does not reconfigure the other connections.

The [pairing actor](../apps/albedo/src/albedo/http/iroh/browser_access.gleam)
exports only local browser grants in `mesh/browser.json`. The
[controller](../python/runtime/services/mesh/browsers.py) accepts a fresh
announcement from a directly authenticated member and retains it for up to seven
days offline. A new announcement replaces that issuer's grant set. A revocation
of the machine removes the set. The actor checks the renewed 45-second
`mesh/visitors.json` lease and local revocations before admitting a visiting
signer. Imported signers are never exported. Loopback mesh tests do not start a
public browser companion.

The [transport](../web/src/lib/api/transport.ts) leaves local session ids
unchanged. A remote board entry, draft or pending send uses
`<machine id>~<session id>`. The machine id is the full endpoint key, not the
name in the picker. Session paths and [follows](../web/src/lib/api/stream.ts)
send the bare session id through `/api/mesh/homes/<machine id>/` on the
[gateway](../cli/internal/attach/meshgateway/gateway.go). For a route without a
session path, pass the machine to [`atHome`](../web/src/lib/api/client.ts).
Never change the page transport to select a peer. A retry must use the same
machine even when another machine has a session with the same id.

The [session search](../web/src/lib/sessions/session-search.svelte.ts) keeps one
page cursor per machine. The
[new session dialog](../web/src/lib/NewSession.svelte) selects a machine before
a folder. Switching machines starts the form again with that machine's folders,
profiles, models and personas. Its SSH host picker still selects a workspace
relative to that daemon.

[Peer chats](../web/src/lib/chat/Chat.svelte) support messages, attachments,
queue edits, side questions, shell commands, live output, model and effort
changes, pin and archive actions, export, extension choices, browser and
terminal streams, file review and artifact frames. An artifact on a different
home uses the paired sandbox bridge, including when opened through a gateway.
Requests for global settings, editor sign-in, `/stats` and `/wrapped` still
belong on the computer's own web client. Peer actions never fall back to a local
ID.

### Reading an offline member

The [mesh store](../web/src/lib/pairing/mesh.svelte.ts) queries reachable
replica holders when a member is unreachable. It selects the freshest copy for
each owner and session. Refused access and a missing session do not count as a
network outage. Changing the primary pairing invalidates the selection.
[SessionChat](../web/src/lib/pairing/SessionChat.svelte) keeps an existing
conversation inert while showing the
[saved transcript](../web/src/lib/pairing/SavedChat.svelte). It does not mount a
live composer for a session first opened offline. Returning to live mode does
not resubmit a draft. The [replica reader](../web/src/lib/pairing/replicas.ts)
checks the owner, session, sync time and high-water mark on page reads. It
downloads saved artifact files without executing them. See
[offline copies](../docs/mesh.md#read-an-offline-copy).

## Session navigation

On phones, [the session picker](../web/src/lib/SessionPicker.svelte) opens the
chosen chat and dismisses the drawer even when that chat is already visible.
[Phone history](../web/src/lib/ui/layout.svelte.ts) adds an entry when the
selection changes. On desktop, [the app palette](../web/src/App.svelte) displays
a chosen session in full screen when a full-screen chat is already open.

[The session store](../web/src/lib/sessions/sessions.svelte.ts) looks up records
that lie outside the session list when a chat opens. If the client learns about
the session while that lookup is pending, the open uses the record the client
already holds.

## Session filters

A session query in the sidebar, app palette, or phone picker can include filter
tokens (`is:worktree`, `is:pinned`, `is:archived`, `is:children`, or `is:empty`,
each negated with a leading `-`, plus `wt` as shorthand for `worktree`).
[`parseQuery`](../web/src/lib/api/session-filter.ts) extracts those tokens and
passes the remaining text to the daemon, so results are not limited to sessions
already in the list. Search text matches a display name, an ID prefix, or the
last segment of the working directory. Text of three or more characters also
matches literally, ignoring case, inside a transcript row.

A session found only by its transcript carries `search_match`, an excerpt that
the sidebar and phone picker draw with
[`SearchMatch`](../web/src/lib/SearchMatch.svelte) under its name. The phone
picker ranks names itself, so
[`withTranscriptMatches`](../web/src/lib/sessions/search-match.ts) adds those
sessions after the ranked ones. The app palette does the same after `@`, with
the excerpt as the detail. In its mixed list they come after the commands, so
Enter still runs a typed command.

[`FilterMenu`](../web/src/lib/FilterMenu.svelte) opens a dropdown from the
funnel at the end of each search field, opening upward in the phone picker.
[`FilterChips`](../web/src/lib/FilterChips.svelte) displays active tokens
separately from search text, and clicking a chip flips a default or clears an
override. [`FilterSuggest`](../web/src/lib/FilterSuggest.svelte) offers token
completions. The tokens map to the daemon's `worktree`, `pinned`, `archived`,
`children`, and `empty` list parameters (see
[HTTP sessions](../docs/http-sessions.md)).

The `sessionFilter` browser preference holds default tokens
(`-is:children -is:empty` unless changed, and the old `-is:worktree` and
`-is:worktree -is:empty` defaults read as the new one).
[The session store](../web/src/lib/sessions/sessions.svelte.ts) lists under them
while the search box is empty, and when the default only excludes worktrees,
children, or empty sessions, it also adds the pinned sessions it would drop so a
pin never disappears. Typing search text or `is:children` drops the saved
defaults and filters only by the tokens in the box so a browse default never
hides a search result. A typed token still replaces the default for its field
when the box is empty, and chips show only what currently applies.

When that filter differs from the default or the query contains text,
[`SessionSearch`](../web/src/lib/sessions/session-search.svelte.ts) requests
results from the daemon with `search` set. It fetches fifty at a time, and the
sidebar and phone picker request the next page as their end scrolls into view.
While a changed query settles, the previous rows stay on screen and their
excerpts mark the query they answer. The phone picker drops an older transcript
match whose excerpt lacks the new text. A failed read shows an error with a
retry, and a failed later page keeps the rows before it. Otherwise the shared
list serves the query. Do not filter a list in the client by any field omitted
from the summary, because the list holds only the newest sessions.

[New session](../web/src/lib/NewSession.svelte) uses only the saved worktree
token when requesting [recent workspaces](workspaces.md#browsing), and does not
filter directories you browse or paths you enter.

New session and [`ModelChoice`](../web/src/lib/ModelChoice.svelte) list the
profiles and their default models at once, then add each profile's models as its
provider answers, naming those still on their way. An unreachable endpoint takes
[seconds to fail](models.md#model-lists), so never wait for every profile
together. A daemon with no profiles gets a line pointing to settings.
`eachCatalogue` in [`models.ts`](../web/src/lib/api/models.ts) owns the only
loop over `models`, and the [web lint](../web/scripts/lint.mjs) refuses another.

## Phones, tablets and foldables

[`layout.svelte.ts`](../web/src/lib/ui/layout.svelte.ts) picks the phone layout
for a window under 760px wide with a mouse, and on a touch screen for a phone
held upright (under 600px wide). A phone on its side, an opened foldable and a
tablet get the canvas, as a small desk. On a touch screen under 1024px wide the
session rail slides over the canvas from the toggle and closes when a session is
opened. The rail starts closed there, and that state is not saved, so a desk
keeps its own choice.

An opened foldable is split at its fold instead: a touch screen 600 to 1023px
wide and at least 600px tall whose shape is near square (aspect ratio 4/5 to
13/10), or any window spanning two side-by-side viewport segments. The rail
stays open as the first pane, as wide as the first screen where
`env(viewport-segment-width)` reports one and half the window otherwise, and a
session opened from it is docked as a full chat in the second pane, so no window
straddles the hinge. Closing that chat shows the canvas there again.

The phone's [session picker](../web/src/lib/SessionPicker.svelte) lists what
waits on you first, using [`triage.ts`](../web/src/lib/sessions/triage.ts) on
the session summaries alone: blocked chats, idle chats whose last answer ends in
a question (for three days), and unread replies. Working chats follow, each with
its current step, then the usual pins and recent list. A question has yes and no
buttons that open the chat and send that word through the composer's normal send
path, so the terms check and the pending state behave as if it were typed. The
answer is held in memory, not in the history entry, so back and forward never
resend it. In an open phone chat whose last message asks something, yes and no
chips sit above the composer while it is not focused. The drawer handle shows a
dot when another chat waits on you.

On any coarse pointer, the rail shows the same needs-you cards (through the
shared [`Ask.svelte`](../web/src/lib/Ask.svelte)) above its pinned and recent
lists while it is not being filtered, and those sessions leave the lists below.
A quick reply from either list opens the intended chat with the selected
assistant message ID. [Chat](../web/src/lib/chat/Chat.svelte) checks the loaded
transcript and fetches current session state before sending. The session actor
checks the observed answer again when it admits the input. The browser discards
the reply on navigation or a failed history load, and reports when an
intervening turn or a failed state check prevents sending. A terms confirmation
checks again before sending. Canvas and docked chats on a coarse pointer show
the same yes and no chips above the composer.

[`keyboard.ts`](../web/src/lib/ui/keyboard.ts) decides whether there are keys to
press: at once for a mouse or trackpad (`any-hover: hover` or
`any-pointer: fine`), or for a keyboard alone once a key is pressed outside a
text field. Touch input clears that signal. Until then `<html>` carries
`data-touch`, and the top bar, rail and empty board hide keyboard hints while
the canvas bar lists drag, pinch and double-tap instead of keys. The empty board
says double-tap or double-click by the pointer alone. Coarse pointers get larger
rail rows, filter and empty-board buttons, and larger top-bar buttons unless the
screen is under 500px tall.

## Streams and artifacts

### Palette deletion and stream batches

The desktop palette lists artifacts by title, and choosing a result in its
delete menu opens a [confirmation dialog](../web/src/lib/DeleteArtifact.svelte).
Deletion removes every version. If the request fails, the dialog can refresh the
list so the user can check whether the artifact still exists.

[`stream.ts`](../web/src/lib/api/stream.ts) validates batches for session and
collection follows, which travel on one event socket. A session reset applies
its snapshot before any events that follow it in the batch. The client ignores
event types it does not consume and still advances the session cursor after
handling the batch.

Each WebSocket attachment has its own key. On resume, the browser keeps the last
consumed cursor and ignores frames for the stopped attachment, including its end
acknowledgement. Terminal failure batches leave that cursor intact. A socket
that closes, including one that never opened, reconnects with capped backoff
while any follow is active. The client has no other transport.

### Artifact frames and inline displays

The client renders artifacts using a different path for each transport. The page
from `albedo web` loads artifacts from a separate `/frame/` path in
[`Server.ServeHTTP`](../cli/internal/webui/server.go), which sends sandbox
headers and forwards artifact requests apart from authenticated `/api` requests.
A paired browser frames `/artifact-frame/` instead and answers its requests over
the paired connection. Read
[Artifacts](../extensions/artifacts/README.md#serving-and-isolation) for both
paths and the limits of the paired path.

[`DisplayView.svelte`](../web/src/lib/views/DisplayView.svelte),
[`DisplayNode.svelte`](../web/src/lib/nodes/DisplayNode.svelte), and
[`display.ts`](../web/src/lib/transcript/display.ts) render `display` trace
activities from `display(content, title=, description=)` as unified diffs,
highlighted code, or Markdown. When a live turn produces one, the client opens a
window on the canvas or in the zen desk or phone dock (`Transcript.displayed`,
`Board.displayShown`).

### Markdown rendering

[`markdown.ts`](../web/src/lib/ui/markdown.ts) renders Markdown with Words
(`@pierre/words`), a WebAssembly parser requiring `'wasm-unsafe-eval'` in
`appPolicy` ([`server.go`](../cli/internal/webui/server.go)). `markdownView`
patches the DOM as a streamed reply grows, keeping completed blocks intact and
reparsing only the open end. `growingOptions` and `preparer` read a growing
reply again only from its last line, blank line or finished fence line, so an
update costs what arrived rather than the length of the reply. Because Words
drops raw HTML, `prepareMarkdown` first escapes tag-shaped text outside code and
maths as `&lt;` so replies show `Vec<String>` or `<think>` as written. It also
converts `\(…\)` and `\[…\]` maths into the dollar delimiters Words reads.

Words draws maths as SVG itself, Mermaid diagrams go to Pele, and code blocks
naming a language go to Pierre's highlighter (`@pierre/highlights`), each loaded
with the first block that needs it. `vite.config.ts` stubs that highlighter only
for `@pierre/diffs`.

Links keep only web and mail addresses and open in a new tab, while images
become links instead of loading automatically. Because HTML hooks turn off
Words' fastest streaming path, a reply carries only the hooks its text needs,
and a streamed reply omits the scroll box for display maths until it ends. Do
not add raw-HTML options or hooks that pass text through unescaped.

## Unread chats

[`notifications.svelte.ts`](../web/src/lib/sessions/notifications.svelte.ts)
marks pinned sessions and chats on open boards unread when a turn ends, a
blocking reason changes, or agent mail arrives. One shared session-summary
stream covers roots and child agents, including chats on inactive boards.
Records for chats on all open boards load independently of their windows.
Initial loads do not mark old answers unread.

Dots appear beside chat titles and on their containing tabs and board tabs. A
rim light plays once unless the chat's board is visible or the chat is open
full-screen or on a phone. The browser window need not have keyboard focus.
Hidden chats in a visible board stay quiet too. Leaving the board does not
replay a skipped flash. Reduced-motion mode keeps the dots without the rim
light.

Selecting a chat in the focused browser window clears only that session.
Returning to the browser does not clear other chats. The browser title and
favicon count the same unread sessions. These cues need no system-notification
permission and reset on page reload.

### New text in a chat

A chat marks the first thing that arrived while nobody looked at it with a "new"
[`Separator`](../web/src/lib/ui/parts/Separator.svelte).
[`Chat.svelte`](../web/src/lib/chat/Chat.svelte) counts a chat as looked at
while its browser window has focus and the chat is on screen, so another browser
tab or window, a closed chat, a hidden pane tab and a board under the
full-screen chat all count as away. A chat beside the selected one is still
looked at. Scrolling up is not looking away: "see new messages" covers that.

[`seen.ts`](../web/src/lib/sessions/seen.ts) records how far each session was
shown: the last history position, and how much reply text, thinking and running
calls followed it. Text that was read while it streamed is therefore not new
once it commits, and a reply that grew is. Your own messages, sign-offs and
further steps on work already shown never start the new part. The place is kept
in memory and saved to `localStorage` when the reader looks away, so it survives
a closed chat or page for 30 days in that browser. Other browsers keep their
own.

A hidden page stops its stream and its history reads. On the way back the chat
waits for the stream and one history read before it counts what it shows as
seen. The line stays until the reader looks away again or sends a message. When
the last place read is further back than the loaded pages, the line appears once
the page holding it loads.

## Chat attachments

### Composer layout and file limits

The chat composer attaches images and other files from its picker, from paste,
and from a drop anywhere on the chat. [`main.ts`](../web/src/main.ts) stops a
file drop outside a chat from navigating the page. Images appear as tiles in the
editor. Tap a tile to open its preview and remove button. Tap the tile again or
press outside to close the preview. Other files appear as removable cards
showing their name and size.
[`Composer.svelte`](../web/src/lib/chat/Composer.svelte) and
[`Chat.svelte`](../web/src/lib/chat/Chat.svelte) own this presentation.

On phones, an empty unfocused composer shows one row with the message field, the
attachment button, and Send or Stop controls. Focusing the field expands it to
show model and reasoning controls, and drafts, attachments, pending reads,
notices, and edits keep it expanded. Moving focus into its toolbar or picker
keeps it expanded. A single tap opens a picker even with an empty draft. When
space is tight, [Chat tools](../web/src/lib/Fold.svelte) opens the same controls
without sending the draft. Desktop composers keep their existing layout unless
the browser preferences turn on both compact title bars and the compact
composer. In that mode, a window's composer rests the same way at any width
while keeping the context meter visible.

The composer uses the user-message bubble color instead of a persistent outline.
Controls inside a composer use text and icons without pill backgrounds,
including the view openers that compact title bars move there (which sit on
chips inside a title bar). Every composer keeps controls in the same positions,
with context, model, and view openers at the start of its row, and attachment,
pop-out, and Send at the end, whether resting or expanded. When slash-command or
skill completion narrows to a single suggestion, `Composer.svelte` expands its
description to wrap across lines instead of truncating it to one line.

[`attachments.ts`](../web/src/lib/chat/attachments.ts) reads files and checks
the browser limits in `attachmentProblem` (ten images, ten other files, and 20
MiB of decoded bytes for both kinds together). These limits keep a send inside
what the daemon accepts rather than acting as authorization. The daemon checks
its own bounds and can still reject a send (see
[input admission](../docs/http-sessions.md#input-admission-and-outcomes)).

[`Draft`](../web/src/lib/chat/drafts.ts) owns the attachments of an unsent
message by session so they survive board switches, reading files one at a time
and reporting the result even if the composer unmounts meanwhile.
`Draft.reading` and `Draft.problem` block Send while a read is pending or the
selection exceeds a limit, and the send handler checks again before clearing the
draft. Do not clear a draft before that check, and do not drop files to fit a
limit. Let the user remove or split them instead.

### Pending uploads and draft recovery

Moving a draft into a canvas note moves only its prose while leaving image tiles
and file cards in the chat. Attachment bytes live only in memory, and draft text
is saved to `localStorage` without `[Image #n]` markers, so a page reload loses
images and files while keeping other text as typed. Literal text resembling a
file label, such as `[File #1: notes.txt]`, stays in both the draft and the
message.

Generic files require a local workspace because the daemon saves them on its own
host and gives the model their path. For a remote-workspace session, the
composer accepts images and refuses other files, and the daemon rejects them
too.

[`Transcript`](../web/src/lib/transcript/transcript.svelte.ts) keeps a pending
send's payloads in memory, so a reload drops that copy, including any failed
send waiting for retry. Retry resends the same input ID with the same text and
attachments. `Transcript` uploads each image or clip as its own bytes through
`uploadMedia` before the message that names it, keeping one upload ID per
attachment so a retry repeats the same intent. A failed upload fails the send
just like a refused message (see [media uploads](media.md#raw-uploads)).

When a stop cancels queued sends, `Transcript.take` returns them and
`Draft.restore` appends their text and attachments to the draft. Because a
restored selection can exceed the limits, Send stays blocked until the user
removes enough items. A committed message displays file cards only from the
history entry's `files` metadata, never from its text, and images use the
entry's image references. Saved bytes can expire while the history remains (see
[saved pastes and uploads](kernel-state.md#saved-pastes-and-uploads) and the
[uploaded-file rules](contributing.md#handle-uploaded-files)).

### Transcript streaming, scrolling, and queues

The sessions a session started show in its transcript where they were started.
[`withStarted`](../web/src/lib/transcript/agentTree.ts) places them between
messages by creation time, and
[`StartedSessions.svelte`](../web/src/lib/chat/StartedSessions.svelte) draws a
row for each with its model and what it is doing. `watchStarted` in
[`agents.ts`](../web/src/lib/sessions/agents.ts) polls
`GET /sessions?started_by=` at the same pace as a family. The
[terminal client](tui.md#chat-and-events) follows the same placement and pace.

A session is closed out once it is closed, or archived with no turn in hand
(`stateOf`); a turn that ends only makes it idle. Its row is then struck
through. A reply links to a session as `[name](session:<id>)`, which
`markdown.ts` turns into an anchor without an address.
[`Markdown.svelte`](../web/src/lib/chat/Markdown.svelte) marks each link with
its session's state as that changes, and crosses off a list item once every
session it links to is closed out. The message itself never changes.

[`AgentsView.svelte`](../web/src/lib/views/AgentsView.svelte) is the overview of
everything one session started: its agents at any depth and the sessions of
their own that it, or a click, began. It fills an `agents` window on a board, an
undocked chip, and the phone's page.
[`overview.ts`](../web/src/lib/sessions/overview.ts) groups the rows into
working, idle and closed, searches them, and holds their order while the pointer
is inside. The artifacts come from one read of the artifact list, repeated when
a listed session starts or ends a turn.

While a reply streams, `Transcript` keeps live text or thinking visible until a
successful history read takes over. Because history can arrive ahead of the
stream notification, the first remaining live segment's history boundary
determines which durable replies the chat can already show. If the first history
read fails, a later successful poll can still open the transcript, using that
newest page's older cursor and clearing the load error.

In [the chat list](../web/src/lib/chat/Chat.svelte), the reader's current row
stays mounted while an older page changes the virtual range. When the reader
scrolls up, the chat uses that row's measured position to hold their place. A
row that grows or shrinks keeps the top edge as many pixels into it, so only the
rows after it move. When the thread's width changes and its text rewraps, the
edge stays the same fraction of the way through the row instead.
[`place.ts`](../web/src/lib/chat/place.ts) does that arithmetic and
[`place.test.mjs`](../web/scripts/tests/chat/place.test.mjs) checks both rules.
A trace header the reader opens or closes stays where it was clicked until they
scroll, even at the chat's end, which stops following the end. When a chat
remounts, it loads pages until it finds the saved row, mounts that row, and
returns to the saved fraction of its height.
[`ScrollPin`](../web/src/lib/chat/scroll-pin.ts) tracks bottom-following against
the last pinned scroll position so small upward steps accumulate and unpin
immediately instead of snapping back on layout or overscan measurement, while
composer or queue growth under a pinned thread keeps it at the end. A commit
that clamps `scrollTop` while rows redraw keeps following the end instead of
taking the clamp for an upward scroll.
[`scroll-pin.test.mjs`](../web/scripts/tests/chat/scroll-pin.test.mjs) tests
those transitions.

[`VirtualList`](../web/src/lib/chat/virtual.svelte.ts) owns the space taken by
undrawn rows, including padding above and below drawn rows and a margin above
any row following a gap. It computes that space from the rows in the DOM before
measuring them or reading the reader's position. The markup must not compute it,
because Svelte can add and drop rows a flush before updating kept rows, causing
scroll measurements to jump to the end.
[`virtual-list.test.mjs`](../web/scripts/tests/chat/virtual-list.test.mjs)
checks the `placeVirtualRows` placement invariant directly.

To a screen reader the chat list is a log named "messages", and each message is
an article named by its sender and time. The log is `aria-busy` while the
session runs, so a turn is read when it ends rather than word by word. It is
polite only while it follows the end; rows the virtual list draws as the reader
scrolls back are not news, so the log is quiet until the reader returns. The
list takes focus, so the arrow and page keys scroll it.

[`QueuePanel.svelte`](../web/src/lib/chat/QueuePanel.svelte) appears above the
composer while items wait in the session's [inbox](inbox.md). It lists pending
items in the order the session will read them and drops, reorders, or clears
them through the queue routes. `Transcript.queue` holds that list and reloads it
when the stream reports a queue change. A send held by the inbox leaves the
transcript's pending rows and appears only in the queue until committed. The
queue also shows why a turn cannot start.

### Mail from subagents

[`Chat.svelte`](../web/src/lib/chat/Chat.svelte) folds a letter from any agent
below this session to `received mail from <name>`, which opens to the letter.
Mail from a parent, a peer or another session stays open as a bubble, and so
does what a webhook or an outside channel sent. `agentBubbleRole` in
[`mailRole.ts`](../web/src/lib/chat/mailRole.ts) decides which a sender is. The
[terminal client](tui.md) folds the same way.

### Collapsed traces

With the collapse traces setting on, `group` in
[`transcript.svelte.ts`](../web/src/lib/transcript/transcript.svelte.ts) folds a
turn's thinking, tool calls and commentary rows into one work line. A row the
daemon labelled `final` stays out of the fold. An unlabelled row stays out while
it is the newest prose, so a streaming answer is visible. A turn that ended
without a `final` row, because its last prose went out beside its last tool
call, keeps that prose out of the fold too.
[`transcript.test.mjs`](../web/scripts/tests/transcript/transcript.test.mjs)
covers these cases.

[`WorkSteps.svelte`](../web/src/lib/chat/WorkSteps.svelte) leaves tool failures
off the work line so an earlier error cannot appear beside a later action.
Expand the line to see which call failed and open that call to read its output.

In an open trace, [`ToolStep.svelte`](../web/src/lib/chat/ToolStep.svelte) names
a Python cell by its intent, the title comment on its first line, beside an icon
for its main work. Opening it shows one row per kind of work, then the code
without that comment, then the output. A cell that opens with code has no
intent: its rows of work stand on the line and it opens to the code and output.
[`cellIntent`](../web/src/lib/transcript/actions.ts) tells the two apart. Before
the arguments are read it takes the daemon's title as the intent, so an untitled
cell can show its first line of code until then.
[`cellActions`](../web/src/lib/transcript/actions.ts) groups recorded activities
and file changes. It omits reads of files the same cell changed. The source call
list can help name an action but cannot establish that it ran. Without recorded
work the row keeps the tool name and summary.

### Image thumbnails, clips, and lightbox

[`WorkSteps.svelte`](../web/src/lib/chat/WorkSteps.svelte) renders images from
tool results, including `show_image`, using their history image references,
while audio and video clips in messages and tool results play in
[`Clips.svelte`](../web/src/lib/chat/Clips.svelte) (see
[audio and video input](media.md)). Both previews stay visible when tool details
collapse.

Message attachments and tool strips build thumbnail `src` and `srcset`
attributes through `thumbnailSource` in
[`transcript.svelte.ts`](../web/src/lib/transcript/transcript.svelte.ts). They
request `?edge=256` at 1x and `?edge=512` at 2x (served as lossy WebP) for
larger images, decoding asynchronously so Chrome caches thumbnail bitmaps
instead of full-resolution screenshots. Modified clicks and
[`ImageGallery.svelte`](../web/src/lib/chat/ImageGallery.svelte) keep the
original full-resolution image URL, and the gallery mounts only the active slide
and its immediate neighbors.

Selecting an uploaded image or tool preview opens the shared
[`ImageGallery.svelte`](../web/src/lib/chat/ImageGallery.svelte) full-screen
viewer, modelled on the Bluesky web client's lightbox, browsing either one
message's uploads or one tool-work stretch's images. Side buttons, Left and
Right arrow keys, and sideways drags page through the strip without wrapping.
Double-click, double-tap, pinch, or Ctrl-wheel zooms, and a zoomed image pans. A
vertical swipe, a click beside the image, Escape, or Close dismisses the viewer
and returns focus to the selected preview, while a tap toggles the controls.

The options menu opens the original image in a new tab, downloads it, or shares
or copies its link, and modified clicks keep the original image URL available in
a new tab. [`lightbox.ts`](../web/src/lib/chat/lightbox.ts) holds the gesture
and spring state as a DOM-free port of `@oomfware/lightbox`. Markdown image
syntax remains a link rather than an automatically loaded remote image.

## Context controls

[`ContextChip.svelte`](../web/src/lib/chat/ContextChip.svelte) owns the chat's
context popup and undocked context meter. Its strategy menu selects a
[compaction strategy](compaction.md) and independently toggles the notes layer
for that session without changing global defaults. Saving a context window keeps
the popup open. You can open the strategy menu during the save, but its choices
stay disabled until the save finishes and the choices are current. Changes made
during a turn queue until the session is idle, then save and reload its
extensions before any queued compaction. Its breakdown splits media into images,
audio, and video using the context summary's `media_tokens`
([context inspector](context.md#request-composition)).

The popup's **live output** menu chooses the session's
[live output pace](sessions.md#live-output-pace): **default** (named after the
global value it follows), **stream**, **capped** or **off**, each with its line
of explanation.
[`live-output.svelte.ts`](../web/src/lib/chat/live-output.svelte.ts) reads the
choice from the session configuration and saves it with `If-Match` at once, also
mid-turn, rather than queueing like the compaction controls. It reads again
whenever the session's `configuration_etag` changes, so `/live-output` or
another client's change shows. In the composer, `/live-output` answers with one
line naming the pace and whether it comes from the session or the settings.

## Reasoning controls

[`ModelPicker.svelte`](../web/src/lib/chat/ModelPicker.svelte) places the model
and reasoning controls beside the composer in canvas windows, focused chats, and
phone chats, while the title bar keeps view openers. The compact composer
preference moves a window's model and context controls up to its title bar
unless title bars are compact too, and a bar too narrow for its chips folds them
into its window menu. Undocked controls use the same selection and save path.
Bare monochrome provider marks reuse
[`ProviderIcon.svelte`](../web/src/lib/settings/ProviderIcon.svelte) and its
extension and endpoint mapping beside the selected model and picker group
headings.

On phones, the model picker opens a native modal sheet that follows the visual
viewport above the keyboard. Opening the sheet focuses its close button, and
search opens the keyboard only when tapped. Dialog and menu touches do not start
the phone composer's session-drawer gesture.

[`EffortBar.svelte`](../web/src/lib/EffortBar.svelte) opens a level menu
directly above its button. The menu floats outside a canvas window's clipping
and accounts for canvas zoom, while on phones it renders as a bottom sheet. The
actual default level carries its source annotation, choosing that row returns to
following the default, and unknown defaults stay unknown. Arrow keys move focus,
Enter selects, and Escape closes without saving. Model details contain the
profile-bypass action. A picked model also becomes
[the default for new sessions](models.md#reasoning-defaults) once the switch
applies. A picked level affects this session, while profile defaults live under
**settings**, **providers**, **advanced**.

During session creation, selecting a model advances to the task, and its
reasoning word opens the same menu. The pickers and the composer follow the
[display name rules](models.md#display-names), including the host profile for
models on an Albedo proxy. Both pickers build a `modelNameIndex` for each
provider list rather than scanning it once per row. The model names browser
preference selects IDs, lowercase names, or catalog names everywhere through
`modelName`, `effortName`, and `nameCase` in
[`modelEffort.ts`](../web/src/lib/ui/modelEffort.ts), with `shortModelId` in
[`format.ts`](../web/src/lib/ui/format.ts) for usage rows, agent cards, and the
yearly recap. Only IDs join the model and its level with a colon. IDs and
catalog names both remain searchable, and full IDs appear in model row tooltips.
When the model's provider extension reports tiers, the composer's model picker
draws a tier word and menu beside reasoning
([`TierBar.svelte`](../web/src/lib/chat/TierBar.svelte)) and reads them from
`GET /sessions/{id}/tier`. [Models](models.md#reasoning-defaults) owns persisted
choices and provider resolution.

## Editor MCP servers

[`EditorServersButton.svelte`](../web/src/lib/EditorServersButton.svelte) lists
the MCP servers an ACP session's editor supplied, read from `acp.mcp_servers` of
`GET /sessions/{id}` when the session's work stops and when the list opens. It
shows for an ACP session with at least one such server, in the chat's title bar,
a canvas window's chips and the phone's chat header, and counts the servers that
need a sign-in. Its list grows with its rows up to the room the window gives and
scrolls past that (`MenuButton`'s `grow`; other lists stop at 260 px).

Each row names the server, its kind and its origin (never its URL), then the
daemon's `availability.reason` word for word when the server is `unavailable` (a
refused credential, a stdio command that is not a file); `unknown` and `open`
add nothing. Below that is where its sign-in stands and the workspace it belongs
to, with home shown as `~`, with the issuer once known
([`editor-servers.ts`](../web/src/lib/runtime/editor-servers.ts)). Every HTTP
server whose `auth` is neither null nor `unavailable` offers **sign in** (**sign
in again** once signed in, and **sign out** while albedo keeps its record,
`auth.stored`); a server the editor gave an `Authorization` header has no `auth`
and offers neither, and one albedo does not sign in to here says why. Sign in
starts `PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}` through a `SignInFlow`
whose `begin` names the session and server, opens the authorization link, and
follows the login at `/auth/logins/{login_id}` as the settings card does for a
configured server. A login that ended as it started, as a refused client
registration does, shows why at once and opens nothing. The row shows its
progress with a link to open by hand and **cancel**. Sign out is
`DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in`, which ends the sign-in
of that workspace and URL for every session sharing them. A finished sign-in or
sign-out reads the list again.

`SignIns` in `editor-servers.ts` keeps the running sign-ins by server name and
origin. A refresh stops the sign-in of a server that left the list, changed
origin or stopped offering one; another session, or the session leaving ACP,
stops them all and clears the list, notices and errors; a sign-in left running
when the view unmounts is cancelled, closing the daemon's callback listener. See
[ACP](acp.md#mcp-overlays).

## Menus

[`Menu.svelte`](../web/src/lib/Menu.svelte) is the shared dropdown used for the
window menu, view openers' lists (through
[`MenuButton.svelte`](../web/src/lib/MenuButton.svelte)), the reasoning menu,
the compaction strategy menu, and the image viewer's options. It owns the pane,
row styling (`.item` buttons and links, or buttons directly inside a list item),
a row's trailing `.note`, closing on outside press or Escape, arrow-key
navigation, and returning focus to its button. Opening a menu focuses the pane
rather than a row so a click shows no focus ring unless an inner control already
took focus.

A list's pane stops at 260 px and scrolls; `grow` (through `MenuButton`) lifts
that cap for rows several lines tall, and the pane then takes the room its
clipping window gives. The `wide` mode gives a pane holding custom content
instead of rows, such as the desktop model picker's search, the same look
without fixed row sizing. Use `Menu.svelte` for any new dropdown instead of
styling another pane. The fold pane of a control row and the phone's model sheet
are not menus.

## Scrolling tiles

### Columns, focus, and board switching

On a tiled board, [the dock](../web/src/lib/board/dock.svelte.ts) uses the
outermost left and right edges of a column for insertion. The insertion line
moves a whole column with its width, or gives a window taken from a stack or
tabs its own column at its previous width. A half-tile preview still splits the
target.

[The layout tree](../web/src/lib/tiles/tree.ts) stores the widened row's span in
board-width units, and [BoardView](../web/src/lib/tiles/BoardView.svelte)
positions that row inside a clipped viewport without scrollbars or pan gestures.
Each open board preserves its strip offset across board switches.

Shift with wheel down or up
[focuses the next or previous column](../web/src/lib/board/focus.ts) starting
from the selection rather than the pointer. Selecting a fully visible window
leaves the view still, whereas selecting a window outside the viewport reveals
it by its hidden edge. Scrolling inside a chat or code view belongs to that
window rather than the board. Ctrl+Shift with wheel down or up
[steps through open boards](../web/src/lib/board/boards.svelte.ts), wrapping at
both ends.

[Column commands](../web/src/lib/tiles/columns.ts) follow niri's default
bindings: Alt+R and Alt+Shift+R cycle the selected column through the `PRESETS`
shares of the viewport, Alt+F toggles it to the full viewport width, and Alt+,
(comma), Alt+. (period), Alt+[, and Alt+] consume and expel windows. Alt+C and
Alt+Ctrl+C set the strip offset to centre the column, or the columns wholly in
view, kept between 0 and the strip's right end as the board view keeps it, so
the first and last columns stop at the edges. For Alt+, and Alt+., a column's
windows are the children of an unnamed stack or tabs block, and any other
column, including a section, counts as one window. Alt+[ and Alt+] move the
selected pane itself, even out of a side-by-side pair or a section. Each command
keeps every other column's pixel width and changes the row's span, as a resize
does, and wraps a root that is not yet a column row. Alt+Shift+F fills the board
with the selected pane. For a pane on a canvas, the board's or one nested in the
tiles, Alt+F does that instead and the other column keys do nothing. Held keys
do not repeat a column command. The
[board](../web/src/lib/board/board.svelte.ts) measures the viewport from the
`.layout` element and remembers a maximized column's earlier width in memory
only, keyed by its tile ID and written only when the change applies, so a reload
or an undo restores half the viewport instead. Alt with H, J, K, or L matches
the physical key, as the arrows do, for focus, move, and swap.

Width-only column changes call [`reflow`](../web/src/lib/tiles/reflow.ts)
themselves, because the board view slides windows only when the arrangement
changes. Column commands set the board's `glide` for the change they make, so
their windows and the strip's scroll slide at the slower `GLIDE` pace; the strip
reads it as the `--glide` CSS variable inside its reduced-motion rule, and it
clears two frames later, after the slides have started. A window that shrinks
animates its width or height down from its old size, since a clip cannot reveal
less than the new box. A `buffered` window type (a terminal, whose size goes to
its shell; see the board) shrinks its box only every `BUFFER_STEP` (100 ms)
while its clip and position move on every frame, so its process gets a few
resizes per slide instead of one per frame.

In a window's text field, [App.svelte](../web/src/App.svelte) still takes the
board's Alt chords that [`fieldChord`](../web/src/lib/tiles/chords.ts) allows:
off a Mac, Alt (without Ctrl, which is AltGr on Windows) with a key that still
reads as its plain character; on a Mac, only H, J, K, L, R, and F with their US
Alt characters, since every other US Alt character is something people write.
Alt with an arrow is never taken, so a field keeps its own word and line
movement. Composition, keys the field already handled (`defaultPrevented`),
selects and other non-text inputs, fields outside windows, terminals, and the
browser view keep their keys. Focus moved from a field carries typing into the
new window's field, or blurs.

The optional **Focus on hover** browser preference selects a tiled window when
the mouse moves into it without revealing its column. Clicking the same tile
still reveals it, editors keep typing focus, and moving the view under a
stationary pointer does not take selection back from the wheel.

### Resizing tiles and splits

[A Ctrl + right-button grab](../web/src/lib/board/resize-grab.ts) fixes the
edges from the initial press. [The web client](../web/src/main.ts) reserves
Ctrl + right-click throughout the app and popout documents even outside a board,
while an unmodified right-click keeps its menu.

[`planResize`](../web/src/lib/tiles/resize.ts) measures the outer column's width
and the nearest vertical split's height once at press time, before a left-edge
drag moves the camera:

- Horizontal grabs snap the column to half the viewport minus half a gutter, or
  align the moving edge with either visible board edge. A reachable board edge
  wins over a half-width stop within its release distance, and offscreen
  half-width stops are not offered. A left-edge drag offsets the view by the
  width change to keep the opposite edge still. The root row can be narrower
  than the viewport even with only one window.
- Vertical grabs resize stacked siblings to share the remaining height subject
  to their minimum sizes. Moving a horizontal divider can snap to the height of
  a visible divider in the branch immediately to its left or right, changing
  only the grabbed stack.

BoardView draws a labeled guide from the snap held by the resize planner. Both
axes measure against the visible board width at the start of the grab, engaging
within 1.2% of that width (up to 12 CSS pixels) and releasing past 2% (up to
20). The guides belong only to the drag preview and are never saved. Releasing
records one undo step in `Board.finishResize`, while Escape or lost pointer
capture discards the preview.

Plain drags on [a tiled split handle](../web/src/lib/tiles/SplitView.svelte) use
the same guides and snap distances. `planGutter` changes only the two shares
beside the handle while keeping their total, the strip width, and other shares
fixed. Either side can reach half-width, and stops that would squeeze a neighbor
below its minimum are omitted. Arrow keys on a focused separator nudge it
without snapping, and double-clicking evens the whole split.

For a menu that appears on a physical mouse click but not in a browser test, add
`?input-trace` to the app URL. The
[local readout](../web/src/lib/ui/menu-trace.ts) displays the loaded entry
bundle, delivered button and modifier events, and whether the page canceled the
menu without sending or storing the trace.

## Window zoom

A window's own zoom (triggered by Alt with the wheel or a pinch on a canvas, ⌥+,
⌥−, ⌥0, or the window menu) is stored as `zoom` in its board data from 50% to
200% in 5% steps, omitted at 100%. `clampWindowZoom` in
[`board.svelte.ts`](../web/src/lib/board/board.svelte.ts) rounds it on every
change and on load, while an active pinch preserves its unrounded zoom so small
steps accumulate instead of rounding away.

[`WindowFrame.svelte`](../web/src/lib/nodes/WindowFrame.svelte) lays a zoomed
body's view out at the body's size divided by the zoom and scales it up with a
CSS transform so lines wrap as they would at that size. Do not zoom a window
with CSS `zoom`, because in Chrome on macOS every zoom level retains a new set
of font instances (about 10 MB for each level a chat visits) and never frees
them. The body's `--window-zoom` and `board.zoomOf` expose the current draw
scale for views that undo the scale, such as a canvas that would otherwise blur.

The transform has three layout consequences for what a window holds:

- A `position: fixed` element inside it is positioned relative to the view
  rather than the page. Any pane that must extend outside the window goes in the
  top layer (a popover or modal dialog), such as `Menu.svelte`'s `float`, which
  draws at the page's scale instead of the window's.
- The wheel scrolls a zoomed window by the same CSS pixels as at 100%, which on
  screen moves `zoom` times as far, matching a zoomed canvas.
- Measure `getBoundingClientRect` divided by `offsetWidth`, as
  [`popover.ts`](../web/src/lib/ui/popover.ts) does, to determine the scale an
  element is drawn at.

## Personas

### Managing the persona catalog

Under **personas** in **settings**,
[`PersonasSettings.svelte`](../web/src/lib/settings/PersonasSettings.svelte)
creates, edits, duplicates, exports, and archives catalog entries. Edits send
body, include paths, metadata, and optional model and effort defaults to the
catalog without writing source files. Duplicates start as standalone copies of
the saved composed instructions so relative includes from an external import do
not break in the new scope.

Model defaults use the shared model and reasoning selector. Reasoning defaults
can stay unset, follow the profile, use the model default, or pick a supported
level through the capability-aware EffortBar, while unknown stored explicit
levels stay intact rather than being guessed. Save and archive send the ETag of
the inspected revision, and conflicts refresh the catalog while preserving the
error. The composed-instructions preview is read-only, with source includes
resolved by the service.

"Reload files..." scans the selected workspace and personal persona folders on
demand, reporting unchanged items, conflicts, and invalid files instead of
silently overwriting catalog revisions. Reload does not watch files or modify
existing sessions. The same Settings section can switch a selected idle session
to a discovered persona or clear it, leaving model and effort unchanged unless
"Apply available persona defaults" is checked.

Because that switch is an explicit configuration change, catalog edits and
reloads do not live-select a persona. The selector loads the full definition
before submitting a generic prompt value and separate assistant label, and
defaults map to ordinary explicit model and effort fields rather than a special
core persona option. Successful saves, imports, archives, and file reloads
refresh the session switcher's choices without discarding an in-progress
selection.

### Selecting personas in sessions

[`NewSession.svelte`](../web/src/lib/NewSession.svelte) offers persona selection
before model choice. Changing the workspace clears the selection and ignores
stale discovery replies, and model and effort controls stay disabled while
discovery is pending. A missing optional catalog preserves ordinary creation. A
persona's model can be selected even when its known profile omits that model
from the catalog, while explicit model and effort choices still override persona
defaults and confirming a model retains a manual effort choice.

Historical assistant entries preserve a non-default speaker name captured when
they were written. The history wire omits the ordinary `albedo` name, so clients
treat a missing name as `albedo` and apply the global assistant-name setting for
display rather than the session's current assistant label. Live output uses
`assistant_name` from the current session configuration. The pinned name also
labels the ordinary composer placeholder, while notes, moved, and locked states
keep their own placeholders. Application branding, session titles, roles, and
model display names remain separate (see
[persona contracts](../extensions/personas/README.md)).

## Settings

[Service availability](../web/src/lib/runtime/services.svelte.ts) follows the
connected daemon's global extension inventory. Chat controls, restored windows,
traces, and the artifact palette wait for the corresponding service before
polling. A session's tool preferences do not change which HTTP routes the daemon
serves. The page refreshes the inventory after global saves, on reconnect, when
the page becomes visible, and once a minute while visible for changes made by
other clients.

### Directory, appearance, and search

In **appearance**, **assistant name** sets the sender label above replies across
all web and terminal clients connected to the daemon. Press Enter or leave the
field to save, or clear it to restore `albedo`. **live output** below it sets
the `ui` group's default pace, with a line explaining each value.
[**Prometheus metrics**](../web/src/lib/settings/BrowserSettings.svelte) changes
what the shared daemon will do on restart, not a local browser option. Its
status shows the last startup result. See
[operator setup](../docs/daemon-lifecycle.md#prometheus-metrics). All three
fields save through
[`ui-settings.svelte.ts`](../web/src/lib/settings/ui-settings.svelte.ts), which
holds the group's one validator, so saving one does not make the other stale.
Only a rejected assistant name matching the current draft offers **retry name**.
Other errors offer **refresh**, which never submits an edit. A save fences older
reads. Settings invalidations received while the patch is outstanding share one
fresh read after the response, even if the save succeeded.

[`Settings.svelte`](../web/src/lib/Settings.svelte) owns the settings interface.
Each board has its own settings window; opening settings reveals the current
board's window instead of switching to another board's. The **extensions**
directory lists enabled services and extensions with declared fields. Choose an
entry to configure it, **manage extensions** to change which ones are enabled,
or **all settings** to search every declaration. The client builds
[settings panes](extensions.md#settings-panes) from the global inventory and
field declarations. Use the
[page heading](../web/src/lib/settings/SettingsHeading.svelte) to display them
with their scope, the
[settings pane](../web/src/lib/settings/SettingsPane.svelte) for vertical
spacing, [panels](../web/src/lib/settings/SettingsPanel.svelte) for related
controls, and the [empty state](../web/src/lib/settings/SettingsEmpty.svelte)
when a connection needs setup.

In **appearance**, theme and colour presets come first, followed by an
expandable **custom colours** section for individual colours and theme import or
export. **text** groups sizes and font families, while **layout** groups
controls by canvas and boards, sidebar, and chat windows.

[`prefs.svelte.ts`](../web/src/lib/ui/prefs.svelte.ts) keeps appearance in sync
once the workspace loads. Before that,
[`first-paint.ts`](../web/src/first-paint.ts) applies saved theme, colours, text
sizes, and font stacks so the pairing screens and startup error use them. The
Vite build bundles `first-paint.ts` into the inline script in
[`index.html`](../web/index.html) to run before first paint, and the content
security policies allow that script by hash.

`first-paint.ts` reads text sizes and font stacks using the workspace's pure
rules in [`type.ts`](../web/src/lib/ui/foundation/type.ts) and
[`fonts.ts`](../web/src/lib/ui/foundation/fonts.ts). Keep it limited to storage
reads and pure formatting modules, never importing boards, the API client, or
Svelte state. [`fonts.test.mjs`](../web/scripts/tests/ui/fonts.test.mjs)
verifies that it writes the same stacks as the workspace.

In [all settings](../web/src/lib/settings/ConfigurationSettings.svelte), expand
a category to edit its fields, or filter to view matching fields across
categories. Collapsing a category or filtering the form keeps pending edits, and
save and revert apply to all edits.

The [sidebar icons](../web/src/lib/settings/SettingsIcon.svelte) use Lucide, and
the extensions directory lists tools by name. Use the grouped sidebar in a wide
window or the section picker in a narrow window. Model accounts live under
**providers**, whereas service accounts live inside each tool under
**extensions**. Follow the
[client conventions](contributing.md#preserve-client-conventions) for settings
labels. Other settings pages include [ask](../extensions/ask/README.md),
[web search](../extensions/web_search/README.md),
[webhooks](../extensions/webhooks/README.md), and
[Discord](../extensions/discord/README.md). Their services enforce the
corresponding daemon-side rules, because a client view is not an authorization
boundary.

### Accounts, rotation, and sign-in

[`AccountsSettings.svelte`](../web/src/lib/settings/AccountsSettings.svelte)
displays provider accounts grouped by service (Claude, ChatGPT, and Gemini
first, then other sign-in services, then one API keys group). On first run, the
list offers every model sign-in the browser supports and the agents Albedo knows
(Antigravity and omp), then smaller choices for another ACP agent, an API key or
endpoint, and an MCP server. Service names and model blurbs live in `services`
in [`providers.ts`](../web/src/lib/settings/providers.ts). Profiles, setups,
endpoints, and protocols stay under **Advanced**, which reuses
[`ProviderCard.svelte`](../web/src/lib/settings/ProviderCard.svelte) and
[`ConnectProvider.svelte`](../web/src/lib/settings/ConnectProvider.svelte). Do
not show profile or provider wording outside **Advanced**.

**ACP agents** is a group of its own beside the services. It lists each setup an
[external agent](acp-client.md) runs, with its model and command, and edits or
removes it in place. Antigravity (`agy acp`, shown with the Gemini mark), omp
(`omp acp`) and **Other ACP agent** (`agentForms` in `providers.ts`) open the
same wizard on that option directly (`startOption` on `ConnectProvider`).
`knownAgents` is the forms that name a `flavor`, and the add buttons, the form's
**agent** choice and the names in the list all read it. An agent option replaces
the key step with
[`AgentForm.svelte`](../web/src/lib/settings/AgentForm.svelte). In the wizard
(`compact`) a known agent shows its command and one button, and the command,
kind of agent, environment and fallback wait behind a disclosure. Another agent
asks for its command first. Under **Advanced** a setup with an agent shows the
form in place of its accounts, key and endpoint.

**MCP servers**
([`McpServersSection.svelte`](../web/src/lib/settings/McpServersSection.svelte))
lists the configured servers in the same page through the store the MCP page
uses (`mcp.svelte.ts`), so both stay in step, and adds one with the same
[`McpServerForm.svelte`](../web/src/lib/settings/McpServerForm.svelte).

**continue** has the daemon [ask the agent](models.md#asking-the-agent) for its
models (`ConnectFlow.toModel` in
[`connect.svelte.ts`](../web/src/lib/settings/connect.svelte.ts)). The wizard
says the agent is being asked and reads the enquiry again every 700 ms. While
the agent waits for a sign-in it shows what the daemon says. An answer fills the
model step's list with the agent's models under the agent's names. An agent that
could not be asked puts the form back with the daemon's reason. **back**,
choosing another provider and closing the wizard each start a new attempt, which
gives a running enquiry up with `DELETE` and drops its late reply.
[`connect.test.mjs`](../web/scripts/tests/settings/connect.test.mjs) verifies
both.

[`providers.ts`](../web/src/lib/settings/providers.ts) also turns the form into
the [`agent` patch](settings.md#agent-launch-on-a-profile) and back: it splits
the command without a shell, reads `KEY=$VAR` as a reference, and clears a saved
variable the form no longer names. The patch names neither `mode` nor `models`,
so a save keeps what a person wrote of them by hand.
[`agent.test.mjs`](../web/scripts/tests/settings/agent.test.mjs) verifies those
rules.

Rotation is configured per service in the UI, while the daemon stores it per
profile. [`accounts.ts`](../web/src/lib/settings/accounts.ts) owns the mapping,
reading the order and mode from the service's lead profile (the default profile
when it belongs to that service, otherwise the first rotating profile, otherwise
the first profile).

Writing updates every following profile of the service in one settings patch
with the same `account_ids`, `rotation`, and a cleared `account_id`. Profiles
pinned with `account_id` and profiles using a key saved on themselves do not
follow. [`accounts.test.mjs`](../web/scripts/tests/settings/accounts.test.mjs)
verifies those rules, so keep the mapping logic in `accounts.ts` rather than in
the page.

Sign-ins run inline as a row inside their service's group through
[`SignInRow.svelte`](../web/src/lib/settings/SignInRow.svelte), sharing
[`SignInFlow`](../web/src/lib/settings/sign-in-flow.svelte.ts) with
`SignIn.svelte`. When a sign-in completes, the page reloads `/auth` and the
providers group because the daemon creates or joins the service's profiles (see
[authentication](auth.md)). Sign out never asks the page to repair profiles
first, and its confirmation states what happens next.
[`ToolSignIns.svelte`](../web/src/lib/settings/ToolSignIns.svelte) renders the
selected tool's service accounts (`kind: service`) alongside its settings, and a
saved account stays accessible even if its extension stops offering sign-in.

A limited account's row, and its row in a provider card, offers **clear** next
to its limit, which calls `DELETE /auth/accounts/{account_id}/limit` for a
provider that lifted the limit early ([limits](auth.md#rotation)). In a narrow
settings pane the status and its buttons move to a line of their own.

The [HTTP API behavior guide](../docs/http-api-design.md) defines the browser
client's ordering and recovery obligations, while
[OpenAPI](../docs/openapi.yaml) owns its wire shapes.

## One board in several browsers

[BoardSync](../web/src/lib/board/mesh.ts) checks the authenticated home index
while visible. It sends at most eight board requests per pass and keeps a
checkpoint for each board, scoped by mesh and serving machine. A paired page
keeps its boards under its signer ID. A legacy board has no signer, so the
person must select it for recovery. The
[wire format](../web/src/lib/board/wire.ts) qualifies session, artifact and
terminal IDs using the source machine. The receiver drops the prefix only for
its own IDs. A transferred PTY tile does not attach or start a process without
an explicit action.

[Board storage](../python/runtime/services/mesh/boards.py) checks the mesh,
machine and previous revision before writing. Peers pull changed records.
Separate logical clocks for the name and layout allow an independent rename and
move to converge. The higher clock wins within a field, breaking ties by machine
ID. Deletion leaves a tombstone. Each home stores up to 256 records including
tombstones, 512 KiB per value and 32 MiB in total. Unsent notes, active tabs and
camera positions stay local. Popouts pause the board's sync.

## One board in several tabs

Tabs of one browser with the same board open share one saved record.
`SharedBoard` in [`storage.ts`](../web/src/lib/board/storage.ts) keeps the board
as the tab last saved it or took it in. When another tab saves, and again before
each save of its own, the tab compares both with that copy and puts its own
changes on what is saved.

- A window goes only when a tab closed it. The record keeps the time of the last
  200 closings and note edits, so a window missing without one was unknown to
  the tab that saved, and stays. For a note closed in one tab and written in
  another, the later wins.
- A window one tab moved on a canvas stays moved. If two tabs moved the same
  window, the last to save wins. Two tabs that save before either has seen the
  other's save can lose one of their moves, but no window.
- When both rearranged tiles, the arrangement already saved wins and other
  windows are placed anew.
- Each tab keeps its own canvas views, selection and undo history. A window that
  did not change keeps its object, so what it shows does not load again.
- Nothing is taken in while a window is being carried.

The list of boards is not shared this way: the last tab to change it wins.

## Board parking and catalog cache

[Board titles](../web/src/lib/tiles/title.ts) read the
[session records](../web/src/lib/transcript/session-records.svelte.ts) directly.
The [session controller](../web/src/lib/sessions/sessions.svelte.ts) updates
those records and observes chats on open boards. Keep the controller out of the
title formatter's imports so a [pop-out](../web/src/lib/board/popouts.svelte.ts)
can load the board class before the
[board collection](../web/src/lib/board/boards.svelte.ts) restores saved boards
or creates the first one.

[`hosts.ts`](../web/src/lib/tiles/hosts.ts) keeps up to `prefs.keptBoards`
recently visited open boards (1-6, defaulting to 3 for the active board plus two
parked boards, configured under **layout** in **settings**) parked in an
off-screen `#parking` container (`visibility: hidden`, `contain: strict`) across
board switches instead of unmounting them. Chats, scroll offsets, iframes, and
WebGL terminals survive board switches and reattach with `moveBefore`. Closing a
window, closing a board tab, or deleting a board drops them so `#collect`
unmounts them on the next frame.

The board being left must be parked before Svelte unmounts it. The setter of
`boards.active` calls `hosts.shelter(id, false)` first because Svelte removes
the board view and all its slots from the page in a single flush, and Chrome
resets a detached scroller to the top before `release` could park it. Passing
`back` as `false` keeps those windows parked instead of returning them to slots
about to unmount.

Each parked host also sets its own `visibility: hidden` and clears it after
moving back into a slot so Chrome does not preserve `#parking`'s inherited
`visibility: hidden`. A slotted window reads its owning board via
`windowBoard()` in [`boards.svelte.ts`](../web/src/lib/board/boards.svelte.ts)
(`BOARD_CONTEXT` from
[`WindowSlot.svelte`](../web/src/lib/tiles/WindowSlot.svelte)) rather than
`boards.board`, keeping parked windows isolated from the active board.

`profiles()` and `models()` in [`models.ts`](../web/src/lib/api/models.ts)
coalesce concurrent calls and keep a 10 s cache cleared on `providers` ETag
updates and `/settings`, `/auth`, or `/reload` writes.
[`ModelChoice.svelte`](../web/src/lib/ModelChoice.svelte) seeds from
`peekProfiles` and `peekModels` so the model picker renders cached rows on its
first frame without a spinner.

## Stats and wrapped

[`StatsView.svelte`](../web/src/lib/views/StatsView.svelte) draws `GET /stats`
for a calendar year of the page's clock or all time. It opens as a `stats`
window on the board, or in the phone's [sheet](../web/src/lib/ViewSheet.svelte),
from the palette or `/stats` in a composer. Usage by day and provider limits
stay in the usage window. While the report's `progress` is set, the daemon is
still gathering older history and the totals are partial: a line under the
heading says "still gathering older history · 63%", and the view reads again
every 3 seconds until `progress` is null.

[`WrappedView.svelte`](../web/src/lib/views/WrappedView.svelte) tells one year's
`GET /wrapped` as a [story](../web/src/lib/ui/parts/Story.svelte) of cards. The
daemon returns facts only. The cards' words, jokes and kaomoji live in
[`recap.ts`](../web/src/lib/usage/recap.ts), which leaves out a card whose fact
is zero. The story ends on the finale and a last card asking about a mascot, and
both keep a way to the stats.

`recap.ts` also names the year, by the same rules as the terminal:

- One chronotype from the hours typed in, first match wins: the lighthouse, the
  3am philosopher, the night owl, the early bird, the sunbeam.
- At most one rhythm badge, only over 14 active days: the weekend warrior, the
  sprinter or the steady stream.
- The conductor badge, for at least one subagent per session the person started.

The chronotype card, the finale, the share picture and the stats page show them.
The finale and the mascot card offer a screenshot: a
[share card](../web/src/lib/ui/parts/ShareCard.svelte), 1200 by 675 and drawn on
a canvas in the page's own colours by
[`share-card.ts`](../web/src/lib/ui/parts/share-card.ts), which saves as a PNG
and copies with its words where the browser allows. Nothing leaves the browser.

[`wrapped.svelte.ts`](../web/src/lib/usage/wrapped.svelte.ts) owns when it
opens:

- Once per page load, from 1 December of the client's clock and only when the
  daemon reports the `stats` capability, the page reads this year's wrapped. It
  does not ask earlier, because the first read of a year starts the daemon's
  count.
- When the year is `available`, not `seen` and has a `report` (`ready`, or
  `computing` again with the previous snapshot), the story opens over the page
  in [`WrappedOverlay.svelte`](../web/src/lib/WrappedOverlay.svelte), as long as
  nobody has pressed a key or clicked since the page loaded. After a key press
  or click, a toast ("your 2026 wrapped is ready ✧") offers it instead.
- When it is `computing` with no `report`, an untouched page opens the overlay
  at once on a loading card: "gathering your 2026…", a
  [progress bar](../web/src/lib/ui/parts/ProgressBar.svelte) from `progress`,
  the phase in words ("reading older history for the hourly counts" while
  `gathering`, "counting kaomoji in 2026’s messages" while `counting`) and a
  skip button that Esc also presses. The card asks every 2 seconds and rolls
  into the story when the year is ready. With the overlay closed, the page asks
  every 10 seconds and offers the counted year in the toast, so skipping the
  card leads there. `offerStep` in `recap.ts` holds the decision.
- The story records the year as seen when its first card shows
  (`PUT /wrapped/{year}/seen`), so the terminal and other pages stop offering
  it.

`/wrapped [year]` and the palette replay a year at any time. `/stats` and
`/wrapped` are client commands in
[`commands.ts`](../web/src/lib/runtime/commands.ts) that never reach the
session. With reduced motion, the story's cards fade without moving, numbers
appear without counting, the confetti stays away and the loading card's bar
steps instead of easing.

## Motion and streaming costs

A busy session's face, [`LiveFace.svelte`](../web/src/lib/LiveFace.svelte),
steps on one shared clock in
[`live.svelte.ts`](../web/src/lib/transcript/live.svelte.ts). Every frame of its
animation sits laid out in one grid cell, and a tick only moves the colour to
the next one. Changing the face's text instead lays out the whole page and makes
Chrome hit-test it again for hover, while toggling visibility skips layout but
rebuilds compositor layers. Either alternative costs a frame of main-thread work
twice a second for every streaming session in the rail, even with a dedicated
compositing layer.

The `animateFaces` browser preference ("animate session faces") and
`prefers-reduced-motion: reduce` hold every face on its first frame and stop the
clock. Offscreen faces and hidden tabs pause the clock too. A screen reader
hears the face as an image named for its mood, never its frames.

The `blinkCursor` preference ("blink terminal cursor") controls xterm's
`cursorBlink` option in [`PtyView.svelte`](../web/src/lib/views/PtyView.svelte),
read when a terminal opens.

Do not put a descendant `:has()` on an element that holds a chat. Chrome matches
it again for every node a streamed reply adds, over the whole subtree:
`.window-slot:has([aria-expanded='true'])` once kept the main thread saturated
while a 200 KB code reply streamed.
[`WindowSlot.svelte`](../web/src/lib/tiles/WindowSlot.svelte) lifts a window
with an open menu from a `MutationObserver` on `aria-expanded` instead.

A chat following the end of a running turn hides an overlay scrollbar that would
otherwise fade in and out on every streamed update.
[`scrollbars.ts`](../web/src/lib/ui/scrollbars.ts) distinguishes overlay
scrollbars from gutter scrollbars (such as Chrome draws on Linux and Windows),
keeping gutter scrollbars visible so hiding them does not reflow the chat at the
start and end of each turn.

## Terminals

The browser's terminal views attach over the WebSocket route in
[`http_terminals.gleam`](../apps/albedo/src/albedo/http/connections/http_terminals.gleam).
The socket attaches from its first message rather than Mist's `on_init`, because
Mist closes any socket whose `on_init` takes over 500 ms and a loaded host can
take longer than that to launch a PTY helper.

The
[terminal manager](../apps/albedo/src/albedo/records/commands/terminals.gleam)
is a single registered process mapping terminal IDs to workers and allowing at
most 32 terminals. Each worker owns a `python/albedo_pty.py` port, keeps the
last 256 KiB of output for reattachment, and serves attach, resize, input,
signal, and stop before PTY output.

[PtyClient](../web/src/lib/runtime/terminals.svelte.ts) opts into
[output receipts](../docs/http-api-design.md#terminal-output-receipts) when the
daemon advertises them. [PtyView](../web/src/lib/views/PtyView.svelte) returns
credit from xterm's write callback, not on socket arrival. The worker stops
sending to a viewer when a frame fills its
[output window](../apps/albedo/src/albedo/records/commands/terminals/flow.gleam).
The window starts at 160 KiB. Every 64 KiB of reported progress after the first
positive receipt, it adjusts to 220 ms of throughput, clamped to 160 through 768
KiB. If all viewers have opted in and are behind, the worker stops taking port
frames. This withholds the helper's credit without blocking input, signals or
new attachments. After 30 seconds without a control or timer event in this state
it disconnects the stalled viewers and resumes draining the shell. A faster
viewer can keep the PTY running while another falls behind.

The [PTY helper](../python/albedo_pty.py) sends reads under 512 bytes
immediately. For a read of 512 bytes to just under 4 KiB it collects more output
in the same frame up to 4 KiB, with a single 0.5 ms deadline. A larger read
still goes out as one frame. The worker grants two frames of credit so the
helper can fill one while the worker forwards the other. The helper drains the
PTY before reporting a natural exit.

A watcher that falls behind has at most 64 KiB of output buffered alongside a
marker for skipped bytes. An unwatched terminal stops after 30 minutes, or 5
minutes once its shell exits. Keep terminal policy in the Gleam module and open
the port through
[`albedo_ports`](../packages/albedo_ports/src/albedo_ports.gleam).

An attach with `restart=true` stops the terminal's worker and starts a new
shell. [`PtyClient`](../web/src/lib/runtime/terminals.svelte.ts) sends it for
one attach only, after an explicit restart while disconnected. Its `reconnect`
attaches to the same shell (used by the error banner's retry), and automatic
reconnects after a dropped socket never replace the shell. Do not keep `restart`
in options that later attaches reuse.

[`PtyView.svelte`](../web/src/lib/views/PtyView.svelte) draws with xterm's WebGL
renderer using a 600 ms blink timer, whereas the DOM renderer's CSS blink
animation keeps a focused page drawing at 60 frames per second. Because Chrome
keeps 16 WebGL contexts per page and evicts the oldest when creating another,
`onContextLoss` disposes the addon so the terminal falls back to the DOM
renderer while keeping its buffer. A browser without WebGL2 starts on the DOM
renderer. Each WebGL terminal holds its own glyph atlas and canvas, so many open
terminals use more memory than on the DOM renderer.

Both the desk and the board use
[PtyView.svelte](../web/src/lib/views/PtyView.svelte) for local echo.
[TerminalEcho](../web/src/lib/runtime/xterm/echo.ts) measures the delay from
input to the matching parsed cells, including a shell reached through SSH. Above
30 ms of smoothed delay it previews printable ASCII and backspace on the current
line. At 20 ms or less it stops. The dotted underline marks pending text. Only
the shell writes to the terminal buffer. Do not send predictions as input or
replay them on reconnect.

A run starts at an empty cell and waits for a matching, unmasked echo before
displaying any prediction. Bracketed paste mode must be on, mouse tracking off
and the normal screen at the live end. These are heuristics, not a password-mode
signal. Enter, paste sequences, cursor keys, a different echo, a line feed,
scroll, resize, loss of focus or disconnect discard the run. An unanswered key
expires after 1.2 seconds. After five idle seconds the next key needs
confirmation again.

Because a canvas scaled with its window turns into a stretched bitmap, a
board-mounted terminal undoes its window's `zoomOf`. Its box is `zoom` times
larger and scaled back down, and its font is `zoom` times bigger, so text
renders at screen resolution and pointer events land on the right cells when
xterm divides pointer offsets by its unscaled cell size.

The font size updates 150 ms after zoom stops changing so a pinch stretches the
old bitmap during the gesture and rebuilds the glyph atlas once. This relies on
scaling the window's body with a CSS transform, because a CSS-zoomed ancestor
alters the device-pixel size xterm reads and blurs the text.

A bitmap positioned on a fractional pixel is also sampled between pixels and
blurs, and canvas pan and zoom place windows at arbitrary positions. To fix
alignment, 150 ms after a pointer, key, wheel, or resize event, or a canvas view
change, the terminal nudges its box by under a device pixel to start its canvas
on the pixel grid. Because the window's zoom and the terminal's inverse scale
multiply to nearly 1 at most zoom steps, Chrome would smooth it as a scaled
bitmap, so when zoom is idle the canvas sets `image-rendering: pixelated`, while
an active pinch stays smooth.

## Browser view

A browser window shows the browser the session's kernel registered with the
[browser extension](../extensions/browser), drawn as frames and driven by the
person's pointer, keys and toolbar. One view serves the canvas window
([`BrowserNode.svelte`](../web/src/lib/nodes/BrowserNode.svelte)) and the tab
the focused chat opens on its desk
([`BrowserView.svelte`](../web/src/lib/views/BrowserView.svelte),
[`FocusChat.svelte`](../web/src/lib/FocusChat.svelte)).

[`listBrowsers`](../web/src/lib/api/extensions.ts) reads
`GET /api/extensions/browser/sessions/{session_id}`. The reply names each
browser's `id`, `owned` and `registered_at`, never its endpoint. A window with
no browser to show reads that list again every 2 seconds. It asks only while it
is on screen: a hidden tab and a parked board do not poll. The newest
registration is shown unless the window names another one. The window itself has
no browser or tab picker.

[`BrowsersButton.svelte`](../web/src/lib/BrowsersButton.svelte) chooses before a
window opens. It sits in the session's title bar and the chat composer, shows
only while the session holds a browser, and opens a list like the jobs button's.
Each time the list opens it reads `listBrowsers`, then asks every browser for
its tabs with `probeTabs` in
[`browsers.svelte.ts`](../web/src/lib/runtime/browsers.svelte.ts): a view socket
held only until its `ready` message, or 4 seconds. A row picks a browser and
tab, or a browser alone when it lists no tabs, and opens the browser window on
it.

[`BrowserClient`](../web/src/lib/runtime/browsers.svelte.ts) connects one socket
per shown browser to `/api/extensions/browser/view/{session_id}/{browser_id}`.
The daemon forwards what the client sends verbatim, so send only the commands
[`browsers.svelte.ts`](../web/src/lib/runtime/browsers.svelte.ts) declares. Do
not add arbitrary DevTools commands here. A socket that drops is tried again
five times, from half a second doubling to eight: about fifteen seconds
together. That covers a daemon restart or a proxy hiccup. After the last try the
view says the browser is not reachable and offers to look again. A `closed`
message means the browser itself is gone: the window drops that browser, says
why, and looks for another.

A binary frame is a 4-byte big-endian metadata length, that many bytes of JSON,
then a JPEG. `decodeFrame` in
[`browser-view.ts`](../web/src/lib/runtime/browser-view.ts) reads it and rejects
a frame whose metadata is short, malformed or has no size.
[`BrowserView.svelte`](../web/src/lib/views/BrowserView.svelte) decodes each
JPEG with `createImageBitmap`, keeps the newest one, and draws it letterboxed
into the canvas at the screen's device pixel ratio. It acknowledges a frame
after drawing it, and acknowledges a frame it drops rather than leaving the
helper holding its one frame in flight.

A frame's metadata carries the page's own CSS pixels. The view maps a pointer
through the letterbox with `pagePoint`, so clicks and wheel deltas land where
the page expects them in agent coordinates, and points outside the frame come
back on the page's edge. The view asks the browser to draw at its own size with
`resize`, debounced until the size holds. That changes only the screencast: the
page's viewport never moves, so the agent's coordinates stay valid while a
person watches. Movement is sent once a frame.

A key press with Ctrl or Meta is left to the browser, so the page never takes
the app's own chords. Every other key press on a focused canvas is prevented and
stopped there, so no board shortcut fires and nothing is typed twice. A paste
becomes one text command.

The lock is a client-side choice. A locked window sends nothing at all: no
mouse, wheel, key or text command, no navigation, history or reload. Its cursor
stays an arrow, its address field is read-only and its navigation buttons are
off. It is not a permission boundary. The agent keeps driving the page, and the
daemon authorizes the route, not the lock.

The board keeps one browser window per session, opened by `Board.openBrowser`,
and stores `browserId`, `targetId` and `locked` in the window's data so a reload
puts the window back as it was (`Board.setBrowserWindow`). Asking again brings
the same window forward and moves it to the browser and tab picked from the
list. The view switches to `targetId` once per connection, when the browser
lists that tab and the window is unlocked, so the agent or the person can move
on from it. Null `browserId` follows the newest registration.

`browser-view.test.mjs` in [`web/scripts`](../web/scripts) checks the frame
header, the letterbox mapping, the modifier bits, printable text, and which
registration a window picks. Run it with the other client checks:
`node --test web/scripts/*.test.mjs`.

## Moving a session

`/cd` to another host's folder opens the
[question dialog](../web/src/lib/chat/CdDialog.svelte). Its state lives in
[`cd.svelte.ts`](../web/src/lib/chat/move/cd.svelte.ts), mirroring the
[terminal's question box](tui.md#moving-a-session). It calls the daemon's
preflight, then starts and follows the move. Once the target is live, the
checklist shows the target's notes (the move's `lost` list) under "notes from
_host_" in a list that scrolls on its own, before the user finishes.

A target that cannot take this daemon's data refuses during preflight or
staging. `refusal` translates `transfer_target_older`,
`transfer_extension_unavailable`, and `transfer_unsupported` into the terminal's
wording, asking only an older target to update Albedo. The target's own message
naming what it lacks appears below in smaller monospace text for debugging,
while other refusals display their reason directly. See
[moves between versions](workspaces.md#moves-between-versions) for the rules
behind those codes.

The [place line](../web/src/lib/chat/PlaceLine.svelte) on the composer's top
edge names the computer, folder and branch a session works in. It is hidden with
a composer that rests on one line. Picking a linked computer there builds a
[`SessionMove`](../web/src/lib/chat/move/move.svelte.ts), which works out every
field and drives the same `CdQuestion` as `/cd`, and the
[move dialog](../web/src/lib/chat/move/MoveDialog.svelte) asks only what goes
along. The rules it adds:

- The repository is preselected when there are unpushed commits or changed files
  and can go only when both checkouts were read. New files start unselected.
- A session in the middle of a turn waits for it to end, then reads the target
  and the files again. If the files changed meanwhile, the dialog comes back
  instead of pushing something nobody approved.
- A session nobody has spoken to moves into the copy already there without a
  dialog, and its window follows it.
- The move finishes on its own when its checklist is empty. With a schedule or a
  webhook still armed here, the `/cd` checklist opens as before.

## Text sizes and weights

[`app.css`](../web/src/app.css) defines the type scale across eight sizes
(`--type-2xs` at 10px through `--type-3xl` at 24px) and three weights
(`--weight-regular`, `--weight-medium`, and `--weight-strong`). Write every font
size as one step multiplied by the region's scale,
`calc(var(--type-sm) * var(--ui-scale))` for chrome or `* var(--canvas-scale)`
inside canvas windows. [`type.ts`](../web/src/lib/ui/foundation/type.ts) sets
both scales from the text size settings. One display size, `--type-display` at
48px, is kept for the headline figures of [wrapped](#stats-and-wrapped) and
nothing else, so its font instance exists only while the story shows.

Because the browser retains a font instance for each system font size and weight
for the life of the page (about 1 MB each on macOS), do not add sizes between
the steps, `em` or percentage sizes that multiply a parent's size, or fluid
sizes such as `clamp()` with `cqw` or `vw`. Bold elements (`b`, `strong`, `th`,
and headings) take `--weight-strong` instead of the browser's default 700, and
phone inputs keep a 16px minimum so iOS does not zoom into them.

iOS 26 and later blur the top of an installed web app under the status bar.
WebKit skips that blur when the topmost box at the center of the top edge is
fixed or sticky, nearly full width, taller than 10px, and has a background
colour.

`.topbar` in [App.svelte](../web/src/App.svelte) is sticky in standalone mode so
WebKit can sample the painted toolbar directly. During startup and on screens
without that toolbar, `.top-edge` in [index.html](../web/index.html) and
[app.css](../web/src/app.css) supplies the colour without covering the controls.
Keep the strip hidden when the sticky toolbar is present. Do not add
`apple-mobile-web-app-status-bar-style` with `black-translucent` (which keeps
the blur). Keep narrow fixed elements away from the top center above the sticky
toolbar or, when the fallback strip is visible, above `--z-top-edge`.

## Font families

The **interface** and **code** fields hold a family name, and
[`fonts.ts`](../web/src/lib/ui/foundation/fonts.ts) turns it into the `--sans`
or `--mono` stack with the default stack after it. An empty field is the
default: the system face for the interface and Paper Mono, then the system
monospace faces, for code. Paper Mono draws Latin, box drawing and block
elements but almost no Greek, maths or braille, and the faces after it draw
those characters.

Ten open-licensed families ship in
[`public/fonts`](../web/public/fonts/SOURCES.md), each from its upstream release
with its licence beside it: Inter, Hanken Grotesk, IBM Plex Sans, Atkinson
Hyperlegible Next and Geist for the interface, and Paper Mono, JetBrains Mono,
IBM Plex Mono, Commit Mono and Geist Mono for code.
[`fonts.css`](../web/src/lib/ui/foundation/fonts.css) declares their faces with
`font-display: swap`, so the browser fetches a face only when something is set
in it and never holds the first paint for one. Their files are latin and
latin-ext subsets plus symbols, a variable face for each style. IBM Plex
reserves its name, so its files ship as IBM split them. A file name carries the
upstream version, because `albedo web` serves every release with the same
modification time. `SOURCES.md` records where each came from and the subset
command.

More families come from [Bunny Fonts](https://fonts.bunny.net), an open mirror
of Google Fonts. [`font-store.ts`](../web/src/lib/ui/foundation/font-store.ts)
fetches its `/list` for a search and a family's stylesheet for the files it
names, fetches those bytes and registers them as binary `FontFace`s, so
`font-src` stays `'self' data:` and only `connect-src` names
`https://fonts.bunny.net` in `albedo web`'s policy. The static site's policy
already allows `https:`. Nothing reaches Bunny until the person searches or
previews the catalogue, adds a family, or opens a page whose saved field uses a
catalogue family this origin has not stored. An added family keeps its latin,
latin-ext and symbol faces at the regular, medium and strong weights and a
regular italic, in the `albedo-fonts` IndexedDB database. A preview fetches only
the regular latin face of the row being shown.

Each `albedo web` port is an origin of its own while the preferences cookie
follows the person across ports, so the preferences record the Bunny id of each
catalogue family a field uses (`fonts.sources`).
[`prefs.svelte.ts`](../web/src/lib/ui/prefs.svelte.ts) starts the restore when
it loads, without waiting: it registers the stored families the fields use and
downloads any this origin lacks. Until then the field draws its fallback.
[`font-library.svelte.ts`](../web/src/lib/ui/foundation/font-library.svelte.ts)
is what the font picker reads: the shipped and added families, search, preview,
add with progress, and remove, which deletes the bytes and returns a field that
used the family to its default.
[`font-catalog.ts`](../web/src/lib/ui/foundation/font-catalog.ts) holds the pure
parsing and search, which
[`font-catalog.test.mjs`](../web/scripts/tests/ui/font-catalog.test.mjs) tests
with the shipped set's faces, files and licences.

## Manual web review

Use the [UI review kit](../test/manual/ux/README.md) for seeded browser reviews,
scenario helpers, evidence capture, and private-resource cleanup. These manual
checks are separate from the automated gate.

## Related pages

- [All topics](README.md)
- [Design system](design-system.md)
- [Change guidance](contributing.md)
- [Terminal client](tui.md)
- [Questions](questions.md)
- [Context inspector](context.md)
- [Artifacts](../extensions/artifacts/README.md)
- [Workspaces](workspaces.md)
