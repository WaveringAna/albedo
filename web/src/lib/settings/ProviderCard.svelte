<script lang="ts">
  import {
    clearAccountLimit,
    removeAccount,
    renameAccount,
    saveKeyAccount,
    type Account,
    type LoginProvider,
    type Model,
    type ProviderSettings,
    type ProviderSettingsPatch,
  } from '../api';
  import {
    effortChoices,
    effortName,
    modelName,
    profileOverride,
  } from '../ui/modelEffort';
  import AgentForm from './AgentForm.svelte';
  import {
    accountsFor,
    accountUse,
    agentChange,
    agentDraft,
    type AgentDraft,
    automatic,
    fallbacksFor,
    freeName,
    generic,
    keyAccountExtensions,
    type Profile,
    providerLabel,
    validName,
  } from './providers';
  import SignIn from './SignIn.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';

  // One provider: its setups (daemon profiles) and its accounts. A provider
  // with one setup shows no setup names; a second setup, or a generic
  // provider, shows them as rows. Every control saves when changed, through
  // the page's `save`, which owns the settings validator.
  let {
    extension,
    setups,
    settings,
    accounts,
    login,
    catalogs,
    open,
    ontoggle,
    save,
    reloadAuth,
    onproblem,
    onsetup,
  }: {
    extension: string;
    setups: string[];
    settings: ProviderSettings;
    accounts: Account[];
    login: LoginProvider | undefined;
    catalogs: ReadonlyMap<string, { models?: Model[] | null }>;
    open: boolean;
    ontoggle: () => void;
    save: (patch: ProviderSettingsPatch) => Promise<boolean>;
    reloadAuth: () => Promise<void>;
    onproblem: (message: string) => void;
    onsetup: (account: string, endpoint?: string | null) => void;
  } = $props();

  const label = $derived(providerLabel(extension, login?.label));
  // An external agent runs these setups: each has a command instead of
  // accounts, and shows by name because each can be a different agent.
  const runsAgents = $derived(
    setups.some((name) => settings.profiles[name].agent),
  );
  const named = $derived(setups.length > 1 || generic(extension) || runsAgents);
  const own = $derived(
    accounts.filter((account) => account.provider === extension),
  );
  const profile = (name: string): Profile => settings.profiles[name];

  let removing = $state<{ name: string; next: string | null } | null>(null);
  let renaming = $state<{ name: string; value: string } | null>(null);
  let copying = $state<{ from: string; value: string } | null>(null);
  let advanced = $state<
    Record<
      string,
      {
        endpoint: string;
        protocol: string;
        project: string;
        location: string;
        key: string;
      }
    >
  >({});
  let agents = $state<Record<string, AgentDraft>>({});
  let signingIn = $state(false);
  let addingKey = $state<{
    endpoint: string;
    key: string;
    label: string;
  } | null>(null);
  let accountRename = $state<{ id: string; value: string } | null>(null);
  let accountRemove = $state<string | null>(null);
  let busy = $state(false);

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);
  const accountLabel = (id: string) =>
    accounts.find((account) => account.id === id)?.label ??
    'an account that was removed';

  function accountText(name: string): string {
    const p = profile(name);
    if (p.agent) return p.agent.command.join(' ');
    const use = accountUse(p);
    if (use.kind === 'pin') return accountLabel(use.id);
    if (use.kind === 'rotate')
      return `${use.ids.length} accounts, ${
        p.rotation === 'spread'
          ? 'each new session on the next'
          : p.rotation === 'first'
            ? 'only the first'
            : 'switching when one is limited'
      }`;
    return automatic(p, accounts);
  }

  function limited(account: Account): string {
    if (!account.limited_until) return '';
    const until = new Date(account.limited_until);
    if (Number.isNaN(until.getTime()) || until.getTime() < Date.now())
      return '';
    const today = until.toDateString() === new Date().toDateString();
    return `limited until ${until.toLocaleString([], today ? { hour: 'numeric', minute: '2-digit' } : { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })}`;
  }

  function warning(name: string): string {
    const use = accountUse(profile(name));
    const ids =
      use.kind === 'pin'
        ? [use.id]
        : use.kind === 'rotate'
          ? use.ids
          : accountsFor(profile(name), accounts)
              .slice(0, 1)
              .map((account) => account.id);
    const notes = ids
      .map((id) => accounts.find((account) => account.id === id))
      .filter((account): account is Account => !!account)
      .map(limited)
      .filter(Boolean);
    if (use.kind === 'rotate')
      return notes.length === ids.length && notes.length
        ? 'every account is limited'
        : '';
    return notes[0] ?? '';
  }

  const efforts = (name: string) =>
    catalogs
      .get(name)
      ?.models?.find((model) => model.id === profile(name).model)?.efforts ??
    null;

  async function chooseModel(name: string, model: string) {
    const effort = profile(name).effort;
    await save({ profiles: { [name]: { model, effort } } });
  }

  function chooseAccount(name: string, value: string) {
    return save({
      profiles: {
        [name]:
          value === 'auto'
            ? { account_id: null, account_ids: null }
            : { account_id: value, account_ids: null },
      },
    });
  }

  function setRotation(name: string, on: boolean) {
    const p = profile(name);
    const choices = accountsFor(p, accounts).map((account) => account.id);
    if (on) {
      const first =
        p.account_id && choices.includes(p.account_id) ? [p.account_id] : [];
      return save({
        profiles: {
          [name]: {
            account_id: null,
            account_ids: [
              ...first,
              ...choices.filter((id) => !first.includes(id)),
            ],
          },
        },
      });
    }
    return save({
      profiles: {
        [name]: { account_ids: null, account_id: p.account_ids?.[0] ?? null },
      },
    });
  }

  function rotate(name: string, ids: string[]) {
    if (!ids.length)
      return save({
        profiles: { [name]: { account_ids: null, account_id: null } },
      });
    return save({
      profiles: { [name]: { account_id: null, account_ids: ids } },
    });
  }

  function move(ids: string[], id: string, by: number): string[] {
    const at = ids.indexOf(id),
      to = at + by;
    if (at < 0 || to < 0 || to >= ids.length) return ids;
    const next = [...ids];
    [next[at], next[to]] = [next[to], next[at]];
    return next;
  }

  function openAdvanced(name: string) {
    const p = profile(name);
    advanced = {
      ...advanced,
      [name]: {
        endpoint: p.endpoint ?? '',
        protocol: p.protocol,
        project: p.project ?? '',
        location: p.location ?? '',
        key: '',
      },
    };
  }

  async function saveAdvanced(name: string) {
    const draft = advanced[name];
    const p = profile(name);
    const change: NonNullable<ProviderSettingsPatch['profiles']>[string] = {};
    if ((draft.endpoint.trim() || null) !== p.endpoint)
      change.endpoint = draft.endpoint.trim() || null;
    if (draft.protocol !== p.protocol)
      change.protocol = draft.protocol as Profile['protocol'];
    if ((draft.project.trim() || null) !== p.project)
      change.project = draft.project.trim() || null;
    if ((draft.location.trim() || null) !== p.location)
      change.location = draft.location.trim() || null;
    if (draft.key.trim()) change.api_key = draft.key.trim();
    if (!Object.keys(change).length) return;
    if (await save({ profiles: { [name]: change } })) {
      advanced[name].key = '';
      if (change.api_key) await reloadAuth();
    }
  }

  function openAgent(name: string) {
    agents = { ...agents, [name]: agentDraft(profile(name).agent) };
  }

  async function saveAgent(name: string) {
    const change = agentChange(agents[name], profile(name).agent);
    if (typeof change === 'string') return onproblem(change);
    await save({ profiles: { [name]: { agent: change } } });
  }

  async function remove() {
    if (!removing) return;
    const { name, next } = removing;
    const patch: ProviderSettingsPatch = { profiles: { [name]: null } };
    if (settings.default_profile === name) patch.default_profile = next;
    if (await save(patch)) removing = null;
  }

  async function rename() {
    if (
      !renaming ||
      !validName(renaming.value) ||
      renaming.value === renaming.name
    )
      return;
    if (await save({ renames: { [renaming.name]: renaming.value } }))
      renaming = null;
  }

  async function copy() {
    if (
      !copying ||
      !validName(copying.value) ||
      Object.hasOwn(settings.profiles, copying.value)
    )
      return;
    const p = profile(copying.from);
    const fresh = {
      extension: p.extension,
      model: p.model,
      effort: p.effort,
      protocol: p.protocol,
      endpoint: p.endpoint,
      image_edge: p.image_edge,
      account_id: p.account_id,
      account_ids: p.account_ids,
      project: p.project,
      location: p.location,
      ...(p.api ? { api: p.api } : {}),
    };
    if (await save({ profiles: { [copying.value]: fresh } })) copying = null;
  }

  async function accountAction(run: () => Promise<unknown>) {
    busy = true;
    try {
      await run();
      await reloadAuth();
    } catch (error) {
      onproblem(message(error));
      await reloadAuth();
    } finally {
      busy = false;
    }
  }

  async function addKey() {
    if (!addingKey || !addingKey.key.trim() || !addingKey.endpoint.trim())
      return;
    const { endpoint, key, label: name } = addingKey;
    await accountAction(async () => {
      await saveKeyAccount(extension, endpoint.trim(), key.trim(), name.trim());
      addingKey = null;
    });
  }

  const others = $derived(
    Object.keys(settings.profiles)
      .filter((name) => !removing || name !== removing.name)
      .sort(),
  );
  const usedBy = (account: Account) => [
    ...account.selected_by_profiles,
    ...account.rotated_by_profiles.map((name) => `${name} (rotation)`),
  ];
  const keyEndpoint = $derived(
    setups.map(profile).find((p) => p.endpoint)?.endpoint ?? '',
  );
  function modelDefaultFor(profile: string, model: string): string | null {
    return (
      catalogs.get(profile)?.models?.find((item) => item.id === model)
        ?.default_effort ?? null
    );
  }
