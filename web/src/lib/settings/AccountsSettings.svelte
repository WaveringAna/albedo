<script lang="ts">
  import { SvelteMap } from 'svelte/reactivity';
  import SettingsPane from './SettingsPane.svelte';
  import {
    ApiError,
    models,
    patchSettingsGroup,
    readAuth,
    readSettingsGroup,
    clearAccountLimit,
    removeAccount,
    renameAccount,
    type Account,
    type Auth,
    type Model,
    type ProviderSettings,
    type ProviderSettingsPatch,
  } from '../api';
  import MenuButton from '../MenuButton.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
  import { modelName } from '../ui/modelEffort';
  import AgentForm from './AgentForm.svelte';
  import {
    agentChange,
    agentDraft,
    type AgentDraft,
    agentForms,
    fallbacksFor,
    generic,
    keyForms,
    providerLabel,
    services,
  } from './providers';
  import ConnectProvider from './ConnectProvider.svelte';
  import McpServersSection from './McpServersSection.svelte';
  import ProviderCard from './ProviderCard.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import SignInRow from './SignInRow.svelte';
  import {
    allLimited,
    clock,
    keyExpiry,
    keyName,
    moved,
    rotationModes,
    rotationPatch,
    serviceRotation,
    signIns,
    signOutConsequence,
    status,
    type Rotation,
  } from './accounts';

  // Accounts, grouped by the service they sign in to, then the ACP agents, API
  // keys and MCP servers. Rotation is shown and set per service (accounts.ts maps it onto
  // the daemon's profiles); profiles themselves, endpoints and protocols stay
  // under Advanced as the per-provider cards. The page owns the providers
  // settings group and its validator: every change is one conditional patch,
  // applied in order, and a change made elsewhere (412) reloads instead of
  // overwriting.
  let {
    active = true,
    onopen,
  }: { active?: boolean; onopen?: (section: string) => void } = $props();

  let base = $state.raw<{ etag: string; value: ProviderSettings } | null>(null);
  let auth = $state.raw<Auth | null>(null);
  const catalogs = new SvelteMap<string, { models?: Model[] | null }>();
  const opened = new SvelteMap<string, boolean>();
  let problem = $state('');
  let notice = $state('');
  let now = $state(Date.now());
  let queue: Promise<unknown> = Promise.resolve();

  /** A sign-in in progress, in its service's group; `again` keeps that account's place. */
  let adding = $state<{ extension: string; again?: string } | null>(null);
  /** The key/endpoint wizard: in the API keys group, or under Advanced with sign-ins too. */
  let connecting = $state<{
    where: 'keys' | 'agents' | 'advanced';
    option?: string | null;
    preset: {
      extension: string;
      account: string;
      endpoint?: string | null;
    } | null;
  } | null>(null);
  let editingAgent = $state<{
    name: string;
    draft: AgentDraft;
    model: string;
  } | null>(null);
  let removingAgent = $state<string | null>(null);
  let addMcp = $state(false);
  let menus = $state<Record<string, boolean>>({});
  let confirming = $state<string | null>(null);
  let renaming = $state<{ id: string; value: string } | null>(null);
  let busy = $state(false);
  let advancedOpen = $state(false);

  $effect(() => {
    if (!active) return;
    load();
    now = Date.now();
    const tick = setInterval(() => (now = Date.now()), 30_000);
    return () => clearInterval(tick);
  });

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);

  async function load() {
    try {
      const [settings, accounts] = await Promise.all([
        readSettingsGroup<ProviderSettings>('providers'),
        readAuth(),
      ]);
      catalogs.clear();
      base = settings;
      auth = accounts;
    } catch (error) {
      problem = message(error);
    }
  }

  /** After a sign-in or sign-out: the daemon may have made, joined or emptied profiles too. */
  async function reloadAuth() {
    try {
      auth = await readAuth();
    } catch (error) {
      problem = message(error);
    }
    try {
      base = await readSettingsGroup<ProviderSettings>('providers');
      catalogs.clear();
    } catch {
      /* keep what is shown */
    }
  }

  /** One change, after any still saving, against the newest validator. */
  function save(patch: ProviderSettingsPatch): Promise<boolean> {
    const run = queue.then(async () => {
      if (!base) return false;
      problem = '';
      notice = '';
      try {
        const saved = await patchSettingsGroup<ProviderSettings>(
          'providers',
          base.etag,
          patch,
        );
        base = { etag: saved.etag, value: saved.value };
        if (saved.warnings.length) notice = saved.warnings.join(' ');
        for (const [name, change] of Object.entries(patch.profiles ?? {}))
          if (
            !change ||
            'endpoint' in change ||
            'extension' in change ||
            'api_key' in change ||
            'agent' in change
          )
            catalogs.delete(name);
        for (const [from, to] of Object.entries(patch.renames ?? {})) {
          catalogs.delete(from);
          catalogs.delete(to);
        }
        if (patch.renames || patch.profiles)
          auth = await readAuth().catch(() => auth);
        return true;
      } catch (error) {
        if (error instanceof ApiError && error.status === 412) {
          await load();
          problem =
            'Account settings changed elsewhere; this page now shows them as they are. Nothing was overwritten.';
        } else problem = message(error);
        return false;
      }
    });
    queue = run.catch(() => {});
    return run;
  }

  async function accountAction(run: () => Promise<unknown>) {
    busy = true;
    problem = '';
    try {
      await run();
    } catch (error) {
      problem = message(error);
    } finally {
      await reloadAuth();
      busy = false;
    }
  }

  const profiles = $derived(base?.value.profiles ?? {});
  /** The setups a session can start on. */
  const chatting = $derived(
    Object.keys(profiles)
      .filter((name) => profiles[name].chat !== false)
      .sort(),
  );
  const accounts = $derived(auth?.accounts ?? []);
  const modelLogins = $derived(
    (auth?.providers ?? []).filter(
      (provider) =>
        provider.kind === 'model' &&
        provider.flows.some((flow) => flow === 'browser' || flow === 'manual'),
    ),
  );
  const loginFor = (extension: string) =>
    modelLogins.find((provider) => provider.id === extension);
  const serviceOf = (extension: string) =>
    services.find((service) => service.extension === extension);
  const serviceLabel = (id: string) =>
    serviceOf(id)?.label ?? providerLabel(id, loginFor(id)?.label);
  const leading = services.map((service) => service.extension);
  // The main three first, then any other sign-in service by name.
  const known = $derived([
    ...leading,
    ...[
      ...new Set([
        ...modelLogins.map((provider) => provider.id),
        ...accounts
          .filter((account) => account.kind === 'model')
          .map((account) => account.provider),
      ]),
    ]
      .filter((id) => !leading.includes(id))
      .sort((a, b) => serviceLabel(a).localeCompare(serviceLabel(b))),
  ]);
  const groups = $derived(
    known.filter(
      (extension) =>
        signIns(extension, accounts).length || adding?.extension === extension,
    ),
  );
  const unconnected = $derived(
    known.filter(
      (extension) => !groups.includes(extension) && loginFor(extension),
    ),
  );
  const keys = $derived(accounts.filter((account) => account.kind === 'key'));
  // Setups answering with a key saved on themselves: no account, but a key all the same.
  const keyedSetups = $derived(
    Object.keys(profiles)
      .filter(
        (name) =>
          profiles[name].has_key &&
          !profiles[name].account_id &&
          !profiles[name].account_ids?.length,
      )
      .sort(),
  );
  const agentSetups = $derived(
    Object.keys(profiles)
      .filter((name) => !!profiles[name].agent)
      .sort(),
  );
  const hasAntigravity = $derived(
    agentSetups.some((name) => profiles[name].agent?.flavor === 'antigravity'),
  );
  // The group's mark is Gemini's while every agent in it is Antigravity.
  const agentMark = $derived(
    agentSetups.length &&
      agentSetups.every(
        (name) => profiles[name].agent?.flavor === 'antigravity',
      )
      ? 'antigravity'
      : 'acp',
  );
  const showAgents = $derived(
    !!agentSetups.length || connecting?.where === 'agents',
  );
  const showKeys = $derived(
    !!keys.length || !!keyedSetups.length || connecting?.where === 'keys',
  );
  const firstRun = $derived(
    !!base &&
      !!auth &&
      !accounts.some((account) => account.kind !== 'service') &&
      !Object.keys(profiles).length &&
      !adding &&
      !connecting &&
      !addMcp,
  );
  const antigravity = agentForms.find((option) => option.id === 'agy')!;
  const albedo = keyForms.find((option) => option.id === 'albedo-proxy')!;
  const hasAlbedo = $derived(
    accounts.some((account) => account.provider === albedo.extension),
  );
  const blurb = (extension: string) =>
    serviceOf(extension)?.blurb ?? loginFor(extension)?.detail ?? '';

  /** Whether a service has a ready account: where to send someone whose service is all limited. */
  const ready = (extension: string) =>
    signIns(extension, accounts).some(
      (account) => status(account, now).kind === 'ready',
    );

  function setRotation(extension: string, order: string[], mode: Rotation) {
    if (!base) return;
    const patch = rotationPatch(extension, base.value, order, mode);
    if (patch.profiles) save(patch);
  }

  function rename() {
    if (!renaming || !renaming.value.trim()) return;
    const { id, value } = renaming;
    accountAction(async () => {
      await renameAccount(id, value.trim());
      renaming = null;
    });
  }

  function signOut(account: Account) {
    accountAction(async () => {
      await removeAccount(account.id);
      confirming = null;
    });
  }

  function clearLimit(account: Account) {
    accountAction(() => clearAccountLimit(account.id));
  }

  function act(account: Account, run: () => void) {
    menus[account.id] = false;
    run();
  }

  // Advanced: the per-provider cards, one per extension a setup uses, plus
  // model sign-ins nothing uses yet.
  const cards = $derived.by(() => {
    const out = new Map<string, string[]>();
    for (const [name, profile] of Object.entries(profiles))
      out.set(
        profile.extension,
        [...(out.get(profile.extension) ?? []), name].sort(),
      );
    for (const account of accounts)
      if (account.kind !== 'service' && !out.has(account.provider))
        out.set(account.provider, []);
    const preferred = base?.value.default_profile
      ? profiles[base.value.default_profile]?.extension
      : undefined;
    return [...out.entries()].sort(([a], [b]) =>
      a === preferred
        ? -1
        : b === preferred
          ? 1
          : providerLabel(a).localeCompare(providerLabel(b)),
    );
  });

  function optionLabel(name: string): string {
    const profile = profiles[name];
    if (profile.agent?.flavor === 'antigravity')
      return `Antigravity · ${modelName({ id: profile.model })}`;
    const siblings = Object.values(profiles).filter(
      (other) => other.extension === profile.extension,
    ).length;
    return siblings > 1 || generic(profile.extension)
      ? `${serviceLabel(profile.extension)} · ${name}`
      : `${serviceLabel(profile.extension)} · ${modelName({ id: profile.model })}`;
  }

  async function fetchModels(name: string) {
    const request = {};
    catalogs.set(name, request);
    const list = await models(name).catch(() => null);
    if (catalogs.get(name) === request) catalogs.set(name, { models: list });
  }

  function toggle(extension: string) {
    opened.set(extension, !opened.get(extension));
  }
  // A setup made or renamed while its card is open needs its model list.
  $effect(() => {
    for (const [extension, setups] of cards)
      if (opened.get(extension))
        for (const name of setups) if (!catalogs.has(name)) fetchModels(name);
  });

  function editSetup(name: string) {
    const extension = profiles[name].extension;
    advancedOpen = true;
    if (!opened.get(extension)) toggle(extension);
  }

  function startEditAgent(name: string) {
    const profile = profiles[name];
    if (!profile?.agent) return;
    removingAgent = null;
    editingAgent = {
      name,
      draft: agentDraft(profile.agent),
      model: profile.model,
    };
  }

  async function saveAgentEdit() {
    if (!editingAgent) return;
    const { name, draft, model } = editingAgent;
    const change = agentChange(draft);
    if (typeof change === 'string') {
      problem = change;
      return;
    }
    if (!model.trim()) {
      problem = 'enter a starting model';
      return;
    }
    busy = true;
    const ok = await save({
      profiles: { [name]: { agent: change, model: model.trim() } },
    });
    busy = false;
    if (ok) editingAgent = null;
  }

  async function removeAgentSetup(name: string) {
    busy = true;
    const ok = await save({
      profiles: { [name]: null },
      ...(base?.value.default_profile === name
        ? { default_profile: null }
        : {}),
    });
    busy = false;
    if (ok) {
      removingAgent = null;
      if (editingAgent?.name === name) editingAgent = null;
    }
  }
