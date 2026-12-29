<script lang="ts">
  import { onMount } from 'svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Loading from '../ui/parts/Loading.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { mesh } from '../pairing/mesh.svelte';
  import { paired } from '../pairing/mode';
  import {
    computerNameFits,
    ComputersStore,
    remaining,
  } from '../pairing/computers.svelte';
  import SettingsPanel from './SettingsPanel.svelte';

  const store = new ComputersStore(() => void mesh.refresh());
  let name = $state('');
  let ticket = $state('');
  let copied = $state(false);
  let removing = $state('');
  let now = $state(Date.now());

  const membership = $derived(store.membership);
  const fits = $derived(computerNameFits(name));

  onMount(() => {
    void store.refresh();
    const second = setInterval(() => (now = Date.now()), 1000);
    const onFocus = () => void store.refresh();
    window.addEventListener('focus', onFocus);
    return () => {
      clearInterval(second);
      window.removeEventListener('focus', onFocus);
      store.dispose();
    };
  });

  async function copy(text: string) {
    try {
      await navigator.clipboard.writeText(text);
      copied = true;
    } catch {
      store.error = 'couldn’t copy. select the ticket and copy it yourself.';
    }
  }
</script>

{#snippet row(id: string, label: string, online: boolean)}
  <li class="card" data-computer={label}>
    <div class="head">
      <strong>{label}</strong>
      <Badge tone={online ? 'success' : 'neutral'} dot>
        {online ? 'online' : 'offline'}
      </Badge>
      {#if !store.readOnly && removing !== id}
        <Button
          variant="danger"
          size="sm"
          class="end"
          disabled={!!store.busy}
          onclick={() => (removing = id)}
        >
          remove
        </Button>
      {/if}
    </div>
    {#if !store.readOnly && removing === id}
      <p class="muted">
        remove {label}? its sessions leave your lists. to link it again, it
        needs a new Albedo home.
      </p>
      <div class="actions">
        <Button variant="ghost" onclick={() => (removing = '')}>cancel</Button>
        <Button
          variant="danger"
          solid
          disabled={!!store.busy}
          onclick={async () => {
            if (await store.remove(id)) removing = '';
          }}
        >
          remove
        </Button>
      </div>
    {/if}
  </li>
{/snippet}

<div class="computers">
  {#if store.error && !(paired && store.readOnly)}
    <div class="alert" role="alert">
      <Icon name="circle-alert" />
      <p>{store.error}</p>
    </div>
  {/if}

  {#if paired && store.readOnly}
    <SettingsPanel label="linked computers">
      {#if mesh.peers.size}
        <ul class="cards">
          {#each mesh.peers as [id, peer] (id)}
            {@render row(id, peer.name, !peer.offline)}
          {/each}
        </ul>
      {/if}
      <p class="muted">
        this computer doesn’t allow linking from a paired app. update Albedo on
        the paired computer or open settings there.
      </p>
    </SettingsPanel>
  {:else if membership}
    {#each membership.pending as asking (asking.id)}
      <SettingsPanel label="asking to join">
        <div class="card" data-pending>
          <strong>{asking.name} wants to join</strong>
          <p class="code">{asking.code}</p>
          <div class="actions">
            <Button
              variant="primary"
              disabled={!!store.busy}
              onclick={() => store.accept(asking)}
            >
              {store.busy === asking.id ? 'linking…' : 'link it'}
            </Button>
            <span class="muted">if {asking.name} shows the same code</span>
          </div>
        </div>
      </SettingsPanel>
    {/each}

    {#if membership.self}
      <SettingsPanel label="linked computers">
        <p class="muted">
          {paired ? 'paired with' : 'this computer is'}
          <strong>{membership.self.name}</strong>
        </p>
        {#if membership.peers.length}
          <ul class="cards">
            {#each membership.peers as peer (peer.id)}
              {@render row(peer.id, peer.name, peer.online)}
            {/each}
          </ul>
        {/if}
        {#if store.linked}
          <p class="done" role="status">
            <Icon name="circle-check" />{store.linked} is linked
          </p>
        {/if}
      </SettingsPanel>
    {/if}

    {#if store.first}
      <SettingsPanel label="this computer">
        {#if paired}
          <p class="muted">
            you’re linking the computer you paired with, not this device.
          </p>
        {/if}
        <Field
          label={paired ? 'paired computer’s name' : 'this computer’s name'}
          help="its hostname when blank. the name stays once it links."
          error={fits
            ? ''
            : 'use up to 63 letters, digits, dashes or underscores'}
        >
          {#snippet control({ id, describedby, invalid })}
            <div class="short">
              <Input
                {id}
                bind:value={name}
                placeholder="desk"
                autocapitalize="off"
                spellcheck={false}
                aria-describedby={describedby}
                aria-invalid={invalid}
              />
            </div>
          {/snippet}
        </Field>
      </SettingsPanel>
    {/if}

    <SettingsPanel label="add a computer">
      <h3>add a computer</h3>
      {#if store.invitation}
        <div class="card">
          <div class="head">
            <strong>ticket ready</strong>
            <Badge>{remaining(store.invitation.expires_at, now)} left</Badge>
          </div>
          <div class="inline">
            <div class="grow">
              <Input
                mono
                readonly
                aria-label="ticket"
                value={store.invitation.ticket}
                onclick={(event) => event.currentTarget.select()}
              />
            </div>
            <Button
              icon="copy"
              onclick={() =>
                store.invitation && void copy(store.invitation.ticket)}
            >
              {copied ? 'copied' : 'copy ticket'}
            </Button>
          </div>
          <p class="muted">
            paste it on the other computer, or run <code>albedo join</code> there.
          </p>
        </div>
      {:else}
        <div class="actions">
          <Button
            variant="primary"
            disabled={!!store.busy || !fits}
            onclick={() => {
              copied = false;
              void store.invite(name);
            }}
          >
            {store.busy === 'invite' ? 'creating…' : 'create ticket'}
          </Button>
          <span class="muted">ticket lasts for five minutes</span>
        </div>
      {/if}
    </SettingsPanel>

    <SettingsPanel label="join a computer">
      <h3>join a computer</h3>
      {#if store.joining}
        <div class="card" data-joining>
          <strong>waiting for {store.joining.name}</strong>
          <p class="code">{store.joining.code}</p>
          <p class="muted">
            link it on {store.joining.name} if the code matches.
          </p>
        </div>
      {:else}
        <form
          class="inline"
          onsubmit={async (event) => {
            event.preventDefault();
            if (await store.join(ticket, name)) ticket = '';
          }}
        >
          <div class="grow">
            <Input
              mono
              aria-label="ticket from the other computer"
              placeholder="paste its ticket"
              bind:value={ticket}
              autocapitalize="off"
              autocomplete="off"
              spellcheck={false}
              disabled={!!store.busy}
            />
          </div>
          <Button
            type="submit"
            disabled={!!store.busy || !fits || !ticket.trim()}
          >
            {store.busy === 'join' ? 'joining…' : 'join'}
          </Button>
        </form>
      {/if}
    </SettingsPanel>
  {:else if !store.error}
    <Loading>loading your computers…</Loading>
  {:else}
    <div>
      <Button
        onclick={() => {
          store.error = '';
          void store.refresh();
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
  .computers {
    display: flex;
    flex-direction: column;
    gap: 22px;
    min-width: 0;
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  .muted strong {
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  h3 {
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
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
  .head,
  .actions,
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3) var(--space-4);
  }
  .head > :global(.end) {
    margin-inline-start: auto;
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  .short {
    max-width: 320px;
  }
  /* Read aloud or across a room, one computer against the other. */
  .code {
    font-family: var(--mono);
    font-size: calc(1.6 * var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
    letter-spacing: 0.12em;
  }
  .done {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    color: var(--success);
  }
  .alert {
    display: grid;
    grid-template-columns: auto 1fr;
    gap: var(--space-5);
    align-items: start;
    padding: 10px 12px;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .alert > :global(.icon) {
    margin-top: 1px;
    color: var(--danger);
  }
  code {
    padding: 0.1em 0.35em;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
  }
</style>
