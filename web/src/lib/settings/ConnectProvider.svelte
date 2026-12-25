<script lang="ts">
  import { onDestroy } from 'svelte';
  import { effortChoices, effortName, modelName } from '../ui/modelEffort';
  import type {
    LoginProvider,
    ProviderSettings,
    ProviderSettingsPatch,
  } from '../api';
  import AgentForm from './AgentForm.svelte';
  import {
    agentChange,
    connectOptions,
    fallbacksFor,
    keyAccountExtensions,
    validName,
  } from './providers';
  import { ConnectFlow } from './connect.svelte';
  import SignIn from './SignIn.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';

  // Connecting a provider: choose it, sign in or give a key, choose the
  // model new sessions start with. That makes an account (sign-ins and
  // key-account providers) and one setup, named after the provider, in a
  // single settings save. `preset` skips to the model for an account that
  // is signed in but not used by any setup yet.
  let {
    providers,
    settings,
    save,
    reloadAuth,
    onclose,
    preset,
    startOption = null,
    keysOnly = false,
    agentsOnly = false,
  }: {
    providers: LoginProvider[];
    settings: ProviderSettings;
    save: (patch: ProviderSettingsPatch) => Promise<boolean>;
    reloadAuth: () => Promise<void>;
    onclose: () => void;
    preset?: {
      extension: string;
      account: string;
      endpoint?: string | null;
    } | null;
    /** Option id to open directly on (e.g. 'agy' for Antigravity), skipping the chooser. */
    startOption?: string | null;
    /** Only keys and endpoints: the accounts page signs in on its own rows. */
    keysOnly?: boolean;
    /** Only the external agents a setup can start. */
    agentsOnly?: boolean;
  } = $props();

  const options = $derived(
    connectOptions(providers).filter((item) =>
      agentsOnly ? !!item.agent : !keysOnly || (!item.login && !item.agent),
    ),
  );
  const flow = new ConnectFlow(
    () => settings,
    () => reloadAuth(),
  );
  onDestroy(() => flow.close());

  let directStarted = $state(false);
  $effect.pre(() => {
    if (preset && flow.step === 'choose' && !flow.option) {
      const found =
        options.find((item) => item.login === preset.extension) ??
        options.find((item) => item.extension === preset.extension);
      if (found) flow.preset(found, preset.account, preset.endpoint);
    } else if (
      startOption &&
      !directStarted &&
      flow.step === 'choose' &&
      !flow.option
    ) {
      const found = options.find((item) => item.id === startOption);
      if (found) {
        directStarted = true;
        flow.choose(found);
      }
    }
  });

  const login = $derived(
    flow.option?.login
      ? providers.find((provider) => provider.id === flow.option!.login)
      : undefined,
  );
  const efforts = $derived(
    flow.list?.find((model) => model.id === flow.pick.model)?.efforts ?? [],
  );
  const keyNeeded = $derived(
    !!flow.option &&
      !flow.option.login &&
      !flow.option.scoped &&
      !flow.option.optional,
  );

  /** Moves on from the agent form once it reads as an agent. */
  function agentReady() {
    if (!flow.agent) return;
    const change = agentChange(flow.agent);
    flow.problem = typeof change === 'string' ? change : '';
    if (typeof change !== 'string') flow.toModel();
  }

  async function create() {
    const { option, pick, form, account } = flow;
    if (
      !option ||
      !pick.model.trim() ||
      !validName(pick.name) ||
      Object.hasOwn(settings.profiles, pick.name)
    )
      return;
    const agent = flow.agent ? agentChange(flow.agent) : null;
    if (typeof agent === 'string') return void (flow.problem = agent);
    flow.busy = true;
    const profile: NonNullable<ProviderSettingsPatch['profiles']>[string] = {
      extension: option.extension,
      model: pick.model.trim(),
      effort: pick.effort || null,
      protocol: (option.protocol ?? form.protocol) as
        'responses' | 'chat_completions',
      ...(option.login ? {} : { endpoint: form.endpoint.trim() || null }),
      ...(option.api ? { api: option.api } : {}),
      ...(option.chat === false ? { chat: false } : {}),
      ...(agent ? { agent } : {}),
      ...(option.scoped
        ? {
            project: form.project.trim() || null,
            location: form.location.trim() || null,
          }
        : {}),
      ...(account
        ? { account_id: account }
        : !keyAccountExtensions.has(option.extension) && form.key.trim()
          ? { api_key: form.key.trim() }
          : {}),
    };
    const patch: ProviderSettingsPatch = { profiles: { [pick.name]: profile } };
    if (pick.start) patch.default_profile = pick.name;
    const ok = await save(patch);
    flow.busy = false;
    if (ok) onclose();
  }
  const modelDefault = $derived(
    flow.list?.find((model) => model.id === flow.pick.model)?.default_effort ??
      null,
  );
</script>