</script>

{#snippet dots()}<Icon name="ellipsis" />{/snippet}

{#snippet accountRow(
  account: Account,
  position: number,
  order: string[],
  mode: Rotation,
)}
  {@const state = status(account, now)}
  {@const expiry = keyExpiry(account, now)}
  {@const login = account.kind === 'model' ? loginFor(account.provider) : null}
  {@const rotating = order.length > 1}
  {@const env = account.source === 'env'}
  <li class="account" aria-label={account.label}>
    {#if renaming?.id === account.id}
      <form
        class="rename"
        onsubmit={(event) => {
          event.preventDefault();
          rename();
        }}
      >
        <label class="grow">
          <span class="sr">new name for {account.label}</span><Input
            size="sm"
            bind:value={renaming.value}
            maxlength={120}
            {@attach (node) => node.select()}
          />
        </label>
        <Button
          variant="primary"
          size="sm"
          type="submit"
          disabled={busy || !renaming.value.trim()}
        >
          save
        </Button><Button
          variant="ghost"
          size="sm"
          onclick={() => (renaming = null)}
        >
          cancel
        </Button>
      </form>
    {:else}
      <div class="line">
        {#if rotating}<span class="rank" aria-label={`number ${position + 1}`}>
            {position + 1}
          </span>{/if}
        {#if account.kind === 'key'}<ProviderIcon
            name={iconFor({
              extension: account.provider,
              endpoint: account.endpoint,
            })}
            label={keyName(account)}
            size={14}
          />{/if}
        <span class="who">
          <strong>{account.label}</strong>{#if account.plan}<Badge>
              {account.plan}
            </Badge>{:else if account.kind === 'key' && keyName(account).toLowerCase() !== account.label.toLowerCase()}<Badge>
              {keyName(account)}
            </Badge>{/if}{#if env}<Badge>from environment</Badge>{/if}
        </span>
        {#if state.kind === 'sign-in' && login && adding?.again !== account.id}<Button
            variant="primary"
            size="sm"
            onclick={() =>
              (adding = { extension: account.provider, again: account.id })}
          >
            sign in again
          </Button>{/if}
        <span
          class="state {state.kind}"
          class:fixable={state.kind === 'sign-in' &&
            !!login &&
            adding?.again !== account.id}
        >
          {state.text}
        </span>
        {#if state.kind === 'limited'}<Button
            size="sm"
            class="lift"
            disabled={busy}
            aria-label={`Clear the limit on ${account.label}`}
            title="Try this account again now, if the provider lifted its limit early"
            onclick={() => clearLimit(account)}
          >
            clear
          </Button>{/if}
        {#if !env}
          <MenuButton
            label={`Actions for ${account.label}`}
            icon={dots}
            bind:open={
              () => menus[account.id] ?? false,
              (open) => (menus[account.id] = open)
            }
          >
            {#if rotating && position > 0}<li>
                <button
                  onclick={() =>
                    act(account, () =>
                      setRotation(
                        account.provider,
                        moved(order, account.id, -1),
                        mode,
                      ),
                    )}
                >
                  move up
                </button>
              </li>{/if}
            {#if rotating && position < order.length - 1}<li>
                <button
                  onclick={() =>
                    act(account, () =>
                      setRotation(
                        account.provider,
                        moved(order, account.id, 1),
                        mode,
                      ),
                    )}
                >
                  move down
                </button>
              </li>{/if}
            <li>
              <button
                onclick={() =>
                  act(
                    account,
                    () => (renaming = { id: account.id, value: account.label }),
                  )}
              >
                rename
              </button>
            </li>
            {#if login}<li>
                <button
                  onclick={() =>
                    act(
                      account,
                      () =>
                        (adding = {
                          extension: account.provider,
                          again: account.id,
                        }),
                    )}
                >
                  sign in again
                </button>
              </li>{/if}
            <li>
              <button
                class="danger"
                onclick={() => act(account, () => (confirming = account.id))}
              >
                sign out…
              </button>
            </li>
          </MenuButton>
        {/if}
      </div>
      {#if expiry}<p class="expiry" class:expired={expiry.expired}>
          <time datetime={account.expires_at}>
            {expiry.expired ? 'expired' : expiry.relative} · {expiry.exact}
          </time>
        </p>{/if}
    {/if}
    {#if confirming === account.id}
      <div class="confirm" role="group" aria-label="Confirm sign-out">
        <Icon name="circle-alert" />
        <p>
          <strong>sign out {account.label}?</strong>
          {signOutConsequence(account, accounts)}
        </p>
        <div class="actions">
          <Button size="sm" onclick={() => (confirming = null)}>keep</Button>
          <Button
            variant="danger"
            size="sm"
            solid
            disabled={busy}
            onclick={() => signOut(account)}
          >
            sign out
          </Button>
        </div>
      </div>
    {/if}
    {#if adding?.again === account.id && login}
      <SignInRow
        provider={login}
        title={`Finish signing in to ${serviceLabel(account.provider)} in your browser`}
        hint={`${account.label} keeps its place.`}
        ondone={async () => {
          adding = null;
          await reloadAuth();
        }}
        oncancel={() => (adding = null)}
      />
    {/if}
  </li>
{/snippet}

<SettingsPane>
  {#if notice}<div class="banner" role="status">
      <Icon name="info" /><span>{notice}</span>
    </div>{/if}
  {#if problem}<div class="banner bad" role="alert">
      <Icon name="circle-alert" /><span>{problem}</span>
    </div>{/if}

  {#if !base || !auth}<p class="muted">loading accounts…</p>
  {:else if firstRun}
    <div class="first">
      <h3>connect a provider</h3>
      <div class="big">
        {#each unconnected as extension (extension)}
          {@const label = serviceLabel(extension)}
          <button onclick={() => (adding = { extension })}>
            <ProviderIcon name={iconFor({ extension })} {label} size={22} />
            <span class="text">
              <strong>{label}</strong>
              {#if blurb(extension)}<span>{blurb(extension)}</span>{/if}
            </span>
          </button>
        {/each}
        <button
          onclick={() =>
            (connecting = {
              where: 'keys',
              option: albedo.id,
              preset: null,
            })}
        >
          <ProviderIcon
            name={iconFor({ option: albedo.id })}
            label={albedo.label}
            size={22}
          />
          <span class="text">
            <strong>{albedo.label}</strong>
            <span>{albedo.detail}</span>
          </span>
        </button>
        <button
          onclick={() =>
            (connecting = { where: 'agents', option: 'agy', preset: null })}
        >
          <ProviderIcon
            name="antigravity"
            label={antigravity.label}
            size={22}
          />
          <span class="text">
            <strong>{antigravity.label}</strong>
            <span>{antigravity.detail}</span>
          </span>
        </button>
      </div>
      <div class="first-more">
        <Button
          variant="ghost"
          size="sm"
          onclick={() =>
            (connecting = { where: 'agents', option: 'acp', preset: null })}
        >
          <ProviderIcon name="acp" label="Other ACP agent" size={14} bare />
          other ACP agent
        </Button>
        <Button
          variant="ghost"
          size="sm"
          icon="key-round"
          onclick={() => (connecting = { where: 'keys', preset: null })}
        >
          API key or endpoint
        </Button>
        <Button variant="ghost" size="sm" onclick={() => (addMcp = true)}>
          <ProviderIcon name="mcp" label="MCP servers" size={14} bare />
          add an MCP server
        </Button>
      </div>
    </div>
  {:else}
    {#each groups as extension (extension)}
      {@const label = serviceLabel(extension)}
      {@const rotation = serviceRotation(extension, base.value, accounts)}
      {@const order = rotation.order.map((account) => account.id)}
      {@const rotating = order.length > 1}
      {@const settable = !!rotationPatch(
        extension,
        base.value,
        order,
        'failover',
      ).profiles}
      {@const back = allLimited(rotation.order, now)}
      {@const login = loginFor(extension)}
      {@const elsewhere = groups.find(
        (other) => other !== extension && ready(other),
      )}
      <section class="service" aria-label={label}>
        <header class="head">
          <ProviderIcon name={iconFor({ extension })} {label} size={18} />
          <div class="title">
            <h3>{label}</h3>
            {#if blurb(extension)}<p class="blurb">{blurb(extension)}</p>{/if}
          </div>
          {#if rotating}
            <span class="segments">
              <Segmented
                label={`How ${label} uses its accounts`}
                options={rotationModes.map((mode) => ({
                  value: mode.id,
                  label: mode.label,
                }))}
                bind:value={
                  () => rotation.mode,
                  (mode) =>
                    mode !== rotation.mode &&
                    setRotation(extension, order, mode)
                }
                disabled={!settable}
                title={settable
                  ? undefined
                  : 'Every setup of this service picks its own account; change it under Advanced'}
              />
            </span>
          {/if}
        </header>
        {#if rotating}<p class="mode">
            {rotationModes.find((mode) => mode.id === rotation.mode)?.detail}.
          </p>{/if}
        {#if serviceOf(extension)?.note}<p class="mode">
            {serviceOf(extension)?.note}
          </p>{/if}
        {#if back}
          <div class="banner warn" role="status">
            <Icon name="triangle-alert" />
            <span>
              All {label} accounts are limited. The first one is back at
              <strong>{clock(back, now)}</strong>.
              {#if elsewhere}Until then, pick a {serviceLabel(elsewhere)} model in
                <code>/model</code>.{:else}Sessions on {label} wait until then, or
                pick another service's model in <code>/model</code>.{/if}
            </span>
          </div>
        {/if}
        <ol class="accounts">
          {#each rotation.order as account, position (account.id)}
            {@render accountRow(account, position, order, rotation.mode)}
          {/each}
        </ol>
        {#if adding?.extension === extension && !adding.again && login}
          <SignInRow
            provider={login}
            title={`Finish signing in to ${label} in your browser`}
            hint={order.length
              ? (serviceOf(extension)?.again ??
                `It joins as #${order.length + 1}.`)
              : 'Your browser opened the sign-in page.'}
            ondone={async () => {
              adding = null;
              await reloadAuth();
            }}
            oncancel={() => (adding = null)}
          />
        {:else if login}
          <div class="add">
            <Button
              variant="ghost"
              size="sm"
              icon="plus"
              disabled={!!adding}
              onclick={() => (adding = { extension })}
            >
              add another {label} account
            </Button>
          </div>
        {/if}
      </section>
    {/each}

    {#if showAgents}
      <section class="service" aria-label="ACP agents">
        <header class="head">
          <ProviderIcon name={agentMark} label="ACP agents" size={18} />
          <div class="title">
            <h3>ACP agents</h3>
            <p class="blurb">Antigravity and other agents that speak ACP</p>
          </div>
        </header>
        {#if agentSetups.length}
          <ol class="accounts">
            {#each agentSetups as name (name)}
              {@const profile = profiles[name]}
              {@const agent = profile.agent!}
              {@const isAntigravity = agent.flavor === 'antigravity'}
              {@const title =
                isAntigravity && name === 'agy' ? 'Antigravity' : name}
              {@const isDefault = base.value.default_profile === name}
              <li class="account" aria-label={title}>
                <div class="line">
                  <ProviderIcon
                    name={iconFor({ extension: 'acp', flavor: agent.flavor })}
                    label={title}
                    size={14}
                  />
                  <span class="who">
                    <strong>{title}</strong>
                    {#if isAntigravity && name !== 'agy'}<Badge>
                        Antigravity
                      </Badge>{/if}
                    {#if isDefault}<Badge tone="accent">default</Badge>{/if}
                    <Badge>{modelName({ id: profile.model })}</Badge>
                    {#if agent.command.length}<code>
                        {agent.command.join(' ')}
                      </code>{/if}
                  </span>
                  <span class="row-actions">
                    <Button
                      variant="ghost"
                      size="sm"
                      disabled={busy}
                      aria-expanded={editingAgent?.name === name}
                      onclick={() =>
                        editingAgent?.name === name
                          ? (editingAgent = null)
                          : startEditAgent(name)}
                    >
                      {editingAgent?.name === name ? 'close' : 'edit'}
                    </Button>
                    <Button
                      variant="ghost"
                      size="sm"
                      disabled={busy}
                      aria-expanded={removingAgent === name}
                      onclick={() => {
                        editingAgent = null;
                        removingAgent = removingAgent === name ? null : name;
                      }}
                    >
                      remove
                    </Button>
                  </span>
                </div>
                {#if editingAgent?.name === name}
                  <form
                    class="agent-edit"
                    onsubmit={(event) => {
                      event.preventDefault();
                      saveAgentEdit();
                    }}
                  >
                    <Field label="starting model" required>
                      {#snippet control({ id, describedby, invalid })}
                        <Input
                          {id}
                          aria-describedby={describedby}
                          aria-invalid={invalid}
                          bind:value={editingAgent!.model}
                          spellcheck="false"
                          required
                        />
                      {/snippet}
                    </Field>
                    <AgentForm
                      bind:draft={editingAgent.draft}
                      fallbacks={fallbacksFor(profiles, name)}
                      editing
                    />
                    <div class="actions">
                      <Button variant="primary" type="submit" disabled={busy}>
                        save changes
                      </Button>
                      <Button
                        variant="ghost"
                        onclick={() => (editingAgent = null)}
                      >
                        cancel
                      </Button>
                    </div>
                  </form>
                {:else if removingAgent === name}
                  <div
                    class="confirm"
                    role="group"
                    aria-label="Confirm removing ACP agent"
                  >
                    <Icon name="circle-alert" />
                    <p>
                      <strong>Remove {title}?</strong> Sessions keep their history.
                    </p>
                    <div class="actions">
                      <Button size="sm" onclick={() => (removingAgent = null)}>
                        keep
                      </Button>
                      <Button
                        variant="danger"
                        size="sm"
                        solid
                        disabled={busy}
                        onclick={() => removeAgentSetup(name)}
                      >
                        remove
                      </Button>
                    </div>
                  </div>
                {/if}
              </li>
            {/each}
          </ol>
        {/if}
        {#if connecting?.where === 'agents'}
          {#key connecting.option ?? 'choose'}
            <ConnectProvider
              providers={auth.providers}
              settings={base.value}
              {save}
              {reloadAuth}
              agentsOnly
              startOption={connecting.option ?? null}
              preset={null}
              onclose={() => (connecting = null)}
            />
          {/key}
        {:else}
          <div class="add">
            {#if !hasAntigravity}
              <Button
                variant="ghost"
                size="sm"
                onclick={() =>
                  (connecting = {
                    where: 'agents',
                    option: 'agy',
                    preset: null,
                  })}
              >
                <ProviderIcon
                  name="antigravity"
                  label="Antigravity"
                  size={14}
                  bare
                />
                add Antigravity
              </Button>
            {/if}
            <Button
              variant="ghost"
              size="sm"
              icon="plus"
              onclick={() =>
                (connecting = {
                  where: 'agents',
                  option: hasAntigravity ? null : 'acp',
                  preset: null,
                })}
            >
              add {agentSetups.length ? 'another' : 'an'} ACP agent
            </Button>
          </div>
        {/if}
      </section>
    {/if}

    {#if showKeys}
      <section class="service" aria-label="API keys">
        <header class="head">
          <span class="key-mark"><Icon name="key-round" size={18} /></span>
          <div class="title">
            <h3>API keys</h3>
            <p class="blurb">
              OpenRouter, Mistral, Bedrock, any compatible URL
            </p>
          </div>
        </header>
        <ol class="accounts">
          {#each keys as account (account.id)}
            {@render accountRow(account, 0, [], 'failover')}
          {/each}
          {#each keyedSetups as name (name)}
            {@const profile = profiles[name]}
            <li class="account" aria-label={name}>
              <div class="line">
                <ProviderIcon
                  name={iconFor({
                    extension: profile.extension,
                    endpoint: profile.endpoint,
                  })}
                  label={name}
                  size={14}
                />
                <span class="who">
                  <strong>{name}</strong><Badge>
                    {providerLabel(profile.extension)}
                  </Badge>
                </span>
                <span class="state">key saved on this setup</span>
                <span class="row-actions">
                  <Button
                    variant="ghost"
                    size="sm"
                    onclick={() => editSetup(name)}
                  >
                    edit
                  </Button>
                </span>
              </div>
            </li>
          {/each}
        </ol>
        {#if connecting?.where === 'keys'}
          {#key connecting.option ?? 'choose'}
            <ConnectProvider
              providers={auth.providers}
              settings={base.value}
              {save}
              {reloadAuth}
              keysOnly
              startOption={connecting.option ?? null}
              preset={null}
              onclose={() => (connecting = null)}
            />
          {/key}
        {:else}
          <div class="add">
            <Button
              variant="ghost"
              size="sm"
              icon="plus"
              onclick={() => (connecting = { where: 'keys', preset: null })}
            >
              add a key
            </Button>
          </div>
        {/if}
      </section>
    {/if}

    <McpServersSection
      {active}
      startAdding={addMcp}
      {onopen}
      onaddclose={() => (addMcp = false)}
    />

    {#if unconnected.length || !hasAlbedo || !showKeys || !showAgents}
      <section class="more" aria-label="Not connected">
        <h4>not connected</h4>
        <div class="actions">
          {#each unconnected as extension (extension)}<Button
              disabled={!!adding}
              aria-label={`sign in to ${serviceLabel(extension)}`}
              onclick={() => (adding = { extension })}
            >
              <ProviderIcon
                name={iconFor({ extension })}
                label={serviceLabel(extension)}
                size={16}
                bare
              />
              {serviceLabel(extension)}
            </Button>{/each}
          {#if !hasAlbedo}<Button
              onclick={() =>
                (connecting = {
                  where: 'keys',
                  option: albedo.id,
                  preset: null,
                })}
            >
              <ProviderIcon
                name={iconFor({ option: albedo.id })}
                label={albedo.label}
                size={16}
                bare
              />
              {albedo.label}
            </Button>{/if}
          {#if !showAgents}
            <Button
              onclick={() =>
                (connecting = { where: 'agents', option: 'agy', preset: null })}
            >
              <ProviderIcon
                name="antigravity"
                label="Antigravity"
                size={16}
                bare
              />
              Antigravity
            </Button>
            <Button
              onclick={() =>
                (connecting = { where: 'agents', option: 'acp', preset: null })}
            >
              <ProviderIcon name="acp" label="Other ACP agent" size={16} bare />
              other ACP agent
            </Button>
          {/if}
          {#if !showKeys}<Button
              icon="key-round"
              onclick={() => (connecting = { where: 'keys', preset: null })}
            >
              API key
            </Button>{/if}
        </div>
      </section>
    {/if}

    {#if chatting.length}
      <div class="start">
        <Field
          label="new sessions start on"
          help="Choosing a model with /model changes this too."
        >
          {#snippet control({ id, describedby })}
            <Select
              {id}
              aria-describedby={describedby}
              value={base!.value.default_profile ?? ''}
              onchange={(event) =>
                save({ default_profile: event.currentTarget.value || null })}
            >
              {#if !base!.value.default_profile}<option value="">
                  nothing chosen
                </option>{/if}
              {#each chatting as name (name)}<option value={name}>
                  {optionLabel(name)}
                </option>{/each}
            </Select>
          {/snippet}
        </Field>
      </div>
    {/if}
  {/if}

  {#if base && auth}
    <details class="advanced" bind:open={advancedOpen}>
      <summary>
        <Icon name="chevron-right" class="chev" />advanced
        <span class="note">endpoints, protocols, named setups</span>
      </summary>
      <div class="advanced-body">
        <p class="hint">
          Each setup is a named way to reach a provider: its endpoint, protocol,
          model and reasoning, and which accounts it uses. A setup pinned to one
          account here keeps it whatever its service's rotation says.
        </p>
        {#if connecting?.where === 'advanced'}
          <ConnectProvider
            providers={auth.providers}
            settings={base.value}
            {save}
            {reloadAuth}
            preset={connecting.preset}
            onclose={() => (connecting = null)}
          />
        {/if}
        <div class="cards">
          {#each cards as [extension, setups] (extension)}
            <ProviderCard
              {extension}
              {setups}
              settings={base.value}
              {accounts}
              login={loginFor(extension)}
              {catalogs}
              open={!!opened.get(extension)}
              ontoggle={() => toggle(extension)}
              {save}
              {reloadAuth}
              onproblem={(text) => (problem = text)}
              onsetup={(account, endpoint) => {
                connecting = {
                  where: 'advanced',
                  preset: { extension, account, endpoint },
                };
              }}
            />
          {:else}
            <p class="hint">No setups yet.</p>
          {/each}
        </div>
        {#if connecting?.where !== 'advanced'}<div class="actions">
            <Button
              icon="plus"
              onclick={() => (connecting = { where: 'advanced', preset: null })}
            >
              connect a provider
            </Button>
          </div>{/if}
      </div>
    </details>
  {/if}
</SettingsPane>

<style>
  p {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  .faint {
    color: var(--faint);
  }
  .hint {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  code {
    padding: 1px 4px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
  }
  /* a command among a row's badges: the badges' height and ink colour */
  .who code {
    display: inline-flex;
    align-items: center;
    height: var(--h-xs);
    padding: 0 6px;
    color: var(--muted);
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  h4 {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .grow {
    flex: 1;
    min-width: 0;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  /* an alert: icon, words, a tone ground */
  .banner {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr);
    gap: var(--space-5);
    align-items: start;
    padding: 10px 12px;
    line-height: 1.5;
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .banner > :global(.icon) {
    margin-top: 2px;
    color: var(--muted);
  }
  .bad {
    background: var(--danger-soft);
  }
  .bad > :global(.icon) {
    color: var(--danger);
  }
  .banner.warn {
    background: var(--warning-soft);
  }
  .banner.warn > :global(.icon) {
    color: var(--warning);
  }

  /* one service: its mark, name and models, how it rotates, its accounts */
  .service {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    min-width: 0;
    padding: var(--space-6);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4) var(--space-5);
  }
  .title {
    flex: 1 1 160px;
    min-width: 0;
  }
  .blurb {
    margin-top: 2px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .key-mark {
    display: inline-grid;
    flex: none;
    place-items: center;
    width: 28px;
    height: 28px;
    background: var(--field);
    border-radius: var(--r-md);
  }
  .segments {
    display: flex;
  }
  .mode {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .accounts {
    display: flex;
    flex-direction: column;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .account {
    display: flex;
    flex-direction: column;
    min-width: 0;
  }
  .account + .account {
    border-top: 1px solid var(--line);
  }
  .account > :is(.confirm, .agent-edit, :global(.pending)) {
    margin-bottom: var(--space-4);
  }
  .line,
  .rename {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    min-width: 0;
    min-height: 40px;
  }
  .rank {
    display: grid;
    flex: none;
    place-items: center;
    width: var(--h-xs);
    height: var(--h-xs);
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    font-variant-numeric: tabular-nums;
    background: var(--accent-soft);
    border-radius: var(--r-full);
  }
  .who {
    display: flex;
    flex: 1;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2) var(--space-4);
    min-width: 0;
    padding-block: var(--space-3);
    overflow-wrap: anywhere;
  }
  .who strong {
    font-weight: var(--weight-medium);
  }
  .row-actions {
    display: flex;
    flex: none;
    gap: var(--space-2);
  }
  /* quiet controls at a card's edge hang into its padding by their own
     inset, so their ink meets the card's 16px edge like the text above */
  :is(.row-actions, .rename) > :global(.btn[data-variant='ghost']:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  /* the ellipsis's last dot ends 2.5px inside its 14px box */
  .line > :global(.menu:last-child > .btn) {
    margin-inline-end: calc(-1 * var(--inset) - 2.5px);
  }
  /* the buttons' line box sits (24px - 1lh) / 2 above their bottom; pulling
     the row down by that keeps the card's last ink 16px from its edge */
  .add {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-2);
    margin-block-end: calc((1lh - var(--h-sm)) / 2);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* the plus's strokes start 3px inside its 14px box */
  .add > :global(.btn:first-child) {
    margin-inline-start: calc(-1 * var(--inset) - 3px);
  }
  .head + :global(.connect) {
    padding-top: 0;
    border-top: 0;
  }
  .agent-edit {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding-top: var(--space-2);
  }
  .agent-edit :global(.input) {
    max-width: 320px;
  }
  .state {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
  }
  .state.limited {
    color: var(--warning);
  }
  .state.sign-in {
    color: var(--danger);
  }
  .expiry {
    margin: calc(-1 * var(--space-3)) 0 var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .expiry.expired {
    color: var(--danger);
  }
  .rename label {
    display: flex;
    flex: 1 1 200px;
  }
  /* a danger alert that asks before something goes */
  .confirm {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) auto;
    gap: var(--space-2) var(--space-5);
    align-items: start;
    padding: 10px 12px;
    line-height: 1.5;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .confirm > :global(.icon) {
    margin-top: 2px;
    color: var(--danger);
  }
  .confirm p {
    color: color-mix(in oklab, var(--text) 88%, var(--surface));
  }
  .confirm strong {
    margin-inline-end: var(--space-2);
    font-weight: var(--weight-strong);
  }
  .confirm .actions {
    align-self: center;
    flex-wrap: nowrap;
  }

  .more {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    padding-top: var(--space-2);
  }
  .first {
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    gap: var(--space-4);
  }
  .first-more {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-2);
  }
  .first-more > :global(.btn:first-child) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  .big {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(190px, 1fr));
    gap: var(--space-5);
    width: 100%;
    margin: var(--space-4) 0 var(--space-2);
  }
  /* a pressable card: lifts a pixel under the pointer */
  .big button {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    padding: var(--space-5) var(--space-6);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    cursor: pointer;
    transition:
      transform var(--dur-quick) var(--ease-out),
      box-shadow var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .big button:hover {
      box-shadow: var(--float);
      transform: translateY(-1px);
    }
  }
  .big button:active {
    transform: var(--press);
  }
  .text {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
  }
  .text strong {
    font-weight: var(--weight-medium);
  }
  .text > span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }

  .start {
    padding-top: var(--space-7);
    border-top: 1px solid var(--line);
  }
  .start :global(.select) {
    max-width: 320px;
  }

  .advanced {
    padding-top: var(--space-5);
    border-top: 1px solid var(--line);
  }
  .advanced summary {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: fit-content;
    min-height: 44px;
    font-weight: var(--weight-medium);
    list-style: none;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .advanced summary::-webkit-details-marker {
    display: none;
  }
  .advanced summary :global(.chev) {
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .advanced[open] > summary :global(.chev) {
    transform: rotate(90deg);
  }
  .advanced summary .note {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-regular);
  }
  .advanced-body {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding-bottom: var(--space-6);
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
  }

  /* MenuButton's list: a few short actions */
  .account :global(.list) {
    width: 190px;
  }
  .account :global(li > button.danger) {
    color: var(--danger);
  }
  @media (prefers-reduced-motion: reduce) {
    .big button,
    .advanced summary :global(.chev) {
      transition: none;
    }
    .big button:is(:hover, :active) {
      transform: none;
    }
  }
  @container settings (max-width: 520px) {
    .segments {
      width: 100%;
    }
    .segments > :global(.segmented) {
      flex: 1;
    }
    .segments > :global(.segmented > button) {
      flex: 1;
      justify-content: center;
      padding-inline: var(--space-2);
    }
    /* A long status and its clear button take a line of their own. */
    .line {
      flex-wrap: wrap;
      gap: var(--space-2) var(--space-4);
    }
    .who {
      flex-basis: 8em;
    }
    .state,
    .line > :global(.lift) {
      margin-inline-start: auto;
    }
    .state {
      white-space: normal;
      text-align: end;
    }
    /* Sign in again says it already. */
    .state.fixable {
      display: none;
    }
    .confirm {
      grid-template-columns: auto minmax(0, 1fr);
    }
    .confirm .actions {
      grid-column: 2;
    }
  }
</style>
