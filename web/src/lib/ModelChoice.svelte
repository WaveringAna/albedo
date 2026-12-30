<script lang="ts">
  import { onMount, untrack } from 'svelte';
  import {
    eachCatalogue,
    peekModels,
    peekProfiles,
    profiles,
    type Model,
    type Profile,
  } from './api';
  import { sessionTarget } from './api/transport';
  import { mesh } from './pairing/mesh.svelte';
  import { shortCount } from './transcript/context';
  import {
    compareRank,
    matchFields,
    searchKey,
    searchWords,
    splitSegments,
    type MatchRank,
  } from './ui/format';
  import EffortBar from './EffortBar.svelte';
  import {
    modelName,
    modelNameIndex,
    hostPrefix,
    proxyProfiles,
    startingEffort,
  } from './ui/modelEffort';
  import SearchCard from './SearchCard.svelte';
  import Loading from './ui/parts/Loading.svelte';
  import ProviderIcon, { iconFor } from './settings/ProviderIcon.svelte';

  // Unified provider + model selector with TUI-style fuzzy search across
  // provider names and model ids, character match highlights, ranking within
  // and across profile groups, and an optional reasoning control in the footer.
  let {
    profile = $bindable(),
    model = $bindable(),
    effort = $bindable(),
    cyberAccess = $bindable<string | null>(null),
    sessionId,
    currentCyberAccess = null,
    currentProfile = null,
    currentModel = null,
    autofocus = false,
    onpick,
    oneffort,
    showReasoning = true,
    allowBlue = true,
  }: {
    profile: string | null;
    model: string | null;
    effort: string | null;
    cyberAccess?: string | null;
    sessionId?: string;
    currentCyberAccess?: string | null;
    /** The session's current provider, sorted first and tagged `current`. */
    currentProfile?: string | null;
    /** The session's current model id, tagged `current` on `currentProfile`. */
    currentModel?: string | null;
    autofocus?: boolean;
    /** Called when a model row is picked (clicked or Enter on the first/highlighted match). */
    onpick?: (
      profile: string,
      model: string,
      effort: string | null,
      cyberAccess: string | null,
    ) => void;
    /** Called when reasoning changes from the footer. */
    oneffort?: (effort: string) => void;
    showReasoning?: boolean;
    allowBlue?: boolean;
  } = $props();

  const key = untrack(() => sessionId);
  const { machine } = sessionTarget(key ?? '');
  const seededProfiles = peekProfiles(machine);
  let all = $state<Profile[]>(seededProfiles?.profiles ?? []);
  let byProfile = $state.raw<Record<string, Model[]>>(
    seededProfiles
      ? Object.fromEntries(
          seededProfiles.profiles.flatMap((p) => {
            const cached =
              peekModels(p.id, key) ?? (machine ? null : peekModels(p.id));
            return cached ? [[p.id, cached] as const] : [];
          }),
        )
      : {},
  );
  let loading = $state(!seededProfiles);
  let problem = $state('');
  /** Profiles whose models are still on their way. */
  let awaited = $state.raw<string[]>([]);
  let query = $state('');
  /** The row under the highlight by name, so models arriving above it do not move it. */
  let highlightedKey = $state<string | null>(null);
  /** An arrow moved the highlight, so it is drawn with no filter too: Enter picks it. */
  let keyed = $state(false);
  const pinFirst = untrack(() => currentProfile ?? profile);

  onMount(() => {
    let active = true;
    profiles(machine)
      .then((found) => {
        if (!active) return;
        all = found.profiles;
        awaited = found.profiles
          .map((p) => p.id)
          .filter((id) => !byProfile[id]);
        const preset =
          found.profiles.find((p) => p.id === found.fallback) ??
          found.profiles[0];
        if (preset?.model) choosePreset(preset, preset.model);
        eachCatalogue(
          found.profiles,
          { sessionId: key },
          (id, { items, error }) => {
            if (!active) return;
            awaited = awaited.filter((waiting) => waiting !== id);
            if (!error) byProfile = { ...byProfile, [id]: items };
            else
              problem = `couldn't verify model access for ${id}: ${error.message}`;
            if (preset && id === preset.id)
              choosePreset(preset, items[0]?.id ?? null);
            if (id === profile) model ??= items[0]?.id ?? null;
          },
        );
      })
      .catch(
        (error) =>
          (problem = `couldn't load provider setups: ${String((error as Error).message ?? error)}`),
      )
      .finally(() => (loading = false));
    return () => {
      active = false;
    };
  });

  /** Starts on the default profile, unless a choice was already made. */
  function choosePreset(preset: Profile, first: string | null) {
    if (profile) return;
    profile = preset.id;
    model ??= first;
    effort ??= 'inherit';
  }

  /** Seed a profile's model list with its configured default + current model until /models finishes. */
  function rowsOf(p: Profile): Model[] {
    const loaded = byProfile[p.id] ?? [];
    const seen = new Set(loaded.map((m) => m.id));
    const seeds: Model[] = [];
    for (const id of [p.id === currentProfile ? currentModel : null, p.model]) {
      if (id && !seen.has(id)) {
        seen.add(id);
        seeds.push({
          id,
          label: id,
          efforts: [],
          default_context_tokens: null,
          effective_context_tokens: null,
          max_context_tokens: null,
          max_output_tokens: null,
          input_modalities: [],
          raised: false,
          cache_policy: { ttl_seconds: null, source: null },
          source: 'seed',
        });
      }
    }
    return [...seeds, ...loaded];
  }

  const orderedProfiles = $derived(
    [...all].sort((a, b) => {
      if (a.id === pinFirst && b.id !== pinFirst) return -1;
      if (b.id === pinFirst && a.id !== pinFirst) return 1;
      return a.id.localeCompare(b.id);
    }),
  );

  function matchModel(
    words: string[],
    pId: string,
    mId: string,
    label: string,
    blue: boolean,
    catalogName = '',
  ): { rank: MatchRank; hits: number[] } | null {
    const offset = hostPrefix(mId, proxies.has(pId)).length;
    const name = label.slice(offset);
    const res = matchFields(
      words,
      blue ? `${name} Daybreak Blue` : name,
      mId,
      pId,
      catalogName,
    );
    if (!res) return null;
    const whole = words.join('');
    if (whole && whole === searchKey(pId + mId)) {
      res.rank[0] = 1;
    }
    return {
      ...res,
      hits: res.hits
        .filter((index) => index < name.length)
        .map((index) => index + offset),
    };
  }

  const proxies = $derived(proxyProfiles(all));
  const groups = $derived.by(() => {
    const words = searchWords(query);

    const rawGroups: {
      profile: Profile;
      best: MatchRank;
      scored: {
        profile: string;
        model: Model;
        name: string;
        hits: number[];
        rank: MatchRank;
        blue: boolean;
      }[];
    }[] = [];

    for (const p of orderedProfiles) {
      const scored: {
        profile: string;
        model: Model;
        name: string;
        hits: number[];
        rank: MatchRank;
        blue: boolean;
      }[] = [];
      const rows = rowsOf(p);
      const names = modelNameIndex(rows, proxies.has(p.id));
      for (const m of rows) {
        const name = modelName(m, names);
        for (const blue of [
          false,
          ...(allowBlue && m.cyber_access?.status === 'supported'
            ? [true]
            : []),
        ]) {
          const matched = matchModel(
            words,
            p.id,
            m.id,
            name,
            blue || m.cyber_access?.status === 'unknown',
            m.label ?? '',
          );
          if (matched)
            scored.push({
              profile: p.id,
              model: m,
              name,
              hits: matched.hits,
              rank: matched.rank,
              blue,
            });
        }
      }
      if (!scored.length) continue;
      if (words.length) scored.sort((a, b) => compareRank(a.rank, b.rank));
      rawGroups.push({ profile: p, best: scored[0].rank, scored });
    }

    if (words.length) {
      rawGroups.sort((a, b) => compareRank(a.best, b.best));
    }

    let idx = 0;
    return rawGroups.map((g) => ({
      profile: g.profile,
      items: g.scored.map((s) => ({
        profile: s.profile,
        model: s.model,
        name: s.name,
        hits: s.hits,
        blue: s.blue,
        flatIndex: idx++,
      })),
    }));
  });

  const flat = $derived(groups.flatMap((g) => g.items));

  type Row = { profile: string; model: Model; blue: boolean };
  const keyOf = (row: Row) => `${row.profile}:${row.model.id}:${row.blue}`;
  const highlighted = $derived(
    Math.max(
      0,
      flat.findIndex((row) => keyOf(row) === highlightedKey),
    ),
  );

  $effect(() => {
    query;
    highlightedKey = null;
  });

  const activeModelRecord = $derived(
    (profile ? byProfile[profile]?.find((m) => m.id === model) : undefined) ??
      null,
  );
  const efforts = $derived(activeModelRecord?.efforts ?? []);

  function selectRow(pId: string, m: Model, blue: boolean) {
    profile = pId;
    model = m.id;
    cyberAccess = blue ? 'daybreak_blue' : null;
    if (m.source !== 'seed')
      effort = startingEffort(
        effort,
        m.efforts,
        m.default_effort,
        m.default_effort_source,
        all.find((item) => item.id === pId)?.effort,
      );
    onpick?.(pId, m.id, effort, cyberAccess);
  }

  function selectEffort(nextEff: string) {
    effort = nextEff;
    oneffort?.(nextEff);
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === 'ArrowDown') {
      if (!flat.length) return;
      event.preventDefault();
      keyed = true;
      highlightedKey = keyOf(flat[(highlighted + 1) % flat.length]);
      return;
    }
    if (event.key === 'ArrowUp') {
      if (!flat.length) return;
      event.preventDefault();
      keyed = true;
      highlightedKey = keyOf(
        flat[(highlighted + flat.length - 1) % flat.length],
      );
      return;
    }
    if (event.key === 'Enter' && !event.isComposing) {
      const target = flat[highlighted] ?? flat[0];
      if (!target) return;
      event.preventDefault();
      event.stopPropagation();
      selectRow(target.profile, target.model, target.blue);
    }
  }