<section class="connect" aria-label="Connect a provider">
  <div class="head">
    <div class="head-title">
      {#if flow.option}
        <ProviderIcon
          name={iconFor({
            option: flow.option.id,
            extension: flow.option.extension,
            flavor: flow.option.agent?.flavor,
          })}
          label={flow.option.label}
          size={18}
        />
      {/if}
      <h3>
        {flow.step === 'choose'
          ? keysOnly
            ? 'add an API key or endpoint'
            : agentsOnly
              ? 'add an ACP agent'
              : 'connect a provider'
          : `connect ${flow.option ? flow.option.label : ''}`}
      </h3>
    </div>
    <Button variant="ghost" size="sm" onclick={onclose}>cancel</Button>
  </div>
  {#if flow.problem}<p class="bad" role="alert">
      <Icon name="circle-alert" />{flow.problem}
    </p>{/if}

  {#if flow.step === 'choose'}
    <ul class="options">
      {#each options as item (item.id)}
        <li>
          <button class="option" onclick={() => flow.choose(item)}>
            <ProviderIcon
              name={iconFor({ option: item.id, extension: item.extension })}
              label={item.label}
              size={16}
            /><span class="text">
              <strong>{item.label}</strong><span>{item.detail}</span>
            </span>
          </button>
        </li>
      {/each}
    </ul>
  {:else if flow.step === 'credentials' && flow.option}
    {#if login}
      <SignIn
        provider={login}
        ondone={(accounts) => flow.signedIn(accounts)}
        oncancel={() => flow.back()}
      />
    {:else if flow.agent}
      <form
        class="grid"
        onsubmit={(event) => {
          event.preventDefault();
          agentReady();
        }}
      >
        <AgentForm
          bind:draft={flow.agent}
          fallbacks={fallbacksFor(settings.profiles, '')}
          compact
          presetCommand={flow.option.agent?.command.join(' ')}
        />
        <div class="actions">
          <Button variant="primary" type="submit">
            {flow.option.agent?.command.length
              ? `connect ${flow.option.label}`
              : 'continue'}
          </Button>
          {#if !directStarted}<Button
              variant="ghost"
              onclick={() => flow.back()}
            >
              back
            </Button>{/if}
        </div>
      </form>
    {:else}
      <form
        class="grid"
        onsubmit={(event) => {
          event.preventDefault();
          flow.credentials();
        }}
      >
        {#if flow.option.endpoint !== undefined}<Field
            label="endpoint"
            required
          >
            {#snippet control({ id, describedby })}<Input
                {id}
                aria-describedby={describedby}
                mono
                bind:value={flow.form.endpoint}
                spellcheck="false"
                required
              />{/snippet}
          </Field>{/if}
        {#if !flow.option.protocol}<Field label="protocol">
            {#snippet control({ id, describedby })}<Select
                {id}
                aria-describedby={describedby}
                bind:value={flow.form.protocol}
              >
                <option value="chat_completions">
                  Chat Completions
                </option><option value="responses"> Responses </option>
              </Select>{/snippet}
          </Field>{/if}
        {#if flow.option.scoped}
          <Field label="Google Cloud project">
            {#snippet control({ id, describedby })}<Input
                {id}
                aria-describedby={describedby}
                bind:value={flow.form.project}
                spellcheck="false"
              />{/snippet}
          </Field>
          <Field label="location">
            {#snippet control({ id, describedby })}<Input
                {id}
                aria-describedby={describedby}
                bind:value={flow.form.location}
                spellcheck="false"
                placeholder="e.g. us-central1"
              />{/snippet}
          </Field>
        {:else}
          <Field
            label={flow.option.extension === 'anthropic-api'
              ? 'Bearer token'
              : 'API key'}
            help={!flow.option.optional
              ? ''
              : flow.option.chat === false
                ? 'Leave it blank when the server asks for none.'
                : "Optional: the daemon host's environment can supply one."}
            required={keyNeeded}
          >
            {#snippet control({ id, describedby })}<Input
                {id}
                aria-describedby={describedby}
                type="password"
                mono
                bind:value={flow.form.key}
                autocomplete="off"
                spellcheck="false"
              />{/snippet}
          </Field>
        {/if}
        <div class="actions">
          <Button
            variant="primary"
            type="submit"
            disabled={flow.busy ||
              (keyNeeded && !flow.form.key.trim()) ||
              (flow.option.endpoint !== undefined &&
                !flow.form.endpoint.trim())}
          >
            {flow.busy ? 'saving…' : 'continue'}
          </Button>
          <Button variant="ghost" onclick={() => flow.back()}>back</Button>
        </div>
      </form>
    {/if}
  {:else if flow.step === 'model' && flow.option && flow.asking}
    <div class="grid" role="status">
      <p>Asking {flow.agent?.command} which models it has…</p>
      {#if flow.asking.message}<p class="waiting">{flow.asking.message}</p>{/if}
      <div class="actions">
        <Button variant="ghost" onclick={() => flow.stopAsking()}>back</Button>
      </div>
    </div>
  {:else if flow.step === 'model' && flow.option}
    <form
      class="grid"
      onsubmit={(event) => {
        event.preventDefault();
        create();
      }}
    >
      <div class="row">
        <Field
          label="model new sessions start with"
          help={flow.agentModels.length
            ? 'These are the models the agent says it has. Reasoning effort is chosen in a session, from the levels the agent lists for its model.'
            : flow.agent
              ? 'The agent named no models. Type the id of one it runs.'
              : ''}
        >
          {#snippet control({ id, describedby })}
            {#if flow.agentModels.length}
              <Select
                {id}
                aria-describedby={describedby}
                bind:value={flow.pick.model}
              >
                {#each flow.agentModels as model (model.id)}<option
                    value={model.id}
                  >
                    {model.name === model.id
                      ? model.id
                      : `${model.name} (${model.id})`}
                  </option>{/each}
              </Select>
            {:else if flow.list === undefined}<Select {id} disabled>
                <option>Loading {flow.option!.label}'s models…</option>
              </Select>
            {:else if flow.list && flow.list.length}
              <Select
                {id}
                aria-describedby={describedby}
                value={flow.pick.model}
                onchange={(event) =>
                  flow.chooseModel(event.currentTarget.value)}
              >
                {#each flow.list as model (model.id)}<option value={model.id}>
                    {modelName(model, flow.list)}
                  </option>{/each}
              </Select>
            {:else}<Input
                {id}
                aria-describedby={describedby}
                mono
                bind:value={flow.pick.model}
                spellcheck="false"
                placeholder="model id"
              />{/if}
          {/snippet}
        </Field>
        {#if !flow.agent}<Field label="reasoning">
            {#snippet control({ id, describedby })}<Select
                {id}
                aria-describedby={describedby}
                value={flow.pick.effort || modelDefault || 'inherit'}
                onchange={(event) => {
                  const level = event.currentTarget.value;
                  flow.pick.effort =
                    level === 'inherit' || level === modelDefault ? '' : level;
                }}
              >
                {#each effortChoices(efforts, flow.pick.effort || 'default', modelDefault) as level (level)}
                  <option value={level}>
                    {level === 'inherit'
                      ? 'Provider default (level not reported)'
                      : `${effortName(level)}${level === modelDefault ? ' · Default' : ''}`}
                  </option>
                {/each}
              </Select>{/snippet}
          </Field>{/if}
      </div>
      <Field
        label="name"
        help="Shown when a provider has more than one setup."
        error={Object.hasOwn(settings.profiles, flow.pick.name)
          ? `${flow.pick.name} is taken`
          : ''}
      >
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-describedby={describedby}
            aria-invalid={invalid}
            bind:value={flow.pick.name}
            maxlength={64}
            spellcheck="false"
          />{/snippet}
      </Field>
      {#if flow.option?.chat !== false}<Checkbox bind:checked={flow.pick.start}>
          start new sessions with it
        </Checkbox>{/if}
      <div class="actions">
        <Button
          variant="primary"
          type="submit"
          disabled={flow.busy ||
            !flow.pick.model.trim() ||
            !validName(flow.pick.name) ||
            Object.hasOwn(settings.profiles, flow.pick.name)}
        >
          {flow.busy ? 'saving…' : `connect ${flow.option.label}`}
        </Button>
      </div>
    </form>
  {/if}
</section>

<style>
  /* a step inside its group: under a --line rule, not a card in a card */
  .connect {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding-top: var(--space-6);
    border-top: 1px solid var(--line);
  }
  .head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
  }
  .head > :global(.btn[data-variant='ghost']:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .head-title {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  /* items: each option a row that lights under the pointer */
  .options {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(210px, 1fr));
    gap: var(--space-1) var(--space-4);
    margin: 0 calc(-1 * var(--space-4));
    padding: 0;
    list-style: none;
  }
  .option {
    display: flex;
    align-items: flex-start;
    gap: var(--space-5);
    width: 100%;
    height: 100%;
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .option:hover {
      background: var(--hover);
    }
  }
  .option:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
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
  .grid {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 22px;
  }
  .grid :global(:is(.input, .select)) {
    max-width: 320px;
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-start;
    gap: 22px var(--space-6);
  }
  .row > :global(.field) {
    flex: 1 1 220px;
    max-width: 320px;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  p {
    margin: 0;
  }
  .bad {
    display: flex;
    gap: var(--space-4);
    color: var(--danger);
  }
  .bad > :global(.icon) {
    flex: none;
    margin-top: 2px;
  }
  .waiting {
    padding-inline-start: var(--space-5);
    color: var(--muted);
    border-inline-start: 2px solid var(--line);
  }
  @media (prefers-reduced-motion: reduce) {
    .option {
      transition: none;
    }
  }
</style>
