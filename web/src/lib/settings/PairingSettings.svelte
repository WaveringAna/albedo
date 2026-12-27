<script lang="ts">
  import { onMount } from 'svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { type PairedBrowser } from '../api';
  import { computerID } from '../pairing/invitation';
  import { paired } from '../pairing/mode';
  import type { QrCode } from '../pairing/qr';
  import {
    pairingKey,
    settleSignerRelay,
    stageSignerRelay,
  } from '../pairing/pairing-key';
  import {
    adoptConnection,
    proveRelay,
    recheckMove,
    settleMove,
    type Proof,
  } from '../pairing/iroh-transport';
  import { onApiReconnect } from '../api/transport';
  import {
    nameFits,
    relayChange,
    settledEdits,
    shownRelay,
    trimName,
  } from './pairing-addresses';
  import { PairingStore, type PairedLink } from './pairing.svelte';
  import SettingsPanel from './SettingsPanel.svelte';

  function signer() {
    const id = localStorage.getItem(pairingKey);
    if (!id) throw new Error('this browser has no saved pairing.');
    return id;
  }

  const link: PairedLink | undefined = paired
    ? {
        stage: (move) => stageSignerRelay(signer(), move),
        drop: (move) => settleSignerRelay(signer(), move, false),
        prove: (relay, until, signal) =>
          proveRelay(signer(), relay, until, signal),
        async settle(proof, move) {
          const connection = proof as Proof;
          const outcome = await settleMove(signer(), connection.client, move);
          if (outcome === 'moved') adoptConnection(connection);
          else connection.close();
          if (outcome === 'pending' || outcome === 'unknown') {
            // The connection in use finds out once the computer decides.
            recheckMove();
            return 'unknown';
          }
          return outcome;
        },
      }
    : undefined;

  const settings = new PairingStore(link);
  let inviteName = $state('');
  // Undefined until edited, so the fields follow the saved addresses.
  let webUrl = $state<string>();
  let relay = $state<string>();
  // The listing as it was when an address was first edited. A refresh keeps
  // the edits, so the change has to name what the user was looking at.
  let editingFrom = $state<typeof settings.listing>();

  function edit(field: 'web' | 'relay', value: string) {
    editingFrom ??= settings.listing;
    if (field === 'web') webUrl = value;
    else relay = value;
  }
  let copied = $state(false);

  // The encoder loads only once an invitation needs its code. A code shows
  // only beside the link it was drawn from, so a replaced, used, or expired
  // invitation takes its code with it.
  let encoder: Promise<typeof import('../pairing/qr')> | undefined;
  let drawn = $state<{ link: string; code: QrCode }>();
  const qr = $derived(
    drawn && drawn.link === settings.invitation?.link ? drawn.code : undefined,
  );
  $effect(() => {
    const link = settings.invitation?.link;
    if (!link) return;
    let current = true;
    encoder ??= import('../pairing/qr');
    encoder.then(
      ({ qrCode }) => {
        const code = qrCode(link);
        if (current && code) drawn = { link, code };
      },
      () => {
        // The link still works without its code. The next invitation tries
        // again.
        encoder = undefined;
      },
    );
    return () => {
      current = false;
    };
  });
  let editing = $state('');
  let editedName = $state('');
  let confirming = $state<{ browser: PairedBrowser } | 'stop'>();

  onMount(() => {
    const read = new AbortController();
    void settings.refresh(read.signal);
    const onFocus = () => {
      if (!settings.busy && settings.phase === 'ready')
        void settings.refresh(read.signal);
    };
    window.addEventListener('focus', onFocus);
    const stop = onApiReconnect(async () => {
      const sent = await settings.reconnect();
      // A change whose answer was lost may have happened. Edits it carried
      // out are done, and keeping them would name addresses that changed.
      // Edits it never sent stay as typed.
      const now = settings.listing;
      if (!now || !sent) return;
      const kept = settledEdits(now, { web_url: webUrl, relay }, sent);
      if (!kept.applied) return;
      webUrl = kept.draft.web_url;
      relay = kept.draft.relay;
      editingFrom =
        webUrl === undefined && relay === undefined ? undefined : now;
    });
    return () => {
      window.removeEventListener('focus', onFocus);
      stop();
      read.abort();
      settings.dispose();
    };
  });

  function forget() {
    webUrl = relay = editingFrom = undefined;
  }

  function create() {
    void settings.create(inviteName, { web_url: webUrl, relay }, editingFrom, {
      onSaved: forget,
      onInvited: () => {
        copied = false;
        inviteName = '';
      },
      // Show what the addresses are now instead of the stale edits.
      onStale: forget,
    });
  }

  async function copy(link: string) {
    try {
      await navigator.clipboard.writeText(link);
      copied = true;
    } catch {
      settings.error = 'couldn’t copy. select the link and copy it yourself.';
    }
  }

  function rename(browser: PairedBrowser) {
    void settings.rename(browser, editedName, () => (editing = ''));
  }

  function confirm() {
    const choice = confirming;
    if (!choice) return;
    const done = () => (confirming = undefined);
    if (choice === 'stop') void settings.disable(done);
    else void settings.remove(choice.browser, done);
  }

  function date(seconds: number) {
    return new Date(seconds * 1000)
      .toLocaleString(undefined, {
        month: 'short',
        day: 'numeric',
        hour: 'numeric',
        minute: '2-digit',
      })
      .toLowerCase();
  }

  function time(seconds: number) {
    return new Date(seconds * 1000)
      .toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })
      .toLowerCase();
  }
