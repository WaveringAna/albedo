<script lang="ts">
  import { untrack } from 'svelte';
  import { MediaQuery } from 'svelte/reactivity';
  import {
    models,
    profiles,
    sessionTier,
    type Model,
    type Session,
  } from '../api';
  import {
    effortName,
    effectiveEffort,
    modelName,
    modelNameIndex,
    proxyProfiles,
    profileOverride,
  } from '../ui/modelEffort';
  import { pairedTransport, sessionTarget } from '../api/transport';
  import { prefs } from '../ui/prefs.svelte';
  import { uiSettingsFor } from '../settings/ui-settings.svelte';
  import { settingsRevisions } from '../settings/revisions.svelte';
  import EffortBar from '../EffortBar.svelte';
  import TierBar from './TierBar.svelte';
  import { busy } from '../transcript/live.svelte';
  import ModelChoice from '../ModelChoice.svelte';
  import ProviderIcon, { iconFor } from '../settings/ProviderIcon.svelte';
  import {
    acquireModelChoice,
    type ModelChoiceBinding,
  } from '../sessions/model-choice-state.svelte';
  import { fit, keepFocus } from '../ui/popover';
  import Menu from '../Menu.svelte';
  import Icon from '../ui/foundation/Icon.svelte';

  // The composer's model and reasoning words share one session-bound save lane.
  // Each opens its own picker.
  // When picked while the session is busy, the choice is queued for the next
  // turn and applied as soon as the turn finishes.
  let {
    session,
    down = false,
    inline = false,
  }: {
    session: Session;
    /** Opens the pane below the chip (window title bar, phone top bar) rather than above it. */
    down?: boolean;
    /** In the undocked model window's body: renders the model selector and effort bar directly. */
    inline?: boolean;
  } = $props();
  const narrow = new MediaQuery('(max-width: 760px)');
  let open = $state(false);
  let sheet = $state<HTMLDialogElement>();
  let modelButton = $state<HTMLButtonElement>();
  let profile = $state<string | null>(null);
  let model = $state<string | null>(null);
  let effort = $state<string | null>(null);
  let cyberAccess = $state<string | null>(null);
  // Docked and undocked pickers share one session-bound save lane.
  let binding = $state.raw<ModelChoiceBinding | null>(null);
  let popupScope: object = {};
  let picker = $state<HTMLElement>();
  let tipEl = $state<HTMLElement>();
  let hoveredPill = $state(false);

  const pickerSessionId = $derived(session.id);
  const machine = $derived(sessionTarget(pickerSessionId).machine);
  const providers = $derived(
    machine
      ? String(uiSettingsFor(machine).peerRevision)
      : (settingsRevisions.providers ?? ''),
  );
  const queue = $derived(
    binding?.sessionId === pickerSessionId ? binding.lane.queue : null,
  );
  const queued = $derived(queue?.pending?.choice ?? null);
  const problem = $derived(queue?.problem ?? '');
  const shownProfile = $derived(
    queued ? queued.provider_profile : session.provider_profile,
  );
  const shownModel = $derived(queued ? queued.model : session.model);
  const shownEffort = $derived(queued ? queued.effort : session.effort);
  const shownCyber = $derived(
    queued ? (queued.cyber_access ?? null) : (session.cyber_access ?? null),
  );
  const shownTier = $derived(
    queued ? (queued.tier ?? null) : (session.tier ?? null),
  );

  $effect(() => {
    const sessionId = pickerSessionId;
    const next = untrack(() => acquireModelChoice(sessionId, busy(session)));
    binding = next;
    untrack(() => {
      [profile, model, effort, cyberAccess] = [
        session.provider_profile,
        session.model,
        session.effort,
        session.cyber_access ?? null,
      ];
      popupScope = {};
      open = false;
    });
    return () => next.release();
  });

  $effect(() => {
    const current = binding;
    const working = busy(session);
    if (current?.sessionId === session.id)
      untrack(() => current.observe(working));
  });

  // Read the active profile's catalog for its names, levels, and defaults.
  let catalog = $state<{
    session: string;
    profile: string;
    byModel: Map<string, Model>;
    names: ReturnType<typeof modelNameIndex>;
    profileEffort: string | null;
    icon: string;
    revision: string;
  } | null>(null);

  const modelEfforts = $derived(
    catalog?.session === pickerSessionId && catalog.revision === providers
      ? catalog
      : null,
  );

  $effect(() => {
    const prof = shownProfile;
    const revision = providers;
    const sessionId = pickerSessionId;
    if (!prof) return;
    const controller = new AbortController();
    Promise.all([
      models(prof, machine ? sessionId : undefined),
      profiles(machine),
    ])
      .then(([list, found]) => {
        if (controller.signal.aborted) return;
        const provider = found.profiles.find((p) => p.id === prof);
        catalog = {
          session: sessionId,
          icon: provider ? iconFor(provider) : '',
          profile: prof,
          revision,
          byModel: new Map(list.map((m) => [m.id, m])),
          names: modelNameIndex(list, proxyProfiles(found.profiles).has(prof)),
          profileEffort: provider?.effort ?? null,
        };
      })
      .catch(() => {});
    return () => controller.abort();
  });

  // the daemon reports tiers for the saved model, not a queued switch
  const savedModel = $derived(
    !queued ||
      (queued.model === session.model &&
        queued.provider_profile === session.provider_profile),
  );

  const tierRevision = $derived(
    JSON.stringify([
      pickerSessionId,
      providers,
      session.model,
      session.provider_profile,
      session.configuration_etag,
    ]),
  );
  let tierState = $state<{
    revision: string;
    value: Awaited<ReturnType<typeof sessionTier>>;
  } | null>(null);

  $effect(() => {
    const sessionId = pickerSessionId;
    const revision = tierRevision;
    if (!sessionId || !savedModel) return;
    const controller = new AbortController();
    const read = () =>
      void sessionTier(sessionId, controller.signal)
        .then((value) => {
          if (controller.signal.aborted) return;
          tierState = { revision, value };
        })
        .catch(() => {});
    const timer =
      pairedTransport() && !inline ? setTimeout(read, 1000) : undefined;
    if (timer === undefined) read();
    return () => {
      clearTimeout(timer);
      controller.abort();
    };
  });

  const tierSupport = $derived(
    savedModel && tierState?.revision === tierRevision ? tierState.value : null,
  );
  const tierList = $derived(
    tierSupport?.support.status === 'supported'
      ? (tierSupport.support.list ?? [])
      : [],
  );
  const tierDefault = $derived(
    tierSupport?.support.status === 'supported'
      ? (tierSupport.support.default ?? null)
      : null,
  );
  const showTier = $derived(tierList.length > 0 || shownTier !== null);

  const modelLabel = $derived.by(() => {
    if (!shownModel) return 'model';
    const current =
      modelEfforts?.profile === shownProfile ? modelEfforts : null;
    return modelName(
      current?.byModel.get(shownModel) ?? { id: shownModel },
      current?.names,
    );
  });

  const knownEfforts = $derived(
    (shownModel && modelEfforts?.profile === shownProfile
      ? modelEfforts.byModel.get(shownModel)?.efforts
      : undefined) ?? [],
  );

  const defaultEffort = $derived(
    shownModel && modelEfforts?.profile === shownProfile
      ? (modelEfforts.byModel.get(shownModel)?.default_effort ?? null)
      : null,
  );
  const profileEffort = $derived(
    modelEfforts?.profile === shownProfile ? modelEfforts.profileEffort : null,
  );
  const effectiveLevel = $derived(
    effectiveEffort(shownEffort, defaultEffort, profileEffort),
  );
  const effortSource = $derived(
    shownEffort === 'inherit' && profileOverride(profileEffort)
      ? `from ${shownProfile} profile`
      : shownEffort === 'inherit' || shownEffort === 'default'
        ? 'model default'
        : 'session override',
  );
  const effortLevelLabel = $derived(
    effectiveLevel ? effortName(effectiveLevel) : 'Provider default',
  );
  const effortLabel = $derived(
    shownEffort === null
      ? 'Previous setting'
      : `${effortLevelLabel} · ${effortSource}`,
  );

  const label = $derived(
    [
      shownModel ?? 'model',
      shownTier ? `Tier ${shownTier}` : null,
      session.fast ? 'Fast mode on' : null,
      shownCyber === 'daybreak_blue' ? 'Daybreak Blue selected' : null,
      effortLabel,
      queued
        ? problem
          ? 'model choice not saved'
          : 'queued for next turn'
        : null,
      problem || null,
    ]
      .filter(Boolean)
      .join(' · '),
  );

  function show() {
    [profile, model, effort, cyberAccess] = [
      shownProfile,
      shownModel,
      shownEffort,
      shownCyber,
    ];
    popupScope = {};
    // Blur the composer before opening a phone sheet. Native dialog focus then
    // returns to this button rather than reopening the keyboard on dismissal.
    if (narrow.current) modelButton?.focus({ preventScroll: true });
    open = !open;
  }

  $effect(() => {
    if (!hoveredPill || open || inline) return;
    queueMicrotask(() => tipEl && fit(tipEl));
  });

  // Before the pane takes the focus, so closing it gives the chip its focus back.
  $effect.pre(() => {
    if (open) return keepFocus();
  });

  $effect(() => {
    const dialog = sheet;
    if (!open || !narrow.current || !dialog) return;
    dialog.showModal();
    // Safari's keyboard resizes and pans the visual viewport, not the layout
    // viewport used by fixed elements and dvh.
    const viewport = window.visualViewport;
    const fitSheet = () => {
      dialog.style.setProperty(
        '--sheet-height',
        `${viewport?.height ?? innerHeight}px`,
      );
      dialog.style.setProperty('--sheet-top', `${viewport?.offsetTop ?? 0}px`);
    };
    fitSheet();
    viewport?.addEventListener('resize', fitSheet);
    viewport?.addEventListener('scroll', fitSheet);
    return () => {
      viewport?.removeEventListener('resize', fitSheet);
      viewport?.removeEventListener('scroll', fitSheet);
      dialog.close();
    };
  });

  function save(
    nextProfile: string | null,
    nextModel: string | null,
    nextEffort: string | null,
    nextCyber: string | null,
    nextTier: string | null,
    closeAfter: boolean,
    makeDefault = false,
  ) {
    const current = binding;
    if (!current || current.sessionId !== session.id) return;
    const scope = popupScope;
    current.observe(busy(session));
    current.choose(
      {
        provider_profile: nextProfile,
        model: nextModel,
        effort: nextEffort,
        cyber_access: nextCyber as 'daybreak_blue' | null,
        tier: nextTier,
      },
      session.configuration_etag ?? '',
      closeAfter,
      makeDefault,
      () => {
        if (binding === current && popupScope === scope) open = false;
      },
    );
    if (closeAfter && busy(session)) open = false;
  }

  function retry() {
    const current = binding;
    if (!current || current.sessionId !== session.id) return;
    current.observe(busy(session));
    current.retry();
  }