</script>

<SearchCard
  bind:query
  placeholder="filter by model or provider…"
  ariaLabel="models"
  {autofocus}
  onkeydown={keydown}
  foot={showReasoning && !loading && model ? effortFoot : undefined}
>
  {#if loading}
    <Loading fill>loading models…</Loading>
  {:else if !all.length}
    {#if !problem}<p class="empty">
        {machine
          ? `no providers on ${mesh.label(machine)} yet. connect one there.`
          : 'no providers yet. connect one in settings.'}
      </p>{/if}
  {:else}
    {#each groups as group (group.profile.id)}
      <div class="group-head">
        <ProviderIcon
          name={iconFor(group.profile)}
          label={group.profile.id}
          size={14}
          bare
        />
        <span>{group.profile.id}</span>
        <span class="count">{group.items.length}</span>
      </div>
      {#each group.items as item (keyOf(item))}
        {@const isCurrent =
          currentProfile !== null
            ? item.profile === currentProfile &&
              item.model.id === currentModel &&
              item.blue === (currentCyberAccess === 'daybreak_blue')
            : item.profile === profile &&
              item.model.id === model &&
              item.blue === (cyberAccess === 'daybreak_blue')}
        {@const isSelected =
          item.profile === profile &&
          item.model.id === model &&
          item.blue === (cyberAccess === 'daybreak_blue')}
        {@const ctx =
          item.model.effective_context_tokens ??
          item.model.default_context_tokens}
        <button
          type="button"
          role="option"
          class="row"
          class:selected={isSelected}
          class:highlighted={item.flatIndex === highlighted &&
            (keyed || query.trim().length > 0)}
          title={item.model.id}
          aria-selected={isSelected}
          onpointerenter={() => (highlightedKey = keyOf(item))}
          onclick={() => selectRow(item.profile, item.model, item.blue)}
        >
          <span class="name">
            <span class="id">
              {#each splitSegments(item.name, item.hits) as seg}
                {#if seg.hit}<mark>{seg.text}</mark>{:else}{seg.text}{/if}
              {/each}
            </span>
            {#if item.blue}<span class="tag blue">Daybreak Blue</span>{/if}
            {#if !item.blue && item.model.cyber_access?.status === 'unknown'}
              <span class="tag unknown">Blue unknown</span>
            {/if}
            {#if isCurrent}
              <span class="tag current">current</span>
            {/if}
          </span>
          {#if ctx}
            <span class="ctx">{shortCount(ctx)}</span>
          {/if}
          {#if !item.blue && item.model.cyber_access?.status === 'unknown'}
            <span class="availability">
              Blue access unverified · standard available
            </span>
          {/if}
        </button>
      {/each}
    {:else}
      {#if !awaited.length}<p class="empty">no models match</p>{/if}
    {/each}
    {#if awaited.length}
      <Loading>loading models from {awaited.join(', ')}…</Loading>
    {/if}
  {/if}
  {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
</SearchCard>

{#snippet effortFoot()}
  <EffortBar
    {efforts}
    value={effort}
    defaultEffort={activeModelRecord?.default_effort}
    defaultEffortSource={activeModelRecord?.default_effort_source}
    profileEffort={all.find((item) => item.id === profile)?.effort}
    profileName={profile}
    onpick={selectEffort}
  />
{/snippet}

<style>
  .group-head {
    display: flex;
    align-items: baseline;
    gap: var(--space-3);
    padding: var(--space-4) var(--space-4) var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    line-height: 1.2;
  }
  .group-head .count {
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    font-variant-numeric: tabular-nums;
  }
  .group-head::after {
    content: '';
    flex: 1;
    align-self: center;
    height: 1px;
    background: var(--line);
  }
  .row {
    position: relative;
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .row:hover,
  .row.highlighted {
    background: var(--hover);
  }
  .row:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .row.selected {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .name {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    font-family: var(--sans);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .row.selected .id {
    font-weight: var(--weight-medium);
  }
  .id {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .id mark {
    padding: 0;
    color: var(--accent);
    font-weight: var(--weight-strong);
    background: none;
  }
  .tag {
    flex: none;
    padding: 1px 5px;
    font-family: var(--sans);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    border-radius: var(--r-xs);
  }
  .tag.unknown {
    color: var(--muted);
    background: var(--field);
  }
  .availability {
    grid-column: 1 / -1;
    color: var(--muted);
    font: calc(var(--type-xs) * var(--ui-scale))/1.4 var(--sans);
    white-space: normal;
  }
  .tag.blue {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .tag.current {
    color: var(--muted);
    background: none;
  }
  .ctx {
    flex: none;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .empty {
    margin: 0;
    padding: var(--space-8);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    text-align: center;
  }

  .problem {
    margin: 0;
    padding: 6px 11px;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
</style>
