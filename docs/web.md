# Web client

The web client shows chats as windows on a desktop. On a phone it shows one chat
at a time. It talks to the same daemon and the same agents as the terminal
client. You can start work in one client and pick it up in the other.

![The web client's canvas: chats, a review with notes tied to its lines, a terminal and an artifact.](web-canvas.png)

## Open it

Run this command on the computer where Albedo runs.

```sh
albedo web
```

The command starts the daemon if none is running. It then starts a small local
server on `127.0.0.1:4317`, opens your browser, and prints the address. That
server is the gateway. The gateway keeps running after the command returns.

A gateway that only listens on `127.0.0.1` opens without sign-in. A gateway that
you share on a network prints a sign-in link instead. Keep that link to
yourself. Anyone who opens it controls the daemon.

```sh
albedo web --stop         # stop the gateway
albedo web --foreground   # run the gateway in this terminal until Ctrl-C
albedo web --no-open      # print the address and do not open a browser
albedo web --port 0       # pick a free port
```

The Nix package works at once. From a checkout, build the web client once first.

```sh
npm --prefix web ci
npm --prefix web run build
```

## Open the desktop app

From the checkout on Linux or Apple Silicon macOS, run:

```sh
nix run .#albedo-desktop
```

To keep it installed, use `nix profile add .#albedo-desktop`. On Linux, open
**Albedo Desktop** from the applications menu. On macOS, open **Albedo
Desktop.app** from the profile’s `Applications` directory or run
`albedo-desktop`. You can also build it with `nix build .#albedo-desktop` and
open `result/Applications/Albedo Desktop.app`.

The desktop app opens without starting a daemon or gateway. Choose how to
connect.

- **Remote**. Run `albedo pair` on the computer running Albedo. Paste the
  invitation link into the desktop app, check the computer ID and choose **pair
  this app**. The app saves the pairing in its own profile and reconnects over
  iroh when you open it again. The desktop app uses the relay to find your
  computer, then switches to a direct connection when the network allows it.
- **Local**. Open the address of a running `albedo web` gateway. A loopback-only
  gateway normally needs just `http://127.0.0.1:4317/`. If sign-in is on, paste
  the full local link including its key. Run `albedo web --print-url` on that
  computer to get the direct link. Keep it private.

Use **File → Connect…** (Ctrl+L on Linux or Command+L on macOS) to switch
connections. If the local gateway stops and stays down for about ten seconds,
the app returns to the connection choices by itself. Opening a local gateway
leaves your saved pairing intact. Boards, theme and notification preferences
live in the app’s own profile. Drag empty space in the tab row to move the
window. Pane pop-outs are available through a local gateway. Use **Settings…**
in the application menu on macOS or the File menu on Linux. Quitting leaves the
gateway and daemon running.

## Updating

The gateway reads the built web client from disk on each request, so a new build
shows up when you reload the page. However, you still need to restart the
running gateway after you upgrade Albedo.

The gateway program adds the mark that tells the page it came from `albedo web`,
and it sends headers such as `Content-Security-Policy`. If an old gateway serves
a new page without that mark, the page shows the pairing screen instead of your
sessions.

These actions restart the gateway for you and keep its options and sign-in key:

- Upgrading the deb, rpm, or Arch package restarts a gateway that runs as a user
  service from that package, such as the service from `albedo web install`.
- A Home Manager switch to a new package restarts the Home Manager gateway.
- The next `albedo web` replaces a gateway in the background when that gateway
  runs an older build or serves older web files. The same happens on
  `albedo web install` and when `albedo` restarts the daemon for a new build.

The CLI cannot stop three kinds of running gateways:

- a gateway running in a terminal
- a gateway managed by another service manager
- a gateway started before you upgraded from a release without the ownership
  check

In those cases, `albedo web --stop` reports which condition applies. Follow
[Stop a gateway by hand](#stop-a-gateway-by-hand).

Stopping a gateway that requires sign-in keeps its key. Browsers that signed in
stay signed in.

### Stop a gateway by hand

1. Find the gateway's process. `web.json` in the Albedo home (`~/.albedo` unless
   you set `ALBEDO_HOME`) records it as `pid`.

   ```sh
   grep -o '"pid":[0-9]*' ~/.albedo/web.json
   ```

2. Check that the process is the gateway. `ps` shows `albedo-web`, or
   `albedo web` for an older release. If it shows another program, the gateway
   has already exited. Delete `web.json` and go to the last step.

   ```sh
   ps -o pid=,command= -p <pid>
   ```

3. End it where it runs. In a terminal, press Ctrl-C there. Under a service
   manager, stop its service, for example `systemctl --user stop <unit>`. A
   detached gateway from an older release has neither, so end the process.

   ```sh
   kill <pid>
   ```

4. Start the gateway again.

   ```sh
   albedo web
   ```

From a checkout, rebuild all the Go commands together. Then rebuild the web
client and restart the gateway.

```sh
go -C cli install -ldflags "-X main.buildRoot=$(pwd)" ./cmd/albedo...
npm --prefix web ci
npm --prefix web run build
albedo web --stop
albedo web
```

If `albedo web --stop` refuses, follow
[Stop a gateway by hand](#stop-a-gateway-by-hand).

Installing only `./cmd/albedo` leaves `albedo-web` on its older build. If the
browser reports that `Content-Security-Policy` blocked WebAssembly, the running
`albedo-web` is older than the page it serves. Rebuild it and restart the
gateway.

## Run at login

`albedo web install` installs the gateway as a systemd user service on Linux or
a LaunchAgent on macOS. It serves loopback by default. To serve a home network,
use `albedo web install --allow 192.168.1.0/24`. If a detached gateway is
already running, stop it with `albedo web --stop` before installing. If that
refuses, follow [Stop a gateway by hand](#stop-a-gateway-by-hand).

Use `albedo web status` or `albedo web status --json` to check the listener and
service. `albedo web --stop` stops the gateway until you start it again or log
in. `albedo web uninstall` removes its CLI-installed registration. The daemon
continues running. To declare the gateway instead, enable the
[Home Manager web service](home-manager.md#run-the-web-gateway-at-login).

## Use it from your other devices

You have two ways to reach Albedo from another device. The first way serves the
page from the gateway on a network you control. The second way pairs a browser
through a relay. Pairing has its own section below.

Anyone with a sign-in link controls the daemon. Open the gateway only to your
own devices.

### Serve it on a network you control

On a computer signed in to Tailscale, `albedo web` also serves your tailnet. It
prints a link that uses the computer's tailnet name. Open that link on your
phone or on another computer. Run `albedo web --local` to serve this computer
only.

Use `--allow` to serve a network such as your home network. Only devices on an
allowed network can connect.

```sh
albedo web --allow 192.168.1.0/24
albedo web --allow 10.0.0.0 --allow 100.64.0.0   # trailing zeros mean any: 10.0.0.0/8
```

`--allow` takes client networks. Give `0.0.0.0/0` to allow every IPv4 client or
`::/0` to allow every IPv6 client.

Add `--save` to remember the allowed networks and install a login service. The
client is then ready each time you log in. Run `albedo web --save` with nothing
else to forget the networks and remove the service.

Run `albedo web --tailnet-https` to serve through `tailscale serve` on the
computer's MagicDNS name. A page needs HTTPS for notifications and for the
clipboard. HTTPS certificates must be turned on for the tailnet.

If a sign-in link reached someone it should not have reached, run
`albedo web --new-link`. The command replaces the link and signs every browser
out.

### Choose the listen address

Use `--bind-url` to choose the address the gateway listens on. Give an `http://`
URL with an IPv4 address or with `localhost`. A port in the URL wins over
`--port`. Port `0` picks a free port. `--local` requires a loopback address.

```sh
albedo web --bind-url http://127.0.0.1:4317
albedo web --bind-url http://0.0.0.0:4317 --allow 192.168.1.0/24
```

`0.0.0.0` listens on all IPv4 interfaces. With a non-loopback bind and no
allowed networks, any device that can reach the listener can connect. The
gateway prints links that use addresses other devices can reach.

### Put it behind your own proxy

Pass `--public-url` with the address your proxy serves. The printed link and the
QR code then use that address, and browser sign-in turns on. Set `--public-url`
for any proxy.

The gateway puts its sign-in key in a link only after it checks that the link's
address reaches this gateway. It checks the public address, the tailnet name,
and each network address. If a check fails, the gateway prints that address
without the key alongside the direct sign-in link, so a proxy pointing at
another server never receives the key. The QR code shows a checked link, and the
browser opens one.

```sh
albedo web --public-url https://albedo.example
```

A gateway without sign-in and without `--public-url` refuses requests that carry
a proxy's forwarding headers. It looks for `Forwarded`, `X-Forwarded-*`, and
`X-Real-IP`. Without this check, a proxy that rewrites `Host` to the loopback
address would let its remote clients in as local ones. Because the gateway
cannot spot a proxy that removes those headers, set `--public-url` so you do not
depend on that check.

### Set the browser sign-in requirement

A loopback gateway without a public URL and without Tailscale HTTPS opens
without sign-in. Other gateways require sign-in. Pass `--no-auth=false` to
require sign-in on loopback too.

Without sign-in, the gateway trusts everything that can reach its port. On a
loopback gateway that means every account and every program on this computer.
Any of them can read your sessions, run commands as you, and create a pairing
invitation that works from another device. The default suits a computer only you
use. On a shared computer, pass `--no-auth=false`.

With `--no-auth`, anyone who can reach the gateway and pass its network checks
can control the daemon without signing in. Use it only on a network whose
clients you trust with that access. The gateway prints a plain browser address
in this mode.

```sh
albedo web --bind-url http://127.0.0.1:4317 --no-auth=false
albedo web --bind-url http://0.0.0.0:4317 --allow 192.168.1.0/24 --no-auth
```

For launch defaults, set `ALBEDO_WEB_BIND_URL` and `ALBEDO_WEB_NO_AUTH`. You can
also put the settings in `web.toml` under `ALBEDO_HOME`, which is normally
`~/.albedo`.

```toml
[web]
bind_url = "http://127.0.0.1:4317"
no_auth = false
```

A flag wins over the environment, and the environment wins over the file. Leave
`no_auth` unset to keep the rule above. For a gateway you installed with the
CLI, set these options through `albedo web install`. Stop and start the gateway
to apply a change. Home Manager uses its own
[declared options](home-manager.md#run-the-web-gateway-at-login).

## Connect Albedo machines

A machine in the mesh can read sessions, access files and run commands as the
daemon user. Only connect trusted machines. The mesh needs no account.
`albedo pair` connects a browser to the mesh without enrolling another computer.

1. Run `albedo invite --name desktop` on the first machine. Send the one-use
   ticket privately to the second machine before the printed expiry time.
2. Run `albedo join --name laptop` on the second machine. Paste the ticket into
   standard input and press Enter. `albedo join TICKET` also works but can leave
   the ticket in shell history.
3. Run `albedo machines` on the desktop. Check the machine identities and
   compare the pending code with the code printed on the laptop. Only if they
   match, run `albedo accept CODE` on the desktop.

`invite` and `join` enable the mesh for that Albedo home and start the daemon if
needed. The home directory must belong to the current user and have mode `0700`.
Set `--name` on first use or omit it to use the hostname. For tests between two
private homes on the same computer, pass `--relay local` on both first-use
commands to stay on loopback.

```sh
albedo machines --json
albedo --on laptop sessions
albedo --on laptop
albedo --on laptop resume SESSION
albedo revoke laptop
```

`--on` accepts the machine name or full ID from `albedo machines`. It also works
with `sessions read`, `sessions send`, `send`, `stop` and `models`. Requests
stay on that machine, including after a reconnect. A failed connection does not
open a local session. Use `albedo revoke NAME` to cut off access from a machine.
Revocation does not undo work already started.

The `albedo web` gateway exposes the machine list at `GET /api/mesh/machines`
without pending codes. A disabled mesh returns an empty list. The gateway routes
requests under `/api/mesh/homes/ID/` to that machine, including the `/events`
WebSocket. The same sign-in and origin checks apply as for local requests.
Anyone with gateway access can therefore use paired machines too. The gateway
sends neither browser credentials nor the local daemon token to a peer. Machine
selection also works in a paired browser. The browser gets the other computers’
public addresses from the computer it paired with and connects to each one
directly. See [linking trusted computers](mesh.md) for board sync, pairing
revocation and the offline access window.

## Pair a browser on another device

Pairing lets a browser on another device use Albedo on your computer. The
browser loads the same web client from a plain static website. It then connects
to your computer through a relay. The website never talks to your daemon. The
default web address is `https://app.albedo.sh`.

After pairing, that site also tries a direct connection to Albedo on the same
computer. The browser may ask for local network access. Allow it to use the
shortcut. If the browser blocks it or Albedo is on another computer, the app
uses the relay. Reload after granting access if the app already connected. The
same pairing and removal rules apply on both paths.

Follow these steps.

1. On your computer, run `albedo pair --name 'work laptop'`. You can also open
   **pairing** under **settings** in the page that `albedo web` serves, type a
   name, and choose **create invitation**. Both give you an invitation link and
   a QR code of it. Make the terminal window larger if the code does not fit.
   When you send the output to a file or another program, the CLI prints only
   the link.
2. Open the link in the browser you want to pair. On a phone, you can scan the
   QR code with the camera instead. If you cannot open the link there, open the
   website in that browser instead. Paste the link into the **paste an
   invitation link** field and choose **continue**.
3. Compare the computer ID in the browser with the computer ID from the CLI or
   from settings. Stop if the two differ.
4. Choose **pair this browser**.
5. Choose **open albedo** after the browser confirms the computer ID.

Keep the invitation link private. Anyone with the link or its QR code can pair.
The link lasts five minutes and pairs one browser. A new invitation replaces an
invitation that is still waiting.

The name labels the browser in the list of paired apps. Pick a name you will
recognize later. If you leave the name blank, the web client uses a browser and
platform label when it recognizes them. Otherwise, it uses `Browser` followed by
the first eight characters of the pairing ID.

The same browser profile can reopen the website later without a new invitation.
The browser keeps a key it cannot export and proves it holds that key each time
it connects. Clearing the website's data deletes the key, and the browser then
needs a new invitation.

Pairing requires site storage. If the browser blocks it, allow site storage for
the website and try again. Only one tab for a paired browser works at a time. A
second tab waits until the first tab closes, then connects on its own and opens
your boards as the first tab last saved them.

### Know what a paired app can do

Treat a paired app as you. Anyone who uses that browser profile can read your
sessions and your files. They can also start work that runs commands on your
computer as the daemon's user. Pair only with browser profiles you trust with
that user's access.

A paired app can change settings, connect provider accounts, create invitations,
and manage other paired apps on the paired computer. Three kinds of callers can
manage pairing:

- a paired app
- anyone who can open the page from `albedo web`, subject to sign-in when that
  gateway requires it
- the `albedo` CLI on your computer, when run as your user

### Work in a paired browser

Most work feels the same as it does in the page from `albedo web`. A few parts
differ because the browser sits on another device and the website has no server
of its own.

A paired browser or desktop app saves recent session names, previews and chat
text in local storage so open windows can appear before the next download.
Anyone with access to that browser profile can read this data. The app uses
entries less than a day old and checks for changes after reconnecting. To remove
the saved copy, forget the pairing on that device or clear its site data.
Revoking access from another computer cannot erase an offline device.

Provider sign-in works in a paired browser. A sign-in with a device code works
as it does on your computer. Some providers send the browser back to an address
on the daemon's computer, and a browser on another device cannot reach that
address. For those providers, the page shows a paste box by default. After you
sign in, paste the code, or the address the page ended on, into that box.

Artifact previews work in a paired browser. A preview runs in a frame with an
origin of its own, away from the app's key and data. The app fetches the
artifact's files over the paired connection and hands them to that frame.

Some artifact features supported by `albedo web` do not work in a paired
browser:

- A page cannot navigate to another of its pages from a script, for example with
  `location = './two.html'`.
- A relative address set through a style property at run time, such as
  `element.style.backgroundImage = 'url(./x.png)'`, does not load.
- The **open in a browser tab** action for an artifact and browser popout
  windows do not appear.

Board layout and drafts stay in each browser. They do not follow you from one
browser to another.

### When the page and your computer differ

The website and Albedo on your computer update separately. The website serves
its newest page, and your computer runs the Albedo you installed there. A paired
browser tells you when the two differ.

When the page connects to an Albedo daemon built for a different version of the
page, a notice says that the page and Albedo on your computer are different
versions and that some things may not work. Everything stays usable. Choose
**reload** to load the page again. If the notice comes back, update Albedo on
your computer. See [Install](install.md).

Choose **dismiss** to hide the notice. It stays hidden in this browser until the
page or your computer changes version again.

When the two differ so much that the page cannot sign in at all, the page
reloads once on its own. If that does not help, it shows **different albedo
versions** in place of the usual offline screen. Reload the page, and if the
screen stays, update Albedo on your computer. The page keeps trying in the
meantime and opens your sessions on its own once a connection works.

The page cannot tell which side is older, so it names both steps. A page built
before this check existed cannot recognize a sign-in refused for its version. It
shows the usual offline screen until you reload it.

### Manage paired apps

```sh
albedo pair list
albedo pair rename <id> 'old laptop'
albedo pair revoke <id>
```

`albedo pair list` and the **paired apps** list in **pairing** under
**settings** show each app's name, pairing date, last connection, and pairing
ID.

Choose **rename** or run `albedo pair rename` to change a name. The app keeps
its key and its access.

Choose **remove** or run `albedo pair revoke` to cut an app off. The app leaves
the list and its connections close. It needs a new invitation to connect again.
Removal does not undo work the app already started. Schedules and running work
continue until you stop them.

To make a browser forget your computer, open that browser and go to
**connection** under **settings**. Choose **forget this pairing**, then choose
**forget pairing**. The browser deletes its key and cached workspace. Your
computer still lists the app until you remove it. A browser that later pairs
with another computer also stays on this computer's list until you remove it.

### Change the web address or the relay

```sh
albedo pair config
albedo pair config --url https://albedo.example
albedo pair config --relay https://relay.example
albedo pair config --url default --relay default
```

#### Web address

Invitation links open `https://app.albedo.sh` unless you save another web
address. Use a website you trust, because the website serves the code that holds
the browser's key and shows your data.

Set **web address** in **pairing** under **settings** or run
`albedo pair config --url <address>` to save an address for later invitations
from settings and the CLI. Run `albedo pair --url <address>` to change the
address for one invitation only.

#### Automatic and saved relays

The **relay** field and `albedo pair config --relay <origin>` choose the relay
that paired apps connect through.

Unless you choose a relay or set `ALBEDO_IROH_RELAY`, your computer picks the
closest of four public relays when an invitation first turns pairing on and no
app is paired yet. That measurement adds a few seconds to that invitation. Until
then, both settings and `albedo pair config` show **(chosen when you pair)**. If
an app is already paired, your computer keeps the built-in US East relay that
app uses.

The four public relays are in US East, US West, the EU, and Asia Pacific. n0,
the company that makes iroh, runs and rate-limits these public relays. If you
need higher limits, run your own relay and save its address here. Settings and
`albedo pair config` mark a relay your computer picked with **(automatic)**.

Your computer keeps that relay and does not pick again on its own, even after
you move to another place. Remote apps look for your computer at the saved
relay. An automatic change could leave them unable to reconnect. If your
computer cannot reach any of the public relays when it picks, it uses the US
East relay and keeps that one, still marked as automatic. To pick again, clear
the relay field or run `albedo pair config --relay default`.

#### Moving the relay from a paired browser

Changing the relay disconnects every paired app. A browser that makes the change
in its own settings keeps its pairing and saves the new relay. Other apps need a
new invitation to use that relay, even if the browser can still reconnect on the
same computer.

The move happens in steps, and the settings screen shows each one:

1. Your computer connects to the new relay while the old relay keeps working.
2. The browser connects through the new relay and asks your computer to finish
   the move.
3. Only after that confirmation does your computer drop the old relay, and only
   then does the browser save the new one.

If your computer or the browser cannot reach the new relay, the settings screen
reports that failure and the old relay stays in use. Nothing changes, and the
fields keep what you typed. If the connection drops before your computer
confirms, the screen says the outcome is unknown. The browser keeps both relays
until it reconnects, then uses the relay your computer kept.

#### Clearing saved addresses

Clear a field in settings or pass `default` to `albedo pair config` to stop
using a saved address. The web address returns to `https://app.albedo.sh`.

Clearing the relay returns it to the daemon's `ALBEDO_IROH_RELAY` value when
that variable is set. Otherwise, your computer measures the public relays again
and uses the closest one. When that relay differs from the one in use, it
triggers a relay change like any other. Every paired app needs a new invitation,
and a paired browser moves in steps as described above.

The daemon refuses to clear the relay when `albedo-iroh` cannot use the
`ALBEDO_IROH_RELAY` value, and keeps the relay in use. Run `albedo pair config`
with no flags to print both addresses and where the relay came from.

### Turn pairing off

Run `albedo pair disable` to turn pairing off. You can also choose **disable**
and then **disable pairing** in **pairing** under **settings**. The daemon
cancels any waiting invitation and disconnects every paired app. The apps stay
on the list. Settings then shows **pairing is off**, and `albedo pair list`
reports the same state.

The daemon saves this state, and the state survives a restart. Start the daemon
first if it is down. Create an invitation to turn pairing back on for every
paired app on the list.

You can also turn pairing off from a paired browser's settings. That browser
disconnects with the rest. Its settings then show **pairing is off** and explain
how to turn pairing back on from your computer. The browser keeps its key and
reconnects once pairing is back on. If the connection closes before your
computer responds, settings show **connection lost** instead, and the change may
or may not have been saved.

`albedo pair disable` does not stop the gateway. Run `albedo web --stop` for
that.

To serve the website yourself, read the
[deployment notes](../robot-docs/web.md#deploy-the-static-site). To read about
the process the daemon runs for pairing, see
[the pairing process](daemon-lifecycle.md#pairing-process).

## Find your way around

Use these features and shortcuts across the web client:

- **New session.** Pick a folder, a provider, a model, and an effort level. A
  folder can be on [another machine](remote-kernels.md).
- **Chats.** Conversations update live and support images, `/` commands, and a
  model picker in the composer.
- **Reviews.** Read a turn's changes as highlighted diffs, attach notes to
  lines, a message, or a window, and send them back as one message.
- **Artifacts.** [Pages Albedo makes for you](../extensions/artifacts/guide.md)
  open beside the chat that made them.
- **Command palette and shortcuts.** Press `⌘K` for the command palette, or `?`
  for keyboard shortcuts.

### Move and focus tiles

- **Add a column or split.** Drag a window to the far left or right edge of a
  column and drop when you see a line to add a column and scroll sideways to it.
  Move a little farther inside for a regular split, or into the middle for a
  tab. Moving a whole column keeps its width.
- **Switch focus.** Hold Shift and roll the wheel down to focus the next column
  or up for the previous one. Alt with an arrow, or with H, J, K, or L, focuses
  the neighbouring window that way. Add Shift to move the window, or Ctrl to
  swap it. The view moves only far enough to show the selection.
- **Fill the board.** Alt+Shift+F lets the selected pane fill the board, and
  Alt+Shift+F or Escape puts it back.
- **Switch boards.** Hold Ctrl+Shift and roll the wheel down or up to switch
  boards.
- **Hover focus.** Turn on **Focus on hover** in browser settings to select a
  tile under the pointer without moving the view.

### Work with columns

The tiled board is a strip of columns that scrolls sideways. These keys follow
[niri](https://github.com/YaLTeR/niri)'s defaults and act on the column that
holds the selected window. On a canvas, which has no columns, Alt+F fills the
board as Alt+Shift+F does, and the other column keys do nothing.

- **Alt+R** cycles the column through a third, half, and two thirds of the view,
  and **Alt+Shift+R** cycles back. Three columns at a third fill the view
  exactly.
- **Alt+F** widens the column to fill the view, and pressing it again puts the
  column back to its earlier width.
- **Alt+C** scrolls the column to the middle of the view, and **Alt+Ctrl+C**
  centres every column that is wholly in view. The first and last columns stop
  at the edges of the strip rather than the middle.
- **Alt+,** (comma) brings the top window of the column to the right into the
  bottom of this one. **Alt+.** (period) moves this column's bottom window out
  into a column of its own on the right.
- **Alt+[** and **Alt+]** move the selected window out of a stack into its own
  column on that side. A window that is already alone joins the bottom of the
  column on that side.

Other columns keep their widths, so the strip grows or shrinks instead, and the
windows slide to their new sizes. Each change is one step that Ctrl+Z undoes.

These keys, and the other Alt keys for moving between and arranging windows,
also work while you type in a chat or another text field. When focus moves to
another window, typing moves into that window's text field. Terminals and the
agent's browser keep all their keys. Alt keys that type a character stay with
the field: on a Mac only Alt with H, J, K, L, R, or F moves windows from a
field, so quotes, dashes, and accented letters still type. On other systems a
layout's Alt or AltGr characters stay with the field too. Alt with an arrow
always stays with the field, so use Alt with H, J, K, or L there, and the window
zoom keys work only outside it.

### Resize a tile

- **Resize one side.** Hold Ctrl and right-drag from the left or right third of
  the window. The opposite edge stays put, and neighbouring columns keep their
  widths.
- **Resize vertically or diagonally.** In a stack, grab the top or bottom third
  to change height, or grab a corner for both width and height.
- **Snap and align.** Drag near the board edge to align with it, or near
  half-width to fit two equal columns and their gutter. Drag a horizontal
  divider near one in the column beside it to line them up. A labeled guide
  marks the edge or divider while it is snapped. Keep dragging to move past a
  snap, or press Escape to cancel.
- **Trade space between two tiles.** Drag the ordinary handle between two tiles
  to snap while trading space only between those two. Double-click the handle to
  even out the split.

![The web client tiled: three windows side by side.](web-tiling.png)