</script>

<section class="card" class:open aria-label={`Provider ${label}`}>
  <button class="summary" aria-expanded={open} onclick={ontoggle}>
    <span class="logo">
      <ProviderIcon
        name={iconFor({
          extension,
          endpoint:
            setups.length === 1 && generic(extension)
              ? profile(setups[0]).endpoint
              : null,
        })}
        {label}
      />
    </span>
    <span class="title">{label}</span>
    {#if !named && setups.length === 1}
      {@const name = setups[0]}
      <span class="line">{accountText(name)}</span>
      <span class="chips">
        <Badge>
          {modelName({ id: profile(name).model })}{profile(name).effort
            ? ` · ${profile(name).effort}`
            : ''}
        </Badge>{#if settings.default_profile === name}<Badge tone="accent">
            new sessions
          </Badge>{/if}
      </span>
      {#if warning(name)}<span class="warn">{warning(name)}</span>{/if}
    {:else if setups.length}
      <span class="line">
        {setups.length} setup{setups.length === 1 ? '' : 's'}{setups.includes(
          settings.default_profile ?? '',
        )
          ? ' · ★ new sessions'
          : ''}
      </span>
    {:else}
      <span class="line">signed in, not used yet</span>
    {/if}
    <Icon name="chevron-right" class="caret" />
  </button>

  {#if open}
    <div class="body">
      {#if !setups.length}
        <div class="actions">
          <p class="muted">Signed in, but nothing uses it yet.</p>
          {#if own[0]}<Button
              variant="primary"
              size="sm"
              onclick={() => onsetup(own[0].id, own[0].endpoint)}
            >
              choose a model for it
            </Button>{/if}
        </div>
      {/if}
      {#each setups as name (name)}
        {@const p = profile(name)}
        {@const list = catalogs.get(name)?.models}
        {@const choices = efforts(name)}
        {@const use = accountUse(p)}
        {@const usable = accountsFor(p, accounts)}
        <div class="setup" aria-label={`Setup ${name}`}>
          {#if named}
            <div class="setup-head">
              {#if renaming?.name === name}
                <form
                  class="inline"
                  onsubmit={(event) => {
                    event.preventDefault();
                    rename();
                  }}
                >
                  <label>
                    <span class="sr">new name for {name}</span><Input
                      size="sm"
                      bind:value={renaming.value}
                      maxlength={64}
                      spellcheck="false"
                    />
                  </label>
                  <Button
                    variant="primary"
                    size="sm"
                    type="submit"
                    disabled={!validName(renaming.value) ||
                      Object.hasOwn(settings.profiles, renaming.value)}
                  >
                    rename
                  </Button>
                  <Button
                    variant="ghost"
                    size="sm"
                    onclick={() => (renaming = null)}
                  >
                    cancel
                  </Button>
                </form>
              {:else}
                {#if generic(extension)}<ProviderIcon
                    name={iconFor({ extension, endpoint: p.endpoint })}
                    label={name}
                    size={14}
                  />{/if}<strong>{name}</strong>{#if p.endpoint}<span
                    class="faint"
                  >
                    {new URL(p.endpoint).host}
                  </span>{/if}
                {#if settings.default_profile === name}<Badge tone="accent">
                    new sessions
                  </Badge>{/if}
              {/if}
            </div>
          {/if}
          {#if warning(name)}<p class="warn">
              <Icon name="triangle-alert" />{warning(name)}
            </p>{/if}

          <div class="row">
            <Field
              label="default model"
              help="New sessions start with this model; sessions already open keep theirs."
            >
              {#snippet control({ id, describedby })}
                {#if list && list.length}
                  <Select
                    {id}
                    aria-describedby={describedby}
                    value={p.model}
                    onchange={(event) =>
                      chooseModel(name, event.currentTarget.value)}
                  >
                    {#if !list.some((model) => model.id === p.model)}<option
                        value={p.model}
                      >
                        {modelName({ id: p.model })}
                      </option>{/if}
                    {#each list as model (model.id)}<option value={model.id}>
                        {modelName(model, list)}
                      </option>{/each}
                  </Select>
                {:else if list === undefined}<Select {id} disabled>
                    <option>
                      {modelName({ id: p.model })} (loading the list…)
                    </option>
                  </Select>
                {:else}<Input
                    {id}
                    aria-describedby={describedby}
                    mono
                    value={p.model}
                    spellcheck="false"
                    onchange={(event) =>
                      event.currentTarget.value.trim() &&
                      save({
                        profiles: {
                          [name]: { model: event.currentTarget.value.trim() },
                        },
                      })}
                  />{/if}
              {/snippet}
            </Field>
            <Field label="reasoning">
              {#snippet control({ id, describedby })}<Select
                  {id}
                  aria-describedby={describedby}
                  value={profileOverride(p.effort) ??
                    modelDefaultFor(name, p.model) ??
                    'inherit'}
                  onchange={(event) =>
                    save({
                      profiles: {
                        [name]: {
                          effort:
                            event.currentTarget.value === 'inherit' ||
                            event.currentTarget.value ===
                              modelDefaultFor(name, p.model)
                              ? null
                              : event.currentTarget.value,
                        },
                      },
                    })}
                >
                  {#each effortChoices(choices ?? [], profileOverride(p.effort) ?? 'default', modelDefaultFor(name, p.model)) as level (level)}
                    <option value={level}>
                      {level === 'inherit'
                        ? 'Provider default (level not reported)'
                        : `${effortName(level)}${level === modelDefaultFor(name, p.model) ? ' · Default' : ''}`}
                    </option>
                  {/each}
                </Select>{/snippet}
            </Field>
          </div>

          {#if p.agent}
            <p class="hint">
              <code>{p.agent.command.join(' ')}</code> runs this setup's turns and
              signs in by itself.
            </p>
            <details
              ontoggle={(event) => {
                if (event.currentTarget.open) openAgent(name);
              }}
            >
              <summary><Icon name="chevron-right" class="chev" />agent</summary>
              {#if Object.hasOwn(agents, name)}
                <form
                  class="grid"
                  onsubmit={(event) => {
                    event.preventDefault();
                    saveAgent(name);
                  }}
                >
                  <AgentForm
                    bind:draft={agents[name]}
                    fallbacks={fallbacksFor(settings.profiles, name)}
                    editing
                  />
                  <div class="actions">
                    <Button variant="primary" type="submit">save</Button>
                  </div>
                </form>
              {/if}
            </details>
          {:else if use.kind === 'rotate'}
            <div class="group">
              <span class="group-label">
                accounts, in the order they're used
              </span>
              <ul class="rotation">
                {#each [...use.ids, ...usable
                    .map((account) => account.id)
                    .filter((id) => !use.ids.includes(id))] as id (id)}
                  {@const included = use.ids.includes(id)}
                  <li class:out={!included}>
                    <Checkbox
                      checked={included}
                      onchange={(event) =>
                        rotate(
                          name,
                          event.currentTarget.checked
                            ? [...use.ids, id]
                            : use.ids.filter((other) => other !== id),
                        )}
                    >
                      {accountLabel(id)}
                    </Checkbox>
                    {#if included}<span class="moves">
                        <Button
                          variant="ghost"
                          size="sm"
                          icon="arrow-up"
                          label={`Use ${accountLabel(id)} earlier`}
                          disabled={use.ids.indexOf(id) === 0}
                          onclick={() => rotate(name, move(use.ids, id, -1))}
                        /><Button
                          variant="ghost"
                          size="sm"
                          icon="arrow-down"
                          label={`Use ${accountLabel(id)} later`}
                          disabled={use.ids.indexOf(id) === use.ids.length - 1}
                          onclick={() => rotate(name, move(use.ids, id, 1))}
                        />
                      </span>{/if}
                  </li>
                {/each}
              </ul>
            </div>
          {:else}
            <Field label="account">
              {#snippet control({ id, describedby })}<Select
                  {id}
                  aria-describedby={describedby}
                  value={use.kind === 'pin' ? use.id : 'auto'}
                  onchange={(event) =>
                    chooseAccount(name, event.currentTarget.value)}
                >
                  <option value="auto">
                    Automatic ({automatic(p, accounts)})
                  </option>
                  {#if use.kind === 'pin' && !usable.some((account) => account.id === use.id)}<option
                      value={use.id}
                    >
                      {accountLabel(use.id)}
                    </option>{/if}
                  {#each usable as account (account.id)}<option
                      value={account.id}
                    >
                      {account.label}{limited(account)
                        ? ` — ${limited(account)}`
                        : ''}
                    </option>{/each}
                </Select>{/snippet}
            </Field>
          {/if}
          {#if !p.agent && (usable.length > 1 || use.kind === 'rotate')}
            <Checkbox
              checked={use.kind === 'rotate'}
              onchange={(event) =>
                setRotation(name, event.currentTarget.checked)}
            >
              When an account hits its limit, switch to the next one
            </Checkbox>
          {/if}

          <details
            hidden={!!p.agent}
            ontoggle={(event) => {
              if (event.currentTarget.open) openAdvanced(name);
            }}
          >
            <summary>
              <Icon name="chevron-right" class="chev" />advanced
            </summary>
            {#if Object.hasOwn(advanced, name)}
              <form
                class="grid"
                onsubmit={(event) => {
                  event.preventDefault();
                  saveAdvanced(name);
                }}
              >
                {#if p.endpoint !== null || generic(extension)}<Field
                    label="endpoint"
                  >
                    {#snippet control({ id, describedby })}<Input
                        {id}
                        aria-describedby={describedby}
                        mono
                        bind:value={advanced[name].endpoint}
                        spellcheck="false"
                        placeholder="the extension's own"
                      />{/snippet}
                  </Field>{/if}
                {#if extension === 'openai'}<Field label="protocol">
                    {#snippet control({ id, describedby })}<Select
                        {id}
                        aria-describedby={describedby}
                        bind:value={advanced[name].protocol}
                      >
                        <option value="chat_completions">
                          Chat Completions
                        </option><option value="responses">Responses</option>
                      </Select>{/snippet}
                  </Field>{/if}
                {#if extension === 'vertex'}<Field label="project">
                    {#snippet control({ id, describedby })}<Input
                        {id}
                        aria-describedby={describedby}
                        bind:value={advanced[name].project}
                        spellcheck="false"
                      />{/snippet}
                  </Field><Field label="location">
                    {#snippet control({ id, describedby })}<Input
                        {id}
                        aria-describedby={describedby}
                        bind:value={advanced[name].location}
                        spellcheck="false"
                      />{/snippet}
                  </Field>{/if}
                {#if !keyAccountExtensions.has(extension) && extension !== 'vertex' && (p.has_key || !login)}<Field
                    label={p.has_key
                      ? 'replace the API key saved on this setup'
                      : 'API key for this setup'}
                  >
                    {#snippet control({ id, describedby })}<Input
                        {id}
                        aria-describedby={describedby}
                        type="password"
                        mono
                        bind:value={advanced[name].key}
                        autocomplete="off"
                        spellcheck="false"
                      />{/snippet}
                  </Field>{/if}
                <div class="actions">
                  <Button variant="primary" type="submit">save</Button>
                </div>
              </form>
            {/if}
          </details>

          {#if removing?.name === name}
            <div class="confirm" role="group" aria-label="Confirm removal">
              <Icon name="circle-alert" />
              <div class="confirm-body">
                <p>
                  remove {named ? `the ${name} setup` : label}? sessions using
                  it will need another provider. its accounts stay.
                </p>
                {#if settings.default_profile === name}
                  <Field label="new sessions will start with">
                    {#snippet control({ id, describedby })}<Select
                        {id}
                        aria-describedby={describedby}
                        bind:value={removing!.next}
                      >
                        <option value={null}>
                          nothing chosen
                        </option>{#each others as other (other)}<option
                            value={other}
                          >
                            {other}
                          </option>{/each}
                      </Select>{/snippet}
                  </Field>
                {/if}
                <div class="actions">
                  <Button size="sm" onclick={() => (removing = null)}>
                    keep
                  </Button>
                  <Button variant="danger" size="sm" solid onclick={remove}>
                    remove
                  </Button>
                </div>
              </div>
            </div>
          {:else if copying?.from === name}
            <form
              class="grid"
              onsubmit={(event) => {
                event.preventDefault();
                copy();
              }}
            >
              <Field
                label={`name the new ${label} setup`}
                help={`It starts as a copy of this one.${p.has_key && !p.account_id ? " The key saved on this setup isn't copied; give the new one its own under Advanced." : ''}`}
              >
                {#snippet control({ id, describedby })}<Input
                    {id}
                    aria-describedby={describedby}
                    bind:value={copying!.value}
                    maxlength={64}
                    spellcheck="false"
                  />{/snippet}
              </Field>
              <div class="actions">
                <Button
                  variant="primary"
                  type="submit"
                  disabled={!validName(copying.value) ||
                    Object.hasOwn(settings.profiles, copying.value)}
                >
                  add setup
                </Button>
                <Button variant="ghost" onclick={() => (copying = null)}>
                  cancel
                </Button>
              </div>
            </form>
          {:else}
            <div class="actions">
              {#if settings.default_profile !== name && profile(name).chat !== false}<Button
                  size="sm"
                  onclick={() => save({ default_profile: name })}
                >
                  start new sessions here
                </Button>{/if}
              {#if named}<Button
                  size="sm"
                  icon="pencil"
                  onclick={() => (renaming = { name, value: name })}
                >
                  rename
                </Button>{/if}
              <Button
                size="sm"
                icon="copy"
                onclick={() =>
                  (copying = {
                    from: name,
                    value: freeName(
                      named ? name : extension,
                      Object.keys(settings.profiles),
                    ),
                  })}
              >
                add another {label} setup…
              </Button>
              <Button
                variant="danger"
                size="sm"
                onclick={() =>
                  (removing = {
                    name,
                    next: others.find((other) => other !== name) ?? null,
                  })}
              >
                remove
              </Button>
            </div>
          {/if}
        </div>
      {/each}

      {#if !runsAgents}<div class="accounts">
          <h4>{label} accounts</h4>
          {#each own as account (account.id)}
            <div class="account" aria-label={`Account ${account.label}`}>
              {#if accountRename?.id === account.id}
                <form
                  class="inline"
                  onsubmit={(event) => {
                    event.preventDefault();
                    const { id, value } = accountRename!;
                    if (value.trim())
                      accountAction(async () => {
                        await renameAccount(id, value.trim());
                        accountRename = null;
                      });
                  }}
                >
                  <label class="grow">
                    <span class="sr">new name for {account.label}</span><Input
                      size="sm"
                      bind:value={accountRename.value}
                      maxlength={120}
                    />
                  </label>
                  <Button
                    variant="primary"
                    size="sm"
                    type="submit"
                    disabled={busy || !accountRename.value.trim()}
                  >
                    save
                  </Button><Button
                    variant="ghost"
                    size="sm"
                    onclick={() => (accountRename = null)}
                  >
                    cancel
                  </Button>
                </form>
              {:else}
                <div class="account-line">
                  <span>
                    <strong>{account.label}</strong>
                    <Badge>
                      {account.kind === 'key' ? 'API key' : 'sign-in'}
                    </Badge>{#if account.source === 'env'}
                      <Badge>from environment</Badge>{/if}{#if limited(account)}
                      <Badge tone="warning">{limited(account)}</Badge>{/if}
                  </span>
                  {#if account.source !== 'env' || limited(account)}<span
                      class="actions"
                    >
                      {#if limited(account)}<Button
                          size="sm"
                          disabled={busy}
                          onclick={() =>
                            accountAction(() => clearAccountLimit(account.id))}
                        >
                          clear limit
                        </Button>{/if}{#if account.source !== 'env'}<Button
                          variant="ghost"
                          size="sm"
                          onclick={() =>
                            (accountRename = {
                              id: account.id,
                              value: account.label,
                            })}
                        >
                          rename
                        </Button><Button
                          variant="ghost"
                          size="sm"
                          onclick={() => (accountRemove = account.id)}
                        >
                          remove
                        </Button>{/if}
                    </span>{/if}
                </div>
                <p class="faint small">
                  {[
                    account.endpoint,
                    usedBy(account).length
                      ? `used by ${usedBy(account).join(', ')}`
                      : 'not used by a setup',
                  ]
                    .filter(Boolean)
                    .join(' · ')}
                </p>
                {#if accountRemove === account.id}
                  <div
                    class="confirm"
                    role="group"
                    aria-label="Confirm account removal"
                  >
                    <Icon name="circle-alert" />
                    <div class="confirm-body">
                      <p>
                        Remove {account.label}?{usedBy(account).length
                          ? ` ${usedBy(account).join(', ')} will go back to Automatic.`
                          : ''}
                      </p>
                      <div class="actions">
                        <Button
                          size="sm"
                          onclick={() => (accountRemove = null)}
                        >
                          keep
                        </Button>
                        <Button
                          variant="danger"
                          size="sm"
                          solid
                          disabled={busy}
                          onclick={() =>
                            accountAction(async () => {
                              await removeAccount(account.id);
                              accountRemove = null;
                            })}
                        >
                          remove
                        </Button>
                      </div>
                    </div>
                  </div>
                {/if}
              {/if}
            </div>
          {:else}
            <p class="faint small">
              {setups.some((name) => profile(name).has_key)
                ? 'This provider uses the key saved on its setup.'
                : 'No accounts saved.'}
            </p>
          {/each}
          {#if signingIn && login}
            <SignIn
              provider={login}
              ondone={async () => {
                signingIn = false;
                await reloadAuth();
              }}
              oncancel={() => (signingIn = false)}
            />
          {:else if addingKey}
            <form
              class="grid"
              onsubmit={(event) => {
                event.preventDefault();
                addKey();
              }}
            >
              <Field label="endpoint" required>
                {#snippet control({ id, describedby })}<Input
                    {id}
                    aria-describedby={describedby}
                    mono
                    bind:value={addingKey!.endpoint}
                    spellcheck="false"
                  />{/snippet}
              </Field>
              <Field label="API key" required>
                {#snippet control({ id, describedby })}<Input
                    {id}
                    aria-describedby={describedby}
                    type="password"
                    mono
                    bind:value={addingKey!.key}
                    autocomplete="off"
                    spellcheck="false"
                  />{/snippet}
              </Field>
              <Field label="name" help="Optional.">
                {#snippet control({ id, describedby })}<Input
                    {id}
                    aria-describedby={describedby}
                    bind:value={addingKey!.label}
                    maxlength={120}
                    placeholder="e.g. work key"
                  />{/snippet}
              </Field>
              <div class="actions">
                <Button
                  variant="primary"
                  type="submit"
                  disabled={busy ||
                    !addingKey.key.trim() ||
                    !addingKey.endpoint.trim()}
                >
                  save key
                </Button><Button
                  variant="ghost"
                  onclick={() => (addingKey = null)}
                >
                  cancel
                </Button>
              </div>
            </form>
          {:else}
            <div class="add">
              {#if login}<Button
                  variant="ghost"
                  size="sm"
                  icon="plus"
                  onclick={() => (signingIn = true)}
                >
                  sign in with {own.length ? 'another' : 'a'}
                  {label} account
                </Button>{/if}
              {#if keyAccountExtensions.has(extension)}<Button
                  variant="ghost"
                  size="sm"
                  icon="plus"
                  onclick={() =>
                    (addingKey = { endpoint: keyEndpoint, key: '', label: '' })}
                >
                  add {own.some((account) => account.kind === 'key')
                    ? 'another'
                    : 'an'} API key
                </Button>{/if}
            </div>
          {/if}
        </div>{/if}
    </div>
  {/if}
</section>

<style>
  .card {
    min-width: 0;
    overflow-wrap: anywhere;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  /* the whole header opens the card */
  .summary {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) auto auto;
    grid-template-areas: 'logo title chips caret' 'logo line line line' 'logo warn warn warn';
    gap: 0 var(--space-5);
    align-items: center;
    box-sizing: border-box;
    width: 100%;
    padding: var(--space-6);
    color: inherit;
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-lg);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .summary:hover {
      background: var(--hover);
    }
  }
  .summary:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .logo {
    grid-area: logo;
    align-self: start;
  }
  /* Narrow windows: the model and default chips take their own line, so the name never breaks. */
  @container settings (max-width: 560px) {
    .summary {
      grid-template-columns: auto minmax(0, 1fr) auto;
      grid-template-areas: 'logo title caret' 'logo chips chips' 'logo line line' 'logo warn warn';
    }
    .chips {
      flex-wrap: wrap;
    }
  }
  .title {
    grid-area: title;
    font-weight: var(--weight-medium);
  }
  .chips {
    display: flex;
    grid-area: chips;
    align-items: center;
    gap: var(--space-3);
  }
  /* the chevron's point ends 4px inside its 16px box */
  .summary :global(.caret) {
    grid-area: caret;
    margin-inline-end: -4px;
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .open .summary :global(.caret) {
    transform: rotate(90deg);
  }
  .line {
    grid-area: line;
    margin-top: 2px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .summary .warn {
    grid-area: warn;
  }
  .body {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding: 0 var(--space-6) var(--space-6);
  }
  .setup {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding-top: var(--space-6);
    border-top: 1px solid var(--line);
  }
  .setup-head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
    font-weight: var(--weight-medium);
  }
  .setup-head .faint {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-regular);
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-start;
    gap: var(--space-6);
  }
  .row > :global(.field) {
    flex: 1 1 220px;
    max-width: 320px;
  }
  .setup :global(:is(.input, .select)),
  .accounts :global(.input) {
    max-width: 320px;
  }
  .grow {
    flex: 1 1 220px;
  }
  .group {
    display: grid;
    gap: var(--space-3);
  }
  .group-label {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .rotation {
    display: flex;
    flex-direction: column;
    max-width: 520px;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .rotation li {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
    min-height: 40px;
  }
  .rotation li + li {
    border-top: 1px solid var(--line);
  }
  .rotation li.out {
    color: var(--muted);
  }
  .moves {
    display: flex;
    gap: var(--space-1);
    margin-inline-end: calc(-1 * var(--space-3));
  }
  /* a collapsible: what most people skip */
  details summary {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: fit-content;
    margin: 0 calc(-1 * var(--space-3));
    padding: var(--space-2) var(--space-3);
    color: var(--muted);
    list-style: none;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  details summary::-webkit-details-marker {
    display: none;
  }
  details summary:hover {
    color: var(--text);
    background: var(--hover);
  }
  details summary :global(.chev) {
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  details[open] > summary :global(.chev) {
    transform: rotate(90deg);
  }
  details[open] summary {
    margin-bottom: var(--space-5);
  }
  .grid {
    display: grid;
    gap: 22px;
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  .accounts {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    padding-top: var(--space-6);
    border-top: 1px solid var(--line);
  }
  h4 {
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .account {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    padding-block: var(--space-3);
  }
  .account + .account {
    border-top: 1px solid var(--line);
  }
  .account strong {
    font-weight: var(--weight-medium);
  }
  .account-line {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3);
    min-height: var(--h-sm);
  }
  .account-line > span:first-child {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2) var(--space-4);
  }
  .account-line > .actions {
    margin-inline-end: calc(-1 * var(--space-4));
  }
  /* last in the card: its buttons' line box sits (24px - 1lh) / 2 above their bottom */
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
  p {
    margin: 0;
  }
  code {
    padding: 1px 4px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
  }
  .muted {
    color: var(--muted);
  }
  .hint {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .faint {
    color: var(--faint);
  }
  .small {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .warn {
    display: flex;
    gap: var(--space-3);
    color: var(--warning);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .warn > :global(.icon) {
    flex: none;
    margin-top: 1px;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  /* a danger alert that asks before something goes */
  .confirm {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr);
    gap: var(--space-5);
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
  .confirm-body {
    display: grid;
    gap: var(--space-5);
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  @media (prefers-reduced-motion: reduce) {
    .summary,
    .summary :global(.caret),
    details summary :global(.chev) {
      transition: none;
    }
  }
</style>
