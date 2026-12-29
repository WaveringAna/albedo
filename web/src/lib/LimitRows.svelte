<script lang="ts">
  import type { Quota } from './api';
  import UsageIcon from './UsageIcon.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import {
    accountCap,
    fillPercent,
    foldGroups,
    groupHot,
    heatOf,
    limitName,
    limitTitle,
    observedAge,
    resetText,
    standing,
    sinceText,
    type LimitGroup,
  } from './usage/usage';

  // The limits the daemon polls, grouped by account: how much the account has
  // used of each cap, when that cap resets, and how old the reading is. A reading
  // that is old or past its reset keeps a faint bar so it cannot pass for a
  // current one, and a stamp that cannot be read is told as unknown rather than
  // fresh. `stale` says the list itself could not be read this time; the caller
  // words that outage, and this only dims what it still shows.
  let {
    groups,
    now,
    stale = false,
  }: { groups: LimitGroup[]; now: number; stale?: boolean } = $props();

  // Accounts past the third keep their rows behind a summary that says each one's
  // highest cap. The fold follows the daemon's order, never the percentages, so
  // rows do not move as use changes, and it opens by itself when one of them is hot.
  const fold = $derived(foldGroups(groups));
  const hotFolded = $derived(fold.folded.some((group) => groupHot(group, now)));

  /** A meter's value, which must be a number between its ends whatever the daemon sent. */
  const clamp = (percent: number): number =>
    Number.isFinite(percent) ? Math.min(100, Math.max(0, percent)) : 0;

  /**
   * Why a limit has no reading, in the row itself: a title tooltip is the one
   * place a phone and a keyboard cannot read, and the reason a provider gave
   * ("token expired") is what tells someone whether to sign in again.
   */
  const reason = (limit: Quota): string => {
    const detail = limit.error?.detail ?? limit.error?.code;
    return `the last check failed${detail ? `: ${detail}` : ''}`;
  };

  /** How long ago a limit was read, in words, or that its stamp cannot be read at all. */
  const seen = (limit: Quota): string => {
    const at = Date.parse(limit.observed_at);
    return Number.isNaN(at) ? 'no reading time' : `seen ${sinceText(now - at)}`;
  };

  /** What a screen reader hears for a meter, including how current the reading is. */
  function metered(state: string, used: number, age: string | null): string {
    const read =
      state === 'fresh'
        ? ''
        : state === 'old'
          ? `, last read ${age ?? 'at an unknown time'} ago`
          : ', read at an unknown time';
    return `${used}% used${read}`;
  }
</script>