</script>

{#snippet where(relay: string)}
  {#if relay}<code>{relay}</code>{:else}the closest public relay{/if}
{/snippet}

{#snippet confirmation(action: string)}
  <div class="actions">
    <Button
      variant="ghost"
      disabled={settings.busy}
      onclick={() => (confirming = undefined)}
    >
      cancel
    </Button>
    <Button variant="danger" solid disabled={settings.busy} onclick={confirm}>
      {action}
    </Button>
  </div>
{/snippet}

<div class="pairing">
  {#if settings.error}
    <div class="alert" data-tone="danger" role="alert">
      <Icon name="circle-alert" />
      <p class="title">{settings.error}</p>
    </div>
  {/if}

  {#if settings.phase === 'paused'}
    <div class="alert" data-tone="neutral" role="status" data-phase="paused">
      <Icon name="info" />
      <p class="title">pairing is off</p>
      <p class="body">
        this browser disconnected with it. to turn pairing back on, run <code>
          albedo pair
        </code> on your computer, or create an invitation in its settings. this browser
        then reconnects on its own.
      </p>
    </div>
  {:else if settings.phase === 'unknown'}
    <div class="alert" data-tone="warning" role="alert" data-phase="unknown">
      <Icon name="triangle-alert" />
      <p class="title">connection lost</p>
      <p class="body">
        {#if settings.move}
          the connection closed before your computer confirmed the move, so the
          relay may or may not have changed. this browser keeps both relays and
          reconnects through the one that works. check here again then.
        {:else}
          the connection closed before your computer answered, so the change may
          not have been saved. this browser reconnects when it can. check here
          again then.
        {/if}
      </p>
    </div>
  {:else if settings.listing}
    {@const listing = settings.listing}
    {@const move = settings.move}
    {@const change = relayChange(
      listing.relay,
      shownRelay(listing),
      relay,
      listing.default_relay,
    )}
    {#if move}
      <div
        class="alert"
        data-tone={move.step === 'moved'
          ? 'success'
          : move.step === 'unchanged'
            ? 'warning'
            : 'neutral'}
        role={move.step === 'unchanged' ? 'alert' : 'status'}
        data-move={move.step}
        data-why={move.step === 'unchanged' ? move.why : undefined}
      >
        <Icon
          name={move.step === 'moved'
            ? 'circle-check'
            : move.step === 'unchanged'
              ? 'triangle-alert'
              : 'loader'}
        />
        <p class="title">
          {#if move.step === 'moved'}
            moved to the new relay
          {:else if move.step === 'unchanged'}
            relay not changed
          {:else}
            moving to the new relay
          {/if}
        </p>
        <p class="body">
          {#if move.step === 'preparing'}
            waiting for your computer to reach {@render where(move.relay)}. the
            old relay stays in use meanwhile.
          {:else if move.step === 'connecting'}
            connecting this browser through <code>{move.relay}</code>. the old
            relay stays in use meanwhile.
          {:else if move.step === 'confirming'}
            connected through <code>{move.relay}</code>. waiting for your
            computer to confirm the move.
          {:else if move.step === 'moved'}
            this browser now connects through <code>{move.relay}</code>. other
            paired apps need a new invitation.
          {:else if move.step === 'unchanged'}
            {#if move.why === 'computer'}
              your computer couldn’t reach {@render where(move.relay)}.
            {:else if move.why === 'browser'}
              this browser couldn’t reach {@render where(move.relay)}.
            {:else if move.why === 'expired'}
              the move wasn’t confirmed in time.
            {:else}
              the connection dropped before the move started.
            {/if}
            the old relay is still in use, and nothing changed.
          {/if}
        </p>
      </div>
    {/if}
    <SettingsPanel label="pairing">
      <div class="group-head">
        <p class="state" data-pairing={listing.enabled ? 'on' : 'off'}>
          <Badge tone={listing.enabled ? 'success' : 'neutral'} dot>
            {listing.enabled ? 'pairing is on' : 'pairing is off'}
          </Badge>
          <span class="sub">
            {listing.enabled
              ? 'paired apps can connect to this computer'
              : 'paired apps can’t connect until you create an invitation'}
          </span>
        </p>
        {#if listing.enabled && confirming !== 'stop'}
          <Button
            size="sm"
            disabled={settings.busy}
            onclick={() => (confirming = 'stop')}
          >
            disable
          </Button>
        {/if}
      </div>
      {#if confirming === 'stop'}
        <p class="muted">
          disable pairing? every paired app disconnects and an open invitation
          stops working. they stay on the list, and creating an invitation turns
          pairing back on for all of them.
        </p>
        {@render confirmation('disable pairing')}
      {/if}
      <form
        class="group"
        onsubmit={(event) => {
          event.preventDefault();
          create();
        }}
      >
        <h3>invite an app</h3>
        <div class="field">
          <label class="label" for="invitation-name">
            name <span class="opt">optional</span>
          </label>
          <Input
            id="invitation-name"
            bind:value={inviteName}
            disabled={settings.busy}
            maxlength={80}
            placeholder="work laptop"
            aria-invalid={!nameFits(inviteName)}
            aria-describedby={nameFits(inviteName) ? undefined : 'name-error'}
          />
          {#if !nameFits(inviteName)}
            <p class="error" id="name-error">
              <Icon name="circle-alert" size={14} />name is too long
            </p>
          {/if}
        </div>
        <div class="addresses">
          <div class="field">
            <label class="label" for="pairing-web-url">web address</label>
            <Input
              id="pairing-web-url"
              type="url"
              maxlength={512}
              placeholder="https://app.albedo.sh"
              value={webUrl ?? listing.web_url}
              disabled={settings.busy}
              oninput={(event) => edit('web', event.currentTarget.value)}
            />
          </div>
          <div class="field">
            <label class="label" for="pairing-relay">
              relay {#if listing.measures_relay}<span class="opt">
                  chosen when you pair
                </span>{:else if listing.relay_source === 'automatic'}<span
                  class="opt"
                >
                  automatic
                </span>{:else if listing.relay_source === 'environment'}<span
                  class="opt"
                >
                  from ALBEDO_IROH_RELAY
                </span>{:else if listing.relay_source === 'unchosen'}<span
                  class="opt"
                >
                  built-in
                </span>{/if}
            </label>
            <Input
              id="pairing-relay"
              type="url"
              maxlength={512}
              placeholder={listing.default_relay ?? 'closest public relay'}
              aria-describedby="relay-note"
              value={relay ?? shownRelay(listing)}
              disabled={settings.busy}
              data-source={listing.relay_source}
              oninput={(event) => edit('relay', event.currentTarget.value)}
            />
          </div>
        </div>
        {#if change === 'move'}
          <p class="warn" id="relay-note" data-change="move">
            {#if link}
              a new relay disconnects every other paired app. each one needs a
              new invitation. this browser checks it can connect through the new
              relay first, and keeps the old one if it can’t.
            {:else}
              a new relay disconnects every paired app. each one needs a new
              invitation.
            {/if}
          </p>
        {:else if change === 'measure'}
          <p class="warn" id="relay-note" data-change="measure">
            your computer picks the closest public relay again. if it differs,
            {link ? 'every other paired app' : 'every paired app'} needs a new invitation.
          </p>
        {/if}
        <div class="inline">
          <Button
            type="submit"
            variant="primary"
            disabled={settings.busy || !nameFits(inviteName)}
          >
            create invitation
          </Button>
          <span class="sub">
            pairs one app · lasts five minutes · replaces the last invitation
          </span>
        </div>
      </form>
      {#if settings.invitation}
        <div class="card">
          <div class="head">
            <strong>invitation ready</strong>
            {#if settings.invitation.expires}
              <Badge>expires {time(settings.invitation.expires)}</Badge>
            {/if}
          </div>
          <div class="inline">
            <div class="grow">
              <Input
                id="invitation-link"
                aria-label="invitation link"
                mono
                readonly
                value={settings.invitation.link}
                onclick={(event) => event.currentTarget.select()}
              />
            </div>
            <Button
              icon="copy"
              onclick={() =>
                settings.invitation && void copy(settings.invitation.link)}
            >
              {copied ? 'copied' : 'copy link'}
            </Button>
            <Button
              icon="external-link"
              href={settings.invitation.link}
              target="_blank"
              rel="noopener noreferrer"
            >
              open link
            </Button>
          </div>
          {#if qr}
            <svg
              class="qr"
              viewBox="0 0 {qr.size} {qr.size}"
              role="img"
              aria-label="invitation QR code"
              shape-rendering="crispEdges"
            >
              <!-- Dark on light in both themes: many scanners miss an inverted code. -->
              <rect width={qr.size} height={qr.size} fill="#fff" />
              <path d={qr.path} fill="#000" />
            </svg>
          {/if}
          <p class="sub">
            {#if qr}scan the code or{/if} open the link in the app you want to pair
            and check it shows computer ID
            <code>{computerID(settings.invitation.endpoint)}</code>. keep the
            link private. anyone with it can pair and run commands on this
            computer and every computer in its mesh.
          </p>
        </div>
      {/if}
    </SettingsPanel>

    <SettingsPanel label="paired apps">
      <div class="group-head">
        <h3>paired apps</h3>
        <Button
          variant="ghost"
          size="sm"
          icon="refresh-cw"
          disabled={settings.busy}
          onclick={() => settings.apply()}
        >
          refresh
        </Button>
      </div>
      <ul class="cards">
        {#each listing.browsers as browser (browser.id)}
          <li class="card">
            <div class="head">
              <strong>{browser.name}</strong>
              <div class="actions end">
                <Button
                  size="sm"
                  disabled={settings.busy}
                  onclick={() => {
                    editing = browser.id;
                    editedName = browser.name;
                  }}
                >
                  rename
                </Button>
                <Button
                  variant="danger"
                  size="sm"
                  disabled={settings.busy}
                  onclick={() => (confirming = { browser })}
                >
                  remove
                </Button>
              </div>
            </div>
            <p class="sub">
              paired {date(browser.paired_at)} · last connected {date(
                browser.last_connected_at,
              )}
            </p>
            <p class="sub faint">
              <span class="visually-hidden">pairing ID</span><code>
                {browser.id}
              </code>
            </p>
            {#if confirming !== undefined && confirming !== 'stop' && confirming.browser.id === browser.id}
              <p class="muted">
                remove {browser.name}? it disconnects now and can’t reconnect
                without a new invitation.
              </p>
              {@render confirmation('remove')}
            {/if}
            {#if editing === browser.id}
              <form
                class="inline"
                onsubmit={(event) => {
                  event.preventDefault();
                  rename(browser);
                }}
              >
                <div class="grow">
                  <Input
                    id="rename-browser"
                    aria-label="new name"
                    bind:value={editedName}
                    maxlength={80}
                    required
                    aria-invalid={!nameFits(editedName)}
                  />
                </div>
                <Button
                  type="submit"
                  variant="primary"
                  disabled={settings.busy ||
                    !trimName(editedName) ||
                    !nameFits(editedName)}
                >
                  save
                </Button>
                <Button variant="ghost" onclick={() => (editing = '')}>
                  cancel
                </Button>
              </form>
              {#if !nameFits(editedName)}
                <p class="warn">name is too long</p>
              {/if}
            {/if}
          </li>
        {:else}
          <li class="muted">nothing is paired with this computer yet.</li>
        {/each}
      </ul>
    </SettingsPanel>
  {:else if !settings.error}
    <p class="muted" role="status">loading pairings…</p>
  {:else}
    <div>
      <Button
        onclick={() => {
          settings.error = '';
          void settings.refresh();
        }}
      >
        try again
      </Button>
    </div>
  {/if}
</div>

<style>
  p,
  h3 {
    margin: 0;
  }
  .pairing {
    display: flex;
    flex-direction: column;
    gap: 22px;
    min-width: 0;
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .muted,
  .sub {
    color: var(--muted);
    line-height: 1.5;
  }
  .sub {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .faint {
    color: var(--faint);
  }
  .warn {
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  h3 {
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .group {
    display: flex;
    flex-direction: column;
    gap: 22px;
  }
  .group > h3 {
    margin-bottom: calc(-1 * var(--space-4));
  }
  /* A group heading sits closer to its content than groups to each other:
     ink 17px, as "invite an app" sits over its first field. */
  .group-head:has(h3) {
    margin-bottom: calc(-1 * (var(--space-4) + var(--space-1)));
  }
  .group-head,
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3) var(--space-4);
  }
  /* A quiet button at the end of a heading hangs into the padding by its inset. */
  .group-head > :global(.btn[data-variant='ghost']:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .state {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2) var(--space-4);
  }
  /* A stacked field, as the Field part draws one, keeping the ids scripts rely on. */
  .field {
    display: grid;
    gap: var(--space-3);
    min-width: 0;
    max-width: 320px;
  }
  .label {
    display: inline-flex;
    gap: var(--space-2);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .opt {
    color: var(--muted);
    font-weight: var(--weight-regular);
  }
  .error {
    display: flex;
    gap: var(--space-2);
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .error :global(.icon) {
    margin-top: 1px;
  }
  .addresses {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(min(100%, 220px), 320px));
    gap: 22px var(--space-6);
  }
  .alert {
    display: grid;
    grid-template-columns: auto 1fr;
    gap: 2px var(--space-5);
    align-items: start;
    padding: 10px 12px;
    color: var(--text);
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .alert > :global(.icon) {
    grid-row: span 2;
    margin-top: 1px;
    color: var(--muted);
  }
  .alert .title {
    font-weight: var(--weight-strong);
  }
  .alert .body {
    grid-column: 2;
    color: color-mix(in oklab, var(--text) 88%, var(--surface));
  }
  .alert[data-tone='success'] {
    background: var(--success-soft);
  }
  .alert[data-tone='success'] > :global(.icon) {
    color: var(--success);
  }
  .alert[data-tone='danger'] {
    background: var(--danger-soft);
  }
  .alert[data-tone='danger'] > :global(.icon) {
    grid-row: auto;
    color: var(--danger);
  }
  .alert[data-tone='warning'] {
    background: var(--warning-soft);
  }
  .alert[data-tone='warning'] > :global(.icon) {
    color: var(--warning);
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    min-width: 0;
    padding: var(--space-6);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    overflow-wrap: anywhere;
  }
  /* A phone reads the code from a laptop screen at this size, and it fits
     a phone-width pane. Square corners keep the quiet zone whole. */
  .qr {
    display: block;
    width: min(100%, 240px);
    height: auto;
  }
  code {
    padding: 0.1em 0.35em;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
    overflow-wrap: anywhere;
  }
  .faint code {
    padding: 0;
    color: var(--faint);
    background: none;
  }
  .actions,
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  .actions.end {
    margin-inline-start: auto;
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  .visually-hidden {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
</style>