</script>

{#snippet providerMark()}
  {#if modelEfforts?.profile === shownProfile && modelEfforts.icon}
    <ProviderIcon
      name={modelEfforts.icon}
      label={shownProfile ?? ''}
      size={14}
      bare
    />
  {/if}
{/snippet}

{#snippet fastIndicator()}
  {#if session.fast}
    <span class="fast-indicator" title="Fast mode on" aria-hidden="true">
      <Icon name="bolt" size={14} />
    </span>
  {/if}
{/snippet}

{#snippet choiceContent()}
  {#key pickerSessionId}
    <ModelChoice
      bind:profile
      bind:model
      bind:effort
      bind:cyberAccess
      sessionId={session.id}
      currentCyberAccess={shownCyber}
      currentProfile={shownProfile}
      currentModel={shownModel}
      autofocus={!narrow.current}
      showReasoning={false}
      onpick={(p, m, e, c) =>
        save(
          p,
          m,
          e,
          c,
          p === shownProfile && m === shownModel ? shownTier : null,
          true,
          true,
        )}
      oneffort={(e) => save(profile, model, e, cyberAccess, shownTier, false)}
    />
  {/key}
  {#if profileOverride(profileEffort)}
    <details class="session-details">
      <summary>session details</summary>
      <p>
        {shownProfile}'s reasoning default is {effortName(
          profileOverride(profileEffort)!,
        )}
      </p>
      <button
        type="button"
        onclick={() =>
          save(
            shownProfile,
            shownModel,
            shownEffort === 'default' ? 'inherit' : 'default',
            shownCyber,
            shownTier,
            true,
          )}
      >
        {shownEffort === 'default'
          ? 'follow profile default'
          : 'use model default for this session'}
      </button>
    </details>
  {/if}
  {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
  {#if queued && !queue?.inflight}
    <p class="pending">
      {problem
        ? 'Model choice not saved.'
        : 'Model choice queued for the next idle turn.'}
      <button type="button" onclick={retry}>Retry</button>
    </p>
  {/if}
{/snippet}

{#snippet choicePane()}
  {#if open}
    {#if narrow.current}
      <dialog
        class="model-sheet nowheel holds-wheel"
        bind:this={sheet}
        aria-label="model for this and new sessions"
        onclose={() => (open = false)}
        oncancel={(event) => {
          event.preventDefault();
          open = false;
        }}
        onclick={(event) => {
          if (event.target === event.currentTarget) open = false;
        }}
      >
        <header>
          <h2>model</h2>
          <button
            type="button"
            aria-label="close model selector"
            onclick={() => (open = false)}
          >
            <Icon name="x" />
          </button>
        </header>
        <div class="sheet-content">{@render choiceContent()}</div>
      </dialog>
    {:else}
      <Menu
        bind:open
        host={modelButton}
        label="model for this and new sessions"
        role="dialog"
        up={!down}
        start
        wide
      >
        {@render choiceContent()}
      </Menu>
    {/if}
  {/if}
{/snippet}

{#if inline}
  <div
    class="picker inline-model nodrag"
    class:open
    bind:this={picker}
    role="group"
  >
    <div class="inline-controls">
      <div class="model-pick-wrap">
        <button
          type="button"
          class="model-pick-row model-chip"
          bind:this={modelButton}
          aria-haspopup="true"
          aria-expanded={open}
          aria-label={label}
          onclick={show}
        >
          <span class="mp-left">
            {@render providerMark()}
            <span class="mp-name">{modelLabel}</span>
            {@render fastIndicator()}
            {#if shownCyber === 'daybreak_blue'}<span class="blue-indicator">
                Blue
              </span>{/if}
            {#if shownProfile}
              <span class="mp-prof">{shownProfile}</span>
            {/if}
          </span>
          <Icon name="chevron-down" size={14} class="mp-chev" />
        </button>
        {@render choicePane()}
      </div>
      {#if shownModel}
        <EffortBar
          efforts={knownEfforts}
          value={shownEffort}
          {defaultEffort}
          defaultEffortSource={shownModel &&
          modelEfforts?.profile === shownProfile
            ? modelEfforts.byModel.get(shownModel)?.default_effort_source
            : null}
          {profileEffort}
          profileName={shownProfile}
          onpick={(opt) =>
            save(shownProfile, shownModel, opt, shownCyber, shownTier, false)}
        />
        {#if showTier}
          <TierBar
            tiers={tierList}
            value={shownTier}
            defaultTier={tierDefault}
            onpick={(t) =>
              save(shownProfile, shownModel, shownEffort, shownCyber, t, false)}
          />
        {/if}
      {/if}
      {#if problem && !open}<p class="problem">{problem}</p>{/if}
    </div>
  </div>
{:else}
  <span
    class="picker nodrag"
    class:down
    class:ids={prefs.modelNames === 'ids'}
    class:queued={!!queued && !problem}
    class:open
    class:hovered={hoveredPill && !open}
    bind:this={picker}
    role="group"
    onmouseenter={() => (hoveredPill = true)}
    onmouseleave={() => (hoveredPill = false)}
  >
    <button
      type="button"
      class="model-chip"
      bind:this={modelButton}
      aria-haspopup="true"
      aria-expanded={open}
      aria-label={label}
      onclick={show}
    >
      {@render providerMark()}
      <span class="name">{modelLabel}</span>
      {@render fastIndicator()}
      {#if shownCyber === 'daybreak_blue'}<span class="blue-indicator">
          Blue
        </span>{/if}
      {#if problem}<span class="error-mark" aria-hidden="true">!</span>{/if}
    </button>
    <span class="link" aria-hidden="true">
      {prefs.modelNames === 'ids' ? ':' : '·'}
    </span>
    <EffortBar
      efforts={knownEfforts}
      value={shownEffort}
      {defaultEffort}
      defaultEffortSource={shownModel && modelEfforts?.profile === shownProfile
        ? modelEfforts.byModel.get(shownModel)?.default_effort_source
        : null}
      {profileEffort}
      profileName={shownProfile}
      onpick={(opt) =>
        save(shownProfile, shownModel, opt, shownCyber, shownTier, false)}
    />
    {#if showTier}
      <span class="link" aria-hidden="true">
        {prefs.modelNames === 'ids' ? ':' : '·'}
      </span>
      <TierBar
        tiers={tierList}
        value={shownTier}
        defaultTier={tierDefault}
        onpick={(t) =>
          save(shownProfile, shownModel, shownEffort, shownCyber, t, false)}
      />
    {/if}
    <span class="sr" role="status">
      {queued ? (problem ? 'not saved' : 'applies after this turn') : ''}
    </span>
    {#if !open && (queued || problem || session.fast || shownCyber === 'daybreak_blue')}
      <div class="tip" class:down bind:this={tipEl} role="tooltip">
        {#if queued && !problem}<div>Applies after this turn</div>{/if}
        {#if session.fast}<div>Fast mode on</div>{/if}
        {#if shownCyber === 'daybreak_blue'}<div>
            Daybreak Blue selected
          </div>{/if}
        {#if problem}<div class="tip-problem">{problem}</div>{/if}
      </div>
    {/if}
    {@render choicePane()}
  </span>
{/if}

<style>
  .picker {
    position: relative;
    display: inline-flex;
    align-items: center;
    min-width: 0;
  }

  .link {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .picker :global(.word) {
    padding-inline-start: var(--space-2);
  }
  .picker.down {
    background: var(--well);
    border-radius: var(--r-md);
  }
  .picker.ids .model-chip {
    padding-right: 0;
  }
  .picker.ids :global(.word) {
    padding-left: 0;
  }
  .picker.ids .link {
    color: var(--text);
  }
  .picker.queued::after {
    content: '';
    position: absolute;
    top: 1px;
    right: 1px;
    width: 5px;
    height: 5px;
    background: var(--accent);
    border-radius: 50%;
    pointer-events: none;
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  .picker.hovered {
    z-index: 15;
  }
  .picker.open {
    z-index: 30;
  }
  /* The artifact's model chip: quiet until pointed at, then the hover ground. */
  .model-chip {
    position: relative;
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    height: var(--h-sm);
    max-width: 100%;
    padding: 0 var(--space-2) 0 var(--space-4);
    overflow: hidden;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    line-height: 1;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .model-chip:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .blue-indicator {
    color: var(--accent);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .fast-indicator {
    display: inline-flex;
    flex: none;
    align-self: center;
    color: var(--accent);
  }
  .inline-controls {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    padding: var(--space-3);
    background: var(--field);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  .model-pick-wrap {
    position: relative;
  }
  .model-chip.model-pick-row {
    width: 100%;
    height: auto;
    justify-content: space-between;
    padding: 6px var(--space-4);
    color: var(--text);
    line-height: 1.25;
    background: none;
    border-radius: var(--r-sm);
  }
  .mp-left {
    display: flex;
    align-items: baseline;
    gap: 6px;
    min-width: 0;
  }
  .mp-name {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-strong);
    color: var(--text);
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .mp-prof {
    flex: none;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    color: var(--muted);
  }
  .model-pick-row :global(.mp-chev) {
    color: var(--muted);
  }

  .model-chip[aria-expanded='true'] {
    color: var(--text);
    background: var(--hover);
  }
  @media (hover: hover) {
    .model-chip:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .name {
    min-width: 0;
    overflow: hidden;
    line-height: 1.3;
    text-overflow: ellipsis;
  }
  .error-mark {
    color: var(--danger);
    font-weight: var(--weight-strong);
  }
  /* The artifact's tooltip: ink ground, surface words. */
  .tip {
    position: absolute;
    bottom: calc(100% + 5px);
    left: 0;
    z-index: 15;
    max-width: 260px;
    padding: 5px 8px;
    color: var(--surface);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    line-height: 1.35;
    white-space: nowrap;
    pointer-events: auto;
    visibility: hidden;
    opacity: 0;
    background: var(--text);
    border-radius: var(--r-sm);
    box-shadow: 0 4px 12px -2px
      color-mix(in oklab, var(--shade) 30%, transparent);
    transition:
      opacity var(--dur-quick) ease,
      visibility var(--dur-quick) ease;
  }
  .tip-problem {
    font-weight: var(--weight-medium);
    white-space: normal;
  }
  /* Invisible hover bridge so moving the cursor from .model-chip into .tip never drops :hover. */
  .tip::before {
    content: '';
    position: absolute;
    right: 0;
    bottom: 100%;
    left: 0;
    height: 8px;
  }
  .tip.down {
    top: calc(100% + 5px);
    bottom: auto;
  }
  .tip.down::before {
    top: -8px;
    bottom: auto;
  }
  .picker:hover .tip,
  .model-chip:focus-visible ~ .tip {
    visibility: visible;
    opacity: 1;
  }
  .picker.inline-model {
    display: flex;
    flex-direction: column;
    gap: 8px;
    width: 100%;
    padding: 12px 14px;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .session-details {
    padding: 10px 16px;
    border-top: 1px solid var(--line);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .session-details summary {
    cursor: pointer;
  }
  .session-details p {
    margin: 8px 0;
  }
  .session-details button {
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--text);
    font: inherit;
    font-weight: var(--weight-medium);
    background: var(--raised);
    border: 0;
    border-radius: var(--r-sm);
    box-shadow: var(--rise);
    cursor: pointer;
  }
  .pending {
    margin: 0;
    padding: 6px 12px 10px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .pending button {
    height: var(--h-sm);
    margin-inline-start: var(--space-3);
    padding: 0 var(--space-4);
    color: var(--text);
    font: inherit;
    font-weight: var(--weight-medium);
    background: var(--raised);
    border: 0;
    border-radius: var(--r-sm);
    box-shadow: var(--rise);
    cursor: pointer;
  }
  .session-details button:focus-visible,
  .pending button:focus-visible,
  .model-sheet header button:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .problem {
    margin: 0;
    padding: 0 12px 10px;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .model-sheet {
    --canvas-scale: var(--ui-scale);
    position: fixed;
    inset: auto 0;
    top: calc(var(--sheet-top, 0px) + var(--sheet-height, 100dvh));
    translate: 0 -100%;
    width: 100%;
    max-width: none;
    height: min(640px, calc(var(--sheet-height, 100dvh) - 12px));
    max-height: none;
    margin: 0;
    padding: 0 0 env(safe-area-inset-bottom);
    overflow: hidden;
    overscroll-behavior: contain;
    border: 0;
    border-radius: 20px 20px 0 0;
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--overlay);
    zoom: 1;
  }
  .model-sheet[open] {
    display: flex;
    flex-direction: column;
  }
  .model-sheet::backdrop {
    background: var(--scrim);
    backdrop-filter: blur(2px);
  }
  .model-sheet header {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    padding: var(--space-4) 0 0 var(--space-6);
  }
  .model-sheet h2 {
    margin: 0;
    font-size: var(--type-xl);
    font-weight: var(--weight-strong);
  }
  .model-sheet header button {
    display: grid;
    place-items: center;
    width: 44px;
    height: 44px;
    padding: 0;
    border: 0;
    border-radius: var(--r-md);
    color: var(--muted);
    background: none;
    cursor: pointer;
  }
  .sheet-content {
    display: flex;
    flex: 1;
    min-height: 0;
    flex-direction: column;
    overflow: hidden;
  }
  .sheet-content :global(.search-card) {
    flex: 1;
    min-height: 0;
    height: auto;
  }
  @media (max-width: 760px) {
    .model-chip {
      min-height: 44px;
    }
  }
</style>