{#snippet row(limit: Quota, who: string)}
  {@const state = standing(limit, now)}
  {@const percent = limit.used_percent}
  {@const used =
    percent == null || !Number.isFinite(percent) ? null : Math.round(percent)}
  {@const age = observedAge(limit, now)}
  {@const heat =
    state === 'fresh' && percent != null ? heatOf(percent) : 'cool'}
  <li
    class="row"
    class:old={state === 'old'}
    class:unknown={state === 'unknown'}
    class:warm={heat === 'warm'}
    class:hot={heat === 'hot'}
    title={limitTitle(limit, now)}
  >
    <span class="name">{limitName(limit)}</span>
    {#if state === 'failed'}
      <span class="state wide bad">no reading</span>
      <span class="reason">{reason(limit)}</span>
    {:else if used == null}
      <span class="state wide">
        {limit.used_text ? limit.used_text : 'no percentage'}
      </span>
      <span class="note">
        {#if state === 'fresh'}
          {resetText(limit, now)
            ? `resets ${resetText(limit, now)}`
            : 'no reset time'}
        {:else if state === 'old'}
          {seen(limit)}
        {:else}
          read at an unknown time
        {/if}
      </span>
    {:else}
      <span
        class="meter"
        role="meter"
        aria-label="{who}, {limitName(limit)} used"
        aria-valuemin="0"
        aria-valuemax="100"
        aria-valuenow={clamp(used)}
        aria-valuetext={metered(state, used, age)}
      >
        <span class="fill {heat}" style:width="{fillPercent(used, 100)}%"
        ></span>
      </span>
      <span class="state">{used}% used</span>
      <span class="note">
        {#if state === 'fresh'}
          {resetText(limit, now)
            ? `resets ${resetText(limit, now)}`
            : 'no reset time'}
        {:else if state === 'old'}
          {seen(limit)}
        {:else}
          read at an unknown time
        {/if}
      </span>
    {/if}
  </li>
{/snippet}

{#snippet account(group: LimitGroup)}
  <section class="group">
    <h4><UsageIcon limit={group.provider} /><span>{group.name}</span></h4>
    <ul class="rows">
      {#each group.limits as limit (limit.limit_id + limit.label)}
        {@render row(limit, group.name)}
      {/each}
    </ul>
  </section>
{/snippet}

<div class="limits" class:stale>
  {#each fold.shown as group (group.id)}
    {@render account(group)}
  {/each}
  {#if fold.folded.length}
    <details class="more" open={hotFolded}>
      <summary>
        <Icon name="chevron-right" size={14} class="disclosure" />
        <span class="more-name">
          {fold.folded.length} more {fold.folded.length === 1
            ? 'account'
            : 'accounts'}
        </span>
        <span class="caps">
          highest cap: {#each fold.folded as group, index (group.id)}{index
              ? '; '
              : ''}{group.name}
            {accountCap(group, now)}{/each}
        </span>
      </summary>
      {#each fold.folded as group (group.id)}
        {@render account(group)}
      {/each}
    </details>
  {/if}
</div>

<style>
  /* Rows are sized by their container, not the window, so the same limits read well in the menu (360 px), in a
     window and in the phone's sheet. Every row uses the same fixed and proportional columns, so bars and percents
     line up across accounts however long a name is. */
  .limits {
    /* As wide as the column that holds it, never wider: a long account name wraps instead of
       pushing the whole pane sideways. */
    min-width: 0;
    container-type: inline-size;
    display: grid;
    gap: 16px;
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .limits.stale {
    opacity: 0.78;
  }
  .group {
    display: grid;
    gap: 6px;
    min-width: 0;
  }
  h4 {
    display: flex;
    gap: 6px;
    align-items: flex-start;
    min-width: 0;
    margin: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-medium);
  }
  /* The mark sits on the centre of the name's first line, however many it wraps to. */
  h4 :global(.mark) {
    margin-block-start: calc((1lh - var(--mark-size)) / 2);
  }
  h4 span {
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .rows {
    display: grid;
    gap: 6px;
    min-width: 0;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .row {
    display: grid;
    grid-template-columns: minmax(0, 2.3fr) minmax(0, 1.9fr) 5.4em minmax(
        0,
        7.2em
      );
    gap: 2px 8px;
    align-items: center;
  }
  /* A provider's own label is shown as it was written: "Opus", "RPM", "GPT-5" are names, not this client's copy. */
  .name {
    min-width: 0;
    overflow-wrap: anywhere;
  }
  /* The artifact's progress bar: a fill on the field, warning when warm and danger when hot. */
  .meter {
    display: block;
    height: 4px;
    overflow: hidden;
    background: var(--field);
    border-radius: 2px;
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--edge) 40%, transparent);
  }
  .fill {
    display: block;
    height: 100%;
    background: var(--accent);
    border-radius: inherit;
  }
  .fill.warm {
    background: var(--warning);
  }
  .fill.hot {
    background: var(--danger);
  }
  .old .fill {
    opacity: 0.35;
  }
  .state {
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    text-align: right;
    white-space: nowrap;
  }
  .row.warm .state {
    color: var(--warning);
  }
  .row.hot .state {
    color: var(--danger);
    font-weight: var(--weight-strong);
  }
  .old .state,
  .unknown .state {
    color: var(--muted);
  }
  .state.wide {
    grid-column: 2 / 4;
    text-align: left;
  }
  .state.bad {
    color: var(--danger);
  }
  .note {
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    text-align: right;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  /* A failed poll says why on its own line, in full: a tooltip is what a phone and a keyboard cannot read. */
  .reason {
    grid-column: 1 / -1;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.4;
    overflow-wrap: anywhere;
  }
  .more {
    min-width: 0;
    padding-top: 10px;
    border-top: 1px solid var(--line);
  }
  summary {
    display: flex;
    flex-wrap: wrap;
    gap: 4px 8px;
    align-items: baseline;
    min-height: 32px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    cursor: pointer;
    list-style: none;
  }
  summary::-webkit-details-marker {
    display: none;
  }
  summary :global(.disclosure) {
    align-self: center;
    color: var(--muted);
    transition: rotate var(--dur-quick) ease;
  }
  details[open] summary :global(.disclosure) {
    rotate: 90deg;
  }
  summary:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
    border-radius: var(--r-xs);
  }
  .more-name {
    color: var(--text);
  }
  .caps {
    min-width: 0;
    font-variant-numeric: tabular-nums;
    overflow-wrap: anywhere;
  }
  .more .group {
    margin-top: 12px;
  }
  /* Narrow rows: the name and its percent keep the first line and may wrap, the bar takes the width, the note goes
     under. Controls and text grow to a thumb's size, as the phone's sheet does. The width is counted in the rows' own
     text (32.3em is 420 px at the 13 px base), so a larger text size, which also widens the top bar's pane, keeps
     the same layout instead of tipping into the one-line rows with a bar too short to read. */
  @container (max-width: 32.3em) {
    .limits {
      font-size: calc(var(--type-md) * var(--canvas-scale));
    }
    .row {
      grid-template-columns: minmax(0, 1fr) auto;
      gap: 5px 8px;
    }
    .name {
      grid-row: 1;
      grid-column: 1;
      overflow: visible;
      overflow-wrap: anywhere;
      white-space: normal;
    }
    .meter {
      grid-row: 2;
      grid-column: 1 / -1;
    }
    .state {
      grid-row: 1;
      grid-column: 2;
    }
    .state.wide {
      grid-column: 2;
      text-align: right;
    }
    .note {
      grid-column: 1 / -1;
      overflow: visible;
      text-align: left;
      white-space: normal;
    }
    h4 {
      font-size: calc(var(--type-md) * var(--canvas-scale));
    }
    summary {
      min-height: 44px;
      font-size: calc(var(--type-md) * var(--canvas-scale));
    }
  }
</style>
